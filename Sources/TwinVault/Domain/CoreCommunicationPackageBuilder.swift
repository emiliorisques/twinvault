import CryptoKit
import Foundation

/// Who sends: fixed by the Core connection Emilio opens on the web (not secret).
struct CorePackageIdentity: Equatable, Sendable {
    /// `connection_id` of the Core source connection: the approval's subject.
    let connectionID: UUID
    /// Opaque id of this TwinVault installation; Core pins it to the connection.
    let installationID: String
    /// The owner's address in Core: must be one of the addresses declared on connecting.
    let ownerEmail: String
    var producerVersion: String = CorePackageIdentity.appVersion

    static var appVersion: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        return Patterns.producerVersion.matches(raw) ? raw : "0.0.0"
    }
}

enum CorePackageBuildError: Error, Equatable, Sendable {
    case notApproved
    /// No transcript certified intact: the contract needs one reviewed transcript reference.
    case noCertifiedTranscript
    case invalidOwnerEmail
    case invalidInstallationID
    /// Longer than 12 hours or ending before it starts (Core: `meeting_invalid`).
    case invalidMeetingTimes

    /// Shown in the meeting as the reason it was not sent.
    var code: String {
        switch self {
        case .notApproved: "local_not_approved"
        case .noCertifiedTranscript: "local_no_certified_transcript"
        case .invalidOwnerEmail: "local_owner_email_invalid"
        case .invalidInstallationID: "local_installation_invalid"
        case .invalidMeetingTimes: "meeting_invalid"
        }
    }
}

/// Builds `coos-communication-package/1` from a meeting given for good.
///
/// What goes (Emilio, 6 Dec): the minutes, attendees with their e-mails and tasks. The company is
/// not a field of the contract: Core infers it from the linked attendees (§9.4). Never the audio,
/// the transcript or a fragment of it: only the fingerprint of the reviewed transcript.
struct CoreCommunicationPackageBuilder: Sendable {
    enum RecordingNotice: String, Sendable { case notified, unknown }

    static let rulesVersion = "twinvault-core-package-1"
    static let healthPolicyVersion = "twinvault-hc-1"

    let identity: CorePackageIdentity

