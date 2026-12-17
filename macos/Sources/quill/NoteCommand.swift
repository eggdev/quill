import ArgumentParser
import Darwin
import Foundation

/// `quill note`: create, list, view, and delete manual notes from the terminal.
/// Routes through the hub API when configured as a client or when the local
/// hub daemon is running, and falls back to `<root>/notes/` directly when
/// standalone or when the local hub daemon is stopped.
struct NoteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "note",
        abstract: "Create, list, view, and delete manual notes.",
        subcommands: [New.self, List.self, Show.self, Delete.self],
        defaultSubcommand: List.self
    )

    struct New: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "new",
            abstract: "Create a new manual note."
        )

        @Option(name: .long, help: "Optional single-line title.")
        var title: String?

        @Option(name: .long, help: "Recordings root directory (overrides the config file).")
        var out: String?

        @Argument(parsing: .remaining, help: "Note body (reads stdin when omitted and stdin is piped).")
        var bodyParts: [String] = []

        func run() throws {
            let body: String
            if !bodyParts.isEmpty {
                body = bodyParts.joined(separator: " ")
            } else if isatty(STDIN_FILENO) == 0 {
                let data = FileHandle.standardInput.readDataToEndOfFile()
                body = String(decoding: data, as: UTF8.self)
            } else {
                body = ""
            }

            let cleanedTitle = try NoteFile.cleanTitle(title)
            try NoteFile.validateNonEmpty(title: cleanedTitle, body: body)

            let id = UUID().uuidString
            let device = try DeviceIdentity.device()
            let now = NoteFile.formatISO8601(Date())
            let note = try NoteRouter.run(out: out) { client in
                try await client.saveNote(id: id, title: cleanedTitle, body: body, created: now, device: device)
            } disk: { root in
                try NoteStore.saveOnDisk(root: root, id: id, title: cleanedTitle, body: body, created: now, device: device)
            }
            print("created \(note.name) (\(note.id))")
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List manual notes, newest first."
        )

        @Option(name: .long, help: "Recordings root directory (overrides the config file).")
        var out: String?

        func run() throws {
            let device = try DeviceIdentity.device()
            let notes = try NoteRouter.run(out: out) { client in
                try await client.allLiveNotes()
            } disk: { root in
                NoteStore.listOnDisk(root: root, defaultDevice: device)
            }
            if notes.isEmpty {
                print("no notes")
                return
            }
            for note in notes {
                let summary: String
                switch (note.title, note.preview.isEmpty ? nil : note.preview) {
                case (let t?, let p?): summary = "\(t) — \(String(p.prefix(80)))"
                case (let t?, nil): summary = t
                case (nil, let p?): summary = String(p.prefix(80))
                case (nil, nil): summary = "(untitled)"
                }
                print("\(note.name)  \(note.id)  \(summary)")
            }
        }
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Show a manual note by id or folder name."
        )

        @Argument(help: "Note UUID (or prefix) or folder name.")
        var identifier: String

        @Option(name: .long, help: "Recordings root directory (overrides the config file).")
        var out: String?

        func run() throws {
            let query = identifier
            let device = try DeviceIdentity.device()
            let note = try NoteRouter.run(out: out) { client in
                try await NoteRouter.resolve(query, via: client)
            } disk: { root in
                try NoteRouter.resolve(query, in: NoteStore.listOnDisk(root: root, defaultDevice: device))
            }
            if let title = note.title {
                print("# \(title)")
            }
            print("id: \(note.id)")
            print("name: \(note.name)")
            print("device: \(note.device.name) (\(note.device.kind.rawValue))")
            print("created: \(note.created)")
            print("updated: \(note.updated)")
            if !note.body.isEmpty {
                print("")
                print(note.body)
            }
        }
    }

    struct Delete: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "delete",
            abstract: "Delete a manual note by id or folder name."
        )

        @Argument(help: "Note UUID (or prefix) or folder name.")
        var identifier: String

        @Option(name: .long, help: "Recordings root directory (overrides the config file).")
        var out: String?

        func run() throws {
            let query = identifier
            let device = try DeviceIdentity.device()
            let deleted = try NoteRouter.run(out: out) { client in
                let target = try await NoteRouter.resolve(query, via: client)
                return try await client.deleteNote(id: target.id)
            } disk: { root in
                let target = try NoteRouter.resolve(query, in: NoteStore.listOnDisk(root: root, defaultDevice: device))
                return try NoteStore.deleteOnDisk(root: root, id: target.id)
            }
            print("deleted \(deleted.name) (\(deleted.id))")
        }
    }
}

/// Shared CLI routing between hub API and direct disk `<root>/notes/`.
enum NoteRouter {
    static let minimumUUIDPrefixLength = 4

    static func run<T: Sendable>(
        out: String?,
        role: HubRole = Config.hubRole(),
        hub: @escaping @Sendable (HubClient) async throws -> T,
        disk: @escaping @Sendable (URL) throws -> T
    ) throws -> T {
        if let out {
            return try disk(Config.resolveRoot(cliOverride: out))
        }
        switch role {
        case .standalone:
            return try disk(Config.resolveRoot(cliOverride: nil))
        case .client(let url):
            return try blocking { try await hub(HubClient(base: url)) }
        case .hub(let port):
            let localURL = URL(string: "http://127.0.0.1:\(port)")!
            do {
                return try blocking { try await hub(HubClient(base: localURL, timeout: 5)) }
            } catch HubClient.Failure.connectionRefused {
                return try disk(Config.resolveRoot(cliOverride: nil))
            }
        }
    }

    static func resolve(_ identifier: String, via client: HubClient) async throws -> HubNote {
        let trimmed = try validatedIdentifier(identifier)
        if let canonical = HubNames.sessionID(trimmed), let note = try await client.note(id: canonical) {
            return note
        }
        return try resolve(trimmed, in: try await client.allLiveNotes())
    }

    static func resolve(_ identifier: String, in notes: [HubNote]) throws -> HubNote {
        let trimmed = try validatedIdentifier(identifier)
        if let canonical = HubNames.sessionID(trimmed),
            let exact = notes.first(where: { $0.id == canonical })
        {
            return exact
        }
        if let byName = notes.first(where: { $0.name == trimmed }) {
            return byName
        }
        let isHexOrHyphen = trimmed.allSatisfy { $0.isHexDigit || $0 == "-" }
        if isHexOrHyphen {
            guard trimmed.count >= minimumUUIDPrefixLength, trimmed.contains(where: \.isHexDigit) else {
                throw ValidationError(
                    "note id prefix '\(trimmed)' is too short — use at least \(minimumUUIDPrefixLength) hex/hyphen characters or an exact folder name"
                )
            }
            let upper = trimmed.uppercased()
            let prefixMatches = notes.filter { $0.id.hasPrefix(upper) }
            if prefixMatches.count == 1 {
                return prefixMatches[0]
            }
            if prefixMatches.count > 1 {
                throw ValidationError("ambiguous note id prefix '\(trimmed)' — matches \(prefixMatches.count) notes")
            }
        }
        throw HubError.noteNotFound
    }

    private static func validatedIdentifier(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ValidationError("note identifier cannot be empty")
        }
        return trimmed
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var result: Result<T, Error>?
    }

    private static func blocking<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task {
            do {
                box.result = .success(try await work())
            } catch {
                box.result = .failure(error)
            }
            sem.signal()
        }
        sem.wait()
        return try box.result!.get()
    }
}
