import SwiftUI

@main
struct TwinVaultApplication: App {
    @State private var model: AppModel
    private let recordingLight: RecordingLightPublisher

    init() {
        GranolaCommandLineImport.runIfRequested()
        do {
            let paths = try VaultPaths.applicationDefault()
            let repository = try SQLiteMeetingRepository(paths: paths)
            let audio = LocalAudioRecordingService(audioDirectory: paths.audioDirectory)
            let systemAudio = ScreenCaptureSystemAudioService(audioDirectory: paths.audioDirectory)
            let playback = LocalAudioPlaybackService()
            let whisperEngine = LocalWhisperKitEngine(modelsDirectory: paths.modelsDirectory)
            let whisperKit = WhisperKitSpeechToTextProvider(
                audioDirectory: paths.audioDirectory,
                engine: whisperEngine
            )
            let appleSpeech = AppleSpeechTranscriptionProvider(audioDirectory: paths.audioDirectory)
            let parakeet = ParakeetSpeechToTextProvider(
                audioDirectory: paths.audioDirectory,
                modelsDirectory: paths.modelsDirectory
            )
            let languageIdentifier = WhisperKitAcousticLanguageIdentifier(
                audioDirectory: paths.audioDirectory,
                engine: whisperEngine
            )
            let automatic = RoutingSpeechToTextProvider(
                languageIdentifier: languageIdentifier,
                fastProvider: parakeet,
                multilingualProvider: whisperKit,
                router: .production
            )
            let diarization = FluidAudioDiarizationProvider(
                audioDirectory: paths.audioDirectory,
                modelsDirectory: paths.modelsDirectory
            )
            let transcriptionProfiles = [
                TranscriptionProfile(
                    id: "automatic.es-ca-en.experimental",
                    displayName: "Automatic ES · CA · EN (Experimental)",
                    detail: "Uses fast ES/EN, contextual WhisperKit regions for occasional Catalan, or full WhisperKit when Catalan dominates.",
                    providerIdentifier: automatic.identifier,
                    localeIdentifiers: ["es-ES", "ca-ES", "en-US"],
                    isRecommended: true
                ),
                TranscriptionProfile(
                    id: "multilingual.es-ca-en",
                    displayName: "WhisperKit ES · CA · EN",
                    detail: "Always use the local multilingual engine for the complete recording.",
                    providerIdentifier: whisperKit.identifier,
                    localeIdentifiers: ["es-ES", "ca-ES", "en-US"]
                ),
                TranscriptionProfile(
                    id: "apple.system.es-ca-en",
                    displayName: "Apple Speech ES · CA · EN",
                    detail: "System-native comparison mode; availability depends on Apple's installed language assets.",
                    providerIdentifier: appleSpeech.identifier,
                    localeIdentifiers: ["es-ES", "ca-ES", "en-US"]
                ),
                TranscriptionProfile(
                    id: "fast.es-en.experimental",
                    displayName: "Fast ES · EN — No Catalan (Experimental)",
                    detail: "Very fast local Parakeet mode. It does not support Catalan; the first use downloads its local model.",
                    providerIdentifier: parakeet.identifier,
                    localeIdentifiers: ["es-ES", "en-US"]
                )
            ]
            let appModel = AppModel(
                repository: repository,
                audio: audio,
                systemAudio: systemAudio,
                playback: playback,
                speechToTextProviders: [automatic, whisperKit, appleSpeech, parakeet],
                transcriptionProfiles: transcriptionProfiles,
                audioDirectory: paths.audioDirectory,
                diarizationProvider: diarization
            )
            appModel.automaticProcessingEnabled = true
            // Local summary draft with Ollama on this Mac (loopback only);
            // model name from UserDefaults «summaryModelName».
            let localModel = OllamaSummaryProvider.fromUserDefaults()
            appModel.summaryProvider = localModel
            // «Compartir resumen»: the same local model translates the
            // approved summary when the meeting was held in English.
            appModel.summaryTranslator = localModel
            appModel.calendarContextProvider = EventKitCalendarContextProvider()
            appModel.vaultPaths = paths
            appModel.liveLanguageAnalysis = LocalLiveLanguageAnalysisService(
                engine: whisperEngine,
                systemAudio: systemAudio
            )
            _model = State(initialValue: appModel)
            recordingLight = RecordingLightPublisher { [weak appModel] in appModel?.recordingLight ?? .idle }
            recordingLight.start()
        } catch {
            fatalError("Unable to initialize local vault: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup { MeetingsListView().environment(model) }
            .defaultSize(width: 980, height: 680)
    }
}

/// `TwinVault --import-granola <export.csv> [--dry-run]` imports a Granola CSV
/// export into the local vault and exits without opening a window. Output is
/// counts only, never titles or content.
enum GranolaCommandLineImport {
    static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        guard let flag = arguments.firstIndex(of: "--import-granola") else { return }
        guard flag + 1 < arguments.count else {
            FileHandle.standardError.write(Data("usage: TwinVault --import-granola <export.csv> [--dry-run] [--verbose]\n".utf8))
            exit(2)
        }
        let url = URL(fileURLWithPath: arguments[flag + 1])
        let dryRun = arguments.contains("--dry-run")
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var status: Int32 = 0
        Task.detached {
            do {
                let data = try Data(contentsOf: url)
                if dryRun {
                    let parsed = try GranolaExportParser.parse(data)
                    print("dry run: \(parsed.records.count) meetings readable, \(parsed.rejected.count) rows skipped")
                    for item in parsed.rejected { print("  row \(item.row): \(item.reason)") }
                } else {
                    let repository = try SQLiteMeetingRepository(paths: try VaultPaths.applicationDefault())
                    let report = try await GranolaMeetingImporter().importExport(data, into: repository)
                    print("imported \(report.imported), already present \(report.alreadyPresent), skipped \(report.rejected.count)")
                    for item in report.rejected { print("  row \(item.row): \(item.reason)") }
                }
            } catch {
                // Only content-free messages by default: a file-system error
                // can include the export's path and file name.
                let detail: String
                if let exportError = error as? GranolaExportError {
                    detail = exportError.errorDescription ?? "unreadable export"
                } else if arguments.contains("--verbose") {
                    detail = error.localizedDescription
                } else {
                    detail = "could not read the export or open the vault (add --verbose for details)"
                }
                FileHandle.standardError.write(Data("Granola import failed: \(detail)\n".utf8))
                status = 1
            }
            semaphore.signal()
        }
        semaphore.wait()
        exit(status)
    }
}
