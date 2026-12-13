import Foundation
import XCTest
@testable import TwinVault

/// Between the click and the active recording: one start at a time, visible,
/// and cancellable without leaving anything open. Fakes only: no microphone,
/// no ScreenCaptureKit and no real Trash.
@MainActor
final class StartRecordingTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "TwinVaultStart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private struct Setup {
        let model: AppModel
        let repository: QualityFixRepository
        let microphone: CountingMicrophone
        let systemAudio: HeldSystemAudio
        let trash: FakeTrash
    }

    /// With a work calendar chosen. The choice is read when the model is
    /// created, here from memory: no preference is written.
    private func setupWithWorkCalendar() -> Setup {
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(
            previous.merging(["workCalendarIDs": ["trabajo"]]) { $1 }, forName: UserDefaults.argumentDomain
        )
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        return setup()
    }

    private func setup() -> Setup {
        let repository = QualityFixRepository()
        let microphone = CountingMicrophone(folder: folder)
        let systemAudio = HeldSystemAudio()
        let model = AppModel(
            repository: repository, audio: microphone, systemAudio: systemAudio, playback: QualityFixPlayback(),
            speechToText: QualityFixSpeechProvider(segments: [], speechActivity: nil), audioDirectory: folder
        )
        let trash = FakeTrash()
        model.fileOperations = MeetingFileOperations(trashItem: { try trash.take($0) }, removeItem: nil)
        return Setup(model: model, repository: repository, microphone: microphone, systemAudio: systemAudio, trash: trash)
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async {
        for _ in 0..<100_000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition(), line: line)
    }

    // MARK: Double start

    func testASecondStartIsRefusedWhileTheFirstOneWaits() async {
        let s = setup()
        let first = Task { await s.model.startMeeting(title: "Primera") }
        await waitUntil { s.systemAudio.waiting == 1 }
        XCTAssertFalse(s.model.canRequestNewMeeting)

        // Returns at once, without opening anything.
        await s.model.startMeeting(title: "Segunda", captureSystemAudio: false)
        XCTAssertEqual(s.microphone.starts, 1)
        XCTAssertNil(s.model.activeSession)
        XCTAssertEqual(s.model.startingMeeting?.title, "Primera")

        s.systemAudio.answer(.success(()))
        await first.value
        XCTAssertEqual(s.model.activeSession?.meeting.title, "Primera")
        let stored = await s.repository.meetings()
        XCTAssertEqual(stored.map(\.title), ["Primera"])
    }

    func testTwoClicksAtOnceWhileAskingForTheMicrophoneStartOnce() async {
        let s = setup()
        s.microphone.holdsPermission = true
        let clicks = (0..<2).map { _ in Task { await s.model.startMeeting(title: "Doble", captureSystemAudio: false) } }
        await waitUntil { s.microphone.permissionRequests >= 1 }
        for _ in 0..<1_000 { await Task.yield() }
        XCTAssertEqual(s.microphone.permissionRequests, 1)
        s.microphone.answerPermission(.granted)
        for click in clicks { await click.value }
        XCTAssertEqual(s.microphone.starts, 1)
        let stored = await s.repository.meetings()
        XCTAssertEqual(stored.count, 1)
    }

    func testAStartIsRefusedWhileRecording() async {
        let s = setup()
        await s.model.startMeeting(title: "Primera", captureSystemAudio: false)
        let id = s.model.activeSession?.meeting.id
        await s.model.startMeeting(title: "Segunda", captureSystemAudio: false)
        XCTAssertEqual(s.microphone.starts, 1)
        XCTAssertEqual(s.model.activeSession?.meeting.id, id)
    }

    // MARK: Slow system audio

    func testASlowSystemAudioIsShownAsStarting() async throws {
        let s = setup()
        let start = Task { await s.model.startMeeting(title: "Lenta") }
        await waitUntil { s.systemAudio.waiting == 1 }

        let starting = try XCTUnwrap(s.model.startingMeeting)
        XCTAssertNotNil(starting.microphoneSince)
        XCTAssertTrue(starting.canBeCancelled)
        XCTAssertTrue(StartingMeetingView.explanation(starting, now: starting.microphoneSince! + 65).contains("ya está grabando (1:05)"))
        XCTAssertNil(s.model.activeSession)

        s.systemAudio.answer(.success(()))
        await start.value
        XCTAssertNil(s.model.startingMeeting)
        XCTAssertEqual(s.model.activeSession?.meeting.audioRecordings.map(\.channel), [.microphone, .systemAudio])
        await s.model.cancelStartingMeeting(id: starting.id, recorded: .moveToTrash)
        XCTAssertNotNil(s.model.activeSession, "too late to cancel: the recording goes on")
        XCTAssertTrue(s.microphone.isRecording)
        XCTAssertEqual(s.trash.items, [])
    }

    // MARK: Cancelling

    func testCancellingKeepsWhatTheMicrophoneRecorded() async throws {
        let s = setup()
        let start = Task { await s.model.startMeeting(title: "Cancelada") }
        await waitUntil { s.systemAudio.waiting == 1 }
        // It does not wait for macOS to answer about the system audio.
        await s.model.cancelStartingMeeting(id: s.model.startingMeeting!.id, recorded: .keep)

        XCTAssertFalse(s.microphone.isRecording)
        XCTAssertEqual(s.systemAudio.stops, 1)
        XCTAssertNil(s.model.startingMeeting)
        XCTAssertNil(s.model.activeSession)
        let meetings = await s.repository.meetings()
        let stored = try XCTUnwrap(meetings.first)
        XCTAssertEqual(stored.status, .completed)
        XCTAssertEqual(stored.audioRecordings.map(\.channel), [.microphone])
        XCTAssertTrue(stored.audioCaptureIssues.contains { $0.channel == .systemAudio && $0.message.contains("Cancelaste") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appending(path: stored.audioRecordings[0].relativePath).path))

        // The late answer of the cancelled start changes nothing.
        s.systemAudio.answer(.success(()))
        await start.value
        XCTAssertNil(s.model.activeSession)
        XCTAssertFalse(s.microphone.isRecording)
        XCTAssertFalse(s.systemAudio.isCapturing)
        let after = await s.repository.meetings()
        XCTAssertEqual(after.count, 1)
    }

    func testCancellingCanMoveTheRecordedPartToTheTrash() async {
        let s = setup()
        let start = Task { await s.model.startMeeting(title: "Error mío") }
        await waitUntil { s.systemAudio.waiting == 1 }
        await s.model.cancelStartingMeeting(id: s.model.startingMeeting!.id, recorded: .moveToTrash)
        XCTAssertFalse(s.microphone.isRecording)
        XCTAssertEqual(s.systemAudio.stops, 1)
        XCTAssertEqual(s.trash.items.count, 1)
        XCTAssertTrue(s.model.canRequestNewMeeting)
        XCTAssertNil(s.model.errorMessage)
        s.systemAudio.answer(.failure(CancellationError()))
        await start.value
        XCTAssertNil(s.model.errorMessage, "a cancelled start does not report an error")
        let stored = await s.repository.meetings()
        XCTAssertTrue(stored.isEmpty)
    }

    func testAFailedTrashKeepsTheAudioAndSaysSo() async {
        let s = setup()
        s.trash.fails = true
        let start = Task { await s.model.startMeeting(title: "Sin papelera") }
        await waitUntil { s.systemAudio.waiting == 1 }
        await s.model.cancelStartingMeeting(id: s.model.startingMeeting!.id, recorded: .moveToTrash)
        let stored = await s.repository.meetings()
        XCTAssertEqual(stored.map(\.title), ["Sin papelera"])
        XCTAssertTrue(s.model.errorMessage?.contains("se ha guardado como reunión") == true)
        s.systemAudio.answer(.failure(CancellationError()))
        await start.value
    }

    func testCancellingBeforeTheMicrophonePermissionOpensNothing() async {
        let s = setup()
        s.microphone.holdsPermission = true
        let start = Task { await s.model.startMeeting(title: "Permiso") }
        await waitUntil { s.microphone.permissionRequests == 1 }
        XCTAssertNil(s.model.startingMeeting?.microphoneSince)
        await s.model.cancelStartingMeeting(id: s.model.startingMeeting!.id, recorded: .keep)
        XCTAssertNil(s.model.startingMeeting)
        // Allowed afterwards: the cancelled start must not open the microphone.
        s.microphone.answerPermission(.granted)
        await start.value
        XCTAssertEqual(s.microphone.starts, 0)
        XCTAssertNil(s.model.activeSession)
        let stored = await s.repository.meetings()
        XCTAssertTrue(stored.isEmpty)
    }

    func testANewStartAfterCancellingIsNotTouchedByTheOldOne() async {
        for oldAnswer in [Result<Void, any Error>.success(()), .failure(CancellationError())] {
            let s = setup()
            let old = Task { await s.model.startMeeting(title: "Vieja") }
            await waitUntil { s.systemAudio.waiting == 1 }
            await s.model.cancelStartingMeeting(id: s.model.startingMeeting!.id, recorded: .moveToTrash)
            let new = Task { await s.model.startMeeting(title: "Nueva") }
            await waitUntil { s.systemAudio.waiting == 2 }

            s.systemAudio.answer(oldAnswer)
            await old.value
            XCTAssertEqual(s.model.startingMeeting?.title, "Nueva")
            XCTAssertTrue(s.microphone.isRecording)
            s.systemAudio.answer(.success(()))
            await new.value
            XCTAssertEqual(s.model.activeSession?.meeting.title, "Nueva")
            XCTAssertEqual(s.model.activeSession?.meeting.audioRecordings.count, 2)
        }
    }

    // MARK: Failing system audio

    func testAFailingSystemAudioStartsOnceWithTheMicrophone() async {
        let s = setup()
        let first = Task { await s.model.startMeeting(title: "Solo micro") }
        await waitUntil { s.systemAudio.waiting == 1 }
        await s.model.startMeeting(title: "Otra", captureSystemAudio: false)
        s.systemAudio.answer(.failure(SystemAudioCaptureError.noDisplayAvailable))
        await first.value
        XCTAssertNil(s.model.startingMeeting)
        XCTAssertEqual(s.model.activeSession?.meeting.title, "Solo micro")
        XCTAssertEqual(s.model.activeSession?.meeting.audioRecordings.map(\.channel), [.microphone])
        XCTAssertEqual(s.model.activeSession?.meeting.audioCaptureIssues.map(\.kind), [.startFailed])
        XCTAssertNotNil(s.model.errorMessage)
        XCTAssertEqual(s.microphone.starts, 1)
    }

    func testAFailedFirstSaveSaysWhereTheAudioIs() async throws {
        let microphone = CountingMicrophone(folder: folder)
        let model = AppModel(
            repository: FailingSaveRepository(), audio: microphone, systemAudio: HeldSystemAudio(),
            playback: QualityFixPlayback(),
            speechToText: QualityFixSpeechProvider(segments: [], speechActivity: nil), audioDirectory: folder
        )
        await model.startMeeting(title: "Sin guardar", captureSystemAudio: false)
        XCTAssertFalse(microphone.isRecording)
        XCTAssertNil(model.startingMeeting)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first)
        XCTAssertTrue(model.errorMessage?.contains(file) == true)
    }

    func testADeniedMicrophoneCanBeTriedAgain() async {
        let s = setup()
        s.microphone.permission = .denied
        await s.model.startMeeting(title: "Sin permiso")
        XCTAssertNotNil(s.model.errorMessage)
        XCTAssertNil(s.model.startingMeeting)
        s.microphone.permission = .granted
        await s.model.startMeeting(title: "Con permiso", captureSystemAudio: false)
        XCTAssertEqual(s.model.activeSession?.meeting.title, "Con permiso")
    }

    // MARK: Double stop

    func testASecondStopWhileClosingDoesNothing() async {
        let s = setup()
        await s.model.startMeeting(title: "Parar", captureSystemAudio: false)
        let stops = (0..<2).map { _ in Task { await s.model.stopMeeting() } }
        for stop in stops { await stop.value }
        XCTAssertEqual(s.systemAudio.stops, 1)
        XCTAssertNil(s.model.activeSession)
    }

    // MARK: The next meeting while the previous stop is finishing

    /// `stopMeeting` still reloads and reads the calendar after the meeting is
    /// closed; the next one can already be started, cancelled and stopped.
    func testTheNextMeetingCanBeCancelledOrStoppedWhileThePreviousStopFinishes() async {
        for cancels in [true, false] {
            let s = setupWithWorkCalendar()
            await s.model.startMeeting(title: "A", captureSystemAudio: false)
            let calendar = HeldCalendar()
            s.model.calendarContextProvider = calendar
            let stopA = Task { await s.model.stopMeeting() }
            await waitUntil { s.model.activeSession == nil && calendar.isWaiting }

            let startB = Task { await s.model.startMeeting(title: "B", captureSystemAudio: cancels) }
            if cancels {
                await waitUntil { s.systemAudio.waiting == 1 }
                let cancel = Task { await s.model.cancelStartingMeeting(id: s.model.startingMeeting!.id, recorded: .keep) }
                await waitUntil { s.systemAudio.stops == 2 && s.model.activeSession == nil }
                s.systemAudio.answer(.success(()))
                calendar.release()
                await cancel.value
            } else {
                await waitUntil { s.model.activeSession?.meeting.title == "B" }
                let stopB = Task { await s.model.stopMeeting() }
                await waitUntil { s.model.activeSession == nil }
                calendar.release()
                await stopB.value
            }
            await startB.value
            await stopA.value
            XCTAssertFalse(s.microphone.isRecording)
            XCTAssertFalse(s.systemAudio.isCapturing)
            let stored = await s.repository.meetings()
            XCTAssertEqual(Set(stored.map(\.title)), ["A", "B"])
            XCTAssertTrue(stored.allSatisfy { $0.status == .completed })
        }
    }

    /// Stopped while the start was still reloading: the live analysis must
    /// not begin to listen afterwards.
    func testNothingStartsListeningAfterAStopDuringTheReload() async {
        let s = setupWithWorkCalendar()
        let analysis = CountingLiveAnalysis()
        s.model.liveLanguageAnalysis = analysis
        let calendar = HeldCalendar()
        s.model.calendarContextProvider = calendar
        let start = Task { await s.model.startMeeting(title: "Corta", captureSystemAudio: false) }
        await waitUntil { s.model.activeSession != nil && calendar.isWaiting }
        let stop = Task { await s.model.stopMeeting() }
        await waitUntil { s.model.activeSession == nil }
        calendar.release()
        await start.value
        await stop.value
        XCTAssertEqual(analysis.starts, 0)
    }

    // MARK: The service's own rule (`AbandonableStart`)

    /// The real service, with macOS's answer replaced: nothing is captured.
    func testStoppingTheRealServiceAbandonsAStartThatIsWaiting() async throws {
        var continuation: CheckedContinuation<Void, Never>?
        let service = ScreenCaptureSystemAudioService(audioDirectory: folder, loadContent: {
            await withCheckedContinuation { continuation = $0 }
            return nil
        })
        let start = Task { try await service.startSystemAudioCapture(meetingID: UUID(), meetingStartDate: .now) }
        await waitUntil { continuation != nil }
        try await service.stopSystemAudioCapture()
        continuation?.resume()
        do { _ = try await start.value; XCTFail("the abandoned start succeeded") } catch is CancellationError {}
        XCTAssertFalse(service.isCapturing)
    }

    func testAnAbandonedStartClosesWhatItOpensAndNeverBecomesActive() async throws {
        let starts = AbandonableStart()
        var continuation: CheckedContinuation<Void, Never>?
        var closed: [String] = [], committed: [String] = []
        let old = Task { @MainActor in
            try await starts.run(
                open: { _ in await withCheckedContinuation { continuation = $0 }; return "vieja" },
                close: { closed.append($0) }, commit: { committed.append($0) }
            )
        }
        await waitUntil { continuation != nil }
        do {
            try await starts.run(open: { _ in "a la vez" }, close: { closed.append($0) }, commit: { committed.append($0) })
            XCTFail("two starts at once")
        } catch SystemAudioCaptureError.alreadyCapturing {}

        starts.abandon()
        try await starts.run(open: { _ in "nueva" }, close: { closed.append($0) }, commit: { committed.append($0) })
        continuation?.resume()
        do { try await old.value; XCTFail("the abandoned start succeeded") } catch is CancellationError {}
        XCTAssertEqual(committed, ["nueva"])
        XCTAssertEqual(closed, ["vieja"])
        XCTAssertFalse(starts.isRunning)
    }

    func testAnAbandonedStartStopsAtTheNextStepWithoutOpening() async throws {
        let starts = AbandonableStart()
        var opened = false
        do {
            try await starts.run(
                open: { checkpoint in starts.abandon(); try checkpoint(); opened = true },
                close: { _ in XCTFail("nothing to close") }, commit: { _ in XCTFail("never active") }
            )
            XCTFail("the abandoned start succeeded")
        } catch is CancellationError {}
        XCTAssertFalse(opened)
    }
}

