import XCTest

@testable import parrot

/// The parts of the s1-mini path that don't need weights on disk: the control
/// line the model reads, the fallbacks that keep cleanup running when settings
/// name something that isn't there, and the generation budget.
final class S1CleanerTests: XCTestCase {
    // MARK: - Control line

    /// The model reads this line before the transcript, and a value it wasn't
    /// trained on is a value it ignores. The spellings matter.
    func testControlLineUsesTheStylingNamesTheModelKnows() {
        let known = ["casual", "semi-casual", "semi-formal", "formal"]
        for tone in Tone.allCases {
            let line = S1ControlLine.forCleanup(context(tone: tone))
            let styling = line.components(separatedBy: "[Styling: ")[1]
                .components(separatedBy: "]")[0]
            XCTAssertTrue(known.contains(styling), "\(tone) produced \(styling)")
        }
    }

    func testControlLineMapsToneToFormality() {
        XCTAssertTrue(S1ControlLine.forCleanup(context(tone: .formal)).contains("[Styling: formal]"))
        XCTAssertTrue(S1ControlLine.forCleanup(context(tone: .casual)).contains("[Styling: casual]"))
    }

    /// `parrot cleanup run` has no app in front and so no category. The line
    /// still has to be complete — a missing field is not a default, it's a
    /// prompt the model never saw in training.
    func testControlLineIsCompleteWithoutACategory() {
        let line = S1ControlLine.forCleanup(.empty)
        XCTAssertTrue(line.contains("[Styling: semi-formal]"))
        XCTAssertTrue(line.contains("[Structure: prose]"))
        XCTAssertTrue(line.contains("[Context: general]"))
    }

    // MARK: - Variants

    /// Cleanup must not be left switched on with nothing to run, so an id from
    /// an older release or a typo resolves rather than failing.
    func testUnknownModelResolvesToTheDefault() {
        XCTAssertEqual(S1Variant.resolve(""), .english8bit)
        XCTAssertEqual(S1Variant.resolve("mlx-community/S1-mini-MLX-3bit"), .english8bit)
        XCTAssertEqual(S1Variant.resolve(S1Variant.swedish.id), .swedish)
    }

    /// The pane seeds the setting from `defaultModel`, and the cleaner resolves
    /// whatever it finds there. If those two disagree, the picker points at one
    /// build and another one runs.
    func testTheProviderDefaultIsAVariantThatResolvesToItself() {
        let seeded = LLMProvider.s1.defaultModel ?? ""
        XCTAssertEqual(S1Variant.find(seeded), S1Variant.resolve(seeded))
        XCTAssertEqual(S1Variant.resolve(seeded).id, seeded)
    }

    func testEveryVariantIsReachableByItsID() {
        for variant in S1Variant.all {
            XCTAssertEqual(S1Variant.find(variant.id), variant)
        }
    }

    func testCoverageIsPerLanguageNotPerVariant() {
        XCTAssertTrue(S1Variant.english8bit.covers(["English"]))
        XCTAssertFalse(S1Variant.english8bit.covers(["English", "Swedish"]))
        XCTAssertTrue(S1Variant.swedish.covers(["English", "Swedish"]))
        // Nothing spoken is nothing to miss.
        XCTAssertTrue(S1Variant.english8bit.covers([]))
    }

    // MARK: - Generation budget

    /// Output length tracks input length, so the cap has to leave room for a
    /// transcript that grows under normalization — "twenty five hundred kronor"
    /// comes back longer in characters than it went in.
    func testTokenBudgetLeavesRoomAboveTheInput() {
        let text = String(repeating: "word ", count: 100)
        let estimated = text.count / 3
        XCTAssertGreaterThan(S1Runtime.maxTokens(for: text), estimated)
    }

    func testTokenBudgetGrowsWithTheInput() {
        let short = S1Runtime.maxTokens(for: "yes")
        let long = S1Runtime.maxTokens(for: String(repeating: "word ", count: 200))
        XCTAssertGreaterThan(long, short)
    }

    /// An empty transcript never reaches the cleaner, but a budget of zero
    /// would be a silent no-op if one ever did.
    func testTokenBudgetIsNeverZero() {
        XCTAssertGreaterThan(S1Runtime.maxTokens(for: ""), 0)
    }

    // MARK: - Provider wiring

    /// The reason to have s1-mini at all is that it can't answer a question,
    /// which is also the reason squawk can't use it.
    func testS1IsNotOfferedForSquawk() {
        XCTAssertFalse(LLMProvider.s1.followsInstructions)
        XCTAssertFalse(LLMProvider.s1.takesCustomPrompt)
        XCTAssertNil(LLMProvider.s1.keychainAccount)
        for other in LLMProvider.allCases where other != .s1 {
            XCTAssertTrue(other.followsInstructions, "\(other)")
        }
    }

    func testMakingASquawkClientFromS1Fails() {
        switch makeLLMClient(provider: .s1, model: "") {
        case .success: XCTFail("s1-mini should not build a squawk client")
        case .failure(let error):
            XCTAssertTrue("\(error)".contains("clean"), "\(error)")
        }
    }

    private func context(tone: Tone) -> CleanupContext {
        CleanupContext(
            vocabulary: [],
            languages: [],
            category: StyleCategory(name: "Mail", symbol: "envelope", bundleIDs: [], tone: tone)
        )
    }
}
