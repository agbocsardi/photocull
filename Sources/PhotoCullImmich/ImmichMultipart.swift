import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// ImmichMultipart.swift — one `POST /api/assets` body on disk.
//
// Immich takes the original as a multipart file part, so the envelope and the
// file bytes are written to a single private temporary file that URLSession
// streams from. Reads are 1 MiB, so memory stays bounded whatever the RAW's
// size, and the SHA-1 Immich dedupes by is computed in the same pass.

enum ImmichMultipart {
    /// A complete multipart body plus what the request needs to describe it.
    struct Body {
        /// Private folder to remove once the upload is over.
        let folder: URL
        let file: URL
        /// Base64 SHA-1 of the bytes — the format Immich's `x-immich-checksum` takes.
        let sha1Base64: String
    }

    /// Writes `<dir>/photocull-immich-<uuid>/body`: the form fields, the file's
    /// bytes, then the closing boundary. `dir` is the client's spool directory:
    /// the system temp directory unless the caller passed a disk-backed one.
    ///
    /// `filename` is the name Immich stores the asset under; nil keeps the
    /// source file's own name (an edited keeper is sent under its original
    /// JPG's name, §10).
    static func spool(fileAt source: URL, filename: String? = nil, boundary: String,
                      createdAt: String, modifiedAt: String,
                      in dir: URL = FileManager.default.temporaryDirectory) throws -> Body {
        let folder = dir
            .appendingPathComponent("photocull-immich-\(UUID().uuidString)", isDirectory: true)
        do {
            // 0700: the body holds photo bytes until the request has read it.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            return try write(fileAt: source, name: filename ?? source.lastPathComponent,
                             into: folder, boundary: boundary,
                             createdAt: createdAt, modifiedAt: modifiedAt)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            // Disk-full, I/O errors and a truncated source arrive as POSIX or
            // Cocoa errors; keep them inside `ImmichError` for the caller. Only
            // the file's own name is quoted, never anything secret.
            if error is ImmichError || error is CancellationError { throw error }
            throw ImmichError.file("cannot prepare \(source.lastPathComponent) for upload: "
                + error.localizedDescription)
        }
    }

    private static func write(fileAt source: URL, name: String, into folder: URL, boundary: String,
                              createdAt: String, modifiedAt: String) throws -> Body {
        let target = folder.appendingPathComponent("body")
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw ImmichError.file("cannot create a temporary upload file")
        }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: source)
        } catch {
            throw ImmichError.file("cannot read \(source.lastPathComponent): \(error.localizedDescription)")
        }
        defer { try? input.close() }

        var hasher = Insecure.SHA1()
        func append(_ text: String) throws {
            try output.write(contentsOf: Data(text.utf8))
        }

        for (field, value) in [("filename", quoted(name)),
                               ("fileCreatedAt", createdAt), ("fileModifiedAt", modifiedAt)] {
            try append("--\(boundary)\r\n")
            try append("Content-Disposition: form-data; name=\"\(field)\"\r\n\r\n")
            try append("\(value)\r\n")
        }
        try append("--\(boundary)\r\n")
        try append("Content-Disposition: form-data; name=\"assetData\";"
            + " filename=\"\(quoted(name))\"\r\n")
        try append("Content-Type: application/octet-stream\r\n\r\n")

        while true {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        try append("\r\n--\(boundary)--\r\n")

        let digest = Data(hasher.finalize())
        return Body(folder: folder, file: target, sha1Base64: digest.base64EncodedString())
    }

    /// Header-safe quoted filename: no CR/LF (header injection), escaped `"` and `\`.
    private static func quoted(_ filename: String) -> String {
        filename.filter { $0 != "\r" && $0 != "\n" }
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