@MainActor
private final class CountingMicrophone: AudioRecordingService {
    var permission: MicrophonePermission = .granted
    var isRecording = false
    var holdsPermission = false
    private(set) var starts = 0
    private(set) var permissionRequests = 0
    private let folder: URL
    private var waiting: [CheckedContinuation<MicrophonePermission, Never>] = []

    init(folder: URL) { self.folder = folder }

    func requestPermission() async -> MicrophonePermission {
        permissionRequests += 1
        guard holdsPermission else { return permission }
        return await withCheckedContinuation { waiting.append($0) }
    }

    func answerPermission(_ answer: MicrophonePermission) {
        waiting.forEach { $0.resume(returning: answer) }
        waiting = []
    }

    func start(meetingID: UUID, meetingStartDate: Date) throws -> AudioRecordingReference {
        starts += 1
        isRecording = true
        let name = "\(meetingID.uuidString).m4a"
        try Data("audio inventado".utf8).write(to: folder.appending(path: name))
        return AudioRecordingReference(meetingID: meetingID, relativePath: name, meetingTimelineOffset: 0)
    }

    func stop() { isRecording = false }
}

/// Answers each start when the test says so, in order.
@MainActor
private final class HeldSystemAudio: SystemAudioCaptureService {
    private(set) var isCapturing = false
    private(set) var stops = 0
    /// Starts asked for so far.
    private(set) var waiting = 0
    private var continuations: [CheckedContinuation<Void, any Error>] = []
    private let pendingStart = AbandonableStart()

