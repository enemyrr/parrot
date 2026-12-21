import AppKit
import ApplicationServices
import FluidAudio
import Foundation

/// The running daemon, as one object.
///
/// Everything used to be assembled once inside `Run.run()` and then frozen:
/// changing a setting meant editing a file and restarting. Now the settings
/// window writes into `SettingsStore` and this class reacts, rebuilding only
/// the pieces a given change actually touches — swapping the model reloads the
/// engine, but changing the meter sensitivity doesn't.
///
/// Everything here is main-actor. The hotkey tap already delivers on the main
/// runloop and the overlay is a window, so the alternative would be hopping
/// queues for no benefit; the only genuinely concurrent work — model load and
/// transcription — lives behind an actor.
@MainActor
final class DictationController {
    private let store: SettingsStore
    private let catalog: ModelCatalog
    private let context: SettingsContext

    private var settings: Settings

    private var transcriber: Transcriber?
    private var monitor: HotkeyMonitor?
    private let capture = AudioCapture()
    private let systemMute = SystemAudioMute()
    private var overlay: RecordingOverlay?
    private var menuBar: MenuBarController?
    private var history: TranscriptStore?
    private var stats: StatsStore?
    private var wordlist: Wordlist
    private var shortcuts: ShortcutExpander
    private var cleaner: TextCleaner?
    /// The names in the window the dictation in flight is headed for, read while
    /// the user is still talking. Nil whenever integrations are off, no
    /// integration claims the app, or this one has given up on it.
    private var rosterTask: Task<AppRoster, Never>?
    /// Whose window `rosterTask` is reading. The monitor keys its give-up count
    /// on it, so an app that restarts into a version that works gets another go.
    private var rosterPID: pid_t?
    /// Which integrations are currently working. Shared with the settings
    /// window, which is the only place a user can see any of this.
    private let integrations = IntegrationMonitor.shared
    /// Which app the recording in flight is headed for, read when the key went
    /// down. Dictation's half of app matching, and the id is all of it — the
    /// window's *contents* are never read on this path, integrations or not.
    private var frontBundleID: String?

    private var isLatched = false
    private var isRecording = false

    /// The audio of every take that hasn't reached history yet, so a crash or
    /// a quit mid-take doesn't lose it.
    private let spool = TakeSpool()
    /// The spool file of the recording in flight.
    private var currentTake: URL?
    /// Leftovers are recovered once per launch, after the first warm-up.
    private var recoveredLeftovers = false
    /// Takes that have ended but whose text hasn't landed yet. The next take
    /// can start while earlier ones are still transcribing.
    private var pendingTakes = 0
    /// The newest take's delivery. Each take waits on the one before it, so
    /// text lands in the order it was spoken even when a short take finishes
    /// transcribing ahead of a long one.
    private var lastDelivery: Task<Void, Never>?
    /// Text that finished while a newer take was recording, held until it
    /// ends. Typing mid-take would land with the held hotkey's modifier
    /// applied, and a bare-modifier hotkey reads those keystrokes as a
    /// shortcut and cancels the take.
    private var heldDeliveries: [() -> Void] = []
    /// Whether the recording in flight has had real audio yet. Until it has,
    /// the pill says the mic is starting rather than drawing a waveform.
    private var micLive = false
    /// Gives up on a microphone that opened but never delivered.
    private var micWatchdog: Task<Void, Never>?
    private static let micTimeout: UInt64 = 1_500_000_000
    /// Whether `transcriber` has finished warming up, and why not if it
    /// failed — in the pill's words, since the key going down is when it's
    /// read.
    private var engineLoading = false
    private var engineFailure: String?
    /// Lives on the context so the Appearance pane reads the real state rather
    /// than its own guess at it.
    private var isPreviewing: Bool {
        get { context.isPreviewing }
        set { context.isPreviewing = newValue }
    }
    /// Warm-ups are generation-tagged: switching models mid-load has to leave
    /// the superseded one unable to report itself ready.
    private var engineGeneration = 0
    private var accessibilityPoll: Timer?
    private var openedWindowForSetup = false
    /// Why the hotkey isn't listening, when it isn't. The menu bar has one
    /// status slot for both the engine and the monitor, so a warm-up finishing
    /// must not paint over "accessibility not granted".
    private var monitorFailure: MenuBarController.Engine?

    /// Set by `Run` from `--debug-hotkey`; not a user setting.
    var debugHotkey = false
    /// Set by `Run` from `--no-overlay`, and beats the stored setting.
    var overlaySuppressed = false
    /// Set by `Run` from `--dump-wav`.
    var dumpWav = false

