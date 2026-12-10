import Foundation
import NaturalLanguage

/// Phase 2 (10 Dec): the fast Spanish/English engine (Parakeet v3) picks the
/// language per chunk and has no Catalan, so when it is unsure it drifts into
/// invented English («es que revisit that I've received the presentations»)
/// while people speak Spanish or Catalan. The types below find those
/// segments from their *text* and the acoustic/live language evidence, and
/// decide which time ranges the multilingual engine must transcribe again
/// with the language forced.

// MARK: - Text language

/// Language of a transcript text, restricted to the meeting languages.
struct TextLanguageClassification: Equatable, Sendable {
    enum Language: String, Equatable, Sendable { case es, ca, en }

    /// Nil when the text is too short or too ambiguous to tell.
    let language: Language?
    /// Words left after removing fillers («uh», «yeah», «vale»…).
    let contentWordCount: Int

    var isFillerOnly: Bool { contentWordCount < TextLanguageClassifier.minimumContentWords }
}

/// Stop-word ratio first (cheap, works on three words), then
/// `NLLanguageRecognizer` restricted to es/ca/en for longer text.
enum TextLanguageClassifier {
    /// Fewer content words than this is a filler: never classified, never
    /// enough on its own to trigger a second transcription.
    static let minimumContentWords = 3
    /// From this many content words the system recognizer is consulted.
    static let recognizerMinimumWords = 6
    /// Minimum probability of the recognizer's top language.
    static let recognizerMinimumConfidence = 0.6

    static let fillers: Set<String> = [
        "uh", "um", "uhm", "hmm", "mm", "mhm", "eh", "ah", "oh", "er", "erm",
        "yeah", "yes", "yep", "ok", "okay", "right", "so",
        "sí", "si", "vale", "bueno", "pues", "vaya", "venga", "ostres"
    ]

    /// Words unique enough to each language. Words shared by two of them
    /// («a», «no», «de», «que», «el», «i», «me», «he», «on»…) are left out.
    static let englishWords: Set<String> = [
        "the", "and", "that", "this", "these", "those", "with", "have", "has", "had", "was", "were",
        "is", "are", "be", "been", "it", "it's", "its", "i'm", "i've", "i'd", "i'll", "you", "your",
        "we", "they", "their", "them", "what", "which", "who", "but", "well", "just", "than", "then",
        "there", "here", "about", "would", "could", "should", "will", "can't", "don't", "do", "does",
        "did", "not", "of", "to", "in", "for", "from", "at", "by", "or", "if", "because", "very",
        "really", "think", "know", "going", "want", "get", "got", "like", "all", "some", "any",
        "my", "our", "his", "her", "she", "him", "an", "also", "how", "when", "where", "why", "much"
    ]
    static let spanishWords: Set<String> = [
        "y", "los", "las", "del", "pero", "con", "para", "por", "es", "está", "están", "esto",
        "eso", "este", "esta", "estos", "estas", "muy", "también", "como", "lo", "se", "su", "sus",
        "más", "cuando", "porque", "hay", "son", "yo", "tengo", "tenemos", "vamos", "hacer", "creo",
        "algo", "todo", "nosotros", "ellos", "usted", "ustedes", "ahora", "entonces",
        "qué", "cómo", "dónde", "hasta", "desde", "sin", "ya", "mucho",
        "puede", "podemos", "tiene", "hemos", "había", "sea", "fue", "decir", "dice", "le"
    ]
    static let catalanWords: Set<String> = [
        "els", "però", "amb", "per", "és", "està", "estan", "això", "aquest", "aquesta",
        "aquests", "molt", "també", "com", "ho", "més", "quan", "perquè", "hi", "són", "jo", "tinc",
        "tenim", "anem", "fer", "crec", "alguna", "tot", "nosaltres", "ells", "vosaltres",
        "ara", "llavors", "doncs", "què", "fins", "des", "sense", "ja", "molts",
        "pot", "podem", "té", "hem", "havia", "sigui", "dir", "diu", "li", "seu", "seva",
        "mateix", "gaire", "res", "gens", "nostre", "nostra", "avui", "demà", "dels", "pels"
    ]

    static func words(in text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0 == "'") })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    static func classify(_ text: String) -> TextLanguageClassification {
        let content = words(in: text).filter { !fillers.contains($0) }
        guard content.count >= minimumContentWords else {
            return TextLanguageClassification(language: nil, contentWordCount: content.count)
        }
        func hits(_ list: Set<String>) -> Int { content.filter(list.contains).count }
        let scores: [(TextLanguageClassification.Language, Int)] = [
            (.en, hits(englishWords)), (.es, hits(spanishWords)), (.ca, hits(catalanWords))
        ]
        let ranked = scores.sorted { $0.1 > $1.1 }
        // A clear stop-word winner decides, even for three words.
        if ranked[0].1 >= 2, ranked[0].1 > ranked[1].1 {
            return TextLanguageClassification(language: ranked[0].0, contentWordCount: content.count)
        }
        guard content.count >= recognizerMinimumWords else {
            return TextLanguageClassification(language: nil, contentWordCount: content.count)
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.spanish, .catalan, .english]
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 3).max(by: { $0.value < $1.value }),
              best.value >= recognizerMinimumConfidence else {
            return TextLanguageClassification(language: nil, contentWordCount: content.count)
        }
        let language: TextLanguageClassification.Language? = switch best.key {
        case .spanish: .es
        case .catalan: .ca
        case .english: .en
        default: nil
        }
        // The recognizer must not contradict a stop-word lead.
        if let language, let score = scores.first(where: { $0.0 == language })?.1, score < ranked[0].1 {
            return TextLanguageClassification(language: nil, contentWordCount: content.count)
        }
        return TextLanguageClassification(language: language, contentWordCount: content.count)
    }
}

