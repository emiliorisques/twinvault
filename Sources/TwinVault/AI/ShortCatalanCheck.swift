import Foundation

/// Fix 1 (11 Dec): two opposite real cases of short Catalan.
///
/// - False alarm: a 3.2 s English stretch of a 47-minute English call was
///   labelled trusted Catalan; the whole hybrid pass ran, Whisper returned
///   nothing and a dialog told the owner that Catalan could not be verified.
/// - Miss: «bon dia», «molt bé» at the start of a meeting (1–2 s) were not
///   detected at all, and the fast ES/EN engine (no Catalan) wrote Spanish
///   lookalikes («buen día»).
///
/// So short Catalan is neither ignored nor sent to the hybrid pass with a
/// dialog: each short candidate gets a silent, capped regional check with
/// Whisper forced to Catalan, and the Catalan text is accepted only when it
/// is lexically Catalan and the fast text there is short or a Spanish
/// lookalike. Nothing about it ever raises a dialog.
///
/// Forced Catalan translates real Spanish («Buenos días» → «Bon dia»), so
/// its output is never the proof (Codex r1): there must also be independent
/// evidence (`ShortCatalanEvidence`). An unsure Spanish label is not.
enum ShortCatalanPolicy {
    /// Trusted Catalan (≥ the router's 0.8) totalling less than this…
    static let maximumTrustedDuration: TimeInterval = 5
    /// …in a recording where ES/EN is at least this share of the observed
    /// speech time is checked silently instead of going hybrid.
    static let minimumSpanishEnglishShare = 0.95
    /// Catalan heard between this confidence and the trusted threshold is
    /// also a short candidate (Whisper's language ID: 0.3 is ~30× chance).
    static let candidateMinimumConfidence = 0.3
    /// Audio decoded on each side of a candidate. Whisper pads every decode
    /// to a 30 s window anyway; a second each side gives the model the
    /// word boundaries without decoding much of the neighbouring language.
    static let padding: TimeInterval = 1
    /// At most this many checks per recording…
    static let maximumChecks = 8
    /// …and at most this many seconds of decoded context per recording.
    /// Over the cap a candidate only gets a silent review interval.
    static let maximumContextSeconds: TimeInterval = 60
    /// Text trigger: a Spanish greeting is a candidate only this early in
    /// the recording (greetings open meetings).
    static let openingWindow: TimeInterval = 180
    /// Fast text of at most this many words counts as «short» for the
    /// acceptance rule.
    static let maximumShortFastWords = 6
    /// Merges Catalan observations closer than this into one candidate.
    static let maximumJoiningGap: TimeInterval = 2
}

/// Lexical Catalan versus Spanish (and English) markers of a short text.
enum CatalanMarkerScorer {
    struct Score: Equatable, Sendable {
        let catalan: Int
        /// Markers that exist in no other meeting language (orthography and
        /// distinctive words); short words shared with other languages
        /// («hi», «ja», «com», «per», «pot») are not among them.
        let strongCatalan: Int
        let spanish: Int
        let english: Int
        /// Lexically Catalan: at least one Catalan marker and more Catalan
        /// than Spanish or English markers.
        var isCatalan: Bool { catalan >= 1 && catalan > spanish && catalan > english }
    }

    /// Greetings and phrases, compared on `WhisperHallucinationFilter.normalize`d text.
    static let catalanPhrases = [
        "bon dia", "bona tarda", "bona nit", "molt be", "moltes gracies", "gracies",
        "adeu", "si us plau", "fins dema", "fins ara", "fins despres", "bon cap de setmana"
    ]
    /// Phrases that only exist in Spanish (the lookalikes the fast engine writes).
    static let spanishPhrases = [
        "buen dia", "buenos dias", "buenas tardes", "buenas noches", "muy bien", "muchas gracias",
        "gracias", "adios", "por favor", "hasta manana", "hasta luego"
    ]
    /// Catalan function words beyond `TextLanguageClassifier.catalanWords`.
    static let extraCatalanWords: Set<String> = [
        "bon", "bona", "dia", "adéu", "gràcies", "si", "us", "plau", "avui", "nosaltres",
        "també", "perquè", "doncs", "aquí", "vull", "puc", "fem", "som", "sóc", "estic"
    ]

