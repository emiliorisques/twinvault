import Foundation
import Carbon.HIToolbox
import XCTest
@testable import TwinVault

final class MeetingTemplateTests: XCTestCase {
    private func vault() -> (VaultPaths, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "tv-templates-\(UUID().uuidString)")
        return (VaultPaths(root: root), root)
    }

    func testBuiltInTemplatesAreValidAndPWSHasEightPoints() {
        XCTAssertTrue(MeetingTemplate.builtIn.allSatisfy(\.isValid))
        XCTAssertEqual(MeetingTemplate.pwsInterview.items.count, 8)
        XCTAssertEqual(MeetingTemplate.pwsInterview.items.first?.text, "Aviso de grabación y OK")
        XCTAssertEqual(MeetingTemplate.pwsInterview.totalMinutes, 28)
    }

    func testProgressTogglesNotesAndSummary() {
        var progress = MeetingScriptProgress(meetingID: UUID(), template: .general)
        progress.toggle(0, elapsed: 30)
        progress.toggle(1, elapsed: 95.7)
        progress.toggle(1, elapsed: 100)
        progress.toggle(3, elapsed: 600)
        progress.toggle(99, elapsed: 1)
        progress.setNote("Decidimos\npiloto en enero", at: 3)
        XCTAssertEqual(progress.items.map(\.done), [true, false, false, true, false])
        XCTAssertEqual(progress.items[0].doneAtSeconds, 30)
        XCTAssertNil(progress.items[1].doneAtSeconds)
        XCTAssertEqual(progress.items[3].note, "Decidimos piloto en enero")
        XCTAssertEqual(progress.missingNumbers, [2, 3, 5])
        XCTAssertEqual(progress.summaryLine, "Guion «Reunión general»: 2 de 5 puntos tratados · Faltó: puntos 2, 3, 5")
        progress.setNote(String(repeating: "x", count: 500), at: 0)
        XCTAssertEqual(progress.items[0].note.count, MeetingScriptProgress.maxNoteLength)
    }

    func testProgressIsSavedAsPortableJSONAndLoadedBack() throws {
        let (paths, root) = vault()
        defer { try? FileManager.default.removeItem(at: root) }
        var progress = MeetingScriptProgress(meetingID: UUID(), template: .pwsInterview)
        progress.toggle(0, elapsed: 12)
        progress.setNote("OK dado", at: 0)
        try MeetingScriptStore.save(progress, paths: paths)
        let url = MeetingScriptStore.progressURL(paths, meetingID: progress.meetingID)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("\r"))
        XCTAssertFalse(text.contains("/Users"))
        XCTAssertTrue(text.contains("\"templateID\" : \"entrevista-pws\""))
        XCTAssertEqual(MeetingScriptStore.load(meetingID: progress.meetingID, paths: paths), progress)
        XCTAssertNil(MeetingScriptStore.load(meetingID: UUID(), paths: paths))
    }

    func testLocalTemplatesAddOrReplaceAndInvalidOnesAreSkipped() throws {
        let (paths, root) = vault()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = MeetingScriptStore.templatesDirectory(paths)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let custom = MeetingTemplate(id: "inversores", title: "Inversores", items: [.init(id: "1", text: "Ronda", minutes: 5)])
        try MeetingScriptStore.encoder.encode(custom).write(to: directory.appending(path: "inversores.json"))
        var replaced = MeetingTemplate.general
        replaced.title = "Reunión general (mía)"
        try MeetingScriptStore.encoder.encode(replaced).write(to: directory.appending(path: "general.json"))
        let bad = MeetingTemplate(id: "../fuera", title: "Mal", items: [.init(id: "1", text: "x", minutes: 1)])
        try MeetingScriptStore.encoder.encode(bad).write(to: directory.appending(path: "bad.json"))
        try Data("no es json".utf8).write(to: directory.appending(path: "roto.json"))

        let templates = MeetingScriptStore.templates(paths)
        XCTAssertEqual(templates.map(\.id), ["entrevista-pws", "reunion-general", "inversores"])
        XCTAssertEqual(templates[1].title, "Reunión general (mía)")
        XCTAssertEqual(MeetingScriptStore.templates(nil).map(\.id), ["entrevista-pws", "reunion-general"])
    }

    func testTemplateIDsAreSafeFileNames() {
        XCTAssertTrue(MeetingTemplate.isValidID("seguimiento-clubee-2"))
        XCTAssertFalse(MeetingTemplate.isValidID("../x"))
        XCTAssertFalse(MeetingTemplate.isValidID("Mayúsculas"))
        XCTAssertFalse(MeetingTemplate.isValidID("ñandú"))
        XCTAssertFalse(MeetingTemplate.isValidID(""))
    }

    func testMakeIDIsAFileSafeUniqueSlug() {
        XCTAssertEqual(MeetingTemplate.makeID(from: "Seguimiento Clubee · ñandú", existing: []), "seguimiento-clubee-nandu")
        XCTAssertEqual(MeetingTemplate.makeID(from: "Inversores", existing: ["inversores", "inversores-2"]), "inversores-3")
        XCTAssertEqual(MeetingTemplate.makeID(from: "¿?", existing: []), "plantilla")
        XCTAssertTrue(MeetingTemplate.isValidID(MeetingTemplate.makeID(from: String(repeating: "Á b ", count: 40), existing: [])))
    }

    func testSuggestionMatchesKeywordsIgnoringCaseAndAccents() {
        let clubee = MeetingTemplate(id: "clubee", title: "Seguimiento Clubee", items: [.init(id: "1", text: "x")], keywords: ["clubee", "gilles"])
        let templates = MeetingTemplate.builtIn + [clubee]
        XCTAssertEqual(MeetingTemplate.suggestion(for: "Entrevista Startup Ejemplo · PWS", in: templates)?.id, "entrevista-pws")
        XCTAssertEqual(MeetingTemplate.suggestion(for: "Llamada con GILLES", in: templates)?.id, "clubee")
        XCTAssertNil(MeetingTemplate.suggestion(for: "Comité inversión", in: templates))
        XCTAssertNil(MeetingTemplate.suggestion(for: "  ", in: templates))
        let short = MeetingTemplate(id: "s", title: "S", items: [.init(id: "1", text: "x")], keywords: ["ia"])
        XCTAssertNil(MeetingTemplate.suggestion(for: "media", in: [short]), "keywords under 3 letters are ignored")
    }

    func testProblemExplainsWhyADraftCannotBeSaved() {
        var draft = MeetingTemplate(id: "n", title: "", items: [])
        XCTAssertEqual(draft.problem, "Ponle un nombre.")
        draft.title = "Nueva"
        XCTAssertEqual(draft.problem, "Añade al menos un paso.")
        draft.items = [.init(id: "a", text: " ")]
        XCTAssertEqual(draft.problem, "Hay un paso sin texto.")
        draft.items = [.init(id: "a", text: "Hola", minutes: -1)]
        XCTAssertEqual(draft.problem, "Los minutos van de 0 a 600.")
        draft.items = [.init(id: "a", text: "Hola", minutes: 5)]
        XCTAssertNil(draft.problem)
    }

    func testSaveOverrideRestoreAndDeleteTemplates() throws {
        let (paths, root) = vault()
        defer { try? FileManager.default.removeItem(at: root) }
        var edited = MeetingTemplate.pwsInterview
        edited.items.move(fromOffsets: [7], toOffset: 0)
        edited.items.append(.init(id: MeetingTemplate.newItemID(), text: "Paso nuevo", minutes: nil))
        try MeetingScriptStore.saveTemplate(edited, paths: paths)
        XCTAssertEqual(MeetingScriptStore.templates(paths).first, edited)
        XCTAssertTrue(MeetingScriptStore.hasLocalCopy(id: edited.id, paths: paths))

        try MeetingScriptStore.deleteTemplate(id: edited.id, paths: paths)
        XCTAssertEqual(MeetingScriptStore.templates(paths).first, .pwsInterview, "restored to built-in")
        XCTAssertFalse(MeetingScriptStore.hasLocalCopy(id: edited.id, paths: paths))

        let custom = MeetingTemplate(id: "cliente", title: "Cliente", items: [.init(id: "1", text: "Objetivo", minutes: 2)])
        try MeetingScriptStore.saveTemplate(custom, paths: paths)
        XCTAssertEqual(MeetingScriptStore.templates(paths).map(\.id), ["entrevista-pws", "reunion-general", "cliente"])
        let text = try String(contentsOf: MeetingScriptStore.templateURL(paths, id: "cliente"), encoding: .utf8)
        XCTAssertFalse(text.contains("keywords"), "optional keywords are omitted when empty")
        try MeetingScriptStore.deleteTemplate(id: "cliente", paths: paths)
        XCTAssertEqual(MeetingScriptStore.templates(paths).map(\.id), ["entrevista-pws", "reunion-general"])

        XCTAssertThrowsError(try MeetingScriptStore.saveTemplate(MeetingTemplate(id: "x", title: "", items: []), paths: paths))
    }

    func testTemplateWithoutKeywordsDecodes() throws {
        let json = #"{"schema": 1, "id": "a", "title": "A", "items": [{"id": "1", "text": "Uno"}]}"#
        let template = try JSONDecoder().decode(MeetingTemplate.self, from: Data(json.utf8))
        XCTAssertNil(template.keywords)
        XCTAssertNil(template.items[0].minutes)
        XCTAssertTrue(template.isValid)
    }
}

