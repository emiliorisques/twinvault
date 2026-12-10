import Foundation

/// What a local model needs to write a meeting summary.
struct MeetingSummaryRequest: Sendable, Equatable {
    let title: String
    let date: Date
    let attendeeNames: [String]
    /// `MeetingSummaryTranscriptBuilder.transcript(for:)`.
    let transcript: String
}

/// The model's raw answer (parsed and validated by the domain, see
/// `MeetingSummaryResponseParser` and `MeetingSummaryDraft.make`).
struct MeetingSummaryProviderResult: Sendable, Equatable {
    let rawResponse: String
    let generatedBy: MeetingSummaryGenerator
}

/// A model that runs on this Mac and writes the summary draft. Nothing it
/// receives may leave the Mac.
protocol LocalSummaryProvider: Sendable {
    /// Shown in the UI, for example «qwen3.6:35b-a3b (Ollama)».
    var displayName: String { get }
    func generateSummary(_ request: MeetingSummaryRequest) async throws -> MeetingSummaryProviderResult
}

enum LocalSummaryError: Error, Equatable, LocalizedError {
    case nonLoopbackHost(String)
    case unreachable(String)
    case timedOut(seconds: Int)
    case httpStatus(Int, String?)
    /// The local service answered with a redirect. It is never followed, so
    /// the transcript is not sent anywhere else.
    case redirectRefused(Int)
    case malformedResponse
    case emptyTranscript
    /// The model is a cloud model, an alias of one, or has no weights on
    /// this Mac (see `LocalOllamaModelGuard`). Nothing was sent to chat.
    case modelNotLocal(String)
    /// The chat answer named another model or carried remote fields; its
    /// text was discarded.
    case responseNotFromLocalModel(String)
    /// An Ollama endpoint outside `LocalOllamaModelGuard.allowedEndpoints`.
    case endpointNotAllowed(String)
    /// The Ollama process was not started with `OLLAMA_NO_CLOUD=1`.
    case ollamaCloudNotDisabled
    /// The process on the Ollama port is not the expected signed binary.
    case unexpectedOllamaExecutable(String)
    /// `/api/me` says an Ollama account is signed in.
    case ollamaSignedIn
    /// The Ollama process could not be identified or checked.
    case ollamaServerUnverifiable(String)
    /// The process on the Ollama port changed during the checks (nothing
    /// sent) or while answering (answer discarded).
    case ollamaServerChanged(afterResponse: Bool)

    var errorDescription: String? {
        switch self {
        case let .nonLoopbackHost(host):
            "El resumen solo se genera con un modelo de este Mac; «\(host)» no es una dirección local."
        case let .unreachable(endpoint):
            "No se pudo conectar con el modelo local (\(endpoint)). Comprueba que Ollama está abierto en este Mac."
        case let .timedOut(seconds):
            "El modelo local no respondió en \(Self.duration(seconds)). Vuelve a intentarlo con «Generar resumen» cuando el Mac esté menos ocupado."
        case let .httpStatus(code, message):
            "El modelo local respondió con un error (\(code))" + (message.map { ": \($0)" } ?? ".")
        case let .redirectRefused(code):
            "El modelo local intentó redirigir la petición a otra dirección (\(code)); no se ha seguido y la transcripción no ha salido de este Mac."
        case .malformedResponse:
            "El modelo local devolvió una respuesta que no se pudo leer."
        case .emptyTranscript:
            "La reunión no tiene transcripción que resumir."
        case let .modelNotLocal(model):
            "El modelo «\(model)» no se ejecuta en este Mac (modelo en la nube o sin archivos locales); el resumen no se ha generado y nada ha salido del Mac."
        case let .responseNotFromLocalModel(model):
            "La respuesta no procede del modelo local «\(model)» (otro modelo o ejecución remota); se ha descartado y el resumen no se ha generado."
        case .ollamaCloudNotDisabled:
            "El Ollama de este Mac no tiene la nube desactivada (falta OLLAMA_NO_CLOUD=1); el resumen no se ha generado y nada ha salido del Mac."
        case let .unexpectedOllamaExecutable(path):
            "El programa que atiende en el puerto de Ollama («\(path)») no es el Ollama esperado de este Mac; el resumen no se ha generado y nada ha salido del Mac."
        case .ollamaSignedIn:
            "El Ollama de este Mac tiene una cuenta iniciada (podría usar la nube); cierra la sesión con «ollama signout». El resumen no se ha generado y nada ha salido del Mac."
        case let .ollamaServerUnverifiable(reason):
            "No se pudo comprobar el Ollama de este Mac (\(reason)); el resumen no se ha generado y nada ha salido del Mac."
        case .ollamaServerChanged(afterResponse: false):
            "El proceso de Ollama cambió durante la comprobación; no se ha enviado la transcripción y el resumen no se ha generado."
        case .ollamaServerChanged(afterResponse: true):
            "El proceso de Ollama cambió mientras respondía; la respuesta se ha descartado y el resumen no se ha generado."
        case let .endpointNotAllowed(path):
            "TwinVault no usa la función «\(path)» de Ollama; no se ha enviado nada."
        }
    }

