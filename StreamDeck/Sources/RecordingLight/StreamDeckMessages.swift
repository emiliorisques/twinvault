import Foundation

/// What the Stream Deck app passes when it starts a plugin.
public struct LaunchArguments: Equatable, Sendable {
    public let port: Int
    public let pluginUUID: String
    public let registerEvent: String

    public init?(_ arguments: [String]) {
        func value(_ name: String) -> String? {
            guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        guard let port = value("-port").flatMap(Int.init), (1...65_535).contains(port),
              let uuid = value("-pluginUUID"), let event = value("-registerEvent") else { return nil }
        self.port = port
        pluginUUID = uuid
        registerEvent = event
    }

    public var registration: String { json(["event": registerEvent, "uuid": pluginUUID]) }
}

/// Which keys are visible and what each one shows. Only two messages matter:
/// a key appears or goes away. A press is ignored on purpose.
public struct VisibleKeys: Sendable {
    private var contexts: Set<String> = []
    private var shown: [String: KeyFace] = [:]

    public init() {}

    public mutating func receive(_ message: Data) {
        struct Event: Decodable { let event: String; let context: String? }
        guard let event = try? JSONDecoder().decode(Event.self, from: message),
              let context = event.context else { return }
        switch event.event {
        case "willAppear":
            contexts.insert(context)
            shown[context] = nil
        case "willDisappear":
            contexts.remove(context)
            shown[context] = nil
        default: break
        }
    }

    /// Keys whose picture has to change for `face`.
    public mutating func updates(for face: KeyFace) -> [String] {
        let changed = contexts.filter { shown[$0] != face }.sorted()
        for context in changed { shown[context] = face }
        return changed
    }
}

public func setImageMessage(context: String, png: Data) -> String {
    json([
        "event": "setImage",
        "context": context,
        "payload": ["image": "data:image/png;base64,\(png.base64EncodedString())", "target": 0] as [String: Any]
    ])
}

private func json(_ object: [String: Any]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    return String(decoding: data, as: UTF8.self)
}
