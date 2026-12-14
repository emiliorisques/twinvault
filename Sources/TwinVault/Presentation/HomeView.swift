import Foundation
import SwiftUI

// MARK: - Pure logic

enum HomeOverview {
    struct Day: Identifiable, Equatable {
        let id: String
        let title: String
        let events: [UpcomingCalendarEvent]
    }

    /// Upcoming events grouped per day: «Hoy», «Mañana», then «Lunes 7 dic».
    static func days(
        _ events: [UpcomingCalendarEvent],
        now: Date = .now,
        calendar baseCalendar: Calendar = .current
    ) -> [Day] {
        var calendar = baseCalendar
        calendar.locale = MeetingListGrouping.spanish
        let formatter = DateFormatter()
        formatter.locale = MeetingListGrouping.spanish
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEE d MMM")
        var order: [String] = []
        var byDay: [String: [UpcomingCalendarEvent]] = [:]
        for event in events.sorted(by: { $0.startDate < $1.startDate }) {
            let parts = calendar.dateComponents([.year, .month, .day], from: event.startDate)
            let key = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            if byDay[key] == nil { order.append(key) }
            byDay[key, default: []].append(event)
        }
        return order.map { key in
            let first = byDay[key]![0].startDate
            let title: String
            if calendar.isDate(first, inSameDayAs: now) {
                title = "Hoy"
            } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                      calendar.isDate(first, inSameDayAs: tomorrow) {
                title = "Mañana"
            } else {
                let text = formatter.string(from: first)
                title = text.prefix(1).uppercased() + text.dropFirst()
            }
            return Day(id: key, title: title, events: byDay[key]!)
        }
    }

    struct PendingItem: Identifiable, Equatable {
        enum Kind: Equatable {
            /// Processing finished: the owner can review and mark it.
            case ready
            /// Still queued or running: nothing to review yet.
            case processing
            /// Interrupted or cancelled: needs to be resumed, not reviewed.
            case stopped
        }
        let meeting: Meeting
        let kind: Kind
        var id: UUID { meeting.id }
        var canMarkReviewed: Bool { kind == .ready }
    }

    /// Meetings recorded in TwinVault that need attention, newest first.
    /// A finished meeting stays until it is approved («Dar por buena», see
    /// `MeetingApproval`) or, from earlier builds, marked as reviewed; both hold
    /// the fingerprint of the reviewed content, so it comes back only if that
    /// content changes (not on certification or technical repairs).
    /// Imported and test meetings are left out.
    static func pendingReview(_ meetings: [Meeting], testIDs: Set<UUID>, reviewed: [UUID: String]) -> [PendingItem] {
        meetings
            .filter { $0.importedSource == nil && !testIDs.contains($0.id) }
            .compactMap { meeting -> PendingItem? in
                switch meeting.processingState {
                case .none: return nil
                case .queued, .running: return PendingItem(meeting: meeting, kind: .processing)
                case .interrupted, .cancelled: return PendingItem(meeting: meeting, kind: .stopped)
                case .readyForReview:
                    if meeting.isApproved || reviewed[meeting.id] == meeting.reviewableContentFingerprint { return nil }
                    return PendingItem(meeting: meeting, kind: .ready)
                }
            }
            .sorted { $0.meeting.startDate > $1.meeting.startDate }
    }

    /// One grey line under an upcoming meeting: who comes and what there is
    /// to prepare.
    static func preparationLine(_ event: UpcomingCalendarEvent, preparation: MeetingPreparation) -> String {
        var parts: [String] = []
        if !event.attendeeNames.isEmpty {
            let names = event.attendeeNames.prefix(3).joined(separator: ", ")
            parts.append(event.attendeeNames.count > 3 ? names + " y \(event.attendeeNames.count - 3) más" : names)
        }
        switch preparation.related.count {
        case 0: parts.append("Sin reuniones anteriores")
        case 1: parts.append("1 reunión anterior")
        default: parts.append("\(preparation.related.count) reuniones anteriores")
        }
        if !preparation.followUps.isEmpty {
            parts.append(preparation.followUps.count == 1 ? "1 pendiente" : "\(preparation.followUps.count) pendientes")
        }
        return parts.joined(separator: " · ")
    }
}

