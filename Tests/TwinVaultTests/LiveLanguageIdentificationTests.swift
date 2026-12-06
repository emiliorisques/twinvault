import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import TwinVault

/// Step A live language identification. Synthetic PCM and fake engines only.
final class LiveLanguageIdentificationTests: XCTestCase {
    // MARK: Reuse planner

    func testCoveredWindowsReuseLiveObservationsAndOthersRemain() {
        let windows = [turn(0, 10), turn(12, 20), turn(30, 40)]
        let evidence = PrecomputedLanguageEvidence(
            observations: [observation(0, 10, "es"), observation(12, 15, "ca")],
            analyzedIntervals: [turn(0, 10), turn(12, 15)],
            droppedSampleRatio: 0,
            isComplete: true
        )
        let plan = LanguageEvidenceReusePlanner.plan(windows: windows, evidence: evidence)
        XCTAssertEqual(plan.reusedWindowCount, 1)
        XCTAssertEqual(plan.reusedObservations, [observation(0, 10, "es")])
        XCTAssertEqual(plan.remainingWindows, [turn(12, 20), turn(30, 40)])
    }

    func testUnreliableEvidenceIsDiscardedEntirely() {
        let windows = [turn(0, 10)]
        let full = [observation(0, 10, "es")]
        for evidence in [
            PrecomputedLanguageEvidence(observations: full, analyzedIntervals: [turn(0, 10)], droppedSampleRatio: 0.05, isComplete: true),
            PrecomputedLanguageEvidence(observations: full, analyzedIntervals: [turn(0, 10)], droppedSampleRatio: 0, isComplete: false)
        ] {
            let plan = LanguageEvidenceReusePlanner.plan(windows: windows, evidence: evidence)
            XCTAssertEqual(plan.reusedWindowCount, 0)
            XCTAssertEqual(plan.remainingWindows, windows)
        }
        XCTAssertEqual(LanguageEvidenceReusePlanner.plan(windows: windows, evidence: nil).remainingWindows, windows)
    }

    func testIdentifierOnlyAnalysesRemainingWindowsAndReportsSource() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "TwinVaultLiveLID-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data([0]).write(to: directory.appending(path: "a.m4a"))
        let engine = CountingWindowEngine()
        let identifier = WhisperKitAcousticLanguageIdentifier(
            audioDirectory: directory,
            engine: engine,
            turnDetector: FixedTurns(turns: [turn(0, 10), turn(12, 20)])
        )
        let recording = AudioRecordingReference(meetingID: UUID(), relativePath: "a.m4a")

        let mixed = try await identifier.identifyLanguages(
            in: recording,
            reusing: PrecomputedLanguageEvidence(
                observations: [observation(0, 10, "ca")],
                analyzedIntervals: [turn(0, 10)],
                droppedSampleRatio: 0,
                isComplete: true
            ),
            progressHandler: nil
        )
        XCTAssertEqual(mixed.source, .mixed)
        XCTAssertEqual(mixed.reusedWindowCount, 1)
        XCTAssertEqual(mixed.observations.map(\.languageCode), ["ca", "es"])
        let analysed = await engine.windows
        XCTAssertEqual(analysed, [[turn(12, 20)]])

