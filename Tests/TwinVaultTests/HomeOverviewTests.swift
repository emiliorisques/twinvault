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

    func testPendingReviewByStateAndReviewedVersion() {
        let v1 = date(4, 12)
        let ready = Meeting(title: "Ready", startDate: date(4, 10), processingState: .readyForReview(warnings: []))
        let running = Meeting(title: "Running", startDate: date(4, 9), processingState: .running(stage: .transcribingMicrophone))
        let stopped = Meeting(title: "Stopped", startDate: date(1, 10), processingState: .interrupted(stage: nil))
        let reviewed = Meeting(title: "Reviewed", startDate: date(3, 10), processingState: .readyForReview(warnings: []), updatedAt: v1)
        var changed = Meeting(title: "Changed", startDate: date(3, 9), processingState: .readyForReview(warnings: []), updatedAt: v1)
        changed.updatedAt = v1.addingTimeInterval(60)
        let test = Meeting(title: "Test", startDate: date(2, 10), processingState: .readyForReview(warnings: []))
        let plain = Meeting(title: "Plain", startDate: date(2, 12))
        let result = HomeOverview.pendingReview(
            [stopped, plain, ready, running, reviewed, changed, test],
            testIDs: [test.id], reviewed: [reviewed.id: v1, changed.id: v1]
        )
        XCTAssertEqual(result.map(\.meeting.title), ["Ready", "Running", "Changed", "Stopped"])
        XCTAssertEqual(result.map(\.kind), [.ready, .processing, .ready, .stopped])
        XCTAssertEqual(result.map(\.canMarkReviewed), [true, false, true, false])
    }

    func testReviewedPreferencesRoundTrip() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TwinVaultTests-\(UUID().uuidString)"))
        let reviewed = [UUID(): Date(timeIntervalSince1970: 1_800_000_000)]
        ReviewedMeetingPreferences.save(reviewed, defaults)
        XCTAssertEqual(ReviewedMeetingPreferences.load(defaults), reviewed)
    }

    func testPreparationIndexGivesSameResultAsDirectBuild() {
        let id = UUID()
        let past = Meeting(id: id, title: "Clubee pricing", startDate: date(1, 10))
        let other = Meeting(title: "Mentoría logística", startDate: date(2, 10))
        let upcoming = event("Clubee kick-off", 7, 9)
        let index = MeetingPreparationIndex(meetings: [past, other])
        let direct = MeetingPreparationBuilder.build(for: upcoming, meetings: [past, other], now: date(5, 9))
        XCTAssertEqual(MeetingPreparationBuilder.build(for: upcoming, index: index, now: date(5, 9)), direct)
        XCTAssertEqual(direct.related.map(\.id), [id])
    }

    func testPreparationLine() {
        let prep = MeetingPreparation(related: [], followUps: [], matchedTerms: [])
        XCTAssertEqual(
            HomeOverview.preparationLine(event("x", 7, 9, attendees: ["Ana", "Luis", "Marta", "Pau"]), preparation: prep),
            "Ana, Luis, Marta y 1 más · Sin reuniones anteriores"
        )
    }
}
