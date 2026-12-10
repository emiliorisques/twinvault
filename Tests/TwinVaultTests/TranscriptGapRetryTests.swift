import Foundation
import XCTest
@testable import TwinVault

/// Phase 4 (10 Dec): gaps without text are retried with the regional
/// multilingual pass. Synthetic text and fake engines only.
final class TranscriptGapRetryTests: XCTestCase {
    private let meetingID = UUID()
    private lazy var recording = AudioRecordingReference(meetingID: meetingID, relativePath: "meeting.m4a")
    private let spanish = "Vamos a revisar el presupuesto con el equipo y entonces lo cerramos"
    private let spanishGap = gapRetrySpanishGap

    // MARK: Hallucination filter

    func testKnownWhisperHallucinationsAreRejected() {
        for text in [
            "Subtítulos realizados por la comunidad de Amara.org",
            "Gracias por ver el vídeo.",
            "¡Suscríbete!",
            "Thanks for watching!",
            "  ...  ",
            "vale vale vale vale vale",
            "y entonces y entonces y entonces y entonces",
            "Gracias. Gracias. Gracias."
        ] {
            XCTAssertTrue(WhisperHallucinationFilter.isHallucination(text), text)
        }
        for text in [spanishGap, "gracias por verlo tan rápido, lo cerramos mañana", "no, no, eso no lo veo claro"] {
            XCTAssertFalse(WhisperHallucinationFilter.isHallucination(text), text)
        }
    }

    func testConstants() {
        XCTAssertEqual(TranscriptGapRetryPlanner.contextPadding, 3)
        XCTAssertEqual(TranscriptGapRetryPlanner.maximumGaps, 12)
        XCTAssertEqual(TranscriptGapRetryPlanner.maximumSeconds, 180)
        XCTAssertEqual(WhisperHallucinationFilter.loopRepetitions, 3)
        XCTAssertEqual(WhisperHallucinationFilter.loopCoverage, 0.5)
    }

    // MARK: Planner

    func testGapLanguageComesFromEvidenceOrTheMainLanguage() {
        let plan = TranscriptGapRetryPlanner.plan(
            reviewIntervals: [gap(10, 20), gap(50, 60), gap(300, 310),
                              TranscriptReviewInterval(meetingID: meetingID, sourceRecordingID: recording.id,
                                                       startTime: 80, endTime: 90, reason: .regionalLanguageVerificationFailed)],
            observations: [observation(0, 40, "es"), observation(40, 70, "ca"), observation(70, 200, "es")],
            fallbackLanguage: "en"
        )
        XCTAssertEqual(plan.gaps.map(\.language), ["es", "ca", "es"])
        XCTAssertEqual(plan.gaps.map(\.interval.startTime), [10, 50, 300])
        XCTAssertEqual(plan.gaps[0].region.contextStartTime, 7)
        XCTAssertEqual(plan.gaps[0].region.contextEndTime, 23)
        XCTAssertEqual(
            TranscriptGapRetryPlanner.plan(reviewIntervals: [gap(10, 20)], observations: [], fallbackLanguage: "es").gaps
                .map(\.language),
            ["es"]
        )
    }

    func testCapsAreRespected() {
        let many = (0..<20).map { gap(Double($0) * 30, Double($0) * 30 + 10) }
        let byCount = TranscriptGapRetryPlanner.plan(reviewIntervals: many, observations: [], fallbackLanguage: "es")
        XCTAssertEqual(byCount.gaps.count, TranscriptGapRetryPlanner.maximumGaps)
        XCTAssertEqual(byCount.skippedByCap, 8)

        let long = [gap(0, 70), gap(100, 170), gap(200, 270), gap(300, 330)]
        let bySeconds = TranscriptGapRetryPlanner.plan(reviewIntervals: long, observations: [], fallbackLanguage: "es")
        XCTAssertEqual(bySeconds.gaps.map(\.interval.startTime), [0, 100, 300])
        XCTAssertEqual(bySeconds.skippedByCap, 1)
    }

