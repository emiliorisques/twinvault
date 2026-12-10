import Foundation
import XCTest
@testable import TwinVault

/// Phase 1 (10 Dec): local summary draft signed by «Dar por buena». All data
/// is synthetic; no model or network is used.
final class MeetingSummaryTests: XCTestCase {
    private let generator = MeetingSummaryGenerator(provider: "fake", model: "fake-model", version: "test-1")

    // MARK: Parsing

    func testParsesAValidResponse() throws {
        let response = """
        {"minutes": "## Decisiones\\n- Se lanza en enero", "coreSummary": "Se acordó lanzar en enero.\\nLaura prepara la demo.",
         "commitments": [{"owner": "llamada-hablante-1", "what": "Preparar la demo", "due": "viernes",
                          "quote": "yo preparo la demo para el viernes", "quoteStart": "01:05"}]}
        """
        let parsed = try MeetingSummaryResponseParser.parse(response)
        XCTAssertEqual(parsed.minutes, "## Decisiones\n- Se lanza en enero")
        XCTAssertEqual(parsed.coreSummary, "Se acordó lanzar en enero.\nLaura prepara la demo.")
        XCTAssertEqual(parsed.commitments, [ParsedMeetingSummary.Commitment(
            owner: "llamada-hablante-1", what: "Preparar la demo", due: "viernes",
            quote: "yo preparo la demo para el viernes", quoteStart: 65
        )])
    }

    func testParsesFencedThinkingAndSpanishKeysLeniently() throws {
        let response = """
        <think>{"minutes": "ignored"}</think>
        Aquí está:
        ```json
        {"acta": ["Punto uno", "Punto dos"], "resumen": "Una línea.", "compromisos": [
          {"quien": "micro-hablante-2", "que": "Enviar el contrato", "plazo": "", "cita": "envío el contrato", "inicio": 12}
        ]}
        ```
        """
        let parsed = try MeetingSummaryResponseParser.parse(response)
        XCTAssertEqual(parsed.minutes, "- Punto uno\n- Punto dos")
        XCTAssertEqual(parsed.coreSummary, "Una línea.")
        XCTAssertEqual(parsed.commitments.first?.due, nil)
        XCTAssertEqual(parsed.commitments.first?.quoteStart, 12)
    }

    func testMalformedResponsesAreRejected() {
        XCTAssertThrowsError(try MeetingSummaryResponseParser.parse("Lo siento, no puedo.")) {
            XCTAssertEqual($0 as? MeetingSummaryParseError, .noJSONObject)
        }
        XCTAssertThrowsError(try MeetingSummaryResponseParser.parse("{\"minutes\": \"sin cerrar")) {
            XCTAssertEqual($0 as? MeetingSummaryParseError, .noJSONObject)
        }
        XCTAssertThrowsError(try MeetingSummaryResponseParser.parse("{\"minutes\": \"\", \"coreSummary\": \"\"}")) {
            XCTAssertEqual($0 as? MeetingSummaryParseError, .missingContent)
        }
    }

    // MARK: Core limits

    func testCoreSummaryLineAndCharacterLimits() {
        XCTAssertNil(CoreSummaryLimits.violation(in: "Una línea."))
        XCTAssertNil(CoreSummaryLimits.violation(in: (1...6).map { "Línea \($0)" }.joined(separator: "\n")))
        XCTAssertEqual(CoreSummaryLimits.violation(in: "  \n \n"), .empty)
        XCTAssertEqual(
            CoreSummaryLimits.violation(in: (1...7).map { "Línea \($0)" }.joined(separator: "\n")),
            .tooManyLines(7)
        )
        XCTAssertNil(CoreSummaryLimits.violation(in: String(repeating: "a", count: 1200)))
        XCTAssertEqual(CoreSummaryLimits.violation(in: String(repeating: "a", count: 1201)), .tooLong(1201))
        // Blank lines do not count as lines.
        XCTAssertNil(CoreSummaryLimits.violation(in: "Uno\n\n\nDos"))
    }

