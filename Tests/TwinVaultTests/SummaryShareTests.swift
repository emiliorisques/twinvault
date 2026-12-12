import Foundation
import XCTest
@testable import TwinVault

/// «Compartir resumen» (11 Dec): a Mail draft with the approved summary. All
/// data is synthetic; no model, network, Mail or vault is used.
final class SummaryShareTests: XCTestCase {
    private let generator = MeetingSummaryGenerator(provider: "fake", model: "fake-model", version: "test-1")
    private let madrid = TimeZone(identifier: "Europe/Madrid")!

    // MARK: Eligibility

    func testWithoutSummaryTheButtonIsDisabled() {
        let meeting = shareMeeting(summary: nil)
        XCTAssertEqual(SummaryShareComposer.eligibility(for: meeting), .noSummary)
        XCTAssertFalse(SummaryShareComposer.eligibility(for: meeting).isAvailable)

        var empty = shareMeeting()
        empty.summaryDraft = MeetingSummaryDraft(
            minutes: "  ", coreSummary: "", commitments: [], generatedBy: generator, generatedAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertEqual(SummaryShareComposer.eligibility(for: empty), .noSummary)
    }

    func testNotApprovedIsDisabledWithAnExplanation() {
        let meeting = shareMeeting()
        let eligibility = SummaryShareComposer.eligibility(for: meeting)
        XCTAssertEqual(eligibility, .notApproved)
        XCTAssertFalse(eligibility.isAvailable)
        XCTAssertTrue(eligibility.help.contains("dala por buena"), eligibility.help)
    }

    func testApprovedIsEnabledAndAnEditAfterApprovalNeedsAnotherApproval() throws {
        var meeting = try approvedMeeting()
        XCTAssertEqual(SummaryShareComposer.eligibility(for: meeting), .available)

        try meeting.editSummary(minutes: "## Acta\n- Cambiada", coreSummary: meeting.summaryDraft!.coreSummary)
        XCTAssertEqual(SummaryShareComposer.eligibility(for: meeting), .changedAfterApproval)
        XCTAssertTrue(SummaryShareComposer.eligibility(for: meeting).help.contains("Vuelve a darla por buena"))

        // Approving again shares the edited summary.
        try meeting.approve(at: Date(timeIntervalSince1970: 3_000))
        XCTAssertEqual(SummaryShareComposer.eligibility(for: meeting), .available)
        guard case let .direct(content, _) = SummaryShareComposer.plan(for: meeting) else { return XCTFail("plan") }
        XCTAssertEqual(content.minutes, "## Acta\n- Cambiada")
    }

    // MARK: Recipients

    func testRecipientsAreNormalisedDeduplicatedAndExcludeTheOwner() {
        var meeting = shareMeeting()
        meeting.attendeeEmails = [
            "Laura@Example.com", " laura@example.com ", "mailto:Pere@Cliente-B.es", "no es un correo",
            "Owner@TheMotherTrees.com", "dani@themothertrees.com"
        ]
        XCTAssertEqual(
            SummaryShareComposer.recipients(for: meeting, ownerAddresses: ["owner@themothertrees.com"]),
            ["laura@example.com", "pere@cliente-b.es", "dani@themothertrees.com"]
        )
        // Owner unknown: every attendee is included.
        XCTAssertEqual(
            SummaryShareComposer.recipients(for: meeting),
            ["laura@example.com", "pere@cliente-b.es", "owner@themothertrees.com", "dani@themothertrees.com"]
        )
        XCTAssertEqual(SummaryShareComposer.recipients(for: shareMeeting()), [])
    }

    // MARK: Body

    func testBodyHasSummaryMinutesAndCommitmentsButNoQuotesOrTimestamps() {
        var meeting = shareMeeting()
        meeting.attendeeEmails = ["laura@example.com"]
        let content = SharedSummaryContent(draft: meeting.summaryDraft!)
        let draft = SummaryShareComposer.draft(meeting: meeting, content: content, language: .spanish, timeZone: madrid)

        XCTAssertEqual(draft.recipients, ["laura@example.com"])
        XCTAssertEqual(draft.subject, "Resumen: Revisión del lanzamiento (11 de diciembre de 2026)")
        let body = draft.body
        XCTAssertTrue(body.hasPrefix("Revisión del lanzamiento\n11 de diciembre de 2026\n\nResumen\n"), body)
        XCTAssertTrue(body.contains("Se acordó lanzar el producto en enero."), body)
        XCTAssertTrue(body.contains("Acta\nDecisiones\n• Se lanza en **enero**".replacingOccurrences(of: "**", with: "")), body)
        XCTAssertTrue(body.contains("  ◦ Con la demo para clientes"), body)
        XCTAssertTrue(body.contains("Más información en la web (https://example.com/plan)"), body)
        XCTAssertTrue(body.contains("Compromisos\n• Laura: Preparar la demostración (plazo: viernes)\n• micro-hablante-1: Revisar el plan"), body)
        // No Markdown marks, quotes, quote times or review notes.
        XCTAssertFalse(body.contains("##"), body)
        XCTAssertFalse(body.contains("**"), body)
        XCTAssertFalse(body.contains("yo preparo la demostración"), body)
        XCTAssertFalse(body.contains("«"), body)
        XCTAssertNil(body.range(of: #"\[\d{2}:\d{2}\]"#, options: .regularExpression), body)
        XCTAssertFalse(body.contains("Nota de revisión"), body)
        XCTAssertFalse(body.contains("Primera frase del cliente"), body)
    }

    func testEnglishLabelsAndEmptySectionsAreLeftOut() {
        let content = SharedSummaryContent(coreSummary: "We agreed to launch in January.", minutes: "", commitments: [])
        let body = SummaryShareComposer.body(
            title: "Launch review", date: Date(timeIntervalSince1970: 1_796_979_600), content: content,
            language: .english, timeZone: madrid
        )
        XCTAssertTrue(body.hasPrefix("Launch review\n"), body)
        XCTAssertTrue(body.contains("Summary\nWe agreed to launch in January."), body)
        XCTAssertFalse(body.contains("Minutes"), body)
        XCTAssertFalse(body.contains("Commitments"), body)
    }

    func testMailtoFallbackIsBuiltLocallyAndKeepsTheText() throws {
        let draft = MailDraft(recipients: ["a@example.com", "b@example.com"], subject: "Resumen: Q&A + plan", body: "Línea 1\nLínea 2 & más")
        let url = try XCTUnwrap(SummaryShareComposer.mailtoURL(for: draft))
        XCTAssertEqual(url.scheme, "mailto")
        XCTAssertNil(url.host)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "a@example.com,b@example.com")
        XCTAssertEqual(components.queryItems?.first { $0.name == "subject" }?.value, "Resumen: Q&A + plan")
        XCTAssertEqual(components.queryItems?.first { $0.name == "body" }?.value, "Línea 1\nLínea 2 & más")
    }

    // MARK: Language

    func testMeetingLanguageEnglishSpanishAndMixed() {
        XCTAssertEqual(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [
            ("We agreed to launch the product in January", "en-US"),
            ("Laura will prepare the demo for Friday", "en-GB")
        ])), .english)
        XCTAssertEqual(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [
            ("Acordamos lanzar el producto en enero", "es-ES"),
            ("Laura prepara la demo para el viernes", "es-ES")
        ])), .spanish)
        // About half English: Spanish.
        XCTAssertEqual(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [
            ("Acordamos lanzar el producto en enero", "es-ES"),
            ("Laura will prepare the demo for Friday", "en-US")
        ])), .spanish)
        // Over 70 % English by text: English. Catalan counts as not English.
        XCTAssertEqual(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [
            ("Sí", "ca-ES"),
            ("We agreed to launch the product in January", "en-US"),
            ("Laura will prepare the demo for Friday", "en-US"),
            ("Vale", "es-ES")
        ])), .english)
        XCTAssertEqual(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [
            ("Acordamos lanzar el producto en enero", "es-ES"),
            ("Bon dia a tothom", "ca-ES"),
            ("Okay, sounds good to me", "en-US")
        ])), .spanish)
    }

    func testSegmentsWithoutLocaleAreRecognisedLocallyAndNoTranscriptGivesNil() {
        XCTAssertEqual(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [
            ("We agreed to launch the product in January and the team will prepare the demo for our customers.", nil)
        ])), .english)
        XCTAssertEqual(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [
            ("Acordamos lanzar el producto en enero y el equipo preparará la demostración para los clientes.", nil)
        ])), .spanish)
        XCTAssertNil(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [])))
        XCTAssertEqual(SummaryShareComposer.languageCode(of: "en_GB"), "en")
        XCTAssertEqual(SummaryShareComposer.languageCode(of: "ES-es"), "es")
        XCTAssertNil(SummaryShareComposer.languageCode(of: " "))
    }

    func testUnlabelledSegmentsCountTogetherWithLabelledOnes() {
        // A short English phrase with a locale does not outweigh a long
        // Spanish passage without one.
        XCTAssertEqual(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [
            ("Okay, thanks", "en-US"),
            ("Acordamos lanzar el producto en enero y el equipo preparará la demostración para los clientes la semana que viene.", nil)
        ])), .spanish)
        // And the other way round.
        XCTAssertEqual(SummaryShareComposer.meetingLanguage(of: shareMeeting(segments: [
            ("Vale, gracias", "es-ES"),
            ("We agreed to launch the product in January and the team will prepare the demo for our customers next week.", nil)
        ])), .english)
    }

    func testPlanUsesTheStoredSummaryWhenItIsAlreadyInTheMeetingLanguage() {
        let spanish = shareMeeting(segments: [("Acordamos lanzar el producto en enero", "es-ES")])
        guard case let .direct(_, language) = SummaryShareComposer.plan(for: spanish) else { return XCTFail("direct") }
        XCTAssertEqual(language, .spanish)

        // No transcript: the stored language.
        guard case .direct(_, .spanish) = SummaryShareComposer.plan(for: shareMeeting(segments: [])) else { return XCTFail("no transcript") }

        let english = shareMeeting(segments: [("We agreed to launch the product in January", "en-US")])
        guard case let .translate(source, target, stored) = SummaryShareComposer.plan(for: english) else { return XCTFail("translate") }
        XCTAssertEqual(target, .english)
        XCTAssertEqual(stored, .spanish)
        XCTAssertEqual(source, SharedSummaryContent(draft: english.summaryDraft!))

        var englishSummary = english
        englishSummary.summaryDraft = MeetingSummaryDraft(
            minutes: "## Decisions\n- The launch is in January", coreSummary: "We agreed to launch the product in January.",
            commitments: [], generatedBy: generator, generatedAt: Date(timeIntervalSince1970: 0)
        )
        guard case .direct(_, .english) = SummaryShareComposer.plan(for: englishSummary) else { return XCTFail("english summary") }
    }

    func testCachedTranslationIsUsedOnlyWhileTheSummaryIsTheSame() {
        var meeting = shareMeeting(segments: [("We agreed to launch the product in January", "en-US")])
        let source = SharedSummaryContent(draft: meeting.summaryDraft!)
        let translation = SharedSummaryTranslation(
            language: .english, sourceFingerprint: source.fingerprint, content: englishContent(),
            generatedBy: generator, translatedAt: Date(timeIntervalSince1970: 10)
        )
        meeting.sharedSummaryTranslation = translation
        XCTAssertEqual(SummaryShareComposer.plan(for: meeting), .cached(translation))

        meeting.summaryDraft?.coreSummary = "Otro resumen distinto para el lanzamiento."
        guard case .translate = SummaryShareComposer.plan(for: meeting) else { return XCTFail("stale cache") }
    }

    func testCachedTranslationIsNotPartOfTheApprovalAndRoundTrips() throws {
        var meeting = try approvedMeeting()
        let review = meeting.reviewableContentFingerprint
        let payload = meeting.publishablePayloadFingerprint
        meeting.sharedSummaryTranslation = SharedSummaryTranslation(
            language: .english, sourceFingerprint: "abc", content: englishContent(),
            generatedBy: generator, translatedAt: Date(timeIntervalSince1970: 10)
        )
        XCTAssertEqual(meeting.reviewableContentFingerprint, review)
        XCTAssertEqual(meeting.publishablePayloadFingerprint, payload)
        XCTAssertTrue(meeting.isApproved)

        let data = try JSONEncoder().encode(meeting)
        XCTAssertEqual(try JSONDecoder().decode(Meeting.self, from: data).sharedSummaryTranslation, meeting.sharedSummaryTranslation)

        meeting.sharedSummaryTranslation = nil
        let plain = try JSONEncoder().encode(meeting)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("sharedSummaryTranslation"))
        XCTAssertNil(try JSONDecoder().decode(Meeting.self, from: plain).sharedSummaryTranslation)
    }

    // MARK: Translation: commitment ids

    func testTranslationParserRebuildsOwnersAndOrderByID() throws {
        let source = SharedSummaryContent(draft: shareMeeting().summaryDraft!)
        XCTAssertEqual(source.commitments.map(\.id), ["c1", "c2"])
        // Reordered answer: fixed by id, owners from the original.
        let raw = """
        {"coreSummary": "We agreed to launch the product in January.", "minutes": "## Decisions\\n- Launch in January",
         "commitments": [{"id": "c2", "what": "Review the plan", "due": ""}, {"id": "c1", "what": "Prepare the demo", "due": "Friday"}]}
        """
        let parsed = try SummaryTranslationParser.parse(raw, source: source)
        XCTAssertEqual(parsed.coreSummary, "We agreed to launch the product in January.")
        XCTAssertEqual(parsed.commitments, [
            SharedSummaryContent.Commitment(id: "c1", owner: "Laura", what: "Prepare the demo", due: "Friday"),
            SharedSummaryContent.Commitment(id: "c2", owner: "micro-hablante-1", what: "Review the plan", due: nil)
        ])
        XCTAssertThrowsError(try SummaryTranslationParser.parse("no JSON", source: source)) {
            XCTAssertEqual($0 as? SummaryTranslationError, .noJSONObject)
        }
    }

    func testDuplicateMissingOrExtraIDsAreRejected() {
        let source = SharedSummaryContent(draft: shareMeeting().summaryDraft!)
        let answers = [
            #"[{"id": "c1", "what": "A"}, {"id": "c1", "what": "B"}]"#,
            #"[{"id": "c1", "what": "A"}]"#,
            #"[{"id": "c1", "what": "A"}, {"id": "c2", "what": "B"}, {"id": "c3", "what": "C"}]"#,
            #"[{"id": "c1", "what": "A"}, {"id": "c9", "what": "B"}]"#,
            #"[{"what": "A"}, {"what": "B"}]"#,
            #"[{"id": "c1", "what": "A"}, "c2"]"#
        ]
        for commitments in answers {
            let raw = #"{"coreSummary": "x", "minutes": "y", "commitments": "# + commitments + "}"
            XCTAssertThrowsError(try SummaryTranslationParser.parse(raw, source: source), commitments) {
                XCTAssertEqual($0 as? SummaryTranslationError, .commitmentIDsMismatch, commitments)
            }
        }
        let empty = #"{"coreSummary": "x", "minutes": "y", "commitments": [{"id": "c1", "what": ""}, {"id": "c2", "what": "B"}]}"#
        XCTAssertThrowsError(try SummaryTranslationParser.parse(empty, source: source)) {
            XCTAssertEqual($0 as? SummaryTranslationError, .incomplete)
        }
    }

    func testDeadlinesWithoutLettersAreKeptVerbatim() throws {
        let source = SharedSummaryContent(coreSummary: "Hola.", minutes: "", commitments: [
            SharedSummaryContent.Commitment(id: "c1", owner: "Laura", what: "Enviar", due: "15/01/2027"),
            SharedSummaryContent.Commitment(id: "c2", owner: "Pere", what: "Llamar", due: "el viernes")
        ])
        let raw = #"{"coreSummary": "Hello.", "minutes": "", "commitments": [{"id": "c1", "what": "Send", "due": "01/15/2027"}, {"id": "c2", "what": "Call", "due": "on Friday"}]}"#
        let parsed = try SummaryTranslationParser.parse(raw, source: source)
        XCTAssertEqual(parsed.commitments.map(\.due), ["15/01/2027", "on Friday"])
        XCTAssertTrue(SummaryTranslationParser.keepsVerbatim("2027-01-15"))
        XCTAssertFalse(SummaryTranslationParser.keepsVerbatim("viernes 15"))
    }

    func testTranslationPromptCarriesTheIDsButNoQuotesOrTranscript() throws {
        let source = SharedSummaryContent(draft: shareMeeting().summaryDraft!)
        let prompt = SummaryTranslationPrompt.user(for: SummaryTranslationRequest(content: source, target: .english))
        XCTAssertTrue(prompt.contains(#""id":"c1""#), prompt)
        XCTAssertTrue(prompt.contains(#""id":"c2""#), prompt)
        XCTAssertTrue(prompt.contains("no un resumen nuevo"), prompt)
        XCTAssertFalse(prompt.contains("yo preparo la demostración"), prompt)
        XCTAssertFalse(prompt.contains("micro-hablante-1"), "owners are not sent to translate")
        XCTAssertFalse(prompt.contains("Primera frase del cliente"), prompt)
    }

    // MARK: Translation: only through the guarded local chat

    func testTranslationWithALocalModelGoesThroughTheGuard() async throws {
        let fake = ShareFakeOllama(model: "qwen3.6:35b-a3b")
        let provider = try OllamaSummaryProvider(
            baseURL: URL(string: "http://localhost:11434")!, transport: fake.transport, modelGuard: ShareFakeInspector.strictGuard()
        )
        let translator: any LocalSummaryTranslator = provider
        let source = SharedSummaryContent(draft: shareMeeting().summaryDraft!)
        let result = try await translator.translateSummary(SummaryTranslationRequest(content: source, target: .english))

        XCTAssertEqual(fake.paths(), ["POST /api/show", "GET /api/tags", "POST /api/chat"])
        XCTAssertEqual(fake.allPaths(), ["POST /api/me", "POST /api/show", "GET /api/tags", "POST /api/chat"])
        XCTAssertEqual(Set(fake.hosts()), ["127.0.0.1"])
        let chat = try XCTUnwrap(fake.bodies().last ?? nil)
        XCTAssertEqual(chat["model"] as? String, "qwen3.6:35b-a3b")
        XCTAssertEqual(chat["stream"] as? Bool, false)
        let messages = try XCTUnwrap(chat["messages"] as? [[String: String]])
        let prompt = try XCTUnwrap(messages.last?["content"])
        XCTAssertTrue(prompt.contains("Traduce al inglés"), prompt)
        XCTAssertTrue(prompt.contains("Se acordó lanzar el producto en enero."), prompt)
        XCTAssertFalse(prompt.contains("yo preparo la demostración"), "quotes are never sent")
        XCTAssertEqual(result.generatedBy.version, SummaryTranslationPrompt.version)
        XCTAssertEqual(result.generatedBy.model, "qwen3.6:35b-a3b")
        XCTAssertEqual(result.rawResponse, ShareFakeOllama.translation)
    }

    func testTranslationWithACloudModelOrRemoteAliasIsRefusedBeforeAnyChat() async throws {
        let source = SharedSummaryContent(draft: shareMeeting().summaryDraft!)
        let request = SummaryTranslationRequest(content: source, target: .english)

        let cloud = ShareFakeOllama(model: "gpt-oss:120b-cloud")
        do {
            _ = try await OllamaSummaryProvider(model: "gpt-oss:120b-cloud", transport: cloud.transport, modelGuard: ShareFakeInspector.strictGuard())
                .translateSummary(request)
            XCTFail("A cloud model must be refused")
        } catch {
            XCTAssertEqual(error as? LocalSummaryError, .modelNotLocal("gpt-oss:120b-cloud"))
        }
        XCTAssertEqual(cloud.allPaths(), [], "nothing sent, not even metadata")

        let alias = ShareFakeOllama(model: "qwen3.6:35b-a3b")
        alias.show = [
            "details": ["family": "qwen3moe"], "capabilities": ["completion"],
            "remote_host": "https://ollama.com:443", "remote_model": "gpt-oss:120b"
        ]
        do {
            _ = try await OllamaSummaryProvider(transport: alias.transport, modelGuard: ShareFakeInspector.strictGuard()).translateSummary(request)
            XCTFail("A remote alias must be refused")
        } catch {
            XCTAssertEqual(error as? LocalSummaryError, .modelNotLocal("qwen3.6:35b-a3b"))
        }
        XCTAssertFalse(alias.paths().contains("POST /api/chat"))

        let taggedAlias = ShareFakeOllama(model: "qwen3.6:35b-a3b")
        taggedAlias.tagsRemote = true
        do {
            _ = try await OllamaSummaryProvider(transport: taggedAlias.transport, modelGuard: ShareFakeInspector.strictGuard()).translateSummary(request)
            XCTFail("A remote alias in tags must be refused")
        } catch {
            XCTAssertEqual(error as? LocalSummaryError, .modelNotLocal("qwen3.6:35b-a3b"))
        }
        XCTAssertEqual(taggedAlias.paths(), ["POST /api/show", "GET /api/tags"])
    }

    func testTranslationTransportFailureIsAnOllamaError() async throws {
        let down = try OllamaSummaryProvider(transport: { _ in throw URLError(.cannotConnectToHost) })
        do {
            _ = try await down.translateSummary(SummaryTranslationRequest(
                content: SharedSummaryContent(coreSummary: "Hola.", minutes: "", commitments: []), target: .english
            ))
            XCTFail("Expected a connection error")
        } catch {
            XCTAssertEqual(error as? LocalSummaryError, .unreachable("http://127.0.0.1:11434"))
            XCTAssertTrue(error.localizedDescription.contains("Ollama"))
        }
    }

    // MARK: Long mailto

    func testALongMailtoPutsTheBodyOnTheClipboard() throws {
        let short = MailDraft(recipients: ["a@example.com"], subject: "Resumen", body: "Corto")
        let fits = try XCTUnwrap(SummaryShareComposer.mailtoPlan(for: short))
        XCTAssertFalse(fits.bodyOnClipboard)
        XCTAssertTrue(fits.url.absoluteString.contains("Corto"))

        let long = MailDraft(recipients: ["a@example.com"], subject: "Resumen", body: String(repeating: "acta larga ", count: 2_000))
        let plan = try XCTUnwrap(SummaryShareComposer.mailtoPlan(for: long))
        XCTAssertTrue(plan.bodyOnClipboard)
        XCTAssertLessThanOrEqual(plan.url.absoluteString.count, SummaryShareComposer.maximumMailtoLength)
        let components = try XCTUnwrap(URLComponents(url: plan.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "a@example.com")
        XCTAssertEqual(components.queryItems?.first { $0.name == "subject" }?.value, "Resumen")
        XCTAssertEqual(components.queryItems?.first { $0.name == "body" }?.value, SummaryShareComposer.clipboardBodyHint)
    }

    @MainActor
    func testTooManyRecipientsOrALongSubjectOpensNothingAndCopiesTheWholeDraft() throws {
        let many = (0..<220).map { "asistente.numero.\($0)@empresa-de-prueba.example.com" }
        let drafts = [
            MailDraft(recipients: many, subject: "Resumen", body: "Acta"),
            MailDraft(recipients: ["a@example.com"], subject: String(repeating: "título ", count: 2_000), body: "Acta")
        ]
        for draft in drafts {
            XCTAssertNil(SummaryShareComposer.mailtoPlan(for: draft))
            var opened: [URL] = []
            var copied: [String] = []
            let result = AppleMailDraftOpener.handOffByMailto(
                draft, open: { opened.append($0); return true }, copy: { copied.append($0); return true }
            )
            XCTAssertEqual(result, .draftOnClipboard)
            XCTAssertTrue(opened.isEmpty, "Mail never gets a URL over the limit")
            let text = try XCTUnwrap(copied.first)
            XCTAssertEqual(copied.count, 1)
            XCTAssertTrue(draft.recipients.allSatisfy(text.contains), "no recipient is dropped")
            XCTAssertTrue(text.contains(draft.subject))
            XCTAssertTrue(text.hasSuffix(draft.body))
        }
        XCTAssertEqual(
            AppleMailDraftOpener.handOffByMailto(drafts[0], open: { _ in true }, copy: { _ in false }), .failed
        )
    }

    func testTheShortMailtoFitsExactlyUpToTheLimit() throws {
        let draft = MailDraft(recipients: ["a@example.com"], subject: "Resumen", body: String(repeating: "acta ", count: 500))
        let length = try XCTUnwrap(SummaryShareComposer.mailtoPlan(for: draft, maximumLength: 1_000)).url.absoluteString.count
        XCTAssertNotNil(SummaryShareComposer.mailtoPlan(for: draft, maximumLength: length))
        XCTAssertNil(SummaryShareComposer.mailtoPlan(for: draft, maximumLength: length - 1))
    }

    @MainActor
    func testALongBodyIsCopiedOnlyOnceMailIsFound() {
        let draft = MailDraft(recipients: ["a@example.com"], subject: "Resumen", body: String(repeating: "acta larga ", count: 2_000))
        var opened: [URL] = []
        var copied: [String] = []
        XCTAssertEqual(
            AppleMailDraftOpener.handOffByMailto(draft, open: { _ in false }, copy: { copied.append($0); return true }), .failed
        )
        XCTAssertTrue(copied.isEmpty, "without Mail the clipboard is left alone")
        XCTAssertEqual(
            AppleMailDraftOpener.handOffByMailto(
                draft, open: { opened.append($0); return true }, copy: { copied.append($0); return true }
            ), .handedToMailBodyOnClipboard
        )
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(copied, [draft.body])
    }

    // MARK: AppModel

    @MainActor
    func testADraftLeftOnTheClipboardIsExplained() async throws {
        let (model, _, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("Primera frase del cliente sobre el lanzamiento", "es-ES")]),
            translator: nil
        )
        opener.result = .draftOnClipboard
        let outcome = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(outcome, .draftOnClipboard)
        XCTAssertTrue(opener.drafts.isEmpty)
        XCTAssertNil(model.errorMessage)
        let notice = try XCTUnwrap(model.summaryShareNotice)
        XCTAssertTrue(notice.hasPrefix("No se ha abierto Mail"), notice)
        XCTAssertTrue(notice.contains("portapapeles"), notice)
    }

    @MainActor
    func testSpanishMeetingOpensTheDraftDirectlyWithoutTranslating() async throws {
        let translator = FakeSummaryTranslator(outcome: .failure(LocalSummaryError.unreachable("x")))
        let (model, _, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("Primera frase del cliente sobre el lanzamiento", "es-ES")]),
            translator: translator
        )
        let outcome = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(outcome, .handedToMail)
        XCTAssertEqual(opener.drafts.count, 1)
        XCTAssertEqual(opener.drafts.first?.recipients, ["laura@example.com"])
        XCTAssertTrue(opener.drafts.first?.body.contains("Compromisos") == true)
        XCTAssertFalse(opener.drafts.first?.body.contains(SummaryShareComposer.machineTranslationNotice) == true)
        let requests = await translator.requests()
        XCTAssertTrue(requests.isEmpty)
        XCTAssertNil(model.summaryShareFallback)
        XCTAssertNil(model.summaryShareReview)
        // Neutral wording: macOS does not confirm the draft appeared.
        XCTAssertTrue(model.summaryShareNotice?.hasPrefix("Se ha pedido a Mail") == true, model.summaryShareNotice ?? "")
    }

    @MainActor
    func testClipboardResultAndMailFailureAreReported() async throws {
        let (model, _, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("Primera frase del cliente sobre el lanzamiento", "es-ES")]),
            translator: nil
        )
        opener.result = .handedToMailBodyOnClipboard
        let clipboard = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(clipboard, .handedToMail)
        XCTAssertTrue(model.summaryShareNotice?.contains("portapapeles") == true)

        opener.result = .failed
        let failed = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(failed, .notShared)
        XCTAssertNil(model.summaryShareNotice)
        XCTAssertTrue(model.errorMessage?.contains("No se pudo pasar el borrador a Mail") == true)

        model.errorMessage = nil
        opener.result = .handedToMail
        _ = await model.shareSummary(meetingID: meetingID)
        opener.onLateFailure?("Mail no pudo abrir el borrador: prueba")
        XCTAssertNil(model.summaryShareNotice)
        XCTAssertEqual(model.errorMessage, "Mail no pudo abrir el borrador: prueba")
    }

    @MainActor
    func testEnglishMeetingIsTranslatedReviewedThenOpenedAndTheCacheIsReused() async throws {
        let translator = FakeSummaryTranslator(outcome: .success(Self.englishAnswer))
        let (model, repository, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: translator
        )
        let outcome = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(outcome, .reviewPending)
        XCTAssertTrue(opener.drafts.isEmpty, "a translation is reviewed before Mail opens")
        let review = try XCTUnwrap(model.summaryShareReview)
        XCTAssertEqual(review.language, .english)
        XCTAssertEqual(review.storedLanguage, .spanish)
        XCTAssertTrue(review.draft.subject.hasPrefix("Summary: "), review.draft.subject)
        XCTAssertTrue(review.draft.body.hasPrefix("[\(SummaryShareComposer.machineTranslationNotice)]"), review.draft.body)
        XCTAssertTrue(review.draft.body.contains("Summary\nWe agreed to launch the product in January."), review.draft.body)
        XCTAssertTrue(review.draft.body.contains("Commitments\n• Laura: Prepare the demo (due: Friday)\n• micro-hablante-1: Review the plan"), review.draft.body)
        let requests = await translator.requests()
        XCTAssertEqual(requests.map(\.target), [.english])

        let storedOptional = await repository.meeting(id: meetingID)
        let stored = try XCTUnwrap(storedOptional)
        XCTAssertEqual(stored.sharedSummaryTranslation?.language, .english)
        XCTAssertEqual(stored.sharedSummaryTranslation?.ownerReviewed, false)
        XCTAssertTrue(stored.isApproved, "the cache does not touch the approval")

        XCTAssertEqual(model.confirmSummaryShareReview(), .handedToMail)
        XCTAssertEqual(opener.drafts, [review.draft])
        XCTAssertNil(model.summaryShareReview)

        // Second time: from the cache, no model call, still reviewed first.
        let again = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(again, .reviewPending)
        XCTAssertEqual(model.summaryShareReview?.draft, review.draft)
        let requestsAfter = await translator.requests()
        XCTAssertEqual(requestsAfter.count, 1)
    }

    @MainActor
    func testASubstitutedTaskWithValidIDsIsStillAnUnreviewedTranslation() async throws {
        let substituted = """
        {"coreSummary": "We agreed to launch the product in January.", "minutes": "## Decisions\\n- Launch in January",
         "commitments": [{"id": "c1", "what": "Cancel the whole project", "due": "Friday"}, {"id": "c2", "what": "Review the plan", "due": ""}]}
        """
        let (model, repository, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: FakeSummaryTranslator(outcome: .success(substituted))
        )
        let outcome = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(outcome, .reviewPending, "never sent to Mail as if it were the approved text")
        XCTAssertTrue(opener.drafts.isEmpty)
        let review = try XCTUnwrap(model.summaryShareReview)
        XCTAssertTrue(review.draft.body.contains("• Laura: Cancel the whole project"), review.draft.body)
        XCTAssertTrue(review.draft.body.hasPrefix("[\(SummaryShareComposer.machineTranslationNotice)]"))
        let storedOptional = await repository.meeting(id: meetingID)
        XCTAssertEqual(storedOptional?.sharedSummaryTranslation?.ownerReviewed, false)
        // The owner can still choose the approved Spanish text instead.
        XCTAssertEqual(model.shareSummaryInStoredLanguage(meetingID: meetingID), .handedToMail)
        XCTAssertTrue(opener.drafts.last?.body.contains("Preparar la demostración") == true)
        XCTAssertNil(model.summaryShareReview)
    }

    @MainActor
    func testAnEditDuringTheCacheSaveOpensNothing() async throws {
        let (model, repository, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: FakeSummaryTranslator(outcome: .success(Self.englishAnswer))
        )
        await repository.holdNextUpdate()
        let share = Task { await model.shareSummary(meetingID: meetingID) }
        while !(await repository.isHolding()) { await Task.yield() }
        // Meanwhile the meeting is edited (and so loses its approval).
        let current = await repository.meeting(id: meetingID)
        var edited = try XCTUnwrap(current)
        try edited.editSummary(minutes: "## Acta\n- Cambiada", coreSummary: edited.summaryDraft!.coreSummary)
        await repository.save(edited)
        await repository.release()

        let outcome = await share.value
        XCTAssertEqual(outcome, .notShared)
        XCTAssertTrue(opener.drafts.isEmpty)
        XCTAssertNil(model.summaryShareReview)
        XCTAssertEqual(model.errorMessage, AppModel.summaryShareStaleMessage)
        let storedOptional = await repository.meeting(id: meetingID)
        XCTAssertNil(storedOptional?.sharedSummaryTranslation, "a translation of the old summary is not cached")
    }

    @MainActor
    func testAChangeBeforeConfirmingTheReviewOpensNothing() async throws {
        let (model, _, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: FakeSummaryTranslator(outcome: .success(Self.englishAnswer))
        )
        let outcome = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(outcome, .reviewPending)
        let edited = await model.updateSummary(
            meetingID: meetingID, minutes: "## Acta\n- Cambiada",
            coreSummary: model.meetings.first { $0.id == meetingID }!.summaryDraft!.coreSummary
        )
        XCTAssertTrue(edited)
        XCTAssertEqual(model.confirmSummaryShareReview(), .notShared)
        XCTAssertTrue(opener.drafts.isEmpty)
        XCTAssertEqual(model.errorMessage, AppModel.summaryShareStaleMessage)
    }

    @MainActor
    func testRecipientsChangedBeforeConfirmingOpensNothing() async throws {
        let (model, _, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: FakeSummaryTranslator(outcome: .success(Self.englishAnswer))
        )
        _ = await model.shareSummary(meetingID: meetingID)
        XCTAssertNotNil(model.summaryShareReview)
        model.ownerEmailAddresses = ["laura@example.com"]
        XCTAssertEqual(model.confirmSummaryShareReview(), .notShared)
        XCTAssertTrue(opener.drafts.isEmpty)
    }

    @MainActor
    func testDeletionDuringTheTranslationOpensNothing() async throws {
        let translator = FakeSummaryTranslator(outcome: .success(Self.englishAnswer), held: true)
        let (model, repository, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: translator
        )
        // A fake Trash: nothing reaches the real one.
        let trash = FileManager.default.temporaryDirectory.appending(path: "TwinVaultShareTrash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: trash) }
        model.fileOperations = MeetingFileOperations(
            trashItem: { try FileManager.default.moveItem(at: $0, to: trash.appending(path: $0.lastPathComponent)) },
            removeItem: nil
        )
        // Not started through `startSummaryShare`, so deletion cannot cancel it.
        let share = Task { await model.shareSummary(meetingID: meetingID) }
        while (await translator.requests()).isEmpty { await Task.yield() }
        await model.deleteMeeting(meetingID: meetingID)
        await translator.release()

        let outcome = await share.value
        XCTAssertEqual(outcome, .notShared)
        XCTAssertTrue(opener.drafts.isEmpty)
        XCTAssertNil(model.summaryShareReview)
        let storedOptional = await repository.meeting(id: meetingID)
        XCTAssertNil(storedOptional, "deleted, and no cache write brought it back")
    }

    @MainActor
    func testCancellingTheTranslationOpensNothing() async throws {
        let translator = FakeSummaryTranslator(outcome: .success(Self.englishAnswer), held: true)
        let (model, repository, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: translator
        )
        model.startSummaryShare(meetingID: meetingID)
        while (await translator.requests()).isEmpty { await Task.yield() }
        XCTAssertEqual(model.summaryShareActivity?.target, .english)
        model.cancelSummaryShare()
        await model.waitForSummaryShare()

        XCTAssertTrue(opener.drafts.isEmpty)
        XCTAssertNil(model.summaryShareReview)
        XCTAssertNil(model.summaryShareFallback)
        XCTAssertNil(model.summaryShareActivity)
        let storedOptional = await repository.meeting(id: meetingID)
        XCTAssertNil(storedOptional?.sharedSummaryTranslation)
    }

    @MainActor
    func testOllamaFailureOffersTheStoredLanguageAndOpensNothing() async throws {
        let translator = FakeSummaryTranslator(outcome: .failure(LocalSummaryError.unreachable("http://127.0.0.1:11434")))
        let (model, repository, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: translator
        )
        let outcome = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(outcome, .notShared)
        XCTAssertTrue(opener.drafts.isEmpty)
        let fallback = try XCTUnwrap(model.summaryShareFallback)
        XCTAssertEqual(fallback.storedLanguage, .spanish)
        XCTAssertEqual(fallback.targetLanguage, .english)
        XCTAssertTrue(fallback.message.contains("No se pudo traducir el resumen al inglés"), fallback.message)
        XCTAssertTrue(fallback.message.contains("Ollama"), fallback.message)
        XCTAssertNil(model.summaryShareActivity)
        let storedOptional = await repository.meeting(id: meetingID)
        XCTAssertNil(storedOptional?.sharedSummaryTranslation)

        XCTAssertEqual(model.shareSummaryInStoredLanguage(meetingID: meetingID), .handedToMail)
        XCTAssertNil(model.summaryShareFallback)
        let draft = try XCTUnwrap(opener.drafts.last)
        XCTAssertTrue(draft.subject.hasPrefix("Resumen: "), draft.subject)
        XCTAssertTrue(draft.body.contains("Se acordó lanzar el producto en enero."), draft.body)
    }

    @MainActor
    func testAMismatchedCommitmentListOffersTheStoredLanguage() async throws {
        let wrong = #"{"coreSummary": "We agreed.", "minutes": "- Launch", "commitments": [{"id": "c1", "what": "Prepare the demo"}]}"#
        let (model, _, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: FakeSummaryTranslator(outcome: .success(wrong))
        )
        let outcome = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(outcome, .notShared)
        XCTAssertTrue(opener.drafts.isEmpty)
        XCTAssertTrue(model.summaryShareFallback?.message.contains("compromisos") == true)
    }

    @MainActor
    func testWithoutTranslatorTheStoredLanguageIsOffered() async throws {
        let (model, _, meetingID, opener) = try await shareModel(
            meeting: approvedMeeting(segments: [("We talked about the launch of the product in January", "en-US")]),
            translator: nil
        )
        let outcome = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(outcome, .notShared)
        XCTAssertTrue(opener.drafts.isEmpty)
        XCTAssertTrue(model.summaryShareFallback?.message.contains("No hay ningún modelo local") == true)
    }

    @MainActor
    func testNotApprovedMeetingOpensNothing() async throws {
        let (model, _, meetingID, opener) = try await shareModel(meeting: shareMeeting(), translator: nil)
        XCTAssertEqual(model.summaryShareEligibility(for: meetingID), .notApproved)
        let outcome = await model.shareSummary(meetingID: meetingID)
        XCTAssertEqual(outcome, .notShared)
        XCTAssertTrue(opener.drafts.isEmpty)
        XCTAssertEqual(model.errorMessage, SummaryShareEligibility.notApproved.help)
        XCTAssertEqual(model.shareSummaryInStoredLanguage(meetingID: meetingID), .notShared)
        XCTAssertTrue(opener.drafts.isEmpty)
    }

    private static let englishAnswer = """
    {"coreSummary": "We agreed to launch the product in January.", "minutes": "## Decisions\\n- Launch in January",
     "commitments": [{"id": "c1", "what": "Prepare the demo", "due": "Friday"}, {"id": "c2", "what": "Review the plan", "due": ""}]}
    """

    // MARK: Helpers

    private func englishContent() -> SharedSummaryContent {
        SharedSummaryContent(
            coreSummary: "We agreed to launch the product in January.", minutes: "- Launch in January",
            commitments: [SharedSummaryContent.Commitment(id: "c1", owner: "Laura", what: "Prepare the demo", due: "Friday")]
        )
    }

    private func summaryDraft(quote: String) -> MeetingSummaryDraft {
        MeetingSummaryDraft(
            minutes: """
            ## Decisiones
            - Se lanza en **enero**
              - Con la demo para clientes
            Más información en [la web](https://example.com/plan)
            """,
            coreSummary: "Se acordó lanzar el producto en enero.\nLaura prepara la demostración.",
            commitments: [
                MeetingSummaryCommitment(owner: "Laura", what: "Preparar la demostración", due: "viernes",
                                         quote: "yo preparo la demostración", quoteStartTime: 65),
                MeetingSummaryCommitment(owner: "micro-hablante-1", what: "Revisar el plan", due: nil,
                                         quote: quote, quoteStartTime: 1.5)
            ],
            generatedBy: generator,
            generatedAt: Date(timeIntervalSince1970: 50)
        )
    }

    /// A finished, reviewable meeting with one microphone recording, one
    /// completed transcription version and a summary draft. Not approved.
    private func shareMeeting(
        segments specs: [(String, String?)] = [("Primera frase del cliente", "es-ES"), ("Second sentence", "en-US")],
        summary: Bool? = true
    ) -> Meeting {
        let meetingID = UUID(uuidString: "00000000-0000-0000-0000-000000000501")!
        let recordingID = UUID(uuidString: "00000000-0000-0000-0000-000000000502")!
        let transcriptionID = UUID(uuidString: "00000000-0000-0000-0000-000000000503")!
        let segments = specs.enumerated().map { index, spec in
            TranscriptSegment(
                id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", 600 + index))!,
                meetingID: meetingID, transcriptionID: transcriptionID, transcriptionVersion: 1,
                sequenceNumber: index, startTime: Double(index * 2) + 1, endTime: Double(index * 2) + 2.5,
                text: spec.0, sourceRecordingID: recordingID, providerIdentifier: "test.provider",
                localeIdentifier: spec.1
            )
        }
        let recording = AudioRecordingReference(
            id: recordingID, meetingID: meetingID, relativePath: "share.m4a", channel: .microphone,
            meetingTimelineOffset: 0, createdAt: Date(timeIntervalSince1970: 100),
            assetMetadata: AudioAssetMetadata(
                sha256: String(repeating: "b", count: 64), mimeType: "audio/mp4", byteSize: 1_024,
                duration: 30, finalizedAt: Date(timeIntervalSince1970: 100)
            )
        )
        let version = TranscriptionVersion(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000504")!,
            transcriptionID: transcriptionID, meetingID: meetingID, sourceRecordingID: recordingID,
            version: 1, status: .completed, profileIdentifier: "automatic.multilingual",
            requestedLocaleIdentifiers: ["es-ES", "en-US"],
            engines: [TranscriptionEngineMetadata(providerIdentifier: "test.provider")],
            segments: segments, createdAt: Date(timeIntervalSince1970: 101), completedAt: Date(timeIntervalSince1970: 102)
        )
        // 11 Dec 2026, 10:00 in Madrid.
        let start = Date(timeIntervalSince1970: 1_796_979_600)
        var meeting = Meeting(
            id: meetingID, title: "Revisión del lanzamiento", startDate: start,
            endDate: start.addingTimeInterval(1_800),
            notes: [MeetingNote(meetingID: meetingID, text: "Nota de revisión privada")],
            audioRecordings: [recording], transcriptSegments: segments, transcriptionVersions: [version],
            processingState: .readyForReview(warnings: []), status: .completed
        )
        if summary == true { meeting.summaryDraft = summaryDraft(quote: specs.first?.0 ?? "Primera frase del cliente") }
        return meeting
    }

    /// `shareMeeting` given for good, with the commitment quotes in the transcript.
    private func approvedMeeting(segments: [(String, String?)]? = nil) throws -> Meeting {
        let specs = segments ?? [("Primera frase del cliente", "es-ES"), ("Second sentence", "en-US")]
        var meeting = shareMeeting(segments: specs + [("y yo preparo la demostración el viernes", specs.first?.1)])
        meeting.attendeeEmails = ["Laura@Example.com", "laura@example.com"]
        try meeting.approve(at: Date(timeIntervalSince1970: 2_000))
        XCTAssertTrue(meeting.isApproved)
        return meeting
    }

    @MainActor
    private func shareModel(
        meeting: Meeting,
        translator: FakeSummaryTranslator?
    ) async throws -> (AppModel, ShareTestRepository, UUID, FakeMailDraftOpener) {
        let repository = ShareTestRepository()
        await repository.save(meeting)
        let model = AppModel(
            repository: repository,
            audio: ShareTestMicrophone(),
            systemAudio: ShareTestSystemAudio(),
            playback: ShareTestPlayback(),
            speechToText: ShareTestSpeechProvider(),
            audioDirectory: FileManager.default.temporaryDirectory.appending(path: "TwinVaultShareTests-\(UUID().uuidString)")
        )
        let opener = FakeMailDraftOpener()
        model.mailDraftOpener = opener
        model.summaryTranslator = translator
        await model.load()
        return (model, repository, meeting.id, opener)
    }
}

