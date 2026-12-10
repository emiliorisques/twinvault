import Foundation
import XCTest
@testable import TwinVault

/// Phase 2 (10 Dec): invented English over Spanish or Catalan speech is
/// transcribed again with the language forced. Synthetic text and fake
/// engines only.
final class TranscriptLanguageMismatchTests: XCTestCase {
    private let meetingID = UUID()
    private lazy var recording = AudioRecordingReference(meetingID: meetingID, relativePath: "meeting.m4a")

    private let spanish = "Vamos a revisar el presupuesto con el equipo y entonces lo cerramos"
    private let inventedEnglish = "es que revisit that I've received the presentations"

    // MARK: Text classifier

    func testClassifierRecognisesInventedEnglishSpanishCatalanAndFillers() {
        for text in [inventedEnglish, "Um but well the", "than that just", "feedback the startup saben that is unpremious"] {
            XCTAssertEqual(TextLanguageClassifier.classify(text).language, .en, text)
        }
        XCTAssertEqual(TextLanguageClassifier.classify(spanish).language, .es)
        XCTAssertEqual(TextLanguageClassifier.classify("doncs això ho farem amb els companys demà").language, .ca)
        for filler in ["Yeah", "uh okay", "Um", "sí, vale", "the"] {
            let classification = TextLanguageClassifier.classify(filler)
            XCTAssertTrue(classification.isFillerOnly, filler)
            XCTAssertNil(classification.language, filler)
        }
    }

    func testThresholdsAreTheAgreedConstants() {
        XCTAssertEqual(TextLanguageClassifier.minimumContentWords, 3)
        XCTAssertEqual(TextLanguageClassifier.recognizerMinimumWords, 6)
        XCTAssertEqual(TextLanguageClassifier.recognizerMinimumConfidence, 0.6)
        XCTAssertEqual(LanguageMismatchDetector.minimumEvidenceConfidence, 0.7)
        XCTAssertEqual(LanguageMismatchDetector.romanceEvidenceShare, 0.6)
        XCTAssertEqual(LanguageMismatchDetector.englishMinorityShare, 0.2)
        XCTAssertEqual(LanguageMismatchDetector.sustainedEnglishDuration, 12)
        XCTAssertEqual(LanguageMismatchDetector.maximumJoiningGap, 2)
    }

    // MARK: Detector

    func testEnglishOverSpanishEvidenceIsAMismatch() {
        let english = segment(6, 10, inventedEnglish)
        let ranges = LanguageMismatchDetector.ranges(
            segments: [segment(0, 5, spanish), english],
            observations: [observation(0, 60, "es")]
        )
        XCTAssertEqual(ranges, [LanguageMismatchRange(
            startTime: 6, endTime: 10, language: "es", basis: .evidence, segmentIDs: [english.id]
        )])
    }

    func testEnglishWithEnglishEvidenceIsKept() {
        let ranges = LanguageMismatchDetector.ranges(
            segments: [segment(0, 5, spanish), segment(6, 10, inventedEnglish)],
            observations: [observation(0, 5, "es"), observation(5, 11, "en")]
        )
        XCTAssertTrue(ranges.isEmpty)
    }

    func testLowConfidenceEvidenceIsIgnored() {
        // Nothing decisive and English is not a minority (no trusted evidence at all).
        let ranges = LanguageMismatchDetector.ranges(
            segments: [segment(6, 10, inventedEnglish)],
            observations: [observation(0, 60, "es", confidence: 0.69)]
        )
        XCTAssertTrue(ranges.isEmpty)
    }

    func testFillersAloneDoNotTriggerASecondPass() {
        let ranges = LanguageMismatchDetector.ranges(
            segments: [segment(1, 2, "Yeah"), segment(3, 4, "uh okay"), segment(5, 6, "the"), segment(7, 8, "Um")],
            observations: [observation(0, 60, "es")]
        )
        XCTAssertTrue(ranges.isEmpty)
    }