    /// Distinctive Catalan words, for `strongCatalan`.
    static let strongCatalanWords: Set<String> = [
        "amb", "això", "aquest", "aquesta", "aquests", "aquestes", "molt", "molts", "perquè", "doncs",
        "nosaltres", "vosaltres", "llavors", "també", "avui", "demà", "gràcies", "adéu", "mateix",
        "gaire", "gens", "sigui", "tenim", "anem", "tinc", "dels", "pels", "els", "però", "què", "sóc"
    ]

    static func score(_ text: String) -> Score {
        let words = TextLanguageClassifier.words(in: text)
        let normalized = " \(WhisperHallucinationFilter.normalize(text)) "
        func phraseHits(_ phrases: [String]) -> Int {
            phrases.filter { normalized.contains(" \($0) ") }.count
        }
        let catalanList = TextLanguageClassifier.catalanWords.union(extraCatalanWords)
        // «si», «dia», «bon» are not Catalan alone; they count only inside a
        // phrase, so they are removed from the word count.
        let ambiguous: Set<String> = ["si", "dia", "bon", "bona", "us"]
        var catalan = words.filter { catalanList.contains($0) && !ambiguous.contains($0) }.count
        let phrases = phraseHits(catalanPhrases)
        catalan += phrases
        var strong = phrases + words.filter(strongCatalanWords.contains).count
        // Orthographic markers: grave accents and «ç» do not exist in
        // Spanish; «l·l», «-ció» and «ny» before a vowel neither.
        for word in words {
            let orthographic: Bool
            if word.contains(where: { "àèòç".contains($0) }) || word.contains("l·l") || word.contains("l.l") {
                orthographic = true
            } else if word.hasSuffix("ció") || word.hasSuffix("cions") {
                orthographic = true
            } else if let range = word.range(of: "ny"), range.upperBound < word.endIndex,
                      "aeiou".contains(word[range.upperBound]) {
                orthographic = true
            } else {
                orthographic = false
            }
            if orthographic {
                catalan += 1
                if !strongCatalanWords.contains(word) { strong += 1 }
            }
        }
        let spanish = words.filter(TextLanguageClassifier.spanishWords.contains).count
            + phraseHits(spanishPhrases)
        let english = words.filter(TextLanguageClassifier.englishWords.contains).count
        return Score(catalan: catalan, strongCatalan: strong, spanish: spanish, english: english)
    }

    /// The fast text is a Spanish lookalike of a Catalan greeting.
    static func isSpanishLookalike(_ text: String) -> Bool {
        let normalized = " \(WhisperHallucinationFilter.normalize(text)) "
        return spanishPhrases.contains { normalized.contains(" \($0) ") }
    }

    /// Words that exist only in Catalan (not in Spanish or English lists),
    /// for the text trigger.
    static func hasCatalanOnlyTokens(_ text: String) -> Bool {
        let score = score(text)
        return score.strongCatalan >= 1 && score.spanish == 0 && score.english == 0
    }
}

/// One short Catalan check: the stretch to decode with Catalan forced.
struct ShortCatalanCandidate: Equatable, Sendable {
    enum Trigger: String, Equatable, Sendable {
        /// The language ID heard Catalan (short, or below the trusted threshold).
        case acoustic
        /// The fast text itself has Catalan-only words.
        case catalanTokens
        /// A Spanish greeting early in the meeting where the language ID
        /// heard Catalan.
        case openingGreeting
    }

    let startTime: TimeInterval
    let endTime: TimeInterval
    let trigger: Trigger

    var region: TranscriptionRegion {
        TranscriptionRegion(
            startTime: startTime, endTime: endTime,
            contextStartTime: max(0, startTime - ShortCatalanPolicy.padding),
            contextEndTime: endTime + ShortCatalanPolicy.padding,
            languageCode: "ca"
        )
    }
}

