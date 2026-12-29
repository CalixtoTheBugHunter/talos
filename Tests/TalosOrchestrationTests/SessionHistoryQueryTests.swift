import Foundation
import TalosAdapters
@testable import TalosOrchestration
import TalosPersistence
import TalosProjectLibrary
import Testing

/// Chat History's store query: "Browse, search, resume, export, and delete
/// sessions" and "Nothing is soft-deleted, and the database space is
/// reclaimed."
/// https://github.com/CalixtoTheBugHunter/talos/wiki/Essential-Tools#chat-history-management
@Suite("Session history query")
struct SessionHistoryQueryTests {
    private static let project = ProjectIdentifier(rawValue: "p1")
    private static let tokens = TokenReport.measured(TokenCounts(input: 10, output: 5), model: "test-model")

    private static let migrations = [
        SessionRecordsSchema.migration,
        SessionTranscriptSchema.migration,
        SessionRecordsSchema.cacheTokenColumnsMigration,
        SessionRecordsSchema.overheadSourcesMigration,
        SessionHistorySchema.migration
    ]

    private static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("test.sqlite", isDirectory: false)
    }

    private static func temporaryDatabase() async throws -> Database {
        try await Database(url: temporaryURL(), migrations: migrations)
    }

    private static func record(
        id: UUID = UUID(),
        project: ProjectIdentifier = project,
        subFunction: SubFunction = .assistant,
        outcome: SessionOutcome = .succeeded(tokens),
        startedAt: Date = Date(timeIntervalSince1970: 1000),
        transcript: [SessionTranscriptEntry] = []
    ) -> SessionRecord {
        SessionRecord(
            id: id,
            project: project,
            subFunction: subFunction,
            agentName: "claude-code",
            outcome: outcome,
            startedAt: startedAt,
            duration: 1,
            toolCallCount: 0,
            approvalCount: 0,
            denialCount: 0,
            retryCount: 0,
            tokenOverheadRatio: 0,
            transcript: transcript
        )
    }

    /// Writes `records` in one transaction, so a large history is quick to seed.
    private static func write(_ records: [SessionRecord], to database: Database) async throws {
        let store = SQLiteSessionRecordStore(database: database)
        try await database.run("BEGIN;")
        for record in records {
            await store.write(record)
        }
        try await database.run("COMMIT;")
    }

    private static func page(
        _ store: SQLiteSessionRecordStore,
        _ query: SessionHistoryQuery = SessionHistoryQuery(),
        limit: Int = 100
    ) async throws -> SessionHistoryPage {
        try await store.historyPage(project: project, query: query, limit: limit)
    }

    @Test("A large history is listed newest first in bounded, disjoint pages that cover every session")
    func largeHistoryPagesAreBoundedAndComplete() async throws {
        let database = try await Self.temporaryDatabase()
        let sessionCount = 2000
        let records = (0 ..< sessionCount).map { index in
            Self.record(
                startedAt: Date(timeIntervalSince1970: Double(index / 2)), // pairs share a start time
                transcript: [.output("Session \(index) output.\n")]
            )
        }
        try await Self.write(records, to: database)
        let store = SQLiteSessionRecordStore(database: database)

        var seen: [StoredSessionRecord] = []
        var cursor: SessionHistoryCursor?
        repeat {
            let page = try await store.historyPage(
                project: Self.project, query: SessionHistoryQuery(), limit: 300, after: cursor
            )
            #expect(page.records.count <= 300)
            seen += page.records
            cursor = page.next
        } while cursor != nil

        #expect(seen.count == sessionCount)
        #expect(Set(seen.map(\.id)) == Set(records.map(\.id)))
        #expect(seen.map(\.startedAt) == seen.map(\.startedAt).sorted(by: >))
    }

    @Test("Sub-function and outcome filters narrow the list, and another project's sessions never appear")
    func filtersNarrowTheList() async throws {
        let database = try await Self.temporaryDatabase()
        let automatorDenied = Self.record(subFunction: .automator, outcome: .denied(Self.tokens))
        let assistantFailed = Self.record(outcome: .failed(reason: "exit 1", tokenReport: Self.tokens))
        let otherProject = Self.record(project: ProjectIdentifier(rawValue: "p2"))
        try await Self.write([automatorDenied, assistantFailed, otherProject], to: database)
        let store = SQLiteSessionRecordStore(database: database)

        #expect(try await Self.page(store).records.count == 2)
        #expect(try await Self.page(store, SessionHistoryQuery(subFunction: .automator)).records.map(\.id)
            == [automatorDenied.id])
        #expect(try await Self.page(store, SessionHistoryQuery(outcome: .failed)).records.map(\.id)
            == [assistantFailed.id])
        #expect(try await Self.page(store, SessionHistoryQuery(subFunction: .automator, outcome: .failed))
            .records.isEmpty)
    }

    @Test("Search matches every word, as a prefix, across output and tool calls")
    func searchMatchesSessionContent() async throws {
        let database = try await Self.temporaryDatabase()
        let deploy = Self.record(transcript: [.output("Preparing the deployment checklist.\n")])
        let edit = Self.record(transcript: [.toolCall(id: "t1", name: "Edit", targets: ["Sources/Widget.swift"])])
        let other = Self.record(transcript: [.output("Nothing relevant.\n")])
        try await Self.write([deploy, edit, other], to: database)
        let store = SQLiteSessionRecordStore(database: database)

        #expect(try await Self.page(store, SessionHistoryQuery(searchText: "deploy")).records.map(\.id) == [deploy.id])
        #expect(try await Self.page(store, SessionHistoryQuery(searchText: "widget")).records.map(\.id) == [edit.id])
        #expect(try await Self.page(store, SessionHistoryQuery(searchText: "deploy widget")).records.isEmpty)
        #expect(try await Self.page(store, SessionHistoryQuery(searchText: "   ")).records.count == 3)
    }

    /// A user's quotes and operators are search words, never FTS5 syntax that
    /// would throw or change the meaning of the query.
    @Test("Search text containing FTS5 syntax is searched literally and never throws")
    func searchTextIsNeverParsedAsSyntax() async throws {
        let database = try await Self.temporaryDatabase()
        try await Self.write([Self.record(transcript: [.output("plain text\n")])], to: database)
        let store = SQLiteSessionRecordStore(database: database)

        for text in ["\"unterminated", "a AND", "-x", "NEAR(", "col:value", "*"] {
            #expect(try await Self.page(store, SessionHistoryQuery(searchText: text)).records.isEmpty)
        }
        // The same syntax around a word that is there still finds it.
        for text in ["\"plain", "-plain", "text*", "(plain text)"] {
            #expect(try await Self.page(store, SessionHistoryQuery(searchText: text)).records.count == 1)
        }
    }

    @Test("Search reads the full-text index and listing reads the project index, never a table scan")
    func queriesUseTheirIndexes() async throws {
        let database = try await Self.temporaryDatabase()
        let statement = SQLiteSessionRecordStore.historyStatement(
            project: Self.project, query: SessionHistoryQuery(searchText: "deploy"), limit: 100, after: nil
        )
        let steps = try await database.query("EXPLAIN QUERY PLAN \(statement.sql)", bindings: statement.bindings)
            .compactMap { row in row.last.flatMap {
                if case let .text(detail) = $0 {
                    detail
                } else {
                    nil
                }
            } }

        // `:M` is the plan's mark for a MATCH constraint served by the index.
        #expect(steps.contains { $0.hasPrefix("SCAN s VIRTUAL TABLE INDEX") && $0.contains(":M") })
        #expect(steps.contains { $0.hasPrefix("SEARCH r") && $0.contains("INDEX session_records_project_started") })
        #expect(steps.contains { $0.hasPrefix("SEARCH t") && $0.contains("INDEX session_token_records_session") })
        #expect(!steps.contains { $0.hasPrefix("SCAN r") || $0.hasPrefix("SCAN t") })
    }

    @Test("A deleted session is gone from search and from the index's own storage")
    func deletionRemovesSessionFromSearch() async throws {
        let database = try await Self.temporaryDatabase()
        let doomed = Self.record(transcript: [.output("the zebrasecret was here\n")])
        let kept = Self.record(transcript: [.output("an ordinary session\n")])
        try await Self.write([doomed, kept], to: database)
        let store = SQLiteSessionRecordStore(database: database)
        #expect(try await Self.page(store, SessionHistoryQuery(searchText: "zebrasecret")).records.count == 1)
        #expect(try await Self.indexBlocks(containing: "zebrasecret", in: database) > 0)

        try await store.delete([doomed.id], project: Self.project)

        #expect(try await Self.page(store, SessionHistoryQuery(searchText: "zebrasecret")).records.isEmpty)
        // A tombstone would pass the MATCH above with the term still stored.
        #expect(try await Self.indexBlocks(containing: "zebrasecret", in: database) == 0)
    }

    /// How many of the index's own storage blocks hold `term`'s bytes.
    private static func indexBlocks(containing term: String, in database: Database) async throws -> Int64 {
        let rows = try await database.query(
            "SELECT count(*) FROM session_transcript_search_data WHERE instr(block, CAST(? AS BLOB)) > 0;",
            bindings: [.text(term)]
        )
        guard case let .int(count) = rows.first?.first else { return -1 }
        return count
    }

    @Test("Sessions recorded before the index existed are searchable once it is added")
    func migrationIndexesExistingTranscripts() async throws {
        let url = Self.temporaryURL()
        let before = try await Database(url: url, migrations: Array(Self.migrations.dropLast()))
        let earlier = Self.record(transcript: [.output("recorded before the index\n")])
        await SQLiteSessionRecordStore(database: before).write(earlier)

        let after = try await Database(url: url, migrations: Self.migrations)
        let found = try await Self.page(
            SQLiteSessionRecordStore(database: after),
            SessionHistoryQuery(searchText: "before")
        )

        #expect(found.records.map(\.id) == [earlier.id])
    }
}
