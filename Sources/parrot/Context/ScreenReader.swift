import AppKit
import ApplicationServices
import Foundation

/// The app to read from, in the form the reader can carry to a background
/// thread. `NSRunningApplication` is main-actor territory; three scalars are not.
struct AppTarget: Equatable {
    let pid: pid_t
    let name: String
    let bundleID: String?

    /// By name, for checking coverage in an app without switching to it —
    /// bringing Mail to the front to find out what parrot can read from Mail
    /// changes the thing being measured.
    @MainActor
    static func named(_ query: String) -> AppTarget? {
        let query = query.lowercased()
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
        let match = apps.first { ($0.localizedName ?? "").lowercased() == query }
            ?? apps.first { ($0.localizedName ?? "").lowercased().contains(query) }
            ?? apps.first { ($0.bundleIdentifier ?? "").lowercased().contains(query) }
        guard let match else { return nil }
        return AppTarget(
            pid: match.processIdentifier,
            name: match.localizedName ?? query,
            bundleID: match.bundleIdentifier
        )
    }

    @MainActor
    static func frontmost() -> AppTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        // Reading our own settings window would be reading the user's answer
        // back to them, and it is never what they meant.
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return AppTarget(
            pid: app.processIdentifier,
            name: app.localizedName ?? "an app",
            bundleID: app.bundleIdentifier
        )
    }
}

/// Accessibility plumbing shared by every integration walk: the apps that are
/// never read, the Chromium switch, and type-checked attribute accessors.
///
/// Blocking, and deliberately not `@MainActor`: every call here is IPC into
/// *another* process's runloop, so a hung app would take parrot's main thread
/// with it. Callers run it off-main.
enum ScreenReader {
    /// An app whose windows are never read, whatever the settings say. A
    /// password manager's window is a list of passwords; there is no prompt
    /// worth the risk of shipping one to a model.
    struct AlwaysExcluded: Identifiable, Equatable {
        /// What settings calls it. `com.agilebits.onepassword7` is not an
        /// answer to "which apps are excluded".
        let name: String
        /// Matched against the app's own name, lowercased, by substring. Catches
        /// versions and forks whose bundle id we've never seen.
        let fragment: String
        /// Every id the app has shipped under, matched exactly. An id survives a
        /// rename and a localised name, which the fragment does not.
        let bundleIDs: [String]

        var id: String { name }
    }

    static let alwaysExcluded: [AlwaysExcluded] = [
        AlwaysExcluded(
            name: "1Password",
            fragment: "1password",
            bundleIDs: [
                "com.1password.1password", "com.agilebits.onepassword7",
                "com.agilebits.onepassword",
            ]
        ),
        AlwaysExcluded(
            name: "Bitwarden",
            fragment: "bitwarden",
            bundleIDs: ["com.bitwarden.desktop"]
        ),
        AlwaysExcluded(
            name: "LastPass",
            fragment: "lastpass",
            bundleIDs: ["com.lastpass.LastPass", "com.lastpass.lastpassmacdesktop"]
        ),
        AlwaysExcluded(
            name: "Dashlane",
            fragment: "dashlane",
            bundleIDs: ["com.dashlane.Dashlane", "com.dashlane.dashlanephoenix"]
        ),
        AlwaysExcluded(
            name: "KeePass",
            fragment: "keepass",
            bundleIDs: ["org.keepassxc.keepassxc", "com.kyleduo.KeePassium"]
        ),
        AlwaysExcluded(
            name: "Keychain Access",
            fragment: "keychain access",
            bundleIDs: ["com.apple.keychainaccess"]
        ),
        AlwaysExcluded(
            name: "Login window",
            fragment: "loginwindow",
            bundleIDs: ["com.apple.loginwindow"]
        ),
        AlwaysExcluded(
            name: "Parrot",
            fragment: "parrot",
            bundleIDs: ["com.enemyrr.parrot"]
        ),
    ]

    static func isExcluded(_ target: AppTarget) -> Bool {
        let name = target.name.lowercased()
        let bundleID = target.bundleID?.lowercased()
        return alwaysExcluded.contains { entry in
            if name.contains(entry.fragment) { return true }
            guard let bundleID else { return false }
            return entry.bundleIDs.contains { $0.lowercased() == bundleID }
        }
    }

