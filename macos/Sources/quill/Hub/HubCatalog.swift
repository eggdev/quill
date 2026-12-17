import Foundation
import GRDB

/// The hub's index of sessions, in SQLite. The session folders are the source
/// of truth; this is what makes "what changed since revision N" one query, and
/// it can always be rebuilt from the folders (`HubService.reconcile`).
///
/// Every change takes the next value of one hub-wide revision counter, in the
/// same transaction, so a client that remembers the highest revision it saw
/// never misses a change.
final class HubCatalog: Sendable {
    /// A catalog row: the API's session object plus the client's own folder
    /// name and a fingerprint of transcript.json.
    struct Entry: Equatable, Sendable {
        var session: HubSession
        var sourceName: String
        /// SHA-256 of transcript.json, hex; nil without one. Not in the API:
        /// it makes a rewritten transcript (`quill regroup`) a change even
        /// when every API field stays the same, so clients that cache
        /// transcripts by revision fetch it again.
        var transcriptHash: String? = nil
    }

    /// A catalog row for a manual note: the API's note object plus a SHA-256
    /// fingerprint of canonical title + body.
    struct NoteEntry: Equatable, Sendable {
        var note: HubNote
        var contentHash: String? = nil
    }

    static let defaultPath = Config.supportDir.appendingPathComponent("hub.sqlite")

    let path: URL
    /// Made when the database file is created and never changed. A client
    /// that sees a different id knows the catalog was rebuilt (the file
    /// deleted) and reads everything again: revisions of different catalogs
    /// can't be compared.
    let id: String
    private let db: DatabaseQueue
    private let now: @Sendable () -> Date

