import Foundation
import XCTest
@testable import TwinVault

/// Phase 7: language routing decided from speech only, and unclear evidence
/// that points nowhere else goes to the fast engine with repair.
final class UncertainLanguageRoutingTests: XCTestCase {
    // MARK: Fix 1: speech-only windows

    func testWindowsStretchedOverIsolatedBlipsAreNotSpeech() {
        let speech = SpeechTurn(startTime: 0, endTime: 12)
        let blip = SpeechTurn(startTime: 100, endTime: 100.5)
        let pairedBlips = [SpeechTurn(startTime: 200, endTime: 200.5), SpeechTurn(startTime: 201.2, endTime: 201.7)]

        let windows = LanguageAnalysisWindowPlanner.speechWindows(for: [speech, blip] + pairedBlips)

        XCTAssertEqual(windows, [speech])
        XCTAssertEqual(LanguageAnalysisWindowPlanner.windows(for: [speech, blip] + pairedBlips).count, 3)
    }

    func testShortRealUtteranceStillCounts() {
        let utterance = SpeechTurn(startTime: 5, endTime: 6.4)
        XCTAssertEqual(LanguageAnalysisWindowPlanner.speechWindows(for: [utterance]).count, 1)
    }

    func testEnglishRecordingWithLongSilenceGoesToFastPath() async throws {
        // Two minutes of English, then ~17 minutes of near-silence whose
        // noise blips the energy detector reports as tiny turns.
        let speech = stride(from: 0.0, to: 120, by: 15).map { SpeechTurn(startTime: $0, endTime: $0 + 12) }
        let blips = stride(from: 130.0, to: 1_150, by: 6).map { SpeechTurn(startTime: $0, endTime: $0 + 0.5) }
        let engine = LowConfidenceOutsideSpeechEngine(speechEnd: 120)
        let (identifier, recording, cleanup) = try makeIdentifier(turns: speech + blips, engine: engine)
        defer { cleanup() }

        // Before Phase 7 the blip windows reached the language ID and the
        // trusted share fell under 0.6.
        let oldWindows = LanguageAnalysisWindowPlanner.windows(for: speech + blips)
        let oldObservations = try await engine.identifyLanguages(audioPath: "", windows: oldWindows, progressHandler: nil)
        XCTAssertEqual(ConservativeLanguageRouter().decision(for: oldObservations).reason, .insufficientEvidence)

        let result = try await identifier.identifyLanguages(in: recording, reusing: nil, progressHandler: nil)

        XCTAssertEqual(result.observations.count, speech.count)
        XCTAssertTrue(result.observations.allSatisfy { $0.endTime <= 120 })
        XCTAssertEqual(ConservativeLanguageRouter().decision(for: result.observations), AutomaticRoutingDecision(
            target: .fastSpanishEnglish, reason: .confidentSpanishEnglish
        ))
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: result.observations).target, .fastSpanishEnglish)
    }

    func testLittleLowConfidenceEnglishSpeechGoesToFastPathWithRepair() {
        let decision = ConservativeLanguageRouter.production.decision(for: [
            observation(0, 8, "en", 0.62),
            observation(30, 34, "en", 0.45),
            observation(60, 63, "es", 0.3),
            observation(90, 93, "cy", 0.18)
        ])

        XCTAssertEqual(decision, AutomaticRoutingDecision(target: .fastSpanishEnglish, reason: .uncertainFastWithRepair))
    }

    func testDefaultRouterKeepsOriginalUncertainBehaviour() {
        XCTAssertEqual(ConservativeLanguageRouter().uncertainEvidencePolicy, .multilingual)
        XCTAssertEqual(ConservativeLanguageRouter().decision(for: [observation(0, 8, "en", 0.62)]), AutomaticRoutingDecision(
            target: .multilingual, reason: .insufficientEvidence
        ))
        XCTAssertEqual(ConservativeLanguageRouter.production.uncertainEvidencePolicy, .fastWithRepair)
    }

    // MARK: Fix 2: what still goes to multilingual

    func testSilenceAloneStillGoesToMultilingual() async throws {
        let blips = stride(from: 0.0, to: 1_000, by: 6).map { SpeechTurn(startTime: $0, endTime: $0 + 0.5) }
        let engine = LowConfidenceOutsideSpeechEngine(speechEnd: 0)
        let (identifier, recording, cleanup) = try makeIdentifier(turns: blips, engine: engine)
        defer { cleanup() }

        let result = try await identifier.identifyLanguages(in: recording, reusing: nil, progressHandler: nil)

        XCTAssertTrue(result.observations.isEmpty)
        let calls = await engine.calls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: result.observations), AutomaticRoutingDecision(
            target: .multilingual, reason: .insufficientEvidence
        ))
    }

    func testLowConfidenceCatalanStillAvoidsTheFastPath() {
        let router = ConservativeLanguageRouter.production

        let uncertain = router.decision(for: [
            observation(0, 30, "en", 0.6),
            observation(30, 34, "ca", 0.25)
        ])
        let mixed = router.decision(for: [
            observation(0, 10, "es", 0.95),
            observation(10, 40, "ca-ES", 0.4)
        ])
        let minority = router.decision(for: [
            observation(0, 90, "es", 0.99),
            observation(90, 100, "ca", 0.95),
            observation(100, 105, "ca", 0.3)
        ])

        XCTAssertEqual(uncertain, AutomaticRoutingDecision(target: .multilingual, reason: .insufficientEvidence))
        XCTAssertEqual(mixed, AutomaticRoutingDecision(target: .multilingual, reason: .insufficientEvidence))
        XCTAssertEqual(minority.target, .hybridCatalanRegions)
    }

    func testConfidentGermanWindowStillGoesToMultilingual() {
        let router = ConservativeLanguageRouter.production

        XCTAssertEqual(router.decision(for: [
            observation(0, 100, "en", 0.95),
            observation(100, 105, "de", 0.6)
        ]), AutomaticRoutingDecision(target: .multilingual, reason: .unsupportedLanguageDetected))
        XCTAssertEqual(router.decision(for: [
            observation(0, 30, "en", 0.6),
            observation(30, 35, "de", 0.6)
        ]), AutomaticRoutingDecision(target: .multilingual, reason: .unsupportedLanguageDetected))
    }

    func testUnsupportedLanguageWithSomeConfidenceStillGoesToMultilingual() {
        let router = ConservativeLanguageRouter.production
        let caution = ConservativeLanguageRouter.defaultUnsupportedLanguageCautionConfidence
        XCTAssertLessThan(caution, router.multilingualTriggerConfidence)

        XCTAssertEqual(router.decision(for: [
            observation(0, 30, "en", 0.6),
            observation(30, 35, "de", caution)
        ]), AutomaticRoutingDecision(target: .multilingual, reason: .insufficientEvidence))
        XCTAssertEqual(router.decision(for: [
            observation(0, 30, "en", 0.6),
            observation(30, 35, "de", caution - 0.05)
        ]).reason, .uncertainFastWithRepair)
    }

    func testNoSpanishOrEnglishEvidenceStaysMultilingual() {
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: [
            observation(0, 10, "cy", 0.2),
            observation(10, 20, "nn", 0.15)
        ]), AutomaticRoutingDecision(target: .multilingual, reason: .insufficientEvidence))
    }

    // MARK: Reason parameter

    func testUncertainFastRouteRecordsItsReason() async throws {
        let fast = ReasonRecordingProvider(identifier: "test.fast")
        let multilingual = ReasonRecordingProvider(identifier: "test.multilingual")
        let provider = RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedObservations(observations: [
                observation(0, 8, "en", 0.6),
                observation(30, 34, "en", 0.4)
            ]),
            fastProvider: fast,
            multilingualProvider: multilingual,
            router: .production
        )

        let output = try await provider.transcribe(request())

        let engine = try XCTUnwrap(output.engines.first)
        XCTAssertEqual(engine.providerIdentifier, "test.fast")
        XCTAssertEqual(engine.parameters["languageRouteReason"], "uncertainFastWithRepair")
        let multilingualCalls = await multilingual.calls
        XCTAssertEqual(multilingualCalls, 0)
    }

    func testEveryRouteRecordsItsReason() async throws {
        let cases: [([AcousticLanguageObservation], String, String)] = [
            ([observation(0, 10, "en", 0.95)], "test.fast", "confidentSpanishEnglish"),
            ([], "test.multilingual", "insufficientEvidence"),
            ([observation(0, 10, "de", 0.9)], "test.multilingual", "unsupportedLanguageDetected")
        ]
        for (observations, expectedProvider, expectedReason) in cases {
            let provider = RoutingSpeechToTextProvider(
                languageIdentifier: ScriptedObservations(observations: observations),
                fastProvider: ReasonRecordingProvider(identifier: "test.fast"),
                multilingualProvider: ReasonRecordingProvider(identifier: "test.multilingual"),
                router: .production
            )
            let output = try await provider.transcribe(request())
            let engine = try XCTUnwrap(output.engines.first)
            XCTAssertEqual(engine.providerIdentifier, expectedProvider, expectedReason)
            XCTAssertEqual(engine.parameters["languageRouteReason"], expectedReason)
        }
    }

    // MARK: Helpers

    private func observation(
        _ start: TimeInterval, _ end: TimeInterval, _ code: String, _ confidence: Double
    ) -> AcousticLanguageObservation {
        AcousticLanguageObservation(startTime: start, endTime: end, languageCode: code, confidence: confidence)
    }

    private func request() -> TranscriptionRequest {
        let meetingID = UUID()
        return TranscriptionRequest(
            meetingID: meetingID,
            recordings: [AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a")],
            localeIdentifiers: ["es-ES", "ca-ES", "en-US"]
        )
    }

    private func makeIdentifier(
        turns: [SpeechTurn],
        engine: any WhisperLanguageIdentifyingEngine
    ) throws -> (WhisperKitAcousticLanguageIdentifier, AudioRecordingReference, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "TwinVaultPhase7-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([0]).write(to: directory.appending(path: "mic.m4a"))
        let identifier = WhisperKitAcousticLanguageIdentifier(
            audioDirectory: directory,
            engine: engine,
            turnDetector: ScriptedTurns(turns: turns)
        )
        return (
            identifier,
            AudioRecordingReference(meetingID: UUID(), relativePath: "mic.m4a"),
            { try? FileManager.default.removeItem(at: directory) }
        )
    }
}

