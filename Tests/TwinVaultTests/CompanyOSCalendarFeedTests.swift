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
          {"id": "allday", "title": "Festivo", "start": "2026-12-08T00:00:00Z", "end": "2026-12-09T00:00:00Z", "is_all_day": true}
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

    private func feed(source: String = "outlook-m365", generated: String = "2026-12-06T08:00:00Z", events: String) -> Data {
        Data(#"{"schema": 1, "source": "\#(source)", "generated_at": "\#(generated)", "events": [\#(events)]}"#.utf8)
    }

    private func isInvalid(_ data: Data) -> Bool {
        if case .invalid = CompanyOSCalendarFeed.parse(data, now: now, horizon: 7 * 86_400) { return true }
        return false
    }

    func testSemanticallyWrongFeedsFallBack() {
        let ok = #"{"id": "x", "title": "t", "start": "2026-12-07T08:30:00Z", "end": "2026-12-07T09:30:00Z"}"#
        XCTAssertFalse(isInvalid(feed(events: ok)))
        XCTAssertTrue(isInvalid(feed(source: "gmail", events: ok)), "wrong source")
        XCTAssertTrue(isInvalid(feed(generated: "2099-01-01T00:00:00Z", events: ok)), "future date")
        XCTAssertTrue(isInvalid(feed(events: ok + "," + ok)), "duplicate id")
        XCTAssertTrue(isInvalid(feed(events: #"{"id": " ", "start": "2026-12-07T08:30:00Z", "end": "2026-12-07T09:30:00Z"}"#)), "empty id")
        XCTAssertTrue(isInvalid(feed(events: #"{"id": "b", "start": "mañana", "end": "2026-12-07T09:30:00Z"}"#)), "bad date")
        let longTitle = String(repeating: "a", count: 600)
        XCTAssertTrue(isInvalid(feed(events: #"{"id": "l", "title": "\#(longTitle)", "start": "2026-12-07T08:30:00Z", "end": "2026-12-07T09:30:00Z"}"#)), "title too long")
        let many = (0...CompanyOSCalendarFeed.maxEvents).map { #"{"id": "e\#($0)", "start": "2026-12-07T08:30:00Z", "end": "2026-12-07T09:30:00Z"}"# }.joined(separator: ",")
        XCTAssertTrue(isInvalid(feed(events: many)), "too many events")
    }

    func testReadRejectsLinksAndOversizedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "tv-feed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = VaultPaths(root: root)
        let url = CompanyOSCalendarFeed.url(in: paths)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(CompanyOSCalendarFeed.read(paths: paths, now: now), .missing)

        let target = root.appending(path: "elsewhere.json")
        try json().write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        if case .invalid = CompanyOSCalendarFeed.read(paths: paths, now: now) {} else { XCTFail("symlink must be refused") }

        try FileManager.default.removeItem(at: url)
        try Data(count: CompanyOSCalendarFeed.maxFileSize + 1).write(to: url)
        if case .invalid = CompanyOSCalendarFeed.read(paths: paths, now: now) {} else { XCTFail("oversized file must be refused") }

        try FileManager.default.removeItem(at: url)
        try json().write(to: url)
        if case .fresh = CompanyOSCalendarFeed.read(paths: paths, now: now) {} else { XCTFail("valid file must be read") }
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
