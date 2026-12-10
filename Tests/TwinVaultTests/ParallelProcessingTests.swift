import Foundation
import XCTest
@testable import TwinVault

/// Phase 5 (10 Dec): the post-Stop chain runs transcription and
/// diarization side by side. Fake engines that sleep a fixed time; no models,
/// no private audio.
@MainActor
final class ParallelProcessingTests: XCTestCase {
    // MARK: Limiter

    func testConstants() {
        XCTAssertEqual(AutomaticProcessingConcurrency.maximumConcurrentHeavyJobs, 2)
        XCTAssertEqual(AutomaticProcessingConcurrency.speechEngineCapacity, 1)
        XCTAssertEqual(AutomaticProcessingConcurrency.diarizerCapacity, 1)
    }

    func testLimiterRespectsTheCapAndLaneOrder() async throws {
        let laneA = ProcessingLane("a"), laneB = ProcessingLane("b"), laneC = ProcessingLane("c")
        let limiter = HeavyJobLimiter(limit: 2, laneCapacities: [laneA: 1, laneB: 1, laneC: 1])
        let lanes = [laneA, laneA, laneB, laneC]
        for (priority, lane) in lanes.enumerated() { await limiter.register(priority, lane: lane) }
        let probe = ParallelProbe()
        await withTaskGroup(of: Void.self) { group in
            // Reverse arrival order: the lane order must still hold.
            for priority in lanes.indices.reversed() {
                group.addTask {
                    try? await limiter.acquire(priority)
                    await probe.begin(lanes[priority].name)
                    try? await Task.sleep(for: .milliseconds(40))
                    await probe.end(lanes[priority].name)
                    await limiter.release(priority)
                }
            }
        }
        let maximum = await limiter.maximumInFlight
        let order = await limiter.startOrder
        let maximumTotal = await probe.maximumTotal
        let maximumA = await probe.maximum(for: "a")
        XCTAssertEqual(maximum, 2)
        XCTAssertEqual(maximumTotal, 2)
        XCTAssertEqual(maximumA, 1)
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: 0)), try XCTUnwrap(order.firstIndex(of: 1)))
        XCTAssertEqual(Set(order), [0, 1, 2, 3])
    }

    func testLimiterBenchmarkSerialIsTheSumParallelIsTheMaximum() async {
        let lanes = [ProcessingLane("speech"), ProcessingLane("diarizer"), ProcessingLane("analysis")]
        let job: Duration = .milliseconds(150)
        func measure(limit: Int) async -> TimeInterval {
            let limiter = HeavyJobLimiter(limit: limit)
            for (priority, lane) in lanes.enumerated() { await limiter.register(priority, lane: lane) }
            let start = Date()
            await withTaskGroup(of: Void.self) { group in
                for priority in lanes.indices {
                    group.addTask {
                        try? await limiter.acquire(priority)
                        try? await Task.sleep(for: job)
                        await limiter.release(priority)
                    }
                }
            }
            return Date().timeIntervalSince(start)
        }
        let serial = await measure(limit: 1)
        let parallel = await measure(limit: 3)
        print("Benchmark (limiter, 3 × 0.15 s): serial \(serial) s, parallel \(parallel) s")
        XCTAssertGreaterThanOrEqual(serial, 0.45)
        XCTAssertLessThan(serial, 0.45 + 0.25)
        XCTAssertGreaterThanOrEqual(parallel, 0.15)
        XCTAssertLessThan(parallel, 0.15 + 0.15)
    }

    func testCancelledWaiterIsWithdrawnAndTheLaneMovesOn() async throws {
        let lane = ProcessingLane("speech")
        let limiter = HeavyJobLimiter(limit: 2, laneCapacities: [lane: 1])
        for priority in 0..<3 { await limiter.register(priority, lane: lane) }
        try await limiter.acquire(0)
        let waiting = Task { try await limiter.acquire(1) }
        try await Task.sleep(for: .milliseconds(30))
        waiting.cancel()
        do {
            try await waiting.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        await limiter.release(0)
        try await limiter.acquire(2)
        let order = await limiter.startOrder
        XCTAssertEqual(order, [0, 2])
    }

    // MARK: Chain

    func testChainBenchmarkAndConcurrencyCap() async throws {
        let probe = ParallelProbe()
        let job: Duration = .milliseconds(200)
        let speech = ParallelSpeech(probe: probe, delays: ["mic.m4a": job, "system.m4a": job])
        let diarizer = ParallelDiarizer(probe: probe, delays: [.microphone: job, .systemAudio: job])
        let (model, repository, meetingID) = try await makeChain(speech: speech, diarizer: diarizer)

        let start = Date()
        await model.runAutomaticProcessing(meetingID: meetingID)
        let elapsed = Date().timeIntervalSince(start)

        // Serial: 4 × 0.2 = 0.8 s. Now: the speech engine takes the two
        // channels in turn (0.4 s) while the diarizer does the call and then
        // the microphone (0.2 + 0.2 s, the second after the microphone text).
        print("Benchmark (chain, 4 jobs × 0.2 s): serial sum 0.8 s, parallel \(elapsed) s")
        XCTAssertGreaterThanOrEqual(elapsed, 0.4)
        XCTAssertLessThan(elapsed, 0.65)
        let maximumTotal = await probe.maximumTotal
        let maximumSpeech = await probe.maximum(for: "speech")
        let maximumDiarizer = await probe.maximum(for: "diarizer")
        XCTAssertEqual(maximumTotal, AutomaticProcessingConcurrency.maximumConcurrentHeavyJobs)
        XCTAssertEqual(maximumSpeech, 1)
        XCTAssertEqual(maximumDiarizer, 1)
        let stored = try await storedMeeting(repository, meetingID)
        guard case let .readyForReview(warnings) = stored.processingState else {
            return XCTFail("Unexpected state \(String(describing: stored.processingState))")
        }
        XCTAssertTrue(warnings.isEmpty, "\(warnings)")
        XCTAssertEqual(stored.transcriptionVersions.filter { $0.status == .completed }.count, 2)
        XCTAssertEqual(Set(stored.diarizationTurns.map(\.sourceRecordingID)).count, 2)
    }

    func testMergeIsDeterministicWhateverFinishesFirst() async throws {
        let slow: Duration = .milliseconds(150), fast: Duration = .milliseconds(5)
        let first = try await mergedResult(
            speechDelays: ["mic.m4a": slow, "system.m4a": fast],
            diarizerDelays: [.microphone: fast, .systemAudio: fast]
        )
        let second = try await mergedResult(
            speechDelays: ["mic.m4a": fast, "system.m4a": slow],
            diarizerDelays: [.microphone: slow, .systemAudio: slow]
        )
        XCTAssertEqual(first, second)
        // Serial order: microphone text, call text, then the call diarization,
        // although the call diarization finished first.
        XCTAssertEqual(first.warnings, [
            "reviewIntervalsPresent@transcribingMicrophone",
            "stageFailed@transcribingSystemAudio",
            "stageFailed@diarizingSystemAudio"
        ])
        XCTAssertEqual(first.segments, ["microphone:Text from mic.m4a"])
        XCTAssertEqual(first.versions, ["microphone:completed", "systemAudio:failed"])
        XCTAssertEqual(first.turns, ["microphone"])
    }

    func testCancellationStopsEveryJob() async throws {
        let probe = ParallelProbe()
        let long: Duration = .seconds(30)
        let speech = ParallelSpeech(probe: probe, delays: ["mic.m4a": long, "system.m4a": long])
        let diarizer = ParallelDiarizer(probe: probe, delays: [.microphone: long, .systemAudio: long])
        let (model, repository, meetingID) = try await makeChain(speech: speech, diarizer: diarizer)

        let start = Date()
        model.startAutomaticProcessing(meetingID: meetingID)
        await waitUntil { await probe.inFlight == 2 }
        model.cancelAutomaticProcessing()
        await waitUntil { await MainActor.run { model.processingMeetingID == nil } }

        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        let cancelled = await probe.cancelled
        XCTAssertEqual(Set(cancelled), ["speech:mic.m4a", "diarizer:systemAudio"])
        let inFlight = await probe.inFlight
        XCTAssertEqual(inFlight, 0)
        let stored = try await storedMeeting(repository, meetingID)
        XCTAssertEqual(stored.processingState, .cancelled(stage: .transcribingMicrophone))
        XCTAssertFalse(stored.transcriptionVersions.contains { $0.status == .completed })
        XCTAssertTrue(stored.diarizationTurns.isEmpty)
        XCTAssertTrue(AppModel.isEligibleForAutomaticProcessing(stored))
        let calls = await speech.calls
        XCTAssertEqual(calls, ["mic.m4a"], "the call never started")
    }

    func testFailureInOneChannelStillFinishesTheOther() async throws {
        let probe = ParallelProbe()
        let job: Duration = .milliseconds(30)
        let speech = ParallelSpeech(
            probe: probe, delays: ["mic.m4a": job, "system.m4a": job], failing: ["mic.m4a"]
        )
        let diarizer = ParallelDiarizer(probe: probe, delays: [.microphone: job, .systemAudio: job])
        let (model, repository, meetingID) = try await makeChain(speech: speech, diarizer: diarizer)

        await model.runAutomaticProcessing(meetingID: meetingID)

        let stored = try await storedMeeting(repository, meetingID)
        guard case let .readyForReview(warnings) = stored.processingState else {
            return XCTFail("Unexpected state \(String(describing: stored.processingState))")
        }
        XCTAssertEqual(warnings.map(\.kind), [.stageFailed])
        XCTAssertEqual(warnings.first?.stage, .transcribingMicrophone)
        XCTAssertEqual(warnings.first?.message, "Engine failed.")
        let system = try XCTUnwrap(stored.audioRecordings.first { $0.channel == .systemAudio })
        XCTAssertEqual(stored.transcriptSegments.map(\.sourceRecordingID), [system.id])
        XCTAssertEqual(stored.diarizationTurns.map(\.sourceRecordingID), [system.id])
        XCTAssertNil(model.errorMessage)
    }

    func testStateProgressionFollowsTheSerialStagesAndShowsCombinedProgress() async throws {
        let probe = ParallelProbe()
        let job: Duration = .milliseconds(150)
        let speech = ParallelSpeech(probe: probe, delays: ["mic.m4a": job, "system.m4a": job])
        let diarizer = ParallelDiarizer(probe: probe, delays: [.microphone: job, .systemAudio: job])
        let (model, repository, meetingID) = try await makeChain(speech: speech, diarizer: diarizer)

        model.startAutomaticProcessing(meetingID: meetingID)
        var seen: [[MeetingProcessingStage]] = []
        for _ in 0..<2_000 where model.processingMeetingID != nil || seen.isEmpty {
            if seen.last != model.runningProcessingStages, !model.runningProcessingStages.isEmpty {
                seen.append(model.runningProcessingStages)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        await waitUntil { await MainActor.run { model.processingMeetingID == nil } }

        XCTAssertEqual(seen.first, [.transcribingMicrophone, .diarizingSystemAudio])
        XCTAssertTrue(seen.contains([.transcribingSystemAudio, .diarizingMicrophone]), "\(seen)")
        XCTAssertEqual(
            MeetingProcessingText.combinedLabel(seen.first ?? []),
            "Transcribiendo el micrófono y separando hablantes"
        )
        let states = await repository.stateLog
        let order: [MeetingProcessingStage] = [
            .transcribingMicrophone, .transcribingSystemAudio, .diarizingMicrophone, .diarizingSystemAudio
        ]
        let running = states.compactMap { state -> MeetingProcessingStage? in
            if case let .running(stage) = state { return stage }
            return nil
        }
        XCTAssertEqual(running.first, .transcribingMicrophone)
        XCTAssertEqual(running, running.sorted { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! })
        guard case .readyForReview = states.last else { return XCTFail("\(states)") }
        XCTAssertTrue(model.runningProcessingStages.isEmpty)
    }

    func testCombinedLabels() {
        XCTAssertNil(MeetingProcessingText.combinedLabel([]))
        XCTAssertEqual(MeetingProcessingText.combinedLabel([.transcribingSystemAudio]), "Transcribiendo a los demás participantes")
        XCTAssertEqual(
            MeetingProcessingText.combinedLabel([.transcribingMicrophone, .transcribingSystemAudio]),
            "Transcribiendo micrófono y llamada"
        )
        XCTAssertEqual(
            MeetingProcessingText.combinedLabel([.transcribingSystemAudio, .diarizingMicrophone]),
            "Transcribiendo la llamada y separando hablantes"
        )
        XCTAssertEqual(
            MeetingProcessingText.combinedLabel([.diarizingMicrophone, .diarizingSystemAudio]),
            "Separando hablantes del micrófono y de la llamada"
        )
    }

    // MARK: Helpers

    private struct MergedResult: Equatable {
        let warnings: [String]
        let segments: [String]
        let versions: [String]
        let turns: [String]
    }

    private func mergedResult(
        speechDelays: [String: Duration],
        diarizerDelays: [AudioRecordingReference.Channel: Duration]
    ) async throws -> MergedResult {
        let probe = ParallelProbe()
        let speech = ParallelSpeech(
            probe: probe, delays: speechDelays, failing: ["system.m4a"], reviewInterval: ["mic.m4a"]
        )
        let diarizer = ParallelDiarizer(probe: probe, delays: diarizerDelays, failing: [.systemAudio])
        let (model, repository, meetingID) = try await makeChain(speech: speech, diarizer: diarizer)
        await model.runAutomaticProcessing(meetingID: meetingID)
        let stored = try await storedMeeting(repository, meetingID)
        guard case let .readyForReview(warnings) = stored.processingState else {
            XCTFail("Unexpected state \(String(describing: stored.processingState))")
            return MergedResult(warnings: [], segments: [], versions: [], turns: [])
        }
        func channel(_ id: UUID?) -> String {
            stored.audioRecordings.first { $0.id == id }?.channel.rawValue ?? "?"
        }
        return MergedResult(
            warnings: warnings.map { "\($0.kind.rawValue)@\($0.stage?.rawValue ?? "-")" },
            segments: stored.transcriptSegments.map { "\(channel($0.sourceRecordingID)):\($0.text)" },
            versions: stored.transcriptionVersions
                .map { "\(channel($0.sourceRecordingID)):\($0.status.rawValue)" }
                .sorted(),
            turns: stored.diarizationTurns.map { channel($0.sourceRecordingID) }.sorted()
        )
    }

    private func makeChain(
        speech: ParallelSpeech,
        diarizer: ParallelDiarizer
    ) async throws -> (AppModel, ParallelRepository, UUID) {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "TwinVaultParallelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let repository = ParallelRepository()
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)
        let system = AudioRecordingReference(
            meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio, meetingTimelineOffset: 0
        )
        try Data([0]).write(to: directory.appending(path: microphone.relativePath))
        try Data([0]).write(to: directory.appending(path: system.relativePath))
        await repository.save(Meeting(
            id: meetingID,
            title: "Parallel",
            audioRecordings: [microphone, system],
            processingState: .queued,
            status: .completed
        ))
        let model = AppModel(
            repository: repository,
            audio: ParallelMicrophone(),
            systemAudio: ParallelSystemAudio(),
            playback: ParallelPlayback(),
            speechToText: speech,
            audioDirectory: directory,
            speechTurnDetector: ParallelDetector(),
            channelAlignmentAnalyzer: ParallelNoAlignment(),
            acousticLeakageAnalyzer: ParallelNoLeakage(),
            diarizationProvider: diarizer
        )
        await model.load()
        return (model, repository, meetingID)
    }

    private func storedMeeting(_ repository: ParallelRepository, _ id: UUID) async throws -> Meeting {
        let stored = await repository.meeting(id: id)
        return try XCTUnwrap(stored)
    }

    private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async {
        for _ in 0..<2_500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

// MARK: - Fakes

/// Counts the model jobs running at once, per kind and in total.
private actor ParallelProbe {
    private var running: [String: Int] = [:]
    private var maxima: [String: Int] = [:]
    private(set) var maximumTotal = 0
    private(set) var cancelled: [String] = []

    var inFlight: Int { running.values.reduce(0, +) }

    func begin(_ kind: String) {
        running[kind, default: 0] += 1
        maxima[kind] = max(maxima[kind] ?? 0, running[kind] ?? 0)
        maximumTotal = max(maximumTotal, inFlight)
    }

    func end(_ kind: String) { running[kind, default: 0] -= 1 }
    func noteCancelled(_ job: String) { cancelled.append(job) }
    func maximum(for kind: String) -> Int { maxima[kind] ?? 0 }
}

private enum ParallelError: LocalizedError {
    case failed
    var errorDescription: String? { "Engine failed." }
}

private actor ParallelSpeech: SpeechToTextProvider {
    nonisolated let identifier = "test.parallel.speech"
    private let probe: ParallelProbe
    private let delays: [String: Duration]
    private let failing: Set<String>
    private let reviewInterval: Set<String>
    private(set) var calls: [String] = []

    init(
        probe: ParallelProbe,
        delays: [String: Duration],
        failing: Set<String> = [],
        reviewInterval: Set<String> = []
    ) {
        self.probe = probe
        self.delays = delays
        self.failing = failing
        self.reviewInterval = reviewInterval
    }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let recording = try XCTUnwrap(request.recordings.first)
        let name = recording.relativePath
        calls.append(name)
        await probe.begin("speech")
        do {
            try await Task.sleep(for: delays[name] ?? .zero)
        } catch {
            await probe.noteCancelled("speech:\(name)")
            await probe.end("speech")
            throw error
        }
        await probe.end("speech")
        if failing.contains(name) { throw ParallelError.failed }
        return TranscriptionOutput(
            segments: [TranscriptSegment(
                meetingID: request.meetingID, startTime: 1, endTime: 2, text: "Text from \(name)",
                sourceRecordingID: recording.id, providerIdentifier: identifier
            )],
            reviewIntervals: reviewInterval.contains(name) ? [TranscriptReviewInterval(
                meetingID: request.meetingID, sourceRecordingID: recording.id, startTime: 10, endTime: 20
            )] : []
        )
    }
}

private actor ParallelDiarizer: DiarizationProvider {
    nonisolated let identifier = "test.parallel.diarizer"
    private let probe: ParallelProbe
    private let delays: [AudioRecordingReference.Channel: Duration]
    private let failing: Set<AudioRecordingReference.Channel>

    init(
        probe: ParallelProbe,
        delays: [AudioRecordingReference.Channel: Duration],
        failing: Set<AudioRecordingReference.Channel> = []
    ) {
        self.probe = probe
        self.delays = delays
        self.failing = failing
    }

    func diarize(_ request: DiarizationRequest) async throws -> [DiarizationTurn] {
        let channel = request.recording.channel
        await probe.begin("diarizer")
        do {
            try await Task.sleep(for: delays[channel] ?? .zero)
        } catch {
            await probe.noteCancelled("diarizer:\(channel.rawValue)")
            await probe.end("diarizer")
            throw error
        }
        await probe.end("diarizer")
        if failing.contains(channel) { throw ParallelError.failed }
        return [DiarizationTurn(
            meetingID: request.meetingID, startTime: 1, endTime: 2, sourceRecordingID: request.recording.id,
            providerIdentifier: identifier, temporarySpeakerID: "speaker-1"
        )]
    }
}

/// Logs every stored processing state change.
private actor ParallelRepository: MeetingRepository {
    private var stored: [Meeting] = []
    private(set) var stateLog: [MeetingProcessingState?] = []

    func meetings() -> [Meeting] { stored }
    func meeting(id: UUID) -> Meeting? { stored.first { $0.id == id } }
    func save(_ meeting: Meeting) {
        if stored.first(where: { $0.id == meeting.id })?.processingState != meeting.processingState {
            stateLog.append(meeting.processingState)
        }
        stored.removeAll { $0.id == meeting.id }
        stored.append(meeting)
    }
    func delete(id: UUID) { stored.removeAll { $0.id == id } }
}

private struct ParallelDetector: SpeechTurnDetecting {
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] { [SpeechTurn(startTime: 0, endTime: 1)] }
}

private struct ParallelNoAlignment: AudioChannelAlignmentAnalyzing {
    func analyze(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference
    ) async throws -> ChannelAlignmentEstimate? { nil }
}

private struct ParallelNoLeakage: AcousticPlaybackLeakageAnalyzing {
    func similarities(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference,
        microphoneSegments: [TranscriptSegment],
        alignment: ChannelAlignmentEstimate
    ) async throws -> [UUID: Double] { [:] }
}

private final class ParallelMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { .granted }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "microphone.m4a", meetingTimelineOffset: 0)
    }
    func stop() { isRecording = false }
}

private final class ParallelSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio)
    }
    func stopSystemAudioCapture() async throws { isCapturing = false }
}

private final class ParallelPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}
