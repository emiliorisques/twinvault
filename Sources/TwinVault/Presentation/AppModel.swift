import Foundation

struct TranscriptionActivity: Equatable {
    let id: UUID
    let meetingID: UUID
    let recordingID: UUID
    let profileName: String
    var progress: TranscriptionProgress
}

struct DiarizationActivity: Equatable {
    let id: UUID
    let meetingID: UUID
    var progress: DiarizationProgress
}

/// What is working on one meeting right now (`AppModel.activeWork(for:)`).
enum MeetingActiveWork: Equatable {
    case recording
    case deleting
    case automaticProcessing
    /// Manual transcription or channel analysis; the activity when known.
    case transcribing(TranscriptionActivity?)
    /// Manual speaker detection; the activity when known.
    case diarizing(DiarizationActivity?)
    /// Historical audio metadata being completed or repaired.
    case evidenceMaintenance
    /// A local model is writing the summary draft.
    case summarizing
    /// «Calcular huellas»: voice embeddings from the existing turns.
    case computingVoiceprints(VoiceprintComputationActivity)
}

/// Progress of «Calcular huellas» on one meeting.
struct VoiceprintComputationActivity: Equatable, Sendable {
    let meetingID: UUID
    let totalRecordings: Int
    var completedRecordings: Int
    var progress: DiarizationProgress?

    var fractionCompleted: Double? {
        guard totalRecordings > 0 else { return nil }
        let current = progress?.fractionCompleted ?? 0
        return min(1, (Double(completedRecordings) + current) / Double(totalRecordings))
    }
}

/// What one «Calcular huellas» run did.
struct VoiceprintComputationOutcome: Equatable, Sendable {
    var recordingsWithNewEmbeddings = 0
    var voiceprintsCreated = 0
    /// Recordings left alone: re-diarized during the run, no embedding
    /// produced, or the meeting was deleted.
    var skippedRecordings = 0
    var cancelled = false
}

enum TranscriptionCommitError: Error, LocalizedError {
    /// A correction was attempted on a channel being transcribed again.
    case channelBeingTranscribed
    /// The channel's corrections changed while it was transcribed again; the
    /// new transcript was not swapped in so they are not orphaned.
    case correctionsChangedDuringRun

    var errorDescription: String? {
        switch self {
        case .channelBeingTranscribed:
            "Este canal se está transcribiendo de nuevo. Corrige el fragmento cuando termine."
        case .correctionsChangedDuringRun:
            "Las correcciones de este canal cambiaron mientras se transcribía de nuevo: se conserva la transcripción anterior con sus correcciones. Vuelve a transcribir si quieres sustituirla."
        }
    }
}

enum MeetingDeletionError: Error, LocalizedError {
    case meetingDeleted

    var errorDescription: String? {
        switch self {
        case .meetingDeleted: "Esta reunión se está borrando o ya se ha borrado; el cambio no se ha guardado."
        }
    }
}

/// A flag set from inside a `@Sendable` transform and read afterwards.
final class SendableFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

/// File-system operations used when deleting a meeting.
struct MeetingFileOperations: Sendable {
    var trashItem: @Sendable (URL) throws -> Void
    /// `nil` (the app's default): the vault's files are removed with
    /// `PendingFileCleanup.removeRegularFile`, from the trusted ancestor
    /// without following links and only if each file is still the one the
    /// deletion plan fingerprinted. Tests may replace it to simulate
    /// failures.
    var removeItem: (@Sendable (URL) throws -> Void)?

    static let system = MeetingFileOperations(
        trashItem: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
        removeItem: nil
    )
}

/// A vault file the safe removal did not remove.
struct SafeRemovalError: Error, LocalizedError {
    let outcome: PendingFileCleanup.RemovalOutcome

    var errorDescription: String? {
        switch outcome {
        case .refused: "no se ha borrado porque hay un enlace en su ruta o no es un archivo normal."
        case .changed: "no se ha borrado porque ya no es el archivo de la reunión borrada."
        case .stranded(let name): "no era el archivo de la reunión borrada y se ha dejado como «\(name)» en la misma carpeta."
        case .failed(let code): "no se ha podido borrar (\(String(cString: strerror(code))))."
        case .removed, .absent: "borrado."
        }
    }
}

enum RecordingChannelStatus: Equatable {
    case notRequested
    case recording
    case unavailable(String)
}

struct RecordingCaptureStatus: Equatable {
    let microphone: RecordingChannelStatus
    let systemAudio: RecordingChannelStatus
}

@MainActor
@Observable
final class AppModel {
    private let repository: any MeetingRepository
    private let audio: any AudioRecordingService
    private let systemAudio: any SystemAudioCaptureService
    private let playback: any AudioPlaybackService
    private let speechToTextProviders: [String: any SpeechToTextProvider]
    private let transcriptionPolicy: TranscriptionPolicy
    private let audioDirectory: URL
    private let speechTurnDetector: any SpeechTurnDetecting
    private let channelAlignmentAnalyzer: any AudioChannelAlignmentAnalyzing
    private let acousticLeakageAnalyzer: any AcousticPlaybackLeakageAnalyzing
    private let audioAssetInspector: any AudioAssetInspecting
    private let evidenceHealthAuditor: any EvidenceHealthAuditing
    private let evidenceRepairer: any EvidenceRepairing
    private let diarizationProvider: (any DiarizationProvider)?
    private var systemAudioMonitoringTask: Task<Void, Never>?
    private var transcriptionTask: Task<Void, Never>?
    private var diarizationTask: Task<Void, Never>?
    /// The meeting each background task works on, so a deletion can find,
    /// cancel and wait for exactly the work that could write that meeting.
    private(set) var transcriptionTaskMeetingID: UUID?
    private(set) var diarizationTaskMeetingID: UUID?
    /// Meetings being deleted right now: no approval, transcription,
    /// diarization or other write may start or be saved for them.
    private(set) var deletingMeetingIDs: Set<UUID> = []
    /// Meetings deleted in this run. A late write for one of them is
    /// refused instead of recreating it (`persistMeeting`).
    private var deletedMeetingIDs: Set<UUID> = []
    /// Meetings whose cancelled work outlived a deletion attempt: writes stay
    /// refused until that work ends.
    private(set) var lingeringWorkMeetingIDs: Set<UUID> = []
    /// Single channel queued for «Transcribe Again» (before its activity
    /// starts) and meeting whose channels are all being transcribed again.
    private var queuedRetranscriptionRecordingID: UUID?
    private var wholeMeetingRetranscriptionID: UUID?
    /// How long a deletion waits for cancelled work before giving up.
    var deletionWorkTimeout: Duration = .seconds(20)
    /// File-system operations used by deletion; tests replace them so nothing
    /// reaches the real Trash.
    var fileOperations = MeetingFileOperations.system
    /// Files of deleted meetings that are still on disk (see
    /// `PendingFileCleanup`). Non-empty means a deletion is not complete yet.
    private(set) var pendingFileCleanupPaths: [String] = []
    /// The cleanup list exists but cannot be read: which files remain is
    /// unknown, so the deletion counts as incomplete.
    private(set) var pendingFileCleanupUnreadable = false
    /// Test seam: runs before each write of the cleanup record (nil in the
    /// app); throwing makes that write fail.
    var pendingCleanupBeforeWrite: (@Sendable (URL) throws -> Void)?
    /// Listed files that «Reintentar» (and every launch and deletion) acts
    /// upon. Part of `pendingFileCleanupPaths`.
    private(set) var retryableFileCleanupPaths: [String] = []
    /// Files kept without removal (no identity could prove them, replaced,
    /// or left under a temporary name): never retried; the owner reviews
    /// and removes them by hand. Part of `pendingFileCleanupPaths`.
    private(set) var heldFileCleanupPaths: [String] = []
    /// Whether «Reintentar» has anything to act upon.
    var canRetryPendingFileCleanup: Bool { !retryableFileCleanupPaths.isEmpty }
    var hasIncompleteDeletion: Bool { pendingFileCleanupUnreadable || !pendingFileCleanupPaths.isEmpty }

    /// Points of `deleteMeeting` after which the app could quit.
    enum DeletionPhase: Equatable, Sendable {
        case prepared, trashed, deletedFromDatabase, committed, removedFile
    }

    /// Test seam: called after each phase of a deletion; returning true
    /// stops the deletion right there, as if the app had quit. Always nil in
    /// the app.
    var deletionInterruption: (@MainActor (DeletionPhase) -> Bool)?
    /// Test seam: makes fingerprinting fail for an entry. Always nil in the app.
    var pendingCleanupFingerprintFailure: (@Sendable (String) -> Bool)?
    /// Whether the last `load()` read the stored meetings. Pending files
    /// are only removed when the meetings that may use them are known.
    private(set) var storedMeetingsLoaded = false

    private func interrupted(_ phase: DeletionPhase) -> Bool {
        deletionInterruption?(phase) ?? false
    }

    /// Finishes or cancels deletion plans left by a deletion that did not
    /// end (the app quit halfway). Rules, in order:
    /// - a `prepared` plan whose meeting is still stored is cancelled and no
    ///   file is touched (the database deletion never happened);
    /// - a `committed` plan whose stored meeting is the very instance it was
    ///   written for (same recording ids, every file unchanged) is cancelled
    ///   too;
    /// - otherwise (the meeting is gone, or another one now has its id) the
    ///   plan is finished, removing only files still exactly the originals;
    ///   replaced ones are kept as `held` and shown;
    /// - invariant: a path that any stored meeting references (its audio or
    ///   its script notes) is never removed. If the stored meetings cannot be
    ///   read, nothing is recovered this time.
    /// `held` plans are never acted upon. Plans of deletions running now are
    /// left alone. Runs at launch and before each deletion.
    func recoverPendingDeletions() async {
        let cleanup = pendingFileCleanup
        // Plans written inside the list by an earlier build move to their
        // own file first (no-op if the record cannot be read).
        try? cleanup.migrateIfNeeded()
        // Temporary names left by an interrupted removal are reported (held),
        // never removed unverified.
        try? cleanup.reportStrayTemporaryFiles()
        let plans = cleanup.plans().filter { $0.state != .held && !deletingMeetingIDs.contains($0.meetingID) }
        guard !plans.isEmpty else { return }
        let stored: [Meeting]
        do { stored = try await repository.meetings() } catch { return }
        let referenced = referencedEntries(of: stored, in: cleanup)
        for plan in plans where !deletingMeetingIDs.contains(plan.meetingID) {
            let meeting = stored.first { $0.id == plan.meetingID }
            if let meeting,
               plan.state == .prepared
                || cleanup.isSameInstance(plan, recordingIDs: meeting.audioRecordings.map(\.id)) {
                try? cleanup.cancelDeletion(meetingID: plan.meetingID)
            } else {
                // Gone, or another meeting with the same id (a re-import):
                // only unreferenced files still exactly the originals go.
                try? cleanup.resumeDeletion(meetingID: plan.meetingID, referenced: referenced)
            }
        }
    }

    /// The record entries (`audio/x.m4a`, `scripts/<id>.json`) that stored
    /// meetings use.
    private func referencedEntries(of meetings: [Meeting], in cleanup: PendingFileCleanup) -> Set<String> {
        var entries = Set<String>()
        for meeting in meetings {
            for recording in meeting.audioRecordings {
                if let entry = cleanup.relativeEntry(for: audioDirectory.appending(path: recording.relativePath)) {
                    entries.insert(entry)
                }
            }
            if let paths = vaultPaths,
               let entry = cleanup.relativeEntry(for: MeetingScriptStore.progressURL(paths, meetingID: meeting.id)) {
                entries.insert(entry)
            }
        }
        return entries
    }

    private var pendingFileCleanup: PendingFileCleanup {
        let storeURL = vaultPaths.map { $0.root.appending(path: "pending-cleanup.json") }
            ?? audioDirectory.appending(path: ".pending-cleanup.json")
        var allowed = [audioDirectory]
        if let vaultPaths { allowed.append(vaultPaths.root.appending(path: "scripts", directoryHint: .isDirectory)) }
        var cleanup = PendingFileCleanup(
            storeURL: storeURL, allowedDirectories: allowed, trustedAncestor: vaultPaths?.trustedAncestor
        )
        cleanup.fingerprintFailure = pendingCleanupFingerprintFailure
        cleanup.beforeWrite = pendingCleanupBeforeWrite
        return cleanup
    }

    /// Retries removing leftovers of earlier deletions. Silent: what still
    /// fails stays listed and visible through `hasIncompleteDeletion`.
    /// Paths that a stored meeting uses (as loaded by the last `load()`)
    /// are skipped; if that load could not read the meetings, nothing is
    /// removed. `retryPendingFileCleanupFromStore()` reads them afresh.
    func retryPendingFileCleanup() {
        guard storedMeetingsLoaded else {
            refreshPendingFileCleanup(pendingFileCleanup)
            return
        }
        retryPendingFileCleanup(referenced: referencedEntries(of: meetings, in: pendingFileCleanup))
    }

    /// The same, reading the stored meetings from the repository first (the
    /// owner's «Reintentar» and every deletion). If they cannot be read,
    /// nothing is removed.
    func retryPendingFileCleanupFromStore() async {
        let stored: [Meeting]
        do { stored = try await repository.meetings() } catch {
            refreshPendingFileCleanup(pendingFileCleanup)
            return
        }
        retryPendingFileCleanup(referenced: referencedEntries(of: stored, in: pendingFileCleanup))
    }

    private func retryPendingFileCleanup(referenced: Set<String>) {
        let cleanup = pendingFileCleanup
        switch cleanup.loadState() {
        case .missing, .entries([]):
            refreshPendingFileCleanup(cleanup)
            return
        case .unreadable:
            // Left untouched (see `PendingFileCleanup.LoadState`). Every
            // collection is refreshed (all empty), so no stale retryable
            // path keeps «Reintentar» offered.
            refreshPendingFileCleanup(cleanup)
            return
        case .entries:
            pendingFileCleanupUnreadable = false
        }
        if cleanup.retryReport(referenced: referenced).writeFailed {
            // Nothing tracked is lost (the file a path moves into is written
            // first), but the owner is told instead of the failure passing
            // silently.
            errorMessage = errorMessage ?? "No se ha podido guardar el registro de limpieza de reuniones borradas. "
                + "Los archivos siguen anotados y se volverá a intentar al abrir TwinVault."
        }
        refreshPendingFileCleanup(cleanup)
    }

    /// Meetings with a durable deletion plan, as last read (`coreDeliveryHoldReason`).
    private(set) var meetingIDsWithDeletionPlan: Set<UUID> = []

    private func refreshPendingFileCleanup(_ cleanup: PendingFileCleanup) {
        pendingFileCleanupUnreadable = cleanup.loadState() == .unreadable
        retryableFileCleanupPaths = cleanup.displayPaths()
        heldFileCleanupPaths = cleanup.heldDisplayPaths()
        meetingIDsWithDeletionPlan = Set(cleanup.plans().map(\.meetingID))
        pendingFileCleanupPaths = retryableFileCleanupPaths + heldFileCleanupPaths
    }
    private var playbackActivityID: UUID?
    private(set) var meetings: [Meeting] = []
    var granolaImportMessage: String?
    /// Every event of the work agenda, hidden ones included.
    private(set) var allUpcomingEvents: [UpcomingCalendarEvent] = []
    /// Events the owner chose not to see (see `HiddenAgenda`).
    private(set) var hiddenAgenda = HiddenAgendaPreferences.load()
    /// The agenda as shown: without hidden events.
    var upcomingEvents: [UpcomingCalendarEvent] { allUpcomingEvents.filter { !hiddenAgenda.hides($0) } }
    var hiddenUpcomingEvents: [UpcomingCalendarEvent] { allUpcomingEvents.filter { hiddenAgenda.hides($0) } }

    func hideAgendaEvent(_ event: UpcomingCalendarEvent, allWithSameTitle: Bool) {
        if allWithSameTitle { hiddenAgenda.titles.insert(HiddenAgenda.key(for: event.title)) }
        else { hiddenAgenda.eventIDs.insert(event.id) }
        HiddenAgendaPreferences.save(hiddenAgenda)
    }

    func showAgendaEvent(_ event: UpcomingCalendarEvent) {
        hiddenAgenda.eventIDs.remove(event.id)
        hiddenAgenda.titles.remove(HiddenAgenda.key(for: event.title))
        HiddenAgendaPreferences.save(hiddenAgenda)
    }

    func showAllAgendaEvents() {
        hiddenAgenda = HiddenAgenda()
        HiddenAgendaPreferences.save(hiddenAgenda)
    }
    private(set) var availableCalendars: [CalendarSource] = []
    private(set) var upcomingSource: UpcomingSource = .none(reason: nil)
    /// Script chosen for the next recording (nil = no script).
    var pendingTemplateID: String?
    /// Script of the meeting being recorded, shown in the floating panel.
    var scriptProgress: MeetingScriptProgress?
    @ObservationIgnored private var scriptSaveTask: Task<Void, Never>?
    @ObservationIgnored private var scriptSaveFailed = false
    /// Built-in plus local templates (`<vault>/templates`), reloaded on load
    /// and after every change.
    private(set) var availableTemplates: [MeetingTemplate] = MeetingTemplate.builtIn

    func reloadTemplates() {
        availableTemplates = MeetingScriptStore.templates(vaultPaths)
    }

    func saveTemplate(_ template: MeetingTemplate) -> Bool {
        guard let paths = vaultPaths else { return false }
        do {
            try MeetingScriptStore.saveTemplate(template, paths: paths)
            reloadTemplates()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func deleteTemplate(id: String) {
        guard let paths = vaultPaths else { return }
        do { try MeetingScriptStore.deleteTemplate(id: id, paths: paths) } catch {
            errorMessage = error.localizedDescription
        }
        reloadTemplates()
        if pendingTemplateID == id, !availableTemplates.contains(where: { $0.id == id }) { pendingTemplateID = nil }
    }

    /// Template suggested for a meeting title (usually the calendar event).
    func suggestedTemplateID(for title: String) -> String? {
        MeetingTemplate.suggestion(for: title, in: availableTemplates)?.id
    }
    /// Vault paths, so the Company OS calendar feed can be read. Nil in tests
    /// that do not need it.
    var vaultPaths: VaultPaths?
    /// Calendars the owner marked as work. Stored in local preferences only.
    private(set) var workCalendarIDs: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "workCalendarIDs") ?? [])
    private(set) var persons: [Person] = []
    private(set) var workspaces: [Workspace] = []
    private(set) var externalIdentityLinks: [ExternalIdentityLink] = []
    private(set) var activeSession: RecordingSession?
    /// The meeting being closed. By id, because the next one can start while
    /// the end of the previous stop (reloading, calendar) is still running.
    private var stoppingMeetingID: UUID?
    /// A recording being started: from the click until `activeSession` is set,
    /// or until a cancelled start has closed what it opened. Only one at a time.
    private(set) var startingMeeting: StartingMeeting?
    /// What the start has recorded so far (the microphone), so a cancelled
    /// start can keep it.
    private var startingSession: RecordingSession?
    private(set) var newMeetingRequested = false
    private var newMeetingRequestedAt = Date.distantPast
    private(set) var playingRecordingID: UUID?
    private(set) var transcriptionActivity: TranscriptionActivity?
    private(set) var transcribingMeetingID: UUID?
    private(set) var diarizationActivity: DiarizationActivity?
    private(set) var evidenceBackfillMeetingID: UUID?
    private(set) var evidenceAuditMeetingID: UUID?
    private(set) var evidenceRepairMeetingID: UUID?
    private(set) var evidenceHealthReports: [UUID: EvidenceHealthReport] = [:]
    /// Step A: run the post-meeting chain automatically after Stop. The app
    /// composition enables it; tests opt in explicitly.
    var automaticProcessingEnabled = false
    /// Step A: read-only local calendar context for vocabulary and attendees.
    var calendarContextProvider: any CalendarContextProviding = NoCalendarContextProvider()
    private(set) var processingMeetingID: UUID?
    /// Local model that writes the summary draft (Phase 1, 10 Dec). Nil: no
    /// summary is generated. The app composition sets the Ollama provider.
    var summaryProvider: (any LocalSummaryProvider)?
    /// Meeting whose summary draft is being written right now.
    private(set) var summarizingMeetingID: UUID?
    /// «Generar resumen» started from the meeting page.
    private var summaryTask: Task<Void, Never>?
    private(set) var summaryTaskMeetingID: UUID?
    /// «Compartir resumen»: opens the Mail draft. Tests inject a fake.
    var mailDraftOpener: any MailDraftOpening = AppleMailDraftOpener()
    /// Local model that translates the approved summary when the meeting was
    /// held in another language. The app composition sets the Ollama
    /// provider (loopback only); nil: no translation.
    var summaryTranslator: (any LocalSummaryTranslator)?
    /// The owner's own addresses, left out of the draft's recipients. Empty
    /// while they are not known (then every attendee is included).
    var ownerEmailAddresses: Set<String> = []
    /// The approved summary being translated for sharing right now.
    private(set) var summaryShareActivity: SummaryShareActivity?
    private var summaryShareTask: Task<Void, Never>?
    /// The translation failed or is unavailable: offer to share the summary
    /// in the language it is stored in.
    var summaryShareFallback: SummaryShareFallback?
    /// A machine-translated draft waiting for the owner's look before Mail
    /// opens (`confirmSummaryShareReview`).
    var summaryShareReview: SummaryShareReview?
    /// Neutral note after handing a draft to Mail (macOS does not confirm
    /// that the compose window appeared).
    var summaryShareNotice: String?
    /// Step A: outcome of loading local models while recording (nil = not attempted).
    private(set) var modelPreparation: ModelPreparationResult?
    private var modelWarmUpTask: Task<Void, Never>?
    /// Step A: live language identification while recording (optional).
    var liveLanguageAnalysis: (any LiveLanguageAnalysisService)?
    /// In-memory only: evidence is a routing cache; after a restart the
    /// post-hoc identification simply runs in full, as before.
    private var pendingLanguageEvidence: [UUID: PrecomputedLanguageEvidence] = [:]
    private var processingWarnings: [MeetingProcessingWarning]?
    /// Phase 6: local voiceprints and voice embeddings (biometric data,
    /// kept apart from meetings; the vault's SQLite implements it).
    var voiceprintStore: (any VoiceprintStore)?
    private(set) var voiceprints: [Voiceprint] = []
    private(set) var meetingVoiceEmbeddings: [UUID: [MeetingVoiceEmbedding]] = [:]
    /// «Calcular huellas» in progress, if any.
    private(set) var voiceprintComputation: VoiceprintComputationActivity?
    private var voiceprintComputationTask: Task<Void, Never>?
    /// The extractor «Calcular huellas» uses; by default the diarization
    /// provider (the same FluidAudio models). Tests set a fake.
    var voiceEmbeddingExtractorOverride: (any VoiceEmbeddingExtracting)?
    var voiceEmbeddingExtractor: (any VoiceEmbeddingExtracting)? {
        voiceEmbeddingExtractorOverride ?? diarizationProvider as? any VoiceEmbeddingExtracting
    }
    private var processingStage: MeetingProcessingStage?
    /// Phase 5: warnings of the chain's concurrent jobs, by serial position,
    /// merged in that order when the chain ends.
    private var processingJobWarnings: [Int: [MeetingProcessingWarning]] = [:]
    /// Phase 5: the chain stages running right now (for the combined
    /// progress text); the stored `.running(stage:)` keeps one stage.
    private(set) var runningProcessingStages: [MeetingProcessingStage] = []
    /// Phase 5: saves through `updateMeeting` run one at a time, so
    /// concurrent jobs never interleave a read-modify-write.
    private var meetingWriteLocked = false
    private var meetingWriteWaiters: [CheckedContinuation<Void, Never>] = []
    private var loadGeneration = 0
    var canDiarizeLocally: Bool { diarizationProvider != nil }
    var transcribingRecordingID: UUID? { transcriptionActivity?.recordingID }
    var recordingCaptureStatus: RecordingCaptureStatus? {
        guard let meeting = activeSession?.meeting else { return nil }
        let microphoneStatus: RecordingChannelStatus = audio.isRecording
            ? .recording
            : .unavailable("Microphone recording is not active.")
        let systemStatus: RecordingChannelStatus
        if !meeting.requestedSystemAudioCapture {
            systemStatus = .notRequested
        } else if systemAudio.isCapturing {
            systemStatus = .recording
        } else {
            let message = meeting.audioCaptureIssues.last(where: { $0.channel == .systemAudio })?.message
                ?? "System audio recording is not active."
            systemStatus = .unavailable(message)
        }
        return RecordingCaptureStatus(microphone: microphoneStatus, systemAudio: systemStatus)
    }
    let transcriptionProfiles: [TranscriptionProfile]
    var errorMessage: String?

