import Foundation
import XCTest
@testable import TwinVault

final class MeetingApprovalTests: XCTestCase {
    private func readyMeeting() -> Meeting {
        var meeting = reviewFixture()
        meeting.processingState = .readyForReview(warnings: [])
        return meeting
    }

    func testApproveCertifiesTranscriptAndQueuesForCore() throws {
        var meeting = readyMeeting()
        XCTAssertTrue(meeting.canBeApproved)
        XCTAssertEqual(meeting.approvalState, .notApproved)

        let date = Date(timeIntervalSince1970: 1_000)
        let approval = try meeting.approve(at: date)

        XCTAssertEqual(approval.coreDelivery, .pending)
        XCTAssertTrue(meeting.isApproved)
        XCTAssertFalse(meeting.canBeApproved)
        XCTAssertEqual(meeting.transcriptReviewAttestations.count, 1)
        guard case .intact = meeting.transcriptReviewIntegrity(for: meeting.transcriptionVersions[0]) else {
            return XCTFail("The transcript should be certified")
        }
        XCTAssertEqual(Meeting.awaitingCoreDelivery([meeting]).map(\.id), [meeting.id])
    }

    func testApprovingTwiceDoesNotCertifyAgain() throws {
        var meeting = readyMeeting()
        try meeting.approve()
        meeting.approval = nil
        try meeting.approve()
        XCTAssertEqual(meeting.transcriptReviewAttestations.count, 1)
    }

    func testContentChangeAfterApprovalNeedsAnotherLook() throws {
        var meeting = readyMeeting()
        try meeting.approve()
        meeting.notes.append(MeetingNote(meetingID: meeting.id, text: "corrección"))

        guard case .changedAfterApproval = meeting.approvalState else { return XCTFail("Expected changed") }
        XCTAssertTrue(meeting.canBeApproved)
        XCTAssertTrue(Meeting.awaitingCoreDelivery([meeting]).isEmpty)
        let pending = HomeOverview.pendingReview([meeting], testIDs: [], reviewed: [:])
        XCTAssertEqual(pending.map(\.id), [meeting.id])
    }

    func testApprovedMeetingLeavesPendingReviewAndSentOnesLeaveTheQueue() throws {
        var approved = readyMeeting()
        try approved.approve()
        XCTAssertTrue(HomeOverview.pendingReview([approved], testIDs: [], reviewed: [:]).isEmpty)

        approved.approval?.coreDelivery = .sent
        XCTAssertTrue(Meeting.awaitingCoreDelivery([approved]).isEmpty)
    }

    func testOnlyFinishedMeetingsWithContentCanBeApproved() {
        var running = readyMeeting()
        running.processingState = .running(stage: .transcribingMicrophone)
        XCTAssertFalse(running.canBeApproved)

        var recording = readyMeeting()
        recording.status = .recording
        XCTAssertFalse(recording.canBeApproved)

        let empty = Meeting(title: "Vacía", status: .completed)
        XCTAssertFalse(empty.canBeApproved)
    }