    /// No default arguments: a default expression is evaluated outside the
    /// type's isolation, so `.shared` in one is a main-actor access from a
    /// nonisolated context. The caller already has the actor.
    init(store: SettingsStore, catalog: ModelCatalog, context: SettingsContext) {
        self.store = store
        self.catalog = catalog
        self.context = context
        self.settings = store.settings
        self.wordlist = Wordlist(settings: store.settings.wordlist)
        self.shortcuts = ShortcutExpander(shortcuts: store.settings.shortcuts)
    }

    /// The dictionary's terms plus every shortcut trigger, for the transcriber
    /// and the cleaner. Both halves have to be heard right and left alone: a
    /// trigger the cleaner rewrote is a shortcut that silently stops firing.
    private var spokenVocabulary: [String] {
        wordlist.vocabulary + shortcuts.triggers
    }

    convenience init() {
        self.init(
            store: .shared,
            catalog: .shared,
            context: SettingsWindowController.shared.context
        )
    }

    // MARK: - Lifecycle

    func start() {
        // First, before any of the below can persist a settings change: an
        // upgrade has to be told apart from a first run, and a stored blob is
        // the only evidence of one.
        SettingsStore.seedOnboardingForExistingInstall()
        // Save a retired model id as its replacement, so status and settings
        // name the model that actually runs.
        let resolved = store.settings.resolvedModel.id
        if store.settings.model != resolved { store.settings.model = resolved }

        store.onChange = { [weak self] old, new in
            self?.apply(old: old, new: new)
        }
        // Compared against the *resolved* model, not the stored id: a settings
        // blob naming a retired model resolves to the fallback, and it is the
        // fallback that gets downloaded and finishes here.
        catalog.onInstalled = { [weak self] model in
            guard let self, model.id == self.settings.resolvedModel.id else { return }
            self.loadEngine()
        }
        catalog.onFailed = { [weak self] model, reason in
            guard let self, model.id == self.settings.resolvedModel.id else { return }
            self.context.engineStatus = .failed(reason)
            self.menuBar?.setEngine(.failed)
        }
        // A file transcription borrows the engine that is already loaded rather
        // than loading a second copy of the same model. It serializes against
        // dictation — the transcriber is an actor — so a long file makes the
        // next hotkey press wait its turn, which is the right way round: the
        // file was asked for explicitly and finishes in a fraction of its own
        // length.
        FileTranscriptionJob.shared.liveEngine = { [weak self] in self?.transcriber }

        context.startOverlayPreview = { [weak self] sensitivity in
            self?.startOverlayPreview(sensitivity: sensitivity)
        }
        context.updateOverlayPreview = { [weak self] sensitivity in
            self?.updateOverlayPreview(sensitivity: sensitivity)
        }
        context.endOverlayPreview = { [weak self] in
            self?.endOverlayPreview()
        }

        capture.preferredDeviceUID = settings.audio.inputDeviceUID
        capture.onLevel = { [weak self] level in
            // Hops to the main actor inside pushLevel; the audio thread must
            // not block here.
            Task { @MainActor in self?.overlay?.pushLevel(level) }
        }
        capture.onSlices = { [weak self] slices in
            Task { @MainActor in self?.overlay?.pushSlices(slices) }
        }
        capture.onLive = { [weak self] latency in
            Task { @MainActor in self?.micWentLive(after: latency) }
        }
        capture.onSamples = { [spool] samples in spool.append(samples) }

        // Ahead of the first press, so it only has to start the hardware.
        capture.prewarm()

        rebuildOverlay()
        rebuildStores(prune: true)
        rebuildCleaner()
        menuBar = MenuBarController(
            openSettings: { SettingsWindowController.shared.show(pane: $0) },
            settings: store,
            store: history
        )

        // Before the engine and the monitor, so the two things most likely to
        // fail on a fresh Mac — no model, no accessibility — find the setup
        // window already up and say their piece inside it rather than opening a
        // settings window over the top of it.
        if !SettingsStore.hasCompletedOnboarding {
            OnboardingWindowController.shared.show(store: store, catalog: catalog, context: context)
        }

        loadEngine()
        startMonitor()
    }

    func stop() {
        // First: a daemon that exits mid-recording must not leave the Mac
        // silent behind it, and there is nobody left to put it back afterwards.
        systemMute.restore()
        spool.flush()
        monitor?.stop()
        monitor = nil
        accessibilityPoll?.invalidate()
        accessibilityPoll = nil
    }