    init(
        repository: any MeetingRepository,
        audio: any AudioRecordingService,
        systemAudio: any SystemAudioCaptureService,
        playback: any AudioPlaybackService,
        speechToText: any SpeechToTextProvider,
        audioDirectory: URL,
        speechTurnDetector: any SpeechTurnDetecting = LocalEnergySpeechTurnDetector(),
        channelAlignmentAnalyzer: (any AudioChannelAlignmentAnalyzing)? = nil,
        acousticLeakageAnalyzer: (any AcousticPlaybackLeakageAnalyzing)? = nil,
        audioAssetInspector: (any AudioAssetInspecting)? = nil,
        evidenceHealthAuditor: (any EvidenceHealthAuditing)? = nil,
        evidenceRepairer: (any EvidenceRepairing)? = nil,
        diarizationProvider: (any DiarizationProvider)? = nil
    ) {
        self.repository = repository
        self.audio = audio
        self.systemAudio = systemAudio
        self.playback = playback
        self.speechToTextProviders = [speechToText.identifier: speechToText]
        let profile = TranscriptionProfile(
            id: speechToText.identifier,
            displayName: speechToText.displayName,
            detail: "Local transcription provider",
            providerIdentifier: speechToText.identifier,
            localeIdentifiers: Meeting.defaultTranscriptionLocaleIdentifiers,
            isRecommended: true
        )
        self.transcriptionPolicy = TranscriptionPolicy(
            profiles: [profile],
            availableProviderIdentifiers: Set([speechToText.identifier])
        )
        self.transcriptionProfiles = [profile]
        self.audioDirectory = audioDirectory
        self.speechTurnDetector = speechTurnDetector
        self.voiceprintStore = repository as? any VoiceprintStore
        self.channelAlignmentAnalyzer = channelAlignmentAnalyzer
            ?? LocalAudioChannelAlignmentAnalyzer(audioDirectory: audioDirectory)
        self.acousticLeakageAnalyzer = acousticLeakageAnalyzer
            ?? LocalAcousticPlaybackLeakageAnalyzer(audioDirectory: audioDirectory)
        let resolvedAudioAssetInspector = audioAssetInspector ?? LocalAudioAssetInspector()
        self.audioAssetInspector = resolvedAudioAssetInspector
        self.evidenceHealthAuditor = evidenceHealthAuditor
            ?? LocalEvidenceHealthAuditor(audioAssetInspector: resolvedAudioAssetInspector)
        self.evidenceRepairer = evidenceRepairer
            ?? LocalEvidenceRepairer(audioAssetInspector: resolvedAudioAssetInspector)
        self.diarizationProvider = diarizationProvider
    }

