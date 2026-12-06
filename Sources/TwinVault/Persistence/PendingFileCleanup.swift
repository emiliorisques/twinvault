import Darwin
import Foundation

/// Files of a deleted meeting (audio, script notes) that could not be removed
/// when the meeting was deleted. The meeting is already gone from the
/// database and a copy is in the Trash, so these are leftovers with personal
/// data: they are listed in a small local file and removed on a later try
/// (every launch and every deletion) instead of being forgotten.
///
/// The list file is not trusted, and neither is the content of the vault:
/// - entries are stored **relative**, as `<folder>/<name>` (for example
///   `audio/x.m4a`), where `<folder>` is the last component of one of the
///   allowed folders; absolute entries are ignored;
/// - the allowed folders are never resolved: removal opens the folder's
///   parent, then descends into the folder with
///   `openat(..., O_DIRECTORY | O_NOFOLLOW)`, so if `audio` itself has been
///   replaced by a symbolic link the open fails and nothing is removed;
/// - on that folder descriptor, `fstatat(AT_SYMLINK_NOFOLLOW)` must report a
///   regular file with an expected extension, and `unlinkat` removes it.
struct PendingFileCleanup: Sendable {
    static let defaultExtensions: Set<String> = ["m4a", "caf", "wav", "aac", "json"]

    let storeURL: URL
    let allowedDirectories: [URL]
    var allowedExtensions: Set<String> = Self.defaultExtensions

    /// Relative entries (`audio/x.m4a`) still waiting to be removed.
    func load() -> [String] {
        guard let data = try? Data(contentsOf: storeURL),
              let entries = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return entries
    }

    /// The listed entries as (unresolved) absolute paths, for display.
    func displayPaths() -> [String] {
        load().compactMap { entry in
            parse(entry).map { $0.folder.appending(path: $0.name).standardizedFileURL.path }
        }
    }

    /// Adds `urls` (those directly inside an allowed folder, by path, with
    /// an expected name) to the list as relative entries.
    func record(_ urls: [URL]) throws {
        let accepted = urls.compactMap(relativeEntry(for:))
        try write(Array(Set(load() + accepted)).sorted())
    }

    /// Tries to remove every listed file safely; returns the entries that
    /// are still there and could not be removed. Invalid entries (absolute,
    /// unknown folder, unexpected name, links) are dropped untouched.
    @discardableResult
    func retry() -> [String] {
        let remaining = load().filter { entry in
            guard let (folder, name) = parse(entry) else { return false }
            switch Self.removeRegularFile(named: name, in: folder, allowedExtensions: allowedExtensions) {
            case .removed, .absent, .refused: return false
            case .failed: return true
            }
        }
        try? write(remaining)
        return remaining
    }

    /// `audio/x.m4a` for a URL whose parent path (not resolved) is an
    /// allowed folder.
    func relativeEntry(for url: URL) -> String? {
        let standardized = url.standardizedFileURL
        let name = standardized.lastPathComponent
        guard isExpectedName(name) else { return nil }
        let parent = standardized.deletingLastPathComponent().standardizedFileURL.path.trimmingTrailingSlash
        guard let folder = allowedDirectories.first(where: {
            $0.standardizedFileURL.path.trimmingTrailingSlash == parent
        }) else { return nil }
        return folder.lastPathComponent + "/" + name
    }

    private func parse(_ entry: String) -> (folder: URL, name: String)? {
        guard !entry.hasPrefix("/") else { return nil }
        let parts = entry.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, isExpectedName(parts[1]),
              let folder = allowedDirectories.first(where: { $0.lastPathComponent == parts[0] }) else { return nil }
        return (folder, parts[1])
    }

    private func isExpectedName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            && allowedExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    enum RemovalOutcome: Equatable {
        case removed
        case absent
        /// Not a regular file (a link, a folder, a device), an unexpected
        /// name, or the folder itself is a link: left alone.
        case refused
        case failed(Int32)
    }

    /// Removes the regular file `name` inside `directory` without following
    /// any link: not the folder itself (opened from its parent with
    /// `O_NOFOLLOW`) nor the entry.
    static func removeRegularFile(
        named name: String,
        in directory: URL,
        allowedExtensions: Set<String> = defaultExtensions
    ) -> RemovalOutcome {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              allowedExtensions.contains((name as NSString).pathExtension.lowercased()) else { return .refused }
        let folder = directory.standardizedFileURL
        let parentDescriptor = open(
            folder.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC
        )
        guard parentDescriptor >= 0 else { return errno == ENOENT ? .absent : .failed(errno) }
        defer { close(parentDescriptor) }
        let descriptor = openat(
            parentDescriptor, folder.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT: return .absent
            case ELOOP, ENOTDIR: return .refused // the folder is a link or not a folder
            default: return .failed(errno)
            }
        }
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

    private func write(_ entries: [String]) throws {
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: storeURL.path) {
                try FileManager.default.removeItem(at: storeURL)
            }
            return
        }
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try JSONEncoder().encode(entries).write(to: storeURL, options: .atomic)
    }
}

private extension String {
    var trimmingTrailingSlash: String { count > 1 && hasSuffix("/") ? String(dropLast()) : self }
}
