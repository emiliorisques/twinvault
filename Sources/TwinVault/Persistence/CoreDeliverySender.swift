import Foundation
import Security

// MARK: - Settings (off by default)

/// Non-secret settings of the Core sender, in the app's defaults. The sender does nothing unless
/// `isEnabled` is set explicitly AND the URL, connection, owner address and the key in the
/// Keychain are all present. The key itself is never here (see `CoreIntakeKeychain`).
struct CoreDeliverySettings: Equatable, Sendable {
    var isEnabled = false
    /// Full URL of Core's intake route, e.g. `https://core.example/api/v1/communications/packages`.
    var intakeURL: URL?
    var connectionID: UUID?
    var ownerEmail: String?
    /// Opaque, created once per installation (Core pins it to the connection on the first package).
    var installationID: String?
    /// The owner always tells attendees the meeting is recorded. Only then can the minutes go
    /// (Core refuses a summary with `recording_notice = unknown`). Off until Emilio decides.
    var recordingNoticeAlwaysGiven = false

    enum Key {
        static let enabled = "CoreDelivery.enabled"
        static let intakeURL = "CoreDelivery.intakeURL"
        static let connectionID = "CoreDelivery.connectionID"
        static let ownerEmail = "CoreDelivery.ownerEmail"
        static let installationID = "CoreDelivery.installationID"
        static let recordingNotice = "CoreDelivery.recordingNoticeAlwaysGiven"
    }

    static func load(from defaults: UserDefaults = .standard) -> CoreDeliverySettings {
        CoreDeliverySettings(
            isEnabled: defaults.bool(forKey: Key.enabled),
            intakeURL: defaults.string(forKey: Key.intakeURL).flatMap(URL.init(string:)),
            connectionID: defaults.string(forKey: Key.connectionID).flatMap(UUID.init(uuidString:)),
            ownerEmail: defaults.string(forKey: Key.ownerEmail),
            installationID: defaults.string(forKey: Key.installationID),
            recordingNoticeAlwaysGiven: defaults.bool(forKey: Key.recordingNotice)
        )
    }

    /// The installation id, created and stored the first time it is needed.
    static func installationID(in defaults: UserDefaults = .standard) -> String {
        if let existing = defaults.string(forKey: Key.installationID), Patterns.installation.matches(existing) { return existing }
        let created = "twinvault-" + UUID().uuidString.lowercased()
        defaults.set(created, forKey: Key.installationID)
        return created
    }

    /// Only HTTPS, except a loopback address (the tests' local fake server).
    static func isAcceptable(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": return url.host?.isEmpty == false
        case "http": return ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "")
        default: return false
        }
    }
}

// MARK: - The key, only in the Keychain

protocol CoreIntakeKeyStoring: Sendable {
    func key(for connectionID: UUID) -> String?
}

/// `coos_ci.<key_id>.<secret>`, as Core's `parse_key` accepts it.
enum CoreIntakeKeyFormat {
    static func isValid(_ token: String) -> Bool {
        let parts = token.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard token.count <= 256, parts.count == 3, parts[0] == "coos_ci",
              let id = UUID(uuidString: String(parts[1])), id.uuidString.lowercased() == parts[1],
              parts[2].count >= 40 else { return false }
        return !token.contains(where: { $0.isWhitespace || $0.isNewline })
    }
}

/// Generic password, service `com.twinvault.app.core-intake`, account = the connection id.
/// Emilio stores it once (Keychain Access, or `security add-generic-password` with `-w` and no
/// value so it is asked for, never typed on the command line). TwinVault never writes it to a
/// file, a log or the meeting database.
struct CoreIntakeKeychain: CoreIntakeKeyStoring {
    static let service = "com.twinvault.app.core-intake"

    func key(for connectionID: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: connectionID.uuidString.lowercased(),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let token = String(data: data, encoding: .utf8) else { return nil }
        return token
    }
}

// MARK: - Transport

struct CoreIntakeResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data
}

protocol CoreIntakeTransport: Sendable {
    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> CoreIntakeResponse
}

/// Ephemeral session: no cookies, no cache, no credentials kept by URLSession.
struct URLSessionCoreIntakeTransport: CoreIntakeTransport {
    let session: URLSession

    init(timeout: TimeInterval = 30) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
    }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> CoreIntakeResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var fields: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { fields[name.lowercased()] = value }
        }
        return CoreIntakeResponse(status: http.statusCode, headers: fields, body: data)
    }
}

