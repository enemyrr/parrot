import SwiftUI

/// The dictation key, and how it behaves when you hold or tap it.
///
/// Was a sidebar pane of its own. It is the thing people come here to change
/// once and then never look at again, which is exactly the shape of a dialog
/// rather than of a permanent row in the sidebar.
struct ShortcutsDialog: View {
    @ObservedObject var store: SettingsStore
    let dismiss: () -> Void

    var body: some View {
        SettingsDialog(
            title: "Shortcuts",
            subtitle: "Hold to talk, or double-tap for hands-free.",
            dismiss: dismiss
        ) {
            dictationCard
            handsFreeCard
            AdvancedDisclosure { timingCard }
        }
    }

    // MARK: - Dictation

    private var dictationCard: some View {
        SettingsCard(header: "Dictation", footer: hotkeyFooter) {
            SettingsCustomRow(verticalPadding: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        ForEach(Hotkey.presets, id: \.self) { key in
                            HotkeyOption(
                                hotkey: key,
                                selected: store.settings.hotkey == key
                            ) {
                                store.settings.hotkey = key
                            }
                        }
                    }
                    Text("Hold \(store.settings.hotkey.displayName) and talk. Release to "
                        + "transcribe, press Escape to throw the recording away.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            SettingsRow(
                label: "Custom shortcut",
                description: "Anything else — ⌃⌥Space, F13. Needs a modifier, or a function key.",
                wideControl: true
            ) {
                ShortcutRecorder(hotkey: $store.settings.hotkey)
            }
        }
    }

    private var hotkeyFooter: String? {
        guard !store.settings.hotkey.isBareModifier else { return nil }
        return "parrot watches the keyboard but never intercepts it, so the shortcut "
            + "still reaches whatever app is in front. Pick a combination nothing "
            + "else uses."
    }

    // MARK: - Hands-free

    private var latchEnabled: Bool { store.settings.latch.enabled }

    private var handsFreeCard: some View {
        SettingsCard(
            header: "Hands-free",
            footer: latchEnabled
                ? nil
                : "With this off, a quick tap of the key is treated as a very short recording."
        ) {
            SettingsRow(
                label: "Double-tap to latch",
                description: "Tap twice to keep recording without holding. Tap once more to stop."
            ) {
                Toggle("", isOn: $store.settings.latch.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
        }
    }

    /// Three numbers nobody needs the first week, and one of them is measured in
    /// milliseconds. They stay behind the disclosure — greyed rather than hidden
    /// when latching is off, so it is obvious what switching it on would buy.
    private var timingCard: some View {
        SettingsCard(
            header: "Hands-free timing",
            footer: latchEnabled ? nil : "Switch on double-tap to latch to use these."
        ) {
            SettingsRow(
                label: "Tap threshold",
                description: "A hold shorter than this counts as a tap, not speech."
            ) {
                StepperSlider(
                    value: Binding(
                        get: { Double(store.settings.latch.tapMs) },
                        set: { store.settings.latch.tapMs = Int($0) }
                    ),
                    range: 120...600,
                    step: 10,
                    format: { "\(Int($0)) ms" }
                )
            }

            SettingsRow(
                label: "Double-tap window",
                description: "How long the second tap has to land."
            ) {
                StepperSlider(
                    value: Binding(
                        get: { Double(store.settings.latch.windowMs) },
                        set: { store.settings.latch.windowMs = Int($0) }
                    ),
                    range: 150...600,
                    step: 10,
                    format: { "\(Int($0)) ms" }
                )
            }

            SettingsRow(
                label: "Safety stop",
                description: "A forgotten hands-free recording stops itself after this."
            ) {
                StepperSlider(
                    value: Binding(
                        get: { Double(store.settings.latch.maxSeconds) },
                        set: { store.settings.latch.maxSeconds = Int($0) }
                    ),
                    range: 30...900,
                    step: 30,
                    format: { $0 < 60 ? "\(Int($0))s" : "\(Int($0) / 60) min" }
                )
            }
        }
        .disabled(!latchEnabled)
        .opacity(latchEnabled ? 1 : 0.55)
    }
}
