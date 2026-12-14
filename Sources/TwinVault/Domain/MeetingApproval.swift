import Foundation

/// The owner's «Dar por buena» on a meeting (6 Dec): one action that marks the
/// meeting as reviewed, certifies the transcript content they saw and leaves
/// the meeting ready to be sent to Company OS Core.
///
/// Simplified design: Core is the team's own server, so an approved meeting is
/// sent automatically once the Core intake exists, with no further approval.
/// What goes there is the minutes, attendees with their e-mails, company and
/// tasks; never the audio or the full transcript.
struct MeetingApproval: Codable, Equatable, Sendable {
    enum CoreDelivery: String, Codable, Sendable {
        /// Waiting for the Core sender (off until it is configured) or for Core.
        case pending
        /// Core confirmed it with a receipt for exactly this package.
        case sent
        /// Core (or TwinVault's own copy of Core's checks) refused the content of
        /// this package: it is not sent again as it is. Changing the meeting and
        /// approving it again sends a new one. The reason is in `coreRejection`.
        case rejected
        /// Core holds another version of this meeting, or withdrew or replaced
        /// this one (`stale_head`, `conversation_exists`, receipt `withdrawn`…):
        /// the owner checks Company OS and sends it again. Reason in `coreRejection`.
        case reconcile
    }

    /// R15 (11 Dec): what the owner chose for Company OS on giving the meeting for good. «Completa» comes later.
    enum CoreChoice: String, Codable, Sendable {
        /// «No enviar»: stays on this Mac. It can be sent later from the meeting.
        case keepLocal
        /// «Solo el resumen»: contract 1.1 (`CoreSummaryOnly`).
        case summaryOnly
    }

    /// Whether «Volver a enviar» can do something useful: a version Core withdrew (sent again as a
    /// supersede of it), or a package TwinVault itself could not send. Not for `stale_head`,
    /// `conversation_exists` or a `superseded` receipt (Core's current head is unknown here), and
    /// not for `idempotency_conflict` (a new key would hide it; the package is kept to inspect).
    var canSendToCoreAgain: Bool {
        switch coreDelivery {
        case .reconcile: return coreRejection?.code == "receipt_withdrawn" && corePublicationID != nil
        case .pending: return coreRejection.map { $0.code != "idempotency_conflict" } ?? false
        case .sent, .rejected: return false
        }
    }

    /// A package was prepared and its answer never saved, or Core said it holds another version.
    var leavesDoubtInCore: Bool {
        mayBeInCore == true || coreDelivery == .reconcile || (coreDelivery == .pending && corePackage != nil)
    }

    /// Why a package was refused or held, in Core's words (`code`), never its
    /// content. Also set on a `.pending` approval when TwinVault itself could
    /// not send it (a client defect), so the reason is visible.
    struct CoreRejection: Codable, Equatable, Sendable {
        let status: Int
        let code: String
        let at: Date
    }

    let approvedAt: Date
    /// `Meeting.reviewableContentFingerprint` at approval time. If the content
    /// changes afterwards the approval no longer holds.
    let contentFingerprint: String
    /// `Meeting.publishablePayloadFingerprint` at approval time: everything
    /// that goes to Core, attendee e-mails and people included.
    ///
    /// Nil only in approvals saved before this field existed (6 Dec builds).
    /// Such an approval is deliberately treated as *not matching*
    /// (`changedAfterApproval`) instead of being recomputed: the e-mail
    /// backfill may have changed the attendees since, and the owner never
    /// saw them as part of the approval. One more «Dar por buena» fixes it.
    let payloadFingerprint: String?
    var coreDelivery: CoreDelivery
    var sentToCoreAt: Date?
    /// The package built for this approval, frozen at the first attempt so
    /// every retry sends the same bytes with the same idempotency key.
    var corePackage: CoreSealedPackage?
    /// `publication_id` of Core's receipt once sent.
    var corePublicationID: UUID?
    /// The version Core already holds for this meeting when this approval was
    /// made (a re-approval after a change): the package supersedes it.
    var supersedesCorePublicationID: UUID?
    var coreRejection: CoreRejection?
    /// D2: the owner ticked «Avisé de que se grababa» when approving. Nil in
    /// approvals saved before the checkbox existed.
    let recordingNotified: Bool?
    /// Nil in approvals saved before the choice existed.
    let coreChoice: CoreChoice?