    // MARK: - Settings changes

    private func apply(old: Settings, new: Settings) {
        settings = new

        if new.model != old.model || new.languages != old.languages {
            loadEngine()
        }
        if new.audio != old.audio {
            capture.preferredDeviceUID = new.audio.inputDeviceUID
            if new.audio.inputDeviceUID != old.audio.inputDeviceUID, !isRecording, !isPreviewing {
                capture.prewarm()
            }
            // Switching it off while a hands-free recording is running has to
            // give the audio back now rather than at the end of the sentence.
            if !new.audio.muteWhileDictating {
                systemMute.restore()
            }
        }
        if new.hotkey != old.hotkey || new.latch != old.latch {
            restartMonitor()
        }
        if new.cleanup != old.cleanup {
            rebuildCleaner()
        }
        if new.wordlist != old.wordlist {
            wordlist = Wordlist(settings: new.wordlist)
        }
        if new.shortcuts != old.shortcuts {
            shortcuts = ShortcutExpander(shortcuts: new.shortcuts)
        }
        if new.integrations != old.integrations {
            // Anything the user changed here is a reason to give an integration
            // parrot had given up on another chance — including switching one
            // back on, which is exactly what someone does after fixing whatever
            // made it come back empty.
            integrations.reset()
        }
        if new.history != old.history || new.stats != old.stats {
            rebuildStores()
            menuBar?.setHistoryStore(history)
        }
        if new.overlay != old.overlay {
            rebuildOverlay()
        }
    }

    // MARK: - Engine

    private func loadEngine() {
        engineGeneration += 1
        let generation = engineGeneration
        let model = settings.resolvedModel

        guard model.isDownloaded else {
            context.engineStatus = .loading("Downloading \(model.id)")
            menuBar?.setEngine(.loading)
            // Auto-start rather than wait to be asked: the old build downloaded
            // on first launch with no prompt at all, and there is nothing parrot
            // can do without a model. The difference now is that it happens
            // somewhere with a progress bar and a cancel button.
            if !catalog.state(for: model).isDownloading {
                catalog.download(model)
            }
            showSetupWindowOnce(pane: .models)
            return
        }

        context.engineStatus = .loading(model.isLocal ? "Loading \(model.id)" : "Checking \(model.id)")
        menuBar?.setEngine(.loading)

        let transcriber = makeEngine(for: model)
        self.transcriber = transcriber
        engineLoading = true
        engineFailure = nil

        Task { [weak self] in
            do {
                try await transcriber.warmUp()
                await MainActor.run { [weak self] in
                    guard let self, self.engineGeneration == generation else { return }
                    self.engineLoading = false
                    self.overlay?.setStatus(nil)
                    self.context.engineStatus = .ready(model.id)
                    // A ready model doesn't make an unregistered hotkey work,
                    // and the monitor's failure is the one the user can act on.
                    self.menuBar?.setEngine(self.monitorFailure ?? .ready)
                    // Success marker so `parrot status` doesn't keep reporting a
                    // warm-up failure the daemon has since recovered from.
                    FileHandle.standardError.write(Data("model ready: \(model.id)\n".utf8))
                    self.recoverLeftoverTakes()
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.engineGeneration == generation else { return }
                    // A remote model's only warm-up is "is there a key?", and
                    // naming that is far more use than "failed to load" — the
                    // fix is in the Accounts pane, not the Models pane.
                    let detail = (error as? TranscriberError)?.description
                    self.engineLoading = false
                    self.engineFailure = model.isLocal ? "Model failed to load" : "Model unavailable — see Settings"
                    self.overlay?.setStatus(nil)
                    self.context.engineStatus = .failed(
                        model.isLocal ? "\(model.id) failed to load" : (detail ?? "\(model.id) unavailable")
                    )
                    self.menuBar?.setEngine(.failed)
                    FileHandle.standardError.write(Data("warmup failed: \(detail ?? "\(error)")\n".utf8))
                }
            }
        }
    }

    /// The daemon's engine, from the shared factory. The language hint is
    /// resolved only for the engine that takes one: `resolveLanguage` logs what
    /// it decided, and it has nothing to say about a cloud model that never
    /// sees it.
    private func makeEngine(for model: TranscriptionModel) -> Transcriber {
        makeTranscriber(for: model, language: model.engine == .parakeet ? resolveLanguage() : nil)
    }