    func testApprovalSurvivesEncodingAndOldPayloadsHaveNone() throws {
        var meeting = readyMeeting()
        try meeting.approve(at: Date(timeIntervalSince1970: 2_000))
        let decoded = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        XCTAssertEqual(decoded.approval, meeting.approval)
        XCTAssertTrue(decoded.isApproved)

        let plain = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(readyMeeting()))
        XCTAssertNil(plain.approval)
    }

    // MARK: Certification before approval (Codex P1-1)

    /// v1 finished, v2 of the same transcription failed: v1 is what the owner
    /// reads, so it is the one certified.
    func testFailedNewerVersionDoesNotHideTheFinishedOne() throws {
        var meeting = readyMeeting()
        let v1 = meeting.transcriptionVersions[0]
        meeting.transcriptionVersions.append(TranscriptionVersion(
            transcriptionID: v1.transcriptionID, meetingID: meeting.id,
            sourceRecordingID: v1.sourceRecordingID, version: 2, status: .failed,
            failureDescription: "model crashed"
        ))

        try meeting.approve(at: Date(timeIntervalSince1970: 3_000))

        XCTAssertTrue(meeting.isApproved)
        XCTAssertEqual(meeting.publishableTranscriptionVersions.map(\.id), [v1.id])
        let certified = try XCTUnwrap(meeting.transcriptionVersions.first { $0.id == v1.id })
        guard case .intact = meeting.transcriptReviewIntegrity(for: certified) else {
            return XCTFail("v1 must be certified even though v2 failed")
        }
    }

    func testInconsistentSegmentsBlockTheApprovalAndLeaveTheMeetingUntouched() {
        var meeting = readyMeeting()
        let segment = meeting.transcriptionVersions[0].segments[0]
        // A segment that claims to belong to another version number.
        let foreign = TranscriptSegment(
            id: segment.id, meetingID: meeting.id, transcriptionID: segment.transcriptionID,
            transcriptionVersion: 9, sequenceNumber: 0, startTime: segment.startTime,
            endTime: segment.endTime, text: segment.text, sourceRecordingID: segment.sourceRecordingID,
            providerIdentifier: segment.providerIdentifier, localeIdentifier: segment.localeIdentifier
        )
        meeting.transcriptionVersions[0].segments[0] = foreign
        let before = meeting

        XCTAssertThrowsError(try meeting.approve()) { error in
            guard case let .transcriptNotCertifiable(versionID, reason) = error as? MeetingApprovalError else {
                return XCTFail("Unexpected error \(error)")
            }
            XCTAssertEqual(versionID, before.transcriptionVersions[0].id)
            XCTAssertEqual(reason, .inconsistentSegment(segment.id))
        }
        XCTAssertEqual(meeting, before, "nothing is certified or approved on failure")
        XCTAssertNil(meeting.approval)
        XCTAssertTrue(Meeting.awaitingCoreDelivery([meeting]).isEmpty)
    }

    func testEmptyFinishedVersionWithTextOnScreenCannotBeApproved() {
        var meeting = readyMeeting()
        meeting.transcriptionVersions[0].segments = []
        XCTAssertThrowsError(try meeting.approve()) { error in
            guard case .transcriptNotCertifiable(_, .emptyTranscript) = error as? MeetingApprovalError else {
                return XCTFail("Unexpected error \(error)")
            }
        }
        XCTAssertNil(meeting.approval)
    }

    /// A silent channel: the finished version is empty and nothing is shown.
    /// There is nothing to certify, so notes alone can be approved.
    func testEmptyTranscriptWithNothingShownIsSkipped() throws {
        var meeting = readyMeeting()
        meeting.transcriptionVersions[0].segments = []
        meeting.transcriptSegments = []
        meeting.notes = [MeetingNote(meetingID: meeting.id, text: "Acta a mano")]
        try meeting.approve()
        XCTAssertTrue(meeting.isApproved)
        XCTAssertTrue(meeting.transcriptReviewAttestations.isEmpty)
    }

    func testShownTextFromAnUnfinishedVersionCannotBeApproved() {
        var meeting = readyMeeting()
        meeting.transcriptionVersions[0].status = .processing
        XCTAssertThrowsError(try meeting.approve()) { error in
            guard case .shownTranscriptNotCertified = error as? MeetingApprovalError else {
                return XCTFail("Unexpected error \(error)")
            }
        }
        XCTAssertNil(meeting.approval)
    }

    func testLegacyTranscriptWithoutVersionIsPreservedAndCertified() throws {
        var meeting = readyMeeting()
        meeting.transcriptionVersions = []
        meeting.transcriptSegments = meeting.transcriptSegments.map { segment in
            TranscriptSegment(
                id: segment.id, meetingID: segment.meetingID, startTime: segment.startTime,
                endTime: segment.endTime, text: segment.text, sourceRecordingID: segment.sourceRecordingID,
                providerIdentifier: segment.providerIdentifier, localeIdentifier: segment.localeIdentifier
            )
        }
        try meeting.approve()
        XCTAssertEqual(meeting.transcriptionVersions.count, 1)
        XCTAssertEqual(meeting.transcriptReviewAttestations.count, 1)
        XCTAssertTrue(meeting.isApproved)
    }

    func testApproveThrowsWhenNotApprovable() {
        var running = readyMeeting()
        running.processingState = .running(stage: .transcribingMicrophone)
        XCTAssertThrowsError(try running.approve()) { error in
            XCTAssertEqual(error as? MeetingApprovalError, .notApprovable)
        }
    }
}
