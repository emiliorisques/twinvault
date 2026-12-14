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
    /// Set when the owner switches sending on: meetings approved before that moment wait until
    /// they ask for them too, so switching it on never sends a backlog by surprise.
    var sendsApprovedSince: Date?
    // No global «recording notice always given» setting (decided 11 Dec 2026): the owner confirms
    // the notice per approval, with the checkbox that starts unticked (`MeetingApproval.recordingNotified`).

    enum Key {
        // Its own name: a TwinVault from before the choice must never read it and send what was kept here.
        static let enabled = "CoreDelivery.sendsChosenSummaries"
        static let intakeURL = "CoreDelivery.intakeURL"
        static let connectionID = "CoreDelivery.connectionID"
        static let ownerEmail = "CoreDelivery.ownerEmail"
        static let installationID = "CoreDelivery.installationID"
        static let sendsApprovedSince = "CoreDelivery.sendsApprovedSince"
    }

    static func load(from defaults: UserDefaults = .standard) -> CoreDeliverySettings {
        CoreDeliverySettings(
            isEnabled: defaults.bool(forKey: Key.enabled),
            intakeURL: defaults.string(forKey: Key.intakeURL).flatMap(URL.init(string:)),
            connectionID: defaults.string(forKey: Key.connectionID).flatMap(UUID.init(uuidString:)),
            ownerEmail: defaults.string(forKey: Key.ownerEmail),
            installationID: defaults.string(forKey: Key.installationID),
            sendsApprovedSince: defaults.object(forKey: Key.sendsApprovedSince) as? Date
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
/// The owner pastes it once in TwinVault's «Company OS» page, which saves it here
/// (`CoreConnectionStore.swift`). TwinVault never writes it to a file, a log or the meeting database.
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

/// Refuses every redirection: the body (title, attendees, e-mails, minutes) must never be sent
/// anywhere but the configured route, and neither must the key.
final class CoreIntakeNoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// Ephemeral session: no cookies, no cache, no credentials kept by URLSession, no redirections.
struct URLSessionCoreIntakeTransport: CoreIntakeTransport {
    let session: URLSession
    private let noRedirects = CoreIntakeNoRedirects()

    init(timeout: TimeInterval = 30) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: noRedirects, delegateQueue: nil)
    }

    func post(_ url: URL, body: Data, headers: [String: String]) async throws -> CoreIntakeResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request, delegate: noRedirects)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        // Belt and braces: the answer must come from exactly the configured URL.
        guard http.url == url else { throw URLError(.redirectToNonExistentLocation) }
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

// MARK: - Where delivery state is kept

/// The stored meetings, as the sender sees them. Only the delivery fields of an approval are ever
/// written, and only while the stored approval is still the one the sender works on and the
/// meeting's content still matches it, so an edit made while waiting for Core is never lost.
protocol CoreDeliveryStore: Sendable {
    /// The meeting as stored now; nil if it is gone or must not be touched (being deleted).
    func current(_ id: UUID) async -> Meeting?
    /// Applies `change` to the stored approval if it is still `.approved` with identity
    /// `expected`; `change` may refuse by returning false. Returns whether it was saved.
    func updateDelivery(
        _ id: UUID, expected: MeetingApproval.CoreIdentity, _ change: @Sendable (inout MeetingApproval) -> Bool
    ) async throws -> Bool
}

extension MeetingApproval {
    /// What identifies one approval: a new «Dar por buena» or a content change gives another.
    struct CoreIdentity: Equatable, Sendable {
        let approvedAt: Date
        let contentFingerprint: String
        let payloadFingerprint: String?
    }

    var coreIdentity: CoreIdentity {
        CoreIdentity(approvedAt: approvedAt, contentFingerprint: contentFingerprint, payloadFingerprint: payloadFingerprint)
    }

