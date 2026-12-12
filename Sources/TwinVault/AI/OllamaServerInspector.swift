import Darwin
import Foundation
import Security

/// When a process started, as the kernel reports it. With the PID it
/// identifies one process: a PID reused by a later process has a later start.
struct OllamaProcessStart: Sendable, Equatable {
    let seconds: UInt64
    let microseconds: UInt64
}

/// The process that listens on the Ollama port, at one moment.
struct OllamaServerIdentity: Sendable, Equatable {
    let pid: pid_t
    let start: OllamaProcessStart
}

/// One TCP socket in LISTEN state on the Ollama port.
struct OllamaListeningSocket: Sendable, Equatable {
    enum Family: Sendable, Equatable { case ipv4, ipv6 }

    let pid: pid_t
    let family: Family
    /// The local address: 4 bytes (IPv4) or 16 (IPv6); all zero is the
    /// wildcard (`0.0.0.0` / `::`).
    let address: [UInt8]
    /// For an IPv6 socket: the kernel also delivers IPv4 to it (dual
    /// stack, `INI_IPV4` set, which only a non-V6ONLY `::` socket has).
    let acceptsIPv4: Bool

    static func ipv4(_ pid: pid_t, _ address: [UInt8]) -> Self {
        Self(pid: pid, family: .ipv4, address: address, acceptsIPv4: true)
    }

    static func ipv6(_ pid: pid_t, _ address: [UInt8], acceptsIPv4: Bool = false) -> Self {
        Self(pid: pid, family: .ipv6, address: address, acceptsIPv4: acceptsIPv4)
    }
}

/// Which process the app's connection to `address:port` reaches.
enum OllamaListenerMatch {
    /// The numeric address the app connects to (the provider's base URL is
    /// always `127.0.0.1` or `::1`, never a name, so nothing is resolved
    /// between this check and the connection).
    struct Target: Sendable, Equatable {
        let family: OllamaListeningSocket.Family
        let address: [UInt8]
    }

    enum Outcome: Sendable, Equatable {
        case listener(pid_t)
        /// No socket of a visible process accepts connections to the target.
        case none
        /// Sockets of more than one process could take the connection.
        case several([pid_t])
    }

    static func target(of url: URL) -> Target? {
        let host = (url.host(percentEncoded: false) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return Target(family: .ipv4, address: withUnsafeBytes(of: &v4) { Array($0) })
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return Target(family: .ipv6, address: withUnsafeBytes(of: &v6) { Array($0) })
        }
        return nil
    }

    /// True when `socket` can take a connection to `target`.
    /// - IPv4 target: an IPv4 socket on it or on `0.0.0.0`; an IPv6 socket
    ///   on its v4-mapped form `::ffff:a.b.c.d`; an IPv6 `::` socket that
    ///   accepts IPv4. With `conservative`, any IPv6 `::` socket counts (in
    ///   case the dual-stack flag is not reported as expected).
    /// - IPv6 target: an IPv6 socket on it or on `::`. A v4-mapped target
    ///   cannot happen (the provider only uses `127.0.0.1` or `::1`).
    static func covers(_ socket: OllamaListeningSocket, _ target: Target, conservative: Bool) -> Bool {
        let wildcard = socket.address.allSatisfy { $0 == 0 }
        switch (target.family, socket.family) {
        case (.ipv4, .ipv4):
            return socket.address == target.address || wildcard
        case (.ipv4, .ipv6):
            let mapped = [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF] + target.address
            return socket.address == mapped || (wildcard && (conservative || socket.acceptsIPv4))
        case (.ipv6, .ipv6):
            return socket.address == target.address || wildcard
        case (.ipv6, .ipv4):
            return false
        }
    }

    /// The one process that takes the connection: every socket that could
    /// cover the target (conservatively) belongs to it, and at least one
    /// of its sockets certainly does.
    static func listener(for target: Target, among sockets: [OllamaListeningSocket]) -> Outcome {
        let candidates = Set(sockets.filter { covers($0, target, conservative: true) }.map(\.pid))
        if candidates.count > 1 { return .several(candidates.sorted()) }
        guard let pid = sockets.first(where: { covers($0, target, conservative: false) })?.pid else { return .none }
        return .listener(pid)
    }
}

