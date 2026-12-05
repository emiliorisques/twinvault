import SwiftUI

struct UpcomingEventRow: View {
    let event: UpcomingCalendarEvent

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Rectangle().fill(Color.blue.opacity(0.8)).frame(width: 3).clipShape(Capsule())
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(UpcomingMeetingView.when(event))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .help("Próxima, del calendario de este Mac")
    }
}

/// Preparation for a meeting in the local calendar, built from the meetings
/// already in this vault. Everything is computed on this Mac.
struct UpcomingMeetingView: View {
    @Environment(AppModel.self) private var model
    let event: UpcomingCalendarEvent
    let meetings: [Meeting]

    private var preparation: MeetingPreparation {
        MeetingPreparationBuilder.build(for: event, meetings: meetings)
    }

    var body: some View {
        let prep = preparation
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(Self.when(event, long: true)).font(.subheadline).foregroundStyle(.secondary)
                Text(event.title).font(.title.weight(.semibold)).textSelection(.enabled)
                if !event.attendeeNames.isEmpty {
                    Text(event.attendeeNames.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Para preparar").font(.headline)
                    if let last = prep.lastMeeting {
                        NavigationLink(value: AppNavigationRoute.meeting(last.id)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Última vez · \(MeetingRow.shortDate(last))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(last.title).fontWeight(.medium)
                            }
                        }
                        .buttonStyle(.plain)
                        if prep.followUps.isEmpty {
                            Text("El resumen de esa reunión no tiene un apartado de próximos pasos.")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("Quedó pendiente").font(.subheadline.weight(.semibold)).padding(.top, 4)
                            ForEach(Array(prep.followUps.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: "square").font(.caption).foregroundStyle(.secondary)
                                    Text(inline(item)).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    } else {
                        Text("No hay reuniones anteriores que encajen. Se buscan por los nombres de los asistentes y las palabras del título.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))

                if prep.related.count > 1 {
                    Text("Historial · \(prep.related.count) reuniones").font(.headline).padding(.top, 4)
                    ForEach(prep.related) { meeting in
                        NavigationLink(value: AppNavigationRoute.meeting(meeting.id)) {
                            MeetingRow(meeting: meeting)
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
                if !prep.matchedTerms.isEmpty {
                    Text("Encontradas por: \(prep.matchedTerms.joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.tertiary)
                }

                HStack {
                    Button("Grabar ahora", systemImage: "record.circle") {
                        let title = event.title
                        let names = event.attendeeNames
                        Task { await model.startMeeting(title: title, contextTerms: names) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.activeSession != nil)
                    Text("Preparado en este Mac, sin internet.").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 24)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(event.title)
    }

    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    static func when(_ event: UpcomingCalendarEvent, long: Bool = false, now: Date = .now) -> String {
        let calendar = Calendar.current
        let time = DateFormatter()
        time.locale = MeetingListGrouping.spanish
        time.setLocalizedDateFormatFromTemplate("HH:mm")
        let hours = "\(time.string(from: event.startDate))–\(time.string(from: event.endDate))"
        let day: String
        if calendar.isDate(event.startDate, inSameDayAs: now) {
            day = event.startDate <= now ? "Ahora" : "Hoy"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                  calendar.isDate(event.startDate, inSameDayAs: tomorrow) {
            day = "Mañana"
        } else {
            let formatter = DateFormatter()
            formatter.locale = MeetingListGrouping.spanish
            formatter.setLocalizedDateFormatFromTemplate(long ? "EEEE d MMMM" : "EEE d MMM")
            let text = formatter.string(from: event.startDate)
            day = text.prefix(1).uppercased() + text.dropFirst()
        }
        return "\(day) · \(hours)"
    }
}

/// Side column with meetings related to the one on screen, so the history of
/// a client or person is one click away. Test meetings are left out.
struct RelatedMeetingsColumn: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting

    var body: some View {
        let testIDs = TestMeetingPreferences.load()
        let related = MeetingPreparationBuilder.related(
            to: meeting,
            in: model.meetings.filter { !testIDs.contains($0.id) },
            persons: model.persons
        )
        VStack(alignment: .leading, spacing: 6) {
            Text("Relacionadas").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            if related.isEmpty {
                Text("Ninguna con nombres o palabras del título en común.")
                    .font(.caption).foregroundStyle(.tertiary)
            } else {
                ForEach(related) { item in
                    NavigationLink(value: AppNavigationRoute.meeting(item.id)) {
                        MeetingRow(meeting: item)
                    }
                    .buttonStyle(.plain)
                    Divider()
                }
            }
        }
        .frame(width: 230, alignment: .leading)
    }
}

/// Lets the owner pick which local calendars are work, so personal plans
/// never show up as meetings to prepare. Stored in local preferences.
struct CalendarChoiceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []

    private var accounts: [(String, [CalendarSource])] {
        Dictionary(grouping: model.availableCalendars, by: \.account)
            .map { ($0.key.isEmpty ? "Este Mac" : $0.key, $0.value) }
            .sorted { $0.0 < $1.0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Calendarios de trabajo").font(.title2.bold())
            Text("Solo las citas de estos calendarios salen en «Próximas». Los personales quedan fuera.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(accounts, id: \.0) { account, calendars in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(account).font(.headline)
                            ForEach(calendars) { calendar in
                                Toggle(calendar.title, isOn: Binding(
                                    get: { selection.contains(calendar.id) },
                                    set: { on in
                                        if on { selection.insert(calendar.id) } else { selection.remove(calendar.id) }
                                    }
                                ))
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
            Text("¿No ves el calendario de la empresa? Añade la cuenta de Microsoft en Ajustes del Sistema → Cuentas de Internet, con Calendarios activado.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }
                Button("Guardar") {
                    let chosen = selection
                    dismiss()
                    Task { await model.setWorkCalendars(chosen) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 440)
        .onAppear { selection = model.workCalendarIDs }
    }
}
