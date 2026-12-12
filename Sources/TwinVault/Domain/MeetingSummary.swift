import CryptoKit
import Foundation

/// Local draft of a recorded meeting's summary (Phase 1 of the TwinVault
/// improvement plan, 10 Dec). A local model writes it after transcription and
/// speaker separation; the owner reads and corrects it, and «Dar por buena»
/// signs it (see `reviewableContentFingerprint` and
/// `publishablePayloadFingerprint`). Nothing here leaves the Mac by itself.
///
/// Persisted inside the meeting payload as an optional field, so meetings
/// saved before it existed decode unchanged.
struct MeetingSummaryDraft: Codable, Equatable, Sendable {
    /// Markdown minutes («acta») with sections and bullets, to read on the Mac.
    var minutes: String
    /// The short summary that goes to Company OS Core: 1–6 lines and at most
    /// 1200 characters (`CoreSummaryLimits`).
    var coreSummary: String
    /// Only commitments whose quote appears literally in the transcript.
    var commitments: [MeetingSummaryCommitment]
    let generatedBy: MeetingSummaryGenerator
    let generatedAt: Date
    /// True once the owner changed the minutes, the Core summary or removed
    /// a commitment.
    var editedByOwner: Bool
    /// Commitments the model proposed that were dropped because their quote
    /// was missing or did not appear literally in the transcript.
    let discardedCommitmentCount: Int
    /// Provenance (11 Dec): `Meeting.transcriptRevision` of the transcript
    /// the draft was written from. Optional and additive: older drafts have
    /// none (encoded only when set, so their payload bytes do not change),
    /// and it is in neither the review nor the approval fingerprint.
    var sourceTranscriptRevision: String?

    init(
        minutes: String,
        coreSummary: String,
        commitments: [MeetingSummaryCommitment],
        generatedBy: MeetingSummaryGenerator,
        generatedAt: Date,
        editedByOwner: Bool = false,
        discardedCommitmentCount: Int = 0,
        sourceTranscriptRevision: String? = nil
    ) {
        self.minutes = minutes
        self.coreSummary = coreSummary
        self.commitments = commitments
        self.generatedBy = generatedBy
        self.generatedAt = generatedAt
        self.editedByOwner = editedByOwner
        self.discardedCommitmentCount = max(0, discardedCommitmentCount)
        self.sourceTranscriptRevision = sourceTranscriptRevision
    }
}

/// One commitment («compromiso») with the literal quote that supports it.
struct MeetingSummaryCommitment: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    /// Who committed: a name when the conversation says it, otherwise the
    /// turn label (`micro-…` / `llamada-…`). Never inferred from the channel.
    let owner: String
    let what: String
    /// Deadline only when stated in the meeting.
    let due: String?
    /// Literal text of the transcript (whitespace and case aside).
    let quote: String
    /// Meeting-timeline start of the transcript segment where the quote
    /// begins, in seconds.
    let quoteStartTime: TimeInterval?

    init(
        id: UUID = UUID(),
        owner: String,
        what: String,
        due: String?,
        quote: String,
        quoteStartTime: TimeInterval?
    ) {
        self.id = id
        self.owner = owner
        self.what = what
        self.due = due
        self.quote = quote
        self.quoteStartTime = quoteStartTime.map { max(0, $0) }
    }
}

/// Which local model wrote a draft (`COMPANY_OS_PUBLICATION_DESIGN.md` §3.2).
struct MeetingSummaryGenerator: Codable, Equatable, Sendable {
    /// For example "ollama".
    let provider: String
    /// For example "qwen3.6:35b-a3b".
    let model: String
    /// Version of TwinVault's prompt and parser ("twinvault-resumen-1").
    let version: String
    /// Exact model build when the provider reports it (Ollama digest).
    let modelDigest: String?

    init(provider: String, model: String, version: String, modelDigest: String? = nil) {
        self.provider = provider
        self.model = model
        self.version = version
        self.modelDigest = modelDigest
    }

    var displayName: String { "\(model) · \(provider)" }
}

// MARK: - Core summary limits

/// Core's contract for `summary.text`: at most 1200 characters and
/// `line_count` between 1 and 6.
enum CoreSummaryLimits {
    static let maximumCharacters = 1200
    static let lineRange = 1...6

