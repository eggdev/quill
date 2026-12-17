import QuillKit
import SwiftUI

/// Creates a new manual note (in a sheet) or edits an existing one in place.
struct NoteEditorView: View {
    let noteID: String?
    let library: Library

    @State private var title: String
    @State private var noteBody: String
    @State private var initialTitle: String
    @State private var initialBody: String
    @State private var confirmingDelete = false
    @State private var confirmingDiscard = false
    @State private var confirmingEmptyDelete = false
    @State private var saveError: String?
    @State private var didDelete = false
    @FocusState private var focusedField: Field?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private enum Field: Hashable {
        case title
        case body
    }

    /// Create mode, presented in a sheet.
    init(library: Library) {
        self.noteID = nil
        self.library = library
        _title = State(initialValue: "")
        _noteBody = State(initialValue: "")
        _initialTitle = State(initialValue: "")
        _initialBody = State(initialValue: "")
    }

    /// Edit mode, pushed onto the Notes navigation stack.
    init(noteID: String, library: Library) {
        self.noteID = noteID
        self.library = library
        let existing = library.notes.first { $0.id == noteID }
        let existingTitle = existing?.title ?? ""
        let existingBody = existing?.body ?? ""
        _title = State(initialValue: existingTitle)
        _noteBody = State(initialValue: existingBody)
        _initialTitle = State(initialValue: existingTitle)
        _initialBody = State(initialValue: existingBody)
    }

    private var isCreating: Bool { noteID == nil }

    private var existingNote: NoteSummary? {
        guard let noteID else { return nil }
        return library.notes.first { $0.id == noteID }
    }

    private var conflictReason: String? {
        guard case .conflict(let reason) = existingNote?.syncState else { return nil }
        return reason
    }

    private var isConflict: Bool { conflictReason != nil }

    private var hasUnsavedChanges: Bool {
        title != initialTitle || noteBody != initialBody
    }

    private var titleProblem: String? {
        switch NoteTitle.titleProblem(title) {
        case .tooLong?: "Title can have up to \(NoteTitle.maxTitleLength) characters."
        case .controlCharacter?: "Title can't have line breaks or control characters."
        case nil: nil
        }
    }

    private var isEmptyNote: Bool {
        NoteTitle.isEmpty(title: title, body: noteBody)
    }

    private var canSave: Bool {
        !isEmptyNote && titleProblem == nil
    }

    private var shareText: String {
        let trimmedTitle = NoteTitle.trimmedTitle(title)
        let trimmedBody = noteBody.trimmingCharacters(in: .whitespacesAndNewlines)
        return switch (trimmedTitle, trimmedBody.isEmpty) {
        case (let t?, false): "\(t)\n\n\(trimmedBody)"
        case (let t?, true): t
        case (nil, false): trimmedBody
        case (nil, true): ""
        }
    }

