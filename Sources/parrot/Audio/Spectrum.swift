import Accelerate

/// One `AudioCapture.sliceSeconds` of audio, as the overlay draws it.
struct AudioSlice: Sendable {
    let rms: Float
    /// Level per frequency band in dB, low to high. See `Spectrum`.
    let bands: [Float]
}

/// Band levels of the latest 32ms of audio, for the overlay's waveform.
///
/// Bands are log-spaced from 150 Hz to 7 kHz, so vowels and consonants land
/// in different places and the bars move with the voice.
final class Spectrum {
    static let bandCount = 48
    private static let size = 512
    private static let lowHz = 150.0
    private static let highHz = 7000.0

    private let fft = vDSP.FFT(log2n: 9, radix: .radix2, ofType: DSPSplitComplex.self)!
    private let window = vDSP.window(
        ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false
    )
    private let ranges: [Range<Int>]
    private var history: [Float] = []

    init(sampleRate: Double) {
        let binHz = sampleRate / Double(Self.size)
        ranges = (0..<Self.bandCount).map { band in
            let edge = { (b: Int) in Self.lowHz * pow(Self.highHz / Self.lowHz, Double(b) / Double(Self.bandCount)) }
            let start = Int(edge(band) / binHz)
            return start..<max(start + 1, Int(edge(band + 1) / binHz))
        }
    }

    func reset() {
        history.removeAll(keepingCapacity: true)
    }

    /// Adds `samples` and returns the band levels of the newest window.
    func bands(after samples: ArraySlice<Float>) -> [Float] {
        history.append(contentsOf: samples)
        if history.count > Self.size { history.removeFirst(history.count - Self.size) }
        guard history.count == Self.size else { return Array(repeating: -120, count: Self.bandCount) }

        let windowed = vDSP.multiply(history, window)
        var real = [Float](repeating: 0, count: Self.size / 2)
        var imag = [Float](repeating: 0, count: Self.size / 2)
        var power = [Float](repeating: 0, count: Self.size / 2)
        real.withUnsafeMutableBufferPointer { realPointer in
            imag.withUnsafeMutableBufferPointer { imagPointer in
                var split = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imagPointer.baseAddress!)
                windowed.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(Self.size / 2))
                }
                fft.forward(input: split, output: &split)
                vDSP.squareMagnitudes(split, result: &power)
            }
        }
        // +3 dB per octave, so consonants register beside the louder vowels.
        let octaves = Float(log2(Self.highHz / Self.lowHz))
        return ranges.enumerated().map { band, range in
            let mean = power[range].reduce(0, +) / Float(range.count)
            return 10 * log10(mean + 1e-12) + 3 * octaves * Float(band) / Float(Self.bandCount)
        }
    }
}
