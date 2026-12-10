import Foundation

/// Read-only context from the Mac's local calendar for the meeting about to
/// start: the event title, attendee display names and attendee e-mail
/// addresses (kept with the meeting, D4). Nothing else of the invitation.
struct CalendarMeetingContext: Equatable, Sendable {
    let eventTitle: String?
    let attendeeNames: [String]
    var attendeeEmails: [String] = []
    /// The selected event itself (times, location), kept with the meeting.
    var event: MeetingCalendarEvent? = nil
}

protocol CalendarContextProviding: Sendable {
    /// Returns the best local event overlapping `date` (or starting soon) in
    /// the given calendars, or nil when there is none, no calendar is given or
    /// access is not granted. Never throws to the UI.
    func currentMeetingContext(at date: Date, calendarIDs: Set<String>) async -> CalendarMeetingContext?
    /// Timed events from now until `horizon` seconds ahead in the given
    /// calendars, soonest first. Empty when there is no access.
    func upcomingEvents(from date: Date, horizon: TimeInterval, calendarIDs: Set<String>) async -> [UpcomingCalendarEvent]
    /// Calendars on this Mac (names and account only), so the owner can
    /// choose which ones are work.
    func availableCalendars() async -> [CalendarSource]
    /// Timed events between the dates in the given calendars, with attendee
    /// e-mails, to fill in past meetings (D4). Empty when there is no access.
    func pastEvents(from start: Date, to end: Date, calendarIDs: Set<String>) async -> [CalendarEventSelector.Candidate]
}

struct CalendarSource: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let account: String
    /// Exchange / Microsoft 365 (Outlook) account, the company calendar.
    var isMicrosoft: Bool = false

    static func looksMicrosoft(accountTitle: String, isExchange: Bool) -> Bool {
        if isExchange { return true }
        let folded = accountTitle.lowercased()
        return ["exchange", "outlook", "microsoft", "office 365", "office365", "m365"].contains { folded.contains($0) }
    }
}

extension CalendarContextProviding {
    func upcomingEvents(from date: Date, horizon: TimeInterval, calendarIDs: Set<String>) async -> [UpcomingCalendarEvent] { [] }
    func availableCalendars() async -> [CalendarSource] { [] }
    func pastEvents(from start: Date, to end: Date, calendarIDs: Set<String>) async -> [CalendarEventSelector.Candidate] { [] }
}

struct NoCalendarContextProvider: CalendarContextProviding {
    func currentMeetingContext(at date: Date, calendarIDs: Set<String>) async -> CalendarMeetingContext? { nil }
}

/// Pure selection rules, kept separate from EventKit so they are testable.
enum CalendarEventSelector {
    struct Candidate: Equatable, Sendable {
        let title: String?
        let startDate: Date
        let endDate: Date
        let isAllDay: Bool
        let attendeeNames: [String]
        /// Teams/Meet/Zoom link found in the invitation; nothing else of it is kept.
        var callURL: URL? = nil
        /// Normalised attendee and organiser e-mail addresses (D4).
        var attendeeEmails: [String] = []
        /// Event location without call links (Phase 3 vocabulary).
        var location: String? = nil
    }

    static let upcomingTolerance: TimeInterval = 10 * 60

    static func select(_ candidates: [Candidate], at date: Date) -> Candidate? {
        let eligible = candidates.filter { candidate in
            !candidate.isAllDay
                && candidate.endDate > date
                && candidate.startDate <= date.addingTimeInterval(upcomingTolerance)
        }
        // Prefer an event already in progress, then the one starting soonest;
        // among overlapping events prefer the one that started most recently.
        return eligible.min { lhs, rhs in
            let lhsOngoing = lhs.startDate <= date
            let rhsOngoing = rhs.startDate <= date
            if lhsOngoing != rhsOngoing { return lhsOngoing }
            if lhsOngoing { return lhs.startDate > rhs.startDate }
            return lhs.startDate < rhs.startDate
        }
    }

    /// Splits attendee names into those exactly matching a local Person and the rest.
    static func match(
        attendeeNames: [String],
        persons: [Person]
    ) -> (personIDs: [UUID], unmatchedNames: [String]) {
        func key(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        var byName: [String: [UUID]] = [:]
        for person in persons { byName[key(person.displayName), default: []].append(person.id) }
        var matched: [UUID] = []
        var unmatched: [String] = []
        for name in attendeeNames {
            // Ambiguous names (two local people with the same name) are never
            // resolved automatically; they stay vocabulary only.
            if let ids = byName[key(name)], ids.count == 1 {
                if !matched.contains(ids[0]) { matched.append(ids[0]) }
            } else {
                unmatched.append(name)
            }
        }
        return (matched, unmatched)
    }
}
