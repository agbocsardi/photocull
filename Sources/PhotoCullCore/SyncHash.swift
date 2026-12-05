import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// SyncHash.swift — SHA-256 for Mac → server sync (docs/REMOTE-CULL.md §7).
// CryptoKit on macOS, swift-crypto's identical API on Linux.

public enum SyncHash {
    /// Lowercase hex SHA-256 of `data`.
    public static func hex(_ data: Data) -> String {
        hexString(SHA256.hash(data: data))
    }

    /// Identity of a regular non-symlink file: a cached hash is reusable only
    /// while this stamp matches, including inode and change time.
    public struct FileStamp: Codable, Equatable, Sendable {
        public let size: Int64
        public let mtimeNs: Int64
        private let device: UInt64, inode: UInt64
        private let changedSeconds: Int64, changedNanos: Int64

        init(_ st: stat) {
            size = Int64(st.st_size)
            let time = PreviewStore.modificationTime(st)
            mtimeNs = max(time.seconds, 0) &* 1_000_000_000 &+ max(time.nanos, 0)
            device = UInt64(truncatingIfNeeded: st.st_dev)
            inode = UInt64(st.st_ino)
            #if canImport(Darwin)
            changedSeconds = Int64(st.st_ctimespec.tv_sec)
            changedNanos = Int64(st.st_ctimespec.tv_nsec)
            #else
            changedSeconds = Int64(st.st_ctim.tv_sec)
            changedNanos = Int64(st.st_ctim.tv_nsec)
            #endif
        }
    }

    public static func stamp(fileAt path: String) throws -> FileStamp {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw finalizePOSIX("stat \(path)") }
        guard info.st_mode & S_IFMT == S_IFREG else { throw FinalizeSafetyError("Not a regular file: \(path)") }
        return FileStamp(info)
    }

    /// Lowercase hex SHA-256 of a regular file, streamed in 1 MiB reads so a
    /// RAW never sits in memory. Symlinks are refused.
    public static func hex(fileAt path: String) throws -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw finalizePOSIX("open \(path)") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw FinalizeSafetyError("Not a regular file: \(path)")
        }
        return try hex(fd: fd)
    }

    static func hex(fd: Int32) throws -> String {
        guard lseek(fd, 0, SEEK_SET) == 0 else { throw finalizePOSIX("seek for SHA-256") }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            try Task.checkCancellation()
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { if errno == EINTR { continue }; throw finalizePOSIX("read for SHA-256") }
            if count == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
        }
        return hexString(hasher.finalize())
    }

    /// 64 lowercase hex digits.
    public static func isValid(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func hexString(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
