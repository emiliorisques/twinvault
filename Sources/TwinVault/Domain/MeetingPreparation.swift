import Foundation

/// A future event from the work calendar. Only title, times, attendee
/// display names and e-mail addresses (D4) and the video-call link are
/// kept; the rest of the invitation text is never stored.
struct UpcomingCalendarEvent: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let startDate: Date
    let endDate: Date
    let attendeeNames: [String]
    var callURL: URL? = nil
    var attendeeEmails: [String] = []
    var location: String? = nil
}

/// Finds the Teams, Meet, Zoom or Webex link of an invitation.
enum VideoCallLink {
    private static let pattern = try! NSRegularExpression(
        pattern: #"https://(?:[a-z0-9-]+\.)*(?:teams\.microsoft\.com|teams\.live\.com|meet\.google\.com|zoom\.us|webex\.com)/[^\s<>"')\]]+"#,
        options: [.caseInsensitive]
    )

    /// The first call link in `sources`, in order (event URL, location, notes).
    static func find(in sources: [String?]) -> URL? {
        for case let text? in sources {
            let range = NSRange(text.startIndex..., in: text)
            if let match = pattern.firstMatch(in: text, range: range),
               let swiftRange = Range(match.range, in: text) {
                return URL(string: String(text[swiftRange]))
            }
        }
        return nil
    }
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
                    attendeeNames: item.candidate.attendeeNames,
                    callURL: item.candidate.callURL,
                    attendeeEmails: item.candidate.attendeeEmails,
                    location: item.candidate.location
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
    /// The part of the title after « - », « | », «: » or «<>» (the startup,
    /// client or person) when the title has one.
    var counterpart: String? = nil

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
        "del", "las", "los", "una", "uno", "con", "por", "que", "sin", "mas", "les", "des", "est", "per", "els",
        "for", "you", "are", "not", "but", "all", "this", "that", "from"
    ]

    private static let followUpHeading = try! NSRegularExpression(
        pattern: "next step|próximos pasos|proximos pasos|siguientes pasos|acciones|action item|to ?do|pendiente|seguents passos|propers passos|follow",
        options: [.caseInsensitive]
    )

    static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "es_ES"))
    }

    static func words(_ value: String) -> [String] {
        tokens(value, minLength: 4) + acronyms(value)
    }

    /// Pairs of consecutive `tokens` («jose garcia»), so a full name is
    /// matched only where its words are written together.
    static func bigrams(_ value: String) -> Set<String> {
        let list = tokens(value, minLength: 3)
        guard list.count >= 2 else { return [] }
        return Set(zip(list, list.dropFirst()).map { "\($0) \($1)" })
    }

    /// Folded letter runs of at least `minLength`, without stopwords.
    private static func tokens(_ value: String, minLength: Int) -> [String] {
        fold(value)
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { $0.count >= minLength && !stopwords.contains($0) }
    }

    /// Two- or three-letter words written in capitals (WMS, PMI), which are
    /// often the most specific word of a title.
    static func acronyms(_ value: String) -> [String] {
        value.components(separatedBy: CharacterSet.letters.inverted)
            .filter { (2...3).contains($0.count) && $0 == $0.uppercased() && $0 != $0.lowercased() }
            .map(fold)
    }

    private static let counterpartSeparator = try! NSRegularExpression(pattern: #"\s[-–—|:]\s|<>|:\s"#)

    /// Text after the last separator, e.g. «Logistic WMS» in
    /// «Mentoria 6 - Logistic WMS». Nil when the title has no separator.
    static func counterpart(of title: String) -> String? {
        let range = NSRange(title.startIndex..., in: title)
        guard let last = counterpartSeparator.matches(in: title, range: range).last,
              let cut = Range(last.range, in: title) else { return nil }
        let tail = title[cut.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return words(tail).isEmpty ? nil : tail
    }

    fileprivate static func searchableText(
        _ meeting: Meeting
    ) -> (title: Set<String>, body: Set<String>, titlePairs: Set<String>, bodyPairs: Set<String>) {
        var body = meeting.notes.map(\.text).joined(separator: "\n")
        if let source = meeting.importedSource {
            body += "\n" + source.summaryMarkdown + "\n" + source.ownNotes
        }
        // Three-letter words are indexed too so acronyms like «wms» and short
        // names can match.
        return (
            Set(tokens(meeting.title, minLength: 3)), Set(tokens(body, minLength: 3)),
            bigrams(meeting.title), bigrams(body)
        )
    }

    /// The Mac owner's full name. Its words never count as a shared attendee:
    /// the owner is in every meeting, so matching on them links everything.
    static let ownerName: String? = {
        let name = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }()

    /// `term` or a near variant (plural, -a/-o ending) is in `words`, so
    /// «logistic» finds «logistics». Short terms must match exactly.
    /// Only for companies, counterparts and title words: never for people,
    /// where «maria» would find «mari» (see `fullNameMatch`).
    static func has(_ term: String, in words: Set<String>) -> Bool {
        if words.contains(term) { return true }
        guard term.count >= 5 else { return false }
        var variants = [term + "s", term + "es", term + "a", term + "o"]
        if let last = term.last, "sao".contains(last) { variants.append(String(term.dropLast())) }
        return variants.contains(where: words.contains)
    }

    /// The two name words of `person` (folded tokens in order) written
    /// together, in that order, in a text whose consecutive word pairs are
    /// `pairs` (see `bigrams`), when they make a full name: a word and a
    /// later one in surname position (from the second half of the name on).
    /// So for «María José García López» «José García», «María López» or
    /// «García López» match, but «María José» (two given names) does not; for
    /// a three-word name any two in order match, because «Ana García López»
    /// and «Juan Carlos Pérez» cannot be told apart without a list of names.
    /// Exact words only: «Mari García» is not «María García», and «Pedro
    /// García y José Ruiz» does not contain «José García».
    static func fullNameMatch(_ person: [String], in pairs: Set<String>) -> [String]? {
        guard person.count >= 2 else { return nil }
        for later in max(1, person.count / 2)..<person.count {
            for earlier in 0..<later where pairs.contains("\(person[earlier]) \(person[later])") {
                return [person[earlier], person[later]]
            }
        }
        return nil
    }

    /// Whether a matched name pair starts with one of the person's given
    /// names (the words before surname position, see `fullNameMatch`).
    static func hasGivenName(_ pair: [String], of person: [String]) -> Bool {
        guard let first = pair.first else { return false }
        return person.prefix(max(1, person.count / 2)).contains(first)
    }

    static func build(
        for event: UpcomingCalendarEvent,
        meetings: [Meeting],
        now: Date = .now,
        ownerName: String? = MeetingPreparationBuilder.ownerName,
        internalDomains: Set<String> = AttendeeEmail.defaultInternalDomains
    ) -> MeetingPreparation {
        build(
            for: event, index: MeetingPreparationIndex(meetings: meetings, internalDomains: internalDomains),
            now: now, ownerName: ownerName
        )
    }

    /// Same as `build(for:meetings:now:)`, reusing normalised texts so several
    /// events can be prepared without re-reading every summary each time.
    ///
    /// Rules (6 Dec, after the owner saw unrelated history):
    /// - the owner's own name never matches;
    /// - an attendee matches by first and last name together, never by a
    ///   lone first name in a summary;
    /// - when the title names a counterpart («Mentoria 6 - Startup»), only
    ///   meetings about that counterpart or with those attendees count;
    /// - nothing reliable → nothing shown. No «same series» list.
    ///
    /// D4 (6 Dec): the same external e-mail address is the strongest link,
    /// then the same company domain. The team's own domain and personal mail
    /// providers never count, nor an address present in most meetings.
    /// Different company domains on both sides rule a meeting out unless a
    /// full name or a counterpart named in that meeting's own domain says
    /// otherwise; different personal addresses are neutral.
    static func build(
        for event: UpcomingCalendarEvent,
        index: MeetingPreparationIndex,
        now: Date = .now,
        ownerName: String? = MeetingPreparationBuilder.ownerName
    ) -> MeetingPreparation {
        let cutoff = min(now, event.startDate)
        let entries = index.entries.filter { $0.meeting.startDate < cutoff }
        let counterpart = counterpart(of: event.title)
        guard !entries.isEmpty else {
            return MeetingPreparation(related: [], followUps: [], matchedTerms: [], counterpart: counterpart)
        }
        func hits(_ term: String) -> Int {
            entries.filter { has(term, in: $0.title) || has(term, in: $0.body) }.count
        }
        // A term that appears in a large share of all meetings (a company-wide
        // word) says nothing about this meeting.
        func distinctive(_ term: String) -> Bool {
            entries.count < 5 || Double(hits(term)) / Double(entries.count) <= 0.4
        }
        // People are matched on exact name words, without near variants.
        func personHits(_ term: String) -> Int {
            entries.filter { $0.title.contains(term) || $0.body.contains(term) }.count
        }
        func personDistinctive(_ term: String) -> Bool {
            entries.count < 5 || Double(personHits(term)) / Double(entries.count) <= 0.4
        }

        let ownerTerms = Set(ownerName.map { tokens($0, minLength: 3) } ?? [])
        let people: [[String]] = event.attendeeNames
            .map { tokens($0, minLength: 3) }
            .filter { !$0.isEmpty && !Set($0).isSubset(of: ownerTerms) }
        let personTerms = Set(people.flatMap { $0 })
        let titleTerms = Set(words(event.title)).subtracting(personTerms).subtracting(ownerTerms)
            .filter(distinctive)
        let counterpartTerms = Set(counterpart.map(words) ?? []).subtracting(ownerTerms)
        // The rare words of the counterpart identify it; if none is rare, all
        // of them must appear together.
        let rareCounterpart = counterpartTerms.filter { hits($0) <= 3 }

        // An address or domain in a large share of the meetings that have
        // e-mails (the owner's personal address, a shared tool) relates nothing.
        let withEmails = entries.filter { !$0.emails.isEmpty }
        func common<T: Hashable>(_ value: T, _ path: KeyPath<MeetingPreparationIndex.Entry, Set<T>>) -> Bool {
            withEmails.count >= 5
                && Double(withEmails.filter { $0[keyPath: path].contains(value) }.count) / Double(withEmails.count) > 0.4
        }
        let eventEmails = AttendeeEmail.external(event.attendeeEmails, internalDomains: index.internalDomains)
            .filter { !common($0, \.emails) }
        let eventCompanies = Set(eventEmails.compactMap {
            AttendeeEmail.companyDomain(of: $0, internalDomains: index.internalDomains)
        }).filter { !common($0, \.companies) }

        var scored: [(meeting: Meeting, score: Int, anchored: Bool)] = []
        var used = Set<String>()
        for entry in entries {
            var score = 0
            var anchored = false
            var terms = Set<String>()
            // E-mails veto only on reliable, contradictory evidence: both sides
            // have company domains (not personal mail, not the team, not a
            // domain in most meetings) and none is shared. Different personal
            // addresses (gmail on one side, the startup on the other) say
            // nothing. A full name or a strong counterpart lifts the veto.
            let entryCompanies = entry.companies.filter { !common($0, \.companies) }
            var contradictedByDomains = false
            // Only a full name that includes a given name (not «García
            // López» alone) lifts the e-mail veto.
            var fullNameWithGivenName = false
            if !eventEmails.isDisjoint(with: entry.emails) {
                score += 6; anchored = true; terms.insert("correo en común")
            } else if !eventCompanies.isDisjoint(with: entryCompanies) {
                score += 4; anchored = true; terms.formUnion(eventCompanies.intersection(entryCompanies))
            } else if !eventCompanies.isEmpty && !entryCompanies.isEmpty {
                contradictedByDomains = true
            }
            for person in people {
                if person.count >= 2, let first = person.first {
                    // Full name: two of its words, exactly, in the same place.
                    if let pair = fullNameMatch(person, in: entry.titlePairs) {
                        score += 4; anchored = true; terms.formUnion(pair)
                        fullNameWithGivenName = fullNameWithGivenName || hasGivenName(pair, of: person)
                    } else if let pair = fullNameMatch(person, in: entry.bodyPairs) {
                        score += 3; anchored = true; terms.formUnion(pair)
                        fullNameWithGivenName = fullNameWithGivenName || hasGivenName(pair, of: person)
                    } else if entry.title.contains(first), personDistinctive(first) {
                        // First name alone in a title: a hint, never enough
                        // when the title names a counterpart.
                        score += 2; terms.insert(first)
                    }
                } else if let only = person.first, entry.title.contains(only), personDistinctive(only) {
                    // A single-word name only counts in a title.
                    score += 2; terms.insert(only)
                    if personHits(only) <= 2 { anchored = true }
                }
            }
            var strongCounterpart = false
            if !counterpartTerms.isEmpty {
                let found = counterpartTerms.filter { has($0, in: entry.title) || has($0, in: entry.body) }
                let aboutIt = rareCounterpart.isEmpty
                    ? found == counterpartTerms
                    : !found.isDisjoint(with: rareCounterpart)
                if aboutIt {
                    score += 3; anchored = true; terms.formUnion(found)
                    // Strong: the past meeting's own company e-mail names the
                    // counterpart too (a new domain of the same startup).
                    strongCounterpart = entryCompanies.contains { domain in
                        found.contains { $0.count >= 3 && domain.contains($0) }
                    }
                }
            }
            if contradictedByDomains && !fullNameWithGivenName && !strongCounterpart {
                // Both sides have company e-mails and none is shared: it is
                // someone else, whatever the title words say.
                continue
            }
            for term in titleTerms.subtracting(counterpartTerms) {
                if has(term, in: entry.title) { score += 2; terms.insert(term) }
                else if has(term, in: entry.body) { score += 1; terms.insert(term) }
            }
            let keep = counterpart == nil ? (score >= 2 || anchored) : anchored
            if keep {
                scored.append((entry.meeting, score, anchored))
                used.formUnion(terms)
            }
        }
        let related = scored
            .sorted { $0.meeting.startDate > $1.meeting.startDate }
            .prefix(maxRelated)
            .map(\.meeting)
        let followUps = related.first.map(followUps(in:)) ?? []
        return MeetingPreparation(
            related: Array(related), followUps: followUps, matchedTerms: used.sorted(), counterpart: counterpart
        )
    }

    /// Other meetings (before or after) that share distinctive title words or
    /// participant names with `meeting`, newest first.
    static func related(to meeting: Meeting, in meetings: [Meeting], persons: [Person] = []) -> [Meeting] {
        let names = meeting.participants.compactMap { participant in
            persons.first { $0.id == participant.personID }?.displayName
        }
        let pseudoEvent = UpcomingCalendarEvent(
            id: meeting.id.uuidString, title: meeting.title,
            startDate: .distantFuture, endDate: .distantFuture, attendeeNames: names,
            attendeeEmails: meeting.attendeeEmails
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
        let title: Set<String>
        let body: Set<String>
        /// Consecutive word pairs, for full names (`MeetingPreparationBuilder.bigrams`).
        var titlePairs: Set<String> = []
        var bodyPairs: Set<String> = []
        /// External attendee addresses and their company domains (D4).
        var emails: Set<String> = []
        var companies: Set<String> = []
    }

    let entries: [Entry]
    let internalDomains: Set<String>

    init(meetings: [Meeting], internalDomains: Set<String> = AttendeeEmail.defaultInternalDomains) {
        self.internalDomains = internalDomains
        entries = meetings.map { meeting in
            let text = MeetingPreparationBuilder.searchableText(meeting)
            let emails = AttendeeEmail.external(meeting.attendeeEmails, internalDomains: internalDomains)
            return Entry(
                meeting: meeting, title: text.title, body: text.body,
                titlePairs: text.titlePairs, bodyPairs: text.bodyPairs, emails: emails,
                companies: Set(emails.compactMap { AttendeeEmail.companyDomain(of: $0, internalDomains: internalDomains) })
            )
        }
    }
}
