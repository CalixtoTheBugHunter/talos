import Foundation
import Observation
import TalosOrchestration

/// One session's line in Chat History: project, sub-function, date, outcome,
/// and token count. The strings are computed here so a test asserts the copy;
/// outcome and token wording is the Monitor's, so a denial reads as denied and
/// an absent count is named rather than shown as zero.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
public struct ChatHistoryRow: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let projectSummary: String
    /// What ran — sub-function and agent.
    public let title: String
    public let startedSummary: String
    public let outcomeSummary: String
    public let tokensSummary: String

    /// Every field as its own sentence, so VoiceOver pauses between them.
    public var accessibilityLabel: String {
        [title, projectSummary, startedSummary, outcomeSummary, tokensSummary].map { "\($0)." }
            .joined(separator: " ")
    }
}

/// Why Chat History has nothing to show, each with its own copy.
public enum ChatHistoryEmptyReason: Equatable, Sendable {
    case noProject
    case notATalosProject
    /// The project has recorded no sessions at all.
    case noSessions
    /// Sessions exist, but none match the filters or the search.
    case noMatches
}

/// Loads one page of the chosen project's history for a query, after a cursor.
public typealias ChatHistoryPageProvider = @Sendable (SessionHistoryQuery, Int, SessionHistoryCursor?) async throws
    -> SessionHistoryPage

/// Chat History's session list. Pages newest first, so listing a large history
/// holds one page per "Load More" rather than every session at once.
///
/// Reachable states are Empty, Loading, Ready, and Failed. There is no Denied:
/// reading recorded sessions is not a gated action, so the user never says no
/// to it.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Foundations-States-and-Feedback#the-five-states-every-surface-owes
@Observable
@MainActor
public final class ChatHistoryViewModel {
    public enum State: Equatable, Sendable {
        case empty(ChatHistoryEmptyReason)
        case loading
        case ready([ChatHistoryRow])
        case failed(String)
    }

    /// Sessions per page — what one load or "Load More" holds at most.
    public nonisolated static let pageSize = 100

    /// The surface's current state — Empty until a load completes.
    public private(set) var state: State = .empty(.noProject)
    /// Held here, not in the view, so it survives moving to another surface.
    public var filter = ChatHistoryFilter()
    /// Whether another page exists past the rows shown.
    public var hasMore: Bool {
        next != nil
    }

    /// Whether a "Load more" is in flight, so the control can say so.
    public private(set) var isLoadingMore = false
    /// Whether a reload is running behind rows still shown from the last one.
    public private(set) var isRefreshing = false
    /// Set when the next page could not be read; the rows already shown stay.
    public private(set) var loadMoreFailed = false
    private var next: SessionHistoryCursor?
    private var loadedQuery = SessionHistoryQuery()
    private var projectName = ""
    /// Bumped by every `load`, so a page that lands after a newer load is dropped.
    private var generation = 0
    private let timeZone: TimeZone

    /// `timeZone` is the user's own unless a test pins it.
    public init(timeZone: TimeZone = .current) {
        self.timeZone = timeZone
    }

    /// Shows Empty for a reason that needs no load — no project chosen yet.
    public func showEmpty(_ reason: ChatHistoryEmptyReason) {
        generation += 1
        next = nil
        isRefreshing = false
        state = .empty(reason)
    }

    /// Loads the first page for `filter`. Moves through Loading to Ready,
    /// Empty, or Failed; a load superseded by a newer one leaves the state to it.
    /// Reloading the same project keeps its rows shown and sets
    /// ``isRefreshing`` instead, so each search keystroke does not blank the list.
    public func load(projectName: String, filter: ChatHistoryFilter, from provider: ChatHistoryPageProvider) async {
        generation += 1
        let current = generation
        let keepsRows = if case .ready = state {
            projectName == self.projectName
        } else {
            false
        }
        self.projectName = projectName
        loadedQuery = filter.query
        loadMoreFailed = false
        isRefreshing = keepsRows
        if !keepsRows {
            next = nil
            state = .loading
        }
        do {
            let page = try await provider(filter.query, Self.pageSize, nil)
            guard current == generation, !Task.isCancelled else { return }
            isRefreshing = false
            next = page.next
            let rows = page.records.map(row(for:))
            state = rows.isEmpty ? .empty(filter.isNarrowed ? .noMatches : .noSessions) : .ready(rows)
        } catch is MonitorNotATalosProjectError {
            guard current == generation, !Task.isCancelled else { return }
            isRefreshing = false
            next = nil
            state = .empty(.notATalosProject)
        } catch {
            guard current == generation, !Task.isCancelled else { return }
            isRefreshing = false
            next = nil
            state = .failed(Self.failedCopy)
        }
    }

    /// Appends the next page to the rows shown. A failure keeps the rows
    /// already shown and sets ``loadMoreFailed`` rather than failing the surface.
    public func loadMore(from provider: ChatHistoryPageProvider) async {
        guard let cursor = next, !isLoadingMore, !isRefreshing, case let .ready(rows) = state else { return }
        let current = generation
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await provider(loadedQuery, Self.pageSize, cursor)
            guard current == generation else { return }
            next = page.next
            state = .ready(rows + page.records.map(row(for:)))
        } catch {
            guard current == generation else { return }
            next = nil
            loadMoreFailed = true
        }
    }

    static let failedCopy = "Talos could not read this project's session history. Nothing was changed."
    /// The footer's copy when only the next page failed.
    public static let loadMoreFailedCopy = "Talos could not read more sessions. Nothing was changed."

    private func row(for record: StoredSessionRecord) -> ChatHistoryRow {
        ChatHistoryRow(
            id: record.id,
            projectSummary: "Project: \(projectName)",
            title: "\(record.subFunction.rawValue) · \(record.agentName)",
            startedSummary: "Started \(startedText(record.startedAt))",
            outcomeSummary: MonitorCostViewModel.outcomeSummary(record.outcome),
            tokensSummary: MonitorCostViewModel.tokensSummary(record.tokenReport)
        )
    }

    private func startedText(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = timeZone
        return date.formatted(style)
    }
}