    /// This approval with the delivery fields of `stored` when both are the same approval. A save
    /// from the interface made with an older copy must not undo what the sender recorded.
    func keepingCoreDelivery(of stored: MeetingApproval?) -> MeetingApproval {
        guard let stored, stored.coreIdentity == coreIdentity else { return self }
        var merged = self
        merged.coreDelivery = stored.coreDelivery
        merged.sentToCoreAt = stored.sentToCoreAt
        merged.corePackage = stored.corePackage
        merged.mayBeInCore = stored.mayBeInCore
        merged.corePublicationID = stored.corePublicationID
        merged.supersedesCorePublicationID = stored.supersedesCorePublicationID
        merged.coreRejection = stored.coreRejection
        return merged
    }
}

extension Meeting {
    /// The approval, if it is current (`.approved`) and has `identity`.
    func currentApproval(_ identity: MeetingApproval.CoreIdentity) -> MeetingApproval? {
        guard case let .approved(approval) = approvalState, approval.coreIdentity == identity else { return nil }
        return approval
    }
}

/// Which meetings the sender must leave alone right now, derived from the two-phase deletion
/// model (`AppModel.deleteMeeting`, `PendingFileCleanup`):
/// - a deletion in flight (`deletingMeetingIDs`), a meeting deleted in this run
///   (`deletedMeetingIDs`) or with cancelled work still winding down (`lingeringWorkMeetingIDs`);
/// - any durable deletion plan for the meeting, whatever its state: `prepared` (the deletion
///   started and may still be running, or the app quit halfway and recovery has not decided yet),
///   `committed` (it left the database; a stored meeting with that id is a re-import awaiting
///   recovery) or `held` (files the owner must review);
/// - an unreadable cleanup record: which plans exist is unknown, so nothing is sent at all.
/// Nothing is sent, read or written for a held meeting; it stays pending for a later drain.
struct CoreDeliveryHold: Equatable, Sendable {
    var meetingIDs: Set<UUID> = []
    /// The cleanup record cannot be read: every meeting is held.
    var all = false

    func blocks(_ id: UUID) -> Bool { all || meetingIDs.contains(id) }

    static func derive(inMemory: Set<UUID>, cleanup: PendingFileCleanup.RecordState) -> CoreDeliveryHold {
        switch cleanup {
        case .missing: CoreDeliveryHold(meetingIDs: inMemory)
        case let .record(record): CoreDeliveryHold(meetingIDs: inMemory.union(record.plans.map(\.meetingID)))
        case .unreadable: CoreDeliveryHold(meetingIDs: inMemory, all: true)
        }
    }
}

/// A lasting hold, explained on the meeting page (the owner has to review the cleanup).
enum CoreDeliveryHoldReason: Equatable, Sendable {
    case pendingCleanup
    case unreadableCleanupRecord
    /// Approved before the owner switched sending on (`CoreDeliverySettings.sendsApprovedSince`).
    case approvedBeforeSwitchOn
}

/// The app's store: the repository's atomic update, never for a meeting being deleted (a row
/// already deleted is never recreated either).
struct RepositoryCoreDeliveryStore: CoreDeliveryStore {
    let repository: any MeetingRepository
    let isBlocked: @Sendable (UUID) async -> Bool
    /// The durable part of the hold (deletion plans, unreadable record), checked again INSIDE the
    /// write transaction, next to the row's existence: a deletion writes its plan before it
    /// touches the database, so a receipt either lands before the plan exists (and the deletion
    /// then removes the row with it) or is refused. A row already deleted is `meetingNotFound`.
    var durableHold: @Sendable (UUID) -> Bool = { _ in false }

    func current(_ id: UUID) async -> Meeting? {
        guard !(await isBlocked(id)), !durableHold(id) else { return nil }
        return try? await repository.meeting(id: id)
    }

