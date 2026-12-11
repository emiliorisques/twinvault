import Foundation
import XCTest
@testable import TwinVault

/// Fix 3 (11 Dec): «Calcular huellas» computes voice embeddings from the
/// existing turns of a meeting diarized before embeddings existed, without
/// touching turns, names, assignments or decisions, then keeps voiceprints
/// of the named voices through the guarded path.
@MainActor
final class ComputeVoiceprintsTests: XCTestCase {
    private let meetingID = UUID()
    private lazy var mic = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", channel: .microphone, meetingTimelineOffset: 0)
    private lazy var call = AudioRecordingReference(meetingID: meetingID, relativePath: "call.m4a", channel: .systemAudio, meetingTimelineOffset: 0)
    private let ana = Person(displayName: "Ana")
    private let bob = Person(displayName: "Bob")
    private let emilio = Person(displayName: "Emilio")
    private let carla = Person(displayName: "Carla")

    private func turn(_ recording: AudioRecordingReference, _ speaker: String, _ start: TimeInterval, _ end: TimeInterval) -> DiarizationTurn {
        DiarizationTurn(meetingID: meetingID, startTime: start, endTime: end, sourceRecordingID: recording.id,
                        providerIdentifier: "fluid-audio.offline-vbx", temporarySpeakerID: speaker)
    }

    /// Call: Ana (20 s, named), Bob (2 s, named). Microphone: Emilio (10 s,
    /// named), the loudspeaker echo of Ana (unnamed), and a voice that is
    /// named but also marked «No es una voz» (legacy data).
    private func legacyMeeting() -> Meeting {
        let people = [ana, bob, emilio, carla]
        let participants = people.map { MeetingParticipant(meetingID: meetingID, personID: $0.id) }
        func assign(_ recording: AudioRecordingReference, _ speaker: String, _ index: Int) -> MeetingSpeakerPersonAssignment {
            MeetingSpeakerPersonAssignment(meetingID: meetingID, meetingParticipantID: participants[index].id,
                                           sourceRecordingID: recording.id, canonicalTemporarySpeakerID: speaker)
        }
        return Meeting(
            id: meetingID, title: "Legacy", audioRecordings: [mic, call],
            diarizationTurns: [
                turn(call, "speaker-1", 0, 10), turn(call, "speaker-1", 20, 30), turn(call, "speaker-2", 40, 42),
                turn(mic, "speaker-1", 50, 60), turn(mic, "speaker-2", 0.2, 10.2), turn(mic, "speaker-2", 20.2, 30.2),
                turn(mic, "speaker-3", 70, 80)
            ],
            participants: participants,
            speakerPersonAssignments: [
                assign(call, "speaker-1", 0), assign(call, "speaker-2", 1),
                assign(mic, "speaker-1", 2), assign(mic, "speaker-3", 3)
            ],
            voiceNamingDecisions: [VoiceNamingDecision(meetingID: meetingID, sourceRecordingID: mic.id,
                                                       speakerID: "speaker-3", kind: .notAVoice)],
            status: .completed
        )
    }

    private func makeModel(_ meeting: Meeting) async -> (AppModel, QualityFixRepository, FakeVoiceEmbeddingExtractor) {
        let repository = QualityFixRepository(meetings: [meeting], persons: [ana, bob, emilio, carla])
        let model = makeQualityFixModel(repository: repository)
        let extractor = FakeVoiceEmbeddingExtractor(vectors: [
            "\(call.id)-speaker-1": [1, 0, 0, 0],
            "\(call.id)-speaker-2": [0, 1, 0, 0],
            "\(mic.id)-speaker-1": [0, 0, 1, 0],
            "\(mic.id)-speaker-2": [0.9, 0.3, 0, 0],   // Ana through the loudspeaker
            "\(mic.id)-speaker-3": [0, 0, 0, 1]
        ])
        model.voiceEmbeddingExtractorOverride = extractor
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        return (model, repository, extractor)
    }

    func testOfferedOnlyWhenEmbeddingsAreMissing() async {
        let (model, _, _) = await makeModel(legacyMeeting())
        XCTAssertEqual(Set(model.recordingsMissingVoiceEmbeddings(meetingID: meetingID).map(\.id)), [mic.id, call.id])
        XCTAssertTrue(model.canComputeVoiceprints(meetingID: meetingID))
        await model.computeVoiceprints(meetingID: meetingID)
        XCTAssertTrue(model.recordingsMissingVoiceEmbeddings(meetingID: meetingID).isEmpty)
        XCTAssertFalse(model.canComputeVoiceprints(meetingID: meetingID))
    }

