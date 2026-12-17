import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The hub's address as the user types it: "mac.tailnet.ts.net:8090" means
/// HTTPS, since that's what `tailscale serve` publishes.
public enum HubAddress {
    public static func parse(_ text: String) -> URL? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "https://" + s }
        guard var c = URLComponents(string: s),
            let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
            let host = c.host, !host.isEmpty
        else { return nil }
        c.scheme = scheme
        while c.path.hasSuffix("/") { c.path.removeLast() }
        c.query = nil
        c.fragment = nil
        return c.url
    }
}

/// Requests for each endpoint the app uses, built without touching the
/// network so tests can check them.
public struct HubAPI: Sendable {
    /// The contract's maximum page, sent explicitly so a full page is known.
    public static let pageLimit = 500

    public var base: URL

    public init(base: URL) {
        self.base = base
    }

    public func health() -> URLRequest {
        request("health")
    }

    /// The body is the raw file, sent from disk by the caller.
    public func upload(sessionID: String, file: String) -> URLRequest {
        var r = request("v1/uploads/\(sessionID)/\(file)", method: "PUT")
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return r
    }

    /// The body is `HubCommit.body(...)`, sent from a file so the request can
    /// run in a background session.
    public func commit() -> URLRequest {
        var r = request("v1/sessions", method: "POST")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return r
    }

    public func sessions(after revision: Int, limit: Int = HubAPI.pageLimit) -> URLRequest {
        request(
            "v1/sessions",
            query: [URLQueryItem(name: "after", value: String(revision)), URLQueryItem(name: "limit", value: String(limit))])
    }

    public func session(id: String) -> URLRequest {
        request("v1/sessions/\(id)")
    }

    public func transcript(id: String) -> URLRequest {
        request("v1/sessions/\(id)/transcript")
    }

    public func speakers(id: String) -> URLRequest {
        request("v1/sessions/\(id)/speakers")
    }

    /// Replaces every name of the session's speakers. `names` goes as given;
    /// `SpeakerName.names(_:)` makes it from what the user typed.
    public func setSpeakers(id: String, names: [String: String]) -> URLRequest {
        var r = request("v1/sessions/\(id)/speakers", method: "PUT")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        r.httpBody = try? encoder.encode(["names": names])
        return r
    }

    public func people() -> URLRequest {
        request("v1/people")
    }

    public func notes(after revision: Int, limit: Int = HubAPI.pageLimit) -> URLRequest {
        request(
            "v1/notes",
            query: [URLQueryItem(name: "after", value: String(revision)), URLQueryItem(name: "limit", value: String(limit))])
    }

    public func note(id: String) -> URLRequest {
        request("v1/notes/\(id)")
    }

    public func putNote(id: String, upsert: HubNoteUpsert) -> URLRequest {
        var r = request("v1/notes/\(id)", method: "PUT")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        r.httpBody = try? encoder.encode(upsert)
        return r
    }

    public func deleteNote(id: String) -> URLRequest {
        request("v1/notes/\(id)", method: "DELETE")
    }

    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = []) -> URLRequest {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.path = c.path + "/" + path
        c.queryItems = query.isEmpty ? nil : query
        var r = URLRequest(url: c.url!)
        r.httpMethod = method
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }
}

/// `POST /v1/sessions`'s body.
public struct HubCommit: Sendable {
    public struct File: Codable, Hashable, Sendable {
        public var name: String
        public var bytes: Int64

        public init(name: String, bytes: Int64) {
            self.name = name
            self.bytes = bytes
        }
    }

    public enum BodyError: Error { case metaIsNotAnObject }

    private struct Head: Encodable {
        var id: String
        var name: String
        var device: HubDevice
        var files: [File]
    }

