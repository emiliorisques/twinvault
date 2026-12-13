import Foundation
import RecordingLight

/// Asks macOS once a second whether TwinVault uses the microphone and paints
/// the key. It opens one connection, to the Stream Deck app on this Mac, and
/// runs no command.
@MainActor
final class Plugin {
    private let socket: URLSessionWebSocketTask
    private let images: [KeyFace: Data]
    private var keys = VisibleKeys()
    private var latest = LatestFace()
    private var isAsking = false
    private var timer: Timer?

    init?(_ arguments: LaunchArguments) {
        let folder = Bundle.main.executableURL!.resolvingSymlinksInPath().deletingLastPathComponent()
        var images: [KeyFace: Data] = [:]
        for face in KeyFace.allCases {
            guard let data = try? Data(contentsOf: folder.appending(path: "images/\(face.rawValue)@2x.png")) else { return nil }
            images[face] = data
        }
        self.images = images
        socket = URLSession(configuration: .ephemeral)
            .webSocketTask(with: URL(string: "ws://127.0.0.1:\(arguments.port)")!)
        socket.resume()
        send(arguments.registration)
        Task { await receive() }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.ask()
                self?.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        ask()
    }

    /// Off the main thread and one at a time: if macOS does not answer, the
    /// key still changes to «sin datos».
    private func ask() {
        guard !isAsking else { return }
        isAsking = true
        let asked = ContinuousClock.now
        DispatchQueue.global(qos: .utility).async {
            let face = KeyFace.read()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.latest.store(face, asked: asked)
                    self.isAsking = false
                    self.refresh()
                }
            }
        }
    }

    private func receive() async {
        while true {
            do {
                switch try await socket.receive() {
                case let .string(text): keys.receive(Data(text.utf8))
                case let .data(data): keys.receive(data)
                @unknown default: break
                }
                refresh()
            } catch {
                // The Stream Deck app closed; it starts the plugin again.
                exit(0)
            }
        }
    }

    private func refresh() {
        let face = latest.current()
        for context in keys.updates(for: face) {
            send(setImageMessage(context: context, png: images[face]!))
        }
    }

    private func send(_ text: String) {
        socket.send(.string(text)) { error in
            if error != nil { exit(1) }
        }
    }
}

guard let arguments = LaunchArguments(CommandLine.arguments), let plugin = Plugin(arguments) else {
    FileHandle.standardError.write(Data("TwinVaultLight is started by the Stream Deck app.\n".utf8))
    exit(2)
}
withExtendedLifetime(plugin) { RunLoop.main.run() }
