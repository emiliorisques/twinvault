import Foundation

/// Phase 5 (10 Dec): the post-Stop chain runs its model jobs side by side
/// instead of one after another, within these caps.
enum AutomaticProcessingConcurrency {
    /// At most this many model jobs (transcription or diarization) at once:
    /// Parakeet/Whisper and the diarizer share the GPU/ANE.
    static let maximumConcurrentHeavyJobs = 2
    /// The transcription engines (one Parakeet and one WhisperKit instance,
    /// shared by both channels) are not safe to call twice at once: the
    /// actors hold one `AsrManager` / `WhisperKit` pipeline whose decoding
    /// state is not reentrant. The two channels therefore take turns on the
    /// speech engine; the next one starts as soon as the engine returns,
    /// while the previous one is still being saved.
    static let speechEngineCapacity = 1
    /// One FluidAudio diarizer instance, same reasoning.
    static let diarizerCapacity = 1

    static func makeLimiter() -> HeavyJobLimiter {
        HeavyJobLimiter(
            limit: maximumConcurrentHeavyJobs,
            laneCapacities: [.speechEngine: speechEngineCapacity, .diarizer: diarizerCapacity]
        )
    }
}

/// A resource that jobs queue for (an engine instance).
struct ProcessingLane: Hashable, Sendable {
    let name: String
    init(_ name: String) { self.name = name }

    static let speechEngine = ProcessingLane("speechEngine")
    static let diarizer = ProcessingLane("diarizer")
}

/// Admits registered jobs by priority: a job starts when fewer than `limit`
/// jobs run, its lane has room, and no registered job of higher priority
/// (lower number) on the same lane is still waiting. The order in which jobs
/// start is therefore the same whatever order their tasks reach `acquire`.
actor HeavyJobLimiter {
    private let limit: Int
    private let laneCapacities: [ProcessingLane: Int]
    private var pending: [Int: ProcessingLane] = [:]
    private var running: [Int: ProcessingLane] = [:]
    private var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
    private(set) var maximumInFlight = 0
    private(set) var startOrder: [Int] = []

    init(limit: Int, laneCapacities: [ProcessingLane: Int] = [:]) {
        self.limit = max(1, limit)
        self.laneCapacities = laneCapacities
    }

    func register(_ priority: Int, lane: ProcessingLane) {
        pending[priority] = lane
    }

    /// Waits for a slot. Throws `CancellationError` when the task is
    /// cancelled first; the job is then withdrawn.
    func acquire(_ priority: Int) async throws {
        do {
            try Task.checkCancellation()
            guard pending[priority] != nil else { return }
            if canStart(priority) {
                start(priority)
                return
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        waiters[priority] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(priority) }
            }
        } catch {
            withdraw(priority)
            throw error
        }
    }

    /// Frees the slot. Safe to call twice.
    func release(_ priority: Int) {
        guard running.removeValue(forKey: priority) != nil else { return }
        wake()
    }

    /// The job will not run (skipped or cancelled): later jobs of its lane
    /// stop waiting for it.
    func withdraw(_ priority: Int) {
        pending.removeValue(forKey: priority)
        if let waiter = waiters.removeValue(forKey: priority) {
            waiter.resume(throwing: CancellationError())
        }
        wake()
    }

    private func cancelWaiter(_ priority: Int) {
        guard waiters[priority] != nil else { return }
        withdraw(priority)
    }

    private func canStart(_ priority: Int) -> Bool {
        guard let lane = pending[priority], running.count < limit else { return false }
        let capacity = laneCapacities[lane] ?? limit
        guard running.values.filter({ $0 == lane }).count < capacity else { return false }
        return !pending.contains { $0.key < priority && $0.value == lane }
    }

    private func start(_ priority: Int) {
        guard let lane = pending.removeValue(forKey: priority) else { return }
        running[priority] = lane
        startOrder.append(priority)
        maximumInFlight = max(maximumInFlight, running.count)
    }

    private func wake() {
        for priority in waiters.keys.sorted() where canStart(priority) {
            start(priority)
            waiters.removeValue(forKey: priority)?.resume()
        }
    }
}

/// Fires once; every `wait` before or after returns.
actor CompletionSignal {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        guard !fired else { return }
        fired = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func wait() async {
        if fired { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// Which job a warning belongs to, so warnings of concurrent jobs are merged
/// in the serial order (`MeetingProcessingWarning` order does not depend on
/// which job finished first).
enum ProcessingJobContext {
    struct Job: Sendable {
        let canonicalIndex: Int
        let stage: MeetingProcessingStage
    }

    @TaskLocal static var current: Job?
}

/// The serial order of the chain's stages and which of them are done. The
/// stored `.running(stage:)` is the first one not done: the stage the
/// serial chain would show, so resume and «interrupted» keep their meaning.
struct ProcessingStageTracker: Equatable, Sendable {
    let stages: [MeetingProcessingStage]
    private(set) var finished: Set<Int> = []
    private(set) var running: Set<Int> = []

    init(stages: [MeetingProcessingStage]) {
        self.stages = stages
    }

    mutating func start(_ index: Int) { running.insert(index) }

    mutating func finish(_ index: Int) {
        running.remove(index)
        finished.insert(index)
    }

    mutating func stop(_ index: Int) { running.remove(index) }

    var currentStage: MeetingProcessingStage? {
        stages.indices.first { !finished.contains($0) }.map { stages[$0] }
    }

    /// Stages running now, in serial order, without repeats.
    var runningStages: [MeetingProcessingStage] {
        var result: [MeetingProcessingStage] = []
        for index in running.sorted() where !result.contains(stages[index]) {
            result.append(stages[index])
        }
        return result
    }
}
