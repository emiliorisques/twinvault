import AVFoundation
import Foundation
import XCTest
@testable import TwinVault

/// Codex P1-2: deleting a meeting while a manual diarization or
/// transcription runs must not let that work recreate the meeting with its
/// audio gone. Fakes only; nothing reaches the real Trash.
@MainActor
final class MeetingDeletionTests: XCTestCase {
    private var root: URL!
    private var audioDirectory: URL { root.appending(path: "audio") }
    private var trash: URL { root.appending(path: "trash") }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "tv-delete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeModel(
        repository: DeletionTestRepository,
        speechToText: any SpeechToTextProvider = DeletionInstantSpeechToText(),
        diarizer: (any DiarizationProvider)? = nil
    ) -> AppModel {
        let model = AppModel(
            repository: repository,
            audio: DeletionMicrophone(),
            systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(),
            speechToText: speechToText,
            audioDirectory: audioDirectory,
            speechTurnDetector: DeletionSpeechDetector(),
            diarizationProvider: diarizer
        )
        let trash = self.trash
        model.fileOperations = MeetingFileOperations(
            trashItem: { url in
                try FileManager.default.moveItem(at: url, to: trash.appending(path: url.lastPathComponent))
            },
            removeItem: { try FileManager.default.removeItem(at: $0) }
        )
        return model
    }

    /// A finished meeting with microphone and system audio files on disk.
    private func storedMeeting(in repository: DeletionTestRepository) async throws -> Meeting {
        let id = UUID()
        let microphone = AudioRecordingReference(meetingID: id, relativePath: "\(id)-mic.m4a", channel: .microphone)
        let system = AudioRecordingReference(meetingID: id, relativePath: "\(id)-system.m4a", channel: .systemAudio)
        for recording in [microphone, system] {
            try Data("audio".utf8).write(to: audioDirectory.appending(path: recording.relativePath))
        }
        let meeting = Meeting(
            id: id, title: "Para borrar", audioRecordings: [microphone, system],
            diarizationTurns: [DiarizationTurn(
                meetingID: id, startTime: 0, endTime: 1, sourceRecordingID: system.id, temporarySpeakerID: "old"
            )],
            status: .completed
        )
        await repository.save(meeting)
        return meeting
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            await Task.yield()
        }
        XCTFail("Condition not reached")
    }

    func testDeletingDuringDetectSpeakersAgainDoesNotResurrectTheMeeting() async throws {
        let repository = DeletionTestRepository()
        let gate = DeletionGate()
        let model = makeModel(repository: repository, diarizer: GatedDiarizer(gate: gate))
        let meeting = try await storedMeeting(in: repository)
        await model.load()

        model.startDiarization(meetingID: meeting.id)
        await waitUntil { await gate.arrivals() == 1 }
        XCTAssertEqual(model.activeWork(for: meeting.id), .diarizing(model.diarizationActivity))
        XCTAssertTrue(model.canDeleteMeeting(meeting.id), "deletion cancels the work instead of refusing")

        let deletion = Task { await model.deleteMeeting(meetingID: meeting.id) }
        await waitUntil { model.isDeletingMeeting(meeting.id) }
        // While it is being deleted nothing else may start for it.
        model.startMeetingTranscription(meetingID: meeting.id)
        XCTAssertNil(model.transcriptionTaskMeetingID)
        XCTAssertFalse(model.canDeleteMeeting(meeting.id))

        // The model ignores cancellation and finishes with fresh turns.
        await gate.open()
        await deletion.value

        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isDeletingMeeting(meeting.id))
        for _ in 0..<50 { await Task.yield() }
        let stored = await repository.meeting(id: meeting.id)
        XCTAssertNil(stored, "the late diarization must not recreate the meeting")
        XCTAssertFalse(model.meetings.contains { $0.id == meeting.id })
        for recording in meeting.audioRecordings {
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: audioDirectory.appending(path: recording.relativePath).path
            ))
        }
        let trashed = try FileManager.default.contentsOfDirectory(atPath: trash.path)
        XCTAssertEqual(trashed.count, 1)
    }

    func testDeletingDuringManualTranscriptionDoesNotResurrectTheMeeting() async throws {
        let repository = DeletionTestRepository()
        let gate = DeletionGate()
        let model = makeModel(repository: repository, speechToText: GatedSpeechToText(gate: gate))
        let meeting = try await storedMeeting(in: repository)
        await model.load()

        model.startMeetingTranscription(meetingID: meeting.id)
        await waitUntil { await gate.arrivals() == 1 }
        guard case .transcribing = model.activeWork(for: meeting.id) else {
            return XCTFail("transcription should be the active work")
        }

        let deletion = Task { await model.deleteMeeting(meetingID: meeting.id) }
        await waitUntil { model.isDeletingMeeting(meeting.id) }
        let approved = await model.approveMeeting(meetingID: meeting.id)
        XCTAssertFalse(approved)
        await gate.open()
        await deletion.value

        for _ in 0..<50 { await Task.yield() }
        let stored = await repository.meeting(id: meeting.id)
        XCTAssertNil(stored)
        XCTAssertFalse(model.meetings.contains { $0.id == meeting.id })
        XCTAssertNil(model.transcriptionTaskMeetingID)
    }

    /// Codex r4: a model that ignores cancellation must not keep the
    /// deletion waiting forever.
    func testDeletionGivesUpAfterTheTimeoutAndKeepsLateWritesBlocked() async throws {
        let repository = DeletionTestRepository()
        let gate = DeletionGate()
        let model = makeModel(repository: repository, diarizer: GatedDiarizer(gate: gate))
        model.deletionWorkTimeout = .milliseconds(100)
        let meeting = try await storedMeeting(in: repository)
        await model.load()

        model.startDiarization(meetingID: meeting.id)
        await waitUntil { await gate.arrivals() == 1 }
        let started = ContinuousClock.now
        await model.deleteMeeting(meetingID: meeting.id)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))

        XCTAssertTrue(model.errorMessage?.hasPrefix("No se ha borrado nada") == true)
        XCTAssertFalse(model.isDeletingMeeting(meeting.id), "no «Borrando…» left behind")
        let stillThere = await repository.meeting(id: meeting.id)
        XCTAssertNotNil(stillThere)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty)
        XCTAssertTrue(model.lingeringWorkMeetingIDs.contains(meeting.id))

        // While the cancelled work still runs, nothing is saved for it.
        let system = try XCTUnwrap(meeting.audioRecordings.first { $0.channel == .systemAudio })
        await model.assignTemporarySpeakerName(
            meetingID: meeting.id, sourceRecordingID: system.id, temporarySpeakerID: "old", displayName: "Ana"
        )
        let blocked = await repository.meeting(id: meeting.id)
        XCTAssertTrue(blocked?.speakerLabels.isEmpty == true)

        await gate.open()
        await waitUntil { !model.lingeringWorkMeetingIDs.contains(meeting.id) }
        let afterwards = await repository.meeting(id: meeting.id)
        XCTAssertEqual(afterwards?.diarizationTurns.map(\.temporarySpeakerID), ["old"], "the cancelled result was not saved")
        await model.deleteMeeting(meetingID: meeting.id)
        let deleted = await repository.meeting(id: meeting.id)
        XCTAssertNil(deleted)
    }

    /// Work that no task tracks (called directly) cannot be cancelled: the
    /// deletion refuses and leaves everything in place.
    func testUntrackedWorkMakesTheDeletionRefuseWithoutLosingAnything() async throws {
        let repository = DeletionTestRepository()
        let gate = DeletionGate()
        let model = makeModel(repository: repository, diarizer: GatedDiarizer(gate: gate))
        let meeting = try await storedMeeting(in: repository)
        await model.load()
        let system = try XCTUnwrap(meeting.audioRecordings.first { $0.channel == .systemAudio })

        let direct = Task { await model.diarizeRecording(meetingID: meeting.id, recordingID: system.id) }
        await waitUntil { await gate.arrivals() == 1 }
        await model.deleteMeeting(meetingID: meeting.id)

        XCTAssertNotNil(model.errorMessage)
        let stillThere = await repository.meeting(id: meeting.id)
        XCTAssertNotNil(stillThere)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty)
        await gate.open()
        await direct.value
        let afterwards = await repository.meeting(id: meeting.id)
        XCTAssertEqual(afterwards?.diarizationTurns.first?.temporarySpeakerID, "new")
    }
}