    /// Resolves the language hint, reporting anything odd to the log. The
    /// settings window shows the same finding as a check, so this is only for
    /// someone watching `parrot logs`.
    private func resolveLanguage() -> Language? {
        switch LanguageSelection.resolve(settings.languages) {
        case .filter(let resolved):
            let script = LanguageSelection.describe(resolved.script)
            let listed = settings.languages.joined(separator: ", ")
            FileHandle.standardError.write(Data(
                "languages: \(listed) · restricting output to \(script) script\n".utf8
            ))
            return resolved
        case .unrestricted:
            return nil
        case .conflicting(let scripts):
            let joined = scripts.joined(separator: " + ")
            FileHandle.standardError.write(Data(
                "languages: \(joined) scripts configured together, so no filtering is applied\n".utf8
            ))
            return nil
        case .unknownCodes(let bad):
            FileHandle.standardError.write(Data(
                "unknown language code(s): \(bad.joined(separator: ", ")) — ignored\n".utf8
            ))
            return nil
        }
    }

    // MARK: - Components

    private func rebuildOverlay() {
        guard !overlaySuppressed else {
            overlay?.hide()
            overlay = nil
            return
        }
        if let overlay {
            overlay.setSensitivity(settings.overlay.sensitivity)
        } else {
            overlay = RecordingOverlay(sensitivity: settings.overlay.sensitivity, onAction: { [weak self] in
                self?.handleOverlay($0)
            })
        }
    }

    /// `prune` only at startup. Dragging the "keep at most" slider rebuilds the
    /// stores on every tick, and pruning there would delete transcripts as the
    /// thumb passed each value — irreversibly, while the user was still
    /// deciding.
    private func rebuildStores(prune: Bool = false) {
        history = settings.history.enabled ? TranscriptStore(settings: settings.history) : nil
        if prune { history?.prune() }
        stats = settings.stats.enabled ? StatsStore(settings: settings.stats) : nil
        stats?.backfillFromHistoryIfNeeded()
    }

    private func rebuildCleaner() {
        guard settings.cleanup.enabled else {
            cleaner = nil
            return
        }
        switch makeCleaner(for: settings.cleanup) {
        case .success(let c):
            cleaner = c
            FileHandle.standardError.write(Data("cleanup: \(c.name)\n".utf8))
            warmUpS1IfNeeded()
            // `makeCleaner` defers key and model-availability checks to each
            // request, so a cleaner that will fail every dictation still builds
            // fine here. Doctor knows the difference; the log should say so
            // rather than let the first failure be the first anyone hears.
            if case .warn(let why) = DoctorReport.checkCleanup(settings).status {
                FileHandle.standardError.write(Data("cleanup warning — \(why)\n".utf8))
            }
        case .failure(let error):
            // Not fatal — dictation still works, just without cleanup.
            cleaner = nil
            FileHandle.standardError.write(Data("cleanup disabled — \(error)\n".utf8))
        }
    }

    /// Loads s1-mini's weights in the background so the first dictation after a
    /// settings change isn't the one that waits for them.
    ///
    /// Failures are silent on purpose: the download retries on the next
    /// dictation, and until it lands `cleanWithFallback` types the raw
    /// transcript. Nothing here is worth interrupting someone for.
    private func warmUpS1IfNeeded() {
        guard settings.cleanup.provider == .s1 else { return }
        let variant = S1Variant.resolve(settings.cleanup.model)
        Task.detached(priority: .utility) {
            try? await S1Runtime.shared.warmUp(variant)
        }
    }

    // MARK: - Hotkey

    private func restartMonitor() {
        monitor?.stop()
        monitor = nil
        startMonitor()
    }

