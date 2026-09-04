import SwiftUI

/// Cleanup is the one setting that sends your words somewhere, so the pane is
/// built around making that legible: which provider, whether it runs on-device,
/// where the key lives, and exactly what the model is told to do.
struct CleanupPane: View {
    @ObservedObject var store: SettingsStore
    @StateObject private var keys = APIKeyState()
    @StateObject private var models = ModelListState()
    @StateObject private var s1 = S1ModelState()

    private var cleanup: CleanupSettings { store.settings.cleanup }

    var body: some View {
        SettingsPage(
            title: "Cleanup",
            subtitle: "Raw types your exact words. Cleaned runs them through a model first."
        ) {
            modeCards

            if cleanup.enabled {
                providerSection
                switch cleanup.provider {
                case .apple: appleStatusCard
                case .s1: s1StatusCard
                case .anthropic, .openai: credentialsCard
                }
                tuningCard
                if cleanup.provider.takesCustomPrompt {
                    promptSection
                }
            }
        }
        .onAppear {
            keys.refresh()
            loadModels()
            refreshS1()
        }
        .onChange(of: cleanup.enabled) { _, _ in loadModels() }
        .onChange(of: cleanup.provider) { _, _ in loadModels() }
        .onChange(of: cleanup.model) { _, _ in refreshS1() }
    }

    /// Only ask when there is something to ask on behalf of — no cleanup, or an
    /// on-device provider, means no request.
    private func loadModels() {
        guard cleanup.enabled else { return }
        // Empty means "whatever this provider defaults to", which reads in a
        // menu as nothing being selected at all. Name the default the moment
        // cleanup is switched on, so the picker always points at the model that
        // will actually run — including for settings written before it existed.
        if cleanup.model.isEmpty, let fallback = cleanup.provider.defaultModel {
            store.settings.cleanup.model = fallback
        }
        models.load(cleanup.provider)
        refreshS1()
    }

    private func refreshS1() {
        guard cleanup.provider == .s1, let variant = s1Variant else { return }
        s1.refresh(variant)
    }

    private var s1Variant: S1Variant? { S1Variant.find(cleanup.model) }

    // MARK: - Mode