/// Reads, on this Mac, which process serves Ollama and how it was started.
/// `DarwinOllamaServerInspector` is the real one; tests use a fake.
protocol OllamaServerInspector: Sendable {
    /// Every TCP socket in LISTEN state on `port`, on any local address,
    /// of every process this user can inspect. Sockets of other users'
    /// processes are not visible (known limit: single-user Mac). Throws
    /// when the list may be incomplete for a visible process.
    func listeningSockets(port: UInt16) throws -> [OllamaListeningSocket]
    func startTime(pid: pid_t) throws -> OllamaProcessStart
    /// The executable's path as the kernel reports it.
    func executablePath(pid: pid_t) throws -> String
    /// The environment the process was started with.
    func environment(pid: pid_t) throws -> [String: String]
    /// True when the RUNNING process is validly signed by an Apple-issued
    /// Developer ID certificate of `teamIdentifier`.
    func isSigned(pid: pid_t, teamIdentifier: String) throws -> Bool
}

enum OllamaServerInspectionError: Error, Equatable {
    case call(String, Int32)
    case malformedArguments
    /// The list kept filling its buffer: it may have been truncated.
    case unstableEnumeration(String)
}

/// Kernel lists (`proc_listpids`, `PROC_PIDLISTFDS`) silently stop at the
/// buffer's end. A read is only complete when it leaves room to spare: then
/// the kernel had fewer entries than the buffer holds at that instant.
enum CompleteKernelList {
    static let maxAttempts = 4

    /// `size()` estimates the bytes needed; `fill` writes into the buffer
    /// and returns the bytes written. Each attempt sizes the buffer from a
    /// fresh estimate plus a margin that doubles every time; a read that
    /// fills the buffer is retried, and after `maxAttempts` the list is
    /// refused. Returns whole elements only.
    ///
    /// `allowsEmpty`: a read of exactly 0 bytes with `errno == 0` is a valid
    /// empty list (a live process with no open descriptors). Off by default:
    /// an empty list of PIDs is never valid.
    static func read<Element>(
        _ name: String, repeating initial: Element, allowsEmpty: Bool = false,
        size: () -> Int32, fill: (UnsafeMutableRawBufferPointer) -> Int32
    ) throws -> [Element] {
        let stride = MemoryLayout<Element>.stride
        for attempt in 0..<maxAttempts {
            errno = 0
            let estimate = Int(size())
            guard estimate > 0 else { throw OllamaServerInspectionError.call(name, errno) }
            let margin = max(estimate / 4, 32 * stride) << attempt
            let capacity = (estimate + margin) / stride
            var elements = [Element](repeating: initial, count: capacity)
            // errno is cleared and read next to the call, so it can only be
            // this call's: libproc returns 0 both for "empty" and on error.
            let (written, code) = elements.withUnsafeMutableBytes { buffer -> (Int, Int32) in
                errno = 0
                let bytes = fill(buffer)
                return (Int(bytes), errno)
            }
            if written == 0, code == 0, allowsEmpty { return [] }
            guard written > 0 else { throw OllamaServerInspectionError.call(name, code) }
            if written < capacity * stride {
                return Array(elements.prefix(written / stride))
            }
        }
        throw OllamaServerInspectionError.unstableEnumeration(name)
    }
}

