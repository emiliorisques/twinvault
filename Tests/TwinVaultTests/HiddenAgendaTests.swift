import Foundation
import XCTest
@testable import TwinVault

final class HiddenAgendaTests: XCTestCase {
    private func event(_ id: String, _ title: String) -> UpcomingCalendarEvent {
        UpcomingCalendarEvent(id: id, title: title, startDate: .now, endDate: .now.addingTimeInterval(3600), attendeeNames: [])
    }

    func testHidesOneOccurrenceOrEveryEventWithTheTitle() {
        var hidden = HiddenAgenda()
        hidden.eventIDs.insert("a@1")
        hidden.titles.insert(HiddenAgenda.key(for: "Festivo"))
        XCTAssertTrue(hidden.hides(event("a@1", "Weekly")))
        XCTAssertFalse(hidden.hides(event("a@2", "Weekly")))
        XCTAssertTrue(hidden.hides(event("b@1", "  festivo ")))
        XCTAssertTrue(hidden.hides(event("c@1", "FESTÍVO")))
        XCTAssertFalse(hidden.hides(event("d@1", "Festivo local")))
    }

    func testPreferencesRoundTrip() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "HiddenAgendaTests-\(UUID().uuidString)"))
        let hidden = HiddenAgenda(eventIDs: ["x@1"], titles: ["puente"])
        HiddenAgendaPreferences.save(hidden, defaults)
        XCTAssertEqual(HiddenAgendaPreferences.load(defaults), hidden)
    }
}
