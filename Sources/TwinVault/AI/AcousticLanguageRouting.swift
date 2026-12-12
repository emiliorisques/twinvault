import Foundation

enum LanguageAnalysisWindowPlanner {
    static func windows(
        for speechTurns: [SpeechTurn],
        minimumDuration: TimeInterval = 2,
        maximumDuration: TimeInterval = 20,
        maximumJoiningSilence: TimeInterval = 1.5
    ) -> [SpeechTurn] {
        guard minimumDuration > 0, maximumDuration >= minimumDuration else { return [] }

        var candidates: [SpeechTurn] = []
        for turn in speechTurns.sorted(by: { $0.startTime < $1.startTime }) {
            var start = turn.startTime
            while turn.endTime - start > maximumDuration {
                candidates.append(SpeechTurn(startTime: start, endTime: start + maximumDuration))
                start += maximumDuration
            }
            if turn.endTime > start {
                candidates.append(SpeechTurn(startTime: start, endTime: turn.endTime))
            }
        }

        // Language switches often happen at natural pauses. Preserve complete
        // speech turns as separate evidence instead of joining every nearby
        // turn into one dominant-language window. Only combine turns that are
        // individually too short for dependable language identification.
        var joined: [SpeechTurn] = []
        var pendingShort: SpeechTurn?

        func appendExpanded(_ turn: SpeechTurn) {
            let missingDuration = max(0, minimumDuration - (turn.endTime - turn.startTime))
            let expandedStart = max(0, turn.startTime - missingDuration / 2)
            let remaining = max(0, minimumDuration - (turn.endTime - expandedStart))
            joined.append(SpeechTurn(
                startTime: expandedStart,
                endTime: turn.endTime + remaining
            ))
        }

        for candidate in candidates {
            if candidate.endTime - candidate.startTime >= minimumDuration {
                if let pending = pendingShort {
                    let silence = candidate.startTime - pending.endTime
                    let combinedDuration = candidate.endTime - pending.startTime
                    if silence <= maximumJoiningSilence, combinedDuration <= maximumDuration {
                        joined.append(SpeechTurn(
                            startTime: pending.startTime,
                            endTime: candidate.endTime
                        ))
                    } else {
                        appendExpanded(pending)
                        joined.append(candidate)
                    }
                    pendingShort = nil
                } else {
                    joined.append(candidate)
                }
                continue
            }

            guard let pending = pendingShort else {
                pendingShort = candidate
                continue
            }
            let silence = candidate.startTime - pending.endTime
            let combinedDuration = candidate.endTime - pending.startTime
            if silence <= maximumJoiningSilence, combinedDuration <= maximumDuration {
                let combined = SpeechTurn(
                    startTime: pending.startTime,
                    endTime: candidate.endTime
                )
                if combined.endTime - combined.startTime >= minimumDuration {
                    joined.append(combined)
                    pendingShort = nil
                } else {
                    pendingShort = combined
                }
            } else {
                appendExpanded(pending)
                pendingShort = candidate
            }
        }
        if let pendingShort { appendExpanded(pendingShort) }

        return joined
    }

    /// Detected speech-turn time a window must contain to count as language
    /// evidence. One minimal detector turn is 0.5 s (0.2 s of activity plus
    /// 0.15 s padding on each side), so 1.2 s keeps windows with roughly
    /// 0.9 s or more of sound and drops those made of one or two isolated
    /// blips that `windows(for:)` stretched to the 2 s minimum. Under ~1 s
    /// of speech, Whisper's language ID is not dependable anyway.
    static let minimumSpeechPerWindow: TimeInterval = 1.2

    /// Phase 7: the analysis windows that actually contain speech. Windows
    /// stretched over near-silence (clicks, breathing, room noise after a
    /// call) would otherwise reach the language ID as low-confidence
    /// evidence and dilute the share of trusted speech.
    static func speechWindows(
        for speechTurns: [SpeechTurn],
        minimumSpeech: TimeInterval = minimumSpeechPerWindow
    ) -> [SpeechTurn] {
        windows(for: speechTurns).filter {
            speechDuration(in: $0, turns: speechTurns) >= minimumSpeech
        }
    }

    static func speechDuration(in window: SpeechTurn, turns: [SpeechTurn]) -> TimeInterval {
        turns.reduce(0) {
            $0 + max(0, min(window.endTime, $1.endTime) - max(window.startTime, $1.startTime))
        }
    }
}

enum AutomaticTranscriptionTarget: Equatable, Sendable {
    case fastSpanishEnglish
    case hybridCatalanRegions
    case multilingual
}

enum AutomaticRoutingReason: String, Equatable, Sendable {
    case confidentSpanishEnglish
    case catalanDetected
    case minorityCatalanDetected
    case unsupportedLanguageDetected
    case insufficientEvidence
    /// Phase 7: evidence was unclear but nothing pointed away from ES/EN,
    /// so the fast engine ran and the Phase 2 check and Phase 4 gap retry
    /// repair what it got wrong.
    case uncertainFastWithRepair
    /// Production only: ES/EN was confident, but Catalan was also heard at
    /// low confidence. The fast engine runs, and regional Whisper decodes
    /// only where Catalan was heard (multilingual if that is not possible).
    case confidentSpanishEnglishWithUncertainCatalan
    /// Production only: ES/EN was confident, but an unsupported language
    /// reached the caution confidence: the whole recording goes multilingual.
    case confidentSpanishEnglishWithUnsupportedLanguage
    /// Production only: trusted minority Catalan, but an unsupported language
    /// reached the caution confidence. Hybrid would let the fast engine take
    /// that language, so the whole recording goes multilingual.
    case minorityCatalanWithUnsupportedLanguage
    /// Production only: ES/EN was confident and Catalan was heard only at
    /// low confidence, but so spread out that the regional passes would
    /// exceed `UncertainCatalanRegionBudget`: one whole-file multilingual
    /// pass instead of many regional ones. Regions are never truncated.
    case uncertainCatalanTooSpreadForRegions
    /// Production only (11 Dec): ES/EN was confident and an unsupported
    /// language reached the caution confidence, but too little of it to be
    /// substantial (`UnsupportedLanguageEvidencePolicy`). The fast engine
    /// keeps the recording; only those stretches get a regional
    /// multilingual repair.
    case confidentSpanishEnglishWithMinorUnsupportedLanguage
    /// Production only (11 Dec): trusted Catalan totals less than
    /// `ShortCatalanPolicy.maximumTrustedDuration` in a recording that is at
    /// least `minimumSpanishEnglishShare` ES/EN. No hybrid pass and no
    /// dialog: the fast engine runs and the short Catalan stretches get the
    /// silent, capped forced-Catalan check (`ShortCatalanCheck`).
    case shortCatalanSilentCheck
}

