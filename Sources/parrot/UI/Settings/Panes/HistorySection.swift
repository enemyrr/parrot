import AppKit
import SwiftUI

/// The transcripts, on the Home page. A section rather than a pane: "what did
/// I just dictate?" is the question the window gets opened for, so the answer
/// shouldn't be a sidebar click away.
///
/// One card per transcript. Sorting and deleting hide behind the ellipsis,
/// searching appears only once there is enough to search, and the switches
/// that govern storage live under Advanced.
struct HistorySection: View {
    @ObservedObject var store: SettingsStore
    @StateObject private var data = HistoryData()

    @State private var confirmingClearHistory = false

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.labelSpacing) {
            header

            if store.settings.history.enabled {
                list
                footer
            } else {
                offCard
            }
        }
        .onAppear { data.reload(settings: store.settings) }
        // Turning history on above (or under Advanced) has to bring the list
        // to life without a pane switch in between.
        .onChange(of: store.settings.history.enabled) { _, _ in
            data.reload(settings: store.settings)
        }
        .confirmationDialog(
            "Delete every transcript?",
            isPresented: $confirmingClearHistory
        ) {
            Button("Delete", role: .destructive) {
                data.clearHistory(settings: store.settings)
            }
        } message: {
            Text("\(ParrotPaths.historyFile.path) will be emptied. This can't be undone. "
                + "Usage totals are kept in a separate file and aren't affected.")
        }
    }

    // MARK: - Header

    /// The same label every other group on the page wears, with its controls
    /// parked at the end. It used to be 13pt semibold sentence case, which made
    /// the one section anybody scrolls to the one that didn't look like the
    /// others.
    private var header: some View {
        SettingsGroupLabel(title: "History") {
            // Menu first, search after — the reading order of the screenshot
            // this layout follows, and it keeps the field against the card edge.
            if store.settings.history.enabled {
                menu
            }

            if store.settings.history.enabled, data.totalEntries > HistoryData.searchThreshold {
                SearchField(text: $data.query, placeholder: "Search transcripts")
                    .frame(width: 200)
            }
        }
    }

    private var menu: some View {
        Menu {
            Picker("Sort", selection: $data.newestFirst) {
                Text("Latest first").tag(true)
                Text("Earliest first").tag(false)
            }
            .pickerStyle(.inline)

            Divider()

            Button("Delete all…", role: .destructive) {
                confirmingClearHistory = true
            }
            .disabled(data.totalEntries == 0)
        } label: {
            // A bare glyph on its own glass disc, sized to sit flush with the
            // search capsule beside it. `ellipsis.circle` would draw a ring
            // inside the disc — a circle in a circle.
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .glassChip(in: Circle(), interactive: true)
                .contentShape(Circle())
        }
        // Plain, not borderless-button: that style paints its own bezel on
        // hover, which lands on top of the glass disc.
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Sort and manage history")
        .accessibilityLabel("History options")
    }

    // MARK: - List

    /// Each transcript on its own card, grouped under day headings.
    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            if data.items.isEmpty {
                Text(emptyMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 18)
            } else {
                ForEach(Array(data.items.enumerated()), id: \.element.id) { index, item in
                    switch item.kind {
                    case .day(let label):
                        DayHeaderRow(label: label, isFirst: index == 0)
                    case .entry(let entry):
                        TranscriptRow(entry: entry)
                    }
                }
            }

            if data.hasMore {
                Button("Show \(data.nextPageSize) more") { data.showMore() }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 4)
            }
        }
    }

    private var emptyMessage: String {
        data.query.isEmpty
            ? "Nothing dictated yet. Hold the key and talk."
            : "No transcripts match “\(data.query)”."
    }

    @ViewBuilder
    private var footer: some View {
        if data.totalEntries > 0 {
            let shown = "Showing \(data.shownCount) of \(data.matchCount.formatted())"
            SettingsGroupFooter(text: data.query.isEmpty
                ? "\(shown). Click a transcript to expand it. Everything stays on this Mac."
                : "\(shown) matching. Click a transcript to expand it.")
        }
    }

    /// History off isn't an error, but the section can't silently vanish
    /// either — that reads as a bug to anyone who remembers it being here.
    private var offCard: some View {
        SettingsCard {
            SettingsRow(
                label: "History is off",
                description: "Transcripts aren't being kept. Turn it on to see them here."
            ) {
                Toggle("", isOn: $store.settings.history.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
        }
    }
}

/// "Today", "Yesterday", a weekday or a date above a run of cards.
private struct DayHeaderRow: View {
    let label: String
    var isFirst = false

    var body: some View {
        Text(label)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.leading, SettingsMetrics.labelInset)
            .padding(.top, isFirst ? 2 : 10)
    }
}

