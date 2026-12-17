import QuillKit
import SwiftUI

struct NotesView: View {
    let recorder: Recorder
    @State private var query = ""
    @State private var showingComposer = false
    @State private var showingSettings = false
    @State private var deleteError: String?

    private var library: Library { recorder.library }

    private var groups: [NoteDayGroup] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let rows = q.isEmpty ? library.notes : library.notes.filter { $0.searchText.contains(q) }
        return NoteDayGroup.group(rows)
    }

    var body: some View {
        NavigationStack {
            List {
                switch recorder.state {
                case .idle:
                    EmptyView()
                case .recording(let since):
                    Section { ActiveRecordingBanner(since: since, paused: false) }
                case .paused(let since):
                    Section { ActiveRecordingBanner(since: since, paused: true) }
                }

                if library.notesUnsupported {
                    Section {
                        EmptyView()
                    } footer: {
                        Text("Hub needs an update to sync notes. Notes stay saved on this iPhone.")
                    }
                } else if library.hubState == .unreachable {
                    Section {
                        EmptyView()
                    } footer: {
                        Text("Can't reach your hub. Notes are saved on this iPhone and sync when it's back.")
                    }
                }

                if library.loaded && library.notes.isEmpty {
                    Section {
                        EmptyNotesRow { showingComposer = true }
                    }
                } else if !query.isEmpty && groups.isEmpty {
                    Section {
                        Text("No notes mention “\(query)”.")
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(groups) { group in
                    Section(group.title) {
                        ForEach(group.notes) { note in
                            NavigationLink(value: note.id) {
                                NoteRow(
                                    note: note, hubState: library.hubState,
                                    notesUnsupported: library.notesUnsupported)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    do {
                                        try library.deleteNote(id: note.id)
                                    } catch {
                                        deleteError = error.localizedDescription
                                    }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Notes")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingComposer = true
                    } label: {
                        Label("New Note", systemImage: "square.and.pencil")
                    }
                }
            }
            .sheet(isPresented: $showingComposer) {
                NoteEditorView(library: library)
            }
            .sheet(isPresented: $showingSettings) {
                HubSettingsView(library: library)
            }
            .searchable(text: $query, prompt: "Search notes")
            .navigationDestination(for: String.self) { id in
                NoteEditorView(noteID: id, library: library)
            }
            .refreshable { await library.refresh() }
            .alert(
                "Couldn't Delete Note",
                isPresented: Binding(
                    get: { deleteError != nil },
                    set: { if !$0 { deleteError = nil } })
            ) {
                Button("OK", role: .cancel) { deleteError = nil }
            } message: {
                Text(deleteError ?? "")
            }
        }
    }
}

// MARK: - Rows

private struct ActiveRecordingBanner: View {
    let since: Date
    let paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(paused ? Color.secondary : Color.red)
                .frame(width: 8, height: 8)
                .phaseAnimator(paused || reduceMotion ? [1.0] : [1.0, 0.3]) { dot, opacity in
                    dot.opacity(opacity)
                } animation: { _ in .easeInOut(duration: 0.9) }

            Text(paused ? "Recording paused" : "Recording in progress")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(paused ? .secondary : .primary)

            Spacer(minLength: 8)

            Text(since, style: .timer)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct NoteRow: View {
    let note: NoteSummary
    let hubState: Library.HubState
    let notesUnsupported: Bool

    private var previewLine: String? {
        if note.title != nil {
            return note.preview.isEmpty ? nil : note.preview
        }
        // For untitled notes, displayTitle already shows the first non-empty
        // line; preview the remainder so single-line notes don't repeat.
        let lines = note.body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let firstIndex = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return nil }
        let remainder = lines[(lines.index(after: firstIndex))...].joined(separator: "\n")
        let collapsed = NoteTitle.preview(of: remainder)
        return collapsed.isEmpty ? nil : collapsed
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: note.source == .iphone ? "note.text" : "laptopcomputer")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
                .background(.fill.tertiary, in: Circle())
                .accessibilityLabel("Created on \(note.deviceDescription)")

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(note.displayTitle)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(note.updatedAt.formatted(date: .omitted, time: .shortened))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if let previewLine {
                    Text(previewLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                syncBadge
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var syncBadge: some View {
        switch note.syncState {
        case .synced:
            EmptyView()
        case .pending:
            if notesUnsupported {
                status("Hub needs an update to sync notes", symbol: "exclamationmark.triangle.fill", color: .orange)
            } else {
                switch hubState {
                case .notSet, .unreachable:
                    status("Waiting to sync", symbol: "tray.and.arrow.up", color: .secondary)
                case .unknown, .reachable:
                    status("Syncing", symbol: "arrow.up.circle", color: .secondary)
                }
            }
        case .failed(let message):
            status(message, symbol: "exclamationmark.triangle.fill", color: .orange)
        case .conflict(let message):
            status(message, symbol: "exclamationmark.triangle.fill", color: .orange)
        }
    }

    private func status(_ text: String, symbol: String, color: Color) -> some View {
        (Text(Image(systemName: symbol)) + Text("  ") + Text(text))
            .font(.caption)
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

private struct EmptyNotesRow: View {
    let createNote: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No notes yet")
                .font(.headline)
            Text("Write manual notes to keep alongside your recordings in Quill.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button(action: createNote) {
                Label("New Note", systemImage: "square.and.pencil")
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .padding(.vertical, 6)
    }
}
