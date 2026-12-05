import Foundation
import XCTest
@testable import TwinVault

final class MeetingPreparationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_000_000)

    private func imported(_ title: String, daysAgo: Double, summary: String = "") -> Meeting {
        let id = UUID()
        let date = now.addingTimeInterval(-daysAgo * 86_400)
        return Meeting(
            id: id, title: title, startDate: date, status: .completed,
            importedSource: ImportedMeetingSource(
                meetingID: id, provider: .granola, externalID: id.uuidString, sourceCreatedAt: date,
                summaryMarkdown: summary, ownNotes: "", transcriptText: "texto que no se usa para emparejar"
            )
        )
    }

    private func event(_ title: String, attendees: [String] = [], inHours: Double = 20) -> UpcomingCalendarEvent {
        UpcomingCalendarEvent(
            id: "e", title: title,
            startDate: now.addingTimeInterval(inHours * 3600),
            endDate: now.addingTimeInterval(inHours * 3600 + 3600),
            attendeeNames: attendees
        )
    }

    func testFindsRelatedMeetingsByAttendeeAndTitleNewestFirst() {
        let older = imported("30 min with Gilles", daysAgo: 40)
        let newer = imported("Clubee M&A status", daysAgo: 10, summary: "# Status\n- Gilles agrees")
        let unrelated = imported("Mentoría logística", daysAgo: 5)
        let future = imported("Clubee later", daysAgo: -3)
        let prep = MeetingPreparationBuilder.build(
            for: event("Clubee kick-off", attendees: ["Gilles Dupont"]),
            meetings: [older, unrelated, newer, future], now: now
        )
        XCTAssertEqual(prep.related.map(\.title), ["Clubee M&A status", "30 min with Gilles"])
        XCTAssertEqual(prep.lastMeeting?.title, "Clubee M&A status")
        XCTAssertEqual(prep.matchedTerms, ["clubee", "gilles"])
    }

    func testIgnoresTermsPresentInMostMeetingsLikeTheOwnersName() {
        var meetings = (0..<6).map { imported("Emilio catch-up \($0)", daysAgo: Double($0 + 1)) }
        meetings.append(imported("Emilio and Laura on pricing", daysAgo: 12))
        let prep = MeetingPreparationBuilder.build(
            for: event("Pricing review", attendees: ["Emilio Risques", "Laura Pons"]),
            meetings: meetings, now: now
        )
        XCTAssertEqual(prep.related.map(\.title), ["Emilio and Laura on pricing"])
        XCTAssertFalse(prep.matchedTerms.contains("emilio"))
    }

    func testGenericTitleWordsDoNotMatch() {
        let meeting = imported("Reunión de seguimiento semanal", daysAgo: 3)
        let prep = MeetingPreparationBuilder.build(for: event("Reunión de seguimiento"), meetings: [meeting], now: now)
        XCTAssertTrue(prep.related.isEmpty)
        XCTAssertNil(prep.lastMeeting)
    }

    func testFollowUpsComeFromNextStepsSectionOfLatestMeeting() {
        let summary = """
        ### Context
        - Background point
        ### Next Steps
        - Emilio: send the **framework** by Friday
          - Include start date
        - Gilles: share valuation model
        ### Other
        - Not a follow-up
        """
        let meeting = imported("Clubee terms", daysAgo: 2, summary: summary)
        XCTAssertEqual(MeetingPreparationBuilder.followUps(in: meeting), [
            "Emilio: send the **framework** by Friday",
            "Include start date",
            "Gilles: share valuation model"
        ])
        XCTAssertEqual(MeetingPreparationBuilder.followUps(in: imported("x", daysAgo: 1, summary: "- a\n- b")), [])
    }

    func testUpcomingCalendarFilterKeepsTimedFutureEventsSoonestFirst() {
        typealias C = CalendarEventSelector.Candidate
        let candidates: [(id: String, candidate: C)] = [
            ("allday", C(title: "Holiday", startDate: now, endDate: now.addingTimeInterval(86_400), isAllDay: true, attendeeNames: [])),
            ("ended", C(title: "Done", startDate: now.addingTimeInterval(-7200), endDate: now.addingTimeInterval(-3600), isAllDay: false, attendeeNames: [])),
            ("later", C(title: "Later", startDate: now.addingTimeInterval(86_400), endDate: now.addingTimeInterval(90_000), isAllDay: false, attendeeNames: ["Ana"])),
            ("ongoing", C(title: "  ", startDate: now.addingTimeInterval(-600), endDate: now.addingTimeInterval(1200), isAllDay: false, attendeeNames: [])),
            ("stay", C(title: "Montse casa", startDate: now.addingTimeInterval(-2 * 86_400), endDate: now.addingTimeInterval(86_400), isAllDay: false, attendeeNames: [])),
            ("far", C(title: "Far", startDate: now.addingTimeInterval(30 * 86_400), endDate: now.addingTimeInterval(30 * 86_400 + 3600), isAllDay: false, attendeeNames: []))
        ]
        let result = CalendarEventSelector.upcoming(candidates, now: now, horizon: 7 * 86_400)
        XCTAssertEqual(result.map(\.id), ["ongoing", "later"])
        XCTAssertEqual(result.map(\.title), ["Reunión sin título", "Later"])
        XCTAssertEqual(result[1].attendeeNames, ["Ana"])
    }

    func testRelatedLooksBothWaysAndExcludesItself() {
        let before = imported("Clubee pricing", daysAgo: 30)
        let current = imported("Clubee integration plan", daysAgo: 10)
        let after = imported("Clubee day zero", daysAgo: 2)
        let other = imported("Mentoría logística", daysAgo: 5)
        let related = MeetingPreparationBuilder.related(to: current, in: [before, current, after, other])
        XCTAssertEqual(related.map(\.title), ["Clubee day zero", "Clubee pricing"])
    }

    func testRecognisesMicrosoftCalendarAccounts() {
        XCTAssertTrue(CalendarSource.looksMicrosoft(accountTitle: "Personal", isExchange: true))
        XCTAssertTrue(CalendarSource.looksMicrosoft(accountTitle: "Outlook", isExchange: false))
        XCTAssertTrue(CalendarSource.looksMicrosoft(accountTitle: "Microsoft Exchange", isExchange: false))
        XCTAssertFalse(CalendarSource.looksMicrosoft(accountTitle: "iCloud", isExchange: false))
        XCTAssertFalse(CalendarSource.looksMicrosoft(accountTitle: "Subscribed Calendars", isExchange: false))
    }
}
