import CryptoKit
import Foundation

struct Meeting: Identifiable, Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case recording, completed }
    static let defaultTranscriptionLocaleIdentifiers = ["es-ES", "ca-ES", "en-US"]

    let id: UUID
    let workspaceID: UUID
    var title: String
    let startDate: Date
    var endDate: Date?
    var notes: [MeetingNote]
    var importantMoments: [ImportantMoment]
    var audioRecordings: [AudioRecordingReference]
    var transcriptSegments: [TranscriptSegment]
    var transcriptCorrections: [TranscriptSegmentCorrection]
    var transcriptionVersions: [TranscriptionVersion]
    var transcriptReviewAttestations: [TranscriptReviewAttestation]
    var diarizationTurns: [DiarizationTurn]
    /// Which diarization run produced each recording's current turns (see
    /// `RecordingDiarizationGeneration`). Absent for recordings diarized
    /// before generations existed (legacy). Encoded only when not empty.
    var diarizationGenerations: [RecordingDiarizationGeneration]
    var speakerClusterCorrections: [SpeakerClusterCorrection]
    var speakerLabels: [MeetingSpeakerLabel]
    var participants: [MeetingParticipant]
    var speakerPersonAssignments: [MeetingSpeakerPersonAssignment]
    /// The owner's answers in «¿Quién habla?» that are not a name: «No es
    /// una voz», «Ahora no», «Son distintas». Per meeting and per voice; no
    /// biometric data. Encoded only when not empty, so older payloads (and
    /// their bytes) stay as they were.
    var voiceNamingDecisions: [VoiceNamingDecision]
    var transcriptReviewIntervals: [TranscriptReviewInterval]
    var crossChannelTranscriptFindings: [CrossChannelTranscriptFinding]
    var channelAlignmentEstimate: ChannelAlignmentEstimate?
    var transcriptionLocaleIdentifiers: [String]
    var requestedSystemAudioCapture: Bool
    var audioCaptureIssues: [AudioCaptureIssue]
    var evidenceRepairRecords: [EvidenceRepairRecord]
    /// Planned attendance chosen before recording. Not a confirmed participant
    /// and never a speaker identity; used for vocabulary and name proposals.
    var plannedAttendeePersonIDs: [UUID]
    /// Explicit local vocabulary terms (calendar attendee names, companies, manual terms).
    var contextTerms: [String]
    /// Attendee e-mail addresses from the work calendar invitation (D4).
    /// Local only; used to relate meetings and, later, by Core to resolve
    /// attendees. Never shown where it is not needed.
    var attendeeEmails: [String]
    /// Calendar event the meeting was started from or relinked to (Phase 3).
    /// Local only; not part of what is approved.
    var calendarEvent: MeetingCalendarEvent?
    /// «Dar por buena» (see `MeetingApproval`). Nil until the owner approves.
    var approval: MeetingApproval?
    /// Local summary draft (see `MeetingSummaryDraft`). Nil until a local
    /// model writes one; old payloads decode without it.
    var summaryDraft: MeetingSummaryDraft?
    /// Local translation of the approved summary for «Compartir resumen»
    /// (see `SharedSummaryTranslation`). Only a cache: not reviewed, not
    /// approved, in neither fingerprint, encoded only when present.
    var sharedSummaryTranslation: SharedSummaryTranslation? = nil
    var processingState: MeetingProcessingState?
    var status: Status
    let createdAt: Date
    var updatedAt: Date
    /// Present only for meetings imported from another tool. Persisted in its
    /// own table, never in the meeting payload (see `ImportedMeetingSource`).
    var importedSource: ImportedMeetingSource?

    init(
        id: UUID = UUID(), workspaceID: UUID = Workspace.localID,
        title: String, startDate: Date = .now,
        endDate: Date? = nil, notes: [MeetingNote] = [],
        importantMoments: [ImportantMoment] = [],
        audioRecordings: [AudioRecordingReference] = [],
        transcriptSegments: [TranscriptSegment] = [],
        transcriptCorrections: [TranscriptSegmentCorrection] = [],
        transcriptionVersions: [TranscriptionVersion] = [],
        transcriptReviewAttestations: [TranscriptReviewAttestation] = [],
        diarizationTurns: [DiarizationTurn] = [],
        diarizationGenerations: [RecordingDiarizationGeneration] = [],
        speakerClusterCorrections: [SpeakerClusterCorrection] = [],
        speakerLabels: [MeetingSpeakerLabel] = [],
        participants: [MeetingParticipant] = [],
        speakerPersonAssignments: [MeetingSpeakerPersonAssignment] = [],
        voiceNamingDecisions: [VoiceNamingDecision] = [],
        transcriptReviewIntervals: [TranscriptReviewInterval] = [],
        crossChannelTranscriptFindings: [CrossChannelTranscriptFinding] = [],
        channelAlignmentEstimate: ChannelAlignmentEstimate? = nil,
        transcriptionLocaleIdentifiers: [String] = Meeting.defaultTranscriptionLocaleIdentifiers,
        requestedSystemAudioCapture: Bool = false,
        audioCaptureIssues: [AudioCaptureIssue] = [],
        evidenceRepairRecords: [EvidenceRepairRecord] = [],
        plannedAttendeePersonIDs: [UUID] = [],
        contextTerms: [String] = [],
        attendeeEmails: [String] = [],
        calendarEvent: MeetingCalendarEvent? = nil,
        approval: MeetingApproval? = nil,
        summaryDraft: MeetingSummaryDraft? = nil,
        processingState: MeetingProcessingState? = nil,
        status: Status = .recording, createdAt: Date = .now,
        updatedAt: Date = .now, importedSource: ImportedMeetingSource? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.notes = notes
        self.importantMoments = importantMoments
        self.audioRecordings = audioRecordings
        self.transcriptSegments = transcriptSegments
        self.transcriptCorrections = transcriptCorrections
        self.transcriptionVersions = transcriptionVersions
        self.transcriptReviewAttestations = transcriptReviewAttestations
        self.diarizationTurns = diarizationTurns
        self.diarizationGenerations = diarizationGenerations
        self.speakerClusterCorrections = speakerClusterCorrections
        self.speakerLabels = speakerLabels
        self.participants = participants
        self.speakerPersonAssignments = speakerPersonAssignments
        self.voiceNamingDecisions = voiceNamingDecisions
        self.transcriptReviewIntervals = transcriptReviewIntervals
        self.crossChannelTranscriptFindings = crossChannelTranscriptFindings
        self.channelAlignmentEstimate = channelAlignmentEstimate
        self.transcriptionLocaleIdentifiers = transcriptionLocaleIdentifiers
        self.requestedSystemAudioCapture = requestedSystemAudioCapture
        self.audioCaptureIssues = audioCaptureIssues
        self.evidenceRepairRecords = evidenceRepairRecords
        self.plannedAttendeePersonIDs = plannedAttendeePersonIDs
        self.contextTerms = contextTerms
        self.attendeeEmails = attendeeEmails
        self.calendarEvent = calendarEvent
        self.approval = approval
        self.summaryDraft = summaryDraft
        self.processingState = processingState
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.importedSource = importedSource
    }

    var duration: TimeInterval { max(0, (endDate ?? .now).timeIntervalSince(startDate)) }

    /// Compatibility convenience for Phase 1 callers and stored data.
    var audioRecording: AudioRecordingReference? {
        get { audioRecordings.first { $0.channel == .microphone } }
        set {
            audioRecordings.removeAll { $0.channel == .microphone }
            if let newValue { audioRecordings.append(newValue) }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, workspaceID, title, startDate, endDate, notes, importantMoments
        case audioRecordings, audioRecording, transcriptSegments, transcriptCorrections, transcriptionVersions
        case transcriptReviewAttestations, diarizationTurns, diarizationGenerations
        case speakerClusterCorrections, speakerLabels, participants, speakerPersonAssignments
        case voiceNamingDecisions
        case transcriptReviewIntervals
        case crossChannelTranscriptFindings
        case channelAlignmentEstimate
        case transcriptionLocaleIdentifiers
        case requestedSystemAudioCapture, audioCaptureIssues
        case evidenceRepairRecords
        case plannedAttendeePersonIDs, contextTerms, attendeeEmails, calendarEvent, approval, summaryDraft, processingState
        case sharedSummaryTranslation
        case status, createdAt, updatedAt
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        workspaceID = try container.decodeIfPresent(UUID.self, forKey: .workspaceID) ?? Workspace.localID
        title = try container.decode(String.self, forKey: .title)
        startDate = try container.decode(Date.self, forKey: .startDate)
        endDate = try container.decodeIfPresent(Date.self, forKey: .endDate)
        notes = try container.decode([MeetingNote].self, forKey: .notes)
        importantMoments = try container.decode([ImportantMoment].self, forKey: .importantMoments)
        if let recordings = try container.decodeIfPresent([AudioRecordingReference].self, forKey: .audioRecordings) {
            audioRecordings = recordings
        } else if let legacy = try container.decodeIfPresent(AudioRecordingReference.self, forKey: .audioRecording) {
            audioRecordings = [legacy]
        } else {
            audioRecordings = []
        }
        transcriptSegments = try container.decodeIfPresent([TranscriptSegment].self, forKey: .transcriptSegments) ?? []
        transcriptCorrections = try container.decodeIfPresent(
            [TranscriptSegmentCorrection].self,
            forKey: .transcriptCorrections
        ) ?? []
        transcriptionVersions = try container.decodeIfPresent(
            [TranscriptionVersion].self,
            forKey: .transcriptionVersions
        ) ?? []
        transcriptReviewAttestations = try container.decodeIfPresent(
            [TranscriptReviewAttestation].self,
            forKey: .transcriptReviewAttestations
        ) ?? []
        diarizationTurns = try container.decodeIfPresent([DiarizationTurn].self, forKey: .diarizationTurns) ?? []
        diarizationGenerations = try container.decodeIfPresent(
            [RecordingDiarizationGeneration].self,
            forKey: .diarizationGenerations
        ) ?? []
        speakerClusterCorrections = try container.decodeIfPresent(
            [SpeakerClusterCorrection].self,
            forKey: .speakerClusterCorrections
        ) ?? []
        speakerLabels = try container.decodeIfPresent(
            [MeetingSpeakerLabel].self,
            forKey: .speakerLabels
        ) ?? []
        participants = try container.decodeIfPresent(
            [MeetingParticipant].self,
            forKey: .participants
        ) ?? []
        speakerPersonAssignments = try container.decodeIfPresent(
            [MeetingSpeakerPersonAssignment].self,
            forKey: .speakerPersonAssignments
        ) ?? []
        voiceNamingDecisions = try container.decodeIfPresent(
            [VoiceNamingDecision].self,
            forKey: .voiceNamingDecisions
        ) ?? []
        transcriptReviewIntervals = try container.decodeIfPresent(
            [TranscriptReviewInterval].self,
            forKey: .transcriptReviewIntervals
        ) ?? []
        crossChannelTranscriptFindings = try container.decodeIfPresent(
            [CrossChannelTranscriptFinding].self,
            forKey: .crossChannelTranscriptFindings
        ) ?? []
        channelAlignmentEstimate = try container.decodeIfPresent(
            ChannelAlignmentEstimate.self,
            forKey: .channelAlignmentEstimate
        )
        transcriptionLocaleIdentifiers = try container.decodeIfPresent(
            [String].self,
            forKey: .transcriptionLocaleIdentifiers
        ) ?? Self.defaultTranscriptionLocaleIdentifiers
        requestedSystemAudioCapture = try container.decodeIfPresent(
            Bool.self,
            forKey: .requestedSystemAudioCapture
        ) ?? false
        audioCaptureIssues = try container.decodeIfPresent(
            [AudioCaptureIssue].self,
            forKey: .audioCaptureIssues
        ) ?? []
        evidenceRepairRecords = try container.decodeIfPresent(
            [EvidenceRepairRecord].self,
            forKey: .evidenceRepairRecords
        ) ?? []
        plannedAttendeePersonIDs = try container.decodeIfPresent(
            [UUID].self,
            forKey: .plannedAttendeePersonIDs
        ) ?? []
        contextTerms = try container.decodeIfPresent([String].self, forKey: .contextTerms) ?? []
        attendeeEmails = try container.decodeIfPresent([String].self, forKey: .attendeeEmails) ?? []
        calendarEvent = try container.decodeIfPresent(MeetingCalendarEvent.self, forKey: .calendarEvent)
        approval = try container.decodeIfPresent(MeetingApproval.self, forKey: .approval)
        summaryDraft = try container.decodeIfPresent(MeetingSummaryDraft.self, forKey: .summaryDraft)
        // A cache: one that cannot be read is simply dropped.
        sharedSummaryTranslation = try? container.decodeIfPresent(
            SharedSummaryTranslation.self, forKey: .sharedSummaryTranslation
        )
        processingState = try container.decodeIfPresent(
            MeetingProcessingState.self,
            forKey: .processingState
        )
        status = try container.decode(Status.self, forKey: .status)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        importedSource = nil
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(workspaceID, forKey: .workspaceID)
        try container.encode(title, forKey: .title)
        try container.encode(startDate, forKey: .startDate)
        try container.encodeIfPresent(endDate, forKey: .endDate)
        try container.encode(notes, forKey: .notes)
        try container.encode(importantMoments, forKey: .importantMoments)
        try container.encode(audioRecordings, forKey: .audioRecordings)
        try container.encode(transcriptSegments, forKey: .transcriptSegments)
        try container.encode(transcriptCorrections, forKey: .transcriptCorrections)
        try container.encode(transcriptionVersions, forKey: .transcriptionVersions)
        try container.encode(transcriptReviewAttestations, forKey: .transcriptReviewAttestations)
        try container.encode(diarizationTurns, forKey: .diarizationTurns)
        if !diarizationGenerations.isEmpty { try container.encode(diarizationGenerations, forKey: .diarizationGenerations) }
        try container.encode(speakerClusterCorrections, forKey: .speakerClusterCorrections)
        try container.encode(speakerLabels, forKey: .speakerLabels)
        try container.encode(participants, forKey: .participants)
        try container.encode(speakerPersonAssignments, forKey: .speakerPersonAssignments)
        if !voiceNamingDecisions.isEmpty { try container.encode(voiceNamingDecisions, forKey: .voiceNamingDecisions) }
        try container.encode(transcriptReviewIntervals, forKey: .transcriptReviewIntervals)
        try container.encode(crossChannelTranscriptFindings, forKey: .crossChannelTranscriptFindings)
        try container.encodeIfPresent(channelAlignmentEstimate, forKey: .channelAlignmentEstimate)
        try container.encode(transcriptionLocaleIdentifiers, forKey: .transcriptionLocaleIdentifiers)
        try container.encode(requestedSystemAudioCapture, forKey: .requestedSystemAudioCapture)
        try container.encode(audioCaptureIssues, forKey: .audioCaptureIssues)
        try container.encode(evidenceRepairRecords, forKey: .evidenceRepairRecords)
        try container.encode(plannedAttendeePersonIDs, forKey: .plannedAttendeePersonIDs)
        try container.encode(contextTerms, forKey: .contextTerms)
        if !attendeeEmails.isEmpty { try container.encode(attendeeEmails, forKey: .attendeeEmails) }
        try container.encodeIfPresent(calendarEvent, forKey: .calendarEvent)
        try container.encodeIfPresent(approval, forKey: .approval)
        try container.encodeIfPresent(summaryDraft, forKey: .summaryDraft)
        try container.encodeIfPresent(sharedSummaryTranslation, forKey: .sharedSummaryTranslation)
        try container.encodeIfPresent(processingState, forKey: .processingState)
        try container.encode(status, forKey: .status)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

struct AudioCaptureIssue: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case startFailed
        case interrupted
        case finalizationFailed
        case metadataInspectionFailed
    }

    let id: UUID
    let channel: AudioRecordingReference.Channel
    let kind: Kind
    let message: String
    let occurredAt: Date

    init(
        id: UUID = UUID(),
        channel: AudioRecordingReference.Channel,
        kind: Kind,
        message: String,
        occurredAt: Date = .now
    ) {
        self.id = id
        self.channel = channel
        self.kind = kind
        self.message = message
        self.occurredAt = occurredAt
    }
}

