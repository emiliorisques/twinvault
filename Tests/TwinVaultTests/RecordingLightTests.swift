import Foundation
import XCTest
@testable import TwinVault

@MainActor
final class RecordingLightTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appending(path: "status/recording.json") }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "light-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func stored() throws -> RecordingLightStatus {
        try JSONDecoder().decode(RecordingLightStatus.self, from: Data(contentsOf: file))
    }

    func testStateFollowsWhatIsReallyRecording() {
        func light(_ mic: Bool, _ system: Bool, _ requested: Bool, _ open: Bool) -> RecordingLight {
            .current(microphone: mic, systemAudio: system, systemAudioRequested: requested, meetingOpen: open)
        }
        XCTAssertEqual(light(false, false, false, false), .idle)
        // Starting: the microphone already records, the meeting is not open yet.
        XCTAssertEqual(light(true, false, false, false), .recording)
        // Stopping: the other channel is still closing.
        XCTAssertEqual(light(false, true, false, false), .recording)
        XCTAssertEqual(light(true, true, true, true), .recording)
        XCTAssertEqual(light(true, false, false, true), .recording)
        XCTAssertEqual(light(true, false, true, true), .problem)
        XCTAssertEqual(light(false, true, true, true), .problem)
        XCTAssertEqual(light(false, false, false, true), .problem)
    }

    func testWritesOnChangeAndRenewsOnlyWhileRecording() throws {
        var state = RecordingLight.idle
        let publisher = RecordingLightPublisher(file: file, pid: 42) { state }
        let start = Date(timeIntervalSince1970: 1_000)
        publisher.tick(now: start)
        XCTAssertEqual(try stored(), RecordingLightStatus(state: .idle, pid: 42, updatedAt: 1_000))
        publisher.tick(now: start.addingTimeInterval(60))
        XCTAssertEqual(try stored().updatedAt, 1_000)
        state = .recording
        publisher.tick(now: start.addingTimeInterval(61))
        XCTAssertEqual(try stored(), RecordingLightStatus(state: .recording, pid: 42, updatedAt: 1_061))
        publisher.tick(now: start.addingTimeInterval(62))
        XCTAssertEqual(try stored().updatedAt, 1_061)
        publisher.tick(now: start.addingTimeInterval(63))
        XCTAssertEqual(try stored().updatedAt, 1_063)
        state = .idle
        publisher.tick(now: start.addingTimeInterval(64))
        XCTAssertEqual(try stored().state, .idle)
    }

    /// The exact fields the Stream Deck plugin reads (`StreamDeck/`), and
    /// nothing about the meeting.
    func testFileHasOnlyTheAgreedFieldsAndIsPrivate() throws {
        RecordingLightPublisher(file: file, pid: 42) { .problem }.tick(now: Date(timeIntervalSince1970: 1_000))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["version", "state", "pid", "updatedAt"])
        XCTAssertEqual(object["version"] as? Int, 1)
        XCTAssertEqual(object["state"] as? String, "problem")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    /// If it cannot be written, the old «idle» must not stay there.
    func testFailedWriteLeavesNoOldStatusAndTriesAgain() throws {
        var state = RecordingLight.idle
        let publisher = RecordingLightPublisher(file: file, pid: 42) { state }
        publisher.tick()
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        try Data().write(to: file.deletingLastPathComponent())
        state = .recording
        publisher.tick()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        publisher.tick()
        XCTAssertEqual(try stored().state, .recording)
    }
}
