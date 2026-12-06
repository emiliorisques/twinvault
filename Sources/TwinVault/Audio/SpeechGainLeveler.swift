import AVFAudio
import Foundation

/// Evens out loud and quiet voices in one microphone before speaker
/// diarization. Two people sharing a room reach the microphone at very
/// different levels (a measured case: 8–10 dB apart); the segmentation model
/// then tends to miss the quieter voice or fold it into the louder one.
///
/// Gain is computed per short frame from that frame's own RMS, raised toward
/// the level of the loudest speech and capped, so quiet speech is lifted while
/// silence and room noise are left as they are. Pure arithmetic: tested
/// without audio files.
struct SpeechGainLeveler: Sendable {
    var frameDuration: TimeInterval = 0.4
    /// Upper bound for the boost of a quiet frame (12 dB ≈ ×4).
    var maximumGainDecibels: Float = 12
    /// Frames quieter than this (dBFS) are treated as silence and never boosted.
    var silenceFloorDecibels: Float = -50
    /// Speech level used as reference: this percentile of speech-frame RMS.
    var referencePercentile: Double = 0.9

    /// One linear gain per frame, ≥ 1.
    func frameGains(frameRMS: [Float]) -> [Float] {
        let floor = Self.linear(decibels: silenceFloorDecibels)
        let speech = frameRMS.filter { $0 > floor }.sorted()
        guard !speech.isEmpty else { return frameRMS.map { _ in 1 } }
        let index = min(speech.count - 1, Int((Double(speech.count - 1) * referencePercentile).rounded()))
        let reference = speech[index]
        let maximumGain = Self.linear(decibels: maximumGainDecibels)
        return frameRMS.map { rms in
            guard rms > floor else { return 1 }
            return min(maximumGain, max(1, reference / rms))
        }
    }

    /// Gain at a sample, linearly interpolated between frame centres so the
    /// level never jumps audibly at a frame boundary.
    static func gain(atSample sample: Int, frameLength: Int, gains: [Float]) -> Float {
        guard let first = gains.first else { return 1 }
        guard gains.count > 1, frameLength > 0 else { return first }
        let position = (Double(sample) + 0.5) / Double(frameLength) - 0.5
        if position <= 0 { return first }
        let lower = Int(position)
        if lower >= gains.count - 1 { return gains[gains.count - 1] }
        let fraction = Float(position - Double(lower))
        return gains[lower] + (gains[lower + 1] - gains[lower]) * fraction
    }

    /// Soft limit so boosted peaks never clip hard.
    static func limit(_ value: Float) -> Float {
        let threshold: Float = 0.9
        let magnitude = abs(value)
        guard magnitude > threshold else { return value }
        let headroom = 1 - threshold
        let compressed = threshold + headroom * tanh((magnitude - threshold) / headroom)
        return value < 0 ? -compressed : compressed
    }

    static func linear(decibels: Float) -> Float { pow(10, decibels / 20) }
}

enum SpeechGainLevelingError: Error {
    case unreadableAudio
}

/// Writes a levelled mono copy of a local recording. The copy stays on this
/// Mac in a temporary folder chosen by the caller, who deletes it afterwards;
/// the original file is only read.
struct LocalSpeechGainLevelingWriter: Sendable {
    var leveler = SpeechGainLeveler()
    private let chunkFrames: AVAudioFrameCount = 65_536

    func writeLevelledCopy(of source: URL, to destination: URL) throws {
        let input = try AVAudioFile(forReading: source)
        let sampleRate = input.processingFormat.sampleRate
        guard sampleRate > 0, input.length > 0,
              let monoFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sampleRate,
                  channels: 1,
                  interleaved: false
              ) else { throw SpeechGainLevelingError.unreadableAudio }
        let frameLength = max(1, Int(sampleRate * leveler.frameDuration))

        // Pass 1: RMS per frame of the mono mix.
        var frameRMS: [Float] = []
        var sumOfSquares: Double = 0
        var samplesInFrame = 0
        try forEachMonoChunk(of: input) { samples in
            for value in samples {
                sumOfSquares += Double(value * value)
                samplesInFrame += 1
                if samplesInFrame == frameLength {
                    frameRMS.append(Float((sumOfSquares / Double(frameLength)).squareRoot()))
                    sumOfSquares = 0
                    samplesInFrame = 0
                }
            }
        }
        if samplesInFrame > 0 {
            frameRMS.append(Float((sumOfSquares / Double(samplesInFrame)).squareRoot()))
        }
        let gains = leveler.frameGains(frameRMS: frameRMS)

        // Pass 2: apply the interpolated gain and write the copy.
        input.framePosition = 0
        let output = try AVAudioFile(
            forWriting: destination,
            settings: monoFormat.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        var sampleIndex = 0
        try forEachMonoChunk(of: input) { samples in
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: monoFormat,
                frameCapacity: AVAudioFrameCount(samples.count)
            ), let channel = buffer.floatChannelData?[0] else {
                throw SpeechGainLevelingError.unreadableAudio
            }
            for (offset, value) in samples.enumerated() {
                let gain = SpeechGainLeveler.gain(
                    atSample: sampleIndex + offset,
                    frameLength: frameLength,
                    gains: gains
                )
                channel[offset] = SpeechGainLeveler.limit(value * gain)
            }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            sampleIndex += samples.count
            try output.write(from: buffer)
        }
    }

    private func forEachMonoChunk(
        of file: AVAudioFile,
        _ body: ([Float]) throws -> Void
    ) throws {
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw SpeechGainLevelingError.unreadableAudio
        }
        let channels = Int(format.channelCount)
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: chunkFrames)
            let count = Int(buffer.frameLength)
            guard count > 0, let data = buffer.floatChannelData else { break }
            var mono = [Float](repeating: 0, count: count)
            for channel in 0..<channels {
                let samples = data[channel]
                for index in 0..<count { mono[index] += samples[index] }
            }
            if channels > 1 {
                let scale = 1 / Float(channels)
                for index in 0..<count { mono[index] *= scale }
            }
            try body(mono)
        }
    }
}
