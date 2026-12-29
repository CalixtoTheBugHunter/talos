import Foundation
import TalosAdapters
import TalosPersistence
import TalosProjectLibrary

/// Where session records live on disk: two tables, `session_records` and
/// `session_token_records`, the latter cascading on delete — the exact shape
/// already proven generically by `MigrationRunnerTests`, applied to the real
/// schema. "Nothing is soft-deleted, and the database space is reclaimed."
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
public enum SessionRecordsSchema {
    /// The first migration any Talos database applies — nothing else has
    /// defined one yet.
    public static let migration = Migration(
        version: 1,
        name: "create session records",
        sql: """
        CREATE TABLE session_records (
            id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL,
            sub_function TEXT NOT NULL,
            agent_name TEXT NOT NULL,
            outcome TEXT NOT NULL,
            failure_reason TEXT,
            started_at REAL NOT NULL,
            duration REAL NOT NULL,
            tool_call_count INTEGER NOT NULL,
            approval_count INTEGER NOT NULL,
            denial_count INTEGER NOT NULL,
            retry_count INTEGER NOT NULL,
            token_overhead_ratio REAL NOT NULL
        );
        CREATE TABLE session_token_records (
            id INTEGER PRIMARY KEY,
            project_id TEXT NOT NULL,
            session_id TEXT NOT NULL REFERENCES session_records(id) ON DELETE CASCADE,
            input_tokens INTEGER,
            output_tokens INTEGER,
            model TEXT,
            unavailable_reason TEXT,
            agent_version TEXT
        );
        """
    )

    /// Adds the two cache-token columns to `session_token_records`. Nullable,
    /// because a cache count is distinguished only where the agent reports one
    /// — an absent count is `NULL`, never a stored zero. Append-only: a
    /// database that already ran the v1 migration gains the columns here rather
    /// than by a rewrite of the table it created.
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#how-cost-is-measured
    public static let cacheTokenColumnsMigration = Migration(
        version: SessionTranscriptSchema.migration.version + 1,
        name: "add cache token columns",
        sql: """
        ALTER TABLE session_token_records ADD COLUMN cache_creation_tokens INTEGER;
        ALTER TABLE session_token_records ADD COLUMN cache_read_tokens INTEGER;
        """
    )

    /// Creates `session_overhead_sources`: one row per source of what Talos
    /// injected into a session, cascading on delete like the token rows. Every
    /// session that assembled context writes a `framing` row (zero for a
    /// resumed turn), so "no rows" means "recorded before this existed" and
    /// never "injected nothing".
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#how-token-overhead-is-computed
    public static let overheadSourcesMigration = Migration(
        version: cacheTokenColumnsMigration.version + 1,
        name: "create session overhead sources",
        sql: """
        CREATE TABLE session_overhead_sources (
            id INTEGER PRIMARY KEY,
            project_id TEXT NOT NULL,
            session_id TEXT NOT NULL REFERENCES session_records(id) ON DELETE CASCADE,
            source TEXT NOT NULL,
            tokens INTEGER NOT NULL
        );
        CREATE INDEX session_overhead_sources_session ON session_overhead_sources(session_id);
        """
    )
}