/// Work budget of the low-confidence Catalan hybrid route
/// (`confidentSpanishEnglishWithUncertainCatalan`). Checked on the regions
/// it would decode, after merging overlapping context windows.
///
/// - `maximumContextShare` 0.25: the alternative is one whole-file Whisper
///   pass (100 % of the recording). Regional decoding is less efficient per
///   second than a single pass (each window is padded to a 30 s Whisper
///   chunk and pays its own setup), and Parakeet plus the mismatch and gap
///   repairs still run on top; at a quarter of the recording the hybrid is
///   still clearly cheaper, beyond that the saving is too small to justify
///   a transcript stitched from two engines on weak evidence.
/// - `maximumRegions` 20: weak hits are noise-prone. Real code-switching in
///   an hour-long meeting gives a handful of Catalan stretches; more than 20
///   separate weak hits means the language ID is not localising Catalan,
///   and the honest route is the engine that handles the three languages
///   everywhere. 20 regions of at least 20 s of context are also already
///   ≥ 400 s of Whisper work.
enum UncertainCatalanRegionBudget {
    static let maximumContextShare = 0.25
    static let maximumRegions = 20

    /// Whether `regions` fit for a recording whose speech evidence spans
    /// `recordingDuration` seconds.
    static func fits(_ regions: [TranscriptionRegion], recordingDuration: TimeInterval) -> Bool {
        guard !regions.isEmpty, recordingDuration > 0, regions.count <= maximumRegions else { return false }
        let context = RegionalDecodeWindowPlanner.windows(for: regions)
            .reduce(0) { $0 + ($1.contextEndTime - $1.contextStartTime) }
        return context <= maximumContextShare * recordingDuration
    }
}

/// One decode of the regional Whisper pass: a context window in one
/// language and the regions (cores) whose text it provides.
struct RegionalDecodeWindow: Equatable, Sendable {
    let contextStartTime: TimeInterval
    let contextEndTime: TimeInterval
    let languageCode: String
    let regions: [TranscriptionRegion]

    /// Whether a decoded segment belongs to one of the cores (same midpoint
    /// rule as a single region).
    func keeps(startTime: TimeInterval, endTime: TimeInterval) -> Bool {
        let midpoint = (startTime + endTime) / 2
        return regions.contains { midpoint >= $0.startTime && midpoint <= $0.endTime }
    }
}

/// Merges regions of the same language whose context windows overlap or
/// touch, so the same audio is never decoded twice. The cores stay as they
/// are: only text whose midpoint falls inside one of them is kept, exactly
/// as with one decode per region.
enum RegionalDecodeWindowPlanner {
    static func windows(for regions: [TranscriptionRegion]) -> [RegionalDecodeWindow] {
        var windows: [RegionalDecodeWindow] = []
        let byLanguage = Dictionary(grouping: regions, by: \.languageCode)
        for language in byLanguage.keys.sorted() {
            let sorted = byLanguage[language]!.sorted {
                ($0.contextStartTime, $0.startTime) < ($1.contextStartTime, $1.startTime)
            }
            var current: RegionalDecodeWindow?
            for region in sorted {
                if let open = current, region.contextStartTime <= open.contextEndTime {
                    current = RegionalDecodeWindow(
                        contextStartTime: open.contextStartTime,
                        contextEndTime: max(open.contextEndTime, region.contextEndTime),
                        languageCode: language,
                        regions: open.regions + [region]
                    )
                } else {
                    if let open = current { windows.append(open) }
                    current = RegionalDecodeWindow(
                        contextStartTime: region.contextStartTime,
                        contextEndTime: region.contextEndTime,
                        languageCode: language,
                        regions: [region]
                    )
                }
            }
            if let open = current { windows.append(open) }
        }
        return windows.sorted { ($0.contextStartTime, $0.languageCode) < ($1.contextStartTime, $1.languageCode) }
    }
}

/// What the router does when the evidence is insufficient to trust.
enum UncertainEvidencePolicy: Equatable, Sendable {
    /// Original behaviour: the whole recording goes to the multilingual engine.
    case multilingual
    /// Phase 7: use the fast ES/EN engine (with its repairs) unless there is
    /// no speech evidence, any Catalan, or an unsupported language with
    /// some confidence.
    case fastWithRepair
}

struct AutomaticRoutingDecision: Equatable, Sendable {
    let target: AutomaticTranscriptionTarget
    let reason: AutomaticRoutingReason

    /// Minimum confidence of the Catalan observations that become regional
    /// passes on `.hybridCatalanRegions`: the trusted ones (0.8), or every
    /// Catalan observation when Catalan was only heard at low confidence.
    static let uncertainCatalanRegionMinimumConfidence: Double = 0

    var catalanRegionMinimumConfidence: Double {
        reason == .confidentSpanishEnglishWithUncertainCatalan ? Self.uncertainCatalanRegionMinimumConfidence : 0.8
    }
}

/// Why the fast ES/EN engine may not take a recording under `.fastWithRepair`.
enum FastEngineBlocker: Equatable, Sendable {
    /// Catalan heard at any confidence.
    case catalan
    /// A language other than ES/CA/EN at the caution confidence or more.
    case unsupportedLanguage
}

/// A deliberately conservative recording-level router. Ambiguous evidence
/// stays on the multilingual provider; it never infers language from text.
struct ConservativeLanguageRouter: Sendable {
    let minimumFastConfidence: Double
    let multilingualTriggerConfidence: Double
    let catalanDominanceThreshold: Double
    let minimumTrustedDurationShare: Double
    let uncertainEvidencePolicy: UncertainEvidencePolicy
    let unsupportedLanguageCautionConfidence: Double