    func testModelCoreSummaryIsClampedInsideTheLimits() {
        let many = (1...9).map { "Línea \($0)" }.joined(separator: "\n")
        XCTAssertEqual(CoreSummaryLimits.lines(of: CoreSummaryLimits.clamped(many)).count, 6)
        let long = (1...4).map { _ in String(repeating: "palabra ", count: 60) }.joined(separator: "\n")
        XCTAssertNil(CoreSummaryLimits.violation(in: CoreSummaryLimits.clamped(long)))
        let single = String(repeating: "palabra ", count: 400)
        let clamped = CoreSummaryLimits.clamped(single)
        XCTAssertNil(CoreSummaryLimits.violation(in: clamped))
        XCTAssertTrue(clamped.hasSuffix("…"))
    }

    func testOwnerEditOutsideLimitsIsRefused() {
        var meeting = summarizedMeeting()
        XCTAssertThrowsError(try meeting.editSummary(minutes: "x", coreSummary: String(repeating: "b", count: 1300)))
        XCTAssertThrowsError(try meeting.editSummary(minutes: "x", coreSummary: ""))
        XCTAssertEqual(meeting.summaryDraft?.editedByOwner, false)
    }

    // MARK: Literal quotes

    func testCommitmentWithoutLiteralQuoteIsDropped() {
        let meeting = readyMeeting()
        let parsed = ParsedMeetingSummary(minutes: "- Acta", coreSummary: "Resumen.", commitments: [
            .init(owner: "micro-hablante-1", what: "Revisar", due: nil, quote: "  PRIMERA   frase ", quoteStart: nil),
            .init(owner: "micro-hablante-1", what: "Inventado", due: nil, quote: "esto nunca se dijo en la reunión", quoteStart: 3),
            .init(owner: "micro-hablante-1", what: "Sin cita", due: nil, quote: "", quoteStart: nil),
            .init(owner: "micro-hablante-1", what: "Corta", due: nil, quote: "sí", quoteStart: nil),
            // Spans two segments of the same channel.
            .init(owner: "micro-hablante-1", what: "Cruzada", due: "", quote: "«frase second»", quoteStart: nil)
        ])

        let draft = MeetingSummaryDraft.make(from: parsed, meeting: meeting, generatedBy: generator, at: .init(timeIntervalSince1970: 5))

        XCTAssertEqual(draft.commitments.map(\.what), ["Revisar", "Cruzada"])
        XCTAssertEqual(draft.discardedCommitmentCount, 3)
        // Timeline start of the segment where the quote begins (offset 0.25 + 1.25).
        XCTAssertEqual(draft.commitments[0].quoteStartTime, 1.5)
        XCTAssertEqual(draft.commitments[1].quote, "frase second")
    }

    func testQuoteMustBeLiteralBeyondWhitespaceAndCase() {
        let index = TranscriptQuoteIndex(meeting: readyMeeting())
        XCTAssertTrue(index.contains("primera FRASE"))
        XCTAssertFalse(index.contains("primera frase!"))
        XCTAssertFalse(index.contains("Primera frase corregida"))
    }

    // MARK: Fingerprints and approval

    /// Values computed with the code at dbb4cf7 (before summaries existed)
    /// for `summaryFingerprintFixture()` and `reviewFixture()`.
    private let baselineReviewable = "48f0fb261c025561370124d15e2ebb698aef04a820167939962ea7252fc9cef1"
    private let baselinePayload = "a5a5e0cbf090a74000aea6b24db222016537d65fa4fd0fb53bbce817cf463535"
    private let baselineFixtureReviewable = "e235dd9f1cb6450b4fe4bd43a58d5e5097daf09d3369c509dc214660bd78625f"
    private let baselineFixturePayload = "e42a22b8c5084a8984824890b44cb79695e24071aab0f151848c58895e3cf311"

    func testMeetingWithoutSummaryKeepsTheFingerprintsItHadBefore() {
        let meeting = summaryFingerprintFixture()
        XCTAssertNil(meeting.summaryDraft)
        XCTAssertEqual(meeting.reviewableContentFingerprint, baselineReviewable)
        XCTAssertEqual(meeting.publishablePayloadFingerprint, baselinePayload)
        XCTAssertEqual(reviewFixture().reviewableContentFingerprint, baselineFixtureReviewable)
        XCTAssertEqual(reviewFixture().publishablePayloadFingerprint, baselineFixturePayload)
    }