/// Meetings the owner already reviewed, with the fingerprint of the content
/// they reviewed (`Meeting.reviewableContentFingerprint`). Kept on this Mac
/// only (preferences).
enum ReviewedMeetingPreferences {
    static let key = "reviewedMeetingRevisions"
    /// Earlier builds: a plain list of ids, then ids with `updatedAt`.
    static let legacyKeys = ["reviewedMeetingIDs", "reviewedMeetingVersions"]

    static func load(_ defaults: UserDefaults = .standard) -> [UUID: String] {
        let raw = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        return Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in
            UUID(uuidString: key).map { ($0, value) }
        })
    }

    static func save(_ reviewed: [UUID: String], _ defaults: UserDefaults = .standard) {
        defaults.set(Dictionary(uniqueKeysWithValues: reviewed.map { ($0.uuidString, $1) }), forKey: key)
    }

    /// One-time move of marks saved by earlier builds: each old id gets the
    /// current fingerprint of its meeting. Needs the meetings loaded, so it
    /// does nothing (and keeps the old keys) while `meetings` is empty.
    /// Returns the merged marks when something was migrated.
    static func migrateLegacy(meetings: [Meeting], _ defaults: UserDefaults = .standard) -> [UUID: String]? {
        guard !meetings.isEmpty else { return nil }
        var oldIDs = Set<UUID>()
        var found = false
        for legacy in legacyKeys {
            guard let value = defaults.object(forKey: legacy) else { continue }
            found = true
            if let list = value as? [String] { oldIDs.formUnion(list.compactMap(UUID.init(uuidString:))) }
            if let dictionary = value as? [String: Any] { oldIDs.formUnion(dictionary.keys.compactMap(UUID.init(uuidString:))) }
        }
        guard found else { return nil }
        var reviewed = load(defaults)
        for meeting in meetings where oldIDs.contains(meeting.id) && reviewed[meeting.id] == nil {
            reviewed[meeting.id] = meeting.reviewableContentFingerprint
        }
        save(reviewed, defaults)
        legacyKeys.forEach { defaults.removeObject(forKey: $0) }
        return reviewed
    }
}

extension UpcomingSource {
    /// Short text for the toolbar and the calendar page.
    var statusText: String {
        switch self {
        case let .companyOS(updatedAt):
            "Outlook vía Company OS · " + updatedAt.formatted(
                .dateTime.locale(MeetingListGrouping.spanish).weekday(.abbreviated).hour().minute()
            )
        case .macCalendars: "Calendarios del Mac"
        case let .none(reason): reason ?? "Sin agenda de trabajo"
        }
    }

    var isHealthy: Bool {
        switch self {
        case .companyOS, .macCalendars: true
        case .none: false
        }
    }
}

// MARK: - Shared pieces

/// Rounded block used by the home and calendar pages.
struct HomeCard<Content: View>: View {
    let title: String
    var trailing: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if let trailing { Text(trailing).font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.bottom, 6)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator, lineWidth: 0.5))
    }
}

/// Toolbar pill that says where «Próximas» comes from. Opens the calendar page.
struct AgendaStatusPill: View {
    let source: UpcomingSource
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(source.statusText, systemImage: source.isHealthy ? "arrow.triangle.2.circlepath" : "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(source.isHealthy ? Color.green : Color.orange)
                .lineLimit(1)
        }
        .help("De dónde salen tus próximas reuniones de trabajo")
    }
}

// MARK: - Home

struct HomeView: View {
    @Environment(AppModel.self) private var model
    let testIDs: Set<UUID>
    @Binding var reviewedIDs: [UUID: String]
    let open: (AppNavigationRoute) -> Void

    private var usableMeetings: [Meeting] { model.meetings.filter { !testIDs.contains($0.id) } }

    private var subtitle: String {
        let formatter = DateFormatter()
        formatter.locale = MeetingListGrouping.spanish
        formatter.setLocalizedDateFormatFromTemplate("EEEE d MMM")
        let today = formatter.string(from: .now)
        let count = model.upcomingEvents.count
        let meetings = count == 0 ? "ninguna reunión de trabajo" : count == 1 ? "1 reunión de trabajo" : "\(count) reuniones de trabajo"
        return today.prefix(1).uppercased() + today.dropFirst() + " · " + meetings + " en los próximos 7 días"
    }

