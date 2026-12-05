import Foundation

/// A future event from the Mac's local calendar. Only title, times and
/// attendee display names are read (never e-mail addresses).
struct UpcomingCalendarEvent: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let startDate: Date
    let endDate: Date
    let attendeeNames: [String]
}

extension CalendarEventSelector {
    /// Longer than this is a stay, a trip or a reminder block, not a meeting.
    static let maxMeetingDuration: TimeInterval = 10 * 60 * 60

    /// Timed events that have not ended and start within the window,
    /// soonest first. Multi-hour blocks (stays, trips) are left out.
    static func upcoming(
        _ candidates: [(id: String, candidate: Candidate)],
        now: Date,
        horizon: TimeInterval
    ) -> [UpcomingCalendarEvent] {
        candidates
            .filter {
                !$0.candidate.isAllDay && $0.candidate.endDate > now
                    && $0.candidate.startDate <= now.addingTimeInterval(horizon)
                    && $0.candidate.endDate.timeIntervalSince($0.candidate.startDate) <= maxMeetingDuration
            }
            .sorted { $0.candidate.startDate < $1.candidate.startDate }
            .map { item in
                let title = item.candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return UpcomingCalendarEvent(
                    id: item.id,
                    title: title.isEmpty ? "Reunión sin título" : title,
                    startDate: item.candidate.startDate,
                    endDate: item.candidate.endDate,
                    attendeeNames: item.candidate.attendeeNames
                )
            }
    }
}

/// What to look at before an upcoming meeting, built only from meetings
/// already in this vault. Pure and local: no model, no network.
struct MeetingPreparation: Equatable {
    /// Past meetings that seem related, newest first.
    let related: [Meeting]
    /// Bullets from the "next steps" part of the latest related summary.
    let followUps: [String]
    /// The names or title words that produced the matches.
    let matchedTerms: [String]

    var lastMeeting: Meeting? { related.first }
}

enum MeetingPreparationBuilder {
    static let maxRelated = 6
    static let maxFollowUps = 8

    private static let stopwords: Set<String> = [
        "reunion", "reuniones", "meeting", "meetings", "llamada", "call", "videollamada", "with", "para",
        "sobre", "entre", "seguimiento", "follow", "followup", "weekly", "semanal", "mensual", "sesion",
        "session", "teams", "zoom", "google", "meet", "online", "presencial", "hora", "horas", "minutos",
        "chat", "sync", "catch", "update", "touch", "base", "point", "punto", "amb", "trobada", "the", "and",
        "del", "las", "los", "una", "uno", "con"
    ]

    private static let followUpHeading = try! NSRegularExpression(
        pattern: "next step|próximos pasos|proximos pasos|siguientes pasos|acciones|action item|to ?do|pendiente|seguents passos|propers passos|follow",
        options: [.caseInsensitive]
    )