// MARK: - Mismatch detection

/// A time range of the fast transcript to transcribe again with `language`.
struct LanguageMismatchRange: Equatable, Sendable {
    enum Basis: String, Equatable, Sendable {
        /// The evidence for the range says Spanish or Catalan.
        case evidence
        /// No decisive evidence, isolated English in a meeting with little English.
        case isolatedEnglish
    }

    let startTime: TimeInterval
    let endTime: TimeInterval
    /// "es" or "ca".
    let language: String
    let basis: Basis
    let segmentIDs: [UUID]

    var region: TranscriptionRegion {
        let padding = LanguageMismatchDetector.contextPadding
        var contextStart = max(0, startTime - padding)
        var contextEnd = endTime + padding
        let missing = LanguageMismatchDetector.minimumContextDuration - (contextEnd - contextStart)
        if missing > 0 {
            contextStart = max(0, contextStart - missing / 2)
            contextEnd = max(contextEnd + missing / 2, contextStart + LanguageMismatchDetector.minimumContextDuration)
        }
        return TranscriptionRegion(
            startTime: startTime, endTime: endTime,
            contextStartTime: contextStart, contextEndTime: contextEnd,
            languageCode: language
        )
    }
}

enum LanguageMismatchDetector {
    /// Evidence windows below this confidence are ignored.
    static let minimumEvidenceConfidence = 0.7
    /// Share of a segment's trusted evidence that must be Spanish or Catalan.
    static let romanceEvidenceShare = 0.6
    /// Below this share of English in the recording's trusted evidence,
    /// isolated English segments without decisive evidence are suspect.
    static let englishMinorityShare = 0.2
    /// An English run spanning at least this long is a real English stretch
    /// and is never treated as isolated.
    static let sustainedEnglishDuration: TimeInterval = 12
    /// Mismatched segments closer than this merge into one range; the same
    /// gap holds an English run together.
    static let maximumJoiningGap: TimeInterval = 2
    /// Audio decoded around each range so Whisper has context.
    static let contextPadding: TimeInterval = 5
    static let minimumContextDuration: TimeInterval = 10

    /// - Parameters:
    ///   - segments: candidate fast-engine segments of one recording.
    ///   - observations: acoustic/live language evidence of that recording.
    ///   - excluded: ranges already handled (Catalan regions, failed
    ///     Catalan verification); segments whose midpoint falls inside are
    ///     left alone so the existing Catalan pass is not duplicated.
    static func ranges(
        segments: [TranscriptSegment],
        observations: [AcousticLanguageObservation],
        excluded: [(start: TimeInterval, end: TimeInterval)] = []
    ) -> [LanguageMismatchRange] {
        let trusted = observations.filter {
            $0.confidence >= minimumEvidenceConfidence && ["es", "ca", "en"].contains(code($0.languageCode))
        }
        let sorted = segments.sorted { $0.startTime < $1.startTime }
        let classified = sorted.map { (segment: $0, text: TextLanguageClassifier.classify($0.text)) }

        // Recording-level English share and dominant Romance language.
        func duration(_ language: String) -> TimeInterval {
            trusted.filter { code($0.languageCode) == language }.reduce(0) { $0 + ($1.endTime - $1.startTime) }
        }
        let spanish = duration("es"), catalan = duration("ca"), english = duration("en")
        let total = spanish + catalan + english
        let englishIsMinority = total > 0 && english / total < englishMinorityShare
        let dominantRomance: String? = spanish + catalan > 0 ? (catalan > spanish ? "ca" : "es") : nil

        // English runs: consecutive English segments (fillers in between do
        // not break them) whose span reaches the sustained duration.
        var sustained = Set<UUID>()
        var run: [TranscriptSegment] = []
        func closeRun() {
            if let first = run.first, let last = run.last, last.endTime - first.startTime >= sustainedEnglishDuration {
                sustained.formUnion(run.map(\.id))
            }
            run = []
        }
        for item in classified {
            if item.text.isFillerOnly { continue }
            if item.text.language == .en {
                if let last = run.last, item.segment.startTime - last.endTime > maximumJoiningGap { closeRun() }
                run.append(item.segment)
            } else {
                closeRun()
            }
        }
        closeRun()

        var flagged: [(segment: TranscriptSegment, language: String, basis: LanguageMismatchRange.Basis)] = []
        for item in classified where item.text.language == .en {
            let midpoint = (item.segment.startTime + item.segment.endTime) / 2
            if excluded.contains(where: { midpoint >= $0.start && midpoint <= $0.end }) { continue }
            switch evidence(for: item.segment, in: trusted) {
            case let .romance(language):
                flagged.append((item.segment, language, .evidence))
            case .english:
                continue
            case nil:
                if englishIsMinority, !sustained.contains(item.segment.id), let dominantRomance {
                    flagged.append((item.segment, dominantRomance, .isolatedEnglish))
                }
            }
        }

        var ranges: [LanguageMismatchRange] = []
        for item in flagged {
            if let last = ranges.last, last.language == item.language,
               item.segment.startTime - last.endTime <= maximumJoiningGap {
                ranges[ranges.count - 1] = LanguageMismatchRange(
                    startTime: last.startTime,
                    endTime: max(last.endTime, item.segment.endTime),
                    language: last.language,
                    basis: last.basis == .evidence || item.basis == .evidence ? .evidence : .isolatedEnglish,
                    segmentIDs: last.segmentIDs + [item.segment.id]
                )
            } else {
                ranges.append(LanguageMismatchRange(
                    startTime: item.segment.startTime, endTime: item.segment.endTime,
                    language: item.language, basis: item.basis, segmentIDs: [item.segment.id]
                ))
            }
        }
        return ranges
    }

