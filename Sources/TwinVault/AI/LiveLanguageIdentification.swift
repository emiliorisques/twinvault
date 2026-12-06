import Foundation
import os

/// Bounded, lock-protected inbox written from real-time audio threads. A push
/// never waits: when analysis falls behind, samples are dropped and counted so
/// the evidence can be rejected later instead of slowing capture.
final class LivePCMInbox: @unchecked Sendable {
    struct Chunk: Sendable {
        /// Stream-relative start time, or nil when the chunk directly follows the previous one.
        let streamTime: TimeInterval?
        let samples: [Float]
    }

    private struct State {
        var chunks: [Chunk] = []
        var queuedSamples = 0
        var receivedSamples = 0
        var droppedSamples = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let capacitySamples: Int

    init(capacitySeconds: Double = 60, sampleRate: Double = LiveLanguageIdentificationSession.sampleRate) {
        capacitySamples = Int(capacitySeconds * sampleRate)
    }

    func push(_ samples: [Float], streamTime: TimeInterval?) {
        guard !samples.isEmpty else { return }
        state.withLock { state in
            state.receivedSamples += samples.count
            guard state.queuedSamples + samples.count <= capacitySamples else {
                state.droppedSamples += samples.count
                return
            }
            state.chunks.append(Chunk(streamTime: streamTime, samples: samples))
            state.queuedSamples += samples.count
        }
    }

    func drain() -> [Chunk] {
        state.withLock { state in
            let chunks = state.chunks
            state.chunks = []
            state.queuedSamples = 0
            return chunks
        }
    }

    /// Samples pushed so far, kept or dropped. Never reset by `drain`.
    var receivedSampleCount: Int {
        state.withLock { $0.receivedSamples }
    }

