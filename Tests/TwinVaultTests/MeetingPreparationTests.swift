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

    /// 6 Dec: a «Mentoria 6 - <startup>» event showed another startup's
    /// to-dos and history matched through the owner's own name, lone first
    /// names and the word «Mentoria». Anonymised copy of that screen.
    func testOnlyMeetingsAboutTheStartupOrItsContactAreRelated() {
        let owner = "Ana Owner"
        let event = event("Mentoria 6 - Acme WMS", attendees: ["Pere Contact", owner])
        var meetings = [
            imported("Grup Ourteam: innovació i talent", daysAgo: 26, summary: "Pere va parlar de talent. Ana Owner modera."),
            imported("30 min with Gilles (Ana Owner)", daysAgo: 41),
            imported("Veribot", daysAgo: 44, summary: "Logística de última milla con Pere."),
            imported("Reunión de 1 h - Pere Contact (acme wms)", daysAgo: 58,
                     summary: "### Próximos pasos\n- Enviar la demo del WMS"),
            imported("Reunión de 1 h - Pere Contact", daysAgo: 73),
            imported("Mentoria 5 - Otherco", daysAgo: 18, summary: "### Next Steps\n- Validar el fondo"),
            imported("Mentoria 5 - Thirdco", daysAgo: 18)
        ]
        meetings += (0..<5).map { imported("Logistics fair \($0)", daysAgo: Double(80 + $0)) }
        let prep = MeetingPreparationBuilder.build(for: event, meetings: meetings, now: now, ownerName: owner)
        XCTAssertEqual(prep.related.map(\.title), ["Reunión de 1 h - Pere Contact (acme wms)", "Reunión de 1 h - Pere Contact"])
        XCTAssertEqual(prep.followUps, ["Enviar la demo del WMS"])
        XCTAssertFalse(prep.matchedTerms.contains("owner"))
    }

    func testNothingReliableMeansNothingShown() {
        let meetings = [
            imported("Mentoria 5 - Otherco", daysAgo: 18, summary: "### Next Steps\n- Validar el fondo"),
            imported("Mentoria 4 - Thirdco", daysAgo: 30)
        ]
        let prep = MeetingPreparationBuilder.build(
            for: event("Mentoria 6 - Acme WMS", attendees: ["Pere Contact", "Ana Owner"]),
            meetings: meetings, now: now, ownerName: "Ana Owner"
        )
        XCTAssertTrue(prep.related.isEmpty)
        XCTAssertTrue(prep.followUps.isEmpty)
        XCTAssertEqual(prep.counterpart, "Acme WMS")
    }

    func testNearVariantsMatchButShortWordsMustBeExact() {
        XCTAssertTrue(MeetingPreparationBuilder.has("logistic", in: ["logistics"]))
        XCTAssertTrue(MeetingPreparationBuilder.has("logistica", in: ["logistic"]))
        XCTAssertFalse(MeetingPreparationBuilder.has("wms", in: ["wmss"]))
        XCTAssertFalse(MeetingPreparationBuilder.has("pere", in: ["peres"]))
    }

    func testCounterpartIsTheTextAfterTheSeparator() {
        XCTAssertEqual(MeetingPreparationBuilder.counterpart(of: "Mentoria 6 - Logistic WMS"), "Logistic WMS")
        XCTAssertEqual(MeetingPreparationBuilder.counterpart(of: "Emili <> Alex"), "Alex")
        XCTAssertEqual(MeetingPreparationBuilder.counterpart(of: "Clubee | Integración"), "Integración")
        XCTAssertNil(MeetingPreparationBuilder.counterpart(of: "Clubee kick-off"))
        XCTAssertNil(MeetingPreparationBuilder.counterpart(of: "Clubee PMI"))
    }

    func testFindsOnlyTheVideoCallLinkOfAnInvitation() {
        let notes = "Hola!\nÚnete: https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc/0?context=x\nCódigo 123"
        XCTAssertEqual(
            VideoCallLink.find(in: [nil, "Sala 2", notes])?.absoluteString,
            "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc/0?context=x"
        )
        XCTAssertEqual(VideoCallLink.find(in: ["https://meet.google.com/abc-defg-hij", nil, nil])?.host(), "meet.google.com")
        XCTAssertEqual(VideoCallLink.find(in: [nil, "<https://us02web.zoom.us/j/123?pwd=x>", nil])?.absoluteString, "https://us02web.zoom.us/j/123?pwd=x")
        XCTAssertNil(VideoCallLink.find(in: [nil, "Oficina", "https://example.com/agenda"]))
    }

    func testRecognisesMicrosoftCalendarAccounts() {
        XCTAssertTrue(CalendarSource.looksMicrosoft(accountTitle: "Personal", isExchange: true))
        XCTAssertTrue(CalendarSource.looksMicrosoft(accountTitle: "Outlook", isExchange: false))
        XCTAssertTrue(CalendarSource.looksMicrosoft(accountTitle: "Microsoft Exchange", isExchange: false))
        XCTAssertFalse(CalendarSource.looksMicrosoft(accountTitle: "iCloud", isExchange: false))
        XCTAssertFalse(CalendarSource.looksMicrosoft(accountTitle: "Subscribed Calendars", isExchange: false))
    }

    // MARK: People match on exact name words (Codex P2-7)

    func testANearbyNameIsNotTheSamePerson() {
        let mari = imported("Café con Mari García", daysAgo: 10, summary: "Mari García habló de precios")
        let prep = MeetingPreparationBuilder.build(
            for: event("Seguimiento", attendees: ["María García"]), meetings: [mari], now: now, ownerName: nil
        )
        XCTAssertTrue(prep.related.isEmpty, "«maria» must not match «mari» for a person")
    }

    /// Decision: «José García» is the same person as «María José García
    /// López» (a given name and a surname, both exact), as Codex asked.
    func testCompoundNamesMatchByAGivenNameAndASurname() {
        let short = imported("Revisión de contrato", daysAgo: 12, summary: "José García enviará el borrador")
        let titled = imported("1:1 María López", daysAgo: 20)
        let surnames = imported("Llamada García López", daysAgo: 30)
        let other = imported("Comida", daysAgo: 5, summary: "Pedro García y José Ruiz")
        let prep = MeetingPreparationBuilder.build(
            for: event("Firma", attendees: ["María José García López"]),
            meetings: [short, titled, surnames, other], now: now, ownerName: nil
        )
        XCTAssertEqual(prep.related.map(\.title), ["Revisión de contrato", "1:1 María López", "Llamada García López"])
    }

    func testTwoGivenNamesAloneAreNotAFullName() {
        let name = ["maria", "jose", "garcia", "lopez"]
        XCTAssertNil(MeetingPreparationBuilder.fullNameMatch(name, in: MeetingPreparationBuilder.bigrams("María José y Pedro")))
        XCTAssertEqual(
            MeetingPreparationBuilder.fullNameMatch(name, in: MeetingPreparationBuilder.bigrams("Habló José García")),
            ["jose", "garcia"]
        )
        XCTAssertNil(MeetingPreparationBuilder.fullNameMatch(
            name, in: MeetingPreparationBuilder.bigrams("Pedro García y José Ruiz")
        ), "words of two different people are not one full name")
        XCTAssertNil(MeetingPreparationBuilder.fullNameMatch(["maria", "garcia"], in: MeetingPreparationBuilder.bigrams("Mari García")))
        XCTAssertNil(MeetingPreparationBuilder.fullNameMatch(["pere"], in: ["pere pere"]))
    }

    func testCompanyWordsStillMatchNearVariants() {
        let meeting = imported("Logistics review - Acme", daysAgo: 3)
        let prep = MeetingPreparationBuilder.build(for: event("Logistic plan"), meetings: [meeting], now: now, ownerName: nil)
        XCTAssertEqual(prep.related.map(\.title), ["Logistics review - Acme"])
    }
}
