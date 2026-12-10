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
            model: model ?? self.model, transport: fake.transport, modelGuard: .strict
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
        XCTAssertEqual(LocalOllamaModelGuard.allowedEndpoints, ["api/show", "api/tags", "api/chat"])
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
        let provider = try OllamaSummaryProvider(sessionConfiguration: configuration, modelGuard: .strict)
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

    func paths() -> [String] { lock.withLock { log.map(\.path) } }
    func hosts() -> [String] { lock.withLock { log.map(\.host) } }
    func bodies() -> [[String: Any]?] { lock.withLock { log.map(\.body) } }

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
        let answer: Answer = lock.withLock {
            log.append((path, url.host(percentEncoded: false) ?? "", body))
            switch url.path {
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