        let none = try await identifier.identifyLanguages(in: recording, reusing: nil, progressHandler: nil)
        XCTAssertEqual(none.source, .postHoc)
    }

    func testRouterRecordsLanguageEvidenceProvenanceWithoutChangingDecision() async throws {
        let recording = AudioRecordingReference(meetingID: UUID(), relativePath: "a.m4a")
        let router = RoutingSpeechToTextProvider(
            languageIdentifier: FixedIdentification(result: LanguageIdentificationResult(
                observations: [observation(0, 10, "es", confidence: 0.95)],
                source: .live,
                reusedWindowCount: 1,
                totalWindowCount: 1
            )),
            fastProvider: NamedProvider(identifier: "fast"),
            multilingualProvider: NamedProvider(identifier: "multi")
        )
        let output = try await router.transcribe(TranscriptionRequest(
            meetingID: recording.meetingID,
            recordings: [recording],
            precomputedLanguageEvidence: PrecomputedLanguageEvidence(
                observations: [],
                analyzedIntervals: [],
                droppedSampleRatio: 0.001,
                isComplete: true
            )
        ))
        let engine = try XCTUnwrap(output.engines.first)
        XCTAssertEqual(engine.providerIdentifier, "fast")
        XCTAssertEqual(engine.parameters["languageEvidence"], "live")
        XCTAssertEqual(engine.parameters["languageWindowsReused"], "1/1")
        XCTAssertEqual(engine.parameters["liveLanguageEvidenceReliable"], "true")
    }

    // MARK: Live session

    func testLiveSessionFindsSpeechWindowsAndAppliesTimelineOffset() async {
        let engine = FixedSampleEngine(language: "es")
        let session = LiveLanguageIdentificationSession(engine: engine, timelineOffset: 0.5)
        let audio = synthetic([(3, false), (4, true), (2, false), (4, true), (2, false)])
        push(audio, to: session.inbox, chunk: 4_096)

        await session.processAvailable()
        let evidence = await session.finish()

        XCTAssertTrue(evidence.isReliable)
        XCTAssertEqual(evidence.observations.map(\.languageCode), ["es", "es"])
        XCTAssertEqual(evidence.observations.count, 2)
        XCTAssertEqual(evidence.observations[0].startTime, 3.5 - 0.15, accuracy: 0.11)
        XCTAssertEqual(evidence.observations[0].endTime, 7.5 + 0.15, accuracy: 0.11)
        XCTAssertEqual(evidence.observations[1].startTime, 9.5 - 0.15, accuracy: 0.11)
        let calls = await engine.callCount
        XCTAssertEqual(calls, 2)
    }

    func testLiveWindowsMatchFileDetectorWindowsOnSameAudio() async throws {
        let audio = synthetic([(2, false), (5, true), (1.5, false), (3, true), (4, false), (25, true), (2, false)])
        let url = FileManager.default.temporaryDirectory.appending(path: "TwinVaultParity-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try write(audio, to: url)
        let fileWindows = LanguageAnalysisWindowPlanner.windows(
            for: try LocalEnergySpeechTurnDetector().detectTurns(in: url)
        )

        let session = LiveLanguageIdentificationSession(engine: FixedSampleEngine(language: "en"), timelineOffset: 0)
        push(audio, to: session.inbox, chunk: 1_600)
        await session.processAvailable(final: true)
        let evidence = await session.finish()

        let plan = LanguageEvidenceReusePlanner.plan(windows: fileWindows, evidence: evidence)
        XCTAssertFalse(fileWindows.isEmpty)
        XCTAssertEqual(plan.remainingWindows, [], "every file window should be covered live: \(fileWindows) vs \(evidence.analyzedIntervals)")
    }

    func testEngineFailureOrUnmappedClockMakesEvidenceUnreliable() async {
        let audio = synthetic([(1, false), (3, true), (2, false)])
        let failing = LiveLanguageIdentificationSession(engine: FailingSampleEngine(), timelineOffset: 0)
        push(audio, to: failing.inbox, chunk: 4_096)
        await failing.processAvailable()
        let failedEvidence = await failing.finish()
        XCTAssertFalse(failedEvidence.isReliable)

        let unmapped = LiveLanguageIdentificationSession(engine: FixedSampleEngine(language: "es"))
        push(audio, to: unmapped.inbox, chunk: 4_096)
        await unmapped.processAvailable()
        let unmappedEvidence = await unmapped.finish()
        XCTAssertFalse(unmappedEvidence.isReliable)
    }

    func testFullInboxDropsInsteadOfBlockingAndIsReported() {
        let inbox = LivePCMInbox(capacitySeconds: 1)
        inbox.push([Float](repeating: 0, count: 16_000), streamTime: 0)
        inbox.push([Float](repeating: 0, count: 16_000), streamTime: 1)
        XCTAssertEqual(inbox.droppedSampleRatio, 0.5, accuracy: 0.0001)
    }

    func testStreamGapIsPaddedSoTimesStayOnTheFileTimeline() async {
        let engine = FixedSampleEngine(language: "es")
        let session = LiveLanguageIdentificationSession(engine: engine, timelineOffset: 0)
        let speech = synthetic([(3, true), (2, false)])
        // First buffers before the sink attached are missing: audio starts at t = 10 s.
        session.inbox.push(synthetic([(1, false)]), streamTime: 0)
        session.inbox.push(speech, streamTime: 10)
        await session.processAvailable(final: true)
        let evidence = await session.finish()
        XCTAssertEqual(evidence.observations.first?.startTime ?? 0, 10 - 0.15, accuracy: 0.11)
    }

    // MARK: Helpers

    private func turn(_ start: TimeInterval, _ end: TimeInterval) -> SpeechTurn {
        SpeechTurn(startTime: start, endTime: end)
    }

    private func observation(
        _ start: TimeInterval,
        _ end: TimeInterval,
        _ code: String,
        confidence: Double = 0.9
    ) -> AcousticLanguageObservation {
        AcousticLanguageObservation(startTime: start, endTime: end, languageCode: code, confidence: confidence)
    }

    /// Low noise floor with louder tone segments standing in for speech.
    private func synthetic(_ parts: [(seconds: Double, speech: Bool)]) -> [Float] {
        var samples: [Float] = []
        var phase: Float = 0
        var seed: UInt32 = 1
        for part in parts {
            for _ in 0..<Int(part.seconds * 16_000) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let noise = (Float(seed % 1_000) / 1_000 - 0.5) * 0.0004
                if part.speech {
                    phase += 2 * .pi * 220 / 16_000
                    samples.append(0.2 * sin(phase) + noise)
                } else {
                    samples.append(noise)
                }
            }
        }
        return samples
    }

    private func push(_ audio: [Float], to inbox: LivePCMInbox, chunk: Int) {
        var index = 0
        while index < audio.count {
            let end = min(audio.count, index + chunk)
            inbox.push(Array(audio[index..<end]), streamTime: Double(index) / 16_000)
            index = end
        }
    }

    private func write(_ samples: [Float], to url: URL) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { pointer in
            buffer.floatChannelData![0].update(from: pointer.baseAddress!, count: samples.count)
        }
        try file.write(from: buffer)
    }
}

