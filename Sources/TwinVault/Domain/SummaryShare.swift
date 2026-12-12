import CryptoKit
import Foundation
import NaturalLanguage

/// «Compartir resumen» (11 Dec): after «Dar por buena», the owner can open a
/// new Mail draft with the approved summary for the meeting's attendees.
/// TwinVault never sends anything itself: the owner reviews, edits and
/// presses Send in Mail. Everything here is pure, so the rules are testable.

/// Language of the shared summary.
enum SummaryShareLanguage: String, Codable, Sendable, CaseIterable {
    case spanish = "es"
    case english = "en"

    /// «español» / «inglés», for the Spanish UI.
    var spanishName: String {
        switch self {
        case .spanish: "español"
        case .english: "inglés"
        }
    }

    var localeIdentifier: String {
        switch self {
        case .spanish: "es_ES"
        case .english: "en_GB"
        }
    }
}

/// What may be shared from an approved summary: the short summary, the
/// minutes and each commitment's what, owner and deadline. Never the quotes,
/// their timestamps, the transcript or the audio.
struct SharedSummaryContent: Codable, Equatable, Sendable {
    struct Commitment: Codable, Equatable, Sendable {
        /// Stable id within this content («c1», «c2»… in the approved
        /// order). A translation must return exactly these ids; owners and
        /// order are rebuilt from the original by id.
        let id: String
        let owner: String
        let what: String
        let due: String?

        init(id: String, owner: String, what: String, due: String?) {
            self.id = id
            self.owner = owner
            self.what = what
            self.due = due
        }
    }

    var coreSummary: String
    var minutes: String
    var commitments: [Commitment]

    init(coreSummary: String, minutes: String, commitments: [Commitment]) {
        self.coreSummary = coreSummary
        self.minutes = minutes
        self.commitments = commitments
    }

    init(draft: MeetingSummaryDraft) {
        self.init(
            coreSummary: draft.coreSummary,
            minutes: draft.minutes,
            commitments: draft.commitments.enumerated().map { index, commitment in
                Commitment(id: "c\(index + 1)", owner: commitment.owner, what: commitment.what, due: commitment.due)
            }
        )
    }

    var isEmpty: Bool {
        coreSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && minutes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && commitments.isEmpty
    }

    /// SHA-256 of the content, to know whether a cached translation still
    /// belongs to the current summary.
    var fingerprint: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A local machine translation of the approved summary, kept with the
/// meeting as an optional cache. Not part of what is reviewed or approved
/// (it is in neither fingerprint) and never equal to the approved content:
/// its meaning cannot be verified automatically, so it is always marked as
/// not reviewed by the owner, shown for review before Mail opens and
/// labelled as an automatic translation in the draft. Only reused while
/// `sourceFingerprint` still matches the approved summary.
struct SharedSummaryTranslation: Codable, Equatable, Sendable {
    let language: SummaryShareLanguage
    /// `SharedSummaryContent.fingerprint` of the summary it translates.
    let sourceFingerprint: String
    let content: SharedSummaryContent
    let generatedBy: MeetingSummaryGenerator
    let translatedAt: Date
    /// Always false: nothing in TwinVault marks a translation as reviewed.
    /// The owner reviews it in the confirmation sheet and in Mail.
    let ownerReviewed: Bool

    init(
        language: SummaryShareLanguage, sourceFingerprint: String, content: SharedSummaryContent,
        generatedBy: MeetingSummaryGenerator, translatedAt: Date
    ) {
        self.language = language
        self.sourceFingerprint = sourceFingerprint
        self.content = content
        self.generatedBy = generatedBy
        self.translatedAt = translatedAt
        self.ownerReviewed = false
    }
}

/// Whether «Compartir resumen…» is available, and why not.
enum SummaryShareEligibility: Equatable, Sendable {
    case available
    case noSummary
    case notApproved
    case changedAfterApproval

    var isAvailable: Bool { self == .available }

