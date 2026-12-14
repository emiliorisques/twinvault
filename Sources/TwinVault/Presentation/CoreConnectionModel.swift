import Foundation
import Observation

/// What the owner fills in on the «Company OS» page. The secrets are only here while they type.
struct CoreConnectionForm: Equatable, Sendable {
    static let defaultAddress = "https://os.solutionpuzzle.com/api/v1/communications/packages"

    var address = CoreConnectionForm.defaultAddress
    var ownerEmail = ""
    var connectionID = ""
    /// Empty when one is already saved and the owner does not want to change it.
    var key = ""
    var passID = ""
    var passSecret = ""
}

/// State and actions of the «Company OS» page: save the connection (secrets in the Keychain),
/// check it without sending any meeting, switch sending on and off, and disconnect.
@MainActor
@Observable
final class CoreConnectionModel {
    enum Check: Equatable, Sendable {
        case ok
        /// Cloudflare did not let the request through: the pass is missing, wrong or expired.
        case passRefused
        /// Core refused the key: wrong, expired, revoked or the connection was closed.
        case keyRefused
        /// The door answers but Core's intake is not switched on there.
        case intakeOff
        case unreachable
        case unexpected(Int)

        var message: String {
            switch self {
            case .ok: "Conexión correcta. No se ha enviado ninguna reunión."
            case .passRefused: "Cloudflare no deja pasar: revisa el pase (identificador y secreto) o si ha caducado."
            case .keyRefused: "Company OS no acepta la llave: puede estar mal pegada, caducada o cerrada. Crea otra en Company OS."
            case .intakeOff: "Company OS responde, pero todavía no tiene encendida la entrada de reuniones."
            case .unreachable: "No se llega a Company OS. Comprueba la conexión a internet y la dirección."
            case let .unexpected(status): "Company OS ha contestado algo inesperado (\(status))."
            }
        }
    }

    enum FormProblem: Error, Equatable, LocalizedError {
        case address, ownerEmail, connectionID, keyMissing, key, pass, nothingSaved

        var errorDescription: String? {
            switch self {
            case .address: "La dirección debe empezar por https://."
            case .ownerEmail: "Escribe el correo con el que sales como asistente en tus reuniones, el mismo que pusiste al conectar el Mac en Company OS."
            case .connectionID: "El número de conexión no está completo. Cópialo entero desde Company OS."
            case .keyMissing: "Falta la llave de esta conexión. Cópiala desde Company OS."
            case .key: "La llave no tiene la forma correcta. Empieza por «coos_ci.» y se copia entera."
            case .pass: "El pase de Cloudflare no está completo: el identificador termina en «.access» y el secreto tiene 64 caracteres."
            case .nothingSaved: "Guarda antes la conexión."
            }
        }
    }

    var form: CoreConnectionForm
    private(set) var isSending: Bool
    private(set) var hasKey = false
    private(set) var hasPass = false
    private(set) var check: Check?
    private(set) var isChecking = false
    private(set) var problem: String?
    private(set) var savedConnectionID: UUID?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let secrets: any CoreConnectionSecretStoring
    @ObservationIgnored private let transport: any CoreIntakeTransport
    @ObservationIgnored private let now: () -> Date

    init(
        defaults: UserDefaults = .standard,
        secrets: any CoreConnectionSecretStoring = CoreIntakeKeychain(),
        transport: any CoreIntakeTransport = URLSessionCoreIntakeTransport(timeout: 15),
        now: @escaping () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.secrets = secrets
        self.transport = transport
        self.now = now
        let settings = CoreDeliverySettings.load(from: defaults)
        var form = CoreConnectionForm()
        if let url = settings.intakeURL { form.address = url.absoluteString }
        form.ownerEmail = settings.ownerEmail ?? ""
        form.connectionID = settings.connectionID?.uuidString.lowercased() ?? ""
        self.form = form
        isSending = settings.isEnabled
        savedConnectionID = settings.connectionID
        readSecrets()
    }

