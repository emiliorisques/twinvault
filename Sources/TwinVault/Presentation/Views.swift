import Combine
import SwiftUI
import UniformTypeIdentifiers

enum AppNavigationRoute: Hashable {
    case home
    case calendarSettings
    case companyOS
    case templates
    case meeting(UUID)
    case person(UUID)
    case upcoming(String)
}

struct MeetingsListView: View {
    @Environment(AppModel.self) private var model
    @State private var showingNewMeeting = false
    @State private var showingNewPerson = false
    @State private var showingGranolaImporter = false
    @State private var searchText = ""
    @State private var testMeetingIDs = TestMeetingPreferences.load()
    @State private var showingTests = false
    @State private var showingCalendarChoice = false
    @State private var selection: AppNavigationRoute? = .home
    @State private var reviewedIDs = ReviewedMeetingPreferences.load()
    /// Deleting asks twice: a dialog, then typing BORRAR (`DeleteMeetingConfirmation`).
    @State private var deletionCandidate: Meeting?
    @State private var deletionToConfirm: Meeting?

    private var grouped: (groups: [MeetingListGrouping.Group], tests: [Meeting]) {
        MeetingListGrouping.groups(
            model.meetings.filter { MeetingListGrouping.matches($0, query: searchText) },
            testIDs: testMeetingIDs
        )
    }

    private func toggleTest(_ id: UUID) {
        if testMeetingIDs.contains(id) { testMeetingIDs.remove(id) } else { testMeetingIDs.insert(id) }
        TestMeetingPreferences.save(testMeetingIDs)
    }

    @ViewBuilder
    private func meetingLink(_ meeting: Meeting) -> some View {
        NavigationLink(value: AppNavigationRoute.meeting(meeting.id)) {
            MeetingRow(meeting: meeting)
        }
        .contextMenu {
            Button(testMeetingIDs.contains(meeting.id) ? "Quitar de pruebas" : "Marcar como prueba") {
                toggleTest(meeting.id)
            }
            Divider()
            Button("Borrar reunión…", systemImage: "trash", role: .destructive) {
                deletionCandidate = meeting
            }
            .disabled(!model.canDeleteMeeting(meeting.id))
        }
    }


    @ViewBuilder
    private func destination(_ route: AppNavigationRoute) -> some View {
        switch route {
        case .home:
            HomeView(testIDs: testMeetingIDs, reviewedIDs: $reviewedIDs) { selection = $0 }
        case .calendarSettings:
            CalendarSettingsView()
        case .companyOS:
            CoreConnectionView()
        case .templates:
            TemplatesView()
        case let .meeting(id):
            if let meeting = model.meetings.first(where: { $0.id == id }) {
                if let source = meeting.importedSource {
                    ImportedMeetingDetailView(meeting: meeting, source: source)
                } else {
                    MeetingDetailView(meeting: meeting)
                }
            } else {
                ContentUnavailableView("Reunión no encontrada", systemImage: "questionmark.circle")
            }
        case let .upcoming(id):
            if let event = model.upcomingEvents.first(where: { $0.id == id }) {
                UpcomingMeetingView(
                    event: event,
                    meetings: model.meetings.filter { !testMeetingIDs.contains($0.id) }
                )
            } else {
                ContentUnavailableView("Esta reunión ya no está en tu agenda", systemImage: "calendar.badge.exclamationmark")
            }
        case let .person(id):
            if let person = model.persons.first(where: { $0.id == id }) {
                PersonDetailView(person: person)
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                if searchText.isEmpty {
                    Section {
                        NavigationLink(value: AppNavigationRoute.home) {
                            Label("Inicio", systemImage: "house")
                        }
                        NavigationLink(value: AppNavigationRoute.calendarSettings) {
                            Label("Calendario de trabajo", systemImage: "calendar")
                        }
                        NavigationLink(value: AppNavigationRoute.companyOS) {
                            Label("Company OS", systemImage: "arrow.up.forward.app")
                        }
                        NavigationLink(value: AppNavigationRoute.templates) {
                            Label("Plantillas", systemImage: "checklist")
                        }
                    }
                    Section {
                        if model.upcomingEvents.isEmpty {
                            Text(model.upcomingSource.isHealthy ? "Nada en los próximos 7 días" : model.upcomingSource.statusText)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(model.upcomingEvents) { event in
                            NavigationLink(value: AppNavigationRoute.upcoming(event.id)) {
                                UpcomingEventRow(event: event)
                            }
                            .contextMenu { AgendaEventMenu(event: event) }
                        }
                    } header: {
                        SidebarHeader(title: "Próximas · trabajo")
                    }
                    let pending = HomeOverview.pendingReview(model.meetings, testIDs: testMeetingIDs, reviewed: reviewedIDs)
                    if !pending.isEmpty {
                        Section {
                            ForEach(pending.prefix(5)) { item in meetingLink(item.meeting) }
                        } header: {
                            SidebarHeader(title: "Pendiente de revisar · \(pending.count)")
                        }
                    }
                }
                let content = grouped
                ForEach(content.groups) { group in
                    Section {
                        ForEach(group.meetings) { meeting in meetingLink(meeting) }
                    } header: {
                        SidebarHeader(title: group.title)
                    }
                }
                if content.groups.isEmpty, !searchText.isEmpty {
                    Text("Ninguna reunión contiene «\(searchText)»").foregroundStyle(.secondary)
                }
                if !content.tests.isEmpty {
                    Section(isExpanded: $showingTests) {
                        ForEach(content.tests) { meeting in meetingLink(meeting) }
                    } header: {
                        SidebarHeader(title: "Pruebas · \(content.tests.count)")
                    }
                }
                Section(header: SidebarHeader(title: "Personas")) {
                    ForEach(model.persons) { person in
                        NavigationLink(value: AppNavigationRoute.person(person.id)) {
                            Label(person.displayName, systemImage: "person.crop.circle")
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 280)
            .navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 440)
        } detail: {
            NavigationStack {
                destination(selection ?? .home)
                    .navigationDestination(for: AppNavigationRoute.self) { destination($0) }
            }
            .id(selection)
        }
        .navigationTitle("TwinVault")
        .searchable(text: $searchText, placement: .toolbar, prompt: "Buscar en reuniones, resúmenes y transcripciones")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                AgendaStatusPill(source: model.upcomingSource) { selection = .calendarSettings }
            }
            ToolbarItem(placement: .automatic) {
                Menu {
                    Button("Importar de Granola…", systemImage: "square.and.arrow.down") {
                        showingGranolaImporter = true
                    }
                    Button("Nueva persona…", systemImage: "person.badge.plus") {
                        showingNewPerson = true
                    }
                } label: {
                    Label("Más", systemImage: "ellipsis.circle")
                }
                .help("Importar de Granola o crear una persona. Nada sale de este Mac.")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Grabar", systemImage: "mic") {
                    showingNewMeeting = true
                }
                .disabled(!model.canRequestNewMeeting)
                .help("Nueva reunión y empezar a grabar (⌃⌥⌘N abre este formulario desde cualquier app)")
            }
        }
        .sheet(isPresented: $showingNewMeeting) { NewMeetingView() }
        .sheet(isPresented: $showingNewPerson) { NewPersonView() }
        .confirmationDialog(
            "¿Borrar «\(deletionCandidate?.title ?? "")»?",
            isPresented: Binding(get: { deletionCandidate != nil }, set: { if !$0 { deletionCandidate = nil } }),
            titleVisibility: .visible,
            presenting: deletionCandidate
        ) { meeting in
            Button("Continuar…", role: .destructive) { deletionToConfirm = meeting }
            Button("Cancelar", role: .cancel) {}
        } message: { _ in
            Text("Se quitará de TwinVault con su transcripción, notas y audio. Una copia irá a la Papelera del Mac. Si se está transcribiendo o separando voces, eso se detiene primero.")
        }
        .sheet(item: $deletionToConfirm) { meeting in
            DeleteMeetingConfirmation(meeting: meeting) {
                if selection == .meeting(meeting.id) { selection = .home }
                Task { await model.deleteMeeting(meetingID: meeting.id) }
            }
        }
        .sheet(isPresented: $showingCalendarChoice) { CalendarChoiceView() }
        .fileImporter(
            isPresented: $showingGranolaImporter,
            allowedContentTypes: [.commaSeparatedText]
        ) { result in
            switch result {
            case let .success(url): Task { await model.importGranolaExport(from: url) }
            case let .failure(error): model.errorMessage = error.localizedDescription
            }
        }
        .alert("Importar de Granola", isPresented: Binding(
            get: { model.granolaImportMessage != nil },
            set: { if !$0 { model.granolaImportMessage = nil } }
        )) { Button("OK") { model.granolaImportMessage = nil } } message: {
            Text(model.granolaImportMessage ?? "")
        }
        .sheet(isPresented: Binding(
            get: { !model.canRequestNewMeeting },
            set: { _ in }
        )) { RecordingView() }
        .alert("TwinVault", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) { Button("OK") { model.errorMessage = nil } } message: {
            Text(model.errorMessage ?? "Unknown error")
        }
        .task { await model.recoverInterruptedProcessing() }
        .onAppear { NewMeetingShortcut.shared.register(model: model) }
        .onChange(of: model.newMeetingRequested, initial: true) { _, requested in
            if requested, model.takeNewMeetingRequest(hasOpenDialog: NewMeetingShortcut.hasOpenDialog) {
                showingNewMeeting = true
            }
        }
        .onChange(of: model.activeSession?.meeting.id) { _, id in
            if id != nil { MeetingPanelController.shared.show(model: model) }
            else { MeetingPanelController.shared.hide() }
        }
        .onChange(of: model.meetings.count, initial: true) {
            if let migrated = ReviewedMeetingPreferences.migrateLegacy(meetings: model.meetings) {
                reviewedIDs = migrated
            }
        }
    }
}

