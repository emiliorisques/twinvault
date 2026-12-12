import Foundation
import XCTest
@testable import TwinVault

/// Fix 2 (11 Dec): repeated short phrases in silence and text after the call
/// are removed before saving, counted and recorded.
final class SilenceHallucinationFilterTests: XCTestCase {
    private let meetingID = UUID()
    private let recordingID = UUID()

    private func segment(_ start: TimeInterval, _ end: TimeInterval, _ text: String) -> TranscriptSegment {
        TranscriptSegment(meetingID: meetingID, startTime: start, endTime: end, text: text, sourceRecordingID: recordingID)
    }

    /// Speech from 0 to 600 s in 20 s windows with 5 s pauses between them.
    private var speech: [SpeechTurn] {
        stride(from: 0.0, to: 600, by: 25).map { SpeechTurn(startTime: $0, endTime: $0 + 20) }
    }

    private func run(
        _ segments: [TranscriptSegment],
        channel: AudioRecordingReference.Channel = .microphone,
        speech: [SpeechTurn]? = nil,
        turns: [DiarizationTurn] = [],
        duration: TimeInterval? = nil
    ) -> SilenceHallucinationFilter.Result {
        SilenceHallucinationFilter.apply(
            segments: segments, speechWindows: speech ?? self.speech, diarizationTurns: turns,
            channel: channel, recordingDuration: duration, meetingID: meetingID, recordingID: recordingID
        )
    }

    func testThankYouRepeatedInSilenceIsRemoved() {
        let real = (0..<24).map { segment(Double($0) * 25 + 1, Double($0) * 25 + 15, "we review the numbers for the quarter") }
        // 28 «Thank you.» in the 5 s pauses between speech windows.
        let thanks = (0..<28).map { index -> TranscriptSegment in
            let pause = Double(index % 24) * 25 + 20.5
            return segment(pause + (index >= 24 ? 2 : 0), pause + (index >= 24 ? 3 : 1), "Thank you.")
        }
        let result = run(real + thanks)
        XCTAssertEqual(result.removedRepeated, 28)
        XCTAssertEqual(result.segments.count, 24)
        XCTAssertFalse(result.segments.contains { $0.text == "Thank you." })
        XCTAssertFalse(result.reviewIntervals.isEmpty)
        XCTAssertTrue(result.reviewIntervals.allSatisfy { $0.reason == .suspectedHallucinationRemoved && $0.reason.isSilent })
        XCTAssertEqual(result.removedTexts["thank you"], 28)
        XCTAssertEqual(result.parameters["hallucinationFilterRemovedRepeated"], "28")
        XCTAssertEqual(result.parameters["hallucinationFilterRemovedTexts"], "thank you ×28")
    }

