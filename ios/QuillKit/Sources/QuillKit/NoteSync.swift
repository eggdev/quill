import Foundation

/// What this iPhone knows of the hub's manual notes: every live note seen so
/// far by id, the revision cursor to ask for changes after, and the catalog
/// those revisions belong to.
public struct HubNoteSyncState: Codable, Equatable, Sendable {
    public var revision: Int
    public var notes: [String: HubNote]
    /// The hub catalog the cursor and notes came from. Nil in a new state,
    /// and in a cache written before the hub sent one.
    public var catalog: String?
    /// Highest tombstone revision seen per note id so an out-of-order older
    /// copy cannot resurrect a deleted note.
    public var deletedRevisions: [String: Int]

    public init(
        revision: Int = 0, notes: [String: HubNote] = [:], catalog: String? = nil,
        deletedRevisions: [String: Int] = [:]
    ) {
        self.revision = revision
        self.notes = notes
        self.catalog = catalog
        self.deletedRevisions = deletedRevisions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(Int.self, forKey: .revision)
        notes = try c.decode([String: HubNote].self, forKey: .notes)
        catalog = try c.decodeIfPresent(String.self, forKey: .catalog)
        deletedRevisions = try c.decodeIfPresent([String: Int].self, forKey: .deletedRevisions) ?? [:]
    }

    /// Takes in one note the hub sent (live or tombstone). An older copy than
    /// what is already known for the same id is ignored. Returns whether it
    /// was applied.
    @discardableResult
    public mutating func update(_ note: HubNote) -> Bool {
        if let known = notes[note.id], known.revision > note.revision { return false }
        if let deletedRevision = deletedRevisions[note.id] {
            if note.deleted {
                if deletedRevision > note.revision { return false }
            } else if deletedRevision >= note.revision {
                return false
            }
        }
        if note.deleted {
            notes.removeValue(forKey: note.id)
            deletedRevisions[note.id] = note.revision
        } else {
            notes[note.id] = note
            deletedRevisions.removeValue(forKey: note.id)
        }
        return true
    }

    /// Takes in one page asked for with `after` and returns whether to ask
    /// again. Uses the same catalog-rebuild reset and pagination rules as
    /// `HubSyncState.apply`, and starts fresh on an authoritative `after == 0`
    /// fetch so removed notes are never retained when the catalog didn't change.
    public mutating func apply(_ page: HubNoteList, after: Int, limit: Int = HubAPI.pageLimit) -> Bool {
        if let incoming = page.catalog, incoming != catalog {
            self = HubNoteSyncState(catalog: incoming)
            guard after == 0 else { return true }
        } else if after == 0 {
            self = HubNoteSyncState(catalog: page.catalog ?? catalog)
        }
        for note in page.notes { update(note) }
        guard page.notes.count >= limit else {
            revision = page.revision
            return false
        }
        let last = page.notes.map(\.revision).max() ?? after
        guard last > after else { return false }
        revision = last
        return true
    }
}

/// An unsent local note edit or delete waiting to reach the hub.
public enum PendingNoteMutation: Codable, Hashable, Sendable {
    case upsert(
        id: String, title: String?, body: String, created: Date, updated: Date, device: HubDevice,
        isNew: Bool = true, failure: String? = nil, deletedConflict: Bool = false)
    case delete(id: String, updated: Date)

    private enum CodingKeys: String, CodingKey {
        case upsert
        case delete
    }

    private enum UpsertKeys: String, CodingKey {
        case id, title, body, created, updated, device, isNew, failure, deletedConflict
    }

    private enum DeleteKeys: String, CodingKey {
        case id, updated
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.upsert) {
            let c = try container.nestedContainer(keyedBy: UpsertKeys.self, forKey: .upsert)
            let id = try c.decode(String.self, forKey: .id)
            let title = try c.decodeIfPresent(String.self, forKey: .title)
            let body = try c.decode(String.self, forKey: .body)
            let created = try c.decode(Date.self, forKey: .created)
            let updated = try c.decode(Date.self, forKey: .updated)
            let device = try c.decode(HubDevice.self, forKey: .device)
            let isNew = try c.decodeIfPresent(Bool.self, forKey: .isNew) ?? true
            let failure = try c.decodeIfPresent(String.self, forKey: .failure)
            let deletedConflict = try c.decodeIfPresent(Bool.self, forKey: .deletedConflict) ?? false
            self = .upsert(
                id: id, title: title, body: body, created: created, updated: updated, device: device,
                isNew: isNew, failure: failure, deletedConflict: deletedConflict)
        } else if container.contains(.delete) {
            let c = try container.nestedContainer(keyedBy: DeleteKeys.self, forKey: .delete)
            let id = try c.decode(String.self, forKey: .id)
            let updated = try c.decode(Date.self, forKey: .updated)
            self = .delete(id: id, updated: updated)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "PendingNoteMutation must contain 'upsert' or 'delete'."))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .upsert(
            let id, let title, let body, let created, let updated, let device,
            let isNew, let failure, let deletedConflict):
            var c = container.nestedContainer(keyedBy: UpsertKeys.self, forKey: .upsert)
            try c.encode(id, forKey: .id)
            try c.encodeIfPresent(title, forKey: .title)
            try c.encode(body, forKey: .body)
            try c.encode(created, forKey: .created)
            try c.encode(updated, forKey: .updated)
            try c.encode(device, forKey: .device)
            try c.encode(isNew, forKey: .isNew)
            try c.encodeIfPresent(failure, forKey: .failure)
            try c.encode(deletedConflict, forKey: .deletedConflict)
        case .delete(let id, let updated):
            var c = container.nestedContainer(keyedBy: DeleteKeys.self, forKey: .delete)
            try c.encode(id, forKey: .id)
            try c.encode(updated, forKey: .updated)
        }
    }

    public var id: String {
        switch self {
        case .upsert(let id, _, _, _, _, _, _, _, _): id
        case .delete(let id, _): id
        }
    }

    public var updated: Date {
        switch self {
        case .upsert(_, _, _, _, let updated, _, _, _, _): updated
        case .delete(_, let updated): updated
        }
    }
}

