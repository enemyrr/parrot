import Accelerate
import Foundation

/// Decides whether a recording has anyone speaking in it before it goes to
/// the transcriber.
///
/// Parakeet emits nothing for true digital silence, but not for a quiet room:
/// a tap of the hotkey records half a second of room tone, and the decoder
/// regularly hears a filler in it — "Mm-hmm.", "Uh", "Yeah." — which then got
/// typed into whatever was in front. Measured on a MacBook mic, those taps
/// peaked around −55 dBFS over a −65 dBFS room; speech at a normal distance
/// peaks between −35 and −15.
///
/// Two conditions, both on 25 ms frames, and both have to hold for long
/// enough to be a voice rather than the key's own click:
/// - loud in absolute terms, so a near-silent room can't pass on contrast
///   alone, and
/// - well above the recording's own quiet frames, so a noisy room can't pass
///   on loudness alone.
enum SpeechGate {
    static let frameSeconds = 0.025
    /// Below this nothing counts as speech, however quiet the room.
    static let absoluteFloorDb: Float = -50
    /// How far above the recording's quiet frames a frame must be.
    static let contrastDb: Float = 12
    /// Frames that must clear both — 100 ms. A keyboard click is one or two.
    static let minimumFrames = 4

    struct Verdict: Equatable {
        let hasSpeech: Bool
        let peakDb: Float
        let floorDb: Float
        let voicedFrames: Int
    }

    static func evaluate(_ samples: [Float], sampleRate: Double = AudioCapture.targetSampleRate) -> Verdict {
        let frame = max(1, Int(sampleRate * frameSeconds))
        guard samples.count >= frame else {
            return Verdict(hasSpeech: false, peakDb: -120, floorDb: -120, voicedFrames: 0)
        }
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / frame)
        samples.withUnsafeBufferPointer { buffer in
            var start = 0
            while start + frame <= buffer.count {
                var rms: Float = 0
                vDSP_rmsqv(buffer.baseAddress! + start, 1, &rms, vDSP_Length(frame))
                levels.append(20 * log10(max(rms, 1e-7)))
                start += frame
            }
        }
        let sorted = levels.sorted()
        // The quiet end of this recording: its 10th percentile, which is room
        // tone in anything long enough to have a pause in it.
        let floor = sorted[sorted.count / 10]
        let peak = sorted[sorted.count - 1]
        let threshold = max(absoluteFloorDb, floor + contrastDb)
        let voiced = levels.reduce(0) { $0 + ($1 >= threshold ? 1 : 0) }
        return Verdict(hasSpeech: voiced >= minimumFrames, peakDb: peak, floorDb: floor, voicedFrames: voiced)
    }
}
