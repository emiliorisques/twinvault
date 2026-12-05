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

    var errorDescription: String? {
        switch self {
        case .notUTF8: "The Granola export is not UTF-8 text."
        case let .missingColumns(columns):
            "The file is not a Granola export. Missing columns: \(columns.joined(separator: ", "))."
        case let .unterminatedQuotedField(row): "The Granola export is cut off near row \(row)."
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
        let rows = try csvRows(text)
        guard let header = rows.first else { throw GranolaExportError.missingColumns(requiredColumns) }
        let index = Dictionary(header.enumerated().map { ($1.trimmingCharacters(in: .whitespaces), $0) },
                               uniquingKeysWith: { first, _ in first })
        let missing = requiredColumns.filter { index[$0] == nil }
        guard missing.isEmpty else { throw GranolaExportError.missingColumns(missing) }

        var records: [(Int, GranolaExportRecord)] = []
        var rejected: [(Int, String)] = []
        for (offset, fields) in rows.dropFirst().enumerated() {
            let rowNumber = offset + 1
            if fields.count == 1, fields[0].isEmpty { continue }
            func field(_ name: String) -> String {
                let position = index[name]!
                return position < fields.count ? fields[position] : ""
            }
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

    /// RFC 4180: comma separated, double-quoted fields may contain commas,
    /// line breaks and doubled quotes. Works on Unicode scalars so CRLF is
    /// handled explicitly.
    static func csvRows(_ text: String) throws -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var inQuotes = false
        var scalars = text.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = nil

        func next() -> Unicode.Scalar? {
            if let value = pending { pending = nil; return value }
            return scalars.next()
        }
        func endField() { row.append(String(field)); field.removeAll() }
        func endRow() { endField(); rows.append(row); row.removeAll() }

        var sawAny = false
        while let scalar = next() {
            sawAny = true
            if inQuotes {
                if scalar == "\"" {
                    if let following = next() {
                        if following == "\"" { field.append("\"") } else { inQuotes = false; pending = following }
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(scalar)
                }
                continue
            }
            switch scalar {
            case "\"" where field.isEmpty: inQuotes = true
            case ",": endField()
            case "\r":
                if let following = next(), following != "\n" { pending = following }
                endRow()
            case "\n": endRow()
            default: field.append(scalar)
            }
        }
        if inQuotes { throw GranolaExportError.unterminatedQuotedField(row: rows.count) }
        if sawAny, !(row.isEmpty && field.isEmpty) { endRow() }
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
        var bytes = Array(Insecure.SHA1.hash(data: Data("granola:\(documentID)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    func makeMeeting(from record: GranolaExportRecord, importedAt: Date) -> Meeting {
        let id = Self.meetingID(forGranolaDocumentID: record.documentID)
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
        for (row, record) in parsed.records {
            let meeting = makeMeeting(from: record, importedAt: importedAt)
            guard seen.insert(meeting.id).inserted else {
                report.rejected.append((row, "duplicate document_id in file"))
                continue
            }
            if try await repository.meeting(id: meeting.id) != nil {
                report.alreadyPresent += 1
                continue
            }
            try await repository.save(meeting)
            report.imported += 1
        }
        return report
    }
}
