import Foundation

/// Upcoming meetings from Outlook (Microsoft 365) delivered by Company OS.
///
/// Contract: Company OS writes `calendar-upcoming.json` into the vault's
/// `inbox` folder. TwinVault only reads it; it never calls Company OS or
/// Microsoft for this. Attendees are display names; `attendee_emails` is
/// optional and kept with the meeting when one is recorded (D4). A feed older than `maxAge` is ignored and TwinVault falls back
/// to the Mac calendars the owner marked as work.
///
/// ```json
/// {
///   "schema": 1,
///   "source": "outlook-m365",
///   "generated_at": "2026-12-06T08:00:00Z",
///   "events": [
///     {"id": "AAMk…", "title": "Cliente A · arranque",
///      "start": "2026-12-07T08:30:00Z", "end": "2026-12-07T09:30:00Z",
///      "attendees": ["Gilles", "Dani"],
///      "attendee_emails": ["gilles@cliente-a.com"], "is_all_day": false}
///   ]
/// }
/// ```
struct CompanyOSCalendarFeed: Equatable, Sendable {
    static let fileName = "calendar-upcoming.json"
    static let supportedSchema = 1
    static let expectedSource = "outlook-m365"
    static let maxAge: TimeInterval = 24 * 60 * 60
    /// A feed dated further ahead than this is wrong, not fresh.
    static let maxClockSkew: TimeInterval = 10 * 60
    static let maxFileSize = 2 * 1024 * 1024
    static let maxEvents = 1_000
    static let maxAttendees = 200
    static let maxTextLength = 500

    let generatedAt: Date
    let events: [UpcomingCalendarEvent]

    enum ReadResult: Equatable, Sendable {
        case missing
        case stale(generatedAt: Date)
        case invalid(String)
        case fresh(CompanyOSCalendarFeed)
    }

    private struct Payload: Decodable {
        struct Event: Decodable {
            let id: String
            let title: String?
            let start: String
            let end: String
            let attendees: [String]?
            let attendee_emails: [String]?
            let is_all_day: Bool?
        }
        let schema: Int
        let source: String?
        let generated_at: String
        let events: [Event]
    }

    static func url(in paths: VaultPaths) -> URL {
        paths.root.appending(path: "inbox", directoryHint: .isDirectory).appending(path: fileName)
    }

    /// Reads the feed only if it is a regular file (not a link, folder or
    /// device) no bigger than `maxFileSize`. Call it off the main actor.
    static func read(paths: VaultPaths, now: Date = .now, horizon: TimeInterval = 7 * 24 * 60 * 60) -> ReadResult {
        let url = url(in: paths)
        let fileManager = FileManager.default
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path(percentEncoded: false)) else {
            return .missing
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            return .invalid("El calendario de Company OS no es un archivo normal.")
        }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxFileSize else { return .invalid("El calendario de Company OS es demasiado grande.") }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .missing }
        defer { try? handle.close() }
        // Read at most one byte over the limit, in case the file grew.
        guard let data = try? handle.read(upToCount: maxFileSize + 1), data.count <= maxFileSize else {
            return .invalid("El calendario de Company OS es demasiado grande.")
        }
        return parse(data, now: now, horizon: horizon)
    }

    static func parse(_ data: Data, now: Date, horizon: TimeInterval) -> ReadResult {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return .invalid("El archivo de calendario de Company OS no se puede leer.")
        }
        guard payload.schema == supportedSchema else {
            return .invalid("Versión de calendario de Company OS no compatible (\(payload.schema)).")
        }
        guard payload.source == expectedSource else {
            return .invalid("El calendario de Company OS no viene de Outlook.")
        }
        guard let generatedAt = GranolaExportParser.parseDate(payload.generated_at) else {
            return .invalid("El calendario de Company OS no indica cuándo se generó.")
        }
        guard generatedAt.timeIntervalSince(now) <= maxClockSkew else {
            return .invalid("El calendario de Company OS tiene una fecha futura.")
        }
        if now.timeIntervalSince(generatedAt) > maxAge { return .stale(generatedAt: generatedAt) }
        guard payload.events.count <= maxEvents else {
            return .invalid("El calendario de Company OS trae demasiados eventos.")
        }
        // Any malformed event invalidates the whole feed, so a broken export
        // never replaces the Mac calendars with a partial agenda.
        var seenIDs = Set<String>()
        var candidates: [(id: String, candidate: CalendarEventSelector.Candidate)] = []
        for event in payload.events {
            let id = event.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let attendees = event.attendees ?? []
            let emails = event.attendee_emails ?? []
            guard !id.isEmpty, id.count <= maxTextLength, seenIDs.insert(id).inserted,
                  (event.title ?? "").count <= maxTextLength,
                  attendees.count <= maxAttendees,
                  attendees.allSatisfy({ $0.count <= maxTextLength }),
                  emails.count <= maxAttendees,
                  emails.allSatisfy({ $0.count <= maxTextLength }),
                  let start = GranolaExportParser.parseDate(event.start),
                  let end = GranolaExportParser.parseDate(event.end), end >= start
            else {
                return .invalid("El calendario de Company OS tiene eventos que no se pueden leer.")
            }
            let names = attendees
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.contains("@") }
            candidates.append((id: "m365:\(id)", candidate: .init(
                title: event.title, startDate: start, endDate: end,
                isAllDay: event.is_all_day ?? false, attendeeNames: names,
                attendeeEmails: AttendeeEmail.normalized(emails)
            )))
        }
        return .fresh(CompanyOSCalendarFeed(
            generatedAt: generatedAt,
            events: CalendarEventSelector.upcoming(candidates, now: now, horizon: horizon)
        ))
    }
}

/// Where «Próximas» comes from right now, shown to the owner.
enum UpcomingSource: Equatable, Sendable {
    case companyOS(updatedAt: Date)
    case macCalendars
    case none(reason: String?)
}