    func testApprovalSavedBeforeSummariesStillHolds() {
        var meeting = summaryFingerprintFixture()
        meeting.approval = MeetingApproval(
            approvedAt: Date(timeIntervalSince1970: 300),
            contentFingerprint: baselineReviewable,
            payloadFingerprint: baselinePayload
        )
        XCTAssertTrue(meeting.isApproved)
    }

    func testSummaryContributesToTheFingerprintsOnlyWhenPresent() {
        let plain = summaryFingerprintFixture()
        var summarized = plain
        summarized.summaryDraft = draft()
        XCTAssertNotEqual(summarized.reviewableContentFingerprint, plain.reviewableContentFingerprint)
        XCTAssertNotEqual(summarized.publishablePayloadFingerprint, plain.publishablePayloadFingerprint)
    }

    func testEditingTheSummaryAfterApprovalNeedsAnotherApproval() throws {
        var minutesEdited = summarizedMeeting()
        try minutesEdited.approve(at: Date(timeIntervalSince1970: 1_000))
        XCTAssertTrue(minutesEdited.isApproved)
        var coreEdited = minutesEdited
        var commitmentRemoved = minutesEdited

        try minutesEdited.editSummary(minutes: "## Acta\n- Corregida", coreSummary: minutesEdited.summaryDraft!.coreSummary)
        guard case .changedAfterApproval = minutesEdited.approvalState else { return XCTFail("minutes") }
        XCTAssertEqual(minutesEdited.summaryDraft?.editedByOwner, true)

        try coreEdited.editSummary(minutes: coreEdited.summaryDraft!.minutes, coreSummary: "Otro resumen.")
        guard case .changedAfterApproval = coreEdited.approvalState else { return XCTFail("core summary") }

        commitmentRemoved.removeSummaryCommitment(id: commitmentRemoved.summaryDraft!.commitments[0].id)
        guard case .changedAfterApproval = commitmentRemoved.approvalState else { return XCTFail("commitment") }

        // Approving again signs the edited summary.
        try minutesEdited.approve(at: Date(timeIntervalSince1970: 2_000))
        XCTAssertTrue(minutesEdited.isApproved)
    }

    func testApprovalRefusesASummaryThatCannotBeSigned() {
        var empty = summarizedMeeting()
        empty.summaryDraft?.coreSummary = ""
        XCTAssertThrowsError(try empty.approve()) {
            XCTAssertEqual($0 as? MeetingApprovalError, .summaryNotSignable(.coreSummary(.empty)))
        }
        XCTAssertNil(empty.approval)

        var unquoted = summarizedMeeting()
        let stray = MeetingSummaryCommitment(owner: "x", what: "y", due: nil, quote: "nunca dicho en la reunión", quoteStartTime: nil)
        unquoted.summaryDraft?.commitments.append(stray)
        XCTAssertThrowsError(try unquoted.approve()) {
            XCTAssertEqual($0 as? MeetingApprovalError, .summaryNotSignable(.quoteNotInTranscript(commitmentID: stray.id)))
        }
    }

    // MARK: D2

    func testOldApprovalDecodesWithRecordingNotifiedNil() throws {
        let json = """
        {"approvedAt": 0, "contentFingerprint": "abc", "payloadFingerprint": "def", "coreDelivery": "pending"}
        """
        let approval = try JSONDecoder().decode(MeetingApproval.self, from: Data(json.utf8))
        XCTAssertNil(approval.recordingNotified)
        XCTAssertEqual(approval.contentFingerprint, "abc")
    }

    func testApprovalStoresRecordingNotified() throws {
        var meeting = readyMeeting()
        let approval = try meeting.approve(recordingNotified: true)
        XCTAssertEqual(approval.recordingNotified, true)
        let decoded = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        XCTAssertEqual(decoded.approval?.recordingNotified, true)
        XCTAssertTrue(decoded.isApproved)
    }

