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
        let approval = meeting.approve(at: date)

        XCTAssertEqual(approval.coreDelivery, .pending)
        XCTAssertTrue(meeting.isApproved)
        XCTAssertFalse(meeting.canBeApproved)
        XCTAssertEqual(meeting.transcriptReviewAttestations.count, 1)
        guard case .intact = meeting.transcriptReviewIntegrity(for: meeting.transcriptionVersions[0]) else {
            return XCTFail("The transcript should be certified")
        }
        XCTAssertEqual(Meeting.awaitingCoreDelivery([meeting]).map(\.id), [meeting.id])
    }

    func testApprovingTwiceDoesNotCertifyAgain() {
        var meeting = readyMeeting()
        meeting.approve()
        meeting.approval = nil
        meeting.approve()
        XCTAssertEqual(meeting.transcriptReviewAttestations.count, 1)
    }

    func testContentChangeAfterApprovalNeedsAnotherLook() {
        var meeting = readyMeeting()
        meeting.approve()
        meeting.notes.append(MeetingNote(meetingID: meeting.id, text: "corrección"))

        guard case .changedAfterApproval = meeting.approvalState else { return XCTFail("Expected changed") }
        XCTAssertTrue(meeting.canBeApproved)
        XCTAssertTrue(Meeting.awaitingCoreDelivery([meeting]).isEmpty)
        let pending = HomeOverview.pendingReview([meeting], testIDs: [], reviewed: [:])
        XCTAssertEqual(pending.map(\.id), [meeting.id])
    }

    func testApprovedMeetingLeavesPendingReviewAndSentOnesLeaveTheQueue() {
        var approved = readyMeeting()
        approved.approve()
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
        meeting.approve(at: Date(timeIntervalSince1970: 2_000))
        let decoded = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        XCTAssertEqual(decoded.approval, meeting.approval)
        XCTAssertTrue(decoded.isApproved)

        let plain = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(readyMeeting()))
        XCTAssertNil(plain.approval)
    }
}
