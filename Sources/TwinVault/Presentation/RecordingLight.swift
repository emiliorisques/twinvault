import Foundation

/// What the Stream Deck key shows. It carries no title, names or content.
enum RecordingLight: String, Codable, Sendable {
    case idle
    case recording
    /// A meeting is open, but a channel that should record is not recording.
    case problem

    /// Taken from what the audio services really do, not from the screen, so
    /// the key is red from the first second the microphone is being recorded.
    static func current(
        microphone: Bool, systemAudio: Bool, systemAudioRequested: Bool, meetingOpen: Bool
    ) -> RecordingLight {
        guard meetingOpen else { return microphone || systemAudio ? .recording : .idle }
        return microphone && (systemAudio || !systemAudioRequested) ? .recording : .problem
    }
}

struct RecordingLightStatus: Codable, Equatable, Sendable {
    var version = 1
    let state: RecordingLight
    let pid: Int32
    /// Seconds since 1970. While not idle it is renewed every two seconds, so
    /// a reader can tell a live recording from an app that stopped responding.
    let updatedAt: Double
}

/// Writes the status for the Stream Deck key to a small file outside the
/// vault, so the plugin never needs to open the vault's folder. It only looks
/// at the recording: nothing here can start, stop or delay it.
@MainActor
final class RecordingLightPublisher {
    static let renewal: TimeInterval = 2

    nonisolated static var defaultFile: URL {
        URL.applicationSupportDirectory
            .appending(path: "TwinVault Status", directoryHint: .isDirectory)
            .appending(path: "recording.json")
    }

    private let file: URL
    private let pid: Int32
    private let state: @MainActor () -> RecordingLight
    private var lastWritten: RecordingLightStatus?
    private var timer: Timer?

    init(
        file: URL = defaultFile,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        state: @escaping @MainActor () -> RecordingLight
    ) {
        self.file = file
        self.pid = pid
        self.state = state
    }

    func start() {
        guard timer == nil else { return }
        tick()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // `.common`: also while a menu or a dialog is open.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func tick(now: Date = .now) {
        let state = state()
        let time = now.timeIntervalSince1970
        if let last = lastWritten, last.state == state,
           state == .idle || abs(time - last.updatedAt) < Self.renewal { return }
        let status = RecordingLightStatus(state: state, pid: pid, updatedAt: time)
        do {
            let folder = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try JSONEncoder().encode(status).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            lastWritten = status
        } catch {
            // No file means «no data» on the key. An old one could say «not
            // recording» while recording. The next tick tries again.
            try? FileManager.default.removeItem(at: file)
            lastWritten = nil
        }
    }
}