    /// Under `.fastWithRepair`, an unsupported language at or above this
    /// confidence still keeps unclear evidence on the multilingual engine.
    /// Whisper's language ID is a softmax over ~100 languages: on ES/EN
    /// speech a wrong top label rarely reaches 0.3, and on noise the
    /// distribution is flat with the top label well under it. A foreign
    /// label at 0.3 is about 30 times chance, a real signal, yet below the
    /// 0.5 trigger that by itself forces multilingual.
    static let defaultUnsupportedLanguageCautionConfidence = 0.3

    /// The router the app uses: unclear evidence with nothing pointing
    /// elsewhere goes to the fast engine with repair.
    static let production = ConservativeLanguageRouter(uncertainEvidencePolicy: .fastWithRepair)

    init(
        minimumFastConfidence: Double = 0.8,
        multilingualTriggerConfidence: Double = 0.5,
        catalanDominanceThreshold: Double = 0.5,
        minimumTrustedDurationShare: Double = 0.6,
        uncertainEvidencePolicy: UncertainEvidencePolicy = .multilingual,
        unsupportedLanguageCautionConfidence: Double = defaultUnsupportedLanguageCautionConfidence
    ) {
        self.minimumFastConfidence = min(1, max(0, minimumFastConfidence))
        self.multilingualTriggerConfidence = min(1, max(0, multilingualTriggerConfidence))
        self.catalanDominanceThreshold = min(1, max(0, catalanDominanceThreshold))
        self.minimumTrustedDurationShare = min(1, max(0, minimumTrustedDurationShare))
        self.uncertainEvidencePolicy = uncertainEvidencePolicy
        self.unsupportedLanguageCautionConfidence = min(
            self.multilingualTriggerConfidence,
            max(0, unsupportedLanguageCautionConfidence)
        )
    }

    func decision(for observations: [AcousticLanguageObservation]) -> AutomaticRoutingDecision {
        guard !observations.isEmpty else {
            return AutomaticRoutingDecision(target: .multilingual, reason: .insufficientEvidence)
        }
        if observations.contains(where: {
            !["es", "en", "ca"].contains(Self.code($0.languageCode))
                && $0.confidence >= multilingualTriggerConfidence
        }) {
            return AutomaticRoutingDecision(target: .multilingual, reason: .unsupportedLanguageDetected)
        }
        let trusted = observations.filter { $0.confidence >= minimumFastConfidence }
        guard !trusted.isEmpty else {
            return uncertain(observations)
        }
        let catalanDuration = trusted
            .filter { Self.code($0.languageCode) == "ca" }
            .reduce(0) { $0 + max(0, $1.endTime - $1.startTime) }
        let supportedDuration = trusted
            .filter { ["es", "en", "ca"].contains(Self.code($0.languageCode)) }
            .reduce(0) { $0 + max(0, $1.endTime - $1.startTime) }
        let observedDuration = observations.reduce(0) {
            $0 + max(0, $1.endTime - $1.startTime)
        }
        guard observedDuration > 0,
              supportedDuration / observedDuration >= minimumTrustedDurationShare else {
            return uncertain(observations)
        }
        if catalanDuration > 0 {
            let share = supportedDuration > 0 ? catalanDuration / supportedDuration : 1
            if share >= catalanDominanceThreshold {
                return AutomaticRoutingDecision(target: .multilingual, reason: .catalanDetected)
            }
            // Production: a few seconds of trusted Catalan in an ES/EN
            // recording are checked silently instead (no hybrid, no dialog),
            // unless an unsupported language also needs attention.
            if uncertainEvidencePolicy == .fastWithRepair,
               catalanDuration < ShortCatalanPolicy.maximumTrustedDuration,
               Self.spanishEnglishShare(of: observations) >= ShortCatalanPolicy.minimumSpanishEnglishShare,
               fastEngineBlocker(observations: observations) != .unsupportedLanguage {
                return AutomaticRoutingDecision(target: .fastSpanishEnglish, reason: .shortCatalanSilentCheck)
            }
            // Production: hybrid runs the fast engine outside the Catalan
            // regions, so the unsupported-language guard applies here too.
            if uncertainEvidencePolicy == .fastWithRepair,
               fastEngineBlocker(observations: observations) == .unsupportedLanguage {
                return AutomaticRoutingDecision(
                    target: .multilingual, reason: .minorityCatalanWithUnsupportedLanguage
                )
            }
            return AutomaticRoutingDecision(
                target: .hybridCatalanRegions,
                reason: .minorityCatalanDetected
            )
        }
        guard trusted.contains(where: { ["es", "en"].contains(Self.code($0.languageCode)) }) else {
            return uncertain(observations)
        }
        // Production: the same guard as the uncertain exit. An unsupported
        // language goes multilingual as there (no regional path exists for
        // it); low-confidence Catalan only gets regional passes where it was
        // heard, so the rest keeps the fast engine.
        if uncertainEvidencePolicy == .fastWithRepair {
            switch fastEngineBlocker(observations: observations) {
            case .unsupportedLanguage:
                // A minor amount without any Catalan keeps the fast engine
                // and repairs those stretches regionally (11 Dec).
                let hasCatalan = observations.contains { Self.code($0.languageCode) == "ca" }
                if !hasCatalan, case .minor = unsupportedLanguageEvidence(observations: observations) {
                    return AutomaticRoutingDecision(
                        target: .fastSpanishEnglish, reason: .confidentSpanishEnglishWithMinorUnsupportedLanguage
                    )
                }
                return AutomaticRoutingDecision(
                    target: .multilingual, reason: .confidentSpanishEnglishWithUnsupportedLanguage
                )
            case .catalan:
                let regions = CatalanTranscriptionRegionPlanner.regions(
                    from: observations,
                    minimumConfidence: AutomaticRoutingDecision.uncertainCatalanRegionMinimumConfidence
                )
                let span = observations.map(\.endTime).max() ?? 0
                guard UncertainCatalanRegionBudget.fits(regions, recordingDuration: span) else {
                    return AutomaticRoutingDecision(
                        target: .multilingual, reason: .uncertainCatalanTooSpreadForRegions
                    )
                }
                return AutomaticRoutingDecision(
                    target: .hybridCatalanRegions, reason: .confidentSpanishEnglishWithUncertainCatalan
                )
            case nil:
                break
            }
        }
        return AutomaticRoutingDecision(target: .fastSpanishEnglish, reason: .confidentSpanishEnglish)
    }

