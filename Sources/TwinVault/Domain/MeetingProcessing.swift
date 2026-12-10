import Foundation

/// One stage of the automatic post-meeting chain. Each stage reuses an
/// existing explicit action; the chain only orders them.
enum MeetingProcessingStage: String, Codable, Equatable, Sendable, CaseIterable {
    case transcribingMicrophone
    case transcribingSystemAudio
    case diarizingSystemAudio
    case diarizingMicrophone
}

/// A non-blocking outcome collected while the chain runs. These are the same
/// conditions that manual actions report as alerts; the chain keeps them with
/// the meeting instead of interrupting the user.
struct MeetingProcessingWarning: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case channelSkippedSilent
        case reviewIntervalsPresent
        case stageFailed
        case diarizationUnavailable
        /// The local summary could not be written; «Generar resumen» retries.
        case summaryUnavailable
        case other
    }

    let kind: Kind
    let stage: MeetingProcessingStage?
    let message: String

    init(kind: Kind, stage: MeetingProcessingStage?, message: String) {
        self.kind = kind
        self.stage = stage
        self.message = message
    }
}

/// Durable state of the automatic chain. `nil` on a meeting means it was
/// processed manually or predates Step A; nothing is invented for it.
enum MeetingProcessingState: Codable, Equatable, Sendable {
    case queued
    case running(stage: MeetingProcessingStage)
    case readyForReview(warnings: [MeetingProcessingWarning])
    case interrupted(stage: MeetingProcessingStage?)
    case cancelled(stage: MeetingProcessingStage?)

    var isActive: Bool {
        switch self {
        case .queued, .running: true
        default: false
        }
    }

    var canResume: Bool {
        switch self {
        case .interrupted, .cancelled: true
        default: false
        }
    }
}

/// Builds the bounded vocabulary prompt from explicit local context only.
/// Order is deterministic: title, planned attendee names, then other terms.
enum ContextualVocabularyBuilder {
    struct Result: Equatable, Sendable {
        let terms: [String]
        let candidateCount: Int
        var isTruncated: Bool { candidateCount > terms.count }
    }

    static func build(
        title: String,
        attendeeNames: [String],
        contextTerms: [String]
    ) -> Result {
        let candidates = [title] + attendeeNames + contextTerms
        let all = sanitizedWithoutLimit(candidates)
        return Result(
            terms: Array(all.prefix(ContextualVocabulary.maximumTerms)),
            candidateCount: all.count
        )
    }

