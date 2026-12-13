import Foundation
import Network
import XCTest
@testable import RecordingLight

final class RecordingLightTests: XCTestCase {
    private func app(_ usesMicrophone: Bool?) -> KeyFace.AudioProcess {
        .init(bundleID: KeyFace.appBundleID, usesMicrophone: usesMicrophone)
    }

    func testFaces() {
        let teams = KeyFace.AudioProcess(bundleID: "com.microsoft.teams2", usesMicrophone: true)
        XCTAssertEqual(KeyFace.current([teams]), .idle)
        XCTAssertEqual(KeyFace.current([teams, app(false)]), .idle)
        XCTAssertEqual(KeyFace.current([teams, app(true)]), .recording)
        // Two copies: the one at rest does not hide the other.
        XCTAssertEqual(KeyFace.current([app(true), app(false)]), .recording)
        XCTAssertEqual(KeyFace.current([app(false), app(true)]), .recording)
        XCTAssertEqual(KeyFace.current([app(nil), app(true)]), .recording)
    }

    func testInDoubtItNeverSaysIdle() {
        XCTAssertEqual(KeyFace.current(nil), .unknown)
        XCTAssertEqual(KeyFace.current([app(nil)]), .unknown)
        XCTAssertEqual(KeyFace.current([app(false), app(nil)]), .unknown)
        XCTAssertEqual(KeyFace.current([]), .unknown)
        for usesMicrophone in [true, nil] {
            let nameless = KeyFace.AudioProcess(bundleID: nil, usesMicrophone: usesMicrophone)
            XCTAssertEqual(KeyFace.current([nameless]), .unknown)
            XCTAssertEqual(KeyFace.current([app(false), nameless]), .unknown)
            XCTAssertEqual(KeyFace.current([nameless, app(true)]), .recording)
        }
        XCTAssertEqual(KeyFace.current([.init(bundleID: nil, usesMicrophone: false)]), .idle)
    }

    func testAsksAgainOnlyOnceAndOnlyInDoubt() {
        let nameless = KeyFace.AudioProcess(bundleID: nil, usesMicrophone: nil)
        func read(_ answers: [[KeyFace.AudioProcess]?]) -> (KeyFace, Int) {
            var asked = 0
            let face = KeyFace.read { defer { asked += 1 }; return answers[asked] }
            return (face, asked)
        }
        // It ended in between: not in the second list.
        XCTAssertTrue(read([[app(false), nameless], [app(false)]]) == (.idle, 2))
        XCTAssertTrue(read([[app(false), nameless], [app(false), nameless]]) == (.unknown, 2))
        XCTAssertTrue(read([nil, nil]) == (.unknown, 2))
        XCTAssertTrue(read([[app(false)]]) == (.idle, 1))
        XCTAssertTrue(read([[app(true)]]) == (.recording, 1))
    }

    func testAnOldAnswerExpires() {
        let asked = ContinuousClock.now
        var latest = LatestFace()
        XCTAssertEqual(latest.current(now: asked), .unknown)
        latest.store(.idle, asked: asked)
        XCTAssertEqual(latest.current(now: asked + .seconds(2)), .idle)
        XCTAssertEqual(latest.current(now: asked + .seconds(3)), .unknown)
    }

    /// The real question to macOS gets an answer, and this Mac's audio
    /// processes come with their names.
    func testMacOSAnswers() throws {
        let processes = try XCTUnwrap(KeyFace.AudioProcess.all())
        XCTAssertTrue(processes.contains { $0.bundleID?.hasPrefix("com.apple.") == true && $0.usesMicrophone != nil })
    }