    func testSummaryDraftRoundTripsAndOldPayloadsDecodeWithoutIt() throws {
        let meeting = summarizedMeeting()
        let decoded = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        XCTAssertEqual(decoded.summaryDraft, meeting.summaryDraft)

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(readyMeeting())) as? [String: Any]
        )
        XCTAssertNil(object["summaryDraft"])
        object.removeValue(forKey: "summaryDraft")
        let old = try JSONDecoder().decode(Meeting.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.summaryDraft)
    }

    // MARK: Prompt transcript

    func testTranscriptLabelsChannelsAndSpeakersWithoutNamingTheOwner() {
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "m.m4a", meetingTimelineOffset: 0)
        let call = AudioRecordingReference(
            meetingID: meetingID, relativePath: "s.m4a", channel: .systemAudio, meetingTimelineOffset: 60
        )
        let meeting = Meeting(
            id: meetingID, title: "Sala",
            audioRecordings: [microphone, call],
            transcriptSegments: [
                TranscriptSegment(meetingID: meetingID, startTime: 5, endTime: 6, text: "Hola a todos", sourceRecordingID: microphone.id),
                TranscriptSegment(meetingID: meetingID, startTime: 10, endTime: 12, text: "Te escucho", sourceRecordingID: call.id),
                TranscriptSegment(meetingID: meetingID, startTime: 3605, endTime: 3606, text: "Cerramos", sourceRecordingID: microphone.id)
            ],
            diarizationTurns: [
                DiarizationTurn(meetingID: meetingID, startTime: 4, endTime: 7, sourceRecordingID: microphone.id, temporarySpeakerID: "speaker-2"),
                DiarizationTurn(meetingID: meetingID, startTime: 9, endTime: 13, sourceRecordingID: call.id, temporarySpeakerID: "speaker-1")
            ],
            status: .completed
        )

        let transcript = MeetingSummaryTranscriptBuilder.transcript(for: meeting)

        XCTAssertEqual(transcript, """
        [00:05] micro-hablante-2: Hola a todos
        [01:10] llamada-hablante-1: Te escucho
        [60:05] micro: Cerramos
        """)
    }

    // MARK: Ollama provider (no network)

    func testNonLoopbackHostsAreRefused() {
        for address in ["http://192.168.1.20:11434", "http://example.com:11434", "https://127.0.0.1:11434",
                        "http://127.0.0.1.example.com", "http://10.0.0.1"] {
            XCTAssertThrowsError(try OllamaSummaryProvider(baseURL: URL(string: address)!), address) {
                guard case .nonLoopbackHost = $0 as? LocalSummaryError else { return XCTFail("\(address): \($0)") }
            }
        }
        for address in ["http://127.0.0.1:11434", "http://localhost:11434", "http://[::1]:11434"] {
            XCTAssertNoThrow(try OllamaSummaryProvider(baseURL: URL(string: address)!), address)
        }
        let defaults = UserDefaults(suiteName: "TwinVaultSummaryTests-\(UUID().uuidString)")!
        defaults.set("http://192.168.1.20:11434", forKey: OllamaSummaryProvider.baseURLDefaultsKey)
        XCTAssertNil(OllamaSummaryProvider.fromUserDefaults(defaults))
        defaults.removeObject(forKey: OllamaSummaryProvider.baseURLDefaultsKey)
        defaults.set("gemma4:27b", forKey: OllamaSummaryProvider.modelDefaultsKey)
        XCTAssertEqual(OllamaSummaryProvider.fromUserDefaults(defaults)?.model, "gemma4:27b")
        XCTAssertEqual(
            OllamaSummaryProvider.fromUserDefaults(UserDefaults(suiteName: "TwinVaultSummaryTests-\(UUID().uuidString)")!)?.model,
            "qwen3.6:35b-a3b"
        )
    }

    func testOllamaRequestIsLocalNonStreamingAndDeterministic() async throws {
        let captured = RequestBox()
        let provider = try OllamaSummaryProvider(transport: { request in
            captured.set(request)
            let body = #"{"model":"qwen3.6:35b-a3b","message":{"role":"assistant","content":"{\"minutes\":\"- a\",\"coreSummary\":\"b\",\"commitments\":[]}"}}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let result = try await provider.generateSummary(MeetingSummaryRequest(
            title: "T", date: Date(timeIntervalSince1970: 0), attendeeNames: [],
            transcript: String(repeating: "[00:01] micro: palabra\n", count: 3_000)
        ))

        let request = try XCTUnwrap(captured.get())
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:11434/api/chat")
        XCTAssertEqual(request.httpMethod, "POST")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["stream"] as? Bool, false)
        XCTAssertEqual(body["think"] as? Bool, false)
        XCTAssertEqual(body["model"] as? String, "qwen3.6:35b-a3b")
        XCTAssertNotNil(body["format"] as? [String: Any])
        let options = try XCTUnwrap(body["options"] as? [String: Any])
        XCTAssertEqual(options["temperature"] as? Double, 0.2)
        let context = try XCTUnwrap(options["num_ctx"] as? Int)
        XCTAssertGreaterThan(context, 75_000 / 3)
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertTrue(messages.last?["content"]?.contains("Nunca inventes") == true)
        XCTAssertEqual(result.rawResponse, #"{"minutes":"- a","coreSummary":"b","commitments":[]}"#)
        XCTAssertEqual(result.generatedBy.model, "qwen3.6:35b-a3b")
        XCTAssertEqual(result.generatedBy.provider, "ollama")
    }

    func testTimeoutAndConnectionFailuresHaveSpanishMessages() async throws {
        let request = MeetingSummaryRequest(title: "T", date: .now, attendeeNames: [], transcript: "[00:01] micro: hola")
        let slow = try OllamaSummaryProvider(timeout: 300, transport: { _ in throw URLError(.timedOut) })
        do {
            _ = try await slow.generateSummary(request)
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertEqual(error as? LocalSummaryError, .timedOut(seconds: 300))
            XCTAssertTrue(error.localizedDescription.contains("no respondió en 5 minutos"), error.localizedDescription)
        }
        let down = try OllamaSummaryProvider(transport: { _ in throw URLError(.cannotConnectToHost) })
        do {
            _ = try await down.generateSummary(request)
            XCTFail("Expected a connection error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Ollama"), error.localizedDescription)
        }
    }

    // MARK: AppModel

    @MainActor
    func testProviderFailureLeavesTheMeetingReadyForReviewWithAWarning() async throws {
        let (model, repository, meetingID, directory) = try await automaticMeeting(
            summary: FakeSummaryProvider(outcome: .failure(LocalSummaryError.unreachable("http://127.0.0.1:11434")))
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        await model.runAutomaticProcessing(meetingID: meetingID)

        let storedOptional = await repository.meeting(id: meetingID)
        let stored = try XCTUnwrap(storedOptional)
        guard case let .readyForReview(warnings) = stored.processingState else {
            return XCTFail("Unexpected state \(String(describing: stored.processingState))")
        }
        XCTAssertEqual(warnings.map(\.kind), [.summaryUnavailable])
        XCTAssertTrue(warnings[0].message.contains("Generar resumen"))
        XCTAssertNil(stored.summaryDraft)
        XCTAssertFalse(stored.transcriptSegments.isEmpty)
        XCTAssertNil(model.activeWork(for: meetingID))
        XCTAssertTrue(model.canApproveMeeting(meetingID))
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testAutomaticSummaryIsSavedAndAManualRetryClearsTheWarning() async throws {
        let fake = FakeSummaryProvider(outcome: .failure(LocalSummaryError.timedOut(seconds: 600)))
        let (model, repository, meetingID, directory) = try await automaticMeeting(summary: fake)
        defer { try? FileManager.default.removeItem(at: directory) }
        await model.runAutomaticProcessing(meetingID: meetingID)

        await fake.set(.success("""
        {"minutes": "## Acta\\n- Punto", "coreSummary": "Resumen corto.",
         "commitments": [{"owner": "micro", "what": "Seguir", "due": "", "quote": "Text from mic.m4a", "quoteStart": "00:01"},
                         {"owner": "micro", "what": "Inventado", "due": "", "quote": "nada de esto", "quoteStart": "00:02"}]}
        """))
        let saved = await model.generateSummary(meetingID: meetingID, automatic: false)
        XCTAssertTrue(saved)

        let storedOptional = await repository.meeting(id: meetingID)
        let stored = try XCTUnwrap(storedOptional)
        XCTAssertEqual(stored.processingState, .readyForReview(warnings: []))
        let draft = try XCTUnwrap(stored.summaryDraft)
        XCTAssertEqual(draft.coreSummary, "Resumen corto.")
        XCTAssertEqual(draft.commitments.map(\.what), ["Seguir"])
        XCTAssertEqual(draft.discardedCommitmentCount, 1)
        XCTAssertEqual(draft.generatedBy.model, "fake-model")
        let requests = await fake.requests()
        XCTAssertTrue(requests.last?.transcript.contains("] micro: Text from mic.m4a") == true)

        let approved = await model.approveMeeting(meetingID: meetingID, recordingNotified: true)
        XCTAssertTrue(approved)
        XCTAssertEqual(model.meetings.first { $0.id == meetingID }?.approval?.recordingNotified, true)
        let edited = await model.updateSummary(meetingID: meetingID, minutes: "- Cambiado", coreSummary: "Resumen corto.")
        XCTAssertTrue(edited)
        guard case .changedAfterApproval = model.meetings.first(where: { $0.id == meetingID })?.approvalState else {
            return XCTFail("Editing the signed summary must need another approval")
        }
    }

    @MainActor
    func testWithoutProviderTheChainIsUnchanged() async throws {
        let (model, repository, meetingID, directory) = try await automaticMeeting(summary: nil)
        defer { try? FileManager.default.removeItem(at: directory) }
        await model.runAutomaticProcessing(meetingID: meetingID)
        let storedOptional = await repository.meeting(id: meetingID)
        let stored = try XCTUnwrap(storedOptional)
        XCTAssertEqual(stored.processingState, .readyForReview(warnings: []))
        XCTAssertNil(stored.summaryDraft)
    }

    // MARK: Helpers

    private func readyMeeting() -> Meeting {
        var meeting = reviewFixture()
        meeting.processingState = .readyForReview(warnings: [])
        return meeting
    }

    private func draft() -> MeetingSummaryDraft {
        MeetingSummaryDraft(
            minutes: "## Acta\n- Primera frase revisada",
            coreSummary: "Se revisó la primera frase.",
            commitments: [MeetingSummaryCommitment(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000301")!,
                owner: "micro-hablante-1", what: "Revisar", due: nil, quote: "Primera frase", quoteStartTime: 1.5
            )],
            generatedBy: generator,
            generatedAt: Date(timeIntervalSince1970: 50)
        )
    }

    private func summarizedMeeting() -> Meeting {
        var meeting = readyMeeting()
        meeting.summaryDraft = draft()
        return meeting
    }

    @MainActor
    private func automaticMeeting(
        summary: FakeSummaryProvider?
    ) async throws -> (AppModel, SummaryTestRepository, UUID, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "TwinVaultSummaryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let repository = SummaryTestRepository()
        let meetingID = UUID()
        let microphone = AudioRecordingReference(meetingID: meetingID, relativePath: "mic.m4a", meetingTimelineOffset: 0)
        try Data([0]).write(to: directory.appending(path: microphone.relativePath))
        await repository.save(Meeting(
            id: meetingID, title: "Reunión sintética", audioRecordings: [microphone],
            processingState: .queued, status: .completed
        ))
        let model = AppModel(
            repository: repository,
            audio: SummaryTestMicrophone(),
            systemAudio: SummaryTestSystemAudio(),
            playback: SummaryTestPlayback(),
            speechToText: SummaryTestSpeechProvider(),
            audioDirectory: directory,
            speechTurnDetector: SummaryTestDetector(),
            channelAlignmentAnalyzer: SummaryTestNoAlignment(),
            acousticLeakageAnalyzer: SummaryTestNoLeakage()
        )
        model.summaryProvider = summary
        await model.load()
        return (model, repository, meetingID, directory)
    }
}

// MARK: - Fakes

private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?
    func set(_ value: URLRequest) { lock.withLock { request = value } }
    func get() -> URLRequest? { lock.withLock { request } }
}

