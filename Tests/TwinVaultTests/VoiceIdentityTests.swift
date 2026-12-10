import Foundation
import SQLite3
import XCTest
@testable import TwinVault

/// Phase 6 (10 Dec): names per voice of each channel, local voiceprints.
/// Synthetic embeddings on a circle: cos(a − b) is their similarity.
@MainActor
final class VoiceIdentityTests: XCTestCase {
    private let meetingID = UUID()
    private lazy var microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)
    private lazy var system = AudioRecordingReference(
        meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio, meetingTimelineOffset: 0
    )

    // MARK: Constants and vectors

    func testThresholdConstants() {
        XCTAssertEqual(VoiceIdentityPolicy.likelyThreshold, 0.72)
        XCTAssertEqual(VoiceIdentityPolicy.likelyMargin, 0.06)
        XCTAssertEqual(VoiceIdentityPolicy.candidateThreshold, 0.50)
        XCTAssertEqual(VoiceIdentityPolicy.samePersonThreshold, 0.80)
        XCTAssertEqual(VoiceIdentityPolicy.maximumVoiceprintsPerPerson, 12)
        XCTAssertEqual(VoiceIdentityPolicy.minimumSpeechForVoiceprint, 4)
        XCTAssertEqual(VoiceIdentityPolicy.minimumEchoShare, 0.5)
        XCTAssertEqual(try XCTUnwrap(VoiceVector.cosine(vector(0), vector(60))), 0.5, accuracy: 1e-5)
        XCTAssertEqual(VoiceVector.decode(VoiceVector.encode([1, -2.5, 3])), [1, -2.5, 3])
    }

    // MARK: Candidates

    func testCandidatesAreRankedBySimilarity() {
        let ana = Person(displayName: "Ana"), bruno = Person(displayName: "Bruno"), carla = Person(displayName: "Carla")
        let meeting = makeMeeting(planned: [carla.id])
        let items = VoiceNaming.items(
            for: meeting,
            persons: [ana, bruno, carla],
            embeddings: [embedding(system, "speaker-1", angle: 0)],
            voiceprints: [voiceprint(bruno, angle: 50), voiceprint(ana, angle: 20)],
            previouslyAssignedPersonIDs: []
        )
        let item = try! XCTUnwrap(items.first { $0.voice == MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-1") })
        XCTAssertEqual(item.candidates.map(\.personID), [ana.id, bruno.id, carla.id])
        XCTAssertEqual(item.candidates[0].similarity ?? 0, cos(20 * .pi / 180), accuracy: 1e-5)
        XCTAssertEqual(item.candidates[2].sources, [.plannedAttendee])
        XCTAssertEqual(item.likelyPersonID, ana.id)
    }

    func testThresholdsDecideLikelyAndListed() {
        let ana = Person(displayName: "Ana"), bruno = Person(displayName: "Bruno")
        let dani = Person(displayName: "Dani"), eva = Person(displayName: "Eva")
        let meeting = makeMeeting()
        func item(_ prints: [Voiceprint]) -> VoiceNamingItem {
            VoiceNaming.items(
                for: meeting, persons: [ana, bruno, dani, eva],
                embeddings: [embedding(system, "speaker-1", angle: 0)],
                voiceprints: prints, previouslyAssignedPersonIDs: []
            ).first { $0.voice.speakerID == "speaker-1" && $0.channel == .systemAudio }!
        }
        // 0.766 and 0.743: both above «likely», but too close to tell apart.
        XCTAssertNil(item([voiceprint(ana, angle: 40), voiceprint(bruno, angle: 42)]).likelyPersonID)
        // 0.766 against 0.5: «Probablemente: Ana».
        XCTAssertEqual(item([voiceprint(ana, angle: 40), voiceprint(bruno, angle: 60)]).likelyPersonID, ana.id)
        // 0.70 alone: listed, not «likely».
        let below = item([voiceprint(ana, angle: 45.6)])
        XCTAssertNil(below.likelyPersonID)
        XCTAssertEqual(below.candidates.map(\.personID), [ana.id])
        // Not an attendee: listed from 0.5 (Eva 0.57), not below (Dani 0.42).
        let listed = item([voiceprint(eva, angle: 55), voiceprint(dani, angle: 65)])
        XCTAssertEqual(listed.candidates.map(\.personID), [eva.id])
        XCTAssertEqual(listed.candidates.first?.sources, [.voiceprint])
        // A person already named on another voice is not offered again.
        var named = meeting
        let participant = MeetingParticipant(meetingID: meetingID, personID: ana.id)
        named.participants = [participant]
        named.speakerPersonAssignments = [MeetingSpeakerPersonAssignment(
            meetingID: meetingID, meetingParticipantID: participant.id,
            sourceRecordingID: system.id, canonicalTemporarySpeakerID: "speaker-2"
        )]
        let other = VoiceNaming.items(
            for: named, persons: [ana], embeddings: [embedding(system, "speaker-1", angle: 0)],
            voiceprints: [voiceprint(ana, angle: 0)], previouslyAssignedPersonIDs: []
        ).first { $0.voice.speakerID == "speaker-1" && $0.channel == .systemAudio }!
        XCTAssertTrue(other.candidates.isEmpty)
    }

    func testMicrophoneVoicesAreNotDefaultedToTheOwner() {
        let owner = Person(displayName: "Emilio"), colleague = Person(displayName: "Laura")
        // The owner was named on microphone voices in many earlier meetings.
        let meeting = makeMeeting(planned: [colleague.id])
        let items = VoiceNaming.items(
            for: meeting, persons: [owner, colleague],
            embeddings: [embedding(microphone, "speaker-1", angle: 0), embedding(microphone, "speaker-2", angle: 90)],
            voiceprints: [], previouslyAssignedPersonIDs: [owner.id]
        )
        let micItems = items.filter { $0.channel == .microphone }
        XCTAssertEqual(micItems.count, 2, "each room voice is its own question")
        XCTAssertTrue(micItems.allSatisfy { $0.likelyPersonID == nil && $0.assignedPersonID == nil })
        // Same list for both room voices: no bias from the channel.
        XCTAssertEqual(micItems[0].candidates, micItems[1].candidates)
        XCTAssertEqual(micItems[0].candidates.map(\.personID), [colleague.id, owner.id])
        XCTAssertTrue(meeting.speakerPersonAssignments.isEmpty)
    }

    // MARK: Echo and split

    func testEchoPairIsOneQuestionAndAStrayFindingIsNot() {
        var meeting = makeMeeting()
        let echoMic = segment(microphone, 10, 20, "y el presupuesto lo cerramos el martes")
        let echoCall = segment(system, 10, 20, "y el presupuesto lo cerramos el martes")
        let ownMic = segment(microphone, 0, 10, "yo creo que sí")
        meeting.transcriptSegments = [ownMic, echoMic, echoCall]
        meeting.crossChannelTranscriptFindings = [CrossChannelTranscriptFinding(
            meetingID: meetingID, microphoneSegmentID: echoMic.id, systemAudioSegmentIDs: [echoCall.id],
            textSimilarity: 1, timelineOverlap: 1
        )]
        let micEcho = MeetingVoice(sourceRecordingID: microphone.id, speakerID: "speaker-2")
        let callVoice = MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-2")
        XCTAssertEqual(VoiceNaming.echoPairs(in: meeting), [micEcho: callVoice])
        let items = VoiceNaming.items(for: meeting, persons: [], embeddings: [], voiceprints: [], previouslyAssignedPersonIDs: [])
        XCTAssertFalse(items.contains { $0.voice == micEcho })
        XCTAssertEqual(items.first { $0.voice == callVoice }?.echoOf, micEcho)

        // One flagged sentence in 10 s of the owner's own speech: no pair.
        var stray = makeMeeting()
        let flagged = segment(microphone, 0, 2, "vale de acuerdo entonces")
        let rest = segment(microphone, 2, 10, "yo lo veo bien y lo hablamos mañana con calma")
        stray.transcriptSegments = [flagged, rest, echoCall]
        stray.crossChannelTranscriptFindings = [CrossChannelTranscriptFinding(
            meetingID: meetingID, microphoneSegmentID: flagged.id, systemAudioSegmentIDs: [echoCall.id],
            textSimilarity: 0.9, timelineOverlap: 0.6
        )]
        XCTAssertTrue(VoiceNaming.echoPairs(in: stray).isEmpty)
    }

    func testSplitVoiceSuggestionAndMerge() {
        var meeting = makeMeeting()
        let embeddings = [
            embedding(system, "speaker-1", angle: 0),
            embedding(system, "speaker-2", angle: 120, duration: 30),
            embedding(system, "speaker-3", angle: 135, duration: 8),   // cos 15° = 0.966
            embedding(microphone, "speaker-1", angle: 200),
            embedding(microphone, "speaker-2", angle: 300)
        ]
        let suggestions = VoiceNaming.splitSuggestions(for: meeting, embeddings: embeddings)
        XCTAssertEqual(suggestions.count, 1)
        XCTAssertEqual(suggestions.first?.sourceRecordingID, system.id)
        XCTAssertEqual(suggestions.first?.keep, "speaker-2")
        XCTAssertEqual(suggestions.first?.merge, "speaker-3")
        XCTAssertEqual(suggestions.first?.similarity ?? 0, cos(15 * .pi / 180), accuracy: 1e-5)
        // After the owner merges them (the existing cluster correction) the
        // suggestion is gone and the voice keeps both raw speakers.
        meeting.speakerClusterCorrections = [SpeakerClusterCorrection(
            meetingID: meetingID, sourceRecordingID: system.id,
            sourceTemporarySpeakerID: "speaker-3", canonicalTemporarySpeakerID: "speaker-2"
        )]
        XCTAssertTrue(VoiceNaming.splitSuggestions(for: meeting, embeddings: embeddings).isEmpty)
        let merged = MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-2")
        XCTAssertEqual(VoiceNaming.rawSpeakers(of: merged, in: meeting), ["speaker-2", "speaker-3"])
        XCTAssertEqual(VoiceNaming.embedding(of: merged, in: meeting, embeddings: embeddings)?.speechDuration, 38)
    }

    // MARK: App model and storage

    func testNothingIsAssignedWithoutConfirmation() async throws {
        let (model, repository, store) = try await makeModel()
        let ana = Person(displayName: "Ana")
        try await repository.save(ana)
        try await store.addVoiceprint(voiceprint(ana, angle: 5), cap: 12)
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)

        let items = model.voiceNamingItems(meetingID: meetingID)
        XCTAssertEqual(items.first { $0.channel == .systemAudio && $0.voice.speakerID == "speaker-1" }?.likelyPersonID, ana.id)
        let stored = try await repository.meeting(id: meetingID)
        XCTAssertEqual(stored?.speakerPersonAssignments, [])
        XCTAssertEqual(stored?.participants, [])
    }

    func testVoiceprintIsSavedOnAssignmentCappedAndDeleted() async throws {
        let (model, repository, store) = try await makeModel()
        let ana = Person(displayName: "Ana")
        try await repository.save(ana)
        let old = Date(timeIntervalSince1970: 1_000)
        for index in 0..<VoiceIdentityPolicy.maximumVoiceprintsPerPerson {
            try await store.addVoiceprint(
                Voiceprint(personID: ana.id, vector: vector(Double(index)), createdAt: old.addingTimeInterval(Double(index))),
                cap: VoiceIdentityPolicy.maximumVoiceprintsPerPerson
            )
        }
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)

        let voice = MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-1")
        await model.nameVoice(meetingID: meetingID, voice: voice, personID: ana.id)

        XCTAssertNil(model.errorMessage)
        let prints = try await store.voiceprints().filter { $0.personID == ana.id }
        XCTAssertEqual(prints.count, VoiceIdentityPolicy.maximumVoiceprintsPerPerson)
        let newest = try XCTUnwrap(prints.first { $0.sourceMeetingID == meetingID })
        XCTAssertEqual(newest.sourceRecordingID, system.id)
        XCTAssertEqual(try XCTUnwrap(VoiceVector.cosine(newest.vector, vector(0))), 1, accuracy: 1e-5)
        XCTAssertFalse(prints.contains { $0.createdAt == old }, "the oldest one made room")
        let stored = try await repository.meeting(id: meetingID)
        XCTAssertEqual(stored.map { VoiceNaming.assignedPersonID(of: voice, in: $0) }, ana.id)

        // Removing the name removes the voiceprint taken from that voice.
        await model.unlinkSpeakerFromPerson(meetingID: meetingID, sourceRecordingID: system.id, temporarySpeakerID: "speaker-1")
        let afterUnlink = try await store.voiceprints()
        XCTAssertFalse(afterUnlink.contains { $0.sourceMeetingID == meetingID })

        await model.deleteVoiceprints(personID: ana.id)
        let afterDelete = try await store.voiceprints()
        XCTAssertTrue(afterDelete.isEmpty)
        XCTAssertTrue(model.voiceprints.isEmpty)
    }

    func testNoVoiceprintFromTooLittleSpeech() async throws {
        let (model, repository, store) = try await makeModel(callSpeakerOneDuration: 2)
        let ana = Person(displayName: "Ana")
        try await repository.save(ana)
        await model.load()
        await model.nameVoice(meetingID: meetingID, voice: MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-1"), personID: ana.id)
        let prints = try await store.voiceprints()
        XCTAssertTrue(prints.isEmpty)
    }

    func testEchoPairIsNamedOnceAndBothVoicesAreAssigned() async throws {
        let (model, repository, store) = try await makeModel(withEcho: true)
        let remote = Person(displayName: "Remota")
        try await repository.save(remote)
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        let callVoice = MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-2")
        let micEcho = MeetingVoice(sourceRecordingID: microphone.id, speakerID: "speaker-2")
        XCTAssertEqual(model.voiceNamingItems(meetingID: meetingID).first { $0.voice == callVoice }?.echoOf, micEcho)

        await model.nameVoice(meetingID: meetingID, voice: callVoice, personID: remote.id)

        let stored = try await storedMeeting(repository)
        XCTAssertEqual(VoiceNaming.assignedPersonID(of: callVoice, in: stored), remote.id)
        XCTAssertEqual(VoiceNaming.assignedPersonID(of: micEcho, in: stored), remote.id)
        XCTAssertEqual(stored.participants.map(\.personID), [remote.id])
        XCTAssertEqual(stored.transcriptSegments.count, 3, "no segment is deleted")
        // Only the clean call voice gives a voiceprint, not its loudspeaker copy.
        let prints = try await store.voiceprints()
        XCTAssertEqual(prints.map(\.sourceRecordingID), [system.id])
    }

    func testNewPersonFromAVoice() async throws {
        let (model, repository, store) = try await makeModel()
        await model.load()
        let voice = MeetingVoice(sourceRecordingID: microphone.id, speakerID: "speaker-2")
        await model.nameVoiceAsNewPerson(meetingID: meetingID, voice: voice, displayName: "Laura Pérez")
        let laura = try XCTUnwrap(model.persons.first { $0.displayName == "Laura Pérez" })
        let stored = try await storedMeeting(repository)
        XCTAssertEqual(VoiceNaming.assignedPersonID(of: voice, in: stored), laura.id)
        let prints = try await store.voiceprints()
        XCTAssertEqual(prints.map(\.personID), [laura.id])
    }

    func testDiarizationStoresVoiceEmbeddingsAndAssignsNobody() async throws {
        let (model, repository, store) = try await makeModel(seedEmbeddings: false)
        await model.load()
        await model.diarizeRecording(meetingID: meetingID, recordingID: system.id)
        let embeddings = try await store.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(Set(embeddings.map(\.temporarySpeakerID)), ["speaker-1", "speaker-2"])
        XCTAssertTrue(embeddings.allSatisfy { $0.sourceRecordingID == system.id })
        let stored = try await repository.meeting(id: meetingID)
        XCTAssertEqual(stored?.speakerPersonAssignments, [])
    }

    func testFingerprintsAndPayloadDoNotChangeWithVoiceprints() async throws {
        let (model, repository, store) = try await makeModel()
        let ana = Person(displayName: "Ana")
        try await repository.save(ana)
        await model.load()
        let before = try await storedMeeting(repository)

        try await store.addVoiceprint(voiceprint(ana, angle: 10), cap: 12)
        try await store.addVoiceprint(voiceprint(ana, angle: 30), cap: 12)
        try await store.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: system.id,
            with: [embedding(system, "speaker-1", angle: 77), embedding(system, "speaker-2", angle: 170)]
        )
        await model.loadVoiceData(meetingID: meetingID)
        _ = model.voiceNamingItems(meetingID: meetingID)
        await model.deleteVoiceprints(personID: ana.id)

        let after = try await storedMeeting(repository)
        XCTAssertEqual(after.reviewableContentFingerprint, before.reviewableContentFingerprint)
        XCTAssertEqual(after.publishablePayloadFingerprint, before.publishablePayloadFingerprint)
        XCTAssertEqual(after, before, "the stored meeting is untouched")
    }

    func testSQLiteStoreIsAdditiveCappedAndCascades() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "TwinVaultVoice-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let ana = Person(displayName: "Ana")
        try await repository.save(ana)
        try await repository.save(makeMeeting())
        for index in 0..<15 {
            try await repository.addVoiceprint(
                Voiceprint(personID: ana.id, vector: vector(Double(index)),
                           createdAt: Date(timeIntervalSince1970: Double(index)), sourceMeetingID: meetingID,
                           sourceRecordingID: system.id, sourceTemporarySpeakerID: "speaker-\(index)"),
                cap: 12
            )
        }
        var prints = try await repository.voiceprints()
        XCTAssertEqual(prints.count, 12)
        XCTAssertEqual(prints.map(\.createdAt.timeIntervalSince1970), (3..<15).map(Double.init))
        XCTAssertEqual(try XCTUnwrap(VoiceVector.cosine(prints.last!.vector, vector(14))), 1, accuracy: 1e-5)
        try await repository.deleteVoiceprints(meetingID: meetingID, sourceRecordingID: system.id, temporarySpeakerID: "speaker-14")
        prints = try await repository.voiceprints()
        XCTAssertEqual(prints.count, 11)

        try await repository.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: system.id, with: [embedding(system, "speaker-1", angle: 3)]
        )
        let embeddings = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(embeddings.map(\.temporarySpeakerID), ["speaker-1"])
        // Re-saving the meeting keeps its embeddings; deleting it removes them.
        try await repository.save(makeMeeting())
        let kept = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(kept.count, 1)
        try await repository.delete(id: meetingID)
        let gone = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertTrue(gone.isEmpty)

        try await repository.deleteVoiceprints(personID: ana.id)
        let none = try await repository.voiceprints()
        XCTAssertTrue(none.isEmpty)
        // A second open of the same vault (older schema version untouched).
        let reopened = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let reopenedPrints = try await reopened.voiceprints()
        XCTAssertTrue(reopenedPrints.isEmpty)
    }

    // MARK: Meeting deletion removes its voiceprints (Codex P2)

    func testRepositoryDeleteRemovesTheMeetingsVoiceprintsOnly() async throws {
        let fixture = try await namedVoiceFixture()
        try await fixture.repository.delete(id: meetingID)
        try await assertOnlyOtherVoiceprintsRemain(fixture)
    }

    func testDeletingTheMeetingThroughTheTrashRemovesItsVoiceprints() async throws {
        let fixture = try await namedVoiceFixture()
        await fixture.model.deleteMeeting(meetingID: meetingID)
        XCTAssertFalse(fixture.model.meetings.contains { $0.id == meetingID })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.trash.path).count, 1, "a copy in the Trash")
        try await assertOnlyOtherVoiceprintsRemain(fixture)
    }

    func testDeletionInterruptedBeforeTheDatabaseKeepsVoiceprintsUntilItIsDone() async throws {
        let fixture = try await namedVoiceFixture()
        fixture.model.deletionInterruption = { $0 == .trashed }
        await fixture.model.deleteMeeting(meetingID: meetingID)
        let stillStored = try await fixture.repository.meeting(id: meetingID)
        XCTAssertNotNil(stillStored, "the meeting was not deleted")
        let kept = try await fixture.repository.voiceprints()
        XCTAssertTrue(kept.contains { $0.sourceMeetingID == meetingID }, "nor its voiceprint")

        fixture.model.deletionInterruption = nil
        await fixture.model.deleteMeeting(meetingID: meetingID)
        XCTAssertNil(fixture.model.errorMessage)
        try await assertOnlyOtherVoiceprintsRemain(fixture)
    }

    func testDeletionInterruptedAfterTheDatabaseHasAlreadyRemovedTheVoiceprints() async throws {
        for phase in [AppModel.DeletionPhase.deletedFromDatabase, .committed, .removedFile] {
            let fixture = try await namedVoiceFixture()
            fixture.model.deletionInterruption = { $0 == phase }
            await fixture.model.deleteMeeting(meetingID: meetingID)
            try await assertOnlyOtherVoiceprintsRemain(fixture)
            await fixture.model.recoverPendingDeletions()
            try await assertOnlyOtherVoiceprintsRemain(fixture)
        }
    }

    func testVoiceprintsOfMeetingsDeletedEarlierAreRemovedWhenTheVaultOpens() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "TwinVaultVoice-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = VaultPaths(root: root)
        let ana = Person(displayName: "Ana")
        let kept = Meeting(id: UUID(), title: "Sigue")
        do {
            let repository = try SQLiteMeetingRepository(paths: paths)
            try await repository.save(ana)
            try await repository.save(kept)
            try await repository.addVoiceprint(
                Voiceprint(personID: ana.id, vector: vector(0), sourceMeetingID: UUID()), cap: 12
            )
            try await repository.addVoiceprint(
                Voiceprint(personID: ana.id, vector: vector(10), sourceMeetingID: kept.id), cap: 12
            )
            try await repository.addVoiceprint(Voiceprint(personID: ana.id, vector: vector(20)), cap: 12)
        }
        let reopened = try SQLiteMeetingRepository(paths: paths)
        let prints = try await reopened.voiceprints()
        XCTAssertEqual(Set(prints.map(\.sourceMeetingID)), [kept.id, nil])
    }

    // MARK: A late insert cannot recreate voice data of a deleted meeting (Codex r4)

    func testLateVoiceprintInsertAfterTheMeetingDeletionIsRefused() async throws {
        let (_, repository, store) = try await makeModel()
        let ana = Person(displayName: "Ana")
        try await repository.save(ana)
        // The insert a naming captured before the deletion, arriving after it.
        let late = Voiceprint(
            personID: ana.id, vector: vector(0), sourceMeetingID: meetingID,
            sourceRecordingID: system.id, sourceTemporarySpeakerID: "speaker-1"
        )
        try await repository.delete(id: meetingID)
        let result = try await store.addVoiceprint(late, cap: 12)

        XCTAssertEqual(result, .sourceMeetingGone)
        let meetings = try await repository.meetings()
        XCTAssertTrue(meetings.isEmpty)
        let prints = try await store.voiceprints()
        XCTAssertTrue(prints.isEmpty, "no voiceprint of the deleted meeting")
        let embeddingResult = try await store.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: system.id, with: [embedding(system, "speaker-1", angle: 0)]
        )
        XCTAssertEqual(embeddingResult, .sourceMeetingGone)
        let embeddings = try await store.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertTrue(embeddings.isEmpty)
    }

    func testNormalVoiceprintAndEmbeddingInsertsStillWork() async throws {
        let (_, repository, store) = try await makeModel()
        let ana = Person(displayName: "Ana")
        try await repository.save(ana)
        let fromMeeting = Voiceprint(personID: ana.id, vector: vector(0), sourceMeetingID: meetingID)
        let withoutMeeting = Voiceprint(personID: ana.id, vector: vector(10))
        let first = try await store.addVoiceprint(fromMeeting, cap: 12)
        let second = try await store.addVoiceprint(withoutMeeting, cap: 12)
        XCTAssertEqual(first, .saved)
        XCTAssertEqual(second, .saved, "a voiceprint with no source meeting is unaffected")
        let prints = try await store.voiceprints()
        XCTAssertEqual(Set(prints.map(\.id)), [fromMeeting.id, withoutMeeting.id])
        let embeddingResult = try await store.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: system.id, with: [embedding(system, "speaker-9", angle: 30)]
        )
        XCTAssertEqual(embeddingResult, .saved)
        let embeddings = try await store.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertTrue(embeddings.contains { $0.temporarySpeakerID == "speaker-9" })
    }

    /// The deletion completes while the naming is between its async steps
    /// (deterministically: the store runs it right before the insert).
    func testDeletionBetweenNamingStepsLeavesNoVoiceprint() async throws {
        let (model, repository, _) = try await makeModel()
        let ana = Person(displayName: "Ana")
        try await repository.save(ana)
        let meetingID = self.meetingID
        model.voiceprintStore = DeleteBeforeInsertStore(base: repository) {
            try await repository.delete(id: meetingID)
        }
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        await model.nameVoice(
            meetingID: meetingID, voice: MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-1"), personID: ana.id
        )

        let stored = try await repository.meeting(id: meetingID)
        XCTAssertNil(stored, "the meeting is deleted")
        let prints = try await repository.voiceprints()
        XCTAssertTrue(prints.isEmpty, "and no voiceprint remains")
        XCTAssertFalse(model.voiceprints.contains { $0.sourceMeetingID == meetingID }, "nothing is shown as saved")
        XCTAssertNil(model.errorMessage)
    }

    func testInMemoryStoreRefusesWritesForDeletedMeetings() async {
        let gone = UUID()
        let store = InMemoryVoiceprintStore(meetingExists: { $0 != gone })
        let person = UUID()
        let live = UUID()
        let saved = await store.addVoiceprint(Voiceprint(personID: person, vector: vector(0), sourceMeetingID: live), cap: 12)
        XCTAssertEqual(saved, .saved)
        let noSource = await store.addVoiceprint(Voiceprint(personID: person, vector: vector(5)), cap: 12)
        XCTAssertEqual(noSource, .saved)
        let missing = await store.addVoiceprint(Voiceprint(personID: person, vector: vector(10), sourceMeetingID: gone), cap: 12)
        XCTAssertEqual(missing, .sourceMeetingGone)

        await store.deleteMeeting(id: live)
        let late = await store.addVoiceprint(Voiceprint(personID: person, vector: vector(20), sourceMeetingID: live), cap: 12)
        XCTAssertEqual(late, .sourceMeetingGone)
        let lateEmbeddings = await store.replaceMeetingVoiceEmbeddings(
            meetingID: live, sourceRecordingID: system.id, with: [embedding(system, "speaker-1", angle: 0)]
        )
        XCTAssertEqual(lateEmbeddings, .sourceMeetingGone)
        let prints = await store.voiceprints()
        XCTAssertEqual(prints.map(\.sourceMeetingID), [nil])
        let embeddings = await store.meetingVoiceEmbeddings(meetingID: live)
        XCTAssertTrue(embeddings.isEmpty)
    }

    /// The open-time cleanup still removes orphans written outside the
    /// guarded insert (for example by an earlier build).
    func testOrphanVoiceprintWrittenDirectlyIsRemovedWhenTheVaultOpens() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "TwinVaultVoice-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = VaultPaths(root: root)
        let ana = Person(displayName: "Ana")
        do {
            let repository = try SQLiteMeetingRepository(paths: paths)
            try await repository.save(ana)
        }
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.sqliteStore.path, &handle), SQLITE_OK)
        let sql = """
            INSERT INTO voiceprints(id, person_id, vector, created_at, source_meeting_id)
            VALUES('\(UUID().uuidString)', '\(ana.id.uuidString)', x'00000000', 0, '\(UUID().uuidString)')
            """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let reopened = try SQLiteMeetingRepository(paths: paths)
        let prints = try await reopened.voiceprints()
        XCTAssertTrue(prints.isEmpty)
    }

    private struct NamedVoiceFixture {
        let model: AppModel
        let repository: SQLiteMeetingRepository
        let trash: URL
        let otherMeetingID: UUID
    }

    /// The meeting with a named voice (one voiceprint from it), plus a
    /// voiceprint of the same person from another meeting and one with no
    /// meeting. Deletion uses a fake Trash in a temporary folder.
    private func namedVoiceFixture() async throws -> NamedVoiceFixture {
        let (model, repository, store) = try await makeModel()
        let trash = FileManager.default.temporaryDirectory.appending(path: "TwinVaultVoiceTrash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: trash) }
        model.fileOperations = MeetingFileOperations(
            trashItem: { url in
                // Like the real Trash, a second copy with the same name is kept apart.
                let slot = trash.appending(path: UUID().uuidString)
                try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: url, to: slot.appending(path: url.lastPathComponent))
            },
            removeItem: { try FileManager.default.removeItem(at: $0) }
        )
        let ana = Person(displayName: "Ana")
        try await repository.save(ana)
        let other = Meeting(id: UUID(), title: "Otra")
        try await repository.save(other)
        try await store.addVoiceprint(
            Voiceprint(personID: ana.id, vector: vector(30), createdAt: Date(timeIntervalSince1970: 1_000),
                       sourceMeetingID: other.id, sourceRecordingID: UUID(), sourceTemporarySpeakerID: "speaker-1"),
            cap: 12
        )
        try await store.addVoiceprint(
            Voiceprint(personID: ana.id, vector: vector(40), createdAt: Date(timeIntervalSince1970: 1_001)), cap: 12
        )
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        await model.nameVoice(
            meetingID: meetingID, voice: MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-1"), personID: ana.id
        )
        XCTAssertNil(model.errorMessage)
        let prints = try await store.voiceprints()
        XCTAssertEqual(prints.filter { $0.sourceMeetingID == meetingID }.count, 1, "naming the voice saved a voiceprint")
        XCTAssertEqual(prints.count, 3)
        return NamedVoiceFixture(model: model, repository: repository, trash: trash, otherMeetingID: other.id)
    }

    private func assertOnlyOtherVoiceprintsRemain(
        _ fixture: NamedVoiceFixture, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let stored = try await fixture.repository.meeting(id: meetingID)
        XCTAssertNil(stored, "the meeting is gone", file: file, line: line)
        let prints = try await fixture.repository.voiceprints()
        XCTAssertFalse(prints.contains { $0.sourceMeetingID == meetingID }, "its voiceprint is gone", file: file, line: line)
        XCTAssertEqual(
            Set(prints.map(\.sourceMeetingID)), [fixture.otherMeetingID, nil],
            "voiceprints from other meetings stay", file: file, line: line
        )
    }

    // MARK: Helpers

    private func vector(_ degrees: Double) -> [Float] {
        let radians = degrees * .pi / 180
        return [Float(cos(radians)), Float(sin(radians)), 0, 0, 0, 0, 0, 0]
    }

    private func voiceprint(_ person: Person, angle: Double) -> Voiceprint {
        Voiceprint(personID: person.id, vector: vector(angle))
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

    /// Room: two voices. Call: three voices.
    private func makeMeeting(planned: [UUID] = []) -> Meeting {
        Meeting(
            id: meetingID,
            title: "Voces",
            audioRecordings: [microphone, system],
            diarizationTurns: [
                turn(microphone, "speaker-1", 0, 10), turn(microphone, "speaker-2", 10, 20),
                turn(system, "speaker-1", 0, 10), turn(system, "speaker-2", 10, 20), turn(system, "speaker-3", 20, 28)
            ],
            plannedAttendeePersonIDs: planned,
            status: .completed
        )
    }

    private func makeModel(
        withEcho: Bool = false,
        callSpeakerOneDuration: TimeInterval = 10,
        seedEmbeddings: Bool = true
    ) async throws -> (AppModel, SQLiteMeetingRepository, SQLiteMeetingRepository) {
        let root = FileManager.default.temporaryDirectory.appending(path: "TwinVaultVoice-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let audioDirectory = root.appending(path: "audio")
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        try Data([0]).write(to: audioDirectory.appending(path: microphone.relativePath))
        try Data([0]).write(to: audioDirectory.appending(path: system.relativePath))
        var meeting = makeMeeting()
        if withEcho {
            let echoMic = segment(microphone, 10, 20, "y el presupuesto lo cerramos el martes")
            let echoCall = segment(system, 10, 20, "y el presupuesto lo cerramos el martes")
            meeting.transcriptSegments = [segment(microphone, 0, 10, "yo creo que sí"), echoMic, echoCall]
            meeting.crossChannelTranscriptFindings = [CrossChannelTranscriptFinding(
                meetingID: meetingID, microphoneSegmentID: echoMic.id, systemAudioSegmentIDs: [echoCall.id],
                textSimilarity: 1, timelineOverlap: 1
            )]
        }
        try await repository.save(meeting)
        if seedEmbeddings {
            try await repository.replaceMeetingVoiceEmbeddings(
                meetingID: meetingID, sourceRecordingID: system.id,
                with: [embedding(system, "speaker-1", angle: 0, duration: callSpeakerOneDuration),
                       embedding(system, "speaker-2", angle: 120), embedding(system, "speaker-3", angle: 240)]
            )
            try await repository.replaceMeetingVoiceEmbeddings(
                meetingID: meetingID, sourceRecordingID: microphone.id,
                with: [embedding(microphone, "speaker-1", angle: 60), embedding(microphone, "speaker-2", angle: 180)]
            )
        }
        let model = AppModel(
            repository: repository,
            audio: VoiceTestMicrophone(),
            systemAudio: VoiceTestSystemAudio(),
            playback: VoiceTestPlayback(),
            speechToText: VoiceTestSpeech(),
            audioDirectory: audioDirectory,
            speechTurnDetector: VoiceTestDetector(),
            channelAlignmentAnalyzer: VoiceTestNoAlignment(),
            acousticLeakageAnalyzer: VoiceTestNoLeakage(),
            diarizationProvider: VoiceTestDiarizer()
        )
        XCTAssertNotNil(model.voiceprintStore, "the vault database keeps the voiceprints")
        return (model, repository, repository)
    }
}

private func storedMeeting(_ repository: SQLiteMeetingRepository) async throws -> Meeting {
    let meetings = try await repository.meetings()
    return try XCTUnwrap(meetings.first)
}

// MARK: - Fakes

/// Two call voices with synthetic embeddings.
private actor VoiceTestDiarizer: VoiceEmbeddingDiarizationProvider {
    nonisolated let identifier = "test.voice.diarizer"

    func diarize(_ request: DiarizationRequest) async throws -> [DiarizationTurn] {
        try await diarizeWithVoiceEmbeddings(request).turns
    }

    func diarizeWithVoiceEmbeddings(_ request: DiarizationRequest) async throws -> DiarizationOutput {
        let turns = [("speaker-1", 0.0, 12.0), ("speaker-2", 12.0, 20.0)].map { speaker, start, end in
            DiarizationTurn(
                meetingID: request.meetingID, startTime: start, endTime: end, sourceRecordingID: request.recording.id,
                providerIdentifier: identifier, temporarySpeakerID: speaker
            )
        }
        return DiarizationOutput(turns: turns, voiceEmbeddings: [
            "speaker-1": ([1, 0, 0, 0], 12),
            "speaker-2": ([0, 1, 0, 0], 8)
        ])
    }
}

private struct VoiceTestSpeech: SpeechToTextProvider {
    let identifier = "test.voice.speech"
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        TranscriptionOutput(segments: [])
    }
}

