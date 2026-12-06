import Foundation

/// Attendee e-mail addresses from the work calendar (decision D4, 6 Dec).
///
/// They are kept locally with each meeting so related meetings can be found
/// by the same external person or company instead of by title words, and so
/// Company OS Core can resolve attendees when a meeting is sent there. They
/// go nowhere else and are not shown where they are not needed.
enum AttendeeEmail {
    /// The team's own domain. Its addresses never relate meetings: the team is
    /// in all of them.
    static let defaultInternalDomains: Set<String> = ["themothertrees.com"]

    /// Personal mail providers: the same domain says nothing about a company.
    static let freeMailDomains: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "outlook.es", "hotmail.com", "hotmail.es",
        "live.com", "msn.com", "yahoo.com", "yahoo.es", "icloud.com", "me.com", "mac.com",
        "proton.me", "protonmail.com", "aol.com", "gmx.com", "gmx.es", "telefonica.net"
    ]

    static let maxLength = 254

    /// Lower-cased address from `raw` (a plain address or a `mailto:` link),
    /// or nil when it does not look like one.
    static func normalize(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.lowercased().hasPrefix("mailto:") { value = String(value.dropFirst("mailto:".count)) }
        if let query = value.firstIndex(of: "?") { value = String(value[..<query]) }
        value = (value.removingPercentEncoding ?? value).lowercased()
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard value.count <= maxLength, parts.count == 2, !parts[0].isEmpty,
              parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix("."),
              !value.contains(where: { $0.isWhitespace || "<>,;\"'()".contains($0) })
        else { return nil }
        return value
    }

    /// Normalised, de-duplicated addresses in their original order.
    static func normalized(_ raws: [String?]) -> [String] {
        var seen = Set<String>()
        return raws.compactMap(normalize).filter { seen.insert($0).inserted }
    }

    static func domain(of email: String) -> String {
        email.split(separator: "@").last.map(String.init) ?? ""
    }

    static func isInternal(_ email: String, internalDomains: Set<String>) -> Bool {
        let domain = domain(of: email)
        return internalDomains.contains { domain == $0 || domain.hasSuffix("." + $0) }
    }

    /// Addresses of people outside the team.
    static func external(_ emails: [String], internalDomains: Set<String>) -> Set<String> {
        Set(emails.compactMap(normalize).filter { !isInternal($0, internalDomains: internalDomains) })
    }

    /// The company domain of an external address; nil for the team's own and
    /// for personal mail providers.
    static func companyDomain(of email: String, internalDomains: Set<String>) -> String? {
        guard !isInternal(email, internalDomains: internalDomains) else { return nil }
        let domain = domain(of: email)
        return freeMailDomains.contains(domain) || domain.isEmpty ? nil : domain
    }
}

/// Fills in the attendee e-mails of past meetings from the work calendar
/// event they were held in. Pure, so the matching rules are testable.
enum AttendeeEmailBackfill {
    /// A recording or import may start this long before the invitation.
    static let earlyStart: TimeInterval = 15 * 60
    /// With a single candidate and no shared title word, the meeting must
    /// start this close to the invitation.
    static let closeStart: TimeInterval = 10 * 60

    /// Version of these rules. Raising it makes the app redo the e-mails it
    /// filled in for imported meetings with the earlier rules.
    /// v2 (6 Dec): a meeting with a real title of its own no longer takes the
    /// attendees of an unrelated event that merely started at the same time.
    static let rulesVersion = 2

    /// Title words that say nothing about who was there («Untitled Meeting»).
    static let genericTitleWords: Set<String> = [
        "untitled", "meeting", "reunion", "llamada", "call", "nueva", "titulo", "notes", "notas", "sync"
    ]

    /// Meetings without e-mails (or listed in `redo`) mapped to the e-mails of
    /// the one calendar event they clearly belong to. Ambiguous or uncertain
    /// cases are left out: nothing is better than another meeting's attendees.
    static func matches(
        meetings: [Meeting],
        events: [CalendarEventSelector.Candidate],
        redo: Set<UUID> = []
    ) -> [UUID: [String]] {
        let usable = events.filter {
            !$0.isAllDay && !$0.attendeeEmails.isEmpty
                && $0.endDate.timeIntervalSince($0.startDate) <= CalendarEventSelector.maxMeetingDuration
        }
        var result: [UUID: [String]] = [:]
        for meeting in meetings where (meeting.attendeeEmails.isEmpty || redo.contains(meeting.id)) && meeting.status == .completed {
            let start = meeting.startDate
            let overlapping = usable.filter {
                $0.startDate.addingTimeInterval(-earlyStart) <= start && start < $0.endDate
            }
            guard !overlapping.isEmpty else { continue }
            let titleWords = Set(MeetingPreparationBuilder.words(meeting.title))
            let scored = overlapping.map { event in
                (event: event, shared: titleWords.intersection(MeetingPreparationBuilder.words(event.title ?? "")).count)
            }
            let best = scored.map(\.shared).max() ?? 0
            let top = scored.filter { $0.shared == best }
            guard top.count == 1, let chosen = top.first else { continue }
            if best == 0 {
                // No title in common: only for a meeting without a title of its
                // own, and only a lone event that starts with the meeting.
                guard titleWords.subtracting(genericTitleWords).isEmpty,
                      overlapping.count == 1,
                      abs(chosen.event.startDate.timeIntervalSince(start)) <= closeStart else { continue }
            }
            result[meeting.id] = chosen.event.attendeeEmails
        }
        return result
    }
}
