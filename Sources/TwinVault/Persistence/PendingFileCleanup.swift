import Darwin
import Foundation

/// Files of a deleted meeting (audio, script notes) that could not be removed
/// when the meeting was deleted. The meeting is already gone from the
/// database and a copy is in the Trash, so these are leftovers with personal
/// data: they are listed in a small local file and removed on a later try
/// (every launch and every deletion) instead of being forgotten.
///
/// The same file holds the deletion plans of the two-phase deletion
/// (`DeletionPlan`, see `AppModel.deleteMeeting`): a meeting's files are
/// written down before the meeting leaves the database, so they are never
/// forgotten if the app quits halfway. The list (`pending-cleanup.json`) is
/// always the bare JSON list of entries; plans live in their own file
/// (`pending-deletions.json`, `{"version": 1, "plans": [...]}`). A list in
/// the short-lived format 2 (an object with the plans inside) is still read
/// and migrated. An unreadable file is never rewritten.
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
    /// Where deletion plans are kept; nil means `pending-deletions.json`
    /// next to the list (`.pending-deletions.json` if the list is hidden).
    var plansStoreURL: URL?

    var plansURL: URL {
        plansStoreURL ?? storeURL.deletingLastPathComponent().appending(
            path: storeURL.lastPathComponent.hasPrefix(".") ? ".pending-deletions.json" : "pending-deletions.json"
        )
    }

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

    // MARK: Deletion plans (two-phase deletion)

    /// A deletion in progress, written before the meeting leaves the
    /// database so its files are never forgotten, even if the app quits
    /// halfway. `paths` are relative entries (`audio/x.m4a`,
    /// `scripts/<id>.json`).
    struct DeletionPlan: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable {
            /// Written before the Trash copy and the database deletion.
            case prepared
            /// The meeting is out of the database.
            case committed
            /// Recovered, but these files are no longer the ones the deleted
            /// meeting had (replaced since): never removed, kept listed and
            /// shown so the owner decides.
            case held
        }

        let meetingID: UUID
        var paths: [String]
        var state: State
        /// Identity of the deleted instance: its recording ids and, per
        /// file, a fingerprint taken when the plan was written. Absent in
        /// plans written before they existed.
        var recordingIDs: [UUID]?
        var files: [FileFingerprint]?

        func fingerprint(for path: String) -> FileFingerprint? {
            files?.first { $0.path == path }
        }
    }

    /// A file's identity (device, inode, size, modification time), read
    /// without following links.
    struct FileFingerprint: Codable, Equatable, Sendable {
        let path: String
        let device: Int64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(path: String, _ info: stat) {
            self.path = path
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    /// The whole record: entries waiting to be removed and deletion plans.
    struct Record: Equatable, Sendable {
        var entries: [String] = []
        var plans: [DeletionPlan] = []
    }

    enum RecordState: Equatable, Sendable {
        case missing
        case record(Record)
        case unreadable
    }

    /// The plans file: `{"version": 1, "plans": [...]}`.
    private struct StoredPlans: Codable {
        let version: Int
        let plans: [DeletionPlan]
    }

    /// Format 2 of the list, written only by one earlier build: the list and
    /// the plans in one object. Older versions read the list as `[String]`
    /// and could overwrite it, losing the plans, so it is no longer written:
    /// it is read and migrated (see `write`).
    private struct LegacyRecordV2: Codable {
        let version: Int
        let entries: [String]
        let plans: [DeletionPlan]
    }

    private enum FileContent {
        case missing
        case data(Data)
        case unreadable
    }

    private static func read(_ url: URL) -> FileContent {
        // Only a definite "no such file" means nothing is there; any other
        // failure (no permission on the file or its folder, I/O) is unknown.
        var info = stat()
        if lstat(url.path, &info) != 0 {
            return errno == ENOENT ? .missing : .unreadable
        }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        return .data(data)
    }

    /// The list and the plans, from both files. Unreadable if either file
    /// is: its content is unknown, so nothing is rewritten and deletions are
    /// blocked. Plans of a format-2 list are merged in (the plans file wins
    /// for the same meeting).
    func loadRecord() -> RecordState {
        var record = Record()
        var found = false
        switch Self.read(storeURL) {
        case .missing: break
        case .unreadable: return .unreadable
        case .data(let data):
            found = true
            if let entries = try? JSONDecoder().decode([String].self, from: data) {
                record.entries = entries
            } else if let legacy = try? JSONDecoder().decode(LegacyRecordV2.self, from: data), legacy.version == 2 {
                record.entries = legacy.entries
                record.plans = legacy.plans
            } else {
                return .unreadable
            }
        }
        switch Self.read(plansURL) {
        case .missing: break
        case .unreadable: return .unreadable
        case .data(let data):
            found = true
            guard let stored = try? JSONDecoder().decode(StoredPlans.self, from: data), stored.version == 1 else {
                return .unreadable
            }
            let ids = Set(stored.plans.map(\.meetingID))
            record.plans = stored.plans + record.plans.filter { !ids.contains($0.meetingID) }
        }
        return found ? .record(record) : .missing
    }

    /// Whether the list is still in format 2 (plans inside it).
    func needsMigration() -> Bool {
        guard case .data(let data) = Self.read(storeURL) else { return false }
        return (try? JSONDecoder().decode([String].self, from: data)) == nil
            && (try? JSONDecoder().decode(LegacyRecordV2.self, from: data)) != nil
    }

    /// Moves the plans of a format-2 list to the plans file, then rewrites
    /// the list as `[String]`. Idempotent: if it stops between the two
    /// writes, both files hold the plans and the next run merges them.
    func migrateIfNeeded() throws {
        guard needsMigration() else { return }
        try modify { _ in }
    }

    func loadState() -> LoadState {
        switch loadRecord() {
        case .missing: .missing
        case .record(let record): .entries(record.entries)
        case .unreadable: .unreadable
        }
    }

    /// The deletion plans in the record (none if missing or unreadable).
    func plans() -> [DeletionPlan] {
        if case .record(let record) = loadRecord() { return record.plans }
        return []
    }

    /// Phase 1: records the plan to delete `meetingID` and remove `urls`
    /// (those inside an allowed folder; others are never removed). Throws,
    /// writing nothing, if the record is unreadable or cannot be written:
    /// then nothing may be deleted.
    /// `recordingIDs` and a fingerprint of each file identify the instance
    /// being deleted (see `isSameInstance` and `resumeDeletion`).
    func prepareDeletion(meetingID: UUID, recordingIDs: [UUID] = [], urls: [URL]) throws {
        let paths = Array(Set(urls.compactMap(relativeEntry(for:)))).sorted()
        let files = paths.compactMap(fingerprint(of:))
        try modify { record in
            record.plans.removeAll { $0.meetingID == meetingID }
            record.plans.append(DeletionPlan(
                meetingID: meetingID, paths: paths, state: .prepared, recordingIDs: recordingIDs, files: files
            ))
        }
    }

    /// The current fingerprint of a relative entry, reached without
    /// following links; nil if absent or not a regular file.
    func fingerprint(of entry: String) -> FileFingerprint? {
        guard let (folder, name) = parse(entry),
              case .success(let descriptor) = Self.openFolder(folder, trustedAncestor: trustedAncestor) else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return FileFingerprint(path: entry, info)
    }

    /// Whether a stored meeting is the very instance the plan was written
    /// for: same recording ids, and every file still exactly the original.
    /// Plans written before identities existed count as the same instance
    /// (the previous behaviour: cancel, never remove).
    func isSameInstance(_ plan: DeletionPlan, recordingIDs: [UUID]) -> Bool {
        guard let planRecordings = plan.recordingIDs, let files = plan.files else { return true }
        guard Set(planRecordings) == Set(recordingIDs) else { return false }
        return files.allSatisfy { fingerprint(of: $0.path) == $0 }
    }

    /// Phase 2: the meeting is out of the database.
    func commitDeletion(meetingID: UUID) throws {
        try modify { record in
            for index in record.plans.indices where record.plans[index].meetingID == meetingID {
                record.plans[index].state = .committed
            }
        }
    }

    /// Last phase: drops the plan and lists `failed` (files that could not
    /// be removed) as pending entries, in one write.
    func finishDeletion(meetingID: UUID, failed: [URL]) throws {
        try modify { record in
            record.plans.removeAll { $0.meetingID == meetingID }
            record.entries = Array(Set(record.entries + failed.compactMap(relativeEntry(for:)))).sorted()
        }
    }

    /// Drops the plan without touching any file (the meeting still exists).
    func cancelDeletion(meetingID: UUID) throws {
        try modify { record in record.plans.removeAll { $0.meetingID == meetingID } }
    }

    /// Finishes the plan of a deleted instance (its meeting is gone, or was
    /// replaced by another one with the same id). Each file is removed only
    /// if it is still exactly the original (same fingerprint); a replaced
    /// file is never removed and the plan keeps it as `held`. Refused or
    /// failed removals become pending entries. A plan without fingerprints
    /// (older format) has its paths listed as pending entries, as before.
    func resumeDeletion(meetingID: UUID) throws {
        guard case .record(let current) = loadRecord() else {
            throw RecordError.unreadableRecord
        }
        guard let plan = current.plans.first(where: { $0.meetingID == meetingID }) else { return }
        var pending: [String] = []
        var held: [String] = []
        if plan.files == nil {
            pending = plan.paths
        } else {
            for path in plan.paths {
                guard let expected = plan.fingerprint(for: path), let (folder, name) = parse(path) else {
                    held.append(path)
                    continue
                }
                switch Self.removeRegularFile(
                    named: name, in: folder, allowedExtensions: allowedExtensions,
                    trustedAncestor: trustedAncestor, expected: expected
                ) {
                case .removed, .absent: break
                case .changed: held.append(path)
                case .refused, .failed: pending.append(path)
                }
            }
        }
        try modify { record in
            record.plans.removeAll { $0.meetingID == meetingID }
            if !held.isEmpty {
                record.plans.append(DeletionPlan(
                    meetingID: meetingID, paths: held, state: .held,
                    recordingIDs: plan.recordingIDs, files: plan.files?.filter { held.contains($0.path) }
                ))
            }
            record.entries = Array(Set(record.entries + pending)).sorted()
        }
    }

    /// Files kept by `held` plans, as (unresolved) absolute paths.
    func heldDisplayPaths() -> [String] {
        plans().filter { $0.state == .held }.flatMap(\.paths).map { entry in
            parse(entry).map { $0.folder.appending(path: $0.name).standardizedFileURL.path } ?? entry
        }
    }

    private func modify(_ change: (inout Record) -> Void) throws {
        var record: Record
        switch loadRecord() {
        case .missing: record = Record()
        case .record(let existing): record = existing
        case .unreadable: throw RecordError.unreadableRecord
        }
        change(&record)
        try write(record)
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
        try modify { record in record.entries = Array(Set(record.entries + accepted)).sorted() }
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
        let plans: [DeletionPlan]
        switch loadRecord() {
        case .missing: return result
        case .record(let record):
            stored = record.entries
            plans = record.plans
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
            case .refused, .changed: result.refused.append(entry)
            case .failed: result.failed.append(entry)
            }
        }
        // Plans are left as they are: they belong to deletions in progress.
        try? write(Record(entries: result.pending, plans: plans))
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
        /// Not the expected file any more (another inode, size or date).
        case changed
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
        trustedAncestor: URL? = nil,
        expected: FileFingerprint? = nil
    ) -> RemovalOutcome {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              allowedExtensions.contains((name as NSString).pathExtension.lowercased()) else { return .refused }
        let descriptor: Int32
        switch openFolder(directory, trustedAncestor: trustedAncestor) {
        case .success(let opened): descriptor = opened
        case .failure(let outcome): return outcome.value
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .absent : .failed(errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .refused }
        if let expected, FileFingerprint(path: expected.path, info) != expected { return .changed }
        guard unlinkat(descriptor, name, 0) == 0 else {
            return errno == ENOENT ? .absent : .failed(errno)
        }
        return .removed
    }

    private struct OutcomeError: Error { let value: RemovalOutcome }

    /// Opens `directory` from the trusted ancestor (default: the folder's
    /// grandparent, i.e. the vault's parent), every folder on the way with
    /// `O_NOFOLLOW`. The caller closes the descriptor.
    private static func openFolder(_ directory: URL, trustedAncestor: URL?) -> Result<Int32, OutcomeError> {
        let folder = directory.standardizedFileURL
        let ancestor = (trustedAncestor ?? folder.deletingLastPathComponent().deletingLastPathComponent())
            .standardizedFileURL
        // The components from the ancestor down to the folder, by logical
        // path; the folder must lie strictly below the ancestor.
        let ancestorPath = ancestor.path.trimmingTrailingSlash
        let folderPath = folder.path.trimmingTrailingSlash
        let prefix = ancestorPath == "/" ? "/" : ancestorPath + "/"
        guard folderPath.hasPrefix(prefix) else { return .failure(OutcomeError(value: .refused)) }
        let components = folderPath.dropFirst(prefix.count).split(separator: "/").map(String.init)
        guard !components.isEmpty, !components.contains(where: { $0 == "." || $0 == ".." }) else {
            return .failure(OutcomeError(value: .refused))
        }

        var descriptor = open(ancestor.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            return .failure(OutcomeError(value: errno == ENOENT ? .absent : .failed(errno)))
        }
        for component in components {
            let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let openError = errno
            close(descriptor)
            guard next >= 0 else {
                switch openError {
                case ENOENT: return .failure(OutcomeError(value: .absent))
                case ELOOP, ENOTDIR: return .failure(OutcomeError(value: .refused)) // a link or not a folder on the way
                default: return .failure(OutcomeError(value: .failed(openError)))
                }
            }
            descriptor = next
        }
        return .success(descriptor)
    }

    /// Atomic writes: first the plans file, then the list, which is always
    /// a bare `[String]` (format 1, what every version reads). An empty
    /// file is removed instead.
    private func write(_ record: Record) throws {
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if record.plans.isEmpty {
            if FileManager.default.fileExists(atPath: plansURL.path) {
                try FileManager.default.removeItem(at: plansURL)
            }
        } else {
            try JSONEncoder().encode(StoredPlans(version: 1, plans: record.plans)).write(to: plansURL, options: .atomic)
        }
        if record.entries.isEmpty {
            if FileManager.default.fileExists(atPath: storeURL.path) {
                try FileManager.default.removeItem(at: storeURL)
            }
        } else {
            try JSONEncoder().encode(record.entries).write(to: storeURL, options: .atomic)
        }
    }
}

private extension String {
    var trimmingTrailingSlash: String { count > 1 && hasSuffix("/") ? String(dropLast()) : self }
}
