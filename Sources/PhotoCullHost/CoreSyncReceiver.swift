import Foundation
import PhotoCullCore
import PhotoCullServer

// CoreSyncReceiver.swift — the `/api/sync` side of a host that accepts a Mac's
// library (docs/REMOTE-CULL.md §7). Only photocull-serve installs it; the Mac
// app's embedded API has no receiver, so its upload routes do not exist.
//
// Blocking file I/O throughout, like CoreCullBackend: the server awaits it
// from its own tasks.

public struct CoreSyncReceiver: SyncReceiver {
    public let cfg: PCConfig

    public init(cfg: PCConfig) {
        self.cfg = cfg
    }

    public var maxFileBytes: Int64 { SyncStore.maxFileBytes }
    public var maxPreviewBytes: Int { SyncStore.maxPreviewBytes }
    public var maxEditBytes: Int { SyncStore.maxEditBytes }
    public var maxManifestBytes: Int { SyncStore.maxManifestBytes }

    public func saveManifest(date: String, body: Data) async throws -> SyncStatusResponse {
        let manifest: SyncManifest
        do {
            manifest = try JSONDecoder().decode(SyncManifest.self, from: body)
        } catch {
            throw CullBackendError.badRequest("invalid manifest JSON")
        }
        return try mapped { Self.response(try SyncStore.saveManifest(manifest, cfg: cfg, date: date)) }
    }

    public func status(date: String) async throws -> SyncStatusResponse {
        try mapped { Self.response(try SyncStore.state(cfg: cfg, date: date)) }
    }

    public func storePreview(date: String, stem: String, jpeg: Data) async throws {
        try mapped { try SyncStore.storePreview(jpeg, cfg: cfg, date: date, stem: stem) }
    }

    public func storeEdit(date: String, stem: String, jpeg: Data, renderedRotation: Int?) async throws {
        try mapped {
            try SyncStore.storeEdit(jpeg, cfg: cfg, date: date, stem: stem, renderedRotation: renderedRotation)
        }
    }

    public func withdrawEdit(date: String, stem: String) async throws {
        try mapped { try SyncStore.withdrawEdit(cfg: cfg, date: date, stem: stem) }
    }

    public func beginUpload(date: String, name: String, offset: Int64) async throws -> any SyncUploadSink {
        try mapped { Sink(upload: try SyncStore.beginUpload(cfg: cfg, date: date, name: name, offset: offset)) }
    }

    // MARK: - Mapping

    private final class Sink: SyncUploadSink {
        let upload: SyncUpload
        init(upload: SyncUpload) { self.upload = upload }

        func write(_ bytes: UnsafeRawBufferPointer) throws {
            try mapped { try upload.write(bytes) }
        }

        func finish() throws -> SyncFileStatus {
            try mapped { CoreSyncReceiver.status(try upload.finish()) }
        }
    }

    static func status(_ file: SyncFileState) -> SyncFileStatus {
        SyncFileStatus(name: file.name, state: file.state.rawValue, received: file.received)
    }

    static func response(_ state: SyncSessionState) -> SyncStatusResponse {
        SyncStatusResponse(date: state.date, previews: state.previews, edits: state.edits,
                           files: state.files.map(status))
    }
}

/// `SyncError` → the contract's status codes.
private func mapped<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as SyncError {
        switch error {
        case .badRequest(let message): throw CullBackendError.badRequest(message)
        case .notFound(let message): throw CullBackendError.notFound(message)
        case .conflict(let message): throw CullBackendError.locked(message)
        case .finalized(let message): throw CullBackendError.finalized(message)
        case .hashMismatch(let message): throw SyncReceiverError.hashMismatch(message)
        case .tooLarge(let message): throw SyncReceiverError.tooLarge(message)
        case .failure(let message): throw CullBackendError.failure(message)
        }
    }
}