    var droppedSampleRatio: Double {
        state.withLock { state in
            state.receivedSamples > 0 ? Double(state.droppedSamples) / Double(state.receivedSamples) : 0
        }
    }
}

/// Live language identification for one channel (Step A). It applies the same
/// energy speech-turn rules and language-window planner as the post-hoc path
/// to a 16 kHz mono analysis copy, then asks the already-loaded local model
/// for each closed window. It never touches the evidence recording.
actor LiveLanguageIdentificationSession {
    static let sampleRate: Double = 16_000

    nonisolated let inbox: LivePCMInbox
    private let engine: any SampleLanguageIdentifying
    private let configuration: SpeechTurnDetectionConfiguration
    private let maximumBufferSeconds: Double
    /// File time = stream time + offset. Nil until the channel clock is mapped.
    private var timelineOffset: TimeInterval?
    private var levels: [Double] = []
    private var pendingFrame: [Float] = []
    private var buffer: [Float] = []
    private var bufferStartSample = 0
    private var totalSamples = 0
    private var committedFrame = 0
    private var observations: [AcousticLanguageObservation] = []
    private var analyzed: [SpeechTurn] = []
    private var failed = false
    private var loop: Task<Void, Never>?

    init(
        engine: any SampleLanguageIdentifying,
        timelineOffset: TimeInterval? = nil,
        configuration: SpeechTurnDetectionConfiguration = .init(),
        maximumBufferSeconds: Double = 90,
        inbox: LivePCMInbox = LivePCMInbox()
    ) {
        self.engine = engine
        self.timelineOffset = timelineOffset
        self.configuration = configuration
        self.maximumBufferSeconds = maximumBufferSeconds
        self.inbox = inbox
    }

    func setTimelineOffset(_ offset: TimeInterval) {
        if timelineOffset == nil { timelineOffset = offset }
    }

    func start(interval: Duration = .seconds(2)) {
        guard loop == nil else { return }
        loop = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                await self?.processAvailable()
                try? await Task.sleep(for: interval)
            }
        }
    }

    /// Stops the loop and returns a snapshot. The unanalysed tail is left to
    /// the post-hoc pass so Stop is never delayed by live analysis.
    func finish() -> PrecomputedLanguageEvidence {
        loop?.cancel()
        loop = nil
        ingest()
        return evidence()
    }

    func evidence() -> PrecomputedLanguageEvidence {
        let offset = timelineOffset ?? 0
        return PrecomputedLanguageEvidence(
            observations: observations.map {
                AcousticLanguageObservation(
                    startTime: $0.startTime + offset,
                    endTime: $0.endTime + offset,
                    languageCode: $0.languageCode,
                    confidence: $0.confidence
                )
            },
            analyzedIntervals: analyzed.map {
                SpeechTurn(startTime: $0.startTime + offset, endTime: $0.endTime + offset)
            },
            droppedSampleRatio: inbox.droppedSampleRatio,
            isComplete: !failed && timelineOffset != nil
        )
    }

    /// Ingests queued audio and identifies every closed window. `final`
    /// treats the end of the stream as a pause (used by tests and benchmarks).
    func processAvailable(final: Bool = false) async {
        ingest()
        guard !failed else { return }
        for window in closedWindows(final: final) {
            guard let samples = samples(for: window), Double(samples.count) >= Self.sampleRate else {
                continue
            }
            do {
                let result = try await engine.identifyLanguage(samples16kHz: samples)
                observations.append(AcousticLanguageObservation(
                    startTime: window.startTime,
                    endTime: window.endTime,
                    languageCode: result.languageCode,
                    confidence: result.confidence
                ))
                analyzed.append(window)
            } catch {
                failed = true
                return
            }
        }
    }

    // MARK: - Streaming segmentation

    private var frameSamples: Int { max(1, Int(configuration.frameDuration * Self.sampleRate)) }

    private func ingest() {
        for chunk in inbox.drain() {
            var samples = chunk.samples
            if let start = chunk.streamTime {
                let expected = Double(totalSamples) / Self.sampleRate
                let gap = start - expected
                if gap > 0.1 {
                    append([Float](repeating: 0, count: Int(min(gap, 120) * Self.sampleRate)))
                } else if gap < -0.1 {
                    samples.removeFirst(min(samples.count, Int(-gap * Self.sampleRate)))
                }
            }
            append(samples)
        }
    }

    private func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        buffer.append(contentsOf: samples)
        totalSamples += samples.count
        pendingFrame.append(contentsOf: samples)
        let size = frameSamples
        var index = 0
        while pendingFrame.count - index >= size {
            var squareSum: Double = 0
            for value in pendingFrame[index..<(index + size)] { squareSum += Double(value) * Double(value) }
            let rms = sqrt(squareSum / Double(size))
            levels.append(rms > 0 ? 20 * log10(rms) : -120)
            index += size
        }
        pendingFrame.removeFirst(index)
        let maximumSamples = Int(maximumBufferSeconds * Self.sampleRate)
        // Trim in ten-second steps so the copy is rare rather than per callback.
        if buffer.count > maximumSamples + Int(10 * Self.sampleRate) {
            let excess = buffer.count - maximumSamples
            buffer.removeFirst(excess)
            bufferStartSample += excess
        }
    }

    private func closedWindows(final: Bool) -> [SpeechTurn] {
        guard levels.count > committedFrame else { return [] }
        let frameDuration = configuration.frameDuration
        let sorted = levels.sorted()
        let noiseIndex = min(sorted.count - 1, sorted.count / 5)
        let threshold = min(
            configuration.maximumThresholdDB,
            max(configuration.minimumThresholdDB, sorted[noiseIndex] + configuration.noiseMarginDB)
        )
        let sliceStart = Double(committedFrame) * frameDuration
        let now = Double(levels.count) * frameDuration
        let turns = SpeechTurnBuilder.build(
            activeFrames: levels[committedFrame...].map { $0 >= threshold },
            frameDuration: frameDuration,
            audioDuration: now - sliceStart,
            minimumSpeechDuration: configuration.minimumSpeechDuration,
            maximumInternalSilence: configuration.maximumInternalSilence,
            padding: configuration.padding
        ).map { SpeechTurn(startTime: $0.startTime + sliceStart, endTime: $0.endTime + sliceStart) }

        // A turn is closed once a full joining pause (plus padding) has passed.
        let safe = final
            ? now
            : now - (configuration.maximumInternalSilence + configuration.padding + frameDuration)
        var finalized = turns.filter { $0.endTime <= safe }
        if let open = turns.first(where: { $0.endTime > safe }), safe - open.startTime >= 20 {
            // Long continuous speech: analyse complete 20 s blocks without waiting for a pause.
            let blocks = floor((safe - open.startTime) / 20)
            finalized.append(SpeechTurn(startTime: open.startTime, endTime: open.startTime + blocks * 20))
        }
        guard let last = finalized.last else { return [] }
        committedFrame = min(levels.count, Int(ceil(last.endTime / frameDuration)))
        return LanguageAnalysisWindowPlanner.windows(for: finalized)
    }

    private func samples(for window: SpeechTurn) -> [Float]? {
        let start = Int(window.startTime * Self.sampleRate) - bufferStartSample
        let end = min(Int(window.endTime * Self.sampleRate), totalSamples) - bufferStartSample
        guard start >= 0, end > start, end <= buffer.count else { return nil }
        return Array(buffer[start..<end])
    }
}
