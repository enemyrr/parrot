import XCTest
@testable import parrot

final class SpeechGateTests: XCTestCase {
    private let rate = 16_000

    /// Deterministic noise at a given level in dBFS (RMS).
    private func noise(seconds: Double, db: Float, seed: UInt64 = 1) -> [Float] {
        var state = seed
        let amplitude = pow(10, db / 20) * 3.0.squareRoot().float
        return (0..<Int(Double(rate) * seconds)).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit = Float(state >> 40) / Float(1 << 24) * 2 - 1
            return unit * amplitude
        }
    }

    /// A voice-like tone at a given level in dBFS (RMS).
    private func tone(seconds: Double, db: Float, hz: Float = 220) -> [Float] {
        let amplitude = pow(10, db / 20) * 2.0.squareRoot().float
        return (0..<Int(Double(rate) * seconds)).map { i in
            amplitude * sin(2 * .pi * hz * Float(i) / Float(rate))
        }
    }

    /// What the log showed for every phantom "Mm-hmm.": a half-second tap in
    /// a quiet room, peaking around −55 dBFS.
    func testATapInAQuietRoomIsNotSpeech() {
        let tap = noise(seconds: 0.4, db: -64) + noise(seconds: 0.05, db: -55, seed: 2) + noise(seconds: 0.1, db: -64, seed: 3)
        XCTAssertFalse(SpeechGate.evaluate(tap).hasSpeech)
    }

    func testSpeechInAQuietRoomIsSpeech() {
        let clip = noise(seconds: 0.3, db: -64) + tone(seconds: 0.6, db: -28) + noise(seconds: 0.3, db: -64, seed: 2)
        XCTAssertTrue(SpeechGate.evaluate(clip).hasSpeech)
    }

    /// A soft voice still clears the absolute floor and stands well out of a
    /// quiet room.
    func testQuietSpeechIsStillSpeech() {
        let clip = noise(seconds: 0.3, db: -66) + tone(seconds: 0.4, db: -46) + noise(seconds: 0.3, db: -66, seed: 2)
        XCTAssertTrue(SpeechGate.evaluate(clip).hasSpeech)
    }

    /// The hotkey's own click: loud, but a frame or two long.
    func testAKeyClickAloneIsNotSpeech() {
        let clip = noise(seconds: 0.3, db: -64) + tone(seconds: 0.04, db: -30, hz: 2000) + noise(seconds: 0.3, db: -64, seed: 2)
        XCTAssertFalse(SpeechGate.evaluate(clip).hasSpeech)
    }

    /// Steady loud noise — a fan, a café — passes the absolute floor but has
    /// no contrast with itself.
    func testSteadyLoudNoiseIsNotSpeech() {
        XCTAssertFalse(SpeechGate.evaluate(noise(seconds: 1.5, db: -38)).hasSpeech)
    }

    func testSpeechOverLoudNoiseIsSpeech() {
        let clip = noise(seconds: 0.4, db: -40) + tone(seconds: 0.6, db: -22) + noise(seconds: 0.4, db: -40, seed: 2)
        XCTAssertTrue(SpeechGate.evaluate(clip).hasSpeech)
    }

    func testTooShortToJudgeIsNotSpeech() {
        XCTAssertFalse(SpeechGate.evaluate([0.5, -0.5]).hasSpeech)
        XCTAssertFalse(SpeechGate.evaluate([]).hasSpeech)
    }
}

private extension Double {
    var float: Float { Float(self) }
}
