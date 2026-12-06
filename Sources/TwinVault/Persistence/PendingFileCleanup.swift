import Darwin
import Foundation

/// Files of a deleted meeting (audio, script notes) that could not be removed
/// when the meeting was deleted. The meeting is already gone from the
/// database and a copy is in the Trash, so these are leftovers with personal
/// data: they are listed in a small local file and removed on a later try
/// (every launch and every deletion) instead of being forgotten.
///
/// The list file is not trusted. An entry is removed only if:
/// - its parent folder is exactly one of the allowed folders (the vault's
///   audio and script folders), so `audio/link/x` is never followed;
/// - its name is a single path component with an expected extension;
/// - relative to a descriptor of that folder (opened with `O_NOFOLLOW`), the
///   entry is a regular file and not a symbolic link (`fstatat` with
///   `AT_SYMLINK_NOFOLLOW`), and it is removed with `unlinkat` on that same
///   descriptor, so no link anywhere below the folder is ever followed.
struct PendingFileCleanup: Sendable {
    static let defaultExtensions: Set<String> = ["m4a", "caf", "wav", "aac", "json"]

    let storeURL: URL
    let allowedDirectories: [URL]
    var allowedExtensions: Set<String> = Self.defaultExtensions

    /// Paths still waiting to be removed.
    func load() -> [String] {
        guard let data = try? Data(contentsOf: storeURL),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return paths
    }

    /// Adds `urls` (those that pass the folder and name checks) to the list.
    /// Throws if the list cannot be written.
    func record(_ urls: [URL]) throws {
        let accepted = urls.filter { location(of: $0) != nil }.map { $0.standardizedFileURL.path }
        try write(Array(Set(load() + accepted)).sorted())
    }

    /// Tries to remove every listed file safely; keeps only those that are
    /// still there and could not be removed. Entries that fail the checks
    /// are dropped from the list without touching anything.
    @discardableResult
    func retry() -> [String] {
        let remaining = load().filter { path in
            guard let (directory, name) = location(of: URL(fileURLWithPath: path)) else { return false }
            switch Self.removeRegularFile(named: name, in: directory) {
            case .removed, .absent, .refused: return false
            case .failed: return true
            }
        }
        try? write(remaining)
        return remaining
    }

    /// The allowed folder and file name of `url`, or nil when the parent is
    /// not exactly an allowed folder or the name is unexpected.
    func location(of url: URL) -> (directory: URL, name: String)? {
        let standardized = url.standardizedFileURL
        let name = standardized.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              allowedExtensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
        let parent = standardized.deletingLastPathComponent().standardizedFileURL.path
        for directory in allowedDirectories {
            let candidates = [directory.standardizedFileURL.path, directory.resolvingSymlinksInPath().path]
            if candidates.contains(where: { $0.trimmingTrailingSlash == parent.trimmingTrailingSlash }) {
                return (directory, name)
            }
        }
        return nil
    }

    enum RemovalOutcome: Equatable {
        case removed
        case absent
        /// Not a regular file (a link, a folder, a device): left alone.
        case refused
        case failed(Int32)
    }

    /// Removes `name` inside `directory` without following any link below
    /// the (trusted, resolved) folder.
    static func removeRegularFile(named name: String, in directory: URL) -> RemovalOutcome {
        let base = directory.resolvingSymlinksInPath().path
        let descriptor = open(base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT ? .absent : .failed(errno) }
        defer { close(descriptor) }
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .absent : .failed(errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .refused }
        guard unlinkat(descriptor, name, 0) == 0 else {
            return errno == ENOENT ? .absent : .failed(errno)
        }
        return .removed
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

private extension String {
    var trimmingTrailingSlash: String { count > 1 && hasSuffix("/") ? String(dropLast()) : self }
}