// MARK: - Fakes

/// Scripted loopback Ollama for the strict guard: answers `/api/show`,
/// `/api/tags` and `/api/chat`, and records every request.
private final class ShareFakeOllama: @unchecked Sendable {
    static let translation = #"{"coreSummary":"We agreed.","minutes":"- Launch","commitments":[{"id":"c1","what":"Prepare the demo"},{"id":"c2","what":"Review the plan"}]}"#

    private let lock = NSLock()
    private let model: String
    private var _show: [String: Any] = [
        "details": ["family": "qwen3moe", "parameter_size": "35B"], "capabilities": ["completion"]
    ]
    private var _tagsRemote = false
    private var log: [(path: String, host: String, body: [String: Any]?)] = []

    init(model: String) { self.model = model }

    var show: [String: Any] {
        get { lock.withLock { _show } }
        set { lock.withLock { _show = newValue } }
    }
    var tagsRemote: Bool {
        get { lock.withLock { _tagsRemote } }
        set { lock.withLock { _tagsRemote = newValue } }
    }
    /// Model metadata and chat requests (`/api/me` is in `allPaths()`).
    func paths() -> [String] { lock.withLock { modelLog.map(\.path) } }
    func hosts() -> [String] { lock.withLock { modelLog.map(\.host) } }
    func bodies() -> [[String: Any]?] { lock.withLock { modelLog.map(\.body) } }
    /// Every request, `/api/me` included.
    func allPaths() -> [String] { lock.withLock { log.map(\.path) } }
    private var modelLog: [(path: String, host: String, body: [String: Any]?)] {
        log.filter { $0.path != "POST /api/me" }
    }