private struct ScriptedTurns: SpeechTurnDetecting {
    let turns: [SpeechTurn]
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] { turns }
}

/// English at 0.9 inside the speech; Whisper's typical low-confidence guess
/// on near-silence after it.
private actor LowConfidenceOutsideSpeechEngine: WhisperLanguageIdentifyingEngine {
    let speechEnd: TimeInterval
    private(set) var calls = 0

    init(speechEnd: TimeInterval) { self.speechEnd = speechEnd }

    func identifyLanguages(
        audioPath: String,
        windows: [SpeechTurn],
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] {
        calls += 1
        return windows.map {
            AcousticLanguageObservation(
                startTime: $0.startTime,
                endTime: $0.endTime,
                languageCode: "en",
                confidence: $0.endTime <= speechEnd ? 0.9 : 0.2
            )
        }
    }
}

private struct ScriptedObservations: AcousticLanguageIdentifying {
    let identifier = "test.scripted-language-id"
    let observations: [AcousticLanguageObservation]
    func identifyLanguages(
        in recording: AudioRecordingReference,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] { observations }
}

private actor ReasonRecordingProvider: SpeechToTextProvider {
    nonisolated let identifier: String
    private(set) var calls = 0

    init(identifier: String) { self.identifier = identifier }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        calls += 1
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: [TranscriptSegment(
            meetingID: request.meetingID,
            startTime: 0,
            endTime: 1,
            text: "hello",
            sourceRecordingID: recording.id,
            providerIdentifier: identifier
        )])
    }
}

