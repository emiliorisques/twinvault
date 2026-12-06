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

        // Overlap between every reference/hypothesis pair, then the
        // one-to-one mapping that maximises shared time.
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

    /// One-to-one reference → hypothesis mapping with the most shared time:
    /// a maximum-weight bipartite assignment (Hungarian algorithm, O(n³)),
    /// optimal for any number of speakers. Pairs with no shared time are left
    /// unmapped; they would not change any measure.
    static func bestMapping(
        references: [String],
        hypotheses: [String],
        overlap: [String: [String: Int]]
    ) -> [String: String] {
        let size = max(references.count, hypotheses.count)
        guard size > 0 else { return [:] }
        func weight(_ row: Int, _ column: Int) -> Int {
            guard row < references.count, column < hypotheses.count else { return 0 }
            return overlap[references[row]]?[hypotheses[column]] ?? 0
        }
        let maximum = (0..<size).flatMap { row in (0..<size).map { weight(row, $0) } }.max() ?? 0
        // Minimise cost = maximum - weight (1-based arrays, classic form).
        let infinity = Int.max / 4
        var u = [Int](repeating: 0, count: size + 1)
        var v = [Int](repeating: 0, count: size + 1)
        var match = [Int](repeating: 0, count: size + 1) // column -> row
        var way = [Int](repeating: 0, count: size + 1)
        for row in 1...size {
            match[0] = row
            var column0 = 0
            var minimum = [Int](repeating: infinity, count: size + 1)
            var used = [Bool](repeating: false, count: size + 1)
            repeat {
                used[column0] = true
                let row0 = match[column0]
                var delta = infinity
                var column1 = 0
                for column in 1...size where !used[column] {
                    let cost = maximum - weight(row0 - 1, column - 1) - u[row0] - v[column]
                    if cost < minimum[column] {
                        minimum[column] = cost
                        way[column] = column0
                    }
                    if minimum[column] < delta {
                        delta = minimum[column]
                        column1 = column
                    }
                }
                for column in 0...size {
                    if used[column] {
                        u[match[column]] += delta
                        v[column] -= delta
                    } else {
                        minimum[column] -= delta
                    }
                }
                column0 = column1
            } while match[column0] != 0
            repeat {
                let column1 = way[column0]
                match[column0] = match[column1]
                column0 = column1
            } while column0 != 0
        }
        var mapping: [String: String] = [:]
        for column in 1...size {
            let row = match[column] - 1
            guard row >= 0, row < references.count, column - 1 < hypotheses.count,
                  weight(row, column - 1) > 0 else { continue }
            mapping[references[row]] = hypotheses[column - 1]
        }
        return mapping
    }
}