    func answer(_ result: Result<Void, any Error>) { continuations.removeFirst().resume(with: result) }
    func authorizationStatus() -> CaptureAuthorizationStatus { .authorized }

    func startSystemAudioCapture(meetingID: UUID, meetingStartDate: Date) async throws -> AudioRecordingReference {
        try await pendingStart.run(
            open: { _ in try await withCheckedThrowingContinuation { continuations.append($0); waiting += 1 } },
            close: { _ in }, commit: { _ in isCapturing = true }
        )
        return AudioRecordingReference(
            meetingID: meetingID, relativePath: "\(meetingID.uuidString)-system.m4a", channel: .systemAudio, meetingTimelineOffset: 0
        )
    }

    func stopSystemAudioCapture() async throws {
        stops += 1
        pendingStart.abandon()
        isCapturing = false
    }
}

@MainActor
private final class CountingLiveAnalysis: LiveLanguageAnalysisService {
    private(set) var starts = 0
    func start(microphone: AudioRecordingReference?, systemAudio: AudioRecordingReference?) { starts += 1 }
    func finish() async -> [UUID: PrecomputedLanguageEvidence] { [:] }
}

/// A calendar that does not answer until the test says so.
private final class HeldCalendar: CalendarContextProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var asked = false
    var isWaiting: Bool { lock.withLock { asked && !released } }
    func release() { lock.withLock { released = true } }
    private func hold() async {
        lock.withLock { asked = true }
        while !lock.withLock({ released }) { try? await Task.sleep(for: .milliseconds(1)) }
    }
    func currentMeetingContext(at date: Date, calendarIDs: Set<String>) async -> CalendarMeetingContext? { nil }
    func upcomingEvents(from date: Date, horizon: TimeInterval, calendarIDs: Set<String>) async -> [UpcomingCalendarEvent] {
        await hold()
        return []
    }
    func availableCalendars() async -> [CalendarSource] { [] }
    func pastEvents(from start: Date, to end: Date, calendarIDs: Set<String>) async -> [CalendarEventSelector.Candidate] {
        await hold()
        return []
    }
}

private final class FakeTrash: @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [String] = []
    var fails = false
    var items: [String] { lock.withLock { taken } }
    func take(_ url: URL) throws {
        if fails { throw CocoaError(.fileWriteNoPermission) }
        lock.withLock { taken.append(url.lastPathComponent) }
    }
}

private actor FailingSaveRepository: MeetingRepository {
    func meetings() async throws -> [Meeting] { [] }
    func meeting(id: UUID) async throws -> Meeting? { nil }
    func save(_ meeting: Meeting) async throws { throw CocoaError(.fileWriteOutOfSpace) }
    func delete(id: UUID) async throws {}
    func persons() async throws -> [Person] { [] }
    func person(id: UUID) async throws -> Person? { nil }
    func save(_ person: Person) async throws {}
    func save(_ person: Person, and meeting: Meeting) async throws {}
    func workspaces() async throws -> [Workspace] { [] }
    func externalIdentityLinks(workspaceID: UUID) async throws -> [ExternalIdentityLink] { [] }
    func save(_ link: ExternalIdentityLink) async throws {}
    func save(_ person: Person, with link: ExternalIdentityLink) async throws {}
}