    func testTurnsNamesAndAssignmentsAreUnchangedAndEmbeddingsAreStored() async throws {
        let meeting = legacyMeeting()
        let (model, repository, extractor) = await makeModel(meeting)

        let outcome = await model.computeVoiceprints(meetingID: meetingID)

        let storedMeeting = await repository.meeting(id: meetingID)
        XCTAssertEqual(storedMeeting, meeting, "turns, names, assignments and decisions untouched")
        XCTAssertEqual(outcome.recordingsWithNewEmbeddings, 2)
        let embeddings = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(embeddings.count, 5)
        let anaEmbedding = try XCTUnwrap(embeddings.first { $0.sourceRecordingID == call.id && $0.temporarySpeakerID == "speaker-1" })
        XCTAssertEqual(anaEmbedding.speechDuration, 20, accuracy: 1e-9)
        let requested = await extractor.requestedTurnCounts
        XCTAssertEqual(requested.sorted(), [3, 4], "the existing turns of each recording")
    }

    func testVoiceprintsOnlyForNamedVoicesWithEnoughSpeechAndNotMarkedNotAVoice() async throws {
        let (model, repository, _) = await makeModel(legacyMeeting())

        let outcome = await model.computeVoiceprints(meetingID: meetingID)

        let prints = try await repository.voiceprints()
        XCTAssertEqual(Set(prints.map(\.personID)), [ana.id, emilio.id])
        XCTAssertEqual(outcome.voiceprintsCreated, 2)
        XCTAssertFalse(prints.contains { $0.personID == bob.id }, "2 s is under the 4 s minimum")
        XCTAssertFalse(prints.contains { $0.personID == carla.id }, "«No es una voz» gives no voiceprint")
        XCTAssertEqual(prints.first { $0.personID == ana.id }?.sourceTemporarySpeakerID, "speaker-1")
    }

    func testAcousticEchoTestCanPairTheEchoAfterwards() async throws {
        let meeting = legacyMeeting()
        let (model, _, _) = await makeModel(meeting)
        XCTAssertTrue(VoiceNaming.acousticEchoPairs(in: meeting, embeddings: []).isEmpty)

        await model.computeVoiceprints(meetingID: meetingID)

        let embeddings = model.meetingVoiceEmbeddings[meetingID] ?? []
        let pairs = VoiceNaming.acousticEchoPairs(in: meeting, embeddings: embeddings)
        XCTAssertEqual(pairs[MeetingVoice(sourceRecordingID: mic.id, speakerID: "speaker-2")],
                       MeetingVoice(sourceRecordingID: call.id, speakerID: "speaker-1"))
    }

    /// The recordings are diarized again (eco's `acceptDiarization`) while
    /// the extractor runs: the embeddings computed from the old turns are
    /// refused by the store and nothing is written, for a legacy meeting
    /// and for one with per-recording generations.
    func testARecordingRediarizedDuringTheRunIsSkipped() async throws {
        for withGenerations in [false, true] {
            var meeting = legacyMeeting()
            if withGenerations {
                meeting.setDiarizationGeneration(UUID(), for: mic.id)
                meeting.setDiarizationGeneration(UUID(), for: call.id)
            }
            let original = meeting
            let (model, repository, extractor) = await makeModel(meeting)
            let recordings = [mic.id, call.id]
            await extractor.setOnCall {
                for recordingID in recordings {
                    _ = try? await repository.acceptDiarization(
                        meetingID: original.id, recordingID: recordingID,
                        expectedGeneration: original.diarizationGeneration(for: recordingID), newGeneration: UUID()
                    ) { changed in
                        changed.diarizationTurns = changed.diarizationTurns.map {
                            DiarizationTurn(meetingID: $0.meetingID, startTime: $0.startTime, endTime: $0.endTime,
                                            sourceRecordingID: $0.sourceRecordingID, temporarySpeakerID: $0.temporarySpeakerID)
                        }
                    }
                }
            }
            let outcome = await model.computeVoiceprints(meetingID: meetingID)
            XCTAssertEqual(outcome.recordingsWithNewEmbeddings, 0, "generations: \(withGenerations)")
            XCTAssertEqual(outcome.skippedRecordings, 2, "generations: \(withGenerations)")
            XCTAssertEqual(outcome.voiceprintsCreated, 0, "generations: \(withGenerations)")
            let embeddings = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
            XCTAssertTrue(embeddings.isEmpty, "generations: \(withGenerations)")
            let prints = try await repository.voiceprints()
            XCTAssertTrue(prints.isEmpty, "generations: \(withGenerations)")
            let reread = await repository.meeting(id: meetingID)
            let stored = try XCTUnwrap(reread)
            XCTAssertNotEqual(stored.diarizationTurns.map(\.id), original.diarizationTurns.map(\.id),
                              "the new diarization stays; «Calcular huellas» saves no meeting")
            for recordingID in recordings {
                XCTAssertNotEqual(stored.diarizationGeneration(for: recordingID), original.diarizationGeneration(for: recordingID))
            }
        }
    }