    func updateDelivery(
        _ id: UUID, expected: MeetingApproval.CoreIdentity, _ change: @Sendable (inout MeetingApproval) -> Bool
    ) async throws -> Bool {
        guard !(await isBlocked(id)) else { return false }
        let durableHold = durableHold
        do {
            // Refusing throws, so the transaction saves nothing.
            _ = try await repository.updateMeeting(id: id) { meeting in
                guard !durableHold(id) else { throw CoreDeliveryUnchanged() }
                guard var approval = meeting.currentApproval(expected), change(&approval) else {
                    throw CoreDeliveryUnchanged()
                }
                meeting.approval = approval
            }
            return true
        } catch is CoreDeliveryUnchanged {
            return false
        } catch MeetingRepositoryError.meetingNotFound {
            return false
        }
    }
}

/// Thrown inside `updateMeeting` to leave the stored meeting as it is.
struct CoreDeliveryUnchanged: Error {}

// MARK: - The sender

/// Drains the queue of approved meetings to Core, oldest first.
///
/// - Off unless configured (`CoreDeliverySettings`) and the key is in the Keychain.
/// - Each meeting is read again from the store before anything is built or recorded; only the
///   delivery fields of its approval are written, and only if the approval is still the same.
/// - The package is built once, frozen in the approval and saved BEFORE the first attempt: retries
///   send the same bytes and idempotency key, so Core answers 200 with the same receipt instead of
///   creating a second version (idempotency by digest).
/// - `.sent` only with Core's receipt for this digest and meeting in state `current`; `withdrawn`
///   or `superseded` need the owner (`.reconcile`).
/// - Core's answer is classified by its code (`CoreIntakeAnswer`): content refused → `.rejected`;
///   key, installation or configuration → stop, still pending; head or state conflicts →
///   `.reconcile` (the owner can send again); TwinVault's own defect → stop, still pending, with
///   the reason shown; no answer, timeout and 5xx → retried with growing waits.
/// - Redirections are refused: nothing is sent anywhere but the configured route.
struct CoreDeliverySender: Sendable {
    enum StopReason: Equatable, Sendable {
        case finished
        case disabled
        case invalidCredentials
        case configuration(code: String)
        /// Core kept answering that its state changed or it was busy: the same package goes later.
        case retryLater(code: String)
        case clientDefect(code: String)
        case intakeUnavailable
        case rateLimited(retryAfter: TimeInterval?)
        case unreachable
        case redirected
        case unexpectedReceipt
        case saveFailed
    }

    struct Report: Equatable, Sendable {
        var sent: [UUID] = []
        var rejected: [UUID: String] = [:]
        var reconcile: [UUID: String] = [:]
        /// Changed or re-approved while it was being sent: left to the new approval.
        var changedMeanwhile: [UUID] = []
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
    /// Cloudflare's pass, when the route needs one; without it the headers are simply not sent.
    var passes: (any CoreAccessPassStoring)?
    var retry = Retry()
    var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    var now: @Sendable () -> Date = { Date() }

    /// Everything needed to send, or nil when the sender must stay off.
    struct Active {
        let url: URL
        let token: String
        var pass: CoreAccessPass?
        let identity: CorePackageIdentity

        /// Credentials of every request: Core's key and, if there is one, Cloudflare's pass.
        var credentialHeaders: [String: String] {
            var headers = ["Authorization": "Bearer " + token]
            if let pass {
                headers["CF-Access-Client-Id"] = pass.clientID
                headers["CF-Access-Client-Secret"] = pass.clientSecret
            }
            return headers
        }
    }

    var active: Active? {
        guard settings.isEnabled, let url = settings.intakeURL, CoreDeliverySettings.isAcceptable(url),
              let connection = settings.connectionID,
              let owner = settings.ownerEmail?.lowercased(), CoreText.isContractEmail(owner),
              let installation = settings.installationID, Patterns.installation.matches(installation),
              let token = keys.key(for: connection), CoreIntakeKeyFormat.isValid(token) else { return nil }
        return Active(url: url, token: token, pass: passes?.pass(for: connection).flatMap { $0.isValid ? $0 : nil },
                      identity: CorePackageIdentity(connectionID: connection, installationID: installation, ownerEmail: owner))
    }