    func testLaunchArguments() {
        let good = ["x", "-port", "28196", "-pluginUUID", "U", "-registerEvent", "registerPlugin", "-info", "{}"]
        XCTAssertEqual(LaunchArguments(good)?.registration, #"{"event":"registerPlugin","uuid":"U"}"#)
        XCTAssertNil(LaunchArguments(["x"]))
        XCTAssertNil(LaunchArguments(["x", "-port", "0", "-pluginUUID", "U", "-registerEvent", "E"]))
    }

    func testOnlyVisibleKeysThatChangeArePainted() {
        var keys = VisibleKeys()
        func receive(_ event: String, _ context: String) {
            keys.receive(Data(#"{"event":"\#(event)","context":"\#(context)"}"#.utf8))
        }
        XCTAssertEqual(keys.updates(for: .idle), [])
        receive("willAppear", "a")
        receive("willAppear", "b")
        XCTAssertEqual(keys.updates(for: .idle), ["a", "b"])
        XCTAssertEqual(keys.updates(for: .idle), [])
        receive("keyDown", "a")
        receive("keyUp", "a")
        XCTAssertEqual(keys.updates(for: .idle), [])
        XCTAssertEqual(keys.updates(for: .recording), ["a", "b"])
        receive("willDisappear", "b")
        XCTAssertEqual(keys.updates(for: .idle), ["a"])
        receive("willAppear", "a")
        XCTAssertEqual(keys.updates(for: .idle), ["a"])
        keys.receive(Data("not json".utf8))
    }

    /// The real program against a stand-in for the Stream Deck app: it
    /// registers, paints the key, ignores presses and ends with the app.
    func testProgramPaintsTheKey() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "light-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let images = package.appending(path: "Plugin/images")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: images, to: root.appending(path: "images"))
        let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "TwinVaultLight")
        let program = root.appending(path: "TwinVaultLight")
        try FileManager.default.copyItem(at: built, to: program)
        func image(_ face: KeyFace) throws -> String {
            setImageMessage(context: "key", png: try Data(contentsOf: images.appending(path: "\(face.rawValue)@2x.png")))
        }

        let server = try FakeStreamDeck()
        let process = Process()
        process.executableURL = program
        process.arguments = [
            "-port", "\(server.port)", "-pluginUUID", "plugin", "-registerEvent", "registerPlugin", "-info", "{}"
        ]
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        XCTAssertEqual(server.next(), #"{"event":"registerPlugin","uuid":"plugin"}"#)
        server.send(#"{"event":"willAppear","context":"key","action":"com.twinvault.light.recording"}"#)
        // The first picture can be «sin datos» until macOS answers.
        let real = try image(KeyFace.read())
        let first = server.next()
        if first != real {
            XCTAssertEqual(first, try image(.unknown))
            XCTAssertEqual(server.next(), real)
        }
        server.send(#"{"event":"keyDown","context":"key"}"#)
        XCTAssertNil(server.next(timeout: 2.5), "a press sends nothing")

        // The Stream Deck app closes: the program ends by itself.
        server.close()
        let deadline = Date.now.addingTimeInterval(5)
        while process.isRunning, Date.now < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(process.isRunning)
    }
}

/// Local WebSocket server with one client.
private final class FakeStreamDeck: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-stream-deck")
    private let ready = DispatchSemaphore(value: 0)
    private let arrived = DispatchSemaphore(value: 0)
    private var connection: NWConnection?
    private var messages: [String] = []
    var port: UInt16 { listener.port!.rawValue }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [ready] in if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [self] connection in
            self.connection = connection
            connection.start(queue: queue)
            receive()
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw CocoaError(.featureUnsupported) }
    }

    private func receive() {
        connection?.receiveMessage { [self] data, _, _, error in
            guard error == nil, let data else { return }
            messages.append(String(decoding: data, as: UTF8.self))
            arrived.signal()
            receive()
        }
    }

    func next(timeout: TimeInterval = 5) -> String? {
        guard arrived.wait(timeout: .now() + timeout) == .success else { return nil }
        return queue.sync { messages.removeFirst() }
    }

    func send(_ text: String) {
        let context = NWConnection.ContentContext(
            identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
        )
        queue.sync { connection?.send(content: Data(text.utf8), contentContext: context, completion: .idempotent) }
    }

    func close() {
        queue.sync { connection?.cancel(); listener.cancel() }
    }
}
