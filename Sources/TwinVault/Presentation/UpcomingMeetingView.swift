import SwiftUI

struct UpcomingEventRow: View {
    let event: UpcomingCalendarEvent

    var body: some View {
        SidebarRow(title: event.title, detail: UpcomingMeetingView.when(event), color: .blue)
    }
}

/// Preparation for a meeting in the local calendar, built from the meetings
/// already in this vault. Everything is computed on this Mac.
struct UpcomingMeetingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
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
                actions

                VStack(alignment: .leading, spacing: 10) {
                    Text("Para preparar").font(.headline)
                    if let last = prep.lastMeeting {
                        NavigationLink(value: AppNavigationRoute.meeting(last.id)) {
                            HStack(alignment: .center, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Última vez · \(MeetingRow.shortDate(last))")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(last.title).fontWeight(.medium).foregroundStyle(Color.accentColor)
                                }
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Abrir esa reunión")
                        if prep.followUps.isEmpty {
                            Text("El resumen de esa reunión no tiene un apartado de próximos pasos.")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("Quedó pendiente").font(.subheadline.weight(.semibold)).padding(.top, 4)
                            Text(last.importedSource != nil
                                 ? "Próximos pasos del resumen de Granola de esa reunión."
                                 : "Próximos pasos del resumen de esa reunión.")
                                .font(.caption).foregroundStyle(.secondary)
                            ForEach(Array(prep.followUps.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: "square").font(.caption).foregroundStyle(.secondary)
                                    Text(inline(item)).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    } else if let counterpart = prep.counterpart {
                        Text("Primera reunión con «\(counterpart)»")
                            .fontWeight(.medium)
                        Text("Ninguna reunión anterior menciona «\(counterpart)» ni tiene a sus asistentes por nombre y apellido.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("No hay reuniones anteriores que encajen. Se buscan por los nombres de los asistentes y las palabras del título.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))

                if !prep.related.isEmpty {
                    Text(prep.related.count == 1 ? "Historial · 1 reunión" : "Historial · \(prep.related.count) reuniones")
                        .font(.headline).padding(.top, 4)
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

                Text("Preparado en este Mac, sin internet.").font(.caption).foregroundStyle(.tertiary)
                    .padding(.top, 8)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 24)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(event.title)
    }

    /// Join the call and start recording, right under the title.
    private var actions: some View {
        HStack(spacing: 10) {
            if let url = event.callURL {
                Button("Unirse", systemImage: "video") { openURL(url) }
                    .help(url.host() ?? url.absoluteString)
            }
            Button(model.startingMeeting == nil ? "Grabar ahora" : "Iniciando…", systemImage: "record.circle") {
                guard model.canRequestNewMeeting else { return }
                let title = event.title
                let names = event.attendeeNames
                let emails = event.attendeeEmails
                let calendarEvent = MeetingCalendarEvent(event)
                model.pendingTemplateID = model.suggestedTemplateID(for: title)
                Task {
                    await model.startMeeting(
                        title: title, contextTerms: names, attendeeEmails: emails, calendarEvent: calendarEvent
                    )
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canRequestNewMeeting)
            if event.callURL == nil {
                Text("La invitación no trae enlace de videollamada.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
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
                Text("Ninguna con asistentes, empresa o título en común.")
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
/// never show up as meetings to prepare. The company calendar is Outlook
/// (Microsoft 365); TwinVault sees it only once that account is added to the
/// Mac. Stored in local preferences.
struct CalendarChoiceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var selection: Set<String> = []
    @State private var showingOthers = false

    private var microsoft: [CalendarSource] { model.availableCalendars.filter(\.isMicrosoft) }
    private var others: [CalendarSource] { model.availableCalendars.filter { !$0.isMicrosoft } }

    private func toggle(_ calendar: CalendarSource) -> some View {
        Toggle(isOn: Binding(
            get: { selection.contains(calendar.id) },
            set: { on in if on { selection.insert(calendar.id) } else { selection.remove(calendar.id) } }
        )) {
            VStack(alignment: .leading, spacing: 0) {
                Text(calendar.title)
                if !calendar.account.isEmpty {
                    Text(calendar.account).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Calendarios de trabajo").font(.title2.bold())
            Text("Solo las citas de los calendarios marcados salen en «Próximas».")
                .font(.callout).foregroundStyle(.secondary)

            if microsoft.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Tu calendario de Outlook no está en este Mac", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline).foregroundStyle(.orange)
                    Text("TwinVault lee los calendarios a través de la app Calendario de macOS. Para ver el de la empresa, añade tu cuenta de Microsoft 365 en Ajustes del Sistema → Cuentas de Internet → Microsoft Exchange, con Calendarios activado. Tú pones la contraseña; TwinVault no la ve.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Button("Abrir Cuentas de Internet") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension") {
                            openURL(url)
                        }
                    }
                }
                .padding(12)
                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            } else {
                Text("Outlook · Microsoft 365").font(.headline)
                ForEach(microsoft) { toggle($0) }
            }

            if !others.isEmpty {
                DisclosureGroup("Otros calendarios (iCloud, suscritos…) · \(others.count)", isExpanded: $showingOthers) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(others) { toggle($0) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                    }
                    .frame(maxHeight: 220)
                }
            }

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
        .frame(width: 480)
        .task {
            await model.loadAvailableCalendars()
            selection = model.workCalendarIDs
            showingOthers = microsoft.isEmpty == false ? false : !selection.isDisjoint(with: Set(others.map(\.id)))
        }
    }
}
