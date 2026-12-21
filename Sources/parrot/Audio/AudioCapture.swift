import Accelerate
import AVFoundation
import Foundation

/// Captures microphone audio while recording is active and returns a 16 kHz
/// mono Float32 buffer when stopped. Format-converts on the fly so callers
/// don't have to worry about the input device's native rate.
final class AudioCapture {
    enum CaptureError: Error {
        case engineStartFailed(Error)
        case converterCreationFailed
    }

    static let targetSampleRate: Double = 16_000
    /// Length of each slice `onSlices` reports, in seconds.
    static let sliceSeconds = 0.025
    private static let sliceLength = Int(targetSampleRate * sliceSeconds)

    /// Samples to keep room for between recordings — 30s at 16 kHz, ~1.9 MB.
    /// Long enough that a typical dictation never reallocates, small enough
    /// that a one-off five-minute hands-free session doesn't pin 19 MB for the
    /// rest of the daemon's life.
    static let baselineCapacity = Int(targetSampleRate) * 30

    static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: targetSampleRate,
        channels: 1,
        interleaved: false
    )!

    /// Built once and kept for the life of the daemon.
    ///
    /// Tearing it down between recordings to release the microphone was tried
    /// and reverted: a rebuilt engine reconfigures its input asynchronously, so
    /// the format read before `installTap` no longer matched the node's by the
    /// time the tap went on, and AVFoundation raises an *Objective-C exception*
    /// for that — which Swift cannot catch, so it killed the daemon outright.
    private let engine = AVAudioEngine()
    private var samples: [Float] = []
    private var isRecording = false
    private let lock = NSLock()

    /// Built on first use and kept for the life of the daemon — creating one
    /// per recording added startup latency to every hotkey press. Rebuilt only
    /// if the input device changes format under us.
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    /// Reused across tap callbacks; the tap is serialized, so one is enough.
    private var outBuffer: AVAudioPCMBuffer?

    /// Called for every audio buffer with the buffer's RMS level (0…~1).
    /// Invoked on an arbitrary thread; hop to main if you touch UI.
    var onLevel: ((Float) -> Void)?
    /// Called with each consecutive `sliceSeconds` of audio, for the overlay's
    /// waveform. Same thread rules as `onLevel`.
    var onSlices: (([AudioSlice]) -> Void)?
    /// Called with every converted chunk, for the take spool. Same thread
    /// rules as `onLevel`, and it must not block either.
    var onSamples: (([Float]) -> Void)?
    private let spectrum = Spectrum(sampleRate: targetSampleRate)
    /// Samples short of a full slice, carried into the next buffer so every
    /// slice covers the same length of time.
    private var sliceCarry: [Float] = []
    /// Samples the meter's level is measured over: ~85 ms, what the meter's
    /// room-floor tracking was tuned against. The tap delivers ~21 ms buffers
    /// so the mic starts sooner, and feeding the meter those directly made the
    /// floor chase the dips in steady background noise, which then flickered
    /// through the gate. Audio thread only.
    private static let levelWindow = Int(targetSampleRate * 4096 / 48_000)
    private var levelSumSquares: Float = 0
    private var levelCount = 0

    /// Called once per recording, on the audio thread, when the first buffer
    /// that isn't digital silence arrives, with the seconds since `start()`.
    /// Exact zeros don't count: a real room is never that quiet, and a device
    /// that is still coming up (or isn't delivering at all) sends exactly that.
    var onLive: ((TimeInterval) -> Void)?
    /// Delivery since `start()`, guarded by `lock`. For logging why a
    /// microphone never went live.
    private var startedAt: TimeInterval = 0
    private var bufferCount = 0
    private var firstBufferAfter: TimeInterval?
    private var isLive = false

    /// CoreAudio UID of the microphone to record from. Empty or nil means the
    /// system default. Read at `start()`, so changing it takes effect on the
    /// next recording rather than mid-utterance.
    var preferredDeviceUID: String?

    /// Buffers delivered since `start()`, and how long the first one took.
    var delivery: (buffers: Int, firstAfter: TimeInterval?) {
        lock.lock()
        defer { lock.unlock() }
        return (bufferCount, firstBufferAfter)
    }

    /// Snapshot of what's accumulated so far, without ending the recording.
    /// Exists for tests; `stop()` is what callers want.
    var captured: [Float] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    /// Begin recording. Idempotent — calling while already recording is a no-op.
    ///
    /// Synchronous on purpose. Opening the microphone off the caller's thread
    /// was tried and reverted twice over: it let the pill claim to be listening
    /// before any audio could arrive, so the front of short utterances was lost,
    /// and the queue hop needed to make it safe blocked the main thread on
    /// `stop()` — which got the hotkey's event tap disabled by the system for
    /// being slow, stranding recordings that could then never be ended.
    /// A started engine still isn't a live microphone: callers wait for
    /// `onLive` before claiming to listen.
    func start() throws {
        guard !isRecording else { return }

        lock.lock()
        samples.removeAll(keepingCapacity: true)
        samples.reserveCapacity(Self.baselineCapacity)
        startedAt = ProcessInfo.processInfo.systemUptime
        bufferCount = 0
        firstBufferAfter = nil
        isLive = false
        lock.unlock()
        sliceCarry.removeAll()
        spectrum.reset()
        levelSumSquares = 0
        levelCount = 0

        // Try the chosen microphone, then every other one, rather than giving
        // up on the first refusal.
        //
        // A device that is listed and looks healthy can still refuse to start:
        // Bluetooth headsets are the common case — AirPods return -10868
        // (format not supported) whenever the link is in the wrong mode, and
        // whether they are is not something that can be read ahead of time. The
        // only reliable test of a microphone is opening it, so an input parrot
        // cannot open is skipped in favour of one it can. Losing a dictation
        // because the headset that happened to be default was busy is the exact
        // failure this exists to prevent.
        var lastError: Error?
        for device in candidateDevices() {
            do {
                try startEngine(on: device)
                if device.uid != preferredDeviceUID, lastError != nil {
                    FileHandle.standardError.write(Data(
                        "recording from \(device.name) instead — the preferred input wouldn't open\n".utf8
                    ))
                }
                isRecording = true
                return
            } catch {
                lastError = error
                FileHandle.standardError.write(Data(
                    "could not open \(device.name): \(error)\n".utf8
                ))
            }
        }
        throw CaptureError.engineStartFailed(
            lastError ?? CaptureError.converterCreationFailed
        )
    }

    /// Does the slow, silent half of opening the microphone ahead of time.
    ///
    /// The first recording after launch paid for building the input unit,
    /// binding it to the device and initialising it, on top of the hardware
    /// actually powering up — and only the last of those has to wait for the
    /// key. None of this starts I/O, so the microphone isn't opened and the
    /// privacy indicator stays off. Safe to call again after a device change;
    /// a no-op while recording.
    func prewarm() {
        guard !isRecording else { return }
        let started = ProcessInfo.processInfo.systemUptime
        guard let device = candidateDevices().first else { return }
        let input = engine.inputNode
        if input.auAudioUnit.deviceID != device.deviceID {
            do {
                try input.auAudioUnit.setDeviceID(device.deviceID)
            } catch {
                return
            }
        }
        engine.prepare()
        FileHandle.standardError.write(Data(String(
            format: "mic prewarmed on %@ in %.0fms\n",
            device.name, (ProcessInfo.processInfo.systemUptime - started) * 1000
        ).utf8))
    }

    /// UID of the Mac's own microphone — the one input that is always attached
    /// and never negotiating a radio link.
    private static let builtInUID = "BuiltInMicrophoneDevice"

    /// The microphone to try, then the fallbacks, in the order worth trying:
    /// the configured one, the system default, the built-in, then the rest.
    ///
    /// The built-in is deliberately ahead of the remainder. What is left over
    /// is mostly Continuity and virtual devices — an iPhone on the other side
    /// of the room will happily open and record nothing useful, which is a
    /// worse outcome than the laptop microphone a foot from your mouth. No
    /// duplicates: a device that is both configured and default is one try.
    ///
    /// One walk of the HAL, not three: every device in it is several property
    /// reads, and this runs between the key going down and the mic opening.
    private func candidateDevices() -> [AudioInputDevice] {
        let all = AudioDevices.inputs()
        let preferred = preferredDeviceUID.flatMap { uid in all.first { $0.uid == uid } }
        let systemDefault = AudioDevices.systemDefaultInputID().flatMap { id in
            all.first { $0.deviceID == id }
        }
        var ordered: [AudioInputDevice] = []
        var seen = Set<String>()
        for device in [
            preferred,
            systemDefault,
            all.first { $0.uid == Self.builtInUID },
        ].compactMap({ $0 }) + all where seen.insert(device.uid).inserted {
            ordered.append(device)
        }
        return ordered
    }

    /// One attempt, on one device. Leaves nothing behind if it fails, so the
    /// next candidate starts from a clean engine.
    private func startEngine(on device: AudioInputDevice) throws {
        let input = engine.inputNode
        if input.auAudioUnit.deviceID != device.deviceID {
            try input.auAudioUnit.setDeviceID(device.deviceID)
        }
        let targetFormat = Self.targetFormat

        // Deliberately `format: nil` — "whatever this bus is actually running".
        //
        // Passing a format read a moment earlier is a crash waiting for a
        // device change: setting the device reconfigures the input
        // asynchronously, and a tap whose format no longer matches the node's
        // raises an Objective-C exception that no Swift `catch` can stop.
        // Asking the node for its own format cannot mismatch, so this whole
        // class of crash is gone. The converter is built from the first buffer.
        // ~21ms at 48 kHz rather than ~85ms: the first audio — and with it the
        // pill switching from "starting" to listening — arrives a buffer's
        // length sooner, and the meter moves in smaller steps.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.process(buffer: buffer, targetFormat: targetFormat)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            // Without the reset, a half-configured graph from the failed device
            // is what the next candidate inherits.
            engine.reset()
            throw error
        }
    }

    private func cachedConverter(for inputFormat: AVAudioFormat) throws -> AVAudioConverter {
        if let converter, let converterInputFormat, converterInputFormat == inputFormat {
            // Stale decoder state from the previous utterance would otherwise
            // bleed a few samples into the next one.
            converter.reset()
            return converter
        }
        guard let fresh = AVAudioConverter(from: inputFormat, to: Self.targetFormat) else {
            throw CaptureError.converterCreationFailed
        }
        converter = fresh
        converterInputFormat = inputFormat
        return fresh
    }

    /// Stop recording and return all captured samples (16 kHz mono Float32).
    @discardableResult
    func stop() -> [Float] {
        guard isRecording else { return [] }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        isRecording = false

        return drain()
    }

    /// Hand back everything captured and reset the buffer to its baseline.
    ///
    /// Deliberately *not* `removeAll(keepingCapacity:)`. The returned array
    /// still references the storage, so that would copy-on-write a fresh empty
    /// buffer at the same capacity — after a five-minute hands-free session the
    /// daemon would hold 19 MB of empty array for the rest of its life.
    func drain() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let captured = samples
        samples = []
        samples.reserveCapacity(Self.baselineCapacity)
        return captured
    }

    /// The tap's entry point: resolve the converter from the format the buffer
    /// actually arrived in, then convert. Cached across callbacks and rebuilt
    /// only when the device changes format under us.
    ///
    /// Runs on the audio thread, which is also the only thread that touches the
    /// converter cache — the tap is serialized and no tap is installed while
    /// `performStart` runs, so there is no second writer.
    private func process(buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat) {
        guard let converter = try? cachedConverter(for: buffer.format) else { return }
        process(buffer: buffer, converter: converter, targetFormat: targetFormat)
    }

    /// Internal rather than private so tests can drive the conversion path
    /// with a synthesized buffer — it needs no microphone, and it's where the
    /// reused output buffer and cached converter would go wrong.
    func process(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) {
        // Output buffer capacity scales with sample-rate ratio.
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64

        // Reuse across callbacks; only reallocate if the input grows. The tap
        // is serialized, so there's no second writer to race with.
        let outBuffer: AVAudioPCMBuffer
        if let existing = self.outBuffer, existing.frameCapacity >= outCapacity {
            outBuffer = existing
        } else {
            guard let fresh = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: outCapacity
            ) else { return }
            self.outBuffer = fresh
            outBuffer = fresh
        }
        outBuffer.frameLength = 0

        var consumed = false
        let inputBlock: AVAudioConverterInputBlock = { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }

        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error, withInputFrom: inputBlock)
        guard status != .error, let channelData = outBuffer.floatChannelData else { return }

        let count = Int(outBuffer.frameLength)
        guard count > 0 else { return }
        let chunk = UnsafeBufferPointer(start: channelData[0], count: count)

        let level = rms(chunk)
        let now = ProcessInfo.processInfo.systemUptime

        // Append straight from the pointer — the intermediate `Array(...)` copy
        // this used to make was pure overhead on every audio callback.
        lock.lock()
        samples.append(contentsOf: chunk)
        let elapsed = now - startedAt
        bufferCount += 1
        if firstBufferAfter == nil { firstBufferAfter = elapsed }
        let wentLive = !isLive && level > 0
        if wentLive { isLive = true }
        lock.unlock()

        onSamples?(Array(chunk))
        // Before the level and slices, so the pill switches to recording
        // ahead of the first bars it draws.
        if wentLive { onLive?(elapsed) }
        if onLevel != nil {
            var sumSquares: Float = 0
            vDSP_svesq(chunk.baseAddress!, 1, &sumSquares, vDSP_Length(count))
            levelSumSquares += sumSquares
            levelCount += count
            if levelCount >= Self.levelWindow {
                onLevel?((levelSumSquares / Float(levelCount)).squareRoot())
                levelSumSquares = 0
                levelCount = 0
            }
        }
        if let onSlices {
            sliceCarry.append(contentsOf: chunk)
            var slices: [AudioSlice] = []
            var start = 0
            while sliceCarry.count - start >= Self.sliceLength {
                let slice = sliceCarry[start..<start + Self.sliceLength]
                slices.append(AudioSlice(
                    rms: slice.withUnsafeBufferPointer { rms($0) },
                    bands: spectrum.bands(after: slice)
                ))
                start += Self.sliceLength
            }
            sliceCarry.removeFirst(start)
            if !slices.isEmpty { onSlices(slices) }
        }
    }
}

