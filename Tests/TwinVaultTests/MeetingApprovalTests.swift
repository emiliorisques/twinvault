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

    // MARK: Publishable payload (Codex P2-4)

    func testChangedAttendeeEmailsInvalidateTheApprovalButNotTheHomeFingerprint() throws {
        var meeting = readyMeeting()
        meeting.attendeeEmails = ["ana@startup-x.com"]
        try meeting.approve()
        let reviewable = meeting.reviewableContentFingerprint
        XCTAssertNotNil(meeting.approval?.payloadFingerprint)
        XCTAssertEqual(meeting.approval?.payloadFingerprint, meeting.publishablePayloadFingerprint)

        // What the e-mail backfill does after an approval.
        meeting.attendeeEmails = ["luis@otra.com"]

        XCTAssertEqual(meeting.reviewableContentFingerprint, reviewable, "Home's fingerprint is unchanged")
        guard case .changedAfterApproval = meeting.approvalState else { return XCTFail("Expected changed") }
        XCTAssertTrue(Meeting.awaitingCoreDelivery([meeting]).isEmpty)
    }

    func testEmailOrderCaseAndDuplicatesDoNotCount() throws {
        var meeting = readyMeeting()
        meeting.attendeeEmails = ["b@y.com", "a@x.com"]
        try meeting.approve()
        meeting.attendeeEmails = ["A@X.com", "b@y.com", "a@x.com"]
        XCTAssertTrue(meeting.isApproved)
    }

    func testPeopleAndPlannedAttendeesAreCoveredByTheApproval() throws {
        var base = readyMeeting()
        try base.approve()
        let person = UUID()

        var planned = base
        planned.plannedAttendeePersonIDs = [person]
        XCTAssertFalse(planned.isApproved)

        var participant = base
        let link = MeetingParticipant(meetingID: base.id, personID: person)
        participant.participants = [link]
        XCTAssertFalse(participant.isApproved)

        // The same person with a new link id and time is the same payload.
        var relinked = participant
        try relinked.approve()
        relinked.participants = [MeetingParticipant(meetingID: base.id, personID: person, confirmedAt: .distantPast)]
        XCTAssertTrue(relinked.isApproved)

        // Assigning a speaker to another person changes what Core receives.
        var assigned = participant
        assigned.speakerPersonAssignments = [MeetingSpeakerPersonAssignment(
            meetingID: base.id, meetingParticipantID: link.id,
            sourceRecordingID: base.audioRecordings[0].id, canonicalTemporarySpeakerID: "speaker-1"
        )]
        try assigned.approve()
        let other = MeetingParticipant(meetingID: base.id, personID: UUID())
        assigned.participants.append(other)
        try assigned.approve()
        assigned.speakerPersonAssignments = [MeetingSpeakerPersonAssignment(
            meetingID: base.id, meetingParticipantID: other.id,
            sourceRecordingID: base.audioRecordings[0].id, canonicalTemporarySpeakerID: "speaker-1"
        )]
        XCTAssertFalse(assigned.isApproved)
    }

    /// Approvals saved before the payload fingerprint existed decode, but are
    /// treated as not matching (documented choice in `MeetingApproval`).
    func testOldApprovalWithoutPayloadFingerprintNeedsAnotherLook() throws {
        var meeting = readyMeeting()
        try meeting.approve()
        let legacyJSON = #"{"approvedAt": 0, "contentFingerprint": "\#(meeting.reviewableContentFingerprint)", "coreDelivery": "pending"}"#
        let legacy = try JSONDecoder().decode(MeetingApproval.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.payloadFingerprint)
        meeting.approval = legacy
        guard case .changedAfterApproval = meeting.approvalState else { return XCTFail("Expected changed") }
        XCTAssertTrue(meeting.canBeApproved)
        try meeting.approve()
        XCTAssertTrue(meeting.isApproved)
    }

    // MARK: Shown text must be the certified text (Codex r4 P1)

    /// Codex's reproduction: a visible segment with another text but the
    /// keys of a valid version.
    func testShownSegmentWithOtherTextAndValidKeysIsRejected() {
        var meeting = readyMeeting()
        let real = meeting.transcriptSegments[0]
        meeting.transcriptSegments.append(TranscriptSegment(
            meetingID: meeting.id, transcriptionID: real.transcriptionID, transcriptionVersion: real.transcriptionVersion,
            sequenceNumber: 9, startTime: 4, endTime: 5, text: "Texto nunca certificado",
            sourceRecordingID: real.sourceRecordingID
        ))
        XCTAssertThrowsError(try meeting.approve()) { error in
            guard case .shownTranscriptNotCertified = error as? MeetingApprovalError else {
                return XCTFail("Unexpected error \(error)")
            }
        }
        XCTAssertFalse(meeting.isApproved)
    }

    func testShownSegmentWhoseTextDiffersFromItsCertifiedTwinIsRejected() {
        var meeting = readyMeeting()
        let real = meeting.transcriptSegments[0]
        meeting.transcriptSegments[0] = TranscriptSegment(
            id: real.id, meetingID: real.meetingID, transcriptionID: real.transcriptionID,
            transcriptionVersion: real.transcriptionVersion, sequenceNumber: real.sequenceNumber,
            startTime: real.startTime, endTime: real.endTime, temporarySpeakerID: real.temporarySpeakerID,
            text: "Otra cosa", confidence: real.confidence, sourceRecordingID: real.sourceRecordingID,
            providerIdentifier: real.providerIdentifier, localeIdentifier: real.localeIdentifier
        )
        XCTAssertThrowsError(try meeting.approve())
        XCTAssertNil(meeting.approval)
    }

    func testDuplicatedShownSegmentIsRejected() {
        var meeting = readyMeeting()
        meeting.transcriptSegments.append(meeting.transcriptSegments[0])
        XCTAssertThrowsError(try meeting.approve())
    }

    func testCorrectedShownTextIsCertifiedWithItsCorrection() throws {
        var meeting = readyMeeting()
        let segment = meeting.transcriptSegments[0]
        meeting.transcriptCorrections.append(TranscriptSegmentCorrection(
            meetingID: meeting.id, transcriptSegmentID: segment.id, transcriptionID: segment.transcriptionID,
            transcriptionVersion: segment.transcriptionVersion, originalText: segment.text, correctedText: "Corregida"
        ))
        try meeting.approve()
        let content = try XCTUnwrap(meeting.transcriptReviewAttestations.last?.canonicalContent)
        XCTAssertTrue(String(decoding: content, as: UTF8.self).contains("Corregida"))
    }
}
