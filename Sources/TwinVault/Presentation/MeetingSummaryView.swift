import SwiftUI

/// «Resumen» of a recorded meeting: the local summary draft (minutes, the
/// summary for Company OS and commitments with their quotes), which the owner
/// reads, corrects and signs with «Dar por buena». Imported meetings keep
/// their own view (`ImportedMeetingDetailView`).
struct MeetingSummarySection: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting
    @State private var editing = false
    @State private var minutesText = ""
    @State private var coreText = ""
    @State private var confirmingRegenerate = false

    private var isSummarizing: Bool { model.activeWork(for: meeting.id) == .summarizing }
    private var canGenerate: Bool {
        model.summaryProvider != nil && !meeting.transcriptSegments.isEmpty
            && model.activeWork(for: meeting.id) == nil && meeting.status == .completed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if isSummarizing {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Generando el resumen en este Mac con \(model.summaryProvider?.displayName ?? "el modelo local")…")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if model.summaryTaskMeetingID == meeting.id {
                        Button("Cancelar", role: .cancel) { model.cancelSummaryGeneration() }
                    }
                }
            }
            if let activity = model.summaryShareActivity, activity.meetingID == meeting.id {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Traduciendo el resumen al \(activity.target.spanishName) en este Mac con \(activity.modelName)…")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancelar", role: .cancel) { model.cancelSummaryShare() }
                }
            }
            if let notice = model.summaryShareNotice, meeting.summaryDraft != nil {
                HStack(alignment: .top) {
                    Label(notice, systemImage: "envelope").font(.callout)
                    Spacer()
                    Button("OK") { model.dismissSummaryShareNotice() }
                }
                .padding(8)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
            if meeting.isSummaryOutdated, !isSummarizing {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                    Text("El resumen es de la transcripción anterior")
                    Text("·")
                    Button("Regenerar") {
                        if model.regenerateOutdatedSummary(meetingID: meeting.id) == .needsConfirmation {
                            confirmingRegenerate = true
                        }
                    }
                    .buttonStyle(.link)
                    .disabled(!canGenerate)
                    .help(generateHelp)
                }
                .font(.callout)
                .foregroundStyle(.orange)
            }
            if let draft = meeting.summaryDraft {
                if editing {
                    editor(draft)
                } else {
                    content(draft)
                }
            } else if !isSummarizing {
                Text(meeting.transcriptSegments.isEmpty
                     ? "Cuando haya transcripción, un modelo de este Mac escribirá aquí el acta y el resumen."
                     : "Aún no hay resumen de esta reunión.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: meeting.id) { editing = false }
        .alert(
            "No se pudo traducir el resumen",
            isPresented: Binding(
                get: { model.summaryShareFallback?.meetingID == meeting.id },
                set: { if !$0 { model.dismissSummaryShareFallback() } }
            ),
            presenting: model.summaryShareFallback
        ) { fallback in
            Button("Compartir en \(fallback.storedLanguage.spanishName)") {
                model.shareSummaryInStoredLanguage(meetingID: fallback.meetingID)
            }
            Button("Cancelar", role: .cancel) { model.dismissSummaryShareFallback() }
        } message: { fallback in
            Text("\(fallback.message)\n\nPuedes compartirlo tal como está guardado, en \(fallback.storedLanguage.spanishName), y revisarlo en Mail antes de enviarlo.")
        }
        .sheet(isPresented: Binding(
            get: { model.summaryShareReview?.meetingID == meeting.id },
            set: { if !$0 { model.dismissSummaryShareReview() } }
        )) {
            if let review = model.summaryShareReview {
                SummaryShareReviewSheet(review: review)
            }
        }
        .confirmationDialog(
            "¿Regenerar el resumen?",
            isPresented: $confirmingRegenerate,
            titleVisibility: .visible
        ) {
            Button("Regenerar", role: .destructive) { model.startSummaryGeneration(meetingID: meeting.id) }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Se sustituye el borrador actual, también tus cambios. Si ya la diste por buena, tendrás que volver a hacerlo.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Resumen").font(.title2.bold())
            if let draft = meeting.summaryDraft {
                statusBadge
                Text(generatedLine(draft)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let draft = meeting.summaryDraft, !editing {
                Button("Editar", systemImage: "pencil") {
                    minutesText = draft.minutes
                    coreText = draft.coreSummary
                    editing = true
                }
                .disabled(isSummarizing)
                Button("Regenerar", systemImage: "arrow.clockwise") { confirmingRegenerate = true }
                    .disabled(!canGenerate)
                    .help(generateHelp)
                shareButton
            } else if meeting.summaryDraft == nil {
                Button("Generar resumen", systemImage: "text.badge.star") {
                    model.startSummaryGeneration(meetingID: meeting.id)
                }
                .disabled(!canGenerate)
                .help(generateHelp)
            }
        }
    }

    private var isPreparingShare: Bool { model.summaryShareActivity?.meetingID == meeting.id }

    /// «Compartir resumen…»: a new Mail draft for the attendees, only once
    /// the summary is signed with «Dar por buena».
    private var shareButton: some View {
        let eligibility = model.summaryShareEligibility(for: meeting.id)
        return Button("Compartir resumen…", systemImage: "envelope") {
            model.startSummaryShare(meetingID: meeting.id)
        }
        .disabled(!eligibility.isAvailable || isPreparingShare || isSummarizing)
        .help(isPreparingShare ? "Se está preparando el resumen para compartir." : eligibility.help)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if case .approved = meeting.approvalState {
            badge("Firmado al darla por buena", color: .green)
        } else {
            badge("Borrador sin revisar", color: .orange)
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(color)
    }

    private func generatedLine(_ draft: MeetingSummaryDraft) -> String {
        var text = "Generado por \(draft.generatedBy.model) (\(draft.generatedBy.provider)) · "
            + draft.generatedAt.formatted(date: .abbreviated, time: .shortened)
        if draft.editedByOwner { text += " · editado por ti" }
        return text
    }

    private var generateHelp: String {
        if model.summaryProvider == nil { return "No hay ningún modelo local configurado." }
        if meeting.transcriptSegments.isEmpty { return "Primero hace falta la transcripción." }
        if model.activeWork(for: meeting.id) != nil { return "Espera a que termine lo que se está haciendo con esta reunión." }
        return "Lo escribe \(model.summaryProvider?.displayName ?? "un modelo local") en este Mac. Nada sale del Mac."
    }

    // MARK: Reading

    @ViewBuilder
    private func content(_ draft: MeetingSummaryDraft) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Para Company OS").font(.headline)
            Text(draft.coreSummary.isEmpty ? "Vacío: edítalo antes de darla por buena." : draft.coreSummary)
                .foregroundStyle(draft.coreSummary.isEmpty ? .orange : .primary)
                .textSelection(.enabled)
            coreCounter(draft.coreSummary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))

        VStack(alignment: .leading, spacing: 6) {
            Text("Acta").font(.headline)
            if draft.minutes.isEmpty {
                Text("El modelo no escribió acta.").foregroundStyle(.secondary)
            } else {
                MarkdownBlocksView(markdown: draft.minutes)
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            Text("Compromisos").font(.headline)
            if draft.commitments.isEmpty {
                Text("Ninguno con cita literal en la transcripción.").foregroundStyle(.secondary)
            }
            ForEach(draft.commitments) { commitment in
                commitmentRow(commitment)
            }
            if draft.discardedCommitmentCount > 0 {
                Label(
                    draft.discardedCommitmentCount == 1
                        ? "Se descartó 1 compromiso: su cita no aparece tal cual en la transcripción."
                        : "Se descartaron \(draft.discardedCommitmentCount) compromisos: su cita no aparece tal cual en la transcripción.",
                    systemImage: "line.3.horizontal.decrease.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func commitmentRow(_ commitment: MeetingSummaryCommitment) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(commitment.owner): \(commitment.what)").fontWeight(.medium)
                if let due = commitment.due { Text("Plazo: \(due)").font(.caption) }
                Text(quoteLine(commitment))
                    .font(.caption)
                    .italic()
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            Button(role: .destructive) {
                Task { await model.removeSummaryCommitment(meetingID: meeting.id, commitmentID: commitment.id) }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(isSummarizing)
            .help("Quitar este compromiso del resumen")
        }
    }

    private func quoteLine(_ commitment: MeetingSummaryCommitment) -> String {
        let time = commitment.quoteStartTime.map { "[\(MeetingSummaryTranscriptBuilder.timestamp($0))] " } ?? ""
        return "\(time)«\(commitment.quote)»"
    }

    private func coreCounter(_ text: String) -> some View {
        let lines = CoreSummaryLimits.lines(of: text).count
        let characters = CoreSummaryLimits.characterCount(text)
        let violation = CoreSummaryLimits.violation(in: text)
        return Text("\(lines) de 1–6 líneas · \(characters) de \(CoreSummaryLimits.maximumCharacters) caracteres"
                    + (violation.map { " · \($0.localizedDescription)" } ?? ""))
            .font(.caption)
            .foregroundStyle(violation == nil ? Color.secondary : Color.red)
    }

    // MARK: Editing

    @ViewBuilder
    private func editor(_ draft: MeetingSummaryDraft) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Para Company OS").font(.headline)
            TextEditor(text: $coreText)
                .font(.body)
                .frame(minHeight: 90)
                .border(.quaternary)
            coreCounter(coreText)
        }
        VStack(alignment: .leading, spacing: 4) {
            Text("Acta (Markdown)").font(.headline)
            TextEditor(text: $minutesText)
                .font(.body.monospaced())
                .frame(minHeight: 260)
                .border(.quaternary)
        }
        HStack {
            Text("Los compromisos se quitan con la papelera; no se editan para que su cita siga siendo literal.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Cancelar", role: .cancel) { editing = false }
            Button("Guardar") {
                Task {
                    if await model.updateSummary(meetingID: meeting.id, minutes: minutesText, coreSummary: coreText) {
                        editing = false
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(CoreSummaryLimits.violation(in: coreText) != nil)
        }
    }
}

/// Phase 3: at Stop, another calendar event may fit the recording much better
/// than the one chosen at start. Non-blocking: «Cambiar» relinks, «No» hides.
struct CalendarEventSuggestionBanner: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting

    var body: some View {
        if let event = model.calendarEventSuggestions[meeting.id], !meeting.isApproved {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "calendar.badge.exclamationmark").foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text("¿Era «\(event.title ?? "Reunión sin título")»?").fontWeight(.semibold)
                    Text(detail(event)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("No") { model.dismissCalendarEventSuggestion(meetingID: meeting.id) }
                Button("Cambiar") {
                    Task { await model.relinkMeeting(meetingID: meeting.id, to: event) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.activeWork(for: meeting.id) != nil)
            }
            .padding(12)
            .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        } else if let notice = model.calendarRelinkNotices[meeting.id] {
            HStack {
                Label(notice, systemImage: "calendar.badge.checkmark").font(.callout)
                Spacer()
                Button("OK") { model.dismissCalendarRelinkNotice(meetingID: meeting.id) }
            }
            .padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func detail(_ event: CalendarEventSelector.Candidate) -> String {
        let time = "\(event.startDate.formatted(date: .omitted, time: .shortened))–\(event.endDate.formatted(date: .omitted, time: .shortened))"
        let count = max(event.attendeeNames.count, event.attendeeEmails.count)
        var parts = [time, "encaja mejor con lo que duró la grabación"]
        if count > 0 { parts.insert("\(count) asistente\(count == 1 ? "" : "s")", at: 1) }
        if let location = event.location.flatMap(MeetingCalendarEvent.cleanLocation) { parts.insert(location, at: 1) }
        return parts.joined(separator: " · ") + ". Cambiar pone su título, asistentes y correos."
    }
}

/// A machine translation of the approved summary, shown before Mail opens:
/// it is not the approved text and its meaning cannot be checked
/// automatically, so the owner reads it first.
struct SummaryShareReviewSheet: View {
    @Environment(AppModel.self) private var model
    let review: SummaryShareReview

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Revisa la traducción antes de abrir Mail").font(.title2.bold())
            Text("Es una traducción automática al \(review.language.spanishName), hecha en este Mac, del resumen que diste por buena. No es el texto aprobado y no se puede comprobar frase a frase: léela aquí y otra vez en Mail antes de enviarla.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LabeledContent("Para", value: review.draft.recipients.isEmpty ? "Sin destinatarios" : review.draft.recipients.joined(separator: ", "))
            LabeledContent("Asunto", value: review.draft.subject)
            ScrollView {
                Text(review.draft.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minHeight: 260)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Cancelar", role: .cancel) { model.dismissSummaryShareReview() }
                Spacer()
                Button("Compartir en \(review.storedLanguage.spanishName)") {
                    model.shareSummaryInStoredLanguage(meetingID: review.meetingID)
                }
                Button("Abrir borrador en Mail") { model.confirmSummaryShareReview() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 640, minHeight: 480)
    }
}