final class MeetingTemplateFileSafetyTests: XCTestCase {
    func testDeleteSkipsLinksAndOversizedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "tv-templates-\(UUID().uuidString)")
        let paths = VaultPaths(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let mine = MeetingTemplate(id: "mia", title: "Mía", items: [.init(id: "a", text: "Uno", minutes: nil)])
        try MeetingScriptStore.saveTemplate(mine, paths: paths)
        let directory = MeetingScriptStore.templatesDirectory(paths)
        // An oversized file that would decode to the same id, and a link to a
        // file outside the folder that also has that id.
        var big = try MeetingScriptStore.encoder.encode(mine)
        big.append(Data(repeating: 0x20, count: MeetingScriptStore.maxFileSize))
        try big.write(to: directory.appending(path: "grande.json"))
        let outside = root.appending(path: "fuera.json")
        try MeetingScriptStore.encoder.encode(mine).write(to: outside)
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "enlace.json"), withDestinationURL: outside)

        XCTAssertEqual(MeetingScriptStore.templateFiles(paths).map(\.lastPathComponent), ["mia.json"])
        try MeetingScriptStore.deleteTemplate(id: "mia", paths: paths)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "mia.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appending(path: "grande.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertNil(MeetingScriptStore.templates(paths).first { $0.id == "mia" })
    }

    func testEachGlobalShortcutAnswersOnlyToItself() {
        for shortcut in GlobalShortcut.allCases {
            let id = EventHotKeyID(signature: GlobalShortcut.signature, id: shortcut.rawValue)
            XCTAssertEqual(GlobalShortcut.allCases.filter { $0.matches(id) }, [shortcut])
            XCTAssertFalse(shortcut.matches(EventHotKeyID(signature: 0, id: shortcut.rawValue)))
        }
        XCTAssertEqual(Set(GlobalShortcut.allCases.map { "\($0.keyCode)-\($0.modifiers)" }).count, GlobalShortcut.allCases.count)
    }

    /// Through Carbon's real dispatch, with the three shortcuts installed at
    /// once: each press reaches its own action and no other.
    @MainActor
    func testInstalledShortcutsDoNotSwallowEachOther() throws {
        var fired: [GlobalShortcut] = []
        let keys = try GlobalShortcut.allCases.map { shortcut in
            try XCTUnwrap(GlobalHotKey(shortcut) { fired.append(shortcut) })
        }
        for shortcut in GlobalShortcut.allCases {
            var event: EventRef?
            XCTAssertEqual(CreateEvent(
                nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, EventAttributes(kEventAttributeNone), &event
            ), noErr)
            var id = EventHotKeyID(signature: GlobalShortcut.signature, id: shortcut.rawValue)
            SetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                MemoryLayout<EventHotKeyID>.size, &id
            )
            XCTAssertEqual(SendEventToEventTarget(event, GetApplicationEventTarget()), noErr)
            ReleaseEvent(event)
        }
        XCTAssertEqual(fired, GlobalShortcut.allCases)
        withExtendedLifetime(keys) {}
    }

    /// A shortcut already taken: the second one fails cleanly (its handler is
    /// released once) and the first keeps answering.
    @MainActor
    func testRefusedShortcutLeavesTheFirstOneWorking() throws {
        var fired = 0
        let first = try XCTUnwrap(GlobalHotKey(.newMeeting) { fired += 1 })
        for _ in 0..<20 { XCTAssertNil(GlobalHotKey(.newMeeting) { XCTFail("refused shortcut answered") }) }
        var event: EventRef?
        XCTAssertEqual(CreateEvent(
            nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, EventAttributes(kEventAttributeNone), &event
        ), noErr)
        var id = EventHotKeyID(signature: GlobalShortcut.signature, id: GlobalShortcut.newMeeting.rawValue)
        SetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            MemoryLayout<EventHotKeyID>.size, &id
        )
        XCTAssertEqual(SendEventToEventTarget(event, GetApplicationEventTarget()), noErr)
        ReleaseEvent(event)
        XCTAssertEqual(fired, 1)
        withExtendedLifetime(first) {}
    }

    func testPanelStripCycleAlwaysReopensAtFullSize() {
        var frames = PanelFrames()
        let full = NSRect(x: 100, y: 200, width: 360, height: 540)
        let strip = frames.collapse(from: full)
        XCTAssertEqual(strip.size, MeetingPanelController.stripSize)
        XCTAssertEqual(strip.maxY, full.maxY)
        XCTAssertTrue(frames.isStrip)
        // Meeting stops while in strip mode: hiding restores the full size.
        let restored = frames.reset(from: strip)
        XCTAssertEqual(restored, full)
        XCTAssertFalse(frames.isStrip)
        XCTAssertNil(frames.expandedFrame)
        // Next meeting: already full size, nothing to restore, and a new
        // strip remembers the full frame, not the strip one.
        XCTAssertNil(frames.reset(from: full))
        _ = frames.collapse(from: full)
        XCTAssertEqual(frames.expandedFrame, full)
        XCTAssertEqual(frames.expand(from: strip), full)
    }
}