/// One row in the notes list, combining synced hub notes with unsent local
/// edits and optimistic local deletes.
public struct NoteSummary: Identifiable, Hashable, Sendable {
    public enum Source: Hashable, Sendable { case iphone, mac }

    public enum SyncState: Hashable, Sendable {
        case synced
        case pending
        case failed(String)
        case conflict(String)
    }

    public var id: String
    public var title: String?
    public var body: String
    public var preview: String
    public var createdAt: Date
    public var updatedAt: Date
    public var source: Source
    /// The creating device's name ("MacBook Pro"); nil for this iPhone.
    public var deviceName: String?
    public var syncState: SyncState
    /// Lowercased title and body, for search.
    public var searchText: String

    public init(
        id: String, title: String?, body: String, preview: String, createdAt: Date, updatedAt: Date,
        source: Source, deviceName: String?, syncState: SyncState, searchText: String
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.preview = preview
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.source = source
        self.deviceName = deviceName
        self.syncState = syncState
        self.searchText = searchText
    }

    /// Explicit title if non-empty, else the first non-empty trimmed line of
    /// `body`, else `"Untitled Note"`.
    public var displayTitle: String {
        if let title = title.flatMap(NoteTitle.trimmedTitle) { return title }
        for line in body.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "Untitled Note"
    }

    /// Where it was created: `"this iPhone"`, the device's name, or `"a Mac"`
    /// when the hub sent no name.
    public var deviceDescription: String {
        deviceName ?? (source == .iphone ? "this iPhone" : "a Mac")
    }

    /// Every visible note, newest first by `updatedAt`: starts from live hub
    /// notes and overlays unsent local mutations.
    public static func merge(
        hub: [HubNote], pending: [String: PendingNoteMutation], thisDevice: String? = nil
    ) -> [NoteSummary] {
        var hubByID: [String: HubNote] = [:]
        for note in hub where !note.deleted {
            hubByID[note.id] = note
        }
        let pendingByID = Dictionary(
            pending.values.map { ($0.id, $0) },
            uniquingKeysWith: { a, b in a.updated >= b.updated ? a : b })

        var rows: [NoteSummary] = []

        for note in hubByID.values where pendingByID[note.id] == nil {
            let title = note.title.flatMap(NoteTitle.trimmedTitle)
            let createdAt = note.createdAt ?? note.updatedAt ?? .distantPast
            let updatedAt = note.updatedAt ?? note.createdAt ?? .distantPast
            let source: Source = note.device.kind == HubDevice.iphoneKind ? .iphone : .mac
            let deviceName = note.device.id == thisDevice || note.device.name.isEmpty ? nil : note.device.name
            let preview = note.preview.isEmpty ? NoteTitle.preview(of: note.body) : note.preview
            rows.append(
                NoteSummary(
                    id: note.id, title: title, body: note.body, preview: preview, createdAt: createdAt,
                    updatedAt: updatedAt, source: source, deviceName: deviceName, syncState: .synced,
                    searchText: [title ?? "", note.body].joined(separator: " ").lowercased()))
        }

        for mutation in pendingByID.values {
            switch mutation {
            case .delete:
                continue
            case .upsert(
                let id, let rawTitle, let body, let created, let updated, let device,
                _, let failure, let deletedConflict):
                let existing = hubByID[id]
                let title = rawTitle.flatMap(NoteTitle.trimmedTitle)
                let createdAt = existing?.createdAt ?? created
                let effectiveDevice = existing?.device ?? device
                let source: Source = effectiveDevice.kind == HubDevice.iphoneKind ? .iphone : .mac
                let deviceName =
                    effectiveDevice.id == thisDevice || effectiveDevice.name.isEmpty ? nil : effectiveDevice.name
                let syncState: SyncState
                if deletedConflict {
                    syncState = .conflict(failure ?? "Deleted on another device.")
                } else if let failure {
                    syncState = .failed(failure)
                } else {
                    syncState = .pending
                }
                rows.append(
                    NoteSummary(
                        id: id, title: title, body: body, preview: NoteTitle.preview(of: body),
                        createdAt: createdAt, updatedAt: updated, source: source, deviceName: deviceName,
                        syncState: syncState,
                        searchText: [title ?? "", body].joined(separator: " ").lowercased()))
            }
        }

        return rows.sorted { a, b in
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
            return a.id < b.id
        }
    }
}

/// Notes under a day heading: "Today", "Yesterday", then the date.
public struct NoteDayGroup: Identifiable, Equatable, Sendable {
    public var title: String
    public var notes: [NoteSummary]
    public var id: String { title }

    public init(title: String, notes: [NoteSummary]) {
        self.title = title
        self.notes = notes
    }

    /// Groups `rows` (already newest first) by calendar day of `updatedAt`.
    public static func group(
        _ rows: [NoteSummary], now: Date = Date(), calendar: Calendar = .current
    ) -> [NoteDayGroup] {
        var groups: [NoteDayGroup] = []
        for row in rows {
            let title = DayGroup.heading(for: row.updatedAt, now: now, calendar: calendar)
            if groups.last?.title == title {
                groups[groups.count - 1].notes.append(row)
            } else {
                groups.append(NoteDayGroup(title: title, notes: [row]))
            }
        }
        return groups
    }
}