/// Codex P2-3: the script-notes sidecar goes to the Trash copy and is
/// removed; files that cannot be removed are recorded, shown and retried.
@MainActor
final class MeetingDeletionCleanupTests: XCTestCase {
    private var root: URL!
    private var paths: VaultPaths { VaultPaths(root: root) }
    private var trash: URL { root.appending(path: "trash") }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "tv-cleanup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: paths.audioDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func setUpModel(failingRemoval: Bool) async throws -> (AppModel, Meeting, URL, URL) {
        let repository = DeletionTestRepository()
        let model = AppModel(
            repository: repository,
            audio: DeletionMicrophone(),
            systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(),
            speechToText: DeletionInstantSpeechToText(),
            audioDirectory: paths.audioDirectory
        )
        model.vaultPaths = paths
        let trash = self.trash
        model.fileOperations = MeetingFileOperations(
            trashItem: { url in
                try FileManager.default.moveItem(at: url, to: trash.appending(path: url.lastPathComponent))
            },
            removeItem: { url in
                if failingRemoval, url.pathExtension == "m4a" { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: url)
            }
        )
        let id = UUID()
        let recording = AudioRecordingReference(meetingID: id, relativePath: "\(id)-mic.m4a")
        let audio = paths.audioDirectory.appending(path: recording.relativePath)
        try Data("audio".utf8).write(to: audio)
        let meeting = Meeting(id: id, title: "Con guion", audioRecordings: [recording], status: .completed)
        let script = MeetingScriptStore.progressURL(paths, meetingID: id)
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"notas": "privadas"}"#.utf8).write(to: script)
        await repository.save(meeting)
        await model.load()
        return (model, meeting, audio, script)
    }

    func testScriptSidecarGoesToTheTrashCopyAndIsRemoved() async throws {
        let (model, meeting, audio, script) = try await setUpModel(failingRemoval: false)

        await model.deleteMeeting(meetingID: meeting.id)

        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.hasIncompleteDeletion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: script.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertNil(model.savedScriptProgress(for: meeting.id))
        let folders = try FileManager.default.contentsOfDirectory(atPath: trash.path)
        let copy = try FileManager.default.contentsOfDirectory(
            atPath: trash.appending(path: try XCTUnwrap(folders.first)).path
        )
        XCTAssertEqual(Set(copy), ["reunion.json", "guion.json", audio.lastPathComponent])
    }

    func testFilesThatCannotBeRemovedAreRecordedShownAndRetried() async throws {
        let (model, meeting, audio, script) = try await setUpModel(failingRemoval: true)

        await model.deleteMeeting(meetingID: meeting.id)

        XCTAssertFalse(model.meetings.contains { $0.id == meeting.id }, "the meeting itself is deleted")
        XCTAssertTrue(model.hasIncompleteDeletion)
        XCTAssertEqual(model.pendingFileCleanupPaths, [audio.standardizedFileURL.path])
        XCTAssertTrue(model.errorMessage?.contains("no está completo") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: script.path), "the sidecar was removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))

        // Next launch: a new model with working file operations cleans up.
        let reopened = AppModel(
            repository: DeletionTestRepository(),
            audio: DeletionMicrophone(),
            systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(),
            speechToText: DeletionInstantSpeechToText(),
            audioDirectory: paths.audioDirectory
        )
        reopened.vaultPaths = paths
        await reopened.load()
        XCTAssertFalse(reopened.hasIncompleteDeletion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "pending-cleanup.json").path))
    }

    func testCleanupNeverRemovesFilesOutsideTheVaultFolders() throws {
        let outside = root.appending(path: "outside.m4a")
        try Data("keep".utf8).write(to: outside)
        let cleanup = PendingFileCleanup(
            storeURL: root.appending(path: "pending-cleanup.json"),
            allowedDirectories: [paths.audioDirectory]
        )
        try cleanup.record([outside])
        XCTAssertTrue(cleanup.load().isEmpty, "never even recorded")
        try Data(#"["\#(outside.path)"]"#.utf8).write(to: root.appending(path: "pending-cleanup.json"))
        XCTAssertTrue(cleanup.retry().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    /// Codex r4: `audio/link` → an outside folder, entry `audio/link/documento.txt`.
    func testCleanupNeverFollowsSymbolicLinks() throws {
        let fm = FileManager.default
        let external = root.appending(path: "external")
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        let document = external.appending(path: "documento.m4a")
        try Data("ajeno".utf8).write(to: document)
        let linkFolder = paths.audioDirectory.appending(path: "link")
        try fm.createSymbolicLink(at: linkFolder, withDestinationURL: external)
        // A link that looks like an audio file directly in the folder.
        let linkFile = paths.audioDirectory.appending(path: "trampa.m4a")
        try fm.createSymbolicLink(at: linkFile, withDestinationURL: document)

        let store = root.appending(path: "pending-cleanup.json")
        let entries = [linkFolder.appending(path: "documento.m4a").path, linkFile.path,
                       paths.audioDirectory.appending(path: "../external/documento.m4a").path]
        try JSONEncoder().encode(entries).write(to: store)
        let cleanup = PendingFileCleanup(storeURL: store, allowedDirectories: [paths.audioDirectory])

        XCTAssertTrue(cleanup.retry().isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: document.path), "the outside file survives")
        XCTAssertNotNil(try? fm.destinationOfSymbolicLink(atPath: linkFile.path), "a link is refused, not removed")
        XCTAssertEqual(PendingFileCleanup.removeRegularFile(named: "trampa.m4a", in: paths.audioDirectory), .refused)
    }

    /// Codex r5: the allowed folder itself replaced by a link to an outside
    /// folder. Nothing in that outside folder may be removed.
    func testCleanupRefusesWhenTheAudioFolderItselfIsALink() throws {
        let fm = FileManager.default
        let vault = root.appending(path: "linked-vault")
        let external = root.appending(path: "otra-carpeta")
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        let document = external.appending(path: "documento.m4a")
        try Data("ajeno".utf8).write(to: document)
        let audio = vault.appending(path: "audio")
        try fm.createSymbolicLink(at: audio, withDestinationURL: external)

        let store = vault.appending(path: "pending-cleanup.json")
        let cleanup = PendingFileCleanup(storeURL: store, allowedDirectories: [audio])
        try cleanup.record([audio.appending(path: "documento.m4a"), document])
        XCTAssertEqual(cleanup.load(), ["audio/documento.m4a"], "only the relative entry; the outside path is not accepted")
        try JSONEncoder().encode(["audio/documento.m4a", document.path]).write(to: store)

        XCTAssertTrue(cleanup.retry().isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: document.path), "the outside file survives")
        XCTAssertEqual(PendingFileCleanup.removeRegularFile(named: "documento.m4a", in: audio), .refused)
        XCTAssertTrue(fm.fileExists(atPath: document.path))
    }

    func testCleanupRemovesARegularFileInTheFolder() throws {
        let file = paths.audioDirectory.appending(path: "resto.m4a")
        try Data("x".utf8).write(to: file)
        let cleanup = PendingFileCleanup(
            storeURL: root.appending(path: "pending-cleanup.json"), allowedDirectories: [paths.audioDirectory]
        )
        try cleanup.record([file])
        XCTAssertEqual(cleanup.load().count, 1)
        XCTAssertTrue(cleanup.retry().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Legacy absolute entries (Codex r6 P1)

    /// Older versions stored absolute paths. One directly inside the vault's
    /// `audio` folder is migrated and removed, not forgotten.
    func testLegacyAbsoluteEntryInsideTheVaultIsMigratedAndRemoved() async throws {
        let file = paths.audioDirectory.appending(path: "reunion.m4a")
        try Data("audio".utf8).write(to: file)
        let store = root.appending(path: "pending-cleanup.json")
        try JSONEncoder().encode([file.path]).write(to: store)
        let cleanup = PendingFileCleanup(storeURL: store, allowedDirectories: [paths.audioDirectory])
        XCTAssertTrue(cleanup.unverifiedEntries().isEmpty, "it can be validated")

        XCTAssertTrue(cleanup.retry().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "no SHA-256 identity: held, not removed")
        XCTAssertTrue(cleanup.load().isEmpty)

        // The same through the app: nothing pending after launch.
        try Data("audio".utf8).write(to: file)
        try JSONEncoder().encode([file.path]).write(to: store)
        let model = AppModel(
            repository: DeletionTestRepository(), audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: paths.audioDirectory
        )
        model.vaultPaths = paths
        await model.load()
        XCTAssertTrue(model.hasIncompleteDeletion, "held, shown for manual review")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.path))
    }

    /// One outside the vault cannot be validated: it is not removed, it does
    /// not vanish from the list, and the notice stays.
    func testLegacyAbsoluteEntryOutsideTheVaultIsKeptAndStillShown() async throws {
        let outside = root.appending(path: "fuera.m4a")
        try Data("ajeno".utf8).write(to: outside)
        let nested = paths.audioDirectory.appending(path: "sub/otra.m4a")
        let store = root.appending(path: "pending-cleanup.json")
        try JSONEncoder().encode([outside.path, nested.path]).write(to: store)
        let cleanup = PendingFileCleanup(storeURL: store, allowedDirectories: [paths.audioDirectory])

        cleanup.retry()
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertEqual(Set(cleanup.load()), [outside.path, nested.path], "kept as stored")
        XCTAssertEqual(Set(cleanup.unverifiedEntries()), [outside.path, nested.path])
        XCTAssertEqual(Set(cleanup.displayPaths()), [outside.path, nested.path])

        let model = AppModel(
            repository: DeletionTestRepository(), audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: paths.audioDirectory
        )
        model.vaultPaths = paths
        await model.load()
        XCTAssertTrue(model.hasIncompleteDeletion, "the incomplete-deletion notice stays")
        XCTAssertTrue(model.pendingFileCleanupPaths.contains(outside.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.path))
    }

    // MARK: Links above the audio folder (Codex r6 P2)

    /// The vault itself is a link to another folder that has `audio/`.
    func testCleanupRefusesWhenTheVaultIsALink() throws {
        let fm = FileManager.default
        let external = root.appending(path: "otro-vault")
        try fm.createDirectory(at: external.appending(path: "audio"), withIntermediateDirectories: true)
        let document = external.appending(path: "audio/documento.m4a")
        try Data("ajeno".utf8).write(to: document)
        let vault = root.appending(path: "vault-enlazado")
        try fm.createSymbolicLink(at: vault, withDestinationURL: external)
        let audio = vault.appending(path: "audio")
        let store = root.appending(path: "pending-link-vault.json")
        try JSONEncoder().encode(["audio/documento.m4a"]).write(to: store)

        for ancestor in [root, nil] as [URL?] {
            let cleanup = PendingFileCleanup(storeURL: store, allowedDirectories: [audio], trustedAncestor: ancestor)
            cleanup.retry()
            XCTAssertTrue(fm.fileExists(atPath: document.path), "the outside file survives (ancestor \(String(describing: ancestor)))")
            XCTAssertEqual(
                PendingFileCleanup.removeRegularFile(named: "documento.m4a", in: audio, trustedAncestor: ancestor),
                .refused
            )
            try JSONEncoder().encode(["audio/documento.m4a"]).write(to: store)
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: external.appending(path: "audio").path), ["documento.m4a"])
    }

    /// The vault's parent is a link: checked from the trusted ancestor above it.
    func testCleanupRefusesWhenTheVaultsParentIsALink() throws {
        let fm = FileManager.default
        let external = root.appending(path: "otro-padre")
        try fm.createDirectory(at: external.appending(path: "vault/audio"), withIntermediateDirectories: true)
        let document = external.appending(path: "vault/audio/documento.m4a")
        try Data("ajeno".utf8).write(to: document)
        let parent = root.appending(path: "padre-enlazado")
        try fm.createSymbolicLink(at: parent, withDestinationURL: external)
        let audio = parent.appending(path: "vault/audio")
        let store = root.appending(path: "pending-link-parent.json")
        try JSONEncoder().encode(["audio/documento.m4a", audio.appending(path: "documento.m4a").path]).write(to: store)
        let cleanup = PendingFileCleanup(storeURL: store, allowedDirectories: [audio], trustedAncestor: root)

        cleanup.retry()
        XCTAssertTrue(fm.fileExists(atPath: document.path), "the outside file survives")
        XCTAssertEqual(
            PendingFileCleanup.removeRegularFile(named: "documento.m4a", in: audio, trustedAncestor: root), .refused
        )
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: external.appending(path: "vault/audio").path), ["documento.m4a"])
    }

    // MARK: Refused entries stay pending (Codex r7 P1)

    /// Builds `root/<name>` as a link to an outside vault holding
    /// `audio/documento.m4a` (or, with `linkAudio`, a real vault whose `audio`
    /// is a link to an outside folder), and an app model over it.
    private func linkedVault(
        named name: String, linkAudio: Bool
    ) throws -> (paths: VaultPaths, document: URL, model: AppModel) {
        let fm = FileManager.default
        let external = root.appending(path: "\(name)-fuera")
        let vault = root.appending(path: name)
        let document: URL
        if linkAudio {
            try fm.createDirectory(at: external, withIntermediateDirectories: true)
            try fm.createDirectory(at: vault, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: vault.appending(path: "audio"), withDestinationURL: external)
            document = external.appending(path: "documento.m4a")
        } else {
            try fm.createDirectory(at: external.appending(path: "audio"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: vault, withDestinationURL: external)
            document = external.appending(path: "audio/documento.m4a")
        }
        try Data("ajeno".utf8).write(to: document)
        let paths = VaultPaths(root: vault, trustedAncestor: root)
        let model = AppModel(
            repository: DeletionTestRepository(), audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: paths.audioDirectory
        )
        model.vaultPaths = paths
        return (paths, document, model)
    }

    private func assertRefusedEntryStaysPending(linkAudio: Bool) async throws {
        let (paths, document, model) = try linkedVault(named: linkAudio ? "vault-audio" : "vault-link", linkAudio: linkAudio)
        let store = paths.root.appending(path: "pending-cleanup.json")
        let cleanup = PendingFileCleanup(
            storeURL: store,
            allowedDirectories: [paths.audioDirectory],
            trustedAncestor: paths.trustedAncestor
        )
        try JSONEncoder().encode(["audio/documento.m4a"]).write(to: store)
        let shown = paths.audioDirectory.appending(path: "documento.m4a").standardizedFileURL.path

        // Two attempts in a row, nothing rewritten in between.
        for attempt in 1...2 {
            let report = cleanup.retryReport()
            XCTAssertEqual(report.refused, ["audio/documento.m4a"], "attempt \(attempt)")
            XCTAssertEqual(report.pending, ["audio/documento.m4a"])
            XCTAssertFalse(report.isEmpty)
            XCTAssertEqual(cleanup.load(), ["audio/documento.m4a"], "the entry is not forgotten")
            XCTAssertEqual(cleanup.displayPaths(), [shown])
            XCTAssertTrue(FileManager.default.fileExists(atPath: document.path), "the outside file survives")
        }

        // At launch the app retries, refuses again and keeps the notice.
        await model.load()
        XCTAssertTrue(model.hasIncompleteDeletion)
        XCTAssertEqual(model.pendingFileCleanupPaths, [shown])
        model.retryPendingFileCleanup()
        XCTAssertTrue(model.hasIncompleteDeletion)
        XCTAssertEqual(cleanup.load(), ["audio/documento.m4a"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: document.path))
    }

    func testRefusedEntryStaysPendingWhenTheVaultIsALink() async throws {
        try await assertRefusedEntryStaysPending(linkAudio: false)
    }

    func testRefusedEntryStaysPendingWhenTheAudioFolderIsALink() async throws {
        try await assertRefusedEntryStaysPending(linkAudio: true)
    }

    /// The result tells refused, failed and unverified apart; `retry()`
    /// still returns only failures.
    func testRetryReportSeparatesTheReasonsAndKeepsThemAll() throws {
        let fm = FileManager.default
        let regular = paths.audioDirectory.appending(path: "resto.m4a")
        try Data("x".utf8).write(to: regular)
        let outside = root.appending(path: "fuera.m4a")
        try Data("ajeno".utf8).write(to: outside)
        let link = paths.audioDirectory.appending(path: "enlace.m4a")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        let store = root.appending(path: "pending-report.json")
        try JSONEncoder().encode(["audio/resto.m4a", "audio/enlace.m4a", outside.path]).write(to: store)
        let cleanup = PendingFileCleanup(storeURL: store, allowedDirectories: [paths.audioDirectory])

        let report = cleanup.retryReport()
        XCTAssertEqual(report.failed, [])
        XCTAssertEqual(report.refused, ["audio/enlace.m4a"])
        XCTAssertEqual(report.unverified, [outside.path])
        XCTAssertEqual(Set(cleanup.load()), ["audio/enlace.m4a", outside.path])
        XCTAssertTrue(fm.fileExists(atPath: regular.path), "no SHA-256 identity: held, not removed")
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
        XCTAssertEqual(cleanup.retry(), [], "no failure this time")
        XCTAssertEqual(Set(cleanup.load()), ["audio/enlace.m4a", outside.path], "still pending after retry()")
    }

    // MARK: Unreadable cleanup record (Codex r8 P1)

    private enum BrokenRecord { case truncated, corrupt, noPermission }

    /// The record exists but cannot be read. It is never rewritten: not by
    /// a retry, not at launch, not by a later deletion, which warns instead;
    /// and the deletion counts as incomplete throughout.
    private func assertUnreadableRecordIsKept(_ kind: BrokenRecord) async throws {
        let fm = FileManager.default
        let store = root.appending(path: "pending-cleanup.json")
        let old = paths.audioDirectory.appending(path: "anterior.m4a")
        try Data("audio".utf8).write(to: old)
        let bytes: Data
        switch kind {
        case .truncated: bytes = Data(#"["audio/anterior.m4a", "aud"#.utf8)
        case .corrupt: bytes = Data("{esto no es json".utf8)
        case .noPermission: bytes = Data(#"["audio/anterior.m4a"]"#.utf8)
        }
        try bytes.write(to: store)
        if kind == .noPermission {
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.path)
        }
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.path) }
        func storedBytes() throws -> Data {
            if kind == .noPermission {
                XCTAssertEqual(try fm.attributesOfItem(atPath: store.path)[.posixPermissions] as? Int, 0o000)
                try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.path)
                defer { try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.path) }
                return try Data(contentsOf: store)
            }
            return try Data(contentsOf: store)
        }

        let cleanup = PendingFileCleanup(storeURL: store, allowedDirectories: [paths.audioDirectory])
        XCTAssertEqual(cleanup.loadState(), .unreadable)
        let report = cleanup.retryReport()
        XCTAssertTrue(report.unreadable)
        XCTAssertFalse(report.isEmpty)
        cleanup.retry()
        XCTAssertEqual(try storedBytes(), bytes, "not modified by a retry")
        XCTAssertThrowsError(try cleanup.record([paths.audioDirectory.appending(path: "nuevo.m4a")]))
        XCTAssertEqual(try storedBytes(), bytes, "not overwritten by record()")

        // Launch.
        let (model, meeting, audio, _) = try await setUpModel(failingRemoval: true)
        XCTAssertEqual(try storedBytes(), bytes, "not modified at launch")
        XCTAssertTrue(model.hasIncompleteDeletion)
        XCTAssertTrue(model.pendingFileCleanupUnreadable)
        XCTAssertTrue(fm.fileExists(atPath: old.path), "nothing acted upon")

        // A later deletion is blocked: the cleanup record cannot be read.
        await model.deleteMeeting(meetingID: meeting.id)
        XCTAssertTrue(model.meetings.contains { $0.id == meeting.id }, "the deletion is blocked")
        XCTAssertEqual(try storedBytes(), bytes, "a later deletion does not overwrite the record")
        XCTAssertTrue(model.hasIncompleteDeletion)
        XCTAssertTrue(fm.fileExists(atPath: audio.path) && fm.fileExists(atPath: MeetingScriptStore.progressURL(paths, meetingID: meeting.id).path), "audio and script untouched")
        let message = try XCTUnwrap(model.errorMessage)
        XCTAssertTrue(message.localizedCaseInsensitiveContains("no se ha borrado nada"), message)
        XCTAssertTrue(message.contains("registro de limpieza") && message.contains("no se puede leer"), "the message names the unreadable record")
        XCTAssertTrue(fm.fileExists(atPath: audio.path))
    }

    func testTruncatedCleanupRecordIsKeptAndWarned() async throws {
        try await assertUnreadableRecordIsKept(.truncated)
    }

    func testCorruptCleanupRecordIsKeptAndWarned() async throws {
        try await assertUnreadableRecordIsKept(.corrupt)
    }

    func testCleanupRecordWithoutPermissionIsKeptAndWarned() async throws {
        try await assertUnreadableRecordIsKept(.noPermission)
    }

    func testMissingCleanupRecordMeansNothingPending() {
        let cleanup = PendingFileCleanup(
            storeURL: root.appending(path: "no-existe.json"), allowedDirectories: [paths.audioDirectory]
        )
        XCTAssertEqual(cleanup.loadState(), .missing)
        XCTAssertTrue(cleanup.retryReport().isEmpty)
    }

    // MARK: Two-phase deletion (Codex r9 P1)

    private struct DeletionFixture {
        let repository: DeletionTestRepository
        let model: AppModel
        let meeting: Meeting
        let audio: URL
        let script: URL
    }

    private func fileOperations() -> MeetingFileOperations {
        let trash = self.trash
        return MeetingFileOperations(
            trashItem: { url in
                try FileManager.default.moveItem(at: url, to: trash.appending(path: "\(UUID().uuidString)-\(url.lastPathComponent)"))
            },
            removeItem: { try FileManager.default.removeItem(at: $0) }
        )
    }

    private func makeModel(_ repository: DeletionTestRepository) -> AppModel {
        let model = AppModel(
            repository: repository, audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: paths.audioDirectory
        )
        model.vaultPaths = paths
        model.fileOperations = fileOperations()
        return model
    }

    private func addMeeting(to repository: DeletionTestRepository, title: String) async throws -> (Meeting, URL, URL) {
        let id = UUID()
        let recording = AudioRecordingReference(meetingID: id, relativePath: "\(id)-mic.m4a")
        let audio = paths.audioDirectory.appending(path: recording.relativePath)
        try Data("audio".utf8).write(to: audio)
        let meeting = Meeting(id: id, title: title, audioRecordings: [recording], status: .completed)
        let script = MeetingScriptStore.progressURL(paths, meetingID: id)
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"notas": "privadas"}"#.utf8).write(to: script)
        await repository.save(meeting)
        return (meeting, audio, script)
    }

    private func deletionFixture() async throws -> DeletionFixture {
        let repository = DeletionTestRepository()
        let (meeting, audio, script) = try await addMeeting(to: repository, title: "Plan")
        let model = makeModel(repository)
        await model.load()
        return DeletionFixture(repository: repository, model: model, meeting: meeting, audio: audio, script: script)
    }

    private var record: PendingFileCleanup {
        PendingFileCleanup(
            storeURL: root.appending(path: "pending-cleanup.json"),
            allowedDirectories: [paths.audioDirectory, paths.root.appending(path: "scripts")]
        )
    }

    /// Deletes with the app "quitting" right after `phase`, checks the
    /// durable state left behind, then relaunches on the same database and
    /// vault and returns the relaunched model.
    private func interruptedDeletion(
        at phase: AppModel.DeletionPhase,
        expectedState: PendingFileCleanup.DeletionPlan.State,
        meetingStillStored: Bool
    ) async throws -> (DeletionFixture, AppModel) {
        let fixture = try await deletionFixture()
        fixture.model.deletionInterruption = { $0 == phase }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)

        let plans = record.plans()
        XCTAssertEqual(plans.map(\.meetingID), [fixture.meeting.id], "\(phase)")
        XCTAssertEqual(plans.first?.state, expectedState, "\(phase)")
        XCTAssertEqual(
            Set(plans.first?.paths ?? []),
            ["audio/\(fixture.audio.lastPathComponent)", "scripts/\(fixture.meeting.id.uuidString).json"]
        )
        let stored = await fixture.repository.meeting(id: fixture.meeting.id)
        XCTAssertEqual(stored != nil, meetingStillStored, "\(phase)")

        let relaunched = makeModel(fixture.repository)
        await relaunched.load()
        XCTAssertTrue(record.plans().isEmpty, "the plan is resolved at launch")
        return (fixture, relaunched)
    }

    func testInterruptedAfterPreparedCancelsThePlanAndKeepsEverything() async throws {
        let (fixture, relaunched) = try await interruptedDeletion(
            at: .prepared, expectedState: .prepared, meetingStillStored: true
        )
        XCTAssertTrue(relaunched.meetings.contains { $0.id == fixture.meeting.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.storeURL.path))
    }

    func testInterruptedAfterTheTrashCopyCancelsThePlanAndKeepsEverything() async throws {
        let (fixture, relaunched) = try await interruptedDeletion(
            at: .trashed, expectedState: .prepared, meetingStillStored: true
        )
        XCTAssertTrue(relaunched.meetings.contains { $0.id == fixture.meeting.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: trash.path).count, 1, "a spare copy in the Trash")
    }

    func testInterruptedAfterTheDatabaseDeletionFinishesTheCleanupAtLaunch() async throws {
        let (fixture, relaunched) = try await interruptedDeletion(
            at: .deletedFromDatabase, expectedState: .prepared, meetingStillStored: false
        )
        XCTAssertFalse(relaunched.meetings.contains { $0.id == fixture.meeting.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.storeURL.path))
    }

    func testInterruptedAfterCommittedFinishesTheCleanupAtLaunch() async throws {
        let (fixture, relaunched) = try await interruptedDeletion(
            at: .committed, expectedState: .committed, meetingStillStored: false
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.storeURL.path))
    }

    func testInterruptedHalfwayThroughTheFilesFinishesTheCleanupAtLaunch() async throws {
        let fixture = try await deletionFixture()
        fixture.model.deletionInterruption = { $0 == .removedFile }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path), "the first file was removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.script.path), "the second was not")
        XCTAssertEqual(record.plans().map(\.state), [.committed])

        let relaunched = makeModel(fixture.repository)
        await relaunched.load()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertTrue(record.plans().isEmpty)
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.storeURL.path))
    }

    /// Recovery also runs before each deletion, not only at launch.
    func testTheNextDeletionFinishesAnInterruptedOne() async throws {
        let fixture = try await deletionFixture()
        let (other, otherAudio, otherScript) = try await addMeeting(to: fixture.repository, title: "Otra")
        await fixture.model.load()
        fixture.model.deletionInterruption = { $0 == .committed }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path))

        fixture.model.deletionInterruption = nil
        await fixture.model.deleteMeeting(meetingID: other.id)
        for file in [fixture.audio, fixture.script, otherAudio, otherScript] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.lastPathComponent)
        }
        XCTAssertTrue(record.plans().isEmpty)
        XCTAssertFalse(fixture.model.hasIncompleteDeletion)
    }

    /// A completed deletion leaves no plan and no record.
    func testCompletedDeletionLeavesNoPlan() async throws {
        let fixture = try await deletionFixture()
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)
        XCTAssertNil(fixture.model.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.storeURL.path))
    }

    /// An unreadable record blocks the deletion before the database is
    /// touched: the meeting, its files and the Trash are as before.
    func testUnreadableRecordBlocksTheDeletionAndLeavesTheMeetingIntact() async throws {
        let fixture = try await deletionFixture()
        let bytes = Data("{roto".utf8)
        try bytes.write(to: record.storeURL)

        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)

        let stored = await fixture.repository.meeting(id: fixture.meeting.id)
        XCTAssertNotNil(stored, "still in the database")
        XCTAssertTrue(fixture.model.meetings.contains { $0.id == fixture.meeting.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: trash.path), [], "no copy in the Trash")
        XCTAssertEqual(try Data(contentsOf: record.storeURL), bytes)
        XCTAssertTrue(fixture.model.hasIncompleteDeletion)
        XCTAssertTrue(fixture.model.errorMessage?.hasPrefix("No se ha borrado nada") == true)
    }

    /// `pending-cleanup.json` stays a bare list (format 1) even while there are
    /// plans; plans live in `pending-deletions.json`.
    func testRecordFormatsOneAndTwo() throws {
        let store = root.appending(path: "pending-formats.json")
        let cleanup = PendingFileCleanup(storeURL: store, allowedDirectories: [paths.audioDirectory])
        try JSONEncoder().encode(["audio/viejo.m4a"]).write(to: store)
        XCTAssertEqual(cleanup.loadRecord(), .record(.init(entries: ["audio/viejo.m4a"])))

        let id = UUID()
        try cleanup.prepareDeletion(meetingID: id, urls: [paths.audioDirectory.appending(path: "nuevo.m4a")])
        let list = try JSONDecoder().decode([String].self, from: Data(contentsOf: store))
        XCTAssertEqual(list, ["audio/viejo.m4a"], "pending-cleanup.json never holds an object")
        XCTAssertEqual(cleanup.load(), ["audio/viejo.m4a"], "entries still read")
        XCTAssertEqual(cleanup.plans().first?.paths, ["audio/nuevo.m4a"])

        try cleanup.cancelDeletion(meetingID: id)
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: store)), ["audio/viejo.m4a"])
    }

    // MARK: Safe removal in a normal deletion (Codex r10 P1)

    /// A normal deletion (default removal, nothing injected but the Trash)
    /// in a vault whose `audio` or `scripts` folder is a link to an outside
    /// folder: the outside file survives and stays pending with the notice.
    private func assertLinkedFolderSurvivesNormalDeletion(linking folderName: String) async throws {
        let fm = FileManager.default
        let vault = root.appending(path: "vault-\(folderName)")
        let external = root.appending(path: "fuera-\(folderName)")
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        let paths = VaultPaths(root: vault, trustedAncestor: root)
        try fm.createSymbolicLink(at: vault.appending(path: folderName), withDestinationURL: external)
        for name in ["audio", "scripts"] where name != folderName {
            try fm.createDirectory(at: vault.appending(path: name), withIntermediateDirectories: true)
        }

        let repository = DeletionTestRepository()
        let id = UUID()
        let recording = AudioRecordingReference(meetingID: id, relativePath: "\(id)-mic.m4a")
        let audio = paths.audioDirectory.appending(path: recording.relativePath)
        try Data("audio".utf8).write(to: audio)
        let script = MeetingScriptStore.progressURL(paths, meetingID: id)
        try Data(#"{"notas": "privadas"}"#.utf8).write(to: script)
        let outside = folderName == "audio"
            ? external.appending(path: recording.relativePath)
            : external.appending(path: "\(id.uuidString).json")
        XCTAssertTrue(fm.fileExists(atPath: outside.path), "the file really lives outside")
        await repository.save(Meeting(id: id, title: "Enlace", audioRecordings: [recording], status: .completed))

        let model = AppModel(
            repository: repository, audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: paths.audioDirectory
        )
        model.vaultPaths = paths
        let trash = self.trash
        model.fileOperations = MeetingFileOperations(trashItem: { url in
            try FileManager.default.moveItem(at: url, to: trash.appending(path: url.lastPathComponent))
        })
        XCTAssertNil(model.fileOperations.removeItem, "the default, safe removal")
        await model.load()

        await model.deleteMeeting(meetingID: id)

        XCTAssertFalse(model.meetings.contains { $0.id == id }, "the meeting is deleted")
        XCTAssertTrue(fm.fileExists(atPath: outside.path), "the outside file survives")
        let cleanup = PendingFileCleanup(
            storeURL: vault.appending(path: "pending-cleanup.json"),
            allowedDirectories: [paths.audioDirectory, vault.appending(path: "scripts")],
            trustedAncestor: root
        )
        let entry = folderName == "audio" ? "audio/\(recording.relativePath)" : "scripts/\(id.uuidString).json"
        XCTAssertEqual(cleanup.load(), [entry], "pending")
        XCTAssertTrue(cleanup.plans().isEmpty)
        XCTAssertTrue(model.hasIncompleteDeletion)
        XCTAssertTrue(model.errorMessage?.contains("no está completo") == true)
        // The other file, in a real folder, is removed.
        let other = folderName == "audio" ? script : audio
        XCTAssertFalse(fm.fileExists(atPath: other.path))

        // And the next launch refuses again without forgetting it.
        model.retryPendingFileCleanup()
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
        XCTAssertEqual(cleanup.load(), [entry])
    }

    func testNormalDeletionWithALinkedAudioFolderKeepsTheOutsideFile() async throws {
        try await assertLinkedFolderSurvivesNormalDeletion(linking: "audio")
    }

    func testNormalDeletionWithALinkedScriptsFolderKeepsTheOutsideFile() async throws {
        try await assertLinkedFolderSurvivesNormalDeletion(linking: "scripts")
    }

    // MARK: Identity of the deleted instance (Codex r10 P2)

    func testRemovalWithAnExpectedFingerprintRefusesAReplacedFile() throws {
        let file = paths.audioDirectory.appending(path: "huella.m4a")
        try Data("original".utf8).write(to: file)
        let cleanup = PendingFileCleanup(storeURL: root.appending(path: "p.json"), allowedDirectories: [paths.audioDirectory])
        let original = try XCTUnwrap(cleanup.fingerprint(of: "audio/huella.m4a"))
        try FileManager.default.removeItem(at: file)
        try Data("sustituto".utf8).write(to: file)
        XCTAssertEqual(
            PendingFileCleanup.removeRegularFile(named: "huella.m4a", in: paths.audioDirectory, expected: original),
            .changed
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let current = try XCTUnwrap(cleanup.fingerprint(of: "audio/huella.m4a"))
        XCTAssertEqual(
            PendingFileCleanup.removeRegularFile(named: "huella.m4a", in: paths.audioDirectory, expected: current),
            .removed
        )
    }

    /// The meeting was deleted, and before recovery another one with the same
    /// UUID was imported. The plan is not cancelled: the original file that is
    /// unchanged is removed; the one replaced since is kept, listed and shown.
    func testReimportWithTheSameIDKeepsItsFilesAndCancelsThePlan() async throws {
        let fixture = try await deletionFixture()
        fixture.model.deletionInterruption = { $0 == .deletedFromDatabase }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)
        XCTAssertNotNil(record.plans().first?.files)

        // Re-import: same meeting id, another recording, its audio written at
        // the same path (a new file). The script notes stay the original.
        let newRecording = AudioRecordingReference(
            meetingID: fixture.meeting.id, relativePath: fixture.audio.lastPathComponent
        )
        try FileManager.default.removeItem(at: fixture.audio)
        try Data("audio reimportado".utf8).write(to: fixture.audio)
        await fixture.repository.save(Meeting(
            id: fixture.meeting.id, title: "Reimportada", audioRecordings: [newRecording], status: .completed
        ))

        let relaunched = makeModel(fixture.repository)
        await relaunched.load()

        XCTAssertTrue(relaunched.meetings.contains { $0.id == fixture.meeting.id }, "the new meeting stays")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path), "the replaced file is not removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.script.path), "both files of the re-imported meeting exist")
        XCTAssertTrue(record.plans().isEmpty, "the prepared plan is cancelled")
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
        XCTAssertEqual(relaunched.pendingFileCleanupPaths, [])

        // And they stay that way after later retries and recoveries.
        relaunched.retryPendingFileCleanup()
        await relaunched.recoverPendingDeletions()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertTrue(record.plans().isEmpty)
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
        XCTAssertEqual(relaunched.pendingFileCleanupPaths, [])
    }

    /// Same id and same recordings, but a file differs: not the same instance,
    /// so nothing replaced is removed.
    func testSameIDWithAReplacedFileIsNotTheSameInstance() async throws {
        let fixture = try await deletionFixture()
        fixture.model.deletionInterruption = { $0 == .prepared }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)
        let plan = try XCTUnwrap(record.plans().first)
        XCTAssertTrue(record.isSameInstance(plan, recordingIDs: fixture.meeting.audioRecordings.map(\.id)))
        XCTAssertFalse(record.isSameInstance(plan, recordingIDs: [UUID()]))
        try FileManager.default.removeItem(at: fixture.script)
        try Data("otro guion".utf8).write(to: fixture.script)
        XCTAssertFalse(record.isSameInstance(plan, recordingIDs: fixture.meeting.audioRecordings.map(\.id)))
    }

    // MARK: Plans in their own file (Codex r10 P2)

    private var plansFile: URL { root.appending(path: "pending-deletions.json") }

    /// `pending-cleanup.json` is absent or a bare list at every phase.
    private func assertListIsABareList(_ context: String) {
        guard let data = try? Data(contentsOf: record.storeURL) else { return }
        XCTAssertNotNil(try? JSONDecoder().decode([String].self, from: data), "an object in the list: \(context)")
    }

    func testDeletionKeepsTheListABareListAndPlansInTheirOwnFile() async throws {
        let fixture = try await deletionFixture()
        // An older entry that is never acted upon (outside the vault), so the
        // list exists throughout.
        let older = root.appending(path: "fuera/anterior.m4a").path
        try JSONEncoder().encode([older]).write(to: record.storeURL)
        var seen: [AppModel.DeletionPhase: Int] = [:]
        fixture.model.deletionInterruption = { [self] phase in
            self.assertListIsABareList("\(phase)")
            XCTAssertEqual(try? Data(contentsOf: record.storeURL), try? JSONEncoder().encode([older]))
            let object = (try? JSONSerialization.jsonObject(with: Data(contentsOf: plansFile))) as? [String: Any]
            if phase != .removedFile || seen[.removedFile] == nil {
                XCTAssertEqual(object?["version"] as? Int, 1, "plans file at \(phase)")
                XCTAssertEqual((object?["plans"] as? [Any])?.count, 1)
            }
            seen[phase, default: 0] += 1
            return false
        }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)

        XCTAssertEqual(Set(seen.keys), [.prepared, .trashed, .deletedFromDatabase, .committed, .removedFile])
        XCTAssertFalse(FileManager.default.fileExists(atPath: plansFile.path), "no plan left")
        assertListIsABareList("end")
        XCTAssertEqual(record.load(), [older])
    }

    func testUnreadablePlansFileBlocksDeletionWithoutRewritingIt() async throws {
        let fixture = try await deletionFixture()
        let bytes = Data(#"{"version": 1, "plans": [tru"#.utf8)
        try bytes.write(to: plansFile)
        try JSONEncoder().encode(["audio/anterior.m4a"]).write(to: record.storeURL)
        let list = try Data(contentsOf: record.storeURL)

        XCTAssertEqual(record.loadRecord(), .unreadable)
        record.retry()
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)

        let stored = await fixture.repository.meeting(id: fixture.meeting.id)
        XCTAssertNotNil(stored, "nothing deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: trash.path), [])
        XCTAssertEqual(try Data(contentsOf: plansFile), bytes, "the plans file is not rewritten")
        XCTAssertEqual(try Data(contentsOf: record.storeURL), list, "nor the list")
        XCTAssertTrue(fixture.model.hasIncompleteDeletion)
        XCTAssertTrue(fixture.model.errorMessage?.hasPrefix("No se ha borrado nada") == true)
        XCTAssertTrue(fixture.model.errorMessage?.contains(plansFile.lastPathComponent) == true)
    }

    private func legacyV2(entries: [String], plans: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 2, "entries": entries, "plans": plans])
    }

    /// A list written in format 2 by the earlier build: at launch its plans
    /// move to their own file, the list becomes a bare list, and recovery
    /// finishes the deletion whose meeting is gone.
    func testLaunchMigratesAFormatTwoListAndFinishesItsPlan() async throws {
        let repository = DeletionTestRepository()
        let (meeting, audio, script) = try await addMeeting(to: repository, title: "Antigua")
        try await repository.delete(id: meeting.id)
        let leftover = paths.audioDirectory.appending(path: "anterior.m4a")
        try Data("x".utf8).write(to: leftover)
        try legacyV2(entries: ["audio/anterior.m4a"], plans: [[
            "meetingID": meeting.id.uuidString,
            "paths": ["audio/\(audio.lastPathComponent)", "scripts/\(meeting.id.uuidString).json"],
            "state": "committed"
        ]]).write(to: record.storeURL)
        XCTAssertTrue(record.needsMigration())
        XCTAssertEqual(record.plans().map(\.meetingID), [meeting.id], "format 2 is still read")

        let model = makeModel(repository)
        await model.load()

        for file in [audio, script, leftover] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), file.lastPathComponent)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.storeURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: plansFile.path), "held plans")
        XCTAssertTrue(model.hasIncompleteDeletion)
    }

    /// Migration writes the plans file first, then the list. Stopped between
    /// the two, both hold the plan; the next run merges it once.
    func testMigrationIsIdempotentWhenStoppedBetweenItsTwoWrites() throws {
        let id = UUID()
        let plan: [String: Any] = ["meetingID": id.uuidString, "paths": ["audio/a.m4a"], "state": "prepared"]
        try legacyV2(entries: ["audio/b.m4a"], plans: [plan]).write(to: record.storeURL)
        try JSONSerialization.data(withJSONObject: ["version": 1, "plans": [plan]]).write(to: plansFile)

        XCTAssertEqual(record.plans().map(\.meetingID), [id], "merged once")
        try record.migrateIfNeeded()
        XCTAssertFalse(record.needsMigration())
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: record.storeURL)), ["audio/b.m4a"])
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: plansFile)) as? [String: Any]
        XCTAssertEqual(object?["version"] as? Int, 1)
        XCTAssertEqual((object?["plans"] as? [Any])?.count, 1)
        try record.migrateIfNeeded()
        XCTAssertEqual(record.plans().map(\.meetingID), [id])
    }

    // MARK: Write order (Codex r11 P1-a)

    private struct WriteFailure: Error {}

    private func failingRecord(on url: URL) -> PendingFileCleanup {
        var cleanup = record
        cleanup.beforeWrite = { if $0 == url { throw WriteFailure() } }
        return cleanup
    }

    /// The deletion stopped after `committed`; then finishing fails on one of
    /// the two writes. After a restart nothing is lost: the files are removed.
    private func assertFinishSurvivesAFailedWrite(failingOn url: URL) async throws {
        let fixture = try await deletionFixture()
        fixture.model.deletionInterruption = { $0 == .committed }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)

        XCTAssertThrowsError(try failingRecord(on: url).finishDeletion(meetingID: fixture.meeting.id, failed: [fixture.audio]))
        let entry = "audio/\(fixture.audio.lastPathComponent)"
        XCTAssertTrue(
            !record.plans().isEmpty || record.load().contains(entry),
            "either the plan survives or the entry is listed"
        )
        XCTAssertEqual(record.plans().map(\.meetingID), [fixture.meeting.id], "the plan is dropped only after the list")

        let relaunched = makeModel(fixture.repository)
        await relaunched.load()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertTrue(record.plans().isEmpty)
        XCTAssertTrue(record.load().isEmpty)
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
    }

    func testFinishWithTheListWriteFailingLosesNothing() async throws {
        try await assertFinishSurvivesAFailedWrite(failingOn: record.storeURL)
    }

    func testFinishWithThePlansWriteFailingLosesNothing() async throws {
        try await assertFinishSurvivesAFailedWrite(failingOn: record.plansURL)
    }

    /// Migration keeps plans → list: a failure on either write leaves the
    /// plan somewhere, and the next launch finishes it.
    func testMigrationWithAFailedWriteLosesNothing() async throws {
        for failing in [record.plansURL, record.storeURL] {
            try? FileManager.default.removeItem(at: record.plansURL)
            let repository = DeletionTestRepository()
            let (meeting, audio, script) = try await addMeeting(to: repository, title: "Antigua")
            try await repository.delete(id: meeting.id)
            try legacyV2(entries: [], plans: [[
                "meetingID": meeting.id.uuidString,
                "paths": ["audio/\(audio.lastPathComponent)", "scripts/\(meeting.id.uuidString).json"],
                "state": "committed"
            ]]).write(to: record.storeURL)

            XCTAssertThrowsError(try failingRecord(on: failing).migrateIfNeeded())
            XCTAssertEqual(record.plans().map(\.meetingID), [meeting.id], "plan kept (failing \(failing.lastPathComponent))")

            let model = makeModel(repository)
            await model.load()
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: script.path))
            XCTAssertEqual(record.plans().map(\.state), [.held])
            XCTAssertTrue(model.hasIncompleteDeletion)
        }
    }

    // MARK: Content identity (Codex r11 P2-a)

    /// Same inode, same size, modification time put back: only the content
    /// differs. The hash catches it and the file is not removed.
    func testSameMetadataWithDifferentContentIsNotRemoved() throws {
        let file = paths.audioDirectory.appending(path: "contenido.m4a")
        try Data("AAAAAAAA".utf8).write(to: file)
        let cleanup = record
        let original = try XCTUnwrap(cleanup.fingerprint(of: "audio/contenido.m4a"))
        XCTAssertNotNil(original.sha256)

        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("BBBBBBBB".utf8))
        try handle.close()
        var times = [
            timespec(tv_sec: original.modifiedSeconds, tv_nsec: original.modifiedNanoseconds),
            timespec(tv_sec: original.modifiedSeconds, tv_nsec: original.modifiedNanoseconds)
        ]
        XCTAssertEqual(utimensat(AT_FDCWD, file.path, &times, 0), 0)
        let tampered = try XCTUnwrap(cleanup.fingerprint(of: "audio/contenido.m4a"))
        XCTAssertTrue(tampered.sameMetadata(as: original), "inode, size and time are the same")
        XCTAssertNotEqual(tampered.sha256, original.sha256)

        XCTAssertEqual(
            PendingFileCleanup.removeRegularFile(named: "contenido.m4a", in: paths.audioDirectory, expected: original),
            .changed
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    /// A plan written by the previous build has fingerprints without a hash.
    /// It still decodes; since its content cannot be proven, its files are
    /// held (kept and shown), never removed.
    func testLegacyPlanWithoutHashDecodesAndHoldsItsFiles() async throws {
        let repository = DeletionTestRepository()
        let (meeting, audio, _) = try await addMeeting(to: repository, title: "Sin hash")
        try await repository.delete(id: meeting.id)
        var info = stat()
        XCTAssertEqual(lstat(audio.path, &info), 0)
        let entry = "audio/\(audio.lastPathComponent)"
        let file: [String: Any] = [
            "path": entry, "device": Int64(info.st_dev), "inode": UInt64(info.st_ino), "size": Int64(info.st_size),
            "modifiedSeconds": info.st_mtimespec.tv_sec, "modifiedNanoseconds": info.st_mtimespec.tv_nsec
        ]
        try JSONSerialization.data(withJSONObject: ["version": 1, "plans": [[
            "meetingID": meeting.id.uuidString, "paths": [entry], "state": "committed",
            "recordingIDs": meeting.audioRecordings.map(\.id.uuidString), "files": [file]
        ]]]).write(to: plansFile)

        let plan = try XCTUnwrap(record.plans().first, "decodes")
        XCTAssertNil(plan.files?.first?.sha256)

        let model = makeModel(repository)
        await model.load()
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), "not removed without a hash")
        XCTAssertEqual(record.plans().map(\.state), [.held])
        XCTAssertTrue(model.hasIncompleteDeletion)
    }

    // MARK: Trash copy without following links (Codex r11 P2-b)

    private func trashContents() throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: trash, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            if let data = try? Data(contentsOf: url) { result[url.lastPathComponent] = data }
        }
        return result
    }

    func testTrashCopySkipsALinkedAudioFolder() async throws {
        let fm = FileManager.default
        let vault = root.appending(path: "vault-copia")
        let external = root.appending(path: "fuera-copia")
        try fm.createDirectory(at: vault.appending(path: "scripts"), withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: vault.appending(path: "audio"), withDestinationURL: external)
        let vaultPaths = VaultPaths(root: vault, trustedAncestor: root)
        let repository = DeletionTestRepository()
        let id = UUID()
        let recording = AudioRecordingReference(meetingID: id, relativePath: "\(id)-mic.m4a")
        try Data("datos de fuera".utf8).write(to: external.appending(path: recording.relativePath))
        await repository.save(Meeting(id: id, title: "Copia", audioRecordings: [recording], status: .completed))
        let model = AppModel(
            repository: repository, audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: vaultPaths.audioDirectory
        )
        model.vaultPaths = vaultPaths
        let trash = self.trash
        model.fileOperations = MeetingFileOperations(trashItem: { url in
            try FileManager.default.moveItem(at: url, to: trash.appending(path: url.lastPathComponent))
        })
        await model.load()

        await model.deleteMeeting(meetingID: id)

        let copied = try trashContents()
        XCTAssertNil(copied[recording.relativePath], "the outside audio is not copied")
        XCTAssertFalse(copied.values.contains(Data("datos de fuera".utf8)))
        XCTAssertNotNil(copied["reunion.json"], "the meeting itself is copied")
        XCTAssertTrue(fm.fileExists(atPath: external.appending(path: recording.relativePath).path))
    }

    func testTrashCopySkipsAFileThatIsALink() async throws {
        let fm = FileManager.default
        let repository = DeletionTestRepository()
        let id = UUID()
        let recording = AudioRecordingReference(meetingID: id, relativePath: "\(id)-mic.m4a")
        let outside = root.appending(path: "ajeno.m4a")
        try Data("datos ajenos".utf8).write(to: outside)
        try fm.createSymbolicLink(
            at: paths.audioDirectory.appending(path: recording.relativePath), withDestinationURL: outside
        )
        await repository.save(Meeting(id: id, title: "Enlace", audioRecordings: [recording], status: .completed))
        let model = makeModel(repository)
        model.fileOperations = MeetingFileOperations(trashItem: fileOperations().trashItem)
        await model.load()

        await model.deleteMeeting(meetingID: id)

        let copied = try trashContents()
        XCTAssertFalse(copied.values.contains(Data("datos ajenos".utf8)), "nothing from outside is copied")
        XCTAssertTrue(fm.fileExists(atPath: outside.path), "the outside file survives")
        XCTAssertNotNil(
            try? fm.destinationOfSymbolicLink(atPath: paths.audioDirectory.appending(path: recording.relativePath).path),
            "the link is not removed"
        )
        XCTAssertEqual(record.load(), ["audio/\(recording.relativePath)"], "pending, with the notice")
        XCTAssertTrue(model.hasIncompleteDeletion)
    }

    // MARK: Recovery never removes what a stored meeting uses (Codex r11 P1-b)

    /// Interrupted right after `prepared`; only the script notes change
    /// meanwhile, so the identity no longer matches. The meeting is still
    /// stored, so the plan is cancelled and its unchanged audio survives.
    func testPreparedPlanOfAStoredMeetingIsCancelledAtLaunchEvenIfAFileChanged() async throws {
        let fixture = try await deletionFixture()
        fixture.model.deletionInterruption = { $0 == .prepared }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)
        try FileManager.default.removeItem(at: fixture.script)
        try Data(#"{"notas": "editadas"}"#.utf8).write(to: fixture.script)
        let plan = try XCTUnwrap(record.plans().first)
        XCTAssertFalse(record.isSameInstance(plan, recordingIDs: fixture.meeting.audioRecordings.map(\.id)))

        let relaunched = makeModel(fixture.repository)
        await relaunched.load()

        XCTAssertTrue(relaunched.meetings.contains { $0.id == fixture.meeting.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path), "the original audio survives")
        XCTAssertEqual(try Data(contentsOf: fixture.script), Data(#"{"notas": "editadas"}"#.utf8))
        XCTAssertTrue(record.plans().isEmpty)
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
    }

    /// The prepared rule on its own: the stored meeting no longer references
    /// the audio (so the reference invariant does not protect it), yet its
    /// plan is only `prepared`, so it is cancelled and nothing is removed.
    func testPreparedPlanIsCancelledEvenForAFileTheMeetingNoLongerReferences() async throws {
        let fixture = try await deletionFixture()
        fixture.model.deletionInterruption = { $0 == .prepared }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)
        _ = try await fixture.repository.updateMeeting(id: fixture.meeting.id) { $0.audioRecordings = [] }

        let relaunched = makeModel(fixture.repository)
        await relaunched.load()

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.script.path))
        XCTAssertTrue(record.plans().isEmpty)
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
    }

    /// A `committed` plan (meeting gone) whose audio path another stored
    /// meeting now uses: that file is not removed; the unreferenced script
    /// notes are.
    func testCommittedPlanDoesNotRemoveAPathAStoredMeetingReferences() async throws {
        let fixture = try await deletionFixture()
        fixture.model.deletionInterruption = { $0 == .committed }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)
        XCTAssertEqual(record.plans().map(\.state), [.committed])
        let otherID = UUID()
        await fixture.repository.save(Meeting(
            id: otherID, title: "Usa el mismo audio",
            audioRecordings: [AudioRecordingReference(meetingID: otherID, relativePath: fixture.audio.lastPathComponent)],
            status: .completed
        ))

        let relaunched = makeModel(fixture.repository)
        await relaunched.load()

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.audio.path), "referenced: not removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.script.path), "unreferenced original: removed")
        XCTAssertTrue(record.plans().isEmpty)
        XCTAssertTrue(record.load().isEmpty)
        XCTAssertFalse(relaunched.hasIncompleteDeletion)
    }

    /// A `held` plan whose file a stored meeting references: never removed.
    func testHeldPlanDoesNotRemoveAPathAStoredMeetingReferences() async throws {
        let repository = DeletionTestRepository()
        let (meeting, audio, _) = try await addMeeting(to: repository, title: "Viva")
        let entry = "audio/\(audio.lastPathComponent)"
        let fingerprint = try XCTUnwrap(record.fingerprint(of: entry))
        let plan = PendingFileCleanup.DeletionPlan(
            meetingID: UUID(), paths: [entry], state: .held, recordingIDs: [], files: [fingerprint]
        )
        struct Plans: Encodable { let version = 1; let plans: [PendingFileCleanup.DeletionPlan] }
        try JSONEncoder().encode(Plans(plans: [plan])).write(to: plansFile)
        XCTAssertEqual(record.plans().map(\.state), [.held])

        let model = makeModel(repository)
        await model.load()
        model.retryPendingFileCleanup()
        await model.recoverPendingDeletions()

        XCTAssertTrue(model.meetings.contains { $0.id == meeting.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), "a held file is never removed")
        XCTAssertEqual(record.plans().map(\.state), [.held])
    }

    // MARK: Retry skips referenced paths; entries keep identity (Codex r12 P1)

    /// A pending entry (`audio/x.m4a`) for a file a stored meeting now uses
    /// (re-imported or created later): the launch retry does not remove it.
    func testLaunchRetrySkipsAPendingPathAStoredMeetingUses() async throws {
        let repository = DeletionTestRepository()
        let (meeting, audio, _) = try await addMeeting(to: repository, title: "Reimportada")
        let entry = "audio/\(audio.lastPathComponent)"
        try JSONEncoder().encode([entry]).write(to: record.storeURL)

        let model = makeModel(repository)
        await model.load()

        XCTAssertTrue(model.meetings.contains { $0.id == meeting.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), "in use: not removed")
        XCTAssertEqual(record.load(), [entry], "kept listed")
    }

    /// The owner's «Reintentar» reads the stored meetings afresh: a meeting
    /// added since the last load protects its file too.
    func testManualRetrySkipsAPathAMeetingAddedSinceTheLastLoad() async throws {
        let repository = DeletionTestRepository()
        let model = makeModel(repository)
        await model.load()
        let (_, audio, _) = try await addMeeting(to: repository, title: "Nueva")
        let entry = "audio/\(audio.lastPathComponent)"
        try JSONEncoder().encode([entry]).write(to: record.storeURL)

        await model.retryPendingFileCleanupFromStore()

        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(record.load(), [entry])
        XCTAssertTrue(model.hasIncompleteDeletion)
    }

    /// The stored meetings cannot be read: nothing is removed, at launch or
    /// on a manual retry.
    func testNoRemovalWhenTheStoredMeetingsCannotBeRead() async throws {
        let file = paths.audioDirectory.appending(path: "resto.m4a")
        try Data("x".utf8).write(to: file)
        try JSONEncoder().encode(["audio/resto.m4a"]).write(to: record.storeURL)
        let model = AppModel(
            repository: UnreadableMeetingsRepository(), audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: paths.audioDirectory
        )
        model.vaultPaths = paths
        model.fileOperations = fileOperations()

        await model.load()
        XCTAssertFalse(model.storedMeetingsLoaded)
        model.retryPendingFileCleanup()
        await model.retryPendingFileCleanupFromStore()

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(record.load(), ["audio/resto.m4a"])
        XCTAssertTrue(model.hasIncompleteDeletion)
    }

    /// A file that could not be removed is listed with its fingerprint. If a
    /// different file is put at that path later, the retry does not remove it.
    func testReplacedFileAtAPendingPathWithAFingerprintSurvives() async throws {
        let repository = DeletionTestRepository()
        let (meeting, audio, _) = try await addMeeting(to: repository, title: "Falla")
        let model = makeModel(repository)
        model.fileOperations = MeetingFileOperations(
            trashItem: fileOperations().trashItem,
            removeItem: { url in
                if url.pathExtension == "m4a" { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: url)
            }
        )
        await model.load()
        await model.deleteMeeting(meetingID: meeting.id)
        let entry = "audio/\(audio.lastPathComponent)"
        XCTAssertEqual(record.load(), [entry])
        XCTAssertEqual(record.loadRecord().entryFingerprintPaths, [entry], "listed with its identity")

        try FileManager.default.removeItem(at: audio)
        try Data("otro archivo".utf8).write(to: audio)
        let relaunched = makeModel(repository)
        await relaunched.load()

        XCTAssertEqual(try Data(contentsOf: audio), Data("otro archivo".utf8), "the replacement survives")
        XCTAssertEqual(record.load(), [entry])
        XCTAssertTrue(relaunched.hasIncompleteDeletion)
    }

    // MARK: No removal without identity in a normal deletion (Codex r12 P2)

    /// Hashing the audio fails while the plan is written, so it has no
    /// fingerprint; meanwhile a regular file is put at its path. The normal
    /// deletion does not remove it: it is held and shown.
    func testNormalDeletionNeverRemovesAFileWithoutFingerprint() async throws {
        let fixture = try await deletionFixture()
        let audioEntry = "audio/\(fixture.audio.lastPathComponent)"
        fixture.model.pendingCleanupFingerprintFailure = { $0 == audioEntry }
        // The app's default (safe) removal: only the Trash is injected.
        fixture.model.fileOperations = MeetingFileOperations(trashItem: fileOperations().trashItem)
        let audio = fixture.audio
        fixture.model.deletionInterruption = { phase in
            if phase == .committed {
                try? FileManager.default.removeItem(at: audio)
                try? Data("aparece otro".utf8).write(to: audio)
            }
            return false
        }
        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)

        XCTAssertFalse(fixture.model.meetings.contains { $0.id == fixture.meeting.id })
        XCTAssertEqual(try Data(contentsOf: fixture.audio), Data("aparece otro".utf8), "not removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.script.path), "the fingerprinted script is")
        XCTAssertEqual(record.plans().map(\.state), [.held])
        XCTAssertEqual(record.plans().first?.paths, [audioEntry])
        XCTAssertTrue(fixture.model.hasIncompleteDeletion)
        XCTAssertTrue(fixture.model.errorMessage?.contains("no está completo") == true)
    }

    // MARK: Rename, verify, unlink (Codex r12 P2)

    private func temporaryNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: paths.audioDirectory.path)
            .filter { $0.hasPrefix(PendingFileCleanup.temporaryPrefix) }
    }

    /// The file under its temporary name is swapped after it was verified
    /// and before the unlink: the swapped file is not removed.
    func testSwapAfterVerificationIsNotRemoved() throws {
        let file = paths.audioDirectory.appending(path: "carrera.m4a")
        try Data("original".utf8).write(to: file)
        let expected = try XCTUnwrap(record.fingerprint(of: "audio/carrera.m4a"))
        let folder = paths.audioDirectory

        let outcome = PendingFileCleanup.removeRegularFile(
            named: "carrera.m4a", in: folder, expected: expected,
            stage: { stage, temporary in
                guard stage == .verified else { return }
                let url = folder.appending(path: temporary)
                try? FileManager.default.removeItem(at: url)
                try? Data("cambiado".utf8).write(to: url)
            }
        )

        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(try Data(contentsOf: file), Data("cambiado".utf8), "renamed back, not removed")
        XCTAssertEqual(try temporaryNames(), [])
    }

    /// The content differs once moved aside (same inode, size and time):
    /// the file is restored under its name.
    func testMismatchAfterMovingAsideRestoresTheFile() throws {
        let file = paths.audioDirectory.appending(path: "restaurar.m4a")
        try Data("AAAA".utf8).write(to: file)
        let expected = try XCTUnwrap(record.fingerprint(of: "audio/restaurar.m4a"))
        let folder = paths.audioDirectory

        let outcome = PendingFileCleanup.removeRegularFile(
            named: "restaurar.m4a", in: folder, expected: expected,
            stage: { stage, temporary in
                guard stage == .movedAside else { return }
                let url = folder.appending(path: temporary)
                guard let handle = try? FileHandle(forWritingTo: url) else { return }
                try? handle.write(contentsOf: Data("BBBB".utf8))
                try? handle.close()
                var times = [
                    timespec(tv_sec: expected.modifiedSeconds, tv_nsec: expected.modifiedNanoseconds),
                    timespec(tv_sec: expected.modifiedSeconds, tv_nsec: expected.modifiedNanoseconds)
                ]
                _ = utimensat(AT_FDCWD, url.path, &times, 0)
            }
        )

        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(try Data(contentsOf: file), Data("BBBB".utf8), "back under its own name")
        XCTAssertEqual(try temporaryNames(), [])
    }

    /// On a mismatch whose original name was taken meanwhile, the file stays
    /// under its temporary name (stranded) and is not removed.
    func testMismatchWithTheNameTakenLeavesTheFileUnderItsTemporaryName() throws {
        let file = paths.audioDirectory.appending(path: "ocupado.m4a")
        try Data("original".utf8).write(to: file)
        let expected = try XCTUnwrap(record.fingerprint(of: "audio/ocupado.m4a"))
        let folder = paths.audioDirectory

        let outcome = PendingFileCleanup.removeRegularFile(
            named: "ocupado.m4a", in: folder, expected: expected,
            stage: { stage, temporary in
                guard stage == .movedAside else { return }
                try? Data("nuevo".utf8).write(to: folder.appending(path: "ocupado.m4a"))
                let url = folder.appending(path: temporary)
                try? FileManager.default.removeItem(at: url)
                try? Data("cambiado".utf8).write(to: url)
            }
        )

        guard case .stranded(let temporary) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: temporary)), Data("cambiado".utf8))
        XCTAssertEqual(try Data(contentsOf: file), Data("nuevo".utf8))
    }

    /// A temporary file left by a crash mid-removal is reported (held and
    /// shown), never removed.
    func testStrayTemporaryFileIsReportedNotRemoved() async throws {
        let stray = paths.audioDirectory.appending(path: PendingFileCleanup.temporaryPrefix + "abc.m4a")
        try Data("a medias".utf8).write(to: stray)
        let model = makeModel(DeletionTestRepository())
        await model.load()

        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path))
        let held = record.plans().first { $0.meetingID == PendingFileCleanup.strayPlanID }
        XCTAssertEqual(held?.state, .held)
        XCTAssertEqual(held?.paths, ["audio/\(stray.lastPathComponent)"])
        XCTAssertTrue(model.hasIncompleteDeletion)
        XCTAssertTrue(model.pendingFileCleanupPaths.contains(stray.standardizedFileURL.path))
    }

    // MARK: Retryable vs held, in the message and the UI (Codex r13 P2)

    /// The meeting page can tell why a re-imported meeting is not sent to
    /// Core: its id still has a held plan (Codex paquete r4 P3).
    func testAHeldPlanExplainsWhyTheMeetingIsNotSentToCore() async throws {
        let fixture = try await deletionFixture()
        let audioEntry = "audio/\(fixture.audio.lastPathComponent)"
        fixture.model.pendingCleanupFingerprintFailure = { $0 == audioEntry }
        fixture.model.fileOperations = MeetingFileOperations(trashItem: fileOperations().trashItem)
        XCTAssertNil(fixture.model.coreDeliveryHoldReason(for: fixture.meeting.id))

        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)

        XCTAssertEqual(fixture.model.coreDeliveryHoldReason(for: fixture.meeting.id), .pendingCleanup)
        XCTAssertNil(fixture.model.coreDeliveryHoldReason(for: UUID()), "other meetings are not held")
    }

    /// Only held files remain: the message does not promise a retry, asks
    /// for manual review, and «Reintentar» has nothing to act upon.
    func testOnlyHeldFilesAreNotPresentedAsRetried() async throws {
        let fixture = try await deletionFixture()
        let audioEntry = "audio/\(fixture.audio.lastPathComponent)"
        fixture.model.pendingCleanupFingerprintFailure = { $0 == audioEntry }
        fixture.model.fileOperations = MeetingFileOperations(trashItem: fileOperations().trashItem)

        await fixture.model.deleteMeeting(meetingID: fixture.meeting.id)

        let message = try XCTUnwrap(fixture.model.errorMessage)
        XCTAssertTrue(message.contains("no está completo"), message)
        XCTAssertFalse(message.localizedCaseInsensitiveContains("se volverá"), message)
        XCTAssertTrue(message.contains("a mano"), message)
        XCTAssertTrue(message.contains(fixture.audio.standardizedFileURL.path), message)
        XCTAssertTrue(fixture.model.hasIncompleteDeletion)
        XCTAssertEqual(fixture.model.heldFileCleanupPaths, [fixture.audio.standardizedFileURL.path])
        XCTAssertEqual(fixture.model.retryableFileCleanupPaths, [])
        XCTAssertFalse(fixture.model.canRetryPendingFileCleanup)
    }

    /// Only retryable files remain: the message says they will be retried
    /// and «Reintentar» is offered.
    func testRetryableFilesArePresentedAsRetried() async throws {
        let repository = DeletionTestRepository()
        let (meeting, audio, _) = try await addMeeting(to: repository, title: "Reintento")
        let model = makeModel(repository)
        model.fileOperations = MeetingFileOperations(
            trashItem: fileOperations().trashItem,
            removeItem: { url in
                if url.pathExtension == "m4a" { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: url)
            }
        )
        await model.load()

        await model.deleteMeeting(meetingID: meeting.id)

        let message = try XCTUnwrap(model.errorMessage)
        XCTAssertTrue(message.contains("se volverá(n) a intentar"), message)
        XCTAssertFalse(message.contains("a mano"), message)
        XCTAssertEqual(model.retryableFileCleanupPaths, [audio.standardizedFileURL.path])
        XCTAssertEqual(model.heldFileCleanupPaths, [])
        XCTAssertTrue(model.canRetryPendingFileCleanup)
    }

    /// `record(_:)` keeps each file's fingerprint with its entry.
    func testRecordStoresTheFingerprint() throws {
        let file = paths.audioDirectory.appending(path: "anotado.m4a")
        try Data("x".utf8).write(to: file)
        try record.record([file])
        guard case .record(let stored) = record.loadRecord() else { return XCTFail("unreadable") }
        XCTAssertEqual(stored.entryFingerprints.map(\.path), ["audio/anotado.m4a"])
        XCTAssertNotNil(stored.entryFingerprints.first?.sha256)
        // The list itself stays a bare list.
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: record.storeURL)), ["audio/anotado.m4a"])
    }

    // MARK: No removal without SHA-256 identity (Codex r13 P1)

    /// A link blocks `audio/x.m4a`, so it stays listed without identity. The
    /// link is then replaced by a real folder holding a new `x.m4a`: the
    /// retry does not remove it; it is held for manual review.
    func testLinkReplacedByARealFolderDoesNotLoseTheNewFile() async throws {
        let fm = FileManager.default
        let vault = root.appending(path: "vault-cambia")
        let external = root.appending(path: "fuera-cambia")
        try fm.createDirectory(at: vault.appending(path: "scripts"), withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: vault.appending(path: "audio"), withDestinationURL: external)
        try Data("de fuera".utf8).write(to: external.appending(path: "x.m4a"))
        let paths = VaultPaths(root: vault, trustedAncestor: root)
        let cleanup = PendingFileCleanup(
            storeURL: vault.appending(path: "pending-cleanup.json"),
            allowedDirectories: [paths.audioDirectory, vault.appending(path: "scripts")],
            trustedAncestor: root
        )
        try cleanup.record([paths.audioDirectory.appending(path: "x.m4a")])
        XCTAssertEqual(cleanup.load(), ["audio/x.m4a"])
        XCTAssertEqual(cleanup.retryReport().refused, ["audio/x.m4a"], "blocked by the link, kept")

        try fm.removeItem(at: vault.appending(path: "audio"))
        try fm.createDirectory(at: vault.appending(path: "audio"), withIntermediateDirectories: true)
        let newFile = vault.appending(path: "audio/x.m4a")
        try Data("archivo nuevo".utf8).write(to: newFile)

        let report = cleanup.retryReport()
        XCTAssertEqual(report.held, ["audio/x.m4a"])
        XCTAssertEqual(try Data(contentsOf: newFile), Data("archivo nuevo".utf8), "the new file survives")
        XCTAssertEqual(cleanup.load(), [])
        XCTAssertEqual(cleanup.plans().first { $0.meetingID == PendingFileCleanup.strayPlanID }?.paths, ["audio/x.m4a"])
        XCTAssertTrue(fm.fileExists(atPath: external.appending(path: "x.m4a").path))

        // Held: later retries never remove it.
        cleanup.retry()
        XCTAssertTrue(fm.fileExists(atPath: newFile.path))
    }

    /// A legacy plan without `files` (older format) is held, not turned into
    /// self-removing entries.
    func testLegacyPlanWithoutFilesIsHeld() throws {
        let file = paths.audioDirectory.appending(path: "plan-viejo.m4a")
        try Data("x".utf8).write(to: file)
        let id = UUID()
        try JSONSerialization.data(withJSONObject: ["version": 1, "plans": [[
            "meetingID": id.uuidString, "paths": ["audio/plan-viejo.m4a"], "state": "committed"
        ]]]).write(to: plansFile)

        try record.resumeDeletion(meetingID: id)

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(record.plans().map(\.state), [.held])
        XCTAssertEqual(record.load(), [])
    }

    // MARK: list → held never loses the path (Codex r14 P1)

    /// An entry without identity pointing at a regular file moves from the
    /// list to the held stray plan. With either write failing, the path is
    /// always in the list or held (never in neither), the file is kept, and
    /// after a relaunch it is still shown.
    func testListToHeldWithAFailedWriteKeepsThePath() async throws {
        for failing in [record.plansURL, record.storeURL] {
            try? FileManager.default.removeItem(at: record.plansURL)
            let file = paths.audioDirectory.appending(path: "sin-huella.m4a")
            try Data("x".utf8).write(to: file)
            try JSONEncoder().encode(["audio/sin-huella.m4a"]).write(to: record.storeURL)
            let label = failing.lastPathComponent

            let report = failingRecord(on: failing).retryReport()
            XCTAssertTrue(report.writeFailed, label)
            XCTAssertFalse(report.isEmpty, label)
            XCTAssertTrue(tracked("audio/sin-huella.m4a"), "tracked after the failed write (\(label))")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), label)

            let model = makeModel(DeletionTestRepository())
            await model.load()
            XCTAssertTrue(tracked("audio/sin-huella.m4a"), "tracked after relaunch (\(label))")
            XCTAssertEqual(model.heldFileCleanupPaths, [file.standardizedFileURL.path], label)
            XCTAssertTrue(model.hasIncompleteDeletion, label)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), label)
            try FileManager.default.removeItem(at: file)
        }
    }

    /// The plans are written first for this move: with the list write
    /// failing the path is in both; with the plans write failing, in the
    /// list only (nothing written).
    func testListToHeldWritesThePlansFirst() throws {
        let file = paths.audioDirectory.appending(path: "orden.m4a")
        try Data("x".utf8).write(to: file)
        try JSONEncoder().encode(["audio/orden.m4a"]).write(to: record.storeURL)

        _ = failingRecord(on: record.storeURL).retryReport()
        XCTAssertEqual(record.load(), ["audio/orden.m4a"])
        XCTAssertEqual(heldPaths(), ["audio/orden.m4a"])

        try? FileManager.default.removeItem(at: record.plansURL)
        _ = failingRecord(on: record.plansURL).retryReport()
        XCTAssertEqual(record.load(), ["audio/orden.m4a"])
        XCTAssertEqual(heldPaths(), [])

        // Without failures: held only.
        XCTAssertFalse(record.retryReport().writeFailed)
        XCTAssertEqual(record.load(), [])
        XCTAssertEqual(heldPaths(), ["audio/orden.m4a"])
    }

    /// A failed write during the retry at launch is told to the owner, not
    /// swallowed; the path stays tracked.
    func testFailedRecordWriteAtLaunchIsReported() async throws {
        let file = paths.audioDirectory.appending(path: "aviso.m4a")
        try Data("x".utf8).write(to: file)
        try JSONEncoder().encode(["audio/aviso.m4a"]).write(to: record.storeURL)
        let model = makeModel(DeletionTestRepository())
        let plansURL = record.plansURL
        model.pendingCleanupBeforeWrite = { if $0 == plansURL { throw WriteFailure() } }

        await model.load()

        XCTAssertTrue(model.errorMessage?.contains("registro de limpieza") == true, model.errorMessage ?? "nil")
        XCTAssertTrue(tracked("audio/aviso.m4a"))
        XCTAssertTrue(model.hasIncompleteDeletion)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    private func heldPaths() -> [String] {
        record.plans().filter { $0.state == .held }.flatMap(\.paths).sorted()
    }

    private func tracked(_ entry: String) -> Bool {
        record.load().contains(entry) || heldPaths().contains(entry)
    }

    // MARK: finishDeletion never mixes directions in one write (Codex r15 P1)

    /// `finishDeletion` with one failed file (plan → list) and one new
    /// temporary name (→ held), failing each record write in turn (k-th
    /// write: both writes of both steps). Every path is always in the list
    /// or a plan, and after a relaunch the failed file is listed or held and
    /// the temporary name held; no file is removed.
    func testFinishDeletionWithAFailedWriteKeepsEveryPath() async throws {
        let failedEntry = "audio/fallo.m4a"
        let temporaryEntry = "audio/" + PendingFileCleanup.temporaryPrefix + "fin.m4a"
        for failingWrite in 1...6 {
            try? FileManager.default.removeItem(at: record.plansURL)
            try? FileManager.default.removeItem(at: record.storeURL)
            let failedFile = paths.audioDirectory.appending(path: "fallo.m4a")
            let temporary = paths.audioDirectory.appending(path: PendingFileCleanup.temporaryPrefix + "fin.m4a")
            try Data("original".utf8).write(to: failedFile)
            let meetingID = UUID()
            try record.prepareDeletion(meetingID: meetingID, urls: [failedFile])
            try record.commitDeletion(meetingID: meetingID)
            // The file changed after the plan: a later resume holds it.
            try Data("otro contenido".utf8).write(to: failedFile)
            try Data("apartado".utf8).write(to: temporary)
            let label = "failing write \(failingWrite)"

            var cleanup = record
            let counter = WriteCounter(failingAt: failingWrite)
            cleanup.beforeWrite = { _ in try counter.tick() }
            let finished = (try? cleanup.finishDeletion(meetingID: meetingID, failed: [failedFile], held: [temporary])) != nil

            XCTAssertTrue(inListOrPlan(failedEntry), label)
            if finished {
                XCTAssertEqual(record.load(), [failedEntry], label)
                XCTAssertEqual(record.plans().filter { $0.meetingID == meetingID }.map(\.paths), [[temporaryEntry]], label)
                XCTAssertNil(record.plans().first { $0.meetingID == PendingFileCleanup.strayPlanID }, "unstaged (\(label))")
            }
            // A temporary name is tracked once its first write succeeded; if
            // that write failed, finishing throws and the launch scan finds it.
            if failingWrite > 2 { XCTAssertTrue(inListOrPlan(temporaryEntry), label) }

            let model = makeModel(DeletionTestRepository())
            await model.load()
            XCTAssertTrue(record.load().contains(failedEntry) || heldPaths().contains(failedEntry), "after relaunch (\(label))")
            XCTAssertTrue(heldPaths().contains(temporaryEntry), "after relaunch (\(label))")
            XCTAssertTrue(FileManager.default.fileExists(atPath: failedFile.path), label)
            XCTAssertTrue(FileManager.default.fileExists(atPath: temporary.path), label)
            XCTAssertTrue(model.hasIncompleteDeletion, label)
            try FileManager.default.removeItem(at: failedFile)
            try FileManager.default.removeItem(at: temporary)
        }
    }

    // MARK: The mixed-write check ignores normalization (Codex r16 P2)

    /// Legacy absolute entries for `a` and `b`; a plan holds `audio/a.m4a`,
    /// which a stored meeting references. The retry keeps `a` (now in its
    /// relative form) and holds `b`: no path left a plan, so this is no
    /// mixed write (the Debug `assert` does not fire) and the state is right.
    func testNormalizedReferencedEntryIsNoPlanToListMove() throws {
        let a = paths.audioDirectory.appending(path: "a.m4a")
        let b = paths.audioDirectory.appending(path: "b.m4a")
        try Data("a".utf8).write(to: a)
        try Data("b".utf8).write(to: b)
        let meetingID = UUID()
        try record.prepareDeletion(meetingID: meetingID, urls: [a])
        try JSONEncoder().encode([a.path, b.path]).write(to: record.storeURL)

        let report = record.retryReport(referenced: ["audio/a.m4a"])

        XCTAssertFalse(report.writeFailed)
        XCTAssertEqual(report.inUse, ["audio/a.m4a"])
        XCTAssertEqual(report.held, ["audio/b.m4a"])
        XCTAssertEqual(record.load(), ["audio/a.m4a"])
        XCTAssertEqual(record.plans().first { $0.meetingID == meetingID }?.paths, ["audio/a.m4a"])
        XCTAssertEqual(record.plans().first { $0.meetingID == PendingFileCleanup.strayPlanID }?.paths, ["audio/b.m4a"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.path))
    }

    /// The detection itself: a real mixed write is caught; a change of
    /// representation, a path that stays planned, or a one-way move is not.
    func testMixedDirectionDetection() {
        typealias Record = PendingFileCleanup.Record
        func plan(_ id: UUID, _ paths: [String], _ state: PendingFileCleanup.DeletionPlan.State = .committed)
            -> PendingFileCleanup.DeletionPlan {
            PendingFileCleanup.DeletionPlan(meetingID: id, paths: paths, state: state)
        }
        let meeting = UUID()
        let stray = PendingFileCleanup.strayPlanID
        let absoluteA = paths.audioDirectory.appending(path: "a.m4a").path

        // plan → list and → held in one write: mixed.
        XCTAssertTrue(record.mixesDirections(
            Record(entries: ["audio/x.m4a"], plans: [plan(stray, ["audio/t.m4a"], .held)]),
            replacing: Record(entries: [], plans: [plan(meeting, ["audio/x.m4a"])])
        ))
        // Codex r16 case: `a` normalized and still planned, `b` held.
        XCTAssertFalse(record.mixesDirections(
            Record(entries: ["audio/a.m4a"], plans: [plan(meeting, ["audio/a.m4a"]), plan(stray, ["audio/b.m4a"], .held)]),
            replacing: Record(entries: [absoluteA, "audio/b.m4a"], plans: [plan(meeting, ["audio/a.m4a"])])
        ))
        // A planned path newly listed but kept in its plan: no move.
        XCTAssertFalse(record.mixesDirections(
            Record(entries: ["audio/x.m4a"], plans: [plan(meeting, ["audio/x.m4a"]), plan(stray, ["audio/t.m4a"], .held)]),
            replacing: Record(entries: [], plans: [plan(meeting, ["audio/x.m4a"])])
        ))
        // plan → list only, and → held only: one way each.
        XCTAssertFalse(record.mixesDirections(
            Record(entries: ["audio/x.m4a"], plans: []),
            replacing: Record(entries: [], plans: [plan(meeting, ["audio/x.m4a"])])
        ))
        XCTAssertFalse(record.mixesDirections(
            Record(entries: [], plans: [plan(stray, ["audio/t.m4a"], .held)]),
            replacing: Record(entries: ["audio/t.m4a"], plans: [])
        ))
    }

    /// `finishDeletion` failing after its staging write, then run again:
    /// the temporary name is held once, in the meeting's plan, and the
    /// stray plan does not keep a duplicate.
    func testFinishDeletionRetriedAfterStagingLeavesNoDuplicate() throws {
        let failedFile = paths.audioDirectory.appending(path: "fallo.m4a")
        let temporary = paths.audioDirectory.appending(path: PendingFileCleanup.temporaryPrefix + "otra.m4a")
        let temporaryEntry = "audio/" + temporary.lastPathComponent
        try Data("original".utf8).write(to: failedFile)
        try Data("apartado".utf8).write(to: temporary)
        let meetingID = UUID()
        try record.prepareDeletion(meetingID: meetingID, urls: [failedFile])
        try record.commitDeletion(meetingID: meetingID)

        var failing = record
        let counter = WriteCounter(failingAt: 3)
        failing.beforeWrite = { _ in try counter.tick() }
        XCTAssertThrowsError(try failing.finishDeletion(meetingID: meetingID, failed: [failedFile], held: [temporary]))
        XCTAssertEqual(record.plans().first { $0.meetingID == PendingFileCleanup.strayPlanID }?.paths, [temporaryEntry], "staged")

        try record.finishDeletion(meetingID: meetingID, failed: [failedFile], held: [temporary])

        XCTAssertNil(record.plans().first { $0.meetingID == PendingFileCleanup.strayPlanID })
        XCTAssertEqual(record.plans().map(\.paths), [[temporaryEntry]])
        XCTAssertEqual(record.load(), ["audio/fallo.m4a"])
    }

    private func inListOrPlan(_ entry: String) -> Bool {
        record.load().contains(entry) || record.plans().contains { $0.paths.contains(entry) }
    }

    // MARK: Unreadable record clears every collection (Codex r14 P2)

    /// Valid with a retryable entry, then the record becomes unreadable: no
    /// stale path keeps «Reintentar» offered.
    func testUnreadableRecordClearsRetryableAndHeldPaths() async throws {
        let outside = root.appending(path: "fuera-p2.m4a")
        try JSONEncoder().encode([outside.path]).write(to: record.storeURL)
        let model = makeModel(DeletionTestRepository())
        await model.load()
        XCTAssertTrue(model.canRetryPendingFileCleanup)
        XCTAssertEqual(model.retryableFileCleanupPaths, [outside.path])

        try Data("{ roto".utf8).write(to: record.storeURL)
        model.retryPendingFileCleanup()

        XCTAssertTrue(model.pendingFileCleanupUnreadable)
        XCTAssertFalse(model.canRetryPendingFileCleanup)
        XCTAssertEqual(model.retryableFileCleanupPaths, [])
        XCTAssertEqual(model.heldFileCleanupPaths, [])
        XCTAssertEqual(model.pendingFileCleanupPaths, [])
        XCTAssertTrue(model.hasIncompleteDeletion)
    }

    /// Control: the same depth with real folders is removed through the chain.
    func testCleanupDescendsFromTheTrustedAncestorThroughRealFolders() throws {
        let fm = FileManager.default
        let audio = root.appending(path: "padre-real/vault/audio")
        try fm.createDirectory(at: audio, withIntermediateDirectories: true)
        let file = audio.appending(path: "resto.m4a")
        try Data("x".utf8).write(to: file)
        let cleanup = PendingFileCleanup(
            storeURL: root.appending(path: "pending-real.json"), allowedDirectories: [audio], trustedAncestor: root
        )
        try cleanup.record([file])
        XCTAssertTrue(cleanup.retry().isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertEqual(
            PendingFileCleanup.removeRegularFile(named: "resto.m4a", in: audio, trustedAncestor: audio), .refused,
            "the folder must lie strictly below the ancestor"
        )
    }
}

/// Codex r4 P2: long model runs apply only their own result to the meeting
/// as stored when they finish, so edits made meanwhile survive.
@MainActor
final class ConcurrentEditTests: XCTestCase {
    private func setUp(
        diarizer: (any DiarizationProvider)? = nil,
        speechToText: any SpeechToTextProvider = DeletionInstantSpeechToText()
    ) async throws -> (AppModel, DeletionTestRepository, Meeting, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tv-edit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let repository = DeletionTestRepository()
        let model = AppModel(
            repository: repository, audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: speechToText, audioDirectory: directory,
            speechTurnDetector: DeletionSpeechDetector(), diarizationProvider: diarizer
        )
        var meeting = reviewFixture()
        let system = AudioRecordingReference(meetingID: meeting.id, relativePath: "system.m4a", channel: .systemAudio)
        meeting.audioRecordings.append(system)
        for recording in meeting.audioRecordings {
            try Data("audio".utf8).write(to: directory.appending(path: recording.relativePath))
        }
        await repository.save(meeting)
        await model.load()
        return (model, repository, meeting, directory)
    }

    func testEditsDuringDiarizationSurvive() async throws {
        let gate = DeletionGate()
        let (model, repository, meeting, directory) = try await setUp(diarizer: GatedDiarizer(gate: gate))
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = try XCTUnwrap(meeting.audioRecordings.first { $0.channel == .systemAudio })
        let segment = meeting.transcriptSegments[0]

        model.startDiarization(meetingID: meeting.id, recordingID: system.id, speakerCount: 2)
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }

        await model.correctTranscriptSegment(meetingID: meeting.id, segmentID: segment.id, correctedText: "Editada")
        // Another writer (e.g. a title change) while the model runs.
        _ = try await repository.updateMeeting(id: meeting.id) { $0.title = "Título nuevo" }

        await gate.open()
        for _ in 0..<2_000 where model.activeWork(for: meeting.id) != nil { await Task.yield() }

        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertEqual(stored.title, "Título nuevo")
        XCTAssertEqual(stored.transcriptCorrections.map(\.correctedText), ["Editada"])
        XCTAssertEqual(stored.diarizationTurns.filter { $0.sourceRecordingID == system.id }.map(\.temporarySpeakerID), ["new"])
    }

    func testEditsDuringTranscriptionSurvive() async throws {
        let gate = DeletionGate()
        let (model, repository, meeting, directory) = try await setUp(speechToText: GatedSpeechToText(gate: gate))
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = try XCTUnwrap(meeting.audioRecordings.first { $0.channel == .systemAudio })
        let segment = meeting.transcriptSegments[0]

        model.startTranscription(meetingID: meeting.id, recordingID: system.id)
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }
        await model.correctTranscriptSegment(meetingID: meeting.id, segmentID: segment.id, correctedText: "Editada")
        _ = try await repository.updateMeeting(id: meeting.id) { $0.title = "Título nuevo" }

        await gate.open()
        for _ in 0..<2_000 where model.activeWork(for: meeting.id) != nil { await Task.yield() }

        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertEqual(stored.title, "Título nuevo")
        XCTAssertEqual(stored.transcriptCorrections.map(\.correctedText), ["Editada"])
        XCTAssertEqual(stored.transcriptSegments.filter { $0.sourceRecordingID == system.id }.map(\.text), ["tarde"])
        XCTAssertEqual(stored.latestTranscriptionVersion(for: system.id)?.status, .completed)
    }
}