/// The transcript, then where it went and when. Click to expand; copy on hover.
private struct TranscriptRow: View {
    let entry: TranscriptEntry

    @State private var hovering = false
    @State private var expanded = false
    @State private var copied = false

    private var showsRaw: Bool { entry.cleaned && entry.raw != entry.text }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SettingsMetrics.cardCornerRadius, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(entry.text)
                    .font(.system(size: 13))
                    .lineLimit(expanded ? nil : 2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                copyButton
            }

            metaLine

            if expanded, showsRaw {
                VStack(alignment: .leading, spacing: 3) {
                    Text("BEFORE CLEANUP")
                        .font(.system(size: 9, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(.tertiary)
                    Text(entry.raw)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape.fill(SettingsPalette.cardBackground)
            shape.fill(Color.primary.opacity(hovering ? 0.025 : 0))
        }
        .overlay(shape.strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.04), radius: 1.5, y: 1)
        .contentShape(shape)
        .onHover { hovering = $0 }
        .onTapGesture {
            withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() }
        }
    }

    /// Copy rather than re-inject: focus has long since moved on. Its own
    /// button, since clicking the card expands it.
    private var copyButton: some View {
        Button(action: copy) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 10))
                .foregroundStyle(copied ? Color.green : .secondary)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(copied || hovering ? 1 : 0)
        .help("Copy this transcript")
        .accessibilityLabel("Copy transcript")
    }

    /// App and relative time on the left, the details on the right.
    private var metaLine: some View {
        HStack(spacing: 5) {
            if let app = entry.app {
                let identity = AppCatalog.identity(for: app)
                AppIcon(identity: identity, size: 14)
                Text(identity.name)
                    .lineLimit(1)
                separator
            }

            TimelineView(.everyMinute) { context in
                Text(Self.relativeStamp(entry.at, now: context.date))
                    .monospacedDigit()
            }
            .help(entry.at.formatted(date: .abbreviated, time: .shortened))

            if entry.latched {
                Image(systemName: "lock.fill")
                    .help("Recorded hands-free")
                    .accessibilityLabel("hands-free")
            }
            if entry.cleaned {
                Image(systemName: "sparkles")
                    .help(showsRaw ? "Cleaned up — click to see the raw text" : "Cleaned up")
                    .accessibilityLabel("cleaned up")
            }

            Spacer(minLength: 8)

            Group {
                if expanded {
                    Text(Self.modelLabel(entry.model))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    separator
                }
                Text(Stats.duration(entry.seconds))
                separator
                Text("\(StatsStore.wordCount(entry.text)) words")
            }
            .foregroundStyle(.tertiary)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private var separator: some View {
        Text("·").foregroundStyle(.tertiary)
    }

    /// "3m ago" within the hour, "2h ago" within the day, the clock time
    /// before that (the day heading carries the date).
    private static func relativeStamp(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes)m ago" }
        if Calendar.current.isDate(date, inSameDayAs: now) { return "\(minutes / 60)h ago" }
        return DateFormatter.menuStamp.string(from: date)
    }

    private static func modelLabel(_ id: String) -> String {
        ModelRegistry.find(id)?.displayName ?? id
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.text, forType: .string)
        withAnimation(.easeOut(duration: 0.15)) { copied = true }
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            withAnimation(.easeOut(duration: 0.25)) { copied = false }
        }
    }
}

