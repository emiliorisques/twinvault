import Foundation

/// Fix 2 (11 Dec): Whisper invents short phrases in silence. A real
/// re-transcription of a 47-minute call gave «Thank you.» ×28, «S.» ×11 and
/// «Hmm» ×7 in silent stretches, many after the call had ended (the
/// recording ran ~17 minutes longer). After transcription and before
/// saving, those segments are removed, counted in the engine parameters and
/// recorded as silent `suspectedHallucinationRemoved` review intervals, so
/// nothing disappears unseen.
///
/// Voice activity signal: the speech windows of the routing provider's
/// language analysis (`LanguageAnalysisWindowPlanner.speechWindows` over the
/// energy detector's turns: windows with ≥ 1.2 s of detected speech, so
/// clicks and breathing do not count) together with the recording's
/// diarization turns, when it has any. Without the speech windows (another
/// provider, the language analysis failed, or it found no window at all)
/// nothing is removed: the absence of evidence is not evidence of silence.
///
/// Real speech wins over the filter (Codex r1): a segment that touches a
/// diarization turn, or a short detected sound that formed no window (an
/// isolated «Sí» of half a second), is never removed, whatever share of the
/// segment it covers. Keeping an invented phrase is better than losing one
/// that was said.
///
/// End of the call: no stored signal marks it (the meeting's `endDate` is
/// when recording stopped; capture issues record failures, not the call
/// ending; calendar times are plans). So the end of the call is taken as
/// the end of the last voice activity on the system channel when what
/// follows is a voice-free tail of at least `minimumTrailingSilence`.
enum SilenceHallucinationFilter {
    /// (a) A segment of at most this many words…
    static let maximumShortWords = 3
    /// …whose normalised text appears at least this many times in the recording…
    static let minimumRepetitions = 3
    /// …and of which less than this share overlaps voice activity.
    static let maximumVoiceOverlapShare = 0.25
    /// (b) A voice-free tail of the system channel at least this long means
    /// the call ended where the voice activity ended. Two minutes: a remote
    /// side silent that long while the call goes on is rare, and even then
    /// Whisper text there has no voice under it.
    static let minimumTrailingSilence: TimeInterval = 120
    /// Text starting within this much of the last voice activity is kept.
    static let afterCallGrace: TimeInterval = 2
    /// (b) needs at least this much voice activity on the channel: with less,
    /// the detector may simply have missed a quiet call.
    static let minimumVoiceActivityForCallEnd: TimeInterval = 30
    /// Removed segments closer than this form one review interval.
    static let reviewMergeGap: TimeInterval = 30

    struct Result: Equatable, Sendable {
        let segments: [TranscriptSegment]
        let reviewIntervals: [TranscriptReviewInterval]
        let removedRepeated: Int
        let removedAfterCall: Int
        /// Recording time where the call was judged to end; nil when (b) did not apply.
        let callEnd: TimeInterval?
        let removedTexts: [String: Int]
        let hadSpeechEvidence: Bool

        /// Empty when there was no speech evidence (the filter did not run).
        var parameters: [String: String] {
            guard hadSpeechEvidence else { return [:] }
            var result = [
                "hallucinationFilterSpeechEvidence": "speechWindows+diarization",
                "hallucinationFilterRemovedRepeated": "\(removedRepeated)",
                "hallucinationFilterRemovedAfterCall": "\(removedAfterCall)"
            ]
            if let callEnd { result["hallucinationFilterCallEnd"] = String(format: "%.1f", callEnd) }
            if !removedTexts.isEmpty {
                // «thank you ×28, s ×11»: the most frequent first, at most 8.
                result["hallucinationFilterRemovedTexts"] = removedTexts
                    .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                    .prefix(8)
                    .map { "\($0.key) ×\($0.value)" }
                    .joined(separator: ", ")
            }
            return result
        }
    }