actor FakeSummaryProvider: LocalSummaryProvider {
    enum Outcome: Sendable {
        case success(String)
        case failure(any Error & Sendable)
    }

    nonisolated let displayName = "fake-model (prueba)"
    private var outcome: Outcome
    private var received: [MeetingSummaryRequest] = []

    init(outcome: Outcome) { self.outcome = outcome }

    func set(_ outcome: Outcome) { self.outcome = outcome }
    func requests() -> [MeetingSummaryRequest] { received }

    func generateSummary(_ request: MeetingSummaryRequest) async throws -> MeetingSummaryProviderResult {
        received.append(request)
        switch outcome {
        case let .success(raw):
            return MeetingSummaryProviderResult(
                rawResponse: raw,
                generatedBy: MeetingSummaryGenerator(provider: "fake", model: "fake-model", version: "test-1")
            )
        case let .failure(error):
            throw error
        }
    }
}

private actor SummaryTestRepository: MeetingRepository {
    private var stored: [Meeting] = []
    private var storedPersons: [Person] = []

    func meetings() -> [Meeting] { stored }
    func meeting(id: UUID) -> Meeting? { stored.first { $0.id == id } }
    func save(_ meeting: Meeting) {
        stored.removeAll { $0.id == meeting.id }
        stored.append(meeting)
    }
    func delete(id: UUID) { stored.removeAll { $0.id == id } }
    func persons() async -> [Person] { storedPersons }
    func person(id: UUID) async -> Person? { storedPersons.first { $0.id == id } }
    func save(_ person: Person) async {
        storedPersons.removeAll { $0.id == person.id }
        storedPersons.append(person)
    }
    func save(_ person: Person, and meeting: Meeting) async {
        await save(person)
        save(meeting)
    }
}

