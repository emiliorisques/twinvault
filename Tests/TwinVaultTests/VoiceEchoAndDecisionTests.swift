import Foundation
import XCTest
@testable import TwinVault

/// Acoustic echo test (overlap in time + voice corroboration) and the
/// owner's persisted answers in «¿Quién habla?»: «No es una voz», «Ahora no»,
/// «Son distintas». Synthetic data only: embeddings on a circle, where
/// cos(a − b) is their similarity.
@MainActor
final class VoiceEchoAndDecisionTests: XCTestCase {
    private let meetingID = UUID()
    private lazy var microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)
    private lazy var system = AudioRecordingReference(
        meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio, meetingTimelineOffset: 0
    )
    private lazy var ownerVoice = MeetingVoice(sourceRecordingID: microphone.id, speakerID: "speaker-1")
    private lazy var micVoice = MeetingVoice(sourceRecordingID: microphone.id, speakerID: "speaker-2")
    private lazy var callVoice = MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-2")

    // MARK: Acoustic echo

    func testAcousticConstants() {
        XCTAssertEqual(VoiceIdentityPolicy.minimumAcousticEchoOverlapShare, 0.7)
        XCTAssertEqual(VoiceIdentityPolicy.maximumEchoLag, 1.0)
        XCTAssertEqual(VoiceIdentityPolicy.minimumEchoVoiceSimilarity, 0.6)
    }

    func testEchoWithoutTextMatchIsFoundByOverlapAndVoiceCorroboration() {
        // No transcript at all: the echo was too quiet to be transcribed.
        let meeting = makeMeeting()
        let embeddings = callEmbeddings + [
            embedding(microphone, "speaker-1", angle: 300),
            embedding(microphone, "speaker-2", angle: 130)   // cos 10° = 0.98 to the call's speaker-2
        ]
        XCTAssertTrue(VoiceNaming.textEchoPairs(in: meeting).isEmpty)
        XCTAssertEqual(VoiceNaming.acousticEchoPairs(in: meeting, embeddings: embeddings), [micVoice: callVoice])
        XCTAssertEqual(VoiceNaming.echoPairs(in: meeting, embeddings: embeddings), [micVoice: callVoice])

        let items = VoiceNaming.items(
            for: meeting, persons: [], embeddings: embeddings, voiceprints: [], previouslyAssignedPersonIDs: []
        )
        XCTAssertFalse(items.contains { $0.voice == micVoice }, "not asked as a new room person")
        XCTAssertEqual(items.first { $0.voice == callVoice }?.echoOf, micVoice, "grouped with its call voice")
        XCTAssertTrue(items.contains { $0.voice == ownerVoice }, "the owner's own voice is still asked")
    }

    func testEchoIsFoundWithAReliableChannelDelay() {
        // A short call utterance (10–13 s) reaches the microphone file 3 s
        // later. Unaligned it barely coincides (0.8 s of 2.8 s); with the
        // measured alignment it does fully.
        var meeting = Meeting(
            id: meetingID, title: "Eco", audioRecordings: [microphone, system],
            diarizationTurns: [
                turn(microphone, "speaker-1", 0, 8), turn(microphone, "speaker-2", 13.2, 16),
                turn(system, "speaker-1", 30, 34), turn(system, "speaker-2", 10, 13)
            ],
            status: .completed
        )
        let embeddings = callEmbeddings + [embedding(microphone, "speaker-2", angle: 130)]
        XCTAssertTrue(VoiceNaming.acousticEchoPairs(in: meeting, embeddings: embeddings).isEmpty)
        meeting.channelAlignmentEstimate = ChannelAlignmentEstimate(
            microphoneDelayAtStart: 3, driftSecondsPerHour: 0, confidence: 0.9,
            anchors: [ChannelAlignmentAnchor(meetingTime: 10, microphoneDelay: 3, correlation: 0.9)]
        )
        XCTAssertEqual(VoiceNaming.acousticEchoPairs(in: meeting, embeddings: embeddings), [micVoice: callVoice])
    }

    func testRoomPersonTalkingOverTheCallIsNotAnEchoWithoutCorroboration() {
        let meeting = makeMeeting()
        // Same timing as the echo above, but the voice sounds like nobody on
        // the call (cos 60° = 0.5 to the closest call voice).
        let embeddings = callEmbeddings + [
            embedding(microphone, "speaker-1", angle: 300),
            embedding(microphone, "speaker-2", angle: 180)
        ]
        XCTAssertTrue(VoiceNaming.echoPairs(in: meeting, embeddings: embeddings).isEmpty)
        let items = VoiceNaming.items(
            for: meeting, persons: [], embeddings: embeddings, voiceprints: [], previouslyAssignedPersonIDs: []
        )
        XCTAssertTrue(items.contains { $0.voice == micVoice }, "a real room person is asked about")
        XCTAssertNil(items.first { $0.voice == callVoice }?.echoOf)

        // Without an embedding there is no corroboration either.
        XCTAssertTrue(VoiceNaming.echoPairs(in: meeting, embeddings: callEmbeddings).isEmpty)
    }

    func testSimilarVoiceThatMostlyTalksWhileTheCallIsSilentIsNotAnEcho() {
        // Sounds like the call's speaker-2 (cos 10°) but speaks mostly when
        // the call is silent: overlap 3 s of 10 s, below 0.7.
        let meeting = makeMeeting(micEcho: (26, 36))
        let embeddings = callEmbeddings + [embedding(microphone, "speaker-2", angle: 130)]
        XCTAssertTrue(VoiceNaming.acousticEchoPairs(in: meeting, embeddings: embeddings).isEmpty)
    }

    func testANamedRoomVoiceIsNotTakenAsAnEchoOfAnotherPerson() {
        var meeting = makeMeeting()
        let laura = Person(displayName: "Laura")
        let participant = MeetingParticipant(meetingID: meetingID, personID: laura.id)
        meeting.participants = [participant]
        meeting.speakerPersonAssignments = [MeetingSpeakerPersonAssignment(
            meetingID: meetingID, meetingParticipantID: participant.id,
            sourceRecordingID: microphone.id, canonicalTemporarySpeakerID: "speaker-2"
        )]
        let embeddings = callEmbeddings + [embedding(microphone, "speaker-2", angle: 130)]
        XCTAssertTrue(VoiceNaming.acousticEchoPairs(in: meeting, embeddings: embeddings).isEmpty)
    }

    func testTextEchoPairingIsUnchanged() {
        var meeting = makeMeeting()
        let echoMic = segment(microphone, 10.3, 19.8, "y el presupuesto lo cerramos el martes")
        let echoCall = segment(system, 10, 20, "y el presupuesto lo cerramos el martes")
        meeting.transcriptSegments = [segment(microphone, 0, 10, "yo creo que sí"), echoMic, echoCall]
        meeting.crossChannelTranscriptFindings = [CrossChannelTranscriptFinding(
            meetingID: meetingID, microphoneSegmentID: echoMic.id, systemAudioSegmentIDs: [echoCall.id],
            textSimilarity: 1, timelineOverlap: 1
        )]
        // Embeddings that corroborate nothing: the text alone pairs.
        let embeddings = callEmbeddings + [embedding(microphone, "speaker-2", angle: 180)]
        XCTAssertEqual(VoiceNaming.textEchoPairs(in: meeting), [micVoice: callVoice])
        XCTAssertEqual(VoiceNaming.echoPairs(in: meeting), [micVoice: callVoice])
        XCTAssertEqual(VoiceNaming.echoPairs(in: meeting, embeddings: embeddings), [micVoice: callVoice])
        XCTAssertTrue(VoiceNaming.acousticEchoPairs(in: meeting, embeddings: embeddings).isEmpty)

        // A stray finding on the owner's own speech still pairs nothing.
        var stray = makeMeeting()
        let flagged = segment(microphone, 0, 2, "vale de acuerdo entonces")
        let rest = segment(microphone, 2, 10, "yo lo veo bien y lo hablamos mañana con calma")
        stray.transcriptSegments = [flagged, rest, echoCall]
        stray.crossChannelTranscriptFindings = [CrossChannelTranscriptFinding(
            meetingID: meetingID, microphoneSegmentID: flagged.id, systemAudioSegmentIDs: [echoCall.id],
            textSimilarity: 0.9, timelineOverlap: 0.6
        )]
        XCTAssertTrue(VoiceNaming.echoPairs(in: stray, embeddings: embeddings).isEmpty)
    }

    func testAcousticEchoIsNamedWithItsCallVoiceAndGivesNoVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 130)
        let remote = Person(displayName: "Remota")
        try await fixture.repository.save(remote)
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        XCTAssertEqual(fixture.model.voiceNamingItems(meetingID: meetingID).first { $0.voice == callVoice }?.echoOf, micVoice)

        await fixture.model.nameVoice(meetingID: meetingID, voice: callVoice, personID: remote.id)

        let stored = try await storedMeeting(fixture.repository)
        XCTAssertEqual(VoiceNaming.assignedPersonID(of: callVoice, in: stored), remote.id)
        XCTAssertEqual(VoiceNaming.assignedPersonID(of: micVoice, in: stored), remote.id)
        let prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.map(\.sourceRecordingID), [system.id], "no voiceprint from the loudspeaker copy")
    }

    // MARK: «No es una voz»

    func testNotAVoicePersistsAcrossReloadAndCreatesNoVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        let before = try await storedMeeting(fixture.repository)
        XCTAssertTrue(fixture.model.voiceNamingItems(meetingID: meetingID).contains { $0.voice == micVoice })

        await fixture.model.markVoiceAsNotAVoice(meetingID: meetingID, voice: micVoice)
        XCTAssertNil(fixture.model.errorMessage)
        XCTAssertFalse(fixture.model.voiceNamingItems(meetingID: meetingID).contains { $0.voice == micVoice })

        // A fresh open of the same vault.
        let reopened = try SQLiteMeetingRepository(paths: VaultPaths(root: fixture.root))
        let reloaded = try await reopened.meeting(id: meetingID)
        let stored = try XCTUnwrap(reloaded)
        XCTAssertTrue(VoiceNaming.isNotAVoice(micVoice, in: stored))
        XCTAssertEqual(stored.voiceNamingDecisions.map(\.kind), [.notAVoice])
        XCTAssertTrue(stored.speakerPersonAssignments.isEmpty, "no person")
        XCTAssertTrue(stored.participants.isEmpty)
        let prints = try await reopened.voiceprints()
        XCTAssertTrue(prints.isEmpty, "no voiceprint")
        // Not a speaker: not offered, not in the summary transcript as one;
        // what the owner reviews and approves does not change.
        let model = makeAppModel(repository: reopened, audioDirectory: fixture.root.appending(path: "audio"))
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        XCTAssertFalse(model.voiceNamingItems(meetingID: meetingID).contains { $0.voice == micVoice })
        XCTAssertTrue(model.voiceNamingItems(meetingID: meetingID).contains { $0.voice == ownerVoice })
        XCTAssertTrue(VoiceNaming.splitSuggestions(for: stored, embeddings: fixture.embeddings)
            .allSatisfy { $0.sourceRecordingID != microphone.id || ($0.keep != "speaker-2" && $0.merge != "speaker-2") })
        let transcript = MeetingSummaryTranscriptBuilder.transcript(for: stored)
        XCTAssertTrue(transcript.contains("] micro: ruido de fondo"), transcript)
        XCTAssertTrue(transcript.contains("] micro-"), "the owner's voice keeps its speaker")
        XCTAssertEqual(stored.reviewableContentFingerprint, before.reviewableContentFingerprint)
        XCTAssertEqual(stored.publishablePayloadFingerprint, before.publishablePayloadFingerprint)

        // Undo: it is asked again.
        await model.clearVoiceDecisions(meetingID: meetingID, voice: micVoice)
        XCTAssertTrue(model.voiceNamingItems(meetingID: meetingID).contains { $0.voice == micVoice })
        let undone = try await storedMeeting(reopened)
        XCTAssertTrue(undone.voiceNamingDecisions.isEmpty)
    }

    func testNotAVoiceOnACallVoiceAlsoCoversItsEcho() async throws {
        let fixture = try await makeModel(micEchoAngle: 130)
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        await fixture.model.markVoiceAsNotAVoice(meetingID: meetingID, voice: callVoice)
        let stored = try await storedMeeting(fixture.repository)
        XCTAssertTrue(VoiceNaming.isNotAVoice(callVoice, in: stored))
        XCTAssertTrue(VoiceNaming.isNotAVoice(micVoice, in: stored))
        let items = fixture.model.voiceNamingItems(meetingID: meetingID)
        XCTAssertFalse(items.contains { $0.voice == callVoice || $0.voice == micVoice })
    }

    // MARK: «Ahora no» and «Son distintas»

    func testNotNowPersistsAcrossReloadAndTheVoiceCanStillBeNamed() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        await fixture.model.deferVoiceNaming(meetingID: meetingID, voice: micVoice)
        XCTAssertNil(fixture.model.errorMessage)

        let reopened = try SQLiteMeetingRepository(paths: VaultPaths(root: fixture.root))
        let reloaded = try await reopened.meeting(id: meetingID)
        let stored = try XCTUnwrap(reloaded)
        XCTAssertTrue(VoiceNaming.isDeferred(micVoice, in: stored))
        XCTAssertFalse(VoiceNaming.isNotAVoice(micVoice, in: stored), "«Ahora no» is not «No es una voz»")
        XCTAssertFalse(VoiceNaming.isDeferred(ownerVoice, in: stored), "per voice")

        // Still a voice: it can be named later, which clears «Ahora no».
        let model = makeAppModel(repository: reopened, audioDirectory: fixture.root.appending(path: "audio"))
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        XCTAssertTrue(model.voiceNamingItems(meetingID: meetingID).contains { $0.voice == micVoice })
        await model.nameVoiceAsNewPerson(meetingID: meetingID, voice: micVoice, displayName: "Laura")
        let named = try await storedMeeting(reopened)
        XCTAssertNotNil(VoiceNaming.assignedPersonID(of: micVoice, in: named))
        XCTAssertFalse(VoiceNaming.isDeferred(micVoice, in: named))
    }

    func testDistinctVoicesPersistAcrossReload() async throws {
        let fixture = try await makeModel(micEchoAngle: 180, extraCallSpeaker: true)
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        let split = try XCTUnwrap(fixture.model.voiceSplitSuggestions(meetingID: meetingID).first)
        await fixture.model.markVoicesDistinct(meetingID: meetingID, split: split)
        XCTAssertTrue(fixture.model.voiceSplitSuggestions(meetingID: meetingID).isEmpty)

        let reopened = try SQLiteMeetingRepository(paths: VaultPaths(root: fixture.root))
        let reloaded = try await reopened.meeting(id: meetingID)
        let stored = try XCTUnwrap(reloaded)
        XCTAssertTrue(VoiceNaming.splitSuggestions(for: stored, embeddings: fixture.embeddings).isEmpty)
        XCTAssertEqual(stored.voiceNamingDecisions.map(\.kind), [.distinctVoices])
    }

    func testMeetingWithoutDecisionsEncodesAsBefore() throws {
        let encoder = JSONEncoder()
        let data = try encoder.encode(makeMeeting())
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("voiceNamingDecisions"))
        let decoded = try JSONDecoder().decode(Meeting.self, from: data)
        XCTAssertTrue(decoded.voiceNamingDecisions.isEmpty)
    }

    // MARK: Helpers

    private var callEmbeddings: [MeetingVoiceEmbedding] {
        [embedding(system, "speaker-1", angle: 0), embedding(system, "speaker-2", angle: 120),
         embedding(system, "speaker-3", angle: 240)]
    }

    private func vector(_ degrees: Double) -> [Float] {
        let radians = degrees * .pi / 180
        return [Float(cos(radians)), Float(sin(radians)), 0, 0, 0, 0, 0, 0]
    }

    private func embedding(
        _ recording: AudioRecordingReference, _ speaker: String, angle: Double, duration: TimeInterval = 10
    ) -> MeetingVoiceEmbedding {
        MeetingVoiceEmbedding(
            meetingID: meetingID, sourceRecordingID: recording.id, temporarySpeakerID: speaker,
            vector: vector(angle), speechDuration: duration
        )
    }

    private func turn(_ recording: AudioRecordingReference, _ speaker: String, _ start: TimeInterval, _ end: TimeInterval) -> DiarizationTurn {
        DiarizationTurn(
            meetingID: meetingID, startTime: start, endTime: end, sourceRecordingID: recording.id,
            providerIdentifier: "test", temporarySpeakerID: speaker
        )
    }

    private func segment(_ recording: AudioRecordingReference, _ start: TimeInterval, _ end: TimeInterval, _ text: String) -> TranscriptSegment {
        TranscriptSegment(meetingID: meetingID, startTime: start, endTime: end, text: text, sourceRecordingID: recording.id)
    }

    /// Room: the owner (0–10 s, mostly while the call is silent) and a
    /// second microphone voice at `micEcho`. Call: speaker-1 (0–4 s),
    /// speaker-2 (10–20 s), speaker-3 (22–28 s).
    private func makeMeeting(micEcho: (TimeInterval, TimeInterval) = (10.3, 19.8), extraCallSpeaker: Bool = false) -> Meeting {
        var turns = [
            turn(microphone, "speaker-1", 0, 10), turn(microphone, "speaker-2", micEcho.0, micEcho.1),
            turn(system, "speaker-1", 0, 4), turn(system, "speaker-2", 10, 20), turn(system, "speaker-3", 22, 28)
        ]
        if extraCallSpeaker { turns.append(turn(system, "speaker-4", 30, 36)) }
        return Meeting(id: meetingID, title: "Eco", audioRecordings: [microphone, system], diarizationTurns: turns, status: .completed)
    }

    private struct Fixture {
        let model: AppModel
        let repository: SQLiteMeetingRepository
        let root: URL
        let embeddings: [MeetingVoiceEmbedding]
    }

    private func makeModel(micEchoAngle: Double, extraCallSpeaker: Bool = false) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "TwinVaultEcho-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let audioDirectory = root.appending(path: "audio")
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        try Data([0]).write(to: audioDirectory.appending(path: microphone.relativePath))
        try Data([0]).write(to: audioDirectory.appending(path: system.relativePath))
        var meeting = makeMeeting(extraCallSpeaker: extraCallSpeaker)
        meeting.transcriptSegments = [
            segment(microphone, 0, 10, "yo creo que sí"),
            segment(microphone, 10.3, 19.8, "ruido de fondo")
        ]
        try await repository.save(meeting)
        var call = callEmbeddings
        // speaker-4 sounds like speaker-2 (cos 15°): «¿Es la misma persona?».
        if extraCallSpeaker { call.append(embedding(system, "speaker-4", angle: 135, duration: 6)) }
        let mic = [embedding(microphone, "speaker-1", angle: 300), embedding(microphone, "speaker-2", angle: micEchoAngle)]
        try await repository.replaceMeetingVoiceEmbeddings(meetingID: meetingID, sourceRecordingID: system.id, with: call)
        try await repository.replaceMeetingVoiceEmbeddings(meetingID: meetingID, sourceRecordingID: microphone.id, with: mic)
        let model = makeAppModel(repository: repository, audioDirectory: audioDirectory)
        return Fixture(model: model, repository: repository, root: root, embeddings: call + mic)
    }

    private func makeAppModel(repository: SQLiteMeetingRepository, audioDirectory: URL) -> AppModel {
        AppModel(
            repository: repository,
            audio: EchoTestMicrophone(),
            systemAudio: EchoTestSystemAudio(),
            playback: EchoTestPlayback(),
            speechToText: EchoTestSpeech(),
            audioDirectory: audioDirectory,
            speechTurnDetector: EchoTestDetector(),
            channelAlignmentAnalyzer: EchoTestNoAlignment(),
            acousticLeakageAnalyzer: EchoTestNoLeakage(),
            diarizationProvider: EchoTestDiarizer()
        )
    }
}