    // MARK: Router (fake engines)

    func testGapIsFilledWithAValidResultAndParametersAreRecorded() async throws {
        let regional = GapRegionalProvider { region in [(region.startTime + 1, region.endTime - 2, gapRetrySpanishGap)] }
        let output = try await route(gaps: [gap(10, 22)], regional: regional, terms: ["Nuria Gómez", "Acme Labs"])

        XCTAssertEqual(output.segments.map(\.text), [spanish, spanishGap])
        XCTAssertEqual(output.segments.last?.providerIdentifier, "test.whisper")
        XCTAssertTrue(output.reviewIntervals.isEmpty)
        let regions = await regional.receivedRegions()
        XCTAssertEqual(regions, [TranscriptionRegion(
            startTime: 10, endTime: 22, contextStartTime: 7, contextEndTime: 25, languageCode: "es"
        )])
        let terms = await regional.receivedTerms()
        XCTAssertEqual(terms, [["Nuria Gómez", "Acme Labs"]])
        let parameters = try XCTUnwrap(output.engines.first { $0.providerIdentifier == "test.fast" }?.parameters)
        XCTAssertEqual(parameters["gapRetryTried"], "1")
        XCTAssertEqual(parameters["gapRetryFilled"], "1")
        XCTAssertEqual(parameters["gapRetrySeconds"], "12.0")
        XCTAssertEqual(parameters["gapRetrySkippedByCap"], "0")
        XCTAssertEqual(parameters["gapRetryCap"], "12 gaps/180 s")
    }

    func testHallucinationIsRejectedAndTheIntervalKept() async throws {
        for text in ["Subtítulos realizados por la comunidad de Amara.org", "Gracias por ver el vídeo", "¡Suscríbete!",
                     "vale vale vale vale vale vale"] {
            let regional = GapRegionalProvider { region in [(region.startTime, region.endTime, text)] }
            let output = try await route(gaps: [gap(10, 22)], regional: regional)
            XCTAssertEqual(output.segments.map(\.text), [spanish], text)
            XCTAssertEqual(output.reviewIntervals.map(\.startTime), [10], text)
            XCTAssertEqual(output.engines.first?.parameters["gapRetryRejectedHallucination"], "1", text)
            XCTAssertEqual(output.engines.first?.parameters["gapRetryFilled"], "0", text)
        }
    }

    func testWrongLanguageIsRejected() async throws {
        let regional = GapRegionalProvider { region in
            [(region.startTime, region.endTime, "and then we think that the budget is ready")]
        }
        let output = try await route(gaps: [gap(10, 22)], regional: regional)
        XCTAssertEqual(output.segments.map(\.text), [spanish])
        XCTAssertEqual(output.reviewIntervals.map(\.reason), [.longUntranscribedInterval])
        XCTAssertEqual(output.engines.first?.parameters["gapRetryRejectedLanguage"], "1")
    }

    func testEmptyOrFailedResultKeepsTheInterval() async throws {
        for regional in [GapRegionalProvider { _ in [] }, GapRegionalProvider(failing: true)] {
            let output = try await route(gaps: [gap(10, 22), gap(40, 50)], regional: regional)
            XCTAssertEqual(output.segments.map(\.text), [spanish])
            XCTAssertEqual(output.reviewIntervals.map(\.startTime), [10, 40])
            XCTAssertEqual(output.engines.first?.parameters["gapRetryTried"], "2")
            XCTAssertEqual(output.engines.first?.parameters["gapRetryFilled"], "0")
        }
    }

