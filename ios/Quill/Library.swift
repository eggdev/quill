import AVFoundation
import Foundation
import Observation
import QuillKit

/// Every recording the app can show: sessions recorded on this iPhone (kept
/// with their audio for a while after sending, so they can be played back),
/// joined with the sessions the hub lists — from Macs as well as iPhones.
@MainActor @Observable
final class Library {
    enum HubState: Equatable {
        /// No hub address saved.
        case notSet
        /// Not asked yet since launch or since the address changed.
        case unknown
        case reachable
        case unreachable
    }

    enum NoteSaveError: LocalizedError {
        case emptyNote
        case invalidTitle
        case conflict
        case storageFailed(Error)

        var errorDescription: String? {
            switch self {
            case .emptyNote: "Write a title or body to save this note."
            case .invalidTitle: "Title can have up to \(NoteTitle.maxTitleLength) characters and no line breaks."
            case .conflict: "This note was deleted on another device. Save it as a new note or discard it."
            case .storageFailed: "Couldn't save this note to local storage. Try again."
            }
        }
    }

    private(set) var recordings: [RecordingSummary] = []
    private(set) var notes: [NoteSummary] = []
    private(set) var hubState: HubState
    /// True when the configured hub does not implement `/v1/notes`.
    private(set) var notesUnsupported = false
    /// The first refresh has finished, so an empty list really is empty.
    private(set) var loaded = false

    private var local: [LocalSession] = []
    private var sync = HubSyncState()
    private var noteSync = HubNoteSyncState()
    private var pendingStore = HubCache.PendingNotesStore()
    private var pendingStoreLoaded = false
    private var noteSyncTask: Task<Void, Never>?
    private var noteSyncNeedsAnotherPass = false
    private var inFlightNoteIDs: Set<String> = []
    /// Local-only note IDs whose create `PUT` has been attempted against the
    /// current hub, so deleting them must queue a hub `DELETE` even if the
    /// create hasn't been confirmed yet.
    private var attemptedCreateIDs: Set<String> = []
    private var texts: [String: HubCache.Text] = [:]
    /// The hub `sync` and `noteSync` came from; a different one starts a fresh list.
    private var syncedHub: URL?
    private var cacheLoaded = false
    /// Incremented whenever the hub address changes; every async continuation
    /// checks this before mutating state.
    private var hubGeneration = 0
    private var refreshing: Task<Void, Never>?
    /// What the hub listed, once a list has been fetched from it since
    /// launch (or since the address changed). Old iCloud folders are judged
    /// against it, never against the cache.
    private var catalog: HubCatalog?
    /// Folders stuck on `missing_files` try again at launch and when the
    /// address changes, not on every refresh.
    private var resetMissingRounds = true
    private var prefetching = false

    nonisolated static let sessionsDir = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Sessions", isDirectory: true)
    /// Sent recordings keep their audio this long, for playback.
    private static let keepAudio: TimeInterval = 30 * 24 * 3600
    /// Transcripts fetched at once in the background, for search.
    private static let prefetchWidth = 3

