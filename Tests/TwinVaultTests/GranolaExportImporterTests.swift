import Foundation
import SQLite3
import XCTest
@testable import TwinVault

final class GranolaExportImporterTests: XCTestCase {
    private let header = "document_id,user_email,document_title,workspace_name,document_created,summary,notes,transcript"

    func testParsesQuotedMultilineFieldsCommasAndDoubledQuotes() throws {
        let csv = header + "\r\n"
            + "11111111-1111-4111-8111-111111111111,a@example.com,\"Kickoff, part 1\",WS,2026-03-19T10:58:21.832Z,"
            + "\"### Context\n- One, two\n- He said \"\"yes\"\"\",,\"line one\r\nline two\"\r\n"
        let parsed = try GranolaExportParser.parse(Data(csv.utf8))
        XCTAssertTrue(parsed.rejected.isEmpty)
        XCTAssertEqual(parsed.records.count, 1)
        let record = parsed.records[0].record
        XCTAssertEqual(record.title, "Kickoff, part 1")
        XCTAssertEqual(record.summaryMarkdown, "### Context\n- One, two\n- He said \"yes\"")
        XCTAssertEqual(record.transcript, "line one\r\nline two")
        XCTAssertEqual(record.notes, "")
        XCTAssertEqual(record.createdAt.timeIntervalSince1970, 1_773_917_901.832, accuracy: 0.001)
    }

    func testRejectsFileWithoutGranolaColumns() {
        XCTAssertThrowsError(try GranolaExportParser.parse(Data("a,b\n1,2\n".utf8))) { error in
            XCTAssertEqual(
                error as? GranolaExportError,
                .missingColumns(["document_id", "document_title", "document_created", "summary", "notes", "transcript"])
            )
        }
    }

    func testThrowsOnTruncatedQuotedField() {
        let csv = header + "\nx,a@example.com,\"open title,WS,2026-03-19T10:58:21Z,s,n,t\n"
        XCTAssertThrowsError(try GranolaExportParser.parse(Data(csv.utf8))) { error in
            XCTAssertEqual(error as? GranolaExportError, .unterminatedQuotedField(row: 1))
        }
    }

    func testReportsUnusableRowsByNumberOnly() throws {
        let csv = header + "\n"
            + ",a@example.com,No id,WS,2026-03-19T10:58:21Z,s,,t\n"
            + "abc,a@example.com,Bad date,WS,yesterday,s,,t\n"
            + "def,a@example.com,,WS,2026-03-19T10:58:21Z,s,,t\n"
        let parsed = try GranolaExportParser.parse(Data(csv.utf8))
        XCTAssertEqual(parsed.rejected.map(\.row), [1, 2])
        XCTAssertEqual(parsed.rejected.map(\.reason), ["missing document_id", "unreadable document_created"])
        XCTAssertEqual(parsed.records.map(\.record.title), ["Granola meeting"])
    }

    func testRejectsMalformedRowsInsteadOfImportingThemHalfRight() throws {
        let ok = "2026-03-19T10:58:21Z"
        let csv = header + "\n"
            + "a1,u,Bad\"quote,WS,\(ok),s,n,t\n"
            + "a2,u,\"Closed\"tail,WS,\(ok),s,n,t\n"
            + "a3,u,Short row,WS,\(ok),s\n"
            + "a4,u,Good,WS,\(ok),s,n,\n"
            + "a5,u,Last,WS,\(ok),s,n,\"final\""
        let parsed = try GranolaExportParser.parse(Data(csv.utf8))
        XCTAssertEqual(parsed.rejected.map(\.row), [1, 2, 3])
        XCTAssertEqual(parsed.rejected.map(\.reason), [
            "quote inside an unquoted field", "text after a closing quote", "expected 8 fields, found 6"
        ])
        XCTAssertEqual(parsed.records.map(\.record.documentID), ["a4", "a5"])
        XCTAssertEqual(parsed.records[0].record.transcript, "", "empty last field is valid")
        XCTAssertEqual(parsed.records[1].record.transcript, "final", "file without final line break")
    }