    /// Retryable and held leftovers, told apart.
    private var incompleteDeletionText: String {
        var parts: [String] = []
        if !model.retryableFileCleanupPaths.isEmpty {
            parts.append("quedan \(model.retryableFileCleanupPaths.count) archivo(s) de reuniones borradas en el Mac que se volverán a intentar borrar")
        }
        if !model.heldFileCleanupPaths.isEmpty {
            parts.append("\(model.heldFileCleanupPaths.count) archivo(s) se conservan para que los revises y borres a mano")
        }
        return "Borrado incompleto: " + parts.joined(separator: "; ") + "."
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Tu semana").font(.largeTitle.weight(.semibold))
                Text(subtitle).foregroundStyle(.secondary)
                if model.hasIncompleteDeletion {
                    HStack {
                        Label(
                            model.pendingFileCleanupUnreadable
                                ? "Borrado incompleto: el registro de limpieza no se puede leer y puede haber archivos de reuniones borradas en el Mac."
                                : incompleteDeletionText,
                            systemImage: "exclamationmark.triangle"
                        )
                        .foregroundStyle(.orange)
                        Spacer()
                        // Held files are never retried: only offer the
                        // button when there is something to retry.
                        if model.canRetryPendingFileCleanup {
                            Button("Reintentar") { Task { await model.retryPendingFileCleanupFromStore() } }
                        }
                    }
                }
                agenda
                pending
            }
            .padding(28)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var agenda: some View {
        let days = HomeOverview.days(model.upcomingEvents)
        let index = MeetingPreparationIndex(meetings: usableMeetings)
        if days.isEmpty {
            HomeCard(title: "Próximas reuniones") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.upcomingSource.isHealthy
                         ? "Nada en tu agenda de trabajo en los próximos 7 días."
                         : "Aún no hay agenda de trabajo. \(model.upcomingSource.statusText).")
                        .foregroundStyle(.secondary)
                    Button("Configurar calendario…") { open(.calendarSettings) }
                        .buttonStyle(.link)
                }
            }
        }
        ForEach(days) { day in
            HomeCard(title: day.title) {
                ForEach(day.events) { event in
                    let preparation = MeetingPreparationBuilder.build(for: event, index: index)
                    Divider()
                    Button { open(.upcoming(event.id)) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(event.startDate, format: .dateTime.hour().minute())
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 48, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(event.title).fontWeight(.semibold).lineLimit(1)
                                Text(HomeOverview.preparationLine(event, preparation: preparation))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if !preparation.related.isEmpty {
                                Text("Preparar")
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { AgendaEventMenu(event: event) }
                }
            }
        }
    }

    @ViewBuilder
    private var pending: some View {
        let items = HomeOverview.pendingReview(model.meetings, testIDs: testIDs, reviewed: reviewedIDs)
        HomeCard(title: "Pendiente de revisar", trailing: items.isEmpty ? nil : "\(items.count)") {
            if items.isEmpty {
                Text("Todo revisado. Las reuniones que grabes aparecerán aquí hasta que las revises.")
                    .foregroundStyle(.secondary)
            }
            ForEach(items.prefix(8)) { item in
                let meeting = item.meeting
                Divider()
                HStack(spacing: 10) {
                    Circle().fill(item.kind == .processing ? Color.secondary : Color.orange).frame(width: 7, height: 7)
                    Button { open(.meeting(meeting.id)) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(meeting.title).fontWeight(.semibold).lineLimit(1)
                            Text([MeetingRow.shortDate(meeting), MeetingProcessingText.sidebarLabel(meeting.processingState)]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    switch item.kind {
                    case .ready:
                        Button("Dar por buena") {
                            Task { await model.approveMeeting(meetingID: meeting.id) }
                        }
                        .controlSize(.small)
                        .disabled(!model.canApproveMeeting(meeting.id))
                        .help("La das por revisada y se queda en este Mac. Para enviar su resumen a Company OS, ábrela. Vuelve aquí si la reunión cambia.")
                    case .processing:
                        Text("Procesando").font(.caption).foregroundStyle(.secondary)
                    case .stopped:
                        Text("Hay que reanudarla").font(.caption).foregroundStyle(.orange)
                    }
                }
                .padding(.vertical, 8)
            }
        }
    }
}

/// Right-click menu of an agenda event: hide it, or every event with its title.
struct AgendaEventMenu: View {
    @Environment(AppModel.self) private var model
    let event: UpcomingCalendarEvent

    var body: some View {
        Button("Ocultar este evento", systemImage: "eye.slash") {
            model.hideAgendaEvent(event, allWithSameTitle: false)
        }
        Button("Ocultar siempre «\(event.title)»", systemImage: "eye.slash.circle") {
            model.hideAgendaEvent(event, allWithSameTitle: true)
        }
    }
}

// MARK: - Calendar settings

struct CalendarSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var showingChoice = false

    private var unused: [CalendarSource] {
        model.availableCalendars.filter { !model.workCalendarIDs.contains($0.id) }
    }

    private var companyOSInUse: Bool {
        if case .companyOS = model.upcomingSource { return true }
        return false
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Calendario de trabajo").font(.largeTitle.weight(.semibold))
                Text("TwinVault lee título, hora, asistentes y sus correos. Todo se queda en este Mac.")
                    .foregroundStyle(.secondary)

                HomeCard(title: "1 · Outlook vía Company OS", trailing: companyOSInUse ? "En uso" : nil) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(companyOSInUse
                             ? "\(model.upcomingSource.statusText) · \(model.upcomingEvents.count) reuniones en 7 días."
                             : companyOSStatus)
                            .foregroundStyle(.secondary)
                        if let paths = model.vaultPaths {
                            Text("Archivo: \(CompanyOSCalendarFeed.url(in: paths).path(percentEncoded: false))")
                                .font(.caption.monospaced())
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                        }
                    }
                }

                HomeCard(title: "2 · Calendarios del Mac (respaldo)", trailing: model.upcomingSource == .macCalendars ? "En uso" : nil) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Se usan si Company OS no ha enviado agenda en las últimas 24 horas.")
                            .foregroundStyle(.secondary)
                        let chosen = model.availableCalendars.filter { model.workCalendarIDs.contains($0.id) }
                        Text(chosen.isEmpty ? "Ninguno marcado." : chosen.map(\.title).joined(separator: ", "))
                        Button("Elegir calendarios…") { showingChoice = true }
                    }
                }

                let hidden = model.hiddenUpcomingEvents
                if !model.hiddenAgenda.isEmpty {
                    HomeCard(title: "Ocultas en la agenda", trailing: hidden.isEmpty ? nil : "\(hidden.count)") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No salen en Inicio ni en la barra lateral. Puedes grabarlas igual.")
                                .foregroundStyle(.secondary)
                            if !model.hiddenAgenda.titles.isEmpty {
                                Text("Siempre ocultas: " + model.hiddenAgenda.titles.sorted().joined(separator: ", "))
                                    .font(.caption)
                            }
                            ForEach(hidden) { event in
                                HStack {
                                    Text(event.title).lineLimit(1)
                                    Text(event.startDate.formatted(.dateTime.locale(MeetingListGrouping.spanish).weekday(.abbreviated).day().hour().minute()))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Mostrar") { model.showAgendaEvent(event) }.controlSize(.small)
                                }
                            }
                            Button("Mostrar todas") { model.showAllAgendaEvents() }
                        }
                    }
                }

                if !unused.isEmpty {
                    HomeCard(title: "Nunca se usan") {
                        Text(unused.map(\.title).joined(separator: ", ")).foregroundStyle(.secondary)
                    }
                }

                Button("Actualizar ahora", systemImage: "arrow.clockwise") {
                    Task { await model.refreshUpcomingEvents() }
                }
            }
            .padding(28)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showingChoice) { CalendarChoiceView() }
        .task { await model.loadAvailableCalendars() }
    }

    private var companyOSStatus: String {
        switch model.upcomingSource {
        case let .none(reason?): reason
        default: "Company OS todavía no ha enviado tu agenda de Outlook. Cuando lo haga, se usará esta en lugar de la del Mac."
        }
    }
}