/// Evidence of Catalan that does not come from the forced-Catalan pass.
enum ShortCatalanEvidence {
    /// The language ID heard Catalan (`candidateMinimumConfidence` or more)
    /// in more of the stretch's analysed time than any other language.
    static func isAcoustic(
        from start: TimeInterval, to end: TimeInterval, observations: [AcousticLanguageObservation]
    ) -> Bool {
        var catalan: TimeInterval = 0, other: TimeInterval = 0
        for observation in observations {
            let overlap = max(0, min(end, observation.endTime) - max(start, observation.startTime))
            if LanguageMismatchDetector.code(observation.languageCode) == "ca",
               observation.confidence >= ShortCatalanPolicy.candidateMinimumConfidence {
                catalan += overlap
            } else {
                other += overlap
            }
        }
        return catalan > other
    }

    /// Acoustic, or Catalan-only words written by the fast engine, which has
    /// no Catalan and cannot have translated.
    static func exists(
        in region: TranscriptionRegion, fastText: String, observations: [AcousticLanguageObservation]
    ) -> Bool {
        isAcoustic(from: region.startTime, to: region.endTime, observations: observations)
            || CatalanMarkerScorer.hasCatalanOnlyTokens(fastText)
    }
}

enum ShortCatalanCandidatePlanner {
    struct Plan: Equatable, Sendable {
        let checked: [ShortCatalanCandidate]
        /// Candidates left out by `maximumChecks` / `maximumContextSeconds`.
        let skippedByCap: [ShortCatalanCandidate]
    }

    /// Acoustic candidates: Catalan observations at `candidateMinimumConfidence`
    /// or more (trusted ones included), merged, each shorter than
    /// `maximumTrustedDuration`. Longer Catalan is not «short».
    static func acousticCandidates(from observations: [AcousticLanguageObservation]) -> [ShortCatalanCandidate] {
        let catalan = observations
            .filter { LanguageMismatchDetector.code($0.languageCode) == "ca" && $0.confidence >= ShortCatalanPolicy.candidateMinimumConfidence }
            .sorted { $0.startTime < $1.startTime }
        var merged: [(start: TimeInterval, end: TimeInterval)] = []
        for observation in catalan {
            if let last = merged.last, observation.startTime - last.end <= ShortCatalanPolicy.maximumJoiningGap {
                merged[merged.count - 1].end = max(last.end, observation.endTime)
            } else {
                merged.append((observation.startTime, observation.endTime))
            }
        }
        return merged
            .filter { $0.end - $0.start < ShortCatalanPolicy.maximumTrustedDuration }
            .map { ShortCatalanCandidate(startTime: $0.start, endTime: $0.end, trigger: .acoustic) }
    }

    /// Text candidates among the fast engine's segments:
    /// - Catalan-only tokens anywhere (the fast engine has no Catalan, so a
    ///   Catalan word in its output means it heard Catalan);
    /// - a Spanish greeting in the first `openingWindow` seconds, where the
    ///   language ID heard Catalan (`ShortCatalanEvidence`). An unsure
    ///   Spanish or English label, or none, is not a trigger: real Spanish
    ///   «buenos días» are common, and forced Catalan translates them.
    static func textCandidates(
        segments: [TranscriptSegment],
        observations: [AcousticLanguageObservation],
        trustedConfidence: Double
    ) -> [ShortCatalanCandidate] {
        segments.compactMap { segment in
            guard segment.endTime > segment.startTime,
                  segment.endTime - segment.startTime < ShortCatalanPolicy.maximumTrustedDuration * 2 else { return nil }
            if CatalanMarkerScorer.hasCatalanOnlyTokens(segment.text) {
                return ShortCatalanCandidate(startTime: segment.startTime, endTime: segment.endTime, trigger: .catalanTokens)
            }
            guard segment.startTime < ShortCatalanPolicy.openingWindow,
                  CatalanMarkerScorer.isSpanishLookalike(segment.text) else { return nil }
            guard ShortCatalanEvidence.isAcoustic(
                from: segment.startTime, to: segment.endTime, observations: observations
            ) else { return nil }
            return ShortCatalanCandidate(startTime: segment.startTime, endTime: segment.endTime, trigger: .openingGreeting)
        }
    }

