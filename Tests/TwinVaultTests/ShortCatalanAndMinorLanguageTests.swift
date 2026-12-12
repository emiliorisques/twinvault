import Foundation
import XCTest
@testable import TwinVault

/// Fix 1 (11 Dec): a minor unsupported language keeps the fast engine with a
/// regional repair; short Catalan gets a silent, capped forced-Catalan check
/// instead of the hybrid pass and its dialog.
final class ShortCatalanAndMinorLanguageTests: XCTestCase {
    private let recordingLength: TimeInterval = 2_820   // 47 minutes

    private func observation(
        _ start: TimeInterval, _ end: TimeInterval, _ code: String, _ confidence: Double
    ) -> AcousticLanguageObservation {
        AcousticLanguageObservation(startTime: start, endTime: end, languageCode: code, confidence: confidence)
    }

    /// 47 minutes of confident English in 20 s windows, with `insert` in
    /// place of the English between its start and end.
    private func englishCall(inserting insert: [AcousticLanguageObservation] = []) -> [AcousticLanguageObservation] {
        var result: [AcousticLanguageObservation] = []
        for start in stride(from: 0.0, to: recordingLength, by: 20) {
            var pieces = [(start, start + 20)]
            for other in insert {
                pieces = pieces.flatMap { piece -> [(Double, Double)] in
                    guard other.startTime < piece.1, other.endTime > piece.0 else { return [piece] }
                    return [(piece.0, other.startTime), (other.endTime, piece.1)].filter { $0.1 - $0.0 > 0 }
                }
            }
            result += pieces.map { observation($0.0, $0.1, "en", 0.95) }
        }
        return (result + insert).sorted { $0.startTime < $1.startTime }
    }

    private func request() -> TranscriptionRequest {
        let meetingID = UUID()
        return TranscriptionRequest(
            meetingID: meetingID,
            recordings: [AudioRecordingReference(meetingID: meetingID, relativePath: "call.m4a", channel: .systemAudio)],
            localeIdentifiers: ["es-ES", "ca-ES", "en-US"]
        )
    }

    private let englishText = "we are going to review the budget with the team and then we will close it"

    // MARK: Unsupported language threshold