    private enum Evidence: Equatable { case romance(String), english }

    private static func evidence(
        for segment: TranscriptSegment,
        in observations: [AcousticLanguageObservation]
    ) -> Evidence? {
        var durations: [String: TimeInterval] = [:]
        for observation in observations {
            let overlap = min(observation.endTime, segment.endTime) - max(observation.startTime, segment.startTime)
            if overlap > 0 { durations[code(observation.languageCode), default: 0] += overlap }
        }
        // A zero-length segment still takes the evidence around its instant.
        if durations.isEmpty, segment.endTime <= segment.startTime,
           let around = observations.first(where: { $0.startTime <= segment.startTime && $0.endTime >= segment.startTime }) {
            durations[code(around.languageCode)] = 1
        }
        let total = durations.values.reduce(0, +)
        guard total > 0 else { return nil }
        let spanish = durations["es", default: 0], catalan = durations["ca", default: 0]
        if (spanish + catalan) / total >= romanceEvidenceShare {
            return .romance(catalan > spanish ? "ca" : "es")
        }
        if durations["en", default: 0] / total >= romanceEvidenceShare { return .english }
        return nil
    }

    static func code(_ identifier: String) -> String {
        identifier.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map { String($0).lowercased() } ?? identifier.lowercased()
    }
}

// MARK: - Applying the second pass

enum LanguageMismatchRepair {
    struct Result: Equatable, Sendable {
        let segments: [TranscriptSegment]
        let reviewIntervals: [TranscriptReviewInterval]
        let replacedRanges: Int
        let unresolvedRanges: Int

        /// Recorded in the transcription version's engine parameters.
        func parameters(ranges: [LanguageMismatchRange]) -> [String: String] {
            let seconds = ranges.reduce(0) { $0 + ($1.endTime - $1.startTime) }
            return [
                "languageMismatchRanges": "\(ranges.count)",
                "languageMismatchReplacedRanges": "\(replacedRanges)",
                "languageMismatchUnresolvedRanges": "\(unresolvedRanges)",
                "languageMismatchSecondsRetranscribed": String(format: "%.1f", seconds),
                "languageMismatchForcedLanguages": Array(Set(ranges.map(\.language))).sorted().joined(separator: ",")
            ]
        }
    }

    /// Replaces the fast segments of a range only when the second pass gave
    /// text for it whose language is the forced one; otherwise keeps them and
    /// adds a `languageMismatchUnresolved` review interval. `retranscribed`
    /// nil means the second pass failed as a whole.
    static func apply(
        ranges: [LanguageMismatchRange],
        to segments: [TranscriptSegment],
        retranscribed: [TranscriptSegment]?,
        meetingID: UUID,
        recordingID: UUID
    ) -> Result {
        var output = segments
        var reviews: [TranscriptReviewInterval] = []
        var replaced = 0
        for range in ranges {
            let region = range.region
            let candidates = (retranscribed ?? []).filter { region.containsMidpoint(of: $0) }
            let text = candidates.map(\.text).joined(separator: " ")
            let matches = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && TextLanguageClassifier.classify(text).language?.rawValue == range.language
            guard matches else {
                reviews.append(TranscriptReviewInterval(
                    meetingID: meetingID, sourceRecordingID: recordingID,
                    startTime: range.startTime, endTime: range.endTime,
                    reason: .languageMismatchUnresolved
                ))
                continue
            }
            output.removeAll { region.containsMidpoint(of: $0) && !candidates.contains($0) }
            output.append(contentsOf: candidates)
            replaced += 1
        }
        return Result(
            segments: output.sorted { $0.startTime < $1.startTime },
            reviewIntervals: reviews,
            replacedRanges: replaced,
            unresolvedRanges: ranges.count - replaced
        )
    }
}