/// Codex r5: while one channel is transcribed again, its segments are about
/// to be replaced, so corrections on that same channel must wait, and if one
/// slips in anyway the new transcript must not silently orphan it.
@MainActor
final class SameChannelRetranscriptionTests: XCTestCase {
    private func setUp(gate: DeletionGate) async throws -> (AppModel, DeletionTestRepository, Meeting, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tv-same-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let repository = DeletionTestRepository()
        let model = AppModel(
            repository: repository, audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: GatedSpeechToText(gate: gate), audioDirectory: directory,
            speechTurnDetector: DeletionSpeechDetector()
        )
        var meeting = reviewFixture()
        meeting.audioRecordings.append(
            AudioRecordingReference(meetingID: meeting.id, relativePath: "system.m4a", channel: .systemAudio)
        )
        for recording in meeting.audioRecordings {
            try Data("audio".utf8).write(to: directory.appending(path: recording.relativePath))
        }
        await repository.save(meeting)
        await model.load()
        return (model, repository, meeting, directory)
    }

    func testCorrectionOnTheChannelBeingTranscribedIsRejected() async throws {
        let gate = DeletionGate()
        let (model, repository, meeting, directory) = try await setUp(gate: gate)
        defer { try? FileManager.default.removeItem(at: directory) }
        let segment = meeting.transcriptSegments[0]
        let recordingID = try XCTUnwrap(segment.sourceRecordingID)
        let other = try XCTUnwrap(meeting.audioRecordings.first { $0.id != recordingID })

        model.startTranscription(meetingID: meeting.id, recordingID: recordingID)
        XCTAssertTrue(model.isSegmentEditingBlocked(meetingID: meeting.id, recordingID: recordingID))
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }
        XCTAssertTrue(model.isSegmentEditingBlocked(meetingID: meeting.id, recordingID: recordingID))
        XCTAssertFalse(model.isSegmentEditingBlocked(meetingID: meeting.id, recordingID: other.id))