    /// - Parameters:
    ///   - recordingNotice: whether the attendees were told the meeting was recorded. Nil (the
    ///     normal case) uses what the owner stated in this approval (`recordingNotified`); an
    ///     approval without it is `unknown`, and with `unknown` Core does not admit a summary.
    ///   - commitments: tasks from the meeting. TwinVault has no task list of its own yet.
    func build(
        meeting: Meeting,
        now: Date,
        manifestID: UUID = UUID(),
        idempotencyKey: UUID = UUID(),
        recordingNotice: RecordingNotice? = nil,
        commitments: [CoreCommitmentDraft] = []
    ) throws -> CoreCommunicationPackage {
        guard case let .approved(approval) = meeting.approvalState else { throw CorePackageBuildError.notApproved }
        let ownerEmail = identity.ownerEmail.lowercased()
        guard CoreText.isContractEmail(ownerEmail) else { throw CorePackageBuildError.invalidOwnerEmail }
        guard Patterns.installation.matches(identity.installationID) else { throw CorePackageBuildError.invalidInstallationID }
        let reviewed = try Self.reviewedTranscript(of: meeting)

        let end = meeting.endDate ?? meeting.startDate
        guard end >= meeting.startDate,
              end.timeIntervalSince(meeting.startDate) <= CoreCommunicationContract.maxMeetingDuration else {
            throw CorePackageBuildError.invalidMeetingTimes
        }

        let recordingNotice = recordingNotice ?? (approval.recordingNotified == true ? .notified : .unknown)
        let participants = Self.participants(meeting: meeting, ownerEmail: ownerEmail)
        var summary = recordingNotice == .notified ? CoreSummaryDraft.fromNotes(meeting.notes).map {
            CoreCommunicationPackage.Summary(text: $0.text, lineCount: Int64($0.lineCount))
        } : nil
        if summary?.text.isEmpty == true { summary = nil }
        var items = Self.commitments(commitments, meeting: meeting, participants: participants, ownerEmail: ownerEmail)
        // «Solo el resumen»: the owner chose it, so it goes whole or not at all (never without the summary).
        var only: CoreSummaryOnly?
        if approval.coreChoice == .summaryOnly {
            guard recordingNotice == .notified else { throw CoreSummaryOnly.Issue.noticeMissing }
            let content = try CoreSummaryOnly.content(of: meeting, now: now)
            summary = .init(text: content.summary, lineCount: Int64(content.lineCount), origin: content.origin, modelCode: content.modelCode)
            items = content.tasks.enumerated().map { index, task in
                .init(itemRef: Self.derivedUUID("task:\(index):" + task.what, [meeting.id]), side: "unassigned", what: task.what, dueOn: nil,
                      assigneeEmail: nil, counterpartRef: nil, ownerLabel: task.owner, dueText: task.due)
            }
            only = content
        }

        var categories = ["meeting_metadata", "participants"]
        if summary != nil { categories.append("summary") }
        if only?.topics.isEmpty == false { categories.append("topics") }
        if !items.isEmpty { categories.append("commitments") }

        let captureMode = Self.captureMode(meeting: meeting, versions: reviewed.versions)
        let warnings: [MeetingProcessingWarning] = {
            if case let .readyForReview(list) = meeting.processingState { return list }
            return []
        }()
        let findings = Self.findings(warnings)
        let title = CoreText.prefix(CoreText.cleaned(meeting.title), scalars: CoreCommunicationContract.maxTitleLength)
        let ref = reviewed.ref
        let attestation = ref.reviewAttestationID

        var package = CoreCommunicationPackage(
            manifest: .init(
                manifestID: manifestID.uuidString.lowercased(), createdAt: CoreStamp.string(now),
                producerVersion: identity.producerVersion, idempotencyKey: idempotencyKey.uuidString.lowercased()
            ),
            origin: .init(
                installationID: identity.installationID,
                localWorkspaceID: meeting.workspaceID.uuidString.lowercased(),
                conversationID: meeting.id.uuidString.lowercased()
            ),
            content: .init(transcriptRef: ref),
            review: .init(localDeclaration: .init(attestationID: attestation, reviewedAt: CoreStamp.string(reviewed.reviewedAt))),
            healthCheck: .init(
                status: findings.isEmpty ? "passed" : "passed_with_warnings",
                policyVersion: Self.healthPolicyVersion, findings: findings,
                binding: .init(contentSHA256: ref.contentSHA256, reviewAttestationID: attestation)
            ),
            approval: .init(
                subject: identity.connectionID.uuidString.lowercased(), approvedAt: CoreStamp.string(approval.approvedAt),
                approvedManifestSHA256: CoreCommunicationContract.zeroDigest
            ),
            provenance: .init(
                captureMode: captureMode, modelCode: Self.modelCode(reviewed.versions), templateCode: nil,
                rulesVersion: Self.rulesVersion,
                derivedFrom: .init(transcriptVersionID: ref.transcriptVersionID, reviewAttestationID: attestation)
            ),
            selection: .init(includedCategories: categories),
            integrity: .init(manifestSHA256: CoreCommunicationContract.zeroDigest),
            payload: .init(
                meeting: .init(
                    title: title.isEmpty ? nil : title,
                    startedAt: CoreStamp.string(meeting.startDate), endedAt: CoreStamp.string(end),
                    language: Self.language(reviewed.versions), calendarUIDSHA256: nil,
                    captureMode: captureMode, recordingNotice: recordingNotice.rawValue
                ),
                participants: participants, summary: summary, commitments: items, facts: []
            )
        )
        if let only {
            package.schema.minor = CoreCommunicationContract.summaryOnlyMinor
            package.selection.detail = CoreCommunicationContract.summaryOnlyDetail
            package.payload.topics = only.topics.isEmpty ? nil : only.topics
        }
        if let head = approval.supersedesCorePublicationID {
            package.supersession = .init(mode: "supersede", supersedesPublicationID: head.uuidString.lowercased())
        }
        return package
    }

    // MARK: Transcript reference

    struct ReviewedTranscript {
        let ref: CoreCommunicationPackage.TranscriptRef
        let versions: [TranscriptionVersion]
        let reviewedAt: Date
    }

