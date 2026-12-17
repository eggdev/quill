import AppKit
import Observation
import SwiftUI

/// Persistent offline queue of unsent note mutations for `.client` mode,
/// stored at `~/Library/Application Support/quill/pending-notes.json` keyed by
/// hub base URL.
struct PendingNoteMutation: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case upsert
        case delete
    }

    var kind: Kind
    var id: String
    var title: String?
    var body: String?
    var created: String?
    var device: HubDevice?
    var queuedAt: String
}

struct PendingNotesStore: Sendable {
    static let defaultURL = Config.supportDir.appendingPathComponent("pending-notes.json")

    let fileURL: URL

    init(fileURL: URL = PendingNotesStore.defaultURL) {
        self.fileURL = fileURL
    }

    func load(for hubURL: URL) -> [PendingNoteMutation] {
        readAll()[Self.hubKey(hubURL)] ?? []
    }

    func enqueueUpsert(
        for hubURL: URL, id: String, title: String?, body: String, created: String?, device: HubDevice,
        now: Date = Date()
    ) throws {
        var all = readAll()
        let key = Self.hubKey(hubURL)
        var items = all[key] ?? []
        let preservedCreated = items.first(where: { $0.id == id && $0.kind == .upsert })?.created
        items.removeAll { $0.id == id }
        items.append(
            PendingNoteMutation(
                kind: .upsert,
                id: id,
                title: title,
                body: body,
                created: created ?? preservedCreated,
                device: device,
                queuedAt: NoteFile.formatISO8601(now)
            ))
        all[key] = items
        try writeAll(all)
    }

    func enqueueDelete(for hubURL: URL, id: String, now: Date = Date()) throws {
        var all = readAll()
        let key = Self.hubKey(hubURL)
        var items = all[key] ?? []
        items.removeAll { $0.id == id }
        items.append(
            PendingNoteMutation(
                kind: .delete,
                id: id,
                title: nil,
                body: nil,
                created: nil,
                device: nil,
                queuedAt: NoteFile.formatISO8601(now)
            ))
        all[key] = items
        try writeAll(all)
    }

    func remove(for hubURL: URL, id: String) throws {
        var all = readAll()
        let key = Self.hubKey(hubURL)
        guard var items = all[key] else { return }
        items.removeAll { $0.id == id }
        if items.isEmpty {
            all.removeValue(forKey: key)
        } else {
            all[key] = items
        }
        try writeAll(all)
    }

    static func hubKey(_ url: URL) -> String {
        url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func readAll() -> [String: [PendingNoteMutation]] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        return (try? JSONDecoder().decode([String: [PendingNoteMutation]].self, from: data)) ?? [:]
    }

    private func writeAll(_ all: [String: [PendingNoteMutation]]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(all).write(to: fileURL, options: .atomic)
    }
}

/// Menu-bar Notes window (`New note…` / `Notes…`). Runs cleanly inside quill's
/// `.accessory` process and works identically across `.hub` (direct
/// `HubService`), `.standalone` (direct `<root>/notes/`), and `.client`
/// (`HubClient`).
@MainActor
final class NotesWindowController: NSObject, NSWindowDelegate {
    enum Backend {
        case hub(root: URL, service: () -> HubService?)
        case standalone(root: URL)
        case client(URL)
    }

    /// Retained target for the minimal main menu's `⌘Q` item so quitting
    /// routes through `AppController.shutdown()` instead of raw `terminate(_:)`.
    @MainActor
    private final class MenuActionTarget: NSObject {
        private let onQuit: @MainActor () -> Void

        init(onQuit: @escaping @MainActor () -> Void) {
            self.onQuit = onQuit
        }

        @objc func quit(_ sender: Any?) {
            onQuit()
        }
    }

    private static var menuTarget: MenuActionTarget?

    private let model: NotesViewModel
    private let onQuit: @MainActor () -> Void
    private var window: NSWindow?

    init(
        backend: Backend,
        pendingStore: PendingNotesStore = PendingNotesStore(),
        onQuit: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) {
        self.model = NotesViewModel(backend: backend, pendingStore: pendingStore)
        self.onQuit = onQuit
        super.init()
    }

    func showNotes() {
        ensureWindow()
        model.refresh(preservingDraft: true)
        present()
    }

