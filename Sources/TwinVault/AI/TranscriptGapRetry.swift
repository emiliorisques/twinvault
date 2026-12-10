import Foundation

/// Phase 4 (10 Dec): stretches where speech was detected but the fast engine
/// wrote nothing (`longUntranscribedInterval`, typically 8–15 s) are decoded
/// again by the multilingual engine through its regional pass, with the
/// language the evidence gives and the meeting vocabulary. A result is kept
/// only if it is real text in that language and not a known Whisper
/// hallucination.

/// Known texts Whisper produces from silence or noise, and repetition loops.
enum WhisperHallucinationFilter {
    /// Compared after `normalize` (lowercase, no accents, no punctuation).
    static let knownPhrases: [String] = [
        "subtitulos realizados por la comunidad de amara org",
        "subtitulos por la comunidad de amara org",
        "subtitulado por la comunidad de amara org",
        "amara org",
        "gracias por ver el video",
        "suscribete",
        "no olvides suscribirte",
        "dale like",
        "thanks for watching",
        "thank you for watching",
        "please subscribe",
        "subtitles by the amara org community",
        "subtitols realitzats per la comunitat d amara org",
        "gracies per veure el video"
    ]
    /// A loop: one phrase of 1–4 words repeated this many times in a row…
    static let loopRepetitions = 3
    /// …covering at least this share of the words.
    static let loopCoverage = 0.5

    static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        return String(folded.map { $0.isLetter || $0.isNumber ? $0 : " " })
            .split(separator: " ")
            .joined(separator: " ")
    }

    static func isHallucination(_ text: String) -> Bool {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return true }
        // Whole words only: «gracias por verlo» is not «gracias por ver».
        let padded = " \(normalized) "
        if knownPhrases.contains(where: { padded.contains(" \($0) ") }) { return true }
        return isLoop(normalized.split(separator: " ").map(String.init))
    }

    static func isLoop(_ words: [String]) -> Bool {
        guard words.count >= loopRepetitions else { return false }
        for size in 1...4 where size * loopRepetitions <= words.count {
            var index = 0
            while index + size * loopRepetitions <= words.count {
                let phrase = Array(words[index..<(index + size)])
                var repeats = 1
                var cursor = index + size
                while cursor + size <= words.count, Array(words[cursor..<(cursor + size)]) == phrase {
                    repeats += 1
                    cursor += size
                }
                if repeats >= loopRepetitions, Double(repeats * size) / Double(words.count) >= loopCoverage {
                    return true
                }
                index += 1
            }
        }
        return false
    }
}

/// Which gaps to retry, in which language, within the time budget.
enum TranscriptGapRetryPlanner {
    /// Audio decoded on each side of a gap.
    static let contextPadding: TimeInterval = 3
    /// At most this many gaps per recording…
    static let maximumGaps = 12
    /// …and at most this many seconds of gaps per recording (context aside).
    static let maximumSeconds: TimeInterval = 180

    struct Gap: Equatable, Sendable {
        let interval: TranscriptReviewInterval
        let language: String
        var region: TranscriptionRegion {
            TranscriptionRegion(
                startTime: interval.startTime, endTime: interval.endTime,
                contextStartTime: max(0, interval.startTime - contextPadding),
                contextEndTime: interval.endTime + contextPadding,
                languageCode: language
            )
        }
    }

    struct Plan: Equatable, Sendable {
        let gaps: [Gap]
        /// Gaps left out by the caps.
        let skippedByCap: Int
    }

    /// Chronological gaps until a cap is reached. The language is the one
    /// the trusted evidence gives for the gap (es, ca or en), else the
    /// recording's main language, else `fallbackLanguage`.
    static func plan(
        reviewIntervals: [TranscriptReviewInterval],
        observations: [AcousticLanguageObservation],
        fallbackLanguage: String
    ) -> Plan {
        let trusted = observations.filter {
            $0.confidence >= LanguageMismatchDetector.minimumEvidenceConfidence
                && ["es", "ca", "en"].contains(LanguageMismatchDetector.code($0.languageCode))
        }
        let main = dominant(in: trusted, from: -.infinity, to: .infinity) ?? fallbackLanguage
        let candidates = reviewIntervals
            .filter { $0.reason == .longUntranscribedInterval && $0.endTime > $0.startTime }
            .sorted { $0.startTime < $1.startTime }
        var gaps: [Gap] = []
        var seconds: TimeInterval = 0
        var skipped = 0
        for interval in candidates {
            let duration = interval.endTime - interval.startTime
            guard gaps.count < maximumGaps, seconds + duration <= maximumSeconds else {
                skipped += 1
                continue
            }
            seconds += duration
            gaps.append(Gap(
                interval: interval,
                language: dominant(in: trusted, from: interval.startTime, to: interval.endTime) ?? main
            ))
        }
        return Plan(gaps: gaps, skippedByCap: skipped)
    }

