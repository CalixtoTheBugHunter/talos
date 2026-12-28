import Foundation
import TalosPersistence
import TalosProjectLibrary

/// The full-text index Chat History searches, and the indexes a large history
/// is listed through. The search table is external-content over
/// `session_transcript_entries`, kept in step by triggers, so deleting a
/// session's rows, including by the schema's own cascade, removes them from
/// the index too: "Deletion is real deletion".
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
public enum SessionHistorySchema {
    /// Transcript rows are insert-only, so no update trigger exists. Without
    /// `secure-delete`, FTS5 deletes by tombstone and the deleted terms stay in
    /// `_data` until a merge. The `rebuild` indexes rows recorded earlier.
    public static let migration = Migration(
        version: SessionRecordsSchema.overheadSourcesMigration.version + 1,
        name: "create session history search index",
        sql: """
        CREATE VIRTUAL TABLE session_transcript_search USING fts5(
            text, tool_name, tool_targets, project_id UNINDEXED,
            content = 'session_transcript_entries', content_rowid = 'id'
        );
        INSERT INTO session_transcript_search (session_transcript_search, rank) VALUES ('secure-delete', 1);
        CREATE TRIGGER session_transcript_search_insert AFTER INSERT ON session_transcript_entries BEGIN
            INSERT INTO session_transcript_search (rowid, text, tool_name, tool_targets, project_id)
            VALUES (new.id, new.text, new.tool_name, new.tool_targets, new.project_id);
        END;
        CREATE TRIGGER session_transcript_search_delete AFTER DELETE ON session_transcript_entries BEGIN
            INSERT INTO session_transcript_search (
                session_transcript_search, rowid, text, tool_name, tool_targets, project_id
            ) VALUES ('delete', old.id, old.text, old.tool_name, old.tool_targets, old.project_id);
        END;
        INSERT INTO session_transcript_search (session_transcript_search) VALUES ('rebuild');
        CREATE INDEX session_records_project_started ON session_records(project_id, started_at, id);
        CREATE INDEX session_token_records_session ON session_token_records(session_id);
        CREATE INDEX session_transcript_entries_session ON session_transcript_entries(session_id, seq);
        """
    )
}

/// What Chat History is showing: optional sub-function and outcome filters, and
/// free text searched across session content. Empty text searches nothing.
public struct SessionHistoryQuery: Equatable, Hashable, Sendable {
    public var subFunction: SubFunction?
    public var outcome: SessionOutcomeClassification?
    public var searchText: String

    public init(
        subFunction: SubFunction? = nil,
        outcome: SessionOutcomeClassification? = nil,
        searchText: String = ""
    ) {
        self.subFunction = subFunction
        self.outcome = outcome
        self.searchText = searchText
    }

    /// The text as an FTS5 expression: every word must match, each as a
    /// quoted prefix, so the user's own quotes or `AND`/`-` are never read as
    /// query syntax. `nil` when there is nothing to search for.
    var matchExpression: String? {
        let terms = searchText.split(whereSeparator: \.isWhitespace).map { term in
            "\"\(term.replacingOccurrences(of: "\"", with: "\"\""))\"*"
        }
        return terms.isEmpty ? nil : terms.joined(separator: " ")
    }
}

/// Where the next page starts: just after this session, in newest-first order.
public struct SessionHistoryCursor: Equatable, Sendable {
    public let startedAt: Date
    public let id: UUID

    public init(startedAt: Date, id: UUID) {
        self.startedAt = startedAt
        self.id = id
    }
}

/// One page of history, newest first, and the cursor of the next page — `nil`
/// when this page is the last.
public struct SessionHistoryPage: Equatable, Sendable {
    public let records: [StoredSessionRecord]
    public let next: SessionHistoryCursor?

    public init(records: [StoredSessionRecord], next: SessionHistoryCursor?) {
        self.records = records
        self.next = next
    }
}

public extension SQLiteSessionRecordStore {
    /// One page of a project's sessions matching `query`, newest first. Paged
    /// by keyset rather than loaded whole, so what a large history costs to
    /// list is bounded by `limit`, not by how many sessions exist.
    func historyPage(
        project: ProjectIdentifier,
        query: SessionHistoryQuery,
        limit: Int,
        after cursor: SessionHistoryCursor? = nil
    ) async throws -> SessionHistoryPage {
        let pageSize = max(limit, 1)
        let statement = Self.historyStatement(project: project, query: query, limit: pageSize, after: cursor)
        let rows = try await database.query(statement.sql, bindings: statement.bindings)
        let records = try rows.prefix(pageSize).map { try Self.storedRecord(from: $0, project: project) }
        let next = rows.count > pageSize
            ? records.last.map { SessionHistoryCursor(startedAt: $0.startedAt, id: $0.id) }
            : nil
        return SessionHistoryPage(records: records, next: next)
    }
}

extension SQLiteSessionRecordStore {
    /// The page query, built apart from running it so a test can read its plan.
    /// Asks for one row past `limit`, which says whether another page exists
    /// without a count query.
    static func historyStatement(
        project: ProjectIdentifier,
        query: SessionHistoryQuery,
        limit: Int,
        after cursor: SessionHistoryCursor?
    ) -> (sql: String, bindings: [DatabaseValue]) {
        var clauses = ["r.project_id = ?"]
        var bindings: [DatabaseValue] = [.text(project.rawValue)]
        if let subFunction = query.subFunction {
            clauses.append("r.sub_function = ?")
            bindings.append(.text(subFunction.rawValue))
        }
        if let outcome = query.outcome {
            clauses.append("r.outcome = ?")
            bindings.append(.text(outcome.rawValue))
        }
        if let match = query.matchExpression {
            clauses.append("""
            r.id IN (
                SELECT e.session_id FROM session_transcript_search s
                JOIN session_transcript_entries e ON e.id = s.rowid
                WHERE session_transcript_search MATCH ?
            )
            """)
            bindings.append(.text(match))
        }
        if let cursor {
            clauses.append("(r.started_at < ? OR (r.started_at = ? AND r.id < ?))")
            let startedAt = DatabaseValue.double(cursor.startedAt.timeIntervalSince1970)
            bindings += [startedAt, startedAt, .text(cursor.id.uuidString)]
        }
        bindings.append(.int(Int64(limit + 1)))
        let sql = """
        \(recordSelect)
        WHERE \(clauses.joined(separator: " AND "))
        ORDER BY r.started_at DESC, r.id DESC
        LIMIT ?;
        """
        return (sql, bindings)
    }
}
