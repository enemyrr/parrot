import XCTest

@testable import parrot

/// Settings are one JSON blob in preferences now. Two things have to hold for
/// that to be safe: a blob written by an older build must still load, and the
/// values that feed arithmetic must stay inside their ranges however they were
/// set.
final class SettingsCodingTests: XCTestCase {
    private func decode(_ json: String) throws -> Settings {
        try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
    }

    func testRoundTrips() throws {
        var original = Settings.default
        original.hotkey = .option
        original.languages = ["en", "sv"]
        original.cleanup.enabled = true
        original.cleanup.provider = .openai
        original.cleanup.reasoningEffort = .low
        original.wordlist.vocabulary = ["Vercel"]
        original.wordlist.replacements = [Replacement(from: "vercell", to: "Vercel")]
        original.shortcuts = [
            TextShortcut(trigger: "my email shortcut", expansion: "andreas@ribban.co")
        ]

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    /// A preset hotkey encodes as a bare string; a recorded one takes the keyed
    /// shape, and that path had no coverage. A regression in it would reset
    /// every custom shortcut to the default on the next launch.
    func testRecordedShortcutRoundTrips() throws {
        var original = Settings.default
        original.hotkey = Hotkey(keyCode: 49, modifiers: [.control, .option], keyLabel: "Space")

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertEqual(decoded.hotkey, original.hotkey)
        XCTAssertEqual(decoded.hotkey.keyLabel, "Space")
        XCTAssertEqual(decoded, original)
    }

    /// The forward-compatibility guarantee: an empty object is every default,
    /// not a decode failure that would silently reset someone's setup.
    func testMissingKeysTakeDefaults() throws {
        XCTAssertEqual(try decode("{}"), Settings.default)
    }

    func testPartialBlobKeepsItsValuesAndDefaultsTheRest() throws {
        let settings = try decode(#"{"hotkey":"control","history":{"enabled":false}}"#)
        XCTAssertEqual(settings.hotkey, .control)
        XCTAssertFalse(settings.history.enabled)
        // Untouched sections are untouched, not zeroed.
        XCTAssertEqual(settings.history.maxEntries, HistorySettings.default.maxEntries)
        XCTAssertEqual(settings.latch, LatchSettings.default)
        XCTAssertEqual(settings.model, Settings.default.model)
    }

    // MARK: - The removed squawk key

    /// Squawk is gone, but blobs written while it existed still carry its key.
    /// It must be ignored, not fail the decode and reset everything else.
    func testStoredSquawkKeyIsIgnored() throws {
        let settings = try decode("""
            {"hotkey":"option","squawk":{"enabled":true,"hotkey":"control","provider":"openai",
              "context":{"readWindow":true}},"style":{"about":"I'm Andreas.","tone":"casual"}}
            """)
        XCTAssertEqual(settings.hotkey, .option)
        XCTAssertEqual(settings.style.fallback.tone, .casual)
    }

    /// The upgrade path. The per-app profiles used to live inside `squawk`; a
    /// blob written before they moved has no `style` key, and reading them back
    /// out of there is the difference between keeping what someone wrote and
    /// silently resetting it.
    func testStoredStyleIsReadOutOfTheOldSquawkShape() throws {
        let settings = try decode("""
            {"squawk":{"enabled":true,"about":"I'm Andreas.","profiles":[
              {"name":"Mail","bundleIDs":["com.apple.mail"],"instructions":"Sign off."}
            ]}}
            """)
        // Each old profile becomes a category, and the catch-all is added
        // behind them so something still answers for every other app.
        XCTAssertEqual(settings.style.categories.map(\.name), ["Mail", "Other"])
        XCTAssertEqual(settings.style.category(for: "com.apple.mail").trimmedInstructions, "Sign off.")
    }

    /// A blob that already has `style` must not have the legacy path stomp it.
    func testStoredStyleWinsOverTheLegacyShape() throws {
        let settings = try decode("""
            {"squawk":{"profiles":[{"name":"Mail"}]},"style":{"tone":"casual"}}
            """)
        XCTAssertEqual(settings.style.categories.count, 1)
        XCTAssertEqual(settings.style.fallback.tone, .casual)
    }

    /// An old blob with neither is every default, including the shipped
    /// categories — an empty tab bar would look like app matching is broken.
    func testNoStyleAnywhereTakesTheDefaults() throws {
        let settings = try decode(#"{"squawk":{"enabled":true}}"#)
        XCTAssertEqual(settings.style, StyleSettings.default)
        XCTAssertGreaterThan(settings.style.categories.count, 1)
    }

    func testStyleRoundTrips() throws {
        var original = Settings.default
        original.style.categories[0].tone = .casual
        original.style.categories[0].instructions = "Short and direct."

        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: data), original)
    }

    /// The device picker is in the menu bar, so a blob written before it
    /// existed is the common case for a long time yet — it has to mean "follow
    /// the system", which is what parrot did before there was a choice.
    func testMicrophoneChoiceRoundTripsAndDefaultsToTheSystemDevice() throws {
        XCTAssertEqual(try decode("{}").audio.inputDeviceUID, "")
        XCTAssertEqual(try decode(#"{"audio":{}}"#).audio, AudioSettings.default)

        var original = Settings.default
        original.audio.inputDeviceUID = "AppleUSBAudioEngine:Shure:MV7:1"
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: data), original)
    }

    /// Reaching into the system volume is not something an upgrade should start
    /// doing on its own, so a blob written before the switch existed has to
    /// decode to off.
    func testMutingWhileDictatingIsOffUntilItIsAskedFor() throws {
        XCTAssertFalse(try decode("{}").audio.muteWhileDictating)
        XCTAssertFalse(try decode(#"{"audio":{"inputDeviceUID":"x"}}"#).audio.muteWhileDictating)

        var original = Settings.default
        original.audio.muteWhileDictating = true
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: data), original)
    }

    func testSensitivityIsClampedWheneverItIsSet() throws {
        XCTAssertEqual(try decode(#"{"overlay":{"sensitivity":99}}"#).overlay.sensitivity, 3)
        XCTAssertEqual(try decode(#"{"overlay":{"sensitivity":0}}"#).overlay.sensitivity, 0.25)

        var settings = Settings.default
        settings.overlay.sensitivity = -5
        XCTAssertEqual(settings.overlay.sensitivity, 0.25)
    }

    func testTypingSpeedIsClampedWheneverItIsSet() throws {
        XCTAssertEqual(try decode(#"{"stats":{"typingWpm":0}}"#).stats.typingWpm, 10)

        var settings = Settings.default
        settings.stats.typingWpm = 9999
        XCTAssertEqual(settings.stats.typingWpm, 200)
    }

    /// A model id that has since been retired still has to resolve to something
    /// loadable — refusing to start over a stale preference would be worse.
    func testResolvedModelFallsBackForAnUnknownID() {
        var settings = Settings.default
        settings.model = "no-such-model"
        XCTAssertEqual(settings.resolvedModel.id, ModelRegistry.recommended()?.id)
    }

    /// Half-typed rules live in the table while the user is still filling them
    /// in; they must not reach the replacer as an empty-key rule.
    func testBlankReplacementRulesAreDroppedFromTheMap() {
        let wordlist = WordlistSettings(
            vocabulary: [],
            replacements: [
                Replacement(from: "vercell", to: "Vercel"),
                Replacement(from: "   ", to: "nope"),
                Replacement(from: "", to: "nope"),
            ]
        )
        XCTAssertEqual(wordlist.replacementMap, ["vercell": "Vercel"])
    }

    /// A trailing space is invisible in the table and would compile into a
    /// pattern that demands one — the rule would fire mid-sentence and silently
    /// not before a full stop.
    func testAReplacementKeyIsTrimmed() {
        let wordlist = WordlistSettings(
            vocabulary: [],
            replacements: [Replacement(from: "vercell ", to: "Vercel")]
        )
        XCTAssertEqual(wordlist.replacementMap, ["vercell": "Vercel"])
    }
}

/// The old `config.toml` is gone from the product, but people have wordlists in
/// theirs. The import runs exactly once and must not lose anything.
final class LegacyConfigMigrationTests: XCTestCase {
    private func migrate(_ toml: String) -> Settings {
        guard let settings = LegacyConfigMigration.settings(fromTOML: Data(toml.utf8)) else {
            XCTFail("expected \(toml) to parse")
            return .default
        }
        return settings
    }

    /// A file that isn't TOML at all has nothing to import, and saying so is the
    /// difference between the user fixing it and the user quietly getting
    /// defaults while being told their settings came across.
    func testUnparseableFileImportsNothing() {
        XCTAssertNil(LegacyConfigMigration.settings(fromTOML: Data("[[[ not toml".utf8)))
    }

    func testImportsEverySection() {
        let settings = migrate("""
            model  = "parakeet-v2"
            hotkey = "option"
            languages = ["en", "sv"]

            [hotkey_latch]
            enabled     = false
            tap_ms      = 250
            window_ms   = 400
            max_seconds = 120

            [cleanup]
            enabled   = true
            provider  = "openai"
            model     = "gpt-5-mini"
            reasoning_effort = "low"
            min_words = 7
            timeout_s = 6.5
            prompt    = "be terse"

            [wordlist]
            vocabulary = ["Vercel", "FluidAudio"]

            [wordlist.replacements]
            "claude code" = "Claude Code"
            "vercell"     = "Vercel"

            [history]
            enabled     = false
            max_entries = 99

            [stats]
            enabled = false
            typing_wpm = 65

            [overlay]
            style = "line"
            sensitivity = 1.8
            """)

        XCTAssertEqual(settings.model, "parakeet-v2")
        XCTAssertEqual(settings.hotkey, .option)
        XCTAssertEqual(settings.languages, ["en", "sv"])

        XCTAssertFalse(settings.latch.enabled)
        XCTAssertEqual(settings.latch.tapMs, 250)
        XCTAssertEqual(settings.latch.windowMs, 400)
        XCTAssertEqual(settings.latch.maxSeconds, 120)

        XCTAssertTrue(settings.cleanup.enabled)
        XCTAssertEqual(settings.cleanup.provider, .openai)
        XCTAssertEqual(settings.cleanup.model, "gpt-5-mini")
        XCTAssertEqual(settings.cleanup.reasoningEffort, .low)
        XCTAssertEqual(settings.cleanup.minWords, 7)
        XCTAssertEqual(settings.cleanup.timeoutS, 6.5)
        XCTAssertEqual(settings.cleanup.prompt, "be terse")

        XCTAssertEqual(settings.wordlist.vocabulary, ["Vercel", "FluidAudio"])
        XCTAssertEqual(
            settings.wordlist.replacementMap,
            ["claude code": "Claude Code", "vercell": "Vercel"]
        )

        XCTAssertFalse(settings.history.enabled)
        XCTAssertEqual(settings.history.maxEntries, 99)
        XCTAssertFalse(settings.stats.enabled)
        XCTAssertEqual(settings.stats.typingWpm, 65)
        XCTAssertEqual(settings.overlay.sensitivity, 1.8, accuracy: 1e-9)
    }

    func testEmptyFileIsEveryDefault() {
        XCTAssertEqual(migrate(""), Settings.default)
    }

    /// The old loader treated a malformed file as fatal, which was right when
    /// it was live configuration. During a one-shot import it is not: a single
    /// bad section shouldn't cost the user the other nine.
    func testOneBadSectionDoesNotTakeTheRestWithIt() {
        let settings = migrate("""
            hotkey = "control"

            [hotkey_latch]
            tap_ms = "not a number"

            [wordlist]
            vocabulary = ["Vercel"]
            """)

        XCTAssertEqual(settings.hotkey, .control)
        XCTAssertEqual(settings.wordlist.vocabulary, ["Vercel"])
        XCTAssertEqual(settings.latch, LatchSettings.default)
    }

    func testRetiredModelIDsResolveToTheirReplacement() {
        XCTAssertEqual(migrate(#"model = "whisper-large-v3-turbo""#).model, "parakeet-ultra")
    }

    /// The old file accepted spellings the picker no longer offers.
    func testHotkeyAliases() {
        XCTAssertEqual(migrate(#"hotkey = "globe""#).hotkey, .fn)
        XCTAssertEqual(migrate(#"hotkey = "cmd""#).hotkey, .command)
        XCTAssertEqual(migrate(#"hotkey = "right-option""#).hotkey, .option)
        // Unrecognised falls back rather than failing the whole import.
        XCTAssertEqual(migrate(#"hotkey = "capslock""#).hotkey, Settings.default.hotkey)
    }
}