/// The real inspector, with libproc, sysctl and Security in-process (no
/// child processes). Works for processes of the same user; TwinVault is not
/// sandboxed.
struct DarwinOllamaServerInspector: OllamaServerInspector {
    func listeningSockets(port: UInt16) throws -> [OllamaListeningSocket] {
        let pids: [pid_t] = try CompleteKernelList.read(
            "proc_listpids", repeating: 0,
            size: { proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0) },
            fill: { proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count)) }
        )
        return try pids.filter { $0 > 0 }.flatMap { try listeningSockets(pid: $0, port: port) }
    }

    /// Errors that mean "this process cannot be seen" rather than "the
    /// list is wrong": another user's process (EPERM) or one that exited
    /// (ESRCH). Anything else fails closed.
    private static func invisible(_ error: Error) -> Bool {
        guard case let .call(_, code) = error as? OllamaServerInspectionError else { return false }
        return code == EPERM || code == ESRCH
    }

    private func listeningSockets(pid: pid_t, port: UInt16) throws -> [OllamaListeningSocket] {
        let fds: [proc_fdinfo]
        do {
            fds = try CompleteKernelList.read(
                "PROC_PIDLISTFDS", repeating: proc_fdinfo(), allowsEmpty: true,
                size: { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0) },
                fill: { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
            )
        } catch where Self.invisible(error) {
            return []
        }
        var sockets: [OllamaListeningSocket] = []
        for fd in fds where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let infoSize = Int32(MemoryLayout<socket_fdinfo>.stride)
            errno = 0
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize else {
                // Closed since the list (EBADF) or the process exited: no
                // longer a socket. Anything else cannot be attributed.
                if errno == EBADF || errno == ESRCH { continue }
                throw OllamaServerInspectionError.call("PROC_PIDFDSOCKETINFO", errno)
            }
            let socket = info.psi
            guard socket.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = socket.soi_proto.pri_tcp
            guard tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }
            // insi_lport holds the port in network byte order.
            guard UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)) == port else { continue }
            var local = tcp.tcpsi_ini.insi_laddr
            let vflag = Int32(tcp.tcpsi_ini.insi_vflag)
            if vflag & INI_IPV6 != 0 {
                let address = withUnsafeBytes(of: &local.ina_6) { Array($0) }
                sockets.append(.ipv6(pid, address, acceptsIPv4: vflag & INI_IPV4 != 0))
            } else if vflag & INI_IPV4 != 0 {
                let address = withUnsafeBytes(of: &local.ina_46.i46a_addr4) { Array($0) }
                sockets.append(.ipv4(pid, address))
            } else {
                throw OllamaServerInspectionError.call("insi_vflag", vflag)
            }
        }
        return sockets
    }

    func startTime(pid: pid_t) throws -> OllamaProcessStart {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            throw OllamaServerInspectionError.call("proc_pidinfo", errno)
        }
        return OllamaProcessStart(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    func executablePath(pid: pid_t) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { throw OllamaServerInspectionError.call("proc_pidpath", errno) }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func environment(pid: pid_t) throws -> [String: String] {
        var argmax: Int32 = 0
        var argmaxSize = MemoryLayout<Int32>.size
        var argmaxMIB: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&argmaxMIB, 2, &argmax, &argmaxSize, nil, 0) == 0, argmax > 0 else {
            throw OllamaServerInspectionError.call("sysctl KERN_ARGMAX", errno)
        }
        var buffer = [UInt8](repeating: 0, count: Int(argmax))
        var size = buffer.count
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else {
            throw OllamaServerInspectionError.call("sysctl KERN_PROCARGS2", errno)
        }
        return try Self.parseProcArgs2(buffer.prefix(size))
    }

    /// `KERN_PROCARGS2` layout: `argc` (Int32, host order), the executable
    /// path, NUL padding, `argc` NUL-terminated arguments, then the
    /// environment as NUL-terminated `KEY=VALUE` strings up to an empty
    /// string or the end (Apple keeps `apple[]` strings after that empty
    /// string; they are ignored). Every read is bounds-checked; a buffer
    /// that does not fit this layout throws. When a key repeats, the first
    /// value wins, as `getenv` does.
    static func parseProcArgs2<Bytes: Collection>(_ input: Bytes) throws -> [String: String]
    where Bytes.Element == UInt8 {
        let bytes = Array(input)
        guard bytes.count >= 4 else { throw OllamaServerInspectionError.malformedArguments }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: Int32.self) }
        guard argc >= 0, argc < 1_000_000 else { throw OllamaServerInspectionError.malformedArguments }
        var index = 4

        func nextString() -> String? {
            guard index < bytes.count, let end = bytes[index...].firstIndex(of: 0) else { return nil }
            let string = String(decoding: bytes[index..<end], as: UTF8.self)
            index = end + 1
            return string
        }

        // Executable path, then its NUL padding.
        guard nextString() != nil else { throw OllamaServerInspectionError.malformedArguments }
        while index < bytes.count, bytes[index] == 0 { index += 1 }
        for _ in 0..<argc {
            guard nextString() != nil else { throw OllamaServerInspectionError.malformedArguments }
        }
        var environment: [String: String] = [:]
        while index < bytes.count {
            guard let entry = nextString() else { break }   // unterminated tail: ignored
            if entry.isEmpty { break }
            guard let equals = entry.firstIndex(of: "="), equals != entry.startIndex else { continue }
            let key = String(entry[..<equals])
            if environment[key] == nil { environment[key] = String(entry[entry.index(after: equals)...]) }
        }
        return environment
    }

    /// Dynamic validation of the running process (the kernel's view of
    /// its code signature, so it is cheap: the binary is not re-hashed)
    /// against an Apple-anchored Developer ID requirement for the team.
    func isSigned(pid: pid_t, teamIdentifier: String) throws -> Bool {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            throw OllamaServerInspectionError.call("SecCodeCopyGuestWithAttributes", pid)
        }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            throw OllamaServerInspectionError.call("SecRequirementCreateWithString", 0)
        }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