    /// Chronological, without overlaps or already handled stretches, within the caps.
    static func plan(
        candidates: [ShortCatalanCandidate],
        excluding handled: [(start: TimeInterval, end: TimeInterval)]
    ) -> Plan {
        var accepted: [ShortCatalanCandidate] = []
        var skipped: [ShortCatalanCandidate] = []
        var context: TimeInterval = 0
        for candidate in candidates.sorted(by: { ($0.startTime, $0.endTime) < ($1.startTime, $1.endTime) }) {
            if handled.contains(where: { candidate.startTime < $0.end && candidate.endTime > $0.start }) { continue }
            if accepted.contains(where: { candidate.startTime < $0.endTime && candidate.endTime > $0.startTime }) { continue }
            let region = candidate.region
            let length = region.contextEndTime - region.contextStartTime
            guard accepted.count < ShortCatalanPolicy.maximumChecks,
                  context + length <= ShortCatalanPolicy.maximumContextSeconds else {
                skipped.append(candidate)
                continue
            }
            context += length
            accepted.append(candidate)
        }
        return Plan(checked: accepted, skippedByCap: skipped)
    }
}

enum ShortCatalanCheck {
    struct Result: Equatable, Sendable {
        let segments: [TranscriptSegment]
        let reviewIntervals: [TranscriptReviewInterval]
        let replaced: Int
        let kept: Int

        func parameters(plan: ShortCatalanCandidatePlanner.Plan) -> [String: String] {
            [
                "shortCatalanChecks": "\(plan.checked.count)",
                "shortCatalanReplaced": "\(replaced)",
                "shortCatalanKept": "\(kept)",
                "shortCatalanSkippedByCap": "\(plan.skippedByCap.count)",
                "shortCatalanTriggers": Array(Set(plan.checked.map(\.trigger.rawValue))).sorted().joined(separator: ","),
                "shortCatalanCap": "\(ShortCatalanPolicy.maximumChecks) checks/\(Int(ShortCatalanPolicy.maximumContextSeconds)) s"
            ]
        }
    }

    /// Whether the forced-Catalan text replaces the fast text of one stretch.
    static func accepts(catalanText: String, fastText: String) -> Bool {
        let trimmed = catalanText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !WhisperHallucinationFilter.isHallucination(trimmed),
              CatalanMarkerScorer.score(trimmed).isCatalan else { return false }
        // Clear English in the fast text means the Catalan label was false:
        // forced Catalan would only be a translation.
        if TextLanguageClassifier.classify(fastText).language == .en { return false }
        let fastWords = TextLanguageClassifier.words(in: fastText).count
        return fastWords <= ShortCatalanPolicy.maximumShortFastWords
            || CatalanMarkerScorer.isSpanishLookalike(fastText)
            || CatalanMarkerScorer.hasCatalanOnlyTokens(fastText)
    }

    /// Replaces the fast segments of a stretch by the Catalan text when
    /// `accepts` and there is `ShortCatalanEvidence`; a replacement is recorded as a silent `shortCatalanReplaced`
    /// interval (the fast text never disappears unseen). A rejected check
    /// keeps the fast text and adds nothing. Candidates over the cap get a
    /// silent `shortCatalanCheckSkipped` interval. `retranscribed` nil means
    /// the pass failed: everything is kept, silently.
    static func apply(
        plan: ShortCatalanCandidatePlanner.Plan,
        segments: [TranscriptSegment],
        fastSegmentIDs: Set<UUID>,
        retranscribed: [TranscriptSegment]?,
        observations: [AcousticLanguageObservation],
        meetingID: UUID,
        recordingID: UUID
    ) -> Result {
        var output = segments
        var reviews: [TranscriptReviewInterval] = []
        var replaced = 0
        let cores = plan.checked.map(\.region)
        for region in cores {
            let fast = output.filter { region.containsMidpoint(of: $0) && fastSegmentIDs.contains($0.id) }
            let candidates = (retranscribed ?? []).filter { region.containsMidpoint(of: $0) }
            let catalanText = candidates.map(\.text).joined(separator: " ")
            let fastText = fast.map(\.text).joined(separator: " ")
            guard accepts(catalanText: catalanText, fastText: fastText),
                  ShortCatalanEvidence.exists(in: region, fastText: fastText, observations: observations)
            else { continue }
            let fastIDs = Set(fast.map(\.id))
            output.removeAll { fastIDs.contains($0.id) }
            output.append(contentsOf: candidates)
            reviews.append(TranscriptReviewInterval(
                meetingID: meetingID, sourceRecordingID: recordingID,
                startTime: region.startTime, endTime: region.endTime, reason: .shortCatalanReplaced
            ))
            replaced += 1
        }
        reviews += plan.skippedByCap.map {
            TranscriptReviewInterval(
                meetingID: meetingID, sourceRecordingID: recordingID,
                startTime: $0.startTime, endTime: $0.endTime, reason: .shortCatalanCheckSkipped
            )
        }
        return Result(
            segments: output.sorted { $0.startTime < $1.startTime },
            reviewIntervals: reviews,
            replaced: replaced,
            kept: cores.count - replaced
        )
    }
}