    /// Help text for the button.
    var help: String {
        switch self {
        case .available:
            "Abre un borrador nuevo en Mail para los asistentes con el resumen, el acta y los compromisos. Lo revisas y lo envías tú; TwinVault no envía nada."
        case .noSummary:
            "Aún no hay resumen que compartir."
        case .notApproved:
            "Primero revisa la reunión y dala por buena; solo se comparte el resumen que has firmado."
        case .changedAfterApproval:
            "La reunión ha cambiado desde que la diste por buena. Vuelve a darla por buena para compartir el resumen actual."
        }
    }
}

/// How the shared text is obtained.
enum SummarySharePlan: Equatable, Sendable {
    /// The stored summary is already in the meeting's language.
    case direct(SharedSummaryContent, SummaryShareLanguage)
    /// A cached translation of the current summary.
    case cached(SharedSummaryTranslation)
    /// The summary must be translated locally first; `stored` is the
    /// language of the stored summary (the fallback).
    case translate(source: SharedSummaryContent, target: SummaryShareLanguage, stored: SummaryShareLanguage)
}

/// A translation for sharing in progress.
struct SummaryShareActivity: Equatable, Sendable {
    let meetingID: UUID
    let target: SummaryShareLanguage
    let modelName: String
}

/// What «Compartir resumen…» did.
enum SummaryShareOutcome: Equatable, Sendable {
    /// The draft was handed to Mail (macOS does not confirm it opened).
    case handedToMail
    /// A machine translation waits for the owner's review before Mail.
    case reviewPending
    /// Too many recipients (or too long a subject) for Mail's URL: nothing
    /// was opened and the whole draft is on the clipboard.
    case draftOnClipboard
    case notShared
}

/// A machine-translated draft waiting for the owner's look before Mail
/// opens. Confirming re-checks the meeting first (`AppModel`).
struct SummaryShareReview: Identifiable, Equatable, Sendable {
    let meetingID: UUID
    let draft: MailDraft
    let language: SummaryShareLanguage
    let storedLanguage: SummaryShareLanguage
    /// The approved summary it translates.
    let sourceFingerprint: String
    var id: UUID { meetingID }
}

/// The translation could not be made: share in the stored language instead?
struct SummaryShareFallback: Identifiable, Equatable, Sendable {
    let meetingID: UUID
    let storedLanguage: SummaryShareLanguage
    let targetLanguage: SummaryShareLanguage
    let message: String
    var id: UUID { meetingID }
}

/// The Mail draft TwinVault asks Mail to open.
struct MailDraft: Equatable, Sendable {
    let recipients: [String]
    let subject: String
    let body: String
}

enum SummaryShareComposer {
    /// Share of English (by transcript characters) from which the meeting
    /// counts as held in English.
    static let englishThreshold = 0.7

    // MARK: Eligibility

    /// Only the summary the owner signed with «Dar por buena» can be shared.
    /// Editing it afterwards turns the approval into «changed» (existing
    /// semantics), so it must be approved again before sharing.
    static func eligibility(for meeting: Meeting) -> SummaryShareEligibility {
        guard let draft = meeting.summaryDraft, !SharedSummaryContent(draft: draft).isEmpty else { return .noSummary }
        switch meeting.approvalState {
        case .approved: return .available
        case .changedAfterApproval: return .changedAfterApproval
        case .notApproved: return .notApproved
        }
    }

    // MARK: Recipients

    /// The calendar attendees stored with the meeting: normalised,
    /// de-duplicated, in their original order, without the owner's own
    /// addresses when they are known. The owner can still edit them in Mail.
    static func recipients(for meeting: Meeting, ownerAddresses: Set<String> = []) -> [String] {
        let owner = Set(ownerAddresses.compactMap(AttendeeEmail.normalize))
        return AttendeeEmail.normalized(meeting.attendeeEmails).filter { !owner.contains($0) }
    }

    // MARK: Language

    /// The meeting's language from the transcript: each conversation
    /// segment's transcription locale, weighted by its text length. English
    /// when at least `englishThreshold` of it is English, otherwise Spanish.
    /// Segments without a locale are recognised locally (Apple's
    /// NaturalLanguage, on this Mac) and count in the same total, weighted by
    /// length and by the probability that they are English. Nil without a
    /// transcript.
    static func meetingLanguage(of meeting: Meeting) -> SummaryShareLanguage? {
        let segments = MeetingConversationTranscript().segments(
            recordings: meeting.audioRecordings,
            segments: meeting.transcriptSegments,
            findings: meeting.crossChannelTranscriptFindings
        )
        let resolver = TranscriptTextResolver()
        var english = 0.0
        var total = 0.0
        for segment in segments {
            let text = resolver.text(for: segment, corrections: meeting.transcriptCorrections)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let weight = Double(text.count)
            total += weight
            if let code = languageCode(of: segment.localeIdentifier) {
                if code == "en" { english += weight }
            } else {
                english += weight * englishShare(of: text)
            }
        }
        guard total > 0 else { return nil }
        return english / total >= englishThreshold ? .english : .spanish
    }

