import Foundation
import XCTest
@testable import TwinVault

/// The Core sender on top of two-phase deletion: what it leaves alone (`CoreDeliveryHold`), the
/// check right before each send, and receipts that never bring a deleted meeting back. Also what
/// the package leaves out of the fields added after it was written. No network beyond the local
/// fake Core, no real data.
final class CoreDeliveryHoldTests: XCTestCase {
    static let connection = CoreDeliverySenderTests.connection
    private var server: FakeCoreServer!
    private var root: URL!

    override func setUpWithError() throws {
        server = try FakeCoreServer()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("core-hold-\(UUID())")
        try FileManager.default.createDirectory(at: root.appending(path: "audio"), withIntermediateDirectories: true)
    }

    override func tearDown() {
        server.stop()
        server = nil
        try? FileManager.default.removeItem(at: root)
    }

    private var cleanup: PendingFileCleanup {
        PendingFileCleanup(
            storeURL: root.appending(path: "pending-cleanup.json"),
            allowedDirectories: [root.appending(path: "audio", directoryHint: .isDirectory)],
            trustedAncestor: root
        )
    }

    private func sender(transport: (any CoreIntakeTransport)? = nil) -> CoreDeliverySender {
        var sender = CoreDeliverySender(
            settings: CoreDeliverySettings(
                isEnabled: true, intakeURL: server.url, connectionID: Self.connection,
                ownerEmail: "owner@synthetic-tv.test", installationID: "twinvault-test-installation"
            ),
            keys: MemoryKeyStore(keys: [Self.connection: CoreDeliverySenderTests.token]),
            transport: transport ?? URLSessionCoreIntakeTransport(timeout: 5)
        )
        sender.sleep = { _ in }
        sender.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        return sender
    }

    /// A finished, approved meeting with one certified microphone transcript.
    private func meeting(start offset: TimeInterval = 0) -> Meeting {
        let id = UUID(), recordingID = UUID(), transcriptionID = UUID()
        let segment = TranscriptSegment(
            meetingID: id, transcriptionID: transcriptionID, transcriptionVersion: 1, sequenceNumber: 0,
            startTime: 1, endTime: 2, text: "Frase privada", sourceRecordingID: recordingID,
            providerIdentifier: "test.provider", localeIdentifier: "es-ES"
        )
        let recording = AudioRecordingReference(
            id: recordingID, meetingID: id, relativePath: "\(id).m4a", channel: .microphone, meetingTimelineOffset: 0,
            assetMetadata: AudioAssetMetadata(sha256: String(repeating: "a", count: 64), mimeType: "audio/mp4", byteSize: 1, duration: 5)
        )
        let version = TranscriptionVersion(
            transcriptionID: transcriptionID, meetingID: id, sourceRecordingID: recordingID, version: 1,
            status: .completed, segments: [segment]
        )
        var meeting = Meeting(
            id: id, title: "Reunión \(Int(offset))", startDate: Date(timeIntervalSince1970: 10_000 + offset),
            endDate: Date(timeIntervalSince1970: 11_000 + offset), audioRecordings: [recording],
            transcriptSegments: [segment], transcriptionVersions: [version],
            attendeeEmails: ["ana@cliente-tv.test"], processingState: .readyForReview(warnings: []), status: .completed
        )
        try! meeting.approve(at: Date(timeIntervalSince1970: 20_000 + offset))
        return meeting
    }

    // MARK: What is held

    func testTheHoldFollowsTheDeletionModel() throws {
        let inFlight = UUID(), prepared = UUID(), committed = UUID(), held = UUID(), free = UUID()
        XCTAssertEqual(CoreDeliveryHold.derive(inMemory: [inFlight], cleanup: .missing), CoreDeliveryHold(meetingIDs: [inFlight]))

        var record = PendingFileCleanup.Record()
        record.plans = [
            .init(meetingID: prepared, paths: [], state: .prepared),
            .init(meetingID: committed, paths: [], state: .committed),
            .init(meetingID: held, paths: [], state: .held),
        ]
        let hold = CoreDeliveryHold.derive(inMemory: [inFlight], cleanup: .record(record))
        for id in [inFlight, prepared, committed, held] { XCTAssertTrue(hold.blocks(id)) }
        XCTAssertFalse(hold.blocks(free))

        let unreadable = CoreDeliveryHold.derive(inMemory: [], cleanup: .unreadable)
        XCTAssertTrue(unreadable.all)
        XCTAssertTrue(unreadable.blocks(free))
    }