    /// An earlier approval of this meeting may have reached Core without its receipt being saved here: the app must not
    /// say it was never sent. Nil when there is no such doubt.
    var mayBeInCore: Bool?

    /// «No enviar» on a meeting waiting to be sent: possible while no package was prepared for it.
    var canCancelSending: Bool { coreDelivery == .pending && corePackage == nil && coreChoice == .summaryOnly }

    /// Not sent and not being sent: the owner may still choose «Solo el resumen» (a frozen package cannot change).
    var canChooseSummary: Bool { coreDelivery == .pending && corePackage == nil && coreChoice != .summaryOnly }

    init(
        approvedAt: Date,
        contentFingerprint: String,
        payloadFingerprint: String?,
        coreDelivery: CoreDelivery = .pending,
        sentToCoreAt: Date? = nil,
        supersedesCorePublicationID: UUID? = nil,
        recordingNotified: Bool? = nil,
        coreChoice: CoreChoice? = nil,
        mayBeInCore: Bool? = nil
    ) {
        self.mayBeInCore = mayBeInCore
        self.approvedAt = approvedAt
        self.contentFingerprint = contentFingerprint
        self.payloadFingerprint = payloadFingerprint
        self.coreDelivery = coreDelivery
        self.sentToCoreAt = sentToCoreAt
        self.supersedesCorePublicationID = supersedesCorePublicationID
        self.recordingNotified = recordingNotified
        self.coreChoice = coreChoice
    }
}

enum MeetingApprovalError: Error, Equatable, LocalizedError {
    /// Not finished, nothing to review, already approved or still processing.
    case notApprovable
    /// A publishable transcription version could not be certified.
    case transcriptNotCertifiable(versionID: UUID, reason: TranscriptReviewAttestationError)
    /// The certification was created but does not verify against the content.
    case attestationNotIntact(versionID: UUID)
    /// A transcript segment on screen does not belong to a certified version.
    case shownTranscriptNotCertified(segmentID: UUID)
    /// Something else is changing the meeting right now (AppModel only).
    case meetingBusy
    /// The summary draft cannot be signed as it is.
    case summaryNotSignable(MeetingSummaryIssue)
    /// «Solo el resumen» was chosen and there is something missing to send it.
    case summaryNotSendable(CoreSummaryOnly.Issue)
    /// «No enviar» came when the package was already prepared.
    case alreadySending

    var errorDescription: String? {
        switch self {
        case .notApprovable:
            "Esta reunión no se puede dar por buena todavía."
        case .alreadySending:
            "Ya no se puede parar: el envío a Company OS estaba preparado."
        case let .transcriptNotCertifiable(_, reason):
            "No se ha dado por buena: la transcripción no se puede certificar. \(reason.localizedDescription)"
        case .attestationNotIntact:
            "No se ha dado por buena: la certificación de la transcripción no coincide con su contenido."
        case .shownTranscriptNotCertified:
            "No se ha dado por buena: parte de la transcripción visible no pertenece a una versión certificable. Vuelve a transcribir la reunión."
        case .meetingBusy:
            "Espera a que termine lo que se está haciendo con esta reunión antes de darla por buena."
        case let .summaryNotSignable(issue):
            "No se ha dado por buena: \(issue.localizedDescription)"
        case let .summaryNotSendable(issue):
            issue.localizedDescription
        }
    }
}

enum MeetingApprovalState: Equatable, Sendable {
    case notApproved
    case approved(MeetingApproval)
    /// Approved, then the text, notes, speakers, attendees or their e-mails
    /// changed (or the approval predates the payload fingerprint): needs
    /// another look.
    case changedAfterApproval(MeetingApproval)
}

extension Meeting {
    var approvalState: MeetingApprovalState {
        guard let approval else { return .notApproved }
        let contentMatches = approval.contentFingerprint == reviewableContentFingerprint
        let payloadMatches = approval.payloadFingerprint.map { $0 == publishablePayloadFingerprint } ?? false
        return contentMatches && payloadMatches ? .approved(approval) : .changedAfterApproval(approval)
    }