    /// «en» from «en-US», «en_GB» or «EN».
    static func languageCode(of localeIdentifier: String?) -> String? {
        guard let identifier = localeIdentifier?.trimmingCharacters(in: .whitespaces), !identifier.isEmpty else { return nil }
        return identifier.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
    }

    /// Probability that the text is English, recognised locally.
    static func englishShare(of text: String) -> Double {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.english, .spanish, .catalan]
        recognizer.processString(text)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
        let sum = hypotheses.values.reduce(0, +)
        guard sum > 0 else { return 0 }
        return (hypotheses[.english] ?? 0) / sum
    }

    /// Language a stored summary is written in. The local model writes it in
    /// Spanish, so Spanish unless the text is clearly English.
    static func language(of content: SharedSummaryContent) -> SummaryShareLanguage {
        let text = ([content.coreSummary, content.minutes] + content.commitments.map(\.what))
            .joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .spanish }
        return englishShare(of: text) >= 0.5 ? .english : .spanish
    }

    /// Direct, cached or to be translated. Nil when there is nothing to share.
    static func plan(for meeting: Meeting) -> SummarySharePlan? {
        guard let draft = meeting.summaryDraft else { return nil }
        let content = SharedSummaryContent(draft: draft)
        guard !content.isEmpty else { return nil }
        let stored = language(of: content)
        let target = meetingLanguage(of: meeting) ?? stored
        if target == stored { return .direct(content, stored) }
        if let cached = meeting.sharedSummaryTranslation,
           cached.language == target, cached.sourceFingerprint == content.fingerprint {
            return .cached(cached)
        }
        return .translate(source: content, target: target, stored: stored)
    }

    // MARK: Draft

    static func draft(
        meeting: Meeting,
        content: SharedSummaryContent,
        language: SummaryShareLanguage,
        ownerAddresses: Set<String> = [],
        machineTranslated: Bool = false,
        timeZone: TimeZone = .current
    ) -> MailDraft {
        MailDraft(
            recipients: recipients(for: meeting, ownerAddresses: ownerAddresses),
            subject: subject(title: meeting.title, date: meeting.startDate, language: language, timeZone: timeZone),
            body: body(
                title: meeting.title, date: meeting.startDate, content: content, language: language,
                machineTranslated: machineTranslated, timeZone: timeZone
            )
        )
    }

    /// First line of a machine-translated draft, for the owner: a reminder
    /// to review the translation (and delete this line) before sending.
    static let machineTranslationNotice = "Traducción automática del resumen aprobado — revísala antes de enviar (y borra esta línea)."


    static func formattedDate(_ date: Date, language: SummaryShareLanguage, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language.localeIdentifier)
        formatter.timeZone = timeZone
        formatter.dateStyle = .long
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    static func subject(title: String, date: Date, language: SummaryShareLanguage, timeZone: TimeZone = .current) -> String {
        let prefix = language == .english ? "Summary" : "Resumen"
        return "\(prefix): \(displayTitle(title, language: language)) (\(formattedDate(date, language: language, timeZone: timeZone)))"
    }

    /// Plain-text body: title and date, summary, minutes and commitments
    /// with their owners. No quotes, timestamps, notes or transcript.
    static func body(
        title: String,
        date: Date,
        content: SharedSummaryContent,
        language: SummaryShareLanguage,
        machineTranslated: Bool = false,
        timeZone: TimeZone = .current
    ) -> String {
        let labels = language == .english
            ? (summary: "Summary", minutes: "Minutes", commitments: "Commitments", due: "due")
            : (summary: "Resumen", minutes: "Acta", commitments: "Compromisos", due: "plazo")
        var sections: [String] = machineTranslated ? ["[\(machineTranslationNotice)]"] : []
        sections.append(
            displayTitle(title, language: language) + "\n" + formattedDate(date, language: language, timeZone: timeZone)
        )
        let core = CoreSummaryLimits.normalized(content.coreSummary)
        if !core.isEmpty { sections.append("\(labels.summary)\n\(core)") }
        let minutes = plainText(fromMarkdown: content.minutes)
        if !minutes.isEmpty { sections.append("\(labels.minutes)\n\(minutes)") }
        if !content.commitments.isEmpty {
            let lines = content.commitments.map { commitment -> String in
                var line = "• \(oneLine(commitment.owner)): \(oneLine(commitment.what))"
                if let due = commitment.due.map(oneLine), !due.isEmpty { line += " (\(labels.due): \(due))" }
                return line
            }
            sections.append("\(labels.commitments)\n" + lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    private static func displayTitle(_ title: String, language: SummaryShareLanguage) -> String {
        let trimmed = oneLine(title)
        if !trimmed.isEmpty { return trimmed }
        return language == .english ? "Meeting" : "Reunión"
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// The minutes' Markdown as clean plain text: headings as their own line
    /// after a blank line, bullets as «•» / «◦» indented by level, inline
    /// emphasis and code marks removed, links as «text (url)».
    static func plainText(fromMarkdown markdown: String) -> String {
        var lines: [String] = []
        for block in MarkdownBlock.parse(markdown) {
            switch block {
            case let .heading(_, text):
                if !lines.isEmpty, lines.last != "" { lines.append("") }
                lines.append(inlinePlain(text))
            case let .bullet(indent, text):
                lines.append(String(repeating: "  ", count: indent) + (indent == 0 ? "• " : "◦ ") + inlinePlain(text))
            case let .paragraph(text):
                lines.append(inlinePlain(text))
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func inlinePlain(_ text: String) -> String {
        guard let attributed = try? AttributedString(
            markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return text }
        var result = ""
        for run in attributed.runs {
            let piece = String(attributed[run.range].characters)
            result += piece
            if let link = run.link, link.absoluteString != piece { result += " (\(link.absoluteString))" }
        }
        return result
    }

    /// Longest `mailto:` URL handed to Mail. Long URLs are truncated or
    /// refused by Launch Services and Mail; beyond this the body goes to the
    /// clipboard instead (see `mailtoPlan`).
    static let maximumMailtoLength = 8_000

    /// Short body used when the real one is on the clipboard.
    static let clipboardBodyHint = "(El resumen está copiado en el portapapeles: pégalo aquí con ⌘V.)"

    /// The `mailto:` fallback: the whole draft when its URL fits in
    /// `maximumMailtoLength`; otherwise recipients and subject with a short
    /// hint, and `bodyOnClipboard` true (the opener copies the body). `nil`
    /// when not even that fits: recipients are never dropped to make it fit,
    /// the owner completes the draft by hand (`clipboardText`).
    static func mailtoPlan(
        for draft: MailDraft, maximumLength: Int = maximumMailtoLength
    ) -> (url: URL, bodyOnClipboard: Bool)? {
        if let url = mailtoURL(for: draft), url.absoluteString.count <= maximumLength {
            return (url, false)
        }
        let short = MailDraft(recipients: draft.recipients, subject: draft.subject, body: clipboardBodyHint)
        guard let url = mailtoURL(for: short), url.absoluteString.count <= maximumLength else { return nil }
        return (url, true)
    }

    /// The whole draft as text, every recipient included, to complete it by
    /// hand when no `mailto:` URL fits.
    static func clipboardText(for draft: MailDraft) -> String {
        "Para: \(draft.recipients.joined(separator: ", "))\nAsunto: \(draft.subject)\n\n\(draft.body)"
    }

    /// `mailto:` URL, built locally. Only ever opened with Mail.
    static func mailtoURL(for draft: MailDraft) -> URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = draft.recipients.joined(separator: ",")
        components.queryItems = [
            URLQueryItem(name: "subject", value: draft.subject),
            URLQueryItem(name: "body", value: draft.body)
        ]
        // `+` is literal in mailto queries; encode it so Mail keeps it.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }
}

// MARK: - Local translation

/// The approved summary to translate. A translation, not a new summary:
/// nothing is added or removed, and the transcript is never included.
struct SummaryTranslationRequest: Sendable, Equatable {
    let content: SharedSummaryContent
    let target: SummaryShareLanguage
}

struct SummaryTranslationResult: Sendable, Equatable {
    let rawResponse: String
    let generatedBy: MeetingSummaryGenerator
}

/// A model on this Mac that translates an approved summary. Nothing it
/// receives may leave the Mac.
protocol LocalSummaryTranslator: Sendable {
    var displayName: String { get }
    func translateSummary(_ request: SummaryTranslationRequest) async throws -> SummaryTranslationResult
}

enum SummaryTranslationError: Error, Equatable, LocalizedError {
    case noJSONObject
    /// The answer left out the summary, the minutes or a commitment's text.
    case incomplete
    /// The commitments' ids are not exactly the original ones (missing,
    /// extra or repeated): owners could end up on the wrong task.
    case commitmentIDsMismatch

    var errorDescription: String? {
        switch self {
        case .noJSONObject: "El modelo local no devolvió la traducción con el formato esperado."
        case .incomplete: "El modelo local devolvió una traducción incompleta."
        case .commitmentIDsMismatch: "El modelo local cambió la lista de compromisos al traducirla; no se usa para no atribuir tareas a quien no son."
        }
    }
}

enum SummaryTranslationPrompt {
    static let version = "twinvault-traduccion-1"

    static let system = """
    Eres un traductor profesional de textos de trabajo. Traduces con fidelidad, sin resumir ni añadir nada. \
    Respondes solo con un objeto JSON válido, sin texto antes ni después.
    """

    static func user(for request: SummaryTranslationRequest) -> String {
        let target = request.target == .english ? "inglés" : "español"
        let input: [String: Any] = [
            "coreSummary": request.content.coreSummary,
            "minutes": request.content.minutes,
            "commitments": request.content.commitments.map { ["id": $0.id, "what": $0.what, "due": $0.due ?? ""] }
        ]
        let json = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return """
        Traduce al \(target) el resumen aprobado de una reunión que va a continuación en JSON.

        Reglas:
        - Es una traducción, no un resumen nuevo: no añadas, quites ni cambies información. Nunca inventes datos, cifras, fechas, nombres ni acuerdos.
        - Mantén tal cual los nombres propios, empresas, productos, cifras y fechas.
        - "coreSummary": las mismas líneas que el original, sin Markdown.
        - "minutes": el mismo Markdown que el original (## títulos y - viñetas), traducido.
        - "commitments": exactamente \(request.content.commitments.count) elementos, uno por cada "id" del original y con el mismo "id" sin cambiarlo, con "what" y "due" traducidos ("due" vacío si el original está vacío). No añadas, quites, unas ni repitas compromisos.

        Responde con este JSON:
        {"coreSummary": "…", "minutes": "…", "commitments": [{"id": "c1", "what": "…", "due": ""}]}

        Resumen aprobado:
        \(json)
        """
    }
}

enum SummaryTranslationParser {
    /// The translated content. Commitments must come back with exactly the
    /// original ids (none missing, extra or repeated); order and owners are
    /// rebuilt from the original by id (owners are names or turn labels, not
    /// text to translate). A deadline without letters (a date or number) is
    /// kept verbatim. The meaning of the translated text cannot be checked:
    /// callers treat the result as an unreviewed machine translation.
    static func parse(_ response: String, source: SharedSummaryContent) throws -> SharedSummaryContent {
        guard let object = MeetingSummaryResponseParser.jsonObject(in: response) else {
            throw SummaryTranslationError.noJSONObject
        }
        func string(_ value: Any?) -> String {
            ((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let core = string(object["coreSummary"])
        let minutes = string(object["minutes"])
        let items = (object["commitments"] as? [Any]) ?? []
        let sourceHasCore = !source.coreSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let sourceHasMinutes = !source.minutes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !(sourceHasCore && core.isEmpty), !(sourceHasMinutes && minutes.isEmpty) else {
            throw SummaryTranslationError.incomplete
        }
        var translatedByID: [String: (what: String, due: String)] = [:]
        for item in items {
            guard let entry = item as? [String: Any] else { throw SummaryTranslationError.commitmentIDsMismatch }
            let id = string(entry["id"])
            guard !id.isEmpty, translatedByID[id] == nil else { throw SummaryTranslationError.commitmentIDsMismatch }
            translatedByID[id] = (string(entry["what"]), string(entry["due"]))
        }
        guard Set(translatedByID.keys) == Set(source.commitments.map(\.id)),
              translatedByID.count == source.commitments.count else {
            throw SummaryTranslationError.commitmentIDsMismatch
        }
        let commitments = try source.commitments.map { original -> SharedSummaryContent.Commitment in
            guard let translated = translatedByID[original.id], !translated.what.isEmpty else {
                throw SummaryTranslationError.incomplete
            }
            let due: String? = original.due.map { originalDue in
                keepsVerbatim(originalDue) || translated.due.isEmpty ? originalDue : translated.due
            }
            return SharedSummaryContent.Commitment(id: original.id, owner: original.owner, what: translated.what, due: due)
        }
        return SharedSummaryContent(
            coreSummary: sourceHasCore ? CoreSummaryLimits.normalized(core) : "",
            minutes: sourceHasMinutes ? minutes : "",
            commitments: commitments
        )
    }

    /// A deadline with no letters (`15/01`, `2027-01-15`, `3`) needs no
    /// translation and is never taken from the model.
    static func keepsVerbatim(_ due: String) -> Bool {
        !due.contains(where: \.isLetter)
    }
}
