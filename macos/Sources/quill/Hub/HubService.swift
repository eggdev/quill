import CryptoKit
import Foundation

/// The hub's side of every session: where uploads are staged, how a commit
/// becomes a session folder, and how the catalog follows the folders and the
/// transcription queue. The HTTP layer (`HubServer`) only translates.
///
/// Folders under `root` are the source of truth. Each holds a `.hub.json`
/// sidecar, so `reconcile()` can rebuild the catalog from the folders alone.
actor HubService {
    nonisolated let root: URL
    nonisolated let catalog: HubCatalog
    /// This Mac: the owner of recordings made on the hub itself.
    nonisolated let device: HubDevice
    private let enqueue: @Sendable (URL) async -> Void

    /// `enqueue` hands a committed folder to transcription.
    init(root: URL, catalog: HubCatalog, device: HubDevice, enqueue: @escaping @Sendable (URL) async -> Void) {
        self.root = root
        self.catalog = catalog
        self.device = device
        self.enqueue = enqueue
    }

    /// Where uploads wait for their commit. Hidden, so the transcription
    /// queue's rescan and `reconcile` pass over it.
    nonisolated var incoming: URL { root.appendingPathComponent(".incoming", isDirectory: true) }

    nonisolated func staging(id: String) -> URL { incoming.appendingPathComponent(id, isDirectory: true) }

    nonisolated func folder(of session: HubSession) -> URL { root.appendingPathComponent(session.name, isDirectory: true) }

    /// Where manual notes live: `<root>/notes/<folder>/` (ADR-006).
    nonisolated var notesRoot: URL { NoteStore.notesRoot(in: root) }

    nonisolated func noteFolder(of note: HubNote) -> URL { notesRoot.appendingPathComponent(note.name, isDirectory: true) }

    /// A client's upload: the hub does not notify about it, the client does.
    nonisolated func isUploaded(_ dir: URL) -> Bool {
        guard let sidecar = HubSidecar.read(in: dir) else { return false }
        return sidecar.device.id != device.id
    }

    // MARK: - Folders → catalog

    /// Index every session folder (one with meta.json) in the root. Returns
    /// how many there are.
    @discardableResult
    func reconcile() -> Int {
        let fm = FileManager.default
        let entries =
            (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        var count = 0
        for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where fm.fileExists(atPath: dir.appendingPathComponent("meta.json").path) {
            do {
                try index(dir)
                count += 1
            } catch {
                FileHandle.standardError.write(Data("hub: couldn't index \(dir.lastPathComponent): \(error)\n".utf8))
            }
        }
        reconcileNotes()
        return count
    }

    /// Index every note folder under `<root>/notes/` and tombstone any live
    /// catalog note whose folder disappeared from disk. If `notesRoot` exists
    /// but cannot be enumerated (or is a symlink), leaves existing catalog
    /// rows untouched. If an individual folder fails validation/read/save,
    /// preserves any previously cataloged live note with that folder name.
    @discardableResult
    func reconcileNotes() -> Int {
        let fm = FileManager.default
        if !NoteStore.entryExists(at: notesRoot) {
            do {
                try catalog.reconcileRemovedNotes(keeping: [])
            } catch {
                FileHandle.standardError.write(Data("hub: couldn't reconcile removed notes: \(error)\n".utf8))
            }
            return 0
        }
        if NoteStore.isSymbolicLink(notesRoot) {
            FileHandle.standardError.write(Data("hub: notes root is a symbolic link; skipping reconcile\n".utf8))
            return 0
        }
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: notesRoot, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
                options: [.skipsHiddenFiles])
        } catch {
            FileHandle.standardError.write(Data("hub: couldn't enumerate notes directory: \(error)\n".utf8))
            return 0
        }

        var keepIDs = Set<String>()
        var count = 0
        for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let folderName = dir.lastPathComponent
            do {
                let values = try NoteStore.probeValues(at: dir, keys: [.isSymbolicLinkKey, .isDirectoryKey])
                if values.isSymbolicLink == true {
                    throw NoteStoreError.symlinkNotAllowed(folderName)
                }
                guard values.isDirectory == true else { continue }

                guard let loaded = try NoteStore.read(in: dir, defaultDevice: device, createMissingMetadata: true) else {
                    continue
                }
                var metadata = loaded.metadata
                let hash = NoteFile.contentHash(title: metadata.title, body: loaded.body)

                if let existing = try catalog.liveNoteEntry(id: metadata.id), existing.contentHash != hash {
                    let metaUpdated = NoteFile.parseISO8601(metadata.updated)
                    let candidate: Date?
                    if let bodyMod = loaded.bodyModified {
                        candidate = (metaUpdated == nil || bodyMod > metaUpdated!) ? bodyMod : nil
                    } else {
                        candidate = Date()
                    }
                    if let candidate {
                        let newUpdated = NoteFile.formatISO8601(candidate)
                        if newUpdated != metadata.updated {
                            metadata.updated = newUpdated
                            try NoteStore.writeMetadata(metadata, to: dir)
                        }
                    }
                }

                let note = NoteStore.hubNote(folderName: folderName, metadata: metadata, body: loaded.body)
                let saved = try catalog.saveNote(HubCatalog.NoteEntry(note: note, contentHash: hash))
                keepIDs.insert(saved.id)
                count += 1
            } catch {
                FileHandle.standardError.write(Data("hub: couldn't index note \(folderName): \(error)\n".utf8))
                if let existing = try? catalog.liveNote(named: folderName) {
                    keepIDs.insert(existing.id)
                }
            }
        }
        do {
            try catalog.reconcileRemovedNotes(keeping: keepIDs)
        } catch {
            FileHandle.standardError.write(Data("hub: couldn't reconcile removed notes: \(error)\n".utf8))
        }
        return count
    }

    /// Bring one session folder into the catalog: give it a sidecar if it has
    /// none, then record what is on disk. A recording made on the hub Mac
    /// enters the catalog this way when it stops.
    @discardableResult
    func index(_ dir: URL) throws -> HubSession {
        let sidecar = try HubSidecar.read(in: dir) ?? newSidecar(for: dir)
        return try catalog.save(Self.describe(dir, sidecar: sidecar))
    }

    /// Folders from before the hub, and recordings made on the hub Mac,
    /// belong to this Mac — except the iPhone's, which the old iCloud
    /// hand-off named `…-iphone` (`…-iphone-2` after a collision).
    private func newSidecar(for dir: URL) throws -> HubSidecar {
        let name = dir.lastPathComponent
        let owner = HubNames.isIPhoneFolder(name) ? HubDevice.earlyIPhone : device
        let sidecar = HubSidecar(id: UUID().uuidString, device: owner, source_name: name)
        try sidecar.write(to: dir)
        return sidecar
    }

    /// The catalog row for a folder, from its files: meta.json for the title,
    /// start, and length; transcript.json, when present, for the result.
    static func describe(_ dir: URL, sidecar: HubSidecar) -> HubCatalog.Entry {
        let meta =
            (try? Data(contentsOf: dir.appendingPathComponent("meta.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let transcript = Transcript.read(in: dir)
        let created = (try? FileManager.default.attributesOfItem(atPath: dir.path))?[.creationDate] as? Date
        let session = HubSession(
            id: sidecar.id,
            name: dir.lastPathComponent,
            device: sidecar.device,
            title: (meta["meeting"] as? [String: Any])?["title"] as? String,
            started: meta["started"] as? String ?? ISO8601DateFormatter().string(from: created ?? Date()),
            duration_seconds: meta["duration_seconds"] as? Int ?? 0,
            status: transcript == nil ? .queued : .transcribed,
            error: nil,
            engine: transcript?.engine,
            model: transcript?.model,
            preview: transcript.map(preview) ?? "",
            revision: 0,
            updated: "",
            speakers: SpeakerNames.applicable(SpeakerNames.read(in: dir), to: transcript)
        )
        return HubCatalog.Entry(
            session: session, sourceName: sidecar.source_name, transcriptHash: transcriptHash(in: dir))
    }

    /// SHA-256 of the folder's transcript.json, hex; nil without one.
    static func transcriptHash(in dir: URL) -> String? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("transcript.json")) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func preview(_ transcript: Transcript) -> String {
        String(transcript.segments.map(\.text).joined(separator: " ").prefix(HubSession.previewLength))
    }

    // MARK: - Commit

    enum CommitResult: Equatable, Sendable {
        case created(HubSession)
        case existing(HubSession)
    }

    /// `POST /v1/sessions`: check the staged files against the request, make
    /// the staging folder complete (meta.json and sidecar), move it into the
    /// root in one rename, then record and queue it. A folder in the root is
    /// therefore always complete: after a crash before the catalog insert,
    /// `reconcile` (or this method, on the client's retry) finds it with the
    /// right id and device.
    func commit(_ request: CommitRequest) async throws -> CommitResult {
        guard let id = HubNames.sessionID(request.id) else { throw HubError.badRequest("id is not a UUID") }
        if let existing = try catalog.session(id: id) { return .existing(existing) }
        if !FileManager.default.fileExists(atPath: staging(id: id).path), let stored = folder(withID: id) {
            return .existing(try index(stored))
        }
        guard HubNames.isValidFolder(request.name) else { throw HubError.badRequest("name is not a plain folder name") }
        guard let meta = try? JSONDecoder().decode(SessionMeta.self, from: request.meta) else {
            throw HubError.badRequest("meta is not a session meta.json")
        }
        guard meta.schema_version >= 2 else { throw HubError.badRequest("meta.schema_version is below 2") }

        let segments = meta.tracks.flatMap { $0.segments.map(\.file) }
        if let bad = segments.first(where: { !HubNames.isValidFile($0) }) { throw HubError.badFileName(bad) }
        let sizes = Dictionary(request.files.map { ($0.name, $0.bytes) }, uniquingKeysWith: { a, _ in a })
        if let uncovered = segments.first(where: { sizes[$0] == nil }) {
            throw HubError.badRequest("files does not list \(uncovered)")
        }

        let staged = staging(id: id)
        let missing = segments.filter { Self.size(of: staged.appendingPathComponent($0)) != sizes[$0] }
        guard missing.isEmpty else { throw HubError.missingFiles(missing) }

        let dest = try uniqueFolder(HubNames.hubFolder(for: request.name, device: request.device))
        let fm = FileManager.default
        do {
            // Temporary files of unfinished uploads.
            for leftover in (try? fm.contentsOfDirectory(atPath: staged.path)) ?? [] where leftover.hasPrefix(".") {
                try? fm.removeItem(at: staged.appendingPathComponent(leftover))
            }
            try request.meta.write(to: staged.appendingPathComponent("meta.json"), options: .atomic)
            try HubSidecar(id: id, device: request.device, source_name: request.name).write(to: staged)
            try fm.moveItem(at: staged, to: dest)
        } catch {
            throw HubError.internal("couldn't store the session: \(error)")
        }
        let session = try index(dest)
        await enqueue(dest)
        return .created(session)
    }

    /// The session folder whose sidecar has `id`, when the catalog lost it:
    /// a commit that moved the folder but crashed before its catalog row.
    private func folder(withID id: String) -> URL? {
        let entries =
            (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return entries.first { HubSidecar.read(in: $0)?.id == id }
    }

    /// Remove uploads that were never committed: staging folders untouched
    /// for `age`. Run at startup, before serving.
    @discardableResult
    func pruneStaging(olderThan age: TimeInterval = 7 * 24 * 3600, now: Date = Date()) -> [String] {
        let fm = FileManager.default
        let folders =
            (try? fm.contentsOfDirectory(at: incoming, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var removed: [String] = []
        for dir in folders {
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let newest = ([dir] + files).compactMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }.max()
            guard let newest, now.timeIntervalSince(newest) > age else { continue }
            if (try? fm.removeItem(at: dir)) != nil { removed.append(dir.lastPathComponent) }
        }
        return removed
    }

    private func uniqueFolder(_ base: String) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let taken = try catalog.names()
        var name = base
        var n = 2
        while taken.contains(name) || FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) {
            name = "\(base)-\(n)"
            n += 1
        }
        return root.appendingPathComponent(name, isDirectory: true)
    }

    static func size(of file: URL) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value
    }

    // MARK: - Speaker names

    /// `GET /v1/sessions/{id}/speakers`: the transcript's labels and the
    /// session's names.
    func speakers(id: String) throws -> (labels: [String], names: [String: String]) {
        let (session, transcript) = try transcribed(id)
        return (transcript.labels, session.speakers)
    }

    /// `PUT /v1/sessions/{id}/speakers`: replace every name of the session.
    /// speakers.json and transcript.md change first (the folder is the truth),
    /// then the catalog row, which takes a new revision.
    func setSpeakers(id: String, names requested: [String: String]) throws -> HubSession {
        let (session, transcript) = try transcribed(id)
        let labels = Set(transcript.labels)
        let unknown = requested.keys.filter { !labels.contains($0) }.sorted()
        guard unknown.isEmpty else { throw HubError.unknownSpeaker(unknown) }
        var names: [String: String] = [:]
        for (label, name) in requested {
            guard let name = SpeakerNames.cleaned(name) else { throw HubError.badName(label) }
            if !name.isEmpty { names[label] = name }
        }
        let dir = folder(of: session)
        do {
            try SpeakerNames.write(names, to: dir)
            try Transcript.rerender(in: dir)
        } catch {
            throw HubError.internal("couldn't store the names: \(error)")
        }
        let stored = names
        guard let updated = try catalog.update(named: session.name, { $0.speakers = stored }) else {
            throw HubError.notFound
        }
        return updated
    }

    /// The session and its transcript, or `not_found` / `not_ready`.
    private func transcribed(_ rawID: String) throws -> (HubSession, Transcript) {
        guard let id = HubNames.sessionID(rawID), let session = try catalog.session(id: id) else {
            throw HubError.notFound
        }
        guard session.status == .transcribed, let transcript = Transcript.read(in: folder(of: session)) else {
            throw HubError.notReady
        }
        return (session, transcript)
    }

    // MARK: - Transcription → catalog

    /// Follow the transcription queue. A folder the catalog does not know yet
    /// (a recording that finished before the hub saw it) is indexed first.
    func handle(_ event: TranscriptionCoordinator.Event) {
        do {
            switch event {
            case .started(let dir):
                try ensureIndexed(dir)
                try catalog.update(named: dir.lastPathComponent) {
                    $0.status = .transcribing
                    $0.error = nil
                }
            case .finished(let dir):
                try ensureIndexed(dir)
                let transcript = Transcript.read(in: dir)
                let speakers = SpeakerNames.applicable(SpeakerNames.read(in: dir), to: transcript)
                try catalog.update(named: dir.lastPathComponent, transcriptHash: Self.transcriptHash(in: dir)) {
                    $0.status = .transcribed
                    $0.error = nil
                    $0.engine = transcript?.engine
                    $0.model = transcript?.model
                    $0.preview = transcript.map(Self.preview) ?? ""
                    $0.speakers = speakers
                }
            case .failed(let dir, let reason):
                try ensureIndexed(dir)
                try catalog.update(named: dir.lastPathComponent) {
                    $0.status = .failed
                    $0.error = reason
                }
            }
        } catch {
            FileHandle.standardError.write(Data("hub: couldn't update the catalog: \(error)\n".utf8))
        }
    }

    private func ensureIndexed(_ dir: URL) throws {
        guard try catalog.entry(named: dir.lastPathComponent) == nil else { return }
        try index(dir)
    }

    // MARK: - Notes

    enum NoteUpsertResult: Equatable, Sendable {
        case created(HubNote)
        case updated(HubNote)
    }

    /// `PUT /v1/notes/{id}`: create or update a manual note. Folders on disk
    /// change first, then the catalog row.
    func upsertNote(
        id rawID: String, title rawTitle: String?, body: String, created rawCreated: String?, device requestedDevice: HubDevice?
    ) throws -> NoteUpsertResult {
        guard let id = HubNames.sessionID(rawID) else { throw HubError.badRequest("id is not a UUID") }
        let title = try NoteFile.cleanTitle(rawTitle)
        try NoteFile.validateNonEmpty(title: title, body: body)
        let parsedCreated: Date?
        if let rawCreated {
            guard let date = NoteFile.parseISO8601(rawCreated) else {
                throw HubError.badRequest("created is not valid ISO 8601")
            }
            parsedCreated = date
        } else {
            parsedCreated = nil
        }

        if let existing = try catalog.note(id: id) {
            if existing.deleted { throw HubError.alreadyDeleted }
            if existing.title == title && existing.body == body {
                return .updated(existing)
            }
            let dir = noteFolder(of: existing)
            if NoteStore.entryExists(at: dir), !NoteStore.verifyOwnership(of: dir, expectedID: id) {
                throw HubError.internal("note folder \(existing.name) on disk does not match note \(id)")
            }
            let updatedStr = NoteFile.formatISO8601(Date())
            let meta = NoteFile(id: id, title: title, created: existing.created, updated: updatedStr, device: existing.device)
            do {
                try NoteStore.write(metadata: meta, body: body, to: dir)
            } catch {
                throw HubError.internal("couldn't store the note: \(error)")
            }
            let updated = NoteStore.hubNote(folderName: existing.name, metadata: meta, body: body)
            let saved = try catalog.saveNote(
                HubCatalog.NoteEntry(note: updated, contentHash: NoteFile.contentHash(title: title, body: body)))
            return .updated(saved)
        }

        guard let noteDevice = requestedDevice else {
            throw HubError.badRequest("device is required when creating a note")
        }
        let now = Date()
        let createdDate = parsedCreated ?? now
        let createdStr = NoteFile.formatISO8601(createdDate)
        let updatedStr = NoteFile.formatISO8601(now)
        let meta = NoteFile(id: id, title: title, created: createdStr, updated: updatedStr, device: noteDevice)
        do {
            let dir = try NoteStore.create(
                in: notesRoot, metadata: meta, body: body, created: createdDate, taken: try catalog.liveNoteNames())
            let created = NoteStore.hubNote(folderName: dir.lastPathComponent, metadata: meta, body: body)
            let saved = try catalog.saveNote(
                HubCatalog.NoteEntry(note: created, contentHash: NoteFile.contentHash(title: title, body: body)))
            return .created(saved)
        } catch let error as HubError {
            throw error
        } catch {
            throw HubError.internal("couldn't store the note: \(error)")
        }
    }

    /// `DELETE /v1/notes/{id}`: remove the note's folder (after verifying it
    /// is not a symlink and belongs to `id`) and record a tombstone.
    func deleteNote(id rawID: String) throws -> HubNote {
        guard let id = HubNames.sessionID(rawID), let existing = try catalog.note(id: id) else {
            throw HubError.noteNotFound
        }
        if existing.deleted { return existing }
        let dir = noteFolder(of: existing)
        if NoteStore.entryExists(at: dir) {
            if NoteStore.verifyOwnership(of: dir, expectedID: id) {
                do {
                    try FileManager.default.removeItem(at: dir)
                } catch {
                    throw HubError.internal("couldn't remove the note folder: \(error)")
                }
            } else {
                FileHandle.standardError.write(
                    Data(
                        "hub: refusing to remove \(dir.lastPathComponent) for note \(id): folder is a symlink or belongs to another note\n"
                            .utf8))
            }
        }
        guard let tombstone = try catalog.deleteNote(id: id) else { throw HubError.noteNotFound }
        return tombstone
    }

    /// `GET /v1/notes/{id}`: a live note, or `not_found`.
    func liveNote(id rawID: String) throws -> HubNote {
        guard let id = HubNames.sessionID(rawID), let note = try catalog.liveNote(id: id) else {
            throw HubError.noteNotFound
        }
        return note
    }

    /// All live notes, newest `updated` first (for the macOS Notes window).
    func allLiveNotes() throws -> [HubNote] {
        try catalog.allLiveNotes()
    }
}
