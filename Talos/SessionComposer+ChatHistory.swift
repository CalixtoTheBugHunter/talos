import Foundation
import TalosOrchestration
import TalosPersistence
import TalosProjectLibrary
import TalosUI

extension SessionComposer {
    /// One page of a project folder's session history, read from the local
    /// SQLite store. Reads `.talos/project.yaml` for the project's identifier
    /// and never scaffolds: looking at a folder is not adding it.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
    nonisolated static func chatHistoryPage(
        database: Database,
        projectRoot: URL,
        query: SessionHistoryQuery,
        limit: Int,
        after cursor: SessionHistoryCursor?
    ) async throws -> SessionHistoryPage {
        let project = try chatHistoryProject(projectRoot)
        return try await SQLiteSessionRecordStore(database: database)
            .historyPage(project: project, query: query, limit: limit, after: cursor)
    }

    /// One session's transcript and the gate decisions logged for it — read
    /// from the decision log, never duplicated into the transcript store.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Session-Console#what-it-is
    nonisolated static func chatHistoryTranscript(
        database: Database,
        projectRoot: URL,
        sessionID: UUID
    ) async throws -> ChatHistoryTranscript {
        let project = try chatHistoryProject(projectRoot)
        let entries = try await SQLiteSessionRecordStore(database: database)
            .transcriptEntries(project: project, sessionID: sessionID)
        let decisions = try await SQLiteGatedDecisionLog(database: database)
            .entries(project: project, sessionID: sessionID)
        return ChatHistoryTranscript(entries: entries, decisions: decisions)
    }

    private nonisolated static func chatHistoryProject(_ projectRoot: URL) throws -> ProjectIdentifier {
        let talos = projectRoot.appendingPathComponent(".talos", isDirectory: true)
        guard FileManager.default.fileExists(atPath: talos.path) else {
            throw MonitorNotATalosProjectError()
        }
        return try readProjectManifest(root: projectRoot).id
    }
}