        await model.correctTranscriptSegment(meetingID: meeting.id, segmentID: segment.id, correctedText: "Editada")
        XCTAssertNotNil(model.errorMessage)
        let during = await repository.meeting(id: meeting.id)
        XCTAssertEqual(try XCTUnwrap(during).transcriptCorrections, [])

        await gate.open()
        for _ in 0..<2_000 where model.activeWork(for: meeting.id) != nil { await Task.yield() }

        XCTAssertFalse(model.isSegmentEditingBlocked(meetingID: meeting.id, recordingID: recordingID))
        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertEqual(stored.transcriptCorrections, [])
        XCTAssertEqual(stored.transcriptSegments.filter { $0.sourceRecordingID == recordingID }.map(\.text), ["tarde"])
        XCTAssertEqual(stored.latestTranscriptionVersion(for: recordingID)?.status, .completed)
    }

    func testResetOnTheChannelBeingTranscribedIsRejected() async throws {
        let gate = DeletionGate()
        let (model, repository, meeting, directory) = try await setUp(gate: gate)
        defer { try? FileManager.default.removeItem(at: directory) }
        let segment = meeting.transcriptSegments[0]
        let recordingID = try XCTUnwrap(segment.sourceRecordingID)
        await model.correctTranscriptSegment(meetingID: meeting.id, segmentID: segment.id, correctedText: "Editada")

        model.startTranscription(meetingID: meeting.id, recordingID: recordingID)
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }
        await model.resetTranscriptCorrection(meetingID: meeting.id, segmentID: segment.id)
        XCTAssertNotNil(model.errorMessage)

        let during = await repository.meeting(id: meeting.id)
        XCTAssertEqual(try XCTUnwrap(during).transcriptCorrections.map(\.correctedText), ["Editada"])
        await gate.open()
        for _ in 0..<2_000 where model.activeWork(for: meeting.id) != nil { await Task.yield() }
    }

    func testCorrectionWrittenDuringTheRunKeepsTheOldTranscript() async throws {
        let gate = DeletionGate()
        let (model, repository, meeting, directory) = try await setUp(gate: gate)
        defer { try? FileManager.default.removeItem(at: directory) }
        let segment = meeting.transcriptSegments[0]
        let recordingID = try XCTUnwrap(segment.sourceRecordingID)
        let oldTexts = meeting.transcriptSegments.filter { $0.sourceRecordingID == recordingID }.map(\.text)

        model.startTranscription(meetingID: meeting.id, recordingID: recordingID)
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }
        // A writer that bypasses the model's guard (another window, a sync).
        let correction = TranscriptSegmentCorrection(
            meetingID: meeting.id, transcriptSegmentID: segment.id,
            originalText: segment.text, correctedText: "Editada"
        )
        _ = try await repository.updateMeeting(id: meeting.id) { $0.transcriptCorrections.append(correction) }

        await gate.open()
        for _ in 0..<2_000 where model.activeWork(for: meeting.id) != nil { await Task.yield() }

        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertEqual(stored.transcriptCorrections, [correction])
        XCTAssertEqual(stored.transcriptSegments.filter { $0.sourceRecordingID == recordingID }.map(\.text), oldTexts)
        XCTAssertTrue(stored.transcriptSegments.contains { $0.id == segment.id })
        let version = try XCTUnwrap(stored.latestTranscriptionVersion(for: recordingID))
        XCTAssertEqual(version.status, .failed)
        XCTAssertNotNil(version.failureDescription)
    }
}

