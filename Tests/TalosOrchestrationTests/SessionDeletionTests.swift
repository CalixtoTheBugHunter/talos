import Foundation
import TalosAdapters
@testable import TalosOrchestration
import TalosPersistence
import TalosProjectLibrary
import Testing

/// "The deleted sessions' rows, transcripts, token records, and search-index
/// entries are removed with nothing soft-deleted, and the database space is
/// reclaimed." and "The gated-decision log keeps those sessions' entries in
/// full: the audit trail never shrinks."
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Decision-Log#engineering-decisions
@Suite("Session deletion")
struct SessionDeletionTests {
    private static let project = ProjectIdentifier(rawValue: "p1")
    private static let migrations = [
        SessionRecordsSchema.migration,
        GatedDecisionLogSchema.migration,
        SessionTranscriptSchema.migration,
        SessionRecordsSchema.cacheTokenColumnsMigration,
        SessionRecordsSchema.overheadSourcesMigration,
        SessionHistorySchema.migration
    ]
    /// Every table holding a session's own rows, keyed by `session_id` or `id`.
    private static let sessionTables = [
        "session_token_records", "session_transcript_entries", "session_overhead_sources"
    ]

    private static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("test.sqlite", isDirectory: false)
    }

    private static func record(
        project: ProjectIdentifier = project,
        transcript: [SessionTranscriptEntry] = [.output("hello\n")]
    ) -> SessionRecord {
        SessionRecord(
            id: UUID(), project: project, subFunction: .assistant, agentName: "claude-code",
            outcome: .succeeded(.measured(TokenCounts(input: 10, output: 5), model: "test-model")),
            startedAt: Date(timeIntervalSince1970: 1000), duration: 1,
            toolCallCount: 0, approvalCount: 0, denialCount: 0, retryCount: 0,
            tokenOverheadRatio: 0, injectedTokens: InjectedTokens(bySource: [.board: 7], framing: 2),
            transcript: transcript
        )
    }

    private struct NonIntegerCount: Error {
        let table: String
    }

    /// Throws rather than returning a sentinel, which would make `!rowsRemain` pass vacuously.
    private static func count(_ database: Database, _ table: String, column: String, _ id: UUID) async throws -> Int64 {
        let rows = try await database.query(
            "SELECT count(*) FROM \(table) WHERE \(column) = ?;", bindings: [.text(id.uuidString)]
        )
        guard case let .int(count) = rows.first?.first else { throw NonIntegerCount(table: table) }
        return count
    }

    private static func rowsRemain(_ database: Database, for id: UUID) async throws -> Bool {
        var total = try await count(database, "session_records", column: "id", id)
        for table in sessionTables {
            total += try await count(database, table, column: "session_id", id)
        }
        return total > 0
    }

    @Test("One call deletes several sessions and every row they own, and leaves the rest")
    func bulkDeleteRemovesEverySessionRow() async throws {
        let database = try await Database(url: Self.temporaryURL(), migrations: Self.migrations)
        let store = SQLiteSessionRecordStore(database: database)
        let doomed = [Self.record(), Self.record()]
        let kept = Self.record()
        for record in doomed + [kept] {
            await store.write(record)
        }

        try await store.delete(doomed.map(\.id), project: Self.project)

        for record in doomed {
            #expect(try await !Self.rowsRemain(database, for: record.id))
        }
        #expect(try await Self.rowsRemain(database, for: kept.id))
    }

    @Test("A session from another project is not deleted, even when its id is passed")
    func deleteIsScopedToItsProject() async throws {
        let database = try await Database(url: Self.temporaryURL(), migrations: Self.migrations)
        let store = SQLiteSessionRecordStore(database: database)
        let other = Self.record(project: ProjectIdentifier(rawValue: "p2"))
        await store.write(other)

        try await store.delete([other.id], project: Self.project)

        #expect(try await Self.rowsRemain(database, for: other.id))
    }

    @Test("No table has a soft-delete column, and no row or index term survives a delete")
    func nothingIsSoftDeleted() async throws {
        let database = try await Database(url: Self.temporaryURL(), migrations: Self.migrations)
        for table in try await database.tableNames() {
            let columns = try await database.query(
                "SELECT name FROM pragma_table_info(?);", bindings: [.text(table)]
            )
            for case let .text(name) in columns.compactMap(\.first) {
                let lowered = name.lowercased()
                #expect(!["delete", "tombstone", "archive", "hidden", "removed"].contains { lowered.contains($0) })
            }
        }

        let store = SQLiteSessionRecordStore(database: database)
        let doomed = Self.record(transcript: [.output("the quagmirezeta was here\n")])
        await store.write(doomed)
        try await store.delete([doomed.id], project: Self.project)

        #expect(try await !Self.rowsRemain(database, for: doomed.id))
        let blocks = try await database.query(
            "SELECT count(*) FROM session_transcript_search_data WHERE instr(block, CAST(? AS BLOB)) > 0;",
            bindings: [.text("quagmirezeta")]
        )
        #expect(blocks.first?.first == .int(0))
    }

    @Test("Foreign keys are enforced, and the cascade alone removes a session's dependent rows")
    func deletionCascadesWithForeignKeysOn() async throws {
        let database = try await Database(url: Self.temporaryURL(), migrations: Self.migrations)
        #expect(try await database.query("PRAGMA foreign_keys;").first?.first == .int(1))
        let store = SQLiteSessionRecordStore(database: database)
        let record = Self.record()
        await store.write(record)

        // Only the parent row is named; anything left in a child table means
        // the cascade did not run.
        try await database.run("DELETE FROM session_records WHERE id = ?;", bindings: [.text(record.id.uuidString)])

        #expect(try await !Self.rowsRemain(database, for: record.id))
    }

    @Test("Deleted content is gone from the database file, and the file shrinks")
    func deletedContentIsNotRecoverableFromTheFile() async throws {
        let url = Self.temporaryURL()
        let database = try await Database(url: url, migrations: Self.migrations)
        #expect(try await database.query("PRAGMA secure_delete;").first?.first == .int(1))
        let store = SQLiteSessionRecordStore(database: database)
        let marker = "xylophonemarker"
        let padding = String(repeating: "\(marker) ", count: 4000)
        let doomed = Self.record(transcript: [.output("\(padding)\n")])
        await store.write(doomed)
        let before = try Data(contentsOf: url)
        #expect(before.contains(Data(marker.utf8)))

        try await store.delete([doomed.id], project: Self.project)

        let after = try Data(contentsOf: url)
        #expect(!after.contains(Data(marker.utf8)))
        #expect(after.count < before.count)
    }

    @Test("A deleted session's gated-decision log entries are kept in full")
    func gatedDecisionLogIsKept() async throws {
        let database = try await Database(url: Self.temporaryURL(), migrations: Self.migrations)
        let store = SQLiteSessionRecordStore(database: database)
        let record = Self.record()
        await store.write(record)
        try await database.run(
            """
            INSERT INTO gated_decision_log (
                project_id, session_id, sub_function, request_id, request_prompt,
                action, classification_kind, classification_tier, actor, outcome, timestamp
            ) VALUES (?, ?, 'assistant', 'r1', 'Write Sources/A.swift', 'file.write', 'tier', 'write',
                      'user', 'approved', 1000);
            """,
            bindings: [.text(Self.project.rawValue), .text(record.id.uuidString)]
        )
        let select = "SELECT * FROM gated_decision_log WHERE session_id = ?;"
        let before = try await database.query(select, bindings: [.text(record.id.uuidString)])

        try await store.delete([record.id], project: Self.project)

        #expect(try await database.query(select, bindings: [.text(record.id.uuidString)]) == before)
        #expect(before.count == 1)
    }
}
