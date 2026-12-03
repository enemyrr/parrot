import AppKit
import SwiftUI

/// Borderless, non-activating panel in the upper middle of the active screen.
/// Driven by the daemon's hotkey + transcription lifecycle.
@MainActor
final class RecordingOverlay {
    enum State: Equatable {
        case hidden
        /// The mic is opening but no audio has arrived yet. Dotted baseline,
        /// so the pill never claims to be listening before it is.
        case starting
        case recording
        /// Hands-free — same waveform, plus a lock so it's unmistakable.
        case latched
        case transcribing
        /// A message in the strip instead of the label, over the baseline.
        case notice(String, isError: Bool)

        /// Whether the waveform draws the mic.
        var isLive: Bool { self == .recording || self == .latched }
    }

    /// The strip's buttons, each mirroring a key.
    enum Action {
        /// Ends the recording, like the hotkey.
        case stop
        /// Discards the recording, like Escape.
        case cancel
        /// Dismisses the transcribing pill. The transcript still lands.
        case close
    }

    /// Room around the pill for its shadow.
    private static let pillInset: CGFloat = 24
    private static let panelSize = NSSize(
        width: OverlayPill.size.width + 2 * pillInset,
        height: OverlayPill.size.height + 2 * pillInset
    )

    private var window: NSPanel?
    private let model = OverlayModel()
    private let onAction: (Action) -> Void
    /// Bumped by every show() and hide(). The deferred closures both paths
    /// schedule — the one-tick state set on appear, the grace-period orderOut
    /// on exit — only act if they are still the newest thing that happened.
    /// The old guard (`state == .hidden`) let a rapid show/hide interleaving
    /// strand the panel: visible with hidden content, or out with live state.
    private var generation = 0

    init(sensitivity: Double = 1, onAction: @escaping (Action) -> Void = { _ in }) {
        model.sensitivity = Float(sensitivity)
        self.onAction = onAction
    }

    /// Replaces the strip's label while recording or transcribing, e.g.
    /// "Loading model…". Nil restores it.
    func setStatus(_ text: String?) {
        model.status = text
    }

