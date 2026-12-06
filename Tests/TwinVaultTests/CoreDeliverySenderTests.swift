import Foundation
import Network
import XCTest
@testable import TwinVault

/// A fake Core on 127.0.0.1 (random port): real HTTP over a real socket, scripted answers.
/// It checks every package with TwinVault's copy of Core's validator, like the real intake would.
final class FakeCoreServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    struct Reply: Sendable {
        var status: Int
        var body: Data = Data()
        var headers: [String: String] = [:]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-core")
    private let lock = NSLock()
    private var _requests: [Request] = []
    private var script: [(Request) -> Reply] = []
    private var receipts: [String: Data] = [:]
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    var requests: [Request] { lock.withLock { _requests } }
    var url: URL { URL(string: "http://127.0.0.1:\(port)/api/v1/communications/packages")! }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [unowned self] connection in self.serve(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    deinit { listener.cancel() }

    func stop() { listener.cancel() }

    /// Answers in order; once the script is used up, every request gets Core's normal answer.
    func enqueue(_ replies: (Request) -> Reply...) { lock.withLock { script += replies } }

    /// What the real intake does with a valid package: 201 with a receipt, 200 with the same
    /// receipt (`replayed: true`) for the same idempotency key and digest.
    func coreAnswer(_ request: Request) -> Reply {
        guard request.headers["authorization"] == "Bearer " + CoreDeliverySenderTests.token else {
            return Self.problem(401, "invalid_credentials")
        }
        guard request.headers["content-type"] == "application/json" else { return Self.problem(415, "unsupported_media_type") }
        let result: CorePackageValidator.Result
        do {
            result = try CorePackageValidator.validate(body: request.body, idempotencyHeader: request.headers["idempotency-key"])
        } catch let rejection as CorePackageRejection {
            return Self.problem(rejection.status, rejection.code)
        } catch {
            return Self.problem(400, "schema_invalid")
        }
        let key = request.headers["idempotency-key"] ?? ""
        return lock.withLock {
            if let first = receipts[key] {
                var receipt = try! JSONSerialization.jsonObject(with: first) as! [String: Any]
                guard receipt["manifest_sha256"] as? String == result.manifestSHA256 else {
                    return Self.problem(409, "idempotency_conflict")
                }
                receipt["replayed"] = true
                return Reply(status: 200, body: try! JSONSerialization.data(withJSONObject: receipt))
            }
            let receipt = Self.receipt(for: result)
            receipts[key] = receipt
            return Reply(status: 201, body: receipt)
        }
    }

    static func receipt(for result: CorePackageValidator.Result, digest: String? = nil, state: String = "current") -> Data {
        let conversation = result.document["origin"]?["conversation_id"]
        guard case let .string(conversationID)? = conversation else { return Data() }
        return try! JSONSerialization.data(withJSONObject: [
            "publication_id": UUID().uuidString.lowercased(), "conversation_id": conversationID, "version": 1,
            "state": state, "manifest_sha256": digest ?? result.manifestSHA256,
            "received_at": "2026-12-06T10:00:00Z", "replayed": false,
        ])
    }

    static func problem(_ status: Int, _ code: String) -> Reply {
        Reply(status: status, body: Data(#"{"status":\#(status),"code":"\#(code)"}"#.utf8))
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.respond(to: request, on: connection)
            } else if complete || error != nil {
                connection.cancel()
            } else {
                self.read(connection, buffer: buffer)
            }
        }
    }

    private static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = head[0].split(separator: " ")
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(start[0]), path: String(start[1]), headers: headers, body: Data(body.prefix(length)))
    }

    private func respond(to request: Request, on connection: NWConnection) {
        let next: ((Request) -> Reply)? = lock.withLock {
            _requests.append(request)
            return script.isEmpty ? nil : script.removeFirst()
        }
        let reply = next?(request) ?? coreAnswer(request)
        var head = "HTTP/1.1 \(reply.status) Status\r\nContent-Type: application/json\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n"
        for (name, value) in reply.headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        connection.send(content: Data(head.utf8) + reply.body, completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// Keys from memory, never from the real Keychain.
struct MemoryKeyStore: CoreIntakeKeyStoring {
    let keys: [UUID: String]
    func key(for connectionID: UUID) -> String? { keys[connectionID] }
}

/// Saved meetings, as the repository would keep them; the sender's store.
actor SavedMeetings: CoreDeliveryStore {
    private(set) var byID: [UUID: Meeting] = [:]
    /// Writes made by the sender.
    private(set) var saves = 0
    func put(_ meeting: Meeting) { byID[meeting.id] = meeting }
    func putIfMissing(_ meetings: [Meeting]) { for meeting in meetings where byID[meeting.id] == nil { byID[meeting.id] = meeting } }
    func edit(_ id: UUID, _ change: (inout Meeting) -> Void) { if var meeting = byID[id] { change(&meeting); byID[id] = meeting } }
    func all() -> [Meeting] { Array(byID.values) }
    func meeting(_ id: UUID) -> Meeting? { byID[id] }

    func current(_ id: UUID) async -> Meeting? { byID[id] }
    func updateDelivery(
        _ id: UUID, expected: MeetingApproval.CoreIdentity, _ change: @Sendable (inout MeetingApproval) -> Bool
    ) async throws -> Bool {
        guard var meeting = byID[id], var approval = meeting.currentApproval(expected), change(&approval) else { return false }
        meeting.approval = approval
        byID[id] = meeting
        saves += 1
        return true
    }
}

/// Runs `before` ahead of each request: what the owner does while the sender waits for Core.
struct HookedTransport: CoreIntakeTransport {
    let inner: any CoreIntakeTransport
    let before: @Sendable () async -> Void
    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> CoreIntakeResponse {
        await before()
        return try await inner.post(url, body: body, headers: headers)
    }
}

final class CoreDeliverySenderTests: XCTestCase {
    static let connection = UUID(uuidString: "3737A589-2D2C-4517-BCE4-A3CC31F5B419")!
    static let token = "coos_ci.0b7a5a2e-8a3e-4d7c-9f00-1e2d3c4b5a69." + String(repeating: "s3cr3tK3y", count: 6)

    private var server: FakeCoreServer!
    private let sleeps = SleepLog()

    final class SleepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [TimeInterval] = []
        var all: [TimeInterval] { lock.withLock { values } }
        func add(_ value: TimeInterval) { lock.withLock { values.append(value) } }
    }

    override func setUpWithError() throws {
        server = try FakeCoreServer()
    }

    override func tearDown() {
        server.stop()
        server = nil
    }

    private func settings(enabled: Bool = true, url: URL? = nil) -> CoreDeliverySettings {
        CoreDeliverySettings(
            isEnabled: enabled, intakeURL: url ?? server.url, connectionID: Self.connection,
            ownerEmail: "owner@synthetic-tv.test", installationID: "twinvault-test-installation"
        )
    }

    private func sender(
        _ settings: CoreDeliverySettings? = nil, keys: [UUID: String]? = nil,
        before: (@Sendable () async -> Void)? = nil
    ) -> CoreDeliverySender {
        let transport: any CoreIntakeTransport = URLSessionCoreIntakeTransport(timeout: 5)
        var sender = CoreDeliverySender(
            settings: settings ?? self.settings(),
            keys: MemoryKeyStore(keys: keys ?? [Self.connection: Self.token]),
            transport: before.map { HookedTransport(inner: transport, before: $0) } ?? transport
        )
        let log = sleeps
        sender.sleep = { log.add($0) }
        sender.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        return sender
    }

    /// A finished, approved meeting with one certified microphone transcript (fresh ids).
    private func meeting(start offset: TimeInterval = 0, id: UUID = UUID()) -> Meeting {
        let recordingID = UUID(), transcriptionID = UUID()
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
        XCTAssertEqual(meeting.transcriptReviewAttestations.count, 1)
        return meeting
    }

    private func unwrap(_ store: SavedMeetings, _ id: UUID) async throws -> Meeting {
        let meeting = await store.meeting(id)
        return try XCTUnwrap(meeting)
    }

    /// The meetings are in the store (as in the repository) and the sender reads them from there.
    private func drain(
        _ sender: CoreDeliverySender, _ meetings: [Meeting], into store: SavedMeetings,
        skipping: @escaping @Sendable () async -> Set<UUID> = { [] }
    ) async -> CoreDeliverySender.Report {
        await store.putIfMissing(meetings)
        return await sender.drain(meetings, store: store, skipping: skipping)
    }

    // MARK: Off by default

    func testOffByDefaultTouchesNothing() async {
        let store = SavedMeetings()
        var off = CoreDeliverySettings()
        XCTAssertFalse(off.isEnabled)
        off.intakeURL = server.url
        let report = await drain(sender(off), [meeting()], into: store)
        XCTAssertEqual(report.stop, .disabled)
        XCTAssertTrue(server.requests.isEmpty)
        let saves = await store.saves
        XCTAssertEqual(saves, 0)

        XCTAssertEqual(CoreDeliverySettings.load(from: UserDefaults(suiteName: "core-delivery-\(UUID())")!), CoreDeliverySettings())
    }

    func testSwitchedOnButIncompleteStaysOff() async {
        let store = SavedMeetings()
        let cases: [CoreDeliverySender] = [
            sender(keys: [:]),                                                     // no key in the Keychain
            sender(keys: [Self.connection: "coos_svc.whatever.secret"]),            // not an intake key
            sender(settings(url: URL(string: "http://core.example/api")!)),       // plain HTTP outside loopback
            sender({ var s = settings(); s.ownerEmail = nil; return s }()),
            sender({ var s = settings(); s.connectionID = nil; return s }()),
        ]
        for sender in cases {
            let report = await drain(sender, [meeting()], into: store)
            XCTAssertEqual(report.stop, .disabled)
        }
        XCTAssertTrue(server.requests.isEmpty)
    }

    // MARK: Sending

    func testSendsInOrderWithTheKeyAndMarksSentOnlyWithCoresReceipt() async throws {
        let store = SavedMeetings()
        let older = meeting(start: 0), newer = meeting(start: 5_000)
        let report = await drain(sender(), [newer, older], into: store)

        XCTAssertEqual(report.stop, .finished)
        XCTAssertEqual(report.sent, [older.id, newer.id])
        let requests = server.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.path, "/api/v1/communications/packages")
            XCTAssertEqual(request.headers["authorization"], "Bearer " + Self.token)
            XCTAssertEqual(request.headers["content-type"], "application/json")
        }
        let first = try CorePackageValidator.validate(body: requests[0].body)
        XCTAssertEqual(first.document["origin"]?["conversation_id"], .string(older.id.uuidString.lowercased()))
        XCTAssertEqual(first.document["manifest"]?["idempotency_key"], .string(requests[0].headers["idempotency-key"]!))

        let saved = await store.byID
        for meeting in [older, newer] {
            let approval = try XCTUnwrap(saved[meeting.id]?.approval)
            XCTAssertEqual(approval.coreDelivery, .sent)
            XCTAssertNotNil(approval.corePublicationID)
            XCTAssertEqual(approval.sentToCoreAt, Date(timeIntervalSince1970: 1_800_000_000))
        }
        XCTAssertTrue(Meeting.awaitingCoreDelivery(Array(saved.values)).isEmpty)
        XCTAssertTrue(sleeps.all.isEmpty)
    }

    func testRetriesServerErrorsWithGrowingWaitsAndTheSameBytes() async throws {
        let store = SavedMeetings()
        server.enqueue({ _ in .init(status: 503) }, { _ in FakeCoreServer.problem(500, "boom") })
        let report = await drain(sender(), [meeting()], into: store)

        XCTAssertEqual(report.stop, .finished)
        XCTAssertEqual(report.sent.count, 1)
        let requests = server.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(Set(requests.map(\.body)).count, 1)
        XCTAssertEqual(Set(requests.compactMap { $0.headers["idempotency-key"] }).count, 1)
        XCTAssertEqual(sleeps.all, [2, 4])
    }

    func testUnreachableCoreLeavesTheFrozenPackageForTheNextDrain() async throws {
        let store = SavedMeetings()
        let pending = meeting()
        server.enqueue({ _ in .init(status: 502) }, { _ in .init(status: 502) }, { _ in .init(status: 502) },
                       { _ in .init(status: 502) }, { _ in .init(status: 502) })
        let first = await drain(sender(), [pending], into: store)
        XCTAssertEqual(first.stop, .unreachable)
        XCTAssertEqual(server.requests.count, 5)
        XCTAssertEqual(sleeps.all, [2, 4, 8, 16])
        var saved = try await unwrap(store, pending.id)
        XCTAssertEqual(saved.approval?.coreDelivery, .pending)
        let frozen = try XCTUnwrap(saved.approval?.corePackage)

        // Nobody listening at all: same outcome, nothing marked.
        let closed = try FakeCoreServer()
        let closedURL = closed.url
        closed.stop()
        let offline = await drain(sender(settings(url: closedURL)), [saved], into: store)
        XCTAssertEqual(offline.stop, .unreachable)

        // Core answered the first time but the answer was lost: the next drain repeats the same
        // bytes and Core replies 200 with the same receipt.
        saved = try await unwrap(store, pending.id)
        _ = server.coreAnswer(.init(method: "POST", path: "/", headers: [
            "authorization": "Bearer " + Self.token, "content-type": "application/json", "idempotency-key": frozen.idempotencyKey,
        ], body: frozen.body))
        let again = await drain(sender(), [saved], into: store)
        XCTAssertEqual(again.sent, [pending.id])
        XCTAssertEqual(server.requests.last?.body, frozen.body)
        let resent = try await unwrap(store, pending.id)
        XCTAssertEqual(resent.approval?.corePackage, frozen)
    }

    func testPackageRejectionsAreMarkedWithTheirReasonAndNotRetried() async throws {
        let store = SavedMeetings()
        let refused = meeting(start: 0), next = meeting(start: 5_000)
        server.enqueue({ _ in FakeCoreServer.problem(422, "quote_invalid") })
        let report = await drain(sender(), [refused, next], into: store)

        XCTAssertEqual(report.stop, .finished)
        XCTAssertEqual(report.rejected, [refused.id: "quote_invalid"])
        XCTAssertEqual(report.sent, [next.id])
        XCTAssertEqual(server.requests.count, 2)
        let saved = try await unwrap(store, refused.id).approval!
        XCTAssertEqual(saved.coreDelivery, .rejected)
        XCTAssertEqual(saved.coreRejection?.code, "quote_invalid")
        XCTAssertEqual(saved.coreRejection?.status, 422)
        let refusedMeeting = try await unwrap(store, refused.id)
        XCTAssertTrue(Meeting.awaitingCoreDelivery([refusedMeeting]).isEmpty)

        // A rejection whose body is not Core's shape keeps a neutral code, never the text.
        server.enqueue({ _ in .init(status: 422, body: Data("<html>whatever</html>".utf8)) })
        let other = await drain(sender(), [meeting(start: 9_000)], into: store)
        XCTAssertEqual(other.rejected.values.first, "http_422")
    }

    func testKeyIntakeAndRateProblemsStopTheDrainAndLeaveMeetingsPending() async throws {
        let cases: [(FakeCoreServer.Reply, CoreDeliverySender.StopReason)] = [
            (FakeCoreServer.problem(401, "invalid_credentials"), .invalidCredentials),
            (.init(status: 404), .intakeUnavailable),
            (.init(status: 429, body: Data(#"{"status":429,"code":"rate_limited"}"#.utf8), headers: ["Retry-After": "300"]),
             .rateLimited(retryAfter: 300)),
        ]
        for (reply, expected) in cases {
            let store = SavedMeetings()
            let before = server.requests.count
            server.enqueue({ _ in reply })
            let report = await drain(sender(), [meeting(start: 0), meeting(start: 5_000)], into: store)
            XCTAssertEqual(report.stop, expected)
            XCTAssertEqual(server.requests.count - before, 1, "\(expected): the second meeting waits")
            XCTAssertTrue(report.sent.isEmpty)
            XCTAssertTrue(report.rejected.isEmpty)
            let saved = await store.all()
            XCTAssertTrue(saved.allSatisfy { $0.approval?.coreDelivery == .pending })
        }
        XCTAssertTrue(sleeps.all.isEmpty)
    }

    func testAReceiptForAnotherPackageIsNotAConfirmation() async throws {
        let store = SavedMeetings()
        let pending = meeting()
        server.enqueue({ request in
            let result = try! CorePackageValidator.validate(body: request.body)
            return .init(status: 201, body: FakeCoreServer.receipt(for: result, digest: String(repeating: "e", count: 64)))
        })
        let report = await drain(sender(), [pending], into: store)
        XCTAssertEqual(report.stop, .unexpectedReceipt)
        let stillPending = try await unwrap(store, pending.id)
        XCTAssertEqual(stillPending.approval?.coreDelivery, .pending)
    }

    func testMeetingsThatCannotBeBuiltAreRejectedLocallyWithoutSending() async throws {
        let store = SavedMeetings()
        var notesOnly = Meeting(title: "Solo notas", startDate: Date(timeIntervalSince1970: 1), status: .completed)
        notesOnly.notes = [MeetingNote(meetingID: notesOnly.id, text: "nota")]
        try notesOnly.approve()
        let report = await drain(sender(), [notesOnly], into: store)
        XCTAssertEqual(report.rejected, [notesOnly.id: "local_no_certified_transcript"])
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testMeetingsBeingDeletedAreNotSent() async throws {
        let store = SavedMeetings()
        let deleting = meeting(start: 0), kept = meeting(start: 5_000)
        let report = await drain(sender(), [deleting, kept], into: store, skipping: { [deleting.id] })
        XCTAssertEqual(report.sent, [kept.id])
        XCTAssertEqual(server.requests.count, 1)
        let untouched = try await unwrap(store, deleting.id)
        XCTAssertEqual(untouched, deleting)
    }

    func testTheKeyNeverReachesTheSavedMeeting() async throws {
        let store = SavedMeetings()
        _ = await drain(sender(), [meeting()], into: store)
        let encoded = try JSONEncoder().encode(await store.all())
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("s3cr3tK3y"))
        XCTAssertNil(String(decoding: encoded, as: UTF8.self).range(of: "coos_ci"))
    }

    func testOldStoredApprovalsStillDecode() throws {
        let legacy = Data(#"{"approvedAt":0,"contentFingerprint":"abc","coreDelivery":"pending"}"#.utf8)
        let approval = try JSONDecoder().decode(MeetingApproval.self, from: legacy)
        XCTAssertEqual(approval.coreDelivery, .pending)
        XCTAssertNil(approval.corePackage)
    }

    func testIntakeKeyFormatIsCoresOne() {
        XCTAssertTrue(CoreIntakeKeyFormat.isValid(Self.token))
        XCTAssertFalse(CoreIntakeKeyFormat.isValid("coos_ci.0B7A5A2E-8A3E-4D7C-9F00-1E2D3C4B5A69." + String(repeating: "x", count: 40)))
        XCTAssertFalse(CoreIntakeKeyFormat.isValid("coos_ci.0b7a5a2e-8a3e-4d7c-9f00-1e2d3c4b5a69.short"))
        XCTAssertFalse(CoreIntakeKeyFormat.isValid("coos_svc.0b7a5a2e-8a3e-4d7c-9f00-1e2d3c4b5a69." + String(repeating: "x", count: 40)))
    }

    // MARK: Codex r1

    func testAnEditMadeWhileWaitingForCoreIsKept() async throws {
        let store = SavedMeetings()
        let pending = meeting()
        let edited = Date(timeIntervalSince1970: 1_900_000_000)
        let report = await drain(sender(before: { await store.edit(pending.id) { $0.updatedAt = edited } }), [pending], into: store)
        XCTAssertEqual(report.sent, [pending.id])
        let saved = try await unwrap(store, pending.id)
        XCTAssertEqual(saved.updatedAt, edited, "the sender writes only the delivery fields")
        XCTAssertEqual(saved.approval?.coreDelivery, .sent)
    }

    func testAChangeOrNewApprovalWhileWaitingIsNotMarkedSent() async throws {
        // A note added while waiting: the approval no longer holds, so nothing is recorded on it.
        let store = SavedMeetings()
        let changed = meeting()
        let note = MeetingNote(meetingID: changed.id, text: "Añadida mientras se enviaba")
        let report = await drain(sender(before: { await store.edit(changed.id) { $0.notes.append(note) } }), [changed], into: store)
        XCTAssertEqual(report.changedMeanwhile, [changed.id])
        XCTAssertTrue(report.sent.isEmpty)
        let saved = try await unwrap(store, changed.id)
        XCTAssertEqual(saved.notes.last, note)
        XCTAssertEqual(saved.approval?.coreDelivery, .pending)
        guard case .changedAfterApproval = saved.approvalState else { return XCTFail("still approved") }

        // Approved again while waiting: the new approval is left pending, for the next drain.
        let other = SavedMeetings()
        let reapproved = meeting(start: 5_000)
        let later = Date(timeIntervalSince1970: 30_000)
        let second = await drain(sender(before: {
            await other.edit(reapproved.id) { $0.approval = nil; _ = try? $0.approve(at: later) }
        }), [reapproved], into: other)
        XCTAssertEqual(second.changedMeanwhile, [reapproved.id])
        let fresh = try await unwrap(other, reapproved.id)
        XCTAssertEqual(fresh.approval?.approvedAt, later)
        XCTAssertEqual(fresh.approval?.coreDelivery, .pending)
        XCTAssertNil(fresh.approval?.corePackage)
    }

    func testAnOlderCopySavedLaterKeepsTheDeliveryOfTheSameApproval() throws {
        var older = meeting()
        var stored = older
        stored.approval?.coreDelivery = .sent
        stored.approval?.corePublicationID = UUID()
        older.notes = []   // the interface saves its copy taken before the receipt
        let merged = try XCTUnwrap(older.approval?.keepingCoreDelivery(of: stored.approval))
        XCTAssertEqual(merged.coreDelivery, .sent)
        XCTAssertEqual(merged.corePublicationID, stored.approval?.corePublicationID)

        // A different approval keeps its own (pending) delivery.
        var reapproved = older
        reapproved.approval = nil
        try reapproved.approve(at: Date(timeIntervalSince1970: 99_000))
        XCTAssertEqual(reapproved.approval?.keepingCoreDelivery(of: stored.approval).coreDelivery, .pending)
    }

    func testRepositoryUpdatesOnlyWhatTheChangeAllows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("core-delivery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        let pending = meeting()
        try await repository.save(pending)
        let store = RepositoryCoreDeliveryStore(repository: repository, isBlocked: { _ in false })
        let identity = try XCTUnwrap(pending.approval?.coreIdentity)
        let saved = try await store.updateDelivery(pending.id, expected: identity) { $0.coreDelivery = .sent; return true }
        XCTAssertTrue(saved)
        let reread = try await repository.meeting(id: pending.id)
        XCTAssertEqual(reread?.approval?.coreDelivery, .sent)
        let wrong = MeetingApproval.CoreIdentity(approvedAt: .distantPast, contentFingerprint: "x", payloadFingerprint: nil)
        let refused = try await store.updateDelivery(pending.id, expected: wrong) { $0.coreDelivery = .rejected; return true }
        XCTAssertFalse(refused)
        let blocked = RepositoryCoreDeliveryStore(repository: repository, isBlocked: { _ in true })
        let none = await blocked.current(pending.id)
        XCTAssertNil(none)
        let blockedWrite = try await blocked.updateDelivery(pending.id, expected: identity) { _ in true }
        XCTAssertFalse(blockedWrite)
    }

    func testRedirectionsAreRefusedAndTheOtherServerGetsNothing() async throws {
        let elsewhere = try FakeCoreServer()
        defer { elsewhere.stop() }
        for status in [307, 308, 302] {
            let store = SavedMeetings()
            let target = elsewhere.url.absoluteString
            server.enqueue({ _ in .init(status: status, headers: ["Location": target]) })
            let report = await drain(sender(), [meeting()], into: store)
            XCTAssertEqual(report.stop, .redirected, "\(status)")
            let saved = await store.all()
            XCTAssertTrue(saved.allSatisfy { $0.approval?.coreDelivery == .pending })
        }
        XCTAssertTrue(elsewhere.requests.isEmpty)
    }

    func testAReceiptForAWithdrawnOrReplacedVersionNeedsTheOwner() async throws {
        for state in ["withdrawn", "superseded"] {
            let store = SavedMeetings()
            let pending = meeting(), next = meeting(start: 5_000)
            server.enqueue({ request in
                let result = try! CorePackageValidator.validate(body: request.body)
                return .init(status: 200, body: FakeCoreServer.receipt(for: result, state: state))
            })
            let report = await drain(sender(), [pending, next], into: store)
            XCTAssertEqual(report.reconcile, [pending.id: "receipt_" + state])
            XCTAssertEqual(report.sent, [next.id])
            let saved = try await unwrap(store, pending.id).approval!
            XCTAssertEqual(saved.coreDelivery, .reconcile)
            XCTAssertNotNil(saved.corePublicationID)
            XCTAssertNil(saved.sentToCoreAt)
            // Withdrawn: sent again as a supersede of it. Superseded: Core's head is unknown here.
            XCTAssertEqual(MeetingApprovalBar.canSendAgain(saved), state == "withdrawn")
        }
        // Any other state is not understood: stop, nothing recorded.
        let store = SavedMeetings()
        let odd = meeting()
        server.enqueue({ request in
            .init(status: 201, body: FakeCoreServer.receipt(for: try! CorePackageValidator.validate(body: request.body), state: "draft"))
        })
        let report = await drain(sender(), [odd], into: store)
        XCTAssertEqual(report.stop, .unexpectedReceipt)
        let untouched = try await unwrap(store, odd.id)
        XCTAssertEqual(untouched.approval?.coreDelivery, .pending)
    }

    func testCoreConflictsAreLeftToReconcileAndTheRestContinues() async throws {
        for code in ["stale_head", "conversation_exists"] {
            let store = SavedMeetings()
            let held = meeting(), next = meeting(start: 5_000)
            server.enqueue({ _ in FakeCoreServer.problem(409, code) })
            let report = await drain(sender(), [held, next], into: store)
            XCTAssertEqual(report.reconcile, [held.id: code])
            XCTAssertEqual(report.sent, [next.id])
            let saved = try await unwrap(store, held.id).approval!
            XCTAssertEqual(saved.coreDelivery, .reconcile)
            XCTAssertFalse(MeetingApprovalBar.coreDeliveryText(saved).contains("No se reintentará"))
            // Sending a new package would not reconcile anything without Core's current head.
            XCTAssertFalse(MeetingApprovalBar.canSendAgain(saved))
            XCTAssertTrue(MeetingApprovalBar.coreDeliveryText(saved).contains("conciliarla en Company OS"))
        }
    }

    func testConfigurationProblemsStopAndKeepThePackagePending() async throws {
        for (status, code) in [(403, "owner_not_participant"), (403, "installation_mismatch"), (403, "comms_forbidden"), (422, "approval_mismatch")] {
            let store = SavedMeetings()
            let before = server.requests.count
            server.enqueue({ _ in FakeCoreServer.problem(status, code) })
            let report = await drain(sender(), [meeting(), meeting(start: 5_000)], into: store)
            XCTAssertEqual(report.stop, .configuration(code: code))
            XCTAssertEqual(server.requests.count - before, 1)
            let saved = await store.all()
            XCTAssertTrue(saved.allSatisfy { $0.approval?.coreDelivery == .pending && $0.approval?.coreRejection == nil })
        }
    }

    func testClientDefectsStopKeepPendingAndShowTheReason() async throws {
        for (status, code) in [(413, "request_too_large"), (415, "unsupported_media_type"), (409, "manifest_reused")] {
            let store = SavedMeetings()
            let first = meeting()
            server.enqueue({ _ in FakeCoreServer.problem(status, code) })
            let report = await drain(sender(), [first, meeting(start: 5_000)], into: store)
            XCTAssertEqual(report.stop, .clientDefect(code: code))
            let saved = try await unwrap(store, first.id).approval!
            XCTAssertEqual(saved.coreDelivery, .pending)
            XCTAssertEqual(saved.coreRejection?.code, code)
            XCTAssertTrue(MeetingApprovalBar.canSendAgain(saved))
            XCTAssertTrue(MeetingApprovalBar.coreDeliveryText(saved).contains(code))
        }
    }

    func testClassificationOfCoreAnswers() {
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 400, code: "schema_invalid"), .contentRefused)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 422, code: "summary_not_admitted"), .contentRefused)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 422, code: "something_new"), .contentRefused)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 401, code: "invalid_credentials"), .configuration)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 400, code: "ambiguous_credentials"), .configuration)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 503, code: "comms_not_installed"), .configuration)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 403, code: "policy_not_active"), .configuration)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 409, code: "idempotency_conflict"), .clientDefect)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 409, code: "http_409"), .reconcile)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 400, code: "idempotency_header_mismatch"), .clientDefect)
        XCTAssertEqual(CoreIntakeAnswer.classify(status: 418, code: "http_418"), .clientDefect)
        // The rejected text tells the owner what to do; it never says it will not be retried.
        var approval = MeetingApproval(approvedAt: .now, contentFingerprint: "a", payloadFingerprint: "b", coreDelivery: .rejected)
        approval.coreRejection = .init(status: 422, code: "quote_invalid", at: .now)
        XCTAssertTrue(MeetingApprovalBar.coreDeliveryText(approval).contains("vuelve a darla por buena"))
        XCTAssertFalse(MeetingApprovalBar.canSendAgain(approval))
    }

    // MARK: Codex r2

    func testCoreStateChangesResendTheSameBytesAndKey() async throws {
        let store = SavedMeetings()
        let pending = meeting()
        server.enqueue({ _ in FakeCoreServer.problem(409, "comms_state_changed") },
                       { _ in FakeCoreServer.problem(503, "comms_busy") })
        let report = await drain(sender(), [pending], into: store)
        XCTAssertEqual(report.sent, [pending.id])
        let requests = server.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(Set(requests.map(\.body)).count, 1)
        XCTAssertEqual(Set(requests.compactMap { $0.headers["idempotency-key"] }).count, 1)
        XCTAssertEqual(sleeps.all, [2, 4])

        // Still changing after every attempt: stop, pending, the same package kept for later.
        let other = SavedMeetings()
        let busy = meeting(start: 5_000)
        server.enqueue({ _ in FakeCoreServer.problem(409, "comms_state_changed") }, { _ in FakeCoreServer.problem(409, "comms_state_changed") },
                       { _ in FakeCoreServer.problem(409, "comms_state_changed") }, { _ in FakeCoreServer.problem(409, "comms_state_changed") },
                       { _ in FakeCoreServer.problem(409, "comms_state_changed") })
        let stopped = await drain(sender(), [busy], into: other)
        XCTAssertEqual(stopped.stop, .retryLater(code: "comms_state_changed"))
        let saved = try await unwrap(other, busy.id).approval!
        XCTAssertEqual(saved.coreDelivery, .pending)
        XCTAssertNotNil(saved.corePackage)
    }

    func testAnIdempotencyConflictKeepsThePackageAndOffersNoNewKey() async throws {
        let store = SavedMeetings()
        let pending = meeting()
        server.enqueue({ _ in FakeCoreServer.problem(409, "idempotency_conflict") })
        let report = await drain(sender(), [pending, meeting(start: 5_000)], into: store)
        XCTAssertEqual(report.stop, .clientDefect(code: "idempotency_conflict"))
        let saved = try await unwrap(store, pending.id).approval!
        XCTAssertEqual(saved.coreDelivery, .pending)
        XCTAssertEqual(saved.coreRejection?.code, "idempotency_conflict")
        XCTAssertNotNil(saved.corePackage, "kept for diagnosis")
        XCTAssertFalse(MeetingApprovalBar.canSendAgain(saved))
        XCTAssertTrue(MeetingApprovalBar.coreDeliveryText(saved).contains("Se guarda el paquete"))
    }

    func testCoresOwnCodesOnA404Or503AreConfiguration() async throws {
        for (status, code) in [(404, "comms_not_found"), (503, "comms_not_installed")] {
            let store = SavedMeetings()
            let before = server.requests.count
            server.enqueue({ _ in FakeCoreServer.problem(status, code) })
            let report = await drain(sender(), [meeting(), meeting(start: 5_000)], into: store)
            XCTAssertEqual(report.stop, .configuration(code: code))
            XCTAssertEqual(server.requests.count - before, 1, "\(code): not retried, the second meeting waits")
            let saved = await store.all()
            XCTAssertTrue(saved.allSatisfy { $0.approval?.coreDelivery == .pending })
        }
        // A 404 without Core's code is still the intake switched off; a plain 503 is still retried.
        let store = SavedMeetings()
        server.enqueue({ _ in .init(status: 404, body: Data("not here".utf8)) })
        let off = await drain(sender(), [meeting()], into: store)
        XCTAssertEqual(off.stop, .intakeUnavailable)
        XCTAssertTrue(sleeps.all.isEmpty)
    }

    @MainActor
    func testWithdrawnVersionIsSentAgainAsASupersedeOfIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("core-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        var held = meeting()
        let withdrawn = UUID()
        held.approval?.coreDelivery = .reconcile
        held.approval?.corePublicationID = withdrawn
        held.approval?.coreRejection = .init(status: 200, code: "receipt_withdrawn", at: .now)
        let frozen = try CoreCommunicationPackageBuilder(identity: CorePackageIdentity(
            connectionID: Self.connection, installationID: "twinvault-test-installation", ownerEmail: "owner@synthetic-tv.test"
        )).build(meeting: held, now: .now).sealed()
        held.approval?.corePackage = frozen
        try await repository.save(held)
        let model = AppModel(
            repository: repository, audio: CoreTestMicrophone(), systemAudio: CoreTestSystemAudio(),
            playback: CoreTestPlayback(), speechToText: CoreTestSpeech(),
            audioDirectory: FileManager.default.temporaryDirectory
        )
        await model.load()
        await model.retryCoreDelivery(meetingID: held.id)   // the sender is off in tests: nothing is sent

        let stored = try await repository.meeting(id: held.id)
        let approval = try XCTUnwrap(stored?.approval)
        XCTAssertEqual(approval.coreDelivery, .pending)
        XCTAssertEqual(approval.supersedesCorePublicationID, withdrawn)
        XCTAssertNil(approval.corePackage)
        XCTAssertNil(approval.coreRejection)
        let rebuilt = try CoreCommunicationPackageBuilder(identity: CorePackageIdentity(
            connectionID: Self.connection, installationID: "twinvault-test-installation", ownerEmail: "owner@synthetic-tv.test"
        )).build(meeting: try XCTUnwrap(stored), now: .now)
        XCTAssertEqual(rebuilt.supersession.mode, "supersede")
        XCTAssertEqual(rebuilt.supersession.supersedesPublicationID, withdrawn.uuidString.lowercased())

        // stale_head: no generic resend; the button does nothing.
        var conflict = meeting(start: 5_000)
        conflict.approval?.coreDelivery = .reconcile
        conflict.approval?.coreRejection = .init(status: 409, code: "stale_head", at: .now)
        try await repository.save(conflict)
        await model.load()
        await model.retryCoreDelivery(meetingID: conflict.id)
        let untouched = try await repository.meeting(id: conflict.id)
        XCTAssertEqual(untouched?.approval?.coreDelivery, .reconcile)
    }

    @MainActor
    func testAPersonCreatedWhileTheSenderRecordsKeepsTheReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("core-person-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let inner = try SQLiteMeetingRepository(paths: VaultPaths(root: root))
        var shown = meeting()
        let recordingID = try XCTUnwrap(shown.audioRecordings.first?.id)
        shown.diarizationTurns = [DiarizationTurn(
            meetingID: shown.id, startTime: 0, endTime: 5, sourceRecordingID: recordingID, temporarySpeakerID: "speaker-1"
        )]
        shown.approval = nil
        try shown.approve(at: Date(timeIntervalSince1970: 20_000))
        try await inner.save(shown)
        let identity = try XCTUnwrap(shown.approval?.coreIdentity)
        let publication = UUID()
        let meetingID = shown.id
        // The sender records Core's receipt right when the person is being saved.
        let repository = RacingRepository(inner: inner) {
            _ = try? await RepositoryCoreDeliveryStore(repository: inner, isBlocked: { _ in false })
                .updateDelivery(meetingID, expected: identity) {
                    $0.coreDelivery = .sent
                    $0.corePublicationID = publication
                    return true
                }
        }
        let model = AppModel(
            repository: repository, audio: CoreTestMicrophone(), systemAudio: CoreTestSystemAudio(),
            playback: CoreTestPlayback(), speechToText: CoreTestSpeech(),
            audioDirectory: FileManager.default.temporaryDirectory
        )
        await model.load()
        await model.createAndLinkPerson(
            meetingID: shown.id, sourceRecordingID: recordingID, temporarySpeakerID: "speaker-1", displayName: "Laura"
        )
        XCTAssertNil(model.errorMessage)
        let stored = try await inner.meeting(id: shown.id)
        let people = try await inner.persons()
        XCTAssertEqual(people.map(\.displayName), ["Laura"])
        XCTAssertEqual(stored?.participants.first?.personID, people.first?.id)
        XCTAssertEqual(stored?.approval?.coreDelivery, .sent, "the receipt survives the person's save")
        XCTAssertEqual(stored?.approval?.corePublicationID, publication)
    }

    @MainActor
    func testARequestDuringADrainRunsItOnceMore() async {
        let runner = CoalescingRunner()
        var runs = 0
        await runner.run {
            runs += 1
            if runs == 1 {
                // «Volver a enviar» twice while the first drain runs.
                await runner.run { XCTFail("must not run concurrently") }
                await runner.run { XCTFail("must not run concurrently") }
            }
        }
        XCTAssertEqual(runs, 2, "one more round for the requests made meanwhile, not one per request")
        XCTAssertFalse(runner.isRunning)
    }
}

