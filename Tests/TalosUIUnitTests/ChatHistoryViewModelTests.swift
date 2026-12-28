import Foundation
import TalosAdapters
import TalosOrchestration
import TalosProjectLibrary
import TalosUI
import Testing

/// Chat History's list: sessions "listed with project, sub-function, date,
/// outcome, and token count", filterable, paged, and in the states every
/// surface owes.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-States-and-Feedback#the-five-states-every-surface-owes
@Suite("Chat history view model")
@MainActor
struct ChatHistoryViewModelTests {
    private static let utc = TimeZone(identifier: "UTC") ?? .current

    private static func record(
        subFunction: SubFunction = .assistant,
        outcome: SessionOutcomeClassification = .succeeded,
        tokenReport: TokenReport? = .measured(TokenCounts(input: 120, output: 30), model: "test-model")
    ) -> StoredSessionRecord {
        StoredSessionRecord(
            id: UUID(),
            project: ProjectIdentifier(rawValue: "p1"),
            subFunction: subFunction,
            agentName: "claude-code",
            outcome: outcome,
            startedAt: Date(timeIntervalSince1970: 1_790_000_000),
            duration: 1,
            toolCallCount: 0,
            approvalCount: 0,
            denialCount: 0,
            retryCount: 0,
            tokenOverheadRatio: 0,
            tokenReport: tokenReport
        )
    }

    private static func provider(_ page: SessionHistoryPage) -> ChatHistoryPageProvider {
        { _, _, _ in page }
    }

    private static func rows(_ viewModel: ChatHistoryViewModel) -> [ChatHistoryRow] {
        guard case let .ready(rows) = viewModel.state else { return [] }
        return rows
    }

    @Test("A row states project, sub-function, date, outcome, and token count, and VoiceOver hears all five")
    func rowCarriesEveryListedField() async {
        let viewModel = ChatHistoryViewModel(timeZone: Self.utc)
        await viewModel.load(
            projectName: "talos",
            filter: ChatHistoryFilter(),
            from: Self.provider(SessionHistoryPage(records: [Self.record()], next: nil))
        )

        let row = try? #require(Self.rows(viewModel).first)
        #expect(row?.projectSummary == "Project: talos")
        #expect(row?.title == "assistant · claude-code")
        #expect(row?.startedSummary.hasPrefix("Started ") == true)
        #expect(row?.startedSummary.contains("2026") == true)
        #expect(row?.outcomeSummary == "Outcome: Succeeded — the agent exited cleanly")
        #expect(row?.tokensSummary == "120 input · 30 output tokens (test-model)")
        for part in [row?.projectSummary, row?.title, row?.startedSummary, row?.outcomeSummary, row?.tokensSummary] {
            #expect(row?.accessibilityLabel.contains(part ?? "missing") == true)
        }
    }

    /// "Recorded as denied, not as an error, everywhere outcomes appear", and
    /// an absent count is named rather than read as zero.
    @Test("A denied session reads as denied, and a session with no token record says so")
    func deniedAndAbsentTokensAreNamed() async {
        let viewModel = ChatHistoryViewModel(timeZone: Self.utc)
        await viewModel.load(
            projectName: "talos",
            filter: ChatHistoryFilter(),
            from: Self.provider(SessionHistoryPage(
                records: [Self.record(outcome: .denied, tokenReport: nil)],
                next: nil
            ))
        )

        let row = Self.rows(viewModel).first
        #expect(row?.outcomeSummary == "Outcome: Denied — recorded as denied, not as an error")
        #expect(row?.tokensSummary == "No token usage recorded")
    }

    @Test("No sessions reads as Empty; no matches under a filter reads as a different Empty")
    func emptyDistinguishesNoSessionsFromNoMatches() async {
        let viewModel = ChatHistoryViewModel()
        let none = Self.provider(SessionHistoryPage(records: [], next: nil))

        await viewModel.load(projectName: "talos", filter: ChatHistoryFilter(), from: none)
        #expect(viewModel.state == .empty(.noSessions))

        await viewModel.load(projectName: "talos", filter: ChatHistoryFilter(searchText: "deploy"), from: none)
        #expect(viewModel.state == .empty(.noMatches))

        await viewModel.load(projectName: "talos", filter: ChatHistoryFilter(outcome: .denied), from: none)
        #expect(viewModel.state == .empty(.noMatches))
    }

    @Test("A folder with no .talos/ is Empty with its reason; any other read error is Failed")
    func notATalosProjectAndFailure() async {
        let viewModel = ChatHistoryViewModel()
        await viewModel.load(projectName: "x", filter: ChatHistoryFilter()) { _, _, _ in
            throw MonitorNotATalosProjectError()
        }
        #expect(viewModel.state == .empty(.notATalosProject))

        await viewModel.load(projectName: "x", filter: ChatHistoryFilter()) { _, _, _ in
            throw CancellationError()
        }
        #expect(viewModel.state == .failed("Talos could not read this project's session history. Nothing was changed."))
    }

