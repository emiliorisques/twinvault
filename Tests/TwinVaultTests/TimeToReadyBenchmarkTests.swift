import AVFoundation
import Foundation
import XCTest
@testable import TwinVault

/// Opt-in Step A benchmark: time from Stop to "ready for review" before and
/// after, on one private two-channel meeting. Normal test runs skip it.
/// Required: TWINVAULT_TTR_MIC, TWINVAULT_TTR_SYSTEM (same directory),
/// TWINVAULT_TTR_MODELS (existing local models; nothing is downloaded when
/// present), TWINVAULT_TTR_OUTPUT (JSON with aggregate timings only).
final class TimeToReadyBenchmarkTests: XCTestCase {
    func testPrivateTimeToReadyBeforeAndAfterStepA() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let micPath = environment["TWINVAULT_TTR_MIC"],
              let systemPath = environment["TWINVAULT_TTR_SYSTEM"],
              let modelsPath = environment["TWINVAULT_TTR_MODELS"],
              let outputPath = environment["TWINVAULT_TTR_OUTPUT"] else {
            throw XCTSkip("Set TWINVAULT_TTR_* to run the private time-to-ready benchmark.")
        }
        let micURL = URL(fileURLWithPath: micPath).standardizedFileURL
        let systemURL = URL(fileURLWithPath: systemPath).standardizedFileURL
        let directory = micURL.deletingLastPathComponent()
        XCTAssertEqual(directory, systemURL.deletingLastPathComponent())
        let models = URL(fileURLWithPath: modelsPath).standardizedFileURL
        let meetingID = UUID()
        let mic = AudioRecordingReference(
            meetingID: meetingID,
            relativePath: micURL.lastPathComponent,
            meetingTimelineOffset: 0
        )
        let system = AudioRecordingReference(
            meetingID: meetingID,
            relativePath: systemURL.lastPathComponent,
            channel: .systemAudio,
            meetingTimelineOffset: 0
        )

        // BEFORE: cold engines, today's sequence (Transcribe Meeting → Detect Speakers).
        let before = Stack(directory: directory, models: models)
        let beforeStart = ContinuousClock.now
        let beforeMic = try await before.routing.transcribe(request(meetingID, mic, evidence: nil))
        let beforeSystem = try await before.routing.transcribe(request(meetingID, system, evidence: nil))
        _ = try await before.alignment.analyze(microphone: mic, systemAudio: system)
        let beforeTurns = try await before.diarizer.diarize(DiarizationRequest(meetingID: meetingID, recording: system))
        let beforeSeconds = beforeStart.duration(to: .now).ttrSeconds

        // AFTER: fresh engines. Warm-up and live LID happen during the recording,
        // so they are timed separately and excluded from Stop → ready.
        let after = Stack(directory: directory, models: models)
        let warmStart = ContinuousClock.now
        let routingWarm = await after.routing.prepareLocalModels()
        let warmUpSeconds = warmStart.duration(to: .now).ttrSeconds
        let diarizerWarm = await after.diarizer.prepareLocalModels()

        let liveStart = ContinuousClock.now
        let micEvidence = try await liveEvidence(for: micURL, engine: after.whisper)
        let systemEvidence = try await liveEvidence(for: systemURL, engine: after.whisper)
        let liveSeconds = liveStart.duration(to: .now).ttrSeconds

        let afterStart = ContinuousClock.now
        let afterMic = try await after.routing.transcribe(request(meetingID, mic, evidence: micEvidence))
        let afterSystem = try await after.routing.transcribe(request(meetingID, system, evidence: systemEvidence))
        _ = try await after.alignment.analyze(microphone: mic, systemAudio: system)
        let afterTurns = try await after.diarizer.diarize(DiarizationRequest(meetingID: meetingID, recording: system))
        let afterSeconds = afterStart.duration(to: .now).ttrSeconds

