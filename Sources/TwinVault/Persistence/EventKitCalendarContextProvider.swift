import EventKit
import Foundation

/// Reads the local macOS calendar store through EventKit. Access is requested
/// on first use; denial simply yields no context. Nothing is written to the
/// calendar and no attendee e-mail address is read.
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
                }
            )
        }
        guard let selected = CalendarEventSelector.select(candidates, at: date) else { return nil }
        return CalendarMeetingContext(
            eventTitle: selected.title,
            attendeeNames: selected.attendeeNames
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
                    // Only the call link is extracted; location and notes are not kept.
                    callURL: VideoCallLink.find(in: [event.url?.absoluteString, event.location, event.notes])
                )
            )
        }
        return CalendarEventSelector.upcoming(candidates, now: date, horizon: horizon)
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