    static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "es_ES"))
    }

    static func words(_ value: String) -> [String] {
        fold(value)
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { $0.count >= 4 && !stopwords.contains($0) }
    }

    fileprivate static func searchableText(_ meeting: Meeting) -> (title: String, body: String) {
        var body = meeting.notes.map(\.text).joined(separator: "\n")
        if let source = meeting.importedSource {
            body += "\n" + source.summaryMarkdown + "\n" + source.ownNotes
        }
        return (" " + words(meeting.title).joined(separator: " ") + " ",
                " " + words(body).joined(separator: " ") + " ")
    }

    static func build(
        for event: UpcomingCalendarEvent,
        meetings: [Meeting],
        now: Date = .now
    ) -> MeetingPreparation {
        build(for: event, index: MeetingPreparationIndex(meetings: meetings), now: now)
    }

    /// Same as `build(for:meetings:now:)`, reusing normalised texts so several
    /// events can be prepared without re-reading every summary each time.
    static func build(
        for event: UpcomingCalendarEvent,
        index: MeetingPreparationIndex,
        now: Date = .now
    ) -> MeetingPreparation {
        let cutoff = min(now, event.startDate)
        let entries = index.entries.filter { $0.meeting.startDate < cutoff }
        let past = entries.map(\.meeting)
        guard !past.isEmpty else { return MeetingPreparation(related: [], followUps: [], matchedTerms: []) }
        let texts = entries.map { (title: $0.title, body: $0.body) }

        func frequency(_ term: String) -> Double {
            let needle = " \(term) "
            let hits = texts.filter { $0.title.contains(needle) || $0.body.contains(needle) }.count
            return Double(hits) / Double(past.count)
        }
        // A term that appears in a large share of all meetings (the owner's own
        // name, a company-wide word) says nothing about this meeting.
        func distinctive(_ term: String) -> Bool { past.count < 5 || frequency(term) <= 0.4 }

        let nameTerms = Array(Set(event.attendeeNames.flatMap(words))).filter(distinctive).sorted()
        let titleTerms = Set(words(event.title)).subtracting(nameTerms).filter(distinctive).sorted()

        var scored: [(meeting: Meeting, score: Int)] = []
        var used = Set<String>()
        for (meeting, text) in zip(past, texts) {
            var score = 0
            for term in nameTerms {
                let needle = " \(term) "
                if text.title.contains(needle) { score += 3; used.insert(term) }
                else if text.body.contains(needle) { score += 2; used.insert(term) }
            }
            for term in titleTerms {
                let needle = " \(term) "
                if text.title.contains(needle) { score += 2; used.insert(term) }
                else if text.body.contains(needle) { score += 1; used.insert(term) }
            }
            if score >= 2 { scored.append((meeting, score)) }
        }
        let related = scored
            .sorted { $0.meeting.startDate > $1.meeting.startDate }
            .prefix(maxRelated)
            .map(\.meeting)
        let followUps = related.first.map(followUps(in:)) ?? []
        return MeetingPreparation(related: Array(related), followUps: followUps, matchedTerms: used.sorted())
    }

    /// Other meetings (before or after) that share distinctive title words or
    /// participant names with `meeting`, newest first.
    static func related(to meeting: Meeting, in meetings: [Meeting], persons: [Person] = []) -> [Meeting] {
        let names = meeting.participants.compactMap { participant in
            persons.first { $0.id == participant.personID }?.displayName
        }
        let pseudoEvent = UpcomingCalendarEvent(
            id: meeting.id.uuidString, title: meeting.title,
            startDate: .distantFuture, endDate: .distantFuture, attendeeNames: names
        )
        return build(for: pseudoEvent, meetings: meetings.filter { $0.id != meeting.id }, now: .distantFuture).related
    }

    /// Bullets under the first heading that reads like "next steps".
    static func followUps(in meeting: Meeting) -> [String] {
        guard let summary = meeting.importedSource?.summaryMarkdown, !summary.isEmpty else { return [] }
        var collecting = false
        var result: [String] = []
        for block in MarkdownBlock.parse(summary) {
            switch block {
            case let .heading(_, text):
                if collecting { return result }
                let range = NSRange(text.startIndex..., in: text)
                collecting = followUpHeading.firstMatch(in: text, range: range) != nil
            case let .bullet(_, text):
                if collecting { result.append(text) }
            case let .paragraph(text):
                if collecting { result.append(text) }
            }
            if result.count >= maxFollowUps { break }
        }
        return result
    }
}

/// Normalised title and body words of each meeting, computed once.
struct MeetingPreparationIndex {
    struct Entry {
        let meeting: Meeting
        let title: String
        let body: String
    }

    let entries: [Entry]

    init(meetings: [Meeting]) {
        entries = meetings.map { meeting in
            let text = MeetingPreparationBuilder.searchableText(meeting)
            return Entry(meeting: meeting, title: text.title, body: text.body)
        }
    }
}
