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
/// Metadata alone cannot stop another process repointing a local alias to
/// a cloud model between `/api/show` and `/api/chat` (Ollama resolves the
/// model again at chat time). So, also on every call, the guard checks
/// that the SERVER cannot run anything remotely: exactly one process
/// listens on the Ollama port, it is the expected Ollama binary (path and
/// Developer ID team), it was started with `OLLAMA_NO_CLOUD=1`, and
/// `/api/me` says no account is signed in. The listener's PID and start
/// time are checked again right before sending the chat request and right
/// after its answer.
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
    let inspector: any OllamaServerInspector
    /// The Ollama binary that must be the listening process.
    let executablePath: String

    init(
        mode: Mode,
        inspector: any OllamaServerInspector = DarwinOllamaServerInspector(),
        executablePath: String = LocalOllamaModelGuard.defaultExecutablePath
    ) {
        self.mode = mode
        self.inspector = inspector
        self.executablePath = executablePath
    }

    static let strict = LocalOllamaModelGuard(mode: .strict)

    /// The pinned Ollama this Mac runs (`~/Library/CompanyOS-llm/...`,
    /// started by `arrancar-ollama.sh`). Overridable with the UserDefaults
    /// key `OllamaSummaryProvider.executablePathDefaultsKey`.
    static var defaultExecutablePath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/CompanyOS-llm/ollama-0.40.16/bin/ollama").path(percentEncoded: false)
    }

    /// Developer ID team of Ollama's signed releases («Infra Technologies,
    /// Inc»). Checked on the running process (dynamic validation, a few ms):
    /// a path match alone would accept another binary copied to that path.
    static let ollamaTeamIdentifier = "3MU9H2V9Y9"

    /// The server-side switch that makes Ollama refuse cloud models.
    static let noCloudVariable = "OLLAMA_NO_CLOUD"
    static let noCloudValues: Set<String> = ["1", "true"]

    /// True when the guard inspects the real processes of this Mac.
    var usesSystemInspector: Bool { inspector is DarwinOllamaServerInspector }

    /// 100 MB. Every real chat model's weights are far above this (the
    /// smallest chat models in the Ollama library, 135M-270M parameters,
    /// are about 270-300 MB; the ones TwinVault uses are tens of GB), while
    /// a cloud model is only a manifest of a few hundred bytes to a few KB.
    /// Embedding models can be smaller, but only chat models are used here.
    static let minimumLocalModelBytes: Int64 = 100_000_000

    /// The only Ollama endpoints the app may call. Downloading models is
    /// deliberately absent: the app never pulls, copies or creates models.
    static let allowedEndpoints: Set<String> = ["api/me", "api/show", "api/tags", "api/chat"]

    /// Timeout for each metadata request (they are fast; the chat request
    /// keeps the provider's own, longer timeout).
    static let metadataTimeout: TimeInterval = 30

    /// `baseURL` (already numeric loopback) plus one of `allowedEndpoints`.
    static func endpoint(_ path: String, baseURL: URL) throws -> URL {
        guard allowedEndpoints.contains(path) else { throw LocalSummaryError.endpointNotAllowed(path) }
        return try OllamaSummaryProvider.numericLoopback(baseURL.appending(path: path))
    }

    // MARK: Before the chat request

    /// Everything that must hold before the chat request. Returns the
    /// verified server (nil when the checks are skipped) for
    /// `verifyServerUnchanged`.
    @discardableResult
    func verifyBeforeChat(model: String, baseURL: URL, transport: Transport) async throws -> OllamaServerIdentity? {
        guard mode == .strict else { return nil }
        let refused = LocalSummaryError.modelNotLocal(model)
        if Self.nameLooksRemote(model) { throw refused }

        // The server: process, binary, environment (no request yet), then
        // the account.
        let server = try verifyServer(baseURL: baseURL)
        try await verifySignedOut(baseURL: baseURL, transport: transport)

        var show = URLRequest(
            url: try Self.endpoint("api/show", baseURL: baseURL), timeoutInterval: Self.metadataTimeout
        )
        show.httpMethod = "POST"
        show.setValue("application/json", forHTTPHeaderField: "Content-Type")
        show.httpBody = try JSONSerialization.data(withJSONObject: ["model": model], options: [.sortedKeys])
        let shown = try await Self.metadata(show, baseURL: baseURL, transport: transport, refused: refused)
        guard Self.isShowResponse(shown), !Self.hasRemoteFields(shown) else { throw refused }
        if Self.parentLooksRemote(shown["details"]) { throw refused }

        var tags = URLRequest(
            url: try Self.endpoint("api/tags", baseURL: baseURL), timeoutInterval: Self.metadataTimeout
        )
        tags.httpMethod = "GET"
        let listed = try await Self.metadata(tags, baseURL: baseURL, transport: transport, refused: refused)
        guard let models = Self.tagsModels(listed) else { throw refused }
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
            if Self.parentLooksRemote(entry["details"]) { throw refused }
            guard let size = Self.int64(entry["size"]), size >= Self.minimumLocalModelBytes else { throw refused }
        }
        return server
    }

    // MARK: The server

    static func port(of baseURL: URL) -> UInt16 {
        UInt16(clamping: baseURL.port ?? 80)
    }

    /// The single process that takes connections to the exact numeric
    /// address and port the app connects to, and its start time.
    func currentServer(baseURL: URL) throws -> OllamaServerIdentity {
        let port = Self.port(of: baseURL)
        let endpoint = "\(baseURL.host(percentEncoded: false) ?? ""), puerto \(port)"
        guard let target = OllamaListenerMatch.target(of: baseURL) else {
            throw LocalSummaryError.ollamaServerUnverifiable("«\(endpoint)» no es una dirección numérica")
        }
        let sockets: [OllamaListeningSocket]
        do {
            sockets = try inspector.listeningSockets(port: port)
        } catch {
            throw LocalSummaryError.ollamaServerUnverifiable("no se pudo leer qué proceso escucha en \(endpoint)")
        }
        let pid: pid_t
        switch OllamaListenerMatch.listener(for: target, among: sockets) {
        case let .listener(found):
            pid = found
        case .none:
            throw LocalSummaryError.ollamaServerUnverifiable("ningún proceso escucha en \(endpoint)")
        case let .several(pids):
            throw LocalSummaryError.ollamaServerUnverifiable("\(pids.count) procesos escuchan en \(endpoint)")
        }
        do {
            return OllamaServerIdentity(pid: pid, start: try inspector.startTime(pid: pid))
        } catch {
            throw LocalSummaryError.ollamaServerUnverifiable("no se pudo leer el proceso \(pid)")
        }
    }

    /// Exactly one listener, the expected signed binary, started with
    /// `OLLAMA_NO_CLOUD=1`; its start time is read again at the end so the
    /// path and environment belong to that same process.
    func verifyServer(baseURL: URL) throws -> OllamaServerIdentity {
        let server = try currentServer(baseURL: baseURL)
        let unverifiable = LocalSummaryError.ollamaServerUnverifiable("no se pudo leer el proceso \(server.pid)")
        guard let path = try? inspector.executablePath(pid: server.pid) else { throw unverifiable }
        guard Self.resolved(path) == Self.resolved(executablePath) else {
            throw LocalSummaryError.unexpectedOllamaExecutable(path)
        }
        guard let signed = try? inspector.isSigned(pid: server.pid, teamIdentifier: Self.ollamaTeamIdentifier) else {
            throw unverifiable
        }
        guard signed else { throw LocalSummaryError.unexpectedOllamaExecutable(path) }
        guard let environment = try? inspector.environment(pid: server.pid) else { throw unverifiable }
        let value = environment[Self.noCloudVariable]?.trimmingCharacters(in: .whitespaces).lowercased()
        guard let value, Self.noCloudValues.contains(value) else { throw LocalSummaryError.ollamaCloudNotDisabled }
        guard (try? inspector.startTime(pid: server.pid)) == server.start else {
            throw LocalSummaryError.ollamaServerChanged(afterResponse: false)
        }
        return server
    }

    /// The listener is still the verified process (same PID and start
    /// time). Call right before sending the chat request
    /// (`afterResponse: false`: do not send) and right after its answer
    /// (`afterResponse: true`: discard it).
    func verifyServerUnchanged(_ expected: OllamaServerIdentity?, baseURL: URL, afterResponse: Bool) throws {
        guard mode == .strict else { return }
        let changed = LocalSummaryError.ollamaServerChanged(afterResponse: afterResponse)
        guard let expected, (try? currentServer(baseURL: baseURL)) == expected else { throw changed }
    }

    /// `POST /api/me` must answer 401: no account signed in, so Ollama has
    /// no credentials to reach its cloud. A 2xx means signed in; anything
    /// else cannot be verified. Both refuse.
    func verifySignedOut(baseURL: URL, transport: Transport) async throws {
        var request = URLRequest(
            url: try Self.endpoint("api/me", baseURL: baseURL), timeoutInterval: Self.metadataTimeout
        )
        request.httpMethod = "POST"
        let response = try await Self.send(
            request, baseURL: baseURL, transport: transport,
            refused: .ollamaServerUnverifiable("/api/me no respondió")
        ).1
        guard let http = response as? HTTPURLResponse else {
            throw LocalSummaryError.ollamaServerUnverifiable("/api/me no respondió")
        }
        switch http.statusCode {
        case 401: return
        case 200..<300: throw LocalSummaryError.ollamaSignedIn
        case 300..<400: throw LocalSummaryError.redirectRefused(http.statusCode)
        default: throw LocalSummaryError.ollamaServerUnverifiable("/api/me respondió \(http.statusCode)")
        }
    }

    /// The path with symlinks resolved (unchanged when it does not exist).
    static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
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

    /// Fields of every real `/api/show` answer for an installed model
    /// besides `details`; at least one must be present.
    static let showContentKeys = ["modelfile", "template", "model_info", "capabilities"]

    /// The minimal `/api/show` schema: no `error` key (Ollama reports
    /// failures as `{"error": …}`, normally with an error status, but a 2xx
    /// must not make it pass), `details` as an object (always present for
    /// an installed model: format, family, parameter size, quantization),
    /// and at least one of `showContentKeys`, which only a model with a
    /// manifest on disk has. Fewer keys are required so that an Ollama
    /// version that drops one of them still works; anything less is not
    /// enough to say what the model is.
    static func isShowResponse(_ object: [String: Any]) -> Bool {
        object["error"] == nil
            && object["details"] is [String: Any]
            && showContentKeys.contains { object[$0] != nil && !(object[$0] is NSNull) }
    }

    /// The `/api/tags` entries, or nil unless there is no `error` key and
    /// `models` is an array of objects each with a string `name` or `model`.
    static func tagsModels(_ object: [String: Any]) -> [[String: Any]]? {
        guard object["error"] == nil, let array = object["models"] as? [Any] else { return nil }
        var models: [[String: Any]] = []
        for element in array {
            guard let entry = element as? [String: Any],
                  entry["name"] is String || entry["model"] is String else { return nil }
            models.append(entry)
        }
        return models
    }

    /// True when `details` has a `parent_*` string (Ollama sets
    /// `parent_model` for a model created or copied from another) that
    /// names a cloud model, as in `x:cloud`.
    static func parentLooksRemote(_ details: Any?) -> Bool {
        guard let details = details as? [String: Any] else { return false }
        return details.contains { key, value in
            key.lowercased().hasPrefix("parent") && (value as? String).map(nameLooksRemote) == true
        }
    }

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
        let (data, response) = try await send(request, baseURL: baseURL, transport: transport, refused: refused)
        guard let http = response as? HTTPURLResponse else { throw refused }
        if (300..<400).contains(http.statusCode) { throw LocalSummaryError.redirectRefused(http.statusCode) }
        guard (200..<300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw refused
        }
        return object
    }

    /// One loopback request; transport errors reported like the chat's.
    private static func send(
        _ request: URLRequest, baseURL: URL, transport: Transport, refused: LocalSummaryError
    ) async throws -> (Data, URLResponse) {
        guard let url = request.url, try OllamaSummaryProvider.numericLoopback(url) == url else {
            throw LocalSummaryError.nonLoopbackHost(request.url?.absoluteString ?? "")
        }
        do {
            return try await transport(request)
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
    }
}
