import Foundation

/// The single check that a model really runs on this Mac before Ollama
/// receives anything, and that the answer really came from it.
///
/// Restricting the host to loopback is not enough: a signed-in Ollama
/// forwards requests for cloud models (`gpt-oss:120b-cloud`, `glm-4.6:cloud`,
/// or a local alias copied from one) to its own servers. A name allowlist is
/// not enough either, because a tag can later be repointed. So on EVERY chat
/// request, through the same loopback-only transport, the guard asks Ollama
/// for the exact model's metadata (`POST /api/show`, `GET /api/tags`) and
/// refuses unless it is a local model with real weights on disk; then it
/// checks the chat answer names the same model and carries no remote fields.
/// It keeps no state: nothing is cached between calls.
///
/// `OllamaSummaryProvider.guardedChat(body:)` is the only path to
/// `/api/chat` and always goes through this guard.
struct LocalOllamaModelGuard: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    enum Mode: Sendable, Equatable {
        /// Metadata before every chat request and the answer checked after.
        /// The app always uses this.
        case strict
        /// No checks. Only the default for an `OllamaSummaryProvider` built
        /// with an injected test `transport` or `sessionConfiguration` (the
        /// test doubles that predate the guard answer every request with a
        /// chat body); the real session always gets `.strict`.
        case skippedForInjectedTestTransport
    }

    let mode: Mode

    static let strict = LocalOllamaModelGuard(mode: .strict)

    /// 100 MB. Every real chat model's weights are far above this (the
    /// smallest chat models in the Ollama library, 135M-270M parameters,
    /// are about 270-300 MB; the ones TwinVault uses are tens of GB), while
    /// a cloud model is only a manifest of a few hundred bytes to a few KB.
    /// Embedding models can be smaller, but only chat models are used here.
    static let minimumLocalModelBytes: Int64 = 100_000_000

    /// The only Ollama endpoints the app may call. Downloading models is
    /// deliberately absent: the app never pulls, copies or creates models.
    static let allowedEndpoints: Set<String> = ["api/show", "api/tags", "api/chat"]

    /// Timeout for each metadata request (they are fast; the chat request
    /// keeps the provider's own, longer timeout).
    static let metadataTimeout: TimeInterval = 30

    /// `baseURL` (already numeric loopback) plus one of `allowedEndpoints`.
    static func endpoint(_ path: String, baseURL: URL) throws -> URL {
        guard allowedEndpoints.contains(path) else { throw LocalSummaryError.endpointNotAllowed(path) }
        return try OllamaSummaryProvider.numericLoopback(baseURL.appending(path: path))
    }

    // MARK: Before the chat request

    func verifyBeforeChat(model: String, baseURL: URL, transport: Transport) async throws {
        guard mode == .strict else { return }
        let refused = LocalSummaryError.modelNotLocal(model)
        if Self.nameLooksRemote(model) { throw refused }

        var show = URLRequest(
            url: try Self.endpoint("api/show", baseURL: baseURL), timeoutInterval: Self.metadataTimeout
        )
        show.httpMethod = "POST"
        show.setValue("application/json", forHTTPHeaderField: "Content-Type")
        show.httpBody = try JSONSerialization.data(withJSONObject: ["model": model], options: [.sortedKeys])
        let shown = try await Self.metadata(show, baseURL: baseURL, transport: transport, refused: refused)
        if Self.hasRemoteFields(shown) { throw refused }
        if let details = shown["details"] as? [String: Any],
           let parent = details["parent_model"] as? String, Self.nameLooksRemote(parent) {
            throw refused
        }

        var tags = URLRequest(
            url: try Self.endpoint("api/tags", baseURL: baseURL), timeoutInterval: Self.metadataTimeout
        )
        tags.httpMethod = "GET"
        let listed = try await Self.metadata(tags, baseURL: baseURL, transport: transport, refused: refused)
        guard let models = listed["models"] as? [[String: Any]] else { throw refused }
        let wanted = Self.normalized(model)
        let matches = models.filter { entry in
            [entry["name"], entry["model"]].contains { ($0 as? String).map(Self.normalized) == wanted }
        }
        guard !matches.isEmpty else { throw refused }
        for entry in matches {
            if Self.hasRemoteFields(entry) { throw refused }
            for name in [entry["name"], entry["model"]].compactMap({ $0 as? String }) where Self.nameLooksRemote(name) {
                throw refused
            }
            guard let size = Self.int64(entry["size"]), size >= Self.minimumLocalModelBytes else { throw refused }
        }
    }

    // MARK: After the chat request

    /// Throws unless the answer names exactly the requested model and has
    /// no remote-execution fields; its text must then be discarded.
    func verifyChatResponse(_ object: [String: Any], requestedModel: String) throws {
        guard mode == .strict else { return }
        let refused = LocalSummaryError.responseNotFromLocalModel(requestedModel)
        guard let answered = object["model"] as? String,
              Self.normalized(answered) == Self.normalized(requestedModel),
              !Self.nameLooksRemote(answered),
              !Self.hasRemoteFields(object) else {
            throw refused
        }
    }

    // MARK: Rules

    /// True when `cloud` is a component of the name or tag, as in
    /// `gpt-oss:120b-cloud`, `glm-4.6:cloud` or `cloud/model`.
    static func nameLooksRemote(_ name: String) -> Bool {
        name.lowercased()
            .split(whereSeparator: { ":/-_.@ ".contains($0) })
            .contains("cloud")
    }

    /// True when any key mentioning `remote` (Ollama 0.12+ uses
    /// `remote_host` and `remote_model` for cloud models), at any depth,
    /// has a value other than null, false, empty text or an empty collection.
    static func hasRemoteFields(_ value: Any) -> Bool {
        if let object = value as? [String: Any] {
            return object.contains { key, nested in
                (key.lowercased().contains("remote") && isPresent(nested)) || hasRemoteFields(nested)
            }
        }
        if let array = value as? [Any] { return array.contains(where: hasRemoteFields) }
        return false
    }

    private static func isPresent(_ value: Any) -> Bool {
        switch value {
        case is NSNull: false
        case let text as String: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): number.boolValue
        case let object as [String: Any]: !object.isEmpty
        case let array as [Any]: !array.isEmpty
        default: true
        }
    }

    /// Lowercased, with `:latest` added when there is no tag (Ollama lists
    /// `llama3` as `llama3:latest`).
    static func normalized(_ name: String) -> String {
        let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lastComponent = lowered.split(separator: "/").last.map(String.init) ?? lowered
        return lastComponent.contains(":") ? lowered : lowered + ":latest"
    }

    private static func int64(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.int64Value
    }

    /// One metadata request: transport errors are reported like the chat
    /// request's; a redirect, an error status or anything that is not a
    /// JSON object fails closed.
    private static func metadata(
        _ request: URLRequest, baseURL: URL, transport: Transport, refused: LocalSummaryError
    ) async throws -> [String: Any] {
        guard let url = request.url, try OllamaSummaryProvider.numericLoopback(url) == url else {
            throw LocalSummaryError.nonLoopbackHost(request.url?.absoluteString ?? "")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch let error as URLError {
            switch error.code {
            case .timedOut: throw LocalSummaryError.timedOut(seconds: Int(metadataTimeout))
            case .cancelled: throw CancellationError()
            default: throw LocalSummaryError.unreachable(baseURL.absoluteString)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw refused
        }
        guard let http = response as? HTTPURLResponse else { throw refused }
        if (300..<400).contains(http.statusCode) { throw LocalSummaryError.redirectRefused(http.statusCode) }
        guard (200..<300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw refused
        }
        return object
    }
}