// MARK: - Confident ES/EN under the production guards (Codex mejoras-r2 P2)

/// The confident exit to the fast engine uses the same guards as the
/// uncertain one, under the production policy only.
final class ConfidentFastEngineGuardTests: XCTestCase {
    private let lowCatalan: [AcousticLanguageObservation] = [
        AcousticLanguageObservation(startTime: 0, endTime: 100, languageCode: "es", confidence: 0.95),
        AcousticLanguageObservation(startTime: 100, endTime: 104, languageCode: "ca-ES", confidence: 0.3)
    ]
    private let someGerman: [AcousticLanguageObservation] = [
        AcousticLanguageObservation(startTime: 0, endTime: 100, languageCode: "en", confidence: 0.95),
        AcousticLanguageObservation(startTime: 100, endTime: 104, languageCode: "de", confidence: 0.35)
    ]
    private let alone: [AcousticLanguageObservation] = [
        AcousticLanguageObservation(startTime: 0, endTime: 60, languageCode: "es", confidence: 0.95),
        AcousticLanguageObservation(startTime: 60, endTime: 100, languageCode: "en", confidence: 0.9),
        AcousticLanguageObservation(startTime: 100, endTime: 104, languageCode: "de", confidence: 0.25)
    ]

    func testConfidentSpanishEnglishWithLowConfidenceCatalanGoesHybrid() {
        let decision = ConservativeLanguageRouter.production.decision(for: lowCatalan)
        XCTAssertEqual(decision, AutomaticRoutingDecision(
            target: .hybridCatalanRegions, reason: .confidentSpanishEnglishWithUncertainCatalan
        ))
        XCTAssertEqual(decision.catalanRegionMinimumConfidence, 0)
        XCTAssertEqual(
            AutomaticRoutingDecision(target: .hybridCatalanRegions, reason: .minorityCatalanDetected)
                .catalanRegionMinimumConfidence,
            0.8
        )
        XCTAssertEqual(ConservativeLanguageRouter.production.fastEngineBlocker(observations: lowCatalan), .catalan)
    }

