import ArgumentParser
import Foundation

/// `quill regroup`: join the one- and two-word segments of transcripts made
/// before `Transcript.regrouped` into readable lines. New transcripts are
/// written regrouped already; running it twice changes nothing.
struct Regroup: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Join short transcript segments into readable lines, in every session folder.",
        discussion: """
            Rewrites transcript.json and transcript.md of each session whose transcript is not \
            grouped yet. The first rewrite keeps the old file as transcript.json.bak. On the hub, \
            restart quill afterwards: each rewritten session then gets a new revision, so clients \
            fetch its transcript again.
            """
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    func run() throws {
        let changes = try Self.regroup(root: Config.resolveRoot(cliOverride: out))
        for change in changes {
            print("\(change.session): \(change.before) → \(change.after) lines")
        }
        print(changes.isEmpty ? "every transcript is grouped already" : "regrouped \(changes.count) transcript(s)")
    }

    struct Change: Equatable {
        var session: String
        var before: Int
        var after: Int
    }

    /// Regroup every session folder in `root` that has a transcript.json.
    /// Folders whose transcript is already grouped are left alone.
    static func regroup(root: URL) throws -> [Change] {
        let fm = FileManager.default
        let folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var changes: [Change] = []
        for dir in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let transcript = Transcript.read(in: dir) else { continue }
            let json = dir.appendingPathComponent("transcript.json")
            let backup = dir.appendingPathComponent("transcript.json.bak")
            // A transcript grouped before the 60 s hard break is one segment
            // per line already; only its original can be split again. Use the
            // backup only when the transcript is exactly what the old rule
            // made of it, never one transcribed again since.
            var source = transcript.segments
            if let original = Transcript.read(at: backup)?.segments,
                Transcript.regrouped(original, hardBreakMs: .max) == transcript.segments
            {
                source = original
            }
            let lines = Transcript.regrouped(source)
            guard lines != transcript.segments else { continue }
            if !fm.fileExists(atPath: backup.path) { try fm.copyItem(at: json, to: backup) }
            try Transcript(
                engine: transcript.engine, model: transcript.model, created_at: transcript.created_at, segments: lines
            ).write(session: dir)
            changes.append(Change(session: dir.lastPathComponent, before: transcript.segments.count, after: lines.count))
        }
        return changes
    }
}