    func testADurablePlanOnDiskHoldsItsMeetingAndAnUnreadableRecordHoldsAll() throws {
        let deleting = UUID(), other = UUID()
        try cleanup.prepareDeletion(meetingID: deleting, urls: [])
        let hold = CoreDeliveryHold.derive(inMemory: [], cleanup: cleanup.loadRecord())
        XCTAssertTrue(hold.blocks(deleting))
        XCTAssertFalse(hold.blocks(other))

        try Data("{not json".utf8).write(to: cleanup.plansURL)
        XCTAssertEqual(cleanup.loadRecord(), .unreadable)
        XCTAssertTrue(CoreDeliveryHold.derive(inMemory: [], cleanup: cleanup.loadRecord()).blocks(other))
    }

    // MARK: Checked again right before the send

    /// The deletion starts after the meeting was read and its package frozen: nothing is sent.
    func testAMeetingWhoseDeletionStartsBeforeTheSendIsNotSent() async throws {
        let store = SavedMeetings()
        let target = meeting(), kept = meeting(start: 5_000)
        await store.putIfMissing([target, kept])
        let deleting = DeletionFlag()
        // The deletion begins once the package is frozen (the first write the sender makes).
        let hooked = HoldAfterFirstWrite(inner: store, flag: deleting, id: target.id)
        let report = await sender().drain([target, kept], store: hooked, skipping: { await deleting.ids() })
        XCTAssertEqual(report.sent, [kept.id])
        XCTAssertEqual(server.requests.count, 1)
        let body = try XCTUnwrap(server.requests.first?.body)
        let sent = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        XCTAssertEqual((sent?["origin"] as? [String: Any])?["conversation_id"] as? String, kept.id.uuidString.lowercased())
        XCTAssertFalse(report.changedMeanwhile.contains(target.id))
        let left = await store.meeting(target.id)
        XCTAssertEqual(left?.approval?.coreDelivery, .pending)
    }

    /// Core is unavailable at the first attempt and the deletion starts while waiting: no retry.
    func testNoRetryLeavesForAMeetingBeingDeleted() async throws {
        let store = SavedMeetings()
        let target = meeting()
        await store.putIfMissing([target])
        let deleting = DeletionFlag()
        server.enqueue({ _ in .init(status: 503) })
        var sender = sender()
        sender.sleep = { _ in await deleting.add(target.id) }
        let report = await sender.drain([target], store: store, skipping: { await deleting.ids() })
        XCTAssertEqual(server.requests.count, 1, "only the attempt made before the deletion started")
        XCTAssertTrue(report.sent.isEmpty)
        XCTAssertEqual(report.stop, .finished)
    }

    // MARK: Approval checked again before every attempt (Codex r4 P2)

    /// Core answers 503 and, during the wait, the approval stops being the one being sent: the old
    /// package does not leave again, nothing is recorded on the meeting, and the queue goes on.
    /// In memory, no network.
    func testNoRetryLeavesForAnApprovalThatIsNoLongerCurrent() async throws {
        let later = Date(timeIntervalSince1970: 30_000)
        let changes: [(String, @Sendable (inout Meeting) -> Void)] = [
            ("edited, back to review", { $0.notes.append(MeetingNote(meetingID: $0.id, text: "Añadida durante la espera")) }),
            ("approval withdrawn", { $0.approval = nil }),
            ("approved again", { $0.approval = nil; _ = try? $0.approve(at: later) }),
            ("no longer pending", { $0.approval?.coreDelivery = .reconcile }),
            ("package discarded", { $0.approval?.corePackage = nil }),
        ]
        for (label, change) in changes {
            let store = SavedMeetings()
            let target = meeting(), next = meeting(start: 5_000)
            await store.putIfMissing([target, next])
            let transport = MemoryCoreTransport(failFirst: 1)
            var sender = sender(transport: transport)
            sender.sleep = { _ in await store.edit(target.id, change) }

            let report = await sender.drain([target, next], store: store)

            let posted = await transport.conversations
            XCTAssertEqual(posted, [target.id, next.id], "one attempt each: \(label)")
            XCTAssertEqual(report.changedMeanwhile, [target.id], label)
            XCTAssertEqual(report.sent, [next.id], label)
            XCTAssertEqual(report.stop, .finished, label)
            let left = await store.meeting(target.id)
            XCTAssertNotEqual(left?.approval?.coreDelivery, .sent, label)
            XCTAssertNil(left?.approval?.coreRejection, label)
        }
    }

    /// Nothing changed during the waits: the same package goes again until Core takes it.
    func testRetriesGoOnWhileTheApprovalIsCurrent() async throws {
        let store = SavedMeetings()
        let target = meeting()
        await store.putIfMissing([target])
        let transport = MemoryCoreTransport(failFirst: 2)
        let report = await sender(transport: transport).drain([target], store: store)
        let posted = await transport.conversations
        XCTAssertEqual(posted, [target.id, target.id, target.id])
        XCTAssertEqual(report.sent, [target.id])
        XCTAssertTrue(report.changedMeanwhile.isEmpty)
    }