    /// The certified transcript behind the approval. With one channel it is that attestation.
    /// With two (microphone and system audio, each certified on its own) the contract's single
    /// reference is a composite: see docs/core-paquete-discrepancias.md, D2.
    static func reviewedTranscript(of meeting: Meeting) throws -> ReviewedTranscript {
        let latest = Dictionary(grouping: meeting.transcriptionVersions, by: \.transcriptionID)
            .compactMap { $0.value.max { $0.version < $1.version } }
            .filter { $0.status == .completed || $0.status == .reviewed }
        var pairs: [(TranscriptionVersion, TranscriptReviewAttestation)] = []
        for version in latest {
            switch meeting.transcriptReviewIntegrity(for: version) {
            case let .intact(attestation): pairs.append((version, attestation))
            case .changed: throw CorePackageBuildError.noCertifiedTranscript
            case .notCertified: if !version.segments.isEmpty { throw CorePackageBuildError.noCertifiedTranscript }
            }
        }
        guard !pairs.isEmpty else { throw CorePackageBuildError.noCertifiedTranscript }
        pairs.sort { $0.0.transcriptionID.uuidString < $1.0.transcriptionID.uuidString }
        let reviewedAt = pairs.map(\.1.certifiedAt).max()!
        if pairs.count == 1 {
            let (version, attestation) = pairs[0]
            return ReviewedTranscript(
                ref: .init(
                    transcriptID: version.transcriptionID.uuidString.lowercased(),
                    transcriptVersionID: version.id.uuidString.lowercased(),
                    transcriptVersion: Int64(attestation.transcriptionVersion),
                    contentRevision: Int64(attestation.reviewContentRevision),
                    contentSHA256: attestation.contentSHA256,
                    reviewAttestationID: attestation.id.uuidString.lowercased()
                ),
                versions: [version], reviewedAt: reviewedAt
            )
        }
        let composite = "twinvault-composite-transcript-v1\n" + pairs.map {
            "\($0.0.transcriptionID.uuidString.lowercased()):\($0.1.contentSHA256)"
        }.joined(separator: "\n")
        return ReviewedTranscript(
            ref: .init(
                transcriptID: derivedUUID("transcript", [meeting.id] + pairs.map(\.0.transcriptionID)),
                transcriptVersionID: derivedUUID("transcript-version", pairs.map(\.0.id)),
                transcriptVersion: Int64(pairs.map(\.1.transcriptionVersion).max()!),
                contentRevision: Int64(pairs.map(\.1.reviewContentRevision).reduce(0, +)),
                contentSHA256: sha256Hex(Data(composite.utf8)),
                reviewAttestationID: derivedUUID("attestation", pairs.map(\.1.id))
            ),
            versions: pairs.map(\.0), reviewedAt: reviewedAt
        )
    }

    // MARK: Participants and commitments

    static func participantRef(meetingID: UUID, email: String) -> String {
        derivedUUID("participant:" + email, [meetingID])
    }

    /// The owner first, then the calendar attendees with a valid address (at most 49 more).
    /// Names are not sent: TwinVault does not know which name goes with which address.
    static func participants(meeting: Meeting, ownerEmail: String) -> [CoreCommunicationPackage.Participant] {
        var result = [CoreCommunicationPackage.Participant(
            participantRef: participantRef(meetingID: meeting.id, email: ownerEmail), role: "owner", email: ownerEmail
        )]
        let others = AttendeeEmail.normalized(meeting.attendeeEmails)
            .filter { $0 != ownerEmail && CoreText.isContractEmail($0) }
            .prefix(CoreCommunicationContract.maxParticipants - 1)
        for email in others {
            result.append(.init(participantRef: participantRef(meetingID: meeting.id, email: email), role: "attendee", email: email))
        }
        return result
    }

    static func commitments(
        _ drafts: [CoreCommitmentDraft], meeting: Meeting,
        participants: [CoreCommunicationPackage.Participant], ownerEmail: String
    ) -> [CoreCommunicationPackage.Commitment] {
        var result: [CoreCommunicationPackage.Commitment] = []
        for (index, draft) in drafts.enumerated() {
            let what = CoreText.prefix(CoreText.cleaned(draft.what), scalars: CoreCommunicationContract.maxCommitmentLength)
            guard !what.isEmpty, result.count < CoreCommunicationContract.maxCommitments else { continue }
            let item = derivedUUID("commitment:\(index):" + what, [meeting.id])
            let due = draft.dueOn.map(CoreStamp.day)
            switch draft.side {
            case .ours:
                let assignee = draft.counterpartEmail?.lowercased() ?? ownerEmail
                result.append(.init(itemRef: item, side: "ours", what: what, dueOn: due,
                                    assigneeEmail: CoreText.isContractEmail(assignee) ? assignee : nil, counterpartRef: nil))
            case .theirs:
                // «theirs» needs the attendee who owes it; without one it cannot go (no forcing).
                guard let email = draft.counterpartEmail?.lowercased(),
                      let ref = participants.first(where: { $0.email == email })?.participantRef else { continue }
                result.append(.init(itemRef: item, side: "theirs", what: what, dueOn: due, assigneeEmail: nil, counterpartRef: ref))
            }
        }
        return result
    }

    // MARK: Small mappings