    func testConfidentSpanishEnglishWithGermanAtCautionIsNotFast() {
        let decision = ConservativeLanguageRouter.production.decision(for: someGerman)
        XCTAssertNotEqual(decision.target, .fastSpanishEnglish)
        XCTAssertEqual(decision, AutomaticRoutingDecision(
            target: .multilingual, reason: .confidentSpanishEnglishWithUnsupportedLanguage
        ))
        // German wins over low-confidence Catalan: it needs the whole engine.
        XCTAssertEqual(
            ConservativeLanguageRouter.production.decision(for: someGerman + [lowCatalan[1]]).reason,
            .confidentSpanishEnglishWithUnsupportedLanguage
        )
    }

    func testConfidentSpanishEnglishAloneStaysFast() {
        XCTAssertTrue(ConservativeLanguageRouter.production.canUseFastEngine(observations: alone))
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: alone), AutomaticRoutingDecision(
            target: .fastSpanishEnglish, reason: .confidentSpanishEnglish
        ))
    }

    func testDefaultRouterIsUnchangedForTheSameInputs() {
        for observations in [lowCatalan, someGerman, alone] {
            XCTAssertEqual(ConservativeLanguageRouter().decision(for: observations), AutomaticRoutingDecision(
                target: .fastSpanishEnglish, reason: .confidentSpanishEnglish
            ))
        }
    }

    func testLowConfidenceCatalanIsDecodedRegionallyAndTheRestStaysFast() async throws {
        let fast = GuardFastProvider()
        let regional = GuardRegionalProvider()
        let provider = RoutingSpeechToTextProvider(
            languageIdentifier: GuardObservations(observations: lowCatalan),
            fastProvider: fast,
            multilingualProvider: regional,
            router: .production
        )
        let output = try await provider.transcribe(guardRequest())

        XCTAssertEqual(output.engines.first?.parameters["languageRouteReason"], "confidentSpanishEnglishWithUncertainCatalan")
        let fastCalls = await fast.calls
        XCTAssertEqual(fastCalls, 1)
        let wholeFileCalls = await regional.wholeFileCalls
        XCTAssertEqual(wholeFileCalls, 0, "the whole file never goes to the multilingual engine")
        let regions = await regional.regionCalls
        let catalan = try XCTUnwrap(regions.first)
        XCTAssertEqual(catalan.map(\.languageCode), ["ca"])
        XCTAssertEqual(catalan.map(\.startTime), [100])
        XCTAssertEqual(catalan.map(\.endTime), [104])
    }

    func testWithoutARegionalEngineLowConfidenceCatalanFallsBackToMultilingual() async throws {
        let fast = GuardFastProvider()
        let multilingual = GuardFastProvider(identifier: "test.multilingual")
        let provider = RoutingSpeechToTextProvider(
            languageIdentifier: GuardObservations(observations: lowCatalan),
            fastProvider: fast,
            multilingualProvider: multilingual,
            router: .production
        )
        let output = try await provider.transcribe(guardRequest())
        XCTAssertEqual(output.engines.first?.providerIdentifier, "test.multilingual")
        XCTAssertEqual(output.engines.first?.parameters["languageRouteReason"], "confidentSpanishEnglishWithUncertainCatalan")
        let fastCalls = await fast.calls
        XCTAssertEqual(fastCalls, 0)
    }

    func testGermanAtCautionRecordsItsReasonAndSkipsTheFastEngine() async throws {
        let fast = GuardFastProvider()
        let multilingual = GuardFastProvider(identifier: "test.multilingual")
        let provider = RoutingSpeechToTextProvider(
            languageIdentifier: GuardObservations(observations: someGerman),
            fastProvider: fast,
            multilingualProvider: multilingual,
            router: .production
        )
        let output = try await provider.transcribe(guardRequest())
        XCTAssertEqual(output.engines.first?.providerIdentifier, "test.multilingual")
        XCTAssertEqual(
            output.engines.first?.parameters["languageRouteReason"], "confidentSpanishEnglishWithUnsupportedLanguage"
        )
        let fastCalls = await fast.calls
        XCTAssertEqual(fastCalls, 0)
    }

    private func guardRequest() -> TranscriptionRequest {
        let meetingID = UUID()
        return TranscriptionRequest(
            meetingID: meetingID,
            recordings: [AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a")],
            localeIdentifiers: ["es-ES", "ca-ES", "en-US"]
        )
    }
}