    func showNewNote() {
        ensureWindow()
        model.startNewNote()
        model.refresh(preservingDraft: true)
        present()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.hasUnsavedChanges else { return true }
        if model.isDraftValid {
            Task { @MainActor [weak self, weak sender] in
                guard let self, let sender else { return }
                let saved = await self.model.performSave()
                if saved {
                    sender.close()
                } else {
                    let choice = self.model.promptUnsaved(
                        reason: self.model.errorMessage ?? "Your changes could not be saved.",
                        canSave: self.model.isDraftValid
                    )
                    switch choice {
                    case .save:
                        if await self.model.performSave() {
                            sender.close()
                        }
                    case .discard:
                        self.model.discardCurrentEdits()
                        sender.close()
                    case .cancel:
                        break
                    }
                }
            }
            return false
        }
        let choice = model.promptUnsaved(
            reason: model.validationError ?? "Your unsaved edits cannot be saved as written.",
            canSave: false
        )
        switch choice {
        case .discard:
            model.discardCurrentEdits()
            return true
        case .save, .cancel:
            return false
        }
    }

    private func present() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private func ensureWindow() {
        Self.ensureStandardMainMenu(onQuit: onQuit)
        if window != nil { return }
        let host = NSHostingController(rootView: NotesView(model: model))
        let win = NSWindow(contentViewController: host)
        win.title = "Quill Notes"
        win.setContentSize(NSSize(width: 820, height: 540))
        win.minSize = NSSize(width: 620, height: 380)
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        window = win
    }

    /// `.accessory` daemons have no default main menu, which disables standard
    /// Cut/Copy/Paste/Undo/Select All/Close shortcuts in windows unless we
    /// install a minimal menu bar. `⌘Q` always routes through `onQuit` so any
    /// active recording is stopped and finalized before terminating.
    static func ensureStandardMainMenu(onQuit: @escaping @MainActor () -> Void) {
        let target = MenuActionTarget(onQuit: onQuit)
        menuTarget = target

        if let existing = NSApp.mainMenu,
            let appMenu = existing.items.first?.submenu,
            let quitItem = appMenu.items.first(where: { $0.keyEquivalent == "q" })
        {
            quitItem.target = target
            quitItem.action = #selector(MenuActionTarget.quit(_:))
            return
        }

        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let quitItem = NSMenuItem(title: "Quit quill", action: #selector(MenuActionTarget.quit(_:)), keyEquivalent: "q")
        quitItem.target = target
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }
}

@MainActor
@Observable
final class NotesViewModel {
    enum UnsavedChoice: Equatable {
        case save
        case discard
        case cancel
    }

    private let backend: NotesWindowController.Backend
    let pendingStore: PendingNotesStore

    var notes: [HubNote] = []
    var selectedID: String?
    /// Stable UUID for the active editor session (allocated once when a new
    /// draft starts and reused across retries, or equal to the selected note's
    /// UUID).
    private(set) var draftID: String?
    private(set) var draftCreated: String?
    /// Monotonically incremented on every user edit to `draftTitle` or `draftBody`.
    private(set) var editGeneration = 0
    private var isSyncingDraft = false

    var searchText = ""
    var draftTitle = "" {
        didSet {
            guard !isSyncingDraft, draftTitle != oldValue else { return }
            editGeneration += 1
            statusMessage = nil
        }
    }
    var draftBody = "" {
        didSet {
            guard !isSyncingDraft, draftBody != oldValue else { return }
            editGeneration += 1
            statusMessage = nil
        }
    }
    var isNewDraft = false
    var isLoading = false
    var isSaving = false
    var statusMessage: String?
    var errorMessage: String?
    var focusRequest = 0

    /// Injectable confirmation hook for tests; defaults to a native `NSAlert`.
    var confirmUnsavedHandler: (@MainActor (_ reason: String, _ canSave: Bool) -> UnsavedChoice)?

    init(backend: NotesWindowController.Backend, pendingStore: PendingNotesStore = PendingNotesStore()) {
        self.backend = backend
        self.pendingStore = pendingStore
    }

    var selectedNote: HubNote? {
        guard let selectedID else { return nil }
        return notes.first { $0.id == selectedID }
    }

