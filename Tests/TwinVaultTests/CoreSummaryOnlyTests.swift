import Foundation
import XCTest
@testable import TwinVault

/// «Solo el resumen» (R15, contract 1.1): parity with Core's fixtures, what leaves and what stays. Synthetic data.
final class CoreSummaryOnlyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let generator = MeetingSummaryGenerator(provider: "ollama", model: "qwen-test:35b a3b", version: "test-1")
    private let identity = CorePackageIdentity(
        connectionID: UUID(uuidString: "3737A589-2D2C-4517-BCE4-A3CC31F5B419")!,
        installationID: "twinvault-test-installation", ownerEmail: "owner@synthetic-tv.test", producerVersion: "0.9.0"
    )
    private static let minutes = """
    ## Asistentes
    - Frase del acta que no sale
    ## 1. Precio del **piloto**:
    - Otra frase del acta
    ## Próximos pasos
    ## Fecha de la feria
    ## precio del piloto
    """

    /// A finished meeting, one hour long, a day before `now`, with one transcript to certify.
    private func meeting(
        core: String = "Se acuerda el piloto.\nFalta la fecha.", minutes: String = CoreSummaryOnlyTests.minutes,
        commitments: [(owner: String, what: String, due: String?)] = [("Laura", "Enviar el precio", "el viernes"), ("micro-hablante-1", "Reservar sala", nil)],
        edited: Bool = false, draft: Bool = true, notes: [String] = [], daysAgo: Double = 1
    ) -> Meeting {
        let id = UUID(), recordingID = UUID(), transcriptionID = UUID(), start = now.addingTimeInterval(-daysAgo * 86_400)
        let quote = "Esta cita literal no sale"
        let segment = TranscriptSegment(
            meetingID: id, transcriptionID: transcriptionID, transcriptionVersion: 1, sequenceNumber: 0, startTime: 1, endTime: 2,
            text: quote, sourceRecordingID: recordingID, providerIdentifier: "test.provider", localeIdentifier: "es-ES"
        )
        var meeting = Meeting(
            id: id, title: "Reunión inventada", startDate: start, endDate: start.addingTimeInterval(3_600),
            audioRecordings: [AudioRecordingReference(
                id: recordingID, meetingID: id, relativePath: "\(id).m4a", channel: .microphone, meetingTimelineOffset: 0,
                assetMetadata: AudioAssetMetadata(sha256: String(repeating: "a", count: 64), mimeType: "audio/mp4", byteSize: 1, duration: 5)
            )],
            transcriptSegments: [segment],
            transcriptionVersions: [TranscriptionVersion(
                transcriptionID: transcriptionID, meetingID: id, sourceRecordingID: recordingID, version: 1, status: .completed, segments: [segment]
            )],
            attendeeEmails: ["ana@cliente-tv.test"], processingState: .readyForReview(warnings: []), status: .completed
        )
        meeting.notes = notes.enumerated().map { MeetingNote(meetingID: id, text: $0.element, createdAt: now.addingTimeInterval(Double($0.offset))) }
        if draft {
            meeting.summaryDraft = MeetingSummaryDraft(
                minutes: minutes, coreSummary: core,
                commitments: commitments.map { .init(owner: $0.owner, what: $0.what, due: $0.due, quote: quote, quoteStartTime: 1) },
                generatedBy: generator, generatedAt: now, editedByOwner: edited
            )
        }
        return meeting
    }

    private func package(_ meeting: Meeting) throws -> CoreCommunicationPackage {
        try CoreCommunicationPackageBuilder(identity: identity).build(meeting: meeting, now: now)
    }

    // MARK: Parity

    func testEveryFixtureOfTheContractGetsTheAnswerCoreExpects() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/coos-communication-package-1.1", directoryHint: .isDirectory)
        let file = try JSONDecoder().decode(
            CoreCommunicationPackageParityTests.Cases.self, from: Data(contentsOf: folder.appending(path: "cases.json")))
        XCTAssertEqual(file.contract, "coos-communication-package/1.1")
        XCTAssertEqual(file.cases.count, 4)
        for (name, item) in file.cases {
            let body = try Data(contentsOf: folder.appending(path: item.file)), document = try CoreJSON.parse(body)
            var answer: (Int, String?) = (201, nil)
            do { _ = try CorePackageValidator.validate(body: body) } catch let rejection as CorePackageRejection {
                answer = (rejection.status, rejection.code)
            }
            XCTAssertEqual(answer.0, item.expected.status, name)
            XCTAssertEqual(answer.1, item.expected.code, name)
            XCTAssertEqual((try? CorePackageValidator.Structure.package(document)) != nil, item.layer1 == "accept", name)
            if let digest = item.manifest_sha256 { XCTAssertEqual(try CoreCommunicationDigest.manifestSHA256(of: document), digest, name) }
        }
    }

    func testTheTypedModelKeepsEveryFieldOfTheContract() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/coos-communication-package-1.1", directoryHint: .isDirectory)
        let document = try CoreJSON.parse(Data(contentsOf: folder.appending(path: "valid.json")))
        let again = try CoreCommunicationPackage.decode(document).json()
        XCTAssertEqual(again["selection"]?["detail"], .string("summary_only"))
        XCTAssertEqual(again["payload"]?["topics"], document["payload"]?["topics"])
        XCTAssertEqual(again["payload"]?["summary"], document["payload"]?["summary"])
        XCTAssertEqual(again["payload"]?["commitments"]?[0]?["owner_label"], document["payload"]?["commitments"]?[0]?["owner_label"])
        XCTAssertEqual(again["payload"]?["commitments"]?[0]?["due_text"], document["payload"]?["commitments"]?[0]?["due_text"])
    }

    // MARK: What leaves

    func testTheSummaryTheTopicsAndTheTasksLeaveAndNothingElse() throws {
        var meeting = meeting()
        try meeting.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        let package = try package(meeting), sealed = try package.sealed()
        XCTAssertNoThrow(try CorePackageValidator.validate(body: sealed.body, idempotencyHeader: sealed.idempotencyKey))
        XCTAssertEqual(package.schema.minor, 1)
        XCTAssertEqual(package.selection.includedCategories, ["meeting_metadata", "participants", "summary", "topics", "commitments"])
        XCTAssertEqual(package.payload.summary, .init(text: "Se acuerda el piloto.\nFalta la fecha.", lineCount: 2, origin: "local_model", modelCode: "qwen-test:35b-a3b"))
        XCTAssertEqual(package.payload.topics, ["Precio del piloto", "Fecha de la feria"])
        XCTAssertEqual(package.payload.commitments.map(\.side), ["unassigned", "unassigned"])
        XCTAssertEqual(package.payload.commitments.map(\.ownerLabel), ["Laura", nil])
        XCTAssertEqual(package.payload.commitments.map(\.dueText), ["el viernes", nil])
        XCTAssertTrue(package.payload.facts.isEmpty)
        let body = String(decoding: sealed.body, as: UTF8.self)
        for kept in ["Frase del acta", "Otra frase", "hablante", meeting.transcriptSegments[0].text] { XCTAssertFalse(body.contains(kept), kept) }
    }

    func testWhoWroteTheSummaryIsSaid() throws {
        XCTAssertEqual(try CoreSummaryOnly.content(of: meeting(edited: true), now: now).origin, "local_model_edited")
        let own = try CoreSummaryOnly.content(of: meeting(draft: false, notes: ["Mis notas"]), now: now)
        XCTAssertEqual(own, CoreSummaryOnly(summary: "Mis notas", lineCount: 1, origin: "owner", modelCode: nil, topics: [], tasks: []))
        var approved = meeting(draft: false, notes: ["Mis notas"])
        try approved.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        XCTAssertNoThrow(try CorePackageValidator.validate(body: package(approved).sealed().body))
    }

    func testLongOrOddTextStillMakesAPackageCoreAccepts() throws {
        let long = String(repeating: "á", count: 600)
        var meeting = meeting(
            core: "  Línea\u{200B} uno \r\n\n línea dos ", minutes: (1...12).map { "## Tema \($0) \(long)" }.joined(separator: "\n"),
            commitments: (0..<40).map { ("Nombre \($0) " + long, "Tarea \($0) " + long, long) }
        )
        try meeting.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        let package = try package(meeting)
        XCTAssertEqual(package.payload.topics?.count, 8)
        XCTAssertEqual(package.payload.commitments.count, 30)
        XCTAssertNoThrow(try CorePackageValidator.validate(body: package.sealed().body))
    }

    // MARK: When it cannot go

    func testWithoutNoticeOrSummaryNothingIsApprovedToSend() throws {
        func refused(_ meeting: Meeting, notified: Bool? = true, _ issue: CoreSummaryOnly.Issue, line: UInt = #line) {
            var copy = meeting
            XCTAssertThrowsError(try copy.approve(at: now, recordingNotified: notified, coreChoice: .summaryOnly), line: line) {
                XCTAssertEqual($0 as? MeetingApprovalError, .summaryNotSendable(issue), line: line)
            }
            XCTAssertNil(copy.approval, line: line)
        }
        refused(meeting(), notified: nil, .noticeMissing)
        refused(meeting(), notified: false, .noticeMissing)
        refused(meeting(core: " \n"), .noSummary)
        refused(meeting(draft: false), .noSummary)
        refused(meeting(draft: false, notes: (0..<7).map { "Nota \($0)" }), .summaryDoesNotFit)
        refused(meeting(daysAgo: 4 * 366), .olderThanRetention)
    }

    // MARK: «Dar por buena sin enviar»

    func testKeptOnThisMacIsNeverQueuedAndCanBeSentLater() throws {
        var meeting = meeting()
        try meeting.approve(at: now, coreChoice: .keepLocal)
        XCTAssertTrue(meeting.isApproved)
        XCTAssertTrue(Meeting.awaitingCoreDelivery([meeting]).isEmpty)
        XCTAssertTrue(try XCTUnwrap(meeting.approval).canChooseSummary)
        XCTAssertThrowsError(try meeting.chooseSummaryOnly(at: now, recordingNotified: false))
        XCTAssertEqual(meeting.approval?.coreChoice, .keepLocal)

        let before = try XCTUnwrap(meeting.approval?.coreIdentity)
        try meeting.chooseSummaryOnly(at: now.addingTimeInterval(1), recordingNotified: true)
        XCTAssertTrue(meeting.isApproved)
        XCTAssertEqual(Meeting.awaitingCoreDelivery([meeting]).count, 1)
        XCTAssertNotEqual(meeting.approval?.coreIdentity, before)
        XCTAssertEqual(try package(meeting).schema.minor, 1)
        XCTAssertThrowsError(try meeting.chooseSummaryOnly(at: now, recordingNotified: true), "already chosen")
    }

    @MainActor
    func testKeepingAChangedMeetingRemembersTheVersionCompanyOSHas() throws {
        var meeting = meeting()
        try meeting.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        let head = UUID()
        meeting.approval?.coreDelivery = .sent
        meeting.approval?.corePublicationID = head
        meeting.summaryDraft?.coreSummary = "Otro resumen."
        try meeting.approve(at: now.addingTimeInterval(5), coreChoice: .keepLocal)
        XCTAssertEqual(meeting.approval?.supersedesCorePublicationID, head)
        XCTAssertTrue(MeetingApprovalBar.statusText(try XCTUnwrap(meeting.approval)).contains("conserva la versión anterior"))
        try meeting.chooseSummaryOnly(at: now.addingTimeInterval(6), recordingNotified: true)
        XCTAssertEqual(try package(meeting).supersession.supersedesPublicationID, head.uuidString.lowercased())
    }

    func testTheSenderLeavesAKeptMeetingAlone() async throws {
        var meeting = meeting()
        try meeting.approve(at: now, coreChoice: .keepLocal)
        let server = try FakeCoreServer()
        defer { server.stop() }
        var settings = CoreDeliverySettings()
        settings.isEnabled = true
        settings.intakeURL = server.url
        settings.connectionID = identity.connectionID
        settings.ownerEmail = identity.ownerEmail
        settings.installationID = identity.installationID
        let store = SavedMeetings()
        await store.putIfMissing([meeting])
        let sender = CoreDeliverySender(settings: settings, keys: MemoryKeyStore(keys: [identity.connectionID: CoreDeliverySenderTests.token]),
                                        transport: URLSessionCoreIntakeTransport())
        _ = await sender.drain([meeting], store: store)
        XCTAssertTrue(server.requests.isEmpty)
        var chosen = meeting
        try chosen.chooseSummaryOnly(at: now.addingTimeInterval(1), recordingNotified: true)
        let second = SavedMeetings()
        await second.putIfMissing([chosen])
        var sending = sender
        let later = now.addingTimeInterval(2)
        sending.now = { later }
        _ = await sending.drain([chosen], store: second)
        XCTAssertEqual(server.requests.count, 1)
        let saved = await second.meeting(chosen.id)
        XCTAssertEqual(saved?.approval?.coreDelivery, .sent)
    }

    // MARK: Saved data and texts

    @MainActor
    func testAnApprovalSavedBeforeTheChoiceStillReadsAndSaysItStayed() throws {
        var meeting = meeting()
        let approval = try meeting.approve(at: now, recordingNotified: true)
        let data = try JSONEncoder().encode(approval)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("coreChoice"))
        let read = try JSONDecoder().decode(MeetingApproval.self, from: data)
        XCTAssertNil(read.coreChoice)
        XCTAssertTrue(read.canChooseSummary)
        XCTAssertTrue(MeetingApprovalBar.statusText(read).hasPrefix("Solo en este Mac"))
    }

    @MainActor
    func testThePreviewShowsTheTasksAndAttendeesThatGo() throws {
        let meeting = meeting()
        let content = try CoreSummaryOnly.content(of: meeting, now: now)
        XCTAssertEqual(content.tasks.map(SummaryOnlySheet.taskText), ["· Laura: Enviar el precio (el viernes)", "· Reservar sala"])
        XCTAssertEqual(SummaryOnlySheet.attendees(meeting, owner: identity.ownerEmail), ["ana@cliente-tv.test"])
        var crowded = meeting
        crowded.attendeeEmails = [identity.ownerEmail] + (0..<60).map { String(format: "p%02d@cliente-tv.test", $0) }
        XCTAssertEqual(SummaryOnlySheet.attendees(crowded, owner: identity.ownerEmail),
                       CoreCommunicationPackageBuilder.participants(meeting: crowded, ownerEmail: identity.ownerEmail).dropFirst().compactMap(\.email))
    }

    // MARK: Found in review

    func testTurnLabelsNeverLeaveTheMac() throws {
        for (text, clean) in [
            ("micro-hablante-1 propone el piloto", "Alguien propone el piloto"), ("Llamar a llamada-hablante-2.", "Llamar a alguien."),
            ("Ana (micro-hablante-1)", "Ana"), ("lo dijo el hablante 2", "lo dijo alguien"), ("micro-Ana García", "Ana García"),
            ("Pedir al hablante 2 la copia del micro-hablante-1", "Pedir a alguien la copia de alguien"),
            ("Migrar a micro-servicios, micro-pagos y Micro-USB", "Migrar a micro-servicios, micro-pagos y Micro-USB"),
            ("La videollamada-demo del micrófono", "La videollamada-demo del micrófono"), ("Una.\nspeaker_01 sigue", "Una.\nAlguien sigue"),
        ] { XCTAssertEqual(CoreSummaryOnly.withoutTurnLabels(text, names: ["Ana García"]), clean) }
        let content = try CoreSummaryOnly.content(of: meeting(
            core: "micro-hablante-1 propone.", minutes: "## Dudas de micro-hablante-2",
            commitments: ["[micro-hablante-1]", "el hablante 2", "speaker_01", "Sin indicar", "micro", "Ana (micro-hablante-1)"]
                .map { ($0, "Llamar a llamada-hablante-2", nil) }
        ), now: now)
        XCTAssertEqual(content.summary, "Alguien propone.")
        XCTAssertEqual(content.topics, ["Dudas de alguien"])
        XCTAssertEqual(content.tasks.map(\.owner), [nil, nil, nil, nil, nil, "Ana"])
        XCTAssertEqual(Set(content.tasks.map(\.what)), ["Llamar a alguien"])
    }

    func testAnInvisibleCharacterBeforeAnAccentStillMakesAValidPackage() throws {
        var meeting = meeting(core: "Cafe\u{200B}\u{301} con Laura")
        try meeting.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        XCTAssertNoThrow(try CorePackageValidator.validate(body: package(meeting).sealed().body))
    }

    @MainActor
    func testKeepingItAfterAnAttemptDoesNotSayItWasNeverSent() throws {
        var meeting = meeting()
        try meeting.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        let sealed = try package(meeting).sealed()
        meeting.approval?.corePackage = sealed   // left the Mac; the receipt was never saved
        XCTAssertFalse(try XCTUnwrap(meeting.approval).canCancelSending)
        meeting.summaryDraft?.coreSummary = "Otro resumen."
        try meeting.approve(at: now.addingTimeInterval(5), coreChoice: .keepLocal)
        XCTAssertTrue(MeetingApprovalBar.statusText(try XCTUnwrap(meeting.approval)).contains("puede que Company OS"))
    }

    /// Given for good with the build before R15: no choice saved, a package prepared, its answer lost.
    @MainActor
    func testAnOlderApprovalWithAPackageDoesNotSayItWasNeverSent() throws {
        var meeting = meeting()
        var other = meeting
        try other.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        let sealed = try package(other).sealed()
        try meeting.approve(at: now)
        let untouched = try XCTUnwrap(meeting.approval)
        XCTAssertNil(untouched.coreChoice)
        XCTAssertTrue(MeetingApprovalBar.statusText(untouched).contains("no se ha enviado"))
        meeting.approval?.corePackage = sealed
        let pending = try XCTUnwrap(meeting.approval)
        XCTAssertNil(pending.mayBeInCore)
        XCTAssertFalse(MeetingApprovalBar.statusText(pending).contains("no se ha enviado"))
        XCTAssertTrue(MeetingApprovalBar.statusText(pending).contains("puede que Company OS"))
    }

    @MainActor
    func testAWaitingMeetingCanStillBeKept() throws {
        var meeting = meeting()
        try meeting.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        XCTAssertTrue(MeetingApprovalBar.statusText(try XCTUnwrap(meeting.approval), sending: false).contains("apagado"))
        try meeting.cancelSending(at: now.addingTimeInterval(1))
        XCTAssertTrue(meeting.isApproved)
        XCTAssertTrue(Meeting.awaitingCoreDelivery([meeting]).isEmpty)
        XCTAssertTrue(MeetingApprovalBar.statusText(try XCTUnwrap(meeting.approval)).contains("no se ha enviado"))
    }

    func testCorrectingTheOwnersAddressUnblocksTheQueue() async throws {
        let server = try FakeCoreServer()
        defer { server.stop() }
        var settings = CoreDeliverySettings()
        settings.isEnabled = true
        settings.intakeURL = server.url
        settings.connectionID = identity.connectionID
        settings.installationID = identity.installationID
        settings.ownerEmail = "equivocado@synthetic-tv.test"
        var first = meeting(daysAgo: 2), second = meeting()
        try first.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        try second.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        let store = SavedMeetings(), later = now.addingTimeInterval(2)
        await store.putIfMissing([first, second])
        func drain() async -> CoreDeliverySender.Report {
            var sender = CoreDeliverySender(settings: settings, keys: MemoryKeyStore(keys: [identity.connectionID: CoreDeliverySenderTests.token]),
                                            transport: URLSessionCoreIntakeTransport())
            sender.now = { later }
            return await sender.drain([first, second], store: store)
        }
        server.enqueue({ _ in FakeCoreServer.problem(422, "owner_not_participant") })
        let refused = await drain()
        XCTAssertEqual(refused.stop, .configuration(code: "owner_not_participant"))
        let waiting = await store.meeting(first.id)
        XCTAssertNil(waiting?.approval?.corePackage)
        settings.ownerEmail = identity.ownerEmail
        let sent = await drain()
        XCTAssertEqual(sent.sent, [first.id, second.id])
    }

    /// The other connection may have kept it and only the receipt was lost: Core compares the connection first.
    func testARefusalAfterChangingTheConnectionKeepsTheDoubt() async throws {
        let server = try FakeCoreServer()
        defer { server.stop() }
        var settings = CoreDeliverySettings()
        settings.isEnabled = true
        settings.intakeURL = server.url
        settings.connectionID = identity.connectionID
        settings.installationID = identity.installationID
        settings.ownerEmail = identity.ownerEmail
        var meeting = meeting()
        try meeting.approve(at: now, recordingNotified: true, coreChoice: .summaryOnly)
        let frozen = try package(meeting).sealed()
        meeting.approval?.corePackage = frozen
        let store = SavedMeetings(), later = now.addingTimeInterval(2)
        await store.putIfMissing([meeting])
        var sender = CoreDeliverySender(settings: settings, keys: MemoryKeyStore(keys: [identity.connectionID: CoreDeliverySenderTests.token]),
                                        transport: URLSessionCoreIntakeTransport())
        sender.now = { later }
        for _ in 0..<2 { server.enqueue({ _ in FakeCoreServer.problem(422, "approval_mismatch") }) }
        let report = await sender.drain([meeting], store: store)
        XCTAssertEqual(report.stop, .configuration(code: "approval_mismatch"))
        let stored = await store.meeting(meeting.id)
        var kept = try XCTUnwrap(stored)
        XCTAssertNil(kept.approval?.corePackage)
        XCTAssertEqual(meeting.approval?.keepingCoreDelivery(of: kept.approval).mayBeInCore, true, "a save from an older screen")
        try kept.cancelSending(at: later)
        let text = await MeetingApprovalBar.statusText(try XCTUnwrap(kept.approval))
        XCTAssertTrue(text.contains("puede que Company OS"), text)
    }
}
