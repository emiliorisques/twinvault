import Foundation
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
}
