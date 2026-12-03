import Foundation
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

/// Cleanup via s1-mini, a Qwen3-0.6B fine-tune that does nothing but normalize
/// speech-to-text output.
///
/// The other providers are general chat models, and `CleanupPrompt.base` spends
/// a sentence asking them not to answer the transcript. They answer it anyway:
/// dictate "what time does the shop close" and a small instruction-tuned model
/// hands back an opening hour instead of a question mark. No wording fixes
/// that, because answering is what the model was tuned to do.
///
/// s1-mini was trained on one mapping — raw transcript to written text — and
/// the model card records that it has no instruction-following left. There is
/// no answer for it to give. It is also a twentieth the size of the on-device
/// chat model it replaces, so the cleanup step stops being the slowest part of
/// a dictation.
///
/// The cost is that it takes no instructions at all: the prompt from the
/// Cleanup pane, the vocabulary, and the language list all go nowhere. The
/// wordlist still runs after cleanup in `DictationPipeline`, so terms it would
/// have been told to preserve are restored either way.
struct S1Cleaner: TextCleaner {
    let name = "s1-mini (on-device)"
    private let variant: S1Variant

    init(model: String) {
        self.variant = S1Variant.resolve(model)
    }

    func clean(_ text: String, context: CleanupContext) async throws -> String {
        try await S1Runtime.shared.normalize(
            text,
            control: S1ControlLine.forCleanup(context),
            variant: variant
        )
    }
}

// MARK: - Variants

/// A published conversion of s1-mini, in the MLX format the runtime loads.
///
/// The list is fixed rather than fetched: there is no endpoint that says which
/// Hugging Face repositories hold a working s1-mini, and a wrong id costs a
/// several-hundred-megabyte download that fails at the end. The Cleanup pane
/// keeps a field for typing an id by hand, which is the way out.
struct S1Variant: Identifiable, Equatable, Sendable {
    /// The Hugging Face repository, and the value stored in `cleanup.model`.
    let id: String
    let displayName: String
    /// Languages the weights were trained to normalize, as display names.
    let languages: [String]
    /// Download size, for the pane to name before someone commits to it.
    let megabytes: Int
    /// Whether this comes from the people who trained s1-mini. A community
    /// fine-tune is worth having and worth labelling.
    let official: Bool

    /// 4-bit is half the download and half the resident memory, and it decodes
    /// no faster: on a 52-word dictation the two are within noise of each other,
    /// because the work is dominated by the same number of forward passes. What
    /// it costs is content. On longer input it drops words that were in the
    /// transcript — "the invoice for two thousand five hundred kronor" comes
    /// back as "the invoice for kronor", reproducibly, while 8-bit keeps the
    /// number. A dropped figure is worse than a missing comma, so this is the
    /// choice for someone short of disk, not the default.
    static let english4bit = S1Variant(
        id: "mlx-community/S1-mini-MLX-4bit",
        displayName: "English (4-bit)",
        languages: ["English"],
        megabytes: 336,
        official: true
    )

    /// The default: the smallest build that doesn't lose content.
    static let english8bit = S1Variant(
        id: "mlx-community/S1-mini-MLX-8bit",
        displayName: "English (8-bit)",
        languages: ["English"],
        megabytes: 633,
        official: true
    )

    static let swedish = S1Variant(
        id: "johrell/S1-mini-sv",
        displayName: "Swedish and English (8-bit)",
        languages: ["Swedish", "English"],
        megabytes: 633,
        official: false
    )

    static let all: [S1Variant] = [english8bit, english4bit, swedish]

    static func find(_ id: String) -> S1Variant? {
        all.first { $0.id == id }
    }

    /// The variant a settings value names, or the default when it names nothing
    /// known. Settings written before a build existed, and settings hand-edited
    /// to a typo, both land here rather than leaving cleanup switched on with
    /// nothing to run.
    static func resolve(_ id: String) -> S1Variant {
        find(id) ?? .english8bit
    }