    static func apply(
        segments: [TranscriptSegment],
        speechWindows: [SpeechTurn]?,
        detectedTurns: [SpeechTurn] = [],
        diarizationTurns: [DiarizationTurn],
        channel: AudioRecordingReference.Channel,
        recordingDuration: TimeInterval?,
        meetingID: UUID,
        recordingID: UUID
    ) -> Result {
        guard let speechWindows, !speechWindows.isEmpty else {
            return Result(segments: segments, reviewIntervals: [], removedRepeated: 0, removedAfterCall: 0,
                          callEnd: nil, removedTexts: [:], hadSpeechEvidence: false)
        }
        func ranges(_ list: [(TimeInterval, TimeInterval)]) -> [ClosedRange<TimeInterval>] {
            list.filter { $0.1 > $0.0 }.map { $0.0...$0.1 }
        }
        let turns = ranges(diarizationTurns.filter { $0.sourceRecordingID == recordingID }.map { ($0.startTime, $0.endTime) })
        let voice = EchoTimeline.union(ranges(speechWindows.map { ($0.startTime, $0.endTime) }) + turns)
        let protected = EchoTimeline.union(turns + ranges(detectedTurns.map { ($0.startTime, $0.endTime) }))
        /// Any contact with a diarization turn or a detected sound.
        func touchesSpeech(_ segment: TranscriptSegment) -> Bool {
            protected.contains { segment.startTime < $0.upperBound && max(segment.endTime, segment.startTime) > $0.lowerBound }
        }
        func voiceShare(_ segment: TranscriptSegment) -> Double {
            let duration = segment.endTime - segment.startTime
            guard duration > 0 else {
                return voice.contains { $0.contains(segment.startTime) } ? 1 : 0
            }
            return EchoTimeline.overlap([segment.startTime...segment.endTime], voice) / duration
        }

        // (b) End of the call on the system channel.
        var callEnd: TimeInterval?
        if channel == .systemAudio, let lastVoice = voice.last?.upperBound,
           EchoTimeline.duration(voice) >= minimumVoiceActivityForCallEnd {
            let end = max(recordingDuration ?? 0, segments.map(\.endTime).max() ?? 0)
            if end - lastVoice >= minimumTrailingSilence { callEnd = lastVoice }
        }

        // (a) Short texts repeated across the recording.
        let normalized = segments.map { WhisperHallucinationFilter.normalize($0.text) }
        var counts: [String: Int] = [:]
        for text in normalized where !text.isEmpty { counts[text, default: 0] += 1 }

        var kept: [TranscriptSegment] = []
        var removed: [TranscriptSegment] = []
        var repeated = 0, afterCall = 0
        var texts: [String: Int] = [:]
        for (segment, text) in zip(segments, normalized) {
            let share = voiceShare(segment)
            if touchesSpeech(segment) {
                kept.append(segment)
                continue
            }
            if let callEnd, segment.startTime >= callEnd + afterCallGrace, share == 0 {
                afterCall += 1
            } else if !text.isEmpty,
                      text.split(separator: " ").count <= maximumShortWords,
                      (counts[text] ?? 0) >= minimumRepetitions,
                      share < maximumVoiceOverlapShare {
                repeated += 1
            } else {
                kept.append(segment)
                continue
            }
            removed.append(segment)
            texts[text.isEmpty ? "(vacío)" : text, default: 0] += 1
        }

        var intervals: [TranscriptReviewInterval] = []
        var open: (start: TimeInterval, end: TimeInterval)?
        for segment in removed.sorted(by: { $0.startTime < $1.startTime }) {
            if let current = open, segment.startTime - current.end <= reviewMergeGap,
               !kept.contains(where: { $0.startTime >= current.end && $0.endTime <= segment.startTime }) {
                open = (current.start, max(current.end, segment.endTime))
            } else {
                if let current = open { intervals.append(interval(current, meetingID, recordingID)) }
                open = (segment.startTime, segment.endTime)
            }
        }
        if let current = open { intervals.append(interval(current, meetingID, recordingID)) }

        return Result(
            segments: kept, reviewIntervals: intervals,
            removedRepeated: repeated, removedAfterCall: afterCall,
            callEnd: callEnd, removedTexts: texts, hadSpeechEvidence: true
        )
    }

    private static func interval(
        _ range: (start: TimeInterval, end: TimeInterval), _ meetingID: UUID, _ recordingID: UUID
    ) -> TranscriptReviewInterval {
        TranscriptReviewInterval(
            meetingID: meetingID, sourceRecordingID: recordingID,
            startTime: range.start, endTime: range.end, reason: .suspectedHallucinationRemoved
        )
    }
}
