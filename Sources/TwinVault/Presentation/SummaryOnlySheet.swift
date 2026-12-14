import SwiftUI

/// «Solo el resumen» (R15): exactly what goes to Company OS, the recording notice and one button.
/// Used when giving the meeting for good and, later, on a meeting that stayed on this Mac.
struct SummaryOnlySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let meeting: Meeting
    /// Already given for good: only the sending is decided here.
    let approved: Bool
    /// D2: off by default, ticked by the owner each time; stored with the approval.
    @State private var recordingNotified = false
    /// One click, one sending, also while the sheet closes.
    @State private var sent = false

    var body: some View {
        let content = Result { () throws(CoreSummaryOnly.Issue) in try CoreSummaryOnly.content(of: meeting) }
        VStack(alignment: .leading, spacing: 14) {
            Text("Solo el resumen").font(.title2.weight(.semibold))
            switch content {
            case let .success(summary):
                Text("Esto es lo que recibe Company OS, con tu correo y unos datos técnicos (idioma, modelo usado y avisos). El acta, la transcripción, las citas y el audio se quedan en este Mac.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView { preview(summary).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(minHeight: 160, maxHeight: 360)
                if meeting.isSummaryOutdated {
                    Text("Este resumen es de la transcripción anterior. Genera otro antes de enviarlo si algo importante cambió.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if !CoreDeliverySettings.load().isEnabled {
                    Text("El envío a Company OS está apagado: no sale nada ahora. Después de encenderlo en «Company OS», pulsa allí «Enviar también…».")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Avisé de que se grababa", isOn: $recordingNotified).toggleStyle(.checkbox)
                if !recordingNotified {
                    Text("Sin ese aviso, el resumen no puede salir de este Mac.").font(.caption).foregroundStyle(.secondary)
                }
            case let .failure(issue):
                Text(issue.localizedDescription).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancelar", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(approved ? "Enviar el resumen" : "Dar por buena y enviar") { send() }
                    .buttonStyle(.borderedProminent)
                    .disabled(sent || !recordingNotified || (try? content.get()) == nil)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func preview(_ summary: CoreSummaryOnly) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            block("Reunión", [meeting.title, MeetingRow.shortDate(meeting)])
            block("Resumen", [summary.summary])
            if !summary.topics.isEmpty { block("Temas", summary.topics.map { "· \($0)" }) }
            if !summary.tasks.isEmpty { block("Tareas", summary.tasks.map(Self.taskText)) }
            block("Asistentes", Self.attendees(meeting))
            Text("Company OS deduce la empresa a partir de los asistentes.").font(.caption).foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
    }

    private func block(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            ForEach(Array(lines.enumerated()), id: \.offset) { Text($0.element).fixedSize(horizontal: false, vertical: true) }
        }
    }

    static func taskText(_ task: CoreSummaryOnly.Task) -> String {
        "· " + (task.owner.map { "\($0): " } ?? "") + task.what + (task.due.map { " (\($0))" } ?? "")
    }

    /// The addresses the package carries, besides the owner's.
    static func attendees(_ meeting: Meeting, owner: String? = CoreDeliverySettings.load().ownerEmail) -> [String] {
        let emails = CoreCommunicationPackageBuilder.participants(meeting: meeting, ownerEmail: owner?.lowercased() ?? "")
            .filter { $0.role == "attendee" }.compactMap(\.email)
        return emails.isEmpty ? ["Solo tú: la reunión no tiene correos de asistentes."] : Array(emails)
    }

    private func send() {
        guard !sent else { return }
        sent = true
        Task {
            if approved {
                await model.sendSummaryToCore(meetingID: meeting.id, recordingNotified: recordingNotified)
            } else {
                await model.approveMeeting(meetingID: meeting.id, recordingNotified: recordingNotified, coreChoice: .summaryOnly)
            }
        }
        // The result, or what is missing, shows on the meeting: sending may take a while without network.
        dismiss()
    }
}
