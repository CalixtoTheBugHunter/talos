import Foundation
import TalosOrchestration
import TalosProjectLibrary

/// Chat History's outcome filter — the four recorded outcomes, or all of them.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#how-task-outcome-is-classified
public enum ChatHistoryOutcomeFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case succeeded
    case failed
    case denied
    case stopped

    public var id: String {
        rawValue
    }

    public var title: String {
        switch self {
        case .all: "All outcomes"
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .denied: "Denied"
        case .stopped: "Stopped"
        }
    }

    var classification: SessionOutcomeClassification? {
        switch self {
        case .all: nil
        case .succeeded: .succeeded
        case .failed: .failed
        case .denied: .denied
        case .stopped: .stopped
        }
    }
}

/// What Chat History is showing. The project is chosen in the shell; this is
/// the rest of the filter, plus the search text.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
public struct ChatHistoryFilter: Equatable, Hashable, Sendable {
    public var subFunction: MonitorSubFunctionFilter
    public var outcome: ChatHistoryOutcomeFilter
    public var searchText: String

    public init(
        subFunction: MonitorSubFunctionFilter = .all,
        outcome: ChatHistoryOutcomeFilter = .all,
        searchText: String = ""
    ) {
        self.subFunction = subFunction
        self.outcome = outcome
        self.searchText = searchText
    }

    /// The store query this filter asks for.
    public var query: SessionHistoryQuery {
        let subFunction: SubFunction? = switch self.subFunction {
        case .all: nil
        case .assistant: .assistant
        case .automator: .automator
        }
        return SessionHistoryQuery(subFunction: subFunction, outcome: outcome.classification, searchText: searchText)
    }

    /// Whether anything narrows the list, so an empty result can say "no
    /// matches" rather than "no sessions".
    var isNarrowed: Bool {
        query.subFunction != nil || query.outcome != nil
            || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
