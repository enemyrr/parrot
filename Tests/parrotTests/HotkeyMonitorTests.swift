import CoreGraphics
import XCTest

@testable import parrot

/// The state machine and, crucially, the filter that decides whether an event
/// is worth waking the main thread for. The tap sees every keystroke typed
/// anywhere on the system, so `wants` is the hottest code in the daemon.
final class HotkeyMonitorTests: XCTestCase {
    private let fn = CGEventFlags.maskSecondaryFn
    private let escape: Int64 = 53
    private let letterA: Int64 = 0

    /// ⌃⌥Space, the shape a recorded shortcut takes.
    private let combo = Hotkey(
        keyCode: 49, modifiers: [.control, .option], keyLabel: "Space"
    )
    private let space: Int64 = 49
    private let comboFlags: CGEventFlags = [.maskControl, .maskAlternate]

    /// `armMs` defaults to 0 here: most of these tests drive the post-arm state
    /// machine synchronously, and the arming delay has its own tests below.
    private func monitor(
        hotkey: Hotkey = .fn,
        latch: Bool = true,
        tapMs: Int = 300,
        windowMs: Int = 300,
        armMs: Int = 0
    ) -> (HotkeyMonitor, Events) {
        var settings = LatchSettings.default
        settings.enabled = latch
        settings.tapMs = tapMs
        settings.windowMs = windowMs
        let m = HotkeyMonitor(hotkey: hotkey, config: settings, armMs: armMs)
        let events = Events()
        m.onEvent = { events.append($0) }
        return (m, events)
    }

    final class Events {
        private(set) var recorded: [HotkeyMonitor.Event] = []
        func append(_ e: HotkeyMonitor.Event) { recorded.append(e) }
    }

    // MARK: - Event filtering (the power fix)

    private let keyUpMask = CGEventMask(1 << CGEventType.keyUp.rawValue)

    func testKeyUpIsNotSubscribedForABareModifier() {
        // Every keystroke produces a keyUp we have no use for. Subscribing
        // would double the tap's traffic for nothing.
        let mask = HotkeyMonitor.eventMask(for: .fn)
        XCTAssertEqual(mask & keyUpMask, 0)

        let flagsChanged = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let keyDown = CGEventMask(1 << CGEventType.keyDown.rawValue)
        XCTAssertNotEqual(mask & flagsChanged, 0)
        XCTAssertNotEqual(mask & keyDown, 0)
    }

    /// A key-based hotkey has no other way to see the release, so there the
    /// extra traffic is the price of the feature rather than waste.
    func testKeyUpIsSubscribedForAKeyShortcut() {
        XCTAssertNotEqual(HotkeyMonitor.eventMask(for: combo) & keyUpMask, 0)
    }

    func testOrdinaryTypingIsFilteredOut() {
        let (m, _) = monitor()
        XCTAssertFalse(m.wants(type: .keyDown, flags: [], keycode: letterA))
    }

    func testUnrelatedModifiersAreFilteredOut() {
        let (m, _) = monitor()
        // Shift fires flagsChanged on every capital letter typed system-wide.
        XCTAssertFalse(m.wants(type: .flagsChanged, flags: .maskShift, keycode: 0))
        XCTAssertFalse(m.wants(type: .flagsChanged, flags: .maskCommand, keycode: 0))
    }

    func testHotkeyEdgesAreForwarded() {
        let (m, _) = monitor()
        XCTAssertTrue(m.wants(type: .flagsChanged, flags: fn, keycode: 0))
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        // Now held: a repeat of the same state is no longer interesting...
        XCTAssertFalse(m.wants(type: .flagsChanged, flags: fn, keycode: 0))
        // ...but the release is.
        XCTAssertTrue(m.wants(type: .flagsChanged, flags: [], keycode: 0))
    }

    func testHotkeyCombinedWithOtherModifiersStillForwards() {
        let (m, _) = monitor()
        XCTAssertTrue(m.wants(type: .flagsChanged, flags: [fn, .maskShift], keycode: 0))
    }

    func testEscapeIsForwarded() {
        let (m, _) = monitor()
        XCTAssertTrue(m.wants(type: .keyDown, flags: [], keycode: escape))
    }

    // MARK: - State machine

    func testHoldProducesBeginThenEnd() {
        let (m, events) = monitor()
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        XCTAssertEqual(events.recorded.count, 1)
        XCTAssertEqual(events.recorded[0], .begin(.dictate))

        // A hold longer than tapMs ends immediately on release.
        Thread.sleep(forTimeInterval: 0.35)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertEqual(events.recorded.count, 2)
        XCTAssertEqual(events.recorded[1], .end)
    }