private struct VoiceTestDetector: SpeechTurnDetecting {
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] { [SpeechTurn(startTime: 0, endTime: 1)] }
}

private struct VoiceTestNoAlignment: AudioChannelAlignmentAnalyzing {
    func analyze(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference
    ) async throws -> ChannelAlignmentEstimate? { nil }
}

private struct VoiceTestNoLeakage: AcousticPlaybackLeakageAnalyzing {
    func similarities(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference,
        microphoneSegments: [TranscriptSegment],
        alignment: ChannelAlignmentEstimate
    ) async throws -> [UUID: Double] { [:] }
}

private final class VoiceTestMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { .granted }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "microphone.m4a", meetingTimelineOffset: 0)
    }
    func stop() { isRecording = false }
}

private final class VoiceTestSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio)
    }
    func stopSystemAudioCapture() async throws { isCapturing = false }
}

private final class VoiceTestPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}

/// Runs `beforeInsert` (a meeting deletion finishing) right before each
/// voiceprint insert, then forwards to the real store.
private struct DeleteBeforeInsertStore: VoiceprintStore {
    let base: SQLiteMeetingRepository
    let beforeInsert: @Sendable () async throws -> Void

    func voiceprints() async throws -> [Voiceprint] { try await base.voiceprints() }
    func addVoiceprint(_ voiceprint: Voiceprint, cap: Int) async throws -> VoiceDataWriteResult {
        try await beforeInsert()
        return try await base.addVoiceprint(voiceprint, cap: cap)
    }
    func deleteVoiceprints(personID: UUID) async throws { try await base.deleteVoiceprints(personID: personID) }
    func deleteVoiceprints(meetingID: UUID, sourceRecordingID: UUID, temporarySpeakerID: String) async throws {
        try await base.deleteVoiceprints(
            meetingID: meetingID, sourceRecordingID: sourceRecordingID, temporarySpeakerID: temporarySpeakerID
        )
    }
    func meetingVoiceEmbeddings(meetingID: UUID) async throws -> [MeetingVoiceEmbedding] {
        try await base.meetingVoiceEmbeddings(meetingID: meetingID)
    }
    func replaceMeetingVoiceEmbeddings(
        meetingID: UUID, sourceRecordingID: UUID, with embeddings: [MeetingVoiceEmbedding]
    ) async throws -> VoiceDataWriteResult {
        try await base.replaceMeetingVoiceEmbeddings(meetingID: meetingID, sourceRecordingID: sourceRecordingID, with: embeddings)
    }
}