    /// Shows a notice for a couple of seconds, then hides. A show() in the
    /// meantime wins.
    func showNotice(_ text: String, isError: Bool = true, for seconds: TimeInterval = 2) {
        show(.notice(text, isError: isError))
        let expected = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == expected else { return }
            self.hide()
        }
    }

    /// Labels the Stop keycap.
    func setHotkey(_ hotkey: Hotkey) {
        model.hotkeyLabel = hotkey == .fn ? "fn" : hotkey.displayLabel
    }

    /// Pins the pill to light or dark. `nil` follows the system.
    func setAppearance(_ name: NSAppearance.Name?) {
        ensureWindow()
        window?.appearance = name.flatMap(NSAppearance.init(named:))
    }

    /// Live sensitivity trim — used by the preview to dial in against a real mic.
    func setSensitivity(_ value: Double) {
        model.sensitivity = Float(min(3, max(0.25, value)))
    }

    var sensitivity: Double { Double(model.sensitivity) }

    /// Current meter internals: input, learned room floor, gate and output.
    var readout: (db: Float, noiseFloor: Float, floor: Float, level: Float) {
        (model.lastDb, model.noiseFloorDb, model.floorDb, model.level)
    }

    /// One line for the log after a recording: where the meter thinks the
    /// room is, where it gated, and how loud the loudest moment was. What a
    /// "too sensitive" or "too dead" report needs to be tuned from.
    var meterSummary: String {
        String(
            format: "meter: room %.1f dB · gate %.1f dB · peak %.1f dB",
            model.noiseFloorDb, model.floorDb, model.peakDb
        )
    }

    func show(_ state: State) {
        ensureWindow()
        generation += 1
        // Everything but the transcribing blobs and the lock over a live
        // recording starts from a clean baseline.
        if state != .transcribing, state != .latched {
            model.reset()
        }
        model.isRetired = false
        guard let window else { return }
        model.startTicking(on: window.contentView)
        // Position on every show, not just on appear. A pill re-shown inside
        // the previous hide's grace period kept its old frame — after a screen
        // or Space change, that could be a frame nowhere near where the user
        // is looking, with nothing to ever correct it while the churn lasted.
        position(window)
        if !window.isVisible {
            window.orderFrontRegardless()
            // The off-screen layout draws `lastVisible`, so point it at the
            // incoming state before that first pass.
            model.lastVisible = state
            // Defer the state change so SwiftUI lays out in the .hidden style
            // first, then animates to the visible style on the next runloop tick.
            let expected = generation
            DispatchQueue.main.async { [weak self, model] in
                guard let self, self.generation == expected else { return }
                model.state = state
            }
        } else {
            model.state = state
        }
    }

    func hide() {
        generation += 1
        let expected = generation
        model.state = .hidden
        // Let the fade-out play out before yanking the window — otherwise it
        // just pops away.
        let window = self.window
        DispatchQueue.main.asyncAfter(deadline: .now() + OverlayPill.exitDuration) { [weak self, model] in
            // A show() during the grace period wins — don't yank its window.
            guard let self, self.generation == expected else { return }
            window?.orderOut(nil)
            model.stopTicking()
            // Tear the content down, not just the window, so nothing keeps
            // redrawing in an ordered-out window for the rest of the daemon's
            // life. That reads to the Mac as an app that is permanently busy.
            model.isRetired = true
        }
    }

    /// Push a new audio level (0…~1). Safe to call from any thread.
    nonisolated func pushLevel(_ level: Float) {
        Task { @MainActor in
            self.model.pushLevel(level)
        }
    }

    /// Push each `AudioCapture.sliceSeconds` of audio, oldest first. Safe to
    /// call from any thread.
    nonisolated func pushSlices(_ slices: [AudioSlice]) {
        Task { @MainActor in
            self.model.pushSlices(slices)
        }
    }

    private func ensureWindow() {
        if window != nil { return }
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The pill draws its own shadow; AppKit's would be derived from the
        // (mostly empty) panel and goes stale as the content animates.
        panel.hasShadow = false
        // Takes clicks, for the strip's buttons. A borderless non-activating
        // panel never becomes key, so the app being dictated into keeps focus.
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false

        let host = FirstClickHostingView(rootView: OverlayPill(model: model, onAction: { [weak self] in
            self?.onAction($0)
        }))
        host.frame = panel.contentView?.bounds ?? .zero
        host.autoresizingMask = [.width, .height]
        panel.contentView = host

        window = panel
    }

    /// Centered horizontally, with the pill's top edge a fifth of the way down,
    /// on the screen under the pointer. `NSScreen.main` follows the key window,
    /// and this daemon has none.
    private func position(_ window: NSPanel) {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        else { return }
        let visible = screen.visibleFrame
        let size = window.frame.size
        let pillTop = visible.maxY - visible.height * 0.19
        window.setFrameOrigin(NSPoint(
            x: visible.midX - size.width / 2,
            y: pillTop + Self.pillInset - size.height
        ))
    }
}

/// Observable state for the SwiftUI pill.
///
/// The visuals run off a display-synced tick rather than the audio callback: taps
/// arrive every ~85ms (4096 frames), which is both too slow and too jittery to
/// animate against. `pushLevel` only parks the newest reading and
/// `pushSlices` queues bars; the tick eases both.
@MainActor
final class OverlayModel: ObservableObject {
    /// Columns in onboarding's scrolling `MicMeter`, ~1s of speech at
    /// `columnsPerSecond`.
    static let columns = 14
    private static let columnsPerSecond: Double = 15
    /// The waveform's bars. They stay put; the levels move through them.
    static let barCount = 96
    /// Room tone varies hugely by mic and room — a measured MacBook mic in a
    /// quiet room still sits near -42 dBFS, well above any fixed floor worth
    /// picking. So the floor tracks the room instead of being guessed, and the
    /// meter spans a fixed dynamic range above it.
    private static let baseMarginDb: Float = 11
    /// Only samples within this much of the floor count as room tone and are
    /// allowed to raise it. Anything louder is treated as signal.
    private static let roomBandDb: Float = 6
    /// Where the top of the meter sits, in absolute dBFS.
    ///
    /// Anchored to the voice rather than to the floor: how loud you talk
    /// doesn't depend on how quiet the room is (measured peaks land near
    /// -18dB either way). Deriving the ceiling from the floor instead meant
    /// the quieter the room, the more the meter pinned — in a near-silent one
    /// it sat at full scale through most of a sentence, which carries no
    /// information above the pin.
    private static let speechCeilingDb: Float = -17
    /// Floor in a room loud enough that the gate has been capped, where the
    /// absolute ceiling would otherwise sit too close to the gate.
    private static let minRangeDb: Float = 16
    /// Hard ceiling on the gate, independent of the learned floor.
    ///
    /// The floor + margin rule alone only holds in a quiet room. In a noisier
    /// one the floor rises, and with it the gate — measured speech sits at a
    /// median of -29dB, so a room floor of -35 would push the gate above half
    /// of normal speech and the meter would sit dead while you talked. Capping
    /// it here means a loud room costs you some noise on screen rather than
    /// costing you the signal entirely.
    private static let maxGateDb: Float = -30
    /// Starts above a typical room so the fast-falling follower converges down
    /// onto it in well under a second. Seeding it low instead meant crawling up
    /// at the slow rate, with a second of room noise on screen while it did.
    private static let initialFloorDb: Float = -30
    /// Shapes the gate → ceiling response. >1 compresses the quiet end.
    private static let responseCurve: Float = 1.5
    /// Below this, snap to true zero. The waveform has to lie flat when you
    /// stop talking or you can't tell speech from silence.
    private static let gate: Float = 0.02

