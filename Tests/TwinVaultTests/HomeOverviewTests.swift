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

    func testPendingReviewByStateAndReviewedContent() {
        let ready = Meeting(title: "Ready", startDate: date(4, 10), processingState: .readyForReview(warnings: []))
        let running = Meeting(title: "Running", startDate: date(4, 9), processingState: .running(stage: .transcribingMicrophone))
        let stopped = Meeting(title: "Stopped", startDate: date(1, 10), processingState: .interrupted(stage: nil))
        var technical = Meeting(title: "Technical change", startDate: date(3, 10), processingState: .readyForReview(warnings: []))
        var edited = Meeting(title: "Edited", startDate: date(3, 9), processingState: .readyForReview(warnings: []))
        let test = Meeting(title: "Test", startDate: date(2, 10), processingState: .readyForReview(warnings: []))
        let plain = Meeting(title: "Plain", startDate: date(2, 12))
        let reviewed = [
            technical.id: technical.reviewableContentFingerprint,
            edited.id: edited.reviewableContentFingerprint
        ]
        // Certification or a repair only touches metadata: stays reviewed.
        technical.updatedAt = technical.updatedAt.addingTimeInterval(3600)
        technical.transcriptionLocaleIdentifiers = ["es-ES"]
        // A text change sends it back.
        edited.notes.append(MeetingNote(meetingID: edited.id, text: "corrección"))

        let result = HomeOverview.pendingReview(
            [stopped, plain, ready, running, technical, edited, test],
            testIDs: [test.id], reviewed: reviewed
        )
        XCTAssertEqual(result.map(\.meeting.title), ["Ready", "Running", "Edited", "Stopped"])
        XCTAssertEqual(result.map(\.kind), [.ready, .processing, .ready, .stopped])
        XCTAssertEqual(result.map(\.canMarkReviewed), [true, false, true, false])
    }

    func testFingerprintIgnoresCertificationMetadataButNotTranscriptText() {
        let meeting = Meeting(title: "M", startDate: date(1, 10), processingState: .readyForReview(warnings: []))
        var certified = meeting
        certified.updatedAt = meeting.updatedAt.addingTimeInterval(60)
        certified.transcriptReviewAttestations = []
        certified.evidenceRepairRecords = []
        XCTAssertEqual(certified.reviewableContentFingerprint, meeting.reviewableContentFingerprint)
        var retitled = meeting
        retitled.title = "M2"
        XCTAssertNotEqual(retitled.reviewableContentFingerprint, meeting.reviewableContentFingerprint)
    }

    func testFingerprintFollowsVisibleSpeakerNotTurnIDs() {
        let recording = UUID()
        var meeting = Meeting(title: "M", startDate: date(1, 10), processingState: .readyForReview(warnings: []))
        meeting.transcriptSegments = [
            TranscriptSegment(meetingID: meeting.id, startTime: 0, endTime: 4, text: "Hola", sourceRecordingID: recording),
            TranscriptSegment(meetingID: meeting.id, startTime: 4, endTime: 8, text: "Adiós", sourceRecordingID: recording)
        ]
        func turns(_ first: String, _ second: String) -> [DiarizationTurn] {
            [
                DiarizationTurn(meetingID: meeting.id, startTime: 0, endTime: 4, sourceRecordingID: recording, temporarySpeakerID: first),
                DiarizationTurn(meetingID: meeting.id, startTime: 4, endTime: 8, sourceRecordingID: recording, temporarySpeakerID: second)
            ]
        }
        meeting.diarizationTurns = turns("S1", "S2")
        let reviewed = meeting.reviewableContentFingerprint

        var sameAttributionNewIDs = meeting
        sameAttributionNewIDs.diarizationTurns = turns("S1", "S2")
        XCTAssertEqual(sameAttributionNewIDs.reviewableContentFingerprint, reviewed)

        var rediarized = meeting
        rediarized.diarizationTurns = turns("S1", "S1")
        XCTAssertNotEqual(rediarized.reviewableContentFingerprint, reviewed)

        var merged = meeting
        merged.speakerClusterCorrections = [SpeakerClusterCorrection(
            meetingID: meeting.id, sourceRecordingID: recording,
            sourceTemporarySpeakerID: "S2", canonicalTemporarySpeakerID: "S1"
        )]
        XCTAssertNotEqual(merged.reviewableContentFingerprint, reviewed)
    }

    func testReviewedPreferencesRoundTrip() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TwinVaultTests-\(UUID().uuidString)"))
        let reviewed = [UUID(): "abc"]
        ReviewedMeetingPreferences.save(reviewed, defaults)
        XCTAssertEqual(ReviewedMeetingPreferences.load(defaults), reviewed)
    }

    func testMigratesMarksFromEarlierBuilds() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TwinVaultTests-\(UUID().uuidString)"))
        let a = Meeting(title: "A", startDate: date(1, 10), processingState: .readyForReview(warnings: []))
        let b = Meeting(title: "B", startDate: date(2, 10), processingState: .readyForReview(warnings: []))
        let gone = UUID()
        defaults.set([a.id.uuidString, gone.uuidString], forKey: "reviewedMeetingIDs")
        defaults.set([b.id.uuidString: 1_800_000_000.0], forKey: "reviewedMeetingVersions")

        XCTAssertNil(ReviewedMeetingPreferences.migrateLegacy(meetings: [], defaults), "waits for meetings")
        XCTAssertNotNil(defaults.object(forKey: "reviewedMeetingIDs"))

        let migrated = try XCTUnwrap(ReviewedMeetingPreferences.migrateLegacy(meetings: [a, b], defaults))
        XCTAssertEqual(migrated, [a.id: a.reviewableContentFingerprint, b.id: b.reviewableContentFingerprint])
        XCTAssertEqual(ReviewedMeetingPreferences.load(defaults), migrated)
        XCTAssertNil(defaults.object(forKey: "reviewedMeetingIDs"))
        XCTAssertNil(defaults.object(forKey: "reviewedMeetingVersions"))
        XCTAssertNil(ReviewedMeetingPreferences.migrateLegacy(meetings: [a, b], defaults), "runs once")
        XCTAssertTrue(HomeOverview.pendingReview([a, b], testIDs: [], reviewed: migrated).isEmpty)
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