    func testDoubleTapLatches() {
        let (m, events) = monitor()
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)   // press 1
        m.handle(type: .flagsChanged, flags: [], keycode: 0)   // quick release
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)   // press 2

        XCTAssertEqual(events.recorded[0], .begin(.dictate))
        XCTAssertEqual(events.recorded[1], .latched)

        // A third press stops and transcribes.
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        XCTAssertEqual(events.recorded[2], .end)
    }

    func testShortTapWithoutSecondTapEndsAfterWindow() {
        let (m, events) = monitor(windowMs: 60)
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertEqual(events.recorded[0], .begin(.dictate))
        XCTAssertEqual(events.recorded.count, 1, "should wait out the double-tap window")

        let ended = expectation(description: "end after window")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { ended.fulfill() }
        wait(for: [ended], timeout: 1)

        XCTAssertEqual(events.recorded.count, 2)
        XCTAssertEqual(events.recorded[1], .end)
    }

    func testLatchDisabledEndsOnEveryRelease() {
        let (m, events) = monitor(latch: false)
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertEqual(events.recorded.count, 2)
        XCTAssertEqual(events.recorded[1], .end)
    }

    func testEscapeCancelsWhileRecording() {
        let (m, events) = monitor()
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        m.handle(type: .keyDown, flags: [], keycode: escape)
        XCTAssertEqual(events.recorded[1], .cancelled)
    }

    func testEscapeWhileIdleDoesNothing() {
        let (m, events) = monitor()
        m.handle(type: .keyDown, flags: [], keycode: escape)
        XCTAssertTrue(events.recorded.isEmpty)
    }

    // MARK: - Custom key shortcuts

    func testKeyShortcutProducesBeginThenEnd() {
        let (m, events) = monitor(hotkey: combo)
        m.handle(type: .keyDown, flags: comboFlags, keycode: space)
        XCTAssertEqual(events.recorded, [.begin(.dictate)])

        Thread.sleep(forTimeInterval: 0.35)
        m.handle(type: .keyUp, flags: comboFlags, keycode: space)
        XCTAssertEqual(events.recorded, [.begin(.dictate), .end])
    }

    func testKeyShortcutIgnoresTheKeyWithoutItsModifiers() {
        let (m, events) = monitor(hotkey: combo)
        // Space on its own is a space, not a dictation.
        XCTAssertFalse(m.wants(type: .keyDown, flags: [], keycode: letterA))
        m.handle(type: .keyDown, flags: [], keycode: space)
        XCTAssertTrue(events.recorded.isEmpty)

        // Extra modifiers on top are fine — ⌃⌥⇧Space still contains ⌃⌥Space.
        m.handle(type: .keyDown, flags: [.maskControl, .maskAlternate, .maskShift], keycode: space)
        XCTAssertEqual(events.recorded, [.begin(.dictate)])
    }

    /// Auto-repeat fires keyDown a dozen times a second for as long as the key
    /// is held — exactly what push-to-talk does to it.
    func testKeyShortcutFiltersAutoRepeat() {
        let (m, events) = monitor(hotkey: combo)
        XCTAssertTrue(m.wants(type: .keyDown, flags: comboFlags, keycode: space))
        m.handle(type: .keyDown, flags: comboFlags, keycode: space)
        XCTAssertFalse(m.wants(type: .keyDown, flags: comboFlags, keycode: space))
        XCTAssertEqual(events.recorded, [.begin(.dictate)])
    }

    /// Letting go of ⌃ before Space is a normal way to release ⌃Space, and it
    /// must not strand a recording that can only be ended by the key.
    func testKeyShortcutReleaseIgnoresModifiers() {
        let (m, events) = monitor(hotkey: combo)
        m.handle(type: .keyDown, flags: comboFlags, keycode: space)
        Thread.sleep(forTimeInterval: 0.35)
        m.handle(type: .keyUp, flags: [], keycode: space)
        XCTAssertEqual(events.recorded, [.begin(.dictate), .end])
    }

    func testKeyShortcutStillLatchesOnADoubleTap() {
        let (m, events) = monitor(hotkey: combo)
        m.handle(type: .keyDown, flags: comboFlags, keycode: space)
        m.handle(type: .keyUp, flags: comboFlags, keycode: space)
        m.handle(type: .keyDown, flags: comboFlags, keycode: space)
        XCTAssertEqual(events.recorded, [.begin(.dictate), .latched])
    }

    /// Escape normally cancels. When it *is* the hotkey, pressing it has to
    /// start a recording instead.
    func testEscapeAsTheHotkeyRecordsRatherThanCancels() {
        let escapeHotkey = Hotkey(keyCode: 53, modifiers: [.control], keyLabel: "Esc")
        let (m, events) = monitor(hotkey: escapeHotkey)
        m.handle(type: .keyDown, flags: .maskControl, keycode: escape)
        XCTAssertEqual(events.recorded, [.begin(.dictate)])
    }

    // MARK: - Two modes on one tap

    private let control = CGEventFlags.maskControl

    /// Fn dictates, ⌃ squawks, one tap serves both.
    private func twoModeMonitor(armMs: Int = 0) -> (HotkeyMonitor, Events) {
        let m = HotkeyMonitor(
            hotkeys: [(.dictate, .fn), (.squawk, .control)],
            config: .default,
            armMs: armMs
        )
        let events = Events()
        m.onEvent = { events.append($0) }
        return (m, events)
    }

    func testEachHotkeyStartsItsOwnMode() {
        let (m, events) = twoModeMonitor()
        m.handle(type: .flagsChanged, flags: control, keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.squawk)])

        Thread.sleep(forTimeInterval: 0.35)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.squawk), .end])

        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        XCTAssertEqual(events.recorded.last, .begin(.dictate))
    }

    /// One event can move two bindings at once. Pressing ⌃ while Fn is held
    /// must not be read as Fn coming up — that would end the recording on the
    /// press of an unrelated key.
    func testSecondModifierDuringASessionIsIgnored() {
        let (m, events) = twoModeMonitor()
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        m.handle(type: .flagsChanged, flags: [fn, control], keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.dictate)], "⌃ must not touch an Fn session")

        // ...and releasing it doesn't end the Fn session either.
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.dictate)])

        Thread.sleep(forTimeInterval: 0.35)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.dictate), .end])
    }

    /// The mode that started a recording is the only one that can latch it.
    func testTheOtherModeCannotLatchASession() {
        let (m, events) = twoModeMonitor()
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)      // press
        m.handle(type: .flagsChanged, flags: [], keycode: 0)      // quick release
        m.handle(type: .flagsChanged, flags: control, keycode: 0) // wrong key
        XCTAssertEqual(events.recorded, [.begin(.dictate)])
    }

    func testEventMaskUnionsEveryBinding() {
        // A bare modifier alone never needs keyUp; adding a key shortcut does.
        let bare = HotkeyMonitor.eventMask(for: [Hotkey.fn, Hotkey.control])
        XCTAssertEqual(bare & keyUpMask, 0)
        XCTAssertNotEqual(HotkeyMonitor.eventMask(for: [Hotkey.fn, combo]) & keyUpMask, 0)
    }

    // MARK: - Chord abort

    /// ⌃ is half of every shortcut on the Mac. A keystroke on top of the held
    /// modifier is the user reaching for ⌃C, not talking.
    func testKeystrokeOverAHeldBareModifierCancels() {
        let (m, events) = twoModeMonitor()
        m.handle(type: .flagsChanged, flags: control, keycode: 0)
        XCTAssertTrue(m.wants(type: .keyDown, flags: control, keycode: letterA))
        m.handle(type: .keyDown, flags: control, keycode: letterA)
        XCTAssertEqual(events.recorded, [.begin(.squawk), .cancelled])

        // The release of a cancelled session is a no-op, not a second end.
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.squawk), .cancelled])
    }

    /// Hands-free is exactly the state where the user is meant to keep using
    /// the keyboard, and the modifier isn't held any more.
    func testTypingWhileLatchedDoesNotCancel() {
        let (m, events) = monitor()
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.dictate), .latched])

        XCTAssertFalse(m.wants(type: .keyDown, flags: [], keycode: letterA))
        m.handle(type: .keyDown, flags: [], keycode: letterA)
        XCTAssertEqual(events.recorded, [.begin(.dictate), .latched])
    }

    /// The filter is the hot path: when nothing is being recorded, an ordinary
    /// keystroke must still cost one comparison and no dispatch.
    func testKeystrokesAreNotForwardedWhenIdle() {
        let (m, _) = twoModeMonitor()
        XCTAssertFalse(m.wants(type: .keyDown, flags: [], keycode: letterA))
    }

    // MARK: - Arming delay

    /// The reason the delay exists: ⌃C used to start a whole recording — mic,
    /// pill, AX walk — and cancel it milliseconds later, for every shortcut
    /// typed anywhere on the system.
    func testChordInsideArmingDelayIsCompletelySilent() {
        let (m, events) = twoModeMonitor(armMs: 150)
        m.handle(type: .flagsChanged, flags: control, keycode: 0)
        m.handle(type: .keyDown, flags: control, keycode: letterA)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertTrue(events.recorded.isEmpty, "a shortcut must not touch the mic at all")

        // And no begin sneaks in later off the cancelled arming timer.
        let settled = expectation(description: "past the arming delay")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertTrue(events.recorded.isEmpty)
    }

    func testHoldPastArmingDelayBegins() {
        let (m, events) = twoModeMonitor(armMs: 30)
        m.handle(type: .flagsChanged, flags: control, keycode: 0)
        XCTAssertTrue(events.recorded.isEmpty, "begin waits out the arming delay")

        let armed = expectation(description: "arming timer fired")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { armed.fulfill() }
        wait(for: [armed], timeout: 1)
        XCTAssertEqual(events.recorded, [.begin(.squawk)])

        // Held past tapMs measured from the physical press, so this is a hold.
        Thread.sleep(forTimeInterval: 0.3)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.squawk), .end])
    }

    /// A tap shorter than the arming delay never opened the mic — the second
    /// tap has to begin the recording it latches.
    func testTapBeforeArmingLatchesOnSecondTap() {
        let (m, events) = twoModeMonitor(armMs: 150)
        m.handle(type: .flagsChanged, flags: control, keycode: 0)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertTrue(events.recorded.isEmpty)

        m.handle(type: .flagsChanged, flags: control, keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.squawk), .latched])
    }

    /// An accidental bare tap used to transcribe a fraction of a second of
    /// air — the "Yeah." squawks. Nothing began, so nothing ends.
    func testTapBeforeArmingExpiresSilently() {
        let m = HotkeyMonitor(
            hotkeys: [(.dictate, .fn), (.squawk, .control)],
            config: LatchSettings(enabled: true, tapMs: 300, windowMs: 60, maxSeconds: 300),
            armMs: 150
        )
        let events = Events()
        m.onEvent = { events.append($0) }
        m.handle(type: .flagsChanged, flags: control, keycode: 0)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)

        let expired = expectation(description: "double-tap window expired")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { expired.fulfill() }
        wait(for: [expired], timeout: 1)
        XCTAssertTrue(events.recorded.isEmpty)
    }

    func testTapBeforeArmingWithLatchOffIsSilent() {
        var config = LatchSettings.default
        config.enabled = false
        let m = HotkeyMonitor(hotkeys: [(.squawk, .control)], config: config, armMs: 150)
        let events = Events()
        m.onEvent = { events.append($0) }
        m.handle(type: .flagsChanged, flags: control, keycode: 0)
        m.handle(type: .flagsChanged, flags: [], keycode: 0)
        XCTAssertTrue(events.recorded.isEmpty)
    }

    func testEscapeDuringArmingIsSilent() {
        let (m, events) = twoModeMonitor(armMs: 150)
        m.handle(type: .flagsChanged, flags: control, keycode: 0)
        m.handle(type: .keyDown, flags: [], keycode: escape)
        XCTAssertTrue(events.recorded.isEmpty, "nothing begun means nothing to cancel")
    }

    /// Fn is nobody's shortcut prefix, and it's the dictation key — it must
    /// keep its zero-latency begin even when the arming delay is on.
    func testFnIsNeverArmed() {
        let (m, events) = twoModeMonitor(armMs: 150)
        m.handle(type: .flagsChanged, flags: fn, keycode: 0)
        XCTAssertEqual(events.recorded, [.begin(.dictate)], "the pill must not wait on Fn")
    }

    /// A key-based shortcut is deliberate by construction — same rule.
    func testKeyShortcutIsNotArmed() {
        let (m, events) = monitor(hotkey: combo, armMs: 150)
        m.handle(type: .keyDown, flags: comboFlags, keycode: space)
        XCTAssertEqual(events.recorded, [.begin(.dictate)])
    }

    // MARK: - Validity

    func testSquawkHotkeyMustDifferFromDictation() {
        var squawk = SquawkSettings.default
        squawk.hotkey = .fn
        XCTAssertFalse(squawk.isUsable(alongside: .fn))
        XCTAssertTrue(squawk.isUsable(alongside: .option))

        // Two bare modifiers at once is still not a hotkey either way.
        squawk.hotkey = Hotkey(modifiers: [.control, .option])
        XCTAssertFalse(squawk.isUsable(alongside: .fn))
    }

    func testUsabilityRules() {
        XCTAssertTrue(Hotkey.fn.isUsable)
        XCTAssertTrue(combo.isUsable)
        // Two bare modifiers have no single flag to watch.
        XCTAssertFalse(Hotkey(modifiers: [.control, .option]).isUsable)
        XCTAssertFalse(Hotkey(modifiers: []).isUsable)
        // A bare letter would type itself while you talk.
        XCTAssertFalse(Hotkey(keyCode: 0, modifiers: [], keyLabel: "A").isUsable)
        // A function key types nothing, so it needs no modifier. F13 = 105.
        XCTAssertTrue(Hotkey(keyCode: 105, modifiers: [], keyLabel: "F13").isUsable)
    }

    func testDisplayLabels() {
        XCTAssertEqual(Hotkey.fn.displayName, "Fn")
        XCTAssertEqual(combo.displayLabel, "⌃⌥Space")
        // Apple's printed order, whatever order the flags arrived in.
        XCTAssertEqual(
            Hotkey(keyCode: 49, modifiers: [.command, .shift, .fn], keyLabel: "Space").displayLabel,
            "🌐⇧⌘Space"
        )
    }
}
