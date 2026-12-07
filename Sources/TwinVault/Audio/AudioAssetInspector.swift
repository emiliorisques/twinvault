import AVFoundation
import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

protocol AudioAssetInspecting: Sendable {
    func metadata(
        for recording: AudioRecordingReference,
        in audioDirectory: URL
    ) async throws -> AudioAssetMetadata
}

actor LocalAudioAssetInspector: AudioAssetInspecting {
    private let fileManager: FileManager
    /// Runs after the hash and before the final identity check. Tests use
    /// it to change the file while it is being inspected.
    private let afterHashing: (@Sendable (URL) -> Void)?

    init(fileManager: FileManager = .default, afterHashing: (@Sendable (URL) -> Void)? = nil) {
        self.fileManager = fileManager
        self.afterHashing = afterHashing
    }

    func metadata(
        for recording: AudioRecordingReference,
        in audioDirectory: URL
    ) async throws -> AudioAssetMetadata {
        let root = audioDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let url = root
            .appending(path: recording.relativePath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        guard url.deletingLastPathComponent().path == root.path else {
            throw AudioAssetInspectionError.unsafePath
        }
        guard fileManager.fileExists(atPath: url.path) else {
            throw AudioAssetInspectionError.fileMissing
        }

        // The hash is read through one descriptor, and the file's identity
        // (device, inode, size, modification time) is checked before and
        // after: if the file was replaced or written meanwhile, the metadata
        // would not describe one consistent file, so none is returned.
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == ENOENT ? AudioAssetInspectionError.fileMissing : AudioAssetInspectionError.unsafePath
        }
        defer { close(descriptor) }
        let before = try Self.identity(of: descriptor)
        guard before.isRegularFile else { throw AudioAssetInspectionError.unsafePath }

        let audio = try AVAudioFile(forReading: url)
        let sampleRate = audio.fileFormat.sampleRate
        guard sampleRate > 0 else { throw AudioAssetInspectionError.durationUnavailable }
        let duration = TimeInterval(audio.length) / sampleRate
        let hash = try sha256(of: descriptor)
        afterHashing?(url)

        var pathInfo = stat()
        guard try Self.identity(of: descriptor) == before,
              lstat(url.path, &pathInfo) == 0,
              FileIdentity(pathInfo) == before else {
            throw AudioAssetInspectionError.changedDuringInspection
        }

        return AudioAssetMetadata(
            sha256: hash,
            mimeType: Self.mimeType(forExtension: url.pathExtension),
            byteSize: before.size,
            duration: duration
        )
    }

    private struct FileIdentity: Equatable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let isRegularFile: Bool

        init(_ info: stat) {
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            isRegularFile = (info.st_mode & S_IFMT) == S_IFREG
        }
    }

    private static func identity(of descriptor: Int32) throws -> FileIdentity {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw AudioAssetInspectionError.sizeUnavailable }
        return FileIdentity(info)
    }

    /// MIME types of the audio formats TwinVault writes, fixed so the
    /// stored metadata does not depend on which apps on this Mac claim an
    /// extension in Launch Services (a test failed on another machine where
    /// «wav» did not resolve to an audio type). Values equal what a standard
    /// macOS reports, so metadata stored before stays identical. Other
    /// extensions still ask UTType.
    static let knownAudioMIMETypes: [String: String] = [
        "m4a": "audio/x-m4a",
        "wav": "audio/vnd.wave",
        "aac": "audio/aac",
        "mp3": "audio/mpeg",
        "caf": "audio/x-caf"
    ]

    static func mimeType(forExtension pathExtension: String) -> String {
        knownAudioMIMETypes[pathExtension.lowercased()]
            ?? UTType(filenameExtension: pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
    }

    private func sha256(of descriptor: Int32) throws -> String {
        guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw AudioAssetInspectionError.sizeUnavailable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: 1_048_576) ?? Data()
            guard !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum AudioAssetInspectionError: Error, Equatable, LocalizedError {
    case unsafePath
    case fileMissing
    case sizeUnavailable
    case durationUnavailable
    case changedDuringInspection

    var errorDescription: String? {
        switch self {
        case .unsafePath: "The audio reference points outside the local vault."
        case .fileMissing: "The finalized local audio file is missing."
        case .sizeUnavailable: "The local audio file size is unavailable."
        case .durationUnavailable: "The local audio duration is unavailable."
        case .changedDuringInspection: "The local audio file changed while it was being checked; nothing was recorded. Try again."
        }
    }
}