    @Published var state: RecordingOverlay.State = .hidden {
        didSet { if state != .hidden { lastVisible = state } }
    }
    /// What the pill keeps drawing on its way out. `state` flips to `.hidden`
    /// the instant the exit starts, so switching content on it would swap the
    /// transcribing pill back to recording for the length of the exit.
    var lastVisible: RecordingOverlay.State = .recording
    /// Off screen and done animating — the pill draws nothing at all. Distinct
    /// from `.hidden`, which is still mid-exit and has to keep drawing.
    @Published var isRetired = true
    /// Oldest sample first, for `MicMeter`. The pill draws from `level`.
    @Published private(set) var history: [Float] = Array(repeating: 0, count: columns)
    @Published private(set) var level: Float = 0
    /// The newest slice's spectrum across the bars, scaled by its loudness.
    private var bars: [Float] = Array(repeating: 0, count: barCount)
    /// What each bar draws: `bars`, eased every frame. The bars never move
    /// sideways; the voice moves through them.
    @Published private(set) var shown: [Float] = Array(repeating: 0, count: barCount)
    /// How far the waveform has eased from live speech into the transcribing
    /// blobs, 0…1.
    @Published private(set) var busy: Float = 0
    /// Seconds of ticking. Times the transcribing blobs.
    @Published private(set) var clock: Double = 0
    /// What the Stop keycap shows.
    @Published var hotkeyLabel = "fn"
    /// Overrides the strip's label. See `RecordingOverlay.setStatus`.
    @Published var status: String?

    /// 1.0 is the default. Higher drops the noise floor, so quieter mics and
    /// softer voices still fill the meter.
    var sensitivity: Float = 1

    private var raw: Float = 0
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var lastTick: CFTimeInterval?
    private var columnClock: Double = 0
    /// Slices waiting to be drawn. A tap delivers several at once; releasing
    /// them one per `sliceSeconds` keeps the waveform from changing in jumps.
    private var pending: [[Float]] = []
    private var sliceClock: Double = 0

    func pushLevel(_ rms: Float) {
        // dBFS against a floor that follows the room. The old
        // `sqrt(rms) * 3.4` reached full scale at RMS 0.086 — room tone alone
        // showed ~30% and any speech pinned every bar, hence the hair trigger.
        let db = 20 * log10(max(rms, 1e-7))

        // Falls fast onto quiet passages. Rising is gated to samples already
        // near the floor: anything well above it is speech, and speech must not
        // be allowed to move the floor at all. Measured, 15s of continuous
        // talking lifted it 3.5dB — the meter got steadily less responsive the
        // longer you spoke, which a 300s hands-free session would make severe.
        // Deliberately survives `reset()`: it's a property of the room, not of
        // one utterance, and push-to-talk clips are too short to re-learn it.
        lastDb = db
        peakDb = max(peakDb, db)
        if db < noiseFloorDb {
            noiseFloorDb += (db - noiseFloorDb) * 0.25
        } else if db < noiseFloorDb + Self.roomBandDb {
            noiseFloorDb += (db - noiseFloorDb) * 0.01
        }

        floorDb = min(
            noiseFloorDb + Self.baseMarginDb / max(0.25, sensitivity),
            Self.maxGateDb
        )
        raw = normalise(db)
    }

