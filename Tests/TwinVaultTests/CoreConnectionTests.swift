import Foundation
import XCTest
@testable import TwinVault

/// The Keychain, in memory: tests never touch the real one.
final class MemorySecrets: CoreConnectionSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [UUID: String] = [:]
    private var passes: [UUID: CoreAccessPass] = [:]
    var failsToSave = false

    func key(for id: UUID) -> String? { lock.withLock { keys[id] } }
    func pass(for id: UUID) -> CoreAccessPass? { lock.withLock { passes[id] } }
    func save(key: String, for id: UUID) throws {
        if failsToSave { throw CoreConnectionStoreError.keychain(-25_308) }
        lock.withLock { keys[id] = key }
    }
    func save(pass: CoreAccessPass, for id: UUID) throws {
        if failsToSave { throw CoreConnectionStoreError.keychain(-25_308) }
        lock.withLock { passes[id] = pass }
    }
    func forget(_ id: UUID) throws { lock.withLock { keys[id] = nil; passes[id] = nil } }
}

/// Scripted answers, recording what would have left the Mac.
final class ScriptedTransport: CoreIntakeTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [(body: Data, headers: [String: String])] = []
    var answer: Result<CoreIntakeResponse, URLError>
    var duringPost: (@Sendable () async -> Void)?
    init(_ status: Int, _ code: String?) { answer = .success(Self.response(status, code)) }

    var sent: [(body: Data, headers: [String: String])] { lock.withLock { _sent } }

    static func response(_ status: Int, _ code: String?) -> CoreIntakeResponse {
        let body = code.map { Data(#"{"status":\#(status),"code":"\#($0)"}"#.utf8) } ?? Data("<html>Cloudflare</html>".utf8)
        return CoreIntakeResponse(status: status, headers: [:], body: body)
    }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> CoreIntakeResponse {
        lock.withLock { _sent.append((body, headers)) }
        await duringPost?()
        return try answer.get()
    }
}

@MainActor
final class CoreConnectionTests: XCTestCase {
    private let connection = CoreDeliverySenderTests.connection
    private let key = CoreDeliverySenderTests.token
    private let pass = CoreAccessPass(clientID: String(repeating: "0a", count: 16) + ".access", clientSecret: String(repeating: "1b", count: 32))
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "core-connection-\(UUID())"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func filled(_ secrets: MemorySecrets = MemorySecrets(), _ transport: ScriptedTransport = .init(400, "schema_invalid"),
                        now: @escaping () -> Date = { Date(timeIntervalSince1970: 50_000) }) -> CoreConnectionModel {
        let model = CoreConnectionModel(defaults: defaults, secrets: secrets, transport: transport, now: now)
        model.form.ownerEmail = " Owner@Synthetic-TV.test "
        model.form.connectionID = connection.uuidString
        model.form.key = "\n" + key + " "
        model.form.passID = pass.clientID
        model.form.passSecret = pass.clientSecret
        return model
    }

    private var savedText: String { (defaults.persistentDomain(forName: suite) ?? [:]).description }

    func testSavingKeepsTheSecretsOnlyInTheKeychainAndSendsNothing() {
        let secrets = MemorySecrets(), transport = ScriptedTransport(400, "schema_invalid")
        let model = filled(secrets, transport)
        XCTAssertTrue(model.save(), model.problem ?? "")

        XCTAssertEqual(secrets.key(for: connection), key)
        XCTAssertEqual(secrets.pass(for: connection), pass)
        XCTAssertFalse(savedText.contains("coos_ci"), "the key never goes to the defaults")
        XCTAssertFalse(savedText.contains(pass.clientSecret))
        XCTAssertEqual(model.form.key + model.form.passID + model.form.passSecret, "", "typed secrets are cleared")
        let settings = CoreDeliverySettings.load(from: defaults)
        XCTAssertFalse(settings.isEnabled, "saving never switches sending on")
        XCTAssertEqual(settings.ownerEmail, "owner@synthetic-tv.test")
        XCTAssertEqual(settings.connectionID, connection)
        XCTAssertTrue(model.isSaved)
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func testEachWrongFieldIsExplainedAndNothingIsSaved() {
        let wrong: [(CoreConnectionModel.FormProblem, (inout CoreConnectionForm) -> Void)] = [
            (.address, { $0.address = "http://core.example/api" }),
            (.ownerEmail, { $0.ownerEmail = "nadie" }),
            (.connectionID, { $0.connectionID = "3737A589" }),
            (.key, { $0.key = "coos_ci.corta" }),
            (.keyMissing, { $0.key = "" }),
            (.pass, { $0.passSecret = "" }),
            (.pass, { $0.passID = "sin-sufijo" }),
        ]
        for (expected, change) in wrong {
            let secrets = MemorySecrets(), model = filled(secrets)
            change(&model.form)
            XCTAssertFalse(model.save())
            XCTAssertEqual(model.problem, expected.localizedDescription)
            XCTAssertNil(secrets.key(for: connection))
            XCTAssertNil(CoreDeliverySettings.load(from: defaults).connectionID)
        }
    }

    func testAKeychainFailureIsShownAndLeavesSendingOff() {
        let secrets = MemorySecrets()
        secrets.failsToSave = true
        let model = filled(secrets)
        XCTAssertFalse(model.save())
        XCTAssertTrue(model.problem?.contains("Llavero") == true)
        XCTAssertFalse(model.isSaved)
        XCTAssertFalse(model.isSending)
    }

    func testTheCheckSendsAnEmptyDocumentWithBothCredentialsAndReadsTheAnswer() async {
        let transport = ScriptedTransport(400, "schema_invalid"), model = filled(MemorySecrets(), transport)
        model.save()
        await model.checkConnection()
        XCTAssertEqual(model.check, .ok)
        XCTAssertEqual(transport.sent.count, 1)
        XCTAssertEqual(transport.sent[0].body, Data("{}".utf8))
        XCTAssertEqual(transport.sent[0].headers["Authorization"], "Bearer " + key)
        XCTAssertEqual(transport.sent[0].headers["CF-Access-Client-Id"], pass.clientID)
        XCTAssertEqual(transport.sent[0].headers["CF-Access-Client-Secret"], pass.clientSecret)

        let answers: [(Int, String?, CoreConnectionModel.Check)] = [
            (401, "invalid_credentials", .keyRefused), (403, nil, .passRefused), (302, nil, .passRefused),
            (404, nil, .intakeOff), (503, "comms_not_installed", .intakeOff), (502, nil, .unreachable),
            (200, nil, .unexpected(200)), (400, nil, .unexpected(400)),
        ]
        for (status, code, expected) in answers {
            XCTAssertEqual(CoreConnectionModel.interpret(ScriptedTransport.response(status, code)), expected, "\(status)")
        }
        transport.answer = .failure(URLError(.notConnectedToInternet))
        await model.checkConnection()
        XCTAssertEqual(model.check, .unreachable)
    }

    func testSwitchingOnNeedsAGoodCheckNow() async {
        let transport = ScriptedTransport(401, "invalid_credentials"), model = filled(MemorySecrets(), transport)
        model.save()
        let refused = await model.switchOn()
        XCTAssertFalse(refused)
        XCTAssertFalse(CoreDeliverySettings.load(from: defaults).isEnabled)

        transport.answer = .success(ScriptedTransport.response(400, "schema_invalid"))
        let accepted = await model.switchOn()
        XCTAssertTrue(accepted)
        let settings = CoreDeliverySettings.load(from: defaults)
        XCTAssertTrue(settings.isEnabled)
        XCTAssertEqual(settings.sendsApprovedSince, Date(timeIntervalSince1970: 50_000))

        // Saving a change switches it off again until the owner checks it.
        model.form.ownerEmail = "otra@synthetic-tv.test"
        model.save()
        XCTAssertFalse(CoreDeliverySettings.load(from: defaults).isEnabled)
    }

    func testDisconnectingWhileTheCheckWaitsDoesNotSwitchOn() async {
        let transport = ScriptedTransport(400, "schema_invalid"), secrets = MemorySecrets(), model = filled(secrets, transport)
        model.save()
        transport.duringPost = { await MainActor.run { model.disconnect() } }
        let on = await model.switchOn()
        XCTAssertFalse(on)
        XCTAssertFalse(model.isSending)
        XCTAssertNil(secrets.key(for: connection))
        XCTAssertNil(secrets.pass(for: connection))
        XCTAssertNil(CoreDeliverySettings.load(from: defaults).connectionID)
    }

    func testReplacingTheConnectionForgetsTheOldKeyAndKeepsCloudflaresPass() {
        let secrets = MemorySecrets(), model = filled(secrets), other = UUID()
        model.save()
        model.form.connectionID = other.uuidString
        model.form.key = key
        XCTAssertTrue(model.save())
        XCTAssertEqual(secrets.key(for: other), key)
        XCTAssertNil(secrets.key(for: connection))
        XCTAssertNil(secrets.pass(for: connection))
        XCTAssertTrue(model.hasPass, "Cloudflare shows it only once, and it is not the connection's")
        model.form.connectionID = UUID().uuidString
        XCTAssertFalse(model.save())
        XCTAssertEqual(model.problem, CoreConnectionModel.FormProblem.keyMissing.localizedDescription)
    }

    // MARK: The sender

    private func approved(at seconds: TimeInterval) throws -> Meeting {
        let id = UUID(), recordingID = UUID(), transcriptionID = UUID()
        let segment = TranscriptSegment(
            meetingID: id, transcriptionID: transcriptionID, transcriptionVersion: 1, sequenceNumber: 0,
            startTime: 1, endTime: 2, text: "Frase privada", sourceRecordingID: recordingID
        )
        var meeting = Meeting(
            id: id, title: "Reunión de prueba", startDate: Date(timeIntervalSince1970: 10_000), endDate: Date(timeIntervalSince1970: 11_000),
            audioRecordings: [AudioRecordingReference(
                id: recordingID, meetingID: id, relativePath: "\(id).m4a", channel: .microphone, meetingTimelineOffset: 0,
                assetMetadata: AudioAssetMetadata(sha256: String(repeating: "a", count: 64), mimeType: "audio/mp4", byteSize: 1, duration: 5)
            )],
            transcriptSegments: [segment],
            transcriptionVersions: [TranscriptionVersion(
                transcriptionID: transcriptionID, meetingID: id, sourceRecordingID: recordingID, version: 1, status: .completed, segments: [segment]
            )],
            attendeeEmails: ["ana@cliente-tv.test"], processingState: .readyForReview(warnings: []), status: .completed
        )
        try meeting.approve(at: Date(timeIntervalSince1970: seconds))
        return meeting
    }

    func testOnlyMeetingsApprovedAfterSwitchingOnAreSentUntilTheOwnerAsks() async throws {
        let server = try FakeCoreServer()
        defer { server.stop() }
        let secrets = MemorySecrets(), model = filled(secrets)
        model.form.address = server.url.absoluteString
        XCTAssertTrue(model.save(), model.problem ?? "")
        await model.switchOn()

        let before = try approved(at: 40_000), after = try approved(at: 60_000), store = SavedMeetings()
        await store.putIfMissing([before, after])
        XCTAssertEqual(model.earlierApprovals(in: [before, after]), 1)
        func drain() async -> CoreDeliverySender.Report {
            var settings = CoreDeliverySettings.load(from: defaults)
            settings.installationID = "twinvault-test-installation"
            let sender = CoreDeliverySender(settings: settings, keys: secrets, transport: URLSessionCoreIntakeTransport(timeout: 5), passes: secrets)
            return await sender.drain(await store.all(), store: store)
        }
        let first = await drain()
        XCTAssertEqual(first.sent, [after.id])
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(server.requests[0].headers["cf-access-client-id"], pass.clientID)
        XCTAssertEqual(server.requests[0].headers["cf-access-client-secret"], pass.clientSecret)
        let waiting = await store.meeting(before.id)
        XCTAssertNil(waiting?.approval?.corePackage, "not even prepared")

        model.includeEarlierApprovals()
        XCTAssertEqual(model.earlierApprovals(in: [before]), 0)
        let second = await drain()
        XCTAssertEqual(second.sent, [before.id])
    }

    func testTheWaitIsExplainedWithoutAlarm() throws {
        let approval = try XCTUnwrap(approved(at: 1).approval)
        let text = MeetingApprovalBar.coreDeliveryText(approval, hold: .approvedBeforeSwitchOn)
        XCTAssertTrue(text.contains("antes de encender el envío"), text)
        XCTAssertFalse(MeetingApprovalBar.needsAttention(approval, hold: .approvedBeforeSwitchOn))
    }
}
