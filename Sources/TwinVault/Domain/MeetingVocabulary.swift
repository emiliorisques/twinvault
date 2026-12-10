import Foundation

/// Phase 3 (10 Dec): the calendar event a recording belongs to, its
/// automatic vocabulary, and the check at Stop that the right event was
/// chosen.

/// The calendar event a meeting was started from (or relinked to). Local
/// only; kept with the meeting so the vocabulary can use its attendees and
/// location and the event choice can be checked when the recording stops.
struct MeetingCalendarEvent: Codable, Equatable, Sendable {
    let title: String
    let startDate: Date
    let endDate: Date
    /// Readable attendee names (never e-mail addresses).
    let attendeeNames: [String]
    let location: String?

    init(title: String, startDate: Date, endDate: Date, attendeeNames: [String], location: String? = nil) {
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.startDate = startDate
        self.endDate = max(startDate, endDate)
        self.attendeeNames = attendeeNames
        self.location = location.flatMap(MeetingCalendarEvent.cleanLocation)
    }

    init(_ candidate: CalendarEventSelector.Candidate) {
        self.init(
            title: candidate.title ?? "",
            startDate: candidate.startDate,
            endDate: candidate.endDate,
            attendeeNames: candidate.attendeeNames,
            location: candidate.location
        )
    }

    init(_ event: UpcomingCalendarEvent) {
        self.init(
            title: event.title, startDate: event.startDate, endDate: event.endDate,
            attendeeNames: event.attendeeNames, location: event.location
        )
    }

    /// A location without call links; nil when nothing readable is left.
    static func cleanLocation(_ raw: String) -> String? {
        let parts = raw.split(whereSeparator: { $0 == "\n" || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.lowercased().contains("http") && !$0.contains("@") }
        let text = parts.joined(separator: ", ")
        return text.isEmpty ? nil : String(text.prefix(200))
    }
}

// MARK: - Automatic vocabulary

/// Vocabulary hints for the transcription engines, built from what is known
/// about the meeting. Prompt guidance only: nothing in the transcript is
/// replaced afterwards.
enum MeetingVocabularyBuilder {
    enum Source: String, CaseIterable, Sendable {
        case people, organizations, location, title, template, manual
    }

    struct Input: Sendable {
        var personNames: [String] = []
        var calendarAttendeeNames: [String] = []
        var attendeeEmails: [String] = []
        var internalDomains: Set<String> = AttendeeEmail.defaultInternalDomains
        var title: String = ""
        var location: String? = nil
        var templateItems: [String] = []
        var manualTerms: [String] = []
    }

    struct Result: Equatable, Sendable {
        let terms: [String]
        let candidateCount: Int
        /// Kept terms per source.
        let sourceCounts: [Source: Int]
        var isTruncated: Bool { candidateCount > terms.count }

        /// Engine parameters: kept terms per source.
        var parameters: [String: String] {
            Dictionary(uniqueKeysWithValues: Source.allCases.map {
                ("vocabulary\($0.rawValue.prefix(1).uppercased())\($0.rawValue.dropFirst())", String(sourceCounts[$0] ?? 0))
            })
        }
    }

    /// Order: people, organizations, location, title, template, manual.
    /// Duplicates (case and accents aside) keep their first, higher-priority
    /// place; the list is capped at `limit` (the providers' limit).
    static func build(_ input: Input, limit: Int = ContextualVocabulary.maximumTerms) -> Result {
        let candidates: [(Source, String)] =
            (input.personNames + input.calendarAttendeeNames).map { (.people, $0) }
            + organizations(fromEmails: input.attendeeEmails, internalDomains: input.internalDomains).map { (.organizations, $0) }
            + locationTerms(input.location).map { (.location, $0) }
            + properNouns(in: input.title).map { (.title, $0) }
            + input.templateItems.flatMap(properNouns(in:)).map { (.template, $0) }
            + input.manualTerms.map { (.manual, $0) }
        var seen = Set<String>()
        var accepted: [(Source, String)] = []
        for (source, candidate) in candidates {
            guard let term = ContextualVocabulary.sanitize([candidate]).first else { continue }
            let key = term.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if seen.insert(key).inserted { accepted.append((source, term)) }
        }
        let kept = Array(accepted.prefix(max(0, limit)))
        var counts: [Source: Int] = [:]
        for (source, _) in kept { counts[source, default: 0] += 1 }
        return Result(terms: kept.map(\.1), candidateCount: accepted.count, sourceCounts: counts)
    }