    init(
        repository: any MeetingRepository,
        audio: any AudioRecordingService,
        systemAudio: any SystemAudioCaptureService,
        playback: any AudioPlaybackService,
        speechToTextProviders: [any SpeechToTextProvider],
        transcriptionProfiles: [TranscriptionProfile]? = nil,
        audioDirectory: URL,
        speechTurnDetector: any SpeechTurnDetecting = LocalEnergySpeechTurnDetector(),
        channelAlignmentAnalyzer: (any AudioChannelAlignmentAnalyzing)? = nil,
        acousticLeakageAnalyzer: (any AcousticPlaybackLeakageAnalyzing)? = nil,
        audioAssetInspector: (any AudioAssetInspecting)? = nil,
        evidenceHealthAuditor: (any EvidenceHealthAuditing)? = nil,
        evidenceRepairer: (any EvidenceRepairing)? = nil,
        diarizationProvider: (any DiarizationProvider)? = nil
    ) {
        precondition(!speechToTextProviders.isEmpty, "At least one speech-to-text provider is required.")
        self.repository = repository
        self.audio = audio
        self.systemAudio = systemAudio
        self.playback = playback
        let providersByIdentifier: [String: any SpeechToTextProvider] = Dictionary(
            speechToTextProviders.map { ($0.identifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let configuredProfiles = transcriptionProfiles ?? speechToTextProviders.map {
            TranscriptionProfile(
                id: $0.identifier,
                displayName: $0.displayName,
                detail: "Local transcription provider",
                providerIdentifier: $0.identifier,
                localeIdentifiers: Meeting.defaultTranscriptionLocaleIdentifiers
            )
        }
        let policy = TranscriptionPolicy(
            profiles: configuredProfiles,
            availableProviderIdentifiers: Set(providersByIdentifier.keys)
        )
        precondition(!policy.availableProfiles.isEmpty, "At least one available transcription profile is required.")
        self.speechToTextProviders = providersByIdentifier
        self.transcriptionPolicy = policy
        self.transcriptionProfiles = policy.availableProfiles
        self.audioDirectory = audioDirectory
        self.speechTurnDetector = speechTurnDetector
        self.voiceprintStore = repository as? any VoiceprintStore
        self.channelAlignmentAnalyzer = channelAlignmentAnalyzer
            ?? LocalAudioChannelAlignmentAnalyzer(audioDirectory: audioDirectory)
        self.acousticLeakageAnalyzer = acousticLeakageAnalyzer
            ?? LocalAcousticPlaybackLeakageAnalyzer(audioDirectory: audioDirectory)
        let resolvedAudioAssetInspector = audioAssetInspector ?? LocalAudioAssetInspector()
        self.audioAssetInspector = resolvedAudioAssetInspector
        self.evidenceHealthAuditor = evidenceHealthAuditor
            ?? LocalEvidenceHealthAuditor(audioAssetInspector: resolvedAudioAssetInspector)
        self.evidenceRepairer = evidenceRepairer
            ?? LocalEvidenceRepairer(audioAssetInspector: resolvedAudioAssetInspector)
        self.diarizationProvider = diarizationProvider
    }

    func load() async {
        storedMeetingsLoaded = false
        loadGeneration += 1
        let generation = loadGeneration
        do {
            let loaded = try await repository.meetings()
            // Concurrent jobs reload too: an older read never replaces a
            // newer one.
            if generation == loadGeneration { meetings = loaded }
            storedMeetingsLoaded = true
            persons = try await repository.persons()
            workspaces = try await repository.workspaces()
            externalIdentityLinks = try await repository.externalIdentityLinks(
                workspaceID: Workspace.localID
            )
        }
        catch { errorMessage = error.localizedDescription }
        reloadTemplates()
        if !pendingCleanupRetried {
            pendingCleanupRetried = true
            await recoverPendingDeletions()
            retryPendingFileCleanup()
        }
        await refreshUpcomingEvents()
        if !attendeeEmailBackfillDone {
            attendeeEmailBackfillDone = true
            await backfillAttendeeEmails()
            await sendApprovedMeetingsToCore()
        }
    }

    private var attendeeEmailBackfillDone = false
    private var pendingCleanupRetried = false

    /// D4: fills in the attendee e-mails of past meetings (Granola imports and
    /// recordings made before 6 Dec) from the work calendar event they were
    /// held in. Runs once per launch and again when the work calendars change.
    /// Only meetings with no e-mails are touched; ambiguous ones are skipped.
    @discardableResult
    func backfillAttendeeEmails(now: Date = .now) async -> Int {
        guard !workCalendarIDs.isEmpty else { return 0 }
        // Imported meetings filled in by older rules are redone once.
        let rulesKey = "attendeeEmailBackfillRules"
        let redo: Set<UUID> = UserDefaults.standard.integer(forKey: rulesKey) < AttendeeEmailBackfill.rulesVersion
            ? Set(meetings.filter { $0.importedSource != nil && !$0.attendeeEmails.isEmpty }.map(\.id)) : []
        let missing = meetings.filter {
            ($0.attendeeEmails.isEmpty || redo.contains($0.id)) && $0.status == .completed
        }
        guard let earliest = missing.map(\.startDate).min() else {
            UserDefaults.standard.set(AttendeeEmailBackfill.rulesVersion, forKey: rulesKey)
            return 0
        }
        let events = await calendarContextProvider.pastEvents(
            from: earliest.addingTimeInterval(-24 * 60 * 60), to: now, calendarIDs: workCalendarIDs
        )
        let matches = AttendeeEmailBackfill.matches(meetings: missing, events: events, redo: redo)
        var saved = 0
        var failed = false
        for id in Set(matches.keys).union(redo) {
            let emails = matches[id] ?? []
            do {
                let mayRedo = redo.contains(id)
                let changedBox = SendableFlag()
                try await updateMeeting(id) { meeting in
                    guard meeting.attendeeEmails.isEmpty || mayRedo, meeting.attendeeEmails != emails else { return }
                    meeting.attendeeEmails = emails
                    changedBox.set()
                }
                if changedBox.value { saved += 1 }
            } catch MeetingDeletionError.meetingDeleted {
                continue
            } catch {
                errorMessage = error.localizedDescription
                failed = true
                break
            }
        }
        if !failed { UserDefaults.standard.set(AttendeeEmailBackfill.rulesVersion, forKey: rulesKey) }
        if saved > 0, let reloaded = try? await repository.meetings() { meetings = reloaded }
        return saved
    }

    /// Next seven days from the local calendar. Read-only; nothing is stored.
    /// Company OS (Outlook) first; the Mac's work calendars only as fallback.
    /// The Mac calendar (EventKit, which may ask for permission) is touched
    /// only when there is no valid Company OS feed and the owner chose work
    /// calendars, or when the calendar settings are opened.
    func refreshUpcomingEvents(now: Date = .now) async {
        var fallbackReason: String?
        if let paths = vaultPaths {
            let result = await Task.detached(priority: .utility) {
                CompanyOSCalendarFeed.read(paths: paths, now: now)
            }.value
            switch result {
            case let .fresh(feed):
                allUpcomingEvents = feed.events
                upcomingSource = .companyOS(updatedAt: feed.generatedAt)
                return
            case .stale:
                fallbackReason = "La agenda de Company OS tiene más de un día."
            case let .invalid(message):
                fallbackReason = message
            case .missing:
                break
            }
        }
        guard !workCalendarIDs.isEmpty else {
            allUpcomingEvents = []
            upcomingSource = .none(reason: fallbackReason)
            return
        }
        allUpcomingEvents = await calendarContextProvider.upcomingEvents(
            from: now, horizon: 7 * 24 * 60 * 60, calendarIDs: workCalendarIDs
        )
        upcomingSource = .macCalendars
    }

    /// Lists the Mac's calendars for the settings page. May ask for access.
    func loadAvailableCalendars() async {
        availableCalendars = await calendarContextProvider.availableCalendars()
    }

    func setWorkCalendars(_ ids: Set<String>) async {
        workCalendarIDs = ids
        UserDefaults.standard.set(ids.sorted(), forKey: "workCalendarIDs")
        await refreshUpcomingEvents()
        await backfillAttendeeEmails()
    }

    /// Imports a Granola CSV export. Everything stays on this Mac; the report
    /// shown afterwards contains counts only.
    /// The importer writes through the repository directly (it creates new
    /// meetings, ids derived from Granola's document ids). Re-importing a file
    /// deliberately recreates meetings deleted earlier: it is an explicit
    /// owner action. It is refused while a deletion or its cancelled work is
    /// in progress, so it cannot race with one.
    func importGranolaExport(from url: URL) async {
        guard deletingMeetingIDs.isEmpty, lingeringWorkMeetingIDs.isEmpty else {
            errorMessage = "Espera a que termine el borrado en curso antes de importar."
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let report = try await GranolaMeetingImporter().importExport(data, into: repository)
            await load()
            var parts = ["Imported \(report.imported) meetings from Granola"]
            if report.alreadyPresent > 0 { parts.append("\(report.alreadyPresent) were already here") }
            if !report.rejected.isEmpty {
                let rows = report.rejected.map { "row \($0.row): \($0.reason)" }.joined(separator: "; ")
                parts.append("\(report.rejected.count) skipped (\(rows))")
            }
            granolaImportMessage = parts.joined(separator: ". ") + "."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func createPerson(displayName: String) async {
        guard let person = makePerson(displayName: displayName) else { return }
        do {
            try await repository.save(person)
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Integration boundary for a CRM/import adapter. The UI does not guess a
    /// match from the person's name; the caller must provide the chosen person.
    func linkPersonToExternalRecord(
        personID: UUID,
        externalSystem: String,
        externalRecordID: String
    ) async {
        guard let person = persons.first(where: { $0.id == personID }) else {
            errorMessage = "That person is no longer available."
            return
        }
        let link = ExternalIdentityLink(
            workspaceID: person.workspaceID,
            personID: person.id,
            externalSystem: externalSystem,
            externalRecordID: externalRecordID
        )
        do {
            try await repository.save(link)
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Creates the local identity and external reference atomically after a
    /// future connector/user has decided this is a new person.
    func createPersonFromExternalRecord(
        displayName: String,
        externalSystem: String,
        externalRecordID: String
    ) async {
        guard let person = makePerson(displayName: displayName) else { return }
        let link = ExternalIdentityLink(
            workspaceID: person.workspaceID,
            personID: person.id,
            externalSystem: externalSystem,
            externalRecordID: externalRecordID
        )
        do {
            try await repository.save(person, with: link)
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func linkSpeakerToPerson(
        meetingID: UUID,
        sourceRecordingID: UUID,
        temporarySpeakerID: String,
        personID: UUID
    ) async {
        guard var meeting = meetings.first(where: { $0.id == meetingID }),
              persons.contains(where: { $0.id == personID }) else {
            errorMessage = "That person or meeting is no longer available."
            return
        }
        guard linkSpeaker(
            in: &meeting,
            sourceRecordingID: sourceRecordingID,
            temporarySpeakerID: temporarySpeakerID,
            personID: personID
        ) else { return }
        do {
            try await persistMeeting(meeting)
            await load()
            await recordVoiceprint(meetingID: meetingID, sourceRecordingID: sourceRecordingID,
                                   temporarySpeakerID: temporarySpeakerID, personID: personID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func createAndLinkPerson(
        meetingID: UUID,
        sourceRecordingID: UUID,
        temporarySpeakerID: String,
        displayName: String
    ) async {
        guard let person = makePerson(displayName: displayName),
              var meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        guard linkSpeaker(
            in: &meeting,
            sourceRecordingID: sourceRecordingID,
            temporarySpeakerID: temporarySpeakerID,
            personID: person.id
        ) else { return }
        do {
            try await persistMeeting(meeting, with: person)
            await load()
            await recordVoiceprint(meetingID: meetingID, sourceRecordingID: sourceRecordingID,
                                   temporarySpeakerID: temporarySpeakerID, personID: person.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func unlinkSpeakerFromPerson(
        meetingID: UUID,
        sourceRecordingID: UUID,
        temporarySpeakerID: String
    ) async {
        guard var meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        let canonicalIdentifier = SpeakerClusterResolver().canonicalTemporarySpeakerID(
            for: temporarySpeakerID,
            meetingID: meetingID,
            sourceRecordingID: sourceRecordingID,
            corrections: meeting.speakerClusterCorrections
        )
        let unlinkedVoice = MeetingVoice(sourceRecordingID: sourceRecordingID, speakerID: canonicalIdentifier)
        let unlinkedPersonIDs = VoiceNaming.assignedPersonID(of: unlinkedVoice, in: meeting).map { Set([$0]) } ?? []
        let removedParticipantIDs = Set(meeting.speakerPersonAssignments.compactMap { assignment in
            assignment.sourceRecordingID == sourceRecordingID
                && assignment.canonicalTemporarySpeakerID == canonicalIdentifier
                ? assignment.meetingParticipantID
                : nil
        })
        meeting.speakerPersonAssignments.removeAll {
            $0.sourceRecordingID == sourceRecordingID
                && $0.canonicalTemporarySpeakerID == canonicalIdentifier
        }
        let activeParticipantIDs = Set(
            meeting.speakerPersonAssignments.map(\.meetingParticipantID)
        )
        guard !removedParticipantIDs.isEmpty else { return }
        meeting.participants.removeAll { participant in
            removedParticipantIDs.contains(participant.id)
                && !activeParticipantIDs.contains(participant.id)
        }
        meeting.updatedAt = .now
        do {
            try await persistMeeting(meeting)
            await load()
            // The name was wrong or withdrawn: its voiceprint goes too. Only
            // that person's, and only if the voice is not named as them again
            // by now (re-checked in the store's transaction): a newer name
            // given meanwhile keeps its voiceprint.
            if let store = voiceprintStore {
                try? await store.pruneVoiceprintsOfUnnamedVoice(
                    meetingID: meetingID, voice: unlinkedVoice,
                    generation: meeting.diarizationGeneration(for: sourceRecordingID),
                    personIDs: unlinkedPersonIDs
                )
                voiceprints = (try? await store.voiceprints()) ?? voiceprints
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Phase 6: voices and voiceprints

    /// The diarization generation of a recording's current turns, for work
    /// that derives voice data from those turns without diarizing again
    /// («Calcular huellas»): pass it to
    /// `VoiceprintStore.replaceMeetingVoiceEmbeddings(meetingID:sourceRecordingID:generation:with:)`,
    /// which refuses the write if the recording was diarized again since.
    /// Nil for a recording diarized before generations existed (legacy).
    func currentDiarizationGeneration(meetingID: UUID, recordingID: UUID) -> UUID? {
        meetings.first { $0.id == meetingID }?.diarizationGeneration(for: recordingID)
    }

    /// Loads the voiceprints and this meeting's voice embeddings.
    func loadVoiceData(meetingID: UUID) async {
        guard let store = voiceprintStore else { return }
        voiceprints = (try? await store.voiceprints()) ?? []
        meetingVoiceEmbeddings[meetingID] = (try? await store.meetingVoiceEmbeddings(meetingID: meetingID)) ?? []
    }

    /// People named on a voice in any other meeting.
    func previouslyAssignedPersonIDs(excluding meetingID: UUID) -> Set<UUID> {
        Set(meetings.filter { $0.id != meetingID }.flatMap { meeting in
            meeting.speakerPersonAssignments.compactMap { assignment in
                meeting.participants.first { $0.id == assignment.meetingParticipantID }?.personID
            }
        })
    }

    /// One question per voice of every channel. Display only: nothing is
    /// assigned until the owner confirms (`nameVoice`).
    func voiceNamingItems(meetingID: UUID) -> [VoiceNamingItem] {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return [] }
        return VoiceNaming.items(
            for: meeting,
            persons: persons,
            embeddings: meetingVoiceEmbeddings[meetingID] ?? [],
            voiceprints: voiceprints,
            previouslyAssignedPersonIDs: previouslyAssignedPersonIDs(excluding: meetingID)
        )
    }

    func voiceSplitSuggestions(meetingID: UUID) -> [VoiceSplitSuggestion] {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return [] }
        return VoiceNaming.splitSuggestions(for: meeting, embeddings: meetingVoiceEmbeddings[meetingID] ?? [])
    }

    /// The owner's answer for one voice: names it, and its echo on the
    /// microphone when it has one, in one save; then keeps its voiceprint.
    func nameVoice(meetingID: UUID, voice: MeetingVoice, personID: UUID) async {
        guard var meeting = meetings.first(where: { $0.id == meetingID }),
              persons.contains(where: { $0.id == personID }) else {
            errorMessage = "That person or meeting is no longer available."
            return
        }
        guard linkVoiceAndEcho(in: &meeting, voice: voice, personID: personID) else { return }
        do {
            try await persistMeeting(meeting)
            await load()
            await recordVoiceprint(meetingID: meetingID, sourceRecordingID: voice.sourceRecordingID,
                                   temporarySpeakerID: voice.speakerID, personID: personID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// «Nueva persona»: creates the person and names the voice (and echo).
    func nameVoiceAsNewPerson(meetingID: UUID, voice: MeetingVoice, displayName: String) async {
        guard let person = makePerson(displayName: displayName),
              var meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        guard linkVoiceAndEcho(in: &meeting, voice: voice, personID: person.id) else { return }
        do {
            try await persistMeeting(meeting, with: person)
            await load()
            await recordVoiceprint(meetingID: meetingID, sourceRecordingID: voice.sourceRecordingID,
                                   temporarySpeakerID: voice.speakerID, personID: person.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func linkVoiceAndEcho(in meeting: inout Meeting, voice: MeetingVoice, personID: UUID) -> Bool {
        let echoes = echoes(of: voice, in: meeting)
        guard linkSpeaker(in: &meeting, sourceRecordingID: voice.sourceRecordingID,
                          temporarySpeakerID: voice.speakerID, personID: personID) else { return false }
        for echo in echoes {
            guard linkSpeaker(in: &meeting, sourceRecordingID: echo.sourceRecordingID,
                              temporarySpeakerID: echo.speakerID, personID: personID) else { return false }
        }
        return true
    }

    /// Microphone voices that echo `voice` (text or acoustic test).
    private func echoes(of voice: MeetingVoice, in meeting: Meeting) -> [MeetingVoice] {
        VoiceNaming.echoPairs(in: meeting, embeddings: meetingVoiceEmbeddings[meeting.id] ?? [])
            .filter { $0.value == voice }.map(\.key).sorted { $0.id < $1.id }
    }

    /// «No es una voz (eco/ruido)»: the voice (and its echo on the
    /// microphone) is no longer offered nor counted as a speaker. No
    /// voiceprint and no person: any voiceprint taken from it goes, in the
    /// same save as the decision. A voice already named, also one named
    /// while this was pending, is left alone (remove the name first).
    func markVoiceAsNotAVoice(meetingID: UUID, voice: MeetingVoice) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        guard VoiceNaming.assignedPersonID(of: voice, in: meeting) == nil else {
            errorMessage = "Quita primero el nombre de esta voz."
            return
        }
        let targets = [voice] + echoes(of: voice, in: meeting)
            .filter { VoiceNaming.assignedPersonID(of: $0, in: meeting) == nil }
        await recordVoiceDecisions(meetingID: meetingID, kind: .notAVoice, voices: targets)
        // No deletion here: the voiceprints of the voices actually marked go
        // in the meeting save itself (`SQLiteMeetingRepository.saveMeeting`),
        // in the same transaction as the decision. A voice named meanwhile is
        // skipped there and keeps its voiceprint.
        if let store = voiceprintStore {
            voiceprints = (try? await store.voiceprints()) ?? voiceprints
        }
    }

    /// «Ahora no»: not asked again for this meeting. The voice can still be
    /// named from the meeting's speaker list.
    func deferVoiceNaming(meetingID: UUID, voice: MeetingVoice) async {
        await recordVoiceDecisions(meetingID: meetingID, kind: .notNow, voices: [voice])
    }

    /// «Son distintas»: the pair is not suggested again.
    func markVoicesDistinct(meetingID: UUID, split: VoiceSplitSuggestion) async {
        do {
            try await updateMeeting(meetingID) { meeting in
                guard !VoiceNaming.areMarkedDistinct(
                    recordingID: split.sourceRecordingID, split.keep, split.merge, in: meeting
                ) else { return }
                meeting.voiceNamingDecisions.append(VoiceNamingDecision(
                    meetingID: meeting.id, sourceRecordingID: split.sourceRecordingID,
                    speakerID: split.keep, otherSpeakerID: split.merge, kind: .distinctVoices
                ))
                meeting.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Undoes «No es una voz» or «Ahora no» for one voice: it is asked again.
    func clearVoiceDecisions(meetingID: UUID, voice: MeetingVoice) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }),
              meeting.voiceNamingDecisions.contains(where: { $0.kind != .distinctVoices && $0.concerns(voice) })
        else { return }
        do {
            try await updateMeeting(meetingID) { meeting in
                meeting.voiceNamingDecisions.removeAll { $0.kind != .distinctVoices && $0.concerns(voice) }
                meeting.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func recordVoiceDecisions(meetingID: UUID, kind: VoiceNamingDecision.Kind, voices: [MeetingVoice]) async {
        guard !voices.isEmpty else { return }
        do {
            try await updateMeeting(meetingID) { meeting in
                for voice in voices where !VoiceNaming.hasDecision(kind, for: voice, in: meeting) {
                    // Re-checked on the stored meeting: a voice named
                    // meanwhile is a voice. (Its voiceprints, if any, are
                    // removed in this same save; see `saveMeeting`.)
                    if kind == .notAVoice, VoiceNaming.assignedPersonID(of: voice, in: meeting) != nil { continue }
                    meeting.voiceNamingDecisions.append(VoiceNamingDecision(
                        meetingID: meeting.id, sourceRecordingID: voice.sourceRecordingID,
                        speakerID: voice.speakerID, kind: kind
                    ))
                }
                meeting.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Keeps the named voice's embedding as a voiceprint of that person
    /// (capped per person). Not for a microphone echo of the call (a
    /// loudspeaker copy of the voice) nor for voices with too little speech.
    @discardableResult
    private func recordVoiceprint(
        meetingID: UUID, sourceRecordingID: UUID, temporarySpeakerID: String, personID: UUID
    ) async -> Bool {
        guard let store = voiceprintStore,
              let meeting = meetings.first(where: { $0.id == meetingID }) else { return false }
        // A cache missing or holding embeddings of another diarization
        // generation for this recording is reloaded; if no embedding of the
        // current generation exists, no voiceprint is recorded.
        let generation = meeting.diarizationGeneration(for: sourceRecordingID)
        if meetingVoiceEmbeddings[meetingID]?.contains(where: {
            $0.sourceRecordingID == sourceRecordingID && $0.diarizationGeneration != generation
        }) ?? true {
            meetingVoiceEmbeddings[meetingID] = (try? await store.meetingVoiceEmbeddings(meetingID: meetingID)) ?? []
        }
        let canonical = SpeakerClusterResolver().canonicalTemporarySpeakerID(
            for: temporarySpeakerID, meetingID: meetingID,
            sourceRecordingID: sourceRecordingID, corrections: meeting.speakerClusterCorrections
        )
        let voice = MeetingVoice(sourceRecordingID: sourceRecordingID, speakerID: canonical)
        guard VoiceNaming.echoPairs(in: meeting, embeddings: meetingVoiceEmbeddings[meetingID] ?? [])[voice] == nil,
              !VoiceNaming.isNotAVoice(voice, in: meeting),
              let embedding = VoiceNaming.embedding(
                of: voice, in: meeting, embeddings: meetingVoiceEmbeddings[meetingID] ?? []
              ),
              embedding.speechDuration >= VoiceIdentityPolicy.minimumSpeechForVoiceprint else { return false }
        do {
            // Replaces the voice's earlier voiceprints in the same step as
            // the name check: refused, touching nothing, if the name was
            // removed or changed or «No es una voz» was given meanwhile.
            let result = try await store.replaceVoiceprintOfNamedVoice(
                Voiceprint(
                    personID: personID, vector: embedding.vector, sourceMeetingID: meetingID,
                    sourceRecordingID: sourceRecordingID, sourceTemporarySpeakerID: canonical,
                    // The generation of the embedding itself: refused if the
                    // recording is diarized again meanwhile.
                    sourceDiarizationGeneration: embedding.generation
                ),
                cap: VoiceIdentityPolicy.maximumVoiceprintsPerPerson
            )
            // The meeting was deleted meanwhile: nothing was stored and
            // nothing is shown as saved.
            guard result == .saved else { return false }
            voiceprints = try await store.voiceprints()
            return true
        } catch {
            errorMessage = "El nombre se ha guardado, pero no la huella de voz. \(error.localizedDescription)"
            return false
        }
    }

    // MARK: «Calcular huellas» (11 Dec)

    /// Recordings of the meeting with diarization turns but no stored voice
    /// embeddings (diarized before embeddings existed). Uses the embeddings
    /// loaded by `loadVoiceData`; empty until they are loaded.
    func recordingsMissingVoiceEmbeddings(meetingID: UUID) -> [AudioRecordingReference] {
        // Not loaded yet: nothing is known to be missing.
        guard let meeting = meetings.first(where: { $0.id == meetingID }),
              let loaded = meetingVoiceEmbeddings[meetingID] else { return [] }
        let embedded = Set(loaded.map(\.sourceRecordingID))
        return meeting.audioRecordings.filter { recording in
            !embedded.contains(recording.id)
                && meeting.diarizationTurns.contains { $0.sourceRecordingID == recording.id }
        }
    }

    /// Whether «Calcular huellas» can be offered (and run) now.
    func canComputeVoiceprints(meetingID: UUID) -> Bool {
        voiceprintStore != nil && voiceEmbeddingExtractor != nil
            && !recordingsMissingVoiceEmbeddings(meetingID: meetingID).isEmpty
            && activeWork(for: meetingID) == nil && voiceprintComputation == nil
            && diarizationActivity == nil
    }

    func startComputingVoiceprints(meetingID: UUID) {
        guard voiceprintComputationTask == nil, canComputeVoiceprints(meetingID: meetingID) else { return }
        voiceprintComputationTask = Task { @MainActor [weak self] in
            defer { self?.voiceprintComputationTask = nil }
            await self?.computeVoiceprints(meetingID: meetingID)
        }
    }

    func cancelComputingVoiceprints() {
        voiceprintComputationTask?.cancel()
    }

    /// «Calcular huellas»: for each recording with turns but no embeddings,
    /// computes the per-voice embeddings from the EXISTING turns with the
    /// diarization's own extractor and stores them. Turns, names,
    /// assignments and decisions are not touched (the meeting is not saved).
    /// Then each voice the owner named gets its voiceprint through the
    /// normal guarded path (`recordVoiceprint`: ≥ 4 s of speech, not «No es
    /// una voz», not a microphone echo, per-person cap, refused if the name
    /// was removed meanwhile). Runs locally; cancellable between and within
    /// recordings. The embeddings are stamped with the recording's current
    /// diarization generation, read before extracting, and the replace is
    /// accepted only while it is still current (checked by the store in the
    /// same step as the write): a recording re-diarized during the run is
    /// skipped and nothing is written for it. A legacy recording (no
    /// generation) is written in the legacy form only while it still has none.
    @discardableResult
    func computeVoiceprints(meetingID: UUID) async -> VoiceprintComputationOutcome {
        var outcome = VoiceprintComputationOutcome()
        guard let store = voiceprintStore, let extractor = voiceEmbeddingExtractor,
              voiceprintComputation == nil else { return outcome }
        if meetingVoiceEmbeddings[meetingID] == nil { await loadVoiceData(meetingID: meetingID) }
        let recordings = recordingsMissingVoiceEmbeddings(meetingID: meetingID)
        guard !recordings.isEmpty else { return outcome }
        voiceprintComputation = VoiceprintComputationActivity(
            meetingID: meetingID, totalRecordings: recordings.count, completedRecordings: 0
        )
        defer { voiceprintComputation = nil }
        for recording in recordings {
            if Task.isCancelled { outcome.cancelled = true; return outcome }
            guard let meeting = meetings.first(where: { $0.id == meetingID }) else {
                outcome.skippedRecordings += 1
                continue
            }
            // The generation the turns below belong to; nil for a legacy
            // recording diarized before generations existed.
            let generation = currentDiarizationGeneration(meetingID: meetingID, recordingID: recording.id)
            let turns = meeting.diarizationTurns.filter { $0.sourceRecordingID == recording.id }
            do {
                let raw = try await extractor.voiceEmbeddings(
                    for: turns, recording: recording,
                    progressHandler: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard self?.voiceprintComputation?.meetingID == meetingID else { return }
                            self?.voiceprintComputation?.progress = progress
                        }
                    }
                )
                try Task.checkCancellation()
                guard !raw.isEmpty else {
                    outcome.skippedRecordings += 1
                    voiceprintComputation?.completedRecordings += 1
                    continue
                }
                let embeddings = raw.map { speaker, value in
                    MeetingVoiceEmbedding(
                        meetingID: meetingID, sourceRecordingID: recording.id, temporarySpeakerID: speaker,
                        vector: value.vector, speechDuration: value.speechDuration, diarizationGeneration: generation
                    )
                }.sorted { $0.temporarySpeakerID < $1.temporarySpeakerID }
                // Written only while `generation` is still the recording's
                // current one (`.sourceDiarizationReplaced`: re-diarized
                // during the run, skipped; `.sourceMeetingGone`: deleted).
                let result = try await store.replaceMeetingVoiceEmbeddings(
                    meetingID: meetingID, sourceRecordingID: recording.id, generation: generation, with: embeddings
                )
                switch result {
                case .saved: outcome.recordingsWithNewEmbeddings += 1
                case .sourceDiarizationReplaced, .sourceMeetingGone, .sourceVoiceNoLongerNamed:
                    outcome.skippedRecordings += 1
                }
            } catch is CancellationError {
                outcome.cancelled = true
                return outcome
            } catch {
                if Task.isCancelled { outcome.cancelled = true; return outcome }
                errorMessage = "No se pudieron calcular las huellas. \(error.localizedDescription)"
                outcome.skippedRecordings += 1
            }
            voiceprintComputation?.completedRecordings += 1
        }
        meetingVoiceEmbeddings[meetingID] = (try? await store.meetingVoiceEmbeddings(meetingID: meetingID)) ?? []
        // Voiceprints for the voices the owner already named.
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return outcome }
        let embeddedRecordings = Set((meetingVoiceEmbeddings[meetingID] ?? []).map(\.sourceRecordingID))
        for assignment in meeting.speakerPersonAssignments where assignment.basis == .userConfirmed
            && recordings.contains(where: { $0.id == assignment.sourceRecordingID })
            && embeddedRecordings.contains(assignment.sourceRecordingID) {
            if Task.isCancelled { outcome.cancelled = true; break }
            guard let personID = meeting.participants.first(where: { $0.id == assignment.meetingParticipantID })?.personID
            else { continue }
            if await recordVoiceprint(
                meetingID: meetingID, sourceRecordingID: assignment.sourceRecordingID,
                temporarySpeakerID: assignment.canonicalTemporarySpeakerID, personID: personID
            ) {
                outcome.voiceprintsCreated += 1
            }
        }
        return outcome
    }

    /// The owner deletes a person's voiceprints; names already given stay.
    func deleteVoiceprints(personID: UUID) async {
        guard let store = voiceprintStore else { return }
        do {
            try await store.deleteVoiceprints(personID: personID)
            voiceprints = try await store.voiceprints()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Five seconds of the voice: from the start of its longest turn.
    func playVoiceClip(meetingID: UUID, voice: MeetingVoice, duration: TimeInterval = 5) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }),
              let recording = meeting.audioRecordings.first(where: { $0.id == voice.sourceRecordingID }) else { return }
        let raw = VoiceNaming.rawSpeakers(of: voice, in: meeting)
        guard let turn = meeting.diarizationTurns
            .filter({ $0.sourceRecordingID == voice.sourceRecordingID && raw.contains($0.temporarySpeakerID) })
            .max(by: { ($0.endTime - $0.startTime) < ($1.endTime - $1.startTime) }) else { return }
        playback.stop()
        let activityID = UUID()
        playbackActivityID = activityID
        playingRecordingID = recording.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, self.playbackActivityID == activityID else { return }
            self.stopPlayback()
        }
        do {
            let fileURL = try validatedAudioURL(for: recording)
            defer {
                if playbackActivityID == activityID {
                    playbackActivityID = nil
                    playingRecordingID = nil
                }
            }
            try await playback.play(fileURL: fileURL, startTime: turn.startTime)
        } catch {
            playingRecordingID = nil
            errorMessage = error.localizedDescription
        }
    }

    private func makePerson(displayName: String) -> Person? {
        let normalizedName = displayName
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !normalizedName.isEmpty, normalizedName.count <= 120 else {
            errorMessage = "Enter a person name between 1 and 120 characters."
            return nil
        }
        return Person(displayName: normalizedName)
    }

    private func linkSpeaker(
        in meeting: inout Meeting,
        sourceRecordingID: UUID,
        temporarySpeakerID: String,
        personID: UUID
    ) -> Bool {
        let rawIdentifiers = Set(meeting.diarizationTurns.compactMap { turn in
            turn.sourceRecordingID == sourceRecordingID ? turn.temporarySpeakerID : nil
        })
        let canonicalIdentifier = SpeakerClusterResolver().canonicalTemporarySpeakerID(
            for: temporarySpeakerID,
            meetingID: meeting.id,
            sourceRecordingID: sourceRecordingID,
            corrections: meeting.speakerClusterCorrections
        )
        let canonicalIdentifiers = Set(rawIdentifiers.map {
            SpeakerClusterResolver().canonicalTemporarySpeakerID(
                for: $0,
                meetingID: meeting.id,
                sourceRecordingID: sourceRecordingID,
                corrections: meeting.speakerClusterCorrections
            )
        })
        guard canonicalIdentifiers.contains(canonicalIdentifier) else {
            errorMessage = "That temporary speaker no longer exists in this recording."
            return false
        }

        let participant: MeetingParticipant
        if let existing = meeting.participants.first(where: { $0.personID == personID }) {
            participant = existing
        } else {
            participant = MeetingParticipant(meetingID: meeting.id, personID: personID)
            meeting.participants.append(participant)
        }
        let replacedParticipantIDs = Set(meeting.speakerPersonAssignments.compactMap { assignment in
            assignment.sourceRecordingID == sourceRecordingID
                && assignment.canonicalTemporarySpeakerID == canonicalIdentifier
                ? assignment.meetingParticipantID
                : nil
        })
        meeting.speakerPersonAssignments.removeAll {
            $0.sourceRecordingID == sourceRecordingID
                && $0.canonicalTemporarySpeakerID == canonicalIdentifier
        }
        meeting.speakerPersonAssignments.append(MeetingSpeakerPersonAssignment(
            meetingID: meeting.id,
            meetingParticipantID: participant.id,
            sourceRecordingID: sourceRecordingID,
            canonicalTemporarySpeakerID: canonicalIdentifier
        ))
        let activeParticipantIDs = Set(
            meeting.speakerPersonAssignments.map(\.meetingParticipantID)
        )
        meeting.participants.removeAll { existing in
            replacedParticipantIDs.contains(existing.id)
                && existing.id != participant.id
                && !activeParticipantIDs.contains(existing.id)
        }
        // A named voice is a voice: «No es una voz» / «Ahora no» no longer apply.
        let named = MeetingVoice(sourceRecordingID: sourceRecordingID, speakerID: canonicalIdentifier)
        meeting.voiceNamingDecisions.removeAll { $0.kind != .distinctVoices && $0.concerns(named) }
        meeting.updatedAt = .now
        return true
    }

    /// Context for a new meeting from the work agenda only: the Company OS
    /// feed when it is in use, otherwise the Mac calendars marked as work.
    func calendarContext(at date: Date = .now) async -> CalendarMeetingContext? {
        if case .companyOS = upcomingSource {
            let candidates = allUpcomingEvents.map {
                CalendarEventSelector.Candidate(
                    title: $0.title, startDate: $0.startDate, endDate: $0.endDate,
                    isAllDay: false, attendeeNames: $0.attendeeNames, attendeeEmails: $0.attendeeEmails
                )
            }
            guard let selected = CalendarEventSelector.select(candidates, at: date) else { return nil }
            return CalendarMeetingContext(
                eventTitle: selected.title, attendeeNames: selected.attendeeNames,
                attendeeEmails: selected.attendeeEmails
            )
        }
        return await calendarContextProvider.currentMeetingContext(at: date, calendarIDs: workCalendarIDs)
    }

    func startMeeting(
        title: String,
        captureSystemAudio: Bool = true,
        plannedAttendeePersonIDs: [UUID] = [],
        contextTerms: [String] = [],
        attendeeEmails: [String] = [],
        calendarEvent: MeetingCalendarEvent? = nil
    ) async {
        // Refused here, before anything opens, whoever asks: the buttons are
        // also disabled, but a second click can arrive before they are.
        guard startingMeeting == nil, activeSession == nil else { return }
        let attempt = UUID()
        startingMeeting = StartingMeeting(id: attempt, title: title)
        // Taken now: another event's button may change it while this one starts.
        let templateID = pendingTemplateID
        stopPlayback()
        let permission = await audio.requestPermission()
        guard isCurrentStart(attempt) else { return }
        guard permission == .granted else {
            endStart(attempt)
            errorMessage = AudioRecordingError.permissionDenied.localizedDescription
            return
        }
        var session = RecordingSession(
            title: title,
            captureSystemAudio: captureSystemAudio,
            plannedAttendeePersonIDs: plannedAttendeePersonIDs.filter { id in
                persons.contains { $0.id == id }
            },
            contextTerms: contextTerms,
            attendeeEmails: attendeeEmails,
            calendarEvent: calendarEvent
        )
        do {
            let reference = try audio.start(
                meetingID: session.meeting.id,
                meetingStartDate: session.meeting.startDate
            )
            session.attachAudio(reference)
            if captureSystemAudio {
                startingSession = session
                startingMeeting?.phase = .waitingForSystemAudio(microphoneSince: reference.createdAt)
                do {
                    let systemReference = try await systemAudio.startSystemAudioCapture(
                        meetingID: session.meeting.id,
                        meetingStartDate: session.meeting.startDate
                    )
                    // Cancelled while waiting: `cancelStartingMeeting` already
                    // closed everything, and a newer start may be running.
                    guard isCurrentStart(attempt) else { return }
                    guard systemAudio.isCapturing else {
                        throw SystemAudioCaptureError.captureDidNotBecomeActive
                    }
                    session.attachAudio(systemReference)
                    monitorSystemAudioInterruptions()
                } catch {
                    guard isCurrentStart(attempt) else { return }
                    session.recordCaptureIssue(
                        channel: .systemAudio,
                        kind: .startFailed,
                        message: error.localizedDescription
                    )
                    errorMessage = "The meeting started with microphone only. \(error.localizedDescription)"
                }
            }
            // From here the start can no longer be cancelled: it is being saved.
            startingMeeting?.phase = .finishing
            startingSession = nil
            try await persistMeeting(session.meeting)
            activeSession = session
            endStart(attempt)
            if let templateID,
               let template = availableTemplates.first(where: { $0.id == templateID }) {
                scriptProgress = MeetingScriptProgress(meetingID: session.meeting.id, template: template)
                persistScriptProgress()
            } else {
                scriptProgress = nil
            }
            await load()
            // Stopped while reloading: nothing may start listening now.
            guard activeSession?.meeting.id == session.meeting.id,
                  stoppingMeetingID != session.meeting.id else { return }
            startModelWarmUp()
            liveLanguageAnalysis?.start(
                microphone: session.meeting.audioRecordings.first { $0.channel == .microphone },
                systemAudio: session.meeting.audioRecordings.first { $0.channel == .systemAudio }
            )
        } catch {
            startingMeeting?.phase = .finishing
            audio.stop()
            try? await systemAudio.stopSystemAudioCapture()
            endStart(attempt)
            let files = session.meeting.audioRecordings.map(\.relativePath)
            errorMessage = files.isEmpty ? error.localizedDescription
                : "\(error.localizedDescription) La reunión no se ha guardado y la grabación se ha parado. Lo grabado sigue en la carpeta de audio de TwinVault: \(files.joined(separator: ", "))."
        }
    }

    /// Whether `attempt` is still the start in progress (not cancelled).
    private func isCurrentStart(_ attempt: UUID) -> Bool {
        startingMeeting?.id == attempt && startingMeeting?.phase != .cancelling
    }

    private func endStart(_ attempt: UUID) {
        guard startingMeeting?.id == attempt else { return }
        startingMeeting = nil
        startingSession = nil
    }

    /// What to do with what the microphone recorded before the start was cancelled.
    enum CancelledStartAudio: Equatable { case keep, moveToTrash }

    /// Cancels the start `id`: the microphone closes at once and the system
    /// audio is stopped, or abandoned if macOS has not answered yet. With
    /// `.keep` the recorded part is saved as a short meeting; with
    /// `.moveToTrash` the file goes to the Trash, and if that fails it is kept.
    /// Nothing happens if that start already finished or is being saved.
    func cancelStartingMeeting(id: UUID, recorded: CancelledStartAudio) async {
        guard let starting = startingMeeting, starting.id == id, starting.canBeCancelled else { return }
        guard var session = startingSession else {
            // Nothing is open yet: macOS is still asking about the microphone.
            endStart(id)
            return
        }
        startingMeeting?.phase = .cancelling
        audio.stop()
        var trashFailure: String?
        if recorded == .moveToTrash {
            try? await systemAudio.stopSystemAudioCapture()
            do {
                for recording in session.meeting.audioRecordings {
                    try fileOperations.trashItem(validatedAudioURL(for: recording))
                }
                endStart(id)
                return
            } catch AudioPlaybackError.fileMissing {
                endStart(id)   // nothing was written
                return
            } catch {
                trashFailure = error.localizedDescription
            }
        }
        session.recordCaptureIssue(
            channel: .systemAudio, kind: .startFailed,
            message: "Cancelaste el inicio antes de que el audio del sistema estuviera listo."
        )
        // The normal close: it saves the meeting with its microphone audio and,
        // if saving fails, the session stays on screen to try again.
        scriptProgress = nil
        activeSession = session
        endStart(id)
        await stopMeeting()
        if let trashFailure {
            errorMessage = "No se pudo mover el audio a la Papelera, así que se ha guardado como reunión. \(trashFailure)"
        }
    }

    func updateNote(_ text: String) {
        activeSession?.updateNote(text)
    }

    /// False when there is nothing to mark: not recording, or the meeting is
    /// already being closed and the mark would not be saved.
    @discardableResult
    func markImportant() -> Bool {
        guard let activeSession, activeSession.meeting.id != stoppingMeetingID else { return false }
        self.activeSession?.markImportant()
        return true
    }

    /// Asks the main window for the «New Meeting» form (⌃⌥⌘N). It only opens
    /// the form; recording still needs «Start Recording».
    func requestNewMeeting(now: Date = .now) {
        guard canRequestNewMeeting else { return }
        newMeetingRequestedAt = now
        newMeetingRequested = true
    }

    /// Not while recording, nor between «Start Recording» and the meeting
    /// being active. Also what the buttons that start a recording look at.
    var canRequestNewMeeting: Bool { activeSession == nil && startingMeeting == nil }

    /// True once per request, so only one window shows the form. A request
    /// nobody took within a few seconds, or that finds a dialog open, is
    /// dropped: the form never appears later by surprise.
    func takeNewMeetingRequest(hasOpenDialog: Bool = false, now: Date = .now) -> Bool {
        defer { newMeetingRequested = false }
        return newMeetingRequested && canRequestNewMeeting && !hasOpenDialog
            && abs(now.timeIntervalSince(newMeetingRequestedAt)) < 5
    }

    func toggleScriptItem(_ index: Int) {
        guard let start = activeSession?.meeting.startDate else { return }
        scriptProgress?.toggle(index, elapsed: Date.now.timeIntervalSince(start))
        persistScriptProgress()
    }

    /// `typing: true` while the owner writes (every keystroke): the change is
    /// kept in memory at once and written to disk after a short pause.
    func setScriptNote(_ note: String, at index: Int, typing: Bool = false) {
        scriptProgress?.setNote(note, at: index)
        persistScriptProgress(debounce: typing)
    }

    /// Writes `<vault>/scripts/<meetingID>.json` atomically, so a crash in the
    /// middle of a meeting keeps the boxes and notes up to the last change.
    func persistScriptProgress(debounce: Bool = false) {
        scriptSaveTask?.cancel()
        scriptSaveTask = nil
        guard let progress = scriptProgress, let paths = vaultPaths else { return }
        guard debounce else {
            writeScriptProgress(progress, paths: paths)
            return
        }
        scriptSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.writeScriptProgress(progress, paths: paths)
        }
    }

    private func writeScriptProgress(_ progress: MeetingScriptProgress, paths: VaultPaths) {
        do {
            try MeetingScriptStore.save(progress, paths: paths)
            scriptSaveFailed = false
        } catch {
            if !scriptSaveFailed { errorMessage = "The script checklist could not be saved. It is kept in memory until the meeting stops." }
            scriptSaveFailed = true
        }
    }

    /// Script progress saved with a past meeting, if any.
    func savedScriptProgress(for meetingID: UUID) -> MeetingScriptProgress? {
        guard let paths = vaultPaths else { return nil }
        return MeetingScriptStore.load(meetingID: meetingID, paths: paths)
    }

    func stopMeeting() async {
        guard var session = activeSession, session.meeting.id != stoppingMeetingID else { return }
        let meetingID = session.meeting.id
        stoppingMeetingID = meetingID
        defer { if stoppingMeetingID == meetingID { stoppingMeetingID = nil } }
        audio.stop()
        systemAudioMonitoringTask?.cancel()
        systemAudioMonitoringTask = nil
        do {
            try await systemAudio.stopSystemAudioCapture()
        } catch {
            session.recordCaptureIssue(
                channel: .systemAudio,
                kind: .finalizationFailed,
                message: error.localizedDescription
            )
            errorMessage = error.localizedDescription
        }
        if let liveLanguageAnalysis {
            pendingLanguageEvidence.merge(await liveLanguageAnalysis.finish()) { _, new in new }
        }
        session.stop()
        if automaticProcessingEnabled { session.queueAutomaticProcessing() }
        for recording in session.meeting.audioRecordings {
            do {
                let metadata = try await audioAssetInspector.metadata(
                    for: recording,
                    in: audioDirectory
                )
                session.finalizeAudio(recordingID: recording.id, metadata: metadata)
            } catch {
                session.recordCaptureIssue(
                    channel: recording.channel,
                    kind: .metadataInspectionFailed,
                    message: error.localizedDescription
                )
                if errorMessage == nil {
                    errorMessage = "The meeting was saved, but some audio metadata is unavailable. \(error.localizedDescription)"
                }
            }
        }
        scriptSaveTask?.cancel()
        scriptSaveTask = nil
        if let progress = scriptProgress, let paths = vaultPaths {
            do { try MeetingScriptStore.save(progress, paths: paths) } catch {
                errorMessage = "The meeting was saved, but the script checklist could not be saved."
            }
        }
        do {
            try await persistMeeting(session.meeting)
            activeSession = nil
            scriptProgress = nil
            await load()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if automaticProcessingEnabled {
            startAutomaticProcessing(meetingID: session.meeting.id)
        }
        await checkCalendarEvent(meetingID: session.meeting.id)
    }

    // MARK: - Calendar event check at Stop (Phase 3)

    /// Another calendar event that fits the finished recording clearly better
    /// than the one chosen at start, per meeting. In memory: a suggestion,
    /// never applied by itself.
    private(set) var calendarEventSuggestions: [UUID: CalendarEventSelector.Candidate] = [:]
    /// After «Cambiar»: what the owner should know (for example that the
    /// transcript used the previous names).
    private(set) var calendarRelinkNotices: [UUID: String] = [:]

    /// Compares the recording's real span with the work-calendar events
    /// around it (`CalendarEventRelinkAdvisor`).
    func checkCalendarEvent(meetingID: UUID) async {
        guard !workCalendarIDs.isEmpty,
              let meeting = meetings.first(where: { $0.id == meetingID }),
              meeting.status == .completed, !meeting.isApproved,
              let end = meeting.endDate else { return }
        let events = await calendarContextProvider.pastEvents(
            from: meeting.startDate.addingTimeInterval(-2 * 60 * 60),
            to: end.addingTimeInterval(2 * 60 * 60),
            calendarIDs: workCalendarIDs
        )
        if let suggestion = CalendarEventRelinkAdvisor.suggestion(
            recordingStart: meeting.startDate, recordingEnd: end,
            chosen: meeting.calendarEvent, candidates: events
        ) {
            calendarEventSuggestions[meetingID] = suggestion
        }
    }

    /// «No»: the suggestion goes away.
    func dismissCalendarEventSuggestion(meetingID: UUID) {
        calendarEventSuggestions[meetingID] = nil
    }

    func dismissCalendarRelinkNotice(meetingID: UUID) {
        calendarRelinkNotices[meetingID] = nil
    }

    /// «Cambiar»: relinks the meeting to `event` (title, attendees, e-mails,
    /// planned attendees) through the normal meeting update, so the
    /// fingerprints follow. Refused on approved meetings. A transcription
    /// already made is not re-run; the notice says re-transcribing would use
    /// the new names. Returns whether the change was saved.
    @discardableResult
    func relinkMeeting(meetingID: UUID, to event: CalendarEventSelector.Candidate) async -> Bool {
        guard activeWork(for: meetingID) == nil else {
            errorMessage = "Espera a que termine lo que se está haciendo con esta reunión."
            return false
        }
        let persons = persons
        let transcribed = SendableFlag()
        do {
            try await updateMeeting(meetingID) { meeting in
                if try meeting.relink(to: event, persons: persons) { transcribed.set() }
            }
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        calendarEventSuggestions[meetingID] = nil
        let title = (event.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        calendarRelinkNotices[meetingID] = transcribed.value
            ? "Enlazada a «\(title)». La transcripción ya hecha usó el vocabulario anterior; si la vuelves a transcribir usará los nombres de este evento."
            : "Enlazada a «\(title)»."
        await load()
        return true
    }

    /// Completes recoverability metadata for historical local evidence without
    /// changing or uploading any source file. Successful assets are persisted
    /// even when another historical file is no longer available.
    func completeLocalEvidence(meetingID: UUID) async {
        guard evidenceBackfillMeetingID == nil,
              let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        evidenceBackfillMeetingID = meetingID
        defer { evidenceBackfillMeetingID = nil }

        // Hashing an hour of audio takes a while: compute the metadata first,
        // then apply only those deltas (per recording) to the meeting as
        // stored then, so edits made meanwhile are kept.
        // Each result is kept with the full reference it was computed from:
        // it is applied only if the stored reference is still identical
        // (same id, path, channel, format, workspace, meeting, offset and
        // creation date), never to another file that reuses the id.
        var rebuilt: [UUID: (reference: AudioRecordingReference, metadata: AudioAssetMetadata)] = [:]
        var failures: [String] = []
        for recording in meeting.audioRecordings where recording.assetMetadata == nil {
            do {
                rebuilt[recording.id] = (recording, try await audioAssetInspector.metadata(for: recording, in: audioDirectory))
            } catch {
                failures.append("\(recording.channel.displayName): \(error.localizedDescription)")
            }
        }
        let metadataByRecording = rebuilt
        let recordingIDs = meeting.audioRecordings.map(\.id)

        do {
            let changed = SendableFlag()
            try await updateMeeting(meetingID) { stored in
                for recordingID in recordingIDs {
                    let versionCount = stored.transcriptionVersions.count
                    stored.preserveLegacyTranscriptIfNeeded(for: recordingID)
                    if stored.transcriptionVersions.count != versionCount { changed.set() }
                }
                for (recordingID, computed) in metadataByRecording {
                    // Only fills metadata that is still missing, on the very
                    // reference it was computed from.
                    let metadata = computed.metadata
                    guard let index = stored.audioRecordings.firstIndex(where: { $0.id == recordingID }),
                          stored.audioRecordings[index] == computed.reference,
                          stored.audioRecordings[index].assetMetadata == nil else { continue }
                    stored.audioRecordings[index].assetMetadata = metadata
                    stored.evidenceRepairRecords.append(EvidenceRepairRecord(
                        meetingID: stored.id,
                        recordingID: recordingID,
                        action: .rebuiltAudioMetadata,
                        previousMetadata: nil,
                        resultingMetadata: metadata
                    ))
                    changed.set()
                }
                if changed.value { stored.updatedAt = .now }
            }
            if changed.value { await load() }
            if !failures.isEmpty {
                errorMessage = "Some historical audio metadata could not be recovered. "
                    + failures.joined(separator: " ")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func certifyTranscriptionReview(meetingID: UUID, versionID: UUID) async {
        guard var meeting = meetings.first(where: { $0.id == meetingID }),
              meeting.transcriptionVersions.contains(where: { $0.id == versionID }) else {
            errorMessage = "That transcription version is no longer available."
            return
        }
        do {
            try meeting.certifyTranscriptionReview(versionID: versionID)
            try await persistMeeting(meeting)
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// «Dar por buena»: reviewed, transcript certified and queued for Core.
    /// Nothing is saved unless every publishable transcription version ends
    /// up certified intact (see `Meeting.approve`). Returns whether the
    /// approval was saved; the reason for a refusal goes to `errorMessage`.
    ///
    /// Refused while anything that can change the reviewable content works
    /// on the meeting: recording, deletion, automatic processing, manual
    /// transcription or diarization, evidence repair (`activeWork(for:)`).
    @discardableResult
    func approveMeeting(
        meetingID: UUID, recordingNotified: Bool? = nil, coreChoice: MeetingApproval.CoreChoice = .keepLocal
    ) async -> Bool {
        guard var meeting = meetings.first(where: { $0.id == meetingID }) else { return false }
        guard activeWork(for: meetingID) == nil else {
            errorMessage = MeetingApprovalError.meetingBusy.localizedDescription
            return false
        }
        do {
            try meeting.approve(recordingNotified: recordingNotified, coreChoice: coreChoice)
            try await persistMeeting(meeting)
            await load()
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        await sendApprovedMeetingsToCore()
        return true
    }

    /// «Enviar el resumen» on a meeting given for good that stayed on this Mac.
    func sendSummaryToCore(meetingID: UUID, recordingNotified: Bool) async {
        guard activeWork(for: meetingID) == nil, !deletingMeetingIDs.contains(meetingID) else {
            errorMessage = MeetingApprovalError.meetingBusy.localizedDescription
            return
        }
        do {
            try await updateMeeting(meetingID) { try $0.chooseSummaryOnly(recordingNotified: recordingNotified) }
            await load()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        await sendApprovedMeetingsToCore()
    }

    /// «No enviar» on a meeting that was waiting to be sent.
    func cancelSendingToCore(meetingID: UUID) async {
        do {
            try await updateMeeting(meetingID) { try $0.cancelSending() }
        } catch {
            errorMessage = error.localizedDescription
        }
        await load()
    }

    /// How the last attempt to send to Core ended (nil: the sender is off or has not run).
    private(set) var coreDeliveryStop: CoreDeliverySender.StopReason?

    /// Sends the approved meetings waiting for Core, oldest first. Does nothing (and touches
    /// nothing) unless the sender was switched on explicitly (`CoreDeliverySettings`) and the key
    /// is in the Keychain.
    func sendApprovedMeetingsToCore() async {
        guard CoreDeliverySettings.load().isEnabled else { return }
        // A request made while a drain runs (a «Volver a enviar», a new approval) is not lost:
        // the running drain goes round once more when it finishes.
        await coreDrains.run { await self.drainCoreQueueOnce() }
    }

    @ObservationIgnored private let coreDrains = CoalescingRunner()

    private func drainCoreQueueOnce() async {
        var settings = CoreDeliverySettings.load()
        guard settings.isEnabled else { return }
        settings.installationID = CoreDeliverySettings.installationID()
        let sender = CoreDeliverySender(settings: settings, keys: CoreIntakeKeychain(), transport: URLSessionCoreIntakeTransport(),
                                        passes: CoreIntakeKeychain())
        let connection = settings.connectionID, address = settings.intakeURL
        let all = (try? await repository.meetings()) ?? meetings
        let allIDs = Set(all.map(\.id))
        // A meeting being deleted, deleted, with a durable deletion plan (prepared, committed or
        // held) or while the cleanup record is unreadable is neither sent nor written
        // (`CoreDeliveryHold`); only the delivery fields of a still-current approval are written,
        // atomically, so edits made meanwhile survive.
        let cleanup = pendingFileCleanup
        let hold: @Sendable () async -> CoreDeliveryHold = { await self.coreDeliveryHold(cleanup) }
        let skipping: @Sendable () async -> Set<UUID> = {
            // Switched off, or the connection changed, while this drain waits: nothing more leaves.
            let latest = CoreDeliverySettings.load()
            guard latest.isEnabled, latest.connectionID == connection, latest.intakeURL == address else { return allIDs }
            let current = await hold()
            return current.all ? allIDs : current.meetingIDs
        }
        let store = RepositoryCoreDeliveryStore(
            repository: repository,
            isBlocked: { await hold().blocks($0) },
            durableHold: { CoreDeliveryHold.derive(inMemory: [], cleanup: cleanup.loadRecord()).blocks($0) }
        )
        // R15: only what the owner chose to send. Approvals from before the choice existed stay here.
        let chosen = all.filter { $0.approval?.coreChoice == .summaryOnly }
        let report = await sender.drain(chosen, store: store, skipping: skipping)
        coreDeliveryStop = report.stop
        if !report.sent.isEmpty || !report.rejected.isEmpty || !report.reconcile.isEmpty || report.stop != .finished {
            await load()
        }
    }

    /// Why an approved meeting waiting for Core is held, for the meeting page; nil when it is not.
    /// The part of `CoreDeliveryHold` that lasts (a deletion plan or an unreadable record).
    func coreDeliveryHoldReason(for meetingID: UUID) -> CoreDeliveryHoldReason? {
        if pendingFileCleanupUnreadable { return .unreadableCleanupRecord }
        if meetingIDsWithDeletionPlan.contains(meetingID) { return .pendingCleanup }
        let settings = CoreDeliverySettings.load()
        if settings.isEnabled, let since = settings.sendsApprovedSince,
           let approval = meetings.first(where: { $0.id == meetingID })?.approval, approval.coreChoice == .summaryOnly,
           approval.approvedAt < since {
            return .approvedBeforeSwitchOn
        }
        return nil
    }

    /// What the Core sender must leave alone now: deletions in flight, done or with cancelled work
    /// still running, plus the durable deletion plans read afresh from the cleanup record.
    private func coreDeliveryHold(_ cleanup: PendingFileCleanup) -> CoreDeliveryHold {
        CoreDeliveryHold.derive(
            inMemory: deletingMeetingIDs.union(deletedMeetingIDs).union(lingeringWorkMeetingIDs),
            cleanup: cleanup.loadRecord()
        )
    }

    /// «Volver a enviar» (`MeetingApproval.canSendToCoreAgain`): a version Core withdrew goes
    /// again as a supersede of it; a package TwinVault could not send is built again. Not for
    /// content refusals (change the meeting and approve it again), Core's other versions
    /// (reconciled in Company OS) or `idempotency_conflict` (its package is kept to inspect).
    func retryCoreDelivery(meetingID: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }),
              case let .approved(approval) = meeting.approvalState,
              approval.canSendToCoreAgain,
              !deletingMeetingIDs.contains(meetingID), !deletedMeetingIDs.contains(meetingID),
              !lingeringWorkMeetingIDs.contains(meetingID),
              !coreDeliveryHold(pendingFileCleanup).blocks(meetingID) else { return }
        let identity = approval.coreIdentity
        do {
            try await updateMeeting(meetingID) { stored in
                guard var current = stored.currentApproval(identity), current.canSendToCoreAgain else {
                    throw CoreDeliveryUnchanged()
                }
                if current.coreDelivery == .reconcile, let withdrawn = current.corePublicationID {
                    // Core withdrew that version: the new package supersedes it explicitly.
                    current.supersedesCorePublicationID = withdrawn
                    current.corePublicationID = nil
                }
                current.coreDelivery = .pending
                current.corePackage = nil
                current.coreRejection = nil
                stored.approval = current
            }
            await load()
        } catch is CoreDeliveryUnchanged {
            await load()
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        await sendApprovedMeetingsToCore()
    }

    /// Whether «Dar por buena» is available now: the meeting itself can be
    /// approved and nothing is working on it.
    func canApproveMeeting(_ meetingID: UUID) -> Bool {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return false }
        return meeting.canBeApproved && activeWork(for: meetingID) == nil
    }

    /// Whether transcript corrections on `recordingID` must wait: that
    /// channel is being transcribed again (manually, as part of the whole
    /// meeting, or by the automatic chain), and its segments are about to be
    /// replaced by new ones with new ids, which would orphan a correction.
    func isSegmentEditingBlocked(meetingID: UUID, recordingID: UUID?) -> Bool {
        if processingMeetingID == meetingID || wholeMeetingRetranscriptionID == meetingID { return true }
        guard let recordingID else { return false }
        if let activity = transcriptionActivity, activity.meetingID == meetingID, activity.recordingID == recordingID {
            return true
        }
        return transcriptionTaskMeetingID == meetingID && queuedRetranscriptionRecordingID == recordingID
    }

    /// Whether a meeting is being deleted right now. While it is, nothing
    /// may start or be saved for it (see `deleteMeeting`).
    func isDeletingMeeting(_ meetingID: UUID) -> Bool {
        deletingMeetingIDs.contains(meetingID)
    }

    /// Whatever is working on `meetingID` right now, most important first,
    /// or nil when nothing is. Used to block approval and deletion and to show
    /// the progress outside the technical details.
    func activeWork(for meetingID: UUID) -> MeetingActiveWork? {
        if activeSession?.meeting.id == meetingID { return .recording }
        if deletingMeetingIDs.contains(meetingID) { return .deleting }
        return workInProgress(on: meetingID)
    }

    /// Processing, transcription, diarization or evidence work on the
    /// meeting, ignoring recording and deletion.
    private func workInProgress(on meetingID: UUID) -> MeetingActiveWork? {
        if processingMeetingID == meetingID { return .automaticProcessing }
        if let activity = voiceprintComputation, activity.meetingID == meetingID {
            return .computingVoiceprints(activity)
        }
        if summarizingMeetingID == meetingID || summaryTaskMeetingID == meetingID { return .summarizing }
        if let activity = transcriptionActivity, activity.meetingID == meetingID {
            return .transcribing(activity)
        }
        if let activity = diarizationActivity, activity.meetingID == meetingID {
            return .diarizing(activity)
        }
        if transcribingMeetingID == meetingID || transcriptionTaskMeetingID == meetingID {
            return .transcribing(nil)
        }
        if diarizationTaskMeetingID == meetingID { return .diarizing(nil) }
        if evidenceBackfillMeetingID == meetingID || evidenceRepairMeetingID == meetingID {
            return .evidenceMaintenance
        }
        return nil
    }

    /// Whether a meeting can be deleted now: not while it records, is
    /// already being deleted or its evidence is being repaired. Transcription
    /// and diarization do not block it: `deleteMeeting` cancels them first.
    func canDeleteMeeting(_ meetingID: UUID) -> Bool {
        switch activeWork(for: meetingID) {
        case .recording, .deleting, .evidenceMaintenance: false
        case .none, .automaticProcessing, .transcribing, .diarizing, .summarizing, .computingVoiceprints: true
        }
    }

    /// Cancels the background tasks that work on `meetingID` and waits until
    /// they have finished, so none of them can save the meeting afterwards.
    ///
    /// Waits at most `deletionWorkTimeout`. Returns false when the work did
    /// not stop in time (a model that ignores cancellation); then writes for
    /// that meeting stay blocked (`lingeringWorkMeetingIDs`) until the work
    /// really ends, so its late result cannot be saved either. The wait
    /// itself never hangs on the cancelled task: it races it with a timer.
    private func cancelAndAwaitWork(on meetingID: UUID) async -> Bool {
        var pending: [Task<Void, Never>] = []
        if transcriptionTaskMeetingID == meetingID, let task = transcriptionTask {
            task.cancel()
            pending.append(task)
        }
        if diarizationTaskMeetingID == meetingID, let task = diarizationTask {
            task.cancel()
            pending.append(task)
        }
        if voiceprintComputation?.meetingID == meetingID, let task = voiceprintComputationTask {
            task.cancel()
            pending.append(task)
        }
        if summaryTaskMeetingID == meetingID, let task = summaryTask {
            task.cancel()
            pending.append(task)
        }
        if summaryShareActivity?.meetingID == meetingID, let task = summaryShareTask {
            task.cancel()
            pending.append(task)
        }
        guard !pending.isEmpty else { return true }
        let allDone = Task { for task in pending { await task.value } }
        let finished = await Self.race(allDone, timeout: deletionWorkTimeout)
        if !finished {
            lingeringWorkMeetingIDs.insert(meetingID)
            Task { @MainActor [weak self] in
                await allDone.value
                self?.lingeringWorkMeetingIDs.remove(meetingID)
            }
        }
        return finished
    }

    /// True if `task` finished before `timeout`. Returns at the latest after
    /// `timeout`, whatever the task does.
    private static func race(_ task: Task<Void, Never>, timeout: Duration) async -> Bool {
        let once = OSAllocatedUnfairLockBox<Bool>(false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            @Sendable func finish(_ value: Bool) {
                var first = false
                _ = once.update { done in
                    first = !done
                    return true
                }
                if first { continuation.resume(returning: value) }
            }
            Task {
                await task.value
                finish(true)
            }
            Task {
                try? await Task.sleep(for: timeout)
                finish(false)
            }
        }
    }

    /// The only way AppModel writes a meeting. A meeting being deleted or
    /// already deleted in this run is never written again, so a task that
    /// finishes late cannot recreate it pointing at deleted audio.
    private func persistMeeting(_ meeting: Meeting, with person: Person? = nil) async throws {
        guard !deletingMeetingIDs.contains(meeting.id), !deletedMeetingIDs.contains(meeting.id),
              !lingeringWorkMeetingIDs.contains(meeting.id) else {
            throw MeetingDeletionError.meetingDeleted
        }
        if let person {
            // One transaction: what the Core sender recorded for the same approval is kept.
            do {
                _ = try await repository.save(person, andUpdateMeeting: meeting.id) { stored in
                    let approval = meeting.approval?.keepingCoreDelivery(of: stored.approval)
                    stored = meeting
                    stored.approval = approval
                }
            } catch MeetingRepositoryError.meetingNotFound {
                try await repository.save(person, and: meeting)   // a new meeting: nothing recorded to keep
            }
        } else {
            // Atomic: a copy taken before the Core sender recorded a receipt (or a refusal) for
            // this same approval must not undo it.
            do {
                _ = try await repository.updateMeeting(id: meeting.id) { stored in
                    let approval = meeting.approval?.keepingCoreDelivery(of: stored.approval)
                    stored = meeting
                    stored.approval = approval
                }
            } catch MeetingRepositoryError.meetingNotFound {
                try await repository.save(meeting)   // a new meeting: nothing recorded to keep
            }
        }
    }

    /// Atomic read-modify-write of the stored meeting (see
    /// `MeetingRepository.update`), so work that took a long time (a model
    /// run) applies only its own result to the current meeting instead of
    /// saving a copy taken before it started and losing edits made meanwhile.
    /// Refused like `persistMeeting` for meetings being or already deleted.
    @discardableResult
    private func updateMeeting(
        _ meetingID: UUID,
        _ transform: @Sendable (inout Meeting) throws -> Void
    ) async throws -> Meeting? {
        guard !deletingMeetingIDs.contains(meetingID), !deletedMeetingIDs.contains(meetingID),
              !lingeringWorkMeetingIDs.contains(meetingID) else {
            throw MeetingDeletionError.meetingDeleted
        }
        await lockMeetingWrites()
        defer { unlockMeetingWrites() }
        do {
            return try await repository.updateMeeting(id: meetingID, transform)
        } catch MeetingRepositoryError.meetingNotFound {
            return nil
        }
    }

    /// Like `updateMeeting`, for accepting a new diarization of a recording
    /// (`MeetingRepository.acceptDiarization`).
    @discardableResult
    private func acceptDiarization(
        _ meetingID: UUID,
        recordingID: UUID,
        expected: UUID?,
        newGeneration: UUID,
        _ change: @Sendable (inout Meeting) throws -> Void
    ) async throws -> Meeting? {
        guard !deletingMeetingIDs.contains(meetingID), !deletedMeetingIDs.contains(meetingID),
              !lingeringWorkMeetingIDs.contains(meetingID) else {
            throw MeetingDeletionError.meetingDeleted
        }
        await lockMeetingWrites()
        defer { unlockMeetingWrites() }
        do {
            return try await repository.acceptDiarization(
                meetingID: meetingID, recordingID: recordingID,
                expectedGeneration: expected, newGeneration: newGeneration, change
            )
        } catch MeetingRepositoryError.meetingNotFound {
            return nil
        }
    }

    private func lockMeetingWrites() async {
        guard meetingWriteLocked else {
            meetingWriteLocked = true
            return
        }
        await withCheckedContinuation { meetingWriteWaiters.append($0) }
    }

    private func unlockMeetingWrites() {
        if meetingWriteWaiters.isEmpty {
            meetingWriteLocked = false
        } else {
            meetingWriteWaiters.removeFirst().resume()
        }
    }

    /// Deletes a meeting after the owner confirmed twice. Nothing is lost by
    /// mistake: a folder with the meeting data (JSON) and a copy of its audio
    /// goes to the macOS Trash first, and only if that works is the meeting
    /// removed from the database and its audio files from the vault.
    ///
    /// Work on the meeting is stopped first: it is marked as being deleted (so
    /// nothing new starts and no write is saved), its transcription or
    /// diarization tasks are cancelled and awaited, and only if nothing is
    /// still working on it does the deletion go ahead.
    func deleteMeeting(meetingID: UUID) async {
        guard meetings.contains(where: { $0.id == meetingID }) else { return }
        guard canDeleteMeeting(meetingID) else {
            errorMessage = "No se puede borrar una reunión mientras se graba, se borra o se repara su audio."
            return
        }
        deletingMeetingIDs.insert(meetingID)
        defer { deletingMeetingIDs.remove(meetingID) }
        let previousError = errorMessage
        let stopped = await cancelAndAwaitWork(on: meetingID)
        // Writes refused while the cancelled work wound down are expected.
        if errorMessage == MeetingDeletionError.meetingDeleted.localizedDescription {
            errorMessage = previousError
        }
        guard stopped else {
            errorMessage = "No se ha borrado nada: el trabajo en curso con esta reunión no se ha detenido a tiempo. "
                + "Sus cambios no se guardarán; inténtalo de nuevo cuando termine."
            return
        }
        guard workInProgress(on: meetingID) == nil, activeSession?.meeting.id != meetingID else {
            errorMessage = "No se ha borrado nada: la reunión todavía se está procesando. Inténtalo cuando termine."
            return
        }
        // The copy for the Trash is taken after the work stopped, from the
        // stored meeting, so it is the final state.
        let stored: Meeting?
        do { stored = try await repository.meeting(id: meetingID) } catch {
            errorMessage = "No se ha borrado nada: \(error.localizedDescription)"
            return
        }
        guard let meeting = stored ?? meetings.first(where: { $0.id == meetingID }) else { return }
        let files = FileManager.default
        await recoverPendingDeletions()
        await retryPendingFileCleanupFromStore()

        // Order of a deletion (each step is durable before the next one):
        // 0. the cleanup record must be readable, or nothing is deleted;
        // 1. a `prepared` plan (meeting id and its files) is written to it;
        // 2. a copy goes to the Trash;
        // 3. the meeting leaves the database;
        // 4. the plan is marked `committed`;
        // 5. the files are removed; the plan is dropped and what could not be
        //    removed stays listed as pending.
        // If the app quits anywhere, `recoverPendingDeletions()` cancels the
        // plan (meeting still stored; at most a duplicate copy stays in the
        // Trash) or finishes the cleanup (meeting gone).
        let cleanup = pendingFileCleanup
        if cleanup.loadRecord() == .unreadable {
            pendingFileCleanupUnreadable = true
            errorMessage = "No se ha borrado nada: el registro de limpieza (\(cleanup.storeURL.path) o \(cleanup.plansURL.path)) no se puede leer, "
                + "así que no se podría anotar qué archivos quedan. Revísalo o apártalo e inténtalo de nuevo."
            return
        }

        // Everything personal that lives outside the database: audio files
        // and the script notes sidecar (`scripts/<id>.json`).
        var leftovers: [URL] = []
        for recording in meeting.audioRecordings {
            // Already gone, or a reference outside the audio folder that is
            // never touched: nothing to copy or remove.
            if let url = try? validatedAudioURL(for: recording) { leftovers.append(url) }
        }
        if let paths = vaultPaths {
            let script = MeetingScriptStore.progressURL(paths, meetingID: meeting.id)
            if files.fileExists(atPath: script.path) { leftovers.append(script) }
        }
        do {
            try cleanup.prepareDeletion(
                meetingID: meetingID, recordingIDs: meeting.audioRecordings.map(\.id), urls: leftovers
            )
        } catch {
            errorMessage = "No se ha borrado nada: no se ha podido anotar el plan de borrado. \(error.localizedDescription)"
            return
        }
        if interrupted(.prepared) { return }

        do {
            let staging = files.temporaryDirectory.appending(path: "TwinVault-\(UUID().uuidString)")
            defer {
                // Only an empty temporary folder can be left here: the copy
                // itself was moved to the Trash or nothing was deleted.
                try? files.removeItem(at: staging)
            }
            let safeTitle = String(meeting.title.map { "/:\\".contains($0) ? "-" : $0 }.prefix(80))
            let day = meeting.startDate.formatted(.iso8601.year().month().day())
            let folder = staging.appending(path: "TwinVault · \(safeTitle) · \(day)")
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(meeting).write(to: folder.appending(path: "reunion.json"))
            if let source = meeting.importedSource {
                try encoder.encode(source).write(to: folder.appending(path: "origen-importado.json"))
            }
            for url in leftovers {
                let name = url.pathExtension == "json" && url.deletingLastPathComponent().lastPathComponent == "scripts"
                    ? "guion.json" : url.lastPathComponent
                // Read through the safe chain: a file reached through a link
                // (a linked `audio`/`scripts` folder, or the file itself) is
                // not copied, so no outside data ends up in the copy; it is
                // not removed either (the removal refuses it too).
                try copyVaultFile(url, to: folder.appending(path: name))
            }
            try fileOperations.trashItem(folder)
            if interrupted(.trashed) { return }
            try await repository.delete(id: meetingID)
            deletedMeetingIDs.insert(meetingID)
        } catch {
            try? cleanup.cancelDeletion(meetingID: meetingID)
            errorMessage = "No se ha borrado nada: \(error.localizedDescription)"
            return
        }
        if interrupted(.deletedFromDatabase) { return }
        // If this write fails the plan stays `prepared`; with the meeting
        // gone, recovery still finishes the cleanup.
        try? cleanup.commitDeletion(meetingID: meetingID)
        if interrupted(.committed) { return }

        // Remove the vault files one by one; whatever fails stays pending.
        var failed: [URL] = []
        var failures: [String] = []
        let plan = cleanup.plans().first { $0.meetingID == meetingID }
        let trustedAncestor = vaultPaths?.trustedAncestor
        // Files kept without removal: no fingerprint could prove them, or
        // left under a temporary name. Never removed; shown to the owner.
        var held: [URL] = []
        var strandedOriginals: Set<URL> = []
        for url in leftovers {
            do {
                if let removeItem = fileOperations.removeItem {
                    try removeItem(url)
                } else {
                    let entry = cleanup.relativeEntry(for: url)
                    let known = entry.flatMap { plan?.fingerprint(for: $0) }
                    // Never removed without an identity: a placeholder with
                    // no hash only lets the removal report links (refused)
                    // or a regular file (changed, then held).
                    let expected = known ?? PendingFileCleanup.FileFingerprint(path: entry ?? url.lastPathComponent, stat())
                    let outcome = PendingFileCleanup.removeRegularFile(
                        named: url.lastPathComponent, in: url.deletingLastPathComponent(),
                        trustedAncestor: trustedAncestor, expected: expected
                    )
                    switch outcome {
                    case .removed, .absent: break
                    case .changed where known == nil:
                        held.append(url)
                        failures.append("\(url.lastPathComponent): no se ha podido comprobar que sea el archivo de la reunión; se conserva.")
                    case .stranded(let temporary):
                        held.append(url.deletingLastPathComponent().appending(path: temporary))
                        strandedOriginals.insert(url)
                        throw SafeRemovalError(outcome: outcome)
                    default: throw SafeRemovalError(outcome: outcome)
                    }
                }
            } catch {
                failed.append(url)
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
            if interrupted(.removedFile) { return }
        }
        var recordNote = ""
        // A stranded file is held under its temporary name; its original
        // name now belongs to another file and is not listed.
        failed.removeAll { strandedOriginals.contains($0) }
        do { try cleanup.finishDeletion(meetingID: meetingID, failed: failed, held: held) } catch {
            // The plan is still in the record: the next launch or deletion
            // finishes it, failed files included.
            recordNote = "El plan de borrado sigue anotado y se completará al abrir TwinVault o en el próximo borrado. "
        }
        refreshPendingFileCleanup(cleanup)
        if !failed.isEmpty || !held.isEmpty || !failures.isEmpty {
            // Retryable files are retried; held ones never are: the owner
            // has to review and remove them, so the message says which.
            var message = "La reunión se ha borrado de TwinVault y hay una copia en la Papelera, pero el borrado no está completo: "
                + "quedan \(failed.count + held.count) archivo(s) con audio o notas en el Mac. "
            if !failed.isEmpty {
                message += "\(failed.count) se volverá(n) a intentar borrar al abrir TwinVault y en el próximo borrado. "
            }
            if !held.isEmpty {
                message += "\(held.count) se conserva(n) sin borrar porque no se ha podido comprobar que sean de esta reunión; "
                    + "no se reintentará(n): revísalo(s) y bórralo(s) a mano: "
                    + held.map { $0.standardizedFileURL.path }.joined(separator: ", ") + ". "
            }
            errorMessage = message + recordNote + failures.joined(separator: " ")
        }
        await load()
    }

    /// Copies a vault file read through `PendingFileCleanup.openRegularFile`
    /// (no link followed from the trusted ancestor). Returns false, copying
    /// nothing, if it is absent or reached through a link.
    @discardableResult
    private func copyVaultFile(_ url: URL, to destination: URL) throws -> Bool {
        switch PendingFileCleanup.openRegularFile(
            named: url.lastPathComponent, in: url.deletingLastPathComponent(),
            trustedAncestor: vaultPaths?.trustedAncestor
        ) {
        case .success(let descriptor):
            let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
            return true
        case .failure(let error):
            if case .failed(let code) = error.value {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            return false
        }
    }

    func runEvidenceHealthCheck(meetingID: UUID) async {
        guard evidenceAuditMeetingID == nil,
              let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        evidenceAuditMeetingID = meetingID
        defer { evidenceAuditMeetingID = nil }
        evidenceHealthReports[meetingID] = await evidenceHealthAuditor.audit(
            meeting: meeting,
            audioDirectory: audioDirectory,
            now: .now
        )
    }

    /// Applies only repairs explicitly classified as safe by the local health
    /// report. Changed or missing audio is never accepted or replaced here.
    func repairSafeEvidenceIssues(meetingID: UUID) async {
        guard evidenceRepairMeetingID == nil,
              let meeting = meetings.first(where: { $0.id == meetingID }),
              let report = evidenceHealthReports[meetingID] else { return }
        evidenceRepairMeetingID = meetingID
        defer { evidenceRepairMeetingID = nil }

        let outcome = await evidenceRepairer.repairSafeIssues(
            in: meeting,
            identifiedBy: report,
            audioDirectory: audioDirectory,
            now: .now
        )
        do {
            if !outcome.repairedRecordingIDs.isEmpty {
                // Apply only the repair's deltas (metadata of the repaired
                // recordings and their new repair records) to the meeting as
                // stored now, never the copy the repairer worked on.
                let repaired = Set(outcome.repairedRecordingIDs)
                let originalRecordIDs = Set(meeting.evidenceRepairRecords.map(\.id))
                let metadata = Dictionary(
                    outcome.meeting.audioRecordings.compactMap { recording in
                        repaired.contains(recording.id) ? recording.assetMetadata.map { (recording.id, $0) } : nil
                    },
                    uniquingKeysWith: { first, _ in first }
                )
                let records = outcome.meeting.evidenceRepairRecords.filter {
                    !originalRecordIDs.contains($0.id) && repaired.contains($0.recordingID)
                }
                // The references the repairer computed from: a result is
                // applied only while the stored reference is still identical.
                let references = Dictionary(
                    meeting.audioRecordings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
                )
                try await updateMeeting(meetingID) { stored in
                    for (recordingID, value) in metadata {
                        guard let index = stored.audioRecordings.firstIndex(where: { $0.id == recordingID }),
                              stored.audioRecordings[index] == references[recordingID],
                              stored.audioRecordings[index].assetMetadata == nil else { continue }
                        stored.audioRecordings[index].assetMetadata = value
                        stored.evidenceRepairRecords.append(
                            contentsOf: records.filter { $0.recordingID == recordingID }
                        )
                    }
                    stored.updatedAt = .now
                }
                await load()
            }
            if !outcome.failures.isEmpty {
                errorMessage = "Some safe evidence repairs could not be completed. "
                    + outcome.failures.map(\.message).joined(separator: " ")
            }
            guard let refreshedMeeting = meetings.first(where: { $0.id == meetingID }) else { return }
            evidenceHealthReports[meetingID] = await evidenceHealthAuditor.audit(
                meeting: refreshedMeeting,
                audioDirectory: audioDirectory,
                now: .now
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func togglePlayback(_ recording: AudioRecordingReference) async {
        if playingRecordingID == recording.id {
            stopPlayback()
            return
        }

        playback.stop()
        do {
            let fileURL = try validatedAudioURL(for: recording)
            let activityID = UUID()
            playbackActivityID = activityID
            playingRecordingID = recording.id
            defer {
                if playbackActivityID == activityID {
                    playbackActivityID = nil
                    playingRecordingID = nil
                }
            }
            try await playback.play(fileURL: fileURL)
        } catch {
            playingRecordingID = nil
            errorMessage = error.localizedDescription
        }
    }

    func stopPlayback() {
        playback.stop()
        playbackActivityID = nil
        playingRecordingID = nil
    }

    func playTranscriptSegment(meetingID: UUID, segmentID: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }),
              let segment = meeting.transcriptSegments.first(where: { $0.id == segmentID }),
              let recordingID = segment.sourceRecordingID,
              let recording = meeting.audioRecordings.first(where: { $0.id == recordingID }) else {
            errorMessage = "The source audio for this transcript segment is unavailable."
            return
        }

        playback.stop()
        do {
            let fileURL = try validatedAudioURL(for: recording)
            let activityID = UUID()
            playbackActivityID = activityID
            playingRecordingID = recording.id
            defer {
                if playbackActivityID == activityID {
                    playbackActivityID = nil
                    playingRecordingID = nil
                }
            }
            try await playback.play(fileURL: fileURL, startTime: segment.startTime)
        } catch {
            playingRecordingID = nil
            errorMessage = error.localizedDescription
        }
    }

    func correctTranscriptSegment(
        meetingID: UUID,
        segmentID: UUID,
        correctedText: String
    ) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }),
              let segment = meeting.transcriptSegments.first(where: { $0.id == segmentID }) else {
            errorMessage = "That transcript segment no longer exists."
            return
        }
        guard !isSegmentEditingBlocked(meetingID: meetingID, recordingID: segment.sourceRecordingID) else {
            errorMessage = TranscriptionCommitError.channelBeingTranscribed.localizedDescription
            return
        }
        let normalizedText = correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedText.isEmpty, normalizedText.count <= 10_000 else {
            errorMessage = "Enter corrected text between 1 and 10,000 characters."
            return
        }

        let existingText = TranscriptTextResolver().text(
            for: segment,
            corrections: meeting.transcriptCorrections
        )
        guard normalizedText != existingText else { return }

        let correction = normalizedText == segment.text ? nil : TranscriptSegmentCorrection(
            meetingID: meetingID,
            transcriptSegmentID: segmentID,
            transcriptionID: segment.transcriptionID,
            transcriptionVersion: segment.transcriptionVersion,
            originalText: segment.text,
            correctedText: normalizedText
        )
        do {
            try await updateMeeting(meetingID) { meeting in
                meeting.transcriptCorrections.removeAll { $0.transcriptSegmentID == segmentID }
                if let correction { meeting.transcriptCorrections.append(correction) }
                meeting.invalidateTranscriptReview(for: segment)
                meeting.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func resetTranscriptCorrection(meetingID: UUID, segmentID: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }),
              let segment = meeting.transcriptSegments.first(where: { $0.id == segmentID }) else {
            return
        }
        guard meeting.transcriptCorrections.contains(where: { $0.transcriptSegmentID == segmentID }) else { return }
        guard !isSegmentEditingBlocked(meetingID: meetingID, recordingID: segment.sourceRecordingID) else {
            errorMessage = TranscriptionCommitError.channelBeingTranscribed.localizedDescription
            return
        }
        do {
            try await updateMeeting(meetingID) { meeting in
                meeting.transcriptCorrections.removeAll { $0.transcriptSegmentID == segmentID }
                meeting.invalidateTranscriptReview(for: segment)
                meeting.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// What a `transcribe` run ended with (Phase 5: the chain merges the
    /// cross-channel analysis after both channels).
    enum TranscriptionRunOutcome: Equatable, Sendable {
        case notStarted
        /// `reportedNotice`: the run already reported an outcome, so a later
        /// cross-channel analysis error is not reported on top of it.
        case completed(reportedNotice: Bool)
        case failed
        case cancelled
    }

    /// `crossChannelAnalysis: false` leaves the alignment to the caller
    /// (the automatic chain runs it once, after both channels).
    /// `engineFinished` is called as soon as the speech engine returns, so
    /// the next job can use the engine while this result is saved.
    @discardableResult
    func transcribe(
        meetingID: UUID,
        recordingID: UUID,
        profileID: String? = nil,
        crossChannelAnalysis: Bool = true,
        engineFinished: (@MainActor () -> Void)? = nil
    ) async -> TranscriptionRunOutcome {
        guard transcriptionActivity == nil, !deletingMeetingIDs.contains(meetingID) else { return .notStarted }
        guard var meeting = meetings.first(where: { $0.id == meetingID }),
              let recording = meeting.audioRecordings.first(where: { $0.id == recordingID }) else {
            errorMessage = LocalTranscriptionError.noRecording.localizedDescription
            return .notStarted
        }

        guard let profile = transcriptionPolicy.profile(id: profileID),
              let speechToText = speechToTextProviders[profile.providerIdentifier] else {
            errorMessage = "The selected transcription profile is unavailable."
            return .notStarted
        }

        meeting.preserveLegacyTranscriptIfNeeded(for: recordingID)
        let automatic = automaticVocabulary(for: meeting)
        let vocabulary = automatic.map {
            ContextualVocabularyBuilder.Result(terms: $0.terms, candidateCount: $0.candidateCount)
        } ?? contextualVocabulary(for: meeting)
        let vocabularySources = automatic?.parameters ?? [:]
        let previousVersion = meeting.latestTranscriptionVersion(for: recordingID)
        let run = TranscriptionVersion(
            transcriptionID: previousVersion?.transcriptionID ?? UUID(),
            meetingID: meetingID,
            sourceRecordingID: recordingID,
            version: (previousVersion?.version ?? 0) + 1,
            status: .processing,
            profileIdentifier: profile.id,
            requestedLocaleIdentifiers: profile.localeIdentifiers,
            engines: [TranscriptionEngineMetadata(providerIdentifier: speechToText.identifier)]
        )

        let activityID = UUID()
        transcriptionActivity = TranscriptionActivity(
            id: activityID,
            meetingID: meetingID,
            recordingID: recordingID,
            profileName: profile.displayName,
            progress: TranscriptionProgress(stage: .preparingModel)
        )
        defer {
            if transcriptionActivity?.id == activityID {
                transcriptionActivity = nil
            }
        }
        do {
            // Start and end are applied to the meeting as stored at that
            // moment, never by saving the copy taken here: edits made while
            // the model runs (notes, title, other channels) are kept.
            let started = try await updateMeeting(meetingID) { stored in
                stored.preserveLegacyTranscriptIfNeeded(for: recordingID)
                stored.transcriptionVersions.append(run)
                stored.updatedAt = .now
            }
            // Corrections of this channel when the run started: if they change
            // meanwhile, the new segments are not swapped in silently.
            let correctionsAtStart = started.map { Self.corrections(of: recordingID, in: $0) } ?? []
            await load()
            let releaseEngine: @MainActor () -> Void = { [weak self] in
                guard let engineFinished else { return }
                if self?.transcriptionActivity?.id == activityID { self?.transcriptionActivity = nil }
                engineFinished()
            }
            let rawOutput: TranscriptionOutput
            do {
                rawOutput = try await speechToText.transcribe(TranscriptionRequest(
                meetingID: meetingID,
                recordings: [recording],
                localeIdentifiers: profile.localeIdentifiers,
                contextualTerms: vocabulary.terms,
                precomputedLanguageEvidence: pendingLanguageEvidence[recordingID],
                progressHandler: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard self?.transcriptionActivity?.id == activityID else { return }
                        self?.transcriptionActivity?.progress = progress
                    }
                }
                ))
                releaseEngine()
            } catch {
                releaseEngine()
                throw error
            }
            try Task.checkCancellation()
            // Fix 2: likely Whisper hallucinations (repeated short phrases
            // without voice activity, text after the call ended) are removed
            // before saving, counted and kept as silent review intervals.
            // The diarization turns are re-read now: a diarization accepted
            // while this ran (they run side by side) adds voice evidence.
            let currentTurns = ((try? await repository.meeting(id: meetingID)) ?? started ?? meeting)
                .diarizationTurns
            let filter = SilenceHallucinationFilter.apply(
                segments: rawOutput.segments,
                speechWindows: rawOutput.speechActivity,
                detectedTurns: rawOutput.detectedTurns,
                diarizationTurns: currentTurns,
                channel: recording.channel,
                recordingDuration: recording.assetMetadata?.duration,
                meetingID: meetingID,
                recordingID: recordingID
            )
            let output = TranscriptionOutput(
                segments: filter.segments,
                reviewIntervals: (rawOutput.reviewIntervals + filter.reviewIntervals).sorted { $0.startTime < $1.startTime },
                unavailableLocaleIdentifiers: rawOutput.unavailableLocaleIdentifiers,
                engines: rawOutput.engines.map { $0.adding(parameters: filter.parameters) },
                speechActivity: rawOutput.speechActivity,
                detectedTurns: rawOutput.detectedTurns
            )
            let assignedSegments = output.segments
                .sorted(by: TranscriptSegment.stableOrder)
                .enumerated()
                .map { sequence, segment in
                    segment.assigned(
                        transcriptionID: run.transcriptionID,
                        transcriptionVersion: run.version,
                        sequenceNumber: sequence
                    )
                }
            let engines = output.engines.map {
                $0.adding(parameters: [
                    "contextualTermCount": String(vocabulary.terms.count),
                    "contextualTermsTruncated": String(vocabulary.isTruncated)
                ].merging(vocabularySources) { current, _ in current })
            }
            let reviewIntervals = output.reviewIntervals
            let localeIdentifiers = profile.localeIdentifiers
            try await updateMeeting(meetingID) { meeting in
                guard Self.corrections(of: recordingID, in: meeting) == correctionsAtStart else {
                    throw TranscriptionCommitError.correctionsChangedDuringRun
                }
                if let runIndex = meeting.transcriptionVersions.firstIndex(where: { $0.id == run.id }) {
                    meeting.transcriptionVersions[runIndex].status = .completed
                    meeting.transcriptionVersions[runIndex].engines = engines
                    meeting.transcriptionVersions[runIndex].segments = assignedSegments
                    meeting.transcriptionVersions[runIndex].completedAt = .now
                }
                // Fix 4: a summary written before this run keeps the revision
                // it came from, so it shows as outdated once replaced.
                meeting.stampSummaryProvenanceBeforeTranscriptChange()
                meeting.transcriptSegments.removeAll { $0.sourceRecordingID == recordingID }
                meeting.transcriptSegments.append(contentsOf: assignedSegments)
                meeting.transcriptSegments.sort(by: TranscriptSegment.stableOrder)
                meeting.transcriptReviewIntervals.removeAll { $0.sourceRecordingID == recordingID }
                meeting.transcriptReviewIntervals.append(contentsOf: reviewIntervals)
                // Recomputed for the whole meeting: either channel may change it.
                meeting.transcriptReviewIntervals.removeAll { $0.reason == .possibleMicrophoneEcho }
                meeting.transcriptReviewIntervals.append(contentsOf: ShortCatalanEchoMarker.reviewIntervals(in: meeting))
                meeting.crossChannelTranscriptFindings = CrossChannelTranscriptReconciler().findings(
                    meetingID: meeting.id,
                    recordings: meeting.audioRecordings,
                    segments: meeting.transcriptSegments,
                    alignment: meeting.channelAlignmentEstimate
                )
                meeting.transcriptionLocaleIdentifiers = localeIdentifiers
                meeting.updatedAt = .now
            }
            await load()
            var crossChannelAnalysisError: String?
            if crossChannelAnalysis {
                do {
                    try await updateAlignmentAndFindings(meetingID: meetingID)
                } catch {
                    crossChannelAnalysisError = Self.crossChannelAnalysisMessage(error)
                }
            }
            if !output.unavailableLocaleIdentifiers.isEmpty {
                let labels = output.unavailableLocaleIdentifiers.map(Self.languageLabel).joined(separator: ", ")
                report("Transcription completed, but these language models were unavailable: \(labels). You can try again later.")
            } else if let notice = Self.reviewNotice(for: reviewIntervals) {
                report(notice, kind: .reviewIntervalsPresent)
            } else if let crossChannelAnalysisError {
                report(crossChannelAnalysisError)
            } else {
                return .completed(reportedNotice: false)
            }
            return .completed(reportedNotice: true)
        } catch is CancellationError {
            await finishTranscriptionVersion(
                meetingID: meetingID,
                versionID: run.id,
                status: .cancelled,
                failureDescription: nil
            )
            return .cancelled
        } catch TranscriptionCommitError.correctionsChangedDuringRun {
            let message = TranscriptionCommitError.correctionsChangedDuringRun.localizedDescription
            await finishTranscriptionVersion(
                meetingID: meetingID, versionID: run.id, status: .failed, failureDescription: message
            )
            report(message, kind: .stageFailed)
            return .failed
        } catch {
            if Task.isCancelled {
                await finishTranscriptionVersion(
                    meetingID: meetingID,
                    versionID: run.id,
                    status: .cancelled,
                    failureDescription: nil
                )
                return .cancelled
            }
            await finishTranscriptionVersion(
                meetingID: meetingID,
                versionID: run.id,
                status: .failed,
                failureDescription: error.localizedDescription
            )
            report(error.localizedDescription, kind: .stageFailed)
            return .failed
        }
    }

    /// The notice a finished transcription raises for its review intervals,
    /// or nil. Silent intervals (`Reason.isSilent`: short Catalan checks,
    /// unverified minor languages, removed hallucinations, possible echo)
    /// never raise one: in particular short Catalan never shows the
    /// «Catalan was detected…» dialog.
    nonisolated static func reviewNotice(for intervals: [TranscriptReviewInterval]) -> String? {
        let loud = intervals.filter { !$0.reason.isSilent }
        if loud.contains(where: { $0.reason == .regionalLanguageVerificationFailed }) {
            return "Transcription completed. Catalan was detected, but its verification pass returned no replacement; the fast transcript was retained and marked for review."
        }
        if loud.contains(where: { $0.reason == .languageMismatchUnresolved }) {
            return "Transcripción terminada. Algunos tramos salieron en inglés aunque se hablaba español o catalán y la segunda pasada no los mejoró: se conservan y quedan marcados para revisar."
        }
        if !loud.isEmpty {
            return "Transcription completed, but some long audio intervals contain no transcript. They are marked for review and must not be treated as complete evidence."
        }
        return nil
    }

    private static func crossChannelAnalysisMessage(_ error: any Error) -> String {
        "The transcript was saved, but cross-channel analysis could not finish. \(error.localizedDescription)"
    }

    /// The corrections attached to segments of `recordingID`, by id.
    nonisolated private static func corrections(of recordingID: UUID, in meeting: Meeting) -> [TranscriptSegmentCorrection] {
        let segmentIDs = Set(meeting.transcriptSegments.filter { $0.sourceRecordingID == recordingID }.map(\.id))
        return meeting.transcriptCorrections
            .filter { segmentIDs.contains($0.transcriptSegmentID) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private func finishTranscriptionVersion(
        meetingID: UUID,
        versionID: UUID,
        status: TranscriptionVersion.Status,
        failureDescription: String?
    ) async {
        do {
            try await updateMeeting(meetingID) { persisted in
                guard let index = persisted.transcriptionVersions.firstIndex(where: { $0.id == versionID }) else {
                    return
                }
                persisted.transcriptionVersions[index].status = status
                persisted.transcriptionVersions[index].completedAt = .now
                persisted.transcriptionVersions[index].failureDescription = failureDescription
                persisted.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func startTranscription(
        meetingID: UUID,
        recordingID: UUID,
        profileID: String? = nil
    ) {
        guard transcriptionTask == nil, transcriptionActivity == nil,
              diarizationTask == nil, diarizationActivity == nil,
              !deletingMeetingIDs.contains(meetingID) else { return }
        transcriptionTaskMeetingID = meetingID
        queuedRetranscriptionRecordingID = recordingID
        transcriptionTask = Task { @MainActor [weak self] in
            defer {
                self?.transcriptionTask = nil
                self?.transcriptionTaskMeetingID = nil
                self?.queuedRetranscriptionRecordingID = nil
            }
            await self?.transcribe(
                meetingID: meetingID,
                recordingID: recordingID,
                profileID: profileID
            )
        }
    }

    func transcribeMeeting(meetingID: UUID, profileID: String? = nil) async {
        guard transcriptionActivity == nil, transcribingMeetingID == nil,
              let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        guard transcriptionPolicy.profile(id: profileID) != nil else {
            errorMessage = "The selected transcription profile is unavailable."
            return
        }

        transcribingMeetingID = meetingID
        wholeMeetingRetranscriptionID = meetingID
        defer {
            transcribingMeetingID = nil
            wholeMeetingRetranscriptionID = nil
        }
        var skippedChannels: [String] = []
        let recordings = meeting.audioRecordings.sorted {
            if $0.channel == $1.channel { return $0.createdAt < $1.createdAt }
            return $0.channel == .microphone
        }

        for recording in recordings {
            do {
                try Task.checkCancellation()
                guard try await containsSpeech(recording) else {
                    try await clearTranscript(for: recording, meetingID: meetingID)
                    skippedChannels.append(recording.channel.displayName)
                    continue
                }
                await transcribe(
                    meetingID: meetingID,
                    recordingID: recording.id,
                    profileID: profileID
                )
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        if !skippedChannels.isEmpty, errorMessage == nil {
            errorMessage = "No se detectó voz en: \(skippedChannels.joined(separator: ", ")). Ese canal se ha omitido sin perder nada."
        }
    }

    func startMeetingTranscription(meetingID: UUID, profileID: String? = nil) {
        guard transcriptionTask == nil, transcriptionActivity == nil,
              transcribingMeetingID == nil,
              diarizationTask == nil, diarizationActivity == nil,
              !deletingMeetingIDs.contains(meetingID) else { return }
        errorMessage = nil
        transcriptionTaskMeetingID = meetingID
        transcriptionTask = Task { @MainActor [weak self] in
            defer {
                self?.transcriptionTask = nil
                self?.transcriptionTaskMeetingID = nil
            }
            await self?.transcribeMeeting(meetingID: meetingID, profileID: profileID)
        }
    }

    func startChannelAnalysis(meetingID: UUID) {
        guard transcriptionTask == nil, transcriptionActivity == nil,
              transcribingMeetingID == nil,
              diarizationTask == nil, diarizationActivity == nil,
              !deletingMeetingIDs.contains(meetingID) else { return }
        errorMessage = nil
        transcriptionTaskMeetingID = meetingID
        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.transcribingMeetingID = meetingID
            defer {
                self.transcribingMeetingID = nil
                self.transcriptionTask = nil
                self.transcriptionTaskMeetingID = nil
            }
            do {
                try await self.updateAlignmentAndFindings(meetingID: meetingID)
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelTranscription() {
        transcriptionTask?.cancel()
    }

    func diarizeSystemAudio(meetingID: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        guard let recording = meeting.audioRecordings.first(where: { $0.channel == .systemAudio }) else {
            if diarizationProvider == nil {
                report("Local speaker diarization is unavailable.", kind: .diarizationUnavailable)
            } else {
                report("System audio is required for this first speaker-diarization phase.")
            }
            return
        }
        await diarizeRecording(meetingID: meetingID, recordingID: recording.id)
    }

    /// Recordings whose speakers are separated: system audio (when present)
    /// and the microphone whenever it holds transcribed speech, so two people
    /// sharing one room are not collapsed into a single «Micrófono» speaker.
    static func diarizableRecordings(in meeting: Meeting) -> [AudioRecordingReference] {
        meeting.audioRecordings
            .filter { recording in
                switch recording.channel {
                case .systemAudio: true
                case .microphone:
                    meeting.transcriptSegments.contains { $0.sourceRecordingID == recording.id }
                }
            }
            .sorted {
                if $0.channel == $1.channel { return $0.createdAt < $1.createdAt }
                return $0.channel == .microphone
            }
    }

    /// Manual «Detect speakers»: every diarizable channel, one after another.
    func diarizeMeeting(meetingID: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        guard diarizationProvider != nil else {
            report("Local speaker diarization is unavailable.", kind: .diarizationUnavailable)
            return
        }
        let recordings = Self.diarizableRecordings(in: meeting)
        guard !recordings.isEmpty else {
            report("Transcribe the meeting first: speakers are separated on channels with speech.")
            return
        }
        for recording in recordings {
            if Task.isCancelled { return }
            await diarizeRecording(meetingID: meetingID, recordingID: recording.id)
        }
    }

    func diarizeRecording(
        meetingID: UUID,
        recordingID: UUID,
        expectedSpeakerCount: Int? = nil
    ) async {
        if let expectedSpeakerCount,
           !DiarizationRequest.supportedSpeakerCounts.contains(expectedSpeakerCount) {
            errorMessage = "El número de personas debe estar entre 1 y \(DiarizationRequest.supportedSpeakerCounts.upperBound)."
            return
        }
        guard diarizationActivity == nil, !deletingMeetingIDs.contains(meetingID),
              let provider = diarizationProvider,
              let meeting = meetings.first(where: { $0.id == meetingID }) else {
            if diarizationProvider == nil {
                report("Local speaker diarization is unavailable.", kind: .diarizationUnavailable)
            }
            return
        }
        guard let recording = meeting.audioRecordings.first(where: { $0.id == recordingID }) else {
            return
        }

        let activityID = UUID()
        diarizationActivity = DiarizationActivity(
            id: activityID,
            meetingID: meetingID,
            progress: DiarizationProgress(stage: .preparingModel)
        )
        defer {
            if diarizationActivity?.id == activityID { diarizationActivity = nil }
        }

        do {
            let request = DiarizationRequest(
                meetingID: meetingID,
                recording: recording,
                expectedSpeakerCount: expectedSpeakerCount,
                progressHandler: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard self?.diarizationActivity?.id == activityID else { return }
                        self?.diarizationActivity?.progress = progress
                    }
                }
            )
            let turns: [DiarizationTurn]
            var voiceEmbeddings: [MeetingVoiceEmbedding]?
            if let embeddingProvider = provider as? any VoiceEmbeddingDiarizationProvider {
                let output = try await embeddingProvider.diarizeWithVoiceEmbeddings(request)
                turns = output.turns
                voiceEmbeddings = output.voiceEmbeddings.map { speaker, value in
                    MeetingVoiceEmbedding(
                        meetingID: meetingID, sourceRecordingID: recording.id, temporarySpeakerID: speaker,
                        vector: value.vector, speechDuration: value.speechDuration
                    )
                }
            } else {
                turns = try await provider.diarize(request)
            }
            try Task.checkCancellation()
            // Applied to the meeting as stored now, not to the copy taken
            // before the model ran: notes, title or other channels edited
            // meanwhile are kept. Only this channel's turns change.
            let recordingID = recording.id
            // A new generation for this run: the save that stores these
            // turns also removes the recording's voiceprints and embeddings
            // of earlier runs, in the same transaction (SQLite `saveMeeting`).
            let generation = UUID()
            // The run is based on the generation the turns had when it
            // started: if another run was accepted meanwhile, this one is
            // refused instead of overwriting it.
            let expectedGeneration = meeting.diarizationGeneration(for: recordingID)
            try await acceptDiarization(
                meetingID, recordingID: recordingID, expected: expectedGeneration, newGeneration: generation
            ) { meeting in
                meeting.diarizationTurns.removeAll { $0.sourceRecordingID == recordingID }
                meeting.diarizationTurns.append(contentsOf: turns)
                // Corrections describe a specific clustering result. A fresh
                // model run must not silently inherit mappings for clusters
                // it recreated.
                meeting.speakerClusterCorrections.removeAll { $0.sourceRecordingID == recordingID }
                meeting.speakerLabels.removeAll { $0.sourceRecordingID == recordingID }
                meeting.speakerPersonAssignments.removeAll { $0.sourceRecordingID == recordingID }
                meeting.voiceNamingDecisions.removeAll { $0.sourceRecordingID == recordingID }
                meeting.diarizationTurns.sort {
                    if $0.startTime == $1.startTime { return $0.endTime < $1.endTime }
                    return $0.startTime < $1.startTime
                }
                meeting.updatedAt = .now
            }
            // The new run's voices replace the old ones (also when this
            // provider gives no embeddings). Never blocks the diarization.
            if let store = voiceprintStore {
                // Refused if another run replaced this one meanwhile.
                _ = try? await store.replaceMeetingVoiceEmbeddings(
                    meetingID: meetingID, sourceRecordingID: recordingID, generation: generation,
                    with: voiceEmbeddings ?? []
                )
                meetingVoiceEmbeddings[meetingID] = try? await store.meetingVoiceEmbeddings(meetingID: meetingID)
            }
            await load()
        } catch is CancellationError {
            // Existing turns remain untouched until a complete run is persisted.
        } catch LocalDiarizationError.noSpeechDetected where recording.channel == .microphone {
            // The microphone transcript keeps its single-channel attribution.
        } catch {
            if Task.isCancelled { return }
            report(error.localizedDescription, kind: .stageFailed)
        }
    }

    func startSystemAudioDiarization(meetingID: UUID) {
        startDiarization(meetingID: meetingID)
    }

    func startDiarization(meetingID: UUID) {
        guard diarizationTask == nil, diarizationActivity == nil,
              transcriptionTask == nil, transcriptionActivity == nil,
              transcribingMeetingID == nil,
              !deletingMeetingIDs.contains(meetingID) else { return }
        errorMessage = nil
        diarizationTaskMeetingID = meetingID
        diarizationTask = Task { @MainActor [weak self] in
            defer {
                self?.diarizationTask = nil
                self?.diarizationTaskMeetingID = nil
            }
            await self?.diarizeMeeting(meetingID: meetingID)
        }
    }

    /// «En la sala éramos N»: separates one channel again with the number of
    /// people the user confirms. Replaces that channel's turns, names and links.
    func startDiarization(meetingID: UUID, recordingID: UUID, speakerCount: Int) {
        guard diarizationTask == nil, diarizationActivity == nil,
              transcriptionTask == nil, transcriptionActivity == nil,
              transcribingMeetingID == nil,
              DiarizationRequest.supportedSpeakerCounts.contains(speakerCount),
              !deletingMeetingIDs.contains(meetingID) else { return }
        errorMessage = nil
        diarizationTaskMeetingID = meetingID
        diarizationTask = Task { @MainActor [weak self] in
            defer {
                self?.diarizationTask = nil
                self?.diarizationTaskMeetingID = nil
            }
            await self?.diarizeRecording(
                meetingID: meetingID,
                recordingID: recordingID,
                expectedSpeakerCount: speakerCount
            )
        }
    }

    func cancelDiarization() {
        diarizationTask?.cancel()
        if processingMeetingID != nil { transcriptionTask?.cancel() }
    }

    func mergeTemporarySpeaker(
        meetingID: UUID,
        sourceRecordingID: UUID,
        sourceTemporarySpeakerID: String,
        into canonicalTemporarySpeakerID: String
    ) async {
        guard var meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        let rawIdentifiers = Set(meeting.diarizationTurns.compactMap { turn in
            turn.sourceRecordingID == sourceRecordingID ? turn.temporarySpeakerID : nil
        })
        guard rawIdentifiers.contains(sourceTemporarySpeakerID),
              rawIdentifiers.contains(canonicalTemporarySpeakerID),
              sourceTemporarySpeakerID != canonicalTemporarySpeakerID else {
            errorMessage = "Only detected speakers from the same recording can be merged."
            return
        }

        let resolver = SpeakerClusterResolver()
        let resolvedSource = resolver.canonicalTemporarySpeakerID(
            for: sourceTemporarySpeakerID,
            meetingID: meetingID,
            sourceRecordingID: sourceRecordingID,
            corrections: meeting.speakerClusterCorrections
        )
        let resolvedExistingTarget = resolver.canonicalTemporarySpeakerID(
            for: canonicalTemporarySpeakerID,
            meetingID: meetingID,
            sourceRecordingID: sourceRecordingID,
            corrections: meeting.speakerClusterCorrections
        )
        let sourceLabel = meeting.speakerLabels.first {
            $0.sourceRecordingID == sourceRecordingID
                && $0.canonicalTemporarySpeakerID == resolvedSource
        }
        let targetLabel = meeting.speakerLabels.first {
            $0.sourceRecordingID == sourceRecordingID
                && $0.canonicalTemporarySpeakerID == resolvedExistingTarget
        }
        if let sourceLabel, sourceLabel.displayName != targetLabel?.displayName {
            errorMessage = "Remove the name from \(sourceLabel.displayName) before merging these speakers."
            return
        }
        let sourcePersonAssignment = meeting.speakerPersonAssignments.first {
            $0.sourceRecordingID == sourceRecordingID
                && $0.canonicalTemporarySpeakerID == resolvedSource
        }
        let targetPersonAssignment = meeting.speakerPersonAssignments.first {
            $0.sourceRecordingID == sourceRecordingID
                && $0.canonicalTemporarySpeakerID == resolvedExistingTarget
        }
        if let sourcePersonAssignment,
           sourcePersonAssignment.meetingParticipantID
            != targetPersonAssignment?.meetingParticipantID {
            errorMessage = "Unlink the confirmed person before merging these speakers."
            return
        }

        var corrections = meeting.speakerClusterCorrections
        corrections.removeAll {
            $0.sourceRecordingID == sourceRecordingID
                && $0.sourceTemporarySpeakerID == sourceTemporarySpeakerID
        }
        let resolvedTarget = SpeakerClusterResolver().canonicalTemporarySpeakerID(
            for: canonicalTemporarySpeakerID,
            meetingID: meetingID,
            sourceRecordingID: sourceRecordingID,
            corrections: corrections
        )
        guard resolvedTarget != sourceTemporarySpeakerID else {
            errorMessage = "That merge would create a circular speaker correction."
            return
        }

        corrections.append(SpeakerClusterCorrection(
            meetingID: meetingID,
            sourceRecordingID: sourceRecordingID,
            sourceTemporarySpeakerID: sourceTemporarySpeakerID,
            canonicalTemporarySpeakerID: resolvedTarget
        ))
        meeting.voiceNamingDecisions = VoiceNaming.decisionsAfterRegrouping(
            in: meeting, recordingID: sourceRecordingID, corrections: corrections
        )
        meeting.speakerClusterCorrections = corrections
        if resolvedSource != resolvedTarget {
            meeting.speakerLabels.removeAll {
                $0.sourceRecordingID == sourceRecordingID
                    && $0.canonicalTemporarySpeakerID == resolvedSource
            }
            meeting.speakerPersonAssignments.removeAll {
                $0.sourceRecordingID == sourceRecordingID
                    && $0.canonicalTemporarySpeakerID == resolvedSource
            }
        }
        meeting.updatedAt = .now
        do {
            try await persistMeeting(meeting)
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func resetSpeakerCorrections(meetingID: UUID, sourceRecordingID: UUID) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        guard meeting.speakerClusterCorrections.contains(where: { $0.sourceRecordingID == sourceRecordingID }) else {
            return
        }
        do {
            try await updateMeeting(meetingID) { meeting in
                meeting.speakerClusterCorrections.removeAll { $0.sourceRecordingID == sourceRecordingID }
                meeting.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func assignTemporarySpeakerName(
        meetingID: UUID,
        sourceRecordingID: UUID,
        temporarySpeakerID: String,
        displayName: String
    ) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        let normalizedName = displayName
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !normalizedName.isEmpty, normalizedName.count <= 80 else {
            errorMessage = "Enter a speaker name between 1 and 80 characters."
            return
        }

        let rawIdentifiers = Set(meeting.diarizationTurns.compactMap { turn in
            turn.sourceRecordingID == sourceRecordingID ? turn.temporarySpeakerID : nil
        })
        let resolver = SpeakerClusterResolver()
        let canonicalIdentifiers = Set(rawIdentifiers.map {
            resolver.canonicalTemporarySpeakerID(
                for: $0,
                meetingID: meetingID,
                sourceRecordingID: sourceRecordingID,
                corrections: meeting.speakerClusterCorrections
            )
        })
        let canonicalIdentifier = resolver.canonicalTemporarySpeakerID(
            for: temporarySpeakerID,
            meetingID: meetingID,
            sourceRecordingID: sourceRecordingID,
            corrections: meeting.speakerClusterCorrections
        )
        guard canonicalIdentifiers.contains(canonicalIdentifier) else {
            errorMessage = "That temporary speaker no longer exists in this recording."
            return
        }

        let label = MeetingSpeakerLabel(
            meetingID: meetingID,
            sourceRecordingID: sourceRecordingID,
            canonicalTemporarySpeakerID: canonicalIdentifier,
            displayName: normalizedName
        )
        do {
            try await updateMeeting(meetingID) { meeting in
                meeting.speakerLabels.removeAll {
                    $0.sourceRecordingID == sourceRecordingID
                        && $0.canonicalTemporarySpeakerID == canonicalIdentifier
                }
                meeting.speakerLabels.append(label)
                meeting.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeTemporarySpeakerName(
        meetingID: UUID,
        sourceRecordingID: UUID,
        temporarySpeakerID: String
    ) async {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        let canonicalIdentifier = SpeakerClusterResolver().canonicalTemporarySpeakerID(
            for: temporarySpeakerID,
            meetingID: meetingID,
            sourceRecordingID: sourceRecordingID,
            corrections: meeting.speakerClusterCorrections
        )
        guard meeting.speakerLabels.contains(where: {
            $0.sourceRecordingID == sourceRecordingID && $0.canonicalTemporarySpeakerID == canonicalIdentifier
        }) else { return }
        do {
            try await updateMeeting(meetingID) { meeting in
                meeting.speakerLabels.removeAll {
                    $0.sourceRecordingID == sourceRecordingID
                        && $0.canonicalTemporarySpeakerID == canonicalIdentifier
                }
                meeting.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Step A automatic post-meeting processing

    /// Starts the automatic chain for a meeting queued at Stop or explicitly resumed.
    func startAutomaticProcessing(meetingID: UUID) {
        guard transcriptionTask == nil, transcriptionActivity == nil,
              transcribingMeetingID == nil, processingMeetingID == nil,
              diarizationTask == nil, diarizationActivity == nil,
              !deletingMeetingIDs.contains(meetingID) else {
            Task { await self.setProcessingState(.interrupted(stage: nil), meetingID: meetingID) }
            return
        }
        transcriptionTaskMeetingID = meetingID
        transcriptionTask = Task { @MainActor [weak self] in
            defer {
                self?.transcriptionTask = nil
                self?.transcriptionTaskMeetingID = nil
            }
            await self?.runAutomaticProcessing(meetingID: meetingID)
        }
    }

    /// Loads already-downloaded transcription models while the meeting is
    /// being recorded, so Stop does not pay the cold Core ML preparation.
    func startModelWarmUp() {
        guard modelWarmUpTask == nil,
              let profile = transcriptionPolicy.profile(id: nil),
              let preparing = speechToTextProviders[profile.providerIdentifier] as? any ModelPreparing else {
            return
        }
        modelPreparation = nil
        modelWarmUpTask = Task(priority: .utility) { @MainActor [weak self] in
            let result = await preparing.prepareLocalModels()
            self?.modelPreparation = result
            self?.modelWarmUpTask = nil
        }
    }

    func cancelAutomaticProcessing() {
        transcriptionTask?.cancel()
    }

    /// Marks chains left active by a previous process (quit or crash) as
    /// interrupted. Called once at launch; never resumes work automatically.
    func recoverInterruptedProcessing() async {
        await load()
        for meeting in meetings where meeting.processingState?.isActive == true
            && meeting.id != processingMeetingID {
            var stage: MeetingProcessingStage?
            if case let .running(current) = meeting.processingState { stage = current }
            await setProcessingState(.interrupted(stage: stage), meetingID: meeting.id)
        }
    }

    /// True when no human review work exists that a model run could replace.
    static func isEligibleForAutomaticProcessing(_ meeting: Meeting) -> Bool {
        guard meeting.status == .completed,
              meeting.transcriptCorrections.isEmpty,
              meeting.transcriptReviewAttestations.isEmpty,
              meeting.speakerClusterCorrections.isEmpty,
              meeting.speakerLabels.isEmpty,
              meeting.speakerPersonAssignments.isEmpty,
              !meeting.transcriptionVersions.contains(where: { $0.status == .reviewed }) else {
            return false
        }
        switch meeting.processingState {
        case .queued, .interrupted, .cancelled: return true
        default: return false
        }
    }

    /// The automatic chain, then the summary draft. The meeting is already
    /// «Lista para revisar» while the summary is written; a summary failure
    /// only adds a warning (`generateSummary(meetingID:automatic:)`).
    func runAutomaticProcessing(meetingID: UUID) async {
        guard await runAutomaticProcessingChain(meetingID: meetingID) else { return }
        guard summaryProvider != nil, !Task.isCancelled,
              let meeting = meetings.first(where: { $0.id == meetingID }),
              meeting.summaryDraft == nil, !meeting.transcriptSegments.isEmpty else { return }
        await generateSummary(meetingID: meetingID, automatic: true)
    }

    /// Returns true when the meeting reached «Lista para revisar».
    ///
    /// Phase 5: the channels' jobs run side by side within
    /// `AutomaticProcessingConcurrency` (speech engine and diarizer each one
    /// job at a time, two model jobs at most): the call is diarized while
    /// the microphone is transcribed, and the microphone is diarized while
    /// the call is transcribed. Results and warnings are merged in the serial
    /// order, so the stored meeting is the one the serial chain produced.
    @discardableResult
    private func runAutomaticProcessingChain(meetingID: UUID) async -> Bool {
        guard processingMeetingID == nil, transcriptionActivity == nil,
              diarizationActivity == nil, !deletingMeetingIDs.contains(meetingID),
              let meeting = meetings.first(where: { $0.id == meetingID }),
              Self.isEligibleForAutomaticProcessing(meeting) else { return false }
        processingMeetingID = meetingID
        processingWarnings = []
        processingJobWarnings = [:]
        if let diarizer = diarizationProvider as? any ModelPreparing,
           !meeting.audioRecordings.isEmpty {
            // Loaded while the microphone is transcribed; used right away.
            Task(priority: .utility) { _ = await diarizer.prepareLocalModels() }
        }
        // §A3 warms the speech models at record start; after a relaunch
        // (resume) they are warmed here instead. No-op when already loaded.
        startModelWarmUp()
        defer {
            processingMeetingID = nil
            processingWarnings = nil
            processingJobWarnings = [:]
            processingStage = nil
            transcribingMeetingID = nil
            runningProcessingStages = []
        }

        let recordings = meeting.audioRecordings.sorted {
            if $0.channel == $1.channel { return $0.createdAt < $1.createdAt }
            return $0.channel == .microphone
        }
        // Resume: a channel whose latest attempt completed is not redone.
        let toTranscribe = recordings.filter {
            meeting.latestTranscriptionVersion(for: $0.id)?.status != .completed
        }
        let toDiarize = diarizationProvider == nil ? [] : recordings
        let stages = toTranscribe.map(Self.transcriptionStage) + toDiarize.map(Self.diarizationStage)
        let run = AutomaticChainRun(stages: stages)
        if let first = run.tracker.currentStage {
            processingStage = first
            await setProcessingState(.running(stage: first), meetingID: meetingID)
        }

        // Speech checks of all channels at once (CPU only, off the main actor).
        let speech = await speechChecks(for: toTranscribe)
        var silent = Set<UUID>()
        for (index, recording) in toTranscribe.enumerated() {
            let job = ProcessingJobContext.Job(canonicalIndex: index, stage: stages[index])
            switch speech[recording.id] {
            case .some(.success(false)):
                silent.insert(recording.id)
                ProcessingJobContext.$current.withValue(job) {
                    report(
                        "No se detectó voz en el \(recording.channel.displayName.lowercased()). Ese canal se ha omitido sin perder nada.",
                        kind: .channelSkippedSilent
                    )
                }
            case let .some(.failure(error)) where !(error is CancellationError):
                ProcessingJobContext.$current.withValue(job) {
                    report(error.localizedDescription, kind: .stageFailed)
                }
            default:
                break
            }
        }
        let silentRecordingIDs = silent
        if Task.isCancelled {
            await setProcessingState(.cancelled(stage: run.tracker.currentStage), meetingID: meetingID)
            return false
        }

        // Jobs, by serial position: transcriptions, then diarizations.
        let limiter = AutomaticProcessingConcurrency.makeLimiter()
        let transcriptionDone = toTranscribe.map { _ in CompletionSignal() }
        var transcriptionIndex: [UUID: Int] = [:]
        for (index, recording) in toTranscribe.enumerated() {
            transcriptionIndex[recording.id] = index
            await limiter.register(index, lane: .speechEngine)
        }
        // The diarizer starts with channels that need no transcript (the
        // call); the microphone waits for its own transcript.
        let diarizationPriority: [Int] = toDiarize.indices.sorted {
            let lhs = toDiarize[$0].channel == .microphone ? 1 : 0
            let rhs = toDiarize[$1].channel == .microphone ? 1 : 0
            return lhs == rhs ? $0 < $1 : lhs < rhs
        }
        for (rank, index) in diarizationPriority.enumerated() {
            await limiter.register(toTranscribe.count + rank, lane: .diarizer)
        }
        let context = AutomaticChainJobs(
            meetingID: meetingID,
            run: run,
            limiter: limiter,
            transcriptionDone: transcriptionDone,
            transcriptionIndex: transcriptionIndex,
            speech: speech,
            silentRecordingIDs: silentRecordingIDs,
            stages: stages
        )
        await withTaskGroup(of: Void.self) { group in
            for (index, recording) in toTranscribe.enumerated() {
                let isLast = index == toTranscribe.count - 1
                group.addTask { [weak self] in
                    await self?.runTranscriptionJob(index, recording: recording, isLast: isLast, context: context)
                }
            }
            for (rank, index) in diarizationPriority.enumerated() {
                let recording = toDiarize[index]
                let canonical = toTranscribe.count + index
                let priority = toTranscribe.count + rank
                group.addTask { [weak self] in
                    await self?.runDiarizationJob(canonical, priority: priority, recording: recording, context: context)
                }
            }
        }

        if Task.isCancelled {
            let stage = run.tracker.currentStage ?? stages.last
            await setProcessingState(.cancelled(stage: stage), meetingID: meetingID)
            return false
        }
        // Deterministic merge: warnings in serial order, whatever finished first.
        for index in processingJobWarnings.keys.sorted() {
            processingWarnings?.append(contentsOf: processingJobWarnings[index] ?? [])
        }
        processingJobWarnings = [:]
        if diarizationProvider == nil,
           let system = recordings.first(where: { $0.channel == .systemAudio }),
           !silentRecordingIDs.contains(system.id) {
            processingStage = .diarizingSystemAudio
            report("Local speaker diarization is unavailable.", kind: .diarizationUnavailable)
        }

        await setProcessingState(
            .readyForReview(warnings: processingWarnings ?? []),
            meetingID: meetingID
        )
        return true
    }

    private func runTranscriptionJob(
        _ index: Int,
        recording: AudioRecordingReference,
        isLast: Bool,
        context: AutomaticChainJobs
    ) async {
        let job = ProcessingJobContext.Job(canonicalIndex: index, stage: context.stages[index])
        await ProcessingJobContext.$current.withValue(job) {
            await transcriptionJobBody(index, recording: recording, context: context)
        }
        await context.transcriptionDone[index].fire()
        guard isLast else { return }
        // The cross-channel analysis, once, after every channel's transcript
        // is saved (the serial chain ran it after the last channel).
        for signal in context.transcriptionDone { await signal.wait() }
        await analyzeChannelsAfterTranscription(
            meetingID: context.meetingID, outcomes: context.run.outcomes, stages: context.stages
        )
    }

    private func transcriptionJobBody(
        _ index: Int,
        recording: AudioRecordingReference,
        context: AutomaticChainJobs
    ) async {
        let limiter = context.limiter
        guard case .some(.success(true)) = context.speech[recording.id] else {
            await limiter.withdraw(index)
            await jobEnded(index, finished: !Task.isCancelled, in: context.run, meetingID: context.meetingID)
            return
        }
        do {
            try await limiter.acquire(index)
        } catch {
            return
        }
        jobStarted(index, in: context.run)
        transcribingMeetingID = context.meetingID
        let outcome = await transcribe(
            meetingID: context.meetingID,
            recordingID: recording.id,
            crossChannelAnalysis: false,
            engineFinished: { Task { await limiter.release(index) } }
        )
        context.run.outcomes[index] = outcome
        await limiter.release(index)
        // A channel whose result was saved (or failed) is done even if the
        // chain is cancelled while the next channel already runs.
        let done: Bool = switch outcome {
        case .completed, .failed: true
        case .notStarted, .cancelled: !Task.isCancelled
        }
        await jobEnded(index, finished: done, in: context.run, meetingID: context.meetingID)
    }

    private func runDiarizationJob(
        _ canonical: Int,
        priority: Int,
        recording: AudioRecordingReference,
        context: AutomaticChainJobs
    ) async {
        let job = ProcessingJobContext.Job(canonicalIndex: canonical, stage: context.stages[canonical])
        await ProcessingJobContext.$current.withValue(job) {
            await diarizationJobBody(canonical, priority: priority, recording: recording, context: context)
        }
    }

    private func diarizationJobBody(
        _ canonical: Int,
        priority: Int,
        recording: AudioRecordingReference,
        context: AutomaticChainJobs
    ) async {
        let limiter = context.limiter
        let meetingID = context.meetingID
        // The microphone is diarized only when it has a transcript.
        if recording.channel == .microphone, let transcribed = context.transcriptionIndex[recording.id] {
            await context.transcriptionDone[transcribed].wait()
        }
        let current = try? await repository.meeting(id: meetingID)
        guard !Task.isCancelled,
              !context.silentRecordingIDs.contains(recording.id),
              let current,
              Self.diarizableRecordings(in: current).contains(where: { $0.id == recording.id }),
              !current.diarizationTurns.contains(where: { $0.sourceRecordingID == recording.id }) else {
            await limiter.withdraw(priority)
            await jobEnded(canonical, finished: !Task.isCancelled, in: context.run, meetingID: meetingID)
            return
        }
        do {
            try await limiter.acquire(priority)
        } catch {
            return
        }
        jobStarted(canonical, in: context.run)
        await diarizeRecording(meetingID: meetingID, recordingID: recording.id)
        await limiter.release(priority)
        await jobEnded(canonical, finished: !Task.isCancelled, in: context.run, meetingID: meetingID)
    }

    private struct SpeechCheck: Sendable {
        let id: UUID
        let hasSpeech: Bool
        let error: (any Error)?
    }

    private func jobStarted(_ index: Int, in run: AutomaticChainRun) {
        run.tracker.start(index)
        runningProcessingStages = run.tracker.runningStages
    }

    /// The stored stage follows the first stage not done yet.
    private func jobEnded(_ index: Int, finished: Bool, in run: AutomaticChainRun, meetingID: UUID) async {
        let before = run.tracker.currentStage
        if finished { run.tracker.finish(index) } else { run.tracker.stop(index) }
        runningProcessingStages = run.tracker.runningStages
        if let stage = run.tracker.currentStage, stage != before, !Task.isCancelled {
            processingStage = stage
            await setProcessingState(.running(stage: stage), meetingID: meetingID)
        }
    }

    private static func transcriptionStage(_ recording: AudioRecordingReference) -> MeetingProcessingStage {
        recording.channel == .microphone ? .transcribingMicrophone : .transcribingSystemAudio
    }

    private static func diarizationStage(_ recording: AudioRecordingReference) -> MeetingProcessingStage {
        recording.channel == .microphone ? .diarizingMicrophone : .diarizingSystemAudio
    }

    /// `containsSpeech` for every recording at once.
    private func speechChecks(
        for recordings: [AudioRecordingReference]
    ) async -> [UUID: Result<Bool, any Error>] {
        var results: [UUID: Result<Bool, any Error>] = [:]
        var files: [(UUID, URL)] = []
        for recording in recordings {
            do {
                files.append((recording.id, try validatedAudioURL(for: recording)))
            } catch {
                results[recording.id] = .failure(error)
            }
        }
        let detector = speechTurnDetector
        let checked = await withTaskGroup(of: SpeechCheck.self) { group in
            for (id, url) in files {
                group.addTask(priority: .utility) {
                    do {
                        try Task.checkCancellation()
                        return SpeechCheck(id: id, hasSpeech: try !detector.detectTurns(in: url).isEmpty, error: nil)
                    } catch {
                        return SpeechCheck(id: id, hasSpeech: false, error: error)
                    }
                }
            }
            var all: [SpeechCheck] = []
            for await check in group { all.append(check) }
            return all
        }
        for check in checked {
            results[check.id] = check.error.map { .failure($0) } ?? .success(check.hasSpeech)
        }
        return results
    }

    /// The alignment and cross-channel findings the serial chain computed
    /// after its last channel. Reported, like before, with the last channel
    /// transcribed in this run and only when that run reported nothing else.
    private func analyzeChannelsAfterTranscription(
        meetingID: UUID,
        outcomes: [Int: TranscriptionRunOutcome],
        stages: [MeetingProcessingStage]
    ) async {
        guard !Task.isCancelled,
              let last = outcomes.keys.sorted().last(where: {
                  if case .completed = outcomes[$0] { return true }
                  return false
              }),
              case let .completed(reportedNotice) = outcomes[last] else { return }
        await load()
        do {
            try await updateAlignmentAndFindings(meetingID: meetingID)
        } catch {
            guard !reportedNotice else { return }
            ProcessingJobContext.$current.withValue(
                ProcessingJobContext.Job(canonicalIndex: last, stage: stages[last])
            ) {
                report(Self.crossChannelAnalysisMessage(error))
            }
        }
    }

    /// Display-only suggestions; confirming one uses `linkSpeakerToPerson`.
    func speakerNameProposals(meetingID: UUID) -> [SpeakerNameProposal] {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return [] }
        return SpeakerNameProposer.proposals(for: meeting, persons: persons)
    }

    /// Phase 3 automatic vocabulary (people, organizations from e-mail
    /// domains, location, title names, script items, manual terms) for
    /// meetings that carry calendar data: a linked calendar event or attendee
    /// e-mails. Nil for other meetings, which keep `contextualVocabulary`.
    func automaticVocabulary(for meeting: Meeting) -> MeetingVocabularyBuilder.Result? {
        guard meeting.calendarEvent != nil || !meeting.attendeeEmails.isEmpty else { return nil }
        let personNames = meeting.plannedAttendeePersonIDs.compactMap { id in
            persons.first(where: { $0.id == id })?.displayName
        }
        return MeetingVocabularyBuilder.build(MeetingVocabularyBuilder.Input(
            personNames: personNames,
            calendarAttendeeNames: meeting.calendarEvent?.attendeeNames ?? [],
            attendeeEmails: meeting.attendeeEmails,
            title: meeting.title,
            location: meeting.calendarEvent?.location,
            templateItems: savedScriptProgress(for: meeting.id)?.items.map(\.text) ?? [],
            manualTerms: meeting.contextTerms
        ))
    }

    func contextualVocabulary(for meeting: Meeting) -> ContextualVocabularyBuilder.Result {
        let names = meeting.plannedAttendeePersonIDs.compactMap { id in
            persons.first(where: { $0.id == id })?.displayName
        }
        return ContextualVocabularyBuilder.build(
            title: meeting.title,
            attendeeNames: names,
            contextTerms: meeting.contextTerms
        )
    }

    // MARK: - Local summary draft

    /// «Generar resumen» / «Regenerar» from the meeting page. Runs in the
    /// background; approval waits until it ends (`activeWork`).
    func startSummaryGeneration(meetingID: UUID) {
        guard summaryProvider != nil else {
            errorMessage = "No hay ningún modelo local configurado para generar el resumen."
            return
        }
        guard summaryTask == nil, summarizingMeetingID == nil else {
            errorMessage = "Ya se está generando otro resumen. Espera a que termine."
            return
        }
        guard activeWork(for: meetingID) == nil else {
            errorMessage = "Espera a que termine lo que se está haciendo con esta reunión."
            return
        }
        summaryTaskMeetingID = meetingID
        summaryTask = Task { @MainActor [weak self] in
            defer {
                self?.summaryTask = nil
                self?.summaryTaskMeetingID = nil
            }
            await self?.generateSummary(meetingID: meetingID, automatic: false)
        }
    }

    /// What «Regenerar» on the outdated-summary notice did.
    enum OutdatedSummaryRegeneration: Equatable {
        case started
        /// The owner edited the draft: regenerating would replace the edits,
        /// so the view asks first and calls again with `confirmed: true`.
        case needsConfirmation
        case notPossible
    }

    /// «El resumen es de la transcripción anterior · Regenerar». Never
    /// automatic: only from the owner's click. An owner-edited draft needs
    /// `confirmed`.
    @discardableResult
    func regenerateOutdatedSummary(meetingID: UUID, confirmed: Bool = false) -> OutdatedSummaryRegeneration {
        guard let meeting = meetings.first(where: { $0.id == meetingID }), let draft = meeting.summaryDraft else {
            return .notPossible
        }
        if draft.editedByOwner, !confirmed { return .needsConfirmation }
        startSummaryGeneration(meetingID: meetingID)
        return summaryTaskMeetingID == meetingID ? .started : .notPossible
    }

    func cancelSummaryGeneration() {
        summaryTask?.cancel()
    }

    /// Writes the summary draft with the local model and saves it with the
    /// meeting. Never blocks the pipeline: when it fails inside the automatic
    /// chain the meeting stays «Lista para revisar» with a visible warning
    /// and «Generar resumen» on its page; a manual run reports the error.
    /// Returns whether a draft was saved.
    @discardableResult
    func generateSummary(meetingID: UUID, automatic: Bool) async -> Bool {
        guard let provider = summaryProvider,
              let meeting = meetings.first(where: { $0.id == meetingID }),
              meeting.importedSource == nil, summarizingMeetingID == nil else { return false }
        summarizingMeetingID = meetingID
        defer { summarizingMeetingID = nil }
        let names = Dictionary(persons.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        let request = MeetingSummaryRequest(
            title: meeting.title,
            date: meeting.startDate,
            attendeeNames: meeting.plannedAttendeePersonIDs.compactMap { names[$0] },
            transcript: MeetingSummaryTranscriptBuilder.transcript(for: meeting, personNames: names)
        )
        // What the request was written from, taken from the same copy.
        let source = meeting.summarySource
        do {
            let result = try await provider.generateSummary(request)
            try Task.checkCancellation()
            let parsed = try MeetingSummaryResponseParser.parse(result.rawResponse)
            let generatedAt = Date.now
            try await updateMeeting(meetingID) { current in
                // Transcribed or diarized again meanwhile: this summary is of
                // the earlier transcript, so the stored draft is left as it is.
                guard current.summarySource == source else { throw MeetingSummarySourceChanged() }
                // Quotes are checked against the transcript as it is now.
                current.summaryDraft = MeetingSummaryDraft.make(
                    from: parsed, meeting: current, generatedBy: result.generatedBy, at: generatedAt
                )
                if case var .readyForReview(warnings) = current.processingState {
                    warnings.removeAll { $0.kind == .summaryUnavailable }
                    current.processingState = .readyForReview(warnings: warnings)
                }
                current.updatedAt = generatedAt
            }
            await load()
            return true
        } catch is CancellationError {
            return false
        } catch {
            if Task.isCancelled { return false }
            let reason = error.localizedDescription
            guard automatic else {
                errorMessage = "No se pudo generar el resumen. \(reason)"
                return false
            }
            let warning = MeetingProcessingWarning(
                kind: .summaryUnavailable,
                stage: nil,
                message: "No se pudo generar el resumen local. \(reason) Pulsa «Generar resumen» en la reunión para intentarlo de nuevo."
            )
            do {
                try await updateMeeting(meetingID) { current in
                    guard case var .readyForReview(warnings) = current.processingState else { return }
                    warnings.removeAll { $0.kind == .summaryUnavailable }
                    warnings.append(warning)
                    current.processingState = .readyForReview(warnings: warnings)
                    current.updatedAt = .now
                }
                await load()
            } catch {
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    /// The owner's edit of the minutes and the Core summary. Returns whether
    /// it was saved; a Core summary outside Core's limits is refused.
    @discardableResult
    func updateSummary(meetingID: UUID, minutes: String, coreSummary: String) async -> Bool {
        guard workInProgress(on: meetingID) == nil else {
            errorMessage = "Espera a que termine lo que se está haciendo con esta reunión."
            return false
        }
        do {
            try await updateMeeting(meetingID) { meeting in
                try meeting.editSummary(minutes: minutes, coreSummary: coreSummary)
            }
            await load()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func removeSummaryCommitment(meetingID: UUID, commitmentID: UUID) async {
        guard workInProgress(on: meetingID) == nil else {
            errorMessage = "Espera a que termine lo que se está haciendo con esta reunión."
            return
        }
        do {
            try await updateMeeting(meetingID) { meeting in
                meeting.removeSummaryCommitment(id: commitmentID)
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Sharing the approved summary

    /// Whether «Compartir resumen…» is available for the meeting, and why not.
    func summaryShareEligibility(for meetingID: UUID) -> SummaryShareEligibility {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return .noSummary }
        return SummaryShareComposer.eligibility(for: meeting)
    }

    /// «Compartir resumen…» from the meeting page. A translation, when one is
    /// needed, runs in the background and can be cancelled.
    func startSummaryShare(meetingID: UUID) {
        guard summaryShareTask == nil else {
            errorMessage = "Ya se está preparando un resumen para compartir. Espera a que termine."
            return
        }
        summaryShareFallback = nil
        summaryShareReview = nil
        summaryShareTask = Task { @MainActor [weak self] in
            defer { self?.summaryShareTask = nil }
            await self?.shareSummary(meetingID: meetingID)
        }
    }

    func cancelSummaryShare() {
        summaryShareTask?.cancel()
    }

    /// Waits for a share started with `startSummaryShare` (tests).
    func waitForSummaryShare() async {
        await summaryShareTask?.value
    }

    func dismissSummaryShareFallback() {
        summaryShareFallback = nil
    }

    func dismissSummaryShareReview() {
        summaryShareReview = nil
    }

    func dismissSummaryShareNotice() {
        summaryShareNotice = nil
    }

    /// Shares the approved summary in the meeting's language. As stored, it
    /// goes straight to Mail. A translation (cached or made now by the local
    /// model, from the approved text only) is never treated as approved: it
    /// becomes `summaryShareReview`, which the owner reads before Mail opens
    /// (`confirmSummaryShareReview`). When the translation cannot be made,
    /// `summaryShareFallback` offers the stored language instead.
    @discardableResult
    func shareSummary(meetingID: UUID) async -> SummaryShareOutcome {
        summaryShareNotice = nil
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return .notShared }
        let eligibility = SummaryShareComposer.eligibility(for: meeting)
        guard eligibility.isAvailable, !isDeletingOrDeleted(meetingID), let plan = SummaryShareComposer.plan(for: meeting) else {
            errorMessage = eligibility.help
            return .notShared
        }
        switch plan {
        case let .direct(content, language):
            // No suspension since the checks above.
            return handToMail(SummaryShareComposer.draft(
                meeting: meeting, content: content, language: language, ownerAddresses: ownerEmailAddresses
            ))
        case let .cached(translation):
            let stored = meeting.summaryDraft.map { SummaryShareComposer.language(of: SharedSummaryContent(draft: $0)) } ?? .spanish
            return presentReview(meeting: meeting, translation: translation, stored: stored)
        case let .translate(source, target, stored):
            guard let translator = summaryTranslator else {
                summaryShareFallback = SummaryShareFallback(
                    meetingID: meetingID, storedLanguage: stored, targetLanguage: target,
                    message: "No hay ningún modelo local configurado para traducir el resumen al \(target.spanishName)."
                )
                return .notShared
            }
            summaryShareActivity = SummaryShareActivity(meetingID: meetingID, target: target, modelName: translator.displayName)
            defer { summaryShareActivity = nil }
            do {
                let result = try await translator.translateSummary(SummaryTranslationRequest(content: source, target: target))
                try Task.checkCancellation()
                let translated = try SummaryTranslationParser.parse(result.rawResponse, source: source)
                guard currentShareableMeeting(meetingID, sourceFingerprint: source.fingerprint, target: target) != nil else {
                    errorMessage = Self.summaryShareStaleMessage
                    return .notShared
                }
                let translation = SharedSummaryTranslation(
                    language: target, sourceFingerprint: source.fingerprint, content: translated,
                    generatedBy: result.generatedBy, translatedAt: .now
                )
                // Cache only; a failed save does not stop the share.
                _ = try? await updateMeeting(meetingID) { stored in
                    guard stored.summaryDraft.map({ SharedSummaryContent(draft: $0).fingerprint }) == translation.sourceFingerprint else { return }
                    stored.sharedSummaryTranslation = translation
                }
                await load()
                try Task.checkCancellation()
                // Last suspension point above: the meeting is checked again
                // and the review presented with nothing in between.
                guard let current = currentShareableMeeting(meetingID, sourceFingerprint: source.fingerprint, target: target) else {
                    errorMessage = Self.summaryShareStaleMessage
                    return .notShared
                }
                return presentReview(meeting: current, translation: translation, stored: stored)
            } catch is CancellationError {
                return .notShared
            } catch {
                if Task.isCancelled { return .notShared }
                summaryShareFallback = SummaryShareFallback(
                    meetingID: meetingID, storedLanguage: stored, targetLanguage: target,
                    message: "No se pudo traducir el resumen al \(target.spanishName) en este Mac. \(error.localizedDescription)"
                )
                return .notShared
            }
        }
    }

    /// «Abrir borrador en Mail» in the translation review: checks the
    /// meeting again (approval, approved content, language, deletion,
    /// recipients, title and date) and hands the reviewed draft to Mail,
    /// synchronously, with nothing in between.
    @discardableResult
    func confirmSummaryShareReview() -> SummaryShareOutcome {
        guard let review = summaryShareReview else { return .notShared }
        summaryShareReview = nil
        guard let current = currentShareableMeeting(
            review.meetingID, sourceFingerprint: review.sourceFingerprint, target: review.language
        ),
            SummaryShareComposer.recipients(for: current, ownerAddresses: ownerEmailAddresses) == review.draft.recipients,
            SummaryShareComposer.subject(title: current.title, date: current.startDate, language: review.language)
                == review.draft.subject else {
            errorMessage = Self.summaryShareStaleMessage
            return .notShared
        }
        return handToMail(review.draft)
    }

    /// After a failed translation, or from the review: the approved summary
    /// as it is stored.
    @discardableResult
    func shareSummaryInStoredLanguage(meetingID: UUID) -> SummaryShareOutcome {
        summaryShareFallback = nil
        summaryShareReview = nil
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return .notShared }
        let eligibility = SummaryShareComposer.eligibility(for: meeting)
        guard eligibility.isAvailable, !isDeletingOrDeleted(meetingID), let draft = meeting.summaryDraft else {
            errorMessage = eligibility.help
            return .notShared
        }
        let content = SharedSummaryContent(draft: draft)
        return handToMail(SummaryShareComposer.draft(
            meeting: meeting, content: content, language: SummaryShareComposer.language(of: content),
            ownerAddresses: ownerEmailAddresses
        ))
    }

    static let summaryShareStaleMessage =
        "La reunión cambió mientras se preparaba el resumen para compartir y no se ha abierto nada. Vuelve a pulsar «Compartir resumen…»."

    private func isDeletingOrDeleted(_ meetingID: UUID) -> Bool {
        deletingMeetingIDs.contains(meetingID) || deletedMeetingIDs.contains(meetingID)
            || lingeringWorkMeetingIDs.contains(meetingID)
    }

    /// The meeting as it is now, if it can still be shared with this
    /// translation: not being deleted, still approved, the same approved
    /// summary and the same meeting language.
    private func currentShareableMeeting(
        _ meetingID: UUID, sourceFingerprint: String, target: SummaryShareLanguage
    ) -> Meeting? {
        guard !isDeletingOrDeleted(meetingID),
              let meeting = meetings.first(where: { $0.id == meetingID }),
              SummaryShareComposer.eligibility(for: meeting).isAvailable,
              let draft = meeting.summaryDraft else { return nil }
        let content = SharedSummaryContent(draft: draft)
        guard content.fingerprint == sourceFingerprint,
              (SummaryShareComposer.meetingLanguage(of: meeting) ?? SummaryShareComposer.language(of: content)) == target
        else { return nil }
        return meeting
    }

    private func presentReview(
        meeting: Meeting, translation: SharedSummaryTranslation, stored: SummaryShareLanguage
    ) -> SummaryShareOutcome {
        summaryShareReview = SummaryShareReview(
            meetingID: meeting.id,
            draft: SummaryShareComposer.draft(
                meeting: meeting, content: translation.content, language: translation.language,
                ownerAddresses: ownerEmailAddresses, machineTranslated: true
            ),
            language: translation.language,
            storedLanguage: stored,
            sourceFingerprint: translation.sourceFingerprint
        )
        return .reviewPending
    }

    private func handToMail(_ draft: MailDraft) -> SummaryShareOutcome {
        mailDraftOpener.onLateFailure = { [weak self] message in
            self?.summaryShareNotice = nil
            self?.errorMessage = message
        }
        let count = draft.recipients.count
        let recipients = count == 0 ? "sin destinatarios (añádelos en Mail)"
            : count == 1 ? "para 1 destinatario" : "para \(count) destinatarios"
        switch mailDraftOpener.openDraft(draft) {
        case .failed:
            errorMessage = "No se pudo pasar el borrador a Mail. Comprueba que la app Mail está instalada."
            return .notShared
        case .handedToMail:
            summaryShareNotice = "Se ha pedido a Mail que abra un borrador nuevo \(recipients). Revísalo y envíalo tú desde Mail."
        case .handedToMailBodyOnClipboard:
            summaryShareNotice = "Se ha pedido a Mail que abra un borrador nuevo \(recipients). El resumen era demasiado largo para pasarlo directamente: está copiado en el portapapeles; pégalo en el borrador con ⌘V."
        case .draftOnClipboard:
            summaryShareNotice = "No se ha abierto Mail: los destinatarios y el asunto son demasiado largos para pasárselos. "
                + "El borrador completo (\(recipients)) está copiado en el portapapeles: abre un correo nuevo, pégalo con ⌘V y mueve tú los destinatarios y el asunto a su sitio."
            return .draftOnClipboard
        }
        return .handedToMail
    }

    private func setProcessingState(_ state: MeetingProcessingState, meetingID: UUID) async {
        do {
            try await updateMeeting(meetingID) { meeting in
                meeting.processingState = state
                meeting.updatedAt = .now
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Inside the automatic chain, outcomes are collected with the meeting;
    /// outside it they keep the existing alert behaviour.
    private func report(_ message: String, kind: MeetingProcessingWarning.Kind = .other) {
        if processingWarnings != nil, let job = ProcessingJobContext.current {
            processingJobWarnings[job.canonicalIndex, default: []].append(MeetingProcessingWarning(
                kind: kind,
                stage: job.stage,
                message: message
            ))
        } else if processingWarnings != nil {
            processingWarnings?.append(MeetingProcessingWarning(
                kind: kind,
                stage: processingStage,
                message: message
            ))
        } else {
            errorMessage = message
        }
    }

    private func containsSpeech(_ recording: AudioRecordingReference) async throws -> Bool {
        let fileURL = try validatedAudioURL(for: recording)
        let detector = speechTurnDetector
        return try await Task.detached(priority: .utility) {
            try !detector.detectTurns(in: fileURL).isEmpty
        }.value
    }

    private func clearTranscript(
        for recording: AudioRecordingReference,
        meetingID: UUID
    ) async throws {
        let recordingID = recording.id
        try await updateMeeting(meetingID) { meeting in
            // As in `transcribe`: the summary keeps the revision it came from.
            meeting.stampSummaryProvenanceBeforeTranscriptChange()
            meeting.transcriptSegments.removeAll { $0.sourceRecordingID == recordingID }
            meeting.transcriptReviewIntervals.removeAll { $0.sourceRecordingID == recordingID }
            meeting.channelAlignmentEstimate = nil
            meeting.crossChannelTranscriptFindings = CrossChannelTranscriptReconciler().findings(
                meetingID: meeting.id,
                recordings: meeting.audioRecordings,
                segments: meeting.transcriptSegments
            )
            meeting.updatedAt = .now
        }
        await load()
    }

    private func updateAlignmentAndFindings(meetingID: UUID) async throws {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        let microphone = meeting.audioRecordings.first { $0.channel == .microphone }
        let systemAudio = meeting.audioRecordings.first { $0.channel == .systemAudio }
        var alignment: ChannelAlignmentEstimate?
        if let microphone, let systemAudio,
           meeting.transcriptSegments.contains(where: { $0.sourceRecordingID == microphone.id }),
           meeting.transcriptSegments.contains(where: { $0.sourceRecordingID == systemAudio.id }) {
            let estimate = try await channelAlignmentAnalyzer.analyze(
                microphone: microphone,
                systemAudio: systemAudio
            )
            alignment = estimate?.isReliable == true ? estimate : nil
        }
        var acousticSimilarities: [UUID: Double] = [:]
        if let microphone, let systemAudio, let alignment {
            acousticSimilarities = (try? await acousticLeakageAnalyzer.similarities(
                microphone: microphone,
                systemAudio: systemAudio,
                microphoneSegments: meeting.transcriptSegments.filter {
                    $0.sourceRecordingID == microphone.id
                },
                alignment: alignment
            )) ?? [:]
        }
        // Applied to the stored meeting, so edits made during the analysis stay.
        let similarities = acousticSimilarities
        let finalAlignment = alignment
        try await updateMeeting(meetingID) { meeting in
            let alignment = finalAlignment
            meeting.channelAlignmentEstimate = alignment
            meeting.crossChannelTranscriptFindings = CrossChannelTranscriptReconciler().findings(
                meetingID: meeting.id,
                recordings: meeting.audioRecordings,
                segments: meeting.transcriptSegments,
                alignment: alignment,
                acousticSimilarities: similarities
            )
            meeting.updatedAt = .now
        }
        await load()
    }

    private func validatedAudioURL(for recording: AudioRecordingReference) throws -> URL {
        let component = recording.relativePath
        guard !component.isEmpty, (component as NSString).lastPathComponent == component else {
            throw AudioPlaybackError.invalidReference
        }
        let directory = audioDirectory.standardizedFileURL
        let fileURL = directory.appending(path: component).standardizedFileURL
        guard fileURL.deletingLastPathComponent() == directory else {
            throw AudioPlaybackError.invalidReference
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw AudioPlaybackError.fileMissing
        }
        return fileURL
    }

    private func monitorSystemAudioInterruptions() {
        systemAudioMonitoringTask?.cancel()
        let events = systemAudio.interruptionEvents
        systemAudioMonitoringTask = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { return }
                await self?.handleSystemAudioInterruption(event)
            }
        }
    }

    private func handleSystemAudioInterruption(_ event: SystemAudioCaptureInterruption) async {
        guard var session = activeSession else { return }
        session.recordCaptureIssue(
            channel: .systemAudio,
            kind: .interrupted,
            message: event.message
        )
        activeSession = session
        errorMessage = "System audio recording stopped early. The microphone is still recording. \(event.message)"
        do {
            try await persistMeeting(session.meeting)
            await load()
        } catch {
            errorMessage = "System audio stopped and its warning could not be saved. \(error.localizedDescription)"
            return
        }
    }

    private static func languageLabel(_ identifier: String) -> String {
        identifier.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map { String($0).uppercased() } ?? identifier
    }
}

/// Phase 5: the mutable state of one automatic chain run, shared by its
/// concurrent jobs on the main actor.
@MainActor
final class AutomaticChainRun {
    var tracker: ProcessingStageTracker
    var outcomes: [Int: AppModel.TranscriptionRunOutcome] = [:]

    init(stages: [MeetingProcessingStage]) {
        tracker = ProcessingStageTracker(stages: stages)
    }
}

/// Phase 5: what the concurrent jobs of one chain run share.
struct AutomaticChainJobs: Sendable {
    let meetingID: UUID
    let run: AutomaticChainRun
    let limiter: HeavyJobLimiter
    let transcriptionDone: [CompletionSignal]
    let transcriptionIndex: [UUID: Int]
    let speech: [UUID: Result<Bool, any Error>]
    let silentRecordingIDs: Set<UUID>
    let stages: [MeetingProcessingStage]
}
