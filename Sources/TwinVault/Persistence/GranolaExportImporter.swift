import CryptoKit
import Foundation

/// One row of Granola's "Generate CSV" export (Settings → Profile).
struct GranolaExportRecord: Equatable, Sendable {
    let documentID: String
    let title: String
    let createdAt: Date
    let summaryMarkdown: String
    let notes: String
    let transcript: String
}

enum GranolaExportError: Error, Equatable, LocalizedError {
    case notUTF8
    case missingColumns([String])
    case unterminatedQuotedField(row: Int)
    case malformedHeader

    var errorDescription: String? {
        switch self {
        case .notUTF8: "The Granola export is not UTF-8 text."
        case let .missingColumns(columns):
            "The file is not a Granola export. Missing columns: \(columns.joined(separator: ", "))."
        case let .unterminatedQuotedField(row): "The Granola export is cut off near row \(row)."
        case .malformedHeader: "The first line of the Granola export is not valid CSV."
        }
    }
}

struct GranolaImportReport: Equatable, Sendable {
    var imported = 0
    var alreadyPresent = 0
    /// Row numbers (1 = first data row) and the reason each was skipped.
    /// Deliberately carries no title or content.
    var rejected: [(row: Int, reason: String)] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.imported == rhs.imported && lhs.alreadyPresent == rhs.alreadyPresent
            && lhs.rejected.map(\.row) == rhs.rejected.map(\.row)
            && lhs.rejected.map(\.reason) == rhs.rejected.map(\.reason)
    }
}

enum GranolaExportParser {
    static let requiredColumns = [
        "document_id", "document_title", "document_created", "summary", "notes", "transcript"
    ]

    /// Parses the export. Rows that cannot become a record are reported by
    /// number in `rejected`; a structurally broken file throws.
    static func parse(_ data: Data) throws -> (records: [(row: Int, record: GranolaExportRecord)], rejected: [(row: Int, reason: String)]) {
        guard var text = String(data: data, encoding: .utf8) else { throw GranolaExportError.notUTF8 }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let parsedRows = try csvRows(text)
        guard let headerRow = parsedRows.first else { throw GranolaExportError.missingColumns(requiredColumns) }
        guard headerRow.problem == nil else { throw GranolaExportError.malformedHeader }
        let header = headerRow.fields
        let index = Dictionary(header.enumerated().map { ($1.trimmingCharacters(in: .whitespaces), $0) },
                               uniquingKeysWith: { first, _ in first })
        let missing = requiredColumns.filter { index[$0] == nil }
        guard missing.isEmpty else { throw GranolaExportError.missingColumns(missing) }

        var records: [(Int, GranolaExportRecord)] = []
        var rejected: [(Int, String)] = []
        for (offset, parsedRow) in parsedRows.dropFirst().enumerated() {
            let rowNumber = offset + 1
            let fields = parsedRow.fields
            if fields.count == 1, fields[0].isEmpty, parsedRow.problem == nil { continue }
            if let problem = parsedRow.problem {
                rejected.append((rowNumber, problem))
                continue
            }
            guard fields.count == header.count else {
                rejected.append((rowNumber, "expected \(header.count) fields, found \(fields.count)"))
                continue
            }
            func field(_ name: String) -> String { fields[index[name]!] }
            let documentID = field("document_id").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !documentID.isEmpty else {
                rejected.append((rowNumber, "missing document_id"))
                continue
            }
            guard let createdAt = parseDate(field("document_created")) else {
                rejected.append((rowNumber, "unreadable document_created"))
                continue
            }
            let title = field("document_title").trimmingCharacters(in: .whitespacesAndNewlines)
            records.append((rowNumber, GranolaExportRecord(
                documentID: documentID,
                title: title.isEmpty ? "Granola meeting" : title,
                createdAt: createdAt,
                summaryMarkdown: field("summary"),
                notes: field("notes"),
                transcript: field("transcript")
            )))
        }
        return (records.map { (row: $0.0, record: $0.1) }, rejected.map { (row: $0.0, reason: $0.1) })
    }

    static func parseDate(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }

    /// One CSV record. `problem` says why it is not valid RFC 4180 (a quote
    /// inside an unquoted field, or text after a closing quote); such a row
    /// is rejected rather than imported half right.
    struct CSVRow: Equatable {
        var fields: [String]
        var problem: String?
    }