// MARK: - Minor unsupported language on the confident ES/EN route

/// When an unsupported language (not ES/CA/EN) at the caution confidence
/// (0.3–0.5) is substantial enough to send the whole recording to the
/// multilingual engine. Below it, the fast engine keeps the recording and
/// only those stretches get a regional multilingual repair.
///
/// Real case (11 Dec): a 47-minute English call, a false third language at
/// 0.3–0.5 in a few windows sent the whole system channel to Whisper: 11.5
/// min instead of ~3, −10 % words and invented phrases in the silences.
///
/// - `substantialDuration` 20 s: one language-ID window is at most 20 s
///   (`LanguageAnalysisWindowPlanner`); a false label is typically one or two
///   2–5 s windows. 20 s at caution confidence is several windows agreeing,
///   i.e. a real stretch of another language.
/// - `substantialShare` 2 %: in a short recording a few seconds of another
///   language are a material part of it, and the regional repair (≥ 20 s of
///   context per region) would decode a large part of the file anyway. For
///   recordings shorter than ~17 min the share decides, beyond that the
///   20 s. (4 s in a 104 s recording, 3.8 %, keeps going multilingual.)
///
/// Either condition makes it substantial (as does any window at ≥ 0.5, the
/// router's own multilingual trigger, checked before this).
enum UnsupportedLanguageEvidencePolicy {
    static let substantialDuration: TimeInterval = 20
    static let substantialShare = 0.02

    enum Evidence: Equatable, Sendable {
        case none
        case minor(regions: [TranscriptionRegion])
        case substantial
    }

    static func evidence(
        observations: [AcousticLanguageObservation], cautionConfidence: Double
    ) -> Evidence {
        let unsupported = observations.filter {
            !["es", "en", "ca"].contains(LanguageMismatchDetector.code($0.languageCode))
                && $0.confidence >= cautionConfidence
        }
        guard !unsupported.isEmpty else { return .none }
        let duration = unsupported.reduce(0) { $0 + max(0, $1.endTime - $1.startTime) }
        let observed = observations.reduce(0) { $0 + max(0, $1.endTime - $1.startTime) }
        guard observed > 0,
              duration < substantialDuration,
              duration / observed < substantialShare else { return .substantial }
        let regions = Dictionary(grouping: unsupported, by: { LanguageMismatchDetector.code($0.languageCode) })
            .sorted { $0.key < $1.key }
            .flatMap { language, list in
                CatalanTranscriptionRegionPlanner.regions(from: list, minimumConfidence: 0, languageCode: language)
            }
        let span = observations.map(\.endTime).max() ?? 0
        guard UncertainCatalanRegionBudget.fits(regions, recordingDuration: span) else { return .substantial }
        return .minor(regions: regions)
    }
}

enum UnsupportedLanguageRepair {
    struct Result: Equatable, Sendable {
        let segments: [TranscriptSegment]
        let reviewIntervals: [TranscriptReviewInterval]
        let replaced: Int
        let keptAsSpanishEnglish: Int
        let unverified: Int

        func parameters(regions: [TranscriptionRegion]) -> [String: String] {
            [
                "unsupportedRepairRegions": "\(regions.count)",
                "unsupportedRepairLanguages": Array(Set(regions.map(\.languageCode))).sorted().joined(separator: ","),
                "unsupportedRepairSeconds": String(format: "%.1f", regions.reduce(0) { $0 + ($1.endTime - $1.startTime) }),
                "unsupportedRepairReplaced": "\(replaced)",
                "unsupportedRepairKeptSpanishEnglish": "\(keptAsSpanishEnglish)",
                "unsupportedRepairUnverified": "\(unverified)"
            ]
        }
    }