/// Second confirmation before deleting a meeting: the owner types BORRAR.
struct DeleteMeetingConfirmation: View {
    @Environment(\.dismiss) private var dismiss
    let meeting: Meeting
    let onDelete: () -> Void
    @State private var typed = ""

    static let word = "BORRAR"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Borrar reunión", systemImage: "trash").font(.title2.bold()).foregroundStyle(.red)
            Text("«\(meeting.title)» · \(meeting.startDate.formatted(date: .long, time: .shortened))")
                .fontWeight(.semibold)
            Text("Desaparecerá de TwinVault: transcripción, notas, resumen y audio. Antes se guarda una carpeta con los datos y el audio en la Papelera del Mac; desde allí se puede recuperar hasta que la vacíes.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Para confirmar, escribe \(Self.word):")
            TextField(Self.word, text: $typed)
                .textFieldStyle(.roundedBorder)
                .onSubmit(confirm)
            HStack {
                Spacer()
                Button("Cancelar", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Borrar", role: .destructive, action: confirm)
                    .disabled(!matches)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private var matches: Bool {
        typed.trimmingCharacters(in: .whitespaces).uppercased() == Self.word
    }

    private func confirm() {
        guard matches else { return }
        dismiss()
        onDelete()
    }
}

struct NewPersonView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var displayName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("New Person").font(.title2.bold())
            TextField("Name", text: $displayName)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            Text("This creates a stable identity inside this local vault. It does not create a voice profile.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Create", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 420)
    }

    private func save() {
        let name = displayName
        dismiss()
        Task { await model.createPerson(displayName: name) }
    }
}

struct PersonDetailView: View {
    @Environment(AppModel.self) private var model
    let person: Person

    private var relatedMeetings: [Meeting] {
        model.meetings.filter { meeting in
            meeting.participants.contains { $0.personID == person.id }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Label(person.displayName, systemImage: "person.crop.circle.fill")
                    .font(.largeTitle.bold())
                Text("Stable local person · No biometric voice profile")
                    .foregroundStyle(.secondary)
                Divider()
                Text("Meetings").font(.title2.bold())
                if relatedMeetings.isEmpty {
                    Text("No linked meetings").foregroundStyle(.secondary)
                } else {
                    ForEach(relatedMeetings) { meeting in
                        NavigationLink(value: AppNavigationRoute.meeting(meeting.id)) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(meeting.title).fontWeight(.medium)
                                Text(meeting.startDate, format: .dateTime.day().month().year())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .navigationTitle(person.displayName)
    }
}

struct NewMeetingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    // Step A: video calls are the common case, so the other participants'
    // audio is captured by default. Turn off for in-person meetings.
    @State private var captureSystemAudio = true
    @State private var selectedAttendeeIDs: Set<UUID> = []
    @State private var calendarNames: [String] = []
    @State private var calendarEmails: [String] = []
    @State private var calendarEvent: MeetingCalendarEvent?
    @State private var manualTerms = ""
    @State private var calendarChecked = false
    /// Once the owner picks a script by hand, the title stops changing it.
    @State private var templateChosenByHand = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Meeting").font(.title2.bold())
            TextField("Meeting title", text: $title).textFieldStyle(.roundedBorder)
                .onChange(of: title) { _, value in
                    guard !templateChosenByHand else { return }
                    model.pendingTemplateID = model.suggestedTemplateID(for: value)
                }
            Toggle("Video call (also record the other participants' audio)", isOn: $captureSystemAudio)
            Picker("Guion", selection: Binding(
                get: { model.pendingTemplateID ?? "" },
                set: {
                    templateChosenByHand = true
                    model.pendingTemplateID = $0.isEmpty ? nil : $0
                }
            )) {
                Text("Sin guion").tag("")
                ForEach(model.availableTemplates) { template in
                    Text(template.totalMinutes > 0 ? "\(template.title) · \(template.totalMinutes) min" : template.title)
                        .tag(template.id)
                }
            }
            .help("El guion sale en el panel flotante, encima de la videollamada. Se sugiere según el título; las plantillas se editan en «Plantillas».")
            if captureSystemAudio {
                Text("macOS may request Screen & System Audio Recording permission. TwinVault does not capture or store video frames. Turn this off for in-person meetings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !model.persons.isEmpty {
                Text("Attendees").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.persons) { person in
                            Toggle(person.displayName, isOn: Binding(
                                get: { selectedAttendeeIDs.contains(person.id) },
                                set: { isOn in
                                    if isOn { selectedAttendeeIDs.insert(person.id) }
                                    else { selectedAttendeeIDs.remove(person.id) }
                                }
                            ))
                        }
                    }
                }
                .frame(maxHeight: 120)
            }
            if !calendarNames.isEmpty {
                Text("From your calendar: \(calendarNames.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TextField("Terms (companies, names, products — comma separated)", text: $manualTerms)
                .textFieldStyle(.roundedBorder)
            Text("Used only as local vocabulary hints for transcription (up to 12 terms). Nothing leaves this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Start Recording") {
                    let attendees = model.persons.map(\.id).filter { selectedAttendeeIDs.contains($0) }
                    let terms = calendarNames + ContextualVocabularyBuilder.parseTerms(manualTerms)
                    let capture = captureSystemAudio
                    let meetingTitle = title
                    let emails = calendarEmails
                    let event = calendarEvent
                    dismiss()
                    Task {
                        await model.startMeeting(
                            title: meetingTitle,
                            captureSystemAudio: capture,
                            plannedAttendeePersonIDs: attendees,
                            contextTerms: terms,
                            attendeeEmails: emails,
                            calendarEvent: event
                        )
                    }
                }.buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 460)
        .task {
            guard !calendarChecked else { return }
            calendarChecked = true
            model.pendingTemplateID = model.suggestedTemplateID(for: title)
            guard let context = await model.calendarContext() else { return }
            if title.trimmingCharacters(in: .whitespaces).isEmpty, let eventTitle = context.eventTitle {
                title = eventTitle
            }
            let match = CalendarEventSelector.match(
                attendeeNames: context.attendeeNames,
                persons: model.persons
            )
            selectedAttendeeIDs.formUnion(match.personIDs)
            calendarNames = match.unmatchedNames
            calendarEmails = context.attendeeEmails
            calendarEvent = context.event
        }
    }
}

enum MeetingProcessingText {
    static func sidebarLabel(_ state: MeetingProcessingState?) -> String? {
        switch state {
        case .none: nil
        case .queued, .running: "Procesando…"
        case let .readyForReview(warnings):
            warnings.isEmpty ? "Lista para revisar" : "Lista para revisar · \(warnings.count) aviso\(warnings.count == 1 ? "" : "s")"
        case .interrupted: "Procesado interrumpido"
        case .cancelled: "Procesado cancelado"
        }
    }

    static func stageLabel(_ stage: MeetingProcessingStage) -> String {
        switch stage {
        case .transcribingMicrophone: "Transcribiendo el micrófono"
        case .transcribingSystemAudio: "Transcribiendo a los demás participantes"
        case .diarizingSystemAudio: "Separando hablantes"
        case .diarizingMicrophone: "Separando hablantes del micrófono"
        }
    }

    /// Phase 5: the stages running at once, e.g. «Transcribiendo micrófono
    /// y llamada» or «Transcribiendo la llamada y separando hablantes».
    static func combinedLabel(_ stages: [MeetingProcessingStage]) -> String? {
        guard let first = stages.first else { return nil }
        guard stages.count > 1 else { return stageLabel(first) }
        let transcribing = Set(stages).intersection([.transcribingMicrophone, .transcribingSystemAudio])
        let diarizing = Set(stages).intersection([.diarizingMicrophone, .diarizingSystemAudio])
        let transcription: String? = switch transcribing.count {
        case 2: "Transcribiendo micrófono y llamada"
        case 1: transcribing.contains(.transcribingMicrophone)
            ? "Transcribiendo el micrófono" : "Transcribiendo la llamada"
        default: nil
        }
        guard let transcription else {
            return "Separando hablantes del micrófono y de la llamada"
        }
        return diarizing.isEmpty ? transcription : "\(transcription) y separando hablantes"
    }
}

