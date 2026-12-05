import Foundation
import XCTest
@testable import TwinVault

final class HomeOverviewTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Madrid")!
        return calendar
    }

    private func date(_ d: Int, _ h: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: d, hour: h))!
    }

    private func event(_ id: String, _ d: Int, _ h: Int, attendees: [String] = []) -> UpcomingCalendarEvent {
        UpcomingCalendarEvent(id: id, title: id, startDate: date(d, h), endDate: date(d, h + 1), attendeeNames: attendees)
    }

    func testGroupsEventsByDayWithTodayAndTomorrow() {
        let now = date(5, 9)
        let days = HomeOverview.days(
            [event("lunes", 7, 9), event("hoy", 5, 16), event("manana2", 6, 12), event("manana1", 6, 10)],
            now: now, calendar: calendar
        )
        XCTAssertEqual(days.map(\.title), ["Hoy", "Mañana", "Lunes, 7 dic"])
        XCTAssertEqual(days[1].events.map(\.id), ["manana1", "manana2"])
    }

    func testPendingReviewSkipsImportedTestsReviewedAndUnprocessed() {
        let ready = Meeting(title: "Ready", startDate: date(4, 10), processingState: .readyForReview(warnings: []))
        let older = Meeting(title: "Older", startDate: date(1, 10), processingState: .interrupted(stage: nil))
        let reviewed = Meeting(title: "Reviewed", startDate: date(3, 10), processingState: .readyForReview(warnings: []))
        let test = Meeting(title: "Test", startDate: date(2, 10), processingState: .readyForReview(warnings: []))
        let plain = Meeting(title: "Plain", startDate: date(2, 12))
        let result = HomeOverview.pendingReview(
            [older, plain, ready, reviewed, test], testIDs: [test.id], reviewedIDs: [reviewed.id]
        )
        XCTAssertEqual(result.map(\.title), ["Ready", "Older"])
    }

    func testPreparationLine() {
        let prep = MeetingPreparation(related: [], followUps: [], matchedTerms: [])
        XCTAssertEqual(
            HomeOverview.preparationLine(event("x", 7, 9, attendees: ["Ana", "Luis", "Marta", "Pau"]), preparation: prep),
            "Ana, Luis, Marta y 1 más · Sin reuniones anteriores"
        )
    }
}
