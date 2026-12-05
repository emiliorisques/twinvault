import Foundation
import XCTest
@testable import TwinVault

final class CompanyOSCalendarFeedTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-06T09:00:00Z")!

    private func json(generated: String = "2026-12-06T08:00:00Z", schema: Int = 1) -> Data {
        """
        {"schema": \(schema), "source": "outlook-m365", "generated_at": "\(generated)",
         "events": [
          {"id": "b", "title": "Cliente A", "start": "2026-12-07T08:30:00Z", "end": "2026-12-07T09:30:00Z",
           "attendees": ["Gilles", "ana@example.com", " "]},
          {"id": "a", "title": "", "start": "2026-12-06T10:00:00Z", "end": "2026-12-06T10:30:00Z"},
          {"id": "allday", "title": "Festivo", "start": "2026-12-08T00:00:00Z", "end": "2026-12-09T00:00:00Z", "is_all_day": true},
          {"id": "bad", "title": "Sin fecha", "start": "mañana", "end": "2026-12-07T09:30:00Z"}
         ]}
        """.data(using: .utf8)!
    }

    func testFreshFeedKeepsUpcomingMeetingsWithoutEmails() throws {
        guard case let .fresh(feed) = CompanyOSCalendarFeed.parse(json(), now: now, horizon: 7 * 86_400) else {
            return XCTFail("expected fresh feed")
        }
        XCTAssertEqual(feed.events.map(\.id), ["m365:a", "m365:b"])
        XCTAssertEqual(feed.events[0].title, "Reunión sin título")
        XCTAssertEqual(feed.events[1].attendeeNames, ["Gilles"])
    }

    func testStaleInvalidAndUnsupportedFeedsAreNotUsed() {
        if case .stale = CompanyOSCalendarFeed.parse(json(generated: "2026-12-04T08:00:00Z"), now: now, horizon: 86_400) {} else {
            XCTFail("expected stale")
        }
        if case .invalid = CompanyOSCalendarFeed.parse(json(schema: 2), now: now, horizon: 86_400) {} else {
            XCTFail("expected unsupported schema")
        }
        if case .invalid = CompanyOSCalendarFeed.parse(Data("no".utf8), now: now, horizon: 86_400) {} else {
            XCTFail("expected invalid")
        }
    }
}