    func testFalseUnsupportedLanguageAtCautionForFourSecondsGoesFastWithRegionalRepair() async throws {
        let observations = englishCall(inserting: [observation(1_000, 1_004, "de", 0.35)])
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations), AutomaticRoutingDecision(
            target: .fastSpanishEnglish, reason: .confidentSpanishEnglishWithMinorUnsupportedLanguage
        ))
        // The default router is unchanged: it ignores caution-level labels.
        XCTAssertEqual(ConservativeLanguageRouter().decision(for: observations).reason, .confidentSpanishEnglish)

        let fast = ScriptedFastProvider(segments: [
            (0, 1_000, englishText),
            (1_000, 1_004, "let's move on to the next item please"),
            (1_004, recordingLength, englishText)
        ])
        let regional = ScriptedRegionalProvider { region in
            region.languageCode == "de" ? "Lass uns zum nächsten Punkt gehen." : nil
        }
        let provider = RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageID(observations: observations),
            fastProvider: fast, multilingualProvider: regional, router: .production
        )
        let output = try await provider.transcribe(request())

        let engine = try XCTUnwrap(output.engines.first)
        XCTAssertEqual(engine.parameters["languageRouteReason"], "confidentSpanishEnglishWithMinorUnsupportedLanguage")
        XCTAssertEqual(engine.parameters["unsupportedRepairRegions"], "1")
        XCTAssertEqual(engine.parameters["unsupportedRepairKeptSpanishEnglish"], "1")
        let wholeFile = await regional.wholeFileCalls
        XCTAssertEqual(wholeFile, 0, "the whole channel never goes to the multilingual engine")
        let calls = await regional.regionCalls
        XCTAssertEqual(calls.first?.map(\.languageCode), ["de"])
        XCTAssertEqual(calls.first?.map(\.startTime), [1_000])
        // The fast English text was right: it is kept.
        XCTAssertTrue(output.segments.contains { $0.text == "let's move on to the next item please" })
        XCTAssertFalse(output.segments.contains { $0.text.contains("nächsten") })
        XCTAssertTrue(output.reviewIntervals.isEmpty)
    }

    func testMinorUnsupportedLanguageReplacesFastTextThatIsNotSpanishOrEnglish() {
        let meetingID = UUID(), recordingID = UUID()
        let region = TranscriptionRegion(startTime: 10, endTime: 14, contextStartTime: 0, contextEndTime: 24, languageCode: "de")
        let fast = TranscriptSegment(meetingID: meetingID, startTime: 10, endTime: 14, text: "ja genau machen",
                                     sourceRecordingID: recordingID, providerIdentifier: "test.fast")
        let whisper = TranscriptSegment(meetingID: meetingID, startTime: 10, endTime: 14, text: "Ja, genau, das machen wir so.",
                                        sourceRecordingID: recordingID, providerIdentifier: "test.whisper")
        let result = UnsupportedLanguageRepair.apply(
            regions: [region], segments: [fast], fastSegmentIDs: [fast.id], retranscribed: [whisper],
            meetingID: meetingID, recordingID: recordingID
        )
        XCTAssertEqual(result.segments, [whisper])
        XCTAssertEqual(result.replaced, 1)

        let failed = UnsupportedLanguageRepair.apply(
            regions: [region], segments: [fast], fastSegmentIDs: [fast.id], retranscribed: nil,
            meetingID: meetingID, recordingID: recordingID
        )
        XCTAssertEqual(failed.segments, [fast])
        XCTAssertEqual(failed.reviewIntervals.map(\.reason), [.unsupportedLanguageUnverified])
        XCTAssertTrue(failed.reviewIntervals.allSatisfy(\.reason.isSilent))
    }

    func testRealUnsupportedLanguageAtHalfConfidenceGoesMultilingual() {
        let observations = englishCall(inserting: [observation(1_000, 1_004, "de", 0.5)])
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations), AutomaticRoutingDecision(
            target: .multilingual, reason: .unsupportedLanguageDetected
        ))
    }

    func testThirtySecondsAtCautionConfidenceGoesMultilingual() {
        let observations = englishCall(inserting: [
            observation(1_000, 1_010, "de", 0.35), observation(1_400, 1_410, "de", 0.4), observation(2_000, 2_010, "de", 0.35)
        ])
        XCTAssertEqual(
            UnsupportedLanguageEvidencePolicy.evidence(observations: observations, cautionConfidence: 0.3),
            .substantial
        )
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations), AutomaticRoutingDecision(
            target: .multilingual, reason: .confidentSpanishEnglishWithUnsupportedLanguage
        ))
    }

    func testThresholdConstants() {
        XCTAssertEqual(UnsupportedLanguageEvidencePolicy.substantialDuration, 20)
        XCTAssertEqual(UnsupportedLanguageEvidencePolicy.substantialShare, 0.02)
        XCTAssertEqual(ShortCatalanPolicy.maximumTrustedDuration, 5)
        XCTAssertEqual(ShortCatalanPolicy.minimumSpanishEnglishShare, 0.95)
        XCTAssertEqual(ShortCatalanPolicy.maximumChecks, 8)
        XCTAssertEqual(ShortCatalanPolicy.maximumContextSeconds, 60)
    }

    // MARK: Short Catalan

    /// (b) Clubee-like: 3.2 s of English misdetected as trusted Catalan.
    func testShortTrustedCatalanInLongEnglishCallGoesFastWithoutHybridOrDialog() async throws {
        let observations = englishCall(inserting: [observation(1_000, 1_003.2, "ca", 0.9)])
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations), AutomaticRoutingDecision(
            target: .fastSpanishEnglish, reason: .shortCatalanSilentCheck
        ))
        XCTAssertEqual(ConservativeLanguageRouter().decision(for: observations).reason, .minorityCatalanDetected)

        let fast = ScriptedFastProvider(segments: [
            (0, 1_000, englishText),
            (1_000, 1_003.2, "let's move on to the next item"),
            (1_003.2, recordingLength, englishText)
        ])
        let regional = ScriptedRegionalProvider { _ in "Let's move on to the next item." }
        let provider = RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageID(observations: observations),
            fastProvider: fast, multilingualProvider: regional, router: .production
        )
        let output = try await provider.transcribe(request())

        let engine = try XCTUnwrap(output.engines.first)
        XCTAssertEqual(engine.parameters["languageRouteReason"], "shortCatalanSilentCheck")
        XCTAssertEqual(engine.parameters["shortCatalanChecks"], "1")
        XCTAssertEqual(engine.parameters["shortCatalanKept"], "1")
        XCTAssertEqual(engine.parameters["shortCatalanReplaced"], "0")
        let wholeFile = await regional.wholeFileCalls
        XCTAssertEqual(wholeFile, 0)
        let calls = await regional.regionCalls
        XCTAssertEqual(calls.count, 1, "one silent check, no hybrid pass, no mismatch pass")
        let check = try XCTUnwrap(calls.first?.first)
        XCTAssertEqual(check.languageCode, "ca")
        XCTAssertEqual(check.startTime, 1_000)
        XCTAssertEqual(check.contextStartTime, 999)
        XCTAssertEqual(check.contextEndTime, 1_004.2, accuracy: 1e-9)
        XCTAssertTrue(output.segments.contains { $0.text == "let's move on to the next item" })
        XCTAssertFalse(output.reviewIntervals.contains { $0.reason == .regionalLanguageVerificationFailed })
        XCTAssertTrue(output.reviewIntervals.allSatisfy(\.reason.isSilent))
        XCTAssertNil(AppModel.reviewNotice(for: output.reviewIntervals), "no dialog")
    }

    /// (a) «bon dia, molt bé» at the start, heard as low-confidence Catalan.
    func testOpeningCatalanGreetingReplacesSpanishLookalike() async throws {
        let observations = englishCall(inserting: [observation(0, 2, "ca", 0.45)])
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations).reason,
                       .confidentSpanishEnglishWithUncertainCatalan)
        let fast = ScriptedFastProvider(segments: [
            (0.2, 1.7, "Buen día, muy bien."),
            (2, recordingLength, englishText)
        ])
        let regional = ScriptedRegionalProvider { region in
            region.languageCode == "ca" && region.startTime < 5 ? "Bon dia, molt bé." : nil
        }
        let provider = RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageID(observations: observations),
            fastProvider: fast, multilingualProvider: regional, router: .production
        )
        let output = try await provider.transcribe(request())

        XCTAssertEqual(output.segments.first?.text, "Bon dia, molt bé.")
        XCTAssertFalse(output.segments.contains { $0.text.contains("Buen día") })
        XCTAssertEqual(output.reviewIntervals.map(\.reason), [.shortCatalanReplaced])
        XCTAssertNil(AppModel.reviewNotice(for: output.reviewIntervals))
        XCTAssertEqual(output.engines.first?.parameters["shortCatalanReplaced"], "1")
        let wholeFile = await regional.wholeFileCalls
        XCTAssertEqual(wholeFile, 0)
    }

    func testShortTrustedCatalanGreetingIsAcceptedOnTheSilentRoute() async throws {
        let observations = englishCall(inserting: [observation(0, 1.5, "ca", 0.9)])
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations).reason, .shortCatalanSilentCheck)
        let fast = ScriptedFastProvider(segments: [(0, 1.5, "Buen día, muy bien."), (1.5, recordingLength, englishText)])
        let regional = ScriptedRegionalProvider { $0.startTime < 5 ? "Bon dia, molt bé." : nil }
        let output = try await RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageID(observations: observations),
            fastProvider: fast, multilingualProvider: regional, router: .production
        ).transcribe(request())
        XCTAssertEqual(output.segments.first?.text, "Bon dia, molt bé.")
    }

    func testSpanishGreetingWhereLanguageIDWasUnsureIsKept() async throws {
        // The greeting's window came out as Spanish at 0.55: unsure, which
        // is not evidence of Catalan (Codex r1).
        let observations = englishCall(inserting: [observation(0, 2, "es", 0.55)])
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations).reason, .confidentSpanishEnglish)
        let fast = ScriptedFastProvider(segments: [(0.2, 1.7, "Buen día."), (2, recordingLength, englishText)])
        let regional = ScriptedRegionalProvider { $0.startTime < 5 ? "Bon dia." : nil }
        let output = try await RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageID(observations: observations),
            fastProvider: fast, multilingualProvider: regional, router: .production
        ).transcribe(request())
        XCTAssertEqual(output.segments.first?.text, "Buen día.")
        XCTAssertNil(output.engines.first?.parameters["shortCatalanTriggers"])

        // A confident Spanish window does not trigger it.
        XCTAssertTrue(ShortCatalanCandidatePlanner.textCandidates(
            segments: [TranscriptSegment(meetingID: UUID(), startTime: 0.2, endTime: 1.7, text: "Buenos días")],
            observations: [observation(0, 2, "es", 0.95)], trustedConfidence: 0.8
        ).isEmpty)
    }

    /// Codex r1: real Spanish where the language ID was only unsure. Forced
    /// Catalan would translate it: the original stays.
    func testRealSpanishGreetingIsNeverReplacedOnUncertaintyAlone() async throws {
        for (code, confidence) in [("es", 0.55), ("es", 0.3), ("en", 0.4), ("ca", 0.2)] {
            let observations = englishCall(inserting: [observation(0, 2, code, confidence)])
            let regional = ScriptedRegionalProvider { $0.languageCode == "ca" && $0.startTime < 5 ? "Bon dia." : nil }
            let output = try await RoutingSpeechToTextProvider(
                languageIdentifier: ScriptedLanguageID(observations: observations),
                fastProvider: ScriptedFastProvider(segments: [
                    (0.2, 1.7, "Buenos días."), (2, recordingLength, englishText)
                ]),
                multilingualProvider: regional, router: .production
            ).transcribe(request())
            XCTAssertEqual(output.segments.first?.text, "Buenos días.", "\(code) \(confidence)")
            XCTAssertFalse(output.reviewIntervals.contains { $0.reason == .shortCatalanReplaced })
        }
    }

    /// The greeting is a bit of a longer stretch heard mostly as Spanish.
    func testCatalanEvidenceMustCoverMostOfTheStretch() {
        let observations = [observation(0, 1, "ca", 0.5), observation(1, 6, "es", 0.6)]
        XCTAssertTrue(ShortCatalanEvidence.isAcoustic(from: 0, to: 1.5, observations: observations))
        XCTAssertFalse(ShortCatalanEvidence.isAcoustic(from: 0, to: 4, observations: observations))
        XCTAssertFalse(ShortCatalanEvidence.isAcoustic(from: 10, to: 12, observations: observations))
        let region = TranscriptionRegion(startTime: 2, endTime: 4, contextStartTime: 1, contextEndTime: 5, languageCode: "ca")
        XCTAssertTrue(ShortCatalanEvidence.exists(in: region, fastText: "Gràcies.", observations: observations))
        XCTAssertFalse(ShortCatalanEvidence.exists(in: region, fastText: "Buenos días.", observations: observations))
    }

    /// (c) More candidates than the cap: the rest get a silent interval.
    func testCapExceededGivesSilentReviewIntervals() async throws {
        let catalan = (0..<10).map { index -> AcousticLanguageObservation in
            let start = 100 + Double(index) * 200
            return observation(start, start + 0.4, "ca", 0.9)
        }
        let observations = englishCall(inserting: catalan)
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations).reason, .shortCatalanSilentCheck)
        let fast = ScriptedFastProvider(segments: [(0, recordingLength, englishText)])
        let regional = ScriptedRegionalProvider { _ in nil }
        let output = try await RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageID(observations: observations),
            fastProvider: fast, multilingualProvider: regional, router: .production
        ).transcribe(request())

        let skipped = output.reviewIntervals.filter { $0.reason == .shortCatalanCheckSkipped }
        XCTAssertEqual(skipped.count, 2)
        XCTAssertEqual(skipped.map(\.startTime), [1_700, 1_900])
        XCTAssertEqual(output.engines.first?.parameters["shortCatalanChecks"], "8")
        XCTAssertEqual(output.engines.first?.parameters["shortCatalanSkippedByCap"], "2")
        XCTAssertTrue(output.reviewIntervals.allSatisfy(\.reason.isSilent))
        XCTAssertNil(AppModel.reviewNotice(for: output.reviewIntervals))
        let calls = await regional.regionCalls
        XCTAssertEqual(calls.first?.count, 8)
    }

    /// Codex r1: low-confidence Catalan regions share the budget too.
    func testLowConfidenceCatalanRegionsStayWithinTheSharedBudget() async throws {
        let weak = (0..<10).map { index -> AcousticLanguageObservation in
            let start = 300 + Double(index) * 200
            return observation(start, start + 2, "ca", 0.4)
        }
        let observations = englishCall(inserting: weak)
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations).reason,
                       .confidentSpanishEnglishWithUncertainCatalan)
        // A text candidate at the start counts against the same budget.
        let fast = ScriptedFastProvider(segments: [
            (10, 12, "gràcies"), (20, 300, englishText), (2_200, recordingLength, englishText)
        ])
        let regional = ScriptedRegionalProvider { _ in nil }
        let output = try await RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageID(observations: observations),
            fastProvider: fast, multilingualProvider: regional, router: .production
        ).transcribe(request())

        let calls = await regional.regionCalls
        let checks = calls.flatMap { $0 }.filter { $0.languageCode == "ca" }
        XCTAssertEqual(checks.count, ShortCatalanPolicy.maximumChecks)
        XCTAssertEqual(checks.first?.startTime, 10)
        XCTAssertLessThanOrEqual(
            checks.reduce(0) { $0 + $1.contextEndTime - $1.contextStartTime }, ShortCatalanPolicy.maximumContextSeconds
        )
        XCTAssertEqual(output.engines.first?.parameters["shortCatalanChecks"], "8")
        XCTAssertEqual(output.engines.first?.parameters["shortCatalanSkippedByCap"], "3")
        XCTAssertEqual(output.reviewIntervals.filter { $0.reason == .shortCatalanCheckSkipped }.count, 3)
        XCTAssertNil(AppModel.reviewNotice(for: output.reviewIntervals))
    }

    /// The sounds of the energy detector reach the hallucination filter.
    func testDetectedSoundsTravelWithTheTranscription() async throws {
        let sounds = [SpeechTurn(startTime: 700, endTime: 700.5)]
        let output = try await RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageID(observations: englishCall(), turns: sounds),
            fastProvider: ScriptedFastProvider(segments: [(0, recordingLength, englishText)]),
            multilingualProvider: ScriptedRegionalProvider { _ in nil }, router: .production
        ).transcribe(request())
        XCTAssertEqual(output.detectedTurns, sounds)
    }

    /// (d) Twenty seconds of trusted Catalan stay hybrid, as before.
    func testTwentySecondsOfTrustedCatalanStayHybrid() async throws {
        let observations = englishCall(inserting: [observation(1_000, 1_020, "ca", 0.9)])
        XCTAssertEqual(ConservativeLanguageRouter.production.decision(for: observations), AutomaticRoutingDecision(
            target: .hybridCatalanRegions, reason: .minorityCatalanDetected
        ))
        let regional = ScriptedRegionalProvider { _ in nil }
        let output = try await RoutingSpeechToTextProvider(
            languageIdentifier: ScriptedLanguageID(observations: observations),
            fastProvider: ScriptedFastProvider(segments: [(0, recordingLength, englishText)]),
            multilingualProvider: regional, router: .production
        ).transcribe(request())
        // The hybrid pass ran and its failure is still the visible one.
        XCTAssertTrue(output.reviewIntervals.contains { $0.reason == .regionalLanguageVerificationFailed })
        XCTAssertNotNil(AppModel.reviewNotice(for: output.reviewIntervals))
    }

    // MARK: Scorer

    func testCatalanMarkerScorer() {
        XCTAssertTrue(CatalanMarkerScorer.score("Bon dia, molt bé.").isCatalan)
        XCTAssertTrue(CatalanMarkerScorer.score("Doncs ho fem avui, si us plau.").isCatalan)
        XCTAssertTrue(CatalanMarkerScorer.score("La informació d'aquesta setmana").isCatalan)
        XCTAssertFalse(CatalanMarkerScorer.score("Buen día, muy bien.").isCatalan)
        XCTAssertFalse(CatalanMarkerScorer.score("Let's move on to the next item.").isCatalan)
        XCTAssertFalse(CatalanMarkerScorer.score("The company has many people").isCatalan)
        XCTAssertTrue(CatalanMarkerScorer.isSpanishLookalike("Buenos días a todos"))
        XCTAssertFalse(CatalanMarkerScorer.hasCatalanOnlyTokens("hi everyone"))
        XCTAssertTrue(CatalanMarkerScorer.hasCatalanOnlyTokens("doncs anem"))
        XCTAssertFalse(ShortCatalanCheck.accepts(catalanText: "Bon dia.", fastText: "let's move on to the next item"))
        XCTAssertFalse(ShortCatalanCheck.accepts(catalanText: "Thank you.", fastText: "Buen día."))
    }

    // MARK: Echo on the microphone

    func testMicrophoneTextOverAcceptedCallCatalanIsMarkedAsPossibleEcho() {
        let meetingID = UUID()
        let mic = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", channel: .microphone, meetingTimelineOffset: 0)
        let call = AudioRecordingReference(meetingID: meetingID, relativePath: "call.m4a", channel: .systemAudio, meetingTimelineOffset: 0)
        let invented = TranscriptSegment(meetingID: meetingID, startTime: 0.4, endTime: 1.8, text: "Um but well the",
                                         sourceRecordingID: mic.id)
        let later = TranscriptSegment(meetingID: meetingID, startTime: 30, endTime: 34, text: "Let's start with the budget",
                                      sourceRecordingID: mic.id)
        let meeting = Meeting(
            id: meetingID, title: "Call", audioRecordings: [mic, call],
            transcriptSegments: [invented, later],
            transcriptReviewIntervals: [TranscriptReviewInterval(
                meetingID: meetingID, sourceRecordingID: call.id, startTime: 0, endTime: 2, reason: .shortCatalanReplaced
            )]
        )
        let marks = ShortCatalanEchoMarker.reviewIntervals(in: meeting)
        XCTAssertEqual(marks.map(\.reason), [.possibleMicrophoneEcho])
        XCTAssertEqual(marks.first?.sourceRecordingID, mic.id)
        XCTAssertEqual(marks.first?.startTime, 0.4)
    }
}

