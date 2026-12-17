import Foundation

/// One manual note as the hub returns it (docs/hub-api.md §2a).
public struct HubNote: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var device: HubDevice
    public var title: String?
    public var body: String
    public var preview: String
    /// ISO 8601, as sent; `createdAt` parses it.
    public var created: String
    /// ISO 8601, as sent; `updatedAt` parses it.
    public var updated: String
    public var revision: Int
    /// `true` for a tombstone returned after `DELETE /v1/notes/{id}`.
    public var deleted: Bool

    public init(
        id: String, name: String, device: HubDevice, title: String? = nil, body: String = "",
        preview: String = "", created: String, updated: String, revision: Int, deleted: Bool = false
    ) {
        self.id = id
        self.name = name
        self.device = device
        self.title = title
        self.body = body
        self.preview = preview
        self.created = created
        self.updated = updated
        self.revision = revision
        self.deleted = deleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        device = try c.decode(HubDevice.self, forKey: .device)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        preview = try c.decodeIfPresent(String.self, forKey: .preview) ?? ""
        created = try c.decode(String.self, forKey: .created)
        updated = try c.decode(String.self, forKey: .updated)
        revision = try c.decode(Int.self, forKey: .revision)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }

    public var createdAt: Date? { HubTime.parse(created) }
    public var updatedAt: Date? { HubTime.parse(updated) }
}

/// `GET /v1/notes`: notes in ascending revision order, the hub's current
/// counter, and the id of the hub's catalog.
public struct HubNoteList: Codable, Equatable, Sendable {
    public var notes: [HubNote]
    public var revision: Int
    /// Changes when the hub rebuilds its catalog. Nil from a hub that
    /// doesn't send it, which means unknown, not changed.
    public var catalog: String?

    public init(notes: [HubNote], revision: Int, catalog: String? = nil) {
        self.notes = notes
        self.revision = revision
        self.catalog = catalog
    }
}

/// `PUT /v1/notes/{id}`'s body. `title` is always encoded (as `null` when
/// nil) so clearing a title on update clears it on the hub.
public struct HubNoteUpsert: Codable, Equatable, Sendable {
    public var title: String?
    public var body: String
    public var created: String?
    public var device: HubDevice?

    enum CodingKeys: String, CodingKey {
        case title, body, created, device
    }

    public init(title: String? = nil, body: String, created: String? = nil, device: HubDevice? = nil) {
        self.title = title
        self.body = body
        self.created = created
        self.device = device
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let title {
            try c.encode(title, forKey: .title)
        } else {
            try c.encodeNil(forKey: .title)
        }
        try c.encode(body, forKey: .body)
        try c.encodeIfPresent(created, forKey: .created)
        try c.encodeIfPresent(device, forKey: .device)
    }
}

/// Note title, emptiness, and preview rules matching the hub contract
/// (docs/hub-api.md §2a, `PUT /v1/notes/{id}`).
public enum NoteTitle {
    public static let maxTitleLength = 200

    public enum TitleProblem: Equatable, Sendable {
        case tooLong
        /// A line break or other control character.
        case controlCharacter
    }

    /// Trims leading and trailing white space and line breaks; returns nil
    /// when empty.
    public static func trimmedTitle(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Why the hub would refuse `raw` as a note title, or nil. An empty title
    /// is valid (untitled note).
    public static func titleProblem(_ raw: String) -> TitleProblem? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.unicodeScalars.contains(where: isRefused) { return .controlCharacter }
        if trimmed.count > maxTitleLength { return .tooLong }
        return nil
    }

    /// Whether both trimmed title and trimmed body are empty, which the hub
    /// refuses with `empty_note`.
    public static func isEmpty(title: String, body: String) -> Bool {
        trimmedTitle(title) == nil && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The first 200 characters of `body` with runs of white space and line
    /// breaks collapsed to single spaces and trimmed.
    public static func preview(of body: String) -> String {
        let collapsed = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(collapsed.prefix(200))
    }

    /// The hub's rule: control characters (category Cc) and Unicode line /
    /// paragraph separators (U+2028, U+2029). Format characters (Cf, such as
    /// the zero-width joiner in emoji) are allowed.
    private static func isRefused(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control || scalar.value == 0x2028 || scalar.value == 0x2029
    }
}