private actor SummaryTestSpeechProvider: SpeechToTextProvider {
    nonisolated let identifier = "test.summary.speech"

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        let recording = try XCTUnwrap(request.recordings.first)
        return TranscriptionOutput(segments: [TranscriptSegment(
            meetingID: request.meetingID, startTime: 1, endTime: 2,
            text: "Text from \(recording.relativePath)",
            sourceRecordingID: recording.id, providerIdentifier: identifier,
            localeIdentifier: request.localeIdentifiers.first
        )])
    }
}

private struct SummaryTestDetector: SpeechTurnDetecting {
    func detectTurns(in audioFileURL: URL) throws -> [SpeechTurn] { [SpeechTurn(startTime: 0, endTime: 1)] }
}

private struct SummaryTestNoAlignment: AudioChannelAlignmentAnalyzing {
    func analyze(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference
    ) async throws -> ChannelAlignmentEstimate? { nil }
}

private struct SummaryTestNoLeakage: AcousticPlaybackLeakageAnalyzing {
    func similarities(
        microphone: AudioRecordingReference,
        systemAudio: AudioRecordingReference,
        microphoneSegments: [TranscriptSegment],
        alignment: ChannelAlignmentEstimate
    ) async throws -> [UUID: Double] { [:] }
}

@MainActor
private final class SummaryTestMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { .granted }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "microphone.m4a", meetingTimelineOffset: 0)
    }
    func stop() { isRecording = false }
}

