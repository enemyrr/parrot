import AppKit
import ArgumentParser
import Foundation

/// Live overlay preview driven by the real microphone.
///
/// The visualiser is hard to judge against synthetic audio — you need to see
/// how it responds to your own cadence, plosives and pauses. This opens the
/// pill, feeds it real levels, and lets you flip between states in place.
struct OverlayPreview: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "overlay-preview",
        abstract: "Preview the recording overlay against your live microphone.",
        discussion: """
            Press +/- to trim sensitivity, l for the hands-free lock, r to go \
            back to recording, t to preview transcribing, s for the mic \
            starting, m for loading the model, n / e / f for the notices, \
            a to cycle the appearance, q to quit.
            """
    )

    @Option(name: .long, help: "Meter sensitivity to start on (0.25–3.0).")
    var sensitivity: Double?

    @Flag(name: .long, help: "Feed a synthetic speech-like signal instead of the microphone.")
    var demo = false

    func run() throws {
        // Start from the user's own settings unless overridden, so what you see
        // here is what the daemon will actually do.
        let stored = SettingsStore.current()
        let startSensitivity = sensitivity ?? stored.overlay.sensitivity

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let capture = AudioCapture()
        capture.preferredDeviceUID = stored.audio.inputDeviceUID
        let overlay = MainActor.assumeIsolated {
            RecordingOverlay(sensitivity: startSensitivity, onAction: { action in
                print("→ \(action) clicked")
            })
        }
        MainActor.assumeIsolated { overlay.setHotkey(stored.hotkey) }
        capture.onLevel = { level in overlay.pushLevel(level) }
        capture.onSlices = { slices in overlay.pushSlices(slices) }

        if demo {
            MainActor.assumeIsolated { Self.startDemo(overlay) }
        } else {
            do {
                try capture.start()
            } catch {
                FileHandle.standardError.write(Data("Could not start audio capture: \(error)\n".utf8))
                throw ExitCode(1)
            }
        }

        MainActor.assumeIsolated { overlay.show(.recording) }
        print(Self.banner(startSensitivity, demo: demo))

        var appearance = 0

        readKeys { key in
            MainActor.assumeIsolated {
                switch key {
                case "l": overlay.show(.latched); print("→ latched")
                case "r": overlay.setStatus(nil); overlay.show(.recording); print("→ recording")
                case "t": overlay.show(.transcribing); print("→ transcribing")
                case "s": overlay.show(.starting); print("→ starting")
                case "m": overlay.setStatus("Loading model…"); overlay.show(.recording); print("→ loading model")
                case "n": overlay.show(.notice("Model not ready — downloading 42%", isError: false)); print("→ notice")
                case "e": overlay.show(.notice("Microphone unavailable", isError: true)); print("→ mic error")
                case "f": overlay.show(.notice("Couldn't transcribe", isError: true)); print("→ transcribe error")
                case "a":
                    appearance = (appearance + 1) % Self.appearances.count
                    let (name, label) = Self.appearances[appearance]
                    overlay.setAppearance(name)
                    print("→ appearance \(label)")
                case "d":
                    Self.toggleReadout(overlay)
                case "+", "=", "-", "_":
                    let step = (key == "+" || key == "=") ? 0.1 : -0.1
                    overlay.setSensitivity(overlay.sensitivity + step)
                    print(String(format: "→ sensitivity %.2f", overlay.sensitivity))
                case "q", "\u{03}", "\u{04}":
                    overlay.hide()
                    capture.stop()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSApp.terminate(nil) }
                default: break
                }
            }
        }

        app.run()
    }

    private static var readoutTimer: Timer?
    private static let appearances: [(NSAppearance.Name?, String)] = [
        (nil, "system"), (.aqua, "light"), (.darkAqua, "dark"),
    ]
    private static var demoTimer: Timer?
    /// Seconds of demo audio played, and how far of it has been sliced.
    private static var demoElapsed = 0.0
    private static var demoSliced = 0.0

    /// Delivers a synthetic voice the way `AudioCapture` would: a level and a
    /// run of slices every ~85ms tap.
    @MainActor
    private static func startDemo(_ overlay: RecordingOverlay) {
        let tap = 0.085
        let timer = Timer(timeInterval: tap, repeats: true) { _ in
            demoElapsed += tap
            var slices: [AudioSlice] = []
            while demoSliced + AudioCapture.sliceSeconds <= demoElapsed {
                slices.append(AudioSlice(
                    rms: Float(pow(10, demoDb(at: demoSliced) / 20)),
                    bands: demoBands(at: demoSliced)
                ))
                demoSliced += AudioCapture.sliceSeconds
            }
            let power = slices.reduce(0) { $0 + $1.rms * $1.rms } / Float(max(1, slices.count))
            overlay.pushLevel(sqrt(power))
            overlay.pushSlices(slices)
        }
        RunLoop.main.add(timer, forMode: .common)
        demoTimer = timer
    }

    /// Three drifting formant peaks over a noise floor, in dB per band.
    private static func demoBands(at t: Double) -> [Float] {
        let formants = [
            8 + 5 * sin(t * 2.3), 22 + 7 * sin(t * 1.4 + 1), 36 + 4 * sin(t * 3.1 + 2),
        ]
        return (0..<Spectrum.bandCount).map { band in
            let peak = formants.map { exp(-pow((Double(band) - $0) / 3, 2)) }.max() ?? 0
            return Float(-40 + 30 * peak + Double.random(in: -3...3))
        }
    }

    /// Speech-shaped level in dBFS: 3s phrases of 0.6s words, three syllables
    /// each, peaking near -16dB over a -52dB room, with a 1s pause between.
    private static func demoDb(at t: Double) -> Double {
        let room = -52 + Double.random(in: -2...2)
        let word = t.truncatingRemainder(dividingBy: 0.6)
        guard t.truncatingRemainder(dividingBy: 4) < 3, word < 0.48 else { return room }
        // Stable pseudo-random loudness per word and per syllable.
        let wordStress = 0.55 + 0.45 * abs(sin((t / 0.6).rounded(.down) * 12.9898))
        let syllableStress = 0.7 + 0.3 * abs(sin((t / 0.16).rounded(.down) * 78.233))
        let syllable = pow(abs(sin(.pi * word / 0.16)), 1.2)
        return max(room, -50 + 34 * wordStress * syllableStress * syllable + Double.random(in: -2...2))
    }

    /// Prints what the meter is actually seeing — input level, the room floor
    /// it has learned, and the resulting bar height. Beats guessing at whether
    /// "too sensitive" means the floor or the curve.
    @MainActor
    private static func toggleReadout(_ overlay: RecordingOverlay) {
        if let timer = readoutTimer {
            timer.invalidate()
            readoutTimer = nil
            print("→ levels off")
            return
        }
        print("→ levels on   in / room-floor / gate → meter")
        let timer = Timer(timeInterval: 0.15, repeats: true) { _ in
            MainActor.assumeIsolated {
                let r = overlay.readout
                let filled = Int((r.level * 20).rounded())
                let bar = String(repeating: "█", count: filled)
                    + String(repeating: "·", count: 20 - filled)
                print(String(
                    format: "%6.1f dB  room %6.1f  gate %6.1f  %@ %.2f",
                    r.db, r.noiseFloor, r.floor, bar, r.level
                ))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        readoutTimer = timer
    }

    private static func banner(_ sensitivity: Double, demo: Bool) -> String {
        """
        \(demo ? "Playing a synthetic voice." : "Listening — talk at it.") \
        Sensitivity \(String(format: "%.2f", sensitivity)).
          r recording   l latched   t transcribing
          s mic starting   m loading model
          n model notice   e mic error   f transcribe error
          click Stop / Cancel / Close to see them fire
          a appearance (system / light / dark)
          + / -  sensitivity (higher picks up quieter speech)
          d live level readout
          q quit
        """
    }

    /// Raw-mode stdin so single keypresses arrive without a newline.
    private func readKeys(_ handler: @escaping (Character) -> Void) {
        var raw = termios()
        tcgetattr(STDIN_FILENO, &raw)
        var mode = raw
        mode.c_lflag &= ~UInt(ECHO | ICANON)
        tcsetattr(STDIN_FILENO, TCSANOW, &mode)
        let restore = raw
        atexit_b { var r = restore; tcsetattr(STDIN_FILENO, TCSANOW, &r) }

        FileHandle.standardInput.readabilityHandler = { handle in
            let data = handle.availableData
            // EOF (stdin closed or /dev/null) — otherwise this spins on empties.
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            for character in text {
                DispatchQueue.main.async { handler(character) }
            }
        }
    }
}
