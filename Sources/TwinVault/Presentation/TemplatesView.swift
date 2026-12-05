import SwiftUI

/// «Plantillas»: the scripts the floating panel shows during a meeting.
/// Built-in ones can be edited (saved as a local copy) and restored; new
/// ones are plain JSON files in `<vault>/templates/`.
struct TemplatesView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedID: String?
    @State private var draft: MeetingTemplate?
    @State private var isNew = false
    @State private var confirmingDelete = false

    private var savedVersion: MeetingTemplate? {
        model.availableTemplates.first { $0.id == draft?.id }
    }

    private var hasChanges: Bool { isNew || (draft != nil && draft != savedVersion) }

    var body: some View {
        HStack(spacing: 0) {
            list
                .frame(width: 230)
            Divider()
            if draft != nil {
                editor
            } else {
                ContentUnavailableView(
                    "Elige una plantilla",
                    systemImage: "checklist",
                    description: Text("Los pasos salen como casillas en el panel flotante durante la reunión.")
                )
            }
        }
        .navigationTitle("Plantillas")
        .onAppear {
            if selectedID == nil, let first = model.availableTemplates.first { select(first.id) }
        }
        .confirmationDialog("¿Borrar esta plantilla?", isPresented: $confirmingDelete) {
            Button("Borrar", role: .destructive) {
                if let id = draft?.id { model.deleteTemplate(id: id) }
                draft = nil
                selectedID = nil
            }
        } message: {
            Text("Las reuniones ya grabadas conservan sus casillas.")
        }
    }

    private func select(_ id: String?) {
        selectedID = id
        isNew = false
        draft = model.availableTemplates.first { $0.id == id }
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(selection: Binding(get: { selectedID }, set: { select($0) })) {
                ForEach(model.availableTemplates) { template in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(template.title).fontWeight(.semibold).lineLimit(1)
                        Text(detail(template)).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3)
                    .tag(template.id)
                }
            }
            .listStyle(.sidebar)
            Divider()
            Button("Nueva plantilla", systemImage: "plus") { startNew() }
                .buttonStyle(.borderless)
                .padding(10)
        }
    }

    private func detail(_ template: MeetingTemplate) -> String {
        var parts = ["\(template.items.count) pasos"]
        if template.totalMinutes > 0 { parts.append("\(template.totalMinutes) min") }
        if MeetingTemplate.isBuiltIn(template.id) {
            parts.append(MeetingScriptStore.hasLocalCopy(id: template.id, paths: model.vaultPaths) ? "de serie, editada" : "de serie")
        }
        return parts.joined(separator: " · ")
    }

    private func startNew() {
        let id = MeetingTemplate.makeID(from: "Nueva plantilla", existing: Set(model.availableTemplates.map(\.id)))
        draft = MeetingTemplate(
            id: id, title: "",
            items: [
                .init(id: MeetingTemplate.newItemID(), text: "Aviso de grabación y OK", minutes: 1),
                .init(id: MeetingTemplate.newItemID(), text: "", minutes: nil)
            ]
        )
        selectedID = nil
        isNew = true
    }

    // MARK: Editor

    @ViewBuilder
    private var editor: some View {
        if let binding = Binding($draft) {
            VStack(alignment: .leading, spacing: 12) {
                TextField("Nombre de la plantilla", text: binding.title)
                    .font(.title2.weight(.semibold))
                    .textFieldStyle(.plain)
                TextField(
                    "Se sugiere si el título de la reunión contiene… (palabras separadas por comas)",
                    text: Binding(
                        get: { (binding.wrappedValue.keywords ?? []).joined(separator: ", ") },
                        set: { value in
                            let words = value.split(separator: ",")
                                .map { $0.trimmingCharacters(in: .whitespaces) }
                                .filter { !$0.isEmpty }
                            binding.wrappedValue.keywords = words.isEmpty ? nil : words
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.callout)

                HStack {
                    Text("Pasos").font(.headline)
                    Spacer()
                    let total = binding.wrappedValue.totalMinutes
                    if total > 0 { Text("\(total) min en total").font(.caption).foregroundStyle(.secondary) }
                }
                List {
                    ForEach(Array(binding.items.enumerated()), id: \.element.id) { index, $item in
                        StepRow(number: index + 1, item: $item) {
                            draft?.items.removeAll { $0.id == item.id }
                        }
                    }
                    .onMove { source, destination in draft?.items.move(fromOffsets: source, toOffset: destination) }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(minHeight: 220)

                Button("Añadir paso", systemImage: "plus") {
                    draft?.items.append(.init(id: MeetingTemplate.newItemID(), text: "", minutes: nil))
                }
                .buttonStyle(.borderless)

                Text("Arrastra los pasos para ordenarlos. El tiempo es orientativo y se puede dejar vacío. Las teclas 1–9 del panel marcan los nueve primeros.")
                    .font(.caption).foregroundStyle(.secondary)

                footer
            }
            .padding(20)
            .frame(maxWidth: 720, alignment: .leading)
        }
    }

    private var footer: some View {
        HStack {
            if let draft, MeetingTemplate.isBuiltIn(draft.id), !isNew,
               MeetingScriptStore.hasLocalCopy(id: draft.id, paths: model.vaultPaths) {
                Button("Restaurar original") {
                    model.deleteTemplate(id: draft.id)
                    select(draft.id)
                }
                .help("Vuelve a los pasos de serie")
            } else if let draft, !MeetingTemplate.isBuiltIn(draft.id), !isNew {
                Button("Borrar plantilla", role: .destructive) { confirmingDelete = true }
            }
            Spacer()
            if let problem = draft?.problem, hasChanges {
                Text(problem).font(.caption).foregroundStyle(.orange)
            }
            Button("Descartar cambios") {
                if isNew { draft = nil; isNew = false } else { select(selectedID) }
            }
            .disabled(!hasChanges)
            Button("Guardar") { save() }
                .buttonStyle(.borderedProminent)
                .disabled(!hasChanges || draft?.problem != nil)
                .keyboardShortcut("s", modifiers: .command)
        }
    }

    private func save() {
        guard var template = draft else { return }
        template.title = template.title.trimmingCharacters(in: .whitespaces)
        template.items = template.items.map { .init(id: $0.id, text: $0.text.trimmingCharacters(in: .whitespaces), minutes: $0.minutes) }
        if isNew {
            template = MeetingTemplate(
                id: MeetingTemplate.makeID(from: template.title, existing: Set(model.availableTemplates.map(\.id))),
                title: template.title, items: template.items, keywords: template.keywords
            )
        }
        guard model.saveTemplate(template) else { return }
        select(template.id)
    }
}

/// One step: drag handle, number, text, optional minutes and delete.
private struct StepRow: View {
    let number: Int
    @Binding var item: MeetingTemplate.Item
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                .help("Arrastra para ordenar")
            Text("\(number).").monospacedDigit().foregroundStyle(.secondary).frame(width: 24, alignment: .trailing)
            TextField("Texto del paso", text: $item.text)
                .textFieldStyle(.plain)
            TextField("min", value: $item.minutes, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 52)
                .multilineTextAlignment(.trailing)
                .help("Minutos orientativos (opcional)")
            Text("′").foregroundStyle(.secondary)
            Button(action: delete) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Quitar paso")
        }
        .padding(.vertical, 2)
    }
}