    var filteredNotes: [HubNote] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return notes }
        return notes.filter { note in
            (note.title?.lowercased().contains(q) ?? false)
                || note.body.lowercased().contains(q)
                || note.name.lowercased().contains(q)
        }
    }

    var hasUnsavedChanges: Bool {
        if isNewDraft {
            return !draftTitle.trimmingCharacters(in: .whitespaces).isEmpty
                || !draftBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let note = selectedNote else { return false }
        return draftTitle != (note.title ?? "") || draftBody != note.body
    }

    var validationError: String? {
        guard isNewDraft || selectedNote != nil else { return nil }
        do {
            let cleaned = try NoteFile.cleanTitle(draftTitle)
            try NoteFile.validateNonEmpty(title: cleaned, body: draftBody)
            return nil
        } catch {
            return "\(error)"
        }
    }

    var isDraftValid: Bool {
        validationError == nil
    }

    var canSave: Bool {
        !isSaving && hasUnsavedChanges && isDraftValid
    }

    func selectNote(id: String?) {
        if id == selectedID && !isNewDraft { return }
        guardTransition {
            self.applySelection(id)
        }
    }

    func startNewNote() {
        if isNewDraft && !hasUnsavedChanges {
            if draftID == nil {
                draftID = UUID().uuidString
                draftCreated = NoteFile.formatISO8601(Date())
            }
            focusRequest += 1
            return
        }
        guardTransition {
            self.applyNewDraft()
        }
    }

    func discardCurrentEdits() {
        if isNewDraft {
            isNewDraft = false
            draftCreated = nil
            applySelection(notes.first?.id)
        } else {
            syncDraftFromSelection()
        }
    }

    func refresh(preservingDraft: Bool = false) {
        guard !isLoading else { return }
        isLoading = true
        let capturedDraftID = draftID
        let capturedGen = editGeneration
        Task {
            defer { isLoading = false }
            await performRefresh(preservingDraft: preservingDraft, capturedDraftID: capturedDraftID, capturedGen: capturedGen)
        }
    }

    func performRefresh(
        preservingDraft: Bool = false, capturedDraftID: String? = nil, capturedGen: Int? = nil
    ) async {
        let initialDraftID = capturedDraftID ?? draftID
        let initialGen = capturedGen ?? editGeneration
        var flushError: String?
        if case .client(let url) = backend {
            flushError = await flushPending(for: url)
        }
        do {
            var fetched = try await fetchAllNotes()
            if case .client(let url) = backend {
                fetched = overlayPending(fetched, for: url)
            }
            notes = fetched
            errorMessage = flushError

            // Never clobber an active draft or edits made while refresh was in flight.
            let editorUnchanged = (draftID == initialDraftID && editGeneration == initialGen)
            guard editorUnchanged else { return }
            if isNewDraft || hasUnsavedChanges { return }

            if let current = selectedID, fetched.contains(where: { $0.id == current }) {
                syncDraftFromSelection()
            } else if !preservingDraft || selectedID != nil {
                applySelection(fetched.first?.id)
            } else if selectedID == nil {
                applySelection(fetched.first?.id)
            }
        } catch {
            if case .client(let url) = backend {
                notes = overlayPending(notes, for: url)
            }
            errorMessage = flushError ?? "\(error)"
        }
    }

    func save() {
        Task {
            _ = await performSave()
        }
    }

    /// Persist the active draft. Returns true if persisted (or durably queued
    /// offline for `.client`), false if validation or persistence failed.
    @discardableResult
    func performSave() async -> Bool {
        guard !isSaving else { return false }
        errorMessage = nil
        statusMessage = nil

        let cleanedTitle: String?
        do {
            cleanedTitle = try NoteFile.cleanTitle(draftTitle)
            try NoteFile.validateNonEmpty(title: cleanedTitle, body: draftBody)
        } catch {
            errorMessage = "\(error)"
            return false
        }

        let id: String
        if let existingDraftID = draftID {
            id = existingDraftID
        } else {
            let newID = selectedID ?? UUID().uuidString
            draftID = newID
            id = newID
        }
        let isCreating = isNewDraft
        let createdTimestamp: String?
        if isCreating {
            let ts = draftCreated ?? NoteFile.formatISO8601(Date())
            draftCreated = ts
            createdTimestamp = ts
        } else {
            createdTimestamp = nil
        }

        let body = draftBody
        let capturedDraftID = id
        let capturedGen = editGeneration
        isSaving = true
        defer { isSaving = false }

        do {
            let device = try DeviceIdentity.device()
            let outcome = try await persistNote(
                id: id, title: cleanedTitle, body: body, created: createdTimestamp, device: device)
            upsertInList(outcome.note)

            if draftID == capturedDraftID {
                isNewDraft = false
                selectedID = outcome.note.id
                draftID = outcome.note.id
                draftCreated = nil
                if editGeneration == capturedGen {
                    applyDraft(title: outcome.note.title ?? "", body: outcome.note.body)
                    if let offlineWarning = outcome.offlineWarning {
                        statusMessage = "Saved offline — will sync when hub is reachable"
                        errorMessage = offlineWarning
                    } else {
                        statusMessage = "Saved"
                        errorMessage = nil
                    }
                }
            }
            return true
        } catch {
            errorMessage = "\(error)"
            return false
        }
    }

    func deleteSelected() {
        guard !isSaving else { return }
        if isNewDraft {
            discardCurrentEdits()
            return
        }
        guard let id = selectedID else { return }
        errorMessage = nil
        statusMessage = nil
        let capturedDraftID = draftID
        let capturedGen = editGeneration
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                let offlineWarning = try await removeNote(id: id)
                notes.removeAll { $0.id == id }
                if draftID == capturedDraftID && editGeneration == capturedGen {
                    applySelection(notes.first?.id)
                    if let offlineWarning {
                        statusMessage = "Delete queued offline"
                        errorMessage = offlineWarning
                    } else {
                        statusMessage = "Deleted"
                    }
                }
            } catch {
                errorMessage = "\(error)"
            }
        }
    }

    func promptUnsaved(reason: String, canSave: Bool) -> UnsavedChoice {
        if let confirmUnsavedHandler {
            return confirmUnsavedHandler(reason, canSave)
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unsaved Changes"
        alert.informativeText = reason
        if canSave {
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Discard")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: return .save
            case .alertSecondButtonReturn: return .discard
            default: return .cancel
            }
        } else {
            alert.addButton(withTitle: "Discard")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: return .discard
            default: return .cancel
            }
        }
    }

    // MARK: - Transitions

    private func guardTransition(_ action: @escaping @MainActor () -> Void) {
        guard hasUnsavedChanges else {
            action()
            return
        }
        if isDraftValid {
            Task { @MainActor in
                if await self.performSave() {
                    action()
                } else {
                    let choice = self.promptUnsaved(
                        reason: self.errorMessage ?? "Your changes could not be saved.",
                        canSave: self.isDraftValid
                    )
                    switch choice {
                    case .save:
                        if await self.performSave() { action() }
                    case .discard:
                        self.discardCurrentEdits()
                        action()
                    case .cancel:
                        break
                    }
                }
            }
        } else {
            let choice = promptUnsaved(
                reason: validationError ?? "Your unsaved edits cannot be saved as written.",
                canSave: false
            )
            switch choice {
            case .discard:
                discardCurrentEdits()
                action()
            case .save, .cancel:
                break
            }
        }
    }

    private func applyNewDraft() {
        isNewDraft = true
        selectedID = nil
        draftID = UUID().uuidString
        draftCreated = NoteFile.formatISO8601(Date())
        applyDraft(title: "", body: "")
        statusMessage = nil
        errorMessage = nil
        focusRequest += 1
    }

    private func applySelection(_ id: String?) {
        selectedID = id
        isNewDraft = false
        draftCreated = nil
        draftID = id
        syncDraftFromSelection()
    }

    private func syncDraftFromSelection() {
        if let note = selectedNote {
            isNewDraft = false
            draftID = note.id
            draftCreated = nil
            applyDraft(title: note.title ?? "", body: note.body)
            statusMessage = nil
            errorMessage = nil
        } else if !isNewDraft {
            draftID = nil
            draftCreated = nil
            applyDraft(title: "", body: "")
        }
    }

    private func applyDraft(title: String, body: String) {
        isSyncingDraft = true
        draftTitle = title
        draftBody = body
        isSyncingDraft = false
    }

    private func upsertInList(_ note: HubNote) {
        notes.removeAll { $0.id == note.id }
        notes.insert(note, at: 0)
        notes.sort { ($0.updated, $0.name) > ($1.updated, $1.name) }
    }

    // MARK: - Persistence & offline client queue

    private struct PersistOutcome {
        var note: HubNote
        var offlineWarning: String? = nil
    }

    private func fetchAllNotes() async throws -> [HubNote] {
        switch backend {
        case .hub(let root, let service):
            if let hub = service() {
                return try await hub.allLiveNotes()
            }
            return NoteStore.listOnDisk(root: root, defaultDevice: try DeviceIdentity.device())
        case .standalone(let root):
            return NoteStore.listOnDisk(root: root, defaultDevice: try DeviceIdentity.device())
        case .client(let url):
            return try await HubClient(base: url).allLiveNotes()
        }
    }

    private func persistNote(
        id: String, title: String?, body: String, created: String?, device: HubDevice
    ) async throws -> PersistOutcome {
        switch backend {
        case .hub(let root, let service):
            if let hub = service() {
                switch try await hub.upsertNote(id: id, title: title, body: body, created: created, device: device) {
                case .created(let note), .updated(let note): return PersistOutcome(note: note)
                }
            }
            let saved = try NoteStore.saveOnDisk(root: root, id: id, title: title, body: body, created: created, device: device)
            return PersistOutcome(note: saved)
        case .standalone(let root):
            let saved = try NoteStore.saveOnDisk(root: root, id: id, title: title, body: body, created: created, device: device)
            return PersistOutcome(note: saved)
        case .client(let url):
            try pendingStore.enqueueUpsert(for: url, id: id, title: title, body: body, created: created, device: device)
            do {
                let saved = try await HubClient(base: url).saveNote(
                    id: id, title: title, body: body, created: created, device: device)
                try? pendingStore.remove(for: url, id: id)
                return PersistOutcome(note: saved)
            } catch let error as HubClient.Failure where error.isTransientUnreachable {
                let existing = notes.first { $0.id == id }
                let nowStr = NoteFile.formatISO8601(Date())
                let localNote = HubNote(
                    id: id,
                    name: existing?.name ?? NoteFile.folderBase(created: Date(), device: device),
                    device: existing?.device ?? device,
                    title: title,
                    body: body,
                    preview: NoteFile.preview(of: body),
                    created: existing?.created ?? created ?? nowStr,
                    updated: nowStr,
                    revision: existing?.revision ?? 0,
                    deleted: false
                )
                return PersistOutcome(note: localNote, offlineWarning: "\(error)")
            } catch {
                try? pendingStore.remove(for: url, id: id)
                throw error
            }
        }
    }

    private func removeNote(id: String) async throws -> String? {
        switch backend {
        case .hub(let root, let service):
            if let hub = service() {
                _ = try await hub.deleteNote(id: id)
                return nil
            }
            _ = try NoteStore.deleteOnDisk(root: root, id: id)
            return nil
        case .standalone(let root):
            _ = try NoteStore.deleteOnDisk(root: root, id: id)
            return nil
        case .client(let url):
            try pendingStore.enqueueDelete(for: url, id: id)
            do {
                _ = try await HubClient(base: url).deleteNote(id: id)
                try? pendingStore.remove(for: url, id: id)
                return nil
            } catch HubClient.Failure.rejected(code: "not_found", _) {
                try? pendingStore.remove(for: url, id: id)
                return nil
            } catch let error as HubClient.Failure where error.isTransientUnreachable {
                return "\(error)"
            } catch {
                try? pendingStore.remove(for: url, id: id)
                throw error
            }
        }
    }

    private func flushPending(for url: URL) async -> String? {
        let items = pendingStore.load(for: url)
        guard !items.isEmpty else { return nil }
        let client = HubClient(base: url)
        for item in items {
            do {
                switch item.kind {
                case .upsert:
                    _ = try await client.saveNote(
                        id: item.id, title: item.title, body: item.body ?? "", created: item.created, device: item.device)
                    try? pendingStore.remove(for: url, id: item.id)
                case .delete:
                    _ = try await client.deleteNote(id: item.id)
                    try? pendingStore.remove(for: url, id: item.id)
                }
            } catch let error as HubClient.Failure where error.isTransientUnreachable {
                return "\(error)"
            } catch {
                // Non-retryable 4xx (e.g. already_deleted, not_found) — drop stale pending item.
                try? pendingStore.remove(for: url, id: item.id)
            }
        }
        return nil
    }

    private func overlayPending(_ fetched: [HubNote], for url: URL) -> [HubNote] {
        let items = pendingStore.load(for: url)
        guard !items.isEmpty else { return fetched }
        var byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
        for item in items {
            switch item.kind {
            case .delete:
                byID.removeValue(forKey: item.id)
            case .upsert:
                let existing = byID[item.id]
                let body = item.body ?? ""
                let device = existing?.device ?? item.device ?? HubDevice(id: "", name: "This Mac", kind: .mac)
                byID[item.id] = HubNote(
                    id: item.id,
                    name: existing?.name ?? NoteFile.folderBase(created: Date(), device: device),
                    device: device,
                    title: item.title,
                    body: body,
                    preview: NoteFile.preview(of: body),
                    created: existing?.created ?? item.created ?? item.queuedAt,
                    updated: item.queuedAt,
                    revision: existing?.revision ?? 0,
                    deleted: false
                )
            }
        }
        return byID.values.sorted { ($0.updated, $0.name) > ($1.updated, $1.name) }
    }
}

