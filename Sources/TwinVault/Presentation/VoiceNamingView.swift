import SwiftUI

/// Phase 6: one question per voice of each channel («¿Quién es esta
/// voz?»), with a 5 s clip, a person picker and «Nueva persona». A voice
/// that sounds like someone already known shows «Probablemente: X» and only
/// needs confirming. Nothing is assigned until the owner presses a button.
struct VoiceNamingView: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting
    @State private var dismissed: Set<String> = []
    @State private var newPersonVoice: MeetingVoice?
    @State private var newPersonName = ""

    var body: some View {
        let items = model.voiceNamingItems(meetingID: meeting.id)
            .filter { $0.assignedPersonID == nil && !dismissed.contains($0.id) }
        let splits = model.voiceSplitSuggestions(meetingID: meeting.id)
            .filter { !dismissed.contains($0.id) }
        Group {
            if !items.isEmpty || !splits.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("¿Quién habla?").font(.headline)
                    Text("Cada voz de cada canal se nombra por separado: en la sala pueden hablar varias personas al micrófono. Las huellas de voz se quedan en este Mac y nada se asigna hasta que confirmes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(splits) { split in splitRow(split) }
                    ForEach(items) { item in row(item) }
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
            Button("Ahora no") { dismissed.insert(item.id) }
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
            Button("Son distintas") { dismissed.insert(split.id) }
        }
    }
}