    func testOnlyTheCappedGapsAreSentAndTheCapIsReported() async throws {
        let regional = GapRegionalProvider { region in [(region.startTime, region.endTime, gapRetrySpanishGap)] }
        let gaps = (0..<15).map { gap(10 + Double($0) * 20, 20 + Double($0) * 20) }
        let output = try await route(gaps: gaps, regional: regional)
        let regions = await regional.receivedRegions()
        XCTAssertEqual(regions.count, 12)
        XCTAssertEqual(output.reviewIntervals.count, 3)
        XCTAssertEqual(output.engines.first?.parameters["gapRetrySkippedByCap"], "3")
        XCTAssertEqual(output.engines.first?.parameters["gapRetryFilled"], "12")
    }

    func testCancellationStopsTheRetry() async throws {
        let regional = GapRegionalProvider(delay: .seconds(30)) { region in [(region.startTime, region.endTime, gapRetrySpanishGap)] }
        let (provider, request) = routing(gaps: [gap(10, 22)], regional: regional, terms: [])
        let task = Task { try await provider.transcribe(request) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // expected
        }
    }

    func testNoGapsMeansNoSecondPassAndNoParameters() async throws {
        let regional = GapRegionalProvider { _ in [] }
        let output = try await route(gaps: [], regional: regional)
        let regions = await regional.receivedRegions()
        XCTAssertTrue(regions.isEmpty)
        XCTAssertNil(output.engines.first?.parameters["gapRetryTried"])
    }

    // MARK: Partial recovery (Codex P2)

    func testPartialRecoveryKeepsTheUncoveredRemainder() async throws {
        let regional = GapRegionalProvider { region in [(region.startTime, region.startTime + 2, gapRetrySpanishGap)] }
        let output = try await route(gaps: [gap(10, 30)], regional: regional)
        XCTAssertEqual(output.segments.map(\.text), [spanish, spanishGap])
        XCTAssertEqual(output.reviewIntervals.map(\.startTime), [12])
        XCTAssertEqual(output.reviewIntervals.map(\.endTime), [30])
        XCTAssertEqual(output.reviewIntervals.map(\.reason), [.longUntranscribedInterval])
        XCTAssertEqual(output.engines.first?.parameters["gapRetryFilled"], "1")

        // A remainder shorter than the minimum gap is not a gap.
        let mostly = GapRegionalProvider { region in [(region.startTime, region.endTime - 5, gapRetrySpanishGap)] }
        let nearlyFull = try await route(gaps: [gap(10, 30)], regional: mostly)
        XCTAssertTrue(nearlyFull.reviewIntervals.isEmpty)
    }

    func testFullRecoveryRemovesTheInterval() async throws {
        let regional = GapRegionalProvider { region in [(region.startTime, region.endTime, gapRetrySpanishGap)] }
        let output = try await route(gaps: [gap(10, 30), gap(50, 70)], regional: regional)
        XCTAssertTrue(output.reviewIntervals.isEmpty)
        XCTAssertEqual(output.engines.first?.parameters["gapRetryFilled"], "2")
    }

    func testRecoveryInTheMiddleSplitsTheGapInTwo() async throws {
        let regional = GapRegionalProvider { region in region.startTime == 10 ? [(18, 22, gapRetrySpanishGap)] : [] }
        let other = gap(60, 75)
        let output = try await route(gaps: [gap(10, 40), other], regional: regional)
        XCTAssertEqual(output.reviewIntervals.map(\.startTime), [10, 22, 60])
        XCTAssertEqual(output.reviewIntervals.map(\.endTime), [18, 40, 75])
        XCTAssertEqual(output.reviewIntervals.last?.id, other.id, "an untouched gap keeps its id")
        XCTAssertTrue(output.reviewIntervals.allSatisfy {
            $0.sourceRecordingID == recording.id && $0.meetingID == meetingID && $0.reason == .longUntranscribedInterval
        })
    }

    func testUncoveredKeepsTheIntervalWhenNothingOverlapsIt() {
        let interval = gap(10, 30)
        let outside = TranscriptSegment(
            meetingID: meetingID, startTime: 7, endTime: 9.5, text: spanishGap, sourceRecordingID: recording.id
        )
        XCTAssertEqual(TranscriptGapRetry.uncovered(interval, by: [outside]), [interval])
    }