        let audioSeconds = try duration(micURL) + duration(systemURL)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let result = TimeToReadyResult(
            audioSecondsBothChannels: audioSeconds,
            beforeStopToReadySeconds: beforeSeconds,
            afterStopToReadySeconds: afterSeconds,
            afterWarmUpDuringRecordingSeconds: warmUpSeconds,
            afterLiveLanguageIdentificationSeconds: liveSeconds,
            liveLanguageRealTimeFactor: liveSeconds / audioSeconds,
            warmUp: "\(routingWarm) / diarizer \(diarizerWarm)",
            microphoneLanguageEvidence: afterMic.engines.first?.parameters["languageEvidence"],
            systemLanguageEvidence: afterSystem.engines.first?.parameters["languageEvidence"],
            sameProvidersMicrophone: providers(beforeMic) == providers(afterMic),
            sameProvidersSystem: providers(beforeSystem) == providers(afterSystem),
            sameTextMicrophone: text(beforeMic) == text(afterMic),
            sameTextSystem: text(beforeSystem) == text(afterSystem),
            sameSpeakerCount: Set(beforeTurns.map(\.temporarySpeakerID)).count
                == Set(afterTurns.map(\.temporarySpeakerID)).count,
            peakResidentMegabytes: Double(usage.ru_maxrss) / 1_048_576
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(result).write(to: URL(fileURLWithPath: outputPath), options: .atomic)
    }

    private struct Stack {
        let whisper: LocalWhisperKitEngine
        let routing: RoutingSpeechToTextProvider
        let diarizer: FluidAudioDiarizationProvider
        let alignment: LocalAudioChannelAlignmentAnalyzer

        init(directory: URL, models: URL) {
            whisper = LocalWhisperKitEngine(modelsDirectory: models)
            routing = RoutingSpeechToTextProvider(
                languageIdentifier: WhisperKitAcousticLanguageIdentifier(audioDirectory: directory, engine: whisper),
                fastProvider: ParakeetSpeechToTextProvider(audioDirectory: directory, modelsDirectory: models),
                multilingualProvider: WhisperKitSpeechToTextProvider(audioDirectory: directory, engine: whisper)
            )
            diarizer = FluidAudioDiarizationProvider(audioDirectory: directory, modelsDirectory: models)
            alignment = LocalAudioChannelAlignmentAnalyzer(audioDirectory: directory)
        }
    }

    private struct TimeToReadyResult: Encodable {
        let audioSecondsBothChannels: Double
        let beforeStopToReadySeconds: Double
        let afterStopToReadySeconds: Double
        let afterWarmUpDuringRecordingSeconds: Double
        let afterLiveLanguageIdentificationSeconds: Double
        let liveLanguageRealTimeFactor: Double
        let warmUp: String
        let microphoneLanguageEvidence: String?
        let systemLanguageEvidence: String?
        let sameProvidersMicrophone: Bool
        let sameProvidersSystem: Bool
        let sameTextMicrophone: Bool
        let sameTextSystem: Bool
        let sameSpeakerCount: Bool
        let peakResidentMegabytes: Double
    }

    private func request(
        _ meetingID: UUID,
        _ recording: AudioRecordingReference,
        evidence: PrecomputedLanguageEvidence?
    ) -> TranscriptionRequest {
        TranscriptionRequest(meetingID: meetingID, recordings: [recording], precomputedLanguageEvidence: evidence)
    }

    /// Streams the file through the live session as the capture tap would,
    /// leaving the unclosed tail for the post-hoc pass exactly as at Stop.
    private func liveEvidence(for url: URL, engine: LocalWhisperKitEngine) async throws -> PrecomputedLanguageEvidence {
        let session = LiveLanguageIdentificationSession(
            engine: engine,
            timelineOffset: 0,
            inbox: LivePCMInbox(capacitySeconds: 7_200)
        )
        let file = try AVAudioFile(forReading: url)
        let converter = LivePCMConverter()
        let frames: AVAudioFrameCount = 4_096
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)!
        var streamTime: TimeInterval = 0
        var sinceProcess: TimeInterval = 0
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: min(frames, AVAudioFrameCount(file.length - file.framePosition)))
            let samples = converter.convert(buffer)
            session.inbox.push(samples, streamTime: streamTime)
            let seconds = Double(buffer.frameLength) / file.processingFormat.sampleRate
            streamTime += seconds
            sinceProcess += seconds
            if sinceProcess >= 2 {
                await session.processAvailable()
                sinceProcess = 0
            }
        }
        await session.processAvailable()
        return await session.finish()
    }

    private func duration(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }

    private func providers(_ output: TranscriptionOutput) -> [String] {
        output.segments.map { $0.providerIdentifier ?? "" }
    }

    private func text(_ output: TranscriptionOutput) -> String {
        output.segments.map(\.text).joined(separator: " ")
    }
}

private extension Duration {
    var ttrSeconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