    private static func duration(_ seconds: Int) -> String {
        seconds >= 120 ? "\(seconds / 60) minutos" : "\(seconds) segundos"
    }
}

/// Refuses every HTTP redirect: a local service answering 3xx can never
/// make the request (transcript included) be sent again to another host.
final class RedirectRefusingSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// The only URLSession that talks to the local model: ephemeral, no
/// redirects, no proxies, no cookies, no cache.
enum LoopbackURLSession {
    /// `base` lets tests install a `URLProtocol`; the app uses `.ephemeral`.
    static func configuration(base: URLSessionConfiguration = .ephemeral) -> URLSessionConfiguration {
        let configuration = base
        configuration.connectionProxyDictionary = [:]
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return configuration
    }

    static func make(base: URLSessionConfiguration = .ephemeral) -> URLSession {
        URLSession(
            configuration: configuration(base: base),
            delegate: RedirectRefusingSessionDelegate(),
            delegateQueue: nil
        )
    }
}

/// What `/api/chat` answered, after `LocalOllamaModelGuard` checked it.
struct OllamaChatReply: Sendable, Equatable {
    let content: String
    /// The model that answered; always the requested one.
    let model: String
}

/// Ollama on this Mac (`POST /api/chat`). Only loopback hosts are accepted,
/// and the request always goes to a numeric loopback address (`127.0.0.1`
/// or `::1`; `localhost` is rewritten to `127.0.0.1`), through a session
/// that never follows redirects or uses a proxy. Every chat request goes
/// through `guardedChat(body:)`, which runs `LocalOllamaModelGuard` before
/// and after it, so a cloud model never receives the transcript either.
struct OllamaSummaryProvider: LocalSummaryProvider {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let defaultBaseURL = URL(string: "http://127.0.0.1:11434")!
    static let defaultModel = "qwen3.6:35b-a3b"
    /// UserDefaults key for the model name.
    static let modelDefaultsKey = "summaryModelName"
    /// UserDefaults key for the Ollama address (must be loopback).
    static let baseURLDefaultsKey = "summaryOllamaURL"
    /// UserDefaults key for the Ollama binary that must serve the port
    /// (default `LocalOllamaModelGuard.defaultExecutablePath`).
    static let executablePathDefaultsKey = "summaryOllamaExecutablePath"

    let baseURL: URL
    let model: String
    let timeout: TimeInterval
    /// `.strict` whenever the real loopback session is used.
    let modelGuard: LocalOllamaModelGuard
    private let transport: Transport

    var displayName: String { "\(model) (Ollama)" }

    init(
        baseURL: URL = OllamaSummaryProvider.defaultBaseURL,
        model: String = OllamaSummaryProvider.defaultModel,
        timeout: TimeInterval = 600,
        transport: Transport? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil,
        modelGuard: LocalOllamaModelGuard? = nil,
        ollamaExecutablePath: String? = nil
    ) throws {
        self.baseURL = try Self.numericLoopback(baseURL)
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmed.isEmpty ? Self.defaultModel : trimmed
        self.timeout = max(1, timeout)
        // The checks can only be skipped for an injected test transport or
        // session configuration, and only when not asked for explicitly;
        // the app's real session is always strict and inspects the real
        // processes of this Mac.
        if transport == nil, sessionConfiguration == nil {
            self.modelGuard = LocalOllamaModelGuard(
                mode: .strict,
                inspector: DarwinOllamaServerInspector(),
                executablePath: ollamaExecutablePath ?? LocalOllamaModelGuard.defaultExecutablePath
            )
        } else {
            self.modelGuard = modelGuard ?? LocalOllamaModelGuard(mode: .skippedForInjectedTestTransport)
        }
        if let transport {
            self.transport = transport
        } else {
            let session = LoopbackURLSession.make(base: sessionConfiguration ?? .ephemeral)
            self.transport = { request in try await session.data(for: request) }
        }
    }