    /// - Parameters:
    ///   - meetings: where the queue comes from (order and candidates); every meeting is read again
    ///     from `store` before it is used.
    ///   - skipping: meetings that must not be sent now (`CoreDeliveryHold`), read before each one,
    ///     again right before the send and before every retry.
    func drain(
        _ meetings: [Meeting], store: any CoreDeliveryStore, skipping: @Sendable () async -> Set<UUID> = { [] }
    ) async -> Report {
        var report = Report()
        guard let active else { report.stop = .disabled; return report }
        let builder = CoreCommunicationPackageBuilder(identity: active.identity)

        var queue = Meeting.awaitingCoreDelivery(meetings)[...]
        var rebuilt: Set<UUID> = []
        while let candidate = queue.popFirst() {
            if await skipping().contains(candidate.id) { continue }
            guard let meeting = await store.current(candidate.id),
                  case let .approved(approval) = meeting.approvalState, approval.coreDelivery == .pending,
                  approval.coreChoice != .keepLocal else { continue }
            if let since = settings.sendsApprovedSince, approval.approvedAt < since { continue }
            let identity = approval.coreIdentity

            // 1. Freeze the package (once) and save it before anything leaves the Mac.
            let sealed: CoreSealedPackage
            if let frozen = approval.corePackage {
                sealed = frozen
            } else {
                let built: Result<CoreSealedPackage, CorePackageProblem>
                do {
                    built = .success(try builder.build(meeting: meeting, now: now()).sealed())
                } catch let error as CorePackageBuildError {
                    built = .failure(.init(status: 0, code: error.code))
                } catch let issue as CoreSummaryOnly.Issue {
                    built = .failure(.init(status: 0, code: issue.code))
                } catch let rejection as CorePackageRejection {
                    built = .failure(.init(status: rejection.status, code: rejection.code))
                } catch {
                    built = .failure(.init(status: 0, code: "local_build_failed"))
                }
                switch built {
                case let .success(package):
                    sealed = package
                    let saved: Bool
                    do {
                        saved = try await store.updateDelivery(meeting.id, expected: identity) {
                            guard $0.coreDelivery == .pending, $0.corePackage == nil else { return false }
                            $0.corePackage = package
                            return true
                        }
                    } catch { report.stop = .saveFailed; return report }
                    guard saved else { report.changedMeanwhile.append(meeting.id); continue }
                case let .failure(problem):
                    guard await record(.rejected, problem, meeting.id, identity, store: store, report: &report) else { return report }
                    continue
                }
            }

            // 2. TwinVault's copy of Core's checks: never send what Core must refuse.
            do {
                _ = try CorePackageValidator.validate(body: sealed.body, idempotencyHeader: sealed.idempotencyKey)
            } catch {
                let rejection = error as? CorePackageRejection ?? CorePackageRejection(400, "schema_invalid")
                guard await record(.rejected, .init(status: rejection.status, code: rejection.code), meeting.id, identity,
                                   store: store, report: &report) else { return report }
                continue
            }

            // 3. The meeting may have changed since it was read: check again right before anything
            //    leaves the Mac, and before every retry (the waits add up to minutes). A meeting
            //    gone or held is left as it is; one whose approval is no longer current, or whose
            //    delivery or package changed, is left to the new approval.
            let id = meeting.id
            let check: @Sendable () async -> SendCheck = {
                if await skipping().contains(id) { return .withheld }
                guard let latest = await store.current(id) else { return .withheld }
                guard let still = latest.currentApproval(identity), still.coreDelivery == .pending,
                      still.corePackage == sealed else { return .changed }
                return .sendable
            }

            // 4. Send, retrying only what may succeed later.
            switch await send(sealed, to: active, check: check) {
            case .withheld:
                // Deleted or held: nothing (more) leaves the Mac for it.
                continue
            case .changed:
                report.changedMeanwhile.append(meeting.id)
                continue
            case let .accepted(receipt):
                guard receipt.manifestSHA256 == sealed.manifestSHA256, receipt.conversationID == meeting.id else {
                    report.stop = .unexpectedReceipt
                    return report
                }
                guard receipt.state == "current" else {
                    // Core holds this package but it was withdrawn or replaced there: the owner decides.
                    guard ["withdrawn", "superseded"].contains(receipt.state) else {
                        report.stop = .unexpectedReceipt
                        return report
                    }
                    guard await record(.reconcile, .init(status: 200, code: "receipt_" + receipt.state),
                                       meeting.id, identity, store: store, report: &report, publication: receipt.publicationID)
                    else { return report }
                    continue
                }
                let sentAt = now()
                let saved: Bool
                do {
                    saved = try await store.updateDelivery(meeting.id, expected: identity) {
                        guard $0.coreDelivery == .pending, $0.corePackage == sealed else { return false }
                        $0.coreDelivery = .sent
                        $0.sentToCoreAt = sentAt
                        $0.corePublicationID = receipt.publicationID
                        $0.coreRejection = nil
                        return true
                    }
                } catch { report.stop = .saveFailed; return report }
                if saved { report.sent.append(meeting.id) } else { report.changedMeanwhile.append(meeting.id) }
            case let .answer(status, code):
                switch CoreIntakeAnswer.classify(status: status, code: code) {
                case .contentRefused:
                    guard await record(.rejected, .init(status: status, code: code), meeting.id, identity,
                                       store: store, report: &report) else { return report }
                case .reconcile:
                    guard await record(.reconcile, .init(status: status, code: code), meeting.id, identity,
                                       store: store, report: &report) else { return report }
                case .clientDefect:
                    _ = await record(.pending, .init(status: status, code: code), meeting.id, identity, store: store, report: &report)
                    report.stop = .clientDefect(code: code)
                    return report
                case .configuration:
                    if Self.refusesTheIdentity(code) {
                        // The package was frozen with an address or a connection that are not (or no longer) right. Forget it, so
                        // it is prepared again with those saved now; once in this drain. If it was frozen before this drain, an
                        // earlier send may have reached Core through the other connection: that doubt stays written.
                        let frozenBefore = approval.corePackage != nil
                        do {
                            _ = try await store.updateDelivery(meeting.id, expected: identity) {
                                guard $0.coreDelivery == .pending, $0.corePackage == sealed else { return false }
                                $0.corePackage = nil
                                if frozenBefore { $0.mayBeInCore = true }
                                return true
                            }
                        } catch { report.stop = .saveFailed; return report }
                        if frozenBefore, rebuilt.insert(meeting.id).inserted {
                            queue = [candidate] + queue
                            continue
                        }
                    }
                    report.stop = status == 401 ? .invalidCredentials : .configuration(code: code)
                    return report
                }
            case let .stop(reason):
                report.stop = reason
                return report
            }
        }
        return report
    }