    /// Maps each slice's loudness through the same gate and curve as
    /// `pushLevel`, and its spectrum to a shape across the bars.
    func pushSlices(_ slices: [AudioSlice]) {
        guard lastVisible.isLive else { return }
        pending += slices.map { slice in
            let level = normalise(20 * log10(max(slice.rms, 1e-7)))
            guard level > 0, let peak = slice.bands.max() else { return Array(repeating: 0, count: Self.barCount) }
            // The loudest band reaches the slice's level; bands 30 dB under it
            // fall flat.
            let shape = slice.bands.map { pow(min(1, max(0, ($0 - peak + 30) / 30)), 1.5) }
            return (0..<Self.barCount).map { i in
                let position = Float(i) / Float(Self.barCount - 1) * Float(shape.count - 1)
                let low = Int(position), high = min(low + 1, shape.count - 1)
                let t = position - Float(low)
                return level * (shape[low] * (1 - t) + shape[high] * t)
            }
        }
    }

    private func normalise(_ db: Float) -> Float {
        let ceiling = max(floorDb + Self.minRangeDb, Self.speechCeilingDb)
        let normalised = min(1, max(0, (db - floorDb) / (ceiling - floorDb)))
        // Curved rather than linear. The gap between room noise and speech is
        // wider than the gap in dB suggests, and a linear map gave a fan or a
        // chair creak a bar you could read across the room. The exponent leaves
        // the top of the range nearly untouched (0.8 → 0.72) and flattens the
        // bottom (0.1 → 0.03), so only the meter's noise end loses travel.
        let curved = pow(normalised, Self.responseCurve)
        return curved < Self.gate ? 0 : curved
    }

    /// Live meter internals, for `overlay-preview --debug-levels`.
    private(set) var lastDb: Float = -120
    /// Loudest reading since the last reset.
    private(set) var peakDb: Float = -120
    private(set) var noiseFloorDb: Float = initialFloorDb
    private(set) var floorDb: Float = initialFloorDb

    func reset() {
        raw = 0
        peakDb = -120
        level = 0
        busy = 0
        bars = Array(repeating: 0, count: Self.barCount)
        shown = bars
        columnClock = 0
        pending = []
        sliceClock = 0
        history = Array(repeating: 0, count: Self.columns)
    }

