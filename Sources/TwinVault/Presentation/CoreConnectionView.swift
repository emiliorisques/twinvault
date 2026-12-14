import SwiftUI

/// «Company OS»: connects this Mac with Core. The owner pastes the key and Cloudflare's pass
/// themselves; both go straight to the Keychain. Nothing is sent until they switch it on.
struct CoreConnectionView: View {
    @Environment(AppModel.self) private var model
    @State private var connection = CoreConnectionModel()
    @State private var asksToDisconnect = false
    @State private var asksForEarlier = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Company OS").font(.largeTitle.weight(.semibold))
                Text("Envía a Company OS el resumen de las reuniones que tú elijas, con sus temas, tareas y asistentes. El acta, la transcripción y el audio no salen de este Mac.")
                    .foregroundStyle(.secondary)
                connectionCard
                if connection.isSaved { sendingCard }
            }
            .padding(28)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onDisappear { connection.clearTypedSecrets() }
        .confirmationDialog("¿Desconectar Company OS de este Mac?", isPresented: $asksToDisconnect) {
            Button("Desconectar", role: .destructive) { connection.disconnect() }
        } message: {
            Text("Se borran la llave y el pase del Llavero y se deja de enviar. Las reuniones no se tocan. Para anular la llave del todo, ciérrala también en Company OS.")
        }
        .confirmationDialog("¿Enviar también las anteriores?", isPresented: $asksForEarlier) {
            Button("Enviar \(earlier)") {
                connection.includeEarlierApprovals()
                Task { await model.sendApprovedMeetingsToCore() }
            }
        } message: {
            Text("Son \(earlier) reuniones en las que elegiste «Solo el resumen» antes de encender el envío.")
        }
    }

    private var earlier: Int { connection.earlierApprovals(in: model.meetings.filter { $0.approval?.coreChoice == .summaryOnly }) }

    private var connectionCard: some View {
        HomeCard(title: "1 · Conexión", trailing: connection.isSaved ? "Guardada" : nil) {
            VStack(alignment: .leading, spacing: 10) {
                field("Dirección", text: $connection.form.address)
                field("Tu correo en las reuniones", text: $connection.form.ownerEmail)
                field("Número de conexión", text: $connection.form.connectionID)
                secret("Llave", saved: connection.hasKey, text: $connection.form.key)
                field("Pase de Cloudflare · identificador", text: $connection.form.passID,
                      prompt: connection.hasPass ? "Guardado; pega otro solo para cambiarlo" : "")
                secret("Pase de Cloudflare · secreto", saved: connection.hasPass, text: $connection.form.passSecret)
                HStack {
                    Button("Guardar en el Llavero") { connection.save() }
                        .buttonStyle(.borderedProminent)
                    if connection.isSaved {
                        Button("Comprobar conexión") { Task { await connection.checkConnection() } }
                            .disabled(connection.isChecking)
                        Button("Desconectar…", role: .destructive) { asksToDisconnect = true }
                    }
                    if connection.isChecking { ProgressView().controlSize(.small) }
                }
                .disabled(connection.isChecking)
                if let problem = connection.problem {
                    Text(problem).foregroundStyle(.red)
                } else if let check = connection.check {
                    Label(check.message, systemImage: check == .ok ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(check == .ok ? .green : .orange)
                }
            }
        }
    }

    private var sendingCard: some View {
        HomeCard(title: "2 · Envío", trailing: connection.isSending ? "Encendido" : "Apagado") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Enviar el resumen de las reuniones que yo elija", isOn: Binding(
                    get: { connection.isSending },
                    set: { on in
                        if on { Task { await connection.switchOn() } } else { connection.switchOff() }
                    }
                ))
                .disabled(connection.isChecking)
                Text("Al encenderlo se comprueba antes la conexión. Solo sale el resumen de las reuniones en las que elijas enviarlo.")
                    .font(.caption).foregroundStyle(.secondary)
                if earlier > 0 {
                    HStack {
                        Text("\(earlier) elegidas antes de encenderlo no se envían solas.").foregroundStyle(.secondary)
                        Button("Enviar también…") { asksForEarlier = true }.controlSize(.small)
                    }
                }
                if connection.isSending, let message = model.coreDeliveryStop?.ownerMessage {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
        }
    }

    private func field(_ title: String, text: Binding<String>, prompt: String = "") -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: text, prompt: Text(prompt)).labelsHidden()
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
        }
    }

    private func secret(_ title: String, saved: Bool, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            SecureField(title, text: text, prompt: Text(saved ? "Guardado en el Llavero; pega otro solo para cambiarlo" : ""))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
        }
    }
}
