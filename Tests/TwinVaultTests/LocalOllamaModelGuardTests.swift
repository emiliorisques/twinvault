import Foundation
import XCTest
@testable import TwinVault

/// `LocalOllamaModelGuard`: a cloud model, or a local alias of one, never
/// receives the transcript, and the checks run on every call. No real
/// Ollama: a scripted loopback fake answers `/api/show`, `/api/tags` and
/// `/api/chat`.
final class LocalOllamaModelGuardTests: XCTestCase {
    private let model = "qwen3.6:35b-a3b"
    private let request = MeetingSummaryRequest(
        title: "T", date: Date(timeIntervalSince1970: 0), attendeeNames: [], transcript: "[00:01] micro: secreto"
    )

    private func provider(_ fake: FakeOllama, model: String? = nil) throws -> OllamaSummaryProvider {
        try OllamaSummaryProvider(
            model: model ?? self.model, transport: fake.transport, modelGuard: FakeInspector.strictGuard()
        )
    }

    private func assertRefused(
        _ provider: OllamaSummaryProvider, _ expected: LocalSummaryError,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await provider.generateSummary(request)
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? LocalSummaryError, expected, file: file, line: line)
        }
    }

    // MARK: Local model

    func testALocalModelWithNormalSizeWorks() async throws {
        let fake = FakeOllama(model: model)
        let result = try await provider(fake).generateSummary(request)

        XCTAssertEqual(result.rawResponse, #"{"minutes":"- a","coreSummary":"b","commitments":[]}"#)
        XCTAssertEqual(result.generatedBy.model, model)
        XCTAssertEqual(fake.paths(), ["POST /api/show", "GET /api/tags", "POST /api/chat"])
        XCTAssertEqual(fake.hosts(), ["127.0.0.1", "127.0.0.1", "127.0.0.1"])
        let show = try XCTUnwrap(fake.bodies().first ?? nil)
        XCTAssertEqual(show as NSDictionary, ["model": model] as NSDictionary)
    }

    func testAModelWithoutTagMatchesItsLatestEntry() async throws {
        let fake = FakeOllama(model: "llama3:latest")
        fake.chat = FakeOllama.chatBody(model: "llama3")
        let result = try await provider(fake, model: "llama3").generateSummary(request)
        XCTAssertEqual(result.generatedBy.model, "llama3")
        XCTAssertEqual(fake.paths().last, "POST /api/chat")
    }

    // MARK: Cloud names

    func testCloudNamesAreRefusedBeforeAnyRequest() async throws {
        for name in ["gpt-oss:120b-cloud", "glm-4.6:cloud", "deepseek-v3.1:671b-cloud", "Kimi-K2:1T-CLOUD",
                     "cloud/qwen3:8b", "qwen3-cloud"] {
            let fake = FakeOllama(model: name)
            do {
                _ = try await provider(fake, model: name).generateSummary(request)
                XCTFail("\(name) must be refused")
            } catch {
                XCTAssertEqual(error as? LocalSummaryError, .modelNotLocal(name))
                XCTAssertTrue(error.localizedDescription.contains("nada ha salido del Mac"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains(name), error.localizedDescription)
            }
            XCTAssertEqual(fake.paths(), [], "\(name): nothing sent, not even metadata")
        }
        XCTAssertFalse(LocalOllamaModelGuard.nameLooksRemote("soundcloud-chat:8b"))
        XCTAssertFalse(LocalOllamaModelGuard.nameLooksRemote(model))
    }

    // MARK: Local-looking aliases of cloud models

    func testAnAliasWhoseShowHasRemoteFieldsIsRefused() async throws {
        let variants: [[String: Any]] = [
            ["remote_host": "https://ollama.com:443", "details": ["family": "gptoss"]],
            ["remote_model": "gpt-oss:120b"],
            ["details": ["family": "gptoss", "remote_host": "https://ollama.com:443"]],
            ["details": ["parent_model": "gpt-oss:120b-cloud"], "capabilities": ["completion"]]
        ]
        for show in variants {
            let fake = FakeOllama(model: model)
            fake.show = .json(show)
            await assertRefused(try provider(fake), .modelNotLocal(model))
            XCTAssertFalse(fake.paths().contains("POST /api/chat"), "\(show)")
        }
    }

    func testAnAliasWhoseTagsEntryHasRemoteFieldsIsRefused() async throws {
        for remote in [["remote_host": "https://ollama.com:443"], ["remote_model": "gpt-oss:120b"]] {
            let fake = FakeOllama(model: model)
            var entry = FakeOllama.tagsEntry(name: model, size: 20_000_000_000)
            entry.merge(remote) { $1 }
            fake.tags = .json(["models": [entry]])
            await assertRefused(try provider(fake), .modelNotLocal(model))
            XCTAssertEqual(fake.paths(), ["POST /api/show", "GET /api/tags"])
        }
    }

    func testEmptyRemoteFieldsAreNotRemote() async throws {
        let fake = FakeOllama(model: model)
        fake.show = .json([
            "remote_host": "", "remote_model": NSNull(), "details": ["family": "qwen3moe"], "template": "{{ .Prompt }}"
        ])
        _ = try await provider(fake).generateSummary(request)
        XCTAssertEqual(fake.paths().last, "POST /api/chat")
    }

    func testATagsEntryWhoseParentIsACloudModelIsRefused() async throws {
        for (key, parent) in [("parent_model", "x:cloud"), ("parent_model", "gpt-oss:120b-cloud"),
                              ("parent_name", "glm-4.6:cloud")] {
            let fake = FakeOllama(model: model)
            var entry = FakeOllama.tagsEntry(name: model, size: 20_000_000_000)
            entry["details"] = ["format": "gguf", "family": "gptoss", key: parent]
            fake.tags = .json(["models": [entry]])
            await assertRefused(try provider(fake), .modelNotLocal(model))
            XCTAssertEqual(fake.paths(), ["POST /api/show", "GET /api/tags"], "\(key)=\(parent)")
        }
        // A local parent is fine.
        let fake = FakeOllama(model: model)
        var entry = FakeOllama.tagsEntry(name: model, size: 20_000_000_000)
        entry["details"] = ["format": "gguf", "parent_model": "qwen3:8b"]
        fake.tags = .json(["models": [entry]])
        _ = try await provider(fake).generateSummary(request)
        XCTAssertEqual(fake.paths().last, "POST /api/chat")
    }

    // MARK: Missing or tiny local files

    func testAModelAbsentFromTagsIsRefused() async throws {
        for models: [[String: Any]] in [[], [FakeOllama.tagsEntry(name: "gemma4:27b", size: 17_000_000_000)]] {
            let fake = FakeOllama(model: model)
            fake.tags = .json(["models": models])
            await assertRefused(try provider(fake), .modelNotLocal(model))
            XCTAssertFalse(fake.paths().contains("POST /api/chat"))
        }
    }

    func testATinyOrMissingSizeIsRefused() async throws {
        XCTAssertEqual(LocalOllamaModelGuard.minimumLocalModelBytes, 100_000_000)
        var missingSize = FakeOllama.tagsEntry(name: model, size: 0)
        missingSize.removeValue(forKey: "size")
        var textSize = FakeOllama.tagsEntry(name: model, size: 0)
        textSize["size"] = "20000000000"
        for entry in [FakeOllama.tagsEntry(name: model, size: 384),
                      FakeOllama.tagsEntry(name: model, size: 99_999_999), missingSize, textSize] {
            let fake = FakeOllama(model: model)
            fake.tags = .json(["models": [entry]])
            await assertRefused(try provider(fake), .modelNotLocal(model))
            XCTAssertFalse(fake.paths().contains("POST /api/chat"), "\(entry)")
        }
        let fake = FakeOllama(model: model)
        fake.tags = .json(["models": [FakeOllama.tagsEntry(name: model, size: 100_000_000)]])
        _ = try await provider(fake).generateSummary(request)
    }

    // MARK: Metadata failures fail closed

    func testMetadataErrorsOrGarbageAreRefused() async throws {
        let refused = LocalSummaryError.modelNotLocal(model)
        let cases: [(String, (FakeOllama) -> Void, LocalSummaryError)] = [
            ("show 404", { $0.show = .status(404, #"{"error":"model not found"}"#) }, refused),
            ("tags 500", { $0.tags = .status(500, "boom") }, refused),
            ("show not JSON", { $0.show = .raw("not json") }, refused),
            ("show JSON array", { $0.show = .raw("[1,2]") }, refused),
            ("tags without models", { $0.tags = .json(["models": "x"]) }, refused),
            ("tags empty body", { $0.tags = .raw("") }, refused),
            ("show non-URL error", { $0.show = .error(CocoaError(.fileReadUnknown)) }, refused),
            ("show redirect", { $0.show = .status(307, "") }, .redirectRefused(307)),
            ("tags unreachable", { $0.tags = .error(URLError(.cannotConnectToHost)) },
             .unreachable("http://127.0.0.1:11434")),
            ("show timeout", { $0.show = .error(URLError(.timedOut)) }, .timedOut(seconds: 30))
        ]
        for (label, configure, expected) in cases {
            let fake = FakeOllama(model: model)
            configure(fake)
            do {
                _ = try await provider(fake).generateSummary(request)
                XCTFail("\(label) must fail")
            } catch {
                XCTAssertEqual(error as? LocalSummaryError, expected, label)
            }
            XCTAssertFalse(fake.paths().contains("POST /api/chat"), label)
        }
    }

    func testJSONErrorObjectsOrIncompleteMetadataWithA2xxAreRefused() async throws {
        let entry = FakeOllama.tagsEntry(name: model, size: 20_000_000_000)
        let cases: [(String, (FakeOllama) -> Void)] = [
            ("show 200 error", { $0.show = .json(["error": "cannot inspect model"]) }),
            ("show 200 error beside fields", {
                $0.show = .json(["error": "x", "details": ["family": "qwen3moe"], "capabilities": ["completion"]])
            }),
            ("show without details", { $0.show = .json(["capabilities": ["completion"], "template": "t"]) }),
            ("show details not an object", { $0.show = .json(["details": "qwen3moe", "template": "t"]) }),
            ("show details only", { $0.show = .json(["details": ["family": "qwen3moe"]]) }),
            ("show content keys null", { $0.show = .json(["details": [:], "modelfile": NSNull()]) }),
            ("show empty object", { $0.show = .json([:]) }),
            ("tags 200 error", { $0.tags = .json(["error": "cannot list models"]) }),
            ("tags error beside models", { $0.tags = .json(["error": "x", "models": [entry]]) }),
            ("tags non-object entry", { $0.tags = .json(["models": [entry, "qwen3:8b"]]) }),
            ("tags entry without name", { $0.tags = .json(["models": [entry, ["size": 1]]]) }),
            ("tags entry with numeric name", { $0.tags = .json(["models": [entry, ["name": 7, "model": 7]]]) })
        ]
        for (label, configure) in cases {
            let fake = FakeOllama(model: model)
            configure(fake)
            do {
                _ = try await provider(fake).generateSummary(request)
                XCTFail("\(label) must fail")
            } catch {
                XCTAssertEqual(error as? LocalSummaryError, .modelNotLocal(model), label)
            }
            XCTAssertFalse(fake.paths().contains("POST /api/chat"), label)
        }
        // Minimal valid show: details plus one content key.
        for key in LocalOllamaModelGuard.showContentKeys {
            let fake = FakeOllama(model: model)
            fake.show = .json(["details": ["family": "qwen3moe"], key: key == "capabilities" ? ["completion"] : "x"])
            _ = try await provider(fake).generateSummary(request)
            XCTAssertEqual(fake.paths().last, "POST /api/chat", key)
        }
    }

    // MARK: The answer is checked too

    func testAResponseFromAnotherModelIsDiscarded() async throws {
        for answered: Any in ["gpt-oss:120b-cloud", "qwen3.6:35b", NSNull()] {
            let fake = FakeOllama(model: model)
            fake.chat = FakeOllama.chatBody(model: answered)
            do {
                _ = try await provider(fake).generateSummary(request)
                XCTFail("\(answered) must be discarded")
            } catch {
                XCTAssertEqual(error as? LocalSummaryError, .responseNotFromLocalModel(model))
                XCTAssertTrue(error.localizedDescription.contains("se ha descartado"), error.localizedDescription)
            }
        }
    }

    func testAResponseWithRemoteFieldsIsDiscarded() async throws {
        for remote in [["remote_host": "https://ollama.com:443"], ["remote_model": "gpt-oss:120b"]] {
            let fake = FakeOllama(model: model)
            var chat = FakeOllama.chatBody(model: model)
            chat.merge(remote) { $1 }
            fake.chat = chat
            await assertRefused(try provider(fake), .responseNotFromLocalModel(model))
        }
    }

    // MARK: Every call

    func testTheChecksRunOnEveryCall() async throws {
        let fake = FakeOllama(model: model)
        let provider = try provider(fake)
        _ = try await provider.generateSummary(request)

        // The tag now points to a cloud model.
        fake.show = .json(["remote_host": "https://ollama.com:443", "remote_model": "gpt-oss:120b"])
        await assertRefused(provider, .modelNotLocal(model))
        XCTAssertEqual(fake.paths(), [
            "POST /api/show", "GET /api/tags", "POST /api/chat",
            "POST /api/show"
        ])

        // And through the tags list on a third call.
        fake.show = .json(["details": ["family": "qwen3moe"], "capabilities": ["completion"]])
        var entry = FakeOllama.tagsEntry(name: model, size: 384)
        entry["remote_host"] = "https://ollama.com:443"
        fake.tags = .json(["models": [entry]])
        await assertRefused(provider, .modelNotLocal(model))
        XCTAssertEqual(fake.paths().filter { $0 == "POST /api/chat" }.count, 1)
    }

    // MARK: guardedChat is the single path

    func testGuardedChatForcesTheProviderModelAndNoStreaming() async throws {
        let fake = FakeOllama(model: model)
        let reply = try await provider(fake).guardedChat(body: [
            "model": "gpt-oss:120b-cloud", "stream": true,
            "messages": [["role": "user", "content": "Traduce"]]
        ])
        XCTAssertEqual(reply.model, model)
        let chat = try XCTUnwrap(fake.bodies().last ?? nil)
        XCTAssertEqual(chat["model"] as? String, model)
        XCTAssertEqual(chat["stream"] as? Bool, false)
        XCTAssertEqual(fake.paths(), ["POST /api/show", "GET /api/tags", "POST /api/chat"])
    }

    func testTheAppAlwaysUsesTheStrictGuard() throws {
        XCTAssertEqual(try OllamaSummaryProvider().modelGuard.mode, .strict)
        XCTAssertEqual(
            try OllamaSummaryProvider(modelGuard: LocalOllamaModelGuard(mode: .skippedForInjectedTestTransport))
                .modelGuard.mode,
            .strict,
            "the real session cannot skip the checks"
        )
        let defaults = UserDefaults(suiteName: "TwinVaultGuardTests-\(UUID().uuidString)")!
        defaults.set("gpt-oss:120b-cloud", forKey: OllamaSummaryProvider.modelDefaultsKey)
        XCTAssertEqual(OllamaSummaryProvider.fromUserDefaults(defaults)?.modelGuard.mode, .strict)
    }

    // MARK: Never pulls models

    func testOnlyShowTagsAndChatAreEverRequested() async throws {
        XCTAssertEqual(LocalOllamaModelGuard.allowedEndpoints, ["api/me", "api/show", "api/tags", "api/chat"])
        for path in ["api/pull", "api/create", "api/copy", "api/push", "api/delete", "api/generate"] {
            XCTAssertThrowsError(try LocalOllamaModelGuard.endpoint(path, baseURL: OllamaSummaryProvider.defaultBaseURL)) {
                XCTAssertEqual($0 as? LocalSummaryError, .endpointNotAllowed(path))
            }
        }
        // A model absent from tags is refused, never downloaded.
        let fake = FakeOllama(model: "otro:7b")
        await assertRefused(try provider(fake), .modelNotLocal(model))
        XCTAssertFalse(fake.paths().contains { $0.contains("pull") })
    }

    func testNoSourceFileCallsThePullEndpoint() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var checked = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            checked += 1
            XCTAssertFalse(text.contains("api/pull"), file.lastPathComponent)
        }
        XCTAssertGreaterThan(checked, 10)
    }

    /// Through the real loopback URLSession (URLProtocol stub): a local
    /// model works and only the three allowed paths reach 127.0.0.1.
    func testTheRealSessionWithTheStrictGuard() async throws {
        let fake = FakeOllama(model: model)
        GuardStubProtocol.install(fake)
        defer { GuardStubProtocol.install(nil) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GuardStubProtocol.self]
        let provider = try OllamaSummaryProvider(
            sessionConfiguration: configuration, modelGuard: FakeInspector.strictGuard()
        )
        XCTAssertEqual(provider.modelGuard.mode, .strict)
        _ = try await provider.generateSummary(request)
        XCTAssertEqual(fake.paths(), ["POST /api/show", "GET /api/tags", "POST /api/chat"])

        fake.tags = .json(["models": [FakeOllama.tagsEntry(name: model, size: 512)]])
        await assertRefused(provider, .modelNotLocal(model))
        XCTAssertEqual(fake.paths().count, 5)
    }
}

// MARK: - Fake Ollama

/// Scripted answers per endpoint; records every request.
private final class FakeOllama: @unchecked Sendable {
    enum Answer {
        case json([String: Any])
        case raw(String)
        case status(Int, String)
        case error(Error)
    }

    private let lock = NSLock()
    private var _show: Answer
    private var _tags: Answer
    private var _chat: [String: Any]
    private var _me: Answer = .status(401, #"{"error":"unauthorized","signin_url":"https://ollama.com/connect?x"}"#)
    private var _onRequest: (@Sendable (String) -> Void)?
    private var log: [(path: String, host: String, body: [String: Any]?)] = []

    init(model: String) {
        _show = .json(["details": ["family": "qwen3moe", "parameter_size": "35B"], "capabilities": ["completion"]])
        _tags = .json(["models": [Self.tagsEntry(name: model, size: 23_000_000_000)]])
        _chat = Self.chatBody(model: model)
    }

    var show: Answer {
        get { lock.withLock { _show } }
        set { lock.withLock { _show = newValue } }
    }
    var tags: Answer {
        get { lock.withLock { _tags } }
        set { lock.withLock { _tags = newValue } }
    }
    var chat: [String: Any] {
        get { lock.withLock { _chat } }
        set { lock.withLock { _chat = newValue } }
    }

    var me: Answer {
        get { lock.withLock { _me } }
        set { lock.withLock { _me = newValue } }
    }
    /// Called with each request's path ("/api/tags"), before it is answered.
    var onRequest: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onRequest } }
        set { lock.withLock { _onRequest = newValue } }
    }

    /// Model metadata and chat requests (`/api/me` is in `allPaths()`).
    func paths() -> [String] { lock.withLock { modelLog.map(\.path) } }
    func hosts() -> [String] { lock.withLock { modelLog.map(\.host) } }
    func bodies() -> [[String: Any]?] { lock.withLock { modelLog.map(\.body) } }
    /// Every request, `/api/me` included.
    func allPaths() -> [String] { lock.withLock { log.map(\.path) } }
    private var modelLog: [(path: String, host: String, body: [String: Any]?)] {
        log.filter { $0.path != "POST /api/me" }
    }

    static func tagsEntry(name: String, size: Int64) -> [String: Any] {
        ["name": name, "model": name, "size": size, "digest": "abc", "details": ["format": "gguf"]]
    }

    static func chatBody(model: Any) -> [String: Any] {
        [
            "model": model, "done": true,
            "message": ["role": "assistant", "content": #"{"minutes":"- a","coreSummary":"b","commitments":[]}"#]
        ]
    }

    var transport: OllamaSummaryProvider.Transport {
        { [self] request in try self.answer(request) }
    }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = request.url!
        let body = Self.body(of: request).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let path = "\(request.httpMethod ?? "GET") \(url.path)"
        onRequest?(url.path)
        let answer: Answer = lock.withLock {
            log.append((path, url.host(percentEncoded: false) ?? "", body))
            switch url.path {
            case "/api/me": return _me
            case "/api/show": return _show
            case "/api/tags": return _tags
            case "/api/chat": return .json(_chat)
            default: return .status(404, "")
            }
        }
        func respond(_ status: Int, _ data: Data) -> (Data, URLResponse) {
            (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        switch answer {
        case let .json(object): return respond(200, try JSONSerialization.data(withJSONObject: object))
        case let .raw(text): return respond(200, Data(text.utf8))
        case let .status(code, text): return respond(code, Data(text.utf8))
        case let .error(error): throw error
        }
    }

    private static func body(of request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Routes the real session's requests to the installed `FakeOllama`.
private final class GuardStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fake: FakeOllama?

    static func install(_ fake: FakeOllama?) { lock.withLock { self.fake = fake } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let fake = Self.lock.withLock({ Self.fake }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (data, response) = try fake.answer(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Fake process inspector

/// One synthetic Ollama process: the expected binary, signed, with
/// `OLLAMA_NO_CLOUD=1`, alone on the port. Every field can change between
/// calls; counts every call.
private final class FakeInspector: OllamaServerInspector, @unchecked Sendable {
    static let path = "/Users/test/Library/CompanyOS-llm/ollama-0.40.16/bin/ollama"

    static func strictGuard(_ inspector: FakeInspector = FakeInspector(), path: String = FakeInspector.path)
        -> LocalOllamaModelGuard {
        LocalOllamaModelGuard(mode: .strict, inspector: inspector, executablePath: path)
    }

    private let lock = NSLock()
    private var _listeners: [pid_t] = [4242]
    private var _sockets: [OllamaListeningSocket]?
    private var _start = OllamaProcessStart(seconds: 1_796_944_678, microseconds: 844_446)
    private var _path: String? = FakeInspector.path
    private var _environment: [String: String]? = ["HOME": "/Users/test", "OLLAMA_NO_CLOUD": "1"]
    private var _signed: Bool? = true
    private var _listingFails = false
    private var _calls = 0

    var listeners: [pid_t] {
        get { lock.withLock { _listeners } }
        set { lock.withLock { _listeners = newValue } }
    }
    /// When set, replaces `listeners` (each of which listens on 127.0.0.1).
    var sockets: [OllamaListeningSocket]? {
        get { lock.withLock { _sockets } }
        set { lock.withLock { _sockets = newValue } }
    }
    var start: OllamaProcessStart {
        get { lock.withLock { _start } }
        set { lock.withLock { _start = newValue } }
    }
    /// nil: reading it fails.
    var path: String? {
        get { lock.withLock { _path } }
        set { lock.withLock { _path = newValue } }
    }
    var environment: [String: String]? {
        get { lock.withLock { _environment } }
        set { lock.withLock { _environment = newValue } }
    }
    var signed: Bool? {
        get { lock.withLock { _signed } }
        set { lock.withLock { _signed = newValue } }
    }
    var listingFails: Bool {
        get { lock.withLock { _listingFails } }
        set { lock.withLock { _listingFails = newValue } }
    }
    var calls: Int { lock.withLock { _calls } }

    private func count() { lock.withLock { _calls += 1 } }

    func listeningSockets(port: UInt16) throws -> [OllamaListeningSocket] {
        count()
        if listingFails { throw OllamaServerInspectionError.call("proc_listpids", 1) }
        guard port == 11434 else { return [] }
        return sockets ?? listeners.map { .ipv4($0, [127, 0, 0, 1]) }
    }
    func startTime(pid: pid_t) throws -> OllamaProcessStart {
        count()
        return start
    }
    func executablePath(pid: pid_t) throws -> String {
        count()
        guard let path else { throw OllamaServerInspectionError.call("proc_pidpath", 3) }
        return path
    }
    func environment(pid: pid_t) throws -> [String: String] {
        count()
        guard let environment else { throw OllamaServerInspectionError.malformedArguments }
        return environment
    }
    func isSigned(pid: pid_t, teamIdentifier: String) throws -> Bool {
        count()
        XCTAssertEqual(teamIdentifier, "3MU9H2V9Y9")
        guard let signed else { throw OllamaServerInspectionError.call("SecCode", pid) }
        return signed
    }
}

// MARK: - The server cannot run anything remotely (Codex ollama-r1 P1, option b)

final class OllamaServerGuardTests: XCTestCase {
    private let model = "qwen3.6:35b-a3b"
    private let request = MeetingSummaryRequest(
        title: "T", date: Date(timeIntervalSince1970: 0), attendeeNames: [], transcript: "[00:01] micro: secreto"
    )

    private func provider(
        _ fake: FakeOllama, _ inspector: FakeInspector, path: String = FakeInspector.path
    ) throws -> OllamaSummaryProvider {
        try OllamaSummaryProvider(
            model: model, transport: fake.transport, modelGuard: FakeInspector.strictGuard(inspector, path: path)
        )
    }

    private func assertRefused(
        _ provider: OllamaSummaryProvider, _ expected: LocalSummaryError,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await provider.generateSummary(request)
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? LocalSummaryError, expected, file: file, line: line)
            XCTAssertFalse(
                error.localizedDescription.isEmpty || error.localizedDescription.contains("LocalSummaryError"),
                error.localizedDescription, file: file, line: line
            )
        }
    }

    func testTheHappyPathChecksTheServerThenTheModel() async throws {
        let fake = FakeOllama(model: model)
        let inspector = FakeInspector()
        let result = try await provider(fake, inspector).generateSummary(request)
        XCTAssertEqual(result.generatedBy.model, model)
        XCTAssertEqual(fake.allPaths(), ["POST /api/me", "POST /api/show", "GET /api/tags", "POST /api/chat"])
        // listener + start, path, signature, environment, start again;
        // then listener + start before sending and after the answer.
        XCTAssertEqual(inspector.calls, 10)
    }

    func testAnOllamaWithoutNoCloudIsRefusedBeforeAnyRequest() async throws {
        for environment: [String: String] in [["HOME": "/Users/test"], ["OLLAMA_NO_CLOUD": "0"],
                                              ["OLLAMA_NO_CLOUD": "false"], ["OLLAMA_NO_CLOUD": "yes"],
                                              ["OLLAMA_NO_CLOUD": ""], ["ollama_no_cloud": "1"]] {
            let fake = FakeOllama(model: model)
            let inspector = FakeInspector()
            inspector.environment = environment
            await assertRefused(try provider(fake, inspector), .ollamaCloudNotDisabled)
            XCTAssertEqual(fake.allPaths(), [], "\(environment): no request at all")
        }
        XCTAssertTrue(LocalSummaryError.ollamaCloudNotDisabled.localizedDescription.contains("OLLAMA_NO_CLOUD=1"))
        for value in ["1", "true", "TRUE", " 1 "] {
            let fake = FakeOllama(model: model)
            let inspector = FakeInspector()
            inspector.environment = ["OLLAMA_NO_CLOUD": value]
            _ = try await provider(fake, inspector).generateSummary(request)
            XCTAssertEqual(fake.allPaths().last, "POST /api/chat", value)
        }
    }

    func testAnUnexpectedOrUnsignedBinaryIsRefused() async throws {
        let fake = FakeOllama(model: model)
        let inspector = FakeInspector()
        inspector.path = "/opt/homebrew/bin/ollama"
        await assertRefused(try provider(fake, inspector), .unexpectedOllamaExecutable("/opt/homebrew/bin/ollama"))

        inspector.path = FakeInspector.path
        inspector.signed = false
        await assertRefused(try provider(fake, inspector), .unexpectedOllamaExecutable(FakeInspector.path))
        XCTAssertEqual(fake.allPaths(), [])
    }

    func testTheConfiguredPathIsComparedWithSymlinksResolved() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tv-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appending(path: "ollama")
        try Data().write(to: binary)
        let link = directory.appending(path: "current")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)

        let fake = FakeOllama(model: model)
        let inspector = FakeInspector()
        inspector.path = binary.path(percentEncoded: false)
        _ = try await provider(fake, inspector, path: link.path(percentEncoded: false)).generateSummary(request)
        XCTAssertEqual(fake.allPaths().last, "POST /api/chat")

        inspector.path = directory.appending(path: "other").path(percentEncoded: false)
        await assertRefused(
            try provider(fake, inspector, path: link.path(percentEncoded: false)),
            .unexpectedOllamaExecutable(directory.appending(path: "other").path(percentEncoded: false))
        )
    }

    func testASignedInAccountIsRefused() async throws {
        let fake = FakeOllama(model: model)
        fake.me = .json(["name": "someone", "email": "someone@example.com"])
        await assertRefused(try provider(fake, FakeInspector()), .ollamaSignedIn)
        XCTAssertEqual(fake.allPaths(), ["POST /api/me"], "no model metadata and no chat")
    }

    func testAnyOtherAccountAnswerIsRefused() async throws {
        let cases: [(FakeOllama.Answer, LocalSummaryError)] = [
            (.status(404, "404 page not found"), .ollamaServerUnverifiable("/api/me respondió 404")),
            (.status(403, ""), .ollamaServerUnverifiable("/api/me respondió 403")),
            (.status(500, ""), .ollamaServerUnverifiable("/api/me respondió 500")),
            (.status(307, ""), .redirectRefused(307)),
            (.error(URLError(.cannotConnectToHost)), .unreachable("http://127.0.0.1:11434")),
            (.error(CocoaError(.fileReadUnknown)), .ollamaServerUnverifiable("/api/me no respondió"))
        ]
        for (answer, expected) in cases {
            let fake = FakeOllama(model: model)
            fake.me = answer
            await assertRefused(try provider(fake, FakeInspector()), expected)
            XCTAssertEqual(fake.allPaths(), ["POST /api/me"], "\(expected)")
        }
    }

    func testZeroOrSeveralListenersAreRefused() async throws {
        for listeners: [pid_t] in [[], [4242, 4343]] {
            let fake = FakeOllama(model: model)
            let inspector = FakeInspector()
            inspector.listeners = listeners
            do {
                _ = try await provider(fake, inspector).generateSummary(request)
                XCTFail("\(listeners) must be refused")
            } catch {
                guard case .ollamaServerUnverifiable = error as? LocalSummaryError else {
                    return XCTFail("\(listeners): \(error)")
                }
                XCTAssertTrue(error.localizedDescription.contains("puerto 11434"), error.localizedDescription)
            }
            XCTAssertEqual(fake.allPaths(), [])
        }
    }

    func testAProcessThatCannotBeReadIsRefused() async throws {
        let configure: [(FakeInspector) -> Void] = [
            { $0.listingFails = true }, { $0.path = nil }, { $0.environment = nil }, { $0.signed = nil }
        ]
        for (index, change) in configure.enumerated() {
            let fake = FakeOllama(model: model)
            let inspector = FakeInspector()
            change(inspector)
            do {
                _ = try await provider(fake, inspector).generateSummary(request)
                XCTFail("case \(index) must be refused")
            } catch {
                guard case .ollamaServerUnverifiable = error as? LocalSummaryError else {
                    return XCTFail("case \(index): \(error)")
                }
            }
            XCTAssertEqual(fake.allPaths(), [], "case \(index)")
        }
    }

    func testAServerChangeBeforeTheChatSendsNothing() async throws {
        let changes: [(String, @Sendable (FakeInspector) -> Void)] = [
            ("new PID", { $0.listeners = [5151] }),
            ("same PID, new start", { $0.start = OllamaProcessStart(seconds: 1_796_999_999, microseconds: 1) }),
            ("second listener", { $0.listeners = [4242, 5151] }),
            ("no listener", { $0.listeners = [] })
        ]
        for (label, change) in changes {
            let fake = FakeOllama(model: model)
            let inspector = FakeInspector()
            // Restarted while the model metadata was being read.
            fake.onRequest = { path in if path == "/api/tags" { change(inspector) } }
            await assertRefused(try provider(fake, inspector), .ollamaServerChanged(afterResponse: false))
            XCTAssertEqual(fake.allPaths(), ["POST /api/me", "POST /api/show", "GET /api/tags"], label)
        }
    }

    func testAServerChangeAfterTheAnswerDiscardsIt() async throws {
        let fake = FakeOllama(model: model)
        let inspector = FakeInspector()
        fake.onRequest = { path in
            if path == "/api/chat" { inspector.start = OllamaProcessStart(seconds: 1_796_999_999, microseconds: 1) }
        }
        let provider = try provider(fake, inspector)
        do {
            _ = try await provider.guardedChat(body: ["messages": [["role": "user", "content": "hola"]]])
            XCTFail("The answer must be discarded")
        } catch {
            XCTAssertEqual(error as? LocalSummaryError, .ollamaServerChanged(afterResponse: true))
            XCTAssertTrue(error.localizedDescription.contains("se ha descartado"), error.localizedDescription)
        }
        XCTAssertEqual(fake.allPaths().filter { $0 == "POST /api/chat" }.count, 1)
    }

    func testTheModelChecksStillRun() async throws {
        // A cloud name: refused before inspecting anything.
        let cloud = FakeOllama(model: "gpt-oss:120b-cloud")
        let inspector = FakeInspector()
        let provider = try OllamaSummaryProvider(
            model: "gpt-oss:120b-cloud", transport: cloud.transport,
            modelGuard: FakeInspector.strictGuard(inspector)
        )
        await assertRefused(provider, .modelNotLocal("gpt-oss:120b-cloud"))
        XCTAssertEqual(inspector.calls, 0)
        XCTAssertEqual(cloud.allPaths(), [])

        // A healthy server does not excuse a remote alias, a missing model or a tiny size.
        let alias = FakeOllama(model: model)
        alias.show = .json(["details": ["family": "gptoss"], "capabilities": ["completion"], "remote_host": "https://ollama.com:443"])
        await assertRefused(try self.provider(alias, FakeInspector()), .modelNotLocal(model))
        let absent = FakeOllama(model: "otro:7b")
        await assertRefused(try self.provider(absent, FakeInspector()), .modelNotLocal(model))
        let tiny = FakeOllama(model: model)
        tiny.tags = .json(["models": [FakeOllama.tagsEntry(name: model, size: 384)]])
        await assertRefused(try self.provider(tiny, FakeInspector()), .modelNotLocal(model))
        for fake in [alias, absent, tiny] {
            XCTAssertFalse(fake.allPaths().contains("POST /api/chat"))
        }
        // And the answer check.
        let mismatch = FakeOllama(model: model)
        mismatch.chat = FakeOllama.chatBody(model: "otro:7b")
        await assertRefused(try self.provider(mismatch, FakeInspector()), .responseNotFromLocalModel(model))
    }

    func testTheAppInspectsTheRealProcessesWithTheConfiguredBinary() throws {
        let app = try OllamaSummaryProvider(
            modelGuard: FakeInspector.strictGuard(path: "/tmp/otro"), ollamaExecutablePath: nil
        )
        XCTAssertEqual(app.modelGuard.mode, .strict)
        XCTAssertTrue(app.modelGuard.usesSystemInspector, "an injected inspector is ignored for the real session")
        XCTAssertEqual(app.modelGuard.executablePath, LocalOllamaModelGuard.defaultExecutablePath)
        XCTAssertTrue(LocalOllamaModelGuard.defaultExecutablePath.hasSuffix("/Library/CompanyOS-llm/ollama-0.40.16/bin/ollama"))

        let defaults = UserDefaults(suiteName: "TwinVaultServerGuardTests-\(UUID().uuidString)")!
        XCTAssertEqual(
            OllamaSummaryProvider.fromUserDefaults(defaults)?.modelGuard.executablePath,
            LocalOllamaModelGuard.defaultExecutablePath
        )
        defaults.set("~/bin/ollama", forKey: OllamaSummaryProvider.executablePathDefaultsKey)
        let configured = try XCTUnwrap(OllamaSummaryProvider.fromUserDefaults(defaults))
        XCTAssertEqual(configured.modelGuard.executablePath, ("~/bin/ollama" as NSString).expandingTildeInPath)
        XCTAssertTrue(configured.modelGuard.usesSystemInspector)
        XCTAssertEqual(configured.modelGuard.mode, .strict)
        XCTAssertEqual(OllamaSummaryProvider.executablePathDefaultsKey, "summaryOllamaExecutablePath")
    }

    // MARK: KERN_PROCARGS2 parsing

    private func procArgs(argc: Int32, path: String, padding: Int = 3, strings: [String], tail: [UInt8] = []) -> [UInt8] {
        var bytes = withUnsafeBytes(of: argc) { Array($0) }
        bytes += Array(path.utf8) + [UInt8](repeating: 0, count: 1 + padding)
        for string in strings { bytes += Array(string.utf8) + [0] }
        return bytes + tail
    }

    func testProcArgs2IsParsedSafely() throws {
        let path = "/Users/test/Library/CompanyOS-llm/ollama-0.40.16/bin/ollama"
        let normal = procArgs(argc: 2, path: path, strings: [
            path, "serve", "HOME=/Users/test", "OLLAMA_NO_CLOUD=1", "OLLAMA_HOST=127.0.0.1:11434",
            "EMPTY=", "NOEQUALS", "=novalue", "OLLAMA_NO_CLOUD=0", "", "executable_path=/x", "ptr_munge="
        ])
        let environment = try DarwinOllamaServerInspector.parseProcArgs2(normal)
        XCTAssertEqual(environment, [
            "HOME": "/Users/test", "OLLAMA_NO_CLOUD": "1", "OLLAMA_HOST": "127.0.0.1:11434", "EMPTY": ""
        ], "first value wins; apple[] strings after the empty string are ignored")

        // An argument that looks like the variable is not the environment.
        let argumentOnly = procArgs(argc: 2, path: path, padding: 0, strings: [path, "OLLAMA_NO_CLOUD=1", "HOME=/h"])
        XCTAssertEqual(try DarwinOllamaServerInspector.parseProcArgs2(argumentOnly), ["HOME": "/h"])

        // No environment at all, and an unterminated tail.
        XCTAssertEqual(try DarwinOllamaServerInspector.parseProcArgs2(procArgs(argc: 1, path: path, strings: [path])), [:])
        let unterminated = procArgs(argc: 1, path: path, strings: [path, "A=1"], tail: Array("OLLAMA_NO_CLOUD=1".utf8))
        XCTAssertEqual(try DarwinOllamaServerInspector.parseProcArgs2(unterminated), ["A": "1"])

        // Malformed buffers throw instead of reading out of bounds.
        for bad: [UInt8] in [
            [], [1, 0, 0], withUnsafeBytes(of: Int32(-1)) { Array($0) } + Array("x\0".utf8),
            procArgs(argc: 5, path: path, strings: [path, "serve"]),
            withUnsafeBytes(of: Int32(1)) { Array($0) } + Array(path.utf8),
            withUnsafeBytes(of: Int32(Int32.max)) { Array($0) } + [0]
        ] {
            XCTAssertThrowsError(try DarwinOllamaServerInspector.parseProcArgs2(bad), "\(bad.prefix(8))")
        }
    }
}

// MARK: - The exact address and complete kernel lists (Codex ollama-r2 P1, P2)

final class OllamaListenerIdentityTests: XCTestCase {
    private let model = "qwen3.6:35b-a3b"
    private let request = MeetingSummaryRequest(
        title: "T", date: Date(timeIntervalSince1970: 0), attendeeNames: [], transcript: "[00:01] micro: secreto"
    )
    private let v4Loopback = OllamaListenerMatch.Target(family: .ipv4, address: [127, 0, 0, 1])
    private let v6Loopback = OllamaListenerMatch.Target(family: .ipv6, address: [UInt8](repeating: 0, count: 15) + [1])
    private let anyV4: [UInt8] = [0, 0, 0, 0]
    private let anyV6 = [UInt8](repeating: 0, count: 16)
    private let mappedLoopback = [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF, 127, 0, 0, 1]

    func testTheTargetIsTheNumericAddressTheAppConnectsTo() throws {
        XCTAssertEqual(OllamaListenerMatch.target(of: URL(string: "http://127.0.0.1:11434")!), v4Loopback)
        XCTAssertEqual(OllamaListenerMatch.target(of: URL(string: "http://[::1]:11434")!), v6Loopback)
        XCTAssertNil(OllamaListenerMatch.target(of: URL(string: "http://localhost:11434")!))
        // The provider rewrites localhost to the numeric address it then checks and connects to.
        let provider = try OllamaSummaryProvider(baseURL: URL(string: "http://localhost:11434")!)
        XCTAssertEqual(OllamaListenerMatch.target(of: provider.baseURL), v4Loopback)
    }

    func testTheRightPortOnAnotherAddressIsNotTheServer() {
        for other: OllamaListeningSocket in [.ipv4(7, [127, 0, 0, 2]), .ipv4(7, [192, 168, 1, 20]),
                                             .ipv6(7, v6Loopback.address), .ipv6(7, [0xFE, 0x80] + [UInt8](repeating: 0, count: 13) + [1])] {
            XCTAssertEqual(OllamaListenerMatch.listener(for: v4Loopback, among: [other]), .none, "\(other)")
        }
        XCTAssertEqual(OllamaListenerMatch.listener(for: v6Loopback, among: [.ipv4(7, [127, 0, 0, 1]), .ipv4(7, anyV4)]), .none)
        // Sockets on other addresses do not compete with the real one.
        XCTAssertEqual(
            OllamaListenerMatch.listener(for: v4Loopback, among: [.ipv4(7, [192, 168, 1, 20]), .ipv4(4242, [127, 0, 0, 1])]),
            .listener(4242)
        )
    }

    func testAWildcardOrMappedSocketCoveringTheAddressIsAccepted() {
        XCTAssertEqual(OllamaListenerMatch.listener(for: v4Loopback, among: [.ipv4(4242, anyV4)]), .listener(4242))
        XCTAssertEqual(OllamaListenerMatch.listener(for: v4Loopback, among: [.ipv6(4242, mappedLoopback)]), .listener(4242))
        XCTAssertEqual(
            OllamaListenerMatch.listener(for: v4Loopback, among: [.ipv6(4242, anyV6, acceptsIPv4: true)]), .listener(4242)
        )
        XCTAssertEqual(OllamaListenerMatch.listener(for: v6Loopback, among: [.ipv6(4242, anyV6)]), .listener(4242))
        // The same process on both families (as `*:port` servers do) is one listener.
        XCTAssertEqual(
            OllamaListenerMatch.listener(for: v4Loopback, among: [.ipv4(4242, anyV4), .ipv6(4242, anyV6)]), .listener(4242)
        )
        // An IPv6-only `::` socket does not take IPv4 connections by itself...
        XCTAssertEqual(OllamaListenerMatch.listener(for: v4Loopback, among: [.ipv6(4242, anyV6)]), .none)
    }

    func testASecondListenerThatCouldTakeTheConnectionIsRefused() {
        let cases: [[OllamaListeningSocket]] = [
            [.ipv4(4242, [127, 0, 0, 1]), .ipv4(5151, [127, 0, 0, 1])],
            [.ipv4(4242, [127, 0, 0, 1]), .ipv4(5151, anyV4)],
            [.ipv4(4242, [127, 0, 0, 1]), .ipv6(5151, mappedLoopback)],
            [.ipv4(4242, [127, 0, 0, 1]), .ipv6(5151, anyV6, acceptsIPv4: true)],
            // ...but counts as a competitor, conservatively.
            [.ipv4(4242, [127, 0, 0, 1]), .ipv6(5151, anyV6)]
        ]
        for sockets in cases {
            XCTAssertEqual(OllamaListenerMatch.listener(for: v4Loopback, among: sockets), .several([4242, 5151]), "\(sockets)")
        }
        XCTAssertEqual(
            OllamaListenerMatch.listener(for: v6Loopback, among: [.ipv6(4242, v6Loopback.address), .ipv6(5151, anyV6)]),
            .several([4242, 5151])
        )
    }

    func testTheGuardChecksTheExactAddressBeforeAnyRequest() async throws {
        func run(_ sockets: [OllamaListeningSocket]) async throws -> (Error?, [String]) {
            let fake = FakeOllama(model: model)
            let inspector = FakeInspector()
            inspector.sockets = sockets
            let provider = try OllamaSummaryProvider(
                model: model, transport: fake.transport, modelGuard: FakeInspector.strictGuard(inspector)
            )
            do {
                _ = try await provider.generateSummary(request)
                return (nil, fake.allPaths())
            } catch {
                return (error, fake.allPaths())
            }
        }
        // Right port, another address: refused, nothing sent.
        var (error, paths) = try await run([.ipv4(4242, [127, 0, 0, 2])])
        XCTAssertEqual(error as? LocalSummaryError, .ollamaServerUnverifiable("ningún proceso escucha en 127.0.0.1, puerto 11434"))
        XCTAssertEqual(paths, [])
        // Wildcard covering it: accepted.
        (error, paths) = try await run([.ipv4(4242, anyV4)])
        XCTAssertNil(error)
        XCTAssertEqual(paths.last, "POST /api/chat")
        // A second process on the same pair: refused, nothing sent.
        (error, paths) = try await run([.ipv4(4242, [127, 0, 0, 1]), .ipv4(5151, anyV4)])
        XCTAssertEqual(error as? LocalSummaryError, .ollamaServerUnverifiable("2 procesos escuchan en 127.0.0.1, puerto 11434"))
        XCTAssertEqual(paths, [])
        // Another process on another address of the same port is irrelevant.
        (error, paths) = try await run([.ipv4(4242, [127, 0, 0, 1]), .ipv4(5151, [192, 168, 1, 20])])
        XCTAssertNil(error)
    }

    // MARK: Complete kernel lists

    func testAFullBufferIsRetriedWithMoreRoom() throws {
        var capacities: [Int] = []
        let values: [Int32] = try CompleteKernelList.read(
            "test", repeating: 0, size: { 40 },
            fill: { buffer in
                capacities.append(buffer.count)
                let ints = buffer.bindMemory(to: Int32.self)
                if capacities.count == 1 {
                    for index in ints.indices { ints[index] = 9 }
                    return Int32(buffer.count)          // full: may be truncated
                }
                for index in 0..<3 { ints[index] = Int32(index + 1) }
                return 12
            }
        )
        XCTAssertEqual(values, [1, 2, 3])
        XCTAssertEqual(capacities.count, 2)
        XCTAssertGreaterThan(capacities[1], capacities[0])
    }

    func testAGrowingOrAlwaysFullListIsRefused() {
        var estimate: Int32 = 40
        var attempts = 0
        XCTAssertThrowsError(try CompleteKernelList.read(
            "proc_listpids", repeating: Int32(0),
            size: { estimate *= 4; return estimate },
            fill: { buffer in attempts += 1; return Int32(buffer.count) }
        )) {
            XCTAssertEqual($0 as? OllamaServerInspectionError, .unstableEnumeration("proc_listpids"))
        }
        XCTAssertEqual(attempts, CompleteKernelList.maxAttempts)
    }

    func testKernelListErrorsFailClosed() {
        XCTAssertThrowsError(try CompleteKernelList.read("a", repeating: Int32(0), size: { 0 }, fill: { _ in 4 }))
        XCTAssertThrowsError(try CompleteKernelList.read("b", repeating: Int32(0), size: { -1 }, fill: { _ in 4 }))
        XCTAssertThrowsError(try CompleteKernelList.read("c", repeating: Int32(0), size: { 40 }, fill: { _ in 0 }))
        XCTAssertThrowsError(try CompleteKernelList.read("d", repeating: Int32(0), size: { 40 }, fill: { _ in -1 }))
        // Only whole elements are returned.
        XCTAssertEqual(
            try CompleteKernelList.read("e", repeating: Int32(7), size: { 40 }, fill: { _ in 6 }), [7]
        )
    }

    /// A live process with no open descriptors: `PROC_PIDLISTFDS` returns 0
    /// with `errno == 0`. That is an empty list, not an error; a 0 with an
    /// errno, or where empty is not allowed, still fails closed.
    func testAnEmptyDescriptorListIsValidOnlyWithoutAnError() throws {
        func read(allowsEmpty: Bool, returning written: Int32, errno code: Int32) throws -> [Int32] {
            errno = EBADF                               // stale value: must not count
            return try CompleteKernelList.read(
                "PROC_PIDLISTFDS", repeating: 0, allowsEmpty: allowsEmpty,
                size: { errno = EINVAL; return 360 },
                fill: { _ in if code != 0 { errno = code }; return written }
            )
        }
        XCTAssertEqual(try read(allowsEmpty: true, returning: 0, errno: 0), [])
        for (allowsEmpty, written, code) in [(true, 0, EPERM), (true, 0, EIO), (true, -1, 0), (false, 0, 0)]
            as [(Bool, Int32, Int32)] {
            XCTAssertThrowsError(try read(allowsEmpty: allowsEmpty, returning: written, errno: code)) {
                XCTAssertEqual($0 as? OllamaServerInspectionError, .call("PROC_PIDLISTFDS", code))
            }
        }
        // An estimate of 0 stays an error, also where empty is allowed.
        XCTAssertThrowsError(try CompleteKernelList.read(
            "PROC_PIDLISTFDS", repeating: Int32(0), allowsEmpty: true, size: { 0 }, fill: { _ in 0 }
        ))
    }
}