    func testAdjacentMismatchesMergeIntoOneRange() {
        let first = segment(6, 8, "than that just")
        let filler = segment(8.2, 8.4, "uh")
        let second = segment(8.5, 10, "Um but well the")
        let third = segment(11.5, 13, inventedEnglish)
        let far = segment(30, 33, "feedback the startup saben that is unpremious")
        let ranges = LanguageMismatchDetector.ranges(
            segments: [first, filler, second, third, segment(20, 25, spanish), far],
            observations: [observation(0, 60, "es")]
        )
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges[0].startTime, 6)
        XCTAssertEqual(ranges[0].endTime, 13)
        XCTAssertEqual(ranges[0].segmentIDs, [first.id, second.id, third.id])
        XCTAssertEqual(ranges[1].segmentIDs, [far.id])
    }

    func testCatalanEvidenceForcesCatalan() {
        let english = segment(5, 9, inventedEnglish)
        let ranges = LanguageMismatchDetector.ranges(
            segments: [english],
            observations: [observation(0, 20, "ca"), observation(20, 60, "es")]
        )
        XCTAssertEqual(ranges.map(\.language), ["ca"])
        XCTAssertEqual(ranges.first?.region.languageCode, "ca")
        XCTAssertEqual(ranges.first?.region.startTime, 5)
        XCTAssertEqual(ranges.first?.region.endTime, 9)
        XCTAssertEqual(ranges.first?.region.contextStartTime, 0)
        XCTAssertGreaterThanOrEqual(ranges.first?.region.contextEndTime ?? 0, 14)
    }

    func testIsolatedEnglishWithoutEvidenceIsSuspectWhenEnglishIsAMinority() {
        let isolated = segment(150, 154, inventedEnglish)
        let ranges = LanguageMismatchDetector.ranges(
            segments: [segment(0, 5, spanish), isolated],
            observations: [observation(0, 100, "es"), observation(100, 110, "en")]
        )
        XCTAssertEqual(ranges.map(\.segmentIDs), [[isolated.id]])
        XCTAssertEqual(ranges.first?.basis, .isolatedEnglish)
        XCTAssertEqual(ranges.first?.language, "es")

        // 25 % English in the evidence: isolated English is left alone.
        let englishMeeting = LanguageMismatchDetector.ranges(
            segments: [segment(0, 5, spanish), isolated],
            observations: [observation(0, 75, "es"), observation(75, 100, "en")]
        )
        XCTAssertTrue(englishMeeting.isEmpty)
    }

    func testSustainedEnglishStretchIsKept() {
        let run = [
            segment(120, 125, "So we think that the launch should happen in January"),
            segment(126, 131, "and the budget for that is already approved by the board"),
            segment(132, 138, "which means we can start the hiring process this week")
        ]
        let sustained = LanguageMismatchDetector.ranges(
            segments: [segment(0, 5, spanish)] + run,
            observations: [observation(0, 100, "es")]
        )
        XCTAssertTrue(sustained.isEmpty, "\(sustained)")

        // The same run shortened below 12 s is isolated English.
        let short = LanguageMismatchDetector.ranges(
            segments: [segment(0, 5, spanish), segment(120, 125, run[0].text), segment(126, 131.9, run[1].text)],
            observations: [observation(0, 100, "es")]
        )
        XCTAssertEqual(short.count, 1)
    }

    func testCatalanRegionsAlreadyHandledAreNotDuplicated() {
        let ranges = LanguageMismatchDetector.ranges(
            segments: [segment(82, 86, inventedEnglish)],
            observations: [observation(0, 80, "es"), observation(80, 90, "ca")],
            excluded: [(start: 80, end: 90)]
        )
        XCTAssertTrue(ranges.isEmpty)
    }

    // MARK: Router (fake engines)

    func testEnglishSegmentOverSpanishEvidenceIsRetranscribedAndReplaced() async throws {
        let regional = ScriptedRegionalProvider { region in
            [(region.startTime, region.endTime, "es que revisé que he recibido las presentaciones")]
        }
        let output = try await route(
            fast: [(0, 5, spanish), (6, 10, inventedEnglish), (11, 15, "y después hablamos del calendario con todos")],
            observations: [observation(0, 60, "es", confidence: 0.95)],
            regional: regional
        )

        XCTAssertEqual(output.segments.map(\.text), [
            spanish, "es que revisé que he recibido las presentaciones", "y después hablamos del calendario con todos"
        ])
        XCTAssertEqual(output.segments.map(\.providerIdentifier), ["test.fast", "test.whisper", "test.fast"])
        XCTAssertTrue(output.reviewIntervals.isEmpty)
        let regions = await regional.receivedRegions()
        XCTAssertEqual(regions.map(\.languageCode), ["es"])
        XCTAssertEqual(regions.map(\.startTime), [6])
        XCTAssertEqual(regions.map(\.endTime), [10])
        let parameters = try XCTUnwrap(output.engines.first { $0.providerIdentifier == "test.fast" }?.parameters)
        XCTAssertEqual(parameters["languageMismatchRanges"], "1")
        XCTAssertEqual(parameters["languageMismatchReplacedRanges"], "1")
        XCTAssertEqual(parameters["languageMismatchUnresolvedRanges"], "0")
        XCTAssertEqual(parameters["languageMismatchSecondsRetranscribed"], "4.0")
        XCTAssertEqual(parameters["languageMismatchForcedLanguages"], "es")
        XCTAssertTrue(output.engines.contains { $0.providerIdentifier == "test.whisper" })
    }

    func testSustainedEnglishIsNotSentToWhisper() async throws {
        let regional = ScriptedRegionalProvider { _ in [] }
        let output = try await route(
            fast: [
                (0, 5, spanish),
                (30, 36, "So we think that the launch should happen in January"),
                (37, 43, "and the budget for that is already approved by the board")
            ],
            observations: [observation(0, 28, "es", confidence: 0.95), observation(28, 45, "en", confidence: 0.95)],
            regional: regional
        )
        XCTAssertEqual(output.segments.count, 3)
        let regions = await regional.receivedRegions()
        XCTAssertTrue(regions.isEmpty)
        XCTAssertNil(output.engines.first?.parameters["languageMismatchRanges"])
    }

    func testFailedOrWrongLanguageWhisperKeepsTheOriginalWithAReviewInterval() async throws {
        let outcomes: [ScriptedRegionalProvider] = [
            ScriptedRegionalProvider(failing: true),
            ScriptedRegionalProvider { _ in [] },
            ScriptedRegionalProvider { region in [(region.startTime, region.endTime, "it is what I have received there")] }
        ]
        for regional in outcomes {
            let output = try await route(
                fast: [(0, 5, spanish), (6, 10, inventedEnglish)],
                observations: [observation(0, 60, "es", confidence: 0.95)],
                regional: regional
            )
            XCTAssertEqual(output.segments.map(\.text), [spanish, inventedEnglish])
            XCTAssertEqual(output.reviewIntervals.map(\.reason), [.languageMismatchUnresolved])
            XCTAssertEqual(output.reviewIntervals.first?.startTime, 6)
            XCTAssertEqual(output.reviewIntervals.first?.endTime, 10)
            XCTAssertEqual(output.engines.first?.parameters["languageMismatchUnresolvedRanges"], "1")
        }
    }

    func testFillersAloneNeverCallWhisper() async throws {
        let regional = ScriptedRegionalProvider { _ in [] }
        let output = try await route(
            fast: [(0, 5, spanish), (6, 7, "Yeah"), (8, 9, "uh okay")],
            observations: [observation(0, 60, "es", confidence: 0.95)],
            regional: regional
        )
        XCTAssertEqual(output.segments.count, 3)
        let regions = await regional.receivedRegions()
        XCTAssertTrue(regions.isEmpty)
    }

    func testAdjacentMismatchesAreRetranscribedAsOneRegion() async throws {
        let regional = ScriptedRegionalProvider { region in
            [(region.startTime, region.endTime, "y entonces vamos a ver cómo lo hacemos con ellos")]
        }
        let output = try await route(
            fast: [(0, 5, spanish), (6, 8, "than that just"), (8.5, 10, "Um but well the"), (11.5, 13, inventedEnglish)],
            observations: [observation(0, 60, "es", confidence: 0.95)],
            regional: regional
        )
        let regions = await regional.receivedRegions()
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions.first?.startTime, 6)
        XCTAssertEqual(regions.first?.endTime, 13)
        XCTAssertEqual(output.segments.map(\.text), [spanish, "y entonces vamos a ver cómo lo hacemos con ellos"])
    }

    func testCatalanEvidenceForcesCatalanInTheSecondPass() async throws {
        // Catalan at 0.75 is below the router's Catalan threshold (0.8), so
        // the fast route is taken; the mismatch check still forces Catalan.
        let regional = ScriptedRegionalProvider { region in
            [(region.startTime, region.endTime, "doncs això ho farem amb els companys demà")]
        }
        let output = try await route(
            fast: [(0, 5, spanish), (42, 47, inventedEnglish)],
            observations: [observation(0, 40, "es", confidence: 0.95), observation(40, 50, "ca", confidence: 0.75),
                           observation(50, 100, "es", confidence: 0.95)],
            regional: regional
        )
        let regions = await regional.receivedRegions()
        XCTAssertEqual(regions.map(\.languageCode), ["ca"])
        XCTAssertEqual(output.segments.last?.text, "doncs això ho farem amb els companys demà")
        XCTAssertEqual(output.engines.first?.parameters["languageMismatchForcedLanguages"], "ca")
    }

    func testMinorityCatalanPassStillWorksAndTheRestIsChecked() async throws {
        // Existing Catalan verification (80–90) plus an English segment at 30.
        let regional = ScriptedRegionalProvider { region in
            region.languageCode == "ca"
                ? [(81, 89, "doncs això ho farem amb els companys demà")]
                : [(region.startTime, region.endTime, "es que revisé que he recibido las presentaciones")]
        }
        let output = try await route(
            fast: [(10, 20, spanish), (30, 34, inventedEnglish), (82, 86, "than that just in that")],
            observations: [observation(0, 80, "es", confidence: 0.98), observation(80, 90, "ca", confidence: 0.96)],
            regional: regional
        )
        let regions = await regional.receivedRegions()
        XCTAssertEqual(regions.map(\.languageCode), ["ca", "es"])
        XCTAssertEqual(regions.map(\.startTime), [80, 30])
        XCTAssertEqual(output.segments.map(\.text), [
            spanish, "es que revisé que he recibido las presentaciones", "doncs això ho farem amb els companys demà"
        ])
    }

    // MARK: Helpers

    private func segment(_ start: TimeInterval, _ end: TimeInterval, _ text: String) -> TranscriptSegment {
        TranscriptSegment(
            meetingID: meetingID, startTime: start, endTime: end, text: text,
            sourceRecordingID: recording.id, providerIdentifier: "test.fast"
        )
    }

    private func observation(
        _ start: TimeInterval, _ end: TimeInterval, _ language: String, confidence: Double = 0.9
    ) -> AcousticLanguageObservation {
        AcousticLanguageObservation(startTime: start, endTime: end, languageCode: language, confidence: confidence)
    }

    private func route(
        fast: [(TimeInterval, TimeInterval, String)],
        observations: [AcousticLanguageObservation],
        regional: ScriptedRegionalProvider
    ) async throws -> TranscriptionOutput {
        let provider = RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageIdentifier(observations: observations),
            fastProvider: ScriptedFastProvider(segments: fast),
            multilingualProvider: regional
        )
        return try await provider.transcribe(TranscriptionRequest(
            meetingID: meetingID,
            recordings: [recording],
            localeIdentifiers: ["es-ES", "ca-ES", "en-US"]
        ))
    }
}