    // MARK: A lasting hold is explained (Codex r4 P3)

    @MainActor
    func testALastingHoldIsExplainedOnTheMeetingPage() throws {
        let approval = try XCTUnwrap(meeting().approval)
        let normal = MeetingApprovalBar.coreDeliveryText(approval)
        XCTAssertTrue(normal.contains("se enviará sola"))
        XCTAssertFalse(MeetingApprovalBar.needsAttention(approval))
        for reason in [CoreDeliveryHoldReason.pendingCleanup, .unreadableCleanupRecord] {
            let text = MeetingApprovalBar.coreDeliveryText(approval, hold: reason)
            XCTAssertTrue(text.hasPrefix("Retenida"), text)
            XCTAssertTrue(text.contains("«Borrado incompleto» en Inicio"), text)
            XCTAssertFalse(text.contains("se enviará sola"), text)
            XCTAssertTrue(MeetingApprovalBar.needsAttention(approval, hold: reason))
        }
        // Once sent, the hold is irrelevant.
        var sent = approval
        sent.coreDelivery = .sent
        XCTAssertEqual(MeetingApprovalBar.coreDeliveryText(sent, hold: .pendingCleanup), MeetingApprovalBar.coreDeliveryText(sent))
        XCTAssertFalse(MeetingApprovalBar.needsAttention(sent, hold: .pendingCleanup))
    }

    // MARK: Receipts never resurrect

    func testAReceiptForAMeetingDeletedMeanwhileDoesNotBringItBack() async throws {
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let target = meeting()
        try await repository.save(target)
        let store = RepositoryCoreDeliveryStore(repository: repository, isBlocked: { _ in false })
        // Deleted while its POST was in flight: the receipt finds no row and writes nothing.
        let transport = HookedTransport(inner: URLSessionCoreIntakeTransport(timeout: 5)) {
            try? await repository.delete(id: target.id)
        }
        let report = await sender(transport: transport).drain([target], store: store)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertTrue(report.sent.isEmpty)
        let gone = try await repository.meeting(id: target.id)
        XCTAssertNil(gone)
        let all = try await repository.meetings()
        XCTAssertTrue(all.isEmpty)
    }

    func testADeletionPlanWrittenMeanwhileRefusesTheReceiptInsideTheTransaction() async throws {
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let target = meeting()
        try await repository.save(target)
        let cleanup = self.cleanup
        // The in-memory check passes (the deletion had not started); the plan exists by the time
        // the write runs, so the durable check inside the transaction refuses it.
        let store = RepositoryCoreDeliveryStore(
            repository: repository, isBlocked: { _ in false },
            durableHold: { CoreDeliveryHold.derive(inMemory: [], cleanup: cleanup.loadRecord()).blocks($0) }
        )
        let identity = try XCTUnwrap(target.approval?.coreIdentity)
        try cleanup.prepareDeletion(meetingID: target.id, urls: [])
        let saved = try await store.updateDelivery(target.id, expected: identity) { $0.coreDelivery = .sent; return true }
        XCTAssertFalse(saved)
        let reread = try await repository.meeting(id: target.id)
        XCTAssertEqual(reread?.approval?.coreDelivery, .pending)
        let hidden = await store.current(target.id)
        XCTAssertNil(hidden)

        // Once the plan is cancelled (the deletion did not go ahead) it can be recorded again.
        try cleanup.cancelDeletion(meetingID: target.id)
        let later = try await store.updateDelivery(target.id, expected: identity) { $0.coreDelivery = .sent; return true }
        XCTAssertTrue(later)
    }

    // MARK: What the package carries

