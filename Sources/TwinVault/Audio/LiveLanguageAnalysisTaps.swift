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

/// Side microphone tap for analysis only. The evidence file keeps being
/// written by `AVAudioRecorder`; this engine only reads the same input.
@MainActor
final class LiveMicrophoneAnalysisTap {
    private let engine = AVAudioEngine()
    private var isRunning = false

    /// Starts the tap. `onFirstBuffer` receives the wall-clock time of the
    /// first analysed sample so the caller can map it onto the file timeline.
    func start(
        inbox: LivePCMInbox,
        onFirstBuffer: @escaping @Sendable (Date) -> Void
    ) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let block = Self.makeTapBlock(inbox: inbox, onFirstBuffer: onFirstBuffer)
        // Pass the nonisolated block itself: a trailing closure written here
        // would inherit @MainActor again.
        input.installTap(onBus: 0, bufferSize: 4_096, format: format, block: block)
        engine.prepare()
        try engine.start()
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
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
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

/// Composes the microphone side tap and the system-audio tee with one live
/// session per channel. Any tap failure simply leaves that channel without
/// live evidence; capture is never affected.
@MainActor
final class LocalLiveLanguageAnalysisService: LiveLanguageAnalysisService {
    private let engine: any SampleLanguageIdentifying
    private weak var systemAudio: ScreenCaptureSystemAudioService?
    private var microphoneTap: LiveMicrophoneAnalysisTap?
    private var sessions: [UUID: LiveLanguageIdentificationSession] = [:]

    init(engine: any SampleLanguageIdentifying, systemAudio: ScreenCaptureSystemAudioService?) {
        self.engine = engine
        self.systemAudio = systemAudio
    }

    func start(microphone: AudioRecordingReference?, systemAudio systemRecording: AudioRecordingReference?) {
        sessions = [:]
        if let microphone {
            let session = LiveLanguageIdentificationSession(engine: engine)
            let tap = LiveMicrophoneAnalysisTap()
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
            let converter = LivePCMConverter()
            let inbox = session.inbox
            systemAudio.setAnalysisSink { sampleBuffer, streamTime in
                inbox.push(converter.convert(sampleBuffer), streamTime: streamTime)
            }
            sessions[systemRecording.id] = session
            Task { await session.start() }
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