/// Forwards to a real repository and runs `before` ahead of every person-and-meeting save: the
/// moment where the Core sender could record a receipt.
struct RacingRepository: MeetingRepository {
    let inner: SQLiteMeetingRepository
    let before: @Sendable () async -> Void

    func meetings() async throws -> [Meeting] { try await inner.meetings() }
    func meeting(id: UUID) async throws -> Meeting? { try await inner.meeting(id: id) }
    func save(_ meeting: Meeting) async throws { try await inner.save(meeting) }
    func delete(id: UUID) async throws { try await inner.delete(id: id) }
    func updateMeeting(id: UUID, _ change: @Sendable (inout Meeting) throws -> Void) async throws -> Meeting {
        try await inner.updateMeeting(id: id, change)
    }
    func persons() async throws -> [Person] { try await inner.persons() }
    func person(id: UUID) async throws -> Person? { try await inner.person(id: id) }
    func save(_ person: Person) async throws { try await inner.save(person) }
    func save(_ person: Person, and meeting: Meeting) async throws {
        await before()
        try await inner.save(person, and: meeting)
    }
    func save(_ person: Person, andUpdateMeeting id: UUID, _ change: @Sendable (inout Meeting) throws -> Void) async throws -> Meeting {
        await before()
        return try await inner.save(person, andUpdateMeeting: id, change)
    }
    func workspaces() async throws -> [Workspace] { try await inner.workspaces() }
    func externalIdentityLinks(workspaceID: UUID) async throws -> [ExternalIdentityLink] {
        try await inner.externalIdentityLinks(workspaceID: workspaceID)
    }
    func save(_ link: ExternalIdentityLink) async throws { try await inner.save(link) }
    func save(_ person: Person, with link: ExternalIdentityLink) async throws { try await inner.save(person, with: link) }
}

// Minimal app services: these tests record nothing, play nothing and transcribe nothing.
@MainActor
private final class CoreTestMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { .granted }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference { throw CancellationError() }
    func stop() {}
}

@MainActor
private final class CoreTestSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        throw CancellationError()
    }
    func stopSystemAudioCapture() async throws {}
}

@MainActor
private final class CoreTestPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}

private struct CoreTestSpeech: SpeechToTextProvider {
    var identifier: String { "test.core" }
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput { throw CancellationError() }
}