private actor FixedSampleEngine: SampleLanguageIdentifying {
    let language: String
    var callCount = 0
    init(language: String) { self.language = language }
    func identifyLanguage(samples16kHz: [Float]) async throws -> (languageCode: String, confidence: Double) {
        callCount += 1
        return (language, 0.9)
    }
}

private struct FailingSampleEngine: SampleLanguageIdentifying {
    func identifyLanguage(samples16kHz: [Float]) async throws -> (languageCode: String, confidence: Double) {
        throw LiveLanguageIdentificationError.modelNotReady
    }
}

private actor CountingWindowEngine: WhisperLanguageIdentifyingEngine {
    var windows: [[SpeechTurn]] = []
    func identifyLanguages(
        audioPath: String,
        windows: [SpeechTurn],
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] {
        self.windows.append(windows)
        return windows.map {
            AcousticLanguageObservation(startTime: $0.startTime, endTime: $0.endTime, languageCode: "es", confidence: 0.9)
        }
    }
}

private struct FixedTurns: SpeechTurnDetecting {
    let turns: [SpeechTurn]
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] { turns }
}

private struct FixedIdentification: AcousticLanguageIdentifying {
    let identifier = "test.fixed"
    let result: LanguageIdentificationResult
    func identifyLanguages(
        in recording: AudioRecordingReference,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] { result.observations }
    func identifyLanguages(
        in recording: AudioRecordingReference,
        reusing evidence: PrecomputedLanguageEvidence?,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> LanguageIdentificationResult { result }
}

private struct NamedProvider: SpeechToTextProvider {
    let identifier: String
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: [TranscriptSegment(
            meetingID: request.meetingID,
            startTime: 1,
            endTime: 2,
            text: "hola",
            sourceRecordingID: recording.id,
            providerIdentifier: identifier,
            localeIdentifier: nil
        )])
    }
}

/// Regression for the 6 Dec crash: the microphone tap callback ran with
/// main-actor isolation and trapped on AVAudioEngine's real-time thread.
/// These tests call the exact block `start` installs (and the exact sink the
/// service installs for system audio) from a background queue. Buffers are
/// created on that queue, so nothing non-Sendable crosses threads.
@MainActor
final class LiveMicrophoneTapIsolationTests: XCTestCase {
    func testBlockInstalledByStartRunsOffTheMainThreadAndFeedsTheInbox() async throws {
        let installer = FakeTapInstaller()
        let tap = LiveMicrophoneAnalysisTap(installer: installer)
        let inbox = LivePCMInbox()
        let firstBuffer = expectation(description: "first buffer reported")
        try tap.start(inbox: inbox) { _ in firstBuffer.fulfill() }
        XCTAssertTrue(installer.started)
        let block = try XCTUnwrap(installer.block)

        let finished = expectation(description: "audio-thread calls finished")
        DispatchQueue(label: "test.audio-realtime", qos: .userInteractive).async {
            XCTAssertFalse(Thread.isMainThread)
            let buffer = makeSilentPCMBuffer(frames: 4_800)
            block(buffer, AVAudioTime(sampleTime: 0, atRate: 48_000))
            block(buffer, AVAudioTime(sampleTime: 4_800, atRate: 48_000))
            finished.fulfill()
        }
        await fulfillment(of: [firstBuffer, finished], timeout: 5)
        let chunks = inbox.drain()
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks.first?.streamTime ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(chunks.last?.streamTime ?? -1, 0.1, accuracy: 0.0001)
        XCTAssertGreaterThan(chunks.first?.samples.count ?? 0, 0)

        tap.stop()
        XCTAssertTrue(installer.stopped)
    }