    var isApproved: Bool {
        if case .approved = approvalState { return true }
        return false
    }

    /// Only a finished meeting with something to review can be approved.
    var canBeApproved: Bool {
        guard status == .completed, !isApproved else { return false }
        switch processingState {
        case .queued, .running, .interrupted, .cancelled: return false
        case .readyForReview, .none: break
        }
        return !transcriptSegments.isEmpty || !notes.isEmpty
    }

    /// The versions whose content the approval certifies: for each logical
    /// transcription, the latest version that finished (`completed` or
    /// `reviewed`). A later failed, cancelled or still-running attempt does
    /// not hide the finished one the owner is actually reading.
    var publishableTranscriptionVersions: [TranscriptionVersion] {
        Dictionary(
            grouping: transcriptionVersions.filter { $0.status == .completed || $0.status == .reviewed },
            by: \.transcriptionID
        )
        .compactMap { $0.value.max { $0.version < $1.version } }
        .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Marks the meeting as given for good. Certifies every publishable
    /// transcription version that is not already certified intact, checks
    /// that each one is intact afterwards and only then records the approval,
    /// queued for Core.
    ///
    /// All or nothing: on any error the meeting is left exactly as it was, so
    /// an approval never exists without a matching certification.
    ///
    /// An empty finished version (a channel with no speech) has nothing to
    /// publish and is skipped, unless the meeting still shows transcript
    /// segments of that recording (then the shown text would be uncertified
    /// and approval fails). Transcript segments shown without any version
    /// (data from before versioning) are first preserved as version 1 so they
    /// can be certified too.
    @discardableResult
    mutating func approve(
        at date: Date = .now, recordingNotified: Bool? = nil, coreChoice: MeetingApproval.CoreChoice? = nil
    ) throws -> MeetingApproval {
        guard canBeApproved else { throw MeetingApprovalError.notApprovable }
        if coreChoice == .summaryOnly { try checkSummaryOnly(notified: recordingNotified, at: date) }
        // The summary draft, when there is one, is signed with the meeting:
        // its Core summary must fit Core's limits and every commitment quote
        // must be in the transcript about to be certified.
        if let issue = summaryDraft?.approvalIssue(in: self) {
            throw MeetingApprovalError.summaryNotSignable(issue)
        }
        var candidate = self
        for recording in candidate.audioRecordings
        where candidate.transcriptSegments.contains(where: { $0.sourceRecordingID == recording.id }) {
            candidate.preserveLegacyTranscriptIfNeeded(for: recording.id)
        }
        var certified: [TranscriptionVersion] = []
        for version in candidate.publishableTranscriptionVersions {
            if version.segments.isEmpty {
                let shown = candidate.transcriptSegments.contains {
                    $0.sourceRecordingID == version.sourceRecordingID
                        && ($0.transcriptionID == nil || $0.transcriptionID == version.transcriptionID)
                }
                if shown {
                    throw MeetingApprovalError.transcriptNotCertifiable(
                        versionID: version.id, reason: .emptyTranscript
                    )
                }
                continue
            }
            if case .intact = candidate.transcriptReviewIntegrity(for: version) {
                certified.append(version)
                continue
            }
            do {
                try candidate.certifyTranscriptionReview(versionID: version.id, at: date)
            } catch let error as TranscriptReviewAttestationError {
                throw MeetingApprovalError.transcriptNotCertifiable(versionID: version.id, reason: error)
            }
            guard let refreshed = candidate.transcriptionVersions.first(where: { $0.id == version.id }),
                  case .intact = candidate.transcriptReviewIntegrity(for: refreshed) else {
                throw MeetingApprovalError.attestationNotIntact(versionID: version.id)
            }
            certified.append(refreshed)
        }
        // Every segment the owner sees must be a segment of a certified
        // version, identical to it (identity, recording, times, speaker,
        // text) and with the same effective text once corrections apply.
        // Matching transcription id and version number is not enough.
        var certifiedSegments: [CertifiedKey: [UUID: TranscriptSegment]] = [:]
        for version in certified {
            certifiedSegments[CertifiedKey(transcriptionID: version.transcriptionID, version: version.version)] =
                Dictionary(version.segments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let resolver = TranscriptTextResolver()
        var seen = Set<UUID>()
        for segment in candidate.transcriptSegments {
            guard seen.insert(segment.id).inserted,
                  let transcriptionID = segment.transcriptionID,
                  let version = segment.transcriptionVersion,
                  let certifiedSegment = certifiedSegments[
                      CertifiedKey(transcriptionID: transcriptionID, version: version)
                  ]?[segment.id],
                  certifiedSegment == segment,
                  resolver.text(for: segment, corrections: candidate.transcriptCorrections)
                      == resolver.text(for: certifiedSegment, corrections: candidate.transcriptCorrections) else {
                throw MeetingApprovalError.shownTranscriptNotCertified(segmentID: segment.id)
            }
        }
        // A new approval after Core received an earlier one replaces that version.
        let head = self.approval.flatMap { $0.coreDelivery == .sent ? $0.corePublicationID : $0.supersedesCorePublicationID }
        let approval = MeetingApproval(
            approvedAt: date,
            contentFingerprint: candidate.reviewableContentFingerprint,
            payloadFingerprint: candidate.publishablePayloadFingerprint,
            supersedesCorePublicationID: head,
            recordingNotified: recordingNotified,
            coreChoice: coreChoice,
            mayBeInCore: self.approval?.leavesDoubtInCore == true ? true : nil
        )
        candidate.approval = approval
        candidate.updatedAt = date
        self = candidate
        return approval
    }

    /// «Enviar el resumen» on a meeting already given for good and kept on this Mac: the same content, approved
    /// again now with the choice. A new approval, so a drain working on the old one cannot write to it.
    mutating func chooseSummaryOnly(at date: Date = .now, recordingNotified: Bool) throws {
        guard case let .approved(current) = approvalState, current.canChooseSummary else { throw MeetingApprovalError.notApprovable }
        try checkSummaryOnly(notified: recordingNotified, at: date)
        approval = MeetingApproval(
            approvedAt: date, contentFingerprint: current.contentFingerprint, payloadFingerprint: current.payloadFingerprint,
            supersedesCorePublicationID: current.supersedesCorePublicationID, recordingNotified: recordingNotified,
            coreChoice: .summaryOnly, mayBeInCore: current.mayBeInCore
        )
        updatedAt = date
    }

    /// «No enviar» on a meeting that was waiting: the same approval, kept on this Mac.
    mutating func cancelSending(at date: Date = .now) throws {
        guard case let .approved(current) = approvalState, current.canCancelSending else { throw MeetingApprovalError.alreadySending }
        approval = MeetingApproval(
            approvedAt: date, contentFingerprint: current.contentFingerprint, payloadFingerprint: current.payloadFingerprint,
            supersedesCorePublicationID: current.supersedesCorePublicationID, recordingNotified: current.recordingNotified,
            coreChoice: .keepLocal, mayBeInCore: current.mayBeInCore
        )
        updatedAt = date
    }

    private func checkSummaryOnly(notified: Bool?, at date: Date) throws {
        do {
            _ = try CoreSummaryOnly.content(of: self, now: date)
            if notified != true { throw CoreSummaryOnly.Issue.noticeMissing }
        } catch let issue as CoreSummaryOnly.Issue {
            throw MeetingApprovalError.summaryNotSendable(issue)
        }
    }

    private struct CertifiedKey: Hashable {
        let transcriptionID: UUID
        let version: Int
    }

    /// Approved meetings whose content still matches and that Core has not
    /// received yet, oldest first: the queue the Core sender will drain.
    static func awaitingCoreDelivery(_ meetings: [Meeting]) -> [Meeting] {
        meetings
            .filter { meeting in
                guard case let .approved(approval) = meeting.approvalState else { return false }
                return approval.coreDelivery == .pending && approval.coreChoice != .keepLocal
            }
            .sorted { $0.startDate < $1.startDate }
    }
}
