import AVFoundation
import Foundation
import WhisperKit

enum WhisperKitTranscriptionError: LocalizedError {
    case noRecording
    case invalidRecordingReference
    case recordingMissing
    case noSpeechDetected

    var errorDescription: String? {
        switch self {
        case .noRecording:
            "Choose an audio recording to transcribe."
        case .invalidRecordingReference:
            "The audio recording reference is invalid."
        case .recordingMissing:
            "The local audio file could not be found."
        case .noSpeechDetected:
            "WhisperKit did not detect speech in this audio recording."
        }
    }
}

protocol TranscriptTimedUnit {
    var startTime: TimeInterval { get }
    var endTime: TimeInterval { get }
}

extension TranscriptSegment: TranscriptTimedUnit {}

struct WhisperEngineSegment: Equatable, Sendable, TranscriptTimedUnit {
    let startTime: TimeInterval
    let endTime: TimeInterval
    let text: String
    let languageCode: String?
}

protocol WhisperTranscribingEngine: Sendable {
    func transcribe(
        audioPath: String,
        contextualTerms: [String],
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [WhisperEngineSegment]

    func transcribe(
        audioPath: String,
        regions: [TranscriptionRegion],
        contextualTerms: [String],
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [WhisperEngineSegment]
}

extension WhisperTranscribingEngine {
    func transcribe(
        audioPath: String,
        regions: [TranscriptionRegion],
        contextualTerms: [String],
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [WhisperEngineSegment] {
        let segments = try await transcribe(
            audioPath: audioPath,
            contextualTerms: contextualTerms,
            progressHandler: progressHandler
        )
        return segments.filter { segment in
            let midpoint = (segment.startTime + segment.endTime) / 2
            return regions.contains { midpoint >= $0.startTime && midpoint <= $0.endTime }
        }
    }
}

/// Step A: identifies the language of an in-memory 16 kHz mono window. It
/// uses only an already-loaded local model and never downloads one.
protocol SampleLanguageIdentifying: Sendable {
    func identifyLanguage(samples16kHz: [Float]) async throws -> (languageCode: String, confidence: Double)
}

enum LiveLanguageIdentificationError: LocalizedError {
    case modelNotReady
    var errorDescription: String? { "The local language model is not loaded." }
}

protocol WhisperLanguageIdentifyingEngine: Sendable {
    func identifyLanguages(
        audioPath: String,
        windows: [SpeechTurn],
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation]
}

/// Owns the third-party runtime behind an actor so its non-Sendable model
/// objects never cross a concurrency boundary.
actor LocalWhisperKitEngine: WhisperTranscribingEngine, WhisperLanguageIdentifyingEngine, ModelPreparing, SampleLanguageIdentifying {
    static let modelName = "large-v3-v20240930_626MB"

    private let modelsDirectory: URL
    private var pipeline: WhisperKit?
    private var isLoading = false

    /// Folder WhisperKit's downloader uses for this model inside the vault.
    var localModelFolder: URL {
        modelsDirectory
            .appending(path: "models/argmaxinc/whisperkit-coreml", directoryHint: .isDirectory)
            .appending(path: "openai_whisper-\(Self.modelName)", directoryHint: .isDirectory)
    }

    func prepareLocalModels() async -> ModelPreparationResult {
        if pipeline != nil { return .ready }
        let required = ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc"]
        let present = required.allSatisfy {
            FileManager.default.fileExists(atPath: localModelFolder.appending(path: $0).path)
        }
        guard present else { return .notDownloaded }
        do {
            _ = try await loadPipeline(localOnly: true)
            return .ready
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    init(modelsDirectory: URL) {
        self.modelsDirectory = modelsDirectory.standardizedFileURL
    }

    func transcribe(
        audioPath: String,
        contextualTerms: [String],
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [WhisperEngineSegment] {
        progressHandler?(TranscriptionProgress(stage: .preparingModel))
        let pipeline = try await loadPipeline()
        try Task.checkCancellation()
        progressHandler?(TranscriptionProgress(stage: .transcribing))
        let promptTokens = pipeline.tokenizer?.encode(
            text: contextualTerms.joined(separator: ", ")
        )
        let results = try await pipeline.transcribe(
            audioPath: audioPath,
            audioInputOptions: AudioInputOptions(
                channelMode: .sumChannels(nil),
                audioLoadingMode: .incremental
            ),
            decodeOptions: DecodingOptions(
                task: .transcribe,
                language: nil,
                detectLanguage: true,
                skipSpecialTokens: true,
                promptTokens: promptTokens?.isEmpty == false ? promptTokens : nil,
                chunkingStrategy: .vad
            )
        )

        var segments = map(results, offset: 0)
        let audioFile = try AVAudioFile(forReading: URL(fileURLWithPath: audioPath))
        let duration = TimeInterval(audioFile.length) / audioFile.fileFormat.sampleRate
        let gaps = TranscriptGapRepairPlanner.gaps(
            in: segments,
            audioDuration: duration
        )
        for gap in gaps {
            try Task.checkCancellation()
            if let repaired = try? await repair(
                gap,
                audioPath: audioPath,
                promptTokens: promptTokens,
                using: pipeline
            ) {
                segments.append(contentsOf: repaired)
            }
        }
        return segments.sorted { $0.startTime < $1.startTime }
    }

    func identifyLanguages(
        audioPath: String,
        windows: [SpeechTurn],
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] {
        progressHandler?(TranscriptionProgress(stage: .preparingModel))
        let pipeline = try await loadPipeline()
        try Task.checkCancellation()
        progressHandler?(TranscriptionProgress(stage: .identifyingLanguage))

        var observations: [AcousticLanguageObservation] = []
        for window in windows {
            try Task.checkCancellation()
            let buffer = try AudioProcessor.loadAudio(
                fromPath: audioPath,
                channelMode: .sumChannels(nil),
                startTime: window.startTime,
                endTime: window.endTime
            )
            guard let samples = buffer.floatChannelData?[0] else { continue }
            let audio = Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
            let result = try await pipeline.detectLangauge(audioArray: audio)
            let logProbability = result.langProbs[result.language] ?? -.infinity
            let confidence = logProbability.isFinite ? Double(exp(logProbability)) : 0
            observations.append(AcousticLanguageObservation(
                startTime: window.startTime,
                endTime: window.endTime,
                languageCode: result.language,
                confidence: confidence
            ))
        }
        return observations
    }

    func transcribe(
        audioPath: String,
        regions: [TranscriptionRegion],
        contextualTerms: [String],
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [WhisperEngineSegment] {
        progressHandler?(TranscriptionProgress(stage: .preparingModel))
        let pipeline = try await loadPipeline()
        try Task.checkCancellation()
        progressHandler?(TranscriptionProgress(stage: .transcribing))
        let promptTokens = pipeline.tokenizer?.encode(
            text: contextualTerms.joined(separator: ", ")
        )

        var retained: [WhisperEngineSegment] = []
        // Overlapping or touching contexts of one language are decoded once;
        // each kept segment still has its midpoint inside one of the cores.
        for region in RegionalDecodeWindowPlanner.windows(for: regions) {
            try Task.checkCancellation()
            let buffer = try AudioProcessor.loadAudio(
                fromPath: audioPath,
                channelMode: .sumChannels(nil),
                startTime: region.contextStartTime,
                endTime: region.contextEndTime
            )
            guard let samples = buffer.floatChannelData?[0] else { continue }
            let audio = Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
            let results = try await pipeline.transcribe(
                audioArray: audio,
                decodeOptions: DecodingOptions(
                    task: .transcribe,
                    language: region.languageCode,
                    detectLanguage: false,
                    skipSpecialTokens: true,
                    promptTokens: promptTokens?.isEmpty == false ? promptTokens : nil,
                    chunkingStrategy: .vad
                )
            )
            retained.append(contentsOf: map(results, offset: region.contextStartTime).compactMap {
                guard region.keeps(startTime: $0.startTime, endTime: $0.endTime) else { return nil }
                return WhisperEngineSegment(
                    startTime: $0.startTime,
                    endTime: $0.endTime,
                    text: $0.text,
                    languageCode: region.languageCode
                )
            })
        }
        return retained.sorted { $0.startTime < $1.startTime }
    }

    private func repair(
        _ gap: TranscriptGap,
        audioPath: String,
        promptTokens: [Int]?,
        using pipeline: WhisperKit
    ) async throws -> [WhisperEngineSegment] {
        let padding: TimeInterval = 2
        let sliceStart = max(0, gap.startTime - padding)
        let sliceEnd = gap.endTime + padding
        let buffer = try AudioProcessor.loadAudio(
            fromPath: audioPath,
            channelMode: .sumChannels(nil),
            startTime: sliceStart,
            endTime: sliceEnd
        )
        guard let samples = buffer.floatChannelData?[0] else { return [] }
        let audio = Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
        let activity = EnergyVAD(energyThreshold: 0.015).voiceActivity(in: audio)
        guard activity.filter({ $0 }).count >= 3 else { return [] }

        let results = try await pipeline.transcribe(
            audioArray: audio,
            decodeOptions: DecodingOptions(
                task: .transcribe,
                language: nil,
                detectLanguage: true,
                skipSpecialTokens: true,
                promptTokens: promptTokens?.isEmpty == false ? promptTokens : nil,
                chunkingStrategy: .vad
            )
        )
        return map(results, offset: sliceStart).filter { segment in
            let midpoint = (segment.startTime + segment.endTime) / 2
            return midpoint >= gap.startTime && midpoint <= gap.endTime
        }
    }

    private func map(
        _ results: [TranscriptionResult],
        offset: TimeInterval
    ) -> [WhisperEngineSegment] {
        results.flatMap { result in
            result.segments.compactMap { segment in
                let text = WhisperTranscriptSanitizer.clean(segment.text)
                guard !text.isEmpty else { return nil }
                return WhisperEngineSegment(
                    startTime: offset + TimeInterval(segment.start),
                    endTime: offset + TimeInterval(segment.end),
                    text: text,
                    // WhisperKit reports language for a decoding result, not a
                    // verified language label for every individual segment.
                    languageCode: nil
                )
            }
        }
    }

    func identifyLanguage(samples16kHz: [Float]) async throws -> (languageCode: String, confidence: Double) {
        if pipeline == nil, await prepareLocalModels() != .ready {
            throw LiveLanguageIdentificationError.modelNotReady
        }
        let pipeline = try await loadPipeline(localOnly: true)
        let result = try await pipeline.detectLangauge(audioArray: samples16kHz)
        let logProbability = result.langProbs[result.language] ?? -.infinity
        return (result.language, logProbability.isFinite ? Double(exp(logProbability)) : 0)
    }

    private func loadPipeline(localOnly: Bool = false) async throws -> WhisperKit {
        // A warm-up load may be in flight; wait for it instead of loading twice.
        while isLoading {
            try await Task.sleep(for: .milliseconds(50))
        }
        if let pipeline { return pipeline }
        isLoading = true
        defer { isLoading = false }

        let config = WhisperKitConfig(
            model: Self.modelName,
            downloadBase: modelsDirectory,
            modelFolder: localOnly ? localModelFolder.path : nil,
            verbose: false,
            prewarm: true,
            load: true,
            download: !localOnly
        )
        let loaded = try await WhisperKit(config)
        pipeline = loaded
        return loaded
    }
}

struct TranscriptGap: Equatable, Sendable {
    let startTime: TimeInterval
    let endTime: TimeInterval
}

enum TranscriptGapRepairPlanner {
    static let minimumGapDuration: TimeInterval = 8
    static let maximumRepairDuration: TimeInterval = 90

    static func gaps<Segment: TranscriptTimedUnit>(
        in segments: [Segment],
        audioDuration: TimeInterval
    ) -> [TranscriptGap] {
        guard audioDuration > 0 else { return [] }
        let sorted = segments.sorted { $0.startTime < $1.startTime }
        var gaps: [TranscriptGap] = []
        var coveredUntil: TimeInterval = 0

        for segment in sorted {
            appendGap(from: coveredUntil, to: min(audioDuration, segment.startTime), into: &gaps)
            coveredUntil = max(coveredUntil, min(audioDuration, segment.endTime))
        }
        appendGap(from: coveredUntil, to: audioDuration, into: &gaps)
        return gaps
    }

    private static func appendGap(
        from start: TimeInterval,
        to end: TimeInterval,
        into gaps: inout [TranscriptGap]
    ) {
        guard end - start >= minimumGapDuration else { return }
        var cursor = start
        while cursor < end {
            let repairEnd = min(end, cursor + maximumRepairDuration)
            gaps.append(TranscriptGap(startTime: cursor, endTime: repairEnd))
            cursor = repairEnd
        }
    }
}

/// Compares acoustic speech regions with the final transcript. VAD is used
/// only as a coverage signal; it never determines Whisper's decode boundaries.
enum TranscriptCoveragePlanner {
    static func uncoveredSpeechIntervals<Segment: TranscriptTimedUnit>(
        speechTurns: [SpeechTurn],
        transcriptSegments: [Segment]
    ) -> [TranscriptGap] {
        let segments = transcriptSegments.sorted { $0.startTime < $1.startTime }
        var gaps: [TranscriptGap] = []

        for turn in speechTurns.sorted(by: { $0.startTime < $1.startTime }) {
            var coveredUntil = turn.startTime
            for segment in segments where segment.endTime > turn.startTime && segment.startTime < turn.endTime {
                appendGap(
                    from: coveredUntil,
                    to: min(turn.endTime, segment.startTime),
                    into: &gaps
                )
                coveredUntil = max(coveredUntil, min(turn.endTime, segment.endTime))
            }
            appendGap(from: coveredUntil, to: turn.endTime, into: &gaps)
        }
        return gaps
    }

    private static func appendGap(
        from start: TimeInterval,
        to end: TimeInterval,
        into gaps: inout [TranscriptGap]
    ) {
        guard end - start >= TranscriptGapRepairPlanner.minimumGapDuration else { return }
        var cursor = start
        while cursor < end {
            let gapEnd = min(end, cursor + TranscriptGapRepairPlanner.maximumRepairDuration)
            gaps.append(TranscriptGap(startTime: cursor, endTime: gapEnd))
            cursor = gapEnd
        }
    }
}

enum WhisperTranscriptSanitizer {
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"<\|[^|>]+\|>"#,
            with: "",
            options: .regularExpression
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Local multilingual transcription adapter. The first use may download the
/// pinned Core ML model; recordings are always read from the local vault.
actor WhisperKitSpeechToTextProvider: RegionalSpeechToTextProvider, ModelPreparing {
    func prepareLocalModels() async -> ModelPreparationResult {
        await (engine as? any ModelPreparing)?.prepareLocalModels() ?? .ready
    }

    nonisolated let identifier = "whisperkit.large-v3-turbo-626mb"
    nonisolated let displayName = "WhisperKit (multilingual)"

    private let audioDirectory: URL
    private let fileManager: FileManager
    private let engine: any WhisperTranscribingEngine
    private let turnDetector: any SpeechTurnDetecting

    init(
        audioDirectory: URL,
        modelsDirectory: URL,
        fileManager: FileManager = .default,
        turnDetector: any SpeechTurnDetecting = LocalEnergySpeechTurnDetector()
    ) {
        self.audioDirectory = audioDirectory.standardizedFileURL
        self.fileManager = fileManager
        self.engine = LocalWhisperKitEngine(modelsDirectory: modelsDirectory)
        self.turnDetector = turnDetector
    }

    init(
        audioDirectory: URL,
        fileManager: FileManager = .default,
        engine: any WhisperTranscribingEngine,
        turnDetector: any SpeechTurnDetecting = LocalEnergySpeechTurnDetector()
    ) {
        self.audioDirectory = audioDirectory.standardizedFileURL
        self.fileManager = fileManager
        self.engine = engine
        self.turnDetector = turnDetector
    }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        guard let recording = request.recordings.first else {
            throw WhisperKitTranscriptionError.noRecording
        }
        let fileURL = try validatedURL(for: recording)
        var engineSegments = try await engine.transcribe(
            audioPath: fileURL.path,
            contextualTerms: request.contextualTerms,
            progressHandler: request.progressHandler
        )
        try Task.checkCancellation()
        engineSegments.sort { $0.startTime < $1.startTime }
        let segments = engineSegments.map { segment in
            TranscriptSegment(
                meetingID: request.meetingID,
                startTime: segment.startTime,
                endTime: segment.endTime,
                text: segment.text,
                sourceRecordingID: recording.id,
                providerIdentifier: identifier,
                localeIdentifier: segment.languageCode
            )
        }
        guard !segments.isEmpty else {
            throw WhisperKitTranscriptionError.noSpeechDetected
        }
        let speechTurns: [SpeechTurn]
        do {
            speechTurns = try turnDetector.detectTurns(in: fileURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            speechTurns = []
        }
        let reviewIntervals = TranscriptCoveragePlanner.uncoveredSpeechIntervals(
            speechTurns: speechTurns,
            transcriptSegments: engineSegments
        ).map {
            TranscriptReviewInterval(
                meetingID: request.meetingID,
                sourceRecordingID: recording.id,
                startTime: $0.startTime,
                endTime: $0.endTime
            )
        }
        return TranscriptionOutput(
            segments: segments,
            reviewIntervals: reviewIntervals
        )
    }

    func transcribe(
        _ request: TranscriptionRequest,
        regions: [TranscriptionRegion]
    ) async throws -> TranscriptionOutput {
        guard let recording = request.recordings.first else {
            throw WhisperKitTranscriptionError.noRecording
        }
        let fileURL = try validatedURL(for: recording)
        let audioFile = try AVAudioFile(forReading: fileURL)
        let duration = TimeInterval(audioFile.length) / audioFile.fileFormat.sampleRate
        let boundedRegions = regions.compactMap { region -> TranscriptionRegion? in
            let start = min(duration, region.startTime)
            let end = min(duration, region.endTime)
            guard end > start else { return nil }
            return TranscriptionRegion(
                startTime: start,
                endTime: end,
                contextStartTime: min(duration, region.contextStartTime),
                contextEndTime: min(duration, region.contextEndTime),
                languageCode: region.languageCode
            )
        }
        guard !boundedRegions.isEmpty else {
            return TranscriptionOutput(segments: [])
        }
        let engineSegments = try await engine.transcribe(
            audioPath: fileURL.path,
            regions: boundedRegions,
            contextualTerms: request.contextualTerms,
            progressHandler: request.progressHandler
        )
        try Task.checkCancellation()
        let segments = engineSegments.map { segment in
            TranscriptSegment(
                meetingID: request.meetingID,
                startTime: segment.startTime,
                endTime: segment.endTime,
                text: segment.text,
                sourceRecordingID: recording.id,
                providerIdentifier: identifier,
                localeIdentifier: segment.languageCode
            )
        }
        let missingRegions = boundedRegions.filter { region in
            !segments.contains { region.containsMidpoint(of: $0) }
        }
        return TranscriptionOutput(
            segments: segments.sorted { $0.startTime < $1.startTime },
            reviewIntervals: missingRegions.map {
                TranscriptReviewInterval(
                    meetingID: request.meetingID,
                    sourceRecordingID: recording.id,
                    startTime: $0.startTime,
                    endTime: $0.endTime
                )
            }
        )
    }

    private func validatedURL(for recording: AudioRecordingReference) throws -> URL {
        let component = recording.relativePath
        guard !component.isEmpty, (component as NSString).lastPathComponent == component else {
            throw WhisperKitTranscriptionError.invalidRecordingReference
        }
        let fileURL = audioDirectory.appending(path: component).standardizedFileURL
        guard fileURL.deletingLastPathComponent() == audioDirectory else {
            throw WhisperKitTranscriptionError.invalidRecordingReference
        }
        guard fileManager.fileExists(atPath: fileURL.path) else {
            throw WhisperKitTranscriptionError.recordingMissing
        }
        return fileURL
    }
}
