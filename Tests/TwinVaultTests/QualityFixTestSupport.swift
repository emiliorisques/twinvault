import Foundation
import XCTest
@testable import TwinVault

/// Fakes shared by the 11 Dec quality-fix tests (hallucination filter,
/// «Calcular huellas», outdated summary). No audio, no models.
actor QualityFixRepository: MeetingRepository, VoiceprintStore {
    private var stored: [Meeting] = []
    private var storedPersons: [Person] = []
    private var voiceStore: InMemoryVoiceprintStore!

    init(meetings: [Meeting] = [], persons: [Person] = []) {
        stored = meetings
        storedPersons = persons
        voiceStore = nil
    }

    private func store() -> InMemoryVoiceprintStore {
        if let voiceStore { return voiceStore }
        let created = InMemoryVoiceprintStore(
            meetingExists: { [weak self] id in await self?.meeting(id: id) != nil },
            sourceVoiceIsNamed: { [weak self] voiceprint in
                guard let meetingID = voiceprint.sourceMeetingID,
                      let meeting = await self?.meeting(id: meetingID) else { return false }
                return VoiceNaming.voiceprintSourceIsStillNamed(voiceprint, in: meeting)
            },
            currentGeneration: { [weak self] meetingID, recordingID in
                await self?.meeting(id: meetingID)?.diarizationGeneration(for: recordingID)
            }
        )
        voiceStore = created
        return created
    }

    func meetings() -> [Meeting] { stored }
    func meeting(id: UUID) -> Meeting? { stored.first { $0.id == id } }
    /// Like the SQLite save: a copy whose diarization generations differ
    /// from the stored ones is stale and rejected, writing nothing.
    func save(_ meeting: Meeting) throws {
        if let previous = stored.first(where: { $0.id == meeting.id }),
           previous.diarizationGenerations != meeting.diarizationGenerations {
            throw MeetingRepositoryError.staleDiarization
        }
        stored.removeAll { $0.id == meeting.id }
        stored.append(meeting)
    }
    /// Like the SQLite `acceptDiarization`: generation check, new turns, new
    /// generation and removal of the recording's older voice data in one step.
    func acceptDiarization(
        meetingID: UUID, recordingID: UUID, expectedGeneration: UUID?, newGeneration: UUID,
        _ change: @Sendable (inout Meeting) throws -> Void
    ) async throws -> Meeting {
        guard var meeting = meeting(id: meetingID) else { throw MeetingRepositoryError.meetingNotFound }
        guard meeting.diarizationGeneration(for: recordingID) == expectedGeneration else {
            throw MeetingRepositoryError.staleDiarization
        }
        try change(&meeting)
        meeting.setDiarizationGeneration(newGeneration, for: recordingID)
        stored.removeAll { $0.id == meetingID }
        stored.append(meeting)
        await store().invalidateDiarization(meetingID: meetingID, recordingID: recordingID, keeping: newGeneration)
        return meeting
    }
    func delete(id: UUID) { stored.removeAll { $0.id == id } }
    func persons() async -> [Person] { storedPersons }
    func person(id: UUID) async -> Person? { storedPersons.first { $0.id == id } }
    func save(_ person: Person) async {
        storedPersons.removeAll { $0.id == person.id }
        storedPersons.append(person)
    }
    func save(_ person: Person, and meeting: Meeting) async throws {
        try save(meeting)
        await save(person)
    }

    func voiceprints() async throws -> [Voiceprint] { await store().voiceprints() }
    func addVoiceprint(_ voiceprint: Voiceprint, cap: Int) async throws -> VoiceDataWriteResult {
        await store().addVoiceprint(voiceprint, cap: cap)
    }
    func replaceVoiceprintOfNamedVoice(_ voiceprint: Voiceprint, cap: Int) async throws -> VoiceDataWriteResult {
        await store().replaceVoiceprintOfNamedVoice(voiceprint, cap: cap)
    }
    func pruneVoiceprintsOfUnnamedVoice(
        meetingID: UUID, voice: MeetingVoice, generation: UUID?, personIDs: Set<UUID>
    ) async throws {
        await store().pruneVoiceprintsOfUnnamedVoice(
            meetingID: meetingID, voice: voice, generation: generation, personIDs: personIDs
        )
    }
    func deleteVoiceprints(personID: UUID) async throws { await store().deleteVoiceprints(personID: personID) }
    func deleteVoiceprints(meetingID: UUID, sourceRecordingID: UUID, temporarySpeakerID: String) async throws {
        await store().deleteVoiceprints(meetingID: meetingID, sourceRecordingID: sourceRecordingID, temporarySpeakerID: temporarySpeakerID)
    }
    func meetingVoiceEmbeddings(meetingID: UUID) async throws -> [MeetingVoiceEmbedding] {
        await store().meetingVoiceEmbeddings(meetingID: meetingID)
    }
    func replaceMeetingVoiceEmbeddings(
        meetingID: UUID, sourceRecordingID: UUID, with embeddings: [MeetingVoiceEmbedding]
    ) async throws -> VoiceDataWriteResult {
        await store().replaceMeetingVoiceEmbeddings(meetingID: meetingID, sourceRecordingID: sourceRecordingID, with: embeddings)
    }
    func replaceMeetingVoiceEmbeddings(
        meetingID: UUID, sourceRecordingID: UUID, generation: UUID?, with embeddings: [MeetingVoiceEmbedding]
    ) async throws -> VoiceDataWriteResult {
        await store().replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: sourceRecordingID, generation: generation, with: embeddings
        )
    }
}

@MainActor
final class QualityFixMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { permission }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        isRecording = true
        return AudioRecordingReference(meetingID: meetingID, relativePath: "microphone.m4a", meetingTimelineOffset: 0)
    }
    func stop() { isRecording = false }
}

@MainActor
final class QualityFixSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .denied }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        throw CancellationError()
    }
    func stopSystemAudioCapture() async throws { isCapturing = false }
}

@MainActor
final class QualityFixPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() { isPlaying = false }
}

/// Returns fixed segments and speech activity for any recording.
struct QualityFixSpeechProvider: SpeechToTextProvider {
    let identifier = "test.quality-speech"
    let segments: [(TimeInterval, TimeInterval, String)]
    let speechActivity: [SpeechTurn]?

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(
            segments: segments.map {
                TranscriptSegment(meetingID: request.meetingID, startTime: $0.0, endTime: $0.1, text: $0.2,
                                  sourceRecordingID: recording.id, providerIdentifier: identifier)
            },
            speechActivity: speechActivity
        )
    }
}

@MainActor
func makeQualityFixModel(
    repository: QualityFixRepository,
    speech: any SpeechToTextProvider = QualityFixSpeechProvider(segments: [(1, 2, "hola")], speechActivity: nil),
    diarizationProvider: (any DiarizationProvider)? = nil
) -> AppModel {
    AppModel(
        repository: repository,
        audio: QualityFixMicrophone(),
        systemAudio: QualityFixSystemAudio(),
        playback: QualityFixPlayback(),
        speechToText: speech,
        audioDirectory: FileManager.default.temporaryDirectory.appending(path: "TwinVaultQualityFix-\(UUID().uuidString)"),
        diarizationProvider: diarizationProvider
    )
}