private struct GuardObservations: AcousticLanguageIdentifying {
    let identifier = "test.guard-language-id"
    let observations: [AcousticLanguageObservation]
    func identifyLanguages(
        in recording: AudioRecordingReference,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] { observations }
}

private actor GuardFastProvider: SpeechToTextProvider {
    nonisolated let identifier: String
    private(set) var calls = 0

    init(identifier: String = "test.fast") { self.identifier = identifier }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        calls += 1
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: [TranscriptSegment(
            meetingID: request.meetingID, startTime: 0, endTime: 100,
            text: "vamos a revisar el presupuesto con el equipo y lo cerramos",
            sourceRecordingID: recording.id, providerIdentifier: identifier
        )])
    }
}

private actor GuardRegionalProvider: RegionalSpeechToTextProvider {
    nonisolated let identifier = "test.whisper"
    private(set) var wholeFileCalls = 0
    private(set) var regionCalls: [[TranscriptionRegion]] = []

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        wholeFileCalls += 1
        return TranscriptionOutput(segments: [])
    }

    func transcribe(_ request: TranscriptionRequest, regions: [TranscriptionRegion]) async throws -> TranscriptionOutput {
        regionCalls.append(regions)
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: regions.map {
            TranscriptSegment(
                meetingID: request.meetingID, startTime: $0.startTime, endTime: $0.endTime,
                text: "doncs ho tanquem dimarts amb l'equip", sourceRecordingID: recording.id,
                providerIdentifier: identifier, localeIdentifier: $0.languageCode
            )
        })
    }
}
