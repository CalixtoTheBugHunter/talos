import Foundation
import TalosAdapters
import TalosCore
import TalosOrchestration
import TalosProjectLibrary
import TalosSafeguards
import TalosUI

/// The Chat History seed: three recorded sessions — one with a transcript
/// holding a tool call and its logged approval — so `TalosUITests` drives the
/// real, mounted surface without a real project or database. Forces the
/// surface and a project, since the persisted sidebar selection survives
/// across launches.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
extension TalosAppUITestSeeding {
    static func seedChatHistory(navigation: ShellNavigationModel) {
        guard isSeedingChatHistory else { return }
        navigation.selectedProjectRoot = URL(fileURLWithPath: "/ui-test-project", isDirectory: true)
        navigation.selectedSurface = .chatHistory
    }

    /// The seeded page loader, or `nil` outside the Chat History UI test. It
    /// applies the query's filters and search the way the store does.
    static var chatHistorySeedPageLoader: ChatHistoryView.PageLoader? {
        guard isSeedingChatHistory else { return nil }
        let sessions = seededHistorySessions
        return { _, query, _, _ in
            let words = query.searchText.lowercased().split(whereSeparator: \.isWhitespace)
            let records = sessions.filter { session in
                (query.subFunction.map { $0 == session.record.subFunction } ?? true)
                    && (query.outcome.map { $0 == session.record.outcome } ?? true)
                    && words.allSatisfy { session.searchableText.contains($0) }
            }
            return SessionHistoryPage(records: records.map(\.record), next: nil)
        }
    }

    /// The seeded transcript loader, or `nil` outside the Chat History UI test.
    static var chatHistorySeedTranscriptLoader: ChatHistoryView.TranscriptLoader? {
        guard isSeedingChatHistory else { return nil }
        let sessions = seededHistorySessions
        return { _, sessionID in
            let session = sessions.first { $0.record.id == sessionID }
            return ChatHistoryTranscript(entries: session?.entries ?? [], decisions: session?.decisions ?? [])
        }
    }

    private static var isSeedingChatHistory: Bool {
        ProcessInfo.processInfo.environment["TALOS_UI_TEST_CHAT_HISTORY"] != nil
    }

    private struct SeededHistorySession {
        let record: StoredSessionRecord
        let entries: [SessionTranscriptEntry]
        let decisions: [StoredGatedDecisionEntry]

        var searchableText: String {
            entries.map { entry in
                switch entry {
                case let .output(text): text
                case let .toolCall(_, name, targets): ([name] + targets).joined(separator: " ")
                }
            }
            .joined(separator: " ")
            .lowercased()
        }
    }

    private static let seededProject = ProjectIdentifier(rawValue: "ui-test-project")
    private static let seededEpoch: TimeInterval = 1_790_000_000
    private static let seededStart = Date(timeIntervalSince1970: seededEpoch)
    private static let seededOldestHoursAgo: Double = 2
    private static let seededHour: TimeInterval = 3600
    private static let seededDuration: TimeInterval = 42
    private static let seededInput = 1200
    private static let seededOutput = 300
    private static let seededLongTranscriptLines = 120

    /// A `let`, so the page and transcript loaders see the same session ids.
    private static let seededHistorySessions: [SeededHistorySession] = {
        let editedID = UUID()
        let edited = SeededHistorySession(
            record: seededRecord(
                id: editedID,
                subFunction: .assistant,
                outcome: .succeeded,
                hoursAgo: 0,
                report: .measured(
                    TokenCounts(input: seededInput, output: seededOutput),
                    model: "global.anthropic.claude-opus-5"
                )
            ),
            // Long enough to overflow the window, so the seed exercises a
            // transcript taller than the screen.
            entries: [
                .output("Reading the deployment notes.\n"),
                .toolCall(id: "seed-edit", name: "Edit", targets: ["NOTES.md"])
            ] + (1 ... seededLongTranscriptLines).map { .output("Checked deployment step \($0).\n") }
                + [.output("Updated the notes.\n")],
            decisions: [StoredGatedDecisionEntry(
                id: 1,
                project: seededProject,
                sessionID: editedID,
                timestamp: seededStart,
                subFunction: .assistant,
                requestID: "seed-edit",
                requestPrompt: "Edit NOTES.md",
                action: .fileWrite,
                classification: .tier(.write),
                actor: .user,
                outcome: .allowed
            )]
        )
        let denied = SeededHistorySession(
            record: seededRecord(
                id: UUID(),
                subFunction: .automator,
                outcome: .denied,
                hoursAgo: 1,
                report: .unavailable(
                    TokenUsageUnavailable(reason: .unrecognizedFormat, agentVersion: nil)
                )
            ),
            entries: [.output("Preparing the release branch.\n")],
            decisions: []
        )
        let failed = SeededHistorySession(
            record: seededRecord(
                id: UUID(),
                subFunction: .assistant,
                outcome: .failed,
                hoursAgo: seededOldestHoursAgo,
                report: nil
            ),
            entries: [],
            decisions: []
        )
        return [edited, denied, failed]
    }()

    private static func seededRecord(
        id: UUID,
        subFunction: SubFunction,
        outcome: SessionOutcomeClassification,
        hoursAgo: Double,
        report: TokenReport?
    ) -> StoredSessionRecord {
        StoredSessionRecord(
            id: id,
            project: seededProject,
            subFunction: subFunction,
            agentName: "claude-code",
            outcome: outcome,
            startedAt: seededStart.addingTimeInterval(-hoursAgo * seededHour),
            duration: seededDuration,
            toolCallCount: 1,
            approvalCount: 1,
            denialCount: 0,
            retryCount: 0,
            tokenOverheadRatio: 0,
            tokenReport: report
        )
    }
}
