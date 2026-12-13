import CoreAudio
import Foundation

/// The three faces of the key. The raw value is the image's file name.
public enum KeyFace: String, CaseIterable, Sendable {
    /// TwinVault is using the microphone.
    case recording
    /// TwinVault is not using the microphone (or is closed).
    case idle
    /// macOS did not answer.
    case unknown

    public static let appBundleID = "com.twinvault.app"

    /// One process as macOS's audio system sees it; nil where it did not
    /// answer.
    struct AudioProcess: Equatable {
        let bundleID: String?
        let usesMicrophone: Bool?
    }

    /// Any copy of TwinVault counts. In doubt the answer is `unknown`, never
    /// `idle`.
    static func current(_ processes: [AudioProcess]?) -> KeyFace {
        // This Mac always has audio processes: an empty list is no answer.
        guard let processes, !processes.isEmpty else { return .unknown }
        let app = processes.filter { $0.bundleID == appBundleID }
        if app.contains(where: { $0.usesMicrophone == true }) { return .recording }
        if app.contains(where: { $0.usesMicrophone == nil }) { return .unknown }
        // A process without a name could be TwinVault, unless macOS says that
        // it does not use the microphone.
        if processes.contains(where: { $0.bundleID == nil && $0.usesMicrophone != false }) { return .unknown }
        return .idle
    }

    /// Asks macOS now. It only reads: no audio is opened or received, and
    /// TwinVault takes no part, so it also works if the app is stuck.
    public static func read() -> KeyFace { read(AudioProcess.all) }

    /// Asks again once when in doubt: a process that ended while macOS was
    /// answering is no longer in the second list.
    static func read(_ ask: () -> [AudioProcess]?) -> KeyFace {
        let face = current(ask())
        return face == .unknown ? current(ask()) : face
    }
}

extension KeyFace.AudioProcess {
    static func all() -> [Self]? {
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return nil }
        return objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).map {
            Self(bundleID: bundleID(of: $0), usesMicrophone: usesMicrophone($0))
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func bundleID(of object: AudioObjectID) -> String? {
        var address = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func usesMicrophone(_ object: AudioObjectID) -> Bool? {
        var address = address(kAudioProcessPropertyIsRunningInput)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }
}

/// The last answer, with its age: if macOS stops answering, the key must not
/// keep showing an old one.
public struct LatestFace: Sendable {
    public static let staleAfter: Duration = .seconds(3)
    private var face = KeyFace.unknown
    private var readAt: ContinuousClock.Instant?

    public init() {}

    /// `asked` is when the question was sent, not when the answer came.
    public mutating func store(_ face: KeyFace, asked: ContinuousClock.Instant) {
        self.face = face
        readAt = asked
    }

    public func current(now: ContinuousClock.Instant = .now) -> KeyFace {
        guard let readAt, now - readAt < Self.staleAfter else { return .unknown }
        return face
    }
}