    /// Only runs while the pill is on screen — this is a background daemon.
    /// With a view, ticks follow that display's refresh (120Hz on ProMotion);
    /// without one, a 60Hz timer.
    func startTicking(on view: NSView? = nil) {
        guard timer == nil, displayLink == nil else { return }
        lastTick = nil
        // .common so the meter keeps moving while a menu is tracking.
        if let view {
            let link = view.displayLink(target: DisplayTarget { [weak self] in self?.frame() },
                                        selector: #selector(DisplayTarget.fire))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.frame() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func stopTicking() {
        timer?.invalidate()
        timer = nil
        displayLink?.invalidate()
        displayLink = nil
    }

    private func frame() {
        let now = CACurrentMediaTime()
        defer { lastTick = now }
        tick(dt: min(0.1, now - (lastTick ?? now - 1 / 60)))
    }

    /// Internal rather than private so the meter can be driven deterministically
    /// off-clock when checking its response across different room noise levels.
    func tick(dt: Double = 1 / 60) {
        // Transcribing ignores the mic, so the level falls away while the
        // blobs ease in.
        let transcribing = lastVisible == .transcribing
        let input = transcribing ? 0 : raw
        // Fast attack, slow release — a level meter should snap to a transient
        // and fall away gently, not ease symmetrically in both directions.
        var next = level + (input - level) * Self.ease(input > level ? 0.2 : 0.05, dt)
        if next < Self.gate && input < Self.gate { next = 0 }
        level = next

        let target: Float = transcribing ? 1 : 0
        if abs(target - busy) > 0.001 { busy += (target - busy) * Self.ease(0.08, dt) }
        if busy > 0.001 { clock += dt }

        // Release queued slices at the rate they were recorded, faster when a
        // backlog builds so the waveform never lags the voice by much.
        sliceClock += dt * (pending.count > 6 ? 2 : 1)
        while sliceClock >= AudioCapture.sliceSeconds {
            sliceClock -= AudioCapture.sliceSeconds
            guard !pending.isEmpty else { sliceClock = 0; break }
            bars = pending.removeFirst()
        }

        // Quick to rise, slower to fall, like the level. Skipped once settled so
        // a silent pill stops redrawing.
        var eased = shown
        var moving = false
        for i in eased.indices {
            let delta = bars[i] - eased[i]
            guard abs(delta) > 0.002 else { eased[i] = bars[i]; continue }
            eased[i] += delta * Self.ease(delta > 0 ? 0.5 : 0.2, dt)
            moving = true
        }
        if moving || eased != shown { shown = eased }

        columnClock += dt
        guard columnClock >= 1 / Self.columnsPerSecond else { return }
        columnClock -= 1 / Self.columnsPerSecond
        history.removeFirst()
        history.append(level)
    }

    /// Converts a per-frame coefficient tuned at 60Hz to one for `dt`, so the
    /// motion is the same at 60 and 120Hz.
    private static func ease(_ coefficient: Float, _ dt: Double) -> Float {
        1 - pow(1 - coefficient, Float(dt * 60))
    }
}

struct OverlayPill: View {
    @ObservedObject var model: OverlayModel
    let onAction: (RecordingOverlay.Action) -> Void

    @Environment(\.colorScheme) private var colorScheme

    static let size = CGSize(width: 430, height: 123)
    static let exitDuration: TimeInterval = 0.15
    private static let radius: CGFloat = 24
    /// Gap between the panel edge and the bottom strip.
    private static let inset: CGFloat = 7

    private var isHidden: Bool { model.state == .hidden }

    var body: some View {
        Group {
            if model.isRetired {
                // Nothing to draw, so nothing redraws in a window nobody sees.
                Color.clear
            } else {
                panel(Palette(colorScheme))
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .opacity(isHidden ? 0 : 1)
        .scaleEffect(isHidden ? 0.97 : 1)
        .blur(radius: isHidden ? 3 : 0)
        .animation(.easeOut(duration: isHidden ? Self.exitDuration : 0.18), value: model.state)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func panel(_ palette: Palette) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        let shown = isHidden ? model.lastVisible : model.state
        return VStack(spacing: 0) {
            Waveform(model: model, ink: palette.ink)
                .frame(maxHeight: .infinity)
                .padding(.top, 8)
            strip(shown, palette)
        }
        .padding([.horizontal, .bottom], Self.inset)
        .background(palette.panel, in: shape)
        .overlay(shape.strokeBorder(palette.border, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func strip(_ shown: RecordingOverlay.State, _ palette: Palette) -> some View {
        let transcribing = shown == .transcribing
        let latched = shown == .latched
        let bottom = Self.radius - Self.inset
        var label = model.status ?? "Voice to text"
        var symbol = latched ? "lock.fill" : "mic.fill"
        var symbolColor = palette.ink.opacity(latched ? 0.48 : 0.3)
        var text = palette.ink.opacity(0.48)
        var closes = transcribing
        switch shown {
        case .starting:
            label = "Starting microphone…"
        case .notice(let message, let isError):
            label = message
            text = palette.ink.opacity(0.8)
            closes = true
            if isError {
                symbol = "exclamationmark.triangle.fill"
                symbolColor = .orange
            }
        default:
            break
        }
        return HStack(spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(symbolColor)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 20)
            Text(label)
                .foregroundStyle(text)
                .lineLimit(1)
            Spacer(minLength: 0)
            if closes {
                button("Close", key: "esc", action: .close, palette)
                    .transition(.opacity)
            } else {
                HStack(spacing: 12) {
                    button("Stop", key: model.hotkeyLabel, action: .stop, palette)
                    button("Cancel", key: "esc", action: .cancel, palette)
                }
                .transition(.opacity)
            }
        }
        .font(.system(size: 14))
        .opacity(transcribing ? 0.45 : 1)
        .padding(.leading, 9)
        .padding(.trailing, 11)
        .frame(height: 36)
        .background(
            palette.strip,
            in: UnevenRoundedRectangle(
                topLeadingRadius: 10,
                bottomLeadingRadius: bottom,
                bottomTrailingRadius: bottom,
                topTrailingRadius: 10,
                style: .continuous
            )
        )
        .animation(.easeOut(duration: 0.18), value: shown)
    }

    /// A label and its keycap. "esc" sits left on a wide cap like the real
    /// key; anything else is centered.
    private func button(
        _ title: String,
        key: String,
        action: RecordingOverlay.Action,
        _ palette: Palette
    ) -> some View {
        let wide = key == "esc"
        return Button { onAction(action) } label: {
            HStack(spacing: 7) {
                Text(title)
                    .foregroundStyle(palette.ink.opacity(0.48))
                Text(key)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.ink.opacity(0.85))
                    .padding(.horizontal, 4)
                    .frame(minWidth: wide ? 30 : 18, minHeight: 18, alignment: wide ? .leading : .center)
                    .background(palette.ink.opacity(0.11), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Greys for the panel, derived per appearance. Text and bars are `ink` at an
/// opacity, so they hold their contrast in both.
private struct Palette {
    let panel: Color
    let strip: Color
    let border: Color
    let ink: Color

    init(_ scheme: ColorScheme) {
        let dark = scheme == .dark
        panel = Color(white: dark ? 0.15 : 0.9)
        strip = Color(white: dark ? 0.2 : 0.95)
        border = dark ? .white.opacity(0.12) : .black.opacity(0.22)
        ink = dark ? .white : .black
    }
}

/// Mirrored bars, one per audio slice, fixed in place and tapered to
/// dots at both ends. While transcribing they ease into a few breathing blobs.
private struct Waveform: View {
    @ObservedObject var model: OverlayModel
    let ink: Color

    private static let slots = OverlayModel.barCount
    private static let barWidth: CGFloat = 2
    private static let pitch: CGFloat = 4
    private static let maxHeight: CGFloat = 40
    /// Drift rate, phase offset and width of each transcribing blob.
    private static let blobs: [(rate: Double, offset: Double, width: Double)] = [
        (0.5, 0, 0.14), (0.7, 2.1, 0.1), (0.4, 4.4, 0.08),
    ]

    var body: some View {
        let bars = model.shown
        let busy = Double(model.busy)
        let clock = model.clock
        Canvas { context, size in
            for i in bars.indices {
                let x = Double(i) / Double(Self.slots - 1)
                // Light smoothing between neighbours, so syllables read as bumps.
                let left = bars[max(0, i - 1)], right = bars[min(bars.count - 1, i + 1)]
                let value = Double(0.6 * bars[i] + 0.2 * (left + right))
                let live = pow(value, 0.75)
                let fill = Self.taper(x) * (live * (1 - busy) + Self.blobs(x, clock) * busy)
                let height = Self.barWidth + (Self.maxHeight - Self.barWidth) * fill
                // Loud bars draw darker. Width stays fixed and on whole points;
                // a fractional edge shimmers as it changes.
                let rect = CGRect(
                    x: CGFloat(i) * Self.pitch,
                    y: (size.height - height) / 2,
                    width: Self.barWidth,
                    height: height
                )
                context.fill(
                    Path(roundedRect: rect, cornerRadius: Self.barWidth / 2),
                    with: .color(ink.opacity(0.35 + 0.65 * pow(fill, 0.7)))
                )
            }
        }
        .frame(width: CGFloat(Self.slots - 1) * Self.pitch + Self.barWidth, height: Self.maxHeight)
    }

    /// Full height across the middle, easing to dots over the outer 15%.
    private static func taper(_ x: Double) -> Double {
        let edge = min(1, min(x, 1 - x) / 0.15)
        return edge * edge * (3 - 2 * edge)
    }

    /// A low floor with a few soft blobs drifting slowly around the middle.
    private static func blobs(_ x: Double, _ clock: Double) -> Double {
        var sum = 0.0
        for blob in blobs {
            let center = 0.5 + 0.18 * sin(clock * blob.rate + blob.offset)
            let gain = 0.75 + 0.25 * sin(clock * blob.rate * 1.7 + blob.offset * 2)
            let d = (x - center) / blob.width
            sum += gain * exp(-d * d)
        }
        // Soft knee, so overlapping blobs merge instead of flat-topping.
        if sum > 0.85 { sum = 0.85 + 0.15 * tanh((sum - 0.85) / 0.15) }
        return 0.2 + 0.65 * sum
    }
}

/// Lets the first click on the non-key panel reach the strip's buttons.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// `NSView.displayLink` wants an Objective-C target and selector.
private final class DisplayTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { MainActor.assumeIsolated { action() } }
}
