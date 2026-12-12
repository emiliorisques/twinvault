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

    // MARK: The meeting changes while the summary is being written

    /// A model whose summary waits until the test releases it.
    private func modelWithHeldSummary(_ original: Meeting) async -> (AppModel, QualityFixRepository, HeldSummaryProvider) {
        let repository = QualityFixRepository(meetings: [original])
        let model = makeQualityFixModel(
            repository: repository,
            speech: QualityFixSpeechProvider(segments: [(0, 4, "texto nuevo")], speechActivity: nil),
            diarizationProvider: OneVoiceDiarizer()
        )
        let provider = HeldSummaryProvider()
        model.summaryProvider = provider
        await model.load()
        return (model, repository, provider)
    }

    private func finish(_ model: AppModel, _ provider: HeldSummaryProvider) async {
        await provider.release()
        for _ in 0..<100_000 where model.summaryTaskMeetingID != nil { await Task.yield() }
        XCTAssertNil(model.summaryTaskMeetingID)
    }

    func testASummaryOfTheTranscriptReplacedMeanwhileIsNotSaved() async throws {
        // Without a draft, with an earlier one and with one the owner edited.
        for existing in [nil, draft(), draft(editedByOwner: true)] {
            let (model, repository, provider) = await modelWithHeldSummary(meeting(summary: existing))
            model.startSummaryGeneration(meetingID: meetingID)
            await provider.waitUntilAsked()

            // «Transcribir» from the meeting page, allowed while it is written.
            model.startTranscription(meetingID: meetingID, recordingID: recording.id)
            for _ in 0..<100_000 where model.meetings.first?.transcriptSegments.first?.text != "texto nuevo" { await Task.yield() }
            XCTAssertEqual(model.meetings.first?.transcriptSegments.map(\.text), ["texto nuevo"])
            await finish(model, provider)

            let after = try await stored(repository)
            XCTAssertEqual(after.transcriptSegments.map(\.text), ["texto nuevo"])
            XCTAssertEqual(after.summaryDraft?.minutes, existing?.minutes, "the stored draft stays")
            XCTAssertEqual(after.summaryDraft?.editedByOwner, existing?.editedByOwner)
            XCTAssertEqual(after.isSummaryOutdated, existing != nil)
            XCTAssertTrue(model.errorMessage?.contains("Genera el resumen de nuevo") == true, model.errorMessage ?? "nil")
        }
    }

    func testASummaryWithTheVoicesSeparatedAgainMeanwhileIsNotSaved() async throws {
        let (model, repository, provider) = await modelWithHeldSummary(meeting(summary: draft()))
        model.startSummaryGeneration(meetingID: meetingID)
        await provider.waitUntilAsked()
        await model.diarizeRecording(meetingID: meetingID, recordingID: recording.id)
        await finish(model, provider)

        let after = try await stored(repository)
        XCTAssertEqual(after.diarizationTurns.count, 1)
        XCTAssertEqual(after.summaryDraft?.minutes, "- acta anterior")
        XCTAssertTrue(model.errorMessage?.contains("Genera el resumen de nuevo") == true, model.errorMessage ?? "nil")
    }

    func testACorrectionMeanwhileDoesNotDiscardTheSummary() async throws {
        let original = meeting(summary: nil)
        let (model, repository, provider) = await modelWithHeldSummary(original)
        model.startSummaryGeneration(meetingID: meetingID)
        await provider.waitUntilAsked()
        await model.correctTranscriptSegment(
            meetingID: meetingID, segmentID: original.transcriptSegments[0].id, correctedText: "texto corregido"
        )
        await finish(model, provider)

        let after = try await stored(repository)
        XCTAssertEqual(after.transcriptCorrections.map(\.correctedText), ["texto corregido"])
        XCTAssertEqual(after.summaryDraft?.minutes, "- acta nueva")
        XCTAssertFalse(after.isSummaryOutdated)
        XCTAssertNil(model.errorMessage)
    }

    func testAChannelEmptiedByRetranscribingMarksTheSummaryOutdated() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "TwinVaultOutdated-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("silence".utf8).write(to: folder.appending(path: recording.relativePath))
        // A draft from before provenance existed, as the installed version writes it.
        let repository = QualityFixRepository(meetings: [meeting(summary: draft())])
        let model = AppModel(
            repository: repository, audio: QualityFixMicrophone(), systemAudio: QualityFixSystemAudio(),
            playback: QualityFixPlayback(),
            speechToText: QualityFixSpeechProvider(segments: [], speechActivity: nil),
            audioDirectory: folder, speechTurnDetector: NoSpeechDetector()
        )
        await model.load()

        await model.transcribeMeeting(meetingID: meetingID)

        let after = try await stored(repository)
        XCTAssertTrue(after.transcriptSegments.isEmpty)
        XCTAssertTrue(after.isSummaryOutdated)
    }
}

private actor HeldSummaryProvider: LocalSummaryProvider {
    nonisolated let displayName = "fake-model (prueba)"
    private var asked = false
    private var released = false
    private var askedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilAsked() async {
        if !asked { await withCheckedContinuation { askedWaiters.append($0) } }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters = []
    }

    func generateSummary(_ request: MeetingSummaryRequest) async throws -> MeetingSummaryProviderResult {
        asked = true
        askedWaiters.forEach { $0.resume() }
        askedWaiters = []
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
        return MeetingSummaryProviderResult(
            rawResponse: #"{"minutes":"- acta nueva","coreSummary":"Resumen nuevo","commitments":[]}"#,
            generatedBy: MeetingSummaryGenerator(provider: "fake", model: "fake-model", version: "test-1")
        )
    }
}

private struct OneVoiceDiarizer: DiarizationProvider {
    let identifier = "test.one-voice"
    func diarize(_ request: DiarizationRequest) async throws -> [DiarizationTurn] {
        [DiarizationTurn(meetingID: request.meetingID, startTime: 0, endTime: 4, sourceRecordingID: request.recording.id,
                         providerIdentifier: identifier, temporarySpeakerID: "speaker-1")]
    }
}

private struct NoSpeechDetector: SpeechTurnDetecting {
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] { [] }
}