    /// The choice, shown rather than described. Both cards run the same sentence
    /// through, so the difference between them is the only thing that varies —
    /// which is far more use than a switch labelled "clean up transcripts".
    private var modeCards: some View {
        HStack(alignment: .top, spacing: 12) {
            CleanupModeCard(
                title: "Raw",
                blurb: "Typed exactly as you said it.",
                symbol: "mic.fill",
                spoken: Self.spoken,
                output: Self.spoken,
                accented: false,
                selected: !cleanup.enabled
            ) {
                store.settings.cleanup.enabled = false
            }

            CleanupModeCard(
                title: "Cleaned",
                blurb: "Punctuated, with the ums taken out.",
                symbol: "sparkles",
                spoken: Self.spoken,
                output: Self.cleaned,
                accented: true,
                selected: cleanup.enabled
            ) {
                store.settings.cleanup.enabled = true
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: cleanup.enabled)
    }

    /// One utterance with the things cleanup fixes in it — filler words, a
    /// stutter, no capitals, no punctuation. The Raw card prints it back
    /// unchanged, which is the point: dictation is a passthrough.
    private static let spoken =
        "so um i think we should ship it friday and and do the writeup"
    private static let cleaned =
        "So I think we should ship it Friday, and do the write-up."

    // MARK: - Provider

    /// Unboxed, like the mode cards above it and the provider chips on the
    /// Squawk pane: the chips draw their own edges, so a card around them is a
    /// second border with nothing to say.
    private var providerSection: some View {
        SettingsSection(header: "Provider") {
            HStack(spacing: 10) {
                ForEach(LLMProvider.allCases) { provider in
                    ProviderOption(
                        provider: provider,
                        selected: cleanup.provider == provider,
                        available: Self.isAvailable(provider)
                    ) {
                        store.settings.cleanup.provider = provider
                        // The model name belongs to the vendor that was
                        // selected, so carrying it across would send OpenAI
                        // a Claude id and fail every request.
                        store.settings.cleanup.model = provider.defaultModel ?? ""
                    }
                }
            }
        }
    }

    private static func isAvailable(_ provider: LLMProvider) -> Bool {
        provider != .apple || AppleCleanupAvailability.isAvailable
    }

    // MARK: - s1-mini

    /// s1-mini's whole story is on this card: which weights, whether they're on
    /// the machine yet, and whether they cover the languages you dictate in.
    /// There is no key and no prompt, so there is nothing else to say.
    private var s1StatusCard: some View {
        SettingsCard(header: "On-device model") {
            SettingsRow(
                label: "Build",
                description: s1BuildDescription
            ) {
                Picker("", selection: $store.settings.cleanup.model) {
                    ForEach(S1Variant.all) { variant in
                        Text(variant.displayName).tag(variant.id)
                    }
                }
                .labelsHidden()
            }

            SettingsCustomRow(verticalPadding: 12) {
                HStack(alignment: .top, spacing: 9) {
                    StatusIndicator(status: s1Status)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(s1Headline)
                            .font(.system(size: 12, weight: .medium))
                        Text(s1Detail)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if case .downloading(let fraction) = s1.phase {
                            ProgressView(value: fraction)
                                .progressViewStyle(.linear)
                                .frame(maxWidth: 220)
                                .padding(.top, 3)
                        }
                    }
                    Spacer(minLength: 8)
                    if s1.phase.needsDownload, let variant = s1Variant {
                        Button("Download") { s1.fetch(variant) }
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    private var s1BuildDescription: String {
        guard let variant = s1Variant else {
            return "Pick the weights to run. Each is a separate download."
        }
        let spoken = LanguageSelection.displayNames(store.settings.languages)
        if !variant.covers(spoken) {
            let missing = spoken.filter { !variant.languages.contains($0) }
            return "⚠ These weights don't cover \(missing.joined(separator: ", ")). "
                + "Text in it comes back mangled rather than merely uncleaned."
        }
        if !variant.official {
            return "A community fine-tune, not one of Superwhisper's own. "
                + "\(variant.megabytes) MB."
        }
        return "\(variant.megabytes) MB, downloaded once and run on this Mac."
    }

    private var s1Status: CheckStatus {
        switch s1.phase {
        case .ready: return .ok
        case .failed(let why): return .fail(why)
        case .idle, .downloading: return .warn(s1Headline)
        }
    }

    private var s1Headline: String {
        switch s1.phase {
        case .ready: return "s1-mini is ready"
        case .downloading: return "Downloading the weights"
        case .idle: return "The weights aren't on this Mac yet"
        case .failed(let why): return why
        }
    }

    private var s1Detail: String {
        switch s1.phase {
        case .ready:
            return "Transcripts are cleaned on this Mac. No key, no network, no "
                + "per-word cost — and s1-mini can't answer a dictated question "
                + "by mistake, because it was trained until it couldn't answer at all."
        case .downloading:
            return "You can keep using parrot; cleanup falls back to the raw "
                + "transcript until this finishes."
        case .idle:
            return "Download them now, or leave it — the first cleanup pulls them, "
                + "and until they land the raw transcript is typed instead."
        case .failed:
            return "Cleanup falls back to the raw transcript. Try again, or pick "
                + "another provider."
        }
    }

    /// The row's second line carries the state of the list, so the control
    /// itself can stay one control wide whether it's a menu or a text field.
    private var modelDescription: String {
        if let error = models.error {
            return "Couldn't load the list — \(error). Type an id instead."
        }
        if let account = cleanup.provider.keychainAccount,
           !keys.source(for: account).hasKey {
            return "Add a key to pick from the models your account can reach."
        }
        return "From your \(cleanup.provider.displayName) account. Leave on the default if unsure."
    }

    // MARK: - Apple

    private var appleStatusCard: some View {
        SettingsCard(header: "On-device model") {
            SettingsCustomRow(verticalPadding: 12) {
                HStack(alignment: .top, spacing: 9) {
                    StatusIndicator(status: appleStatus)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(appleStatus == .ok
                            ? "Apple Intelligence is ready"
                            : appleStatus.message)
                            .font(.system(size: 12, weight: .medium))
                        Text(appleStatus == .ok
                            ? "Transcripts are cleaned on this Mac. Nothing is sent anywhere, "
                                + "and there is no key and no per-word cost."
                            : "Turn Apple Intelligence on in System Settings, or pick "
                                + "Anthropic or OpenAI above.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if appleStatus != .ok {
                        Button("Open Settings") {
                            PermissionActions.openAppleIntelligenceSettings()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var appleStatus: CheckStatus {
        AppleCleanupAvailability.unavailableReason.map(CheckStatus.warn) ?? .ok
    }

    // MARK: - API credentials

    @ViewBuilder
    private var credentialsCard: some View {
        if let account = cleanup.provider.keychainAccount {
            SettingsCard(header: "\(account.displayName) account") {
                SettingsCustomRow(verticalPadding: 12) {
                    APIKeyStatusRow(
                        account: account,
                        consequence: "Cleanup will fall back to the raw transcript "
                            + "until one is added.",
                        state: keys
                    )
                }

                SettingsRow(
                    label: "Model",
                    description: modelDescription
                ) {
                    ModelPicker(
                        provider: cleanup.provider,
                        model: $store.settings.cleanup.model,
                        hasKey: keys.source(for: account).hasKey,
                        list: models
                    )
                }

                if cleanup.provider == .openai {
                    SettingsRow(
                        label: "Reasoning effort",
                        description: "Reasoning models only. Anything above minimal "
                            + "trades latency for quality — mind the timeout."
                    ) {
                        Picker("", selection: $store.settings.cleanup.reasoningEffort) {
                            ForEach(ReasoningEffort.allCases) { effort in
                                Text(effort.displayName).tag(effort)
                            }
                        }
                        .labelsHidden()
                    }
                }
            }
        }
    }

    // MARK: - Tuning

    private var tuningCard: some View {
        SettingsCard(header: "When to run it") {
            SettingsRow(
                label: "Minimum words",
                description: "Below this, skip cleanup — “yes” doesn't need punctuation repair."
            ) {
                StepperSlider(
                    value: Binding(
                        get: { Double(store.settings.cleanup.minWords) },
                        set: { store.settings.cleanup.minWords = Int($0) }
                    ),
                    range: 0...30,
                    step: 1,
                    format: { $0 == 0 ? "always" : "\(Int($0)) words" }
                )
            }

            SettingsRow(
                label: "Timeout",
                description: "Past this, the raw transcript is typed instead."
            ) {
                StepperSlider(
                    value: $store.settings.cleanup.timeoutS,
                    range: 0.5...15,
                    step: 0.5,
                    format: { String(format: "%.1f s", $0) }
                )
            }
        }
    }

    // MARK: - Prompt

    private var promptSection: some View {
        SettingsSection(
            header: "Instructions",
            footer: "Your vocabulary and languages are appended to whatever is here, "
                + "so a custom prompt doesn't lose them."
        ) {
            VStack(alignment: .leading, spacing: 8) {
                CommittedText(text: $store.settings.cleanup.prompt) { draft in
                    PromptEditor(
                        text: draft,
                        placeholder: "Using the built-in prompt.",
                        minHeight: 130,
                        monospaced: true
                    )
                }

                HStack(spacing: 8) {
                    Button("Load the built-in prompt") {
                        store.settings.cleanup.prompt = CleanupPrompt.base
                    }
                    .controlSize(.small)

                    Button("Reset to default") {
                        store.settings.cleanup.prompt = ""
                    }
                    .controlSize(.small)
                    .disabled(store.settings.cleanup.prompt.isEmpty)
                }
            }
        }
    }
}

// MARK: - Mode card

/// One of the two ways parrot can type, with a worked example inside it.
private struct CleanupModeCard: View {
    let title: String
    let blurb: String
    let symbol: String
    /// Identical in both cards — it is the constant the comparison is made
    /// against, so it has to be visibly the same sentence.
    let spoken: String
    let output: String
    /// The cleaned card carries a warmer surface, so the two read as different
    /// kinds of thing at a glance and not just as two radio buttons.
    let accented: Bool
    let selected: Bool
    let select: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 12) {
                header
                transcript
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(surface)
            .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.cardCornerRadius, style: .continuous))
            // One ring, one width. Growing the border on selection shifts every
            // pixel inside it, which is what made the two cards look misaligned
            // — only the colour changes now.
            .overlay(
                RoundedRectangle(cornerRadius: SettingsMetrics.cardCornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Text(blurb)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 4)
            Image(systemName: selected ? "checkmark" : symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(selected ? .white : .secondary)
                .frame(width: 24, height: 24)
                .background(
                    Circle().fill(
                        selected ? Color.accentColor : Color.primary.opacity(0.12)
                    )
                )
        }
    }

    /// The result on top, the thing you actually said pinned underneath — so
    /// the eye lands on what differs before what doesn't.
    ///
    /// No border of its own: nested rounded rectangles each with a hairline
    /// read as a frame inside a frame. The fill is enough to separate it.
    private var transcript: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(output)
                .font(.system(size: 12))
                .foregroundStyle(selected ? .primary : .secondary)
                .multilineTextAlignment(.leading)
                .lineLimit(3, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)

            HStack(alignment: .top, spacing: 7) {
                MiniWaveform(tint: .secondary)
                    .padding(.top, 2)
                Text(spoken)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: SettingsMetrics.chipCornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: SettingsMetrics.panelCornerRadius, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
    }

    private var borderColor: Color {
        if selected { return .accentColor }
        return hovering ? Color.primary.opacity(0.18) : SettingsPalette.cardBorder
    }

    /// The card is the backdrop for the white transcript panel sitting on it, so
    /// it has to be darker than that panel. `controlBackgroundColor` is the same
    /// near-white as the panel in light mode, which made the panel disappear
    /// entirely on the plain card — a neutral wash is what gives it an edge.
    @ViewBuilder
    private var surface: some View {
        if accented {
            LinearGradient(
                colors: [
                    Color.accentColor.opacity(selected ? 0.18 : 0.07),
                    Color.purple.opacity(selected ? 0.13 : 0.05),
                    Color.pink.opacity(selected ? 0.10 : 0.04),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            Color.primary.opacity(selected ? 0.07 : 0.035)
        }
    }
}

// MARK: - Model list

/// Holds the provider's model list for the picker: fetched once per provider,
/// kept across pane switches, retried by hand when it fails. `CleanupModels`
/// caches a day behind this, so the usual visit doesn't hit the network at all.
@MainActor
final class ModelListState: ObservableObject {
    @Published private(set) var models: [CleanupModels.Model] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?

    /// What `models` currently describes. Nil after a failure, so the next
    /// attempt runs instead of being deduplicated away.
    private var loaded: LLMProvider?

    func load(_ provider: LLMProvider, force: Bool = false) {
        guard provider.keychainAccount != nil else { return }
        guard force || loaded != provider else { return }
        loaded = provider
        loading = true
        error = nil

        Task {
            do {
                let fetched = try await CleanupModels.fetch(for: provider, force: force)
                // The user may have switched providers mid-flight; a stale list
                // would be a list of the wrong vendor's models.
                guard loaded == provider else { return }
                models = fetched
            } catch {
                guard loaded == provider else { return }
                models = []
                self.error = "\(error)"
                loaded = nil
            }
            loading = false
        }
    }
}

/// Tracks whether s1-mini's weights are on the machine, and pulls them when
/// asked.
///
/// Separate from `ModelListState` because the two answer different questions: an
/// API provider's list is "what could this key reach", which needs the network
/// and nothing local; s1-mini's is "is 336 MB of weights on this disk", which
/// needs the disk and nothing else.
@MainActor
final class S1ModelState: ObservableObject {
    enum Phase: Equatable {
        case idle
        case downloading(Double)
        case ready
        case failed(String)

        /// Whether the card should offer a button. A failure counts: the retry
        /// is the same action.
        var needsDownload: Bool {
            switch self {
            case .idle, .failed: return true
            case .downloading, .ready: return false
            }
        }
    }

    @Published private(set) var phase: Phase = .idle

    /// What `phase` currently describes. Switching builds mid-download would
    /// otherwise report the old one's progress against the new one's name.
    private var subject: S1Variant?

    func refresh(_ variant: S1Variant) {
        if case .downloading = phase, subject == variant { return }
        subject = variant
        phase = variant.isDownloaded ? .ready : .idle
    }

    func fetch(_ variant: S1Variant) {
        subject = variant
        phase = .downloading(0)
        Task {
            do {
                // The handler runs on whichever queue the downloader is using,
                // so every report hops back before it touches `phase`.
                try await S1Runtime.shared.warmUp(variant) { fraction in
                    Task { @MainActor in
                        self.set(.downloading(fraction), for: variant)
                    }
                }
                set(.ready, for: variant)
            } catch {
                let detail = (error as? CleanerError)?.description ?? "\(error)"
                set(.failed(detail), for: variant)
            }
        }
    }

    /// Drops anything that arrives for a build the pane has since moved off.
    private func set(_ phase: Phase, for variant: S1Variant) {
        guard subject == variant else { return }
        self.phase = phase
    }
}

/// Picks the cleanup model from what the account can actually reach, with the
/// text field kept as the way out — a model too new for the list endpoint, a
/// gateway that doesn't implement it, or no key yet all end up here.
/// Shared with the Squawk pane: both panes pick an API model the same way, and
/// a second copy would drift the moment one of them gained a fix.
struct ModelPicker: View {
    let provider: LLMProvider
    @Binding var model: String
    let hasKey: Bool
    @ObservedObject var list: ModelListState

    /// Chosen from the menu rather than stored; the NUL prefix keeps them from
    /// colliding with any real model id.
    private static let customTag = "\u{0}custom"
    private static let refreshTag = "\u{0}refresh"

    @State private var typing = false

    var body: some View {
        HStack(spacing: 5) {
            if usesTextField {
                CommittedText(text: $model) { draft in
                    TextField(provider.defaultModel ?? "", text: draft)
                        .textFieldStyle(.roundedBorder)
                }
            } else {
                Picker("", selection: selection) { options }
                    .labelsHidden()
            }

            if list.loading {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
                    .frame(width: 14)
            } else if list.error != nil {
                Button {
                    list.load(provider, force: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Try loading the model list again")
            } else if typing, !list.models.isEmpty {
                Button {
                    typing = false
                } label: {
                    Image(systemName: "list.bullet")
                }
                .buttonStyle(.borderless)
                .help("Choose from your account's models")
            }
        }
    }

    private var usesTextField: Bool {
        typing || !hasKey || list.error != nil
    }

    /// A picker with no matching tag shows an empty menu button and refuses to
    /// look selected however many times you pick something. Settings written
    /// before the default was seeded still hold an empty string, so resolve it
    /// here too rather than trusting the store to have been through `loadModels`.
    private var selected: String {
        model.isEmpty ? (provider.defaultModel ?? "") : model
    }

    private var selection: Binding<String> {
        Binding(
            get: { selected },
            set: { new in
                switch new {
                case Self.customTag: typing = true
                case Self.refreshTag: list.load(provider, force: true)
                default: model = new
                }
            }
        )
    }

    @ViewBuilder
    private var options: some View {
        // The selected model always has a row of its own, whether the list has
        // arrived yet, is missing it because the account no longer offers it,
        // or never had it because it was typed in by hand.
        if !list.models.contains(where: { $0.id == selected }) {
            Text(selected).tag(selected)
            Divider()
        }

        ForEach(list.models) { model in
            Text(model.displayName).tag(model.id)
        }

        if !list.models.isEmpty {
            Divider()
            // The list is a day-old cache, so a model released this morning
            // isn't in it. This is the way to ask again without waiting.
            Text("Refresh list").tag(Self.refreshTag)
        }
        Text("Custom…").tag(Self.customTag)
    }
}

// MARK: - Provider option

/// Shared with the Squawk pane.
struct ProviderOption: View {
    let provider: LLMProvider
    let selected: Bool
    let available: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                    Text(provider.displayName)
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 0)
                    // Unavailable is not the same as unselectable: the reason
                    // is only visible once it's picked, and hiding the option
                    // would leave the user wondering where it went.
                    if !available {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }
                }
                Text(provider.blurb)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(9)
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
            .background(shape.fill(selected ? Color.accentColor.opacity(0.10) : SettingsPalette.keycapFill))
            // One ring, one width — the same rule the sample cards and the
            // hotkey caps follow. The accent colour and the tinted fill already
            // say which one is picked; tripling the border on top of that made
            // the chosen chip a visibly heavier object than its neighbours,
            // which is one signal too many for a three-way choice.
            .overlay(
                shape.strokeBorder(
                    selected ? Color.accentColor : SettingsPalette.keycapBorder,
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.28, dampingFraction: 0.75), value: selected)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SettingsMetrics.panelCornerRadius, style: .continuous)
    }

    private var symbol: String {
        switch provider {
        case .apple: return "apple.logo"
        case .s1: return "cpu"
        case .anthropic: return "cloud"
        case .openai: return "cloud"
        }
    }
}