    /// `meta` goes in as the bytes of meta.json, unchanged: the contract asks
    /// for the file as written, and decoding it here would drop the fields
    /// this app doesn't model.
    public static func body(id: String, name: String, device: HubDevice, files: [File], meta: Data) throws -> Data {
        guard (try? JSONSerialization.jsonObject(with: meta)) is [String: Any] else { throw BodyError.metaIsNotAnObject }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var body = try encoder.encode(Head(id: id, name: name, device: device, files: files))
        body.removeLast()  // the closing brace, reopened for "meta"
        body.append(Data(#","meta":"#.utf8))
        body.append(meta)
        body.append(Data("}".utf8))
        return body
    }
}

/// What the hub's answers mean to a client. Anything not listed (a 5xx, a
/// proxy's error page, an unknown code) is `retry`: the protocol is
/// idempotent, so trying the step again later is always safe.
public enum HubResponse {
    public enum Upload: Equatable, Sendable {
        case stored
        /// The session was committed before; commit again to see it.
        case alreadyCommitted
        /// The hub will never take this file; retrying can't help.
        case rejected(String)
        case retry
    }

    public enum Commit: Equatable, Sendable {
        case committed(HubSession)
        case missing([String])
        case rejected(String)
        case retry
    }

    public enum SpeakerNames: Equatable, Sendable {
        case saved(HubSession)
        /// Labels the hub's transcript doesn't have.
        case unknownSpeakers([String])
        /// A name is too long or has a line break or control character.
        case badName
        /// The session isn't transcribed yet.
        case notReady
        /// Another refusal, with the hub's message or code.
        case rejected(String)
        /// Anything else: a 5xx, a proxy's page, a 200 without the session.
        case failed(status: Int)
    }

    public enum Health: Equatable, Sendable {
        case ok
        /// Something answered, but not a Quill hub.
        case notAHub
        case failed(status: Int)
    }

    public enum NoteSave: Equatable, Sendable {
        case saved(HubNote)
        /// Title is too long or has a line break or control character.
        case badTitle
        /// Both trimmed title and trimmed body are empty.
        case emptyNote
        /// The note was already deleted on the hub.
        case alreadyDeleted
        /// The hub answered 404 (older hub without `/v1/notes`).
        case unsupported
        /// Another 4xx refusal, with the hub's message or code.
        case rejected(String)
        /// Anything else: a 5xx, a proxy's page, a 200/201 without the note.
        case failed(status: Int)
    }

    public enum NoteDelete: Equatable, Sendable {
        case deleted(HubNote)
        case notFound
        case unsupported
        case failed(status: Int)
    }

    /// A 200 counts only when the hub says it stored this file at this
    /// size: anything at a wrong address can answer 200.
    public static func upload(status: Int, body: Data, file: String, bytes: Int64) -> Upload {
        if status == 200 {
            guard let receipt = try? JSONDecoder().decode(HubUploadReceipt.self, from: body),
                receipt.file == file, receipt.bytes == bytes
            else { return .retry }
            return .stored
        }
        let error = try? JSONDecoder().decode(HubErrorBody.self, from: body)
        switch (status, error?.error) {
        case (409, "already_committed"): return .alreadyCommitted
        case (400, let code?): return .rejected(error?.message ?? code)
        default: return .retry
        }
    }

    /// A 200 or 201 counts only with the committed session in the body:
    /// marking a recording sent lets its audio be deleted later, so a stray
    /// 200 from something that isn't the hub must not do it.
    public static func commit(status: Int, body: Data, sessionID: String) -> Commit {
        if status == 200 || status == 201 {
            guard let session = try? JSONDecoder().decode(HubSession.self, from: body),
                session.id.caseInsensitiveCompare(sessionID) == .orderedSame
            else { return .retry }
            return .committed(session)
        }
        let error = try? JSONDecoder().decode(HubErrorBody.self, from: body)
        switch (status, error?.error) {
        case (409, "missing_files"): return .missing(error?.missing ?? [])
        case (400, let code?): return .rejected(error?.message ?? code)
        default: return .retry
        }
    }

    /// `PUT /v1/sessions/{id}/speakers`. A 200 counts only with the
    /// session in the body, since that is what the app shows afterwards.
    public static func speakerNames(status: Int, body: Data, sessionID: String) -> SpeakerNames {
        if status == 200 {
            guard let session = try? JSONDecoder().decode(HubSession.self, from: body),
                session.id.caseInsensitiveCompare(sessionID) == .orderedSame
            else { return .failed(status: status) }
            return .saved(session)
        }
        let error = try? JSONDecoder().decode(HubErrorBody.self, from: body)
        switch (status, error?.error) {
        case (400, "unknown_speaker"): return .unknownSpeakers(error?.unknown ?? [])
        case (400, "bad_name"): return .badName
        case (404, "not_ready"): return .notReady
        case (400..<500, let code?): return .rejected(error?.message ?? code)
        default: return .failed(status: status)
        }
    }

    public static func health(status: Int, body: Data) -> Health {
        guard status == 200 else { return .failed(status: status) }
        guard let health = try? JSONDecoder().decode(HubHealth.self, from: body),
            health.ok, health.service == "quill-hub"
        else { return .notAHub }
        return .ok
    }

    /// `PUT /v1/notes/{id}`. A 200 or 201 counts only with the saved note in
    /// the body matching `noteID`.
    public static func noteSave(status: Int, body: Data, noteID: String) -> NoteSave {
        if status == 200 || status == 201 {
            guard let note = try? JSONDecoder().decode(HubNote.self, from: body),
                note.id.caseInsensitiveCompare(noteID) == .orderedSame
            else { return .failed(status: status) }
            return .saved(note)
        }
        let error = try? JSONDecoder().decode(HubErrorBody.self, from: body)
        switch (status, error?.error) {
        case (400, "bad_title"): return .badTitle
        case (400, "empty_note"): return .emptyNote
        case (409, "already_deleted"): return .alreadyDeleted
        case (404, _): return .unsupported
        case (400..<500, let code?): return .rejected(error?.message ?? code)
        default: return .failed(status: status)
        }
    }

    /// `DELETE /v1/notes/{id}`. A 200 counts only with the deleted tombstone
    /// matching `noteID`; a 404 counts as `notFound` only with the hub's JSON
    /// error body so an older hub or proxy 404 is treated as `unsupported`.
    public static func noteDelete(status: Int, body: Data, noteID: String) -> NoteDelete {
        if status == 200 {
            guard let note = try? JSONDecoder().decode(HubNote.self, from: body),
                note.id.caseInsensitiveCompare(noteID) == .orderedSame,
                note.deleted
            else { return .failed(status: 200) }
            return .deleted(note)
        }
        if status == 404 {
            let error = try? JSONDecoder().decode(HubErrorBody.self, from: body)
            return error?.error == "not_found" ? .notFound : .unsupported
        }
        return .failed(status: status)
    }
}
