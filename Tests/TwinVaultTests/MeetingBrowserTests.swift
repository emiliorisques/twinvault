import Foundation
import XCTest
@testable import TwinVault

final class MeetingBrowserTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Madrid")!
        return calendar
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    func testGroupsUpcomingTodayWeekMonthsAndTests() {
        let now = date(2026, 12, 5, 15) // Saturday
        let upcomingLater = Meeting(title: "Later", startDate: date(2026, 12, 9))
        let upcomingSoon = Meeting(title: "Soon", startDate: date(2026, 12, 7))
        let today = Meeting(title: "Today", startDate: date(2026, 12, 5, 9))
        let week = Meeting(title: "Week", startDate: date(2026, 12, 1))
        let october = Meeting(title: "October", startDate: date(2026, 10, 26))
        let november = Meeting(title: "November", startDate: date(2026, 11, 20))
        let lastYear = Meeting(title: "Old", startDate: date(2025, 3, 2))
        let test = Meeting(title: "Test", startDate: date(2026, 10, 3))

        let result = MeetingListGrouping.groups(
            [october, test, today, upcomingLater, week, november, upcomingSoon, lastYear],
            testIDs: [test.id], now: now, calendar: calendar
        )
        XCTAssertEqual(result.groups.map(\.title), ["Próximas", "Hoy", "Esta semana", "Noviembre", "Octubre", "Marzo de 2025"])
        XCTAssertEqual(result.groups[0].meetings.map(\.title), ["Soon", "Later"])
        XCTAssertEqual(result.tests.map(\.title), ["Test"])
    }

    func testSearchIgnoresCaseAndAccentsAndLooksInImportedText() {
        let id = UUID()
        let meeting = Meeting(
            id: id, title: "Reunión", startDate: .now,
            importedSource: ImportedMeetingSource(
                meetingID: id, provider: .granola, externalID: "x", sourceCreatedAt: .now,
                summaryMarkdown: "Integración", ownNotes: "", transcriptText: "bon dia a tothom"
            )
        )
        XCTAssertTrue(MeetingListGrouping.matches(meeting, query: "reunion"))
        XCTAssertTrue(MeetingListGrouping.matches(meeting, query: "INTEGRACION"))
        XCTAssertTrue(MeetingListGrouping.matches(meeting, query: "tothom"))
        XCTAssertTrue(MeetingListGrouping.matches(meeting, query: "  "))
        XCTAssertFalse(MeetingListGrouping.matches(meeting, query: "factura"))
    }

    func testMarkdownBlocks() {
        let markdown = "# Status\n\n- Round in 2 tranches\n  - Austria + France\n\t- nested by tab\n### Next\nPlain **bold** line\n#hashtag"
        XCTAssertEqual(MarkdownBlock.parse(markdown), [
            .heading(level: 1, text: "Status"),
            .bullet(indent: 0, text: "Round in 2 tranches"),
            .bullet(indent: 1, text: "Austria + France"),
            .bullet(indent: 1, text: "nested by tab"),
            .heading(level: 3, text: "Next"),
            .paragraph("Plain **bold** line"),
            .paragraph("#hashtag")
        ])
    }

    func testTestMeetingPreferencesRoundTrip() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TwinVaultTests-\(UUID().uuidString)"))
        let ids: Set<UUID> = [UUID(), UUID()]
        TestMeetingPreferences.save(ids, defaults)
        XCTAssertEqual(TestMeetingPreferences.load(defaults), ids)
    }
}