// MARK: - Receipt

/// Core's receipt (§5): only ids, the state and the digest Core computed. Nothing about attendees.
struct CoreIntakeReceipt: Decodable, Equatable, Sendable {
    let publicationID: UUID
    let conversationID: UUID
    let version: Int
    let state: String
    let manifestSHA256: String
    let receivedAt: String
    let replayed: Bool

    enum CodingKeys: String, CodingKey {
        case publicationID = "publication_id", conversationID = "conversation_id", version, state
        case manifestSHA256 = "manifest_sha256", receivedAt = "received_at", replayed
    }
}

// MARK: - The sender

/// Drains the queue of approved meetings to Core, oldest first.
///
/// - Off unless configured (`CoreDeliverySettings`) and the key is in the Keychain.
/// - Each meeting's package is built once, frozen in its approval and saved BEFORE the first
///   attempt: retries send the same bytes and idempotency key, so Core answers 200 with the same
///   receipt instead of creating a second version (idempotency by digest).
/// - `.sent` only with Core's receipt for this exact digest and meeting.
/// - No answer, timeouts and 5xx: retried with growing waits, then left pending for the next drain.
/// - 4xx about the package: marked `.rejected` with Core's code, never retried.
/// - 401 (key), 404 (intake switched off) and 429 (rate) stop the drain and leave the meeting pending.
struct CoreDeliverySender: Sendable {
    enum StopReason: Equatable, Sendable {
        case finished
        case disabled
        case invalidCredentials
        case intakeUnavailable
        case rateLimited(retryAfter: TimeInterval?)
        case unreachable
        case unexpectedReceipt
        case saveFailed
    }

    struct Report: Equatable, Sendable {
        var sent: [UUID] = []
        var rejected: [UUID: String] = [:]
        var stop: StopReason = .finished
    }

    struct Retry: Sendable {
        var maxAttempts = 5
        var initialDelay: TimeInterval = 2
        var maxDelay: TimeInterval = 60

        func delay(afterAttempt attempt: Int) -> TimeInterval {
            min(maxDelay, initialDelay * pow(2, Double(max(0, attempt - 1))))
        }
    }

    let settings: CoreDeliverySettings
    let keys: any CoreIntakeKeyStoring
    let transport: any CoreIntakeTransport
    var retry = Retry()
    var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    var now: @Sendable () -> Date = { Date() }

    /// Everything needed to send, or nil when the sender must stay off.
    struct Active {
        let url: URL
        let token: String
        let identity: CorePackageIdentity
    }

    var active: Active? {
        guard settings.isEnabled, let url = settings.intakeURL, CoreDeliverySettings.isAcceptable(url),
              let connection = settings.connectionID,
              let owner = settings.ownerEmail?.lowercased(), CoreText.isContractEmail(owner),
              let installation = settings.installationID, Patterns.installation.matches(installation),
              let token = keys.key(for: connection), CoreIntakeKeyFormat.isValid(token) else { return nil }
        return Active(url: url, token: token,
                      identity: CorePackageIdentity(connectionID: connection, installationID: installation, ownerEmail: owner))
    }

