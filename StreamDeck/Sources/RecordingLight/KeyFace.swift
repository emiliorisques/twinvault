import Foundation

/// The five faces of the key. The raw value is the image's file name.
public enum KeyFace: String, CaseIterable, Sendable {
    case recording, problem, idle, closed, unknown

    /// TwinVault renews the file every two seconds while it records.
    public static let staleAfter: TimeInterval = 10

    struct Status: Decodable {
        enum State: String, Decodable { case idle, recording, problem }
        let version: Int
        let state: State
        let pid: Int32
        let updatedAt: Double
    }

    /// In doubt the answer is `unknown`, never `idle`: the key must not say
    /// «not recording» without knowing it.
    public static func current(
        data: Data?, now: Date, isRunning: (Int32) -> Bool
    ) -> KeyFace {
        guard let data, let status = try? JSONDecoder().decode(Status.self, from: data),
              status.version == 1, status.pid > 0 else { return .unknown }
        guard isRunning(status.pid) else { return .closed }
        switch status.state {
        case .idle:
            return .idle
        case .recording, .problem:
            guard abs(now.timeIntervalSince1970 - status.updatedAt) <= staleAfter else { return .unknown }
            return status.state == .recording ? .recording : .problem
        }
    }

    public static var statusFile: URL {
        URL.applicationSupportDirectory.appending(path: "TwinVault Status/recording.json")
    }

    public static func read(now: Date = .now) -> KeyFace {
        current(data: try? Data(contentsOf: statusFile), now: now) { pid in
            // Signal 0 sends nothing: it only asks whether the process exists.
            kill(pid, 0) == 0 || errno == EPERM
        }
    }
}
