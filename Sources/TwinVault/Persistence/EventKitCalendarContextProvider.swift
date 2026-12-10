import EventKit
import Foundation

/// Reads the local macOS calendar store through EventKit. Access is requested
/// on first use; denial simply yields no context. Nothing is written to the
/// calendar. Attendee e-mail addresses are read only to keep them with the
/// meeting (D4); the rest of the invitation is not kept.
actor EventKitCalendarContextProvider: CalendarContextProviding {
    private let store = EKEventStore()
    private var accessResolved = false
    private var accessGranted = false

    func currentMeetingContext(at date: Date, calendarIDs: Set<String>) async -> CalendarMeetingContext? {
        // Only the calendars the owner marked as work; none means no context.
        guard !calendarIDs.isEmpty, await hasAccess() else { return nil }
        let calendars = store.calendars(for: .event).filter { calendarIDs.contains($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return nil }
        let predicate = store.predicateForEvents(
            withStart: date.addingTimeInterval(-12 * 60 * 60),
            end: date.addingTimeInterval(CalendarEventSelector.upcomingTolerance),
            calendars: calendars
        )
        let candidates = store.events(matching: predicate).map { event in
            CalendarEventSelector.Candidate(
                title: event.title,
                startDate: event.startDate,
                endDate: event.endDate,
                isAllDay: event.isAllDay,
                attendeeNames: (event.attendees ?? []).compactMap { attendee in
                    // `name` may be an e-mail address for unresolved invitees;
                    // only human-readable names are used as vocabulary.
                    guard let name = attendee.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !name.isEmpty, !name.contains("@") else { return nil }
                    return name
                },
                attendeeEmails: Self.emails(of: event),
                location: event.location
            )
        }
        guard let selected = CalendarEventSelector.select(candidates, at: date) else { return nil }
        return CalendarMeetingContext(
            eventTitle: selected.title,
            attendeeNames: selected.attendeeNames,
            attendeeEmails: selected.attendeeEmails,
            event: MeetingCalendarEvent(selected)
        )
    }

    func availableCalendars() async -> [CalendarSource] {
        guard await hasAccess() else { return [] }
        return store.calendars(for: .event)
            .map { calendar in
                let account = calendar.source?.title ?? ""
                return CalendarSource(
                    id: calendar.calendarIdentifier, title: calendar.title, account: account,
                    isMicrosoft: CalendarSource.looksMicrosoft(
                        accountTitle: account, isExchange: calendar.source?.sourceType == .exchange
                    )
                )
            }
            .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }

    func upcomingEvents(from date: Date, horizon: TimeInterval, calendarIDs: Set<String>) async -> [UpcomingCalendarEvent] {
        guard await hasAccess() else { return [] }
        let calendars = store.calendars(for: .event).filter { calendarIDs.contains($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        let predicate = store.predicateForEvents(
            withStart: date.addingTimeInterval(-6 * 60 * 60),
            end: date.addingTimeInterval(horizon),
            calendars: calendars
        )
        let candidates = store.events(matching: predicate).map { event in
            (
                id: "\(event.eventIdentifier ?? event.title ?? "event")@\(Int(event.startDate.timeIntervalSince1970))",
                candidate: CalendarEventSelector.Candidate(
                    title: event.title,
                    startDate: event.startDate,
                    endDate: event.endDate,
                    isAllDay: event.isAllDay,
                    attendeeNames: Self.readableNames(event.attendees),
                    // The call link and the readable location (vocabulary) are
                    // kept; notes are not.
                    callURL: VideoCallLink.find(in: [event.url?.absoluteString, event.location, event.notes]),
                    attendeeEmails: Self.emails(of: event),
                    location: event.location
                )
            )
        }
        return CalendarEventSelector.upcoming(candidates, now: date, horizon: horizon)
    }

    func pastEvents(from start: Date, to end: Date, calendarIDs: Set<String>) async -> [CalendarEventSelector.Candidate] {
        guard start < end, await hasAccess() else { return [] }
        let calendars = store.calendars(for: .event).filter { calendarIDs.contains($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        // EventKit shortens ranges longer than four years, so read by year.
        var result: [CalendarEventSelector.Candidate] = []
        var cursor = start
        while cursor < end {
            let next = min(end, cursor.addingTimeInterval(365 * 24 * 60 * 60))
            let predicate = store.predicateForEvents(withStart: cursor, end: next, calendars: calendars)
            result += store.events(matching: predicate).map { event in
                CalendarEventSelector.Candidate(
                    title: event.title, startDate: event.startDate, endDate: event.endDate,
                    isAllDay: event.isAllDay, attendeeNames: Self.readableNames(event.attendees),
                    attendeeEmails: Self.emails(of: event),
                    location: event.location
                )
            }
            cursor = next
        }
        return result
    }

    /// Organiser and attendee addresses from their `mailto:` links.
    private static func emails(of event: EKEvent) -> [String] {
        AttendeeEmail.normalized(([event.organizer] + (event.attendees ?? []).map(Optional.some)).map { participant in
            guard let url = participant?.url, url.scheme?.lowercased() == "mailto" else { return nil }
            return url.absoluteString
        })
    }

    private static func readableNames(_ attendees: [EKParticipant]?) -> [String] {
        (attendees ?? []).compactMap { attendee in
            guard let name = attendee.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, !name.contains("@") else { return nil }
            return name
        }
    }

    private func hasAccess() async -> Bool {
        if accessResolved { return accessGranted }
        let status = EKEventStore.authorizationStatus(for: .event)
        switch status {
        case .fullAccess:
            accessGranted = true
        case .notDetermined:
            accessGranted = (try? await store.requestFullAccessToEvents()) ?? false
        default:
            accessGranted = false
        }
        accessResolved = true
        return accessGranted
    }
}