private func storedMeeting(_ repository: SQLiteMeetingRepository) async throws -> Meeting {
    let meetings = try await repository.meetings()
    return try XCTUnwrap(meetings.first)
}

// MARK: - Fakes

private struct EchoTestDiarizer: DiarizationProvider {
    let identifier = "test.echo.diarizer"
    func diarize(_ request: DiarizationRequest) async throws -> [DiarizationTurn] { [] }
}

private struct EchoTestSpeech: SpeechToTextProvider {
    let identifier = "test.echo.speech"
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        TranscriptionOutput(segments: [])
    }
}

private struct EchoTestDetector: SpeechTurnDetecting {
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] { [SpeechTurn(startTime: 0, endTime: 1)] }
}

private struct EchoTestNoAlignment: AudioChannelAlignmentAnalyzing {
    func analyze(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference
    ) async throws -> ChannelAlignmentEstimate? { nil }
}

private struct EchoTestNoLeakage: AcousticPlaybackLeakageAnalyzing {
    func similarities(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference,
        microphoneSegments: [TranscriptSegment],
        alignment: ChannelAlignmentEstimate
    ) async throws -> [UUID: Double] { [:] }
}

private final class EchoTestMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { .granted }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "microphone.m4a", meetingTimelineOffset: 0)
    }
    func stop() { isRecording = false }
}

private final class EchoTestSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio)
    }
    func stopSystemAudioCapture() async throws { isCapturing = false }
}

private final class EchoTestPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}