/// Step A status of the automatic chain, with resume/cancel and warnings.
struct MeetingProcessingBanner: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting

    /// The stages running side by side (Phase 5), else the stored stage.
    private func runningLabel(_ stage: MeetingProcessingStage) -> String {
        guard model.processingMeetingID == meeting.id,
              let combined = MeetingProcessingText.combinedLabel(model.runningProcessingStages) else {
            return MeetingProcessingText.stageLabel(stage)
        }
        return combined
    }

    var body: some View {
        switch meeting.processingState {
        case .none:
            EmptyView()
        case .queued:
            row(icon: "hourglass", text: "En cola para el procesado automático", tint: .secondary, cancellable: true)
        case let .running(stage):
            HStack {
                ProgressView().controlSize(.small)
                Text("\(runningLabel(stage))…").foregroundStyle(.secondary)
                Spacer()
                Button("Cancelar", role: .cancel) { model.cancelAutomaticProcessing() }
            }
        case let .readyForReview(warnings):
            VStack(alignment: .leading, spacing: 4) {
                Label("Lista para revisar", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .fontWeight(.semibold)
                ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                    Label(warning.message, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        case let .interrupted(stage), let .cancelled(stage):
            HStack {
                Label(
                    stage.map { "Procesado detenido mientras estaba \(MeetingProcessingText.stageLabel($0).lowercased())" }
                        ?? "Procesado detenido",
                    systemImage: "pause.circle"
                )
                .foregroundStyle(.orange)
                Spacer()
                Button("Reanudar") { model.startAutomaticProcessing(meetingID: meeting.id) }
                    .disabled(
                        !AppModel.isEligibleForAutomaticProcessing(meeting)
                            || model.processingMeetingID != nil
                            || model.transcriptionActivity != nil
                            || model.diarizationActivity != nil
                    )
            }
        }
    }

    private func row(icon: String, text: String, tint: Color, cancellable: Bool) -> some View {
        HStack {
            Label(text, systemImage: icon).foregroundStyle(tint)
            Spacer()
        }
    }
}

/// Manual work on this meeting (transcription, speaker detection, deletion,
/// evidence repair), shown at the top of the page with its cancel button so
/// it is visible without opening «Detalles técnicos». Automatic processing
/// has its own banner (`MeetingProcessingBanner`).
struct MeetingActivityBanner: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting

    var body: some View {
        switch model.activeWork(for: meeting.id) {
        case .none, .recording, .automaticProcessing:
            EmptyView()
        case let .transcribing(activity):
            row(
                fraction: activity?.progress.fractionCompleted,
                text: activity.map(transcriptionStatus) ?? "Transcribiendo…",
                cancel: { model.cancelTranscription() }
            )
        case let .diarizing(activity):
            row(
                fraction: activity?.progress.fractionCompleted,
                text: activity.map { diarizationStatus($0.progress) } ?? "Separando voces…",
                cancel: { model.cancelDiarization() }
            )
        case .deleting:
            row(fraction: nil, text: "Borrando la reunión…", cancel: nil)
        case .evidenceMaintenance:
            row(fraction: nil, text: "Revisando el audio guardado…", cancel: nil)
        case .summarizing:
            row(
                fraction: nil,
                text: "Generando el resumen en este Mac…",
                cancel: model.summaryTaskMeetingID == meeting.id ? { model.cancelSummaryGeneration() } : nil
            )        case let .computingVoiceprints(activity):
            row(
                fraction: activity.fractionCompleted,
                text: "Calculando huellas de voz en este Mac (\(activity.completedRecordings)/\(activity.totalRecordings))…",
                cancel: { model.cancelComputingVoiceprints() }
            )
        }
    }

    private func row(fraction: Double?, text: String, cancel: (() -> Void)?) -> some View {
        HStack {
            if let fraction {
                ProgressView(value: fraction).frame(width: 100)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(text).foregroundStyle(.secondary)
            Text("· No se puede dar por buena hasta que termine").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let cancel { Button("Cancelar", role: .cancel, action: cancel) }
        }
    }
}

struct RecordingView: View {
    @Environment(AppModel.self) private var model
    @State private var noteText = ""
    @State private var now = Date.now
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if model.activeSession == nil, let starting = model.startingMeeting {
                StartingMeetingView(starting: starting, now: now)
            }
            // The window's alert waits behind this sheet, so it is said here.
            if let message = model.errorMessage {
                HStack(alignment: .top) {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Entendido") { model.errorMessage = nil }
                }
            }
            if let session = model.activeSession {
                HStack {
                    Circle().fill(.red).frame(width: 10, height: 10)
                    Text("Recording").foregroundStyle(.red).fontWeight(.semibold)
                    Spacer()
                    Text(duration(now.timeIntervalSince(session.meeting.startDate))).monospacedDigit()
                }
                Text(session.meeting.title).font(.title2.bold())
                if let status = model.recordingCaptureStatus {
                    VStack(alignment: .leading, spacing: 8) {
                        captureStatusRow("Micrófono", status: status.microphone)
                        captureStatusRow("Audio del sistema", status: status.systemAudio)
                    }
                    .padding(12)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                }
                switch model.modelPreparation {
                case .none:
                    Label("Preparing local models…", systemImage: "cpu").font(.caption).foregroundStyle(.secondary)
                case .ready:
                    Label("Local models ready — processing starts as soon as you stop", systemImage: "checkmark.circle")
                        .font(.caption).foregroundStyle(.secondary)
                case .notDownloaded:
                    Label("Local models will be downloaded after you stop (never during the call)", systemImage: "arrow.down.circle")
                        .font(.caption).foregroundStyle(.secondary)
                case let .failed(message):
                    Label("Models could not be preloaded; they will load after you stop. \(message)", systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange)
                }
                TextEditor(text: $noteText)
                    .font(.body).frame(minHeight: 180).border(.quaternary)
                    .onChange(of: noteText) { _, value in model.updateNote(value) }
                HStack {
                    Button("Mark Important Moment", systemImage: "bookmark.fill") { model.markImportant() }
                    Spacer()
                    Button("Stop Meeting", systemImage: "stop.fill", role: .destructive) {
                        Task { await model.stopMeeting() }
                    }.buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(24).frame(minWidth: 580, minHeight: 390)
        .interactiveDismissDisabled()
        .onReceive(timer) { now = $0 }
    }

    @ViewBuilder
    private func captureStatusRow(_ channel: String, status: RecordingChannelStatus) -> some View {
        switch status {
        case .recording:
            Label("\(channel): Recording", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .notRequested:
            Label("\(channel): Not requested", systemImage: "minus.circle")
                .foregroundStyle(.secondary)
        case let .unavailable(message):
            VStack(alignment: .leading, spacing: 3) {
                Label("\(channel): Not recording", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fontWeight(.semibold)
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// «Iniciando…»: shown from the click until the meeting is recording, so it
/// is never unclear whether the microphone is open, and it can be cancelled.
struct StartingMeetingView: View {
    @Environment(AppModel.self) private var model
    let starting: StartingMeeting
    let now: Date
    @State private var askingAboutAudio = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(starting.phase == .cancelling ? "Cancelando…" : "Iniciando…").fontWeight(.semibold)
            }
            if !starting.title.isEmpty { Text(starting.title).font(.title2.bold()) }
            Text(Self.explanation(starting, now: now))
                .foregroundStyle(starting.microphoneSince == nil ? Color.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            HStack {
                Spacer()
                Button("Cancelar") {
                    if starting.microphoneSince == nil { cancel(.keep) } else { askingAboutAudio = true }
                }
                .disabled(!starting.canBeCancelled)
            }
        }
        .confirmationDialog(
            "¿Qué hago con lo que ya ha grabado el micrófono?",
            isPresented: $askingAboutAudio, titleVisibility: .visible
        ) {
            Button("Guardarlo como reunión") { cancel(.keep) }
            Button("Moverlo a la Papelera", role: .destructive) { cancel(.moveToTrash) }
            Button("Seguir iniciando", role: .cancel) {}
        } message: {
            Text("Mientras decides, el micrófono sigue grabando.")
        }
    }

    private func cancel(_ recorded: AppModel.CancelledStartAudio) {
        let id = starting.id
        Task { await model.cancelStartingMeeting(id: id, recorded: recorded) }
    }

    static func explanation(_ starting: StartingMeeting, now: Date) -> String {
        switch starting.phase {
        case .waitingForMicrophone:
            return "Esperando el permiso del micrófono. Todavía no se graba nada."
        case let .waitingForSystemAudio(since):
            let seconds = max(0, Int(now.timeIntervalSince(since)))
            return "El micrófono ya está grabando (\(seconds / 60):\(String(format: "%02d", seconds % 60))). "
                + "Falta el audio de la videollamada; macOS puede estar pidiendo permiso."
        case .finishing: return "Guardando la reunión…"
        case .cancelling: return "Cerrando el micrófono y el audio del sistema."
        }
    }
}

/// «Dar por buena» on the meeting page: one visible action instead of the
/// Home-only «Revisada» mark and the certification hidden in technical details.
struct MeetingApprovalBar: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting
    @State private var showsSend = false

    var body: some View {
        switch meeting.approvalState {
        case let .approved(approval):
            HStack(spacing: 10) {
                Label("Dada por buena · \(approval.approvedAt.formatted(date: .abbreviated, time: .shortened))",
                      systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                let hold = model.coreDeliveryHoldReason(for: meeting.id)
                Text(Self.statusText(approval, hold: hold, sending: CoreDeliverySettings.load().isEnabled))
                    .font(.caption)
                    .foregroundStyle(Self.needsAttention(approval, hold: hold) ? .orange : .secondary)
                if approval.recordingNotified == true {
                    Label("Avisaste de que se grababa", systemImage: "checkmark.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if Self.canSendAgain(approval) {
                    Button("Volver a enviar", systemImage: "arrow.clockwise") {
                        Task { await model.retryCoreDelivery(meetingID: meeting.id) }
                    }
                    .controlSize(.small)
                    .disabled(model.isDeletingMeeting(meeting.id))
                }
                if approval.canCancelSending {
                    Button("No enviar") { Task { await model.cancelSendingToCore(meetingID: meeting.id) } }
                        .controlSize(.small)
                        .help("Sigue dada por buena y se queda en este Mac.")
                }
                if approval.canChooseSummary {
                    Button("Enviar el resumen…", systemImage: "paperplane") { showsSend = true }
                        .controlSize(.small)
                        .disabled(model.activeWork(for: meeting.id) != nil || model.isDeletingMeeting(meeting.id))
                }
            }
            .sheet(isPresented: $showsSend) { SummaryOnlySheet(meeting: meeting, approved: true) }
        case .changedAfterApproval:
            row(
                title: "Ha cambiado desde que la diste por buena",
                detail: "Revisa los cambios y vuelve a darla por buena.",
                color: .orange
            )
        case .notApproved:
            if meeting.canBeApproved, meeting.importedSource == nil {
                row(
                    title: "Pendiente de revisar",
                    detail: "Lee el resumen y la transcripción. Corrige un fragmento con el lápiz y asigna cada voz a su persona. Cuando esté bien, dala por buena y elige si su resumen va a Company OS o se queda en este Mac.",
                    color: .orange
                )
            }
        }
    }

    static func statusText(_ approval: MeetingApproval, hold: CoreDeliveryHoldReason? = nil, sending: Bool = true) -> String {
        guard approval.coreDelivery == .pending, approval.coreRejection == nil, approval.coreChoice != .summaryOnly else {
            if !sending, hold == nil, approval.coreDelivery == .pending, approval.coreRejection == nil {
                return "Elegida para enviar su resumen, pero el envío está apagado. Después de encenderlo, pulsa «Enviar también…» en «Company OS»"
            }
            return coreDeliveryText(approval, hold: hold)
        }
        if approval.corePackage != nil {
            return "Se preparó su envío y no se guardó la respuesta: puede que Company OS ya la tenga. Compruébalo allí y, si no debe estar, retírala"
        }
        if approval.leavesDoubtInCore {
            return "Se queda en este Mac, pero puede que Company OS tenga una versión anterior. Compruébalo allí y, si no debe estar, retírala"
        }
        return approval.supersedesCorePublicationID == nil
            ? "Solo en este Mac: no se ha enviado a Company OS"
            : "Solo en este Mac. Company OS conserva la versión anterior; si no debe estar, retírala allí"
    }

    static func coreDeliveryText(_ approval: MeetingApproval, hold: CoreDeliveryHoldReason? = nil) -> String {
        switch approval.coreDelivery {
        case .sent:
            return "Enviada a Company OS. Si hay algo que revisar, lo verás en Hoy"
        case .rejected:
            return "Company OS no aceptó su contenido (\(approval.coreRejection?.code ?? "sin motivo")). Corrige la reunión y vuelve a darla por buena"
        case .reconcile:
            if approval.canSendToCoreAgain {
                return "Company OS retiró la versión que tenía de esta reunión. Puedes volver a enviarla"
            }
            return "Company OS tiene otra versión de esta reunión (\(approval.coreRejection?.code ?? "sin motivo")). Hay que conciliarla en Company OS: TwinVault todavía no puede hacerlo sola"
        case .pending:
            switch hold {
            case .pendingCleanup:
                return "Retenida: no se enviará a Company OS mientras quede por limpiar un borrado anterior de esta reunión. Revisa «Borrado incompleto» en Inicio"
            case .unreadableCleanupRecord:
                return "Retenida: no se enviará a Company OS mientras no se pueda leer el registro de limpieza de reuniones borradas. Revisa «Borrado incompleto» en Inicio"
            case .approvedBeforeSwitchOn:
                return "No se envía sola: la diste por buena antes de encender el envío. Puedes enviarla desde «Company OS»"
            case nil:
                break
            }
            if let problem = approval.coreRejection {
                return approval.canSendToCoreAgain
                    ? "Pendiente: TwinVault no pudo enviarla (\(problem.code)). Puedes volver a enviarla"
                    : "Pendiente: TwinVault no pudo enviarla (\(problem.code)). Se guarda el paquete para revisarlo"
            }
            return "Lista para Company OS: se enviará sola cuando la conexión con Core esté activa"
        }
    }

    static func needsAttention(_ approval: MeetingApproval, hold: CoreDeliveryHoldReason? = nil) -> Bool {
        (approval.coreDelivery == .pending && hold != nil && hold != .approvedBeforeSwitchOn) || approval.coreDelivery == .rejected || approval.coreDelivery == .reconcile || approval.coreRejection != nil
    }

    /// Same rule as `AppModel.retryCoreDelivery` (`MeetingApproval.canSendToCoreAgain`).
    static func canSendAgain(_ approval: MeetingApproval) -> Bool {
        approval.canSendToCoreAgain
    }

    private func row(title: String, detail: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold).foregroundStyle(color)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            // R15: the choice is made here, each time. «Completa» comes later, encrypted.
            VStack(alignment: .trailing, spacing: 6) {
                Button("Dar por buena y enviar el resumen…", systemImage: "checkmark.seal") { showsSend = true }
                    .buttonStyle(.borderedProminent)
                    .help("Te enseña exactamente qué se envía antes de enviarlo.")
                Button("Dar por buena sin enviar") {
                    Task { await model.approveMeeting(meetingID: meeting.id, coreChoice: .keepLocal) }
                }
                .help("Certifica la transcripción y se queda en este Mac. Puedes enviar el resumen más adelante.")
            }
            .disabled(!model.canApproveMeeting(meeting.id))
            .sheet(isPresented: $showsSend) { SummaryOnlySheet(meeting: meeting, approved: false) }
        }
        .padding(12)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct MeetingDetailView: View {
    private enum TranscriptDisplayMode: String, CaseIterable, Identifiable {
        case conversation = "Conversación"
        case rawChannels = "Por canal"

        var id: Self { self }
    }

    private struct SpeakerNamingTarget: Identifiable {
        let recordingID: UUID
        let identifier: String
        let currentName: String
        var id: String { "\(recordingID.uuidString)-\(identifier)" }
    }

    private struct TranscriptEditingTarget: Identifiable {
        let segment: TranscriptSegment
        let currentText: String
        var id: UUID { segment.id }
    }

    private struct SpeakerPersonLinkTarget: Identifiable {
        let recordingID: UUID
        let identifier: String
        let suggestedName: String
        var id: String { "\(recordingID.uuidString)-\(identifier)" }
    }

    @Environment(AppModel.self) private var model
    let meeting: Meeting
    @State private var transcriptDisplayMode = TranscriptDisplayMode.conversation
    /// Technical blocks (files, hashes, speakers, versions, evidence health) start collapsed.
    @State private var showsTechnicalDetails = false
    @State private var speakerNamingTarget: SpeakerNamingTarget?
    @State private var transcriptEditingTarget: TranscriptEditingTarget?
    @State private var speakerPersonLinkTarget: SpeakerPersonLinkTarget?

    private var conversationSegments: [TranscriptSegment] {
        MeetingConversationTranscript().segments(
            recordings: meeting.audioRecordings,
            segments: meeting.transcriptSegments,
            findings: meeting.crossChannelTranscriptFindings
        )
    }

    private var displayedSegments: [TranscriptSegment] {
        switch transcriptDisplayMode {
        case .conversation: conversationSegments
        case .rawChannels: meeting.transcriptSegments
        }
    }

    private var hiddenPlaybackCount: Int {
        meeting.transcriptSegments.count - conversationSegments.count
    }

    private var hasBothChannelTranscripts: Bool {
        let channelsWithTranscript = Set(meeting.audioRecordings.compactMap { recording in
            meeting.transcriptSegments.contains { $0.sourceRecordingID == recording.id }
                ? recording.channel
                : nil
        })
        return channelsWithTranscript.contains(.microphone)
            && channelsWithTranscript.contains(.systemAudio)
    }

    private var needsEvidenceBackfill: Bool {
        if meeting.audioRecordings.contains(where: { $0.assetMetadata == nil }) { return true }
        return meeting.audioRecordings.contains { recording in
            meeting.transcriptSegments.contains { $0.sourceRecordingID == recording.id }
                && meeting.latestTranscriptionVersion(for: recording.id) == nil
        }
    }

    private var transcriptionVersions: [TranscriptionVersion] {
        meeting.transcriptionVersions.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.version > rhs.version
        }
    }

    /// One line per silent review interval (`TranscriptReviewInterval.Reason.isSilent`).
    static func silentNote(_ interval: TranscriptReviewInterval, from start: String, to end: String) -> String {
        switch interval.reason {
        case .shortCatalanReplaced:
            "De \(start) a \(end): catalán breve comprobado; se sustituyó el texto rápido por el catalán."
        case .shortCatalanCheckSkipped:
            "De \(start) a \(end): posible catalán breve sin comprobar (límite de comprobaciones)."
        case .unsupportedLanguageUnverified:
            "De \(start) a \(end): posible otro idioma; se conserva el texto rápido."
        case .suspectedHallucinationRemoved:
            "De \(start) a \(end): se quitó texto probablemente inventado (sin voz o tras la llamada)."
        case .possibleMicrophoneEcho:
            "De \(start) a \(end): el micrófono pudo captar el eco de la llamada; revisa este texto."
        case .longUntranscribedInterval, .regionalLanguageVerificationFailed, .languageMismatchUnresolved:
            "De \(start) a \(end)."
        }
    }

    private func recordingLabel(_ recordingID: UUID) -> String {
        meeting.audioRecordings.first(where: { $0.id == recordingID })?.channel.displayName
            ?? "Unknown channel"
    }

    /// Channels whose speakers are separated (call audio, and the microphone
    /// when people share the room). Microphone first, as in the transcript.
    private var speakerRecordingIDs: [UUID] {
        TemporarySpeakerDisplayName.diarizedRecordings(in: meeting).map(\.id)
    }

    private var temporarySpeakerCount: Int {
        speakerRecordingIDs.reduce(0) { $0 + canonicalTemporarySpeakerIDs($1).count }
    }

    private func rawTemporarySpeakerIDs(_ recordingID: UUID) -> [String] {
        Set(meeting.diarizationTurns.compactMap { turn in
            turn.sourceRecordingID == recordingID ? turn.temporarySpeakerID : nil
        }).sorted()
    }

    private func hasSpeakerCorrections(_ recordingID: UUID) -> Bool {
        meeting.speakerClusterCorrections.contains { $0.sourceRecordingID == recordingID }
    }

    private func canonicalTemporarySpeakerIDs(_ recordingID: UUID) -> [String] {
        Set(rawTemporarySpeakerIDs(recordingID).map {
            resolvedTemporarySpeakerID($0, recordingID: recordingID)
        }).sorted()
    }

    private func resolvedTemporarySpeakerID(_ identifier: String, recordingID: UUID) -> String {
        SpeakerClusterResolver().canonicalTemporarySpeakerID(
            for: identifier,
            meetingID: meeting.id,
            sourceRecordingID: recordingID,
            corrections: meeting.speakerClusterCorrections
        )
    }

    private func speakerLabel(_ identifier: String, recordingID: UUID?) -> String {
        TemporarySpeakerDisplayName.label(for: identifier, recordingID: recordingID, in: meeting)
    }

    private func confirmedSpeakerName(_ identifier: String, recordingID: UUID) -> String? {
        meeting.speakerLabels.first {
            $0.sourceRecordingID == recordingID
                && $0.canonicalTemporarySpeakerID == identifier
                && $0.basis == .userConfirmed
        }?.displayName
    }

    private func linkedPerson(_ identifier: String, recordingID: UUID) -> Person? {
        guard let assignment = meeting.speakerPersonAssignments.first(where: {
            $0.sourceRecordingID == recordingID
                && $0.canonicalTemporarySpeakerID == identifier
                && $0.basis == .userConfirmed
        }),
        let participant = meeting.participants.first(where: {
            $0.id == assignment.meetingParticipantID
        }) else { return nil }
        return model.persons.first { $0.id == participant.personID }
    }

    private func reviewedSpeakerLabel(_ identifier: String, recordingID: UUID) -> String {
        if let person = linkedPerson(identifier, recordingID: recordingID) {
            return "\(person.displayName) · \(speakerLabel(identifier, recordingID: recordingID))"
        }
        guard let name = confirmedSpeakerName(identifier, recordingID: recordingID) else {
            return speakerLabel(identifier, recordingID: recordingID)
        }
        return "\(name) · \(speakerLabel(identifier, recordingID: recordingID))"
    }

    private func temporarySpeakerLabel(for segment: TranscriptSegment) -> String? {
        guard let identifier = TranscriptSpeakerAttribution().temporarySpeakerID(
            for: segment,
            turns: meeting.diarizationTurns,
            corrections: meeting.speakerClusterCorrections
        ) else { return nil }
        guard let recordingID = segment.sourceRecordingID else { return speakerLabel(identifier, recordingID: nil) }
        return reviewedSpeakerLabel(identifier, recordingID: recordingID)
    }

    private func transcriptCorrection(for segment: TranscriptSegment) -> TranscriptSegmentCorrection? {
        TranscriptTextResolver().correction(
            for: segment,
            corrections: meeting.transcriptCorrections
        )
    }

    private func displayedText(for segment: TranscriptSegment) -> String {
        TranscriptTextResolver().text(
            for: segment,
            corrections: meeting.transcriptCorrections
        )
    }

    private func reviewStatusText(for version: TranscriptionVersion) -> String {
        switch meeting.transcriptReviewIntegrity(for: version) {
        case .intact: "Certified"
        case .changed: "Changed after certification"
        case .notCertified where version.status == .reviewed: "Legacy review · Not certified"
        case .notCertified: transcriptionVersionStatus(version.status)
        }
    }

    private func reviewStatusColor(for version: TranscriptionVersion) -> Color {
        switch meeting.transcriptReviewIntegrity(for: version) {
        case .intact: .green
        case .changed: .orange
        case .notCertified where version.status == .reviewed: .orange
        case .notCertified: transcriptionVersionColor(version.status)
        }
    }

    private func canCertify(_ version: TranscriptionVersion) -> Bool {
        guard version.status == .completed || version.status == .reviewed else { return false }
        if case .intact = meeting.transcriptReviewIntegrity(for: version) { return false }
        return true
    }

    @ViewBuilder
    private func reviewIntegrityView(for version: TranscriptionVersion) -> some View {
        switch meeting.transcriptReviewIntegrity(for: version) {
        case let .intact(attestation):
            VStack(alignment: .leading, spacing: 3) {
                Label("Certified content intact", systemImage: "checkmark.shield.fill")
                    .foregroundStyle(.green)
                    .fontWeight(.semibold)
                Text("Reviewed \(attestation.certifiedAt.formatted(date: .abbreviated, time: .shortened)) · SHA-256 \(attestation.contentSHA256.prefix(12))… · Canonicalization v\(attestation.canonicalizationVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        case let .changed(attestation):
            VStack(alignment: .leading, spacing: 3) {
                Label("Content changed after certification", systemImage: "exclamationmark.shield.fill")
                    .foregroundStyle(.orange)
                    .fontWeight(.semibold)
                Text("Previous certification from \(attestation.certifiedAt.formatted(date: .abbreviated, time: .shortened)) remains in history. Review this exact content again to create a new certification.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .notCertified:
            Label(
                version.status == .reviewed
                    ? "Legacy review has no content certification"
                    : "This version has not been certified",
                systemImage: "shield.slash"
            )
            .font(.caption)
            .foregroundStyle(version.status == .reviewed ? .orange : .secondary)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(meeting.title).font(.largeTitle.bold())
                MeetingProcessingBanner(meeting: meeting)
                MeetingActivityBanner(meeting: meeting)
                MeetingApprovalBar(meeting: meeting)
                CalendarEventSuggestionBanner(meeting: meeting)
                if let progress = model.savedScriptProgress(for: meeting.id) {
                    ScriptProgressSummary(progress: progress)
                }
                VoiceNamingView(meeting: meeting)
                MeetingSummarySection(meeting: meeting)
                LabeledContent("Inicio", value: meeting.startDate.formatted(date: .long, time: .shortened))
                LabeledContent("Duración", value: duration(meeting.duration))
                LabeledContent(
                    "Idiomas de transcripción",
                    value: meeting.transcriptionLocaleIdentifiers.map(languageLabel).joined(separator: " · ")
                )
                if meeting.requestedSystemAudioCapture,
                   !meeting.audioRecordings.contains(where: { $0.channel == .systemAudio }) {
                    Label(
                        "System audio was requested but no system-audio recording was saved.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(.orange)
                }
                ForEach(meeting.audioCaptureIssues) { issue in
                    VStack(alignment: .leading, spacing: 3) {
                        Label(
                            "\(issue.channel.displayName) capture warning",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .fontWeight(.semibold)
                        Text(issue.message).font(.caption)
                    }
                    .foregroundStyle(.orange)
                }
                if meeting.audioRecordings.isEmpty {
                    Text("Not available").foregroundStyle(.secondary)
                } else if model.transcribingMeetingID == meeting.id {
                    HStack {
                        if let activity = model.transcriptionActivity {
                            ProgressView().controlSize(.small)
                            Text("Transcribiendo · \(transcriptionStatus(activity))")
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView().controlSize(.small)
                            Text("Analizando los canales…")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Cancelar", role: .cancel) { model.cancelTranscription() }
                    }
                } else {
                    Menu {
                        ForEach(model.transcriptionProfiles) { profile in
                            Button {
                                model.startMeetingTranscription(
                                    meetingID: meeting.id,
                                    profileID: profile.id
                                )
                            } label: {
                                Label(
                                    profile.isRecommended
                                        ? "\(profile.displayName) — recomendado"
                                        : profile.displayName,
                                    systemImage: profile.isRecommended ? "checkmark.seal" : "waveform"
                                )
                            }
                        }
                    } label: {
                        Label("Transcribir reunión", systemImage: "waveform.badge.magnifyingglass")
                    }
                    .disabled(model.diarizationActivity != nil)
                    .help("Detect speech, transcribe every useful channel locally, align both timelines, and flag probable speaker playback captured by the microphone.")
                    if hasBothChannelTranscripts {
                        Button("Refresh Channel Analysis", systemImage: "arrow.triangle.2.circlepath") {
                            model.startChannelAnalysis(meetingID: meeting.id)
                        }
                        .help("Recalculate alignment and playback leakage without transcribing the audio again.")
                    }
                }
                DisclosureGroup(isExpanded: $showsTechnicalDetails) {
                    VStack(alignment: .leading, spacing: 20) {
                        HStack {
                            Text("Audio Channels").font(.title2.bold())
                            Spacer()
                            if needsEvidenceBackfill {
                                if model.evidenceBackfillMeetingID == meeting.id {
                                    ProgressView().controlSize(.small)
                                    Text("Completing local evidence…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Button("Complete Local Evidence", systemImage: "externaldrive.badge.checkmark") {
                                        Task { await model.completeLocalEvidence(meetingID: meeting.id) }
                                    }
                                    .help("Recover missing local metadata and preserve legacy transcripts as version 1. No file leaves this Mac.")
                                }
                            }
                        }
                        if let alignment = meeting.channelAlignmentEstimate, alignment.isReliable {
                            LabeledContent(
                                "Channel alignment",
                                value: "Microphone delay \(duration(alignment.microphoneDelayAtStart)) · \(Int((alignment.confidence * 100).rounded()))% confidence"
                            )
                        }
                        ForEach(meeting.audioRecordings) { recording in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(recording.channel.displayName).fontWeight(.medium)
                                    Text(recording.relativePath).font(.caption).foregroundStyle(.secondary)
                                    if let offset = recording.meetingTimelineOffset {
                                        Text("Timeline +\(duration(offset))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let metadata = recording.assetMetadata {
                                        Text("\(duration(metadata.duration)) · \(fileSize(metadata.byteSize)) · SHA-256 \(metadata.sha256.prefix(12))…")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    } else {
                                        Label("Recovery metadata not yet available", systemImage: "exclamationmark.circle")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                Spacer()
                                Button(
                                    model.playingRecordingID == recording.id ? "Stop" : "Play",
                                    systemImage: model.playingRecordingID == recording.id ? "stop.fill" : "play.fill"
                                ) {
                                    Task { await model.togglePlayback(recording) }
                                }
                                if let activity = model.transcriptionActivity,
                                   activity.recordingID == recording.id {
                                    if let fraction = activity.progress.fractionCompleted {
                                        ProgressView(value: fraction)
                                            .frame(width: 80)
                                    } else {
                                        ProgressView().controlSize(.small)
                                    }
                                    Text(transcriptionStatus(activity))
                                        .foregroundStyle(.secondary)
                                    Button("Cancelar", role: .cancel) {
                                        model.cancelTranscription()
                                    }
                                } else {
                                    Menu {
                                        ForEach(model.transcriptionProfiles) { profile in
                                            Button {
                                                model.startTranscription(
                                                    meetingID: meeting.id,
                                                    recordingID: recording.id,
                                                    profileID: profile.id
                                                )
                                            } label: {
                                                Label(
                                                    profile.isRecommended
                                                        ? "\(profile.displayName) — recomendado"
                                                        : profile.displayName,
                                                    systemImage: profile.isRecommended ? "checkmark.seal" : "waveform"
                                                )
                                            }
                                            .help(profile.detail)
                                        }
                                    } label: {
                                        Label(
                                            meeting.transcriptSegments.contains { $0.sourceRecordingID == recording.id }
                                                ? "Transcribe Again" : "Transcribe",
                                            systemImage: "text.bubble"
                                        )
                                    }
                                    .disabled(
                                        model.transcriptionActivity != nil
                                            || model.transcribingMeetingID != nil
                                            || model.diarizationActivity != nil
                                    )
                                    .help("Choose a local transcription profile. The recommended profile supports mixed Spanish, Catalan, and English.")
                                }
                            }
                        }
                        if model.canDiarizeLocally,
                           !AppModel.diarizableRecordings(in: meeting).isEmpty || !meeting.diarizationTurns.isEmpty {
                            Divider()
                            Text("Temporary Speakers").font(.title2.bold())
                            if let activity = model.diarizationActivity,
                               activity.meetingID == meeting.id {
                                HStack {
                                    if let fraction = activity.progress.fractionCompleted {
                                        ProgressView(value: fraction).frame(width: 100)
                                    } else {
                                        ProgressView().controlSize(.small)
                                    }
                                    Text(diarizationStatus(activity.progress))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Cancelar", role: .cancel) { model.cancelDiarization() }
                                }
                            } else {
                                HStack {
                                    Button(
                                        meeting.diarizationTurns.isEmpty
                                            ? "Detect Speakers" : "Detect Speakers Again",
                                        systemImage: "person.2.wave.2"
                                    ) {
                                        model.startDiarization(meetingID: meeting.id)
                                    }
                                    .disabled(
                                        model.transcriptionActivity != nil
                                            || model.transcribingMeetingID != nil
                                    )
                                    if temporarySpeakerCount > 0 {
                                        Text("\(temporarySpeakerCount) reviewed speaker\(temporarySpeakerCount == 1 ? "" : "s")")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                ForEach(speakerRecordingIDs, id: \.self) { recordingID in
                                    if speakerRecordingIDs.count > 1 {
                                        Text(recordingLabel(recordingID))
                                            .font(.headline)
                                            .padding(.top, 4)
                                    }
                                    if meeting.audioRecordings.first(where: { $0.id == recordingID })?.channel == .microphone {
                                        HStack {
                                            Menu("En la sala éramos…") {
                                                ForEach(Array(DiarizationRequest.supportedSpeakerCounts), id: \.self) { count in
                                                    Button(count == 1 ? "1 persona" : "\(count) personas") {
                                                        model.startDiarization(
                                                            meetingID: meeting.id,
                                                            recordingID: recordingID,
                                                            speakerCount: count
                                                        )
                                                    }
                                                }
                                            }
                                            .fixedSize()
                                            .disabled(
                                                model.transcriptionActivity != nil
                                                    || model.transcribingMeetingID != nil
                                            )
                                            Text("Vuelve a separar el micrófono con ese número de personas. Se pierden los nombres y vínculos de este canal.")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    ForEach(canonicalTemporarySpeakerIDs(recordingID), id: \.self) { identifier in
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(reviewedSpeakerLabel(identifier, recordingID: recordingID))
                                                    .fontWeight(.medium)
                                                if confirmedSpeakerName(identifier, recordingID: recordingID) != nil {
                                                    Text("Name confirmed by user for this meeting")
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                }
                                                if linkedPerson(identifier, recordingID: recordingID) != nil {
                                                    Text("Linked to a stable Person by user confirmation")
                                                        .font(.caption)
                                                        .foregroundStyle(.green)
                                                }
                                                let voice = MeetingVoice(sourceRecordingID: recordingID, speakerID: identifier)
                                                if VoiceNaming.isNotAVoice(voice, in: meeting) {
                                                    Text("No es una voz (eco/ruido): no se pregunta ni cuenta como hablante")
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                } else if VoiceNaming.isDeferred(voice, in: meeting) {
                                                    Text("«Ahora no» en ¿Quién habla?: se puede nombrar aquí")
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            Spacer()
                                            if VoiceNaming.isNotAVoice(
                                                MeetingVoice(sourceRecordingID: recordingID, speakerID: identifier), in: meeting
                                            ) {
                                                Button("Es una voz") {
                                                    Task {
                                                        await model.clearVoiceDecisions(
                                                            meetingID: meeting.id,
                                                            voice: MeetingVoice(sourceRecordingID: recordingID, speakerID: identifier)
                                                        )
                                                    }
                                                }
                                                .help("Deshace «No es una voz»: se vuelve a preguntar quién es")
                                            } else if VoiceNaming.isDeferred(
                                                MeetingVoice(sourceRecordingID: recordingID, speakerID: identifier), in: meeting
                                            ) {
                                                Button("Volver a preguntar") {
                                                    Task {
                                                        await model.clearVoiceDecisions(
                                                            meetingID: meeting.id,
                                                            voice: MeetingVoice(sourceRecordingID: recordingID, speakerID: identifier)
                                                        )
                                                    }
                                                }
                                            }
                                            Button(
                                                linkedPerson(identifier, recordingID: recordingID) == nil
                                                    ? "Link Person" : "Change Person"
                                            ) {
                                                speakerPersonLinkTarget = SpeakerPersonLinkTarget(
                                                    recordingID: recordingID,
                                                    identifier: identifier,
                                                    suggestedName: confirmedSpeakerName(
                                                        identifier,
                                                        recordingID: recordingID
                                                    ) ?? ""
                                                )
                                            }
                                            if linkedPerson(identifier, recordingID: recordingID) != nil {
                                                Button("Unlink Person", role: .destructive) {
                                                    Task {
                                                        await model.unlinkSpeakerFromPerson(
                                                            meetingID: meeting.id,
                                                            sourceRecordingID: recordingID,
                                                            temporarySpeakerID: identifier
                                                        )
                                                    }
                                                }
                                            }
                                            Button(
                                                confirmedSpeakerName(identifier, recordingID: recordingID) == nil
                                                    ? "Add Name" : "Edit Name"
                                            ) {
                                                speakerNamingTarget = SpeakerNamingTarget(
                                                    recordingID: recordingID,
                                                    identifier: identifier,
                                                    currentName: confirmedSpeakerName(
                                                        identifier,
                                                        recordingID: recordingID
                                                    ) ?? ""
                                                )
                                            }
                                            if confirmedSpeakerName(identifier, recordingID: recordingID) != nil {
                                                Button("Remove Name", role: .destructive) {
                                                    Task {
                                                        await model.removeTemporarySpeakerName(
                                                            meetingID: meeting.id,
                                                            sourceRecordingID: recordingID,
                                                            temporarySpeakerID: identifier
                                                        )
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    if rawTemporarySpeakerIDs(recordingID).count > 1 {
                                        Text("Cluster corrections")
                                            .font(.headline)
                                            .padding(.top, 4)
                                    }
                                    ForEach(rawTemporarySpeakerIDs(recordingID), id: \.self) { identifier in
                                        let resolved = resolvedTemporarySpeakerID(
                                            identifier,
                                            recordingID: recordingID
                                        )
                                        HStack {
                                            Text(speakerLabel(identifier, recordingID: recordingID))
                                            if resolved != identifier {
                                                Label(
                                                    "Same as \(speakerLabel(resolved, recordingID: recordingID))",
                                                    systemImage: "person.2.fill"
                                                )
                                                .font(.caption)
                                                .foregroundStyle(.green)
                                            }
                                            Spacer()
                                            Menu("Merge with…") {
                                                ForEach(
                                                    rawTemporarySpeakerIDs(recordingID).filter { $0 != identifier },
                                                    id: \.self
                                                ) { target in
                                                    Button("Same as \(speakerLabel(target, recordingID: recordingID))") {
                                                        Task {
                                                            await model.mergeTemporarySpeaker(
                                                                meetingID: meeting.id,
                                                                sourceRecordingID: recordingID,
                                                                sourceTemporarySpeakerID: identifier,
                                                                into: target
                                                            )
                                                        }
                                                    }
                                                }
                                            }
                                            .disabled(rawTemporarySpeakerIDs(recordingID).count < 2)
                                        }
                                    }
                                    if hasSpeakerCorrections(recordingID) {
                                        Button("Reset Speaker Corrections", role: .destructive) {
                                            Task {
                                                await model.resetSpeakerCorrections(
                                                    meetingID: meeting.id,
                                                    sourceRecordingID: recordingID
                                                )
                                            }
                                        }
                                    }
                                }
                                Text("Runs locally on the call audio and, when people share the room, on the microphone. Labels are valid only inside this meeting and are not person identities. The first run downloads the local model.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if !meeting.diarizationTurns.isEmpty {
                                    Text("Names and merges are explicit user-confirmed labels for this meeting. Original model turns are preserved, and no biometric identity is created.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Divider()
                        Text("Transcription History").font(.title2.bold())
                        if transcriptionVersions.isEmpty {
                            Text(
                                meeting.transcriptSegments.isEmpty
                                    ? "No transcription versions"
                                    : "Legacy transcript. Complete local evidence to preserve it as version 1."
                            )
                            .foregroundStyle(.secondary)
                        } else {
                            ForEach(transcriptionVersions) { version in
                                DisclosureGroup {
                                    VStack(alignment: .leading, spacing: 8) {
                                        LabeledContent("Created", value: version.createdAt.formatted(date: .abbreviated, time: .shortened))
                                        LabeledContent("Segments", value: "\(version.segments.count)")
                                        if !version.engines.isEmpty {
                                            LabeledContent(
                                                "Engines",
                                                value: version.engines.map(\.providerIdentifier).joined(separator: " · ")
                                            )
                                        }
                                        if let failure = version.failureDescription {
                                            Text(failure).font(.caption).foregroundStyle(.orange)
                                        }
                                        reviewIntegrityView(for: version)
                                        ForEach(version.segments.sorted(by: TranscriptSegment.stableOrder)) { segment in
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text("\(duration(segment.startTime))–\(duration(segment.endTime)) · Segment \((segment.sequenceNumber ?? 0) + 1)")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                Text(segment.text).textSelection(.enabled)
                                                if let correction = transcriptCorrection(for: segment) {
                                                    Label("User correction: \(correction.correctedText)", systemImage: "checkmark.seal.fill")
                                                        .font(.caption)
                                                        .foregroundStyle(.green)
                                                        .textSelection(.enabled)
                                                }
                                            }
                                            .padding(.vertical, 2)
                                        }
                                        if canCertify(version) {
                                            Button("Certificar este contenido", systemImage: "checkmark.shield") {
                                                Task {
                                                    await model.certifyTranscriptionReview(
                                                        meetingID: meeting.id,
                                                        versionID: version.id
                                                    )
                                                }
                                            }
                                        }
                                    }
                                    .padding(.top, 8)
                                } label: {
                                    HStack {
                                        Text("Version \(version.version) · \(recordingLabel(version.sourceRecordingID))")
                                            .fontWeight(.semibold)
                                        Text(reviewStatusText(for: version))
                                            .font(.caption)
                                            .foregroundStyle(reviewStatusColor(for: version))
                                        Spacer()
                                        Text(version.profileIdentifier ?? "Legacy")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        Divider()
                        HStack {
                            Text("Evidence Health").font(.title2.bold())
                            Spacer()
                            if model.evidenceRepairMeetingID == meeting.id {
                                ProgressView().controlSize(.small)
                                Text("Repairing safe metadata issues…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if model.evidenceAuditMeetingID == meeting.id {
                                ProgressView().controlSize(.small)
                                Text("Checking local evidence…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                if let report = model.evidenceHealthReports[meeting.id],
                                   report.safelyRepairableCount > 0 {
                                    Button("Repair Safe Issues", systemImage: "wrench.and.screwdriver") {
                                        Task { await model.repairSafeEvidenceIssues(meetingID: meeting.id) }
                                    }
                                    .help("Rebuild only missing audio metadata, record the repair, and run the health check again. Audio and transcripts are not changed.")
                                }
                                Button("Run Health Check", systemImage: "checkmark.shield") {
                                    Task { await model.runEvidenceHealthCheck(meetingID: meeting.id) }
                                }
                                .help("Read-only offline check of audio integrity, timestamps, versions, and corrections.")
                            }
                        }
                        if let report = model.evidenceHealthReports[meeting.id] {
                            VStack(alignment: .leading, spacing: 8) {
                                if report.isHealthy {
                                    Label("No evidence integrity issues found", systemImage: "checkmark.shield.fill")
                                        .foregroundStyle(.green)
                                        .fontWeight(.semibold)
                                } else {
                                    Label(
                                        "\(report.errorCount) error\(report.errorCount == 1 ? "" : "s") · \(report.warningCount) warning\(report.warningCount == 1 ? "" : "s")",
                                        systemImage: report.errorCount > 0
                                            ? "exclamationmark.shield.fill"
                                            : "exclamationmark.triangle.fill"
                                    )
                                    .foregroundStyle(report.errorCount > 0 ? Color.red : Color.orange)
                                    .fontWeight(.semibold)
                                    ForEach(report.findings) { finding in
                                        HStack(alignment: .top, spacing: 8) {
                                            Image(systemName: finding.severity == .error
                                                ? "xmark.octagon.fill"
                                                : "exclamationmark.triangle.fill")
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(finding.message)
                                                Text(finding.code.rawValue)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .foregroundStyle(finding.severity == .error ? Color.red : Color.orange)
                                    }
                                }
                                Text("Checked \(report.checkedAt.formatted(date: .abbreviated, time: .standard)) · Read-only · Offline")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text("Not checked yet. The diagnostic never changes or deletes evidence.")
                                .foregroundStyle(.secondary)
                        }
                        if !meeting.evidenceRepairRecords.isEmpty {
                            DisclosureGroup("Repair History (\(meeting.evidenceRepairRecords.count))") {
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(meeting.evidenceRepairRecords.sorted(by: { $0.performedAt > $1.performedAt })) { repair in
                                        VStack(alignment: .leading, spacing: 2) {
                                            Label("Audio metadata rebuilt", systemImage: "checkmark.seal")
                                                .fontWeight(.semibold)
                                            Text("\(recordingLabel(repair.recordingID)) · \(repair.performedAt.formatted(date: .abbreviated, time: .standard))")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                            Text("SHA-256 \(repair.resultingMetadata.sha256)")
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .textSelection(.enabled)
                                        }
                                    }
                                }
                                .padding(.top, 6)
                            }
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Detalles técnicos").font(.headline)
                        Text("Canales de audio y archivos, hablantes temporales, versiones de la transcripción y salud de la evidencia.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text("Transcripción").font(.title2.bold())
                if meeting.transcriptSegments.isEmpty {
                    Text("Sin transcribir").foregroundStyle(.secondary)
                } else {
                    Picker("Vista", selection: $transcriptDisplayMode) {
                        ForEach(TranscriptDisplayMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    if transcriptDisplayMode == .conversation, hiddenPlaybackCount > 0 {
                        Label(
                            "\(hiddenPlaybackCount) duplicado\(hiddenPlaybackCount == 1 ? "" : "s") del altavoz captado\(hiddenPlaybackCount == 1 ? "" : "s") por el micrófono oculto\(hiddenPlaybackCount == 1 ? "" : "s"). El audio original de cada canal se conserva.",
                            systemImage: "checkmark.shield"
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                    if meeting.transcriptReviewIntervals.contains(where: { !$0.reason.isSilent }) {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Review transcript", systemImage: "exclamationmark.triangle.fill")
                                .fontWeight(.semibold)
                            ForEach(meeting.transcriptReviewIntervals.filter { !$0.reason.isSilent }) { interval in
                                switch interval.reason {
                                case .longUntranscribedInterval:
                                    Text("No transcript from \(duration(interval.startTime)) to \(duration(interval.endTime)); this may be silence or missed speech.")
                                        .font(.caption)
                                case .regionalLanguageVerificationFailed:
                                    Text("Catalan was detected from \(duration(interval.startTime)) to \(duration(interval.endTime)), but the Catalan verification pass returned no replacement. The fast transcript was retained.")
                                        .font(.caption)
                                case .languageMismatchUnresolved:
                                    Text("De \(duration(interval.startTime)) a \(duration(interval.endTime)) la transcripción salió en inglés aunque se hablaba español o catalán, y la segunda pasada no dio un texto mejor. Se conserva el original: revísalo.")
                                        .font(.caption)
                                default:
                                    EmptyView()
                                }
                            }
                        }
                        .foregroundStyle(.orange)
                    }
                    let silentNotes = meeting.transcriptReviewIntervals.filter { $0.reason.isSilent }
                    if !silentNotes.isEmpty {
                        DisclosureGroup("Notas de la transcripción (\(silentNotes.count))") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(silentNotes) { interval in
                                    Text(Self.silentNote(interval, from: duration(interval.startTime), to: duration(interval.endTime)))
                                        .font(.caption)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if transcriptDisplayMode == .rawChannels,
                       !meeting.crossChannelTranscriptFindings.isEmpty {
                        Label(
                            "Possible speaker playback was also captured by the microphone. It remains unassigned and will not be treated as your voice.",
                            systemImage: "speaker.wave.2.trianglebadge.exclamationmark"
                        )
                        .font(.callout)
                        .foregroundStyle(.orange)
                    }
                    ForEach(displayedSegments) { segment in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text("\(duration(segment.startTime))–\(duration(segment.endTime))")
                                    .monospacedDigit()
                                if let recordingID = segment.sourceRecordingID,
                                   let channel = meeting.audioRecordings.first(where: { $0.id == recordingID })?.channel {
                                    Text(channel.displayName)
                                }
                                if let localeIdentifier = segment.localeIdentifier {
                                    Text(languageLabel(localeIdentifier)).fontWeight(.semibold)
                                }
                                if let speaker = temporarySpeakerLabel(for: segment) {
                                    Text(speaker)
                                        .fontWeight(.semibold)
                                        .foregroundStyle(.blue)
                                }
                                if meeting.crossChannelTranscriptFindings.contains(where: {
                                    $0.microphoneSegmentID == segment.id
                                }) {
                                    Text("Possible playback leakage")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(.orange)
                                }
                                if transcriptCorrection(for: segment) != nil {
                                    Label("User confirmed", systemImage: "checkmark.seal.fill")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(.green)
                                }
                                Spacer()
                                Button("Play from timestamp", systemImage: "play.circle") {
                                    Task {
                                        await model.playTranscriptSegment(
                                            meetingID: meeting.id,
                                            segmentID: segment.id
                                        )
                                    }
                                }
                                .labelStyle(.iconOnly)
                                .help("Escuchar el audio desde \(duration(segment.startTime))")
                                Button("Corregir fragmento", systemImage: "pencil") {
                                    transcriptEditingTarget = TranscriptEditingTarget(
                                        segment: segment,
                                        currentText: displayedText(for: segment)
                                    )
                                }
                                .labelStyle(.iconOnly)
                                .disabled(model.isSegmentEditingBlocked(
                                    meetingID: meeting.id, recordingID: segment.sourceRecordingID
                                ))
                                .help(model.isSegmentEditingBlocked(meetingID: meeting.id, recordingID: segment.sourceRecordingID)
                                      ? "Este canal se está transcribiendo de nuevo"
                                      : "Revisar o corregir este fragmento")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            // The engine id is technical: shown on hover instead of on every row.
                            Text(displayedText(for: segment))
                                .textSelection(.enabled)
                                .help(segment.providerIdentifier.map { "Transcrito con \($0)" } ?? "")
                            if let correction = transcriptCorrection(for: segment) {
                                Text("Texto original: \(correction.originalText)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                Button("Deshacer corrección", role: .destructive) {
                                    Task {
                                        await model.resetTranscriptCorrection(
                                            meetingID: meeting.id,
                                            segmentID: segment.id
                                        )
                                    }
                                }
                                .font(.caption)
                                .disabled(model.isSegmentEditingBlocked(
                                    meetingID: meeting.id, recordingID: segment.sourceRecordingID
                                ))
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                Divider()
                Text("Notas").font(.title2.bold())
                Text(meeting.notes.first?.text.isEmpty == false ? meeting.notes.first!.text : "Sin notas")
                    .textSelection(.enabled)
                Divider()
                Text("Momentos importantes").font(.title2.bold())
                if meeting.importantMoments.isEmpty { Text("Sin momentos importantes").foregroundStyle(.secondary) }
                ForEach(meeting.importantMoments) { moment in
                    Label(duration(moment.elapsedTime), systemImage: "bookmark.fill")
                }
            }.padding(28).frame(maxWidth: 760, alignment: .leading)
        }
        .navigationTitle(meeting.title)
        .sheet(item: $speakerNamingTarget) { target in
            SpeakerNameEditor(
                speakerLabel: speakerLabel(target.identifier, recordingID: target.recordingID),
                initialName: target.currentName
            ) { name in
                Task {
                    await model.assignTemporarySpeakerName(
                        meetingID: meeting.id,
                        sourceRecordingID: target.recordingID,
                        temporarySpeakerID: target.identifier,
                        displayName: name
                    )
                }
            }
        }
        .sheet(item: $transcriptEditingTarget) { target in
            TranscriptCorrectionEditor(
                segment: target.segment,
                initialText: target.currentText
            ) { correctedText in
                Task {
                    await model.correctTranscriptSegment(
                        meetingID: meeting.id,
                        segmentID: target.segment.id,
                        correctedText: correctedText
                    )
                }
            }
        }
        .sheet(item: $speakerPersonLinkTarget) { target in
            SpeakerPersonLinkEditor(
                speakerLabel: speakerLabel(target.identifier, recordingID: target.recordingID),
                persons: model.persons,
                suggestedName: target.suggestedName,
                onSelect: { personID in
                    Task {
                        await model.linkSpeakerToPerson(
                            meetingID: meeting.id,
                            sourceRecordingID: target.recordingID,
                            temporarySpeakerID: target.identifier,
                            personID: personID
                        )
                    }
                },
                onCreate: { displayName in
                    Task {
                        await model.createAndLinkPerson(
                            meetingID: meeting.id,
                            sourceRecordingID: target.recordingID,
                            temporarySpeakerID: target.identifier,
                            displayName: displayName
                        )
                    }
                }
            )
        }
    }
}

private struct SpeakerNameEditor: View {
    @Environment(\.dismiss) private var dismiss
    let speakerLabel: String
    let onSave: (String) -> Void
    @State private var name: String

    init(speakerLabel: String, initialName: String, onSave: @escaping (String) -> Void) {
        self.speakerLabel = speakerLabel
        self.onSave = onSave
        _name = State(initialValue: initialName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Name \(speakerLabel)").font(.title2.bold())
            Text("This label applies only to this meeting and is confirmed by you.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("Participant name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 400)
    }

    private func save() {
        onSave(name)
        dismiss()
    }
}

private struct TranscriptCorrectionEditor: View {
    @Environment(\.dismiss) private var dismiss
    let segment: TranscriptSegment
    let onSave: (String) -> Void
    @State private var text: String

    init(
        segment: TranscriptSegment,
        initialText: String,
        onSave: @escaping (String) -> Void
    ) {
        self.segment = segment
        self.onSave = onSave
        _text = State(initialValue: initialText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Corregir fragmento").font(.title2.bold())
            Text("Audio \(duration(segment.startTime))–\(duration(segment.endTime))")
                .font(.callout)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                Text("Texto original del modelo").font(.caption).fontWeight(.semibold)
                Text(segment.text).textSelection(.enabled)
            }
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 150)
                .border(.quaternary)
            Text("Al guardar se crea una corrección tuya, reversible. El texto original del modelo no cambia.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }
                Button("Guardar corrección") {
                    onSave(text)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
    }
}

private struct SpeakerPersonLinkEditor: View {
    @Environment(\.dismiss) private var dismiss
    let speakerLabel: String
    let persons: [Person]
    let onSelect: (UUID) -> Void
    let onCreate: (String) -> Void
    @State private var newPersonName: String

    init(
        speakerLabel: String,
        persons: [Person],
        suggestedName: String,
        onSelect: @escaping (UUID) -> Void,
        onCreate: @escaping (String) -> Void
    ) {
        self.speakerLabel = speakerLabel
        self.persons = persons
        self.onSelect = onSelect
        self.onCreate = onCreate
        _newPersonName = State(initialValue: suggestedName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Link \(speakerLabel) to a Person").font(.title2.bold())
            Text("This is an explicit identity confirmation for this meeting, not biometric recognition.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if persons.isEmpty {
                Text("No people in this vault yet.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Existing people").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(persons) { person in
                            Button {
                                onSelect(person.id)
                                dismiss()
                            } label: {
                                Label(person.displayName, systemImage: "person.crop.circle")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .frame(maxHeight: 180)
            }
            Divider()
            Text("Create a new person").font(.headline)
            TextField("Name", text: $newPersonName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Create and Link") {
                    onCreate(newPersonName)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(newPersonName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 460)
    }
}

private func duration(_ interval: TimeInterval) -> String {
    let seconds = max(0, Int(interval))
    return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
}

private func fileSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func transcriptionVersionStatus(_ status: TranscriptionVersion.Status) -> String {
    switch status {
    case .processing: "Processing"
    case .completed: "Automatic"
    case .reviewed: "Reviewed by user"
    case .failed: "Failed"
    case .cancelled: "Cancelled"
    }
}

private func transcriptionVersionColor(_ status: TranscriptionVersion.Status) -> Color {
    switch status {
    case .reviewed: .green
    case .failed, .cancelled: .orange
    case .processing: .blue
    case .completed: .secondary
    }
}

private func languageLabel(_ localeIdentifier: String) -> String {
    localeIdentifier.split(whereSeparator: { $0 == "-" || $0 == "_" })
        .first.map { String($0).uppercased() } ?? localeIdentifier
}

private func transcriptionStatus(_ activity: TranscriptionActivity) -> String {
    switch activity.progress.stage {
    case .preparingModel:
        return "Preparing \(activity.profileName)…"
    case .downloadingModel:
        if let fraction = activity.progress.fractionCompleted {
            return "Downloading model \(Int(fraction * 100))%"
        }
        return "Downloading model…"
    case .loadingModel:
        return "Loading local model…"
    case .identifyingLanguage:
        return "Detecting spoken languages locally…"
    case .transcribing:
        return "Transcribing locally…"
    }
}

private func diarizationStatus(_ progress: DiarizationProgress) -> String {
    switch progress.stage {
    case .preparingModel:
        return "Preparing local speaker model…"
    case .downloadingModel:
        if let fraction = progress.fractionCompleted {
            return "Downloading speaker model \(Int(fraction * 100))%"
        }
        return "Downloading speaker model…"
    case .loadingModel:
        return "Loading local speaker model…"
    case .analyzingSpeakers:
        return "Detecting temporary speakers locally…"
    }
}

struct ImportedSourceBadge: View {
    let provider: ImportedMeetingSource.Provider

    var body: some View {
        Text(provider.displayName)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(.purple.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(.purple)
    }
}

/// Read-only view of a meeting imported from another tool. It has no audio,
/// timing or speakers, so none of the evidence tools apply to it.
struct ImportedMeetingDetailView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case summary = "Resumen", transcript = "Transcripción", notes = "Notas"
        var id: Self { self }
    }

    let meeting: Meeting
    let source: ImportedMeetingSource
    @State private var tab: Tab = .summary

    private var availableTabs: [Tab] {
        Tab.allCases.filter { tab in
            switch tab {
            case .summary: true
            case .transcript: !source.transcriptText.isEmpty
            case .notes: !source.ownNotes.isEmpty
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(longDate).font(.subheadline).foregroundStyle(.secondary)
                Text(meeting.title).font(.title.weight(.semibold))
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    ImportedSourceBadge(provider: source.provider)
                    Text("Sin audio, horas ni hablantes: el texto es tal cual lo dio \(source.provider.displayName).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if availableTabs.count > 1 {
                    Picker("Vista", selection: $tab) {
                        ForEach(availableTabs) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 360)
                    .padding(.top, 4)
                }
                Divider()
                switch tab {
                case .summary:
                    HStack(alignment: .top, spacing: 28) {
                        Group {
                            if source.summaryMarkdown.isEmpty {
                                Text("Esta reunión no tiene resumen.").foregroundStyle(.secondary)
                            } else {
                                MarkdownBlocksView(markdown: source.summaryMarkdown)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        RelatedMeetingsColumn(meeting: meeting)
                    }
                case .transcript:
                    Text(source.transcriptText)
                        .textSelection(.enabled)
                        .lineSpacing(3)
                case .notes:
                    Text(source.ownNotes).textSelection(.enabled)
                }
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 24)
            .frame(maxWidth: 1040, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(meeting.title)
        .onChange(of: meeting.id) { tab = .summary }
    }

    private var longDate: String {
        let formatter = DateFormatter()
        formatter.locale = MeetingListGrouping.spanish
        formatter.setLocalizedDateFormatFromTemplate("EEEE d MMMM yyyy HH:mm")
        let text = formatter.string(from: meeting.startDate)
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// Script checklist saved with a meeting: «Guion …: 7 de 8 · Faltó: punto 5»,
/// with each point and its note.
struct ScriptProgressSummary: View {
    let progress: MeetingScriptProgress
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(progress.items.enumerated()), id: \.element.id) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: item.done ? "checkmark.square.fill" : "square")
                            .foregroundStyle(item.done ? Color.green : Color.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(index + 1). \(item.text)")
                            if !item.note.isEmpty {
                                Text(item.note).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .padding(.top, 4)
        } label: {
            Label(progress.summaryLine, systemImage: "checklist")
                .foregroundStyle(progress.missingNumbers.isEmpty ? Color.primary : Color.orange)
        }
    }
}
