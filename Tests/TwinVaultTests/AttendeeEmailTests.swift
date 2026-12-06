import Foundation
import XCTest
@testable import TwinVault

/// D4 (6 Dec): attendee e-mails kept with each meeting and used to relate
/// meetings. All addresses here are invented.
final class AttendeeEmailTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_000_000)

    private func meeting(
        _ title: String, daysAgo: Double, emails: [String] = [], summary: String = "", minutesLate: Double = 0
    ) -> Meeting {
        let id = UUID()
        let date = now.addingTimeInterval(-daysAgo * 86_400 + minutesLate * 60)
        return Meeting(
            id: id, title: title, startDate: date, attendeeEmails: emails, status: .completed,
            importedSource: ImportedMeetingSource(
                meetingID: id, provider: .granola, externalID: id.uuidString, sourceCreatedAt: date,
                summaryMarkdown: summary, ownNotes: "", transcriptText: ""
            )
        )
    }

    private func event(_ title: String, emails: [String], attendees: [String] = []) -> UpcomingCalendarEvent {
        UpcomingCalendarEvent(
            id: "e", title: title, startDate: now.addingTimeInterval(3600), endDate: now.addingTimeInterval(7200),
            attendeeNames: attendees, attendeeEmails: emails
        )
    }

    private func candidate(_ title: String, daysAgo: Double, emails: [String], minutes: Double = 60) -> CalendarEventSelector.Candidate {
        let start = now.addingTimeInterval(-daysAgo * 86_400)
        return .init(
            title: title, startDate: start, endDate: start.addingTimeInterval(minutes * 60),
            isAllDay: false, attendeeNames: [], attendeeEmails: emails
        )
    }

    // MARK: Normalising

    func testNormalisesMailtoLinksAndRejectsNonAddresses() {
        XCTAssertEqual(AttendeeEmail.normalize("mailto:Ana.Ruiz@Startup-X.com"), "ana.ruiz@startup-x.com")
        XCTAssertEqual(AttendeeEmail.normalize(" mailto:ana%40startup-x.com?subject=hola "), "ana@startup-x.com")
        XCTAssertNil(AttendeeEmail.normalize("Ana Ruiz"))
        XCTAssertNil(AttendeeEmail.normalize("ana@localhost"))
        XCTAssertNil(AttendeeEmail.normalize("a b@x.com"))
        XCTAssertEqual(AttendeeEmail.normalized(["A@x.com", "a@x.com", nil, "b@y.es"]), ["a@x.com", "b@y.es"])
    }

    func testCompanyDomainSkipsTheTeamAndPersonalMail() {
        let team = AttendeeEmail.defaultInternalDomains
        XCTAssertEqual(AttendeeEmail.companyDomain(of: "ana@startup-x.com", internalDomains: team), "startup-x.com")
        XCTAssertNil(AttendeeEmail.companyDomain(of: "emilio@themothertrees.com", internalDomains: team))
        XCTAssertNil(AttendeeEmail.companyDomain(of: "x@mail.themothertrees.com", internalDomains: team))
        XCTAssertNil(AttendeeEmail.companyDomain(of: "ana@gmail.com", internalDomains: team))
    }

    // MARK: Relating meetings

    func testSameExternalAddressRelatesMeetingsWhateverTheTitle() {
        let same = meeting("Llamada rápida", daysAgo: 20, emails: ["dani@themothertrees.com", "ana@startup-x.com"])
        let teamOnly = meeting("Interna", daysAgo: 10, emails: ["dani@themothertrees.com"])
        let other = meeting("Mentoria 5 - Otra", daysAgo: 7, emails: ["luis@otra.com"])
        let prep = MeetingPreparationBuilder.build(
            for: event("Mentoria 6 - Startup X", emails: ["dani@themothertrees.com", "Ana@Startup-X.com"]),
            meetings: [same, teamOnly, other], now: now, ownerName: nil
        )
        XCTAssertEqual(prep.related.map(\.title), ["Llamada rápida"])
        XCTAssertEqual(prep.matchedTerms, ["correo en común"])
    }

    func testSameCompanyRelatesWhenTheAddressDiffers() {
        let colleague = meeting("Demo producto", daysAgo: 30, emails: ["ceo@startup-x.com"])
        let gmail = meeting("Café", daysAgo: 5, emails: ["otra@gmail.com"])
        let prep = MeetingPreparationBuilder.build(
            for: event("Seguimiento", emails: ["cto@startup-x.com", "yo@gmail.com"]),
            meetings: [colleague, gmail], now: now, ownerName: nil
        )
        XCTAssertEqual(prep.related.map(\.title), ["Demo producto"])
        XCTAssertEqual(prep.matchedTerms, ["startup-x.com"])
    }

    func testDifferentOutsideAttendeesOverrideSharedTitleWords() {
        let otherStartup = meeting("Mentoria 6 - Startup X", daysAgo: 30, emails: ["luis@otra.com"])
        let unknown = meeting("Mentoria 5 - Startup X", daysAgo: 40)
        let prep = MeetingPreparationBuilder.build(
            for: event("Mentoria 7 - Startup X", emails: ["ana@startup-x.com"]),
            meetings: [otherStartup, unknown], now: now, ownerName: nil
        )
        // Without e-mails the title still counts; with different ones it does not.
        XCTAssertEqual(prep.related.map(\.title), ["Mentoria 5 - Startup X"])
    }

    // MARK: E-mail veto (Codex P2-6)

    /// Codex's case: the founder wrote from gmail first and from the startup
    /// later. Same title and full name: the history must not be lost.
    func testPersonalAndCompanyAddressesOfTheSameFounderAreNeutral() {
        let first = meeting("Mentoria 5 - Startup", daysAgo: 30, emails: ["fundador@gmail.com"],
                            summary: "Juan Pérez explicó la ronda")
        let prep = MeetingPreparationBuilder.build(
            for: event("Mentoria 6 - Startup", emails: ["fundador@startup.com"], attendees: ["Juan Pérez"]),
            meetings: [first], now: now, ownerName: nil
        )
        XCTAssertEqual(prep.related.map(\.title), ["Mentoria 5 - Startup"])
    }

    func testFullNameLiftsTheVetoOfDifferentCompanyDomains() {
        let before = meeting("Llamada", daysAgo: 40, emails: ["juan@oldco.com"], summary: "Juan Pérez presentó el plan")
        let prep = MeetingPreparationBuilder.build(
            for: event("Seguimiento", emails: ["juan@newco.com"], attendees: ["Juan Pérez"]),
            meetings: [before], now: now, ownerName: nil
        )
        XCTAssertEqual(prep.related.map(\.title), ["Llamada"])
    }

    func testSurnamesAloneDoNotLiftTheVeto() {
        let before = meeting("Llamada", daysAgo: 40, emails: ["x@oldco.com"], summary: "Reunión con García López")
        let prep = MeetingPreparationBuilder.build(
            for: event("Seguimiento", emails: ["juan@newco.com"], attendees: ["Juan García López"]),
            meetings: [before], now: now, ownerName: nil
        )
        XCTAssertTrue(prep.related.isEmpty)
    }

    /// Codex r5: a later attendee matched only by surnames must not undo the
    /// full name with a given name found for an earlier one, in either order.
    func testFullNameLiftsTheVetoWhateverTheAttendeeOrder() {
        let before = meeting("Llamada", daysAgo: 40, emails: ["juan@oldco.com"],
                             summary: "Juan Pérez y García López presentaron el plan")
        let orders = [
            ["Juan Pérez", "Carlos García López"],
            ["Carlos García López", "Juan Pérez"],
            ["Ana Ruiz", "Juan Pérez", "Carlos García López"],
            ["Carlos García López", "Ana Ruiz", "Juan Pérez"],
        ]
        for attendees in orders {
            let prep = MeetingPreparationBuilder.build(
                for: event("Seguimiento", emails: ["juan@newco.com"], attendees: attendees),
                meetings: [before], now: now, ownerName: nil
            )
            XCTAssertEqual(prep.related.map(\.title), ["Llamada"], "attendees: \(attendees)")
        }
    }

    func testCounterpartNamedInThePastDomainLiftsTheVeto() {
        let before = meeting("Mentoria 5 - Acme", daysAgo: 40, emails: ["ana@acme-labs.io"])
        let prep = MeetingPreparationBuilder.build(
            for: event("Mentoria 6 - Acme", emails: ["ana@acme.com"]),
            meetings: [before], now: now, ownerName: nil
        )
        XCTAssertEqual(prep.related.map(\.title), ["Mentoria 5 - Acme"])
    }

    func testDifferentCompanyDomainsStillVetoWithoutFullNameOrStrongCounterpart() {
        let other = meeting("Mentoria 5 - Acme", daysAgo: 40, emails: ["luis@otra.com"], summary: "Juan habló")
        let prep = MeetingPreparationBuilder.build(
            for: event("Mentoria 6 - Acme", emails: ["ana@acme.com"], attendees: ["Juan Pérez"]),
            meetings: [other], now: now, ownerName: nil
        )
        XCTAssertTrue(prep.related.isEmpty)
    }

    func testAnAddressInMostMeetingsRelatesNothing() {
        // The owner's personal address is in every meeting: it is not a link.
        let meetings = (0..<6).map { meeting("Reunión \($0)", daysAgo: Double($0 + 1), emails: ["owner@gmail.com", "p\($0)@c\($0).com"]) }
        let prep = MeetingPreparationBuilder.build(
            for: event("Nueva", emails: ["owner@gmail.com", "nadie@nueva.com"]),
            meetings: meetings, now: now, ownerName: nil
        )
        XCTAssertTrue(prep.related.isEmpty)
    }

    func testRelatedColumnUsesTheMeetingsOwnAddresses() {
        let first = meeting("Primera", daysAgo: 30, emails: ["ana@startup-x.com"])
        let second = meeting("Sin título común", daysAgo: 2, emails: ["ana@startup-x.com"])
        XCTAssertEqual(MeetingPreparationBuilder.related(to: second, in: [first, second]).map(\.title), ["Primera"])
    }

    // MARK: Backfill

    func testBackfillTakesTheEventTheMeetingWasHeldIn() {
        let late = meeting("Mentoria 6 - Startup X", daysAgo: 3, minutesLate: 7)
        let matches = AttendeeEmailBackfill.matches(
            meetings: [late],
            events: [
                candidate("Mentoria 6 - Startup X", daysAgo: 3, emails: ["ana@startup-x.com"]),
                candidate("Otra cosa a la vez", daysAgo: 3, emails: ["luis@otra.com"]),
                candidate("Mentoria 6 - Startup X", daysAgo: 10, emails: ["viejo@startup-x.com"])
            ]
        )
        XCTAssertEqual(matches, [late.id: ["ana@startup-x.com"]])
    }

    func testBackfillSkipsAmbiguousOrDistantEvents() {
        let twoAtOnce = meeting("Charla", daysAgo: 3)
        let farFromStart = meeting("Notas sueltas", daysAgo: 5, minutesLate: 30)
        let alreadyKnown = meeting("Mentoria", daysAgo: 7, emails: ["ya@tiene.com"])
        let matches = AttendeeEmailBackfill.matches(
            meetings: [twoAtOnce, farFromStart, alreadyKnown],
            events: [
                candidate("Cliente A", daysAgo: 3, emails: ["a@a.com"]),
                candidate("Cliente B", daysAgo: 3, emails: ["b@b.com"]),
                candidate("Cliente C", daysAgo: 5, emails: ["c@c.com"]),
                candidate("Mentoria", daysAgo: 7, emails: ["otro@x.com"])
            ]
        )
        XCTAssertTrue(matches.isEmpty)
    }

    func testBackfillAcceptsALoneEventStartingWithTheMeeting() {
        let untitled = meeting("Untitled Meeting", daysAgo: 2, minutesLate: 3)
        let matches = AttendeeEmailBackfill.matches(
            meetings: [untitled], events: [candidate("Cliente A", daysAgo: 2, emails: ["a@a.com"])]
        )
        XCTAssertEqual(matches, [untitled.id: ["a@a.com"]])
    }

    func testBackfillNeverGivesATitledMeetingTheAttendeesOfAnUnrelatedEvent() {
        // Real case: a mentoring imported from Granola took the attendees of
        // another team's weekly that started at the same minute.
        let mentoring = meeting("Mentoria 5 Startup Y (NearCo)", daysAgo: 4, minutesLate: 1)
        let matches = AttendeeEmailBackfill.matches(
            meetings: [mentoring], events: [candidate("Weekly Venue", daysAgo: 4, emails: ["alex@venue.com"])]
        )
        XCTAssertTrue(matches.isEmpty)
    }

    func testRedoRecomputesMeetingsThatAlreadyHaveEmails() {
        let wrong = meeting("Mentoria 5 Startup Y", daysAgo: 4, emails: ["alex@venue.com"])
        let events = [candidate("Weekly Venue", daysAgo: 4, emails: ["alex@venue.com"])]
        XCTAssertTrue(AttendeeEmailBackfill.matches(meetings: [wrong], events: events, redo: [wrong.id]).isEmpty)
        let right = [candidate("Mentoria 5 Startup Y", daysAgo: 4, emails: ["ana@startup-y.com"])]
        XCTAssertEqual(
            AttendeeEmailBackfill.matches(meetings: [wrong], events: right, redo: [wrong.id]),
            [wrong.id: ["ana@startup-y.com"]]
        )
    }

    // MARK: Storage and sources

    func testEmailsSurviveEncodingAndOldPayloadsHaveNone() throws {
        let original = Meeting(title: "X", attendeeEmails: ["a@a.com"], status: .completed)
        let decoded = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded.attendeeEmails, ["a@a.com"])
        let old = try JSONEncoder().encode(Meeting(title: "Y", status: .completed))
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("attendeeEmails"))
        XCTAssertEqual(try JSONDecoder().decode(Meeting.self, from: old).attendeeEmails, [])
    }

    func testRecordingSessionKeepsNormalisedEmails() {
        let session = RecordingSession(title: "X", attendeeEmails: ["A@x.com", "basura", "a@x.com"])
        XCTAssertEqual(session.meeting.attendeeEmails, ["a@x.com"])
    }

    func testCompanyOSFeedCarriesOptionalAttendeeEmails() {
        let data = Data(#"""
        {"schema": 1, "source": "outlook-m365", "generated_at": "2026-12-06T08:00:00Z", "events": [
         {"id": "x", "title": "t", "start": "2026-12-07T08:30:00Z", "end": "2026-12-07T09:30:00Z",
          "attendees": ["Ana"], "attendee_emails": ["Ana@Startup-X.com", "no es correo"]}]}
        """#.utf8)
        let now = ISO8601DateFormatter().date(from: "2026-12-06T09:00:00Z")!
        guard case let .fresh(feed) = CompanyOSCalendarFeed.parse(data, now: now, horizon: 7 * 86_400) else {
            return XCTFail("expected fresh feed")
        }
        XCTAssertEqual(feed.events.first?.attendeeEmails, ["ana@startup-x.com"])
    }
}
