import Foundation
import Security

enum CullError: LocalizedError {
    case message(String)
    case server(Int)
    var errorDescription: String? {
        switch self {
        case .message(let text): text
        case .server(401): "Pairing expired. Paste a fresh link from the same server to reconnect."
        case .server(409): "The server is busy. Pending changes will retry automatically."
        case .server(410): "This session was finalized on the server."
        case .server(let code): "The server could not complete the request (\(code))."
        }
    }
}

struct Pairing: Codable, Equatable, Sendable {
    let origin: URL
    let token: String

    init(link: String) throws {
        guard var parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.query == nil,
              ["", "/"].contains(parts.path), let fragment = parts.fragment,
              fragment.hasPrefix("token="), fragment.count > 6,
              fragment.dropFirst(6).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) })
        else { throw CullError.message("Use the complete HTTPS pairing link, including #token=…") }
        parts.fragment = nil
        parts.path = "/"
        guard let url = parts.url else { throw CullError.message("Check your server address.") }
        origin = url
        token = String(fragment.dropFirst(6))
    }

    func request(_ path: String, data: Data? = nil) throws -> URLRequest {
        guard path.hasPrefix("/api/"), let url = URL(string: path, relativeTo: origin)?.absoluteURL,
              url.scheme == origin.scheme, url.host == origin.host, url.port == origin.port,
              url.path.hasPrefix("/api/"), url.user == nil, url.password == nil
        else { throw CullError.message("Unexpected server path.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let data {
            request.httpMethod = "POST"
            request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }
}

enum Keychain {
    private static var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.photocull.mobile", kSecAttrAccount as String: "pairing"]
    }

    static func read() throws -> Pairing? {
        var query = key
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw CullError.message("Unlock your device to read the saved pairing.")
        }
        return try JSONDecoder().decode(Pairing.self, from: data)
    }

    static func save(_ pairing: Pairing?) throws {
        let status: OSStatus
        if let pairing {
            let attributes: [String: Any] = [
                kSecValueData as String: try JSONEncoder().encode(pairing),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]
            let update = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
            status = update == errSecItemNotFound
                ? SecItemAdd(key.merging(attributes) { $1 } as CFDictionary, nil) : update
        } else {
            status = SecItemDelete(key as CFDictionary)
            if status == errSecItemNotFound { return }
        }
        guard status == errSecSuccess else { throw CullError.message("Couldn’t update the saved pairing.") }
    }
}

struct Edit: Codable, Equatable, Sendable {
    let session: String
    let stem: String
    let field: String
    let at: Int64
    var decision: DecisionValue?
    var rotation: Int?
    var tilt: Double?
    var crop: CropRect?

    func apply(to photo: inout SessionPhoto) {
        if let decision { photo.decision = decision }
        if let rotation { photo.rotation = rotation }
        if let tilt { photo.tilt = tilt }
        if field == "crop" { photo.crop = crop }
    }

    struct Wire: Encodable {
        let edit: Edit
        enum CodingKeys: CodingKey { case stem, field, at, value }
        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(edit.stem, forKey: .stem)
            try fields.encode(edit.field, forKey: .field)
            try fields.encode(edit.at, forKey: .at)
            if let decision = edit.decision { try fields.encode(decision, forKey: .value) }
            else if let rotation = edit.rotation { try fields.encode(rotation, forKey: .value) }
            else if let tilt = edit.tilt { try fields.encode(tilt, forKey: .value) }
            else { try fields.encode(edit.crop, forKey: .value) }
        }
    }
}

struct Outbox: Codable {
    private(set) var changes: [Edit] = []
    private var last: Int64 = 0

    mutating func enqueue(_ value: SessionChange.Value, session: String, stem: String,
                          now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        last = max(last + 1, now)
        func edit(_ field: String) -> Edit { Edit(session: session, stem: stem, field: field, at: last) }
        var change: Edit
        switch value {
        case .decision(let mark): change = edit("decision"); change.decision = mark
        case .rotation(let turns): change = edit("rotation"); change.rotation = turns
        case .crop(let crop): change = edit("crop"); change.crop = crop
        case .tilt(let degrees): change = edit("tilt"); change.tilt = degrees
        }
        changes.removeAll { $0.session == session && $0.stem == stem && $0.field == change.field }
        changes.append(change)
    }

    mutating func acknowledge(_ sent: [Edit]) {
        let stamps = Set(sent.map(\.at))
        changes.removeAll { stamps.contains($0.at) }
    }

    func overlay(_ detail: SessionDetail) -> SessionDetail {
        let pending = Dictionary(grouping: changes.filter { $0.session == detail.id }, by: \.stem)
        guard !pending.isEmpty else { return detail }
        var updated = detail
        for index in updated.photos.indices {
            let stem = updated.photos[index].stem
            for edit in pending[stem] ?? [] { edit.apply(to: &updated.photos[index]) }
        }
        return updated
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct Server: Sendable {
    let pairing: Pairing
    let transport: URLSession

    init(pairing: Pairing, transport: URLSession? = nil) {
        self.pairing = pairing
        self.transport = transport ?? URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    }

    func fetch(_ path: String, body: Data? = nil) async throws -> Data {
        let (data, response) = try await transport.data(for: pairing.request(path, data: body))
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard 200..<300 ~= http.statusCode else { throw CullError.server(http.statusCode) }
        return data
    }

    func connect() async throws -> HealthResponse {
        let health = try JSONDecoder().decode(HealthResponse.self, from: await fetch("/api/health"))
        guard health.ok, health.api == 2 else { throw CullError.message("This server needs PhotoCull API v2.") }
        return health
    }

    func sessions() async throws -> [SessionSummary] {
        try JSONDecoder().decode(SessionsResponse.self, from: await fetch("/api/sessions")).sessions
    }

    func finalize(reviewed: SessionDetail) async throws -> SessionSummary {
        guard reviewed.readyToFinalize else { throw CullError.message("Finish deciding this session first.") }
        let current = try await session(reviewed.id)
        guard current == reviewed else { throw CullError.message("The session changed. Review it again before finalizing.") }
        struct Approval: Encodable { let confirm = true; let rev: Int64 }
        let body = try JSONEncoder().encode(Approval(rev: reviewed.rev))
        let result = try await fetch("/api/sessions/\(reviewed.id)/finalize", body: body)
        return try JSONDecoder().decode(SessionSummary.self, from: result)
    }

    func session(_ id: String, changes: [Edit] = []) async throws -> SessionDetail {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else {
            throw CullError.message("Invalid session ID.")
        }
        let body = changes.isEmpty ? nil : try JSONEncoder().encode(["changes": changes.map(Edit.Wire.init)])
        let data = try await fetch("/api/sessions/\(id)" + (changes.isEmpty ? "" : "/changes"), body: body)
        let detail = try JSONDecoder().decode(SessionDetail.self, from: data)
        guard detail.id == id else { throw CullError.message("The server returned a different session.") }
        return detail
    }
}

extension SessionDetail {
    var readyToFinalize: Bool {
        status == "open" && !photos.isEmpty && photos.allSatisfy { $0.decision != .undecided }
    }
}