struct MeetingNote: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let meetingID: UUID
    var text: String
    let createdAt: Date
    var updatedAt: Date

    init(id: UUID = UUID(), meetingID: UUID, text: String, createdAt: Date = .now, updatedAt: Date = .now) {
        self.id = id
        self.meetingID = meetingID
        self.text = text
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

struct ImportantMoment: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let meetingID: UUID
    let elapsedTime: TimeInterval
    let createdAt: Date

    init(id: UUID = UUID(), meetingID: UUID, elapsedTime: TimeInterval, createdAt: Date = .now) {
        self.id = id
        self.meetingID = meetingID
        self.elapsedTime = max(0, elapsedTime)
        self.createdAt = createdAt
    }
}

struct AudioRecordingReference: Identifiable, Codable, Equatable, Sendable {
    enum Channel: String, Codable, CaseIterable, Sendable {
        case microphone
        case systemAudio

        var displayName: String {
            switch self {
            case .microphone: "Micrófono"
            case .systemAudio: "Audio del sistema"
            }
        }
    }

    let id: UUID
    let workspaceID: UUID
    let meetingID: UUID
    /// Path relative to the workspace's audio directory. Never an arbitrary absolute path.
    let relativePath: String
    let format: String
    let channel: Channel
    /// Approximate start of this file on the meeting timeline. Legacy files have no anchor.
    let meetingTimelineOffset: TimeInterval?
    let createdAt: Date
    var assetMetadata: AudioAssetMetadata?