    var body: some View {
        if isCreating {
            NavigationStack {
                editorContent
                    .navigationTitle("New Note")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") {
                                if !isEmptyNote {
                                    confirmingDiscard = true
                                } else {
                                    dismiss()
                                }
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                saveError = nil
                                do {
                                    try library.saveNote(title: title, body: noteBody)
                                    dismiss()
                                } catch {
                                    saveError = error.localizedDescription
                                }
                            }
                            .disabled(!canSave)
                        }
                    }
                    .confirmationDialog(
                        "Discard this note?", isPresented: $confirmingDiscard, titleVisibility: .visible
                    ) {
                        Button("Discard", role: .destructive) { dismiss() }
                        Button("Keep Editing", role: .cancel) {}
                    }
                    .interactiveDismissDisabled(!isEmptyNote)
            }
            .onAppear { focusedField = .title }
        } else {
            editorContent
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if !shareText.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            ShareLink(item: shareText) {
                                Label("Share note", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    if !isConflict && (focusedField != nil || hasUnsavedChanges) {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") {
                                if isEmptyNote {
                                    confirmingEmptyDelete = true
                                } else {
                                    focusedField = nil
                                    saveIfNeeded()
                                }
                            }
                            .disabled(titleProblem != nil)
                        }
                    }
                }
                .confirmationDialog("Delete this note?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Delete Note", role: .destructive) {
                        deleteExistingNote()
                    }
                    Button("Cancel", role: .cancel) {}
                }
                .confirmationDialog(
                    "This note is empty.", isPresented: $confirmingEmptyDelete, titleVisibility: .visible
                ) {
                    Button("Delete Note", role: .destructive) {
                        deleteExistingNote()
                    }
                    Button("Keep Editing", role: .cancel) {}
                } message: {
                    Text("Delete this note or keep editing to add a title or body.")
                }
                .onChange(of: existingNote) { _, updated in
                    // If another device updated this note while open and the user
                    // hasn't started editing locally, adopt the newer version.
                    guard let updated, !hasUnsavedChanges else { return }
                    let newTitle = updated.title ?? ""
                    let newBody = updated.body
                    title = newTitle
                    noteBody = newBody
                    initialTitle = newTitle
                    initialBody = newBody
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active { saveIfNeeded() }
                }
                .onDisappear { saveIfNeeded() }
        }
    }

    private var editorContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let note = existingNote {
                metadataHeader(note)
            }

            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 6) {
                TextField("Title", text: $title)
                    .font(.title2.weight(.bold))
                    .submitLabel(.next)
                    .focused($focusedField, equals: .title)
                    .onSubmit { focusedField = .body }
                    .onChange(of: title) { _, _ in saveError = nil }
                    .accessibilityLabel("Note title")

                if let titleProblem {
                    Label(titleProblem, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Divider()

            ZStack(alignment: .topLeading) {
                if noteBody.isEmpty {
                    Text("Start writing…")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $noteBody)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, -5)
                    .focused($focusedField, equals: .body)
                    .onChange(of: noteBody) { _, _ in saveError = nil }
                    .accessibilityLabel("Note body")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    @ViewBuilder
    private func metadataHeader(_ note: NoteSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(
                    "\(note.updatedAt.formatted(date: .abbreviated, time: .shortened)) · \(note.deviceDescription)"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                if case .pending = note.syncState {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(
                        library.notesUnsupported
                            ? "Hub needs an update to sync notes"
                            : (library.hubState == .reachable || library.hubState == .unknown
                                ? "Syncing" : "Waiting to sync")
                    )
                    .font(.caption)
                    .foregroundStyle(library.notesUnsupported ? .orange : .secondary)
                }
            }

            if case .conflict(let reason) = note.syncState {
                VStack(alignment: .leading, spacing: 10) {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.orange)
                    Text("Your edits are kept here. Save them as a new note or discard them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("Save as New Note") {
                            saveError = nil
                            do {
                                try library.resolveConflictAsNewNote(id: note.id, title: title, body: noteBody)
                                didDelete = true
                                focusedField = nil
                                dismiss()
                            } catch {
                                saveError = error.localizedDescription
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                        .disabled(!canSave)

                        Button("Discard", role: .destructive) {
                            saveError = nil
                            do {
                                try library.discardConflict(id: note.id)
                                didDelete = true
                                focusedField = nil
                                dismiss()
                            } catch {
                                saveError = error.localizedDescription
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if case .failed(let message) = note.syncState {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func deleteExistingNote() {
        guard let noteID else { return }
        saveError = nil
        do {
            try library.deleteNote(id: noteID)
            didDelete = true
            focusedField = nil
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func saveIfNeeded() {
        guard let noteID, !didDelete, !isConflict, hasUnsavedChanges, canSave else { return }
        saveError = nil
        do {
            try library.saveNote(id: noteID, title: title, body: noteBody)
            initialTitle = title
            initialBody = noteBody
        } catch {
            saveError = error.localizedDescription
        }
    }
}
