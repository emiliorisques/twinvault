import Foundation

/// One hand-labelled turn of a local evaluation fixture: who really spoke when.
struct ReferenceSpeakerTurn: Codable, Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let speaker: String
}

/// Measures a diarization result against hand-labelled turns. Pure
/// arithmetic on timestamps; used by the opt-in local benchmark so tuning
/// decisions rest on numbers rather than impressions. Nothing leaves the Mac.
struct DiarizationEvaluation: Equatable, Sendable {
    /// Seconds of reference speech.
    let referenceSpeech: TimeInterval
    let missedSpeech: TimeInterval
    let falseAlarmSpeech: TimeInterval
    let speakerConfusion: TimeInterval
    /// Reference turns with less than half their time given to their mapped
    /// speaker: the «lost» short or quiet turns.
    let lostTurns: Int
    let referenceTurns: Int
    let referenceSpeakerCount: Int
    let hypothesisSpeakerCount: Int
    /// Reference speaker → hypothesis speaker it was mapped to (if any).
    let mapping: [String: String]

    /// Diarization error rate: (missed + false alarm + confusion) / reference speech.
    var errorRate: Double {
        guard referenceSpeech > 0 else { return 0 }
        return (missedSpeech + falseAlarmSpeech + speakerConfusion) / referenceSpeech
    }

    static func evaluate(
        hypothesis: [(start: TimeInterval, end: TimeInterval, speaker: String)],
        reference: [ReferenceSpeakerTurn],
        frame: TimeInterval = 0.01
    ) -> DiarizationEvaluation {
        let duration = max(
            reference.map(\.end).max() ?? 0,
            hypothesis.map(\.end).max() ?? 0
        )
        let frameCount = Int((duration / frame).rounded(.up))
        func labels(_ turns: [(TimeInterval, TimeInterval, String)]) -> [String?] {
            var result = [String?](repeating: nil, count: frameCount)
            for (start, end, speaker) in turns.sorted(by: { $0.0 < $1.0 }) {
                let lower = max(0, Int((start / frame).rounded()))
                let upper = min(frameCount, Int((end / frame).rounded()))
                guard lower < upper else { continue }
                for index in lower..<upper where result[index] == nil { result[index] = speaker }
            }
            return result
        }
        let referenceFrames = labels(reference.map { ($0.start, $0.end, $0.speaker) })
        let hypothesisFrames = labels(hypothesis.map { ($0.start, $0.end, $0.speaker) })

        // Overlap between every reference/hypothesis pair, then a one-to-one
        // mapping that maximises shared time (exhaustive for small meetings,
        // greedy beyond that).
        var overlap: [String: [String: Int]] = [:]
        for index in 0..<frameCount {
            if let ref = referenceFrames[index], let hyp = hypothesisFrames[index] {
                overlap[ref, default: [:]][hyp, default: 0] += 1
            }
        }
        let referenceSpeakers = Array(Set(reference.map(\.speaker))).sorted()
        let hypothesisSpeakers = Array(Set(hypothesis.map(\.speaker))).sorted()
        let mapping = bestMapping(
            references: referenceSpeakers,
            hypotheses: hypothesisSpeakers,
            overlap: overlap
        )

        var missed = 0, falseAlarm = 0, confusion = 0, speech = 0
        for index in 0..<frameCount {
            switch (referenceFrames[index], hypothesisFrames[index]) {
            case let (ref?, hyp?):
                speech += 1
                if mapping[ref] != hyp { confusion += 1 }
            case (.some, nil):
                speech += 1
                missed += 1
            case (nil, .some):
                falseAlarm += 1
            case (nil, nil):
                break
            }
        }

        let lost = reference.filter { turn in
            let lower = max(0, Int((turn.start / frame).rounded()))
            let upper = min(frameCount, Int((turn.end / frame).rounded()))
            guard lower < upper else { return false }
            let correct = (lower..<upper).filter { index in
                hypothesisFrames[index] != nil && hypothesisFrames[index] == mapping[turn.speaker]
            }.count
            return Double(correct) < Double(upper - lower) / 2
        }.count

        return DiarizationEvaluation(
            referenceSpeech: Double(speech) * frame,
            missedSpeech: Double(missed) * frame,
            falseAlarmSpeech: Double(falseAlarm) * frame,
            speakerConfusion: Double(confusion) * frame,
            lostTurns: lost,
            referenceTurns: reference.count,
            referenceSpeakerCount: referenceSpeakers.count,
            hypothesisSpeakerCount: hypothesisSpeakers.count,
            mapping: mapping
        )
    }

    private static func bestMapping(
        references: [String],
        hypotheses: [String],
        overlap: [String: [String: Int]]
    ) -> [String: String] {
        func score(_ mapping: [String: String]) -> Int {
            mapping.reduce(0) { $0 + (overlap[$1.key]?[$1.value] ?? 0) }
        }
        if references.count <= 6, hypotheses.count <= 6 {
            var best: [String: String] = [:]
            func search(_ index: Int, _ used: Set<String>, _ current: [String: String]) {
                if index == references.count {
                    if score(current) > score(best) { best = current }
                    return
                }
                search(index + 1, used, current)
                for hypothesis in hypotheses where !used.contains(hypothesis) {
                    var next = current
                    next[references[index]] = hypothesis
                    search(index + 1, used.union([hypothesis]), next)
                }
            }
            search(0, [], [:])
            return best
        }
        var mapping: [String: String] = [:]
        var used: Set<String> = []
        let pairs = overlap.flatMap { ref, row in row.map { (ref, $0.key, $0.value) } }
            .sorted { $0.2 > $1.2 }
        for (ref, hyp, _) in pairs where mapping[ref] == nil && !used.contains(hyp) {
            mapping[ref] = hyp
            used.insert(hyp)
        }
        return mapping
    }
}
