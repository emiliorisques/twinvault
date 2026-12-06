import Foundation
import XCTest
@testable import TwinVault

/// Parity with Company OS Core's contract `coos-communication-package/1`, using the versioned copy
/// of Core's fixtures in `Tests/Fixtures/coos-communication-package-1/`.
final class CoreCommunicationPackageParityTests: XCTestCase {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/coos-communication-package-1", directoryHint: .isDirectory)

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appending(path: name))
    }

    struct Cases: Decodable {
        struct Case: Decodable {
            struct Expected: Decodable { let status: Int; let code: String? }
            let file: String
            let layer1: String
            let expected: Expected
            let manifest_sha256: String?
        }
        let contract: String
        let cases: [String: Case]
    }

    func testEveryFixtureGetsTheAnswerCoreExpects() throws {
        let cases = try JSONDecoder().decode(Cases.self, from: Self.fixture("cases.json"))
        XCTAssertEqual(cases.contract, "coos-communication-package/1")
        XCTAssertEqual(cases.cases.count, 6)
        for (name, item) in cases.cases.sorted(by: { $0.key < $1.key }) {
            let body = try Self.fixture(item.file)
            do {
                _ = try CorePackageValidator.validate(body: body)
                XCTAssertEqual(item.expected.status, 201, "\(name) was accepted")
            } catch let rejection as CorePackageRejection {
                XCTAssertEqual(rejection.status, item.expected.status, "\(name): \(rejection)")
                XCTAssertEqual(rejection.code, item.expected.code, "\(name): \(rejection)")
            }
            // Layer 1 alone accepts or rejects the same documents as the schema and Pydantic.
            let layer1: Bool = {
                guard let document = try? CoreJSON.parse(body) else { return false }
                return (try? CorePackageValidator.Structure.package(document)) != nil
            }()
            XCTAssertEqual(layer1, item.layer1 == "accept", "\(name) layer 1")
        }
    }

    func testDigestReproducesEveryVector() throws {
        let cases = try JSONDecoder().decode(Cases.self, from: Self.fixture("cases.json"))
        for (name, item) in cases.cases {
            guard let expected = item.manifest_sha256 else { continue }
            let document = try CoreJSON.parse(Self.fixture(item.file))
            XCTAssertEqual(try CoreCommunicationDigest.manifestSHA256(of: document), expected, name)
        }
    }

    func testCanonicalBytesAreThoseOfCoresCanonicalizer() throws {
        var document = try CoreJSON.parse(Self.fixture("valid.json"))
        guard case var .object(root) = document,
              case var .object(integrity)? = root["integrity"], case var .object(approval)? = root["approval"] else {
            return XCTFail("valid.json is an object")
        }
        integrity["manifest_sha256"] = .string(CoreCommunicationContract.zeroDigest)
        approval["approved_manifest_sha256"] = .string(CoreCommunicationContract.zeroDigest)
        root["integrity"] = .object(integrity)
        root["approval"] = .object(approval)
        document = .object(root)
        XCTAssertEqual(try document.canonicalBytes(), try Self.fixture("valid.canonical-zeroed.bin"))
    }

    func testSwiftEncoderReproducesTheValidFixture() throws {
        let original = try CoreJSON.parse(Self.fixture("valid.json"))
        let package = try CoreCommunicationPackage.decode(original)
        XCTAssertEqual(try package.json().canonicalBytes(), try original.canonicalBytes())

        // Sealing from zeroed digests gives the vector's digest and the same document.
        var zeroed = package
        zeroed.integrity.manifestSHA256 = CoreCommunicationContract.zeroDigest
        zeroed.approval.approvedManifestSHA256 = CoreCommunicationContract.zeroDigest
        let sealed = try zeroed.sealed()
        XCTAssertEqual(sealed.manifestSHA256, "b209a2a8d5c92e845e78ed252e8230ec65544fd66f57e6dccc90ae6cbb86f815")
        XCTAssertEqual(sealed.body, try original.canonicalBytes())
        XCTAssertEqual(sealed.idempotencyKey, "acb4437f-cea4-4040-a093-fe690cb1bbe5")
    }

    func testCanonicalStringEscapesMatchPython() throws {
        let value = CoreJSON.object([
            "b": .string("a\"b\\c/\u{08}\u{0C}\n\r\t\u{01}\u{1F}\u{7F}\u{2028}é🚀"),
            "a": .array([.integer(-3), .bool(true), .null]),
        ])
        let expected = "{\"a\":[-3,true,null],\"b\":\"a\\\"b\\\\c/\\b\\f\\n\\r\\t\\u0001\\u001f\u{7F}\u{2028}é🚀\"}"
        XCTAssertEqual(String(decoding: try value.canonicalBytes(), as: UTF8.self), expected)
    }

    func testParserFollowsCoresJSONRules() throws {
        XCTAssertEqual(try CoreJSON.parse(Data(#"{"k":"🚀 é"}"#.utf8))["k"], .string("🚀 é"))
        XCTAssertThrowsError(try CoreJSON.parse(Data(#"{"n":1.0}"#.utf8))) { XCTAssertEqual(($0 as? CorePackageRejection)?.code, "schema_invalid") }
        XCTAssertThrowsError(try CoreJSON.parse(Data(#"{"n":1e2}"#.utf8)))
        XCTAssertThrowsError(try CoreJSON.parse(Data(#"{"n":NaN}"#.utf8)))
        XCTAssertThrowsError(try CoreJSON.parse(Data(#"{"ñ":1}"#.utf8)))
        XCTAssertThrowsError(try CoreJSON.parse(Data(#"{"k":"\ud83d"}"#.utf8)))
        XCTAssertThrowsError(try CoreJSON.parse(Data([0x22, 0xFF, 0x22])))
        XCTAssertThrowsError(try CoreJSON.parse(Data("[1] x".utf8)))
        XCTAssertEqual(try CoreJSON.parse(Data(#" {"a" : [ 1 , 2 ] } "#.utf8)), .object(["a": .array([.integer(1), .integer(2)])]))
    }

    /// Mutations of the valid fixture that Core's layer 1 refuses (schema and Pydantic agree).
    func testStructureRefusesWhatTheSchemaRefuses() throws {
        let valid = try CoreJSON.parse(Self.fixture("valid.json"))
        func mutated(_ path: [String], _ value: CoreJSON?) -> CoreJSON {
            func apply(_ node: CoreJSON, _ rest: ArraySlice<String>) -> CoreJSON {
                guard let key = rest.first else { return value ?? .null }
                switch node {
                case var .object(members):
                    if rest.count == 1, value == nil { members[key] = nil } else { members[key] = apply(members[key] ?? .null, rest.dropFirst()) }
                    return .object(members)
                case var .array(items):
                    let i = Int(key)!
                    items[i] = apply(items[i], rest.dropFirst())
                    return .array(items)
                default:
                    return node
                }
            }
            return apply(valid, path[...])
        }
        let refused: [(String, CoreJSON)] = [
            ("major true", mutated(["schema", "major"], .bool(true))),
            ("transcript_included 0", mutated(["selection", "transcript_included"], .integer(0))),
            ("audio_included true", mutated(["selection", "audio_included"], .bool(true))),
            ("impossible date", mutated(["manifest", "created_at"], .string("2026-02-30T09:00:00Z"))),
            ("offset instead of Z", mutated(["manifest", "created_at"], .string("2026-12-01T10:00:00+00:00"))),
            ("uuid in braces", mutated(["manifest", "manifest_id"], .string("{c6268b1b-0b5d-40d0-abbd-b81439bd0482}"))),
            ("upper-case email", mutated(["payload", "participants", "0", "email"], .string("Owner@synthetic-coos.test"))),
            ("NFD title", mutated(["payload", "meeting", "title"], .string("Reunio\u{301}n"))),
            ("zero width in title", mutated(["payload", "meeting", "title"], .string("Reu\u{200B}nión"))),
            ("newline in commitment", mutated(["payload", "commitments", "0", "what"], .string("a\nb"))),
            ("seven summary lines", mutated(["payload", "summary", "line_count"], .integer(7))),
            ("missing owner role", mutated(["payload", "participants", "0", "role"], nil)),
            ("supersede without id", mutated(["supersession", "mode"], .string("supersede"))),
            ("id without supersede", mutated(["supersession", "supersedes_publication_id"], .string("83fb4614-b09a-4dff-a3f9-5aafaff33919"))),
            ("one category", mutated(["selection", "included_categories"], .array([.string("participants")]))),
            ("unknown fact field", mutated(["payload", "facts", "0", "verified"], .bool(true))),
        ]
        for (name, document) in refused {
            XCTAssertThrowsError(try CorePackageValidator.Structure.package(document), name) {
                XCTAssertEqual(($0 as? CorePackageRejection)?.code, "schema_invalid", name)
            }
        }
        // Upper-case UUIDs are admitted (Swift writes them so).
        XCTAssertNoThrow(try CorePackageValidator.Structure.package(
            mutated(["manifest", "manifest_id"], .string("C6268B1B-0B5D-40D0-ABBD-B81439BD0482"))
        ))
    }

    /// Python's ints are unbounded: Core parses, digests and compares them exactly (Codex r1 P3).
    func testIntegersBeyondInt64AreKeptExactly() throws {
        let big = "100000000000000000000"
        XCTAssertEqual(try CoreJSON.parse(Data("[\(big),-\(big)]".utf8)), .array([.bigInteger(big), .bigInteger("-" + big)]))
        XCTAssertEqual(try CoreJSON.parse(Data("[\(big)]".utf8)).canonicalBytes(), Data("[\(big)]".utf8))
        XCTAssertNoThrow(try CoreJSON.parse(Data(String(repeating: "9", count: 4300).utf8)))
        XCTAssertThrowsError(try CoreJSON.parse(Data(String(repeating: "9", count: 4301).utf8)))   // Python's digit limit

        // Digests from Python (json.dumps sort_keys, zeroed fields) for the valid fixture with a huge locator.
        let valid = try CoreJSON.parse(Self.fixture("valid.json"))
        func setting(_ node: CoreJSON, _ path: ArraySlice<String>, _ value: CoreJSON) -> CoreJSON {
            guard let key = path.first else { return value }
            switch node {
            case var .object(members):
                members[key] = setting(members[key] ?? .null, path.dropFirst(), value)
                return .object(members)
            case var .array(items):
                let i = Int(key)!
                items[i] = setting(items[i], path.dropFirst(), value)
                return .array(items)
            default:
                return node
            }
        }
        func withLocator(_ start: String, _ end: String, digest: String) -> CoreJSON {
            var document = setting(valid, ["payload", "facts", "0", "locator", "start_ms"], .bigInteger(start))
            document = setting(document, ["payload", "facts", "0", "locator", "end_ms"], .bigInteger(end))
            document = setting(document, ["integrity", "manifest_sha256"], .string(digest))
            return setting(document, ["approval", "approved_manifest_sha256"], .string(digest))
        }
        let ascending = "7776feb22a22fc624ba04b33a6919dc3f164a1b3749e95fa5e28b1189f50304b"
        let descending = "51dcbb4c7d2d10343442b7de505a79d86661e6384aedd35acde37fe411fed390"
        let accepted = withLocator(big, "100000000000000000001", digest: ascending)
        XCTAssertEqual(try CoreCommunicationDigest.manifestSHA256(of: accepted), ascending)
        XCTAssertNoThrow(try CorePackageValidator.validate(body: accepted.canonicalBytes()))
        // end < start, both beyond Int64: clamping would hide it; the exact comparison does not.
        let refused = withLocator("100000000000000000001", big, digest: descending)
        XCTAssertEqual(try CoreCommunicationDigest.manifestSHA256(of: refused), descending)
        XCTAssertThrowsError(try CorePackageValidator.validate(body: refused.canonicalBytes())) {
            XCTAssertEqual(($0 as? CorePackageRejection)?.code, "fact_invalid")
        }
        // Where the schema has a maximum (or a constant), a huge value is refused.
        XCTAssertThrowsError(try CorePackageValidator.Structure.integer(.bigInteger(big), min: 1, max: 6, "/x"))
        XCTAssertThrowsError(try CorePackageValidator.Structure.integer(.bigInteger("-" + big), min: 0, "/x"))
        XCTAssertEqual(CoreJSON.compareIntegers(.integer(-1), .bigInteger("-" + big)), .orderedDescending)
        XCTAssertEqual(CoreJSON.compareIntegers(.integer(0), .integer(0)), .orderedSame)
    }

    /// `approval.subject` is checked with Python's `uuid.UUID(text)`; expectations from Python 3.14.
    func testConnectionSubjectIsParsedAsPythonDoes() {
        let cases: [(String, Bool)] = [
            ("3737a5892d2c4517bce4a3cc31f5b419", true),
            ("3737A5892D2C4517BCE4A3CC31F5B419", true),
            ("{3737a5892d2c4517bce4a3cc31f5b419}", true),
            ("urn:uuid:3737a5892d2c4517bce4a3cc31f5b419", true),
            ("uuid:{3737a5892d2c4517bce4a3cc31f5b419}", true),
            ("0x37a5892d2c4517bce4a3cc31f5b419", true),
            ("+737a5892d2c4517bce4a3cc31f5b419", true),
            (" 737a5892d2c4517bce4a3cc31f5b41 ", true),
            ("37_7a5892d2c4517bce4a3cc31f5b419", true),
            ("3__7a5892d2c4517bce4a3cc31f5b419", false),
            ("_737a5892d2c4517bce4a3cc31f5b419", false),
            ("3737a5892d2c4517bce4a3cc31f5b41_", false),
            ("0x_7a5892d2c4517bce4a3cc31f5b419", true),
            ("{{3737a5892d2c4517bce4a3cc31f5b419}}", true),
            ("3737a5892d2c4517bce4a3cc31f5b419urn:", true),
            ("٣737a5892d2c4517bce4a3cc31f5b419", true),
            ("3737a5892d2c4517bce4a3cc31f5b41g", false),
            ("3737a5892d2c4517bce4a3cc31f5b41", false),
            ("+-37a5892d2c4517bce4a3cc31f5b419", false),
            ("0X37a5892d2c4517bce4a3cc31f5b419", true),
            ("\t737a5892d2c4517bce4a3cc31f5b419", true),
            ("ur-n:3737a5892d2c4517bce4a3cc31f5b419", false),
            ("37a5-892d2d2c4517bce4a3cc31f5b419", true),
            ("3737a589-2d2c-4517-bce4-a3cc31f5b419", true),
        ]
        for (subject, python) in cases {
            XCTAssertEqual(CoreText.isPythonUUID(subject), python, subject)
        }
    }

    func testIdempotencyHeaderIsComparedAsAUUID() throws {
        let body = try Self.fixture("valid.json")
        XCTAssertNoThrow(try CorePackageValidator.validate(body: body, idempotencyHeader: "ACB4437F-CEA4-4040-A093-FE690CB1BBE5"))
        XCTAssertThrowsError(try CorePackageValidator.validate(body: body, idempotencyHeader: UUID().uuidString)) {
            XCTAssertEqual(($0 as? CorePackageRejection)?.code, "idempotency_header_mismatch")
        }
    }
}

final class CoreCommunicationPackageBuilderTests: XCTestCase {
    let identity = CorePackageIdentity(
        connectionID: UUID(uuidString: "3737A589-2D2C-4517-BCE4-A3CC31F5B419")!,
        installationID: "twinvault-test-installation", ownerEmail: "Owner@Synthetic-TV.test", producerVersion: "0.9.0"
    )
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func approvedMeeting(notes: [String] = [], emails: [String] = [], at date: Date = Date(timeIntervalSince1970: 1_000)) -> Meeting {
        var meeting = reviewFixture()
        meeting.endDate = meeting.startDate.addingTimeInterval(1_800)
        meeting.attendeeEmails = emails
        meeting.notes = notes.enumerated().map {
            MeetingNote(meetingID: meeting.id, text: $0.element, createdAt: Date(timeIntervalSince1970: Double($0.offset)))
        }
        meeting.processingState = .readyForReview(warnings: [])
        try! meeting.approve(at: date)
        return meeting
    }

    func testApprovedMeetingBecomesAPackageCoreAccepts() throws {
        let meeting = Self.approvedMeeting(emails: ["ana@cliente-tv.test", "OWNER@synthetic-tv.test", "bad address", "Luis@Cliente-TV.test"])
        let package = try CoreCommunicationPackageBuilder(identity: identity).build(meeting: meeting, now: now)
        let sealed = try package.sealed()
        let result = try CorePackageValidator.validate(body: sealed.body, idempotencyHeader: sealed.idempotencyKey)
        XCTAssertEqual(result.manifestSHA256, sealed.manifestSHA256)

        XCTAssertEqual(package.payload.participants.map(\.role), ["owner", "attendee", "attendee"])
        XCTAssertEqual(package.payload.participants.map(\.email), ["owner@synthetic-tv.test", "ana@cliente-tv.test", "luis@cliente-tv.test"])
        XCTAssertEqual(package.approval.subject, "3737a589-2d2c-4517-bce4-a3cc31f5b419")
        XCTAssertEqual(package.origin.conversationID, meeting.id.uuidString.lowercased())
        XCTAssertEqual(package.payload.meeting.captureMode, "microphone")
        XCTAssertEqual(package.payload.meeting.recordingNotice, "unknown")
        XCTAssertEqual(package.payload.meeting.language, "en")   // one es and one en segment: ties go to the first code alphabetically
        XCTAssertEqual(package.healthCheck.status, "passed")
        XCTAssertEqual(package.selection.includedCategories, ["meeting_metadata", "participants"])
        XCTAssertEqual(package.supersession.mode, "none")

        // The reviewed transcript is referenced by its certified fingerprint only.
        let attestation = try XCTUnwrap(meeting.transcriptReviewAttestations.first)
        XCTAssertEqual(package.content.transcriptRef.contentSHA256, attestation.contentSHA256)
        XCTAssertEqual(package.content.transcriptRef.reviewAttestationID, attestation.id.uuidString.lowercased())
        let text = String(decoding: sealed.body, as: UTF8.self)
        XCTAssertFalse(text.contains("Primera frase"))
        XCTAssertFalse(text.contains("Second sentence"))
        XCTAssertFalse(text.contains("fixture.m4a"))
    }

    func testSummaryOnlyWithRecordingNoticeAndWhenNotesFit() throws {
        let builder = CoreCommunicationPackageBuilder(identity: identity)
        let meeting = Self.approvedMeeting(notes: ["Acuerdo: piloto en enero ✅", "  ", "Siguiente: propuesta"])
        XCTAssertNil(try builder.build(meeting: meeting, now: now).payload.summary)

        let notified = try builder.build(meeting: meeting, now: now, recordingNotice: .notified)
        XCTAssertEqual(notified.payload.summary, .init(text: "Acuerdo: piloto en enero ✅\nSiguiente: propuesta", lineCount: 2))
        XCTAssertEqual(notified.selection.includedCategories, ["meeting_metadata", "participants", "summary"])
        XCTAssertNoThrow(try CorePackageValidator.validate(body: notified.sealed().body))

        let long = Self.approvedMeeting(notes: (1...7).map { "línea \($0)" })
        XCTAssertNil(try builder.build(meeting: long, now: now, recordingNotice: .notified).payload.summary)
    }

    func testTheRecordingNoticeIsTheOneStoredInTheApproval() throws {
        let builder = CoreCommunicationPackageBuilder(identity: identity)
        var meeting = Self.approvedMeeting(notes: ["Acuerdo: piloto en enero"])
        meeting.approval = nil
        try meeting.approve(at: Date(timeIntervalSince1970: 1_000), recordingNotified: true)
        XCTAssertEqual(meeting.approval?.recordingNotified, true)
        let package = try builder.build(meeting: meeting, now: now)
        XCTAssertEqual(package.payload.meeting.recordingNotice, "notified")
        XCTAssertNotNil(package.payload.summary)

        // Not stated in the approval (or stated as not notified): unknown, and no minutes.
        for stated in [false, nil] as [Bool?] {
            var other = Self.approvedMeeting(notes: ["Acuerdo: piloto en enero"])
            other.approval = nil
            try other.approve(at: Date(timeIntervalSince1970: 1_000), recordingNotified: stated)
            let built = try builder.build(meeting: other, now: now)
            XCTAssertEqual(built.payload.meeting.recordingNotice, "unknown")
            XCTAssertNil(built.payload.summary)
        }
    }

    func testCommitmentsNeedTheirCounterpart() throws {
        let meeting = Self.approvedMeeting(emails: ["ana@cliente-tv.test"])
        let package = try CoreCommunicationPackageBuilder(identity: identity).build(
            meeting: meeting, now: now,
            commitments: [
                .init(side: .ours, what: "Enviar propuesta", dueOn: Date(timeIntervalSince1970: 1_800_086_400)),
                .init(side: .theirs, what: "Confirmar presupuesto", counterpartEmail: "ana@cliente-tv.test"),
                .init(side: .theirs, what: "Sin responsable conocido", counterpartEmail: "nadie@otro.test"),
            ]
        )
        XCTAssertEqual(package.payload.commitments.map(\.what), ["Enviar propuesta", "Confirmar presupuesto"])
        XCTAssertEqual(package.payload.commitments[0].assigneeEmail, "owner@synthetic-tv.test")
        XCTAssertEqual(package.payload.commitments[0].dueOn, "2027-01-16")
        XCTAssertEqual(package.payload.commitments[1].counterpartRef, package.payload.participants[1].participantRef)
        XCTAssertNoThrow(try CorePackageValidator.validate(body: package.sealed().body))
    }

    func testReapprovalAfterSendingSupersedesCoresVersion() throws {
        var meeting = Self.approvedMeeting()
        let head = UUID()
        meeting.approval?.coreDelivery = .sent
        meeting.approval?.corePublicationID = head
        meeting.notes.append(MeetingNote(meetingID: meeting.id, text: "corrección"))
        try meeting.approve(at: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(meeting.approval?.coreDelivery, .pending)
        XCTAssertNil(meeting.approval?.corePackage)
        let package = try CoreCommunicationPackageBuilder(identity: identity).build(meeting: meeting, now: now)
        XCTAssertEqual(package.supersession, .init(mode: "supersede", supersedesPublicationID: head.uuidString.lowercased()))
        XCTAssertNoThrow(try CorePackageValidator.validate(body: package.sealed().body))
    }

    func testTwoCertifiedChannelsGiveOneStableCompositeReference() throws {
        var meeting = reviewFixture()
        let systemRecording = AudioRecordingReference(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000202")!, meetingID: meeting.id,
            relativePath: "system.m4a", channel: .systemAudio, meetingTimelineOffset: 0
        )
        let transcriptionID = UUID(uuidString: "00000000-0000-0000-0000-000000000203")!
        let segment = TranscriptSegment(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000204")!, meetingID: meeting.id,
            transcriptionID: transcriptionID, transcriptionVersion: 1, sequenceNumber: 0, startTime: 5, endTime: 6,
            text: "Otra voz", sourceRecordingID: systemRecording.id, providerIdentifier: "test.provider", localeIdentifier: "es-ES"
        )
        meeting.audioRecordings.append(systemRecording)
        meeting.transcriptSegments.append(segment)
        meeting.transcriptionVersions.append(TranscriptionVersion(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000205")!, transcriptionID: transcriptionID,
            meetingID: meeting.id, sourceRecordingID: systemRecording.id, version: 1, status: .completed, segments: [segment]
        ))
        meeting.processingState = .readyForReview(warnings: [
            .init(kind: .diarizationUnavailable, stage: nil, message: "sin voces"),
            .init(kind: .diarizationUnavailable, stage: nil, message: "otra vez"),
        ])
        try meeting.approve(at: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(meeting.transcriptReviewAttestations.count, 2)

        let builder = CoreCommunicationPackageBuilder(identity: identity)
        let first = try builder.build(meeting: meeting, now: now)
        let again = try builder.build(meeting: meeting, now: now)
        XCTAssertEqual(first.content.transcriptRef, again.content.transcriptRef)
        XCTAssertEqual(first.payload.meeting.captureMode, "multi_channel")
        XCTAssertEqual(first.payload.meeting.language, "es")
        XCTAssertEqual(first.healthCheck.status, "passed_with_warnings")
        XCTAssertEqual(first.healthCheck.findings, [.init(code: "twinvault_diarization_unavailable", severity: "warning", acceptedForPublication: true)])
        XCTAssertFalse(meeting.transcriptReviewAttestations.map { $0.id.uuidString.lowercased() }
            .contains(first.content.transcriptRef.reviewAttestationID))
        XCTAssertNoThrow(try CorePackageValidator.validate(body: first.sealed().body))
    }

    func testWhatCannotBeBuiltSaysWhy() throws {
        let builder = CoreCommunicationPackageBuilder(identity: identity)
        var notApproved = reviewFixture()
        notApproved.processingState = .readyForReview(warnings: [])
        XCTAssertThrowsError(try builder.build(meeting: notApproved, now: now)) { XCTAssertEqual($0 as? CorePackageBuildError, .notApproved) }

        var notesOnly = Meeting(title: "Solo notas", notes: [], status: .completed)
        notesOnly.notes = [MeetingNote(meetingID: notesOnly.id, text: "nota")]
        try notesOnly.approve()
        XCTAssertThrowsError(try builder.build(meeting: notesOnly, now: now)) {
            XCTAssertEqual($0 as? CorePackageBuildError, .noCertifiedTranscript)
        }

        // The package only comes from what the approval covers: a changed attendee list voids it.
        var changed = Self.approvedMeeting(emails: ["ana@cliente-tv.test"])
        changed.attendeeEmails.append("nuevo@cliente-tv.test")
        XCTAssertThrowsError(try builder.build(meeting: changed, now: now)) { XCTAssertEqual($0 as? CorePackageBuildError, .notApproved) }

        let bad = CoreCommunicationPackageBuilder(identity: .init(connectionID: UUID(), installationID: "twinvault-x-1", ownerEmail: "no es correo"))
        XCTAssertThrowsError(try bad.build(meeting: Self.approvedMeeting(), now: now)) {
            XCTAssertEqual($0 as? CorePackageBuildError, .invalidOwnerEmail)
        }
    }
}