private struct NotesView: View {
    @Bindable var model: NotesViewModel
    @FocusState private var titleFocused: Bool

    var body: some View {
        NavigationSplitView {
            List(
                model.filteredNotes,
                selection: Binding(
                    get: { model.selectedID },
                    set: { model.selectNote(id: $0) }
                )
            ) { note in
                VStack(alignment: .leading, spacing: 3) {
                    Text(note.title ?? "Untitled")
                        .font(.headline)
                        .lineLimit(1)
                    if !note.preview.isEmpty {
                        Text(note.preview)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Text(Self.formatDate(note.updated))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 2)
                .tag(note.id)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
            .searchable(text: $model.searchText, prompt: "Search notes")
            .toolbar {
                ToolbarItemGroup {
                    Button {
                        model.startNewNote()
                    } label: {
                        Label("New Note", systemImage: "square.and.pencil")
                    }
                    .keyboardShortcut("n", modifiers: .command)
                    .help("New Note (⌘N)")

                    Button {
                        model.refresh()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isLoading)
                    .help("Refresh Notes")
                }
            }
        } detail: {
            if model.isNewDraft || model.selectedNote != nil {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Title", text: $model.draftTitle)
                            .textFieldStyle(.plain)
                            .font(.title2.weight(.semibold))
                            .focused($titleFocused)

                        if let note = model.selectedNote, !model.isNewDraft {
                            Text("\(Self.formatDate(note.updated)) · \(note.device.name)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("New note")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 10)

                    Divider()

                    TextEditor(text: $model.draftBody)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)

                    Divider()

                    HStack(spacing: 12) {
                        if let error = model.errorMessage {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                            Button("Retry") {
                                if model.canSave {
                                    model.save()
                                } else {
                                    model.refresh()
                                }
                            }
                            .controlSize(.small)
                            .disabled(model.isSaving || model.isLoading)
                        } else if model.hasUnsavedChanges, let validation = model.validationError {
                            Text(validation)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        } else if let status = model.statusMessage {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.selectedNote != nil || model.isNewDraft {
                            Button(role: .destructive) {
                                model.deleteSelected()
                            } label: {
                                Text(model.isNewDraft ? "Discard" : "Delete")
                            }
                            .disabled(model.isSaving)
                        }
                        Button("Save") {
                            model.save()
                        }
                        .keyboardShortcut("s", modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canSave)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .onChange(of: model.focusRequest) { _, _ in
                    titleFocused = true
                }
                .onAppear {
                    if model.isNewDraft {
                        titleFocused = true
                    }
                }
            } else {
                ContentUnavailableView {
                    Label(
                        model.errorMessage != nil ? "Couldn't Load Notes" : "No Note Selected",
                        systemImage: model.errorMessage != nil ? "exclamationmark.triangle" : "note.text"
                    )
                } description: {
                    if let error = model.errorMessage {
                        Text(error)
                            .foregroundStyle(.red)
                    } else {
                        Text("Select a note from the sidebar or create a new one.")
                    }
                } actions: {
                    if model.errorMessage != nil {
                        Button("Retry") {
                            model.refresh()
                        }
                        .disabled(model.isLoading)
                    }
                    Button("New Note") {
                        model.startNewNote()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private static func formatDate(_ iso: String) -> String {
        guard let date = NoteFile.parseISO8601(iso) else { return iso }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