    /// Second-level labels that are not the organization («co» in acme.co.uk).
    static let secondLevelLabels: Set<String> = ["co", "com", "org", "net", "gov", "gob", "ac", "edu", "nom"]

    /// «Acme Labs» from laura@mail.acme-labs.co.uk. Personal providers and
    /// the team's own domain give nothing.
    static func organizations(fromEmails emails: [String], internalDomains: Set<String>) -> [String] {
        var result: [String] = []
        for email in emails {
            guard let domain = AttendeeEmail.normalize(email).flatMap({
                AttendeeEmail.companyDomain(of: $0, internalDomains: internalDomains)
            }) else { continue }
            var labels = domain.split(separator: ".").map(String.init)
            guard labels.count >= 2 else { continue }
            labels.removeLast()
            if labels.count >= 2, let last = labels.last, secondLevelLabels.contains(last) { labels.removeLast() }
            guard let label = labels.last, label.count >= 2 else { continue }
            let name = label.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
            if !result.contains(name) { result.append(name) }
        }
        return result
    }

    static func locationTerms(_ location: String?) -> [String] {
        guard let location = location.flatMap(MeetingCalendarEvent.cleanLocation) else { return [] }
        return location.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Small words that may sit inside a proper name («Fira de Barcelona»).
    static let connectors: Set<String> = ["de", "del", "la", "las", "los", "el", "of", "the"]

    /// Runs of capitalised words («Demo Day»), plus words with an inner
    /// capital or digits mixed with letters («ChatGPT», «Q4»). A single
    /// capitalised first word is sentence case, not a name, and is skipped.
    static func properNouns(in text: String) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace || ",;:|/()[]«»\"“”·–—".contains($0) })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".!?'’")) }
            .filter { !$0.isEmpty }
        func capitalised(_ word: String) -> Bool { word.first?.isUppercase == true }
        func distinctive(_ word: String) -> Bool {
            let letters = word.filter(\.isLetter)
            let innerCapital = word.dropFirst().contains(where: \.isUppercase)
            let mixedDigits = word.contains(where: \.isNumber) && !letters.isEmpty
            return innerCapital || mixedDigits || (letters.count >= 2 && letters == letters.uppercased() && letters != letters.lowercased())
        }
        var result: [String] = []
        var run: [String] = []
        var runStart = 0
        func close() {
            while let last = run.last, connectors.contains(last.lowercased()) { run.removeLast() }
            defer { run = [] }
            guard !run.isEmpty else { return }
            if run.count == 1, runStart == 0, !distinctive(run[0]) { return }
            result.append(run.joined(separator: " "))
        }
        for (index, word) in words.enumerated() {
            if capitalised(word) || distinctive(word) {
                if run.isEmpty { runStart = index }
                run.append(word)
            } else if !run.isEmpty, connectors.contains(word.lowercased()) {
                run.append(word)
            } else {
                close()
            }
        }
        close()
        return result
    }
}

// MARK: - Event choice at Stop

/// Compares a recording's real time span with the calendar events around it
/// and suggests another event only when it clearly fits better. Pure.
enum CalendarEventRelinkAdvisor {
    /// The chosen event covers at least this share of the recording: keep it.
    static let wellCoveredShare = 0.6
    /// A suggested event must cover at least this share of the recording.
    static let minimumCandidateShare = 0.5
    /// … and this much more than the chosen event.
    static let minimumImprovement = 0.25
    /// Smaller margin enough when the chosen event has no attendees and the
    /// other has some (a calendar block versus a real meeting).
    static let attendeeImprovement = 0.1
    /// Recordings shorter than this are not checked.
    static let minimumRecordingDuration: TimeInterval = 5 * 60

