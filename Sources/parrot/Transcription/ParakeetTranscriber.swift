import FluidAudio
import Foundation

/// NVIDIA Parakeet TDT via FluidAudio's CoreML pipeline, ANE-accelerated.
///
/// Unlike Whisper, the TDT transducer emits nothing for silence — no
/// `[BLANK_AUDIO]`/`(music)` tokens to strip — so a short noisy hotkey tap
/// produces an empty transcript rather than an invented one.
actor ParakeetTranscriber: Transcriber {
    let modelID: String
    private let model: TranscriptionModel
    /// Script hint for the decoder. See `LanguageSelection` — this constrains
    /// the alphabet tokens may come from, not which language is recognised.
    private let language: Language?
    private var manager: AsrManager?
    private var decoderLayers = 2
    /// The load in flight. Callers that arrive mid-load await this one rather
    /// than starting a second: the actor is reentrant across the await, so a
    /// dictation during warm-up used to kick off a parallel load.
    private var loading: Task<(AsrManager, Int), Error>?
    /// Reports first-run model download/compile progress. Called on an
    /// unspecified queue — hop to the main actor before touching UI.
    private let downloadProgress: (@Sendable (DownloadProgress) -> Void)?
    /// Returns a loaded manager and its decoder depth. Injectable for tests.
    typealias Loader = @Sendable (
        TranscriptionModel, (@Sendable (DownloadProgress) -> Void)?
    ) async throws -> (AsrManager, Int)
    private let load: Loader

    init(
        model: TranscriptionModel,
        language: Language? = nil,
        downloadProgress: (@Sendable (DownloadProgress) -> Void)? = nil,
        load: @escaping Loader = { try await ParakeetTranscriber.loadModels($0, progress: $1) }
    ) {
        self.modelID = model.id
        self.model = model
        self.language = language
        self.downloadProgress = downloadProgress
        self.load = load
    }

    func warmUp() async throws {
        if manager != nil { return }
        let task: Task<(AsrManager, Int), Error>
        if let loading {
            task = loading
        } else {
            FileHandle.standardError.write(Data("loading \(model.id)...\n".utf8))
            task = Task { [model, downloadProgress, load] in try await load(model, downloadProgress) }
            loading = task
        }
        do {
            let (manager, layers) = try await task.value
            if self.manager == nil {
                self.manager = manager
                self.decoderLayers = layers
                FileHandle.standardError.write(Data("✓ \(model.id) ready\n".utf8))
            }
        } catch {
            // Leave the way open for a retry on the next call.
            if loading == task { loading = nil }
            throw error
        }
    }

    static func loadModels(
        _ model: TranscriptionModel,
        progress: (@Sendable (DownloadProgress) -> Void)?
    ) async throws -> (AsrManager, Int) {
        guard model.engineModelID != nil else {
            throw TranscriberError.missingEngineID
        }
        let models = try await AsrModels.downloadAndLoad(
            version: model.asrVersion,
            progressHandler: progress
        )
        // FluidAudio picks melChunkContext per model family when left nil.
        let manager = AsrManager(config: ASRConfig())
        try await manager.loadModels(models)
        return (manager, models.version.decoderLayers)
    }

    /// FluidAudio rejects anything shorter than its minimum outright. Trailing
    /// silence is what it pads to the model window with anyway, so a short but
    /// real utterance transcribes instead of failing.
    static func padded(_ audio: [Float]) -> [Float] {
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: Int(AudioCapture.targetSampleRate))
        guard audio.count < minimum else { return audio }
        return audio + [Float](repeating: 0, count: minimum - audio.count)
    }

    /// The context is ignored: the script hint is fixed at construction (the
    /// decoder takes it once, not per utterance), and a TDT transducer has no
    /// way to be handed vocabulary at inference time. Both are why the API
    /// model exists as an alternative.
    func transcribe(_ audio: [Float], context: TranscriptionContext) async throws -> String {
        if manager == nil { try await warmUp() }
        guard let manager else { throw TranscriberError.notLoaded }

        // Fresh decoder state per utterance — each hotkey press is independent,
        // so carrying state across would leak context between dictations.
        var state = try TdtDecoderState(decoderLayers: decoderLayers)
        let result = try await manager.transcribe(Self.padded(audio), decoderState: &state, language: language)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Hands the URL to FluidAudio rather than decoding it here.
    ///
    /// It memory-maps the file and walks it in chunks past its own streaming
    /// threshold, so a two-hour recording costs about as much memory as a
    /// two-second one. Decoding to an array first would cost 460 MB for the
    /// same file and buy nothing.
    ///
    /// Only for containers `AVAudioFile` opens. A video's audio has to be
    /// demuxed before anything can stream it, so that falls back to the
    /// protocol's decode-then-transcribe default.
    func transcribe(fileAt url: URL, context: TranscriptionContext) async throws -> String {
        guard AudioFileReader.isPlainAudioFile(url) else {
            return try await transcribe(AudioFileReader.samples(at: url), context: context)
        }
        if manager == nil { try await warmUp() }
        guard let manager else { throw TranscriberError.notLoaded }

        var state = try TdtDecoderState(decoderLayers: decoderLayers)
        let result = try await manager.transcribe(url, decoderState: &state, language: language)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