    var transport: OllamaSummaryProvider.Transport {
        { [self] request in try self.answer(request) }
    }

    private func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = request.url!
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let object: [String: Any]? = lock.withLock {
            log.append(("\(request.httpMethod ?? "GET") \(url.path)", url.host(percentEncoded: false) ?? "", body))
            switch url.path {
            case "/api/me":
                return nil
            case "/api/show":
                return _show
            case "/api/tags":
                var entry: [String: Any] = ["name": model, "model": model, "size": Int64(23_000_000_000), "digest": "abc"]
                if _tagsRemote { entry["remote_host"] = "https://ollama.com:443" }
                return ["models": [entry]]
            default:
                return ["model": model, "done": true, "message": ["role": "assistant", "content": Self.translation]]
            }
        }
        guard let object else {
            // No Ollama account signed in.
            return (Data(#"{"error":"unauthorized"}"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

/// One synthetic Ollama process for the strict guard (the expected binary,
/// signed, with `OLLAMA_NO_CLOUD=1`, alone on 127.0.0.1:11434), so the
/// tests never inspect this Mac's real processes.
private struct ShareFakeInspector: OllamaServerInspector {
    static let path = "/Users/test/Library/CompanyOS-llm/ollama-0.40.16/bin/ollama"

    static func strictGuard() -> LocalOllamaModelGuard {
        LocalOllamaModelGuard(mode: .strict, inspector: ShareFakeInspector(), executablePath: path)
    }

    func listeningSockets(port: UInt16) throws -> [OllamaListeningSocket] {
        port == 11434 ? [.ipv4(4242, [127, 0, 0, 1])] : []
    }
    func startTime(pid: pid_t) throws -> OllamaProcessStart {
        OllamaProcessStart(seconds: 1_796_944_678, microseconds: 844_446)
    }
    func executablePath(pid: pid_t) throws -> String { Self.path }
    func environment(pid: pid_t) throws -> [String: String] { ["HOME": "/Users/test", "OLLAMA_NO_CLOUD": "1"] }
    func isSigned(pid: pid_t, teamIdentifier: String) throws -> Bool { teamIdentifier == "3MU9H2V9Y9" }
}

@MainActor
private final class FakeMailDraftOpener: MailDraftOpening {
    private(set) var drafts: [MailDraft] = []
    var result: MailDraftOpenResult = .handedToMail
    var onLateFailure: (@MainActor (String) -> Void)?
    func openDraft(_ draft: MailDraft) -> MailDraftOpenResult {
        if result.succeeded { drafts.append(draft) }
        return result
    }
}

private actor FakeSummaryTranslator: LocalSummaryTranslator {
    enum Outcome: Sendable {
        case success(String)
        case failure(any Error & Sendable)
    }

    nonisolated let displayName = "fake-model (prueba)"
    private let outcome: Outcome
    private var held: Bool
    private var received: [SummaryTranslationRequest] = []

    init(outcome: Outcome, held: Bool = false) {
        self.outcome = outcome
        self.held = held
    }

    func requests() -> [SummaryTranslationRequest] { received }
    func release() { held = false }

    func translateSummary(_ request: SummaryTranslationRequest) async throws -> SummaryTranslationResult {
        received.append(request)
        while held { try await Task.sleep(nanoseconds: 1_000_000) }
        switch outcome {
        case let .success(raw):
            return SummaryTranslationResult(
                rawResponse: raw,
                generatedBy: MeetingSummaryGenerator(provider: "fake", model: "fake-model", version: "test-1")
            )
        case let .failure(error):
            throw error
        }
    }
}

private actor ShareTestRepository: MeetingRepository {
    private var stored: [Meeting] = []
    private var storedPersons: [Person] = []
    private var holdNext = false
    private var holding = false

    /// The next `updateMeeting` waits until `release()` before reading.
    func holdNextUpdate() { holdNext = true }
    func isHolding() -> Bool { holding }
    func release() { holding = false }

    func updateMeeting(id: UUID, _ change: @Sendable (inout Meeting) throws -> Void) async throws -> Meeting {
        if holdNext {
            holdNext = false
            holding = true
            while holding { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        guard var meeting = stored.first(where: { $0.id == id }) else { throw MeetingRepositoryError.meetingNotFound }
        try change(&meeting)
        save(meeting)
        return meeting
    }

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

private struct ShareTestSpeechProvider: SpeechToTextProvider {
    let identifier = "test.share.speech"
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionOutput {
        TranscriptionOutput(segments: [])
    }
}

@MainActor
private final class ShareTestMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    func requestPermission() async -> MicrophonePermission { .granted }
    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "microphone.m4a", meetingTimelineOffset: 0)
    }
    func stop() { isRecording = false }
}

@MainActor
private final class ShareTestSystemAudio: SystemAudioCaptureService {
    var isCapturing = false
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }
    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        AudioRecordingReference(meetingID: meetingID, relativePath: "system.m4a", channel: .systemAudio)
    }
    func stopSystemAudioCapture() async throws { isCapturing = false }
}

@MainActor
private final class ShareTestPlayback: AudioPlaybackService {
    var isPlaying = false
    func play(fileURL: URL, startTime: TimeInterval) async throws {}
    func stop() {}
}