    var isSaved: Bool { savedConnectionID != nil && hasKey }

    /// Validates everything before touching anything, then saves the secrets in the Keychain and
    /// the rest in the app's settings. Sending is switched off: a changed connection is checked
    /// and switched on again by the owner.
    @discardableResult
    func save() -> Bool {
        problem = nil
        check = nil
        do {
            let address = Self.trimmed(form.address)
            guard let url = URL(string: address), CoreDeliverySettings.isAcceptable(url) else { throw FormProblem.address }
            let owner = Self.trimmed(form.ownerEmail).lowercased()
            guard CoreText.isContractEmail(owner) else { throw FormProblem.ownerEmail }
            guard let connection = UUID(uuidString: Self.trimmed(form.connectionID)) else { throw FormProblem.connectionID }
            let key = Self.trimmed(form.key)
            if key.isEmpty {
                guard secrets.key(for: connection) != nil else { throw FormProblem.keyMissing }
            } else if !CoreIntakeKeyFormat.isValid(key) { throw FormProblem.key }
            let pass = CoreAccessPass(clientID: Self.trimmed(form.passID), clientSecret: Self.trimmed(form.passSecret))
            let changesPass = !pass.clientID.isEmpty || !pass.clientSecret.isEmpty
            guard !changesPass || pass.isValid else { throw FormProblem.pass }

            setSending(false)
            if !key.isEmpty { try secrets.save(key: key, for: connection) }
            if changesPass { try secrets.save(pass: pass, for: connection) }
            let previous = savedConnectionID
            // The pass is Cloudflare's, not the connection's, and its secret is shown only once: it moves along.
            if !changesPass, let previous, previous != connection, secrets.pass(for: connection) == nil,
               let kept = secrets.pass(for: previous) { try secrets.save(pass: kept, for: connection) }
            defaults.set(url.absoluteString, forKey: CoreDeliverySettings.Key.intakeURL)
            defaults.set(connection.uuidString.lowercased(), forKey: CoreDeliverySettings.Key.connectionID)
            defaults.set(owner, forKey: CoreDeliverySettings.Key.ownerEmail)
            savedConnectionID = connection
            form.address = url.absoluteString
            form.ownerEmail = owner
            form.connectionID = connection.uuidString.lowercased()
            clearTypedSecrets()
            readSecrets()
            // The secrets of a replaced connection are of no use any more.
            if let previous, previous != connection { try secrets.forget(previous) }
            return true
        } catch {
            problem = error.localizedDescription
            readSecrets()
            return false
        }
    }

    /// Asks Core with an empty document: with a good pass and key Core answers «this is not a
    /// package» (`schema_invalid`). Nothing of any meeting leaves the Mac.
    func checkConnection() async {
        guard !isChecking else { return }
        problem = nil
        check = nil
        let settings = CoreDeliverySettings.load(from: defaults)
        guard let url = settings.intakeURL, CoreDeliverySettings.isAcceptable(url), let connection = settings.connectionID,
              let key = secrets.key(for: connection), CoreIntakeKeyFormat.isValid(key) else {
            problem = FormProblem.nothingSaved.localizedDescription
            return
        }
        isChecking = true
        defer { isChecking = false }
        let active = CoreDeliverySender.Active(
            url: url, token: key, pass: secrets.pass(for: connection).flatMap { $0.isValid ? $0 : nil },
            identity: CorePackageIdentity(connectionID: connection, installationID: "", ownerEmail: "")
        )
        let headers = active.credentialHeaders.merging(
            ["Content-Type": "application/json", "Accept": "application/json"]) { _, new in new }
        let result: Check
        do {
            result = Self.interpret(try await transport.post(url, body: Data("{}".utf8), headers: headers))
        } catch {
            result = .unreachable
        }
        // The owner may have disconnected or changed the connection while waiting.
        if savedConnectionID == connection { check = result }
    }