@MainActor
private final class SummaryTestSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio)
    }
    func stopSystemAudioCapture() async throws { isCapturing = false }
}

@MainActor
private final class SummaryTestPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}

/// `reviewFixture()` plus notes, attendee e-mails, a confirmed participant,
/// a planned attendee and a processing warning, all with fixed ids and
/// dates, so its fingerprints can be compared with values computed before
/// summaries existed.
func summaryFingerprintFixture() -> Meeting {
    var meeting = reviewFixture()
    let personID = UUID(uuidString: "00000000-0000-0000-0000-000000000201")!
    meeting.notes = [MeetingNote(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000202")!,
        meetingID: meeting.id, text: "Nota fija",
        createdAt: Date(timeIntervalSince1970: 200), updatedAt: Date(timeIntervalSince1970: 201)
    )]
    meeting.attendeeEmails = ["Laura@Example.com", "pere@example.com"]
    meeting.plannedAttendeePersonIDs = [personID]
    meeting.participants = [MeetingParticipant(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000203")!,
        meetingID: meeting.id, personID: personID, confirmedAt: Date(timeIntervalSince1970: 202)
    )]
    meeting.processingState = .readyForReview(warnings: [
        MeetingProcessingWarning(kind: .channelSkippedSilent, stage: .transcribingSystemAudio, message: "Sin voz")
    ])
    return meeting
}

// MARK: - Local model transport (Codex P1: no redirect, numeric loopback)

/// The provider's real URLSession with a `URLProtocol` stub instead of the
/// network: the local address answers 307 to an external host, which would
/// answer 200. Nothing reaches the network.
final class OllamaLoopbackTransportTests: XCTestCase {
    private let request = MeetingSummaryRequest(
        title: "T", date: Date(timeIntervalSince1970: 0), attendeeNames: [], transcript: "[00:01] micro: secreto"
    )