/// Persists ``SessionRecord`` to the local SQLite database, and answers the
/// two questions the Monitor Screen and Chat History Management need:
/// "queryable by project and by time range", and real deletion. The
/// transcript and resume-token side of this store — ``SessionTranscriptSchema``
/// and the methods reading and writing it — live in
/// `SessionTranscriptPersistence.swift`.
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Architecture-The-Orchestration-Boundary#the-shared-session-model
public actor SQLiteSessionRecordStore: SessionRecordWriter {
    let database: Database

    public init(database: Database) {
        self.database = database
    }

    /// Stage 9. Non-throwing per the protocol: a write failure is logged to
    /// standard error rather than surfaced, so a persistence fault can never
    /// rewrite the session's outcome. Retry and durability belong here, per
    /// the protocol's own contract — this implementation's answer is "log and
    /// move on" rather than an unbounded retry loop.
    public func write(_ record: SessionRecord) async {
        do {
            try await insert(record)
        } catch {
            let message = "SQLiteSessionRecordStore: failed to write session record \(record.id): \(error)\n"
            FileHandle.standardError.write(Data(message.utf8))
        }
    }

    private func insert(_ record: SessionRecord) async throws {
        try await database.run(
            """
            INSERT INTO session_records (
                id, project_id, sub_function, agent_name, outcome, failure_reason,
                started_at, duration, tool_call_count, approval_count, denial_count,
                retry_count, token_overhead_ratio, resume_token
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(record.id.uuidString),
                .text(record.project.rawValue),
                .text(record.subFunction.rawValue),
                .text(record.agentName),
                .text(record.outcome.classification.rawValue),
                record.outcome.failureReason.map(DatabaseValue.text) ?? .null,
                .double(record.startedAt.timeIntervalSince1970),
                .double(record.duration),
                .int(Int64(record.toolCallCount)),
                .int(Int64(record.approvalCount)),
                .int(Int64(record.denialCount)),
                .int(Int64(record.retryCount)),
                .double(record.tokenOverheadRatio),
                record.resumeToken.map(DatabaseValue.text) ?? .null
            ]
        )

        try await insertTranscript(record.transcript, project: record.project, sessionID: record.id)

        if let tokenReport = record.outcome.tokenReport {
            try await insertTokenReport(tokenReport, project: record.project, sessionID: record.id)
        }

        if let injectedTokens = record.injectedTokens {
            try await insertOverheadSources(injectedTokens, project: record.project, sessionID: record.id)
        }
    }

    private func insertTokenReport(
        _ tokenReport: TokenReport,
        project: ProjectIdentifier,
        sessionID: UUID
    ) async throws {
        let bindings: [DatabaseValue] = switch tokenReport {
        case let .measured(counts, model):
            [
                .text(project.rawValue),
                .text(sessionID.uuidString),
                .int(Int64(counts.input)),
                .int(Int64(counts.output)),
                .text(model),
                .null,
                .null,
                counts.cacheCreation.map { DatabaseValue.int(Int64($0)) } ?? .null,
                counts.cacheRead.map { DatabaseValue.int(Int64($0)) } ?? .null
            ]
        case let .unavailable(unavailable):
            [
                .text(project.rawValue),
                .text(sessionID.uuidString),
                .null,
                .null,
                .null,
                .text(unavailable.reason.storageValue),
                unavailable.agentVersion.map(DatabaseValue.text) ?? .null,
                .null,
                .null
            ]
        }
        try await database.run(
            """
            INSERT INTO session_token_records (
                project_id, session_id, input_tokens, output_tokens, model,
                unavailable_reason, agent_version, cache_creation_tokens, cache_read_tokens
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            bindings: bindings
        )
    }

    /// "Records are queryable by project and by time range for the Monitor
    /// Screen" — ordered oldest first, the order a time-range chart reads.
    public func records(
        project: ProjectIdentifier,
        from start: Date,
        to end: Date
    ) async throws -> [StoredSessionRecord] {
        let rows = try await database.query(
            """
            \(Self.recordSelect)
            WHERE r.project_id = ? AND r.started_at >= ? AND r.started_at <= ?
            ORDER BY r.started_at ASC;
            """,
            bindings: [
                .text(project.rawValue),
                .double(start.timeIntervalSince1970),
                .double(end.timeIntervalSince1970)
            ]
        )
        let injected = try await injectedTokensBySession(project: project, from: start, to: end)
        return try rows.map { row in
            var record = try Self.storedRecord(from: row, project: project)
            record.injectedTokens = injected[record.id]
            return record
        }
    }

    /// Deletes `ids` within `project` in one statement, which SQLite applies atomically with its
    /// `ON DELETE CASCADE` — never a second statement this store could skip. `gated_decision_log`
    /// has no foreign key and is kept. `VACUUM` runs after the commit, so a throw from it means
    /// the sessions are already gone but the space was not reclaimed.
    /// "Nothing is soft-deleted, and the database space is reclaimed."
    /// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
    public func delete(_ ids: [SessionRecord.ID], project: ProjectIdentifier) async throws {
        guard !ids.isEmpty else { return }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        try await database.run(
            "DELETE FROM session_records WHERE project_id = ? AND id IN (\(placeholders));",
            bindings: [.text(project.rawValue)] + ids.map { .text($0.uuidString) }
        )
        try await database.vacuum()
    }

    /// The `SELECT … FROM` every record query shares, so ``storedRecord(from:project:)``
    /// decodes one column order. `r` is `session_records`, `t` its token row.
    static let recordSelect = """
    SELECT r.id, r.sub_function, r.agent_name, r.outcome, r.started_at, r.duration,
           r.tool_call_count, r.approval_count, r.denial_count, r.retry_count,
           r.token_overhead_ratio, r.resume_token,
           t.input_tokens, t.output_tokens, t.model, t.unavailable_reason,
           t.agent_version, t.cache_creation_tokens, t.cache_read_tokens
    FROM session_records r
    LEFT JOIN session_token_records t ON t.session_id = r.id
    """

    /// ``recordSelect``'s columns, in order — named so a
    /// row's positional `DatabaseValue`s are indexed by name rather than by
    /// a bare number nobody can trace back to a column. The trailing columns
    /// come from the left-joined `session_token_records`, so all are nullable:
    /// a session with no token row reads them back as `.null`.
    private enum RecordColumn: Int, CaseIterable {
        case id, subFunction, agentName, outcome, startedAt, duration
        case toolCallCount, approvalCount, denialCount, retryCount, tokenOverheadRatio, resumeToken
        case inputTokens, outputTokens, model, unavailableReason, agentVersion
        case cacheCreationTokens, cacheReadTokens
    }

    static func storedRecord(
        from row: [DatabaseValue],
        project: ProjectIdentifier
    ) throws -> StoredSessionRecord {
        guard
            row.count == RecordColumn.allCases.count,
            case let .text(idText) = row[RecordColumn.id.rawValue],
            let id = UUID(uuidString: idText),
            case let .text(subFunctionRaw) = row[RecordColumn.subFunction.rawValue],
            let subFunction = SubFunction(rawValue: subFunctionRaw),
            case let .text(agentName) = row[RecordColumn.agentName.rawValue],
            case let .text(outcomeRaw) = row[RecordColumn.outcome.rawValue],
            let outcome = SessionOutcomeClassification(rawValue: outcomeRaw),
            case let .double(startedAtEpoch) = row[RecordColumn.startedAt.rawValue],
            case let .double(duration) = row[RecordColumn.duration.rawValue],
            case let .int(toolCallCount) = row[RecordColumn.toolCallCount.rawValue],
            case let .int(approvalCount) = row[RecordColumn.approvalCount.rawValue],
            case let .int(denialCount) = row[RecordColumn.denialCount.rawValue],
            case let .int(retryCount) = row[RecordColumn.retryCount.rawValue],
            case let .double(tokenOverheadRatio) = row[RecordColumn.tokenOverheadRatio.rawValue]
        else {
            throw SessionRecordsStoreError.malformedRow
        }
        return StoredSessionRecord(
            id: id,
            project: project,
            subFunction: subFunction,
            agentName: agentName,
            outcome: outcome,
            startedAt: Date(timeIntervalSince1970: startedAtEpoch),
            duration: duration,
            toolCallCount: Int(toolCallCount),
            approvalCount: Int(approvalCount),
            denialCount: Int(denialCount),
            retryCount: Int(retryCount),
            tokenOverheadRatio: tokenOverheadRatio,
            resumeToken: Self.optionalText(row[RecordColumn.resumeToken.rawValue]),
            tokenReport: Self.tokenReport(from: row)
        )
    }

    /// Reconstructs the joined `session_token_records` row, mirroring
    /// `insertTokenReport`: a model with counts is `.measured` (cache axes stay
    /// `nil` unless the agent named them), a stored reason is `.unavailable`,
    /// and no token row at all is `nil`. An absent count is never read back as
    /// a zero.
    private static func tokenReport(from row: [DatabaseValue]) -> TokenReport? {
        let model = optionalText(row[RecordColumn.model.rawValue])
        let input = optionalInt(row[RecordColumn.inputTokens.rawValue])
        let output = optionalInt(row[RecordColumn.outputTokens.rawValue])
        if let model, let input, let output {
            return .measured(
                TokenCounts(
                    input: input,
                    output: output,
                    cacheCreation: optionalInt(row[RecordColumn.cacheCreationTokens.rawValue]),
                    cacheRead: optionalInt(row[RecordColumn.cacheReadTokens.rawValue])
                ),
                model: model
            )
        }
        guard
            let reasonRaw = optionalText(row[RecordColumn.unavailableReason.rawValue]),
            let reason = TokenUsageUnavailableReason(storageValue: reasonRaw)
        else {
            return nil
        }
        return .unavailable(TokenUsageUnavailable(
            reason: reason,
            agentVersion: optionalText(row[RecordColumn.agentVersion.rawValue])
        ))
    }

    /// A nullable `TEXT` column: `.null` reads back as `nil`, never as an
    /// empty string standing in for absence.
    private static func optionalText(_ value: DatabaseValue) -> String? {
        guard case let .text(text) = value else { return nil }
        return text
    }

    /// A nullable `INTEGER` column: `.null` reads back as `nil`, never as a
    /// zero standing in for absence.
    private static func optionalInt(_ value: DatabaseValue) -> Int? {
        guard case let .int(value) = value else { return nil }
        return Int(value)
    }
}

extension SQLiteSessionRecordStore: SessionRecordReading {}

/// A row this store wrote itself failed to decode back — a schema/code
/// mismatch, never an expected runtime condition.
public enum SessionRecordsStoreError: Error, Equatable, Sendable {
    case malformedRow
}

private extension SessionOutcome {
    /// The free-text reason to persist, when this case carries one. `nil` for
    /// `.contextAssemblyFailed` (named by its ceiling and pinned costs, not a
    /// single string), `.succeeded`, `.stopped`, and `.denied`.
    var failureReason: String? {
        switch self {
        case .contextAssemblyFailed, .succeeded, .stopped, .denied:
            nil
        case let .safeguardsPreCheckDenied(reason):
            reason
        case let .failed(reason, _, _):
            reason
        }
    }

    /// The token usage to persist as this session's `session_token_records`
    /// row, when an agent ever launched. `nil` for `.contextAssemblyFailed`
    /// and `.safeguardsPreCheckDenied` — neither ever reaches an adapter, so
    /// neither has usage to report.
    var tokenReport: TokenReport? {
        switch self {
        case .contextAssemblyFailed, .safeguardsPreCheckDenied:
            nil
        case let .succeeded(tokens), let .stopped(tokens), let .denied(tokens):
            tokens
        case let .failed(_, _, tokens):
            tokens
        }
    }
}

private extension TokenUsageUnavailableReason {
    var storageValue: String {
        switch self {
        case .notReported: "notReported"
        case .unrecognizedFormat: "unrecognizedFormat"
        }
    }

    init?(storageValue: String) {
        switch storageValue {
        case "notReported": self = .notReported
        case "unrecognizedFormat": self = .unrecognizedFormat
        default: return nil
        }
    }
}
