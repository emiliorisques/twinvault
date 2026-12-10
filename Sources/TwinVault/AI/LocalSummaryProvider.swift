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
    case malformedResponse
    case emptyTranscript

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
        case .malformedResponse:
            "El modelo local devolvió una respuesta que no se pudo leer."
        case .emptyTranscript:
            "La reunión no tiene transcripción que resumir."
        }
    }

    private static func duration(_ seconds: Int) -> String {
        seconds >= 120 ? "\(seconds / 60) minutos" : "\(seconds) segundos"
    }
}

/// Ollama on this Mac (`POST /api/chat`). Only loopback hosts are accepted:
/// the transcript never leaves the Mac.
struct OllamaSummaryProvider: LocalSummaryProvider {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let defaultBaseURL = URL(string: "http://127.0.0.1:11434")!
    static let defaultModel = "qwen3.6:35b-a3b"
    /// UserDefaults key for the model name.
    static let modelDefaultsKey = "summaryModelName"
    /// UserDefaults key for the Ollama address (must be loopback).
    static let baseURLDefaultsKey = "summaryOllamaURL"

    let baseURL: URL
    let model: String
    let timeout: TimeInterval
    private let transport: Transport

    var displayName: String { "\(model) (Ollama)" }

    init(
        baseURL: URL = OllamaSummaryProvider.defaultBaseURL,
        model: String = OllamaSummaryProvider.defaultModel,
        timeout: TimeInterval = 600,
        transport: Transport? = nil
    ) throws {
        try Self.requireLoopback(baseURL)
        self.baseURL = baseURL
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmed.isEmpty ? Self.defaultModel : trimmed
        self.timeout = max(1, timeout)
        self.transport = transport ?? { request in try await URLSession.shared.data(for: request) }
    }

    /// The provider configured in UserDefaults (model name and, optionally,
    /// a loopback address), or nil when the address is not local.
    static func fromUserDefaults(_ defaults: UserDefaults = .standard) -> OllamaSummaryProvider? {
        let model = defaults.string(forKey: modelDefaultsKey) ?? defaultModel
        let url = defaults.string(forKey: baseURLDefaultsKey).flatMap(URL.init(string:)) ?? defaultBaseURL
        return try? OllamaSummaryProvider(baseURL: url, model: model)
    }

    /// Plain HTTP to localhost, 127.0.0.0/8 or ::1 only.
    static func requireLoopback(_ url: URL) throws {
        let host = (url.host(percentEncoded: false) ?? "").lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let isLoopback = host == "localhost" || host == "::1"
            || (host.hasPrefix("127.") && host.split(separator: ".").count == 4
                && host.split(separator: ".").allSatisfy { UInt8($0) != nil })
        guard url.scheme?.lowercased() == "http", isLoopback, url.user == nil else {
            throw LocalSummaryError.nonLoopbackHost(host.isEmpty ? url.absoluteString : host)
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
        let endpoint = baseURL.appending(path: "api/chat")
        try Self.requireLoopback(endpoint)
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
        let body: [String: Any] = [
            "model": model,
            "stream": false,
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
        let urlRequest = try chatRequest(for: request)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(urlRequest)
        } catch let error as URLError {
            switch error.code {
            case .timedOut: throw LocalSummaryError.timedOut(seconds: Int(timeout))
            case .cancelled: throw CancellationError()
            default: throw LocalSummaryError.unreachable(baseURL.absoluteString)
            }
        }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw LocalSummaryError.httpStatus(http.statusCode, object?["error"] as? String)
        }
        guard let message = object?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw LocalSummaryError.malformedResponse
        }
        return MeetingSummaryProviderResult(
            rawResponse: content,
            generatedBy: MeetingSummaryGenerator(
                provider: "ollama",
                model: (object?["model"] as? String) ?? model,
                version: MeetingSummaryDraft.extractorVersion
            )
        )
    }
}
