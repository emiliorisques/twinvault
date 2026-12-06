import AVFoundation
import CoreMedia
import Foundation

/// Converts capture buffers into the 16 kHz mono float analysis copy. One
/// instance is confined to the thread or queue that delivers its buffers,
/// which is why the unchecked conformance is safe.
final class LivePCMConverter: @unchecked Sendable {
    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: LiveLanguageIdentificationSession.sampleRate,
        channels: 1,
        interleaved: false
    )!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        if inputFormat != buffer.format {
            inputFormat = buffer.format
            converter = AVAudioConverter(from: buffer.format, to: outputFormat)
        }
        guard let converter, buffer.frameLength > 0 else { return [] }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    func convert(_ sampleBuffer: CMSampleBuffer) -> [Float] {
        guard let description = sampleBuffer.formatDescription else { return [] }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(sampleBuffer.numSamples)
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return [] }
        pcm.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frames),
            into: pcm.mutableAudioBufferList
        )
        guard status == noErr else { return [] }
        return convert(pcm)
    }
}

/// Where the microphone analysis tap is installed. Production uses
/// `AVAudioEngineTapInstaller`; tests inject a fake to call the exact block
/// that `LiveMicrophoneAnalysisTap.start` installs.
///
/// The block is `@Sendable` on purpose: a closure written inline at a call
/// site in a `@MainActor` type is then nonisolated (Swift does not give
/// `@Sendable` closures the enclosing actor), so it cannot silently inherit
/// main-actor isolation and trap on AVAudioEngine's real-time thread, which
/// was the 6 Dec crash. Touching main-actor state from it is a compile error.
@MainActor
protocol AudioTapInstalling: AnyObject {
    var inputFormat: AVAudioFormat { get }
    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    )
    func start() throws
    func stop()
}

/// The real microphone input of an `AVAudioEngine`.
@MainActor
final class AVAudioEngineTapInstaller: AudioTapInstalling {
    private let engine = AVAudioEngine()

    var inputFormat: AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }

    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        block: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    ) {
        engine.inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: format, block: block)
    }

    func start() throws {
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// Side microphone tap for analysis only. The evidence file keeps being
/// written by `AVAudioRecorder`; this engine only reads the same input.
@MainActor
final class LiveMicrophoneAnalysisTap {
    private let installer: any AudioTapInstalling
    private var isRunning = false

    init(installer: any AudioTapInstalling = AVAudioEngineTapInstaller()) {
        self.installer = installer
    }

    /// Starts the tap. `onFirstBuffer` receives the wall-clock time of the
    /// first analysed sample so the caller can map it onto the file timeline.
    func start(
        inbox: LivePCMInbox,
        onFirstBuffer: @escaping @Sendable (Date) -> Void
    ) throws {
        let format = installer.inputFormat
        let block = Self.makeTapBlock(inbox: inbox, onFirstBuffer: onFirstBuffer)
        installer.installTap(bufferSize: 4_096, format: format, block: block)
        try installer.start()
        isRunning = true
    }

    /// Builds the real-time tap callback. It is `nonisolated` and `@Sendable`
    /// on purpose: AVAudioEngine calls it on its own audio thread, and a
    /// closure written inline in this `@MainActor` class would inherit main-actor
    /// isolation and trap Swift 6's executor check on the first buffer.
    nonisolated static func makeTapBlock(
        inbox: LivePCMInbox,
        onFirstBuffer: @escaping @Sendable (Date) -> Void
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        let converter = LivePCMConverter()
        let firstSampleTime = OSAllocatedUnfairLockBox<AVAudioFramePosition?>(nil)
        return { buffer, when in
            let samples = converter.convert(buffer)
            let start: AVAudioFramePosition = firstSampleTime.update { current in
                if current == nil {
                    let bufferDuration = Double(buffer.frameLength) / buffer.format.sampleRate
                    onFirstBuffer(Date.now.addingTimeInterval(-bufferDuration))
                    return when.sampleTime
                }
                return current
            } ?? when.sampleTime
            let streamTime = when.isSampleTimeValid
                ? Double(when.sampleTime - start) / buffer.format.sampleRate
                : nil
            inbox.push(samples, streamTime: streamTime)
        }
    }

    func stop() {
        guard isRunning else { return }
        installer.stop()
        isRunning = false
    }
}

/// Tiny lock box used from the real-time tap callback.
final class OSAllocatedUnfairLockBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    /// Applies `transform` and returns the stored value afterwards.
    func update(_ transform: (Value) -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        value = transform(value)
        return value
    }
}