    /// Refusals about who sends, not about the meeting: they change when the owner corrects the connection.
    static func refusesTheIdentity(_ code: String) -> Bool { ["owner_not_participant", "approval_mismatch"].contains(code) }

    struct CorePackageProblem: Error, Sendable {
        let status: Int
        let code: String
    }

    /// Records a problem on the stored approval. Returns false (and sets the stop) only when the
    /// store fails; an approval that changed meanwhile is just reported.
    private func record(
        _ state: MeetingApproval.CoreDelivery, _ problem: CorePackageProblem, _ id: UUID,
        _ identity: MeetingApproval.CoreIdentity, store: any CoreDeliveryStore, report: inout Report,
        publication: UUID? = nil
    ) async -> Bool {
        let at = now()
        let saved: Bool
        do {
            saved = try await store.updateDelivery(id, expected: identity) {
                guard $0.coreDelivery == .pending else { return false }
                $0.coreDelivery = state
                $0.coreRejection = .init(status: problem.status, code: problem.code, at: at)
                if let publication { $0.corePublicationID = publication }
                return true
            }
        } catch {
            report.stop = .saveFailed
            return false
        }
        guard saved else { report.changedMeanwhile.append(id); return true }
        switch state {
        case .rejected: report.rejected[id] = problem.code
        case .reconcile: report.reconcile[id] = problem.code
        case .pending, .sent: break
        }
        return true
    }

