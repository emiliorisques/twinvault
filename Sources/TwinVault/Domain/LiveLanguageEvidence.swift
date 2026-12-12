import Foundation

/// Language observations gathered from an analysis tap while recording
/// (Step A). They are a cache for routing, never transcript evidence: the
/// router still plans windows on the finalized file and re-identifies
/// anything the live pass did not cover reliably.
struct PrecomputedLanguageEvidence: Equatable, Sendable {
    /// Observations on the recording file's timeline.
    let observations: [AcousticLanguageObservation]
    /// File-timeline intervals the live pass actually analysed.
    let analyzedIntervals: [SpeechTurn]
    /// Fraction of live samples dropped because analysis fell behind.
    let droppedSampleRatio: Double
    /// False when the live pass hit an engine error or could not map its
    /// clock onto the file timeline.
    let isComplete: Bool

    static let maximumDroppedSampleRatio = 0.02

    var isReliable: Bool {
        isComplete && droppedSampleRatio <= Self.maximumDroppedSampleRatio
    }
}

enum LanguageEvidenceSource: String, Sendable {
    case live
    case postHoc = "post-hoc"
    case mixed
}

struct LanguageIdentificationResult: Equatable, Sendable {
    let observations: [AcousticLanguageObservation]
    let source: LanguageEvidenceSource
    let reusedWindowCount: Int
    let totalWindowCount: Int
    /// The speech windows the analysis planned (voice activity evidence for
    /// the hallucination filter); nil when the identifier does not say.
    var speechWindows: [SpeechTurn]? = nil
    /// Every sound the detector found, also those too short for a window.
    var speechTurns: [SpeechTurn] = []
}

/// Decides, per file-planned language window, whether live observations can be
/// reused. Pure and deterministic.
enum LanguageEvidenceReusePlanner {
    static let minimumCoverage = 0.8

    struct Plan: Equatable, Sendable {
        let reusedObservations: [AcousticLanguageObservation]
        let reusedWindowCount: Int
        let remainingWindows: [SpeechTurn]
    }

    static func plan(windows: [SpeechTurn], evidence: PrecomputedLanguageEvidence?) -> Plan {
        guard let evidence, evidence.isReliable else {
            return Plan(reusedObservations: [], reusedWindowCount: 0, remainingWindows: windows)
        }
        let analyzed = merged(evidence.analyzedIntervals)
        var reused: [AcousticLanguageObservation] = []
        var reusedCount = 0
        var remaining: [SpeechTurn] = []
        for window in windows {
            let duration = window.endTime - window.startTime
            guard duration > 0 else { continue }
            let covered = analyzed.reduce(0) { $0 + overlap(window, $1.startTime, $1.endTime) }
            let clipped = evidence.observations.compactMap { observation -> AcousticLanguageObservation? in
                let start = max(window.startTime, observation.startTime)
                let end = min(window.endTime, observation.endTime)
                guard end > start else { return nil }
                return AcousticLanguageObservation(
                    startTime: start,
                    endTime: end,
                    languageCode: observation.languageCode,
                    confidence: observation.confidence
                )
            }
            if covered / duration >= minimumCoverage, !clipped.isEmpty {
                reused.append(contentsOf: clipped)
                reusedCount += 1
            } else {
                remaining.append(window)
            }
        }
        return Plan(
            reusedObservations: reused.sorted { $0.startTime < $1.startTime },
            reusedWindowCount: reusedCount,
            remainingWindows: remaining
        )
    }

    private static func overlap(_ window: SpeechTurn, _ start: TimeInterval, _ end: TimeInterval) -> TimeInterval {
        max(0, min(window.endTime, end) - max(window.startTime, start))
    }

    private static func merged(_ intervals: [SpeechTurn]) -> [SpeechTurn] {
        var result: [SpeechTurn] = []
        for interval in intervals.sorted(by: { $0.startTime < $1.startTime }) {
            if let last = result.last, interval.startTime <= last.endTime {
                result[result.count - 1] = SpeechTurn(
                    startTime: last.startTime,
                    endTime: max(last.endTime, interval.endTime)
                )
            } else {
                result.append(interval)
            }
        }
        return result
    }
}

/// Runs live language identification for the channels of the meeting being
/// recorded. Implementations use side analysis taps and must never block or
/// alter the evidence capture path.
@MainActor
protocol LiveLanguageAnalysisService: AnyObject {
    func start(microphone: AudioRecordingReference?, systemAudio: AudioRecordingReference?)
    /// Stops the taps and returns evidence keyed by recording ID. Must return
    /// promptly; unfinished analysis is simply left for post-hoc identification.
    func finish() async -> [UUID: PrecomputedLanguageEvidence]
}
