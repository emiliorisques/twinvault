import Foundation

/// «Solo el resumen» (rule R15, Emilio 11 Dec): what leaves the Mac when the owner chooses it on giving
/// a meeting for good. Contract `coos-communication-package/1.1`. The short summary, the topics and the
/// tasks, next to the title, times and attendees' addresses every package has. Never the minutes, a
/// quote, the transcript or the audio. The owner sees exactly this before choosing (`SummaryOnlyPreview`).
struct CoreSummaryOnly: Equatable, Sendable {
    struct Task: Equatable, Sendable {
        let what: String
        /// The name said in the meeting; nil when the draft only has a turn label.
        let owner: String?
        /// The deadline in the words of the meeting. TwinVault does not turn «el viernes» into a date.
        let due: String?
    }

    enum Issue: Error, Equatable, Sendable, LocalizedError {
        case noticeMissing
        case noTranscript
        case noSummary
        case summaryDoesNotFit
        case olderThanRetention

        var errorDescription: String? {
            switch self {
            case .noticeMissing: "Para enviar el resumen, marca «Avisé de que se grababa». Si no avisaste, dala por buena sin enviar."
            case .noTranscript: "Sin transcripción revisada no se puede enviar a Company OS."
            case .noSummary: "No hay resumen para Company OS. Pulsa «Generar resumen» o escribe una nota breve en la reunión."
            case .summaryDoesNotFit: "El resumen para Company OS no cabe: como máximo 6 líneas y 1200 caracteres."
            case .olderThanRetention: "Company OS no guarda reuniones de hace más de 3 años."
            }
        }

        /// Shown in the meeting as the reason it was not sent, like `CorePackageBuildError.code`.
        var code: String {
            switch self {
            case .noticeMissing: "local_notice_missing"
            case .noTranscript: "local_no_certified_transcript"
            case .noSummary, .summaryDoesNotFit: "local_summary_missing"
            case .olderThanRetention: "local_older_than_retention"
            }
        }
    }

    let summary: String
    let lineCount: Int
    /// Who wrote it: `local_model`, `local_model_edited` or `owner`.
    let origin: String
    let modelCode: String?
    let topics: [String]
    let tasks: [Task]

    /// What would be sent for `meeting`, whether or not the notice was given.
    static func content(of meeting: Meeting, now: Date = .now) throws(Issue) -> CoreSummaryOnly {
        guard !meeting.transcriptSegments.isEmpty else { throw .noTranscript }
        let end = meeting.endDate ?? meeting.startDate
        if let limit = Calendar(identifier: .gregorian).date(byAdding: .year, value: -3, to: now), end < limit { throw .olderThanRetention }
        guard let draft = meeting.summaryDraft else {
            // No draft (the local model is off or failed): the owner's own notes, only when they already fit.
            guard !meeting.notes.isEmpty else { throw .noSummary }
            guard let notes = CoreSummaryDraft.fromNotes(meeting.notes) else { throw .summaryDoesNotFit }
            return CoreSummaryOnly(summary: notes.text, lineCount: notes.lineCount, origin: "owner", modelCode: nil, topics: [], tasks: [])
        }
        let names = voiceNames(meeting, draft)
        let text = CoreSummaryLimits.normalized(CoreText.cleaned(withoutTurnLabels(draft.coreSummary, names: names), newline: true))
        switch CoreSummaryLimits.violation(in: text) {
        case .empty: throw .noSummary
        case .some: throw .summaryDoesNotFit
        case nil: break
        }
        return CoreSummaryOnly(
            summary: text, lineCount: CoreSummaryLimits.lines(of: text).count,
            origin: draft.editedByOwner ? "local_model_edited" : "local_model",
            modelCode: modelCode(draft.generatedBy.model),
            topics: topics(inMinutes: draft.minutes, names: names),
            tasks: draft.commitments.prefix(CoreCommunicationContract.maxCommitments).compactMap { task($0, names: names) }
        )
    }