// MARK: - WAV writer

enum WAVWriter {
    /// Write Float32 mono samples as 16-bit PCM WAV to `path`.
    static func write(samples: [Float], sampleRate: Int, to path: String) throws {
        try data(samples: samples, sampleRate: sampleRate)
            .write(to: URL(fileURLWithPath: path))
    }

    /// The same bytes without touching the disk — what an upload wants, and
    /// what `--dump-wav` writes out.
    static func data(samples: [Float], sampleRate: Int) -> Data {
        let bytesPerSample = 2
        let dataSize = samples.count * bytesPerSample

        var data = Data(capacity: 44 + dataSize)
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(uint32LE(36 + UInt32(dataSize)))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        data.append(uint32LE(16))                       // fmt chunk size
        data.append(uint16LE(1))                        // PCM
        data.append(uint16LE(1))                        // mono
        data.append(uint32LE(UInt32(sampleRate)))
        data.append(uint32LE(UInt32(sampleRate * bytesPerSample)))
        data.append(uint16LE(UInt16(bytesPerSample)))   // block align
        data.append(uint16LE(16))                       // bits per sample
        data.append(contentsOf: Array("data".utf8))
        data.append(uint32LE(UInt32(dataSize)))

        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            let i = Int16(clamped * 32767.0)
            data.append(uint16LE(UInt16(bitPattern: i)))
        }

        return data
    }

    private static func uint32LE(_ v: UInt32) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 4)
    }
    private static func uint16LE(_ v: UInt16) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 2)
    }
}

/// Root-mean-square level of a sample block.
///
/// vDSP rather than a scalar loop: this runs over the *whole* capture when a
/// recording ends, and a five-minute hands-free session is 4.8M samples —
/// enough of a scalar loop to be felt as a hitch on the main thread at exactly
/// the moment the user is waiting for their text.
func rms(_ samples: UnsafeBufferPointer<Float>) -> Float {
    guard let base = samples.baseAddress, samples.count > 0 else { return 0 }
    var result: Float = 0
    vDSP_rmsqv(base, 1, &result, vDSP_Length(samples.count))
    return result
}

func computeRMS(_ samples: [Float]) -> Float {
    samples.withUnsafeBufferPointer { rms($0) }
}