    init() {
        hubState = HubSettings.baseURL == nil ? .notSet : .unknown
        NotificationCenter.default.addObserver(forName: HubSender.didChange, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.reloadLocal() }
        }
    }

    func newSessionFolder(startedAt: Date) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.sessionsDir, withIntermediateDirectories: true)
        let name = SessionFolder.unique(SessionFolder.name(startedAt: startedAt)) {
            fm.fileExists(atPath: Self.sessionsDir.appendingPathComponent($0).path)
        }
        let dir = Self.sessionsDir.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The recording's audio folder on this iPhone, if it's still here.
    func audioFolder(for recording: RecordingSummary) -> URL? {
        recording.hasAudio ? Self.sessionsDir.appendingPathComponent(recording.name, isDirectory: true) : nil
    }

    func manifest(for recording: RecordingSummary) -> SessionManifest? {
        guard let dir = audioFolder(for: recording) else { return nil }
        return Self.readJSON(SessionManifest.self, at: dir.appendingPathComponent("meta.json"))
    }

    /// The hub's transcript: from the cache when it's current, else fetched
    /// and cached. Offline, an out-of-date copy is better than none.
    func transcript(for recording: RecordingSummary) async -> Transcript? {
        guard let id = recording.hubID else { return nil }
        let cached = await Task.detached { HubCache.transcript(id: id) }.value
        if let cached, cached.revision == recording.revision { return cached.transcript }
        guard recording.stage == .transcribed, let revision = recording.revision, let api = HubSettings.api,
            let fresh = try? await HubClient.transcript(api, id: id)
        else { return cached?.transcript }
        await Task.detached { HubCache.save(fresh, id: id, revision: revision) }.value
        texts[id] = HubCache.Text(revision: revision, text: fresh.fullText)
        publish()
        return fresh
    }

    // MARK: - Speaker names

    /// The transcript's speaker labels and their names, from the hub.
    func speakers(for recording: RecordingSummary) async throws -> HubSpeakers {
        guard let id = recording.hubID, let api = HubSettings.api else { throw HubClient.Failure.status(0) }
        return try await HubClient.speakers(api, id: id)
    }

    /// Every name given to a speaker on the hub, newest first, for
    /// suggestions. Empty when the hub can't be reached.
    func people() async -> [HubPerson] {
        guard let api = HubSettings.api else { return [] }
        return (try? await HubClient.people(api)) ?? []
    }

    /// Replaces every name of `recording`'s speakers with `names` (already
    /// trimmed, without empty ones). When the hub saves them, the session it
    /// returns is shown at once and cached, so the names stay offline.
    /// Throws when the hub can't be reached.
    func saveSpeakerNames(_ names: [String: String], for recording: RecordingSummary) async throws
        -> HubResponse.SpeakerNames
    {
        guard let id = recording.hubID, let hub = HubSettings.baseURL else { throw HubClient.Failure.status(0) }
        let result = try await HubClient.setSpeakers(HubAPI(base: hub), id: id, names: names)
        if case .saved(let session) = result { await take(session, hub: hub) }
        return result
    }

    /// The session the hub sent back for a save. Its names show at once.
    /// The cached transcript keeps the revision it was fetched at, so it
    /// counts as out of date and is fetched again: the hub may have changed
    /// the session (a new transcript) between the revision that was named
    /// and this one, and nothing here can prove it didn't. Offline, the
    /// older copy still shows.
    private func take(_ session: HubSession, hub: URL) async {
        let startedGeneration = hubGeneration
        // The list may have moved to another hub while the save was out.
        guard hub == syncedHub, HubSettings.baseURL == hub, sync.update(session) else { return }
        let state = sync
        await Task.detached { HubCache.save(state, hub: hub) }.value
        guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
        publish()
    }

    // MARK: - Cache initialization

    /// Single-path cache initialization for `hub`: loads session sync state,
    /// note sync state, transcript texts, and the hub-scoped pending notes
    /// store together so mutations and refreshes never race on partial state.
    private func ensureCacheLoaded(for hub: URL?) {
        let hubChanged = !cacheLoaded || syncedHub != hub
        if !pendingStoreLoaded {
            pendingStore = HubCache.loadPendingStore()
            pendingStoreLoaded = true
        }
        if let hub, !pendingStore.unconfigured.isEmpty {
            let key = hub.absoluteString
            var bucket = pendingStore.byHub[key] ?? [:]
            for (id, mutation) in pendingStore.unconfigured {
                if let existing = bucket[id], existing.updated >= mutation.updated { continue }
                bucket[id] = mutation
            }
            pendingStore.byHub[key] = bucket
            pendingStore.unconfigured = [:]
            try? HubCache.savePendingStore(pendingStore)
        }
        guard hubChanged else { return }
        sync = HubCache.loadState(hub: hub)
        noteSync = HubCache.loadNoteState(hub: hub)
        texts = HubCache.loadTexts()
        syncedHub = hub
        cacheLoaded = true
        attemptedCreateIDs.removeAll()
    }

    private func pendingBucket(for hub: URL?) -> [String: PendingNoteMutation] {
        if let key = hub?.absoluteString {
            return pendingStore.byHub[key] ?? [:]
        }
        return pendingStore.unconfigured
    }

    private func setPendingBucket(_ bucket: [String: PendingNoteMutation], for hub: URL?) {
        if let key = hub?.absoluteString {
            if bucket.isEmpty {
                pendingStore.byHub.removeValue(forKey: key)
            } else {
                pendingStore.byHub[key] = bucket
            }
        } else {
            pendingStore.unconfigured = bucket
        }
    }

    private func mutatePendingNotes(
        for hub: URL?, _ mutate: (inout [String: PendingNoteMutation]) -> Void
    ) throws {
        let previousStore = pendingStore
        var bucket = pendingBucket(for: hub)
        mutate(&bucket)
        setPendingBucket(bucket, for: hub)
        do {
            try HubCache.savePendingStore(pendingStore)
        } catch {
            pendingStore = previousStore
            throw NoteSaveError.storageFailed(error)
        }
    }

    // MARK: - Manual notes

    private var thisHubDevice: HubDevice { HubSettings.device }

    /// Creates or updates a manual note locally, persists it durably on disk,
    /// and syncs it to the hub in the background. Throws if the note is empty,
    /// has an invalid title, targets a deleted-conflict note, or cannot be
    /// saved locally.
    @discardableResult
    func saveNote(id: String? = nil, title: String, body: String) throws -> String {
        guard !NoteTitle.isEmpty(title: title, body: body) else { throw NoteSaveError.emptyNote }
        guard NoteTitle.titleProblem(title) == nil else { throw NoteSaveError.invalidTitle }
        let hub = HubSettings.baseURL
        ensureCacheLoaded(for: hub)

        let trimmedTitle = NoteTitle.trimmedTitle(title)
        let noteID = id ?? UUID().uuidString
        let now = Date()

        let bucket = pendingBucket(for: hub)
        let existingPending = bucket[noteID]
        let existingSynced = noteSync.notes[noteID]

        if case .upsert(_, _, _, _, _, _, _, _, true) = existingPending {
            throw NoteSaveError.conflict
        }

        let isNew: Bool
        if id == nil {
            isNew = true
        } else if existingSynced != nil {
            isNew = false
        } else if case .upsert(_, _, _, _, _, _, let pendingIsNew, _, _) = existingPending {
            isNew = pendingIsNew
        } else {
            isNew = false
        }

        let created: Date
        if case .upsert(_, _, _, let pendingCreated, _, _, _, _, _) = existingPending {
            created = pendingCreated
        } else if let syncedCreated = existingSynced?.createdAt {
            created = syncedCreated
        } else {
            created = now
        }

        let device: HubDevice
        if let syncedDevice = existingSynced?.device {
            device = syncedDevice
        } else if case .upsert(_, _, _, _, _, let pendingDevice, _, _, _) = existingPending {
            device = pendingDevice
        } else {
            device = thisHubDevice
        }

        try mutatePendingNotes(for: hub) { current in
            current[noteID] = .upsert(
                id: noteID, title: trimmedTitle, body: body, created: created, updated: now,
                device: device, isNew: isNew, failure: nil, deletedConflict: false)
        }
        publish()
        Task { await syncNotes() }
        return noteID
    }

    /// Deletes a manual note optimistically, persists the change durably, and
    /// syncs the deletion to the hub when the note may exist on the hub.
    func deleteNote(id: String) throws {
        let hub = HubSettings.baseURL
        ensureCacheLoaded(for: hub)
        let bucket = pendingBucket(for: hub)

        let removeLocallyOnly: Bool
        if case .upsert(_, _, _, _, _, _, _, _, true) = bucket[id] {
            removeLocallyOnly = true
        } else if !noteSync.notes.keys.contains(id) && !attemptedCreateIDs.contains(id) {
            if case .upsert(_, _, _, _, _, _, false, _, _) = bucket[id] {
                removeLocallyOnly = false
            } else {
                removeLocallyOnly = true
            }
        } else {
            removeLocallyOnly = false
        }

        try mutatePendingNotes(for: hub) { current in
            if removeLocallyOnly {
                current.removeValue(forKey: id)
            } else {
                current[id] = .delete(id: id, updated: Date())
            }
        }
        publish()
        if !removeLocallyOnly {
            Task { await syncNotes() }
        }
    }

    /// Resolves a deleted-on-another-device conflict by creating a brand-new
    /// note with the preserved (or edited) content and removing the old
    /// conflicted entry.
    @discardableResult
    func resolveConflictAsNewNote(id: String, title: String? = nil, body: String? = nil) throws -> String {
        let hub = HubSettings.baseURL
        ensureCacheLoaded(for: hub)
        let bucket = pendingBucket(for: hub)
        guard case .upsert(_, let pendingTitle, let pendingBody, _, _, _, _, _, true) = bucket[id] else {
            throw NoteSaveError.conflict
        }
        if let rawTitle = title, NoteTitle.titleProblem(rawTitle) != nil {
            throw NoteSaveError.invalidTitle
        }
        let finalTitle = title.map(NoteTitle.trimmedTitle) ?? pendingTitle
        let finalBody = body ?? pendingBody
        guard !NoteTitle.isEmpty(title: finalTitle ?? "", body: finalBody) else {
            throw NoteSaveError.emptyNote
        }

        let newID = UUID().uuidString
        let now = Date()
        try mutatePendingNotes(for: hub) { current in
            current.removeValue(forKey: id)
            current[newID] = .upsert(
                id: newID, title: finalTitle, body: finalBody, created: now, updated: now,
                device: thisHubDevice, isNew: true, failure: nil, deletedConflict: false)
        }
        attemptedCreateIDs.remove(id)
        publish()
        Task { await syncNotes() }
        return newID
    }

    /// Discards a conflicted pending note entry without creating a replacement.
    func discardConflict(id: String) throws {
        let hub = HubSettings.baseURL
        ensureCacheLoaded(for: hub)
        try mutatePendingNotes(for: hub) { current in
            current.removeValue(forKey: id)
        }
        attemptedCreateIDs.remove(id)
        publish()
    }

    /// Serializes note sync passes so concurrent edits and refreshes never race.
    func syncNotes() async {
        if let current = noteSyncTask {
            noteSyncNeedsAnotherPass = true
            await current.value
            return
        }
        let task = Task {
            repeat {
                noteSyncNeedsAnotherPass = false
                await performNoteSync()
            } while noteSyncNeedsAnotherPass
        }
        noteSyncTask = task
        await task.value
        noteSyncTask = nil
    }

    private func setPendingFailure(id: String, snapshotUpdated: Date, hub: URL, message: String) {
        var bucket = pendingBucket(for: hub)
        guard
            case .upsert(
                let noteID, let title, let body, let created, let updated, let device,
                let isNew, _, let deletedConflict) = bucket[id],
            updated == snapshotUpdated
        else { return }
        bucket[id] = .upsert(
            id: noteID, title: title, body: body, created: created, updated: updated,
            device: device, isNew: isNew, failure: message, deletedConflict: deletedConflict)
        setPendingBucket(bucket, for: hub)
    }

    private func markPendingDeletedConflict(id: String, hub: URL, message: String = "Deleted on another device.") -> Bool {
        var bucket = pendingBucket(for: hub)
        guard
            case .upsert(
                let noteID, let title, let body, let created, let updated, let device,
                let isNew, _, let alreadyConflicted) = bucket[id],
            !alreadyConflicted
        else { return false }
        bucket[id] = .upsert(
            id: noteID, title: title, body: body, created: created, updated: updated,
            device: device, isNew: isNew, failure: message, deletedConflict: true)
        setPendingBucket(bucket, for: hub)
        return true
    }

    private func performNoteSync() async {
        let startedGeneration = hubGeneration
        guard let hub = HubSettings.baseURL else { return }
        ensureCacheLoaded(for: hub)

        let api = HubAPI(base: hub)

        // Step A: pull remote changes first so catalog rebuilds and remote
        // tombstones are known before flushing updates to existing notes.
        var didFullFetch = false
        var tombstonedIDs: Set<String> = []
        do {
            var state = noteSync
            var more = true
            while more {
                let after = state.revision
                if after == 0 { didFullFetch = true }
                let page = try await HubClient.notes(api, after: after)
                guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
                for note in page.notes where note.deleted {
                    tombstonedIDs.insert(note.id)
                }
                more = state.apply(page, after: after)
            }
            guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
            notesUnsupported = false

            let fetched = state
            if fetched != noteSync {
                noteSync = fetched
                await Task.detached { HubCache.save(fetched, hub: hub) }.value
                guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
            }

            // Detect deleted-on-another-device conflicts for pending edits to
            // existing hub notes (isNew == false) before flushing.
            var conflictDetected = false
            let currentBucket = pendingBucket(for: hub)
            for (id, mutation) in currentBucket {
                guard case .upsert(_, _, _, _, _, _, false, _, false) = mutation else { continue }
                let goneAfterFullFetch = didFullFetch && noteSync.notes[id] == nil
                let tombstoned = tombstonedIDs.contains(id)
                    || (noteSync.deletedRevisions[id] != nil && noteSync.notes[id] == nil)
                if goneAfterFullFetch || tombstoned {
                    if markPendingDeletedConflict(id: id, hub: hub) {
                        conflictDetected = true
                    }
                }
            }
            if conflictDetected {
                try? HubCache.savePendingStore(pendingStore)
            }
            publish()
        } catch HubClient.Failure.unsupported {
            guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
            notesUnsupported = true
            publish()
            return
        } catch {
            // Transient error: keep local and cached notes without failing hubState
            // or flushing against an unverified catalog.
            return
        }

        // Step B: flush eligible pending mutations one at a time, re-reading
        // the live pending bucket before every dispatch.
        var processedInPass: Set<String> = []
        var noteSyncDirty = false

        flushLoop: while true {
            guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
            let liveBucket = pendingBucket(for: hub)
            let nextMutation = liveBucket.values
                .filter { mutation in
                    guard !processedInPass.contains(mutation.id) else { return false }
                    switch mutation {
                    case .upsert(_, _, _, _, _, _, _, let failure, let deletedConflict):
                        return failure == nil && !deletedConflict
                    case .delete:
                        return true
                    }
                }
                .min { a, b in
                    if a.updated != b.updated { return a.updated < b.updated }
                    return a.id < b.id
                }

            guard let mutation = nextMutation else { break }

            switch mutation {
            case .upsert(let id, let title, let body, let created, let snapshotUpdated, let device, let isNew, _, _):
                let upsert = HubNoteUpsert(
                    title: title,
                    body: body,
                    created: HubTime.format(created),
                    device: device)
                inFlightNoteIDs.insert(id)
                if isNew { attemptedCreateIDs.insert(id) }
                let response: HubResponse.NoteSave
                do {
                    response = try await HubClient.putNote(api, id: id, upsert: upsert)
                } catch {
                    inFlightNoteIDs.remove(id)
                    processedInPass.insert(id)
                    continue
                }
                inFlightNoteIDs.remove(id)
                guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }

                var pendingChanged = false
                switch response {
                case .saved(let saved):
                    notesUnsupported = false
                    attemptedCreateIDs.remove(id)
                    if noteSync.update(saved) { noteSyncDirty = true }
                    var current = pendingBucket(for: hub)
                    if current[id]?.updated == snapshotUpdated {
                        current.removeValue(forKey: id)
                        setPendingBucket(current, for: hub)
                        pendingChanged = true
                    } else if case .upsert(
                        let noteID, let t, let b, let c, let u, let d, true, let f, let dc) = current[id]
                    {
                        // User edited again while create PUT was in flight; the
                        // note now exists on the hub.
                        current[id] = .upsert(
                            id: noteID, title: t, body: b, created: c, updated: u, device: d,
                            isNew: false, failure: f, deletedConflict: dc)
                        setPendingBucket(current, for: hub)
                        pendingChanged = true
                    }
                case .alreadyDeleted:
                    notesUnsupported = false
                    attemptedCreateIDs.remove(id)
                    let knownRevision = max(noteSync.notes[id]?.revision ?? 0, noteSync.deletedRevisions[id] ?? 0)
                    noteSync.notes.removeValue(forKey: id)
                    noteSync.deletedRevisions[id] = knownRevision
                    noteSyncDirty = true
                    if markPendingDeletedConflict(id: id, hub: hub) {
                        pendingChanged = true
                    }
                case .badTitle:
                    notesUnsupported = false
                    setPendingFailure(
                        id: id, snapshotUpdated: snapshotUpdated, hub: hub,
                        message: "Title can have up to \(NoteTitle.maxTitleLength) characters and no line breaks.")
                    pendingChanged = true
                case .emptyNote:
                    notesUnsupported = false
                    setPendingFailure(
                        id: id, snapshotUpdated: snapshotUpdated, hub: hub,
                        message: "Write a title or body to save this note.")
                    pendingChanged = true
                case .rejected(let message):
                    notesUnsupported = false
                    setPendingFailure(id: id, snapshotUpdated: snapshotUpdated, hub: hub, message: message)
                    pendingChanged = true
                case .unsupported:
                    notesUnsupported = true
                    publish()
                    break flushLoop
                case .failed:
                    processedInPass.insert(id)
                }

                if pendingChanged {
                    try? HubCache.savePendingStore(pendingStore)
                    publish()
                }

            case .delete(let id, let snapshotUpdated):
                inFlightNoteIDs.insert(id)
                let response: HubResponse.NoteDelete
                do {
                    response = try await HubClient.deleteNote(api, id: id)
                } catch {
                    inFlightNoteIDs.remove(id)
                    processedInPass.insert(id)
                    continue
                }
                inFlightNoteIDs.remove(id)
                guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }

                var pendingChanged = false
                switch response {
                case .deleted(let tombstone):
                    notesUnsupported = false
                    attemptedCreateIDs.remove(id)
                    if noteSync.update(tombstone) { noteSyncDirty = true }
                    var current = pendingBucket(for: hub)
                    if current[id]?.updated == snapshotUpdated {
                        current.removeValue(forKey: id)
                        setPendingBucket(current, for: hub)
                        pendingChanged = true
                    }
                case .notFound:
                    notesUnsupported = false
                    attemptedCreateIDs.remove(id)
                    if noteSync.notes.removeValue(forKey: id) != nil { noteSyncDirty = true }
                    var current = pendingBucket(for: hub)
                    if current[id]?.updated == snapshotUpdated {
                        current.removeValue(forKey: id)
                        setPendingBucket(current, for: hub)
                        pendingChanged = true
                    }
                case .unsupported:
                    notesUnsupported = true
                    publish()
                    break flushLoop
                case .failed:
                    processedInPass.insert(id)
                }

                if pendingChanged {
                    try? HubCache.savePendingStore(pendingStore)
                    publish()
                }
            }
        }

        guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
        if noteSyncDirty {
            let savedState = noteSync
            await Task.detached { HubCache.save(savedState, hub: hub) }.value
            guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
            publish()
        }
    }

    // MARK: - Refreshing

    /// Show what's on disk at once, then ask the hub for what changed.
    /// Overlapping calls (the timer, pull to refresh, a finished recording)
    /// share one pass.
    func refresh() async {
        if let refreshing { return await refreshing.value }
        let pass = Task { await performRefresh() }
        refreshing = pass
        await pass.value
        refreshing = nil
    }

    /// Give every finished recording its session id and start whatever
    /// upload or commit it still needs, clear out audio past its keep date,
    /// then refresh.
    func sendFinished() async {
        let folders = await Task.detached { Self.localFolders() }.value
        let reset = resetMissingRounds
        resetMissingRounds = false
        await HubSender.shared.reconcile(folders: folders, catalog: catalog, resetMissingRounds: reset)
        pruneSentAudio()
        await refresh()
    }

    /// The address was changed in Settings: start over with the new hub.
    func hubAddressChanged() {
        hubGeneration += 1
        let hub = HubSettings.baseURL
        hubState = hub == nil ? .notSet : .unknown
        notesUnsupported = false
        catalog = nil
        resetMissingRounds = true
        inFlightNoteIDs.removeAll()
        attemptedCreateIDs.removeAll()
        cacheLoaded = false
        syncedHub = nil
        sync = HubSyncState()
        noteSync = HubNoteSyncState()
        ensureCacheLoaded(for: hub)
        publish()
        Task { await sendFinished() }
    }

    /// A folder with audio but no meta.json was cut off by the app quitting
    /// mid-recording; give it a manifest so it isn't lost. Called at launch,
    /// before anything can be recording.
    func recoverUnfinished() {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: Self.sessionsDir, includingPropertiesForKeys: nil)
        else { return }
        for dir in dirs where !SessionFolder.isFinished(dir) {
            let files = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasSuffix(".caf") }
                .sorted()
                .compactMap { name in Self.audio(of: dir.appendingPathComponent(name)).map { (name, $0) } }
            guard !files.isEmpty else {
                try? fm.removeItem(at: dir)
                continue
            }
            let created = (try? fm.attributesOfItem(atPath: dir.path)[.creationDate] as? Date) ?? Date()
            try? SessionManifest(recovering: files, started: created).write(to: dir)
        }
    }

    /// Frame count and format of a finished segment file.
    nonisolated static func audio(of url: URL) -> SegmentAudio? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        return SegmentAudio(
            frames: file.length, sampleRateHz: Int(file.fileFormat.sampleRate),
            channels: Int(file.fileFormat.channelCount))
    }

    private func performRefresh() async {
        let startedGeneration = hubGeneration
        let hub = HubSettings.baseURL
        ensureCacheLoaded(for: hub)
        local = await Task.detached { Self.scanLocal() }.value
        guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
        publish()

        guard let hub else {
            hubState = .notSet
            loaded = true
            return
        }
        let api = HubAPI(base: hub)
        do {
            var state = sync
            var more = true
            while more {
                let after = state.revision
                more = state.apply(try await HubClient.sessions(api, after: after), after: after)
                guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
                // A new catalog makes what the hub listed before meaningless
                // to the old-folder decisions until the refetch completes.
                if state.catalog != sync.catalog { catalog = nil }
            }
            // The address may have changed while the pages loaded.
            guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
            // Names saved while the pages loaded gave a session a newer
            // revision than a page may have had.
            if state.catalog == sync.catalog {
                for session in sync.sessions.values { state.update(session) }
            }
            let fetched = state
            if fetched != sync {
                sync = fetched
                await Task.detached { HubCache.save(fetched, hub: hub) }.value
                guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
            }
            catalog = HubCatalog(fetched.sessions.values)
            hubState = .reachable
        } catch {
            guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
            hubState = .unreachable
        }
        loaded = true
        publish()

        guard hubState == .reachable else { return }
        Task { await syncNotes() }
        // The hub is back: anything that stalled while it was away goes now,
        // and old iCloud folders the hub doesn't have start their upload.
        let catalog = catalog
        if local.contains(where: {
            HubFolderPolicy.needsUpload(
                name: $0.name, delivery: $0.delivery, legacySent: $0.legacySent, catalog: catalog)
        }) {
            let folders = await Task.detached { Self.localFolders() }.value
            guard hubGeneration == startedGeneration, HubSettings.baseURL == hub else { return }
            await HubSender.shared.reconcile(folders: folders, catalog: catalog, resetMissingRounds: false)
        }
        Task { await prefetchTranscripts(api: api, hub: hub, generation: startedGeneration) }
    }

    /// A delivery step finished in the background session.
    private func reloadLocal() {
        Task {
            local = await Task.detached { Self.scanLocal() }.value
            publish()
        }
    }

    private func publish() {
        recordings = RecordingSummary.merge(
            local: local, hub: Array(sync.sessions.values), transcripts: texts.mapValues(\.text),
            thisDevice: HubSettings.deviceID)
        notes = NoteSummary.merge(
            hub: Array(noteSync.notes.values), pending: pendingBucket(for: syncedHub),
            thisDevice: HubSettings.deviceID)
    }

    /// Search covers transcript text, so fetch the transcripts not cached
    /// yet (or changed since), a few at a time.
    private func prefetchTranscripts(api: HubAPI, hub: URL, generation: Int) async {
        guard !prefetching else { return }
        prefetching = true
        defer { prefetching = false }
        let wanted = sync.sessions.values
            .filter { $0.status == .transcribed && texts[$0.id]?.revision != $0.revision }
            .sorted { $0.revision > $1.revision }
            .map { ($0.id, $0.revision) }
        guard !wanted.isEmpty else { return }

        await withTaskGroup(of: (String, HubCache.Text)?.self) { group in
            var pending = wanted.makeIterator()
            func fetchNext() {
                guard let (id, revision) = pending.next() else { return }
                group.addTask {
                    guard let transcript = try? await HubClient.transcript(api, id: id) else { return nil }
                    HubCache.save(transcript, id: id, revision: revision)
                    return (id, HubCache.Text(revision: revision, text: transcript.fullText))
                }
            }
            for _ in 0..<Self.prefetchWidth { fetchNext() }
            var fetched = 0
            for await result in group {
                guard hubGeneration == generation, HubSettings.baseURL == hub else {
                    group.cancelAll()
                    return
                }
                if let (id, text) = result {
                    texts[id] = text
                    fetched += 1
                    if fetched % 10 == 0 { publish() }
                }
                fetchNext()
            }
        }
        guard hubGeneration == generation, HubSettings.baseURL == hub else { return }
        publish()
    }

    // MARK: - Local folders

    nonisolated private static func scanLocal() -> [LocalSession] {
        localFolders().compactMap { dir -> LocalSession? in
            readJSON(SessionManifest.self, at: dir.appendingPathComponent("meta.json")).map {
                LocalSession(
                    name: dir.lastPathComponent, manifest: $0, delivery: HubDelivery.read(in: dir),
                    legacySent: HubDelivery.isLegacySent(dir))
            }
        }
    }

    nonisolated private static func localFolders() -> [URL] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil)) ?? []
        return dirs.filter(SessionFolder.isFinished).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    nonisolated private static func readJSON<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Only recordings the hub has lose their audio here.
    private func pruneSentAudio() {
        let cutoff = Date().addingTimeInterval(-Self.keepAudio)
        for dir in Self.localFolders() {
            let started = SessionFolder.date(fromName: dir.lastPathComponent) ?? .distantFuture
            guard started < cutoff,
                HubFolderPolicy.mayPruneAudio(
                    name: dir.lastPathComponent, delivery: HubDelivery.read(in: dir),
                    legacySent: HubDelivery.isLegacySent(dir), catalog: catalog)
            else { continue }
            try? FileManager.default.removeItem(at: dir)
        }
    }
}