    static func captureMode(meeting: Meeting, versions: [TranscriptionVersion]) -> String {
        if meeting.importedSource != nil { return "imported_transcript" }
        let ids = Set(versions.map(\.sourceRecordingID))
        let channels = Set(meeting.audioRecordings.filter { ids.contains($0.id) }.map(\.channel))
        switch (channels.contains(.microphone), channels.contains(.systemAudio)) {
        case (true, true): return "multi_channel"
        case (false, true): return "system_audio"
        default: return "microphone"
        }
    }

    /// Most frequent language of the reviewed segments («es-ES» → «es»), or nil.
    static func language(_ versions: [TranscriptionVersion]) -> String? {
        let codes = versions.flatMap(\.segments).compactMap { segment -> String? in
            guard let locale = segment.localeIdentifier else { return nil }
            let code = String(locale.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "").lowercased()
            return Patterns.language.matches(code) ? code : nil
        }
        let counts = Dictionary(codes.map { ($0, 1) }, uniquingKeysWith: +)
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
    }

    /// Local engines that produced the reviewed text («whisperkit:parakeet»), or nil.
    static func modelCode(_ versions: [TranscriptionVersion]) -> String? {
        let providers = Set(versions.flatMap(\.segments).compactMap(\.providerIdentifier)).sorted()
        let cleaned = providers.map { provider in
            String(provider.unicodeScalars.map { scalar -> Character in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
                    ? Character(scalar) : "-"
            })
        }
        let joined = CoreText.prefix(cleaned.joined(separator: ":"), scalars: 100)
        return joined.isEmpty ? nil : joined
    }

    /// Processing warnings the owner saw when giving the meeting for good: accepted.
    /// `summaryUnavailable` is left out: it is about the local summary draft, which is not part of
    /// the package (see the doc, «Qué cubre la aprobación»), not about the certified transcript.
    static func findings(_ warnings: [MeetingProcessingWarning]) -> [CoreCommunicationPackage.Finding] {
        var seen = Set<String>()
        var result: [CoreCommunicationPackage.Finding] = []
        for warning in warnings where !excludedWarningKinds.contains(warning.kind) {
            let code = "twinvault_" + snakeCase(warning.kind.rawValue)
            guard seen.insert(code).inserted, result.count < CoreCommunicationContract.maxFindings else { continue }
            result.append(.init(code: code, severity: "warning", acceptedForPublication: true))
        }
        return result
    }

    /// Warnings about local-only machinery, never sent as findings.
    static let excludedWarningKinds: Set<MeetingProcessingWarning.Kind> = [.summaryUnavailable]

    static func snakeCase(_ camel: String) -> String {
        var out = ""
        for character in camel {
            if character.isUppercase { out += "_" + character.lowercased() } else { out.append(character) }
        }
        return out
    }

    /// A stable UUID (version 5 layout) from a label and ids, so rebuilding a package for the
    /// same meeting gives the same participant and item references.
    static func derivedUUID(_ label: String, _ ids: [UUID]) -> String {
        let source = "twinvault-core-package:" + label + ":" + ids.map { $0.uuidString.lowercased() }.joined(separator: ",")
        var bytes = Array(SHA256.hash(data: Data(source.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuid = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return uuid.uuidString.lowercased()
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A task to send with the meeting. Not produced by TwinVault yet (no task list); the builder
/// accepts them so the contract side is ready.
struct CoreCommitmentDraft: Equatable, Sendable {
    enum Side: Sendable { case ours, theirs }
    let side: Side
    let what: String
    var dueOn: Date?
    /// «ours»: who in the team does it (default: the owner). «theirs»: the attendee who owes it.
    var counterpartEmail: String?
}

/// The minutes in Core's shape: 1 to 6 lines, at most 1200 characters.
struct CoreSummaryDraft: Equatable, Sendable {
    let text: String
    let lineCount: Int

    /// The owner's notes as the summary, only when they already fit; nothing is cut or rewritten
    /// (no AI and no silent truncation). See docs/core-paquete-discrepancias.md, D1.
    static func fromNotes(_ notes: [MeetingNote]) -> CoreSummaryDraft? {
        let joined = notes.sorted { $0.createdAt < $1.createdAt }.map(\.text).joined(separator: "\n")
        let lines = CoreText.cleaned(joined, newline: true)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard (1...CoreCommunicationContract.maxSummaryLines).contains(lines.count) else { return nil }
        let text = lines.joined(separator: "\n")
        guard text.unicodeScalars.count <= CoreCommunicationContract.maxSummaryLength, CoreText.isClean(text, newline: true) else {
            return nil
        }
        return CoreSummaryDraft(text: text, lineCount: lines.count)
    }
}