    @Test("The filter asks the store for exactly its sub-function, outcome, and search text")
    func filterMapsToStoreQuery() {
        let filter = ChatHistoryFilter(subFunction: .automator, outcome: .stopped, searchText: "release")
        #expect(filter.query == SessionHistoryQuery(subFunction: .automator, outcome: .stopped, searchText: "release"))
        #expect(ChatHistoryFilter().query == SessionHistoryQuery())
    }

    @Test("Load More appends the next page under the same query and stops when no page is left")
    func loadMoreAppendsNextPage() async {
        let first = Self.record()
        let second = Self.record()
        let cursor = SessionHistoryCursor(startedAt: first.startedAt, id: first.id)
        let filter = ChatHistoryFilter(outcome: .succeeded)
        let viewModel = ChatHistoryViewModel()

        await viewModel.load(
            projectName: "talos",
            filter: filter,
            from: Self.provider(SessionHistoryPage(records: [first], next: cursor))
        )
        #expect(viewModel.hasMore)

        await viewModel.loadMore { query, limit, after in
            #expect(query == filter.query)
            #expect(limit == ChatHistoryViewModel.pageSize)
            #expect(after == cursor)
            return SessionHistoryPage(records: [second], next: nil)
        }

        #expect(Self.rows(viewModel).map(\.id) == [first.id, second.id])
        #expect(!viewModel.hasMore)
    }

    @Test("A failed Load More keeps the rows already shown and says the next page could not be read")
    func failedLoadMoreKeepsRows() async {
        let first = Self.record()
        let viewModel = ChatHistoryViewModel()
        await viewModel.load(
            projectName: "talos",
            filter: ChatHistoryFilter(),
            from: Self.provider(SessionHistoryPage(
                records: [first],
                next: SessionHistoryCursor(startedAt: first.startedAt, id: first.id)
            ))
        )

        await viewModel.loadMore { _, _, _ in throw CancellationError() }

        #expect(Self.rows(viewModel).map(\.id) == [first.id])
        #expect(viewModel.loadMoreFailed)
        #expect(!viewModel.hasMore)
    }

    /// A slow first load must not overwrite the newer one that finished first —
    /// otherwise an old search's results would replace the current search's.
    @Test("A load superseded by a newer one leaves the state to the newer load")
    func supersededLoadIsDropped() async {
        let viewModel = ChatHistoryViewModel()
        let gate = Gate()
        let stale = Self.record()
        let current = Self.record()

        let slow = Task {
            await viewModel.load(projectName: "talos", filter: ChatHistoryFilter(searchText: "old")) { _, _, _ in
                await gate.wait()
                return SessionHistoryPage(records: [stale], next: nil)
            }
        }
        await gate.waitUntilEntered()
        await viewModel.load(
            projectName: "talos",
            filter: ChatHistoryFilter(searchText: "new"),
            from: Self.provider(SessionHistoryPage(records: [current], next: nil))
        )
        await gate.open()
        await slow.value

        #expect(Self.rows(viewModel).map(\.id) == [current.id])
    }

    /// Loading on every search keystroke would blank the list the user is
    /// narrowing, so a reload keeps the rows and says it is updating them.
    @Test("A new search keeps the rows shown and marks them updating until its results arrive")
    func searchReloadKeepsRowsUntilResultsArrive() async {
        let viewModel = ChatHistoryViewModel()
        let gate = Gate()
        let shown = Self.record()
        let found = Self.record()
        await viewModel.load(
            projectName: "talos",
            filter: ChatHistoryFilter(),
            from: Self.provider(SessionHistoryPage(records: [shown], next: nil))
        )

        let search = Task {
            await viewModel.load(projectName: "talos", filter: ChatHistoryFilter(searchText: "deploy")) { _, _, _ in
                await gate.wait()
                return SessionHistoryPage(records: [found], next: nil)
            }
        }
        await gate.waitUntilEntered()
        #expect(Self.rows(viewModel).map(\.id) == [shown.id])
        #expect(viewModel.isRefreshing)

        await gate.open()
        await search.value
        #expect(Self.rows(viewModel).map(\.id) == [found.id])
        #expect(!viewModel.isRefreshing)
    }
}

/// Holds a provider call until the test opens it.
private actor Gate {
    private var entered: CheckedContinuation<Void, Never>?
    private var hasEntered = false
    private var waiting: CheckedContinuation<Void, Never>?

    func wait() async {
        hasEntered = true
        entered?.resume()
        entered = nil
        await withCheckedContinuation { waiting = $0 }
    }

    func waitUntilEntered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { entered = $0 }
    }

    func open() {
        waiting?.resume()
        waiting = nil
    }
}
