import Foundation

struct VaultPaths: Sendable {
    let root: URL
    /// The folder from which file removal checks the path to the vault's
    /// folders without following links (see `PendingFileCleanup`). For the
    /// default vault it is the user's `~/Library`: macOS creates it, it
    /// belongs to the user's account, and whoever can replace it already
    /// controls the account, so trusting it adds no exposure; everything
    /// below it (`Application Support`, `TwinVault`, `audio`) is checked.
    /// `nil` (custom roots, tests) means the vault's parent.
    var trustedAncestor: URL?
    var databaseDirectory: URL { root.appending(path: "database", directoryHint: .isDirectory) }
    var audioDirectory: URL { root.appending(path: "audio", directoryHint: .isDirectory) }
    var modelsDirectory: URL { root.appending(path: "models", directoryHint: .isDirectory) }
    var meetingStore: URL { databaseDirectory.appending(path: "meetings-v1.json") }
    var sqliteStore: URL { databaseDirectory.appending(path: "twinvault.sqlite") }
    var importedJSONBackup: URL { databaseDirectory.appending(path: "meetings-v1.imported.json") }

    static func applicationDefault(fileManager: FileManager = .default) throws -> VaultPaths {
        let support = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return VaultPaths(
            root: support.appending(path: "TwinVault", directoryHint: .isDirectory),
            trustedAncestor: support.deletingLastPathComponent()
        )
    }

    func prepare(fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: databaseDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    }
}