    func testServiceStartWiresBothChannelsToBackgroundSafeCallbacks() async throws {
        let installer = FakeTapInstaller()
        let tee = FakeAnalysisTee()
        let service = LocalLiveLanguageAnalysisService(
            engine: SilentSampleEngine(), systemAudio: tee, makeMicrophoneTapInstaller: { installer }
        )
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "m.m4a")
        let system = AudioRecordingReference(meetingID: meetingID, relativePath: "s.m4a", channel: .systemAudio)

        service.start(microphone: microphone, systemAudio: system)
        let block = try XCTUnwrap(installer.block)
        let sink = try XCTUnwrap(tee.sink)

        let finished = expectation(description: "capture-thread calls finished")
        DispatchQueue(label: "test.capture", qos: .userInteractive).async {
            XCTAssertFalse(Thread.isMainThread)
            block(makeSilentPCMBuffer(frames: 4_800), AVAudioTime(sampleTime: 0, atRate: 48_000))
            if let sampleBuffer = makeSilentSampleBuffer(frames: 4_800) {
                sink(sampleBuffer, 0.5)
            } else {
                XCTFail("could not build a test sample buffer")
            }
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)

        XCTAssertGreaterThan(service.liveInbox(for: microphone.id)?.receivedSampleCount ?? 0, 0)
        XCTAssertGreaterThan(service.liveInbox(for: system.id)?.receivedSampleCount ?? 0, 0)
        let evidence = await service.finish()
        XCTAssertEqual(Set(evidence.keys), [microphone.id, system.id])
        XCTAssertTrue(installer.stopped)
        XCTAssertTrue(tee.cleared)
    }
}

@MainActor
private final class FakeTapInstaller: AudioTapInstalling {
    let inputFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private(set) var block: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
    private(set) var started = false
    private(set) var stopped = false

    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) {
        self.block = block
    }

    func start() throws { started = true }
    func stop() { stopped = true }
}

@MainActor
private final class FakeAnalysisTee: SystemAudioAnalysisTeeing {
    private(set) var sink: (@Sendable (CMSampleBuffer, TimeInterval) -> Void)?
    private(set) var cleared = false

    func setAnalysisSink(_ sink: (@Sendable (CMSampleBuffer, TimeInterval) -> Void)?) {
        if sink == nil, self.sink != nil { cleared = true }
        self.sink = sink
    }
}

private struct SilentSampleEngine: SampleLanguageIdentifying {
    func identifyLanguage(samples16kHz: [Float]) async throws -> (languageCode: String, confidence: Double) {
        ("es", 0.9)
    }
}

/// Silent 48 kHz mono PCM, built on the calling thread.
private func makeSilentPCMBuffer(frames: AVAudioFrameCount) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    return buffer
}

/// The same audio as a `CMSampleBuffer`, like ScreenCaptureKit delivers.
private func makeSilentSampleBuffer(frames: AVAudioFrameCount) -> CMSampleBuffer? {
    let pcm = makeSilentPCMBuffer(frames: frames)
    var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 48_000),
        presentationTimeStamp: .zero,
        decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    guard CMSampleBufferCreate(
        allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
        makeDataReadyCallback: nil, refcon: nil, formatDescription: pcm.format.formatDescription,
        sampleCount: CMItemCount(frames), sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuffer
    ) == noErr, let sampleBuffer else { return nil }
    guard CMSampleBufferSetDataBufferFromAudioBufferList(
        sampleBuffer, blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList
    ) == noErr else { return nil }
    return sampleBuffer
}
