import AVFAudio
import FluidAudio
import XCTest
@testable import TwinVault

final class DiarizationEvaluationTests: XCTestCase {
    /// The measured room test: four alternating turns of two people.
    private let room: [ReferenceSpeakerTurn] = [
        .init(start: 0, end: 2.5, speaker: "grave"),
        .init(start: 2.5, end: 5, speaker: "aguda"),
        .init(start: 5, end: 7.5, speaker: "grave"),
        .init(start: 7.5, end: 10, speaker: "aguda")
    ]

    func testPerfectResultScoresZeroWhateverTheLabels() {
        let result = DiarizationEvaluation.evaluate(
            hypothesis: room.map { ($0.start, $0.end, $0.speaker == "grave" ? "speaker-2" : "speaker-1") },
            reference: room
        )
        XCTAssertEqual(result.errorRate, 0, accuracy: 0.001)
        XCTAssertEqual(result.lostTurns, 0)
        XCTAssertEqual(result.mapping, ["grave": "speaker-2", "aguda": "speaker-1"])
    }

    func testOneSpeakerForTwoVoicesLosesTheQuieterPersonsTurns() {
        let result = DiarizationEvaluation.evaluate(
            hypothesis: [(0, 10, "speaker-1")],
            reference: room
        )
        XCTAssertEqual(result.errorRate, 0.5, accuracy: 0.001)
        XCTAssertEqual(result.speakerConfusion, 5, accuracy: 0.02)
        XCTAssertEqual(result.lostTurns, 2)
        XCTAssertEqual(result.hypothesisSpeakerCount, 1)
    }

    func testMissedShortTurnAndFalseAlarmAreCounted() {
        let reference = room + [.init(start: 10.2, end: 10.6, speaker: "aguda")]
        let result = DiarizationEvaluation.evaluate(
            hypothesis: room.map { ($0.start, $0.end, $0.speaker) } + [(11, 12, "grave")],
            reference: reference
        )
        XCTAssertEqual(result.missedSpeech, 0.4, accuracy: 0.02)
        XCTAssertEqual(result.falseAlarmSpeech, 1, accuracy: 0.02)
        XCTAssertEqual(result.lostTurns, 1)
    }

    func testStandardTuningKeepsFluidAudioDefaults() {
        let config = LocalDiarizationTuning.standard.configuration()
        let defaults = OfflineDiarizerConfig.default
        XCTAssertNil(config.clustering.numSpeakers)
        XCTAssertEqual(config.embedding.minSegmentDurationSeconds, defaults.embedding.minSegmentDurationSeconds)
        XCTAssertEqual(config.segmentation.speechOnsetThreshold, defaults.segmentation.speechOnsetThreshold)
        XCTAssertFalse(config.zeroVoteReembed.enabled)
    }

    func testRoomTuningKeepsShortTurnsAndUsesTheConfirmedCount() throws {
        let config = LocalDiarizationTuning(expectedSpeakerCount: 2, keepsShortTurns: true).configuration()
        XCTAssertEqual(config.clustering.numSpeakers, 2)
        XCTAssertEqual(config.embedding.minSegmentDurationSeconds, 0.5)
        XCTAssertLessThan(config.segmentation.speechOnsetThreshold, 0.5)
        XCTAssertTrue(config.zeroVoteReembed.enabled)
        XCTAssertNoThrow(try config.validate())
    }

    func testProviderSendsRoomTuningOnlyForTheMicrophoneAndPassesTheCount() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "TwinVaultTuningTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["mic.caf", "system.caf"] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let file = try AVAudioFile(forWriting: directory.appending(path: name), settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            buffer.frameLength = 16_000
            try file.write(from: buffer)
        }
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.caf", format: "caf")
        let system = AudioRecordingReference(
            meetingID: meetingID, relativePath: "system.caf", format: "caf", channel: .systemAudio
        )
        let engine = TuningRecordingEngine()
        let provider = FluidAudioDiarizationProvider(
            audioDirectory: directory, modelsDirectory: directory, engine: engine
        )

        _ = try await provider.diarize(DiarizationRequest(
            meetingID: meetingID, recording: microphone, expectedSpeakerCount: 2
        ))
        _ = try await provider.diarize(DiarizationRequest(meetingID: meetingID, recording: system))

        let tunings = await engine.seen()
        XCTAssertEqual(tunings, [
            LocalDiarizationTuning(expectedSpeakerCount: 2, keepsShortTurns: true),
            .standard
        ])
    }
}

private actor TuningRecordingEngine: LocalDiarizationEngine {
    private var tunings: [LocalDiarizationTuning] = []

    func diarize(
        fileURL: URL,
        tuning: LocalDiarizationTuning,
        progressHandler: (@Sendable (DiarizationProgress) -> Void)?
    ) async throws -> [LocalDiarizationEngineTurn] {
        tunings.append(tuning)
        return [LocalDiarizationEngineTurn(speakerID: "A", startTime: 0, endTime: 1)]
    }

    func seen() -> [LocalDiarizationTuning] { tunings }
}