/// The system-audio capture's analysis tee (`ScreenCaptureSystemAudioService`),
/// injectable so tests can call the exact sink that `start` installs.
@MainActor
protocol SystemAudioAnalysisTeeing: AnyObject {
    func setAnalysisSink(_ sink: (@Sendable (CMSampleBuffer, TimeInterval) -> Void)?)
}

extension ScreenCaptureSystemAudioService: SystemAudioAnalysisTeeing {}

/// Composes the microphone side tap and the system-audio tee with one live
/// session per channel. Any tap failure simply leaves that channel without
/// live evidence; capture is never affected.
@MainActor
final class LocalLiveLanguageAnalysisService: LiveLanguageAnalysisService {
    private let engine: any SampleLanguageIdentifying
    private weak var systemAudio: (any SystemAudioAnalysisTeeing)?
    private let makeMicrophoneTapInstaller: @MainActor () -> any AudioTapInstalling
    private var microphoneTap: LiveMicrophoneAnalysisTap?
    private var sessions: [UUID: LiveLanguageIdentificationSession] = [:]

    init(
        engine: any SampleLanguageIdentifying,
        systemAudio: (any SystemAudioAnalysisTeeing)?,
        makeMicrophoneTapInstaller: @escaping @MainActor () -> any AudioTapInstalling = { AVAudioEngineTapInstaller() }
    ) {
        self.engine = engine
        self.systemAudio = systemAudio
        self.makeMicrophoneTapInstaller = makeMicrophoneTapInstaller
    }

    /// The live inbox of one channel's session (tests and diagnostics).
    func liveInbox(for recordingID: UUID) -> LivePCMInbox? {
        sessions[recordingID]?.inbox
    }

    func start(microphone: AudioRecordingReference?, systemAudio systemRecording: AudioRecordingReference?) {
        sessions = [:]
        if let microphone {
            let session = LiveLanguageIdentificationSession(engine: engine)
            let tap = LiveMicrophoneAnalysisTap(installer: makeMicrophoneTapInstaller())
            let fileStart = microphone.createdAt
            do {
                try tap.start(inbox: session.inbox) { firstSample in
                    Task { await session.setTimelineOffset(firstSample.timeIntervalSince(fileStart)) }
                }
                microphoneTap = tap
                sessions[microphone.id] = session
                Task { await session.start() }
            } catch {
                tap.stop()
            }
        }
        if let systemRecording, let systemAudio {
            // The system file starts at its first sample, which is the tee's zero.
            let session = LiveLanguageIdentificationSession(engine: engine, timelineOffset: 0)
            systemAudio.setAnalysisSink(Self.makeSystemAudioSink(inbox: session.inbox))
            sessions[systemRecording.id] = session
            Task { await session.start() }
        }
    }

    /// The system-audio sink. Built in a `nonisolated` function for the same
    /// reason as the microphone tap block: it runs on the capture writer's
    /// queue, never on the main actor.
    nonisolated static func makeSystemAudioSink(
        inbox: LivePCMInbox
    ) -> @Sendable (CMSampleBuffer, TimeInterval) -> Void {
        let converter = LivePCMConverter()
        return { sampleBuffer, streamTime in
            inbox.push(converter.convert(sampleBuffer), streamTime: streamTime)
        }
    }

    func finish() async -> [UUID: PrecomputedLanguageEvidence] {
        microphoneTap?.stop()
        microphoneTap = nil
        systemAudio?.setAnalysisSink(nil)
        var result: [UUID: PrecomputedLanguageEvidence] = [:]
        for (recordingID, session) in sessions {
            result[recordingID] = await session.finish()
        }
        sessions = [:]
        return result
    }
}