    /// - Parameter skipping: meetings that must not be sent now (for example, being deleted).
    ///   `skipping` is read again before each meeting, so one marked mid-drain is left alone.
    func drain(
        _ meetings: [Meeting], skipping: @Sendable () async -> Set<UUID> = { [] },
        save: @Sendable (Meeting) async throws -> Void
    ) async -> Report {
        var report = Report()
        guard let active else { report.stop = .disabled; return report }
        let builder = CoreCommunicationPackageBuilder(identity: active.identity)

        for original in Meeting.awaitingCoreDelivery(meetings) {
            if await skipping().contains(original.id) { continue }
            var meeting = original
            guard var approval = meeting.approval else { continue }

            // 1. Freeze the package (once) and save it before anything leaves the Mac.
            if approval.corePackage == nil {
                do {
                    let package = try builder.build(
                        meeting: meeting, now: now(),
                        recordingNotice: settings.recordingNoticeAlwaysGiven ? .notified : .unknown
                    )
                    approval.corePackage = try package.sealed()
                } catch let error as CorePackageBuildError {
                    approval.coreDelivery = .rejected
                    approval.coreRejection = .init(status: 0, code: error.code, at: now())
                } catch let rejection as CorePackageRejection {
                    approval.coreDelivery = .rejected
                    approval.coreRejection = .init(status: rejection.status, code: rejection.code, at: now())
                } catch {
                    approval.coreDelivery = .rejected
                    approval.coreRejection = .init(status: 0, code: "local_build_failed", at: now())
                }
                meeting.approval = approval
                do { try await save(meeting) } catch { report.stop = .saveFailed; return report }
                if approval.coreDelivery == .rejected {
                    report.rejected[meeting.id] = approval.coreRejection?.code
                    continue
                }
            }
            guard let sealed = approval.corePackage else { continue }

            // 2. TwinVault's copy of Core's checks: never send what Core must refuse.
            do {
                _ = try CorePackageValidator.validate(body: sealed.body, idempotencyHeader: sealed.idempotencyKey)
            } catch {
                let rejection = error as? CorePackageRejection ?? CorePackageRejection(400, "schema_invalid")
                if let stop = await markRejected(&meeting, status: rejection.status, code: rejection.code, save: save, report: &report) {
                    report.stop = stop
                    return report
                }
                continue
            }

            // 3. Send, retrying only what may succeed later.
            let outcome = await send(sealed, to: active)
            switch outcome {
            case let .accepted(receipt):
                guard receipt.manifestSHA256 == sealed.manifestSHA256, receipt.conversationID == meeting.id else {
                    report.stop = .unexpectedReceipt
                    return report
                }
                approval = meeting.approval ?? approval
                approval.coreDelivery = .sent
                approval.sentToCoreAt = now()
                approval.corePublicationID = receipt.publicationID
                approval.coreRejection = nil
                meeting.approval = approval
                do { try await save(meeting) } catch { report.stop = .saveFailed; return report }
                report.sent.append(meeting.id)
            case let .rejected(status, code):
                if let stop = await markRejected(&meeting, status: status, code: code, save: save, report: &report) {
                    report.stop = stop
                    return report
                }
            case let .stop(reason):
                report.stop = reason
                return report
            }
        }
        return report
    }

    private func markRejected(
        _ meeting: inout Meeting, status: Int, code: String,
        save: @Sendable (Meeting) async throws -> Void, report: inout Report
    ) async -> StopReason? {
        meeting.approval?.coreDelivery = .rejected
        meeting.approval?.coreRejection = .init(status: status, code: code, at: now())
        do { try await save(meeting) } catch { return .saveFailed }
        report.rejected[meeting.id] = code
        return nil
    }

    enum Outcome: Equatable {
        case accepted(CoreIntakeReceipt)
        case rejected(status: Int, code: String)
        case stop(StopReason)
    }

    func send(_ sealed: CoreSealedPackage, to active: Active) async -> Outcome {
        let headers = [
            "Authorization": "Bearer " + active.token,
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Idempotency-Key": sealed.idempotencyKey,
        ]
        for attempt in 1...max(1, retry.maxAttempts) {
            let response: CoreIntakeResponse
            do {
                response = try await transport.post(active.url, body: sealed.body, headers: headers)
            } catch is CancellationError {
                return .stop(.unreachable)
            } catch {
                if attempt < retry.maxAttempts, (try? await sleep(retry.delay(afterAttempt: attempt))) != nil { continue }
                return .stop(.unreachable)
            }
            switch response.status {
            case 200, 201:
                guard let receipt = try? JSONDecoder().decode(CoreIntakeReceipt.self, from: response.body) else {
                    return .stop(.unexpectedReceipt)
                }
                return .accepted(receipt)
            case 401:
                return .stop(.invalidCredentials)
            case 404:
                return .stop(.intakeUnavailable)
            case 429:
                return .stop(.rateLimited(retryAfter: response.headers["retry-after"].flatMap(TimeInterval.init)))
            case 408, 500...599:
                if attempt < retry.maxAttempts, (try? await sleep(retry.delay(afterAttempt: attempt))) != nil { continue }
                return .stop(.unreachable)
            case 400...499:
                return .rejected(status: response.status, code: Self.code(in: response.body) ?? "http_\(response.status)")
            default:
                return .stop(.unexpectedReceipt)
            }
        }
        return .stop(.unreachable)
    }

    /// Core's `code`, only if it looks like one (never echo arbitrary text from the network).
    static func code(in body: Data) -> String? {
        struct Problem: Decodable { let code: String? }
        guard let code = (try? JSONDecoder().decode(Problem.self, from: body))?.code,
              Patterns.snakeCode.matches(code) else { return nil }
        return code
    }
}
