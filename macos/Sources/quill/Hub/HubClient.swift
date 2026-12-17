import Foundation

/// The client end of the hub API (docs/hub-api.md), over URLSession.
struct HubClient: Sendable {
    enum Failure: Error, Equatable, CustomStringConvertible {
        /// The host refused the connection (e.g., local hub daemon not listening).
        case connectionRefused(String)
        /// No answer (timeout, dropped connection), malformed reply, or 5xx: try again later.
        case unreachable(String)
        /// The hub refused the request (a 4xx it does not expect a retry
        /// to fix).
        case rejected(code: String, message: String)
        case missingFiles([String])
        case alreadyCommitted

        /// True for transport or server-side failures that may succeed on retry.
        var isTransientUnreachable: Bool {
            switch self {
            case .connectionRefused, .unreachable: return true
            case .rejected, .missingFiles, .alreadyCommitted: return false
            }
        }

        var description: String {
            switch self {
            case .connectionRefused(let why): return "hub not listening: \(why)"
            case .unreachable(let why): return "hub unreachable: \(why)"
            case .rejected(let code, let message): return "hub refused (\(code)): \(message)"
            case .missingFiles(let names): return "hub is missing \(names.joined(separator: ", "))"
            case .alreadyCommitted: return "already committed"
            }
        }
    }

    let base: URL
    var session: URLSession = .shared
    var timeout: TimeInterval = 30

    func health() async throws {
        _ = try await send(request("health"), expect: [200])
    }

    /// Streams the file from disk; a recording is never loaded into memory.
    func upload(_ file: URL, id: String) async throws {
        var request = request("v1/uploads/\(id)/\(file.lastPathComponent)", method: "PUT")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        // Large files take longer than one request timeout to send.
        request.timeoutInterval = max(timeout, 600)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.upload(for: request, fromFile: file)
        } catch {
            throw Self.mapTransportError(error)
        }
        _ = try check(data, response, expect: [200])
    }

    func commit(_ body: Data) async throws -> HubSession {
        var request = request("v1/sessions", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try decode(try await send(request, expect: [200, 201]))
    }

    /// nil when the hub has no such session.
    func session(id: String) async throws -> HubSession? {
        do {
            return try decode(try await send(request("v1/sessions/\(id)"), expect: [200]))
        } catch Failure.rejected(code: "not_found", _) {
            return nil
        }
    }

    /// `transcript` (transcript.json) or `transcript.md`.
    func transcript(id: String, file: String) async throws -> Data {
        try await send(request("v1/sessions/\(id)/\(file)"), expect: [200])
    }

    // MARK: - Notes

    func notes(after: Int64 = 0, limit: Int = 500) async throws -> HubNoteList {
        var components = URLComponents(url: base.appendingPathComponent("v1/notes"), resolvingAgainstBaseURL: true)!
        components.queryItems = [
            URLQueryItem(name: "after", value: String(after)),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        var req = URLRequest(url: components.url!)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        return try decode(try await send(req, expect: [200]))
    }

    /// Fetch every live note across pages (`after = 0` then advancing by last
    /// note's revision while pages are full). Restarts from `after = 0` if the
    /// hub's `catalog` id changes mid-pagination (bounded by `maxCatalogRestarts`)
    /// and guards against non-advancing pages.
    func allLiveNotes(pageSize: Int = 500, maxCatalogRestarts: Int = 3) async throws -> [HubNote] {
        let limit = max(1, min(pageSize, 500))
        var byID: [String: HubNote] = [:]
        var after: Int64 = 0
        var expectedCatalog: String?
        var restarts = 0

        while true {
            let page = try await notes(after: after, limit: limit)
            if let current = expectedCatalog, page.catalog != current {
                restarts += 1
                guard restarts <= maxCatalogRestarts else {
                    throw Failure.unreachable("hub catalog changed too many times during pagination")
                }
                byID.removeAll()
                expectedCatalog = nil
                after = 0
                continue
            }
            expectedCatalog = page.catalog
            for note in page.notes {
                if note.deleted {
                    byID.removeValue(forKey: note.id)
                } else {
                    byID[note.id] = note
                }
            }
            guard page.notes.count >= limit, let last = page.notes.last else { break }
            guard last.revision > after else {
                throw Failure.unreachable("non-advancing page")
            }
            after = last.revision
        }
        return byID.values.sorted { ($0.updated, $0.name) > ($1.updated, $1.name) }
    }

    /// nil when the hub has no live note with `id`.
    func note(id: String) async throws -> HubNote? {
        do {
            return try decode(try await send(request("v1/notes/\(id)"), expect: [200]))
        } catch Failure.rejected(code: "not_found", _) {
            return nil
        }
    }

    func saveNote(
        id: String, title: String?, body: String, created: String? = nil, device: HubDevice? = nil
    ) async throws -> HubNote {
        var req = request("v1/notes/\(id)", method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload = SaveNotePayload(title: title, body: body, created: created, device: device)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        req.httpBody = try encoder.encode(payload)
        return try decode(try await send(req, expect: [200, 201]))
    }

    func deleteNote(id: String) async throws -> HubNote {
        try decode(try await send(request("v1/notes/\(id)", method: "DELETE"), expect: [200]))
    }

    private struct SaveNotePayload: Encodable {
        var title: String?
        var body: String
        var created: String?
        var device: HubDevice?

        enum CodingKeys: String, CodingKey {
            case title, body, created, device
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(title, forKey: .title)
            try c.encode(body, forKey: .body)
            if let created { try c.encode(created, forKey: .created) }
            if let device { try c.encode(device, forKey: .device) }
        }
    }

    // MARK: -

    private func request(_ path: String, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = timeout
        return request
    }

    private func send(_ request: URLRequest, expect: Set<Int>) async throws -> Data {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Self.mapTransportError(error)
        }
        return try check(data, response, expect: expect)
    }

    private static func mapTransportError(_ error: Error) -> Failure {
        if let urlError = error as? URLError,
            urlError.code == .cannotConnectToHost || urlError.code == .cannotFindHost
        {
            return .connectionRefused(urlError.localizedDescription)
        }
        return .unreachable(error.localizedDescription)
    }

    private func check(_ data: Data, _ response: URLResponse, expect: Set<Int>) throws -> Data {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if expect.contains(status) { return data }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = body?["error"] as? String ?? "http_\(status)"
        let message = body?["message"] as? String ?? String(decoding: data.prefix(200), as: UTF8.self)
        switch (status, code) {
        case (409, "missing_files"): throw Failure.missingFiles(body?["missing"] as? [String] ?? [])
        case (409, "already_committed"): throw Failure.alreadyCommitted
        case (400..<500, _): throw Failure.rejected(code: code, message: message)
        default: throw Failure.unreachable("HTTP \(status) \(code)")
        }
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw Failure.unreachable("unexpected answer: \(error)")
        }
    }
}