/// Codex r5: hashing audio for evidence metadata takes long; a correction
/// made meanwhile must survive the metadata backfill and the safe repair.
@MainActor
final class EvidenceConcurrentEditTests: XCTestCase {
    private func meetingWithoutMetadata() -> Meeting {
        var meeting = reviewFixture()
        meeting.audioRecordings[0].assetMetadata = nil
        return meeting
    }

    private static let metadata = AudioAssetMetadata(
        sha256: String(repeating: "b", count: 64), mimeType: "audio/x-m4a", byteSize: 10, duration: 1
    )

    func testCorrectionDuringMetadataBackfillSurvives() async throws {
        let gate = DeletionGate()
        let repository = DeletionTestRepository()
        let model = AppModel(
            repository: repository, audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: FileManager.default.temporaryDirectory,
            audioAssetInspector: GatedInspector(gate: gate, metadata: Self.metadata)
        )
        let meeting = meetingWithoutMetadata()
        await repository.save(meeting)
        await model.load()

        let backfill = Task { await model.completeLocalEvidence(meetingID: meeting.id) }
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }
        await model.correctTranscriptSegment(
            meetingID: meeting.id, segmentID: meeting.transcriptSegments[0].id, correctedText: "Editada"
        )
        await gate.open()
        await backfill.value

        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertEqual(stored.transcriptCorrections.map(\.correctedText), ["Editada"])
        XCTAssertEqual(stored.audioRecordings[0].assetMetadata, Self.metadata)
        XCTAssertEqual(stored.evidenceRepairRecords.map(\.action), [.rebuiltAudioMetadata])
    }

    func testCorrectionDuringSafeRepairSurvives() async throws {
        let gate = DeletionGate()
        let repository = DeletionTestRepository()
        let meeting = meetingWithoutMetadata()
        let model = AppModel(
            repository: repository, audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: FileManager.default.temporaryDirectory,
            evidenceHealthAuditor: EmptyAuditor(),
            evidenceRepairer: GatedRepairer(gate: gate, metadata: Self.metadata)
        )
        await repository.save(meeting)
        await model.load()
        await model.runEvidenceHealthCheck(meetingID: meeting.id)

        let repair = Task { await model.repairSafeEvidenceIssues(meetingID: meeting.id) }
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }
        await model.correctTranscriptSegment(
            meetingID: meeting.id, segmentID: meeting.transcriptSegments[0].id, correctedText: "Editada"
        )
        await gate.open()
        await repair.value

        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertEqual(stored.transcriptCorrections.map(\.correctedText), ["Editada"])
        XCTAssertEqual(stored.audioRecordings[0].assetMetadata, Self.metadata)
        XCTAssertEqual(stored.evidenceRepairRecords.count, 1)
    }
}

