import SwiftUI
import TalosOrchestration

/// Chat History: the chosen project's sessions, newest first, filterable by
/// sub-function and outcome and searchable across their content. A session
/// opens into its read-only transcript in the same content area — no third
/// column, so the shell's layout at 200% text is unchanged.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
/// https://github.com/CalixtoTheBugHunter/talos/wiki/App-Shell-and-Navigation#every-surface-placed
public struct ChatHistoryView: View {
    public typealias PageLoader = @Sendable (URL, SessionHistoryQuery, Int, SessionHistoryCursor?) async throws
        -> SessionHistoryPage
    public typealias TranscriptLoader = @Sendable (URL, UUID) async throws -> ChatHistoryTranscript

    @Bindable private var viewModel: ChatHistoryViewModel
    private let projectRoot: URL?
    private let reloadToken: Int
    private let onChooseProject: () -> Void
    private let onOpenSessions: () -> Void
    private let loadPage: PageLoader
    private let loadTranscript: TranscriptLoader
    @State private var selectedRow: ChatHistoryRow.ID?
    @State private var openedRow: ChatHistoryRow?
    @FocusState private var isListFocused: Bool

    /// `reloadToken` changes when a session is recorded, so the list reloads on
    /// that event rather than on a timer. A search re-queries on each change,
    /// and the newer query cancels the older one — no debounce timer.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-States-and-Feedback#nothing-polls
    public init(
        viewModel: ChatHistoryViewModel,
        projectRoot: URL?,
        reloadToken: Int,
        onChooseProject: @escaping () -> Void,
        onOpenSessions: @escaping () -> Void,
        loadPage: @escaping PageLoader,
        loadTranscript: @escaping TranscriptLoader
    ) {
        self.viewModel = viewModel
        self.projectRoot = projectRoot
        self.reloadToken = reloadToken
        self.onChooseProject = onChooseProject
        self.onOpenSessions = onOpenSessions
        self.loadPage = loadPage
        self.loadTranscript = loadTranscript
    }

    private struct LoadKey: Equatable {
        let projectRoot: URL?
        let filter: ChatHistoryFilter
        let reloadToken: Int
    }

    public var body: some View {
        Group {
            if let openedRow, let projectRoot {
                let loadTranscript = loadTranscript
                ChatHistoryTranscriptView(
                    row: openedRow,
                    loadTranscript: { try await loadTranscript(projectRoot, $0) },
                    onBack: closeTranscript
                )
            } else {
                VStack(spacing: 0) {
                    filterBar
                    Divider()
                    content
                }
                .navigationTitle("Chat History")
            }
        }
        // On the container, so returning from a transcript does not reload
        // the list and lose the pages already shown.
        .task(id: LoadKey(projectRoot: projectRoot, filter: viewModel.filter, reloadToken: reloadToken)) {
            guard let projectRoot else {
                viewModel.showEmpty(.noProject)
                return
            }
            await viewModel.load(
                projectName: projectRoot.lastPathComponent,
                filter: viewModel.filter,
                from: pageProvider(projectRoot)
            )
        }
        // A transcript belongs to the project it was opened from. A session
        // recorded meanwhile reloads the list behind it and never closes it.
        .onChange(of: projectRoot) { openedRow = nil }
    }

    private func pageProvider(_ projectRoot: URL) -> ChatHistoryPageProvider {
        let loadPage = loadPage
        return { query, limit, cursor in try await loadPage(projectRoot, query, limit, cursor) }
    }

    private func open(_ id: ChatHistoryRow.ID?) {
        guard let id, case let .ready(rows) = viewModel.state else { return }
        openedRow = rows.first { $0.id == id }
    }

    /// Focus returns to the list the user left, on the row they opened.
    private func closeTranscript() {
        openedRow = nil
        isListFocused = true
    }

    // MARK: Filters

