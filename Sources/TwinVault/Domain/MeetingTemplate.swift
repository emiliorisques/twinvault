import Foundation

/// A script for one kind of meeting (PWS interview, Clubee follow-up,
/// investors…): numbered points with an indicative time.
///
/// Portable on purpose (a later Windows version must read the same files):
/// UTF-8 JSON, `\n` line breaks, no paths and nothing macOS-specific.
/// Local templates live in `<vault>/templates/<id>.json`; later Company OS may
/// drop them in `inbox/` per project.
///
/// ```json
/// {"schema": 1, "id": "cliente", "title": "Reunión con cliente",
///  "items": [{"id": "1", "text": "Objetivo de la reunión", "minutes": 2}]}
/// ```
struct MeetingTemplate: Codable, Identifiable, Equatable, Sendable {
    struct Item: Codable, Identifiable, Equatable, Sendable {
        let id: String
        var text: String
        var minutes: Int?
    }

    static let schema = 1
    static let maxItems = 30
    static let maxTextLength = 300

    var schema: Int = MeetingTemplate.schema
    let id: String
    var title: String
    var items: [Item]

    var totalMinutes: Int { items.compactMap(\.minutes).reduce(0, +) }

    /// Valid ids are short slugs, so they are safe as file names everywhere.
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 60
            && id.unicodeScalars.allSatisfy { CharacterSet.lowercaseLetters.contains($0) || CharacterSet.decimalDigits.contains($0) || $0 == "-" }
            && id.unicodeScalars.allSatisfy(\.isASCII)
    }

    var isValid: Bool {
        schema == Self.schema && Self.isValidID(id)
            && !title.trimmingCharacters(in: .whitespaces).isEmpty && title.count <= Self.maxTextLength
            && !items.isEmpty && items.count <= Self.maxItems
            && Set(items.map(\.id)).count == items.count
            && items.allSatisfy { !$0.id.isEmpty && !$0.text.isEmpty && $0.text.count <= Self.maxTextLength && ($0.minutes ?? 0) >= 0 }
    }
}

extension MeetingTemplate {
    /// Guion v2 of the PWS 2027 startup interviews (design §5).
    static let pwsInterview = MeetingTemplate(
        id: "entrevista-pws",
        title: "Entrevista PWS",
        items: [
            Item(id: "aviso", text: "Aviso de grabación y OK", minutes: 1),
            Item(id: "que", text: "Qué hacéis y para quién", minutes: 3),
            Item(id: "problema", text: "Problema real y quién lo sufre; en qué sois distintos", minutes: 5),
            Item(id: "cifras", text: "Qué tenéis hoy, con cifras: clientes, pilotos, ventas", minutes: 4),
            Item(id: "estand", text: "Qué enseñaríais en el estand, ¿se puede probar?", minutes: 5),
            Item(id: "feria", text: "Quién viene del 4 al 6 de mayo; estand si no es gratis", minutes: 5),
            Item(id: "espera", text: "Qué esperáis de la feria; ¿buscáis inversión?", minutes: 3),
            Item(id: "proceso", text: "Explicar el proceso: decisión, reserva, gratuitas", minutes: 2)
        ]
    )

    static let general = MeetingTemplate(
        id: "reunion-general",
        title: "Reunión general",
        items: [
            Item(id: "aviso", text: "Aviso de grabación y OK", minutes: 1),
            Item(id: "objetivo", text: "Objetivo de la reunión", minutes: 2),
            Item(id: "temas", text: "Temas principales", minutes: nil),
            Item(id: "decisiones", text: "Decisiones tomadas", minutes: nil),
            Item(id: "pasos", text: "Próximos pasos, responsable y fecha", minutes: 3)
        ]
    )

    static let builtIn: [MeetingTemplate] = [pwsInterview, general]
}