    /// How much unsupported-language evidence at the caution confidence
    /// there is (see `UnsupportedLanguageEvidencePolicy`).
    func unsupportedLanguageEvidence(
        observations: [AcousticLanguageObservation]
    ) -> UnsupportedLanguageEvidencePolicy.Evidence {
        UnsupportedLanguageEvidencePolicy.evidence(
            observations: observations, cautionConfidence: unsupportedLanguageCautionConfidence
        )
    }

    /// Share of the observed speech time labelled ES or EN (any confidence).
    static func spanishEnglishShare(of observations: [AcousticLanguageObservation]) -> Double {
        let observed = observations.reduce(0) { $0 + max(0, $1.endTime - $1.startTime) }
        guard observed > 0 else { return 0 }
        let spanishEnglish = observations
            .filter { ["es", "en"].contains(code($0.languageCode)) }
            .reduce(0) { $0 + max(0, $1.endTime - $1.startTime) }
        return spanishEnglish / observed
    }

    /// Whether the fast engine may take a recording: no Catalan at any
    /// confidence and no unsupported language at
    /// `unsupportedLanguageCautionConfidence` or more. Under `.fastWithRepair`
    /// both the confident and the uncertain exits to the fast engine use it.
    func canUseFastEngine(observations: [AcousticLanguageObservation]) -> Bool {
        fastEngineBlocker(observations: observations) == nil
    }

    /// The first reason the fast engine may not be used; an unsupported
    /// language wins over Catalan (it needs the whole multilingual engine).
    func fastEngineBlocker(observations: [AcousticLanguageObservation]) -> FastEngineBlocker? {
        let codes = observations.map { (code: Self.code($0.languageCode), confidence: $0.confidence) }
        if codes.contains(where: {
            !["es", "en", "ca"].contains($0.code) && $0.confidence >= unsupportedLanguageCautionConfidence
        }) {
            return .unsupportedLanguage
        }
        if codes.contains(where: { $0.code == "ca" }) { return .catalan }
        return nil
    }

    /// Insufficient evidence (but some observations). With `.fastWithRepair`,
    /// the fast engine is chosen only when there is ES/EN evidence, no
    /// Catalan at any confidence and no unsupported language at
    /// `unsupportedLanguageCautionConfidence` or more.
    private func uncertain(_ observations: [AcousticLanguageObservation]) -> AutomaticRoutingDecision {
        let insufficient = AutomaticRoutingDecision(target: .multilingual, reason: .insufficientEvidence)
        guard uncertainEvidencePolicy == .fastWithRepair else { return insufficient }
        guard observations.contains(where: { ["es", "en"].contains(Self.code($0.languageCode)) }),
              canUseFastEngine(observations: observations) else {
            return insufficient
        }
        return AutomaticRoutingDecision(target: .fastSpanishEnglish, reason: .uncertainFastWithRepair)
    }

    private static func code(_ identifier: String) -> String {
        identifier.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map { String($0).lowercased() } ?? identifier.lowercased()
    }
}

enum CatalanTranscriptionRegionPlanner {
    static func regions(
        from observations: [AcousticLanguageObservation],
        minimumConfidence: Double = 0.8,
        maximumJoiningGap: TimeInterval = 8,
        contextPadding: TimeInterval = 10,
        minimumContextDuration: TimeInterval = 20,
        languageCode: String = "ca"
    ) -> [TranscriptionRegion] {
        let language = code(languageCode)
        let catalan = observations
            .filter {
                code($0.languageCode) == language && $0.confidence >= minimumConfidence
            }
            .sorted { $0.startTime < $1.startTime }
        guard !catalan.isEmpty else { return [] }

        var selections: [SpeechTurn] = []
        for observation in catalan {
            guard let previous = selections.last else {
                selections.append(SpeechTurn(
                    startTime: observation.startTime,
                    endTime: observation.endTime
                ))
                continue
            }
            if observation.startTime - previous.endTime <= maximumJoiningGap {
                selections[selections.count - 1] = SpeechTurn(
                    startTime: previous.startTime,
                    endTime: max(previous.endTime, observation.endTime)
                )
            } else {
                selections.append(SpeechTurn(
                    startTime: observation.startTime,
                    endTime: observation.endTime
                ))
            }
        }

        return selections.map { selection in
            let contextStart = max(0, selection.startTime - contextPadding)
            var contextEnd = selection.endTime + contextPadding
            if contextEnd - contextStart < minimumContextDuration {
                contextEnd = contextStart + minimumContextDuration
            }
            return TranscriptionRegion(
                startTime: selection.startTime,
                endTime: selection.endTime,
                contextStartTime: contextStart,
                contextEndTime: contextEnd,
                languageCode: language
            )
        }
    }

    private static func code(_ identifier: String) -> String {
        identifier.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map { String($0).lowercased() } ?? identifier.lowercased()
    }
}

enum AcousticLanguageIdentificationError: LocalizedError {
    case invalidRecordingReference
    case recordingMissing

    var errorDescription: String? {
        switch self {
        case .invalidRecordingReference:
            "The audio recording reference is invalid."
        case .recordingMissing:
            "The local audio file could not be found."
        }
    }
}