/// Codex r6: evidence metadata is computed for one exact reference and one
/// unchanged file. If the reference is replaced (same id, another file) or
/// the file changes while it is hashed, nothing is recorded.
@MainActor
final class EvidenceReferenceIntegrityTests: XCTestCase {
    private static let metadata = AudioAssetMetadata(
        sha256: String(repeating: "c", count: 64), mimeType: "audio/x-m4a", byteSize: 10, duration: 1
    )

    private func meetingWithoutMetadata() -> Meeting {
        var meeting = reviewFixture()
        meeting.audioRecordings[0].assetMetadata = nil
        return meeting
    }

    /// Same id, meeting, channel, offset and creation date; another file.
    private func substitute(for recording: AudioRecordingReference) -> AudioRecordingReference {
        AudioRecordingReference(
            id: recording.id, workspaceID: recording.workspaceID, meetingID: recording.meetingID,
            relativePath: "new.m4a", format: recording.format, channel: recording.channel,
            meetingTimelineOffset: recording.meetingTimelineOffset, createdAt: recording.createdAt
        )
    }

    private func makeModel(
        repository: DeletionTestRepository,
        audioDirectory: URL = FileManager.default.temporaryDirectory,
        inspector: (any AudioAssetInspecting)? = nil,
        auditor: (any EvidenceHealthAuditing)? = nil,
        repairer: (any EvidenceRepairing)? = nil
    ) -> AppModel {
        AppModel(
            repository: repository, audio: DeletionMicrophone(), systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(), speechToText: DeletionInstantSpeechToText(),
            audioDirectory: audioDirectory, audioAssetInspector: inspector,
            evidenceHealthAuditor: auditor, evidenceRepairer: repairer
        )
    }

