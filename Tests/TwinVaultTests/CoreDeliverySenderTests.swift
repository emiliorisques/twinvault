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

    static func receipt(for result: CorePackageValidator.Result, digest: String? = nil) -> Data {
        let conversation = result.document["origin"]?["conversation_id"]
        guard case let .string(conversationID)? = conversation else { return Data() }
        return try! JSONSerialization.data(withJSONObject: [
            "publication_id": UUID().uuidString.lowercased(), "conversation_id": conversationID, "version": 1,
            "state": "current", "manifest_sha256": digest ?? result.manifestSHA256,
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

/// Saved meetings, as the repository would keep them.
actor SavedMeetings {
    private(set) var byID: [UUID: Meeting] = [:]
    private(set) var saves = 0
    func save(_ meeting: Meeting) { byID[meeting.id] = meeting; saves += 1 }
    func all() -> [Meeting] { Array(byID.values) }
    func meeting(_ id: UUID) -> Meeting? { byID[id] }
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

    private func sender(_ settings: CoreDeliverySettings? = nil, keys: [UUID: String]? = nil) -> CoreDeliverySender {
        var sender = CoreDeliverySender(
            settings: settings ?? self.settings(),
            keys: MemoryKeyStore(keys: keys ?? [Self.connection: Self.token]),
            transport: URLSessionCoreIntakeTransport(timeout: 5)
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

    private func drain(_ sender: CoreDeliverySender, _ meetings: [Meeting], into store: SavedMeetings) async -> CoreDeliverySender.Report {
        await sender.drain(meetings) { await store.save($0) }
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
        server.enqueue({ _ in FakeCoreServer.problem(422, "owner_not_participant") })
        let report = await drain(sender(), [refused, next], into: store)

        XCTAssertEqual(report.stop, .finished)
        XCTAssertEqual(report.rejected, [refused.id: "owner_not_participant"])
        XCTAssertEqual(report.sent, [next.id])
        XCTAssertEqual(server.requests.count, 2)
        let saved = try await unwrap(store, refused.id).approval!
        XCTAssertEqual(saved.coreDelivery, .rejected)
        XCTAssertEqual(saved.coreRejection?.code, "owner_not_participant")
        XCTAssertEqual(saved.coreRejection?.status, 422)
        let refusedMeeting = try await unwrap(store, refused.id)
        XCTAssertTrue(Meeting.awaitingCoreDelivery([refusedMeeting]).isEmpty)

        // A rejection whose body is not Core's shape keeps a neutral code, never the text.
        server.enqueue({ _ in .init(status: 409, body: Data("<html>whatever</html>".utf8)) })
        let other = await drain(sender(), [meeting(start: 9_000)], into: store)
        XCTAssertEqual(other.rejected.values.first, "http_409")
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
        let report = await sender().drain([deleting, kept], skipping: { [deleting.id] }) { await store.save($0) }
        XCTAssertEqual(report.sent, [kept.id])
        XCTAssertEqual(server.requests.count, 1)
        let untouched = await store.meeting(deleting.id)
        XCTAssertNil(untouched)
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
}
