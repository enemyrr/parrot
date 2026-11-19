import FluidAudio
import XCTest

@testable import parrot

final class ParakeetTranscriberTests: XCTestCase {
    private let model = TranscriptionModel(
        id: "parakeet-test",
        displayName: "Parakeet (test)",
        engine: .parakeet,
        engineModelID: "parakeet-tdt-0.6b-v3",
        sizeMB: 0,
        languages: ["multi"],
        recommended: false
    )

    /// Counts loads and takes long enough that callers overlap it.
    private actor FakeLoader {
        var calls = 0
        var failNext = false

        func load() async throws -> (AsrManager, Int) {
            calls += 1
            try await Task.sleep(nanoseconds: 100_000_000)
            if failNext {
                failNext = false
                throw TranscriberError.notLoaded
            }
            return (AsrManager(config: ASRConfig()), 2)
        }

        func failOnce() { failNext = true }
    }

    private func transcriber(_ loader: FakeLoader) -> ParakeetTranscriber {
        ParakeetTranscriber(model: model, load: { _, _ in try await loader.load() })
    }

    func testConcurrentWarmUpsShareOneLoad() async throws {
        let loader = FakeLoader()
        let transcriber = transcriber(loader)
        async let first: Void = transcriber.warmUp()
        async let second: Void = transcriber.warmUp()
        _ = try await (first, second)
        try await transcriber.warmUp()
        let calls = await loader.calls
        XCTAssertEqual(calls, 1)
    }

    func testAFailedLoadIsRetriedOnTheNextCall() async throws {
        let loader = FakeLoader()
        await loader.failOnce()
        let transcriber = transcriber(loader)
        do {
            try await transcriber.warmUp()
            XCTFail("expected the first load to fail")
        } catch {}
        try await transcriber.warmUp()
        let calls = await loader.calls
        XCTAssertEqual(calls, 2)
    }

    func testPadsShortAudioWithTrailingSilenceToTheMinimum() {
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: 16_000)
        let short: [Float] = [0.1, -0.2, 0.3]
        let padded = ParakeetTranscriber.padded(short)
        XCTAssertEqual(padded.count, minimum)
        XCTAssertEqual(Array(padded.prefix(3)), short)
        XCTAssertTrue(padded.dropFirst(3).allSatisfy { $0 == 0 })
    }

    func testLeavesLongEnoughAudioAlone() {
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: 16_000)
        let audio = [Float](repeating: 0.1, count: minimum)
        XCTAssertEqual(ParakeetTranscriber.padded(audio), audio)
    }
}