// MARK: - Fakes

private struct ScriptedLanguageIdentifier: AcousticLanguageIdentifying {
    let identifier = "test.language-id"
    let observations: [AcousticLanguageObservation]

    func identifyLanguages(
        in recording: AudioRecordingReference,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] { observations }
}

private struct ScriptedFastProvider: SpeechToTextProvider {
    let identifier = "test.fast"
    let segments: [(TimeInterval, TimeInterval, String)]

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: segments.map {
            TranscriptSegment(
                meetingID: request.meetingID, startTime: $0.0, endTime: $0.1, text: $0.2,
                sourceRecordingID: recording.id, providerIdentifier: identifier
            )
        })
    }
}

private enum ScriptedWhisperError: Error { case failed }

private actor ScriptedRegionalProvider: RegionalSpeechToTextProvider {
    nonisolated let identifier = "test.whisper"
    private let script: @Sendable (TranscriptionRegion) -> [(TimeInterval, TimeInterval, String)]
    private let failing: Bool
    private var regions: [TranscriptionRegion] = []

    init(failing: Bool = false, script: @escaping @Sendable (TranscriptionRegion) -> [(TimeInterval, TimeInterval, String)] = { _ in [] }) {
        self.failing = failing
        self.script = script
    }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        TranscriptionOutput(segments: [])
    }

    func transcribe(_ request: TranscriptionRequest, regions: [TranscriptionRegion]) async throws -> TranscriptionOutput {
        self.regions += regions
        if failing { throw ScriptedWhisperError.failed }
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
}