    /// The section titles («## …») of the minutes the owner reads, without the ones every minutes has.
    static func topics(inMinutes minutes: String, names: [String] = []) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for line in minutes.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("## ") else { continue }
            let plain = trimmed.dropFirst(3).filter { !"*_`#".contains($0) }
                .replacing(/^\s*\d+[.)]\s*/, with: "")
            var title = CoreText.cleaned(withoutTurnLabels(String(plain), names: names))
            while title.hasSuffix(":") || title.hasSuffix(".") { title.removeLast() }
            title = CoreText.cleaned(CoreText.prefix(title, scalars: CoreCommunicationContract.maxTopicLength))
            let key = title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "es_ES"))
            guard !title.isEmpty, !commonHeadings.contains(key), seen.insert(key).inserted else { continue }
            result.append(title)
            if result.count == CoreCommunicationContract.maxTopics { break }
        }
        return result
    }

    private static let commonHeadings: Set<String> = [
        "acta", "resumen", "resumen ejecutivo", "asistentes", "participantes", "contexto", "introduccion", "objetivo", "objetivos",
        "temas", "temas tratados", "puntos tratados", "puntos clave", "desarrollo", "desarrollo de la reunion", "decisiones",
        "decisiones tomadas", "acuerdos", "compromisos", "tareas", "acciones", "proximos pasos", "siguientes pasos", "pendientes",
        "temas pendientes", "conclusion", "conclusiones", "cierre", "notas", "otros", "otros temas", "varios", "informacion general",
        "datos de la reunion", "antecedentes", "preguntas abiertas",
    ]

    private static func task(_ commitment: MeetingSummaryCommitment, names: [String]) -> Task? {
        func short(_ text: String?, _ max: Int) -> String? {
            let value = CoreText.cleaned(CoreText.prefix(CoreText.cleaned(text ?? ""), scalars: max))
            return value.isEmpty ? nil : value
        }
        guard let what = short(withoutTurnLabels(commitment.what, names: names), CoreCommunicationContract.maxCommitmentLength) else { return nil }
        let owner = short(withoutChannel(withoutTurnLabels(commitment.owner)), CoreCommunicationContract.maxDisplayNameLength)
        let nobody = owner?.lowercased().wholeMatch(of: /(alguien|sin indicar|micro|llamada|hablante|speaker)/) != nil
        return Task(what: what, owner: nobody ? nil : owner,
                    due: short(commitment.due.map { withoutTurnLabels($0, names: names) }, CoreCommunicationContract.maxDueTextLength))
    }

    /// «micro-hablante-1», «llamada-speaker_2» or «el hablante 2» mean nothing outside this Mac and could be read as somebody:
    /// «alguien» in the text. A label that carries one of `names` («micro-Ana García») keeps only the name; any other word
    /// after «micro-» («micro-pagos») is the owner's text and stays.
    static func withoutTurnLabels(_ text: String, names: [String] = []) -> String {
        let label = #"(?:(?:micro|llamada)-)?(?:hablante|speaker)[-_ ]?\d+"#
        var result = text
        let named = names.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        for (pattern, replacement) in [
            (#"\s*[\[(]\s*(?:"# + label + #"|micro|llamada)\s*[\])](?=\s*\S|\s*$)(?<=\S)"#, ""),
            (#"\bal\s+"# + label + #"\b"#, "a alguien"),
            (#"\bdel\s+"# + label + #"\b"#, "de alguien"),
            (#"(?m)^(\s*)(?:(?:el|la)\s+)?\b"# + label + #"\b"#, "$1Alguien"),
            (#"(?:\b(?:el|la)\s+)?\b"# + label + #"\b"#, "alguien"),
            (#"\b(?:micro|llamada)-(?=(?:"# + named + #")\b)"#, ""),
        ] where !(names.isEmpty && pattern.contains("(?=(?:)")) {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
        }
        return result
    }

    /// Who does a task is one person, so there the channel is always a label.
    private static func withoutChannel(_ owner: String) -> String {
        owner.replacingOccurrences(of: #"^\s*(?:micro|llamada)-(?=\p{L})"#, with: "", options: [.regularExpression, .caseInsensitive])
    }

    /// The names the model may have read after «micro-» or «llamada-» in this meeting.
    private static func voiceNames(_ meeting: Meeting, _ draft: MeetingSummaryDraft) -> [String] {
        (meeting.speakerLabels.map(\.displayName)
            + draft.commitments.map(\.owner).filter { $0.hasPrefix("micro-") || $0.hasPrefix("llamada-") }.map(withoutChannel))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func modelCode(_ model: String) -> String? {
        let cleaned = String(model.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._:-".contains($0)) ? $0 : "-" }.prefix(100))
        return cleaned.isEmpty ? nil : cleaned
    }
}
