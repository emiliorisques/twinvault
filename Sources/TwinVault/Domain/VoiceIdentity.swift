import Foundation

/// Phase 6 (10 Dec): names go on each voice of each channel, never on the
/// channel. The microphone is not the owner: several people in the room
/// speak into it. A voice is named only when the owner confirms; voiceprints
/// only rank the candidates.
///
/// Voiceprints and per-meeting voice embeddings are biometric data. They
/// stay in the vault's SQLite on this Mac, outside the meeting payload, so
/// they are never in anything sent to Core nor in any fingerprint.

/// Thresholds and caps. Cosine similarity of L2-normalised speaker
/// embeddings (FluidAudio WeSpeaker, 256 values). Untuned starting points:
/// to be checked against the owner's confirmations.
enum VoiceIdentityPolicy {
    /// «Probablemente: X» when a person's best voiceprint is this close…
    static let likelyThreshold = 0.72
    /// …and the next person is at least this much further away.
    static let likelyMargin = 0.06
    /// Listed as a candidate (even when not an attendee) from here.
    static let candidateThreshold = 0.50
    /// Two voices of one channel this close: «¿Es la misma persona?».
    static let samePersonThreshold = 0.80
    /// Voiceprints kept per person (the newest win).
    static let maximumVoiceprintsPerPerson = 12
    /// A voice with less speech than this gives no voiceprint (too noisy).
    static let minimumSpeechForVoiceprint: TimeInterval = 4
    /// A microphone voice is the echo of a call voice only when at least
    /// this share of its transcribed speech is flagged as playback leakage.
    static let minimumEchoShare = 0.5

    // Acoustic echo test (independent of the transcript text). A quiet or
    // differently transcribed echo of the call gives no text match, so the
    // diarization turns of both channels are compared in time instead. Time
    // overlap alone is never enough: a person in the room may talk while the
    // call plays. The voice must also sound like one of the call's voices.

    /// A microphone voice may be an echo when at least this share of its
    /// speech time coincides with speech on the call channel. High on
    /// purpose: an echo only exists while the call is speaking, whereas a
    /// room person talking over the call still has speech of their own in
    /// the gaps.
    static let minimumAcousticEchoOverlapShare = 0.7
    /// The loudspeaker copy reaches the microphone a little later (and the
    /// two diarizers cut turns slightly differently): call speech up to this
    /// far away still counts as coinciding.
    static let maximumEchoLag: TimeInterval = 1.0
    /// Corroboration: the microphone voice's embedding is at least this
    /// close to a call voice's embedding (the same speaker heard through the
    /// loudspeaker and the room). Below `likelyThreshold` because the room
    /// colours the echo; above `candidateThreshold` so that two different
    /// people (around 0.5 or less) do not pass.
    static let minimumEchoVoiceSimilarity = 0.6
}

/// One answer of the owner in «¿Quién habla?» that is not a name. Stored in
/// the meeting (per voice: recording + canonical speaker at the time), never
/// a voiceprint nor a person.
struct VoiceNamingDecision: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// «No es una voz (eco/ruido)»: not offered again, not a speaker.
        case notAVoice
        /// «Ahora no»: not asked again here; can still be named from the
        /// meeting's speaker list.
        case notNow
        /// «Son distintas»: the two voices (`speakerID`, `otherSpeakerID`)
        /// are not suggested as the same person again.
        case distinctVoices
    }

    let id: UUID
    let meetingID: UUID
    let sourceRecordingID: UUID
    let speakerID: String
    let otherSpeakerID: String?
    let kind: Kind
    let decidedAt: Date

    init(
        id: UUID = UUID(),
        meetingID: UUID,
        sourceRecordingID: UUID,
        speakerID: String,
        otherSpeakerID: String? = nil,
        kind: Kind,
        decidedAt: Date = .now
    ) {
        self.id = id
        self.meetingID = meetingID
        self.sourceRecordingID = sourceRecordingID
        self.speakerID = speakerID
        self.otherSpeakerID = otherSpeakerID
        self.kind = kind
        self.decidedAt = decidedAt
    }

    func concerns(_ voice: MeetingVoice) -> Bool {
        sourceRecordingID == voice.sourceRecordingID && speakerID == voice.speakerID
    }
}

