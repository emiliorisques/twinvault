import Foundation
import XCTest
@testable import TwinVault

/// Step A warm-up: loads only assets already on disk and never downloads.
@MainActor
final class ModelWarmUpTests: XCTestCase {
    func testRealEnginesReportNotDownloadedForEmptyModelDirectoryWithoutNetwork() async throws {
        let empty = FileManager.default.temporaryDirectory
            .appending(path: "TwinVaultWarmUp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }

        let whisper = await LocalWhisperKitEngine(modelsDirectory: empty).prepareLocalModels()
        let parakeet = await LocalParakeetEngine(modelsDirectory: empty).prepareLocalModels()
        let diarizer = await FluidAudioOfflineDiarizationEngine(modelsDirectory: empty).prepareLocalModels()

        XCTAssertEqual(whisper, .notDownloaded)
        XCTAssertEqual(parakeet, .notDownloaded)
        XCTAssertEqual(diarizer, .notDownloaded)
        let contents = try FileManager.default.contentsOfDirectory(atPath: empty.path)
        XCTAssertTrue(contents.isEmpty, "warm-up must not create or download anything: \(contents)")
    }

    func testCombinedResultPrefersFailureThenMissing() {
        XCTAssertEqual([ModelPreparationResult.ready, .ready].combined, .ready)
        XCTAssertEqual([ModelPreparationResult.ready, .notDownloaded].combined, .notDownloaded)
        XCTAssertEqual([ModelPreparationResult.notDownloaded, .failed("x")].combined, .failed("x"))
    }

    func testRoutingProviderWarmsMultilingualBeforeFast() async {
        let order = PreparationOrder()
        let routing = RoutingSpeechToTextProvider(
            languageIdentifier: NoLanguageIdentifier(),
            fastProvider: PreparingProvider(name: "fast", order: order, result: .ready),
            multilingualProvider: PreparingProvider(name: "multilingual", order: order, result: .notDownloaded)
        )
        let result = await routing.prepareLocalModels()
        XCTAssertEqual(result, .notDownloaded)
        let calls = await order.calls
        XCTAssertEqual(calls, ["multilingual", "fast"])
    }

    func testStartingAMeetingWarmsTheDefaultProvider() async {
        let order = PreparationOrder()
        let provider = PreparingProvider(name: "default", order: order, result: .ready)
        let model = AppModel(
            repository: WarmUpRepository(),
            audio: WarmUpMicrophone(),
            systemAudio: WarmUpSystemAudio(),
            playback: WarmUpPlayback(),
            speechToText: provider,
            audioDirectory: FileManager.default.temporaryDirectory
        )
        await model.startMeeting(title: "Warm", captureSystemAudio: false)
        for _ in 0..<500 where model.modelPreparation == nil {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(model.modelPreparation, .ready)
        let calls = await order.calls
        XCTAssertEqual(calls, ["default"])
        await model.stopMeeting()
    }
}

private actor PreparationOrder {
    var calls: [String] = []
    func record(_ name: String) { calls.append(name) }
}

private struct PreparingProvider: SpeechToTextProvider, ModelPreparing {
    let name: String
    let order: PreparationOrder
    let result: ModelPreparationResult
    var identifier: String { "test.\(name)" }

    func prepareLocalModels() async -> ModelPreparationResult {
        await order.record(name)
        return result
    }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        TranscriptionOutput(segments: [])
    }
}

private struct NoLanguageIdentifier: AcousticLanguageIdentifying {
    let identifier = "test.none"
    func identifyLanguages(
        in recording: AudioRecordingReference,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] { [] }
}

private actor WarmUpRepository: MeetingRepository {
    private var stored: [Meeting] = []
    func meetings() -> [Meeting] { stored }
    func meeting(id: UUID) -> Meeting? { stored.first { $0.id == id } }
    func save(_ meeting: Meeting) {
        stored.removeAll { $0.id == meeting.id }
        stored.append(meeting)
    }
    func delete(id: UUID) { stored.removeAll { $0.id == id } }
    func persons() async -> [Person] { [] }
    func person(id: UUID) async -> Person? { nil }
    func save(_ person: Person) async {}
    func save(_ person: Person, and meeting: Meeting) async { save(meeting) }
}

@MainActor
private final class WarmUpMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { .granted }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        isRecording = true
        return AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)
    }
    func stop() { isRecording = false }
}

@MainActor
private final class WarmUpSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        throw CancellationError()
    }
    func stopSystemAudioCapture() async throws {}
}

@MainActor
private final class WarmUpPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}