    /// Splits a free-text field such as "Acme, Laura Pérez; Fira" into terms.
    static func parseTerms(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func sanitizedWithoutLimit(_ candidates: [String]) -> [String] {
        // Reuse the provider-facing sanitizer in bounded batches so the rules
        // (control characters, length, diacritic-insensitive dedup) stay single-sourced.
        var accepted: [String] = []
        var seen = Set<String>()
        for candidate in candidates {
            guard let term = ContextualVocabulary.sanitize([candidate]).first else { continue }
            let key = term.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if seen.insert(key).inserted { accepted.append(term) }
        }
        return accepted
    }
}

/// A display-only suggestion that a temporary speaker (call audio or a shared-room
/// microphone) may be one of the meeting's planned attendees. It is never persisted; only an explicit
/// user confirmation through the existing assignment path creates evidence.
struct SpeakerNameProposal: Equatable, Sendable, Identifiable {
    /// Unique across channels: «speaker-1» of the room is not «speaker-1» of the call.
    var id: String { "\(sourceRecordingID.uuidString)-\(canonicalTemporarySpeakerID)" }
    let sourceRecordingID: UUID
    let canonicalTemporarySpeakerID: String
    let candidatePersonIDs: [UUID]
    /// True when exactly one unassigned attendee and one unnamed speaker remain.
    let isSingleMatch: Bool
}

enum SpeakerNameProposer {
    static func proposals(
        for meeting: Meeting,
        persons: [Person]
    ) -> [SpeakerNameProposal] {
        guard !meeting.plannedAttendeePersonIDs.isEmpty else { return [] }
        let resolver = SpeakerClusterResolver()
        // Every diarized channel: the call audio and, when people share the
        // room, the microphone. Microphone speakers are listed first.
        let recordings = meeting.audioRecordings
            .filter { recording in
                meeting.diarizationTurns.contains { $0.sourceRecordingID == recording.id }
            }
            .sorted {
                if $0.channel == $1.channel { return $0.createdAt < $1.createdAt }
                return $0.channel == .microphone
            }
        let unnamed: [(recordingID: UUID, speaker: String)] = recordings.flatMap { recording in
            let canonicalSpeakers = Set(meeting.diarizationTurns.compactMap { turn -> String? in
                guard turn.sourceRecordingID == recording.id else { return nil }
                return resolver.canonicalTemporarySpeakerID(
                    for: turn.temporarySpeakerID,
                    meetingID: meeting.id,
                    sourceRecordingID: recording.id,
                    corrections: meeting.speakerClusterCorrections
                )
            })
            let namedSpeakers = Set(meeting.speakerLabels.filter { $0.sourceRecordingID == recording.id }
                .map(\.canonicalTemporarySpeakerID))
                .union(meeting.speakerPersonAssignments.filter { $0.sourceRecordingID == recording.id }
                    .map(\.canonicalTemporarySpeakerID))
            return canonicalSpeakers.subtracting(namedSpeakers).sorted()
                .map { (recordingID: recording.id, speaker: $0) }
        }
        let assignedPersonIDs = Set(meeting.speakerPersonAssignments.compactMap { assignment in
            meeting.participants.first(where: { $0.id == assignment.meetingParticipantID })?.personID
        })
        let knownPersonIDs = Set(persons.map(\.id))
        let candidates = meeting.plannedAttendeePersonIDs.filter {
            knownPersonIDs.contains($0) && !assignedPersonIDs.contains($0)
        }
        guard !candidates.isEmpty, !unnamed.isEmpty else { return [] }
        let names = Dictionary(uniqueKeysWithValues: persons.map { ($0.id, $0.displayName) })
        let ordered = candidates.sorted {
            (names[$0] ?? "").localizedStandardCompare(names[$1] ?? "") == .orderedAscending
        }
        let single = candidates.count == 1 && unnamed.count == 1
        return unnamed.map {
            SpeakerNameProposal(
                sourceRecordingID: $0.recordingID,
                canonicalTemporarySpeakerID: $0.speaker,
                candidatePersonIDs: ordered,
                isSingleMatch: single
            )
        }
    }
}

/// How a temporary speaker cluster is shown: «Hablante N». When more than one
/// channel was diarized the clusters are independent per channel, so the
/// channel is added to keep «Hablante 1» of the room apart from the call's.
enum TemporarySpeakerDisplayName {
    static func diarizedRecordings(in meeting: Meeting) -> [AudioRecordingReference] {
        let diarized = Set(meeting.diarizationTurns.map(\.sourceRecordingID))
        return meeting.audioRecordings
            .filter { diarized.contains($0.id) }
            .sorted {
                if $0.channel == $1.channel { return $0.createdAt < $1.createdAt }
                return $0.channel == .microphone
            }
    }

    static func label(for identifier: String, recordingID: UUID?, in meeting: Meeting) -> String {
        let base: String
        if identifier.hasPrefix("speaker-"),
           let number = identifier.split(separator: "-").last {
            base = "Hablante \(number)"
        } else {
            base = identifier
        }
        guard let recordingID,
              diarizedRecordings(in: meeting).count > 1,
              let channel = meeting.audioRecordings.first(where: { $0.id == recordingID })?.channel else {
            return base
        }
        switch channel {
        case .microphone: return "\(base) · sala"
        case .systemAudio: return "\(base) · llamada"
        }
    }
}