actor WhisperKitAcousticLanguageIdentifier: AcousticLanguageIdentifying {
    nonisolated let identifier = "local.whisperkit.language-id"

    private let audioDirectory: URL
    private let fileManager: FileManager
    private let engine: any WhisperLanguageIdentifyingEngine
    private let turnDetector: any SpeechTurnDetecting

    init(
        audioDirectory: URL,
        fileManager: FileManager = .default,
        engine: any WhisperLanguageIdentifyingEngine,
        turnDetector: any SpeechTurnDetecting = LocalEnergySpeechTurnDetector()
    ) {
        self.audioDirectory = audioDirectory.standardizedFileURL
        self.fileManager = fileManager
        self.engine = engine
        self.turnDetector = turnDetector
    }

    func identifyLanguages(
        in recording: AudioRecordingReference,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] {
        let fileURL = try validatedURL(for: recording)
        let turns = try turnDetector.detectTurns(in: fileURL)
        let windows = LanguageAnalysisWindowPlanner.speechWindows(for: turns)
        guard !windows.isEmpty else { return [] }
        return try await engine.identifyLanguages(
            audioPath: fileURL.path,
            windows: windows,
            progressHandler: progressHandler
        )
    }

    func identifyLanguages(
        in recording: AudioRecordingReference,
        reusing evidence: PrecomputedLanguageEvidence?,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> LanguageIdentificationResult {
        let fileURL = try validatedURL(for: recording)
        let turns = try turnDetector.detectTurns(in: fileURL)
        let windows = LanguageAnalysisWindowPlanner.speechWindows(for: turns)
        let plan = LanguageEvidenceReusePlanner.plan(windows: windows, evidence: evidence)
        var observations = plan.reusedObservations
        if !plan.remainingWindows.isEmpty {
            observations += try await engine.identifyLanguages(
                audioPath: fileURL.path,
                windows: plan.remainingWindows,
                progressHandler: progressHandler
            )
        }
        let source: LanguageEvidenceSource
        if plan.reusedWindowCount == 0 {
            source = .postHoc
        } else if plan.remainingWindows.isEmpty {
            source = .live
        } else {
            source = .mixed
        }
        return LanguageIdentificationResult(
            observations: observations.sorted { $0.startTime < $1.startTime },
            source: source,
            reusedWindowCount: plan.reusedWindowCount,
            totalWindowCount: windows.count,
            speechWindows: windows,
            speechTurns: turns
        )
    }

    private func validatedURL(for recording: AudioRecordingReference) throws -> URL {
        let component = recording.relativePath
        guard !component.isEmpty, (component as NSString).lastPathComponent == component else {
            throw AcousticLanguageIdentificationError.invalidRecordingReference
        }
        let fileURL = audioDirectory.appending(path: component).standardizedFileURL
        guard fileURL.deletingLastPathComponent() == audioDirectory else {
            throw AcousticLanguageIdentificationError.invalidRecordingReference
        }
        guard fileManager.fileExists(atPath: fileURL.path) else {
            throw AcousticLanguageIdentificationError.recordingMissing
        }
        return fileURL
    }
}

actor RoutingSpeechToTextProvider: SpeechToTextProvider, ModelPreparing {
    /// Warms the multilingual engine first (it also identifies language),
    /// then the fast engine. Never downloads.
    func prepareLocalModels() async -> ModelPreparationResult {
        var results: [ModelPreparationResult] = []
        for provider in [multilingualProvider, fastProvider] {
            if let preparing = provider as? any ModelPreparing {
                results.append(await preparing.prepareLocalModels())
            }
        }
        return results.combined
    }

    nonisolated let identifier = "local.automatic.es-ca-en"
    nonisolated let displayName = "Automatic ES · CA · EN"

    private let languageIdentifier: any AcousticLanguageIdentifying
    private let fastProvider: any SpeechToTextProvider
    private let multilingualProvider: any SpeechToTextProvider
    private let router: ConservativeLanguageRouter

    init(
        languageIdentifier: any AcousticLanguageIdentifying,
        fastProvider: any SpeechToTextProvider,
        multilingualProvider: any SpeechToTextProvider,
        router: ConservativeLanguageRouter = .init()
    ) {
        self.languageIdentifier = languageIdentifier
        self.fastProvider = fastProvider
        self.multilingualProvider = multilingualProvider
        self.router = router
    }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        guard let recording = request.recordings.first else {
            throw LocalTranscriptionError.noRecording
        }
        let identification: LanguageIdentificationResult
        do {
            identification = try await languageIdentifier.identifyLanguages(
                in: recording,
                reusing: request.precomputedLanguageEvidence,
                progressHandler: request.progressHandler
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return Self.annotated(
                try await multilingualProvider.transcribe(request),
                parameters: ["languageEvidence": "unavailable"]
            )
        }

        try Task.checkCancellation()
        var parameters = [
            "languageEvidence": identification.source.rawValue,
            "languageWindowsReused": "\(identification.reusedWindowCount)/\(identification.totalWindowCount)"
        ]
        if let evidence = request.precomputedLanguageEvidence {
            parameters["liveLanguageDroppedSampleRatio"] = String(format: "%.4f", evidence.droppedSampleRatio)
            parameters["liveLanguageEvidenceReliable"] = String(evidence.isReliable)
        }
        let routed = Self.annotated(
            try await route(request, recording: recording, observations: identification.observations),
            parameters: parameters
        )
        return TranscriptionOutput(
            segments: routed.segments,
            reviewIntervals: routed.reviewIntervals,
            unavailableLocaleIdentifiers: routed.unavailableLocaleIdentifiers,
            engines: routed.engines,
            speechActivity: identification.speechWindows,
            detectedTurns: identification.speechTurns
        )
    }

    private static func annotated(
        _ output: TranscriptionOutput,
        parameters: [String: String]
    ) -> TranscriptionOutput {
        TranscriptionOutput(
            segments: output.segments,
            reviewIntervals: output.reviewIntervals,
            unavailableLocaleIdentifiers: output.unavailableLocaleIdentifiers,
            engines: output.engines.map { $0.adding(parameters: parameters) }
        )
    }

    private func route(
        _ request: TranscriptionRequest,
        recording: AudioRecordingReference,
        observations: [AcousticLanguageObservation]
    ) async throws -> TranscriptionOutput {
        let decision = router.decision(for: observations)
        return Self.annotated(
            try await route(request, recording: recording, observations: observations, decision: decision),
            parameters: ["languageRouteReason": decision.reason.rawValue]
        )
    }

    /// Short Catalan checks and the minor unsupported repair run only under
    /// the production policy; the default router keeps its behaviour.
    private var runsSilentChecks: Bool { router.uncertainEvidencePolicy == .fastWithRepair }

    private func route(
        _ request: TranscriptionRequest,
        recording: AudioRecordingReference,
        observations: [AcousticLanguageObservation],
        decision: AutomaticRoutingDecision
    ) async throws -> TranscriptionOutput {
        switch decision.target {
        case .multilingual:
            return try await multilingualProvider.transcribe(request)
        case .fastSpanishEnglish:
            var unsupportedRegions: [TranscriptionRegion] = []
            if decision.reason == .confidentSpanishEnglishWithMinorUnsupportedLanguage {
                // Without a regional engine there is no repair of just
                // those stretches: the whole recording goes multilingual.
                guard multilingualProvider is any RegionalSpeechToTextProvider,
                      case let .minor(regions) = router.unsupportedLanguageEvidence(observations: observations) else {
                    return try await multilingualProvider.transcribe(request)
                }
                unsupportedRegions = regions
            }
            let fastOutput = try await transcribeFast(request)
            let fastSegmentIDs = Set(fastOutput.segments.map(\.id))
            // With a regional multilingual engine the gaps are retried one by
            // one below (Phase 4); otherwise the whole-recording repair.
            var current = fastOutput.reviewIntervals.isEmpty || multilingualProvider is any RegionalSpeechToTextProvider
                ? fastOutput
                : try await repairFastCoverage(fastOutput, request: request, recording: recording)
            var handled: [TranscriptionRegion] = []
            if !unsupportedRegions.isEmpty {
                current = try await repairMinorUnsupportedLanguage(
                    current, fastSegmentIDs: fastSegmentIDs, request: request, recording: recording,
                    regions: unsupportedRegions
                )
                handled += unsupportedRegions
            }
            if runsSilentChecks {
                let checked = try await checkShortCatalan(
                    current, fastSegmentIDs: fastSegmentIDs, request: request, recording: recording,
                    observations: observations, includeAcoustic: decision.reason == .shortCatalanSilentCheck,
                    acousticRegions: [], excluding: handled
                )
                current = checked.output
                handled += checked.regions
            }
            let checked = try await repairLanguageMismatches(
                current,
                fastSegmentIDs: fastSegmentIDs,
                request: request,
                recording: recording,
                observations: observations,
                handledRegions: handled
            )
            return try await retryUntranscribedGaps(
                checked, request: request, recording: recording, observations: observations
            )
        case .hybridCatalanRegions:
            guard let regionalProvider = multilingualProvider as? any RegionalSpeechToTextProvider else {
                return try await multilingualProvider.transcribe(request)
            }
            let regions = CatalanTranscriptionRegionPlanner.regions(
                from: observations, minimumConfidence: decision.catalanRegionMinimumConfidence
            )
            guard !regions.isEmpty else {
                return try await multilingualProvider.transcribe(request)
            }
            // Production, low-confidence Catalan only: short regions are
            // short Catalan candidates and get the silent check (lexical
            // acceptance, no dialog); longer ones keep the hybrid pass.
            let silentRegions = runsSilentChecks && decision.reason == .confidentSpanishEnglishWithUncertainCatalan
                ? regions.filter { $0.endTime - $0.startTime < ShortCatalanPolicy.maximumTrustedDuration }
                : []
            let hybridRegions = regions.filter { !silentRegions.contains($0) }
            let fastOutput = try await transcribeFast(request)
            let fastSegmentIDs = Set(fastOutput.segments.map(\.id))
            var current = hybridRegions.isEmpty ? fastOutput : try await transcribeHybrid(
                fastOutput: fastOutput,
                request: request,
                recording: recording,
                regions: hybridRegions,
                regionalProvider: regionalProvider
            )
            var handled = regions
            if runsSilentChecks {
                let checked = try await checkShortCatalan(
                    current, fastSegmentIDs: fastSegmentIDs, request: request, recording: recording,
                    observations: observations, includeAcoustic: false,
                    acousticRegions: silentRegions, excluding: hybridRegions
                )
                current = checked.output
                handled += checked.regions
            }
            // Catalan regions (replaced or failed) were already handled by
            // the Catalan pass; the check covers the rest of the fast text.
            let checked = try await repairLanguageMismatches(
                current,
                fastSegmentIDs: fastSegmentIDs,
                request: request,
                recording: recording,
                observations: observations,
                handledRegions: handled
            )
            return try await retryUntranscribedGaps(
                checked, request: request, recording: recording, observations: observations
            )
        }
    }

    /// Fix 1 (11 Dec): the silent, capped short Catalan check. Candidates
    /// are the short `acousticRegions` of the low-confidence Catalan route,
    /// the acoustic ones when `includeAcoustic`, and the text ones from the
    /// fast segments. All of them share one budget (`maximumChecks`,
    /// `maximumContextSeconds`) and the same short context; what does not
    /// fit keeps its fast text. Never adds a dialog-raising interval.
    /// Returns the stretches it covered (checked or skipped), which the
    /// language-mismatch repair must leave alone.
    private func checkShortCatalan(
        _ output: TranscriptionOutput,
        fastSegmentIDs: Set<UUID>,
        request: TranscriptionRequest,
        recording: AudioRecordingReference,
        observations: [AcousticLanguageObservation],
        includeAcoustic: Bool,
        acousticRegions: [TranscriptionRegion],
        excluding excluded: [TranscriptionRegion]
    ) async throws -> (output: TranscriptionOutput, regions: [TranscriptionRegion]) {
        let fastSegments = output.segments.filter { fastSegmentIDs.contains($0.id) }
        let candidates = acousticRegions.map {
            ShortCatalanCandidate(startTime: $0.startTime, endTime: $0.endTime, trigger: .acoustic)
        }
            + (includeAcoustic ? ShortCatalanCandidatePlanner.acousticCandidates(from: observations) : [])
            + ShortCatalanCandidatePlanner.textCandidates(
                segments: fastSegments, observations: observations,
                trustedConfidence: router.minimumFastConfidence
            )
        var plan = ShortCatalanCandidatePlanner.plan(
            candidates: candidates,
            excluding: excluded.map { (start: $0.startTime, end: $0.endTime) }
        )
        guard !plan.checked.isEmpty || !plan.skippedByCap.isEmpty else {
            return (output, [])
        }
        var retranscribed: [TranscriptSegment]?
        if let regionalProvider = multilingualProvider as? any RegionalSpeechToTextProvider {
            // Nothing fits (one candidate longer than the budget): no pass.
            if !plan.checked.isEmpty {
                retranscribed = try await regionalPass(
                    regionalProvider, request: request, regions: plan.checked.map(\.region)
                )
            }
        } else {
            plan = ShortCatalanCandidatePlanner.Plan(checked: [], skippedByCap: plan.checked + plan.skippedByCap)
        }
        let result = ShortCatalanCheck.apply(
            plan: plan,
            segments: output.segments,
            fastSegmentIDs: fastSegmentIDs,
            retranscribed: retranscribed,
            observations: observations,
            meetingID: request.meetingID,
            recordingID: recording.id
        )
        let covered = (plan.checked + plan.skippedByCap).map(\.region)
        return (
            Self.output(
                segments: result.segments,
                reviewIntervals: deduplicatedReviewIntervals(output.reviewIntervals + result.reviewIntervals)
                    .sorted { $0.startTime < $1.startTime },
                replacing: output,
                parameters: result.parameters(plan: plan)
            ),
            covered
        )
    }

    /// Fix 1 (11 Dec): the regional multilingual repair of a minor
    /// unsupported-language stretch on the fast route
    /// (`UnsupportedLanguageRepair`).
    private func repairMinorUnsupportedLanguage(
        _ output: TranscriptionOutput,
        fastSegmentIDs: Set<UUID>,
        request: TranscriptionRequest,
        recording: AudioRecordingReference,
        regions: [TranscriptionRegion]
    ) async throws -> TranscriptionOutput {
        guard let regionalProvider = multilingualProvider as? any RegionalSpeechToTextProvider else { return output }
        let retranscribed = try await regionalPass(regionalProvider, request: request, regions: regions)
        let result = UnsupportedLanguageRepair.apply(
            regions: regions,
            segments: output.segments,
            fastSegmentIDs: fastSegmentIDs,
            retranscribed: retranscribed,
            meetingID: request.meetingID,
            recordingID: recording.id
        )
        return Self.output(
            segments: result.segments,
            reviewIntervals: deduplicatedReviewIntervals(output.reviewIntervals + result.reviewIntervals)
                .sorted { $0.startTime < $1.startTime },
            replacing: output,
            parameters: result.parameters(regions: regions)
        )
    }

    /// Phase 2: fast-engine segments whose text is English where the
    /// evidence says Spanish or Catalan (or isolated English in a recording
    /// with little English) are transcribed again by the multilingual engine
    /// with the language forced, through the same regional capability the
    /// Catalan pass uses. A range is replaced only when the new text is in
    /// the forced language; otherwise the original stays and a
    /// `languageMismatchUnresolved` review interval is added. What was done
    /// is recorded in the engine parameters.
    private func repairLanguageMismatches(
        _ output: TranscriptionOutput,
        fastSegmentIDs: Set<UUID>,
        request: TranscriptionRequest,
        recording: AudioRecordingReference,
        observations: [AcousticLanguageObservation],
        handledRegions: [TranscriptionRegion]
    ) async throws -> TranscriptionOutput {
        guard let regionalProvider = multilingualProvider as? any RegionalSpeechToTextProvider else {
            return output
        }
        let excluded = handledRegions.map { (start: $0.startTime, end: $0.endTime) }
            + output.reviewIntervals
                .filter { $0.reason == .regionalLanguageVerificationFailed }
                .map { (start: $0.startTime, end: $0.endTime) }
        let ranges = LanguageMismatchDetector.ranges(
            segments: output.segments.filter { fastSegmentIDs.contains($0.id) },
            observations: observations,
            excluded: excluded
        )
        guard !ranges.isEmpty else { return output }
        let retranscribed = try await regionalPass(regionalProvider, request: request, regions: ranges.map(\.region))
        let result = LanguageMismatchRepair.apply(
            ranges: ranges,
            to: output.segments,
            retranscribed: retranscribed,
            meetingID: request.meetingID,
            recordingID: recording.id
        )
        return Self.output(
            segments: result.segments,
            reviewIntervals: deduplicatedReviewIntervals(output.reviewIntervals + result.reviewIntervals)
                .sorted { $0.startTime < $1.startTime },
            replacing: output,
            parameters: result.parameters(ranges: ranges)
        )
    }

    /// The regional multilingual pass shared by the language-mismatch repair
    /// and the gap retry. Nil when it failed (other than by cancellation).
    private func regionalPass(
        _ provider: any RegionalSpeechToTextProvider,
        request: TranscriptionRequest,
        regions: [TranscriptionRegion]
    ) async throws -> [TranscriptSegment]? {
        try Task.checkCancellation()
        do {
            return try await provider.transcribe(request, regions: regions).segments
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    /// `previous` with new segments and review intervals; engines of new
    /// providers are added and every engine gets `parameters`.
    private static func output(
        segments: [TranscriptSegment],
        reviewIntervals: [TranscriptReviewInterval],
        replacing previous: TranscriptionOutput,
        parameters: [String: String]
    ) -> TranscriptionOutput {
        var engines = previous.engines
        for engine in TranscriptionEngineMetadata.uniqueProviders(from: segments)
        where !engines.contains(where: { $0.providerIdentifier == engine.providerIdentifier }) {
            engines.append(engine)
        }
        return TranscriptionOutput(
            segments: segments,
            reviewIntervals: reviewIntervals,
            unavailableLocaleIdentifiers: previous.unavailableLocaleIdentifiers,
            engines: engines.map { $0.adding(parameters: parameters) }
        )
    }

    /// Phase 4: retries the fast engine's `longUntranscribedInterval` gaps
    /// with the regional multilingual pass (±3 s context, the gap's language,
    /// the request's vocabulary), within `TranscriptGapRetryPlanner`'s caps.
    /// A gap is filled only by non-empty, non-hallucinated text in its
    /// language; otherwise its review interval stays.
    private func retryUntranscribedGaps(
        _ output: TranscriptionOutput,
        request: TranscriptionRequest,
        recording: AudioRecordingReference,
        observations: [AcousticLanguageObservation]
    ) async throws -> TranscriptionOutput {
        guard let regionalProvider = multilingualProvider as? any RegionalSpeechToTextProvider else {
            return output
        }
        let fallback = request.localeIdentifiers.first.map(LanguageMismatchDetector.code) ?? "es"
        let plan = TranscriptGapRetryPlanner.plan(
            reviewIntervals: output.reviewIntervals.filter { $0.sourceRecordingID == recording.id },
            observations: observations,
            fallbackLanguage: fallback
        )
        guard !plan.gaps.isEmpty else { return output }
        let retranscribed = try await regionalPass(regionalProvider, request: request, regions: plan.gaps.map(\.region))
        let result = TranscriptGapRetry.apply(
            plan: plan,
            segments: output.segments,
            reviewIntervals: output.reviewIntervals,
            retranscribed: retranscribed
        )
        return Self.output(
            segments: result.segments,
            reviewIntervals: result.reviewIntervals,
            replacing: output,
            parameters: result.parameters(plan: plan)
        )
    }

    private func transcribeFast(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        try await fastProvider.transcribe(TranscriptionRequest(
            meetingID: request.meetingID,
            recordings: request.recordings,
            localeIdentifiers: request.localeIdentifiers.filter {
                let code = $0.split(whereSeparator: { $0 == "-" || $0 == "_" }).first
                return code == "es" || code == "en"
            },
            contextualTerms: request.contextualTerms,
            progressHandler: request.progressHandler
        ))
    }

    private func transcribeHybrid(
        fastOutput: TranscriptionOutput,
        request: TranscriptionRequest,
        recording: AudioRecordingReference,
        regions: [TranscriptionRegion],
        regionalProvider: any RegionalSpeechToTextProvider
    ) async throws -> TranscriptionOutput {
        let regionalOutput: TranscriptionOutput
        do {
            regionalOutput = try await regionalProvider.transcribe(request, regions: regions)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return TranscriptionOutput(
                segments: fastOutput.segments,
                reviewIntervals: fastOutput.reviewIntervals + regions.map {
                    TranscriptReviewInterval(
                        meetingID: request.meetingID,
                        sourceRecordingID: recording.id,
                        startTime: $0.startTime,
                        endTime: $0.endTime,
                        reason: .regionalLanguageVerificationFailed
                    )
                },
                unavailableLocaleIdentifiers: fastOutput.unavailableLocaleIdentifiers
            )
        }

        let successfulRegions = regions.filter { region in
            regionalOutput.segments.contains { region.containsMidpoint(of: $0) }
        }
        let retainedFast = fastOutput.segments.filter { segment in
            !successfulRegions.contains { $0.containsMidpoint(of: segment) }
        }
        let failedRegions = regions.filter { !successfulRegions.contains($0) }
        let normalizedRegionalReviews = regionalOutput.reviewIntervals.map { interval in
            guard failedRegions.contains(where: {
                interval.startTime < $0.endTime && interval.endTime > $0.startTime
            }) else { return interval }
            return TranscriptReviewInterval(
                id: interval.id,
                meetingID: interval.meetingID,
                sourceRecordingID: interval.sourceRecordingID,
                startTime: interval.startTime,
                endTime: interval.endTime,
                reason: .regionalLanguageVerificationFailed
            )
        }
        let failedRegionReviews = failedRegions
            .map {
                TranscriptReviewInterval(
                    meetingID: request.meetingID,
                    sourceRecordingID: recording.id,
                    startTime: $0.startTime,
                    endTime: $0.endTime,
                    reason: .regionalLanguageVerificationFailed
                )
            }
        let reviewIntervals = deduplicatedReviewIntervals(
            fastOutput.reviewIntervals
                + normalizedRegionalReviews
                + failedRegionReviews
        )
        return TranscriptionOutput(
            segments: (retainedFast + regionalOutput.segments).sorted { $0.startTime < $1.startTime },
            reviewIntervals: reviewIntervals.sorted { $0.startTime < $1.startTime },
            unavailableLocaleIdentifiers: Array(Set(
                fastOutput.unavailableLocaleIdentifiers
                    + regionalOutput.unavailableLocaleIdentifiers
            )).sorted()
        )
    }

    private func deduplicatedReviewIntervals(
        _ intervals: [TranscriptReviewInterval]
    ) -> [TranscriptReviewInterval] {
        intervals.reduce(into: []) { result, interval in
            let alreadyPresent = result.contains {
                $0.sourceRecordingID == interval.sourceRecordingID
                    && $0.reason == interval.reason
                    && abs($0.startTime - interval.startTime) < 0.001
                    && abs($0.endTime - interval.endTime) < 0.001
            }
            if !alreadyPresent { result.append(interval) }
        }
    }

    private func repairFastCoverage(
        _ fastOutput: TranscriptionOutput,
        request: TranscriptionRequest,
        recording: AudioRecordingReference
    ) async throws -> TranscriptionOutput {
        let multilingualOutput: TranscriptionOutput
        do {
            multilingualOutput = try await multilingualProvider.transcribe(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return fastOutput
        }
        let repairedSegments = multilingualOutput.segments.filter { segment in
            let midpoint = (segment.startTime + segment.endTime) / 2
            return fastOutput.reviewIntervals.contains {
                midpoint >= $0.startTime && midpoint <= $0.endTime
            }
        }
        guard !repairedSegments.isEmpty else { return fastOutput }
        let remainingGaps = TranscriptCoveragePlanner.uncoveredSpeechIntervals(
            speechTurns: fastOutput.reviewIntervals.map {
                SpeechTurn(startTime: $0.startTime, endTime: $0.endTime)
            },
            transcriptSegments: repairedSegments
        )
        let reviewIntervals = remainingGaps.map {
            TranscriptReviewInterval(
                meetingID: request.meetingID,
                sourceRecordingID: recording.id,
                startTime: $0.startTime,
                endTime: $0.endTime
            )
        }
        return TranscriptionOutput(
            segments: (fastOutput.segments + repairedSegments).sorted { $0.startTime < $1.startTime },
            reviewIntervals: reviewIntervals,
            unavailableLocaleIdentifiers: Array(Set(
                fastOutput.unavailableLocaleIdentifiers
                    + multilingualOutput.unavailableLocaleIdentifiers
            )).sorted()
        )
    }
}