    func testSingleThankYouInsideRealSpeechIsKept() {
        let result = run([segment(2, 3, "Thank you."), segment(3, 18, "now let's look at the budget")])
        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.removedRepeated, 0)
        XCTAssertTrue(result.reviewIntervals.isEmpty)
    }

    func testRepeatedContentInsideSpeechIsKept() {
        let result = run((0..<5).map { segment(Double($0) * 25 + 2, Double($0) * 25 + 3, "Okay.") })
        XCTAssertEqual(result.segments.count, 5, "repeated, but every one has voice under it")
    }

    func testRepeatedTextInsideADiarizationTurnIsKept() {
        // Outside the energy windows, but inside a diarization turn.
        let turns = [DiarizationTurn(meetingID: meetingID, startTime: 700, endTime: 760,
                                     sourceRecordingID: recordingID, temporarySpeakerID: "speaker-1")]
        let result = run((0..<3).map { segment(700 + Double($0) * 10, 701 + Double($0) * 10, "Yes.") }, turns: turns)
        XCTAssertEqual(result.segments.count, 3)
    }

    func testTextInSilenceThatIsNotRepeatedIsKept() {
        let result = run([segment(21, 23, "Thank you."), segment(46, 48, "S.")])
        XCTAssertEqual(result.segments.count, 2)
    }

    func testSegmentsAfterTheCallAreRemovedOnTheSystemChannel() {
        let call = [segment(1, 15, "we review the numbers for the quarter"), segment(576, 590, "see you next week then")]
        // The recording runs 17 more minutes after the last speech (600 s).
        let after = [segment(700, 704, "I think we should also talk about the plan"), segment(1_300, 1_301, "Hmm")]
        let result = run(call + after, channel: .systemAudio, duration: 1_620)
        XCTAssertEqual(result.callEnd, 595)
        XCTAssertEqual(result.removedAfterCall, 2)
        XCTAssertEqual(result.segments, call)
        XCTAssertEqual(result.parameters["hallucinationFilterRemovedAfterCall"], "2")
        XCTAssertEqual(result.parameters["hallucinationFilterCallEnd"], "595.0")

        // The microphone keeps its tail (people in the room still talk).
        XCTAssertEqual(run(call + after, channel: .microphone, duration: 1_620).segments.count, 4)
        // A short tail is not the end of the call.
        XCTAssertNil(run(call + [segment(650, 652, "bye")], channel: .systemAudio, duration: 660).callEnd)
    }

    func testWithoutSpeechEvidenceNothingIsRemoved() {
        let thanks = (0..<5).map { segment(Double($0) * 30 + 21, Double($0) * 30 + 22, "Thank you.") }
        let result = SilenceHallucinationFilter.apply(
            segments: thanks, speechWindows: nil, diarizationTurns: [], channel: .systemAudio,
            recordingDuration: 2_000, meetingID: meetingID, recordingID: recordingID
        )
        XCTAssertEqual(result.segments, thanks)
        XCTAssertTrue(result.parameters.isEmpty)
    }

    // MARK: Codex r1: real speech is never removed

    /// Three «Sí» in 3 s segments over real 0.5 s diarization turns (17 %).
    func testShortAnswersOverShortDiarizationTurnsAreKept() {
        let starts: [TimeInterval] = [700, 730, 760]
        let answers = starts.map { segment($0, $0 + 3, "Sí.") }
        let turns = starts.map {
            DiarizationTurn(meetingID: meetingID, startTime: $0 + 1, endTime: $0 + 1.5,
                            sourceRecordingID: recordingID, temporarySpeakerID: "speaker-1")
        }
        XCTAssertEqual(run(answers, turns: turns).segments, answers)
        // The turns of another recording protect nothing.
        let other = turns.map {
            DiarizationTurn(meetingID: meetingID, startTime: $0.startTime, endTime: $0.endTime,
                            sourceRecordingID: UUID(), temporarySpeakerID: "speaker-1")
        }
        XCTAssertEqual(run(answers, turns: other).removedRepeated, 3)
    }

    /// The same answers before any diarization: an isolated half-second
    /// sound forms no speech window, but the detector did hear it.
    func testShortAnswersOverDetectedSoundsWithoutAWindowAreKept() {
        let starts: [TimeInterval] = [700, 730, 760]
        let answers = starts.map { segment($0, $0 + 3, "Sí.") }
        let sounds = starts.map { SpeechTurn(startTime: $0 + 1, endTime: $0 + 1.5) }
        XCTAssertTrue(LanguageAnalysisWindowPlanner.speechWindows(for: sounds).isEmpty)
        for channel in [AudioRecordingReference.Channel.microphone, .systemAudio] {
            let result = SilenceHallucinationFilter.apply(
                segments: answers, speechWindows: speech, detectedTurns: sounds, diarizationTurns: [],
                channel: channel, recordingDuration: 1_620, meetingID: meetingID, recordingID: recordingID
            )
            XCTAssertEqual(result.segments, answers)
            XCTAssertTrue(result.reviewIntervals.isEmpty)
        }
    }

    func testAnEmptyListOfSpeechWindowsRemovesNothing() {
        let answers = (0..<5).map { segment(Double($0) * 30 + 21, Double($0) * 30 + 22, "Sí.") }
        let result = run(answers, channel: .systemAudio, speech: [], duration: 2_000)
        XCTAssertEqual(result.segments, answers)
        XCTAssertFalse(result.hadSpeechEvidence)
        XCTAssertTrue(result.parameters.isEmpty)
    }

    @MainActor
    func testTranscriptionRecordsTheCountAndKeepsTheRemovedStretchesVisible() async throws {
        let meetingID = UUID()
        let recording = AudioRecordingReference(meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio)
        let repository = QualityFixRepository(meetings: [Meeting(
            id: meetingID, title: "Call", audioRecordings: [recording], status: .completed
        )])
        let speech = QualityFixSpeechProvider(
            segments: [(1, 15, "we review the numbers for the quarter"), (21, 22, "Thank you."),
                       (46, 47, "Thank you."), (71, 72, "Thank you.")],
            speechActivity: [SpeechTurn(startTime: 0, endTime: 20), SpeechTurn(startTime: 25, endTime: 45),
                             SpeechTurn(startTime: 50, endTime: 70)]
        )
        let model = makeQualityFixModel(repository: repository, speech: speech)
        await model.load()

        await model.transcribe(meetingID: meetingID, recordingID: recording.id)

        let storedMeeting = await repository.meeting(id: meetingID)
        let stored = try XCTUnwrap(storedMeeting)
        XCTAssertEqual(stored.transcriptSegments.map(\.text), ["we review the numbers for the quarter"])
        let version = try XCTUnwrap(stored.transcriptionVersions.last)
        XCTAssertEqual(version.engines.first?.parameters["hallucinationFilterRemovedRepeated"], "3")
        XCTAssertEqual(stored.transcriptReviewIntervals.map(\.reason), [.suspectedHallucinationRemoved])
        XCTAssertNil(model.errorMessage, "removed hallucinations raise no notice")
    }
}