    func testMalformedHeaderThrows() {
        XCTAssertThrowsError(try GranolaExportParser.parse(Data("document_\"id,x\n".utf8))) { error in
            XCTAssertEqual(error as? GranolaExportError, .malformedHeader)
        }
    }

    func testGranolaUUIDThatCollidesWithLocalMeetingGetsNamespacedID() async throws {
        let root = granolaTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let shared = "33333333-3333-4333-8333-333333333333"
        let local = Meeting(id: UUID(uuidString: shared)!, title: "Recorded here", startDate: Date(timeIntervalSince1970: 1_800_000_000))
        try await repository.save(local)
        let csv = header + "\n\(shared),u,From Granola,WS,2026-04-02T09:00:00Z,s,n,t\n"
        let importer = GranolaMeetingImporter()

        let first = try await importer.importExport(Data(csv.utf8), into: repository)
        XCTAssertEqual(first.imported, 1)
        XCTAssertEqual(first.alreadyPresent, 0)
        let namespaced = GranolaMeetingImporter.namespacedMeetingID(forGranolaDocumentID: shared)
        let imported = try await repository.meeting(id: namespaced)
        XCTAssertEqual(imported?.importedSource?.externalID, shared)
        let untouched = try await repository.meeting(id: local.id)
        XCTAssertEqual(untouched?.title, "Recorded here")
        XCTAssertNil(untouched?.importedSource)

        let again = try await importer.importExport(Data(csv.utf8), into: repository)
        XCTAssertEqual(again.imported, 0)
        XCTAssertEqual(again.alreadyPresent, 1)
    }

    func testReimportWithDifferentUUIDCaseIsTheSameNote() async throws {
        let root = granolaTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let lower = "abcdef01-2345-4678-89ab-cdef01234567"
        let line = ",u,Note,WS,2026-04-02T09:00:00Z,s,n,t\n"
        let importer = GranolaMeetingImporter()
        let first = try await importer.importExport(Data((header + "\n" + lower + line).utf8), into: repository)
        XCTAssertEqual(first.imported, 1)
        let second = try await importer.importExport(Data((header + "\n" + lower.uppercased() + line).utf8), into: repository)
        XCTAssertEqual(second.imported, 0)
        XCTAssertEqual(second.alreadyPresent, 1)
        let both = header + "\n" + lower + line + lower.uppercased() + line
        let parsedTwice = try await importer.importExport(Data(both.utf8), into: repository)
        XCTAssertEqual(parsedTwice.rejected.map(\.reason), ["duplicate document_id in file"])
        let count = try await repository.meetings().count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(
            GranolaMeetingImporter.namespacedMeetingID(forGranolaDocumentID: lower),
            GranolaMeetingImporter.namespacedMeetingID(forGranolaDocumentID: lower.uppercased())
        )
    }

    func testMeetingIDIsStableAndUsesGranolaUUIDWhenPresent() {
        let uuid = "9E8DE010-BBB6-45A0-A545-BC461A3B36D4"
        XCTAssertEqual(GranolaMeetingImporter.meetingID(forGranolaDocumentID: uuid.lowercased()).uuidString, uuid)
        let hashed = GranolaMeetingImporter.meetingID(forGranolaDocumentID: "not-a-uuid")
        XCTAssertEqual(hashed, GranolaMeetingImporter.meetingID(forGranolaDocumentID: "not-a-uuid"))
        XCTAssertNotEqual(hashed, GranolaMeetingImporter.meetingID(forGranolaDocumentID: "other"))
    }