    /// Per region (Whisper forced to the language heard):
    /// - the fast text there is clearly ES/EN → the label was false: kept,
    ///   nothing added;
    /// - otherwise, non-empty, non-hallucinated Whisper text that is not
    ///   ES/EN replaces the fast text;
    /// - otherwise the fast text stays with a silent
    ///   `unsupportedLanguageUnverified` interval.
    static func apply(
        regions: [TranscriptionRegion],
        segments: [TranscriptSegment],
        fastSegmentIDs: Set<UUID>,
        retranscribed: [TranscriptSegment]?,
        meetingID: UUID,
        recordingID: UUID
    ) -> Result {
        var output = segments
        var reviews: [TranscriptReviewInterval] = []
        var replaced = 0, spanishEnglish = 0, unverified = 0
        for region in regions {
            let fast = output.filter { region.containsMidpoint(of: $0) && fastSegmentIDs.contains($0.id) }
            let fastLanguage = TextLanguageClassifier.classify(fast.map(\.text).joined(separator: " ")).language
            if fastLanguage == .es || fastLanguage == .en {
                spanishEnglish += 1
                continue
            }
            let candidates = (retranscribed ?? []).filter { region.containsMidpoint(of: $0) }
            let text = candidates.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let language = TextLanguageClassifier.classify(text).language
            if !text.isEmpty, !WhisperHallucinationFilter.isHallucination(text), language != .es, language != .en {
                let fastIDs = Set(fast.map(\.id))
                output.removeAll { fastIDs.contains($0.id) }
                output.append(contentsOf: candidates)
                replaced += 1
            } else {
                reviews.append(TranscriptReviewInterval(
                    meetingID: meetingID, sourceRecordingID: recordingID,
                    startTime: region.startTime, endTime: region.endTime, reason: .unsupportedLanguageUnverified
                ))
                unverified += 1
            }
        }
        return Result(
            segments: output.sorted { $0.startTime < $1.startTime },
            reviewIntervals: reviews,
            replaced: replaced,
            keptAsSpanishEnglish: spanishEnglish,
            unverified: unverified
        )
    }
}

// MARK: - Microphone echo of short Catalan on the call

/// The quiet loudspeaker echo of a call moment reaches the microphone; when
/// the call said «bon dia», the fast engine on the microphone may invent
/// English («Um but well the»). Microphone text that coincides (meeting
/// timeline, ± `maximumEchoLag`) with Catalan accepted on the call channel
/// (`shortCatalanReplaced`) and is not lexically Catalan itself is marked
/// with a silent `possibleMicrophoneEcho` interval. It is never dropped: a
/// person in the room may have spoken at the same time.
enum ShortCatalanEchoMarker {
    static func reviewIntervals(in meeting: Meeting) -> [TranscriptReviewInterval] {
        let recordings = Dictionary(meeting.audioRecordings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let lag = VoiceIdentityPolicy.maximumEchoLag
        let callCatalan: [ClosedRange<TimeInterval>] = meeting.transcriptReviewIntervals.compactMap { interval in
            guard interval.reason == .shortCatalanReplaced,
                  let recording = recordings[interval.sourceRecordingID], recording.channel == .systemAudio,
                  let start = recording.meetingTimelineTime(forRecordingTime: interval.startTime),
                  let end = recording.meetingTimelineTime(forRecordingTime: interval.endTime) else { return nil }
            return (start - lag)...(end + lag)
        }
        guard !callCatalan.isEmpty else { return [] }
        return meeting.transcriptSegments.compactMap { segment in
            guard let recordingID = segment.sourceRecordingID, let recording = recordings[recordingID],
                  recording.channel == .microphone,
                  let start = recording.meetingTimelineTime(forRecordingTime: segment.startTime),
                  let end = recording.meetingTimelineTime(forRecordingTime: segment.endTime),
                  callCatalan.contains(where: { start < $0.upperBound && end > $0.lowerBound }),
                  !CatalanMarkerScorer.score(segment.text).isCatalan else { return nil }
            return TranscriptReviewInterval(
                meetingID: meeting.id, sourceRecordingID: recordingID,
                startTime: segment.startTime, endTime: segment.endTime, reason: .possibleMicrophoneEcho
            )
        }
    }
}