    func testBackfillDoesNotApplyToAReferenceReplacedWithTheSameID() async throws {
        let gate = DeletionGate()
        let repository = DeletionTestRepository()
        let model = makeModel(repository: repository, inspector: GatedInspector(gate: gate, metadata: Self.metadata))
        let meeting = meetingWithoutMetadata()
        await repository.save(meeting)
        await model.load()

        let backfill = Task { await model.completeLocalEvidence(meetingID: meeting.id) }
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }
        let replacement = substitute(for: meeting.audioRecordings[0])
        _ = try await repository.updateMeeting(id: meeting.id) { $0.audioRecordings[0] = replacement }
        await gate.open()
        await backfill.value

        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertEqual(stored.audioRecordings[0], replacement, "the new reference is untouched")
        XCTAssertNil(stored.audioRecordings[0].assetMetadata)
        XCTAssertTrue(stored.evidenceRepairRecords.isEmpty)
    }

    func testRepairDoesNotApplyToAReferenceReplacedWithTheSameID() async throws {
        let gate = DeletionGate()
        let repository = DeletionTestRepository()
        let model = makeModel(
            repository: repository, auditor: EmptyAuditor(),
            repairer: GatedRepairer(gate: gate, metadata: Self.metadata)
        )
        let meeting = meetingWithoutMetadata()
        await repository.save(meeting)
        await model.load()
        await model.runEvidenceHealthCheck(meetingID: meeting.id)

        let repair = Task { await model.repairSafeEvidenceIssues(meetingID: meeting.id) }
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }
        let replacement = substitute(for: meeting.audioRecordings[0])
        _ = try await repository.updateMeeting(id: meeting.id) { $0.audioRecordings[0] = replacement }
        await gate.open()
        await repair.value

        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertEqual(stored.audioRecordings[0], replacement)
        XCTAssertNil(stored.audioRecordings[0].assetMetadata)
        XCTAssertTrue(stored.evidenceRepairRecords.isEmpty)
    }

    // MARK: File changed while hashed

    private func audioFixture() throws -> (Meeting, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tv-hash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: directory.appending(path: "audio.wav"), settings: format.settings)
        // Longer than the fixture's segments, so the audit has no other finding.
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = 96_000
        try file.write(from: buffer)
        var meeting = reviewFixture()
        let old = meeting.audioRecordings[0]
        meeting.audioRecordings[0] = AudioRecordingReference(
            id: old.id, workspaceID: old.workspaceID, meetingID: old.meetingID, relativePath: "audio.wav",
            format: "wav", channel: old.channel, meetingTimelineOffset: old.meetingTimelineOffset,
            createdAt: old.createdAt
        )
        return (meeting, directory)
    }

    /// Appends bytes to the file right after it was hashed.
    private static let appendAfterHashing: @Sendable (URL) -> Void = { url in
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data("cambio".utf8))
        try? handle.close()
    }

    func testInspectorRejectsAFileChangedWhileHashed() async throws {
        let (meeting, directory) = try audioFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let inspector = LocalAudioAssetInspector(afterHashing: Self.appendAfterHashing)
        do {
            _ = try await inspector.metadata(for: meeting.audioRecordings[0], in: directory)
            XCTFail("a file changed during the hash must not produce metadata")
        } catch {
            XCTAssertEqual(error as? AudioAssetInspectionError, .changedDuringInspection)
        }
        // Control: unchanged, it works.
        let metadata = try await LocalAudioAssetInspector().metadata(for: meeting.audioRecordings[0], in: directory)
        XCTAssertEqual(metadata.sha256.count, 64)
    }

    func testBackfillDoesNotApplyMetadataOfAFileChangedWhileHashed() async throws {
        let (meeting, directory) = try audioFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = DeletionTestRepository()
        let model = makeModel(
            repository: repository, audioDirectory: directory,
            inspector: LocalAudioAssetInspector(afterHashing: Self.appendAfterHashing)
        )
        await repository.save(meeting)
        await model.load()

        await model.completeLocalEvidence(meetingID: meeting.id)

        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertNil(stored.audioRecordings[0].assetMetadata)
        XCTAssertTrue(stored.evidenceRepairRecords.isEmpty)
        XCTAssertNotNil(model.errorMessage)
    }

    func testRepairDoesNotApplyMetadataOfAFileChangedWhileHashed() async throws {
        let (meeting, directory) = try audioFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = DeletionTestRepository()
        let model = makeModel(
            repository: repository, audioDirectory: directory,
            auditor: LocalEvidenceHealthAuditor(audioAssetInspector: LocalAudioAssetInspector()),
            repairer: LocalEvidenceRepairer(
                audioAssetInspector: LocalAudioAssetInspector(afterHashing: Self.appendAfterHashing)
            )
        )
        await repository.save(meeting)
        await model.load()
        await model.runEvidenceHealthCheck(meetingID: meeting.id)
        let report = try XCTUnwrap(model.evidenceHealthReports[meeting.id])
        XCTAssertTrue(report.findings.contains { $0.code == .audioMetadataMissing }, "the repair has work to do")
        XCTAssertFalse(report.findings.contains { $0.severity == .error }, "nothing else blocks the repair")

        await model.repairSafeEvidenceIssues(meetingID: meeting.id)

        let fetched = await repository.meeting(id: meeting.id)
        let stored = try XCTUnwrap(fetched)
        XCTAssertNil(stored.audioRecordings[0].assetMetadata)
        XCTAssertTrue(stored.evidenceRepairRecords.isEmpty)
        XCTAssertNotNil(model.errorMessage)
    }
}

