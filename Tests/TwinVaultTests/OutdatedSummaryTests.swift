import Foundation
import XCTest
@testable import TwinVault

/// Fix 4 (11 Dec): after a re-transcription the summary is marked as coming
/// from the previous transcript and «Regenerar» is offered, never automatic.
@MainActor
final class OutdatedSummaryTests: XCTestCase {
    private let meetingID = UUID()
    private lazy var recording = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)

    private func meeting(summary: MeetingSummaryDraft?) -> Meeting {
        Meeting(
            id: meetingID, title: "Comité", audioRecordings: [recording],
            transcriptSegments: [TranscriptSegment(meetingID: meetingID, startTime: 0, endTime: 4, text: "texto anterior",
                                                   sourceRecordingID: recording.id)],
            summaryDraft: summary, status: .completed
        )
    }

    private func draft(editedByOwner: Bool = false, revision: String? = nil) -> MeetingSummaryDraft {
        MeetingSummaryDraft(
            minutes: "- acta anterior", coreSummary: "Resumen anterior", commitments: [],
            generatedBy: MeetingSummaryGenerator(provider: "fake", model: "fake-model", version: "test-1"),
            generatedAt: Date(timeIntervalSince1970: 1), editedByOwner: editedByOwner,
            sourceTranscriptRevision: revision
        )
    }

    private func model(for meeting: Meeting) async -> (AppModel, QualityFixRepository) {
        let repository = QualityFixRepository(meetings: [meeting])
        let model = makeQualityFixModel(
            repository: repository,
            speech: QualityFixSpeechProvider(segments: [(0, 4, "texto nuevo")], speechActivity: nil)
        )
        model.summaryProvider = FakeSummaryProvider(outcome: .success(#"{"minutes":"- acta nueva","coreSummary":"Resumen nuevo","commitments":[]}"#))
        await model.load()
        return (model, repository)
    }

    private func stored(_ repository: QualityFixRepository) async throws -> Meeting {
        let value = await repository.meeting(id: meetingID)
        return try XCTUnwrap(value)
    }

    func testRetranscriptionMarksTheSummaryOutdatedWithoutRegenerating() async throws {
        // A draft from before provenance existed, and one with provenance.
        for stamped in [false, true] {
            var original = meeting(summary: nil)
            original.summaryDraft = draft(revision: stamped ? original.transcriptRevision : nil)
            let (model, repository) = await model(for: original)
            XCTAssertFalse(model.meetings.first!.isSummaryOutdated)

            await model.transcribe(meetingID: meetingID, recordingID: recording.id)

            let after = try await stored(repository)
            XCTAssertTrue(after.isSummaryOutdated)
            XCTAssertEqual(after.summaryDraft?.minutes, "- acta anterior", "never regenerated automatically")
            XCTAssertEqual(after.transcriptSegments.map(\.text), ["texto nuevo"])
            XCTAssertNil(model.summaryTaskMeetingID)
        }
    }

    func testRegeneratingClearsTheOutdatedMark() async throws {
        let (model, repository) = await model(for: meeting(summary: draft()))
        await model.transcribe(meetingID: meetingID, recordingID: recording.id)
        let before = try await stored(repository)
        XCTAssertTrue(before.isSummaryOutdated)

        XCTAssertEqual(model.regenerateOutdatedSummary(meetingID: meetingID), .started)
        for _ in 0..<1_000 where model.summaryTaskMeetingID != nil { await Task.yield() }

        let after = try await stored(repository)
        XCTAssertEqual(after.summaryDraft?.minutes, "- acta nueva")
        XCTAssertFalse(after.isSummaryOutdated)
        XCTAssertEqual(after.summaryDraft?.sourceTranscriptRevision, after.transcriptRevision)
    }

    func testOwnerEditedSummaryRequiresConfirmation() async throws {
        let (model, repository) = await model(for: meeting(summary: draft(editedByOwner: true)))
        await model.transcribe(meetingID: meetingID, recordingID: recording.id)

        XCTAssertEqual(model.regenerateOutdatedSummary(meetingID: meetingID), .needsConfirmation)
        XCTAssertNil(model.summaryTaskMeetingID, "nothing started without confirmation")
        let unchanged = try await stored(repository)
        XCTAssertEqual(unchanged.summaryDraft?.minutes, "- acta anterior")

        XCTAssertEqual(model.regenerateOutdatedSummary(meetingID: meetingID, confirmed: true), .started)
        for _ in 0..<1_000 where model.summaryTaskMeetingID != nil { await Task.yield() }
        let regenerated = try await stored(repository)
        XCTAssertEqual(regenerated.summaryDraft?.minutes, "- acta nueva")
    }

    func testMeetingsWithoutSummaryAreUnaffected() async throws {
        let (model, repository) = await model(for: meeting(summary: nil))
        await model.transcribe(meetingID: meetingID, recordingID: recording.id)
        let after = try await stored(repository)
        XCTAssertNil(after.summaryDraft)
        XCTAssertFalse(after.isSummaryOutdated)
        XCTAssertEqual(model.regenerateOutdatedSummary(meetingID: meetingID), .notPossible)
    }

    func testProvenanceIsOutsideTheFingerprintsAndOlderPayloads() throws {
        var legacy = meeting(summary: draft())
        let reviewable = legacy.reviewableContentFingerprint
        let publishable = legacy.publishablePayloadFingerprint
        legacy.stampSummaryProvenanceBeforeTranscriptChange()
        XCTAssertNotNil(legacy.summaryDraft?.sourceTranscriptRevision)
        XCTAssertEqual(legacy.reviewableContentFingerprint, reviewable)
        XCTAssertEqual(legacy.publishablePayloadFingerprint, publishable)

        let encoded = try JSONEncoder().encode(draft())
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("sourceTranscriptRevision"))
        // Corrections do not make a summary outdated; new segments do.
        var corrected = legacy
        corrected.transcriptCorrections.append(TranscriptSegmentCorrection(
            meetingID: meetingID, transcriptSegmentID: corrected.transcriptSegments[0].id,
            originalText: "texto anterior", correctedText: "texto corregido"
        ))
        XCTAssertFalse(corrected.isSummaryOutdated)
    }
}