    /// The fields added after the package format (summary draft and its transcript revision,
    /// voice decisions, per-recording diarization generations) never reach the package: the same
    /// meeting gives the same payload with or without them.
    func testNewLocalFieldsDoNotEnterThePackage() throws {
        let builder = CoreCommunicationPackageBuilder(identity: CorePackageIdentity(
            connectionID: Self.connection, installationID: "twinvault-test-installation",
            ownerEmail: "owner@synthetic-tv.test", producerVersion: "0.9.0"
        ))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let manifestID = UUID(), key = UUID()
        var plain = meeting()
        plain.approval = nil
        var enriched = plain
        enriched.summaryDraft = MeetingSummaryDraft(
            minutes: "## Acta secreta del modelo local", coreSummary: "Resumen IA que no debe salir",
            commitments: [], generatedBy: MeetingSummaryGenerator(provider: "ollama", model: "modelo-local", version: "twinvault-resumen-1"),
            generatedAt: now, sourceTranscriptRevision: "revision-de-transcripcion-local"
        )
        enriched.voiceNamingDecisions = [VoiceNamingDecision(
            meetingID: plain.id, sourceRecordingID: plain.audioRecordings[0].id, speakerID: "S1", kind: .notAVoice
        )]
        let generation = UUID()
        enriched.setDiarizationGeneration(generation, for: plain.audioRecordings[0].id)
        var generationsOnly = plain
        generationsOnly.setDiarizationGeneration(generation, for: plain.audioRecordings[0].id)
        XCTAssertEqual(plain.reviewableContentFingerprint, generationsOnly.reviewableContentFingerprint,
                       "fingerprints never include diarization generations")
        XCTAssertEqual(plain.publishablePayloadFingerprint, generationsOnly.publishablePayloadFingerprint,
                       "fingerprints never include diarization generations")
        let at = Date(timeIntervalSince1970: 30_000)
        try plain.approve(at: at)
        try enriched.approve(at: at)
        XCTAssertNotEqual(plain.approval?.contentFingerprint, enriched.approval?.contentFingerprint,
                          "the approval still certifies the summary draft")

        let a = try builder.build(meeting: plain, now: now, manifestID: manifestID, idempotencyKey: key).sealed()
        let b = try builder.build(meeting: enriched, now: now, manifestID: manifestID, idempotencyKey: key).sealed()
        XCTAssertEqual(a.body, b.body)
        XCTAssertEqual(a.manifestSHA256, b.manifestSHA256)
        let text = String(decoding: b.body, as: UTF8.self)
        for leaked in [
            "Acta secreta", "Resumen IA", "modelo-local", "ollama", "notAVoice", "Frase privada",
            "revision-de-transcripcion-local", "diarizationGeneration", generation.uuidString,
            generation.uuidString.lowercased()
        ] {
            XCTAssertFalse(text.contains(leaked), leaked)
        }
    }

    func testTheLocalSummaryWarningIsNotAFinding() {
        let findings = CoreCommunicationPackageBuilder.findings([
            MeetingProcessingWarning(kind: .summaryUnavailable, stage: nil, message: "sin resumen"),
            MeetingProcessingWarning(kind: .diarizationUnavailable, stage: nil, message: "sin hablantes"),
        ])
        XCTAssertEqual(findings.map(\.code), ["twinvault_diarization_unavailable"])
        XCTAssertTrue(CoreCommunicationPackageBuilder.findings([
            MeetingProcessingWarning(kind: .summaryUnavailable, stage: nil, message: "sin resumen"),
        ]).isEmpty)
    }
}

/// Core in memory: 503 for the first `failFirst` requests, then its normal receipt.
actor MemoryCoreTransport: CoreIntakeTransport {
    private var failures: Int
    /// The meeting of every package received, in order.
    private(set) var conversations: [UUID] = []

    init(failFirst: Int) { failures = failFirst }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> CoreIntakeResponse {
        let package = try CorePackageValidator.validate(body: body, idempotencyHeader: headers["Idempotency-Key"])
        if case let .string(id)? = package.document["origin"]?["conversation_id"], let id = UUID(uuidString: id) {
            conversations.append(id)
        }
        if failures > 0 {
            failures -= 1
            return CoreIntakeResponse(status: 503, headers: [:], body: Data())
        }
        return CoreIntakeResponse(status: 201, headers: [:], body: FakeCoreServer.receipt(for: package))
    }
}

/// Meetings whose deletion started, as the app's in-memory state would say.
actor DeletionFlag {
    private var set: Set<UUID> = []
    func add(_ id: UUID) { set.insert(id) }
    func ids() -> Set<UUID> { set }
}

/// A store that marks `id` as being deleted right after the sender's first write for it (the
/// frozen package), and then hides it, as the app's store does for a held meeting.
struct HoldAfterFirstWrite: CoreDeliveryStore {
    let inner: SavedMeetings
    let flag: DeletionFlag
    let id: UUID

    func current(_ id: UUID) async -> Meeting? {
        if await flag.ids().contains(id) { return nil }
        return await inner.current(id)
    }

    func updateDelivery(
        _ id: UUID, expected: MeetingApproval.CoreIdentity, _ change: @Sendable (inout MeetingApproval) -> Bool
    ) async throws -> Bool {
        if await flag.ids().contains(id) { return false }
        let saved = try await inner.updateDelivery(id, expected: expected, change)
        if id == self.id { await flag.add(id) }
        return saved
    }
}