/// What happened with the script during one meeting: points covered and a
/// one-line note per point. Saved next to the meeting in its own portable
/// file, so older TwinVault builds re-saving the meeting cannot drop it.
struct MeetingScriptProgress: Codable, Equatable, Sendable {
    struct ItemState: Codable, Identifiable, Equatable, Sendable {
        let id: String
        let text: String
        var done: Bool = false
        /// Seconds since the recording started when it was marked done.
        var doneAtSeconds: Int?
        var note: String = ""
    }

    static let schema = 1
    static let maxNoteLength = 200

    var schema: Int = MeetingScriptProgress.schema
    let meetingID: UUID
    let templateID: String
    let templateTitle: String
    var items: [ItemState]

    init(meetingID: UUID, template: MeetingTemplate) {
        self.meetingID = meetingID
        templateID = template.id
        templateTitle = template.title
        items = template.items.map { ItemState(id: $0.id, text: $0.text) }
    }

    var doneCount: Int { items.filter(\.done).count }

    /// 1-based numbers of the points not covered, for «Faltó: punto 5».
    var missingNumbers: [Int] { items.enumerated().filter { !$0.element.done }.map { $0.offset + 1 } }

    mutating func toggle(_ index: Int, elapsed: TimeInterval) {
        guard items.indices.contains(index) else { return }
        items[index].done.toggle()
        items[index].doneAtSeconds = items[index].done ? max(0, Int(elapsed)) : nil
    }

    mutating func setNote(_ note: String, at index: Int) {
        guard items.indices.contains(index) else { return }
        let oneLine = note.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        items[index].note = String(oneLine.prefix(Self.maxNoteLength))
    }

    /// Short line for the meeting page and the local summary.
    var summaryLine: String {
        let base = "Guion «\(templateTitle)»: \(doneCount) de \(items.count) puntos tratados"
        let missing = missingNumbers
        guard !missing.isEmpty else { return base }
        let label = missing.count == 1 ? "punto" : "puntos"
        return base + " · Faltó: \(label) " + missing.map(String.init).joined(separator: ", ")
    }
}

/// Reads templates and reads/writes script progress inside the vault.
enum MeetingScriptStore {
    static let maxFileSize = 256 * 1024

    static func templatesDirectory(_ paths: VaultPaths) -> URL {
        paths.root.appending(path: "templates", directoryHint: .isDirectory)
    }

    static func progressURL(_ paths: VaultPaths, meetingID: UUID) -> URL {
        paths.root.appending(path: "scripts", directoryHint: .isDirectory)
            .appending(path: "\(meetingID.uuidString).json")
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// Built-in templates plus valid local ones. A local file with the same
    /// id as a built-in one replaces it; invalid or oversized files are skipped.
    static func templates(_ paths: VaultPaths?) -> [MeetingTemplate] {
        var byID = Dictionary(uniqueKeysWithValues: MeetingTemplate.builtIn.map { ($0.id, $0) })
        var order = MeetingTemplate.builtIn.map(\.id)
        if let paths, let files = try? FileManager.default.contentsOfDirectory(
            at: templatesDirectory(paths), includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) {
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "json" {
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, (values.fileSize ?? 0) <= maxFileSize,
                      let data = try? Data(contentsOf: file),
                      let template = try? JSONDecoder().decode(MeetingTemplate.self, from: data),
                      template.isValid
                else { continue }
                if byID[template.id] == nil { order.append(template.id) }
                byID[template.id] = template
            }
        }
        return order.compactMap { byID[$0] }
    }

    static func save(_ progress: MeetingScriptProgress, paths: VaultPaths) throws {
        let url = progressURL(paths, meetingID: progress.meetingID)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(progress).write(to: url, options: .atomic)
    }

    static func load(meetingID: UUID, paths: VaultPaths) -> MeetingScriptProgress? {
        let url = progressURL(paths, meetingID: meetingID)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) <= maxFileSize,
              let data = try? Data(contentsOf: url),
              let progress = try? JSONDecoder().decode(MeetingScriptProgress.self, from: data),
              progress.schema == MeetingScriptProgress.schema, progress.meetingID == meetingID
        else { return nil }
        return progress
    }
}
