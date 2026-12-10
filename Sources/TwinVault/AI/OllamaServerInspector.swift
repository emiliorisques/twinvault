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

/// Reads, on this Mac, which process serves Ollama and how it was started.
/// `DarwinOllamaServerInspector` is the real one; tests use a fake.
protocol OllamaServerInspector: Sendable {
    /// The distinct PIDs with a TCP socket in LISTEN state on `port`, on
    /// any local address. Processes of other users cannot be inspected and
    /// are not listed (they could not share a port with Ollama anyway
    /// unless bound to another address).
    func listeningPIDs(port: UInt16) throws -> [pid_t]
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
}

/// The real inspector, with libproc, sysctl and Security in-process (no
/// child processes). Works for processes of the same user; TwinVault is not
/// sandboxed.
struct DarwinOllamaServerInspector: OllamaServerInspector {
    func listeningPIDs(port: UInt16) throws -> [pid_t] {
        let count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard count > 0 else { throw OllamaServerInspectionError.call("proc_listpids", errno) }
        // Room for processes started meanwhile.
        var pids = [pid_t](repeating: 0, count: Int(count) / MemoryLayout<pid_t>.stride + 64)
        let bytes = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { throw OllamaServerInspectionError.call("proc_listpids", errno) }
        let listed = pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
        return listed.filter { hasListeningSocket(pid: $0, port: port) }.sorted()
    }

    private func hasListeningSocket(pid: pid_t, port: UInt16) -> Bool {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        // Other users' processes and processes that just exited are skipped.
        guard size > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let filled = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return false }
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let infoSize = Int32(MemoryLayout<socket_fdinfo>.stride)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize else { continue }
            let socket = info.psi
            guard socket.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = socket.soi_proto.pri_tcp
            guard tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }
            // insi_lport holds the port in network byte order.
            if UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)) == port { return true }
        }
        return false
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