    private func startMonitor() {
        let hotkey = settings.hotkey
        guard hotkey.isUsable else {
            FileHandle.standardError.write(Data(
                "hotkey \(hotkey.displayLabel) can't be used — pick another in settings\n".utf8
            ))
            monitorFailure = .failed
            menuBar?.setEngine(.failed)
            return
        }

        let monitor = HotkeyMonitor(hotkey: hotkey, config: settings.latch, debug: debugHotkey)
        do {
            try monitor.start { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) }
            }
            self.monitor = monitor
            monitorFailure = nil
            accessibilityPoll?.invalidate()
            accessibilityPoll = nil
            let latchHint = settings.latch.enabled ? " · double-tap for hands-free" : ""
            FileHandle.standardError.write(Data(
                "listening on \(hotkey.displayName) to dictate\(latchHint)\n".utf8
            ))
        } catch HotkeyMonitor.HotkeyError.accessibilityDenied {
            FileHandle.standardError.write(Data(
                "accessibility not granted — the hotkey can't be registered\n".utf8
            ))
            monitorFailure = .needsPermission
            menuBar?.setEngine(.needsPermission)
            showSetupWindowOnce(pane: .permissions)
            waitForAccessibility()
        } catch {
            FileHandle.standardError.write(Data("failed to register hotkey tap: \(error)\n".utf8))
            monitorFailure = .failed
            menuBar?.setEngine(.failed)
        }
    }

    /// The grant lands in System Settings, in another process, and takes effect
    /// here the moment it does. Polling for it means the user never has to
    /// restart parrot to finish setup — which the old build did require, and
    /// which was the single most confusing thing about first run.
    private func waitForAccessibility() {
        guard accessibilityPoll == nil else { return }
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.monitor == nil else { return }
                guard AXIsProcessTrusted() else { return }
                FileHandle.standardError.write(Data("accessibility granted — starting\n".utf8))
                self.startMonitor()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        accessibilityPoll = timer
    }

    // MARK: - Dictation

    private func handle(_ event: HotkeyMonitor.Event) {
        switch event {
        case .begin:
            beginRecording()
        case .latched:
            // Only meaningful over a recording that actually started. A capture
            // that failed to open leaves the monitor's state machine running,
            // and latching on it would strand the pill in "hands-free".
            guard isRecording else { return }
            isLatched = true
            FileHandle.standardError.write(Data("🔒 hands-free · tap to stop\n".utf8))
            // Still "starting" until the mic delivers; `micWentLive` latches it.
            if micLive { overlay?.show(.latched) }
            menuBar?.setState(.latched)
        case .cancelled:
            guard isRecording else { return }
            discardRecording()
            FileHandle.standardError.write(Data("✗ cancelled\n".utf8))
            settle()
        case .end:
            endRecording()
        }
    }

    private func beginRecording() {
        // A preview owns the same microphone and the same pill. Dictation wins.
        endOverlayPreview()
        overlay?.setHotkey(settings.hotkey)
        // Nothing to transcribe with: say so now rather than take audio that
        // can only be thrown away. A model still loading is fine — the
        // recording waits for it.
        if let problem = engineProblem {
            FileHandle.standardError.write(Data("not recording — \(problem)\n".utf8))
            overlay?.showNotice(problem)
            return
        }
        do {
            try capture.start()
        } catch {
            FileHandle.standardError.write(Data("capture failed: \(error)\n".utf8))
            overlay?.showNotice("Microphone unavailable")
            return
        }
        isRecording = true
        isLatched = false
        micLive = false
        currentTake = spool.begin()
        // After the capture opened, not before: a start that throws would
        // otherwise silence the Mac for a recording that never happened.
        if settings.audio.muteWhileDictating {
            systemMute.mute()
        }
        // An opened engine isn't a live microphone — the first one after
        // launch can take a while to deliver, or deliver only silence. The
        // pill says "starting" until real audio arrives, and gives up if none
        // does.
        overlay?.setStatus(engineLoading ? "Loading model…" : nil)
        overlay?.show(.starting)
        menuBar?.setState(.recording)
        micWatchdog?.cancel()
        micWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.micTimeout)
            guard !Task.isCancelled else { return }
            self?.micDidNotStart()
        }
        // Cheap — the frontmost app, not a walk of its window. Read now rather
        // than at the end so it is the app they were in when they reached for
        // the key, not whatever they switched to while it was transcribing.
        rosterTask?.cancel()
        rosterTask = nil
        let target = AppTarget.frontmost()
        frontBundleID = target?.bundleID
        // The one thing on the dictation path that does walk the window, and
        // only for the names in it. Off unless asked for. Started while the
        // user is still talking, so the walk is done by the time they stop.
        if let target { startRosterCapture(target) }
        FileHandle.standardError.write(Data("● recording\n".utf8))
    }

    /// Why the hotkey can't produce a transcript right now, in the pill's
    /// words. Nil while it can, including mid-load.
    private var engineProblem: String? {
        guard transcriber != nil else {
            if case .downloading(let fraction, _) = catalog.state(for: settings.resolvedModel) {
                return "Model not ready — downloading \(Int(fraction * 100))%"
            }
            return "Model not ready"
        }
        return engineFailure
    }

    private func micWentLive(after latency: TimeInterval) {
        let first = capture.delivery.firstAfter ?? latency
        FileHandle.standardError.write(Data(
            String(format: "mic live after %.2fs (first buffer %.2fs)\n", latency, first).utf8
        ))
        guard isRecording, !micLive else { return }
        micLive = true
        micWatchdog?.cancel()
        overlay?.show(isLatched ? .latched : .recording)
    }

    private func micDidNotStart() {
        guard isRecording, !micLive else { return }
        FileHandle.standardError.write(Data("mic: \(deliveryReport) after 1.5s — giving up\n".utf8))
        discardRecording()
        // Settle the monitor too, or a hands-free recording would need an
        // extra tap to end before the next one could start.
        monitor?.cancel()
        overlay?.showNotice("Microphone unavailable")
    }

    /// What the mic has delivered so far, for the log.
    private var deliveryReport: String {
        let delivery = capture.delivery
        guard let first = delivery.firstAfter else { return "no audio buffers" }
        return String(format: "%d buffers, all silent (first after %.2fs)", delivery.buffers, first)
    }

    /// Stops the mic and forgets the recording without transcribing it.
    private func discardRecording() {
        micWatchdog?.cancel()
        micWatchdog = nil
        _ = capture.stop()
        if let currentTake { spool.remove(currentTake) }
        currentTake = nil
        systemMute.restore()
        isRecording = false
        isLatched = false
        rosterTask?.cancel()
        rosterTask = nil
        rosterPID = nil
        menuBar?.setState(pendingTakes > 0 ? .transcribing : .idle)
        flushHeldDeliveries()
    }

    private func endRecording() {
        guard isRecording else { return }
        // Released before the mic delivered anything: there is no audio to
        // transcribe, and hiding quietly would look like it worked.
        guard micLive else {
            FileHandle.standardError.write(Data("mic: released with \(deliveryReport)\n".utf8))
            discardRecording()
            overlay?.showNotice("Microphone didn't start")
            return
        }
        micWatchdog?.cancel()
        micWatchdog = nil
        let samples = capture.stop()
        let take = currentTake
        currentTake = nil
        spool.finish()
        if let overlay { FileHandle.standardError.write(Data("\(overlay.meterSummary)\n".utf8)) }
        // With the mic, not with the text: transcription and cleanup can take
        // seconds, and there is no reason for the Mac to stay silent through
        // them once nothing is listening.
        systemMute.restore()
        isRecording = false
        let wasLatched = isLatched
        isLatched = false

        overlay?.show(.transcribing)
        menuBar?.setState(.transcribing)

        transcribe(samples: samples, wasLatched: wasLatched, take: take)
        flushHeldDeliveries()
    }

    /// The back half of `endRecording`, once the captured audio is in hand.
    /// `take` is its spool file, removed once the pipeline is done with it.
    private func transcribe(samples: [Float], wasLatched: Bool, take: URL?) {
        let seconds = Double(samples.count) / AudioCapture.targetSampleRate
        FileHandle.standardError.write(Data(
            String(format: "○ captured %.2fs · rms %.3f\n", seconds, computeRMS(samples)).utf8
        ))

        if dumpWav, !samples.isEmpty {
            let path = "/tmp/parrot-last.wav"
            do {
                try WAVWriter.write(samples: samples, sampleRate: 16_000, to: path)
                FileHandle.standardError.write(Data("  wrote \(path)\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("  wav write failed: \(error)\n".utf8))
            }
        }

        guard !samples.isEmpty, let transcriber else {
            if let take { spool.remove(take) }
            settle(notice: samples.isEmpty ? "Nothing recorded" : "Model not ready")
            return
        }

        // A tap, or a hold with nobody talking: the decoder would "hear" a
        // filler in the room tone and type it. Nothing to say, so say nothing
        // — no notice either, since a tap that does nothing is what a tap
        // should do.
        let gate = SpeechGate.evaluate(samples)
        guard gate.hasSpeech else {
            FileHandle.standardError.write(Data(String(
                format: "  no speech (peak %.1f dB · room %.1f dB · %d voiced frames) — skipped\n",
                gate.peakDb, gate.floorDb, gate.voicedFrames
            ).utf8))
            rosterTask?.cancel()
            rosterTask = nil
            rosterPID = nil
            if let take { spool.remove(take) }
            settle()
            return
        }

        let rosterTask = self.rosterTask
        let rosterPID = self.rosterPID
        let frontBundleID = self.frontBundleID
        self.rosterTask = nil
        self.rosterPID = nil
        let previous = lastDelivery
        pendingTakes += 1

        // `Task {}` in a main-actor method inherits the main actor, so the
        // pipeline is still built there — after the roster lands, which is the
        // only reason this moved inside. The walk was kicked off when the key
        // went down and has had the whole utterance to finish; awaiting it here
        // costs nothing in the ordinary case and bounds itself by its own
        // deadline in the bad one.
        lastDelivery = Task { [weak self] in
            let roster = await rosterTask?.value
            guard let self else { return }
            if let roster, let id = roster.integrationID, let rosterPID {
                self.integrations.record(roster, integrationID: id, pid: rosterPID)
                FileHandle.standardError.write(Data("integration: \(roster.summary)\n".utf8))
            }
            let tagger = EntityTagger(roster: roster, settings: self.settings.integrations)
            let pipeline = self.makePipeline(transcriber: transcriber, tagger: tagger, bundleID: frontBundleID)

            let text: String?
            var failed = false
            do {
                text = try await pipeline.process(
                    samples: samples,
                    seconds: seconds,
                    latched: wasLatched
                )
            } catch {
                text = nil
                failed = true
            }
            // In history now, or failed for a reason a retry wouldn't fix.
            if let take { self.spool.remove(take) }
            await previous?.value
            self.deliver(text, failed: failed)
        }
    }

    /// Built per take rather than held as a field: every component it names
    /// can be swapped by a settings change, and a stale pipeline would quietly
    /// keep using the old one.
    private func makePipeline(transcriber: Transcriber, tagger: EntityTagger, bundleID: String?) -> DictationPipeline {
        DictationPipeline(
            transcriber: transcriber,
            wordlist: wordlist,
            shortcuts: shortcuts,
            tagger: tagger,
            cleaner: cleaner,
            cleanup: settings.cleanup,
            style: settings.style,
            bundleID: bundleID,
            store: history,
            languages: LanguageSelection.displayNames(settings.languages),
            // The vocabulary, headed upstream this time: the same terms the
            // cleaner is told to preserve are the ones the API decoder is
            // told to listen for — and the names off the screen ride along,
            // because a tag rule only fires if the decoder heard the name.
            transcription: TranscriptionContext(
                vocabulary: spokenVocabulary + tagger.vocabulary,
                languages: settings.languages
            ),
            stats: stats,
            // The transcriber in hand, not the selected id: choosing a model
            // that isn't downloaded yet keeps the previous one running, and
            // history and stats have to name the one that did the work.
            modelID: transcriber.modelID
        )
    }

    /// Types a finished take's text, or holds it while a newer take records.
    private func deliver(_ text: String?, failed: Bool) {
        guard !isRecording else {
            heldDeliveries.append { [weak self] in self?.deliver(text, failed: failed) }
            return
        }
        pendingTakes -= 1
        if let text, !text.isEmpty {
            // Types a sentence, pastes a page: a long hands-free transcript
            // typed 20 characters per event took visibly long and dropped
            // characters in Electron apps.
            TextInjector.put(text)
        }
        settle(notice: failed ? "Couldn't transcribe" : nil)
    }

    /// Delivers, in order, whatever finished while the last take recorded.
    private func flushHeldDeliveries() {
        let held = heldDeliveries
        heldDeliveries = []
        held.forEach { $0() }
    }

    /// Puts the pill and the menu bar back once nothing is recording: still
    /// transcribing while any take is, otherwise hidden and idle. Leaves a
    /// live recording or an overlay preview alone, since either may have
    /// started while an earlier take was still in the pipeline.
    private func settle(notice: String? = nil) {
        guard !isRecording, !isPreviewing else { return }
        if let notice {
            overlay?.showNotice(notice)
        } else if pendingTakes > 0 {
            overlay?.show(.transcribing)
        } else {
            overlay?.hide()
        }
        menuBar?.setState(pendingTakes > 0 ? .transcribing : .idle)
    }

    // MARK: - Recovery

    /// Transcribes takes a previous run died holding, into History. Never
    /// typed: the cursor they were meant for is long gone, and text appearing
    /// in whatever is in front at launch would be worse than none.
    private func recoverLeftoverTakes() {
        guard !recoveredLeftovers, let transcriber else { return }
        recoveredLeftovers = true
        let leftovers = spool.claimLeftovers()
        guard !leftovers.isEmpty else { return }
        // History is the only place recovered text can go.
        guard history != nil else {
            FileHandle.standardError.write(Data("recovery: \(leftovers.count) unfinished take(s), dropped — history is off\n".utf8))
            leftovers.forEach(spool.remove)
            return
        }
        FileHandle.standardError.write(Data("recovery: \(leftovers.count) unfinished take(s) from the last run\n".utf8))

        Task { [weak self] in
            var recovered = 0
            for url in leftovers {
                guard let self else { return }
                defer { self.spool.remove(url) }
                guard let samples = try? TakeSpool.read(url), SpeechGate.evaluate(samples).hasSpeech else { continue }
                let pipeline = self.makePipeline(
                    transcriber: transcriber,
                    tagger: .empty,
                    bundleID: nil
                )
                let seconds = Double(samples.count) / AudioCapture.targetSampleRate
                if let text = try? await pipeline.process(samples: samples, seconds: seconds, latched: false), !text.isEmpty {
                    recovered += 1
                }
            }
            guard let self, recovered > 0, !self.isRecording, !self.isPreviewing, self.pendingTakes == 0 else { return }
            self.overlay?.showNotice(
                recovered == 1 ? "Recovered a dictation — it's in History" : "Recovered \(recovered) dictations — in History",
                isError: false,
                for: 4
            )
        }
    }

    // MARK: - Integrations

    /// Kicks off the roster walk, if there is anything to walk for.
    ///
    /// Every guard here is a reason not to spend the walk, checked in the order
    /// that costs least: the switch, then the app table, then this app's own
    /// switch, then whether the monitor has already given up on it. The last one
    /// is the failsafe — an integration that keeps coming back empty stops being
    /// asked, rather than quietly costing a few hundred milliseconds of every
    /// dictation forever.
    private func startRosterCapture(_ target: AppTarget) {
        guard settings.integrations.doesAnything else { return }
        guard let integration = AppIntegrations.integration(for: target.bundleID) else { return }
        guard settings.integrations.isEnabled(integration.id) else { return }
        guard integrations.shouldRead(integration, pid: target.pid) else { return }

        rosterPID = target.pid
        // Detached: every AX call is IPC into another app's runloop, and one
        // wedged app must not take the hotkey and the pill down with it.
        rosterTask = Task.detached(priority: .userInitiated) {
            RosterReader.read(target, integration: integration)
        }
    }

    // MARK: - Overlay preview

    private func startOverlayPreview(sensitivity: Double) {
        guard !isRecording else { return }
        // The preview has to work even with the pill switched off — that is one
        // of the things someone in the Appearance pane may be deciding.
        if overlay == nil {
            overlay = RecordingOverlay(sensitivity: sensitivity, onAction: { [weak self] in
                self?.handleOverlay($0)
            })
        }
        overlay?.setSensitivity(sensitivity)
        do {
            try capture.start()
        } catch {
            FileHandle.standardError.write(Data("preview capture failed: \(error)\n".utf8))
            return
        }
        isPreviewing = true
        overlay?.setHotkey(settings.hotkey)
        overlay?.show(.recording)
    }

    /// The pill's buttons. Any of them ends a settings preview.
    private func handleOverlay(_ action: RecordingOverlay.Action) {
        if isPreviewing {
            endOverlayPreview()
            return
        }
        switch action {
        case .stop: monitor?.end()
        case .cancel: monitor?.cancel()
        case .close: overlay?.hide()
        }
    }

    private func updateOverlayPreview(sensitivity: Double) {
        guard isPreviewing else { return }
        overlay?.setSensitivity(sensitivity)
    }

    private func endOverlayPreview() {
        guard isPreviewing else { return }
        isPreviewing = false
        _ = capture.stop()
        overlay?.hide()
        // Put the overlay back the way the settings say it should be — the
        // preview may have created one that shouldn't exist, or changed the
        // look of one that should.
        rebuildOverlay()
    }

    // MARK: - First run

    /// Opens the settings window at most once per launch, and only when
    /// something is genuinely blocking. Reopening it on every retry would make
    /// a machine that never gets its permission grant unusable.
    private func showSetupWindowOnce(pane: SettingsPane) {
        // The setup window is already covering both of these, in order and with
        // a Continue button. A settings window over it would be two setups at
        // once, disagreeing about which step you are on.
        guard !OnboardingWindowController.shared.isOpen else { return }
        guard !openedWindowForSetup else { return }
        openedWindowForSetup = true
        SettingsWindowController.shared.show(pane: pane)
    }
}