enum VoiceVector {
    static func normalized(_ vector: [Float]) -> [Float]? {
        let norm = sqrt(vector.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0 else { return nil }
        return vector.map { $0 / norm }
    }

    static func cosine(_ lhs: [Float], _ rhs: [Float]) -> Double? {
        guard lhs.count == rhs.count, !lhs.isEmpty,
              let left = normalized(lhs), let right = normalized(rhs) else { return nil }
        return Double(zip(left, right).reduce(Float(0)) { $0 + $1.0 * $1.1 })
    }

    /// Weighted mean of normalised vectors, normalised; nil when nothing usable.
    static func mean(_ items: [(vector: [Float], weight: Double)]) -> [Float]? {
        let usable = items.compactMap { item in
            normalized(item.vector).map { (vector: $0, weight: max(0, item.weight)) }
        }.filter { $0.weight > 0 }
        guard let dimension = usable.first?.vector.count,
              usable.allSatisfy({ $0.vector.count == dimension }) else { return nil }
        var sum = [Float](repeating: 0, count: dimension)
        for item in usable {
            for index in 0..<dimension { sum[index] += item.vector[index] * Float(item.weight) }
        }
        return normalized(sum)
    }

    static func encode(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func decode(_ data: Data) -> [Float] {
        guard data.count % MemoryLayout<Float>.size == 0 else { return [] }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

/// The diarization run behind one recording's current turns: a fresh random
/// token per accepted run (not a counter, so a run can never reuse the
/// generation of a run that was overwritten). Voiceprints and meeting voice
/// embeddings record the generation they came from; a temporary speaker id
/// such as `speaker-1` only means the same voice within one generation.
struct RecordingDiarizationGeneration: Codable, Equatable, Sendable {
    let recordingID: UUID
    let generation: UUID
}

extension Meeting {
    /// The generation of the recording's current turns; nil for a recording
    /// diarized before generations existed (or never diarized).
    func diarizationGeneration(for recordingID: UUID) -> UUID? {
        diarizationGenerations.last { $0.recordingID == recordingID }?.generation
    }

    mutating func setDiarizationGeneration(_ generation: UUID, for recordingID: UUID) {
        diarizationGenerations.removeAll { $0.recordingID == recordingID }
        diarizationGenerations.append(RecordingDiarizationGeneration(recordingID: recordingID, generation: generation))
    }
}

/// One saved sample of a person's voice, from a voice the owner named.
struct Voiceprint: Identifiable, Equatable, Sendable {
    let id: UUID
    let personID: UUID
    let vector: [Float]
    let createdAt: Date
    let sourceMeetingID: UUID?
    let sourceRecordingID: UUID?
    let sourceTemporarySpeakerID: String?
    /// The diarization generation of the source voice; nil for legacy rows.
    let sourceDiarizationGeneration: UUID?

    init(
        id: UUID = UUID(),
        personID: UUID,
        vector: [Float],
        createdAt: Date = .now,
        sourceMeetingID: UUID? = nil,
        sourceRecordingID: UUID? = nil,
        sourceTemporarySpeakerID: String? = nil,
        sourceDiarizationGeneration: UUID? = nil
    ) {
        self.id = id
        self.personID = personID
        self.vector = vector
        self.createdAt = createdAt
        self.sourceMeetingID = sourceMeetingID
        self.sourceRecordingID = sourceRecordingID
        self.sourceTemporarySpeakerID = sourceTemporarySpeakerID
        self.sourceDiarizationGeneration = sourceDiarizationGeneration
    }
}

/// The embedding of one raw diarization speaker of one recording.
struct MeetingVoiceEmbedding: Equatable, Sendable {
    let meetingID: UUID
    let sourceRecordingID: UUID
    let temporarySpeakerID: String
    let vector: [Float]
    /// Seconds of speech the embedding was averaged over.
    let speechDuration: TimeInterval
    /// The diarization generation of the turns it was computed from; nil
    /// for legacy rows.
    var diarizationGeneration: UUID? = nil
}

/// What a voiceprint or embedding write did.
enum VoiceDataWriteResult: Equatable, Sendable {
    case saved
    /// The source meeting no longer exists (deleted meanwhile): nothing
    /// was written, so no biometric data outlives its meeting.
    case sourceMeetingGone
    /// The source voice is no longer named as that person (the name was
    /// removed or changed meanwhile) or was marked «No es una voz»: nothing
    /// was written.
    case sourceVoiceNoLongerNamed
    /// The recording was diarized again since the voice was taken: its
    /// speaker ids now mean other voices. Nothing was written or deleted.
    case sourceDiarizationReplaced
}

extension VoiceNaming {
    /// Whether a voiceprint may still be taken from its source voice: the
    /// voice is named as the voiceprint's person and not marked «No es una
    /// voz». A voiceprint with no source voice is not restricted.
    /// Whether the voiceprint's source voice belongs to the recording's
    /// current diarization (legacy nil only matches a recording that has not
    /// been diarized again since generations exist).
    static func voiceprintSourceIsCurrent(_ voiceprint: Voiceprint, in meeting: Meeting) -> Bool {
        guard let recordingID = voiceprint.sourceRecordingID else { return true }
        return voiceprint.sourceDiarizationGeneration == meeting.diarizationGeneration(for: recordingID)
    }

    static func voiceprintSourceIsStillNamed(_ voiceprint: Voiceprint, in meeting: Meeting) -> Bool {
        guard let recordingID = voiceprint.sourceRecordingID,
              let speakerID = voiceprint.sourceTemporarySpeakerID else { return true }
        let voice = MeetingVoice(sourceRecordingID: recordingID, speakerID: speakerID)
        return !isNotAVoice(voice, in: meeting) && assignedPersonID(of: voice, in: meeting) == voiceprint.personID
    }
}

/// Local storage of voiceprints and meeting voice embeddings.
protocol VoiceprintStore: Sendable {
    func voiceprints() async throws -> [Voiceprint]
    /// Adds and keeps only the newest `cap` voiceprints of that person. A
    /// voiceprint whose source meeting no longer exists is not written
    /// (checked in the same step as the insert); one with no source meeting
    /// always is.
    @discardableResult
    func addVoiceprint(_ voiceprint: Voiceprint, cap: Int) async throws -> VoiceDataWriteResult
    /// The voiceprint of a voice the owner just named, replacing the ones
    /// taken from that voice before. All in one step, and only while that
    /// voice is still named as the voiceprint's person and not marked «No es
    /// una voz»: otherwise no voiceprint is touched and the result is
    /// `.sourceVoiceNoLongerNamed`. A name removed or changed, or a «No es
    /// una voz», given while this was pending wins, and a later name's
    /// voiceprint is never removed by an earlier, stale naming.
    @discardableResult
    func replaceVoiceprintOfNamedVoice(_ voiceprint: Voiceprint, cap: Int) async throws -> VoiceDataWriteResult
    /// After a name is removed: removes the voice's voiceprints of
    /// `personIDs` (the people unlinked), re-checking the stored meeting in
    /// the same step: a person the voice is named as again by then keeps
    /// them, and voiceprints of anyone else (a newer name) are never touched.
    /// `generation` is the recording's diarization generation the unlinked
    /// voice belonged to: if the recording was diarized again since, nothing
    /// is deleted; otherwise only voiceprints of that generation are.
    func pruneVoiceprintsOfUnnamedVoice(
        meetingID: UUID, voice: MeetingVoice, generation: UUID?, personIDs: Set<UUID>
    ) async throws
    func deleteVoiceprints(personID: UUID) async throws
    /// Removes voiceprints taken from one voice (when its name is removed).
    func deleteVoiceprints(meetingID: UUID, sourceRecordingID: UUID, temporarySpeakerID: String) async throws
    func meetingVoiceEmbeddings(meetingID: UUID) async throws -> [MeetingVoiceEmbedding]
    /// Replaces one recording's embeddings (a new diarization run); nothing
    /// is written when the meeting no longer exists.
    @discardableResult
    func replaceMeetingVoiceEmbeddings(
        meetingID: UUID,
        sourceRecordingID: UUID,
        with embeddings: [MeetingVoiceEmbedding]
    ) async throws -> VoiceDataWriteResult
    /// Replaces one recording's embeddings computed from the turns of
    /// diarization `generation` (a diarization run, or «Calcular huellas»
    /// from the existing turns: pass `currentDiarizationGeneration`). Written
    /// only while that is still the recording's current generation, checked
    /// in the same step (`.sourceDiarizationReplaced` otherwise). The rows
    /// are stamped with `generation`.
    @discardableResult
    func replaceMeetingVoiceEmbeddings(
        meetingID: UUID,
        sourceRecordingID: UUID,
        generation: UUID?,
        with embeddings: [MeetingVoiceEmbedding]
    ) async throws -> VoiceDataWriteResult
}

extension VoiceprintStore {
    /// Only for stores that cannot see the meeting (test wrappers forwarding
    /// to a real store): not atomic and without the name check. The SQLite
    /// repository and `InMemoryVoiceprintStore` implement the guarded version.
    @discardableResult
    func replaceVoiceprintOfNamedVoice(_ voiceprint: Voiceprint, cap: Int) async throws -> VoiceDataWriteResult {
        if let meetingID = voiceprint.sourceMeetingID, let recordingID = voiceprint.sourceRecordingID,
           let speakerID = voiceprint.sourceTemporarySpeakerID {
            try await deleteVoiceprints(meetingID: meetingID, sourceRecordingID: recordingID, temporarySpeakerID: speakerID)
        }
        return try await addVoiceprint(voiceprint, cap: cap)
    }

    /// Only for test wrappers (see above): removes the voice's voiceprints
    /// without re-checking the meeting.
    func pruneVoiceprintsOfUnnamedVoice(
        meetingID: UUID, voice: MeetingVoice, generation: UUID?, personIDs: Set<UUID>
    ) async throws {
        try await deleteVoiceprints(meetingID: meetingID, sourceRecordingID: voice.sourceRecordingID, temporarySpeakerID: voice.speakerID)
    }

    /// Only for test wrappers (see above): no generation check.
    @discardableResult
    func replaceMeetingVoiceEmbeddings(
        meetingID: UUID, sourceRecordingID: UUID, generation: UUID?, with embeddings: [MeetingVoiceEmbedding]
    ) async throws -> VoiceDataWriteResult {
        try await replaceMeetingVoiceEmbeddings(meetingID: meetingID, sourceRecordingID: sourceRecordingID, with: embeddings)
    }
}

actor InMemoryVoiceprintStore: VoiceprintStore {
    private var prints: [Voiceprint] = []
    private var embeddings: [MeetingVoiceEmbedding] = []
    private var deletedMeetingIDs: Set<UUID> = []
    private let meetingExists: @Sendable (UUID) async -> Bool
    private let sourceVoiceIsNamed: @Sendable (Voiceprint) async -> Bool
    private let currentGeneration: @Sendable (_ meetingID: UUID, _ recordingID: UUID) async -> UUID?

    /// `meetingExists` plays the role of the meetings table; meetings passed
    /// to `deleteMeeting(id:)` never exist again. `sourceVoiceIsNamed` plays
    /// the role of the meeting's assignments and decisions for
    /// `replaceVoiceprintOfNamedVoice` (see `VoiceNaming.voiceprintSourceIsStillNamed`).
    /// `currentGeneration` plays the role of the meeting's diarization
    /// generations; `invalidateDiarization` the meeting save that replaces
    /// a recording's turns.
    init(
        meetingExists: @escaping @Sendable (UUID) async -> Bool = { _ in true },
        sourceVoiceIsNamed: @escaping @Sendable (Voiceprint) async -> Bool = { _ in true },
        currentGeneration: @escaping @Sendable (_ meetingID: UUID, _ recordingID: UUID) async -> UUID? = { _, _ in nil }
    ) {
        self.meetingExists = meetingExists
        self.sourceVoiceIsNamed = sourceVoiceIsNamed
        self.currentGeneration = currentGeneration
    }

    /// Like the meeting save of a new diarization: the recording's
    /// voiceprints and embeddings of any other generation go.
    func invalidateDiarization(meetingID: UUID, recordingID: UUID, keeping generation: UUID?) {
        prints.removeAll {
            $0.sourceMeetingID == meetingID && $0.sourceRecordingID == recordingID
                && $0.sourceDiarizationGeneration != generation
        }
        embeddings.removeAll {
            $0.meetingID == meetingID && $0.sourceRecordingID == recordingID && $0.diarizationGeneration != generation
        }
    }

    func voiceprints() -> [Voiceprint] { prints }

    /// Like the database deletion: the meeting's voiceprints and embeddings
    /// go, and later writes for it are refused.
    func deleteMeeting(id: UUID) {
        deletedMeetingIDs.insert(id)
        prints.removeAll { $0.sourceMeetingID == id }
        embeddings.removeAll { $0.meetingID == id }
    }

    private func exists(_ meetingID: UUID) async -> Bool {
        guard !deletedMeetingIDs.contains(meetingID) else { return false }
        let exists = await meetingExists(meetingID)
        return exists && !deletedMeetingIDs.contains(meetingID)
    }

    @discardableResult
    func addVoiceprint(_ voiceprint: Voiceprint, cap: Int) async -> VoiceDataWriteResult {
        if let source = voiceprint.sourceMeetingID, !(await exists(source)) { return .sourceMeetingGone }
        append(voiceprint, cap: cap)
        return .saved
    }

    private func append(_ voiceprint: Voiceprint, cap: Int) {
        prints.append(voiceprint)
        let own = prints.filter { $0.personID == voiceprint.personID }
            .sorted { $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt > $1.createdAt }
        let kept = Set(own.prefix(max(1, cap)).map(\.id))
        prints.removeAll { $0.personID == voiceprint.personID && !kept.contains($0.id) }
    }

    /// Mirrors the SQLite semantics, with the closures answering for the
    /// meeting: checks first; only then removes the voice's earlier
    /// voiceprints and appends, with no suspension in between.
    @discardableResult
    func replaceVoiceprintOfNamedVoice(_ voiceprint: Voiceprint, cap: Int) async -> VoiceDataWriteResult {
        if let source = voiceprint.sourceMeetingID, !(await exists(source)) { return .sourceMeetingGone }
        if let meetingID = voiceprint.sourceMeetingID, let recordingID = voiceprint.sourceRecordingID,
           await currentGeneration(meetingID, recordingID) != voiceprint.sourceDiarizationGeneration {
            return .sourceDiarizationReplaced
        }
        guard await sourceVoiceIsNamed(voiceprint) else { return .sourceVoiceNoLongerNamed }
        if let source = voiceprint.sourceMeetingID, deletedMeetingIDs.contains(source) { return .sourceMeetingGone }
        if let meetingID = voiceprint.sourceMeetingID, let recordingID = voiceprint.sourceRecordingID,
           let speakerID = voiceprint.sourceTemporarySpeakerID {
            prints.removeAll {
                $0.sourceMeetingID == meetingID && $0.sourceRecordingID == recordingID
                    && $0.sourceTemporarySpeakerID == speakerID
                    && $0.sourceDiarizationGeneration == voiceprint.sourceDiarizationGeneration
            }
        }
        append(voiceprint, cap: cap)
        return .saved
    }

    /// Mirrors the SQLite semantics: a voiceprint of the unlinked people
    /// goes unless its voice is named as that person again.
    func pruneVoiceprintsOfUnnamedVoice(
        meetingID: UUID, voice: MeetingVoice, generation: UUID?, personIDs: Set<UUID>
    ) async {
        guard await currentGeneration(meetingID, voice.sourceRecordingID) == generation else { return }
        let candidates = prints.filter {
            $0.sourceMeetingID == meetingID && $0.sourceRecordingID == voice.sourceRecordingID
                && $0.sourceTemporarySpeakerID == voice.speakerID && personIDs.contains($0.personID)
                && $0.sourceDiarizationGeneration == generation
        }
        var doomed = Set<UUID>()
        for candidate in candidates where !(await sourceVoiceIsNamed(candidate)) { doomed.insert(candidate.id) }
        prints.removeAll { doomed.contains($0.id) }
    }

    func deleteVoiceprints(personID: UUID) { prints.removeAll { $0.personID == personID } }

    func deleteVoiceprints(meetingID: UUID, sourceRecordingID: UUID, temporarySpeakerID: String) {
        prints.removeAll {
            $0.sourceMeetingID == meetingID && $0.sourceRecordingID == sourceRecordingID
                && $0.sourceTemporarySpeakerID == temporarySpeakerID
        }
    }

    func meetingVoiceEmbeddings(meetingID: UUID) -> [MeetingVoiceEmbedding] {
        embeddings.filter { $0.meetingID == meetingID }
    }

    @discardableResult
    func replaceMeetingVoiceEmbeddings(
        meetingID: UUID,
        sourceRecordingID: UUID,
        with new: [MeetingVoiceEmbedding]
    ) async -> VoiceDataWriteResult {
        guard await exists(meetingID) else { return .sourceMeetingGone }
        embeddings.removeAll { $0.meetingID == meetingID && $0.sourceRecordingID == sourceRecordingID }
        embeddings.append(contentsOf: new)
        return .saved
    }

    @discardableResult
    func replaceMeetingVoiceEmbeddings(
        meetingID: UUID, sourceRecordingID: UUID, generation: UUID?, with new: [MeetingVoiceEmbedding]
    ) async -> VoiceDataWriteResult {
        guard await exists(meetingID) else { return .sourceMeetingGone }
        guard await currentGeneration(meetingID, sourceRecordingID) == generation else { return .sourceDiarizationReplaced }
        embeddings.removeAll { $0.meetingID == meetingID && $0.sourceRecordingID == sourceRecordingID }
        embeddings.append(contentsOf: new.map {
            var stamped = $0
            stamped.diarizationGeneration = generation
            return stamped
        })
        return .saved
    }
}

/// A voice to name: one canonical speaker (after merges) of one recording.
struct MeetingVoice: Hashable, Sendable, Identifiable {
    let sourceRecordingID: UUID
    let speakerID: String
    var id: String { "\(sourceRecordingID.uuidString)-\(speakerID)" }
}

struct VoiceCandidate: Equatable, Sendable {
    enum Source: Int, Comparable, Sendable {
        case plannedAttendee, calendarAttendee, previouslyAssigned, voiceprint
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let personID: UUID
    /// Best cosine similarity to this person's voiceprints; nil without any.
    let similarity: Double?
    let sources: Set<Source>
}

/// One question for the owner: who is this voice? An echo pair (the same
/// remote speech heard on the call and leaking into the microphone) is one
/// question; confirming names both voices.
struct VoiceNamingItem: Identifiable, Equatable, Sendable {
    let voice: MeetingVoice
    let channel: AudioRecordingReference.Channel
    let echoOf: MeetingVoice?
    let assignedPersonID: UUID?
    let candidates: [VoiceCandidate]
    /// «Probablemente: X». Never assigned without the owner confirming.
    let likelyPersonID: UUID?
    var id: String { voice.id }
}

struct VoiceSplitSuggestion: Identifiable, Equatable, Sendable {
    let sourceRecordingID: UUID
    /// The voice with more speech; the other is merged into it.
    let keep: String
    let merge: String
    let similarity: Double
    var id: String { "\(sourceRecordingID.uuidString)-\(keep)-\(merge)" }
}

enum VoiceNaming {
    /// Canonical voices of every diarized recording, microphone first.
    static func voices(in meeting: Meeting) -> [MeetingVoice] {
        let resolver = SpeakerClusterResolver()
        return TemporarySpeakerDisplayName.diarizedRecordings(in: meeting).flatMap { recording in
            Set(meeting.diarizationTurns.compactMap { turn -> String? in
                guard turn.sourceRecordingID == recording.id else { return nil }
                return resolver.canonicalTemporarySpeakerID(
                    for: turn.temporarySpeakerID, meetingID: meeting.id,
                    sourceRecordingID: recording.id, corrections: meeting.speakerClusterCorrections
                )
            })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { MeetingVoice(sourceRecordingID: recording.id, speakerID: $0) }
        }
    }

    /// The raw speakers merged into `voice` (itself included).
    static func rawSpeakers(of voice: MeetingVoice, in meeting: Meeting) -> Set<String> {
        let resolver = SpeakerClusterResolver()
        return Set(meeting.diarizationTurns.compactMap { turn -> String? in
            guard turn.sourceRecordingID == voice.sourceRecordingID,
                  resolver.canonicalTemporarySpeakerID(
                    for: turn.temporarySpeakerID, meetingID: meeting.id,
                    sourceRecordingID: voice.sourceRecordingID, corrections: meeting.speakerClusterCorrections
                  ) == voice.speakerID else { return nil }
            return turn.temporarySpeakerID
        })
    }

    /// The voice's embedding: its raw speakers' embeddings weighted by
    /// speech. Only embeddings of the recording's current diarization
    /// generation count (a cached embedding of an earlier run, whose speaker
    /// ids named other voices, is ignored); `generation` is that generation,
    /// to be carried to any write derived from the vector.
    static func embedding(
        of voice: MeetingVoice, in meeting: Meeting, embeddings: [MeetingVoiceEmbedding]
    ) -> (vector: [Float], speechDuration: TimeInterval, generation: UUID?)? {
        let raw = rawSpeakers(of: voice, in: meeting)
        let generation = meeting.diarizationGeneration(for: voice.sourceRecordingID)
        let own = embeddings.filter {
            $0.meetingID == meeting.id && $0.sourceRecordingID == voice.sourceRecordingID
                && raw.contains($0.temporarySpeakerID) && $0.diarizationGeneration == generation
        }
        guard let vector = VoiceVector.mean(own.map { ($0.vector, $0.speechDuration) }) else { return nil }
        return (vector, own.reduce(0) { $0 + $1.speechDuration }, generation)
    }

    static func assignedPersonID(of voice: MeetingVoice, in meeting: Meeting) -> UUID? {
        meeting.speakerPersonAssignments.first {
            $0.sourceRecordingID == voice.sourceRecordingID && $0.canonicalTemporarySpeakerID == voice.speakerID
        }.flatMap { assignment in
            meeting.participants.first { $0.id == assignment.meetingParticipantID }?.personID
        }
    }

    static func hasDecision(_ kind: VoiceNamingDecision.Kind, for voice: MeetingVoice, in meeting: Meeting) -> Bool {
        meeting.voiceNamingDecisions.contains { $0.kind == kind && $0.concerns(voice) }
    }

    /// «No es una voz»: not offered, not paired, not a speaker.
    static func isNotAVoice(_ voice: MeetingVoice, in meeting: Meeting) -> Bool {
        hasDecision(.notAVoice, for: voice, in: meeting)
    }

    /// «Ahora no»: not asked again in «¿Quién habla?».
    static func isDeferred(_ voice: MeetingVoice, in meeting: Meeting) -> Bool {
        hasDecision(.notNow, for: voice, in: meeting)
    }

    static func areMarkedDistinct(recordingID: UUID, _ lhs: String, _ rhs: String, in meeting: Meeting) -> Bool {
        meeting.voiceNamingDecisions.contains {
            $0.kind == .distinctVoices && $0.sourceRecordingID == recordingID
                && Set([$0.speakerID, $0.otherSpeakerID ?? ""]) == Set([lhs, rhs])
        }
    }

    /// The meeting's decisions after the voices of `recordingID` are
    /// regrouped by `corrections` (a merge). Decisions are keyed by the
    /// canonical voice at the time, so they move to the new canonical voice:
    /// - «Son distintas» is remapped to both new voices, dropped when both
    ///   are now the same voice, and deduplicated.
    /// - «No es una voz» and «Ahora no» stay on the merged voice only when
    ///   every voice merged into it had them. If one of them was a real voice
    ///   (named, or simply not marked), the merged voice is a voice and is
    ///   asked about again; «No es una voz» never hides a named voice.
    static func decisionsAfterRegrouping(
        in meeting: Meeting, recordingID: UUID, corrections: [SpeakerClusterCorrection]
    ) -> [VoiceNamingDecision] {
        let resolver = SpeakerClusterResolver()
        func resolve(_ id: String, _ corrections: [SpeakerClusterCorrection]) -> String {
            resolver.canonicalTemporarySpeakerID(
                for: id, meetingID: meeting.id, sourceRecordingID: recordingID, corrections: corrections
            )
        }
        let raw = Set(meeting.diarizationTurns.compactMap { $0.sourceRecordingID == recordingID ? $0.temporarySpeakerID : nil })
        // New canonical voice → the old canonical voices it is made of.
        var members: [String: Set<String>] = [:]
        for id in raw {
            members[resolve(id, corrections), default: []].insert(resolve(id, meeting.speakerClusterCorrections))
        }
        var result: [VoiceNamingDecision] = []
        let own = meeting.voiceNamingDecisions.filter { $0.sourceRecordingID == recordingID }
        var seen = Set<String>()
        for decision in meeting.voiceNamingDecisions {
            guard decision.sourceRecordingID == recordingID else {
                result.append(decision)   // other recordings: untouched, in place
                continue
            }
            let speaker = resolve(decision.speakerID, corrections)
            switch decision.kind {
            case .distinctVoices:
                guard let otherID = decision.otherSpeakerID else { continue }
                let other = resolve(otherID, corrections)
                guard speaker != other, seen.insert("d|" + [speaker, other].sorted().joined(separator: "|")).inserted else { continue }
                result.append(VoiceNamingDecision(
                    id: decision.id, meetingID: decision.meetingID, sourceRecordingID: recordingID,
                    speakerID: speaker, otherSpeakerID: other, kind: .distinctVoices, decidedAt: decision.decidedAt
                ))
            case .notAVoice, .notNow:
                let marked = Set(own.filter { $0.kind == decision.kind }.map(\.speakerID))
                guard (members[speaker] ?? [decision.speakerID]).isSubset(of: marked),
                      seen.insert("\(decision.kind.rawValue)|\(speaker)").inserted else { continue }
                result.append(VoiceNamingDecision(
                    id: decision.id, meetingID: decision.meetingID, sourceRecordingID: recordingID,
                    speakerID: speaker, kind: decision.kind, decidedAt: decision.decidedAt
                ))
            }
        }
        return result
    }

    /// Microphone voice → call voice it echoes. Either signal pairs: the
    /// transcript text (`textEchoPairs`) or the timing of both channels'
    /// speech corroborated by the voices' embeddings (`acousticEchoPairs`).
    /// When both find a partner, the text one wins. Voices marked «No es una
    /// voz» are never paired.
    static func echoPairs(
        in meeting: Meeting, embeddings: [MeetingVoiceEmbedding] = []
    ) -> [MeetingVoice: MeetingVoice] {
        var pairs = acousticEchoPairs(in: meeting, embeddings: embeddings)
        for (micVoice, callVoice) in textEchoPairs(in: meeting) { pairs[micVoice] = callVoice }
        return pairs.filter { !isNotAVoice($0.key, in: meeting) && !isNotAVoice($0.value, in: meeting) }
    }

    /// A microphone voice is an echo only when most of its transcribed speech
    /// is flagged as `possiblePlaybackLeakage`; one stray finding on the
    /// owner's voice never pairs it with a remote person.
    static func textEchoPairs(in meeting: Meeting) -> [MeetingVoice: MeetingVoice] {
        let attribution = TranscriptSpeakerAttribution()
        let segments = Dictionary(uniqueKeysWithValues: meeting.transcriptSegments.map { ($0.id, $0) })
        func voice(of segment: TranscriptSegment) -> MeetingVoice? {
            guard let recordingID = segment.sourceRecordingID,
                  let speaker = attribution.temporarySpeakerID(
                    for: segment, turns: meeting.diarizationTurns, corrections: meeting.speakerClusterCorrections
                  ) else { return nil }
            return MeetingVoice(sourceRecordingID: recordingID, speakerID: speaker)
        }
        var flagged: [MeetingVoice: TimeInterval] = [:]
        var partners: [MeetingVoice: [MeetingVoice: TimeInterval]] = [:]
        for finding in meeting.crossChannelTranscriptFindings where finding.kind == .possiblePlaybackLeakage {
            guard let micSegment = segments[finding.microphoneSegmentID],
                  let micVoice = voice(of: micSegment) else { continue }
            let duration = micSegment.endTime - micSegment.startTime
            flagged[micVoice, default: 0] += duration
            for systemID in finding.systemAudioSegmentIDs {
                guard let systemSegment = segments[systemID], let systemVoice = voice(of: systemSegment) else { continue }
                partners[micVoice, default: [:]][systemVoice, default: 0] += systemSegment.endTime - systemSegment.startTime
            }
        }
        var pairs: [MeetingVoice: MeetingVoice] = [:]
        for (micVoice, flaggedDuration) in flagged {
            let total = meeting.transcriptSegments
                .filter { voice(of: $0) == micVoice }
                .reduce(0) { $0 + ($1.endTime - $1.startTime) }
            guard total > 0, flaggedDuration / total >= VoiceIdentityPolicy.minimumEchoShare,
                  let partner = partners[micVoice]?.max(by: {
                      $0.value == $1.value ? $0.key.id > $1.key.id : $0.value < $1.value
                  })?.key else { continue }
            pairs[micVoice] = partner
        }
        return pairs
    }

    /// The acoustic echo test, independent of the text. A microphone voice
    /// echoes a call voice when
    /// one and the same call voice gives both signals:
    /// - at least `minimumAcousticEchoOverlapShare` of the microphone voice's
    ///   speech time (its diarization turns, on the meeting timeline)
    ///   coincides with that call voice's speech, allowing `maximumEchoLag`;
    /// - corroborated: the embeddings are at least
    ///   `minimumEchoVoiceSimilarity` close.
    /// Among the call voices that pass both, the partner is the one with the
    /// most coinciding time, then the closest embedding. Coinciding with one
    /// call voice while sounding like another pairs nothing.
    ///
    /// Overlap without corroboration is a room person talking over the call
    /// and is never paired. Level (mic quieter than the call) is not used:
    /// the energy envelopes exist only while the cross-channel analysis
    /// decodes both recordings and are not kept, so using them here would
    /// mean decoding audio whenever the voices are listed.
    ///
    /// Needs both channels diarized with timeline offsets (as the transcript
    /// reconciler); a reliable channel alignment is applied to the microphone.
    /// A microphone voice the owner already named is paired only with a call
    /// voice named as the same person.
    static func acousticEchoPairs(
        in meeting: Meeting, embeddings: [MeetingVoiceEmbedding]
    ) -> [MeetingVoice: MeetingVoice] {
        guard !embeddings.isEmpty else { return [:] }
        let recordings = Dictionary(meeting.audioRecordings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let all = voices(in: meeting)
        let micVoices = all.filter { recordings[$0.sourceRecordingID]?.channel == .microphone }
        let callVoices = all.filter { recordings[$0.sourceRecordingID]?.channel == .systemAudio }
        guard !micVoices.isEmpty, !callVoices.isEmpty else { return [:] }
        let alignment = meeting.channelAlignmentEstimate.flatMap { $0.isReliable ? $0 : nil }

        func speech(of voice: MeetingVoice) -> [ClosedRange<TimeInterval>] {
            guard let recording = recordings[voice.sourceRecordingID] else { return [] }
            let raw = rawSpeakers(of: voice, in: meeting)
            return EchoTimeline.union(meeting.diarizationTurns.compactMap { turn in
                guard turn.sourceRecordingID == voice.sourceRecordingID, raw.contains(turn.temporarySpeakerID),
                      var start = recording.meetingTimelineTime(forRecordingTime: turn.startTime),
                      var end = recording.meetingTimelineTime(forRecordingTime: turn.endTime) else { return nil }
                if recording.channel == .microphone, let alignment {
                    start -= alignment.microphoneDelay(at: start)
                    end -= alignment.microphoneDelay(at: end)
                }
                return start...max(start, end)
            })
        }
        let lag = VoiceIdentityPolicy.maximumEchoLag
        let callSpeech = Dictionary(uniqueKeysWithValues: callVoices.map { ($0, EchoTimeline.expanded(speech(of: $0), by: lag)) })
        let callVectors = callVoices.compactMap { voice in
            embedding(of: voice, in: meeting, embeddings: embeddings).map { (voice, $0.vector) }
        }

        var pairs: [MeetingVoice: MeetingVoice] = [:]
        for micVoice in micVoices {
            let own = speech(of: micVoice)
            let total = EchoTimeline.duration(own)
            guard total > 0,
                  let micVector = embedding(of: micVoice, in: meeting, embeddings: embeddings)?.vector else { continue }
            let named = assignedPersonID(of: micVoice, in: meeting)
            let corroborated = callVectors.compactMap { callVoice, callVector -> (MeetingVoice, TimeInterval, Double)? in
                guard let similarity = VoiceVector.cosine(micVector, callVector),
                      similarity >= VoiceIdentityPolicy.minimumEchoVoiceSimilarity else { return nil }
                if let named, assignedPersonID(of: callVoice, in: meeting) != named { return nil }
                let together = EchoTimeline.overlap(own, callSpeech[callVoice] ?? [])
                guard together / total >= VoiceIdentityPolicy.minimumAcousticEchoOverlapShare else { return nil }
                return (callVoice, together, similarity)
            }
            guard let partner = corroborated.max(by: { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
                if lhs.2 != rhs.2 { return lhs.2 < rhs.2 }
                return lhs.0.id > rhs.0.id
            }) else { continue }
            pairs[micVoice] = partner.0
        }
        return pairs
    }

    /// One item per voice to name (echo pairs as one item, on the call voice).
    static func items(
        for meeting: Meeting,
        persons: [Person],
        embeddings: [MeetingVoiceEmbedding],
        voiceprints: [Voiceprint],
        previouslyAssignedPersonIDs: Set<UUID>
    ) -> [VoiceNamingItem] {
        let known = Set(persons.map(\.id))
        let names = Dictionary(uniqueKeysWithValues: persons.map { ($0.id, $0.displayName) })
        let echoes = echoPairs(in: meeting, embeddings: embeddings)
        let echoedCallVoices = Dictionary(
            echoes.map { ($0.value, $0.key) }, uniquingKeysWith: { lhs, rhs in lhs.id < rhs.id ? lhs : rhs }
        )
        var pool: [UUID: Set<VoiceCandidate.Source>] = [:]
        for id in meeting.plannedAttendeePersonIDs where known.contains(id) { pool[id, default: []].insert(.plannedAttendee) }
        let calendarMatch = CalendarEventSelector.match(
            attendeeNames: meeting.calendarEvent?.attendeeNames ?? [], persons: persons
        )
        for id in calendarMatch.personIDs { pool[id, default: []].insert(.calendarAttendee) }
        for id in previouslyAssignedPersonIDs where known.contains(id) { pool[id, default: []].insert(.previouslyAssigned) }
        let printsByPerson = Dictionary(grouping: voiceprints.filter { known.contains($0.personID) }, by: \.personID)

        return voices(in: meeting).compactMap { voice -> VoiceNamingItem? in
            guard echoes[voice] == nil else { return nil }   // named with its call voice
            guard !isNotAVoice(voice, in: meeting) else { return nil }   // «No es una voz»
            let channel = meeting.audioRecordings.first { $0.id == voice.sourceRecordingID }?.channel ?? .microphone
            let echo = echoedCallVoices[voice]
            let assigned = assignedPersonID(of: voice, in: meeting)
            // People already on another voice of this meeting are not offered again.
            let taken = Set(voices(in: meeting).filter { $0 != voice && $0 != echo }
                .compactMap { assignedPersonID(of: $0, in: meeting) })
            let vector = embedding(of: voice, in: meeting, embeddings: embeddings)?.vector
            var sources = pool
            var similarities: [UUID: Double] = [:]
            if let vector {
                for (personID, prints) in printsByPerson {
                    guard let best = prints.compactMap({ VoiceVector.cosine(vector, $0.vector) }).max() else { continue }
                    similarities[personID] = best
                    if best >= VoiceIdentityPolicy.candidateThreshold { sources[personID, default: []].insert(.voiceprint) }
                }
            }
            let candidates = sources
                .filter { !taken.contains($0.key) }
                .map { VoiceCandidate(personID: $0.key, similarity: similarities[$0.key], sources: $0.value) }
                .sorted { lhs, rhs in
                    let left = lhs.similarity ?? -1, right = rhs.similarity ?? -1
                    if left != right { return left > right }
                    let leftSource = lhs.sources.min()!, rightSource = rhs.sources.min()!
                    if leftSource != rightSource { return leftSource < rightSource }
                    return (names[lhs.personID] ?? "").localizedStandardCompare(names[rhs.personID] ?? "") == .orderedAscending
                }
            var likely: UUID?
            if let top = candidates.first, let best = top.similarity, best >= VoiceIdentityPolicy.likelyThreshold {
                let next = candidates.dropFirst().first?.similarity ?? -1
                if best - next >= VoiceIdentityPolicy.likelyMargin { likely = top.personID }
            }
            return VoiceNamingItem(
                voice: voice, channel: channel, echoOf: echo, assignedPersonID: assigned,
                candidates: candidates, likelyPersonID: assigned == nil ? likely : nil
            )
        }
    }

    /// Pairs of voices of one channel that sound like the same person.
    static func splitSuggestions(for meeting: Meeting, embeddings: [MeetingVoiceEmbedding]) -> [VoiceSplitSuggestion] {
        let all = voices(in: meeting).filter { !isNotAVoice($0, in: meeting) }
        var result: [VoiceSplitSuggestion] = []
        for recordingID in Set(all.map(\.sourceRecordingID)).sorted(by: { $0.uuidString < $1.uuidString }) {
            let own = all.filter { $0.sourceRecordingID == recordingID }.compactMap { voice in
                embedding(of: voice, in: meeting, embeddings: embeddings).map { (voice: voice, value: $0) }
            }
            for (index, lhs) in own.enumerated() {
                for rhs in own.dropFirst(index + 1) {
                    // Two different people already named: not a split.
                    let lhsPerson = assignedPersonID(of: lhs.voice, in: meeting)
                    let rhsPerson = assignedPersonID(of: rhs.voice, in: meeting)
                    if let lhsPerson, let rhsPerson, lhsPerson != rhsPerson { continue }
                    // «Son distintas» was answered for this pair.
                    if areMarkedDistinct(recordingID: recordingID, lhs.voice.speakerID, rhs.voice.speakerID, in: meeting) {
                        continue
                    }
                    guard let similarity = VoiceVector.cosine(lhs.value.vector, rhs.value.vector),
                          similarity >= VoiceIdentityPolicy.samePersonThreshold else { continue }
                    let lhsKeeps = lhs.value.speechDuration >= rhs.value.speechDuration
                    result.append(VoiceSplitSuggestion(
                        sourceRecordingID: recordingID,
                        keep: lhsKeeps ? lhs.voice.speakerID : rhs.voice.speakerID,
                        merge: lhsKeeps ? rhs.voice.speakerID : lhs.voice.speakerID,
                        similarity: similarity
                    ))
                }
            }
        }
        return result
    }
}

/// Interval arithmetic on the meeting timeline for the acoustic echo test.
enum EchoTimeline {
    static func union(_ intervals: [ClosedRange<TimeInterval>]) -> [ClosedRange<TimeInterval>] {
        var result: [ClosedRange<TimeInterval>] = []
        for interval in intervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, interval.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, interval.upperBound)
            } else {
                result.append(interval)
            }
        }
        return result
    }

    static func expanded(_ intervals: [ClosedRange<TimeInterval>], by margin: TimeInterval) -> [ClosedRange<TimeInterval>] {
        union(intervals.map { ($0.lowerBound - margin)...($0.upperBound + margin) })
    }

    static func duration(_ intervals: [ClosedRange<TimeInterval>]) -> TimeInterval {
        union(intervals).reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }

    /// Time covered by both lists.
    static func overlap(_ lhs: [ClosedRange<TimeInterval>], _ rhs: [ClosedRange<TimeInterval>]) -> TimeInterval {
        let left = union(lhs), right = union(rhs)
        var total: TimeInterval = 0
        var index = 0
        for interval in left {
            while index < right.count, right[index].upperBound <= interval.lowerBound { index += 1 }
            var cursor = index
            while cursor < right.count, right[cursor].lowerBound < interval.upperBound {
                total += max(0, min(interval.upperBound, right[cursor].upperBound)
                    - max(interval.lowerBound, right[cursor].lowerBound))
                cursor += 1
            }
        }
        return total
    }
}

// MARK: - «Calcular huellas» (11 Dec)

/// Computes per-speaker voice embeddings for a recording's EXISTING
/// diarization turns, without changing them. Meetings diarized before
/// embeddings existed have turns (and often names) but no embeddings, so
/// neither voiceprints nor the acoustic echo test work for them.
protocol VoiceEmbeddingExtracting: Sendable {
    /// Raw `temporarySpeakerID` → embedding (and the speaker's speech time).
    /// Speakers without a usable embedding are left out.
    func voiceEmbeddings(
        for turns: [DiarizationTurn],
        recording: AudioRecordingReference,
        progressHandler: (@Sendable (DiarizationProgress) -> Void)?
    ) async throws -> [String: (vector: [Float], speechDuration: TimeInterval)]
}

/// Gives the existing turns the embeddings of a fresh engine pass over the
/// same audio. The fresh pass's clustering is ignored: each engine segment's
/// embedding goes to the existing speaker whose turns cover most of it, and
/// only when that covers more than `minimumCoverage` of the segment (so a
/// segment straddling two existing speakers contaminates neither). A
/// speaker's vector is the coverage-weighted mean, as in diarization; its
/// speech time is the duration of its own turns, as in diarization.
enum TurnEmbeddingMapper {
    static let minimumCoverage = 0.5

    static func embeddings(
        existingTurns: [DiarizationTurn],
        engineSegments: [(startTime: TimeInterval, endTime: TimeInterval, embedding: [Float]?)]
    ) -> [String: (vector: [Float], speechDuration: TimeInterval)] {
        var items: [String: [(vector: [Float], weight: Double)]] = [:]
        for segment in engineSegments {
            guard let embedding = segment.embedding, segment.endTime > segment.startTime else { continue }
            var coverage: [String: TimeInterval] = [:]
            for turn in existingTurns {
                let overlap = min(turn.endTime, segment.endTime) - max(turn.startTime, segment.startTime)
                if overlap > 0 { coverage[turn.temporarySpeakerID, default: 0] += overlap }
            }
            guard let best = coverage.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }),
                  best.value > minimumCoverage * (segment.endTime - segment.startTime) else { continue }
            items[best.key, default: []].append((embedding, best.value))
        }
        var result: [String: (vector: [Float], speechDuration: TimeInterval)] = [:]
        for (speaker, list) in items {
            guard let vector = VoiceVector.mean(list) else { continue }
            let speech = existingTurns.filter { $0.temporarySpeakerID == speaker }
                .reduce(0) { $0 + max(0, $1.endTime - $1.startTime) }
            result[speaker] = (vector, speech)
        }
        return result
    }
}

/// Which diarization run of a recording embeddings are computed for.
/// Today: the ids of its turns (a re-diarization replaces them all). When
/// the store records a per-recording diarization generation, this becomes
/// that generation (`currentDiarizationGeneration(meetingID:recordingID:)`)
/// and is passed to the guarded replace, which rejects a stale one.
struct DiarizationGenerationToken: Equatable, Sendable {
    let value: String

    static func current(of meeting: Meeting, recordingID: UUID) -> DiarizationGenerationToken {
        DiarizationGenerationToken(value: meeting.diarizationTurns
            .filter { $0.sourceRecordingID == recordingID }
            .map(\.id.uuidString).sorted().joined(separator: ","))
    }
}
