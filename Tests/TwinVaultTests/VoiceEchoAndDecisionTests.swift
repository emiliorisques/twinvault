import Foundation
import SQLite3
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

    // MARK: Review r1: the partner gives both signals

    func testPartnerThatBarelyOverlapsIsNotPaired() {
        // Room voice 0–10 s. Call X 0–9.8 s sounds like somebody else; call Y
        // 9.8–10 s sounds similar (0.65) but coincides only at the very end.
        let similar = acos(0.65) * 180 / .pi
        let meeting = Meeting(
            id: meetingID, title: "Eco", audioRecordings: [microphone, system],
            diarizationTurns: [
                turn(microphone, "speaker-1", 0, 10),
                turn(system, "speaker-1", 0, 9.8), turn(system, "speaker-2", 9.8, 10)
            ],
            status: .completed
        )
        let embeddings = [
            embedding(microphone, "speaker-1", angle: 0),
            embedding(system, "speaker-1", angle: 90), embedding(system, "speaker-2", angle: similar)
        ]
        XCTAssertTrue(VoiceNaming.acousticEchoPairs(in: meeting, embeddings: embeddings).isEmpty)
        XCTAssertTrue(VoiceNaming.items(
            for: meeting, persons: [], embeddings: embeddings, voiceprints: [], previouslyAssignedPersonIDs: []
        ).contains { $0.voice == ownerVoice }, "the room person is still asked about")

        // The voice that coincides is also the similar one: paired with it.
        let both = [
            embedding(microphone, "speaker-1", angle: 0),
            embedding(system, "speaker-1", angle: similar), embedding(system, "speaker-2", angle: 90)
        ]
        XCTAssertEqual(
            VoiceNaming.acousticEchoPairs(in: meeting, embeddings: both),
            [ownerVoice: MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-1")]
        )
    }

    // MARK: Review r1: no voiceprint after «No es una voz» or a removed name

    func testInsertPendingAcrossNotAVoiceLeavesNoVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana")
        try await fixture.repository.save(ana)
        let model = fixture.model
        let meetingID = self.meetingID
        let voice = micVoice
        let store = PausedInsertStore(base: fixture.repository)
        store.beforeInsert = {
            // While the insert is pending: the name is removed and the voice
            // is marked «No es una voz».
            await model.unlinkSpeakerFromPerson(meetingID: meetingID, sourceRecordingID: voice.sourceRecordingID, temporarySpeakerID: voice.speakerID)
            await model.markVoiceAsNotAVoice(meetingID: meetingID, voice: voice)
        }
        model.voiceprintStore = store
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        await model.nameVoice(meetingID: meetingID, voice: voice, personID: ana.id)

        XCTAssertEqual(store.results, [.sourceVoiceNoLongerNamed])
        XCTAssertNil(model.errorMessage)
        let prints = try await fixture.repository.voiceprints()
        XCTAssertTrue(prints.isEmpty, "the late insert is refused")
        let stored = try await storedMeeting(fixture.repository)
        XCTAssertTrue(VoiceNaming.isNotAVoice(voice, in: stored))
        XCTAssertNil(VoiceNaming.assignedPersonID(of: voice, in: stored))
    }

    func testInsertPendingAcrossARemovedNameLeavesNoVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana")
        try await fixture.repository.save(ana)
        let model = fixture.model
        let meetingID = self.meetingID
        let voice = micVoice
        let store = PausedInsertStore(base: fixture.repository)
        store.beforeInsert = {
            await model.unlinkSpeakerFromPerson(meetingID: meetingID, sourceRecordingID: voice.sourceRecordingID, temporarySpeakerID: voice.speakerID)
        }
        model.voiceprintStore = store
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        await model.nameVoice(meetingID: meetingID, voice: voice, personID: ana.id)

        XCTAssertEqual(store.results, [.sourceVoiceNoLongerNamed])
        let prints = try await fixture.repository.voiceprints()
        XCTAssertTrue(prints.isEmpty)
    }

    func testRepositoryGuardsTheNamedVoiceInTheInsertAndDropsPrintsOnNotAVoice() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana"), bea = Person(displayName: "Bea")
        try await fixture.repository.save(ana)
        try await fixture.repository.save(bea)
        var meeting = try await storedMeeting(fixture.repository)
        let participant = MeetingParticipant(meetingID: meetingID, personID: ana.id)
        meeting.participants = [participant]
        meeting.speakerPersonAssignments = [MeetingSpeakerPersonAssignment(
            meetingID: meetingID, meetingParticipantID: participant.id,
            sourceRecordingID: microphone.id, canonicalTemporarySpeakerID: "speaker-2"
        )]
        try await fixture.repository.save(meeting)
        func print(_ person: Person) -> Voiceprint {
            Voiceprint(personID: person.id, vector: vector(10), sourceMeetingID: meetingID,
                       sourceRecordingID: microphone.id, sourceTemporarySpeakerID: "speaker-2")
        }
        // Named as Ana: saved. Not named as Bea: refused.
        let saved = try await fixture.repository.replaceVoiceprintOfNamedVoice(print(ana), cap: 12)
        XCTAssertEqual(saved, .saved)
        let otherPerson = try await fixture.repository.replaceVoiceprintOfNamedVoice(print(bea), cap: 12)
        XCTAssertEqual(otherPerson, .sourceVoiceNoLongerNamed)

        // The save that records «No es una voz» removes the voice's prints,
        // and later inserts are refused even with the assignment present.
        meeting.voiceNamingDecisions = [VoiceNamingDecision(
            meetingID: meetingID, sourceRecordingID: microphone.id, speakerID: "speaker-2", kind: .notAVoice
        )]
        try await fixture.repository.save(meeting)
        let afterMark = try await fixture.repository.voiceprints()
        XCTAssertTrue(afterMark.isEmpty)
        let late = try await fixture.repository.replaceVoiceprintOfNamedVoice(print(ana), cap: 12)
        XCTAssertEqual(late, .sourceVoiceNoLongerNamed)
        let none = try await fixture.repository.voiceprints()
        XCTAssertTrue(none.isEmpty)

        // A voiceprint with no source voice is not restricted.
        let free = try await fixture.repository.replaceVoiceprintOfNamedVoice(Voiceprint(personID: bea.id, vector: vector(0)), cap: 12)
        XCTAssertEqual(free, .saved)
    }

    func testInMemoryStoreMirrorsTheNamedVoiceGuard() async {
        let refusing = InMemoryVoiceprintStore(sourceVoiceIsNamed: { _ in false })
        let print = Voiceprint(personID: UUID(), vector: vector(0), sourceMeetingID: meetingID,
                               sourceRecordingID: microphone.id, sourceTemporarySpeakerID: "speaker-2")
        let refused = await refusing.replaceVoiceprintOfNamedVoice(print, cap: 12)
        XCTAssertEqual(refused, .sourceVoiceNoLongerNamed)
        let refusedPrints = await refusing.voiceprints()
        XCTAssertTrue(refusedPrints.isEmpty)
        let accepting = InMemoryVoiceprintStore()
        let accepted = await accepting.replaceVoiceprintOfNamedVoice(print, cap: 12)
        XCTAssertEqual(accepted, .saved)
        var meeting = makeMeeting()
        XCTAssertFalse(VoiceNaming.voiceprintSourceIsStillNamed(print, in: meeting), "not named")
        let participant = MeetingParticipant(meetingID: meetingID, personID: print.personID)
        meeting.participants = [participant]
        meeting.speakerPersonAssignments = [MeetingSpeakerPersonAssignment(
            meetingID: meetingID, meetingParticipantID: participant.id,
            sourceRecordingID: microphone.id, canonicalTemporarySpeakerID: "speaker-2"
        )]
        XCTAssertTrue(VoiceNaming.voiceprintSourceIsStillNamed(print, in: meeting))
        meeting.voiceNamingDecisions = [VoiceNamingDecision(
            meetingID: meetingID, sourceRecordingID: microphone.id, speakerID: "speaker-2", kind: .notAVoice
        )]
        XCTAssertFalse(VoiceNaming.voiceprintSourceIsStillNamed(print, in: meeting))
    }

    // MARK: Review r1: decisions follow a merge

    private func merge(_ source: String, into target: String) -> [SpeakerClusterCorrection] {
        [SpeakerClusterCorrection(
            meetingID: meetingID, sourceRecordingID: system.id,
            sourceTemporarySpeakerID: source, canonicalTemporarySpeakerID: target
        )]
    }

    private func decision(_ kind: VoiceNamingDecision.Kind, _ speaker: String, _ other: String? = nil) -> VoiceNamingDecision {
        VoiceNamingDecision(meetingID: meetingID, sourceRecordingID: system.id, speakerID: speaker, otherSpeakerID: other, kind: kind)
    }

    private func summary(_ decisions: [VoiceNamingDecision]) -> [String] {
        decisions.map { "\($0.kind.rawValue):\($0.speakerID)\($0.otherSpeakerID.map { "/" + $0 } ?? "")" }.sorted()
    }

    func testDistinctVoicesAreRemappedDedupedAndDroppedOnMerge() {
        var meeting = makeMeeting()
        // speaker-2 (A) is merged into speaker-1 (C); speaker-3 is B.
        meeting.voiceNamingDecisions = [decision(.distinctVoices, "speaker-2", "speaker-3")]
        XCTAssertEqual(summary(VoiceNaming.decisionsAfterRegrouping(
            in: meeting, recordingID: system.id, corrections: merge("speaker-2", into: "speaker-1")
        )), ["distinctVoices:speaker-1/speaker-3"], "A/B becomes C/B")

        meeting.voiceNamingDecisions = [
            decision(.distinctVoices, "speaker-2", "speaker-3"), decision(.distinctVoices, "speaker-3", "speaker-1")
        ]
        XCTAssertEqual(summary(VoiceNaming.decisionsAfterRegrouping(
            in: meeting, recordingID: system.id, corrections: merge("speaker-2", into: "speaker-1")
        )).count, 1, "A/B and B/C become one C/B")

        meeting.voiceNamingDecisions = [decision(.distinctVoices, "speaker-2", "speaker-1")]
        XCTAssertTrue(VoiceNaming.decisionsAfterRegrouping(
            in: meeting, recordingID: system.id, corrections: merge("speaker-2", into: "speaker-1")
        ).isEmpty, "A/C becomes C/C: meaningless, dropped")
    }

    func testNotAVoiceSurvivesAMergeOnlyWhenBothVoicesHadIt() {
        var meeting = makeMeeting()
        let corrections = merge("speaker-2", into: "speaker-1")
        // A was «No es una voz», C is a real voice: the merged voice is a voice.
        meeting.voiceNamingDecisions = [decision(.notAVoice, "speaker-2")]
        XCTAssertTrue(VoiceNaming.decisionsAfterRegrouping(in: meeting, recordingID: system.id, corrections: corrections).isEmpty)
        // The target was «No es una voz» and the merged-in voice is real.
        meeting.voiceNamingDecisions = [decision(.notAVoice, "speaker-1")]
        XCTAssertTrue(VoiceNaming.decisionsAfterRegrouping(in: meeting, recordingID: system.id, corrections: corrections).isEmpty)
        // Both were «No es una voz»: kept once, on the merged voice.
        meeting.voiceNamingDecisions = [decision(.notAVoice, "speaker-1"), decision(.notAVoice, "speaker-2")]
        XCTAssertEqual(summary(VoiceNaming.decisionsAfterRegrouping(
            in: meeting, recordingID: system.id, corrections: corrections
        )), ["notAVoice:speaker-1"])
        // Other voices and other recordings are untouched.
        let micDecision = VoiceNamingDecision(meetingID: meetingID, sourceRecordingID: microphone.id, speakerID: "speaker-2", kind: .notNow)
        meeting.voiceNamingDecisions = [decision(.notAVoice, "speaker-3"), micDecision]
        XCTAssertEqual(
            VoiceNaming.decisionsAfterRegrouping(in: meeting, recordingID: system.id, corrections: corrections),
            meeting.voiceNamingDecisions
        )
    }

    func testMergingInTheAppRemapsAndResolvesDecisions() async throws {
        let fixture = try await makeModel(micEchoAngle: 180, extraCallSpeaker: true)
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        let split = try XCTUnwrap(fixture.model.voiceSplitSuggestions(meetingID: meetingID).first)
        await fixture.model.markVoicesDistinct(meetingID: meetingID, split: split)          // speaker-2 / speaker-4
        await fixture.model.markVoiceAsNotAVoice(meetingID: meetingID, voice: MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-3"))
        // speaker-2 into speaker-1; speaker-3 («No es una voz») into speaker-1 (real).
        await fixture.model.mergeTemporarySpeaker(
            meetingID: meetingID, sourceRecordingID: system.id, sourceTemporarySpeakerID: "speaker-2", into: "speaker-1"
        )
        await fixture.model.mergeTemporarySpeaker(
            meetingID: meetingID, sourceRecordingID: system.id, sourceTemporarySpeakerID: "speaker-3", into: "speaker-1"
        )
        XCTAssertNil(fixture.model.errorMessage)
        let stored = try await storedMeeting(fixture.repository)
        XCTAssertEqual(summary(stored.voiceNamingDecisions), ["distinctVoices:speaker-1/speaker-4"])
    }

    // MARK: Review r2: a refused «No es una voz» deletes nothing

    func testMarkResumingAfterTheVoiceWasNamedKeepsItsVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana")
        try await fixture.repository.save(ana)
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        // The model still shows the voice unnamed: «No es una voz» starts.
        // Before it resumes, the naming and its voiceprint insert complete.
        var named = try await storedMeeting(fixture.repository)
        let participant = MeetingParticipant(meetingID: meetingID, personID: ana.id)
        named.participants = [participant]
        named.speakerPersonAssignments = [MeetingSpeakerPersonAssignment(
            meetingID: meetingID, meetingParticipantID: participant.id,
            sourceRecordingID: microphone.id, canonicalTemporarySpeakerID: "speaker-2"
        )]
        try await fixture.repository.save(named)
        let inserted = try await fixture.repository.replaceVoiceprintOfNamedVoice(
            Voiceprint(personID: ana.id, vector: vector(180), sourceMeetingID: meetingID,
                       sourceRecordingID: microphone.id, sourceTemporarySpeakerID: "speaker-2"),
            cap: 12
        )
        XCTAssertEqual(inserted, .saved)

        await fixture.model.markVoiceAsNotAVoice(meetingID: meetingID, voice: micVoice)

        let stored = try await storedMeeting(fixture.repository)
        XCTAssertEqual(VoiceNaming.assignedPersonID(of: micVoice, in: stored), ana.id, "still named")
        XCTAssertFalse(VoiceNaming.isNotAVoice(micVoice, in: stored), "no decision")
        let prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.map(\.sourceTemporarySpeakerID), ["speaker-2"], "its voiceprint stays")
    }

    func testNormalMarkDeletesTheVoicesVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana")
        try await fixture.repository.save(ana)
        // A stray voiceprint from the (unnamed) voice, and one from another voice.
        for speaker in ["speaker-2", "speaker-1"] {
            try await fixture.repository.addVoiceprint(
                Voiceprint(personID: ana.id, vector: vector(0), sourceMeetingID: meetingID,
                           sourceRecordingID: microphone.id, sourceTemporarySpeakerID: speaker),
                cap: 12
            )
        }
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        await fixture.model.markVoiceAsNotAVoice(meetingID: meetingID, voice: micVoice)

        let stored = try await storedMeeting(fixture.repository)
        XCTAssertTrue(VoiceNaming.isNotAVoice(micVoice, in: stored))
        let prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.map(\.sourceTemporarySpeakerID), ["speaker-1"], "only the marked voice's print goes")
        XCTAssertEqual(fixture.model.voiceprints.map(\.sourceTemporarySpeakerID), ["speaker-1"])
    }

    // MARK: Review r3: no stale step deletes a newer name's voiceprint

    func testUnlinkResumingAfterARenameKeepsTheNewVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana"), bea = Person(displayName: "Bea")
        try await fixture.repository.save(ana)
        try await fixture.repository.save(bea)
        let model = fixture.model
        let meetingID = self.meetingID
        let voice = micVoice
        let store = PausedInsertStore(base: fixture.repository)
        model.voiceprintStore = store
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        await model.nameVoice(meetingID: meetingID, voice: voice, personID: ana.id)
        var prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.map(\.personID), [ana.id])

        // The unlink is saved; before its prune runs, the voice is named Bea
        // and Bea's voiceprint is stored.
        store.beforePrune = {
            await model.nameVoice(meetingID: meetingID, voice: voice, personID: bea.id)
        }
        await model.unlinkSpeakerFromPerson(meetingID: meetingID, sourceRecordingID: voice.sourceRecordingID, temporarySpeakerID: voice.speakerID)

        let stored = try await storedMeeting(fixture.repository)
        XCTAssertEqual(VoiceNaming.assignedPersonID(of: voice, in: stored), bea.id)
        prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.map(\.personID), [bea.id], "Bea's voiceprint survives; Ana's is gone")
    }

    func testUnlinkStillRemovesTheUnlinkedPersonsVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana")
        try await fixture.repository.save(ana)
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        await fixture.model.nameVoice(meetingID: meetingID, voice: micVoice, personID: ana.id)
        await fixture.model.unlinkSpeakerFromPerson(meetingID: meetingID, sourceRecordingID: microphone.id, temporarySpeakerID: "speaker-2")
        let prints = try await fixture.repository.voiceprints()
        XCTAssertTrue(prints.isEmpty)
    }

    func testStaleNamingDoesNotDeleteALaterNamingsVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana"), bea = Person(displayName: "Bea")
        try await fixture.repository.save(ana)
        try await fixture.repository.save(bea)
        let model = fixture.model
        let meetingID = self.meetingID
        let voice = micVoice
        let store = PausedInsertStore(base: fixture.repository)
        // Naming as Ana is pending before its voiceprint; meanwhile the voice
        // is switched to Bea and Bea's voiceprint is saved.
        store.beforeInsert = {
            await model.nameVoice(meetingID: meetingID, voice: voice, personID: bea.id)
        }
        model.voiceprintStore = store
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        await model.nameVoice(meetingID: meetingID, voice: voice, personID: ana.id)

        XCTAssertEqual(store.results, [.saved, .sourceVoiceNoLongerNamed], "Bea's saved, then Ana's refused")
        let stored = try await storedMeeting(fixture.repository)
        XCTAssertEqual(VoiceNaming.assignedPersonID(of: voice, in: stored), bea.id)
        let prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.map(\.personID), [bea.id], "Bea's voiceprint is intact; Ana gets nothing")
    }

    func testRenamingReplacesTheVoicesEarlierVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana"), bea = Person(displayName: "Bea")
        try await fixture.repository.save(ana)
        try await fixture.repository.save(bea)
        await fixture.model.load()
        await fixture.model.loadVoiceData(meetingID: meetingID)
        await fixture.model.nameVoice(meetingID: meetingID, voice: micVoice, personID: ana.id)
        await fixture.model.nameVoice(meetingID: meetingID, voice: micVoice, personID: bea.id)
        let prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.map(\.personID), [bea.id])
    }

    func testInMemoryStoreMirrorsReplaceAndPrune() async {
        let ana = UUID(), bea = UUID()
        func print(_ person: UUID) -> Voiceprint {
            Voiceprint(personID: person, vector: vector(0), sourceMeetingID: meetingID,
                       sourceRecordingID: microphone.id, sourceTemporarySpeakerID: "speaker-2")
        }
        // The voice is named Bea.
        let store = InMemoryVoiceprintStore(sourceVoiceIsNamed: { $0.personID == bea })
        let beaResult = await store.replaceVoiceprintOfNamedVoice(print(bea), cap: 12)
        XCTAssertEqual(beaResult, .saved)
        let anaResult = await store.replaceVoiceprintOfNamedVoice(print(ana), cap: 12)
        XCTAssertEqual(anaResult, .sourceVoiceNoLongerNamed)
        var prints = await store.voiceprints()
        XCTAssertEqual(prints.map(\.personID), [bea], "a refused replace touches nothing")
        // A stale unlink of Ana, and even of Bea while she is still named: Bea's stays.
        await store.pruneVoiceprintsOfUnnamedVoice(meetingID: meetingID, voice: micVoice, generation: nil, personIDs: [ana, bea])
        prints = await store.voiceprints()
        XCTAssertEqual(prints.map(\.personID), [bea])
        let unnamed = InMemoryVoiceprintStore(sourceVoiceIsNamed: { _ in false })
        await unnamed.addVoiceprint(print(ana), cap: 12)
        await unnamed.pruneVoiceprintsOfUnnamedVoice(meetingID: meetingID, voice: micVoice, generation: nil, personIDs: [ana])
        let left = await unnamed.voiceprints()
        XCTAssertTrue(left.isEmpty)
    }

    // MARK: Review r4: diarization generations

    /// A model whose diarizer re-separates the microphone reusing the ids
    /// `speaker-1` and `speaker-2` for other voices (embeddings at 30°/210°).
    private func makeRediarizingModel() async throws -> Fixture {
        let fixture = try await makeModel(micEchoAngle: 180)
        let model = makeAppModel(
            repository: fixture.repository, audioDirectory: fixture.root.appending(path: "audio"),
            diarizer: EchoReusingDiarizer()
        )
        return Fixture(model: model, repository: fixture.repository, root: fixture.root, embeddings: fixture.embeddings)
    }

    func testReusedSpeakerIDAfterRediarizationNeverReachesTheOldVoiceprint() async throws {
        let fixture = try await makeRediarizingModel()
        let ana = Person(displayName: "Ana"), bea = Person(displayName: "Bea")
        try await fixture.repository.save(ana)
        try await fixture.repository.save(bea)
        let model = fixture.model
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        // Ana is named on the room's speaker-2 and on the call's speaker-1.
        await model.nameVoice(meetingID: meetingID, voice: micVoice, personID: ana.id)
        await model.nameVoice(meetingID: meetingID, voice: MeetingVoice(sourceRecordingID: system.id, speakerID: "speaker-1"), personID: ana.id)
        var prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(Set(prints.map(\.sourceRecordingID)), [microphone.id, system.id])
        XCTAssertTrue(prints.allSatisfy { $0.sourceDiarizationGeneration == nil }, "legacy: never diarized here")

        // The microphone is diarized again; speaker-2 is now another voice.
        await model.diarizeRecording(meetingID: meetingID, recordingID: microphone.id)
        XCTAssertNil(model.errorMessage)
        let generation = try XCTUnwrap(model.currentDiarizationGeneration(meetingID: meetingID, recordingID: microphone.id))
        prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.map(\.sourceRecordingID), [system.id], "the room's old voiceprint went with its diarization")

        // Naming the new speaker-2 Bea, then removing it and marking it «No
        // es una voz», only ever touches the new generation.
        await model.nameVoice(meetingID: meetingID, voice: micVoice, personID: bea.id)
        prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(Set(prints.map(\.personID)), [ana.id, bea.id])
        XCTAssertEqual(prints.first { $0.personID == bea.id }?.sourceDiarizationGeneration, generation)
        await model.unlinkSpeakerFromPerson(meetingID: meetingID, sourceRecordingID: microphone.id, temporarySpeakerID: "speaker-2")
        await model.markVoiceAsNotAVoice(meetingID: meetingID, voice: micVoice)
        XCTAssertNil(model.errorMessage)
        prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.map(\.personID), [ana.id])
        XCTAssertEqual(prints.map(\.sourceRecordingID), [system.id], "Ana's other voiceprint is untouched")
    }

    func testOldInsertResumedAfterRediarizationIsRejected() async throws {
        let fixture = try await makeRediarizingModel()
        let ana = Person(displayName: "Ana")
        try await fixture.repository.save(ana)
        let model = fixture.model
        let meetingID = self.meetingID
        let micID = microphone.id
        let voice = micVoice
        let store = PausedInsertStore(base: fixture.repository)
        // Naming Ana is pending; meanwhile the microphone is diarized again
        // and the reused speaker-2 is named Ana again.
        store.beforeInsert = {
            await model.diarizeRecording(meetingID: meetingID, recordingID: micID)
            await model.nameVoice(meetingID: meetingID, voice: voice, personID: ana.id)
        }
        model.voiceprintStore = store
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)
        await model.nameVoice(meetingID: meetingID, voice: voice, personID: ana.id)

        XCTAssertEqual(store.results, [.saved, .sourceDiarizationReplaced])
        let generation = model.currentDiarizationGeneration(meetingID: meetingID, recordingID: micID)
        XCTAssertNotNil(generation)
        let prints = try await fixture.repository.voiceprints()
        XCTAssertEqual(prints.count, 1, "the old insert left nothing")
        XCTAssertEqual(prints.first?.sourceDiarizationGeneration, generation)
        XCTAssertEqual(try XCTUnwrap(VoiceVector.cosine(prints[0].vector, vector(210))), 1, accuracy: 1e-5)
    }

    func testRediarizationInvalidatesTheRecordingsVoiceDataAtomically() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana")
        try await fixture.repository.save(ana)
        let repository = fixture.repository
        for recording in [microphone, system] {
            try await repository.addVoiceprint(
                Voiceprint(personID: ana.id, vector: vector(0), sourceMeetingID: meetingID,
                           sourceRecordingID: recording.id, sourceTemporarySpeakerID: "speaker-1"),
                cap: 12
            )
        }
        struct Abort: Error {}
        let micID = microphone.id
        let generation = UUID()
        // A save that fails after changing the generation changes nothing.
        do {
            _ = try await repository.acceptDiarization(
                meetingID: meetingID, recordingID: micID, expectedGeneration: nil, newGeneration: generation
            ) { _ in throw Abort() }
            XCTFail("expected the abort")
        } catch is Abort {}
        var prints = try await repository.voiceprints()
        XCTAssertEqual(prints.count, 2)
        var embeddings = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(Set(embeddings.map(\.sourceRecordingID)), [microphone.id, system.id])

        // The save that accepts the new diarization removes the recording's
        // voiceprints and embeddings in the same transaction.
        _ = try await repository.acceptDiarization(
            meetingID: meetingID, recordingID: micID, expectedGeneration: nil, newGeneration: generation
        ) { meeting in
            meeting.diarizationTurns.removeAll { $0.sourceRecordingID == micID }
        }
        prints = try await repository.voiceprints()
        XCTAssertEqual(prints.map(\.sourceRecordingID), [system.id], "other recordings are unaffected")
        embeddings = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(Set(embeddings.map(\.sourceRecordingID)), [system.id])

        // Embeddings of an older generation are refused; the current one is stamped.
        let stale = try await repository.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: micID, generation: UUID(),
            with: [embedding(microphone, "speaker-1", angle: 5)]
        )
        XCTAssertEqual(stale, .sourceDiarizationReplaced)
        let legacy = try await repository.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: micID, with: [embedding(microphone, "speaker-1", angle: 5)]
        )
        XCTAssertEqual(legacy, .sourceDiarizationReplaced, "legacy rows only while never re-diarized")
        let current = try await repository.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: micID, generation: generation,
            with: [embedding(microphone, "speaker-1", angle: 5)]
        )
        XCTAssertEqual(current, .saved)
        embeddings = try await repository.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(embeddings.first { $0.sourceRecordingID == micID }?.diarizationGeneration, generation)
        // The generation is local bookkeeping: not part of what is reviewed.
        let stored = try await storedMeeting(repository)
        XCTAssertEqual(stored.diarizationGeneration(for: micID), generation)
        var withoutGeneration = stored
        withoutGeneration.diarizationGenerations = []
        XCTAssertEqual(stored.reviewableContentFingerprint, withoutGeneration.reviewableContentFingerprint)
        XCTAssertEqual(stored.publishablePayloadFingerprint, withoutGeneration.publishablePayloadFingerprint)
    }

    func testRowsWrittenBeforeGenerationsLoadAsLegacy() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "TwinVaultEchoLegacy-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = VaultPaths(root: root)
        let ana = Person(displayName: "Ana")
        do {
            let repository = try SQLiteMeetingRepository(paths: paths)
            try await repository.save(ana)
            try await repository.save(makeMeeting())
        }
        // Turn the database into the previous schema and write rows as the
        // previous build did.
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.sqliteStore.path, &database), SQLITE_OK)
        func exec(_ sql: String) {
            XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(database)))
        }
        exec("ALTER TABLE voiceprints DROP COLUMN source_diarization_generation")
        exec("ALTER TABLE meeting_voice_embeddings DROP COLUMN diarization_generation")
        let vectorHex = VoiceVector.encode(vector(0)).map { String(format: "%02x", $0) }.joined()
        exec("""
            INSERT INTO voiceprints(id, person_id, vector, created_at, source_meeting_id, source_recording_id,
                source_temporary_speaker_id)
            VALUES('\(UUID().uuidString)', '\(ana.id.uuidString)', x'\(vectorHex)', 1, '\(meetingID.uuidString)',
                '\(microphone.id.uuidString)', 'speaker-1')
            """)
        exec("""
            INSERT INTO meeting_voice_embeddings(meeting_id, source_recording_id, temporary_speaker_id, vector, speech_duration)
            VALUES('\(meetingID.uuidString)', '\(microphone.id.uuidString)', 'speaker-1', x'\(vectorHex)', 10)
            """)
        sqlite3_close(database)

        let reopened = try SQLiteMeetingRepository(paths: paths)
        let prints = try await reopened.voiceprints()
        XCTAssertEqual(prints.count, 1)
        XCTAssertNil(prints.first?.sourceDiarizationGeneration, "legacy")
        let embeddings = try await reopened.meetingVoiceEmbeddings(meetingID: meetingID)
        XCTAssertEqual(embeddings.count, 1)
        XCTAssertNil(embeddings.first?.diarizationGeneration)
        // Legacy rows still behave as the recording's voice data until it is
        // diarized again: a guarded prune of the never re-diarized recording
        // reaches them.
        try await reopened.pruneVoiceprintsOfUnnamedVoice(
            meetingID: meetingID, voice: MeetingVoice(sourceRecordingID: microphone.id, speakerID: "speaker-1"),
            generation: nil, personIDs: [ana.id]
        )
        let pruned = try await reopened.voiceprints()
        XCTAssertTrue(pruned.isEmpty)
    }

    func testInMemoryStoreMirrorsGenerations() async {
        let current = UUID()
        let store = InMemoryVoiceprintStore(currentGeneration: { _, _ in current })
        let old = Voiceprint(personID: UUID(), vector: vector(0), sourceMeetingID: meetingID,
                             sourceRecordingID: microphone.id, sourceTemporarySpeakerID: "speaker-1")
        let refused = await store.replaceVoiceprintOfNamedVoice(old, cap: 12)
        XCTAssertEqual(refused, .sourceDiarizationReplaced)
        let stale = await store.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: microphone.id, generation: nil, with: [embedding(microphone, "speaker-1", angle: 0)]
        )
        XCTAssertEqual(stale, .sourceDiarizationReplaced)
        await store.addVoiceprint(old, cap: 12)
        await store.invalidateDiarization(meetingID: meetingID, recordingID: microphone.id, keeping: current)
        let prints = await store.voiceprints()
        XCTAssertTrue(prints.isEmpty)
    }

    // MARK: Review r5

    private func namedOnMicrophone(_ meeting: Meeting, _ person: Person) -> Meeting {
        var named = meeting
        let participant = MeetingParticipant(meetingID: meetingID, personID: person.id)
        named.participants = [participant]
        named.speakerPersonAssignments = [MeetingSpeakerPersonAssignment(
            meetingID: meetingID, meetingParticipantID: participant.id,
            sourceRecordingID: microphone.id, canonicalTemporarySpeakerID: "speaker-2"
        )]
        return named
    }

    func testStaleCopyCannotRestoreAnInvalidatedGeneration() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana")
        let repository = fixture.repository
        try await repository.save(ana)
        let micID = microphone.id
        let g1 = UUID(), g2 = UUID()
        _ = try await repository.acceptDiarization(meetingID: meetingID, recordingID: micID, expectedGeneration: nil, newGeneration: g1) { _ in }
        let copyG1 = namedOnMicrophone(try await storedMeeting(repository), ana)
        let model = fixture.model
        await model.load()   // the app holds the G1 copy too

        // Re-diarization to G2, the voice named Ana again and its voiceprint saved.
        _ = try await repository.acceptDiarization(meetingID: meetingID, recordingID: micID, expectedGeneration: g1, newGeneration: g2) { _ in }
        try await repository.save(namedOnMicrophone(try await storedMeeting(repository), ana))
        func print(_ generation: UUID) -> Voiceprint {
            Voiceprint(personID: ana.id, vector: vector(0), sourceMeetingID: meetingID, sourceRecordingID: micID,
                       sourceTemporarySpeakerID: "speaker-2", sourceDiarizationGeneration: generation)
        }
        let saved = try await repository.replaceVoiceprintOfNamedVoice(print(g2), cap: 12)
        XCTAssertEqual(saved, .saved)

        // Saving the G1 copy is rejected and deletes nothing.
        do {
            try await repository.save(copyG1)
            XCTFail("a stale copy must be rejected")
        } catch MeetingRepositoryError.staleDiarization {}
        let stored = try await storedMeeting(repository)
        XCTAssertEqual(stored.diarizationGeneration(for: micID), g2)
        var prints = try await repository.voiceprints()
        XCTAssertEqual(prints.map(\.sourceDiarizationGeneration), [g2])
        // A pending G1 insert is refused, and so is a diarization based on G1.
        let late = try await repository.replaceVoiceprintOfNamedVoice(print(g1), cap: 12)
        XCTAssertEqual(late, .sourceDiarizationReplaced)
        do {
            _ = try await repository.acceptDiarization(meetingID: meetingID, recordingID: micID, expectedGeneration: g1, newGeneration: UUID()) { _ in }
            XCTFail("a diarization based on an old generation must be rejected")
        } catch MeetingRepositoryError.staleDiarization {}
        // The app's own stale copy is refused too (naming shows an error).
        await model.nameVoice(meetingID: meetingID, voice: ownerVoice, personID: ana.id)
        XCTAssertNotNil(model.errorMessage)
        prints = try await repository.voiceprints()
        XCTAssertEqual(prints.map(\.sourceDiarizationGeneration), [g2])
        let after = try await storedMeeting(repository)
        XCTAssertNil(VoiceNaming.assignedPersonID(of: ownerVoice, in: after))
    }

    func testCachedEmbeddingOfAnOlderGenerationGivesNoVoiceprint() async throws {
        let fixture = try await makeModel(micEchoAngle: 180)
        let ana = Person(displayName: "Ana")
        let repository = fixture.repository
        try await repository.save(ana)
        let micID = microphone.id
        let g1 = UUID(), g2 = UUID()
        _ = try await repository.acceptDiarization(meetingID: meetingID, recordingID: micID, expectedGeneration: nil, newGeneration: g1) { _ in }
        let written = try await repository.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: micID, generation: g1,
            with: [embedding(microphone, "speaker-1", angle: 300), embedding(microphone, "speaker-2", angle: 180)]
        )
        XCTAssertEqual(written, .saved)
        let model = fixture.model
        await model.load()
        await model.loadVoiceData(meetingID: meetingID)   // the cache holds G1

        // G2 reuses the ids; no G2 embedding exists yet. The app reloads the
        // meeting (G2) but keeps its G1 cache.
        _ = try await repository.acceptDiarization(meetingID: meetingID, recordingID: micID, expectedGeneration: g1, newGeneration: g2) { _ in }
        await model.load()
        let g2Meeting = try await storedMeeting(repository)
        let staleCache = [MeetingVoiceEmbedding(
            meetingID: meetingID, sourceRecordingID: micID, temporarySpeakerID: "speaker-2",
            vector: vector(180), speechDuration: 10, diarizationGeneration: g1
        )]
        XCTAssertNil(VoiceNaming.embedding(of: micVoice, in: g2Meeting, embeddings: staleCache))

        await model.nameVoice(meetingID: meetingID, voice: micVoice, personID: ana.id)
        XCTAssertNil(model.errorMessage)
        let stored = try await storedMeeting(repository)
        XCTAssertEqual(VoiceNaming.assignedPersonID(of: micVoice, in: stored), ana.id, "the name is kept")
        let prints = try await repository.voiceprints()
        XCTAssertTrue(prints.isEmpty, "no voiceprint from a G1 vector stamped as G2")
    }

    func testColumnMigrationWaitsForAnotherProcessThatAddsThemFirst() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "TwinVaultEchoRace-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = VaultPaths(root: root)
        do {
            let repository = try SQLiteMeetingRepository(paths: paths)
            try await repository.save(makeMeeting())
        }
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.sqliteStore.path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        sqlite3_busy_timeout(other, 5_000)
        func exec(_ sql: String) {
            XCTAssertEqual(sqlite3_exec(other, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(other)))
        }
        // The previous schema; then the other process starts migrating and
        // holds the write lock.
        exec("ALTER TABLE voiceprints DROP COLUMN source_diarization_generation")
        exec("ALTER TABLE meeting_voice_embeddings DROP COLUMN diarization_generation")
        exec("BEGIN IMMEDIATE")
        let opening = Task.detached {
            let repository = try SQLiteMeetingRepository(paths: paths)
            return try await repository.voiceprints().count
        }
        try await Task.sleep(for: .milliseconds(400))
        exec("ALTER TABLE voiceprints ADD COLUMN source_diarization_generation TEXT")
        exec("ALTER TABLE meeting_voice_embeddings ADD COLUMN diarization_generation TEXT")
        exec("COMMIT")
        // This build re-checks under the lock instead of adding them twice.
        let count = try await opening.value
        XCTAssertEqual(count, 0)
        // Two builds opening at once both succeed.
        async let first = Task.detached { try await SQLiteMeetingRepository(paths: paths).voiceprints().count }.value
        async let second = Task.detached { try await SQLiteMeetingRepository(paths: paths).voiceprints().count }.value
        let both = try await [first, second]
        XCTAssertEqual(both, [0, 0])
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

    private func makeAppModel(
        repository: SQLiteMeetingRepository, audioDirectory: URL,
        diarizer: any DiarizationProvider = EchoTestDiarizer()
    ) -> AppModel {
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
            diarizationProvider: diarizer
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

/// Runs `beforeInsert` right before the named-voice voiceprint insert (the
/// owner acting while it is pending), then forwards to the real store.
@MainActor
private final class PausedInsertStore: VoiceprintStore, @unchecked Sendable {
    let base: SQLiteMeetingRepository
    var beforeInsert: (@MainActor () async -> Void)?
    /// Runs right before the unlink's voiceprint prune (once it is set).
    var beforePrune: (@MainActor () async -> Void)?
    private(set) var results: [VoiceDataWriteResult] = []

    init(base: SQLiteMeetingRepository) { self.base = base }

    nonisolated func voiceprints() async throws -> [Voiceprint] { try await base.voiceprints() }
    nonisolated func addVoiceprint(_ voiceprint: Voiceprint, cap: Int) async throws -> VoiceDataWriteResult {
        try await base.addVoiceprint(voiceprint, cap: cap)
    }
    func replaceVoiceprintOfNamedVoice(_ voiceprint: Voiceprint, cap: Int) async throws -> VoiceDataWriteResult {
        let hook = beforeInsert
        beforeInsert = nil   // once: the owner's actions inside it run unhooked
        await hook?()
        let result = try await base.replaceVoiceprintOfNamedVoice(voiceprint, cap: cap)
        results.append(result)
        return result
    }
    func pruneVoiceprintsOfUnnamedVoice(meetingID: UUID, voice: MeetingVoice, generation: UUID?, personIDs: Set<UUID>) async throws {
        let hook = beforePrune
        beforePrune = nil
        await hook?()
        try await base.pruneVoiceprintsOfUnnamedVoice(meetingID: meetingID, voice: voice, generation: generation, personIDs: personIDs)
    }
    nonisolated func deleteVoiceprints(personID: UUID) async throws { try await base.deleteVoiceprints(personID: personID) }
    nonisolated func deleteVoiceprints(meetingID: UUID, sourceRecordingID: UUID, temporarySpeakerID: String) async throws {
        try await base.deleteVoiceprints(meetingID: meetingID, sourceRecordingID: sourceRecordingID, temporarySpeakerID: temporarySpeakerID)
    }
    nonisolated func meetingVoiceEmbeddings(meetingID: UUID) async throws -> [MeetingVoiceEmbedding] {
        try await base.meetingVoiceEmbeddings(meetingID: meetingID)
    }
    nonisolated func replaceMeetingVoiceEmbeddings(
        meetingID: UUID, sourceRecordingID: UUID, with embeddings: [MeetingVoiceEmbedding]
    ) async throws -> VoiceDataWriteResult {
        try await base.replaceMeetingVoiceEmbeddings(meetingID: meetingID, sourceRecordingID: sourceRecordingID, with: embeddings)
    }
    nonisolated func replaceMeetingVoiceEmbeddings(
        meetingID: UUID, sourceRecordingID: UUID, generation: UUID?, with embeddings: [MeetingVoiceEmbedding]
    ) async throws -> VoiceDataWriteResult {
        try await base.replaceMeetingVoiceEmbeddings(
            meetingID: meetingID, sourceRecordingID: sourceRecordingID, generation: generation, with: embeddings
        )
    }
}

/// Re-separates a recording reusing `speaker-1`/`speaker-2` for other voices.
private struct EchoReusingDiarizer: VoiceEmbeddingDiarizationProvider {
    let identifier = "test.echo.reusing"
    func diarize(_ request: DiarizationRequest) async throws -> [DiarizationTurn] {
        try await diarizeWithVoiceEmbeddings(request).turns
    }
    func diarizeWithVoiceEmbeddings(_ request: DiarizationRequest) async throws -> DiarizationOutput {
        let turns = [("speaker-1", 0.0, 10.0), ("speaker-2", 10.3, 19.8)].map { speaker, start, end in
            DiarizationTurn(
                meetingID: request.meetingID, startTime: start, endTime: end, sourceRecordingID: request.recording.id,
                providerIdentifier: identifier, temporarySpeakerID: speaker
            )
        }
        func vector(_ degrees: Double) -> [Float] {
            let radians = degrees * .pi / 180
            return [Float(cos(radians)), Float(sin(radians)), 0, 0, 0, 0, 0, 0]
        }
        return DiarizationOutput(turns: turns, voiceEmbeddings: [
            "speaker-1": (vector(30), 10), "speaker-2": (vector(210), 9.5)
        ])
    }
}
