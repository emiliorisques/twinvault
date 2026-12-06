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
        /// Waiting for the Core intake (not built yet) or for a connection.
        case pending
        case sent
    }

    let approvedAt: Date
    /// `Meeting.reviewableContentFingerprint` at approval time. If the content
    /// changes afterwards the approval no longer holds.
    let contentFingerprint: String
    var coreDelivery: CoreDelivery
    var sentToCoreAt: Date?

    init(approvedAt: Date, contentFingerprint: String, coreDelivery: CoreDelivery = .pending, sentToCoreAt: Date? = nil) {
        self.approvedAt = approvedAt
        self.contentFingerprint = contentFingerprint
        self.coreDelivery = coreDelivery
        self.sentToCoreAt = sentToCoreAt
    }
}

enum MeetingApprovalState: Equatable, Sendable {
    case notApproved
    case approved(MeetingApproval)
    /// Approved, then the text, notes or speakers changed: needs another look.
    case changedAfterApproval(MeetingApproval)
}

extension Meeting {
    var approvalState: MeetingApprovalState {
        guard let approval else { return .notApproved }
        return approval.contentFingerprint == reviewableContentFingerprint
            ? .approved(approval) : .changedAfterApproval(approval)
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

    /// Marks the meeting as given for good. Certifies the latest finished
    /// version of each transcription that is not already certified intact
    /// (an empty one is skipped), then records the approval, queued for Core.
    @discardableResult
    mutating func approve(at date: Date = .now) -> MeetingApproval {
        let latest = Dictionary(grouping: transcriptionVersions, by: \.transcriptionID)
            .compactMap { $0.value.max { $0.version < $1.version } }
            .filter { $0.status == .completed || $0.status == .reviewed }
        for version in latest {
            if case .intact = transcriptReviewIntegrity(for: version) { continue }
            _ = try? certifyTranscriptionReview(versionID: version.id, at: date)
        }
        let approval = MeetingApproval(approvedAt: date, contentFingerprint: reviewableContentFingerprint)
        self.approval = approval
        updatedAt = date
        return approval
    }

    /// Approved meetings whose content still matches and that Core has not
    /// received yet, oldest first: the queue the Core sender will drain.
    static func awaitingCoreDelivery(_ meetings: [Meeting]) -> [Meeting] {
        meetings
            .filter { meeting in
                guard case let .approved(approval) = meeting.approvalState else { return false }
                return approval.coreDelivery == .pending
            }
            .sorted { $0.startDate < $1.startDate }
    }
}
