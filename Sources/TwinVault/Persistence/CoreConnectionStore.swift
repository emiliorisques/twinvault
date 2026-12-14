import Foundation
import Security

// The two secrets of the Core connection, written by the app itself (F1, before switching it on).
// Both live only in this Mac's login Keychain: never in a file, a log, the defaults or the
// meeting database, and never synchronised with iCloud.

/// The pass that lets the sender through Cloudflare Access (a service token), next to Core's own
/// key: Cloudflare only opens the door, the `coos_ci` key is what identifies the owner in Core.
struct CoreAccessPass: Codable, Equatable, Sendable {
    let clientID: String
    let clientSecret: String

    /// The shape Cloudflare gives: 32 hex digits and `.access`; a secret of 64 hex digits.
    var isValid: Bool {
        Self.hex(clientID.hasSuffix(".access") ? String(clientID.dropLast(7)) : "", 32) && Self.hex(clientSecret, 64)
    }

    private static func hex(_ text: String, _ count: Int) -> Bool {
        text.utf8.count == count && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

protocol CoreAccessPassStoring: Sendable {
    func pass(for connectionID: UUID) -> CoreAccessPass?
}

enum CoreConnectionStoreError: Error, Equatable, LocalizedError {
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case let .keychain(status): "El Llavero de este Mac no ha guardado el cambio (código \(status))."
        }
    }
}

/// What the «Company OS» page needs: read, save and forget both secrets of one connection.
protocol CoreConnectionSecretStoring: CoreIntakeKeyStoring, CoreAccessPassStoring {
    func save(key: String, for connectionID: UUID) throws
    func save(pass: CoreAccessPass, for connectionID: UUID) throws
    func forget(_ connectionID: UUID) throws
}

/// Generic passwords in the login Keychain, account = the connection id. Items created here are
/// readable without asking only by TwinVault (macOS ties them to its signature).
extension CoreIntakeKeychain: CoreConnectionSecretStoring {
    static let passService = "com.twinvault.app.core-access"

    func pass(for connectionID: UUID) -> CoreAccessPass? {
        var query = Self.query(Self.passService, connectionID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(CoreAccessPass.self, from: data)
    }

    func save(key: String, for connectionID: UUID) throws {
        try Self.write(Data(key.utf8), Self.service, connectionID, label: "TwinVault · llave de Company OS")
    }

    func save(pass: CoreAccessPass, for connectionID: UUID) throws {
        try Self.write(JSONEncoder().encode(pass), Self.passService, connectionID, label: "TwinVault · pase de Cloudflare")
    }

    func forget(_ connectionID: UUID) throws {
        // Both are always tried; the first failure is reported.
        let results = [Self.service, Self.passService].map { SecItemDelete(Self.query($0, connectionID) as CFDictionary) }
        if let failed = results.first(where: { $0 != errSecSuccess && $0 != errSecItemNotFound }) {
            throw CoreConnectionStoreError.keychain(failed)
        }
    }

    private static func query(_ service: String, _ connectionID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: connectionID.uuidString.lowercased(),
            kSecAttrSynchronizable as String: false,
        ]
    }

    /// Replaces the value in place when the item exists, so a failure never leaves the owner
    /// without the previous one.
    private static func write(_ data: Data, _ service: String, _ connectionID: UUID, label: String) throws {
        let query = query(service, connectionID)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = label
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CoreConnectionStoreError.keychain(status) }
    }
}