    override func setUp() {
        RedirectingStubProtocol.reset()
    }

    private func stubbedConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectingStubProtocol.self]
        return configuration
    }

    func testARedirectToAnExternalHostIsNeverFollowed() async throws {
        for status in [307, 308] {
            RedirectingStubProtocol.reset(status: status)
            let provider = try OllamaSummaryProvider(sessionConfiguration: stubbedConfiguration())
            do {
                _ = try await provider.generateSummary(request)
                XCTFail("A redirect must fail (\(status))")
            } catch {
                XCTAssertEqual(error as? LocalSummaryError, .redirectRefused(status))
                XCTAssertTrue(error.localizedDescription.contains("no ha salido de este Mac"), error.localizedDescription)
            }
            let hosts = RedirectingStubProtocol.requestedHosts()
            XCTAssertEqual(hosts, ["127.0.0.1"], "no second request to the external host (\(status))")
            XCTAssertFalse(hosts.contains("summaries.example.com"))
        }
    }

    func testTheSessionHasNoProxyCookiesOrCache() {
        let configuration = LoopbackURLSession.configuration()
        XCTAssertEqual(configuration.connectionProxyDictionary?.count, 0)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never)
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
    }

    func testLocalhostIsRewrittenToTheNumericLoopback() async throws {
        let provider = try OllamaSummaryProvider(
            baseURL: URL(string: "http://localhost:11434")!, sessionConfiguration: stubbedConfiguration()
        )
        XCTAssertEqual(provider.baseURL.absoluteString, "http://127.0.0.1:11434")
        XCTAssertEqual(try provider.chatRequest(for: request).url?.absoluteString, "http://127.0.0.1:11434/api/chat")
        XCTAssertEqual(
            try OllamaSummaryProvider.numericLoopback(URL(string: "http://LOCALHOST:8080/x")!).absoluteString,
            "http://127.0.0.1:8080/x"
        )
        XCTAssertEqual(
            try OllamaSummaryProvider(baseURL: URL(string: "http://[::1]:11434")!).baseURL.absoluteString,
            "http://[::1]:11434"
        )
        // Through the real session: the only request goes to 127.0.0.1.
        RedirectingStubProtocol.reset(status: 200)
        let result = try await provider.generateSummary(request)
        XCTAssertEqual(result.rawResponse, "{}")
        XCTAssertEqual(RedirectingStubProtocol.requestedHosts(), ["127.0.0.1"])
    }

    func testNonLoopbackOrNonNumericHostsAreRejected() {
        for address in ["http://example.com:11434", "http://192.168.1.20:11434", "http://127.0.0.2:11434",
                        "http://127.1:11434", "http://localhost.example.com:11434", "http://0.0.0.0:11434",
                        "http://user@127.0.0.1:11434", "https://localhost:11434"] {
            XCTAssertThrowsError(try OllamaSummaryProvider(baseURL: URL(string: address)!), address) {
                guard case .nonLoopbackHost = $0 as? LocalSummaryError else { return XCTFail("\(address): \($0)") }
            }
            XCTAssertThrowsError(try OllamaSummaryProvider.numericLoopback(URL(string: address)!), address)
        }
        XCTAssertEqual(RedirectingStubProtocol.requestedHosts(), [], "nothing was sent")
    }
}

/// Answers `127.0.0.1` with the configured status (a 3xx points to an
/// external host) and anything else with a valid Ollama answer. Records
/// every host asked for.
private final class RedirectingStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hosts: [String] = []
    nonisolated(unsafe) private static var status = 307

    static func reset(status: Int = 307) {
        lock.withLock {
            hosts = []
            self.status = status
        }
    }

    static func requestedHosts() -> [String] { lock.withLock { hosts } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let host = url.host(percentEncoded: false) ?? ""
        let status = Self.lock.withLock {
            Self.hosts.append(host)
            return Self.status
        }
        let ollama = Data(#"{"model":"m","message":{"role":"assistant","content":"{}"}}"#.utf8)
        if host == "127.0.0.1", (300..<400).contains(status) {
            let external = URL(string: "http://summaries.example.com/api/chat")!
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": external.absoluteString]
            )!
            var redirected = request
            redirected.url = external
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: ollama)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