    enum Outcome: Equatable {
        case accepted(CoreIntakeReceipt)
        case answer(status: Int, code: String)
        case stop(StopReason)
        /// Not sent (or not sent again): the meeting started being deleted, or is held.
        case withheld
        /// Not sent (or not sent again): that approval is no longer the current one.
        case changed
    }

    /// Whether a frozen package may leave the Mac now; asked before every attempt.
    enum SendCheck: Sendable {
        case sendable, withheld, changed
    }

    func send(
        _ sealed: CoreSealedPackage, to active: Active, check: @Sendable () async -> SendCheck = { .sendable }
    ) async -> Outcome {
        let headers = active.credentialHeaders.merging([
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Idempotency-Key": sealed.idempotencyKey,
        ]) { _, new in new }
        for attempt in 1...max(1, retry.maxAttempts) {
            switch await check() {
            case .sendable: break
            case .withheld: return .withheld
            case .changed: return .changed
            }
            let response: CoreIntakeResponse
            do {
                response = try await transport.post(active.url, body: sealed.body, headers: headers)
            } catch is CancellationError {
                return .stop(.unreachable)
            } catch let error as URLError where error.code == .redirectToNonExistentLocation {
                return .stop(.redirected)
            } catch {
                if attempt < retry.maxAttempts, (try? await sleep(retry.delay(afterAttempt: attempt))) != nil { continue }
                return .stop(.unreachable)
            }
            let code = Self.code(in: response.body)
            switch response.status {
            case 200, 201:
                guard let receipt = try? JSONDecoder().decode(CoreIntakeReceipt.self, from: response.body) else {
                    return .stop(.unexpectedReceipt)
                }
                return .accepted(receipt)
            case 300...399:
                return .stop(.redirected)
            case 404 where code.map(CoreIntakeAnswer.configurationOnRouteErrors.contains) == true,
                 503 where code.map(CoreIntakeAnswer.configurationOnRouteErrors.contains) == true:
                // Core's own answer (connection gone, intake not installed): configuration.
                return .answer(status: response.status, code: code!)
            case 404:
                return .stop(.intakeUnavailable)
            case 409 where code.map(CoreIntakeAnswer.retrySameCodes.contains) == true,
                 503 where code.map(CoreIntakeAnswer.retrySameCodes.contains) == true:
                // Same bytes and key again, with growing waits; never a new key.
                if attempt < retry.maxAttempts, (try? await sleep(retry.delay(afterAttempt: attempt))) != nil { continue }
                return .stop(.retryLater(code: code!))
            case 429:
                return .stop(.rateLimited(retryAfter: response.headers["retry-after"].flatMap(TimeInterval.init)))
            case 408, 500...599:
                if attempt < retry.maxAttempts, (try? await sleep(retry.delay(afterAttempt: attempt))) != nil { continue }
                return .stop(.unreachable)
            case 400...499:
                return .answer(status: response.status, code: code ?? "http_\(response.status)")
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

// MARK: - One drain at a time, none lost

/// Runs one job at a time. A request made while one runs is not dropped: the running job goes
/// round once more when it finishes (however many requests came meanwhile).
@MainActor
final class CoalescingRunner {
    private(set) var isRunning = false
    private var requestedAgain = false

    func run(_ job: () async -> Void) async {
        guard !isRunning else { requestedAgain = true; return }
        isRunning = true
        defer { isRunning = false }
        repeat {
            requestedAgain = false
            await job()
        } while requestedAgain
    }
}