    /// Whether the weights cover every language the user dictates in.
    ///
    /// A miss is not an error — s1-mini normalizes an unknown language into
    /// something, and `CleanupGuard` catches the wilder failures — but it is
    /// worth a warning in the pane, because the failure looks like the
    /// dictation itself having gone wrong.
    func covers(_ spoken: [String]) -> Bool {
        spoken.allSatisfy { languages.contains($0) }
    }

    /// Whether the weights are already on disk, so the Cleanup pane can offer a
    /// download rather than start one behind someone's back.
    ///
    /// Looks for the weights file itself, not the repository directory: a
    /// download that failed halfway leaves the directory there, and offering
    /// "Ready" for weights that don't exist is worse than offering the button
    /// twice.
    var isDownloaded: Bool {
        let snapshots = Self.cacheDirectory
            .appendingPathComponent("models--\(id.replacingOccurrences(of: "/", with: "--"))")
            .appendingPathComponent("snapshots")
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: snapshots, includingPropertiesForKeys: nil
        )) ?? []
        return contents.contains {
            FileManager.default.fileExists(
                atPath: $0.appendingPathComponent("model.safetensors").path
            )
        }
    }

    /// Where the Hugging Face tools keep their cache, so weights pulled by the
    /// Python client or by another app are found rather than pulled again.
    static var cacheDirectory: URL {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["HF_HUB_CACHE"] {
            return URL(fileURLWithPath: explicit)
        }
        if let home = env["HF_HOME"] {
            return URL(fileURLWithPath: home).appendingPathComponent("hub")
        }
        return URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".cache/huggingface/hub")
    }
}

// MARK: - Control line

/// The first line of every s1-mini prompt, carrying the three settings the
/// model was trained to read.
enum S1ControlLine {
    /// Builds the line from the style parrot already resolved for the app in
    /// front. `Tone` and `Styling` are close enough to map directly, except for
    /// `excited`, which is a different axis entirely — it asks for exclamation
    /// marks, not for informality — and lands on the nearest neighbour.
    static func forCleanup(_ context: CleanupContext) -> String {
        let styling: String
        switch context.category?.tone {
        case .formal: styling = "formal"
        case .casual: styling = "casual"
        case .excited: styling = "semi-casual"
        case nil: styling = "semi-formal"
        }
        // `Structure: lists` forces every transcript into a list. The default
        // already breaks an enumeration out into one, which is what the base
        // prompt asks the other providers for.
        return "[Styling: \(styling)] [Structure: prose] [Context: general]"
    }
}

// MARK: - Runtime