    // MARK: Helpers

    private func gap(_ start: TimeInterval, _ end: TimeInterval) -> TranscriptReviewInterval {
        TranscriptReviewInterval(meetingID: meetingID, sourceRecordingID: recording.id, startTime: start, endTime: end)
    }

    private func observation(_ start: TimeInterval, _ end: TimeInterval, _ language: String) -> AcousticLanguageObservation {
        AcousticLanguageObservation(startTime: start, endTime: end, languageCode: language, confidence: 0.95)
    }

    private func route(
        gaps: [TranscriptReviewInterval],
        regional: GapRegionalProvider,
        terms: [String] = []
    ) async throws -> TranscriptionOutput {
        let (provider, request) = routing(gaps: gaps, regional: regional, terms: terms)
        return try await provider.transcribe(request)
    }

    private func routing(
        gaps: [TranscriptReviewInterval],
        regional: GapRegionalProvider,
        terms: [String]
    ) -> (RoutingSpeechToTextProvider, TranscriptionRequest) {
        let provider = RoutingSpeechToTextProvider(
            languageIdentifier: GapLanguageIdentifier(observations: [observation(0, 400, "es")]),
            fastProvider: GapFastProvider(text: spanish, reviewIntervals: gaps),
            multilingualProvider: regional
        )
        return (provider, TranscriptionRequest(
            meetingID: meetingID,
            recordings: [recording],
            localeIdentifiers: ["es-ES", "ca-ES", "en-US"],
            contextualTerms: terms
        ))
    }
}

// MARK: - Fakes

private struct GapLanguageIdentifier: AcousticLanguageIdentifying {
    let identifier = "test.language-id"
    let observations: [AcousticLanguageObservation]

    func identifyLanguages(
        in recording: AudioRecordingReference,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] { observations }
}

private struct GapFastProvider: SpeechToTextProvider {
    let identifier = "test.fast"
    let text: String
    let reviewIntervals: [TranscriptReviewInterval]

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(
            segments: [TranscriptSegment(
                meetingID: request.meetingID, startTime: 0, endTime: 5, text: text,
                sourceRecordingID: recording.id, providerIdentifier: identifier
            )],
            reviewIntervals: reviewIntervals
        )
    }
}

private enum GapWhisperError: Error { case failed }

private actor GapRegionalProvider: RegionalSpeechToTextProvider {
    nonisolated let identifier = "test.whisper"
    private let script: @Sendable (TranscriptionRegion) -> [(TimeInterval, TimeInterval, String)]
    private let failing: Bool
    private let delay: Duration?
    private var regions: [TranscriptionRegion] = []
    private var terms: [[String]] = []

    init(
        failing: Bool = false,
        delay: Duration? = nil,
        script: @escaping @Sendable (TranscriptionRegion) -> [(TimeInterval, TimeInterval, String)] = { _ in [] }
    ) {
        self.failing = failing
        self.delay = delay
        self.script = script
    }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        TranscriptionOutput(segments: [])
    }

    func transcribe(_ request: TranscriptionRequest, regions: [TranscriptionRegion]) async throws -> TranscriptionOutput {
        self.regions += regions
        terms.append(request.contextualTerms)
        if let delay { try await Task.sleep(for: delay) }
        if failing { throw GapWhisperError.failed }
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: regions.flatMap { region in
            script(region).map {
                TranscriptSegment(
                    meetingID: request.meetingID, startTime: $0.0, endTime: $0.1, text: $0.2,
                    sourceRecordingID: recording.id, providerIdentifier: identifier,
                    localeIdentifier: region.languageCode
                )
            }
        })
    }

    func receivedRegions() -> [TranscriptionRegion] { regions }
    func receivedTerms() -> [[String]] { terms }
}

private let gapRetrySpanishGap = "y entonces vamos a revisar el calendario con ellos"