    /// Share of the recording [start, end] that `event` covers.
    static func coverage(start: Date, end: Date, eventStart: Date, eventEnd: Date) -> Double {
        let duration = end.timeIntervalSince(start)
        guard duration > 0 else { return 0 }
        let overlap = min(end, eventEnd).timeIntervalSince(max(start, eventStart))
        return max(0, overlap) / duration
    }

    static func suggestion(
        recordingStart: Date,
        recordingEnd: Date,
        chosen: MeetingCalendarEvent?,
        candidates: [CalendarEventSelector.Candidate]
    ) -> CalendarEventSelector.Candidate? {
        guard recordingEnd.timeIntervalSince(recordingStart) >= minimumRecordingDuration else { return nil }
        let chosenShare = chosen.map {
            coverage(start: recordingStart, end: recordingEnd, eventStart: $0.startDate, eventEnd: $0.endDate)
        } ?? 0
        guard chosenShare < wellCoveredShare else { return nil }
        let chosenHasAttendees = !(chosen?.attendeeNames.isEmpty ?? true)
        func isChosen(_ candidate: CalendarEventSelector.Candidate) -> Bool {
            guard let chosen else { return false }
            return (candidate.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == chosen.title
                && candidate.startDate == chosen.startDate && candidate.endDate == chosen.endDate
        }
        let scored = candidates
            .filter {
                !$0.isAllDay && !isChosen($0)
                    && $0.endDate.timeIntervalSince($0.startDate) <= CalendarEventSelector.maxMeetingDuration
            }
            .map { candidate in
                (candidate: candidate,
                 share: coverage(start: recordingStart, end: recordingEnd, eventStart: candidate.startDate, eventEnd: candidate.endDate),
                 hasAttendees: !candidate.attendeeNames.isEmpty || !candidate.attendeeEmails.isEmpty)
            }
            .filter { item in
                guard item.share >= minimumCandidateShare else { return false }
                let gain = item.share - chosenShare
                return gain >= minimumImprovement || (!chosenHasAttendees && item.hasAttendees && gain >= attendeeImprovement)
            }
        // Best coverage; then with attendees; then the closest start.
        return scored.min { lhs, rhs in
            if lhs.share != rhs.share { return lhs.share > rhs.share }
            if lhs.hasAttendees != rhs.hasAttendees { return lhs.hasAttendees }
            return abs(lhs.candidate.startDate.timeIntervalSince(recordingStart))
                < abs(rhs.candidate.startDate.timeIntervalSince(recordingStart))
        }?.candidate
    }
}

enum MeetingRelinkError: Error, Equatable, LocalizedError {
    case approved
    case notFinished

    var errorDescription: String? {
        switch self {
        case .approved:
            "Esta reunión ya está dada por buena: no se cambia de evento del calendario."
        case .notFinished:
            "Espera a que termine la grabación para cambiar de evento."
        }
    }
}

extension Meeting {
    /// Relinks the meeting to another calendar event: title, event,
    /// attendee e-mails and planned attendees (people matched by name).
    /// Calendar names of the previous event that were kept as terms are
    /// removed. Refused on approved meetings. Returns whether a
    /// transcription already ran with the previous vocabulary.
    @discardableResult
    mutating func relink(
        to candidate: CalendarEventSelector.Candidate,
        persons: [Person],
        at date: Date = .now
    ) throws -> Bool {
        guard !isApproved else { throw MeetingRelinkError.approved }
        guard status == .completed else { throw MeetingRelinkError.notFinished }
        let event = MeetingCalendarEvent(candidate)
        func key(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        if let previous = calendarEvent {
            let old = Set(previous.attendeeNames.map(key))
            contextTerms.removeAll { old.contains(key($0)) }
        }
        if !event.title.isEmpty { title = event.title }
        calendarEvent = event
        attendeeEmails = AttendeeEmail.normalized(candidate.attendeeEmails)
        plannedAttendeePersonIDs = CalendarEventSelector.match(
            attendeeNames: candidate.attendeeNames, persons: persons
        ).personIDs
        updatedAt = date
        return !transcriptionVersions.isEmpty || !transcriptSegments.isEmpty
    }
}
