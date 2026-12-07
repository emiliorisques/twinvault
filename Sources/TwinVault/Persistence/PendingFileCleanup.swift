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
///   allowed folders;
/// - earlier versions stored absolute paths. On retry, an absolute entry
///   whose logical path (`.`/`..` removed, links **not** resolved) is a
///   direct child of an allowed folder is migrated to the relative form.
///   Anything that cannot be validated is never dropped: it stays listed,
///   untouched, so the incomplete-deletion notice remains until the owner
///   deals with it;
/// - nothing on the way to the file is resolved: removal opens the trusted
///   ancestor (see `trustedAncestor`), then descends component by component
///   with `openat(..., O_DIRECTORY | O_NOFOLLOW)` down to the allowed folder,
///   so if the vault, a folder above it or `audio` itself has been replaced
///   by a symbolic link the open fails and nothing is removed;
/// - on that folder descriptor, `fstatat(AT_SYMLINK_NOFOLLOW)` must report a
///   regular file with an expected extension, and `unlinkat` removes it.
struct PendingFileCleanup: Sendable {
    static let defaultExtensions: Set<String> = ["m4a", "caf", "wav", "aac", "json"]

    let storeURL: URL
    let allowedDirectories: [URL]
    var allowedExtensions: Set<String> = Self.defaultExtensions
    /// The folder from which the path to each allowed folder is checked
    /// component by component without following links. It is opened as is
    /// (links followed), so it must be one the app has reason to trust: in
    /// production `VaultPaths.trustedAncestor` (the user's `~/Library`, so
    /// `Application Support`, `TwinVault` and `audio`/`scripts` are all
    /// checked); `nil` means the vault's parent (the allowed folder's
    /// grandparent), so at least the vault and the folder are checked.
    var trustedAncestor: URL?

    /// Relative entries (`audio/x.m4a`) still waiting to be removed.
    func load() -> [String] {
        guard let data = try? Data(contentsOf: storeURL),
              let entries = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return entries
    }

    /// The listed entries as (unresolved) absolute paths, for display.
    /// Entries that could not be validated are shown as stored.
    func displayPaths() -> [String] {
        load().map { entry in
            parse(entry).map { $0.folder.appending(path: $0.name).standardizedFileURL.path } ?? entry
        }
    }

    /// Adds `urls` (those directly inside an allowed folder, by path, with
    /// an expected name) to the list as relative entries.
    func record(_ urls: [URL]) throws {
        let accepted = urls.compactMap(relativeEntry(for:))
        try write(Array(Set(load() + accepted)).sorted())
    }

    /// Tries to remove every listed file safely and returns the entries
    /// whose removal failed this time (worth retrying). Removed or absent
    /// files and refused ones (a link, not a regular file, a linked folder on
    /// the way) leave the list. Legacy absolute entries inside an allowed
    /// folder are migrated first; entries that cannot be validated are kept
    /// in the list untouched (see `unverifiedEntries()`), never dropped.
    @discardableResult
    func retry() -> [String] {
        var failed: [String] = []
        var unverified: [String] = []
        for stored in load() {
            let entry = migrated(stored) ?? stored
            guard let (folder, name) = parse(entry) else {
                unverified.append(stored)
                continue
            }
            switch Self.removeRegularFile(
                named: name, in: folder, allowedExtensions: allowedExtensions, trustedAncestor: trustedAncestor
            ) {
            case .removed, .absent, .refused: break
            case .failed: failed.append(entry)
            }
        }
        try? write(Array(Set(failed + unverified)).sorted())
        return failed
    }

    /// Listed entries that are neither a valid relative entry nor a legacy
    /// absolute path that can be migrated: kept, not acted upon.
    func unverifiedEntries() -> [String] {
        load().filter { parse(migrated($0) ?? $0) == nil }
    }

    /// The relative form of a legacy absolute entry, when its logical path
    /// is directly inside an allowed folder; otherwise nil.
    private func migrated(_ entry: String) -> String? {
        guard entry.hasPrefix("/") else { return nil }
        return relativeEntry(for: URL(fileURLWithPath: entry))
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
    /// any link below `trustedAncestor` (default: the folder's grandparent,
    /// i.e. the vault's parent): every folder on the way is opened with
    /// `O_NOFOLLOW`, and so is the entry.
    static func removeRegularFile(
        named name: String,
        in directory: URL,
        allowedExtensions: Set<String> = defaultExtensions,
        trustedAncestor: URL? = nil
    ) -> RemovalOutcome {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              allowedExtensions.contains((name as NSString).pathExtension.lowercased()) else { return .refused }
        let folder = directory.standardizedFileURL
        let ancestor = (trustedAncestor ?? folder.deletingLastPathComponent().deletingLastPathComponent())
            .standardizedFileURL
        // The components from the ancestor down to the folder, by logical
        // path; the folder must lie strictly below the ancestor.
        let ancestorPath = ancestor.path.trimmingTrailingSlash
        let folderPath = folder.path.trimmingTrailingSlash
        let prefix = ancestorPath == "/" ? "/" : ancestorPath + "/"
        guard folderPath.hasPrefix(prefix) else { return .refused }
        let components = folderPath.dropFirst(prefix.count).split(separator: "/").map(String.init)
        guard !components.isEmpty, !components.contains(where: { $0 == "." || $0 == ".." }) else { return .refused }

        var descriptor = open(ancestor.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT ? .absent : .failed(errno) }
        for component in components {
            let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let openError = errno
            close(descriptor)
            guard next >= 0 else {
                switch openError {
                case ENOENT: return .absent
                case ELOOP, ENOTDIR: return .refused // a link or not a folder on the way
                default: return .failed(openError)
                }
            }
            descriptor = next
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
