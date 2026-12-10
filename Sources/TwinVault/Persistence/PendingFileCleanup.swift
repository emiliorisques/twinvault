import CryptoKit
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
    /// Test seam: runs before each file of the record is written or
    /// removed; throwing simulates a failed write (disk full, I/O). Always
    /// nil in the app.
    var beforeWrite: (@Sendable (URL) throws -> Void)?
    /// Test seam: makes `fingerprint(of:)` fail for an entry, as a transient
    /// read error would. Always nil in the app.
    var fingerprintFailure: (@Sendable (String) -> Bool)?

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
        /// SHA-256 of the content, read through a descriptor opened without
        /// following links. Absent in plans written before it existed: such
        /// a fingerprint cannot prove the content, so its file is never
        /// removed (it is held and shown instead).
        var sha256: String?

        init(path: String, _ info: stat, sha256: String? = nil) {
            self.path = path
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            self.sha256 = sha256
        }

        func sameMetadata(as other: FileFingerprint) -> Bool {
            device == other.device && inode == other.inode && size == other.size
                && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
        }
    }

    /// The whole record: entries waiting to be removed and deletion plans.
    struct Record: Equatable, Sendable {
        var entries: [String] = []
        var plans: [DeletionPlan] = []
        /// Identity of listed entries (kept in the plans file, since the
        /// list itself must stay a bare `[String]`). An entry with one is
        /// removed only if the file still matches it.
        var entryFingerprints: [FileFingerprint] = []
    }

    /// Owner of the `held` plan that reports stray temporary files (see
    /// `removeRegularFile`) not tied to a known deletion.
    static let strayPlanID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    /// Prefix of the exclusive name a file is moved to while it is verified
    /// and removed.
    static let temporaryPrefix = ".twinvault-del-"

    enum RecordState: Equatable, Sendable {
        case missing
        case record(Record)
        case unreadable
    }

    /// The plans file: `{"version": 1, "plans": [...]}`.
    private struct StoredPlans: Codable {
        let version: Int
        let plans: [DeletionPlan]
        var entryFingerprints: [FileFingerprint]?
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
            record.entryFingerprints = stored.entryFingerprints ?? []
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
        if fingerprintFailure?(entry) == true { return nil }
        guard let (folder, name) = parse(entry),
              case .success(let descriptor) = Self.openFolder(folder, trustedAncestor: trustedAncestor) else { return nil }
        defer { close(descriptor) }
        guard case .success(let fingerprint) = Self.hashedFingerprint(path: entry, named: name, in: descriptor) else {
            return nil
        }
        return fingerprint
    }

    /// Opens the regular file `name` in `directory` for reading, from the
    /// trusted ancestor without following any link (folders or the file).
    /// The caller closes the descriptor.
    static func openRegularFile(
        named name: String, in directory: URL, trustedAncestor: URL?
    ) -> Result<Int32, OutcomeError> {
        let folder: Int32
        switch openFolder(directory, trustedAncestor: trustedAncestor) {
        case .success(let opened): folder = opened
        case .failure(let outcome): return .failure(outcome)
        }
        defer { close(folder) }
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else {
            switch errno {
            case ENOENT: return .failure(OutcomeError(value: .absent))
            case ELOOP: return .failure(OutcomeError(value: .refused))
            default: return .failure(OutcomeError(value: .failed(errno)))
            }
        }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(file)
            return .failure(OutcomeError(value: .refused))
        }
        return .success(file)
    }

    /// Metadata and SHA-256 of `name` in the folder descriptor, read through
    /// one descriptor opened with `O_NOFOLLOW`; `.changed` if the metadata
    /// moved while hashing.
    private static func hashedFingerprint(
        path: String, named name: String, in folder: Int32
    ) -> Result<FileFingerprint, OutcomeError> {
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else {
            switch errno {
            case ENOENT: return .failure(OutcomeError(value: .absent))
            case ELOOP: return .failure(OutcomeError(value: .refused))
            default: return .failure(OutcomeError(value: .failed(errno)))
            }
        }
        defer { close(file) }
        var before = stat()
        guard fstat(file, &before) == 0 else { return .failure(OutcomeError(value: .failed(errno))) }
        guard (before.st_mode & S_IFMT) == S_IFREG else { return .failure(OutcomeError(value: .refused)) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
            if count < 0 { return .failure(OutcomeError(value: .failed(errno))) }
            if count == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
        }
        var after = stat()
        guard fstat(file, &after) == 0 else { return .failure(OutcomeError(value: .failed(errno))) }
        let first = FileFingerprint(path: path, before)
        guard first.sameMetadata(as: FileFingerprint(path: path, after)) else {
            return .failure(OutcomeError(value: .changed))
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return .success(FileFingerprint(path: path, before, sha256: digest))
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
    ///
    /// Failed files keep the plan's fingerprint as entry identity. `held`
    /// files (no fingerprint could prove them, or left under a temporary
    /// name) go to a `held` plan: never removed, shown to the owner.
    ///
    /// Two writes, each moving paths one way only (see `write`): held paths
    /// new to the record (temporary names) are first staged in the stray
    /// plan (plans gain: plans first); then the plan → list move of failed
    /// files (list first), which also moves the staged names into this
    /// meeting's held plan.
    func finishDeletion(meetingID: UUID, failed: [URL], held: [URL] = []) throws {
        let heldEntries = held.compactMap(relativeEntry(for:))
        let staged = try stageNewPaths(heldEntries)
        try modify { record in
            let plan = record.plans.first { $0.meetingID == meetingID }
            record.plans.removeAll { $0.meetingID == meetingID }
            let entries = failed.compactMap(relativeEntry(for:))
            record.entries = Array(Set(record.entries + entries)).sorted()
            Self.addFingerprints(entries.compactMap { plan?.fingerprint(for: $0) }, to: &record)
            // Every path this plan holds leaves the stray plan, also ones
            // staged by an earlier attempt that failed after staging.
            Self.unstage(staged + heldEntries, in: &record)
            if !heldEntries.isEmpty {
                record.plans.append(DeletionPlan(
                    meetingID: meetingID, paths: heldEntries, state: .held, recordingIDs: plan?.recordingIDs,
                    files: plan?.files?.filter { heldEntries.contains($0.path) }
                ))
            }
        }
    }

    /// First write of a two-way transition: adds to the stray `held` plan
    /// the `entries` no plan has yet, and returns them. The stray plan is
    /// never touched by `cancelDeletion` or `resumeDeletion` of a meeting,
    /// so a crash before the second write leaves them held there.
    private func stageNewPaths(_ entries: [String]) throws -> [String] {
        guard !entries.isEmpty else { return [] }
        guard case .record(let current) = loadRecord() else { throw RecordError.unreadableRecord }
        let planned = Set(current.plans.flatMap(\.paths))
        let staged = entries.filter { !planned.contains($0) }
        if !staged.isEmpty {
            try modify { record in Self.hold(staged, for: Self.strayPlanID, in: &record) }
        }
        return staged
    }

    /// Second write: takes the staged entries out of the stray plan (the
    /// caller holds them in its own plan in the same write).
    private static func unstage(_ staged: [String], in record: inout Record) {
        guard !staged.isEmpty, let index = record.plans.firstIndex(where: { $0.meetingID == strayPlanID }) else { return }
        record.plans[index].paths.removeAll { staged.contains($0) }
        if record.plans[index].paths.isEmpty { record.plans.remove(at: index) }
    }

    private static func addFingerprints(_ fingerprints: [FileFingerprint], to record: inout Record) {
        let paths = Set(fingerprints.map(\.path))
        record.entryFingerprints = record.entryFingerprints.filter { !paths.contains($0.path) } + fingerprints
    }

    /// Adds `entries` (temporary names left by a removal) to the `held`
    /// plan of `meetingID` (or the stray plan).
    private static func hold(_ entries: [String], for meetingID: UUID, in record: inout Record) {
        guard !entries.isEmpty else { return }
        if let index = record.plans.firstIndex(where: { $0.meetingID == meetingID && $0.state == .held }) {
            record.plans[index].paths = Array(Set(record.plans[index].paths + entries)).sorted()
        } else {
            record.plans.append(DeletionPlan(meetingID: meetingID, paths: entries.sorted(), state: .held))
        }
    }

    /// The identity known for a listed entry: its own, or a plan's.
    private static func knownFingerprint(for entry: String, in record: Record) -> FileFingerprint? {
        record.entryFingerprints.first { $0.path == entry }
            ?? record.plans.lazy.compactMap { $0.fingerprint(for: entry) }.first
    }

    /// Temporary files (`.twinvault-del-*`) in the allowed folders that no
    /// plan lists: left by a removal interrupted by a crash. They are never
    /// removed unverified: this adds them to the stray `held` plan so the
    /// owner sees them. Listing only; nothing is opened or followed.
    func reportStrayTemporaryFiles() throws {
        var found: [String] = []
        for folder in allowedDirectories {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            found += names.filter { $0.hasPrefix(Self.temporaryPrefix) }.map { folder.lastPathComponent + "/" + $0 }
        }
        guard !found.isEmpty else { return }
        let known = Set(plans().flatMap(\.paths))
        let strays = found.filter { !known.contains($0) }
        guard !strays.isEmpty else { return }
        try modify { record in Self.hold(strays, for: Self.strayPlanID, in: &record) }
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
    ///
    /// `referenced` are the entries some stored meeting uses (its audio or
    /// its script notes): they are never removed, only dropped from the
    /// plan, since they belong to a meeting that exists.
    func resumeDeletion(meetingID: UUID, referenced: Set<String> = []) throws {
        guard case .record(let current) = loadRecord() else {
            throw RecordError.unreadableRecord
        }
        guard let plan = current.plans.first(where: { $0.meetingID == meetingID }) else { return }
        var pending: [String] = []
        var held: [String] = []
        var stranded: [String] = []
        if plan.files == nil {
            // Written before fingerprints existed: nothing can prove these
            // files are the deleted meeting's, so they are held, not listed
            // for automatic removal.
            held = plan.paths.filter { !referenced.contains($0) }
        } else {
            for path in plan.paths where !referenced.contains(path) {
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
                case .stranded(let temporary):
                    held.append(path)
                    stranded.append(folder.lastPathComponent + "/" + temporary)
                case .refused, .failed: pending.append(path)
                }
            }
        }
        // Temporary names left by this pass are new to the record: they are
        // staged in the stray plan in a write of their own (plans gain only,
        // so plans first), before the plan → list move below (list first).
        // One write mixing both directions would have no safe order.
        let staged = try stageNewPaths(stranded)
        try modify { record in
            record.plans.removeAll { $0.meetingID == meetingID }
            Self.unstage(staged + stranded, in: &record)
            if !held.isEmpty {
                record.plans.append(DeletionPlan(
                    meetingID: meetingID, paths: held, state: .held,
                    recordingIDs: plan.recordingIDs, files: plan.files?.filter { held.contains($0.path) }
                ))
            }
            Self.hold(stranded, for: meetingID, in: &record)
            record.entries = Array(Set(record.entries + pending)).sorted()
            Self.addFingerprints(pending.compactMap { plan.fingerprint(for: $0) }, to: &record)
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
        let previous = record
        change(&record)
        try write(record, replacing: previous)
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
    /// an expected name) to the list as relative entries, each with the
    /// fingerprint (metadata and SHA-256) of the file there now, so a retry
    /// removes it only while it is still that file.
    /// Throws `RecordError.unreadableRecord`, writing nothing, if the
    /// existing list cannot be read: merging with an unknown list would
    /// overwrite the paths it holds.
    func record(_ urls: [URL]) throws {
        let accepted = urls.compactMap(relativeEntry(for:))
        let fingerprints = accepted.compactMap(fingerprint(of:))
        try modify { record in
            record.entries = Array(Set(record.entries + accepted)).sorted()
            Self.addFingerprints(fingerprints, to: &record)
        }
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
        /// Entries whose path a stored meeting uses: skipped, kept listed.
        var inUse: [String] = []
        /// Entries with no SHA-256 identity (listed by older builds, or
        /// refused before they could be fingerprinted): never removed; moved
        /// from the list to a `held` plan, shown for manual review.
        var held: [String] = []

        /// Every entry still pending (none known when `unreadable`).
        var pending: [String] { Array(Set(failed + refused + unverified + inUse)).sorted() }
        /// Nothing left: every listed file was removed or is already gone.
        /// The record could not be written after this pass. Nothing it
        /// tracks is lost (see `write`): the old state, or both, stays.
        var writeFailed = false
        var isEmpty: Bool {
            !unreadable && !writeFailed && failed.isEmpty && refused.isEmpty && unverified.isEmpty && inUse.isEmpty
                && held.isEmpty
        }
    }

    /// Tries to remove every listed file safely (see `retryReport()`) and
    /// returns only the entries whose removal **failed** this time, the ones
    /// worth retrying. Refused and unverified entries are also kept in the
    /// list but are not in this value: use `retryReport()` or `load()` for
    /// everything still pending.
    @discardableResult
    func retry(referenced: Set<String> = []) -> [String] {
        retryReport(referenced: referenced).failed
    }

    /// Tries to remove every listed file safely. Only removed or already
    /// absent files leave the list; failed, refused and unverified entries
    /// stay and are returned by reason. Legacy absolute entries inside an
    /// allowed folder are migrated first.
    @discardableResult
    ///
    /// Entries in `referenced` (used by a stored meeting) are skipped and
    /// kept. An entry is removed only if the file still matches its known
    /// fingerprint (metadata and SHA-256). An entry without one (listed by an
    /// older build, or refused through a link before it could be hashed) is
    /// never removed: whatever is at that path now may be another file, so
    /// it moves to a `held` plan for the owner to review.
    func retryReport(referenced: Set<String> = []) -> RetryResult {
        var result = RetryResult()
        let stored: [String]
        var current: Record
        switch loadRecord() {
        case .missing: return result
        case .record(let record):
            stored = record.entries
            current = record
        case .unreadable:
            // Unknown content: neither acted upon nor rewritten.
            result.unreadable = true
            return result
        }
        let previous = current
        var stranded: [String] = []
        for stored in stored {
            let entry = migrated(stored) ?? stored
            guard let (folder, name) = parse(entry) else {
                result.unverified.append(stored)
                continue
            }
            if referenced.contains(entry) {
                result.inUse.append(entry)
                continue
            }
            guard let expected = Self.knownFingerprint(for: entry, in: current), expected.sha256 != nil else {
                // No identity: nothing is removed. Only looked at, without
                // following links: gone → dropped; blocked by a link or not
                // a regular file → kept listed (refused); a regular file →
                // held, since it may not be the deleted meeting's.
                switch Self.probe(named: name, in: folder, trustedAncestor: trustedAncestor) {
                case .absent: break
                case .removed: result.held.append(entry)
                case .failed: result.failed.append(entry)
                default: result.refused.append(entry)
                }
                continue
            }
            switch Self.removeRegularFile(
                named: name, in: folder, allowedExtensions: allowedExtensions, trustedAncestor: trustedAncestor,
                expected: expected
            ) {
            case .removed, .absent: break
            case .refused, .changed: result.refused.append(entry)
            case .stranded(let temporary):
                result.refused.append(entry)
                stranded.append(folder.lastPathComponent + "/" + temporary)
            case .failed: result.failed.append(entry)
            }
        }
        // Plans are left as they are (they belong to deletions in progress),
        // except for temporary names left by this retry, which are held.
        // Entries moved to a held plan go list → plan: `write` puts the plans
        // first, so a failed second write leaves them in both, never in none.
        current.entries = result.pending
        Self.hold(stranded + result.held, for: Self.strayPlanID, in: &current)
        do { try write(current, replacing: previous) } catch { result.writeFailed = true }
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
        /// Not the expected file any more (another inode, size, date or
        /// content); left in place under its name.
        case changed
        /// Not the expected file, and its name was taken meanwhile, so it is
        /// left under this temporary name (never removed; to be reported).
        case stranded(String)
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
        expected: FileFingerprint? = nil,
        stage: ((RemovalStage, String) -> Void)? = nil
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
        if let expected {
            // The content must be proven: no hash (older plans) or other
            // metadata means it is not the original file.
            guard expected.sha256 != nil, FileFingerprint(path: expected.path, info).sameMetadata(as: expected) else {
                return .changed
            }
            return removeVerified(name: name, in: descriptor, expected: expected, stage: stage)
        }
        guard unlinkat(descriptor, name, 0) == 0 else {
            return errno == ENOENT ? .absent : .failed(errno)
        }
        return .removed
    }

    struct OutcomeError: Error { let value: RemovalOutcome }

    /// What is at `name` in `directory`, reached without following links,
    /// touching nothing: `.removed` stands for "a regular file is there".
    private static func probe(named name: String, in directory: URL, trustedAncestor: URL?) -> RemovalOutcome {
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
        return (info.st_mode & S_IFMT) == S_IFREG ? .removed : .refused
    }

    /// Points of a verified removal, for tests (`stage` parameter).
    enum RemovalStage: Sendable {
        /// The file was moved to its temporary name (given).
        case movedAside
        /// The file under the temporary name was verified.
        case verified
    }

    /// Verified removal, closing the gap between checking a name and
    /// unlinking it:
    /// 1. the entry is renamed (`renameatx_np`, `RENAME_EXCL`) to an
    ///    exclusive temporary name in the same folder;
    /// 2. it is opened there with `O_NOFOLLOW` and its metadata and SHA-256
    ///    are checked on the descriptor, then the temporary name is checked
    ///    to still be that inode;
    /// 3. only then is the temporary name unlinked.
    /// On any mismatch the file is renamed back if its name is still free
    /// (`.changed`); otherwise it stays under the temporary name
    /// (`.stranded`), which the caller records as held. A temporary file
    /// left by a crash is reported by `reportStrayTemporaryFiles()`, never
    /// removed unverified.
    private static func removeVerified(
        name: String, in descriptor: Int32, expected: FileFingerprint,
        stage: ((RemovalStage, String) -> Void)?
    ) -> RemovalOutcome {
        let pathExtension = (name as NSString).pathExtension
        let temporary = temporaryPrefix + UUID().uuidString + (pathExtension.isEmpty ? "" : "." + pathExtension)
        guard renameatx_np(descriptor, name, descriptor, temporary, UInt32(RENAME_EXCL)) == 0 else {
            return errno == ENOENT ? .absent : .failed(errno)
        }
        stage?(.movedAside, temporary)
        var verified = false
        if case .success(let current) = hashedFingerprint(path: expected.path, named: temporary, in: descriptor) {
            verified = current == expected
        }
        stage?(.verified, temporary)
        if verified {
            var again = stat()
            if fstatat(descriptor, temporary, &again, AT_SYMLINK_NOFOLLOW) == 0,
               (again.st_mode & S_IFMT) == S_IFREG,
               FileFingerprint(path: expected.path, again).sameMetadata(as: expected) {
                guard unlinkat(descriptor, temporary, 0) == 0 else {
                    let code = errno
                    return renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_EXCL)) == 0
                        ? .failed(code) : .stranded(temporary)
                }
                return .removed
            }
        }
        return renameatx_np(descriptor, temporary, descriptor, name, UInt32(RENAME_EXCL)) == 0
            ? .changed : .stranded(temporary)
    }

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

    /// Atomic writes of the two files. The list is always a bare
    /// `[String]` (format 1, what every version reads); an empty file is
    /// removed instead.
    ///
    /// Writes `record` over `previous` (what was read before the change) so
    /// that a failure of either write never leaves a path in neither file.
    /// The file a path moves **into** is written first; a failed second
    /// write then leaves it in both, which is harmless (a held path is never
    /// removed; a listed one is only removed while it matches its identity).
    ///
    /// - Plans first when the plans gain a path they did not have (list →
    ///   held, temporary names) or while migrating a format-2 list (its
    ///   plans live inside the list). Fingerprints of entries leaving the
    ///   list are kept in that write, so if the list write then fails, the
    ///   entries still listed keep their identity.
    /// - List first otherwise: plan → list moves (pending entries), and
    ///   entries added to the list.
    /// A single transition never moves paths both ways (see `resumeDeletion`).
    /// Whether going from `previous` to `next` both adds a path to the
    /// plans and moves one from the plans to the list: no write order is
    /// safe for that. A move is a path that **leaves** every plan and
    /// **appears** in the list; entries are compared in their relative form
    /// (legacy absolute entries normalized as `retryReport` does), so a path
    /// that only changes representation, or stays in a plan, is no move.
    func mixesDirections(_ next: Record, replacing previous: Record) -> Bool {
        let normalize = { (entry: String) in self.migrated(entry) ?? entry }
        let oldPlanned = Set(previous.plans.flatMap(\.paths).map(normalize))
        let newPlanned = Set(next.plans.flatMap(\.paths).map(normalize))
        guard !newPlanned.subtracting(oldPlanned).isEmpty else { return false }
        let oldListed = Set(previous.entries.map(normalize))
        let newListed = Set(next.entries.map(normalize))
        let leftPlans = oldPlanned.subtracting(newPlanned)
        return !newListed.subtracting(oldListed).intersection(leftPlans).isEmpty
    }

    private func write(_ record: Record, replacing previous: Record) throws {
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let listed = Set(record.entries)
        let fingerprints = record.entryFingerprints.filter { listed.contains($0.path) }
        let planned = Set(previous.plans.flatMap(\.paths))
        let plansGain = record.plans.contains { $0.paths.contains { !planned.contains($0) } }
        // No transition may also move a path from a plan to the list in the
        // same write: then neither order would be safe (split it in two).
        assert(!mixesDirections(record, replacing: previous),
               "a single write both adds plan paths and moves plan paths to the list")
        if plansGain || needsMigration() {
            let stillListed = listed.union(previous.entries)
            try writePlans(record.plans, entryFingerprints: record.entryFingerprints.filter { stillListed.contains($0.path) })
            try writeList(record.entries)
            if fingerprints.count != record.entryFingerprints.filter({ stillListed.contains($0.path) }).count {
                try writePlans(record.plans, entryFingerprints: fingerprints)
            }
        } else {
            try writeList(record.entries)
            try writePlans(record.plans, entryFingerprints: fingerprints)
        }
    }

    private func writeList(_ entries: [String]) throws {
        try beforeWrite?(storeURL)
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: storeURL.path) {
                try FileManager.default.removeItem(at: storeURL)
            }
        } else {
            try JSONEncoder().encode(entries).write(to: storeURL, options: .atomic)
        }
    }

    private func writePlans(_ plans: [DeletionPlan], entryFingerprints: [FileFingerprint]) throws {
        try beforeWrite?(plansURL)
        if plans.isEmpty && entryFingerprints.isEmpty {
            if FileManager.default.fileExists(atPath: plansURL.path) {
                try FileManager.default.removeItem(at: plansURL)
            }
        } else {
            try JSONEncoder().encode(StoredPlans(
                version: 1, plans: plans, entryFingerprints: entryFingerprints.isEmpty ? nil : entryFingerprints
            )).write(to: plansURL, options: .atomic)
        }
    }
}

private extension String {
    var trimmingTrailingSlash: String { count > 1 && hasSuffix("/") ? String(dropLast()) : self }
}