// MARK: - Fakes

private struct ScriptedLanguageID: AcousticLanguageIdentifying {
    let identifier = "test.short-catalan-language-id"
    let observations: [AcousticLanguageObservation]
    func identifyLanguages(
        in recording: AudioRecordingReference,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [AcousticLanguageObservation] { observations }

    var turns: [SpeechTurn] = []
    func identifyLanguages(
        in recording: AudioRecordingReference,
        reusing evidence: PrecomputedLanguageEvidence?,
        progressHandler: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> LanguageIdentificationResult {
        LanguageIdentificationResult(
            observations: observations, source: .postHoc, reusedWindowCount: 0,
            totalWindowCount: observations.count, speechTurns: turns
        )
    }
}

private actor ScriptedFastProvider: SpeechToTextProvider {
    nonisolated let identifier = "test.fast"
    let segments: [(TimeInterval, TimeInterval, String)]
    init(segments: [(TimeInterval, TimeInterval, String)]) { self.segments = segments }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: segments.map {
            TranscriptSegment(meetingID: request.meetingID, startTime: $0.0, endTime: $0.1, text: $0.2,
                              sourceRecordingID: recording.id, providerIdentifier: identifier)
        })
    }
}

private actor ScriptedRegionalProvider: RegionalSpeechToTextProvider {
    nonisolated let identifier = "test.whisper"
    private let text: @Sendable (TranscriptionRegion) -> String?
    private(set) var wholeFileCalls = 0
    private(set) var regionCalls: [[TranscriptionRegion]] = []

    init(text: @escaping @Sendable (TranscriptionRegion) -> String?) { self.text = text }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        wholeFileCalls += 1
        return TranscriptionOutput(segments: [])
    }

    func transcribe(_ request: TranscriptionRequest, regions: [TranscriptionRegion]) async throws -> TranscriptionOutput {
        regionCalls.append(regions)
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: regions.compactMap { region in
            text(region).map {
                TranscriptSegment(meetingID: request.meetingID, startTime: region.startTime, endTime: region.endTime,
                                  text: $0, sourceRecordingID: recording.id, providerIdentifier: identifier,
                                  localeIdentifier: region.languageCode)
            }
        })
    }
}