    init(
        id: UUID = UUID(), workspaceID: UUID = Workspace.localID,
        meetingID: UUID, relativePath: String,
        format: String = "m4a", channel: Channel = .microphone,
        meetingTimelineOffset: TimeInterval? = nil,
        createdAt: Date = .now,
        assetMetadata: AudioAssetMetadata? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.meetingID = meetingID
        self.relativePath = relativePath
        self.format = format
        self.channel = channel
        self.meetingTimelineOffset = meetingTimelineOffset.map { max(0, $0) }
        self.createdAt = createdAt
        self.assetMetadata = assetMetadata
    }

    func meetingTimelineTime(forRecordingTime recordingTime: TimeInterval) -> TimeInterval? {
        meetingTimelineOffset.map { $0 + max(0, recordingTime) }
    }

    private enum CodingKeys: String, CodingKey {
        case id, workspaceID, meetingID, relativePath, format, channel, meetingTimelineOffset, createdAt, assetMetadata
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        workspaceID = try container.decodeIfPresent(UUID.self, forKey: .workspaceID) ?? Workspace.localID
        meetingID = try container.decode(UUID.self, forKey: .meetingID)
        relativePath = try container.decode(String.self, forKey: .relativePath)
        format = try container.decode(String.self, forKey: .format)
        channel = try container.decodeIfPresent(Channel.self, forKey: .channel) ?? .microphone
        meetingTimelineOffset = try container.decodeIfPresent(TimeInterval.self, forKey: .meetingTimelineOffset)
            .map { max(0, $0) }
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        assetMetadata = try container.decodeIfPresent(AudioAssetMetadata.self, forKey: .assetMetadata)
    }
}

