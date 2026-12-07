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

    /// What the list file says.
    enum LoadState: Equatable, Sendable {
        /// No list file: nothing pending.
        case missing
        /// The listed entries (possibly none).
        case entries([String])
        /// The file exists but cannot be read or decoded (truncated,
        /// corrupt, no permission). Its content is unknown, so it is never
        /// rewritten or removed, and the deletion counts as incomplete.
        case unreadable
    }

    enum RecordError: Error, LocalizedError {
        case unreadableRecord

        var errorDescription: String? {
            "El registro de limpieza pendiente no se puede leer; no se ha modificado para no perder las rutas que ya contiene."
        }
    }

    func loadState() -> LoadState {
        // Only a definite "no such file" means nothing is pending; any other
        // failure (no permission on the file or its folder, I/O) is unknown.
        var info = stat()
        if lstat(storeURL.path, &info) != 0 {
            return errno == ENOENT ? .missing : .unreadable
        }
        guard let data = try? Data(contentsOf: storeURL),
              let entries = try? JSONDecoder().decode([String].self, from: data) else { return .unreadable }
        return .entries(entries)
    }

    /// Relative entries (`audio/x.m4a`) still waiting to be removed; empty
    /// both when there is no list and when it cannot be read (see
    /// `loadState()` to tell them apart).
    func load() -> [String] {
        if case .entries(let entries) = loadState() { return entries }
        return []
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
    /// Throws `RecordError.unreadableRecord`, writing nothing, if the
    /// existing list cannot be read: merging with an unknown list would
    /// overwrite the paths it holds.
    func record(_ urls: [URL]) throws {
        let accepted = urls.compactMap(relativeEntry(for:))
        let existing: [String]
        switch loadState() {
        case .missing: existing = []
        case .entries(let entries): existing = entries
        case .unreadable: throw RecordError.unreadableRecord
        }
        try write(Array(Set(existing + accepted)).sorted())
    }

    /// What is still pending after a retry, by reason. Every entry here
    /// stays in the list (and keeps the incomplete-deletion notice).
    struct RetryResult: Equatable, Sendable {
        /// Removal failed this time (permissions, I/O): worth retrying.
        var failed: [String] = []
        /// Removal was refused: the file is not a regular file, or a link
        /// was found on the way (a linked vault, `Application Support` or
        /// `audio`). The file may still be on disk, so it is not forgotten.
        var refused: [String] = []
        /// Entries that could not be validated (outside the vault, a
        /// subfolder, malformed), kept as stored and not acted upon.
        var unverified: [String] = []
        /// The list file cannot be read: nothing was tried and the file was
        /// left as it is.
        var unreadable = false

        /// Every entry still pending (none known when `unreadable`).
        var pending: [String] { Array(Set(failed + refused + unverified)).sorted() }
        /// Nothing left: every listed file was removed or is already gone.
        var isEmpty: Bool { !unreadable && failed.isEmpty && refused.isEmpty && unverified.isEmpty }
    }

    /// Tries to remove every listed file safely (see `retryReport()`) and
    /// returns only the entries whose removal **failed** this time, the ones
    /// worth retrying. Refused and unverified entries are also kept in the
    /// list but are not in this value: use `retryReport()` or `load()` for
    /// everything still pending.
    @discardableResult
    func retry() -> [String] {
        retryReport().failed
    }

    /// Tries to remove every listed file safely. Only removed or already
    /// absent files leave the list; failed, refused and unverified entries
    /// stay and are returned by reason. Legacy absolute entries inside an
    /// allowed folder are migrated first.
    @discardableResult
    func retryReport() -> RetryResult {
        var result = RetryResult()
        let stored: [String]
        switch loadState() {
        case .missing: return result
        case .entries(let entries): stored = entries
        case .unreadable:
            // Unknown content: neither acted upon nor rewritten.
            result.unreadable = true
            return result
        }
        for stored in stored {
            let entry = migrated(stored) ?? stored
            guard let (folder, name) = parse(entry) else {
                result.unverified.append(stored)
                continue
            }
            switch Self.removeRegularFile(
                named: name, in: folder, allowedExtensions: allowedExtensions, trustedAncestor: trustedAncestor
            ) {
            case .removed, .absent: break
            case .refused: result.refused.append(entry)
            case .failed: result.failed.append(entry)
            }
        }
        try? write(result.pending)
        return result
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
        /// name, or a folder on the way is a link: left alone, and the entry
        /// stays pending.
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