/// A plain field with a magnifier and a clear button. `.searchable` belongs to
/// a navigation container this window doesn't have, and a bare `TextField`
/// gives no hint that typing filters the list under it.
private struct SearchField: View {
    @Binding var text: String
    let placeholder: String

    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)

            if !text.isEmpty {
                Button {
                    text = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassChip(in: Capsule(style: .continuous))
    }
}

/// One item in the list: either a transcript or the day heading above a run of
/// them.
private struct HistoryItem: Identifiable {
    enum Kind {
        case day(String)
        case entry(TranscriptEntry)
    }

    /// Derived from content, not position. Searching and flipping the sort
    /// rebuild this list with the same rows in different places; a positional
    /// id would hand a row's expanded state to whatever transcript landed
    /// there instead.
    let id: String
    let kind: Kind
}

/// Reads the on-disk store for the section. Kept out of the view so opening
/// the window doesn't re-read the file on every redraw.
@MainActor
private final class HistoryData: ObservableObject {
    static let pageSize = 12
    /// Below this, a search field is more chrome than help — the whole list is
    /// already on screen.
    static let searchThreshold = 8

    @Published private(set) var totalEntries = 0
    @Published private(set) var items: [HistoryItem] = []
    @Published private(set) var matchCount = 0
    @Published private(set) var shownCount = 0
    @Published private(set) var hasMore = false

    /// Typing filters the list, so a new query starts from the top page again.
    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            visible = Self.pageSize
            rebuild()
        }
    }

    /// Flipping the sort keeps the query but starts paging over again — the
    /// first page of the other end, not page four of it.
    @Published var newestFirst = true {
        didSet {
            guard newestFirst != oldValue else { return }
            visible = Self.pageSize
            rebuild()
        }
    }

    /// Newest first, as `TranscriptStore.all()` returns them.
    private var entries: [TranscriptEntry] = []
    private var matches: [TranscriptEntry] = []
    private var visible = pageSize

    var nextPageSize: Int { min(Self.pageSize * 2, matchCount - shownCount) }

    func reload(settings: Settings) {
        let store = TranscriptStore(settings: settings.history)
        // `all()` is already newest first — take from the front, don't re-sort.
        entries = store.all()
        totalEntries = entries.count
        rebuild()
    }

    func showMore() {
        visible += Self.pageSize * 2
        rebuild()
    }

    func clearHistory(settings: Settings) {
        try? TranscriptStore(settings: settings.history).clear()
        reload(settings: settings)
    }

    // MARK: - Private

    private func rebuild() {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        matches = needle.isEmpty
            ? entries
            : entries.filter {
                $0.text.lowercased().contains(needle) || $0.raw.lowercased().contains(needle)
            }
        if !newestFirst { matches.reverse() }
        matchCount = matches.count

        let shown = matches.prefix(visible)
        shownCount = shown.count
        hasMore = matchCount > shownCount

        // Headings come from walking the (already sorted) list and noticing the
        // label change, rather than a Dictionary group — that would lose the
        // order the whole section depends on.
        var built: [HistoryItem] = []
        var currentDay: String?
        for entry in shown {
            let label = Self.dayLabel(entry.at)
            if label != currentDay {
                built.append(HistoryItem(id: "day-\(label)", kind: .day(label)))
                currentDay = label
            }
            // `at` is stamped by Date() per transcript, so it identifies one.
            built.append(HistoryItem(
                id: "entry-\(entry.at.timeIntervalSince1970)",
                kind: .entry(entry)
            ))
        }
        items = built
    }

    private static func dayLabel(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: date),
            to: calendar.startOfDay(for: now)
        ).day ?? 0
        if days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}
