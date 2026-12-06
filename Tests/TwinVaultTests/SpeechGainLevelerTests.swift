import AVFAudio
import XCTest
@testable import TwinVault

final class SpeechGainLevelerTests: XCTestCase {
    func testQuietSpeechIsRaisedTowardLoudSpeechAndSilenceIsUntouched() {
        let leveler = SpeechGainLeveler()
        let loud: Float = 0.2
        let quiet = loud * SpeechGainLeveler.linear(decibels: -9) // the measured 8–10 dB gap
        let silence: Float = 0.0005 // below -50 dBFS
        let gains = leveler.frameGains(frameRMS: [loud, quiet, silence, loud, quiet])

        XCTAssertEqual(gains[0], 1, accuracy: 0.001)
        XCTAssertEqual(gains[1] * quiet, loud, accuracy: 0.001, "quiet voice reaches the loud level")
        XCTAssertEqual(gains[2], 1, "room noise is not boosted")
    }

    func testBoostIsCappedForVeryQuietSpeech() {
        let leveler = SpeechGainLeveler()
        let gains = leveler.frameGains(frameRMS: [0.5, 0.5 * SpeechGainLeveler.linear(decibels: -30)])
        XCTAssertEqual(gains[1], SpeechGainLeveler.linear(decibels: 12), accuracy: 0.001)
    }

    func testAllSilenceKeepsUnityGain() {
        XCTAssertEqual(SpeechGainLeveler().frameGains(frameRMS: [0, 0.0001]), [1, 1])
    }

    func testGainIsInterpolatedBetweenFrameCentres() {
        let gains: [Float] = [1, 3]
        XCTAssertEqual(SpeechGainLeveler.gain(atSample: 0, frameLength: 100, gains: gains), 1)
        XCTAssertEqual(SpeechGainLeveler.gain(atSample: 99, frameLength: 100, gains: gains), 2, accuracy: 0.05)
        XCTAssertEqual(SpeechGainLeveler.gain(atSample: 199, frameLength: 100, gains: gains), 3)
    }

    func testLimiterNeverExceedsFullScale() {
        XCTAssertEqual(SpeechGainLeveler.limit(0.5), 0.5)
        XCTAssertLessThan(SpeechGainLeveler.limit(1), 1)
        XCTAssertLessThanOrEqual(SpeechGainLeveler.limit(4), 1)
        XCTAssertGreaterThanOrEqual(SpeechGainLeveler.limit(-4), -1)
    }

    /// Two synthetic voices: a loud 110 Hz one and a 190 Hz one 9 dB quieter,
    /// in four alternating turns, as in the measured room test.
    func testLevelledCopyBringsTheQuietVoiceCloseToTheLoudOne() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "TwinVaultGainTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "room.caf")
        let destination = directory.appending(path: "levelled.caf")
        let sampleRate = 16_000.0
        let turnSeconds = 2.0
        let loudAmplitude: Float = 0.3
        let quietAmplitude = loudAmplitude * SpeechGainLeveler.linear(decibels: -9)
        let turns: [(frequency: Double, amplitude: Float)] = [
            (110, loudAmplitude), (190, quietAmplitude), (110, loudAmplitude), (190, quietAmplitude)
        ]
        try writeTone(turns: turns, turnSeconds: turnSeconds, sampleRate: sampleRate, to: source)

        try LocalSpeechGainLevelingWriter().writeLevelledCopy(of: source, to: destination)

        let samples = try readMono(destination)
        let turnLength = Int(turnSeconds * sampleRate)
        XCTAssertEqual(samples.count, turnLength * turns.count)
        // Middle of each turn, away from the interpolated edges.
        func rms(turn: Int) -> Float {
            let start = turn * turnLength + turnLength / 4
            let slice = samples[start..<(start + turnLength / 2)]
            return (slice.reduce(0) { $0 + $1 * $1 } / Float(slice.count)).squareRoot()
        }
        let gapDecibels = 20 * log10(rms(turn: 0) / rms(turn: 1))
        XCTAssertLessThan(abs(gapDecibels), 1.5, "quiet turn levelled to within 1.5 dB")
        XCTAssertLessThan(abs(20 * log10(rms(turn: 2) / rms(turn: 3))), 1.5)
        XCTAssertLessThanOrEqual(samples.map(abs).max() ?? 0, 1)
    }

    func testProviderDiarizesMicrophoneFromATemporaryLevelledCopyAndDeletesIt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "TwinVaultGainTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeTone(turns: [(110, 0.3), (190, 0.1)], turnSeconds: 1, sampleRate: 16_000,
                      to: directory.appending(path: "mic.caf"))
        try writeTone(turns: [(110, 0.3)], turnSeconds: 1, sampleRate: 16_000,
                      to: directory.appending(path: "system.caf"))
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.caf", format: "caf")
        let system = AudioRecordingReference(
            meetingID: meetingID, relativePath: "system.caf", format: "caf", channel: .systemAudio
        )
        let engine = URLRecordingDiarizationEngine()
        let provider = FluidAudioDiarizationProvider(
            audioDirectory: directory, modelsDirectory: directory, engine: engine
        )

        let micTurns = try await provider.diarize(DiarizationRequest(meetingID: meetingID, recording: microphone))
        _ = try await provider.diarize(DiarizationRequest(meetingID: meetingID, recording: system))

        let seen = await engine.seen()
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen[0].lastPathComponent, "levelled.caf")
        XCTAssertFalse(seen[0].path.hasPrefix(directory.path), "never written next to the original audio")
        XCTAssertFalse(FileManager.default.fileExists(atPath: seen[0].path), "temporary copy deleted")
        XCTAssertEqual(seen[1].lastPathComponent, "system.caf", "call audio is analysed unchanged")
        XCTAssertEqual(Set(micTurns.map(\.temporarySpeakerID)), ["speaker-1", "speaker-2"])
        XCTAssertTrue(micTurns.allSatisfy { $0.sourceRecordingID == microphone.id })
    }

    private func writeTone(
        turns: [(frequency: Double, amplitude: Float)],
        turnSeconds: Double,
        sampleRate: Double,
        to url: URL
    ) throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
        ))
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false
        )
        let length = Int(turnSeconds * sampleRate)
        for turn in turns {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)))
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            for index in 0..<length {
                channel[index] = turn.amplitude * Float(sin(2 * Double.pi * turn.frequency * Double(index) / sampleRate))
            }
            buffer.frameLength = AVAudioFrameCount(length)
            try file.write(from: buffer)
        }
    }

    private func readMono(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}

private actor URLRecordingDiarizationEngine: LocalDiarizationEngine {
    private var urls: [URL] = []

    func diarize(
        fileURL: URL,
        tuning: LocalDiarizationTuning,
        progressHandler: (@Sendable (DiarizationProgress) -> Void)?
    ) async throws -> [LocalDiarizationEngineTurn] {
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        urls.append(fileURL)
        return [
            LocalDiarizationEngineTurn(speakerID: "A", startTime: 0, endTime: 1),
            LocalDiarizationEngineTurn(speakerID: "B", startTime: 1, endTime: 2)
        ]
    }

    func seen() -> [URL] { urls }
}