    func testImportIsIdempotentAndRoundTripsThroughSQLite() async throws {
        let root = granolaTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let csv = header + "\n"
            + "11111111-1111-4111-8111-111111111111,a@example.com,Mentoring,WS,2026-04-02T09:00:00Z,\"- Summary\",my note,\"hola, què tal\"\n"
            + "22222222-2222-4222-8222-222222222222,a@example.com,Internal,WS,2026-05-02T09:00:00Z,s2,,t2\n"
            + "22222222-2222-4222-8222-222222222222,a@example.com,Internal again,WS,2026-05-02T09:00:00Z,s2,,t2\n"
        let importer = GranolaMeetingImporter()
        let importedAt = Date(timeIntervalSince1970: 2_000_000_000)

        let first = try await importer.importExport(Data(csv.utf8), into: repository, importedAt: importedAt)
        XCTAssertEqual(first.imported, 2)
        XCTAssertEqual(first.alreadyPresent, 0)
        XCTAssertEqual(first.rejected.map(\.reason), ["duplicate document_id in file"])

        let second = try await importer.importExport(Data(csv.utf8), into: repository, importedAt: importedAt)
        XCTAssertEqual(second.imported, 0)
        XCTAssertEqual(second.alreadyPresent, 2)

        let meetings = try await repository.meetings()
        XCTAssertEqual(meetings.map(\.title), ["Internal", "Mentoring"])
        let mentoring = try XCTUnwrap(meetings.last)
        XCTAssertEqual(mentoring.status, .completed)
        XCTAssertTrue(mentoring.transcriptSegments.isEmpty, "Imported text must not pose as TwinVault evidence")
        XCTAssertTrue(mentoring.audioRecordings.isEmpty)
        let source = try XCTUnwrap(mentoring.importedSource)
        XCTAssertEqual(source.provider, .granola)
        XCTAssertEqual(source.externalID, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(source.summaryMarkdown, "- Summary")
        XCTAssertEqual(source.ownNotes, "my note")
        XCTAssertEqual(source.transcriptText, "hola, què tal")
        XCTAssertEqual(source.importedAt, importedAt)
    }

    func testImportedTextSurvivesResaveWithoutSourceAndIsRemovedWithMeeting() async throws {
        let root = granolaTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = VaultPaths(root: root)
        let repository = try SQLiteMeetingRepository(paths: paths)
        let csv = header + "\n11111111-1111-4111-8111-111111111111,a@example.com,M,WS,2026-04-02T09:00:00Z,s,,t\n"
        _ = try await GranolaMeetingImporter().importExport(Data(csv.utf8), into: repository)

        // Simulates an older build: it knows nothing about importedSource and
        // re-saves the meeting after renaming it.
        let all = try await repository.meetings()
        var meeting = try XCTUnwrap(all.first)
        meeting.importedSource = nil
        meeting.title = "Renamed"
        try await repository.save(meeting)

        let fetched = try await repository.meeting(id: meeting.id)
        let reloaded = try XCTUnwrap(fetched)
        XCTAssertEqual(reloaded.title, "Renamed")
        XCTAssertEqual(reloaded.importedSource?.transcriptText, "t")

        let payload = try XCTUnwrap(try rawPayload(paths: paths, id: meeting.id))
        XCTAssertFalse(payload.contains("importedSource"), "Imported text belongs in its own table")

        try await repository.delete(id: meeting.id)
        XCTAssertEqual(try importedSourceRowCount(paths: paths), 0)
    }
}

private func granolaTestRoot() -> URL {
    URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appending(path: "TwinVaultGranolaTests-\(UUID().uuidString)")
}

private func withDatabase<T>(_ paths: VaultPaths, _ body: (OpaquePointer?) throws -> T) throws -> T {
    var database: OpaquePointer?
    guard sqlite3_open(paths.sqliteStore.path, &database) == SQLITE_OK else {
        throw SQLiteMeetingRepositoryError.openFailed("test")
    }
    defer { sqlite3_close(database) }
    return try body(database)
}

private func rawPayload(paths: VaultPaths, id: UUID) throws -> String? {
    try withDatabase(paths) { database in
        var statement: OpaquePointer?
        sqlite3_prepare_v2(database, "SELECT CAST(payload AS TEXT) FROM meetings WHERE id = '\(id.uuidString)'", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }
}

private func importedSourceRowCount(paths: VaultPaths) throws -> Int {
    try withDatabase(paths) { database in
        var statement: OpaquePointer?
        sqlite3_prepare_v2(database, "SELECT count(*) FROM imported_meeting_sources", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        sqlite3_step(statement)
        return Int(sqlite3_column_int(statement, 0))
    }
}