    init(path: URL = HubCatalog.defaultPath, now: @escaping @Sendable () -> Date = Date.init) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        self.path = path
        self.now = now
        db = try DatabaseQueue(path: path.path)
        try Self.migrator.migrate(db)
        id = try db.read { try String.fetchOne($0, sql: "SELECT value FROM hub_meta WHERE key = 'catalog_id'") } ?? ""
    }

    /// Append a migration for each schema change; never edit a shipped one.
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-sessions") { db in
            try db.create(table: "hub_state") { t in
                t.primaryKey("id", .integer).check { $0 == 1 }
                t.column("revision", .integer).notNull()
            }
            try db.execute(sql: "INSERT INTO hub_state (id, revision) VALUES (1, 0)")
            try db.create(table: "sessions") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull().unique()
                t.column("source_name", .text).notNull()
                t.column("device_id", .text).notNull()
                t.column("device_name", .text).notNull()
                t.column("device_kind", .text).notNull()
                t.column("title", .text)
                t.column("started", .text).notNull()
                t.column("duration_seconds", .integer).notNull()
                t.column("status", .text).notNull()
                t.column("error", .text)
                t.column("engine", .text)
                t.column("model", .text)
                t.column("preview", .text).notNull()
                t.column("revision", .integer).notNull().unique()
                t.column("updated", .text).notNull()
            }
        }
        migrator.registerMigration("v2-catalog-id") { db in
            try db.create(table: "hub_meta") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
            try db.execute(
                sql: "INSERT INTO hub_meta (key, value) VALUES ('catalog_id', ?)", arguments: [UUID().uuidString])
        }
        migrator.registerMigration("v3-speakers") { db in
            // Label → name as JSON text, from the folder's speakers.json.
            try db.alter(table: "sessions") { t in
                t.add(column: "speakers", .text).notNull().defaults(to: "{}")
            }
        }
        migrator.registerMigration("v4-transcript-hash") { db in
            // Existing rows start without one, so the first reconcile gives
            // every transcribed session a new revision once.
            try db.alter(table: "sessions") { t in
                t.add(column: "transcript_hash", .text)
            }
        }
        migrator.registerMigration("v5-notes") { db in
            try db.create(table: "notes") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("device_id", .text).notNull()
                t.column("device_name", .text).notNull()
                t.column("device_kind", .text).notNull()
                t.column("title", .text)
                t.column("body", .text).notNull()
                t.column("preview", .text).notNull()
                t.column("created", .text).notNull()
                t.column("updated", .text).notNull()
                t.column("revision", .integer).notNull().unique()
                t.column("deleted", .integer).notNull().defaults(to: 0)
                t.column("content_hash", .text)
            }
            try db.execute(sql: "CREATE UNIQUE INDEX notes_live_name ON notes(name) WHERE deleted = 0")
        }
        return migrator
    }

    // MARK: - Reads

    func session(id: String) throws -> HubSession? {
        try db.read { try Self.fetchOne($0, "id = ?", [id])?.session }
    }

    func entry(named name: String) throws -> Entry? {
        try db.read { try Self.fetchOne($0, "name = ?", [name]) }
    }

    /// Sessions changed after `revision`, oldest change first.
    func sessions(after revision: Int64, limit: Int) throws -> [HubSession] {
        try db.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM sessions WHERE revision > ? ORDER BY revision LIMIT ?",
                arguments: [revision, limit]
            ).map { try Self.entry(from: $0).session }
        }
    }

    /// One page of `GET /v1/sessions`: the sessions after `revision` and the
    /// hub's current counter, read together so they agree.
    func page(after revision: Int64, limit: Int) throws -> (sessions: [HubSession], revision: Int64) {
        try db.read { db in
            let sessions = try Row.fetchAll(
                db, sql: "SELECT * FROM sessions WHERE revision > ? ORDER BY revision LIMIT ?",
                arguments: [revision, limit]
            ).map { try Self.entry(from: $0).session }
            let current = try Int64.fetchOne(db, sql: "SELECT revision FROM hub_state WHERE id = 1") ?? 0
            return (sessions, current)
        }
    }

    /// `GET /v1/people`: every speaker name in any session. Names that
    /// differ only in case are one person, spelled as in the newest session.
    func people() throws -> [Person] {
        let rows = try db.read {
            try Row.fetchAll($0, sql: "SELECT speakers, started FROM sessions WHERE speakers != '{}'")
        }
        var people: [String: Person] = [:]
        for row in rows {
            let started: String = row["started"]
            var seen = Set<String>()
            for name in Self.decodeSpeakers(row["speakers"]).values.sorted() {
                let key = name.lowercased()
                guard seen.insert(key).inserted else { continue }
                var person = people[key] ?? Person(name: name, sessions: 0, last_seen: started)
                person.sessions += 1
                if started > person.last_seen {
                    person.name = name
                    person.last_seen = started
                }
                people[key] = person
            }
        }
        return people.values.sorted { ($0.last_seen, $1.name) > ($1.last_seen, $0.name) }
    }

    struct Person: Codable, Equatable, Sendable {
        var name: String
        var sessions: Int
        var last_seen: String
    }

    func names() throws -> Set<String> {
        try db.read { Set(try String.fetchAll($0, sql: "SELECT name FROM sessions")) }
    }

    func revision() throws -> Int64 {
        try db.read { try Int64.fetchOne($0, sql: "SELECT revision FROM hub_state WHERE id = 1") ?? 0 }
    }

    // MARK: - Writes

    /// Insert or replace the row with `entry.session.id`. An unchanged row
    /// keeps its revision, so a restart does not make every client refetch
    /// everything. `revision` and `updated` in `entry` are ignored.
    @discardableResult
    func save(_ entry: Entry) throws -> HubSession {
        try db.write { db in
            let existing = try Self.fetchOne(db, "id = ?", [entry.session.id])
            if let existing, Self.sameContent(existing, entry) { return existing.session }
            return try self.store(entry, in: db)
        }
    }

    /// Change the row of the folder `name` in place; nil when there is none.
    /// A non-nil `transcriptHash` replaces the row's.
    @discardableResult
    func update(
        named name: String, transcriptHash: String? = nil, _ change: @Sendable (inout HubSession) -> Void
    ) throws -> HubSession? {
        try db.write { db in
            guard var entry = try Self.fetchOne(db, "name = ?", [name]) else { return nil }
            let before = entry
            change(&entry.session)
            if let transcriptHash { entry.transcriptHash = transcriptHash }
            if Self.sameContent(before, entry) { return before.session }
            return try self.store(entry, in: db)
        }
    }

    private func store(_ entry: Entry, in db: Database) throws -> HubSession {
        try db.execute(sql: "UPDATE hub_state SET revision = revision + 1 WHERE id = 1")
        var session = entry.session
        session.revision = try Int64.fetchOne(db, sql: "SELECT revision FROM hub_state WHERE id = 1") ?? 0
        session.updated = ISO8601DateFormatter().string(from: now())
        try db.execute(
            sql: """
                INSERT OR REPLACE INTO sessions
                (id, name, source_name, device_id, device_name, device_kind, title, started, duration_seconds,
                 status, error, engine, model, preview, revision, updated, speakers, transcript_hash)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                session.id, session.name, entry.sourceName, session.device.id, session.device.name,
                session.device.kind.rawValue, session.title, session.started, session.duration_seconds,
                session.status.rawValue, session.error, session.engine, session.model, session.preview,
                session.revision, session.updated, Self.encodeSpeakers(session.speakers),
                entry.transcriptHash,
            ])
        return session
    }

    // MARK: -

    private static func fetchOne(_ db: Database, _ condition: String, _ arguments: StatementArguments) throws -> Entry? {
        try Row.fetchOne(db, sql: "SELECT * FROM sessions WHERE \(condition)", arguments: arguments).map(entry(from:))
    }

    private static func entry(from row: Row) throws -> Entry {
        let kind: String = row["device_kind"]
        let status: String = row["status"]
        guard let deviceKind = HubDevice.Kind(rawValue: kind), let sessionStatus = HubSession.Status(rawValue: status)
        else { throw DatabaseError(message: "unknown device kind \(kind) or status \(status)") }
        return Entry(
            session: HubSession(
                id: row["id"],
                name: row["name"],
                device: HubDevice(id: row["device_id"], name: row["device_name"], kind: deviceKind),
                title: row["title"],
                started: row["started"],
                duration_seconds: row["duration_seconds"],
                status: sessionStatus,
                error: row["error"],
                engine: row["engine"],
                model: row["model"],
                preview: row["preview"],
                revision: row["revision"],
                updated: row["updated"],
                speakers: decodeSpeakers(row["speakers"])
            ),
            sourceName: row["source_name"],
            transcriptHash: row["transcript_hash"]
        )
    }

    private static func encodeSpeakers(_ speakers: [String: String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(speakers)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private static func decodeSpeakers(_ text: String) -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(text.utf8))) ?? [:]
    }

    private static func sameContent(_ a: Entry, _ b: Entry) -> Bool {
        var a = a
        a.session.revision = b.session.revision
        a.session.updated = b.session.updated
        return a == b
    }

    // MARK: - Notes

    /// Any note row (including tombstones), or nil when unknown.
    func note(id: String) throws -> HubNote? {
        try db.read { try Self.fetchOneNote($0, "id = ?", [id])?.note }
    }

    /// Only a live (`deleted == false`) note row, or nil when unknown or deleted.
    func liveNote(id: String) throws -> HubNote? {
        try db.read { try Self.fetchOneNote($0, "id = ? AND deleted = 0", [id])?.note }
    }

    /// Only a live (`deleted == false`) note row with folder `name`, or nil.
    func liveNote(named name: String) throws -> HubNote? {
        try db.read { try Self.fetchOneNote($0, "name = ? AND deleted = 0", [name])?.note }
    }

    /// Live note entry (including `contentHash`), or nil when unknown or deleted.
    func liveNoteEntry(id: String) throws -> NoteEntry? {
        try db.read { try Self.fetchOneNote($0, "id = ? AND deleted = 0", [id]) }
    }

    /// All live notes, newest `updated` first.
    func allLiveNotes() throws -> [HubNote] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM notes WHERE deleted = 0 ORDER BY updated DESC, revision DESC")
                .map { try Self.noteEntry(from: $0).note }
        }
    }

    /// One page of `GET /v1/notes`: live notes when `after == 0`, or all rows
    /// (including tombstones) with `revision > after` when `after > 0`, paired
    /// with the hub's current counter in the same transaction.
    func notesPage(after revision: Int64, limit: Int) throws -> (notes: [HubNote], revision: Int64) {
        try db.read { db in
            let rows: [Row]
            if revision == 0 {
                rows = try Row.fetchAll(
                    db, sql: "SELECT * FROM notes WHERE deleted = 0 ORDER BY revision LIMIT ?",
                    arguments: [limit]
                )
            } else {
                rows = try Row.fetchAll(
                    db, sql: "SELECT * FROM notes WHERE revision > ? ORDER BY revision LIMIT ?",
                    arguments: [revision, limit]
                )
            }
            let notes = try rows.map { try Self.noteEntry(from: $0).note }
            let current = try Int64.fetchOne(db, sql: "SELECT revision FROM hub_state WHERE id = 1") ?? 0
            return (notes, current)
        }
    }

    /// Live note folder names, used to avoid folder-name collisions.
    func liveNoteNames() throws -> Set<String> {
        try db.read { Set(try String.fetchAll($0, sql: "SELECT name FROM notes WHERE deleted = 0")) }
    }

    /// Insert or update a live note row. If an existing live row has identical
    /// content (`title`, `body`, `created`, `device`, `name`, `contentHash`),
    /// keeps its existing `revision` and `updated` without bumping `revision`.
    /// If a different live row currently holds `entry.note.name`, tombstones
    /// that displaced row in the same transaction first so incremental clients
    /// learn about its removal and `notes_live_name` stays satisfied.
    /// When changed or new, bumps `hub_state.revision` and preserves
    /// `entry.note.updated` if non-empty, else stamps `now()`.
    @discardableResult
    func saveNote(_ entry: NoteEntry) throws -> HubNote {
        try db.write { db in
            let existing = try Self.fetchOneNote(db, "id = ?", [entry.note.id])
            if let existing, !existing.note.deleted, Self.sameNoteContent(existing, entry) {
                return existing.note
            }
            if let displaced = try Self.fetchOneNote(
                db, "name = ? AND id != ? AND deleted = 0", [entry.note.name, entry.note.id])
            {
                _ = try self.tombstone(displaced.note, in: db)
            }
            try db.execute(sql: "UPDATE hub_state SET revision = revision + 1 WHERE id = 1")
            var note = entry.note
            note.deleted = false
            note.revision = try Int64.fetchOne(db, sql: "SELECT revision FROM hub_state WHERE id = 1") ?? 0
            if note.updated.isEmpty {
                note.updated = ISO8601DateFormatter().string(from: now())
            }
            try db.execute(
                sql: """
                    INSERT INTO notes
                    (id, name, device_id, device_name, device_kind, title, body, preview, created, updated,
                     revision, deleted, content_hash)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name,
                        device_id = excluded.device_id,
                        device_name = excluded.device_name,
                        device_kind = excluded.device_kind,
                        title = excluded.title,
                        body = excluded.body,
                        preview = excluded.preview,
                        created = excluded.created,
                        updated = excluded.updated,
                        revision = excluded.revision,
                        deleted = 0,
                        content_hash = excluded.content_hash
                    """,
                arguments: [
                    note.id, note.name, note.device.id, note.device.name, note.device.kind.rawValue,
                    note.title, note.body, note.preview, note.created, note.updated, note.revision,
                    entry.contentHash,
                ])
            return note
        }
    }

    /// Mark a note as deleted (tombstone). Returns nil if unknown; returns the
    /// existing tombstone without bumping revision if already deleted.
    @discardableResult
    func deleteNote(id: String) throws -> HubNote? {
        try db.write { db in
            guard let existing = try Self.fetchOneNote(db, "id = ?", [id]) else { return nil }
            if existing.note.deleted { return existing.note }
            return try self.tombstone(existing.note, in: db)
        }
    }

    /// Mark any currently live note in SQLite whose `id` is not in `liveIDs`
    /// as deleted (tombstone with a new revision).
    func reconcileRemovedNotes(keeping liveIDs: Set<String>) throws {
        try db.write { db in
            let live = try Row.fetchAll(db, sql: "SELECT * FROM notes WHERE deleted = 0 ORDER BY revision")
                .map { try Self.noteEntry(from: $0).note }
            for note in live where !liveIDs.contains(note.id) {
                _ = try self.tombstone(note, in: db)
            }
        }
    }

    private func tombstone(_ note: HubNote, in db: Database) throws -> HubNote {
        try db.execute(sql: "UPDATE hub_state SET revision = revision + 1 WHERE id = 1")
        let rev = try Int64.fetchOne(db, sql: "SELECT revision FROM hub_state WHERE id = 1") ?? 0
        let updated = ISO8601DateFormatter().string(from: now())
        var dead = note
        dead.title = nil
        dead.body = ""
        dead.preview = ""
        dead.updated = updated
        dead.revision = rev
        dead.deleted = true
        try db.execute(
            sql: """
                UPDATE notes
                SET title = NULL, body = '', preview = '', updated = ?, revision = ?, deleted = 1, content_hash = NULL
                WHERE id = ?
                """,
            arguments: [updated, rev, dead.id])
        return dead
    }

    private static func fetchOneNote(_ db: Database, _ condition: String, _ arguments: StatementArguments) throws -> NoteEntry? {
        try Row.fetchOne(db, sql: "SELECT * FROM notes WHERE \(condition)", arguments: arguments).map(noteEntry(from:))
    }

    private static func noteEntry(from row: Row) throws -> NoteEntry {
        let kind: String = row["device_kind"]
        guard let deviceKind = HubDevice.Kind(rawValue: kind) else {
            throw DatabaseError(message: "unknown device kind \(kind)")
        }
        let deletedInt: Int = row["deleted"]
        return NoteEntry(
            note: HubNote(
                id: row["id"],
                name: row["name"],
                device: HubDevice(id: row["device_id"], name: row["device_name"], kind: deviceKind),
                title: row["title"],
                body: row["body"],
                preview: row["preview"],
                created: row["created"],
                updated: row["updated"],
                revision: row["revision"],
                deleted: deletedInt != 0
            ),
            contentHash: row["content_hash"]
        )
    }

    private static func sameNoteContent(_ a: NoteEntry, _ b: NoteEntry) -> Bool {
        var a = a
        a.note.revision = b.note.revision
        a.note.updated = b.note.updated
        return a == b
    }
}