struct AudioAssetMetadata: Codable, Equatable, Sendable {
    let sha256: String
    let mimeType: String
    let byteSize: Int64
    let duration: TimeInterval
    let finalizedAt: Date

    init(
        sha256: String,
        mimeType: String,
        byteSize: Int64,
        duration: TimeInterval,
        finalizedAt: Date = .now
    ) {
        self.sha256 = sha256.lowercased()
        self.mimeType = mimeType
        self.byteSize = max(0, byteSize)
        self.duration = max(0, duration)
        self.finalizedAt = finalizedAt
    }
}

extension Meeting {
    /// Deterministic fingerprint of what the owner reviews: title, notes,
    /// transcript text, the speaker each segment visibly shows (resolved from
    /// diarization turns and merges, not the turns' random ids), corrections,
    /// speaker names, processing warnings and, when there is one, the summary
    /// draft's minutes. Certification, version status, audio repairs and
    /// `updatedAt` are deliberately left out, so technical changes do not send
    /// a reviewed meeting back to «Pendiente de revisar».
    var reviewableContentFingerprint: String {
        struct Reviewable: Encodable {
            let title: String
            let notes: [MeetingNote]
            let segments: [TranscriptSegment]
            let corrections: [TranscriptSegmentCorrection]
            let clusterCorrections: [SpeakerClusterCorrection]
            let speakerLabels: [MeetingSpeakerLabel]
            let speakerPersons: [MeetingSpeakerPersonAssignment]
            let warnings: [MeetingProcessingWarning]
            let visibleSpeakers: [VisibleSpeaker]
            /// The summary draft's minutes. Optional and encoded only when
            /// present, so a meeting without a summary keeps exactly the
            /// fingerprint it had before summaries existed.
            let summaryMinutes: String?
        }
        struct VisibleSpeaker: Encodable {
            let segmentID: UUID
            let recordingID: UUID?
            let speaker: String?
        }
        let attribution = TranscriptSpeakerAttribution()
        let visibleSpeakers = transcriptSegments.map { segment in
            VisibleSpeaker(
                segmentID: segment.id, recordingID: segment.sourceRecordingID,
                speaker: attribution.temporarySpeakerID(
                    for: segment, turns: diarizationTurns, corrections: speakerClusterCorrections
                )
            )
        }
        var warnings: [MeetingProcessingWarning] = []
        if case let .readyForReview(list) = processingState { warnings = list }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        let data = (try? encoder.encode(Reviewable(
            title: title, notes: notes, segments: transcriptSegments, corrections: transcriptCorrections,
            clusterCorrections: speakerClusterCorrections, speakerLabels: speakerLabels,
            speakerPersons: speakerPersonAssignments, warnings: warnings,
            visibleSpeakers: visibleSpeakers,
            summaryMinutes: summaryDraft?.minutes
        ))) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension Meeting {
    /// Exact fingerprint of what an approval lets go to Company OS Core: the
    /// reviewable content (`reviewableContentFingerprint`, which the Home list
    /// keeps using on its own) plus the attendee e-mails (normalised, unique,
    /// sorted), the confirmed participants, the planned attendees and which
    /// person each detected speaker was assigned to and, when there is a
    /// summary draft, its Core summary, commitments and generating model.
    ///
    /// For those added fields, ids, confirmation times and list order are
    /// left out: re-linking the same person or reordering e-mails is not a
    /// change. The reviewable part is included as is, with its own
    /// sensitivity (it does cover ids, dates and order of notes and
    /// segments). That is deliberate: what Core receives must be exactly what
    /// was approved, and `contentFingerprint` already invalidates on those
    /// changes, so a coarser payload fingerprint would not make approvals
    /// any more stable.
    ///
    /// `MeetingApproval.payloadFingerprint` stores it at approval time; a
    /// different value (for example the e-mail backfill filling in other
    /// addresses) turns the approval into `changedAfterApproval`.
    var publishablePayloadFingerprint: String {
        struct Payload: Encodable {
            let schema: Int
            let reviewableContent: String
            let attendeeEmails: [String]
            let participants: [Participant]
            let plannedAttendeePersonIDs: [String]
            let speakerPersons: [SpeakerPerson]
            /// Present only when the meeting has a summary draft; omitted from
            /// the JSON otherwise, so older fingerprints do not change.
            let summary: Summary?
        }
        struct Summary: Encodable {
            let coreSummary: String
            let commitments: [Commitment]
            let generatedBy: MeetingSummaryGenerator
        }
        struct Commitment: Encodable {
            let owner: String
            let what: String
            let due: String?
            let quote: String
            let quoteStartTime: TimeInterval?
        }
        struct Participant: Encodable, Comparable {
            let personID: String
            let basis: String
            static func < (lhs: Self, rhs: Self) -> Bool {
                (lhs.personID, lhs.basis) < (rhs.personID, rhs.basis)
            }
        }
        struct SpeakerPerson: Encodable, Comparable {
            let recordingID: String
            let speaker: String
            let personID: String?
            let basis: String
            static func < (lhs: Self, rhs: Self) -> Bool {
                (lhs.recordingID, lhs.speaker, lhs.personID ?? "", lhs.basis)
                    < (rhs.recordingID, rhs.speaker, rhs.personID ?? "", rhs.basis)
            }
        }
        let personByParticipant = Dictionary(
            participants.map { ($0.id, $0.personID) }, uniquingKeysWith: { first, _ in first }
        )
        let payload = Payload(
            schema: 1,
            reviewableContent: reviewableContentFingerprint,
            attendeeEmails: Set(AttendeeEmail.normalized(attendeeEmails)).sorted(),
            participants: participants.map {
                Participant(personID: $0.personID.uuidString.lowercased(), basis: $0.basis.rawValue)
            }.sorted(),
            plannedAttendeePersonIDs: Set(plannedAttendeePersonIDs.map { $0.uuidString.lowercased() }).sorted(),
            speakerPersons: speakerPersonAssignments.map {
                SpeakerPerson(
                    recordingID: $0.sourceRecordingID.uuidString.lowercased(),
                    speaker: $0.canonicalTemporarySpeakerID,
                    personID: personByParticipant[$0.meetingParticipantID]?.uuidString.lowercased(),
                    basis: $0.basis.rawValue
                )
            }.sorted(),
            summary: summaryDraft.map { draft in
                Summary(
                    coreSummary: draft.coreSummary,
                    commitments: draft.commitments.map {
                        Commitment(
                            owner: $0.owner, what: $0.what, due: $0.due,
                            quote: $0.quote, quoteStartTime: $0.quoteStartTime
                        )
                    },
                    generatedBy: draft.generatedBy
                )
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(payload)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
