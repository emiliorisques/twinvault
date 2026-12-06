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

    /// Codex r4: with 7 speakers the old greedy mapping took A→X (9 s) and
    /// left 16 s of confusion; the optimum is A→Y, B→X with 9 s.
    func testOutOfRangeSpeakerCountsLetTheModelDecide() {
        let recording = AudioRecordingReference(meetingID: UUID(), relativePath: "m.m4a")
        XCTAssertNil(DiarizationRequest(meetingID: UUID(), recording: recording, expectedSpeakerCount: 0).expectedSpeakerCount)
        XCTAssertNil(DiarizationRequest(meetingID: UUID(), recording: recording, expectedSpeakerCount: 99).expectedSpeakerCount)
        XCTAssertEqual(DiarizationRequest(meetingID: UUID(), recording: recording, expectedSpeakerCount: 3).expectedSpeakerCount, 3)
    }

    func testSevenSpeakersUseTheOptimalMapping() {
        var reference = [
            ReferenceSpeakerTurn(start: 0, end: 9, speaker: "A"),
            ReferenceSpeakerTurn(start: 9, end: 17, speaker: "A"),
            ReferenceSpeakerTurn(start: 17, end: 25, speaker: "B")
        ]
        var hypothesis: [(start: TimeInterval, end: TimeInterval, speaker: String)] = [
            (0, 9, "X"), (9, 17, "Y"), (17, 25, "X")
        ]
        for (index, name) in ["C", "D", "E", "F", "G"].enumerated() {
            let start = 25 + Double(index)
            reference.append(ReferenceSpeakerTurn(start: start, end: start + 1, speaker: name))
            hypothesis.append((start, start + 1, "h\(name)"))
        }
        let result = DiarizationEvaluation.evaluate(hypothesis: hypothesis, reference: reference)
        XCTAssertEqual(result.referenceSpeakerCount, 7)
        XCTAssertEqual(result.speakerConfusion, 9, accuracy: 0.05)
        XCTAssertEqual(result.mapping["A"], "Y")
        XCTAssertEqual(result.mapping["B"], "X")
        XCTAssertEqual(result.mapping["G"], "hG")
    }

    func testAssignmentMatchesExhaustiveSearchOnRandomMatrices() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let refs = (0..<Int.random(in: 1...5, using: &generator)).map { "r\($0)" }
            let hyps = (0..<Int.random(in: 1...5, using: &generator)).map { "h\($0)" }
            var overlap: [String: [String: Int]] = [:]
            for r in refs { for h in hyps { overlap[r, default: [:]][h] = Int.random(in: 0...20, using: &generator) } }
            func score(_ m: [String: String]) -> Int { m.reduce(0) { $0 + (overlap[$1.key]?[$1.value] ?? 0) } }
            var best = 0
            func search(_ i: Int, _ used: Set<String>, _ total: Int) {
                if i == refs.count { best = max(best, total); return }
                search(i + 1, used, total)
                for h in hyps where !used.contains(h) { search(i + 1, used.union([h]), total + overlap[refs[i]]![h]!) }
            }
            search(0, [], 0)
            let mapping = DiarizationEvaluation.bestMapping(references: refs, hypotheses: hyps, overlap: overlap)
            XCTAssertEqual(score(mapping), best)
            XCTAssertEqual(Set(mapping.values).count, mapping.count, "one-to-one")
        }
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