    private static func dominant(
        in observations: [AcousticLanguageObservation], from start: TimeInterval, to end: TimeInterval
    ) -> String? {
        var durations: [String: TimeInterval] = [:]
        for observation in observations {
            let overlap = min(observation.endTime, end) - max(observation.startTime, start)
            if overlap > 0 { durations[LanguageMismatchDetector.code(observation.languageCode), default: 0] += overlap }
        }
        return durations.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }?.key
    }
}

enum TranscriptGapRetry {
    struct Result: Equatable, Sendable {
        let segments: [TranscriptSegment]
        let reviewIntervals: [TranscriptReviewInterval]
        let filled: Int
        let rejectedAsHallucination: Int
        let rejectedForLanguage: Int

        func parameters(plan: TranscriptGapRetryPlanner.Plan) -> [String: String] {
            let seconds = plan.gaps.reduce(0) { $0 + ($1.interval.endTime - $1.interval.startTime) }
            return [
                "gapRetryTried": "\(plan.gaps.count)",
                "gapRetryFilled": "\(filled)",
                "gapRetrySeconds": String(format: "%.1f", seconds),
                "gapRetrySkippedByCap": "\(plan.skippedByCap)",
                "gapRetryRejectedHallucination": "\(rejectedAsHallucination)",
                "gapRetryRejectedLanguage": "\(rejectedForLanguage)",
                "gapRetryCap": "\(TranscriptGapRetryPlanner.maximumGaps) gaps/\(Int(TranscriptGapRetryPlanner.maximumSeconds)) s"
            ]
        }
    }

    /// Inserts the new segments of a gap when the text is non-empty, not a
    /// hallucination and in the gap's language. Its review interval is then
    /// replaced by what the new segments still leave uncovered, with the
    /// same minimum-gap rule as the original detection
    /// (`TranscriptCoveragePlanner`): a full recovery removes it, a partial
    /// one keeps the remainder, one in the middle splits it in two.
    /// `retranscribed` nil means the pass failed: nothing changes.
    static func apply(
        plan: TranscriptGapRetryPlanner.Plan,
        segments: [TranscriptSegment],
        reviewIntervals: [TranscriptReviewInterval],
        retranscribed: [TranscriptSegment]?
    ) -> Result {
        var output = segments
        var remaining = reviewIntervals
        var filled = 0, hallucinations = 0, wrongLanguage = 0
        for gap in plan.gaps {
            let region = gap.region
            let candidates = (retranscribed ?? []).filter { region.containsMidpoint(of: $0) }
            let text = candidates.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if WhisperHallucinationFilter.isHallucination(text) {
                hallucinations += 1
                continue
            }
            guard TextLanguageClassifier.classify(text).language?.rawValue == gap.language else {
                wrongLanguage += 1
                continue
            }
            output.append(contentsOf: candidates)
            if let index = remaining.firstIndex(where: { $0.id == gap.interval.id }) {
                remaining.replaceSubrange(index...index, with: uncovered(gap.interval, by: candidates))
            }
            filled += 1
        }
        return Result(
            segments: output.sorted { $0.startTime < $1.startTime },
            reviewIntervals: remaining,
            filled: filled,
            rejectedAsHallucination: hallucinations,
            rejectedForLanguage: wrongLanguage
        )
    }

    /// The parts of `interval` the recovered segments leave without text
    /// (at least `TranscriptGapRepairPlanner.minimumGapDuration` long). An
    /// unchanged interval keeps its id.
    static func uncovered(
        _ interval: TranscriptReviewInterval,
        by recovered: [TranscriptSegment]
    ) -> [TranscriptReviewInterval] {
        let gaps = TranscriptCoveragePlanner.uncoveredSpeechIntervals(
            speechTurns: [SpeechTurn(startTime: interval.startTime, endTime: interval.endTime)],
            transcriptSegments: recovered
        )
        if gaps == [TranscriptGap(startTime: interval.startTime, endTime: interval.endTime)] {
            return [interval]
        }
        return gaps.map {
            TranscriptReviewInterval(
                meetingID: interval.meetingID,
                sourceRecordingID: interval.sourceRecordingID,
                startTime: $0.startTime,
                endTime: $0.endTime,
                reason: interval.reason
            )
        }
    }
}