private struct GatedInspector: AudioAssetInspecting {
    let gate: DeletionGate
    let metadata: AudioAssetMetadata
    func metadata(for recording: AudioRecordingReference, in audioDirectory: URL) async throws -> AudioAssetMetadata {
        await gate.wait()
        return metadata
    }
}

private struct EmptyAuditor: EvidenceHealthAuditing {
    func audit(meeting: Meeting, audioDirectory: URL, now: Date) async -> EvidenceHealthReport {
        EvidenceHealthReport(meetingID: meeting.id, checkedAt: now, findings: [])
    }
}

/// Repairs the first recording's missing metadata on the copy it receives,
/// like `LocalEvidenceRepairer`, after the test opens the gate.
private struct GatedRepairer: EvidenceRepairing {
    let gate: DeletionGate
    let metadata: AudioAssetMetadata
    func repairSafeIssues(
        in meeting: Meeting, identifiedBy report: EvidenceHealthReport, audioDirectory: URL, now: Date
    ) async -> EvidenceRepairOutcome {
        await gate.wait()
        var repaired = meeting
        repaired.audioRecordings[0].assetMetadata = metadata
        repaired.evidenceRepairRecords.append(EvidenceRepairRecord(
            meetingID: meeting.id, recordingID: meeting.audioRecordings[0].id,
            action: .rebuiltAudioMetadata, previousMetadata: nil, resultingMetadata: metadata
        ))
        return EvidenceRepairOutcome(meeting: repaired, repairedRecordingIDs: [meeting.audioRecordings[0].id], failures: [])
    }
}

/// Codex P2-5: «Dar por buena» is refused while a manual diarization (or
/// any other work) can still change what the owner reviews.
@MainActor
final class ApprovalWhileBusyTests: XCTestCase {
    func testCannotApproveWhileDetectSpeakersAgainRuns() async throws {
        let repository = DeletionTestRepository()
        let gate = DeletionGate()
        let model = AppModel(
            repository: repository,
            audio: DeletionMicrophone(),
            systemAudio: DeletionSystemAudio(),
            playback: DeletionPlayback(),
            speechToText: DeletionInstantSpeechToText(),
            audioDirectory: FileManager.default.temporaryDirectory,
            diarizationProvider: GatedDiarizer(gate: gate)
        )
        var meeting = reviewFixture()
        meeting.processingState = .readyForReview(warnings: [])
        await repository.save(meeting)
        await model.load()
        XCTAssertTrue(model.canApproveMeeting(meeting.id))

        model.startDiarization(meetingID: meeting.id)
        for _ in 0..<2_000 where await gate.arrivals() == 0 { await Task.yield() }

        XCTAssertTrue(meeting.canBeApproved, "the meeting alone looks approvable")
        XCTAssertFalse(model.canApproveMeeting(meeting.id))
        let approved = await model.approveMeeting(meetingID: meeting.id)
        XCTAssertFalse(approved)
        XCTAssertEqual(model.errorMessage, MeetingApprovalError.meetingBusy.localizedDescription)
        let stored = await repository.meeting(id: meeting.id)
        XCTAssertNil(stored?.approval)

        await gate.open()
        for _ in 0..<2_000 where model.activeWork(for: meeting.id) != nil { await Task.yield() }
        XCTAssertNil(model.activeWork(for: meeting.id))
        XCTAssertTrue(model.canApproveMeeting(meeting.id))
        let approvedLater = await model.approveMeeting(meetingID: meeting.id)
        XCTAssertTrue(approvedLater)
        XCTAssertEqual(model.meetings.first { $0.id == meeting.id }?.isApproved, true)
    }
}

// MARK: - Fakes

actor DeletionTestRepository: MeetingRepository {
    private var stored: [Meeting] = []
    func meetings() -> [Meeting] { stored }
    func meeting(id: UUID) -> Meeting? { stored.first { $0.id == id } }
    func save(_ meeting: Meeting) {
        stored.removeAll { $0.id == meeting.id }
        stored.append(meeting)
    }
    func delete(id: UUID) { stored.removeAll { $0.id == id } }
}

/// A repository whose meeting list cannot be read.
actor UnreadableMeetingsRepository: MeetingRepository {
    struct Failure: Error {}
    func meetings() throws -> [Meeting] { throw Failure() }
    func meeting(id: UUID) throws -> Meeting? { throw Failure() }
    func save(_ meeting: Meeting) {}
    func delete(id: UUID) {}
}

private extension PendingFileCleanup.RecordState {
    var entryFingerprintPaths: [String] {
        if case .record(let record) = self { return record.entryFingerprints.map(\.path) }
        return []
    }
}

/// Lets a fake model call wait until the test opens it.
actor DeletionGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var count = 0

    func wait() async {
        count += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func arrivals() -> Int { count }
}

/// A diarization model that ignores cancellation, like a long Core ML call.
private struct GatedDiarizer: DiarizationProvider {
    let identifier = "test.gated-diarizer"
    let gate: DeletionGate

    func diarize(_ request: DiarizationRequest) async throws -> [DiarizationTurn] {
        await gate.wait()
        return [DiarizationTurn(
            meetingID: request.meetingID, startTime: 0, endTime: 1,
            sourceRecordingID: request.recording.id, providerIdentifier: identifier, temporarySpeakerID: "new"
        )]
    }
}

private struct GatedSpeechToText: SpeechToTextProvider {
    let identifier = "test.gated-speech"
    let gate: DeletionGate

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        await gate.wait()
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: [TranscriptSegment(
            meetingID: request.meetingID, startTime: 0, endTime: 1, text: "tarde",
            sourceRecordingID: recording.id, providerIdentifier: identifier
        )])
    }
}

private struct DeletionInstantSpeechToText: SpeechToTextProvider {
    let identifier = "test.instant-speech"
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        TranscriptionOutput(segments: [])
    }
}

private struct DeletionSpeechDetector: SpeechTurnDetecting {
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] { [SpeechTurn(startTime: 0, endTime: 1)] }
}

@MainActor
private final class DeletionMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { permission }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        isRecording = true
        return AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a")
    }
    func stop() { isRecording = false }
}

@MainActor
private final class DeletionSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .denied }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        throw SystemAudioCaptureError.noDisplayAvailable
    }
    func stopSystemAudioCapture() async throws {}
}

@MainActor
private final class DeletionPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}

/// Fails the n-th call of `tick()` (1-based).
private final class WriteCounter: @unchecked Sendable {
    struct Failure: Error {}
    private let lock = NSLock()
    private var count = 0
    private let failingAt: Int
    init(failingAt: Int) { self.failingAt = failingAt }
    func tick() throws {
        lock.lock()
        count += 1
        let current = count
        lock.unlock()
        if current == failingAt { throw Failure() }
    }
}