    /// Happy path with per-recording generations: the embeddings and the
    /// voiceprints carry each recording's current generation.
    func testEmbeddingsAndVoiceprintsAreStampedWithTheCurrentGeneration() async throws {
        var meeting = legacyMeeting()
        let micGeneration = UUID()
        let callGeneration = UUID()
        meeting.setDiarizationGeneration(micGeneration, for: mic.id)
        meeting.setDiarizationGeneration(callGeneration, for: call.id)
        let (model, repository, _) = await makeModel(meeting)
        XCTAssertEqual(model.currentDiarizationGeneration(meetingID: meetingID, recordingID: call.id), callGeneration)

        let outcome = await model.computeVoiceprints(meetingID: meetingID)

        XCTAssertEqual(outcome.recordingsWithNewEmbeddings, 2)
        let storedMeeting = await repository.meeting(id: meetingID)
        XCTAssertEqual(storedMeeting, meeting, "turns, names, assignments, decisions and generations untouched")
        let embeddings = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(embeddings.count, 5)
        for embedding in embeddings {
            XCTAssertEqual(embedding.diarizationGeneration,
                           embedding.sourceRecordingID == mic.id ? micGeneration : callGeneration)
        }
        let prints = try await repository.voiceprints()
        XCTAssertEqual(Set(prints.map(\.personID)), [ana.id, emilio.id])
        XCTAssertEqual(prints.first { $0.personID == ana.id }?.sourceDiarizationGeneration, callGeneration)
        XCTAssertEqual(prints.first { $0.personID == emilio.id }?.sourceDiarizationGeneration, micGeneration)
    }

    /// A legacy recording (no generation) gets legacy rows, accepted only
    /// because it still has no generation.
    func testLegacyRecordingsGetLegacyRows() async throws {
        let (model, repository, _) = await makeModel(legacyMeeting())
        await model.computeVoiceprints(meetingID: meetingID)
        let embeddings = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(embeddings.count, 5)
        XCTAssertTrue(embeddings.allSatisfy { $0.diarizationGeneration == nil })
        let prints = try await repository.voiceprints()
        XCTAssertTrue(prints.allSatisfy { $0.sourceDiarizationGeneration == nil })
    }

    func testMapperGivesEachExistingSpeakerTheEmbeddingsItCovers() {
        let recordingID = UUID()
        let turns = [
            DiarizationTurn(meetingID: meetingID, startTime: 0, endTime: 10, sourceRecordingID: recordingID, temporarySpeakerID: "speaker-1"),
            DiarizationTurn(meetingID: meetingID, startTime: 10, endTime: 20, sourceRecordingID: recordingID, temporarySpeakerID: "speaker-2")
        ]
        let result = TurnEmbeddingMapper.embeddings(existingTurns: turns, engineSegments: [
            (0, 9, [1, 0]), (11, 19, [0, 1]),
            (8, 12, [1, 1])   // half on each speaker: given to neither
        ])
        XCTAssertEqual(result["speaker-1"]?.vector, [1, 0])
        XCTAssertEqual(result["speaker-2"]?.vector, [0, 1])
        XCTAssertEqual(result["speaker-1"]?.speechDuration, 10)
    }
}

actor FakeVoiceEmbeddingExtractor: VoiceEmbeddingExtracting {
    private let vectors: [String: [Float]]
    private(set) var requestedTurnCounts: [Int] = []
    private var onCall: (@Sendable () async -> Void)?

    init(vectors: [String: [Float]]) { self.vectors = vectors }

    func setOnCall(_ action: @escaping @Sendable () async -> Void) { onCall = action }

    func voiceEmbeddings(
        for turns: [DiarizationTurn],
        recording: AudioRecordingReference,
        progressHandler: (@Sendable (DiarizationProgress) -> Void)?
    ) async throws -> [String: (vector: [Float], speechDuration: TimeInterval)] {
        requestedTurnCounts.append(turns.count)
        await onCall?()
        var result: [String: (vector: [Float], speechDuration: TimeInterval)] = [:]
        for speaker in Set(turns.map(\.temporarySpeakerID)) {
            guard let vector = vectors["\(recording.id)-\(speaker)"] else { continue }
            let speech = turns.filter { $0.temporarySpeakerID == speaker }.reduce(0) { $0 + $1.endTime - $1.startTime }
            result[speaker] = (vector, speech)
        }
        return result
    }
}