    /// The provider configured in UserDefaults (model name and, optionally,
    /// a loopback address), or nil when the address is not local.
    static func fromUserDefaults(_ defaults: UserDefaults = .standard) -> OllamaSummaryProvider? {
        let model = defaults.string(forKey: modelDefaultsKey) ?? defaultModel
        let url = defaults.string(forKey: baseURLDefaultsKey).flatMap(URL.init(string:)) ?? defaultBaseURL
        let executable = defaults.string(forKey: executablePathDefaultsKey)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
        return try? OllamaSummaryProvider(baseURL: url, model: model, ollamaExecutablePath: executable)
    }

    /// Plain HTTP to `127.0.0.1` or `::1` only. `localhost` is accepted as
    /// a name for `127.0.0.1` and must be rewritten by `numericLoopback`
    /// before sending.
    static func requireLoopback(_ url: URL) throws {
        _ = try numericLoopback(url)
    }

    /// The same URL with its host as a numeric loopback address
    /// (`localhost` becomes `127.0.0.1`), so name resolution can never send
    /// it elsewhere. Anything else is refused.
    static func numericLoopback(_ url: URL) throws -> URL {
        let host = (url.host(percentEncoded: false) ?? "").lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let refused = LocalSummaryError.nonLoopbackHost(host.isEmpty ? url.absoluteString : host)
        guard url.scheme?.lowercased() == "http", url.user == nil, url.password == nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw refused
        }
        switch host {
        case "127.0.0.1", "::1":
            return url
        case "localhost":
            components.host = "127.0.0.1"
            guard let rewritten = components.url else { throw refused }
            return rewritten
        default:
            throw refused
        }
    }

    /// Context window for the transcript plus prompt and answer: about one
    /// token per three characters, rounded up to 4096, between 8192 and 131072.
    static func contextLength(forPromptCharacters characters: Int) -> Int {
        let tokens = characters / 3 + 6_144
        let rounded = ((tokens + 4_095) / 4_096) * 4_096
        return min(131_072, max(8_192, rounded))
    }

    func chatRequest(for request: MeetingSummaryRequest) throws -> URLRequest {
        try chatURLRequest(body: chatBody(for: request))
    }

    /// The summary's chat body, without `model` and `stream` (set by
    /// `chatURLRequest(body:)`).
    func chatBody(for request: MeetingSummaryRequest) -> [String: Any] {
        let user = MeetingSummaryPrompt.user(
            title: request.title, date: request.date,
            attendeeNames: request.attendeeNames, transcript: request.transcript
        )
        let commitment: [String: Any] = [
            "type": "object",
            "properties": [
                "owner": ["type": "string"], "what": ["type": "string"], "due": ["type": "string"],
                "quote": ["type": "string"], "quoteStart": ["type": "string"]
            ],
            "required": ["owner", "what", "quote", "quoteStart"]
        ]
        return [
            "think": false,
            "messages": [
                ["role": "system", "content": MeetingSummaryPrompt.system],
                ["role": "user", "content": user]
            ],
            "format": [
                "type": "object",
                "properties": [
                    "minutes": ["type": "string"],
                    "coreSummary": ["type": "string"],
                    "commitments": ["type": "array", "items": commitment]
                ],
                "required": ["minutes", "coreSummary", "commitments"]
            ],
            "options": [
                "temperature": 0.2,
                "num_ctx": Self.contextLength(forPromptCharacters: user.count + MeetingSummaryPrompt.system.count)
            ]
        ]
    }

    /// `POST /api/chat` with `body`, always for this provider's `model` and
    /// never streaming (any `model` or `stream` in `body` is replaced).
    func chatURLRequest(body: [String: Any]) throws -> URLRequest {
        let endpoint = try LocalOllamaModelGuard.endpoint("api/chat", baseURL: baseURL)
        var body = body
        body["model"] = model
        body["stream"] = false
        var urlRequest = URLRequest(url: endpoint, timeoutInterval: timeout)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return urlRequest
    }

    func generateSummary(_ request: MeetingSummaryRequest) async throws -> MeetingSummaryProviderResult {
        guard !request.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocalSummaryError.emptyTranscript
        }
        let reply = try await guardedChat(body: chatBody(for: request))
        return MeetingSummaryProviderResult(
            rawResponse: reply.content,
            generatedBy: MeetingSummaryGenerator(
                provider: "ollama",
                model: reply.model,
                version: MeetingSummaryDraft.extractorVersion
            )
        )
    }

    /// The only way to call `/api/chat`: verifies with Ollama's metadata,
    /// on every call, that `model` runs on this Mac; sends `body` (see
    /// `chatURLRequest(body:)`) through the loopback-only transport; and
    /// discards the answer unless it came from that same local model. Any
    /// other feature that needs the local model (for example translating an
    /// approved summary) must call this method.
    func guardedChat(body: [String: Any]) async throws -> OllamaChatReply {
        let urlRequest = try chatURLRequest(body: body)
        let server = try await modelGuard.verifyBeforeChat(model: model, baseURL: baseURL, transport: transport)
        // Checked again right before sending.
        guard let url = urlRequest.url, try Self.numericLoopback(url) == url else {
            throw LocalSummaryError.nonLoopbackHost(urlRequest.url?.absoluteString ?? "")
        }
        // The listener must still be the verified process (same PID and
        // start time) or nothing is sent. Residual race: if Ollama restarts
        // between this check and the moment URLSession opens the TCP
        // connection, and the new process lacks OLLAMA_NO_CLOUD=1 and is
        // signed in, it could receive the request. That window is
        // microseconds to a few milliseconds; the check after the answer
        // then discards the text and reports it, but cannot undo the send.
        // Keeping OLLAMA_NO_CLOUD=1 in how Ollama is always started (the
        // LaunchAgent) closes it in practice.
        try modelGuard.verifyServerUnchanged(server, baseURL: baseURL, afterResponse: false)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(urlRequest)
            try modelGuard.verifyServerUnchanged(server, baseURL: baseURL, afterResponse: true)
        } catch let error as URLError {
            switch error.code {
            case .timedOut: throw LocalSummaryError.timedOut(seconds: Int(timeout))
            case .cancelled: throw CancellationError()
            default: throw LocalSummaryError.unreachable(baseURL.absoluteString)
            }
        }
        if let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode) {
            throw LocalSummaryError.redirectRefused(http.statusCode)
        }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw LocalSummaryError.httpStatus(http.statusCode, object?["error"] as? String)
        }
        guard let object, let message = object["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw LocalSummaryError.malformedResponse
        }
        try modelGuard.verifyChatResponse(object, requestedModel: model)
        return OllamaChatReply(content: content, model: (object["model"] as? String) ?? model)
    }
}