    enum Violation: Equatable, Sendable, LocalizedError {
        case empty
        case tooManyLines(Int)
        case tooLong(Int)

        var errorDescription: String? {
            switch self {
            case .empty:
                "El resumen para Company OS no puede estar vacío."
            case let .tooManyLines(count):
                "El resumen para Company OS tiene \(count) líneas; el máximo es \(CoreSummaryLimits.lineRange.upperBound)."
            case let .tooLong(count):
                "El resumen para Company OS tiene \(count) caracteres; el máximo es \(CoreSummaryLimits.maximumCharacters)."
            }
        }
    }

    /// Non-empty lines, trimmed.
    static func lines(of text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// The text as it is stored and sent: non-empty trimmed lines joined by
    /// one line break.
    static func normalized(_ text: String) -> String {
        lines(of: text).joined(separator: "\n")
    }

    /// Characters as Core counts them (Unicode code points).
    static func characterCount(_ text: String) -> Int {
        normalized(text).unicodeScalars.count
    }

    static func violation(in text: String) -> Violation? {
        let lines = lines(of: text)
        if lines.count < lineRange.lowerBound { return .empty }
        if lines.count > lineRange.upperBound { return .tooManyLines(lines.count) }
        let count = characterCount(text)
        if count > maximumCharacters { return .tooLong(count) }
        return nil
    }

    /// Brings a model's text inside the limits without inventing anything:
    /// keeps the first six lines, then drops trailing lines (or, for a single
    /// long line, cuts at a word and adds «…») until it fits.
    static func clamped(_ text: String) -> String {
        var lines = Array(lines(of: text).prefix(lineRange.upperBound))
        func length(_ lines: [String]) -> Int { lines.joined(separator: "\n").unicodeScalars.count }
        while lines.count > 1, length(lines) > maximumCharacters { lines.removeLast() }
        if let only = lines.first, lines.count == 1, only.unicodeScalars.count > maximumCharacters {
            var cut = String(String.UnicodeScalarView(only.unicodeScalars.prefix(maximumCharacters - 1)))
            if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > maximumCharacters / 2 {
                cut = String(cut[..<space])
            }
            lines = [cut.trimmingCharacters(in: .whitespaces) + "…"]
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Literal quotes

/// Finds a commitment's quote in the transcript text the owner reviews (the
/// effective text, corrections applied). Only whitespace and case are
/// normalised; any other difference means the quote is not literal.
struct TranscriptQuoteIndex: Sendable {
    /// Shortest normalised quote accepted, so «sí» or «vale» cannot support a
    /// commitment.
    static let minimumQuoteLength = 8

    private struct Haystack: Sendable {
        let text: String
        /// (offset in `text` in Characters, meeting-timeline start).
        let starts: [(offset: Int, time: TimeInterval)]
    }

    private let haystacks: [Haystack]

    init(meeting: Meeting) {
        let resolver = TranscriptTextResolver()
        let recordings = Dictionary(meeting.audioRecordings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func time(_ segment: TranscriptSegment) -> TimeInterval {
            guard let id = segment.sourceRecordingID, let recording = recordings[id] else { return segment.startTime }
            return recording.meetingTimelineTime(forRecordingTime: segment.startTime) ?? segment.startTime
        }
        func build(_ segments: [TranscriptSegment]) -> Haystack {
            var text = ""
            var count = 0
            var starts: [(offset: Int, time: TimeInterval)] = []
            for segment in segments {
                let piece = Self.normalize(resolver.text(for: segment, corrections: meeting.transcriptCorrections))
                guard !piece.isEmpty else { continue }
                if !text.isEmpty {
                    text += " "
                    count += 1
                }
                starts.append((offset: count, time: time(segment)))
                text += piece
                count += piece.count
            }
            return Haystack(text: text, starts: starts)
        }
        // The conversation as the model read it, then each channel on its own
        // (a quote never spans channels).
        let conversation = MeetingConversationTranscript().segments(
            recordings: meeting.audioRecordings,
            segments: meeting.transcriptSegments,
            findings: meeting.crossChannelTranscriptFindings
        )
        var haystacks = [build(conversation)]
        let byRecording = Dictionary(grouping: meeting.transcriptSegments, by: { $0.sourceRecordingID })
        for key in byRecording.keys.sorted(by: { ($0?.uuidString ?? "") < ($1?.uuidString ?? "") }) {
            let segments = (byRecording[key] ?? []).sorted {
                if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
                return ($0.sequenceNumber ?? 0) < ($1.sequenceNumber ?? 0)
            }
            haystacks.append(build(segments))
        }
        self.haystacks = haystacks
    }

    /// Lowercases and collapses every run of whitespace into one space.
    static func normalize(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Removes quotation marks the model may put around the quote itself.
    static func unwrapped(_ quote: String) -> String {
        let marks: Set<Character> = ["\"", "'", "“", "”", "«", "»", "‘", "’", "„"]
        var text = Substring(quote.trimmingCharacters(in: .whitespacesAndNewlines))
        while let first = text.first, marks.contains(first) { text = text.dropFirst() }
        while let last = text.last, marks.contains(last) { text = text.dropLast() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct Match: Equatable, Sendable {
        /// Meeting-timeline start of the segment where the quote begins.
        let start: TimeInterval?
    }

    /// Where the quote starts, or nil when it does not appear literally (or
    /// is too short to count).
    func location(of quote: String) -> Match? {
        let needle = Self.normalize(Self.unwrapped(quote))
        guard needle.count >= Self.minimumQuoteLength else { return nil }
        for haystack in haystacks {
            guard let range = haystack.text.range(of: needle) else { continue }
            let offset = haystack.text.distance(from: haystack.text.startIndex, to: range.lowerBound)
            let start = haystack.starts.last(where: { $0.offset <= offset })?.time
            return Match(start: start)
        }
        return nil
    }

    func contains(_ quote: String) -> Bool { location(of: quote) != nil }
}

// MARK: - Parsing a model response

/// What a model answered, before validation.
struct ParsedMeetingSummary: Equatable, Sendable {
    struct Commitment: Equatable, Sendable {
        let owner: String
        let what: String
        let due: String?
        let quote: String
        let quoteStart: TimeInterval?
    }

    let minutes: String
    let coreSummary: String
    let commitments: [Commitment]
}

enum MeetingSummaryParseError: Error, Equatable, LocalizedError {
    case noJSONObject
    case missingContent

    var errorDescription: String? {
        switch self {
        case .noJSONObject:
            "El modelo local no devolvió un resumen con el formato esperado."
        case .missingContent:
            "El modelo local devolvió un resumen vacío."
        }
    }
}

/// Reads the model's JSON leniently: code fences, a `<think>` block or text
/// around the object, Spanish key names, lists instead of strings and
/// «mm:ss» or seconds for times are all accepted.
enum MeetingSummaryResponseParser {
    static func parse(_ response: String) throws -> ParsedMeetingSummary {
        guard let object = jsonObject(in: response) else { throw MeetingSummaryParseError.noJSONObject }
        let minutes = text(object, keys: ["minutes", "acta", "minutas"], bulletList: true)
        let core = text(object, keys: ["coreSummary", "core_summary", "resumen", "resumenCore", "summary"], bulletList: false)
        let rawCommitments = (value(object, keys: ["commitments", "compromisos"]) as? [Any]) ?? []
        let commitments: [ParsedMeetingSummary.Commitment] = rawCommitments.compactMap { item in
            guard let entry = item as? [String: Any] else { return nil }
            let owner = text(entry, keys: ["owner", "who", "quien", "quién", "responsable"], bulletList: false)
            let what = text(entry, keys: ["what", "que", "qué", "compromiso", "tarea"], bulletList: false)
            let due = text(entry, keys: ["due", "plazo", "fecha"], bulletList: false)
            let quote = text(entry, keys: ["quote", "cita"], bulletList: false)
            let start = time(value(entry, keys: ["quoteStart", "quote_start", "start", "time", "inicio"]))
            return ParsedMeetingSummary.Commitment(
                owner: owner, what: what,
                due: due.isEmpty || ["null", "none", "-", "n/a"].contains(due.lowercased()) ? nil : due,
                quote: quote, quoteStart: start
            )
        }
        guard !minutes.isEmpty || !core.isEmpty else { throw MeetingSummaryParseError.missingContent }
        return ParsedMeetingSummary(minutes: minutes, coreSummary: core, commitments: commitments)
    }

    /// The first balanced JSON object in the text that parses.
    static func jsonObject(in response: String) -> [String: Any]? {
        var text = response
        if let end = text.range(of: "</think>") { text = String(text[end.upperBound...]) }
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            guard characters[index] == "{" else { index += 1; continue }
            var depth = 0
            var inString = false
            var escaped = false
            var end: Int?
            for cursor in index..<characters.count {
                let character = characters[cursor]
                if inString {
                    if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                    continue
                }
                if character == "\"" { inString = true } else if character == "{" { depth += 1 } else if character == "}" {
                    depth -= 1
                    if depth == 0 { end = cursor; break }
                }
            }
            guard let end else { return nil }
            let candidate = String(characters[index...end])
            if let data = candidate.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return object
            }
            index += 1
        }
        return nil
    }

    private static func value(_ object: [String: Any], keys: [String]) -> Any? {
        for key in keys {
            if let value = object[key] { return value }
            if let match = object.first(where: { $0.key.lowercased() == key.lowercased() }) { return match.value }
        }
        return nil
    }

    private static func text(_ object: [String: Any], keys: [String], bulletList: Bool) -> String {
        switch value(object, keys: keys) {
        case let string as String:
            return string.trimmingCharacters(in: .whitespacesAndNewlines)
        case let list as [Any]:
            let items = list.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return (bulletList ? items.map { $0.hasPrefix("-") || $0.hasPrefix("#") ? $0 : "- \($0)" } : items)
                .joined(separator: "\n")
        case let number as NSNumber:
            return number.stringValue
        default:
            return ""
        }
    }

    /// «mm:ss», «h:mm:ss», «[mm:ss]» or a number of seconds.
    static func time(_ value: Any?) -> TimeInterval? {
        if let number = value as? NSNumber { return max(0, number.doubleValue) }
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        if let seconds = TimeInterval(trimmed) { return max(0, seconds) }
        let parts = trimmed.split(separator: ":").map { Int($0) }
        guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        return TimeInterval(parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 })
    }
}

extension MeetingSummaryDraft {
    /// Version of the prompt and parser below; part of `generatedBy`.
    static let extractorVersion = "twinvault-resumen-1"

    /// Turns a parsed answer into a draft: the Core summary is brought inside
    /// Core's limits, and a commitment is kept only if its quote appears
    /// literally in the meeting's transcript (the others are counted).
    static func make(
        from parsed: ParsedMeetingSummary,
        meeting: Meeting,
        generatedBy: MeetingSummaryGenerator,
        at date: Date
    ) -> MeetingSummaryDraft {
        let index = TranscriptQuoteIndex(meeting: meeting)
        var kept: [MeetingSummaryCommitment] = []
        var discarded = 0
        for commitment in parsed.commitments {
            let what = commitment.what.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !what.isEmpty, let match = index.location(of: commitment.quote) else {
                discarded += 1
                continue
            }
            let owner = commitment.owner.trimmingCharacters(in: .whitespacesAndNewlines)
            kept.append(MeetingSummaryCommitment(
                owner: owner.isEmpty ? "Sin indicar" : owner,
                what: what,
                due: commitment.due,
                quote: TranscriptQuoteIndex.unwrapped(commitment.quote),
                quoteStartTime: match.start ?? commitment.quoteStart
            ))
        }
        return MeetingSummaryDraft(
            minutes: parsed.minutes,
            coreSummary: CoreSummaryLimits.clamped(parsed.coreSummary),
            commitments: kept,
            generatedBy: generatedBy,
            generatedAt: date,
            discardedCommitmentCount: discarded,
            sourceTranscriptRevision: meeting.transcriptRevision
        )
    }

    /// Why this draft cannot be signed now, or nil. Checked by «Dar por
    /// buena»: the Core summary must fit Core's limits and every commitment
    /// quote must still be in the transcript being certified.
    func approvalIssue(in meeting: Meeting) -> MeetingSummaryIssue? {
        if let violation = CoreSummaryLimits.violation(in: coreSummary) { return .coreSummary(violation) }
        let index = TranscriptQuoteIndex(meeting: meeting)
        if let missing = commitments.first(where: { !index.contains($0.quote) }) {
            return .quoteNotInTranscript(commitmentID: missing.id)
        }
        return nil
    }
}

enum MeetingSummaryIssue: Error, Equatable, Sendable, LocalizedError {
    case coreSummary(CoreSummaryLimits.Violation)
    case quoteNotInTranscript(commitmentID: UUID)

    var errorDescription: String? {
        switch self {
        case let .coreSummary(violation):
            violation.localizedDescription
        case .quoteNotInTranscript:
            "La cita de un compromiso ya no aparece en la transcripción. Quita ese compromiso o regenera el resumen."
        }
    }
}

/// What a summary is written from: the transcript and who spoke. Compared
/// before saving a generated summary, which takes minutes. Corrections and
/// names given meanwhile do not count.
struct MeetingSummarySource: Equatable, Sendable {
    let transcriptRevision: String
    let diarizationGenerations: [UUID: UUID]
}

struct MeetingSummarySourceChanged: Error, LocalizedError {
    var errorDescription: String? {
        "La transcripción o la separación de voces cambió mientras se escribía, así que no se ha guardado. Genera el resumen de nuevo cuando termine ese cambio."
    }
}

extension Meeting {
    var summarySource: MeetingSummarySource {
        MeetingSummarySource(
            transcriptRevision: transcriptRevision,
            diarizationGenerations: Dictionary(
                diarizationGenerations.map { ($0.recordingID, $0.generation) }, uniquingKeysWith: { _, last in last }
            )
        )
    }

    /// Identity of the transcript as transcribed: the ids of its segments.
    /// A (re-)transcription replaces a channel's segments with new ones, so
    /// it changes; corrections, names and speaker separation do not.
    var transcriptRevision: String {
        let ids = transcriptSegments.map { $0.id.uuidString.lowercased() }.sorted().joined(separator: ",")
        return SHA256.hash(data: Data(ids.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// «El resumen es de la transcripción anterior»: the draft was written
    /// from a transcript that has since been replaced. A draft without
    /// provenance is not judged (it is stamped when a re-transcription
    /// replaces its transcript, see `stampSummaryProvenanceBeforeTranscriptChange`).
    var isSummaryOutdated: Bool {
        guard let revision = summaryDraft?.sourceTranscriptRevision else { return false }
        return revision != transcriptRevision
    }

    /// Called right before a transcription replaces segments: a draft with
    /// no provenance gets the revision it was (at the latest) written from.
    mutating func stampSummaryProvenanceBeforeTranscriptChange() {
        guard var draft = summaryDraft, draft.sourceTranscriptRevision == nil else { return }
        draft.sourceTranscriptRevision = transcriptRevision
        summaryDraft = draft
    }

    /// The owner's edit of the minutes and the Core summary. The Core summary
    /// must fit Core's limits; it is stored normalised (trimmed lines).
    mutating func editSummary(minutes: String, coreSummary: String, at date: Date = .now) throws {
        guard var draft = summaryDraft else { return }
        if let violation = CoreSummaryLimits.violation(in: coreSummary) { throw violation }
        let normalizedCore = CoreSummaryLimits.normalized(coreSummary)
        guard draft.minutes != minutes || draft.coreSummary != normalizedCore else { return }
        draft.minutes = minutes
        draft.coreSummary = normalizedCore
        draft.editedByOwner = true
        summaryDraft = draft
        updatedAt = date
    }

    mutating func removeSummaryCommitment(id: UUID, at date: Date = .now) {
        guard var draft = summaryDraft, draft.commitments.contains(where: { $0.id == id }) else { return }
        draft.commitments.removeAll { $0.id == id }
        draft.editedByOwner = true
        summaryDraft = draft
        updatedAt = date
    }
}

// MARK: - Prompt

/// The transcript as the model reads it: one line per segment, in meeting
/// order, «[mm:ss] micro-hablante-1: texto». The microphone is never labelled
/// as the owner: several people in the room can speak into it.
enum MeetingSummaryTranscriptBuilder {
    static func transcript(for meeting: Meeting, personNames: [UUID: String] = [:]) -> String {
        let resolver = TranscriptTextResolver()
        let attribution = TranscriptSpeakerAttribution()
        let recordings = Dictionary(meeting.audioRecordings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let segments = MeetingConversationTranscript().segments(
            recordings: meeting.audioRecordings,
            segments: meeting.transcriptSegments,
            findings: meeting.crossChannelTranscriptFindings
        )
        return segments.compactMap { segment -> String? in
            let text = resolver.text(for: segment, corrections: meeting.transcriptCorrections)
                .split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            let recording = segment.sourceRecordingID.flatMap { recordings[$0] }
            let channel = recording?.channel == .systemAudio ? "llamada" : "micro"
            let time = recording?.meetingTimelineTime(forRecordingTime: segment.startTime) ?? segment.startTime
            var label = channel
            // A voice marked «No es una voz (eco/ruido)» is not a speaker:
            // its text keeps only the channel.
            if let speaker = attribution.temporarySpeakerID(
                for: segment, turns: meeting.diarizationTurns, corrections: meeting.speakerClusterCorrections
            ), let recordingID = segment.sourceRecordingID,
               !VoiceNaming.isNotAVoice(MeetingVoice(sourceRecordingID: recordingID, speakerID: speaker), in: meeting) {
                label += "-" + speakerName(speaker, recordingID: recordingID, meeting: meeting, personNames: personNames)
            }
            return "[\(timestamp(time))] \(label): \(text)"
        }
        .joined(separator: "\n")
    }

    /// «mm:ss»; minutes keep counting past the hour.
    static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static func speakerName(
        _ speaker: String, recordingID: UUID, meeting: Meeting, personNames: [UUID: String]
    ) -> String {
        if let assignment = meeting.speakerPersonAssignments.first(where: {
            $0.sourceRecordingID == recordingID && $0.canonicalTemporarySpeakerID == speaker
        }),
           let personID = meeting.participants.first(where: { $0.id == assignment.meetingParticipantID })?.personID,
           let name = personNames[personID] {
            return name
        }
        if let label = meeting.speakerLabels.first(where: {
            $0.sourceRecordingID == recordingID && $0.canonicalTemporarySpeakerID == speaker
        }) {
            return label.displayName
        }
        if speaker.hasPrefix("speaker-"), let number = speaker.split(separator: "-").last {
            return "hablante-\(number)"
        }
        return speaker
    }
}

enum MeetingSummaryPrompt {
    static let system = """
    Eres el asistente que redacta el acta de una reunión de trabajo a partir de su transcripción. \
    Respondes solo con un objeto JSON válido, sin texto antes ni después.
    """

    static func user(title: String, date: Date, attendeeNames: [String], transcript: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "es_ES")
        formatter.dateFormat = "d 'de' MMMM 'de' yyyy, HH:mm"
        let attendees = attendeeNames.isEmpty ? "no indicados" : attendeeNames.joined(separator: ", ")
        return """
        Reunión: \(title)
        Fecha: \(formatter.string(from: date))
        Asistentes previstos: \(attendees)

        Reglas:
        - La transcripción es automática. Puede contener palabras en inglés inventadas, frases mal reconocidas y nombres mal escritos. Corrígelos solo cuando el contexto lo deje claro. Nunca inventes nada: ni datos, ni cifras, ni fechas, ni nombres, ni acuerdos.
        - Cada línea empieza con [mm:ss] y una etiqueta. «micro-…» es alguien que habló por el micrófono de la sala, donde puede haber varias personas. «llamada-…» es alguien que habló por la llamada. Las etiquetas no son nombres: no supongas quién es cada uno salvo que la conversación lo diga.
        - "minutes": acta en español, en Markdown, con secciones (## Título) y viñetas (- …). Concisa y fiel a lo dicho.
        - "coreSummary": resumen en español de 1 a 6 líneas y como máximo 1200 caracteres en total, sin Markdown.
        - "commitments": solo compromisos explícitos (alguien se compromete a hacer algo). Para cada uno: "owner" (quién: su nombre si se dice; si no, la etiqueta de la línea), "what" (qué), "due" (plazo solo si se dice; si no, ""), "quote" (cita literal copiada exactamente de la transcripción, sin corregir ni cambiar ninguna palabra aunque tenga errores) y "quoteStart" (el [mm:ss] de la línea donde empieza la cita). Si no hay compromisos, una lista vacía.

        Responde con este JSON:
        {"minutes": "…", "coreSummary": "…", "commitments": [{"owner": "…", "what": "…", "due": "", "quote": "…", "quoteStart": "mm:ss"}]}

        Transcripción:
        \(transcript)
        """
    }
}
