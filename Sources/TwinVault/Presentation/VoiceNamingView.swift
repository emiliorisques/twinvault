import SwiftUI

/// Phase 6: one question per voice of each channel («¿Quién es esta
/// voz?»), with a 5 s clip, a person picker and «Nueva persona». A voice
/// that sounds like someone already known shows «Probablemente: X» and only
/// needs confirming. Nothing is assigned until the owner presses a button.
///
/// «Ahora no», «No es una voz» and «Son distintas» are kept in the meeting,
/// so they are not asked again when the meeting is reopened. A voice left
/// for later can still be named from the meeting's speaker list, where
/// «No es una voz» can also be undone.
struct VoiceNamingView: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting
    @State private var newPersonVoice: MeetingVoice?
    @State private var newPersonName = ""
    /// Voices marked «No es una voz» in this session, to offer «Deshacer».
    @State private var recentlyDiscarded: [MeetingVoice] = []

    var body: some View {
        let current = model.meetings.first { $0.id == meeting.id } ?? meeting
        let items = model.voiceNamingItems(meetingID: meeting.id)
            .filter { $0.assignedPersonID == nil && !VoiceNaming.isDeferred($0.voice, in: current) }
        let splits = model.voiceSplitSuggestions(meetingID: meeting.id)
        let undoable = recentlyDiscarded.filter { VoiceNaming.isNotAVoice($0, in: current) }
        VStack(alignment: .leading, spacing: 8) {
            VoiceprintComputationPrompt(meeting: current)
            if !items.isEmpty || !splits.isEmpty || !undoable.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("¿Quién habla?").font(.headline)
                    Text("Cada voz de cada canal se nombra por separado: en la sala pueden hablar varias personas al micrófono. Las huellas de voz se quedan en este Mac y nada se asigna hasta que confirmes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(splits) { split in splitRow(split) }
                    ForEach(items) { item in row(item) }
                    ForEach(undoable) { voice in
                        HStack {
                            Image(systemName: "speaker.slash")
                            Text("\(label(voice)): no es una voz (eco/ruido)")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Deshacer") {
                                recentlyDiscarded.removeAll { $0 == voice }
                                Task { await model.clearVoiceDecisions(meetingID: meeting.id, voice: voice) }
                            }
                        }
                        .font(.caption)
                    }
                }
                .padding(12)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .task(id: meeting.diarizationTurns.count) { await model.loadVoiceData(meetingID: meeting.id) }
        .sheet(item: $newPersonVoice) { voice in
            VStack(alignment: .leading, spacing: 12) {
                Text("Nueva persona").font(.headline)
                TextField("Nombre", text: $newPersonName)
                HStack {
                    Spacer()
                    Button("Cancelar", role: .cancel) { newPersonVoice = nil }
                    Button("Guardar") {
                        let name = newPersonName
                        newPersonVoice = nil
                        newPersonName = ""
                        Task { await model.nameVoiceAsNewPerson(meetingID: meeting.id, voice: voice, displayName: name) }
                    }
                    .disabled(newPersonName.trimmingCharacters(in: .whitespaces).isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 320)
        }
    }

    private func label(_ voice: MeetingVoice) -> String {
        TemporarySpeakerDisplayName.label(for: voice.speakerID, recordingID: voice.sourceRecordingID, in: meeting)
    }

    private func name(_ personID: UUID) -> String {
        model.persons.first { $0.id == personID }?.displayName ?? "?"
    }

    @ViewBuilder
    private func row(_ item: VoiceNamingItem) -> some View {
        HStack(spacing: 8) {
            Button {
                Task { await model.playVoiceClip(meetingID: meeting.id, voice: item.voice) }
            } label: {
                Image(systemName: "play.circle")
            }
            .buttonStyle(.borderless)
            .help("Escuchar 5 segundos de esta voz")
            VStack(alignment: .leading, spacing: 2) {
                Text(label(item.voice)).fontWeight(.medium)
                if let echo = item.echoOf {
                    Text("También se oye en \(label(echo)) (eco de la llamada): se nombran juntas")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let likely = item.likelyPersonID {
                Text("Probablemente: \(name(likely))").foregroundStyle(.secondary)
                Button("Confirmar") {
                    Task { await model.nameVoice(meetingID: meeting.id, voice: item.voice, personID: likely) }
                }
            }
            Menu(item.likelyPersonID == nil ? "Elegir persona" : "Otra persona") {
                ForEach(item.candidates, id: \.personID) { candidate in
                    Button(candidateTitle(candidate)) {
                        Task { await model.nameVoice(meetingID: meeting.id, voice: item.voice, personID: candidate.personID) }
                    }
                }
                let listed = Set(item.candidates.map(\.personID))
                let others = model.persons.filter { !listed.contains($0.id) }
                if !others.isEmpty {
                    Divider()
                    ForEach(others) { person in
                        Button(person.displayName) {
                            Task { await model.nameVoice(meetingID: meeting.id, voice: item.voice, personID: person.id) }
                        }
                    }
                }
                Divider()
                Button("Nueva persona…") { newPersonVoice = item.voice }
            }
            .fixedSize()
            Button("No es una voz") {
                recentlyDiscarded.append(item.voice)
                Task { await model.markVoiceAsNotAVoice(meetingID: meeting.id, voice: item.voice) }
            }
            .help("Eco o ruido: no se vuelve a preguntar, no cuenta como hablante y no se guarda huella de voz ni persona")
            Button("Ahora no") {
                Task { await model.deferVoiceNaming(meetingID: meeting.id, voice: item.voice) }
            }
            .help("No se vuelve a preguntar en esta reunión; se puede nombrar desde la lista de hablantes")
        }
    }

    private func candidateTitle(_ candidate: VoiceCandidate) -> String {
        var title = name(candidate.personID)
        if let similarity = candidate.similarity, similarity >= VoiceIdentityPolicy.candidateThreshold {
            title += " · voz \(Int((similarity * 100).rounded())) %"
        } else if candidate.sources.contains(.plannedAttendee) || candidate.sources.contains(.calendarAttendee) {
            title += " · asistente"
        }
        return title
    }

    @ViewBuilder
    private func splitRow(_ split: VoiceSplitSuggestion) -> some View {
        let keep = MeetingVoice(sourceRecordingID: split.sourceRecordingID, speakerID: split.keep)
        let merge = MeetingVoice(sourceRecordingID: split.sourceRecordingID, speakerID: split.merge)
        HStack {
            Image(systemName: "person.2.circle")
            Text("¿Es la misma persona? \(label(keep)) y \(label(merge)) suenan muy parecidas.")
            Spacer()
            Button("Unir") {
                Task {
                    await model.mergeTemporarySpeaker(
                        meetingID: meeting.id, sourceRecordingID: split.sourceRecordingID,
                        sourceTemporarySpeakerID: split.merge, into: split.keep
                    )
                }
            }
            Button("Son distintas") {
                Task { await model.markVoicesDistinct(meetingID: meeting.id, split: split) }
            }
        }
    }
}

/// «Calcular huellas»: shown only when a diarized channel of the meeting has
/// no voice embeddings (diarized before they existed). Computes them from
/// the existing turns on this Mac, without changing voices or names, and
/// then keeps the voiceprints of the voices already named.
struct VoiceprintComputationPrompt: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting

    var body: some View {
        let missing = model.recordingsMissingVoiceEmbeddings(meetingID: meeting.id)
        if let activity = model.voiceprintComputation, activity.meetingID == meeting.id {
            HStack {
                if let fraction = activity.fractionCompleted {
                    ProgressView(value: fraction).frame(width: 100)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text("Calculando huellas de voz en este Mac (\(activity.completedRecordings)/\(activity.totalRecordings))…")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancelar", role: .cancel) { model.cancelComputingVoiceprints() }
            }
            .font(.callout)
        } else if !missing.isEmpty, model.voiceEmbeddingExtractor != nil {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "waveform.badge.plus")
                Text("Esta reunión se separó por voces antes de que existieran las huellas: sin ellas no se reconocen voces conocidas ni el eco de la llamada. Se calculan en este Mac a partir de las voces actuales, sin cambiarlas ni tocar los nombres.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Calcular huellas") { model.startComputingVoiceprints(meetingID: meeting.id) }
                    .disabled(!model.canComputeVoiceprints(meetingID: meeting.id))
            }
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
