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

    static let maxKeywords = 20
    static let maxKeywordLength = 40

    var schema: Int = MeetingTemplate.schema
    let id: String
    var title: String
    var items: [Item]
    /// Words that make TwinVault suggest this template when the meeting
    /// title (usually the calendar event) contains one of them. Optional.
    var keywords: [String]? = nil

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
            && items.allSatisfy {
                !$0.id.isEmpty && $0.id.count <= 60
                    && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty && $0.text.count <= Self.maxTextLength
                    && ($0.minutes ?? 0) >= 0 && ($0.minutes ?? 0) <= 600
            }
            && (keywords ?? []).count <= Self.maxKeywords
            && (keywords ?? []).allSatisfy { !$0.isEmpty && $0.count <= Self.maxKeywordLength }
    }

    /// Why a draft cannot be saved yet, in plain words, or nil if it can.
    var problem: String? {
        if title.trimmingCharacters(in: .whitespaces).isEmpty { return "Ponle un nombre." }
        if items.isEmpty { return "Añade al menos un paso." }
        if items.contains(where: { $0.text.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Hay un paso sin texto." }
        if items.count > Self.maxItems { return "Máximo \(Self.maxItems) pasos." }
        if title.count > Self.maxTextLength || items.contains(where: { $0.text.count > Self.maxTextLength }) {
            return "Hay un texto demasiado largo (máximo \(Self.maxTextLength) caracteres)."
        }
        if items.contains(where: { ($0.minutes ?? 0) < 0 || ($0.minutes ?? 0) > 600 }) { return "Los minutos van de 0 a 600." }
        return isValid ? nil : "La plantilla no es válida."
    }

    /// File-safe id from a title: «Seguimiento Clubee» → `seguimiento-clubee`,
    /// with `-2`, `-3`… if it is taken.
    static func makeID(from title: String, existing: Set<String>) -> String {
        let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es_ES")).lowercased()
        var slug = ""
        for scalar in folded.unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) { slug.unicodeScalars.append(scalar) }
            else if !slug.hasSuffix("-") { slug += "-" }
        }
        slug = String(slug.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(50))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.isEmpty { slug = "plantilla" }
        var candidate = slug
        var counter = 2
        while existing.contains(candidate) { candidate = "\(slug)-\(counter)"; counter += 1 }
        return candidate
    }

    /// Short unique id for a new step.
    static func newItemID() -> String { "p" + UUID().uuidString.prefix(8).lowercased() }

    /// First template (in list order) with a keyword contained in `title`,
    /// ignoring case and accents. Nil when none matches.
    static func suggestion(for title: String, in templates: [MeetingTemplate]) -> MeetingTemplate? {
        func fold(_ value: String) -> String {
            value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es_ES")).lowercased()
        }
        let folded = fold(title)
        guard !folded.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return templates.first { template in
            (template.keywords ?? []).contains { keyword in
                let key = fold(keyword).trimmingCharacters(in: .whitespaces)
                return key.count >= 3 && folded.contains(key)
            }
        }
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
        ],
        keywords: ["entrevista", "pws", "startup"]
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

    static func isBuiltIn(_ id: String) -> Bool { builtIn.contains { $0.id == id } }
    static func builtIn(id: String) -> MeetingTemplate? { builtIn.first { $0.id == id } }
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
        if let paths {
            for file in templateFiles(paths) {
                guard let template = readTemplate(file), template.isValid else { continue }
                if byID[template.id] == nil { order.append(template.id) }
                byID[template.id] = template
            }
        }
        return order.compactMap { byID[$0] }
    }

    /// `.json` files in `templates/` that are regular files (not links,
    /// folders or devices) of at most `maxFileSize`, sorted by name.
    static func templateFiles(_ paths: VaultPaths) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: templatesDirectory(paths), includingPropertiesForKeys: keys
        ) else { return [] }
        return files
            .filter { file in
                guard file.pathExtension == "json",
                      let values = try? file.resourceValues(forKeys: Set(keys)) else { return false }
                return values.isSymbolicLink != true && values.isRegularFile == true
                    && (values.fileSize ?? 0) <= maxFileSize
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Reads at most `maxFileSize + 1` bytes, so a file that grew after the
    /// size check is still rejected without loading it whole.
    static func readLimited(_ url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxFileSize + 1), data.count <= maxFileSize else { return nil }
        return data
    }

    private static func readTemplate(_ url: URL) -> MeetingTemplate? {
        guard let data = readLimited(url) else { return nil }
        return try? JSONDecoder().decode(MeetingTemplate.self, from: data)
    }

    enum TemplateError: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case let .invalid(reason): reason }
        }
    }

    static func templateURL(_ paths: VaultPaths, id: String) -> URL {
        templatesDirectory(paths).appending(path: "\(id).json")
    }

    /// Writes `<vault>/templates/<id>.json`. Saving a built-in template keeps
    /// its id and overrides it locally; `deleteTemplate` brings it back.
    static func saveTemplate(_ template: MeetingTemplate, paths: VaultPaths) throws {
        if let problem = template.problem { throw TemplateError.invalid(problem) }
        let directory = templatesDirectory(paths)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(template).write(to: templateURL(paths, id: template.id), options: .atomic)
    }

    /// Removes the local file(s) for `id`: a custom template disappears, a
    /// built-in one returns to its original steps.
    static func deleteTemplate(id: String, paths: VaultPaths) throws {
        guard MeetingTemplate.isValidID(id) else { return }
        for file in templateFiles(paths) where readTemplate(file)?.id == id {
            try FileManager.default.removeItem(at: file)
        }
    }

    static func hasLocalCopy(id: String, paths: VaultPaths?) -> Bool {
        guard let paths else { return false }
        return templates(paths).first { $0.id == id } != MeetingTemplate.builtIn(id: id)
    }

    static func save(_ progress: MeetingScriptProgress, paths: VaultPaths) throws {
        let url = progressURL(paths, meetingID: progress.meetingID)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(progress).write(to: url, options: .atomic)
    }

    static func load(meetingID: UUID, paths: VaultPaths) -> MeetingScriptProgress? {
        let url = progressURL(paths, meetingID: meetingID)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isSymbolicLink != true, values.isRegularFile == true, (values.fileSize ?? 0) <= maxFileSize,
              let data = readLimited(url),
              let progress = try? JSONDecoder().decode(MeetingScriptProgress.self, from: data),
              progress.schema == MeetingScriptProgress.schema, progress.meetingID == meetingID
        else { return nil }
        return progress
    }
}