    /// Four tiers, because no single attribute is reliable across apps: an
    /// Electron app can report no focused window while plainly having one.
    static func focusedWindow(_ app: AXUIElement) -> AXUIElement? {
        if let window = element(app, kAXFocusedWindowAttribute) { return window }
        if let main = element(app, kAXMainWindowAttribute) { return main }
        guard let windows = copy(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        let windowish: Set<String> = [kAXWindowRole, kAXSheetRole, kAXDrawerRole]
        return windows.first { windowish.contains(string($0, kAXRoleAttribute) ?? "") }
            ?? windows.first
    }

    // MARK: - Chromium

    /// Chrome, Edge, and every Electron app ship their accessibility tree
    /// switched off and build it only when a client asks. Two different
    /// switches, because the two families answer to different ones:
    ///
    /// - `AXManualAccessibility` is Electron's, and is the safe one.
    /// - `AXEnhancedUserInterface` is what VoiceOver sets, and is the only thing
    ///   Chrome itself listens to.
    ///
    /// Both are no-ops on a native app. Neither is set casually:
    ///
    /// 1. **At most once per app per window of time.** Writing
    ///    `AXEnhancedUserInterface` makes Chromium rebuild its tree
    ///    synchronously, and that rebuild can commit a pending IME composition
    ///    or autocomplete suggestion into the focused field. Dictation aims at
    ///    focused text fields, so doing this on every recording would
    ///    eventually type something the user didn't.
    /// 2. **Never `AXEnhancedUserInterface` into an editable field.** It
    ///    advertises full screen-reader mode, which is the flag most likely to
    ///    disturb an input the user is in the middle of.
    private enum ChromiumAccessibility {
        private static let lock = NSLock()
        private static var lastPoked: [pid_t: Date] = [:]
        /// Long enough that a burst of dictations pokes once; short enough that an
        /// app relaunched into the same pid still gets asked.
        private static let ttl: TimeInterval = 300

        /// Returns whether anything was actually written — the caller only
        /// needs to wait for a settle when it was.
        static func enable(app: AXUIElement, pid: pid_t, focusIsEditable: Bool) -> Bool {
            lock.lock()
            let recent = lastPoked[pid].map { Date().timeIntervalSince($0) < ttl } ?? false
            if !recent { lastPoked[pid] = Date() }
            lock.unlock()
            guard !recent else { return false }

            AXUIElementSetAttributeValue(
                app, "AXManualAccessibility" as CFString, kCFBooleanTrue
            )
            if !focusIsEditable {
                AXUIElementSetAttributeValue(
                    app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue
                )
            }
            return true
        }

        static func forget(pid: pid_t) {
            lock.lock()
            lastPoked[pid] = nil
            lock.unlock()
        }
    }

    /// Testing seam — `parrot roster` has to be able to ask twice in a row.
    static func forgetChromiumState(pid: pid_t) {
        ChromiumAccessibility.forget(pid: pid)
    }

    /// The poke, for `RosterReader`.
    static func enableChromium(app: AXUIElement, pid: pid_t, focusIsEditable: Bool) -> Bool {
        ChromiumAccessibility.enable(app: app, pid: pid, focusIsEditable: focusIsEditable)
    }

    // MARK: - Role tables

    /// Chrome and Electron bury text under long chains of `AXGroup` and
    /// `AXUnknown`, so descent is a denylist rather than an allowlist: an
    /// allowlist silently returns nothing at all in exactly the apps that
    /// matter most.
    static let skippedRoles: Set<String> = [
        kAXToolbarRole, kAXMenuBarRole, kAXMenuBarItemRole, kAXMenuRole,
        kAXMenuItemRole, kAXScrollBarRole, kAXSplitterRole, kAXGrowAreaRole,
        kAXImageRole, kAXSliderRole, kAXIncrementorRole, kAXProgressIndicatorRole,
        kAXBusyIndicatorRole, kAXColorWellRole, kAXValueIndicatorRole,
        kAXRulerRole, kAXRulerMarkerRole, "AXSecureTextField",
    ]

    /// Where a half-written reply lives.
    static let editableRoles: Set<String> = [
        kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXSearchField",
    ]

    static func isEditable(_ element: AXUIElement?) -> Bool {
        guard let element else { return false }
        if let role = string(element, kAXRoleAttribute), editableRoles.contains(role) {
            return true
        }
        return copy(element, "AXEditable") as? Bool ?? false
    }

    // MARK: - AX plumbing

    /// Every accessor here type-checks before it converts. AX will hand back a
    /// number where the documentation promises a string, and a wrong-typed
    /// force-cast is a crash in someone else's app's UI.
    private static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success
        else { return nil }
        return result
    }

    static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let raw = copy(element, attribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID()
        else { return nil }
        return (raw as! AXUIElement)
    }

    static func children(_ element: AXUIElement) -> [AXUIElement]? {
        copy(element, kAXChildrenAttribute) as? [AXUIElement]
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copy(element, attribute) as? String
    }

    private static func axValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        guard let raw = copy(element, attribute), CFGetTypeID(raw) == AXValueGetTypeID()
        else { return nil }
        return (raw as! AXValue)
    }

    /// Screen-absolute, from position + size. `AXFrame` is not published by
    /// every app; those two are.
    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let positionValue = axValue(element, kAXPositionAttribute),
              let sizeValue = axValue(element, kAXSizeAttribute)
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// A string attribute, but only if there is something in it.
    static func text(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let raw = string(element, attribute) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Instructions aimed at screen-reader users, which arrive glued onto the
    /// end of a label: "Monday, July 13th Press enter to select a date to jump
    /// to." The date is content; the rest is an instruction for a different
    /// kind of assistive technology.
    static let accessibilityHintMarkers = [
        " Press enter to", " Press Enter to", " Click to ", " Double-tap to ",
        " Use ⌥F1", " Use ⌘F1", " Use ^F1",
    ]

    static func stripAccessibilityHints(_ text: String) -> String {
        var text = text
        for marker in accessibilityHintMarkers {
            if let range = text.range(of: marker) {
                text = String(text[text.startIndex..<range.lowerBound])
            }
        }
        return text
    }

    /// Password fields, at any depth, unconditionally. The one rule in here
    /// with no configuration attached to it.
    static func isSecure(_ element: AXUIElement) -> Bool {
        if let subrole = string(element, kAXSubroleAttribute),
           subrole == kAXSecureTextFieldSubrole {
            return true
        }
        // Some apps ship a plain text field and mark it only in the description.
        if let description = string(element, kAXRoleDescriptionAttribute)?.lowercased(),
           description.contains("secure") || description.contains("password") {
            return true
        }
        return false
    }
}
