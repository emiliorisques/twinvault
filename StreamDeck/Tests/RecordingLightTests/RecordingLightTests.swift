import Foundation
import Network
import XCTest
@testable import RecordingLight

final class RecordingLightTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)

    private func face(_ state: String, age: Double = 0, running: Bool = true, version: Int = 1) -> KeyFace {
        let text = #"{"version":\#(version),"state":"\#(state)","pid":42,"updatedAt":\#(1_000 - age)}"#
        return KeyFace.current(data: Data(text.utf8), now: now) { $0 == 42 && running }
    }

    func testFaces() {
        XCTAssertEqual(face("recording"), .recording)
        XCTAssertEqual(face("problem"), .problem)
        XCTAssertEqual(face("idle"), .idle)
        // Idle is written once, so it does not expire while TwinVault runs.
        XCTAssertEqual(face("idle", age: 86_400), .idle)
        XCTAssertEqual(face("recording", running: false), .closed)
        XCTAssertEqual(face("idle", running: false), .closed)
    }

    func testInDoubtItNeverSaysNotRecording() {
        XCTAssertEqual(face("recording", age: 11), .unknown)
        XCTAssertEqual(face("problem", age: 11), .unknown)
        XCTAssertEqual(face("recording", age: -60), .unknown)
        XCTAssertEqual(face("paused"), .unknown)
        XCTAssertEqual(face("idle", version: 2), .unknown)
        for text in ["", "{", #"{"version":1,"state":"idle","pid":0,"updatedAt":1000}"#] {
            XCTAssertEqual(KeyFace.current(data: Data(text.utf8), now: now) { _ in true }, .unknown)
        }
        XCTAssertEqual(KeyFace.current(data: nil, now: now) { _ in true }, .unknown)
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
    /// registers, paints, follows the file and ignores presses.
    func testProgramPaintsTheKey() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "light-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let status = root.appending(path: "home/Library/Application Support/TwinVault Status/recording.json")
        try FileManager.default.createDirectory(at: status.deletingLastPathComponent(), withIntermediateDirectories: true)
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let images = package.appending(path: "Plugin/images")
        try FileManager.default.copyItem(at: images, to: root.appending(path: "images"))
        let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "TwinVaultLight")
        let program = root.appending(path: "TwinVaultLight")
        try FileManager.default.copyItem(at: built, to: program)

        func write(_ state: String, pid: Int32 = ProcessInfo.processInfo.processIdentifier) throws {
            try Data(#"{"version":1,"state":"\#(state)","pid":\#(pid),"updatedAt":\#(Date.now.timeIntervalSince1970)}"#.utf8)
                .write(to: status, options: .atomic)
        }
        func image(_ face: KeyFace) throws -> String {
            setImageMessage(context: "key", png: try Data(contentsOf: images.appending(path: "\(face.rawValue)@2x.png")))
        }

        try write("idle")
        let server = try FakeStreamDeck()
        let process = Process()
        process.executableURL = program
        process.arguments = [
            "-port", "\(server.port)", "-pluginUUID", "plugin", "-registerEvent", "registerPlugin", "-info", "{}"
        ]
        process.environment = ["CFFIXED_USER_HOME": root.appending(path: "home").path]
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        XCTAssertEqual(server.next(), #"{"event":"registerPlugin","uuid":"plugin"}"#)
        server.send(#"{"event":"willAppear","context":"key","action":"com.twinvault.light.recording"}"#)
        XCTAssertEqual(server.next(), try image(.idle))
        try write("recording")
        XCTAssertEqual(server.next(), try image(.recording))
        server.send(#"{"event":"keyDown","context":"key"}"#)
        try write("problem")
        XCTAssertEqual(server.next(), try image(.problem), "a press sends nothing")
        try FileManager.default.removeItem(at: status)
        XCTAssertEqual(server.next(), try image(.unknown))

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

    func next() -> String? {
        guard arrived.wait(timeout: .now() + 5) == .success else { return nil }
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