/// Holds the loaded weights, so the model is read off disk once rather than on
/// every dictation.
///
/// An actor rather than a value passed around: the daemon, `parrot transcribe`
/// and the settings window all reach the same cleaner, and 633 MB of weights
/// loaded three times is three times the memory for no gain.
actor S1Runtime {
    static let shared = S1Runtime()

    /// The exact system prompt from the model card. It is part of the training
    /// data, not an instruction the model interprets, so it is not editable and
    /// not translated.
    static let systemPrompt = """
        You are a text normalizer for speech-to-text transcripts. The input \
        begins with a control line specifying the styling, structure, and \
        context settings; clean the transcript to match those settings and \
        output only the cleaned text.
        """

    private var loaded: (variant: S1Variant, container: ModelContainer)?
    /// Whether the loaded weights have run one generation yet. See `prime`.
    private var primed = false

    /// What MLX may keep in its buffer cache between generations.
    ///
    /// Unbounded by default, and a daemon that cleans one sentence at a time
    /// gains nothing from it: the cache grew to hold every intermediate of the
    /// longest dictation so far and kept it for the life of the process. A
    /// few dozen megabytes still covers a sentence's worth of reuse.
    private static let cacheLimit = 48 * 1024 * 1024
    /// Deduplicates concurrent loads. Two dictations in the first second of the
    /// daemon's life must not each start a download, and the daemon's own
    /// background warm-up must not race the settings window's Download button.
    private var loading: (variant: S1Variant, task: Task<ModelContainer, Error>)?

    /// Loads the weights, downloading them first if they aren't on disk.
    ///
    /// Progress is reported for the download only; the load itself is fast
    /// enough not to need a bar. Weights go to `~/.cache/huggingface`, the
    /// location the Hugging Face command-line tools use, so a model already
    /// pulled for something else is not pulled again.
    func warmUp(
        _ variant: S1Variant,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let container = try await container(for: variant, progress: progress)
        await prime(container)
    }

    /// Runs one throwaway generation so the first real dictation doesn't pay
    /// for it.
    ///
    /// Loading only maps the weights. The Metal kernels are built the first
    /// time each one runs, and with the default three-second cleanup budget
    /// that first run regularly lost the race: the first dictation after
    /// launch waited the full timeout and then got the raw transcript anyway.
    private func prime(_ container: ModelContainer) async {
        guard !primed else { return }
        primed = true
        let started = Date()
        _ = try? await generate(
            "so um this is a quick test of the microphone",
            control: "[Styling: casual] [Structure: prose] [Context: general]",
            container: container,
            maxTokens: 12
        )
        MLX.Memory.clearCache()
        FileHandle.standardError.write(Data(
            String(format: "s1-mini primed in %.2fs\n", Date().timeIntervalSince(started)).utf8
        ))
    }

    /// Whether the weights are loaded and a dictation would not wait on them.
    func isLoaded(_ variant: S1Variant) -> Bool {
        loaded?.variant == variant
    }

    func normalize(_ text: String, control: String, variant: S1Variant) async throws -> String {
        let container = try await container(for: variant, progress: nil)
        await prime(container)
        return try await generate(text, control: control, container: container, maxTokens: Self.maxTokens(for: text))
    }

    private func generate(
        _ text: String,
        control: String,
        container: ModelContainer,
        maxTokens: Int
    ) async throws -> String {
        let session = ChatSession(
            container,
            instructions: Self.systemPrompt,
            // Greedy. The model card is explicit that this is a deterministic
            // transformation, and two identical dictations must clean alike.
            generateParameters: GenerateParameters(
                maxTokens: maxTokens,
                temperature: 0
            ),
            // Qwen3's template emits an empty `<think></think>` block for this,
            // which is the prefix s1-mini was trained behind. Leaving thinking
            // on returns nothing at all.
            additionalContext: ["enable_thinking": false]
        )
        return try await session.respond(to: "\(control)\n\(text)")
    }

    /// The model card's budget: about 1.3 times the input, plus a little.
    /// Output length tracks input length closely, so a cap near the input's
    /// size costs nothing and stops a repetition loop from running to the
    /// context limit while someone waits for their words.
    static func maxTokens(for text: String) -> Int {
        // Four characters per token is the usual English approximation, and
        // erring low here would truncate the transcript.
        let estimated = max(1, text.count / 3)
        return Int(Double(estimated) * 1.3) + 32
    }

    private func container(
        for variant: S1Variant,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> ModelContainer {
        if let loaded, loaded.variant == variant { return loaded.container }
        if let loading, loading.variant == variant { return try await loading.task.value }

        // A different variant means the old weights are dead. Drop them before
        // the new ones land rather than holding both.
        loaded = nil
        primed = false
        MLX.Memory.cacheLimit = Self.cacheLimit
        let task = Task { () throws -> ModelContainer in
            try await #huggingFaceLoadModelContainer(
                configuration: ModelConfiguration(id: variant.id)
            ) { p in
                progress?(p.fractionCompleted)
            }
        }
        loading = (variant, task)

        do {
            let container = try await task.value
            loading = nil
            loaded = (variant, container)
            return container
        } catch {
            loading = nil
            throw CleanerError.unavailable(
                "couldn't load \(variant.id) — \(error.localizedDescription)"
            )
        }
    }
}