    /// RFC 4180: comma separated, double-quoted fields may contain commas,
    /// line breaks and doubled quotes. Explicit states, on Unicode scalars so
    /// CRLF is handled exactly. An unterminated quoted field throws, because
    /// everything after it would be misread.
    static func csvRows(_ text: String) throws -> [CSVRow] {
        enum State { case start, unquoted, quoted, afterQuote }
        var rows: [CSVRow] = []
        var row = CSVRow(fields: [])
        var field = String.UnicodeScalarView()
        var state = State.start
        var scalars = text.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = nil

        func next() -> Unicode.Scalar? {
            if let value = pending { pending = nil; return value }
            return scalars.next()
        }
        func endField() { row.fields.append(String(field)); field.removeAll(); state = .start }
        func endRow() { endField(); rows.append(row); row = CSVRow(fields: []) }
        func flag(_ problem: String) { if row.problem == nil { row.problem = problem } }

        var sawAny = false
        while let scalar = next() {
            sawAny = true
            switch state {
            case .quoted:
                if scalar == "\"" {
                    if let following = next() {
                        if following == "\"" { field.append("\"") } else { state = .afterQuote; pending = following }
                    } else {
                        state = .afterQuote
                    }
                } else {
                    field.append(scalar)
                }
                continue
            case .start, .unquoted, .afterQuote:
                break
            }
            switch scalar {
            case ",": endField()
            case "\r":
                if let following = next(), following != "\n" { pending = following }
                endRow()
            case "\n": endRow()
            case "\"" where state == .start:
                state = .quoted
            case "\"":
                flag(state == .afterQuote ? "text after a closing quote" : "quote inside an unquoted field")
                field.append(scalar)
            default:
                if state == .afterQuote { flag("text after a closing quote") }
                field.append(scalar)
                if state == .start { state = .unquoted }
            }
        }
        if state == .quoted { throw GranolaExportError.unterminatedQuotedField(row: rows.count) }
        if sawAny, !(row.fields.isEmpty && field.isEmpty && state == .start) { endRow() }
        return rows
    }
}

struct GranolaMeetingImporter: Sendable {
    let workspaceID: UUID

    init(workspaceID: UUID = Workspace.localID) {
        self.workspaceID = workspaceID
    }

    /// Stable meeting id per Granola note, so importing the same export twice
    /// never duplicates a meeting. Granola ids are UUIDs; anything else is
    /// hashed into a name-based (version 5 style) UUID.
    static func meetingID(forGranolaDocumentID documentID: String) -> UUID {
        if let uuid = UUID(uuidString: documentID) { return uuid }
        return namespacedMeetingID(forGranolaDocumentID: documentID)
    }

    /// One spelling per Granola note: UUIDs in canonical upper case, anything
    /// else trimmed as is. Used for every comparison and for the namespaced id.
    static func canonicalDocumentID(_ documentID: String) -> String {
        let trimmed = documentID.trimmingCharacters(in: .whitespacesAndNewlines)
        return UUID(uuidString: trimmed)?.uuidString ?? trimmed
    }

    /// Name-based id in Granola's own namespace. Used for non-UUID ids, and
    /// when a Granola UUID is already taken by a meeting that is not that
    /// same Granola note (for example one recorded in TwinVault).
    static func namespacedMeetingID(forGranolaDocumentID documentID: String) -> UUID {
        let canonical = canonicalDocumentID(documentID)
        var bytes = Array(Insecure.SHA1.hash(data: Data("granola:\(canonical)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    func makeMeeting(from record: GranolaExportRecord, importedAt: Date, id: UUID? = nil) -> Meeting {
        let id = id ?? Self.meetingID(forGranolaDocumentID: record.documentID)
        return Meeting(
            id: id,
            workspaceID: workspaceID,
            title: record.title,
            startDate: record.createdAt,
            status: .completed,
            createdAt: importedAt,
            updatedAt: importedAt,
            importedSource: ImportedMeetingSource(
                meetingID: id,
                provider: .granola,
                externalID: record.documentID,
                sourceCreatedAt: record.createdAt,
                importedAt: importedAt,
                summaryMarkdown: record.summaryMarkdown,
                ownNotes: record.notes,
                transcriptText: record.transcript
            )
        )
    }

    /// Imports every new note. Notes already in the vault are left untouched
    /// (including any edits made in TwinVault since the first import).
    func importExport(
        _ data: Data,
        into repository: any MeetingRepository,
        importedAt: Date = .now
    ) async throws -> GranolaImportReport {
        let parsed = try GranolaExportParser.parse(data)
        var report = GranolaImportReport()
        report.rejected = parsed.rejected
        var seen = Set<UUID>()
        func isSameNote(_ existing: Meeting, _ record: GranolaExportRecord) -> Bool {
            guard let source = existing.importedSource, source.provider == .granola else { return false }
            return Self.canonicalDocumentID(source.externalID) == Self.canonicalDocumentID(record.documentID)
        }
        var seenDocuments = Set<String>()
        for (row, record) in parsed.records {
            guard seenDocuments.insert(Self.canonicalDocumentID(record.documentID)).inserted else {
                report.rejected.append((row, "duplicate document_id in file"))
                continue
            }
            var meeting = makeMeeting(from: record, importedAt: importedAt)
            if let existing = try await repository.meeting(id: meeting.id) {
                if isSameNote(existing, record) {
                    report.alreadyPresent += 1
                    continue
                }
                // The id belongs to another meeting: use Granola's namespace.
                meeting = makeMeeting(
                    from: record, importedAt: importedAt,
                    id: Self.namespacedMeetingID(forGranolaDocumentID: record.documentID)
                )
                if let other = try await repository.meeting(id: meeting.id) {
                    if isSameNote(other, record) { report.alreadyPresent += 1 } else {
                        report.rejected.append((row, "id already used by another meeting"))
                    }
                    continue
                }
            }
            guard seen.insert(meeting.id).inserted else {
                report.rejected.append((row, "duplicate document_id in file"))
                continue
            }
            try await repository.save(meeting)
            report.imported += 1
        }
        return report
    }
}