    /// One row when it fits, stacked when it does not — at 200% text the
    /// controls wrap rather than clip.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-Accessibility#text-size
    private var filterBar: some View {
        VStack(alignment: .leading) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    projectControls
                    Spacer()
                    pickers
                }
                VStack(alignment: .leading) {
                    projectControls
                    pickers
                }
            }
            HStack {
                TextField("Search session content", text: $viewModel.filter.searchText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search session content")
                    .accessibilityHint("Shows only sessions whose output or tool calls contain every word")
                refreshIndicator
            }
        }
        .padding()
    }

    /// Always laid out and only shown while a reload runs behind the rows, so
    /// typing does not shift the field.
    private var refreshIndicator: some View {
        HStack {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(verbatim: "Updating results")
                .foregroundStyle(.secondary)
        }
        .opacity(viewModel.isRefreshing ? 1 : 0)
        .accessibilityHidden(!viewModel.isRefreshing)
    }

    private var projectControls: some View {
        HStack {
            Text(verbatim: projectRoot.map { "Project: \($0.lastPathComponent)" } ?? "No project chosen")
            Button("Choose project folder…", action: onChooseProject)
                .accessibilityHint("Chooses the project Chat History, the Monitor, and Sessions show")
        }
    }

    /// Labeled explicitly: macOS exposes only a popup's value to VoiceOver.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-Accessibility#voiceover
    @ViewBuilder
    private var pickers: some View {
        Picker("Sub-function", selection: $viewModel.filter.subFunction) {
            ForEach(MonitorSubFunctionFilter.allCases) { filter in
                Text(verbatim: filter.title).tag(filter)
            }
        }
        .fixedSize()
        .accessibilityLabel("Sub-function")
        Picker("Outcome", selection: $viewModel.filter.outcome) {
            ForEach(ChatHistoryOutcomeFilter.allCases) { filter in
                Text(verbatim: filter.title).tag(filter)
            }
        }
        .fixedSize()
        .accessibilityLabel("Outcome")
    }

    // MARK: States

    /// A `List` must not be wrapped in a `maxHeight: .infinity` frame, which
    /// drives an AppKit table layout loop that hangs the window.
    @ViewBuilder
    private var content: some View {
        switch viewModel.state {
        case let .empty(reason):
            emptyState(reason)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loading:
            HStack {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(verbatim: "Reading this project's session history.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .ready(rows):
            readyList(rows)
        case let .failed(message):
            HStack {
                Image(systemName: "exclamationmark.triangle")
                    .accessibilityHidden(true)
                Text(verbatim: message)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Arrow keys move through rows; Return or a double-click opens one, and
    /// VoiceOver offers the same as a named action on each row.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-Interaction-and-Keyboard#no-mouse-only-paths
    private func readyList(_ rows: [ChatHistoryRow]) -> some View {
        VStack(spacing: 0) {
            List(selection: $selectedRow) {
                Section("Sessions, newest first") {
                    ForEach(rows) { row in
                        sessionRow(row)
                            .tag(row.id)
                    }
                }
            }
            .focused($isListFocused)
            .contextMenu(forSelectionType: ChatHistoryRow.ID.self) { _ in
                EmptyView()
            } primaryAction: { ids in
                open(ids.first)
            }
            Divider()
            listFooter
        }
    }

    private var listFooter: some View {
        HStack {
            Button("Open transcript") { open(selectedRow) }
                .disabled(selectedRow == nil)
                .accessibilityHint("Opens the selected session's transcript")
            Spacer()
            if viewModel.loadMoreFailed {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                        .accessibilityHidden(true)
                    Text(verbatim: ChatHistoryViewModel.loadMoreFailedCopy)
                }
            } else if viewModel.hasMore, let projectRoot {
                Button(viewModel.isLoadingMore ? "Loading…" : "Load more sessions") {
                    Task { await viewModel.loadMore(from: pageProvider(projectRoot)) }
                }
                .disabled(viewModel.isLoadingMore || viewModel.isRefreshing)
            }
        }
        .padding()
    }

    /// One accessibility element per session, so VoiceOver reads every field
    /// together. Nothing here is distinguished by colour.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-Accessibility#never-by-color-alone
    private func sessionRow(_ row: ChatHistoryRow) -> some View {
        VStack(alignment: .leading) {
            Text(verbatim: row.title)
            Text(verbatim: row.outcomeSummary)
            Group {
                Text(verbatim: row.startedSummary)
                Text(verbatim: row.projectSummary)
                Text(verbatim: row.tokensSummary)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: row.accessibilityLabel))
        .accessibilityAction(named: Text("Open transcript")) {
            selectedRow = row.id
            openedRow = row
        }
    }
}

private extension ChatHistoryView {
    @ViewBuilder
    func emptyState(_ reason: ChatHistoryEmptyReason) -> some View {
        switch reason {
        case .noProject:
            ContentUnavailableView {
                Label("No project chosen", systemImage: "clock.arrow.circlepath")
            } description: {
                Text(verbatim: "Choose a project folder to browse and search its recorded sessions.")
            } actions: {
                Button("Choose project folder…", action: onChooseProject)
            }
        case .notATalosProject:
            ContentUnavailableView {
                Label("This folder is not a Talos project yet", systemImage: "clock.arrow.circlepath")
            } description: {
                Text(verbatim: "It has no .talos/ directory, so it has run no sessions. Start one from Sessions.")
            } actions: {
                Button("Go to Sessions", action: onOpenSessions)
            }
        case .noSessions:
            ContentUnavailableView {
                Label("No sessions recorded yet", systemImage: "clock.arrow.circlepath")
            } description: {
                Text(verbatim: "Sessions this project runs appear here, newest first.")
            } actions: {
                Button("Go to Sessions", action: onOpenSessions)
            }
        case .noMatches:
            ContentUnavailableView(
                "No matching sessions",
                systemImage: "magnifyingglass",
                description: Text(verbatim: "No session matches these filters and search words.")
            )
        }
    }
}
