import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Shared POSIX safe-I/O helpers used across PhotoCullCore.
enum PosixIO {
    /// Write all bytes to `fd`, retrying on `EINTR` and refusing zero-byte progress.
    static func writeAll(fd: Int32, bytes: UnsafeRawBufferPointer, action: String) throws {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return }
        var offset = 0
        while offset < bytes.count {
            let n = write(fd, base.advanced(by: offset), bytes.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw finalizePOSIX("write \(action)")
            }
            guard n > 0 else {
                throw FinalizeSafetyError("Short write: \(action)")
            }
            offset += n
        }
    }

    static func writeAll(fd: Int32, data: Data, action: String) throws {
        try data.withUnsafeBytes { bytes in
            try writeAll(fd: fd, bytes: bytes, action: action)
        }
    }

    /// Read all bytes from `fd` up to `maxBytes`, retrying on `EINTR`.
    static func readAll(fd: Int32, maxBytes: Int, action: String) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw finalizePOSIX("read \(action)")
            }
            if n == 0 { break }
            if data.count + n > maxBytes {
                throw FinalizeSafetyError("File exceeds maximum size (\(maxBytes) bytes): \(action)")
            }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }

    /// Flush file or directory descriptor metadata/data to disk.
    static func fsyncFD(_ fd: Int32, action: String) throws {
        if fsync(fd) != 0 {
            throw finalizePOSIX("fsync \(action)")
        }
    }

    /// Stream-compare two open regular file descriptors for byte-for-byte equality.
    static func filesIdentical(fdA: Int32, fdB: Int32) throws -> Bool {
        var bufA = [UInt8](repeating: 0, count: 64 * 1024)
        var bufB = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            var countA = 0
            while countA < bufA.count {
                let n = bufA.withUnsafeMutableBytes {
                    read(fdA, $0.baseAddress!.advanced(by: countA), $0.count - countA)
                }
                if n < 0 { if errno == EINTR { continue }; throw finalizePOSIX("read comparison A") }
                if n == 0 { break }
                countA += n
            }
            var countB = 0
            while countB < bufB.count {
                let n = bufB.withUnsafeMutableBytes {
                    read(fdB, $0.baseAddress!.advanced(by: countB), $0.count - countB)
                }
                if n < 0 { if errno == EINTR { continue }; throw finalizePOSIX("read comparison B") }
                if n == 0 { break }
                countB += n
            }
            if countA != countB { return false }
            if countA == 0 { return true }
            let equal = bufA.withUnsafeBytes { ptrA in
                bufB.withUnsafeBytes { ptrB in
                    memcmp(ptrA.baseAddress!, ptrB.baseAddress!, countA) == 0
                }
            }
            if !equal { return false }
        }
    }
}

extension FinalizeDirectory {
    /// Lists direct entry names (excluding `.` and `..`) through this pinned descriptor.
    func entryNames() throws -> [String] {
        let dirFD = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw finalizePOSIX("open directory \(currentPath)") }
        guard let stream = fdopendir(dirFD) else {
            let code = errno
            close(dirFD)
            throw finalizePOSIX("fdopendir \(currentPath)", code: code)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw finalizePOSIX("readdir \(currentPath)") }
                return names
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
            }
            if name == "." || name == ".." { continue }
            names.append(name)
        }
    }

    /// Reads a regular, non-symlink file relative to this pinned descriptor.
    func readRegular(_ name: String, maxBytes: Int) throws -> Data {
        try Self.basename(name)
        var before = stat()
        guard fstatat(fd, name, &before, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw finalizePOSIX("stat \(currentPath)/\(name)")
        }
        guard before.st_mode & S_IFMT == S_IFREG else {
            throw FinalizeSafetyError("Not a regular file: \(currentPath)/\(name)")
        }
        if Int64(before.st_size) > Int64(maxBytes) {
            throw FinalizeSafetyError("File exceeds maximum size (\(maxBytes) bytes): \(currentPath)/\(name)")
        }
        let fileFD = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileFD >= 0 else { throw finalizePOSIX("open \(currentPath)/\(name)") }
        defer { close(fileFD) }
        var opened = stat()
        guard fstat(fileFD, &opened) == 0,
              opened.st_mode & S_IFMT == S_IFREG,
              FinalizeIdentity(before).sameObject(FinalizeIdentity(opened)) else {
            throw FinalizeSafetyError("File replaced while opening: \(currentPath)/\(name)")
        }
        return try PosixIO.readAll(fd: fileFD, maxBytes: maxBytes, action: "\(currentPath)/\(name)")
    }

    /// Atomically writes `data` to `name` inside this pinned directory via a unique temp file + `renameat`.
    func writeAtomic(_ name: String, data: Data, mode: mode_t = 0o600, durable: Bool = true) throws {
        try Self.basename(name)
        let tmp = ".tmp-\(UUID().uuidString)"
        let fileFD = openat(fd, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fileFD >= 0 else { throw finalizePOSIX("create \(currentPath)/\(tmp)") }
        var promoted = false
        defer {
            if !promoted { _ = unlinkat(fd, tmp, 0) }
        }
        do {
            try PosixIO.writeAll(fd: fileFD, data: data, action: "\(currentPath)/\(name)")
            if durable {
                try PosixIO.fsyncFD(fileFD, action: "\(currentPath)/\(name)")
            }
            close(fileFD)
        } catch {
            close(fileFD)
            throw error
        }
        guard renameat(fd, tmp, fd, name) == 0 else {
            throw finalizePOSIX("rename \(currentPath)/\(tmp) -> \(name)")
        }
        promoted = true
        if durable {
            try PosixIO.fsyncFD(fd, action: "directory \(currentPath)")
        }
    }
}
