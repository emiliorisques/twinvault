import Foundation

/// Files of a deleted meeting (audio, script notes) that could not be removed
/// when the meeting was deleted. The meeting is already gone from the
/// database and a copy is in the Trash, so these are leftovers with personal
/// data: they are listed in a small local file and removed on a later try
/// (every launch and every deletion) instead of being forgotten.
///
/// Only paths inside the allowed folders (the vault's audio and script
/// folders) are ever removed, whatever the list file says.
struct PendingFileCleanup: Sendable {
    let storeURL: URL
    let allowedDirectories: [URL]

    /// Paths still waiting to be removed.
    func load() -> [String] {
        guard let data = try? Data(contentsOf: storeURL),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return paths
    }

    /// Adds `urls` to the list. Throws if the list cannot be written.
    func record(_ urls: [URL]) throws {
        let paths = Array(Set(load() + urls.map { $0.standardizedFileURL.path })).sorted()
        try write(paths)
    }

    /// Tries to remove every listed file; keeps only those that are still
    /// there. Returns the paths that remain.
    @discardableResult
    func retry(removeItem: (URL) throws -> Void) -> [String] {
        let remaining = load().filter { path in
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard isAllowed(url) else { return false }
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            do {
                try removeItem(url)
                return false
            } catch {
                return true
            }
        }
        try? write(remaining)
        return remaining
    }

    func isAllowed(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return allowedDirectories.contains { directory in
            let base = directory.standardizedFileURL.path
            return path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
        }
    }

    private func write(_ paths: [String]) throws {
        if paths.isEmpty {
            if FileManager.default.fileExists(atPath: storeURL.path) {
                try FileManager.default.removeItem(at: storeURL)
            }
            return
        }
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try JSONEncoder().encode(paths).write(to: storeURL, options: .atomic)
    }
}