    static func interpret(_ response: CoreIntakeResponse) -> Check {
        let code = CoreDeliverySender.code(in: response.body)
        switch (response.status, code) {
        case (400, "schema_invalid"?): return .ok
        case (401, _?): return .keyRefused
        case (300...399, _), (401, nil), (403, nil): return .passRefused
        case (404, _), (503, "comms_not_installed"?): return .intakeOff
        case (500...599, _): return .unreachable
        default: return .unexpected(response.status)
        }
    }

    /// Switches sending on only after a check that went well just now. Meetings approved before
    /// this moment wait (`sendsApprovedSince`).
    @discardableResult
    func switchOn() async -> Bool {
        guard !isSending else { return true }
        let connection = savedConnectionID
        await checkConnection()
        guard check == .ok, savedConnectionID == connection else { return false }
        defaults.set(now(), forKey: CoreDeliverySettings.Key.sendsApprovedSince)
        setSending(true)
        return true
    }

    func switchOff() { setSending(false) }

    /// The meetings approved before switching on may go too (asked on the page, with the count).
    func includeEarlierApprovals() { defaults.removeObject(forKey: CoreDeliverySettings.Key.sendsApprovedSince) }

    /// Approved meetings waiting only because they were approved before switching on.
    func earlierApprovals(in meetings: [Meeting]) -> Int {
        guard isSending, let since = CoreDeliverySettings.load(from: defaults).sendsApprovedSince else { return 0 }
        return Meeting.awaitingCoreDelivery(meetings).filter { ($0.approval?.approvedAt ?? .distantFuture) < since }.count
    }

    /// Forgets the connection on this Mac. Core keeps it open until it is closed there.
    func disconnect() {
        problem = nil
        check = nil
        setSending(false)
        do {
            if let connection = savedConnectionID { try secrets.forget(connection) }
            for key in [CoreDeliverySettings.Key.connectionID, CoreDeliverySettings.Key.sendsApprovedSince] {
                defaults.removeObject(forKey: key)
            }
            savedConnectionID = nil
            form.connectionID = ""
            clearTypedSecrets()
        } catch {
            problem = error.localizedDescription
        }
        readSecrets()
    }

    func clearTypedSecrets() {
        form.key = ""
        form.passID = ""
        form.passSecret = ""
    }

    private func setSending(_ on: Bool) {
        defaults.set(on, forKey: CoreDeliverySettings.Key.enabled)
        isSending = on
    }

    private func readSecrets() {
        hasKey = savedConnectionID.flatMap { secrets.key(for: $0) } != nil
        hasPass = savedConnectionID.flatMap { secrets.pass(for: $0) } != nil
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension CoreDeliverySender.StopReason {
    /// How the last attempt ended, in plain words; nil when there is nothing to say.
    var ownerMessage: String? {
        switch self {
        case .finished, .disabled: nil
        case .invalidCredentials: "Company OS no acepta la llave. Las reuniones siguen aquí, pendientes."
        case .configuration("http_403"): "Cloudflare no dejó pasar el último envío: revisa el pase."
        case .configuration("owner_not_participant"): "El correo guardado aquí no es el que pusiste al conectar este Mac en Company OS. Corrígelo arriba; las reuniones siguen aquí, pendientes."
        case let .configuration(code): "Company OS no acepta esta conexión (\(code)). Las reuniones siguen aquí, pendientes."
        case let .retryLater(code), let .clientDefect(code): "El último envío se paró (\(code)). Las reuniones siguen aquí, pendientes."
        case .intakeUnavailable: "Company OS no tiene encendida la entrada de reuniones."
        case .rateLimited: "Demasiados envíos seguidos: TwinVault seguirá más tarde."
        case .unreachable: "No se llegó a Company OS en el último intento. Las reuniones siguen aquí, pendientes."
        case .redirected: "Cloudflare no dejó pasar el último envío: revisa el pase."
        case .unexpectedReceipt: "Company OS contestó algo inesperado. Las reuniones siguen aquí, pendientes."
        case .saveFailed: "No se pudo guardar el resultado del envío en este Mac."
        }
    }
}