// MARK: - Translating an approved summary («Compartir resumen»)

extension OllamaSummaryProvider: LocalSummaryTranslator {
    /// The translation's chat body, without `model` and `stream` (set by
    /// `guardedChat`). Only the approved summary text, never the transcript.
    func translationBody(for request: SummaryTranslationRequest) -> [String: Any] {
        let user = SummaryTranslationPrompt.user(for: request)
        return [
            "think": false,
            "messages": [
                ["role": "system", "content": SummaryTranslationPrompt.system],
                ["role": "user", "content": user]
            ],
            "format": [
                "type": "object",
                "properties": [
                    "coreSummary": ["type": "string"],
                    "minutes": ["type": "string"],
                    "commitments": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "id": ["type": "string"], "what": ["type": "string"], "due": ["type": "string"]
                            ],
                            "required": ["id", "what"]
                        ]
                    ]
                ],
                "required": ["coreSummary", "minutes", "commitments"]
            ],
            "options": [
                "temperature": 0.1,
                "num_ctx": Self.contextLength(forPromptCharacters: user.count + SummaryTranslationPrompt.system.count)
            ]
        ]
    }

    /// Same model and the same single guarded path as the summary
    /// (`guardedChat`): metadata checked before, answer checked after.
    func translateSummary(_ request: SummaryTranslationRequest) async throws -> SummaryTranslationResult {
        let reply = try await guardedChat(body: translationBody(for: request))
        return SummaryTranslationResult(
            rawResponse: reply.content,
            generatedBy: MeetingSummaryGenerator(
                provider: "ollama", model: reply.model, version: SummaryTranslationPrompt.version
            )
        )
    }
}
