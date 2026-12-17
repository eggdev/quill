import CryptoKit
import Darwin
import Foundation

/// The note object of the hub API (docs/hub-api.md §2a). Property names are
/// the JSON schema.
struct HubNote: Codable, Equatable, Sendable, Identifiable {
    var id: String
    /// The note's folder name under `<recordings>/notes/`.
    var name: String
    var device: HubDevice
    var title: String?
    var body: String
    var preview: String
    var created: String
    var updated: String
    var revision: Int64
    var deleted: Bool

    static let previewLength = 200

    enum CodingKeys: String, CodingKey {
        case id, name, device, title, body, preview, created, updated, revision, deleted
    }

    /// The contract shows an absent `title` as `null`, which the synthesized
    /// encoder would leave out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(device, forKey: .device)
        try c.encode(title, forKey: .title)
        try c.encode(body, forKey: .body)
        try c.encode(preview, forKey: .preview)
        try c.encode(created, forKey: .created)
        try c.encode(updated, forKey: .updated)
        try c.encode(revision, forKey: .revision)
        try c.encode(deleted, forKey: .deleted)
    }
}

/// Response payload for `GET /v1/notes`.
struct HubNoteList: Codable, Equatable, Sendable {
    var notes: [HubNote]
    var revision: Int64
    var catalog: String
}

/// `note.json` in `<recordings>/notes/<folder>/` (ADR-006). Keeps metadata
/// separate so `note.md` stays pure UTF-8 Markdown without synthetic frontmatter.
struct NoteFile: Codable, Equatable, Sendable {
    static let jsonFileName = "note.json"
    static let bodyFileName = "note.md"
    static let maxTitleLength = 200
    static let maxBodyBytes = 2 * 1024 * 1024

    var schema_version: Int = 1
    var id: String
    var title: String?
    var created: String
    var updated: String
    var device: HubDevice

    enum CodingKeys: String, CodingKey {
        case schema_version, id, title, created, updated, device
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema_version, forKey: .schema_version)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(created, forKey: .created)
        try c.encode(updated, forKey: .updated)
        try c.encode(device, forKey: .device)
    }

    /// Validate and normalize an optional note title (docs/hub-api.md §3,
    /// `PUT /v1/notes/{id}`): trim white space at both ends, treat empty as
    /// nil, reject > 200 grapheme clusters or any control / line-break
    /// character (Unicode category Cc, U+2028, U+2029; format characters Cf
    /// like emoji ZWJ are allowed).
    static func cleanTitle(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let forbidden = trimmed.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.value == 0x2028 || $0.value == 0x2029
        }
        guard trimmed.count <= maxTitleLength, !forbidden else {
            throw HubError.badTitle
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    /// True when both the cleaned title and trimmed body are empty.
    static func isEmpty(title: String?, body: String) -> Bool {
        title == nil && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Reject a note when both its cleaned title and trimmed body are empty.
    static func validateNonEmpty(title: String?, body: String) throws {
        if isEmpty(title: title, body: body) {
            throw HubError.emptyNote
        }
    }

    /// First 200 characters of `body` with runs of whitespace/newlines
    /// collapsed to single spaces and ends trimmed.
    static func preview(of body: String) -> String {
        let collapsed = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(collapsed.prefix(HubNote.previewLength))
    }

    /// Canonical SHA-256 hex digest of `title` and `body`. Detects direct
    /// on-disk edits to `note.md` or `note.json` during `reconcile()`.
    static func contentHash(title: String?, body: String) -> String {
        var hasher = SHA256()
        if let title {
            let bytes = Data(title.utf8)
            var len = UInt64(bytes.count).littleEndian
            hasher.update(data: Data([1]))
            hasher.update(data: withUnsafeBytes(of: &len) { Data($0) })
            hasher.update(data: bytes)
        } else {
            hasher.update(data: Data([0]))
        }
        let bodyBytes = Data(body.utf8)
        var bodyLen = UInt64(bodyBytes.count).littleEndian
        hasher.update(data: withUnsafeBytes(of: &bodyLen) { Data($0) })
        hasher.update(data: bodyBytes)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Strictly parse RFC 3339 / ISO 8601 timestamps (`YYYY-MM-DDTHH:MM:SS[.fff](Z|±HH:MM)`).
    /// Rejects trailing garbage, invalid calendar dates (e.g. Feb 30), and invalid offsets.
    static func parseISO8601(_ raw: String) -> Date? {
        guard
            let match = raw.wholeMatch(
                of: /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|([+-])(\d{2}):(\d{2}))$/)
        else {
            return nil
        }
        guard
            let year = Int(match.output.1),
            let month = Int(match.output.2),
            let day = Int(match.output.3),
            let hour = Int(match.output.4),
            let minute = Int(match.output.5),
            let second = Int(match.output.6)
        else { return nil }

        guard year >= 1, (1...12).contains(month), (0...23).contains(hour),
            (0...59).contains(minute), (0...59).contains(second)
        else { return nil }

        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            maxDay = isLeap ? 29 : 28
        default: return nil
        }
        guard (1...maxDay).contains(day) else { return nil }

        let tzOffsetSeconds: Int
        if match.output.8 == "Z" {
            tzOffsetSeconds = 0
        } else {
            guard
                let sign = match.output.9,
                let tzHourStr = match.output.10,
                let tzMinuteStr = match.output.11,
                let tzHour = Int(tzHourStr),
                let tzMinute = Int(tzMinuteStr),
                (0...23).contains(tzHour),
                (0...59).contains(tzMinute)
            else { return nil }
            let magnitude = tzHour * 3600 + tzMinute * 60
            tzOffsetSeconds = sign == "-" ? -magnitude : magnitude
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard let whole = calendar.date(from: comps) else { return nil }

        var fractionalSeconds: TimeInterval = 0
        if let frac = match.output.7 {
            let digits = String(frac.prefix(9)).padding(toLength: 9, withPad: "0", startingAt: 0)
            if let nanos = Int(digits) {
                fractionalSeconds = TimeInterval(nanos) / 1_000_000_000.0
            }
        }
        return whole.addingTimeInterval(fractionalSeconds - TimeInterval(tzOffsetSeconds))
    }

    /// Format a Date as ISO 8601 UTC (`2026-12-17T20:00:00Z`).
    static func formatISO8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    /// Derive the base folder name `<yyyy.MM.dd-HHmm[-deviceTag]>` from a
    /// creation date in local time (or a specified time zone for tests).
    static func folderBase(created: Date, device: HubDevice, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy.MM.dd-HHmm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        return HubNames.hubFolder(for: formatter.string(from: created), device: device)
    }
}

extension NoteFile {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            schema_version: try c.decodeIfPresent(Int.self, forKey: .schema_version) ?? 1,
            id: try c.decode(String.self, forKey: .id),
            title: try c.decodeIfPresent(String.self, forKey: .title),
            created: try c.decode(String.self, forKey: .created),
            updated: try c.decode(String.self, forKey: .updated),
            device: try c.decode(HubDevice.self, forKey: .device)
        )
    }
}

/// Errors thrown while validating or reading/writing note folders on disk.
enum NoteStoreError: Error, Equatable, CustomStringConvertible {
    case symlinkNotAllowed(String)
    case notADirectory(String)
    case missingBodyFile(String)
    case notARegularFile(String)
    case bodyTooLarge(Int)
    case invalidUTF8(String)
    case invalidMetadata(String)
    case folderAllocationFailed(String)

    var description: String {
        switch self {
        case .symlinkNotAllowed(let name): return "symbolic link not allowed: \(name)"
        case .notADirectory(let name): return "not a directory: \(name)"
        case .missingBodyFile(let name): return "missing \(NoteFile.bodyFileName) in \(name)"
        case .notARegularFile(let name): return "not a regular file: \(name)"
        case .bodyTooLarge(let bytes): return "note body exceeds \(NoteFile.maxBodyBytes) bytes (\(bytes) bytes)"
        case .invalidUTF8(let name): return "\(name) is not valid UTF-8"
        case .invalidMetadata(let why): return "invalid \(NoteFile.jsonFileName): \(why)"
        case .folderAllocationFailed(let base): return "could not allocate unique note folder for \(base)"
        }
    }
}

/// Disk I/O helpers for `<recordings>/notes/<folder>/` shared by the hub
/// service, standalone CLI, and menu-bar Notes window.
enum NoteStore {
    struct LoadedNote: Equatable, Sendable {
        var metadata: NoteFile
        var body: String
        var bodyModified: Date?
    }

    static func notesRoot(in root: URL) -> URL {
        root.appendingPathComponent("notes", isDirectory: true)
    }

    /// True if a filesystem entry exists at `url` (including dangling symlinks).
    static func entryExists(at url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    /// Inspect `url` without following a trailing-slash symlink.
    static func probeValues(at url: URL, keys: Set<URLResourceKey>) throws -> URLResourceValues {
        try URL(fileURLWithPath: url.path).resourceValues(forKeys: keys)
    }

    /// True when `url` is a symbolic link (even if dangling).
    static func isSymbolicLink(_ url: URL) -> Bool {
        guard entryExists(at: url) else { return false }
        return (try? probeValues(at: url, keys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    /// Verify that `dir` is a real directory (not a symlink) and that its
    /// `note.json` is a regular file (not a symlink) whose UUID equals `expectedID`.
    static func verifyOwnership(of dir: URL, expectedID: String) -> Bool {
        guard let canonicalExpected = HubNames.sessionID(expectedID) else { return false }
        guard entryExists(at: dir) else { return false }
        guard
            let dirValues = try? probeValues(at: dir, keys: [.isSymbolicLinkKey, .isDirectoryKey]),
            dirValues.isSymbolicLink != true,
            dirValues.isDirectory == true
        else { return false }
        guard let meta = readMetadata(in: dir), HubNames.sessionID(meta.id) == canonicalExpected else {
            return false
        }
        return true
    }

    static func readMetadata(in dir: URL) -> NoteFile? {
        guard !isSymbolicLink(dir) else { return nil }
        let jsonURL = URL(fileURLWithPath: dir.appendingPathComponent(NoteFile.jsonFileName).path)
        guard
            entryExists(at: jsonURL),
            let values = try? jsonURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]),
            values.isSymbolicLink != true,
            values.isRegularFile == true,
            (values.fileSize ?? 0) <= NoteFile.maxBodyBytes,
            let data = try? Data(contentsOf: jsonURL)
        else { return nil }
        return try? JSONDecoder().decode(NoteFile.self, from: data)
    }

    static func readBodyData(in dir: URL) throws -> Data {
        let dirValues = try probeValues(at: dir, keys: [.isSymbolicLinkKey, .isDirectoryKey])
        if dirValues.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(dir.lastPathComponent) }
        guard dirValues.isDirectory == true else { throw NoteStoreError.notADirectory(dir.lastPathComponent) }
        let mdURL = URL(fileURLWithPath: dir.appendingPathComponent(NoteFile.bodyFileName).path)
        guard entryExists(at: mdURL) else { throw NoteStoreError.missingBodyFile(dir.lastPathComponent) }
        let mdValues = try mdURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        if mdValues.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(NoteFile.bodyFileName) }
        guard mdValues.isRegularFile == true else { throw NoteStoreError.notARegularFile(NoteFile.bodyFileName) }
        if let size = mdValues.fileSize, size > NoteFile.maxBodyBytes {
            throw NoteStoreError.bodyTooLarge(size)
        }
        let data = try Data(contentsOf: mdURL)
        if data.count > NoteFile.maxBodyBytes {
            throw NoteStoreError.bodyTooLarge(data.count)
        }
        return data
    }

    static func readBody(in dir: URL) -> String? {
        guard let data = try? readBodyData(in: dir) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Encode `NoteFile` deterministically with pretty-printed sorted keys.
    private static func encodeMetadata(_ metadata: NoteFile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(metadata)
    }

    /// Atomically replace `note.json` inside `dir` without modifying `note.md`.
    static func writeMetadata(_ metadata: NoteFile, to dir: URL) throws {
        let fm = FileManager.default
        let dirValues = try probeValues(at: dir, keys: [.isSymbolicLinkKey, .isDirectoryKey])
        if dirValues.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(dir.lastPathComponent) }
        guard dirValues.isDirectory == true else { throw NoteStoreError.notADirectory(dir.lastPathComponent) }

        let finalJSON = URL(fileURLWithPath: dir.appendingPathComponent(NoteFile.jsonFileName).path)
        if entryExists(at: finalJSON) {
            let v = try finalJSON.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            if v.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(NoteFile.jsonFileName) }
            guard v.isRegularFile == true else { throw NoteStoreError.notARegularFile(NoteFile.jsonFileName) }
        }

        let tmpJSON = dir.appendingPathComponent(".tmp-meta-\(UUID().uuidString)")
        var renamed = false
        defer { if !renamed { try? fm.removeItem(at: tmpJSON) } }
        try encodeMetadata(metadata).write(to: tmpJSON)
        guard Darwin.rename(tmpJSON.path, finalJSON.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        renamed = true
    }

    /// Atomically stage and replace `note.md` and `note.json` inside an existing `dir`.
    static func write(metadata: NoteFile, body: String, to dir: URL) throws {
        let fm = FileManager.default
        let bodyData = Data(body.utf8)
        if bodyData.count > NoteFile.maxBodyBytes {
            throw NoteStoreError.bodyTooLarge(bodyData.count)
        }
        if entryExists(at: dir) {
            let dirValues = try probeValues(at: dir, keys: [.isSymbolicLinkKey, .isDirectoryKey])
            if dirValues.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(dir.lastPathComponent) }
            guard dirValues.isDirectory == true else { throw NoteStoreError.notADirectory(dir.lastPathComponent) }
        } else {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let finalMD = URL(fileURLWithPath: dir.appendingPathComponent(NoteFile.bodyFileName).path)
        let finalJSON = URL(fileURLWithPath: dir.appendingPathComponent(NoteFile.jsonFileName).path)
        for (url, name) in [(finalMD, NoteFile.bodyFileName), (finalJSON, NoteFile.jsonFileName)] where entryExists(at: url) {
            let v = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            if v.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(name) }
            guard v.isRegularFile == true else { throw NoteStoreError.notARegularFile(name) }
        }

        let stage = dir.appendingPathComponent(".tmp-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }

        let stageMD = stage.appendingPathComponent(NoteFile.bodyFileName)
        let stageJSON = stage.appendingPathComponent(NoteFile.jsonFileName)
        try bodyData.write(to: stageMD)
        try encodeMetadata(metadata).write(to: stageJSON)

        guard Darwin.rename(stageMD.path, finalMD.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard Darwin.rename(stageJSON.path, finalJSON.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Stage `note.md` and `note.json` inside `<notesRoot>/.tmp-<uuid>/`, then
    /// atomically move into an exclusively allocated unique folder under `notesRoot`.
    static func create(
        in notesRoot: URL, metadata: NoteFile, body: String, created: Date, taken: Set<String> = [],
        timeZone: TimeZone = .current
    ) throws -> URL {
        let fm = FileManager.default
        let bodyData = Data(body.utf8)
        if bodyData.count > NoteFile.maxBodyBytes {
            throw NoteStoreError.bodyTooLarge(bodyData.count)
        }
        if entryExists(at: notesRoot) {
            let rootValues = try probeValues(at: notesRoot, keys: [.isSymbolicLinkKey, .isDirectoryKey])
            if rootValues.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(notesRoot.lastPathComponent) }
            guard rootValues.isDirectory == true else { throw NoteStoreError.notADirectory(notesRoot.lastPathComponent) }
        } else {
            try fm.createDirectory(at: notesRoot, withIntermediateDirectories: true)
        }

        let stage = notesRoot.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: true)
        var moved = false
        defer { if !moved { try? fm.removeItem(at: stage) } }

        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        try bodyData.write(to: stage.appendingPathComponent(NoteFile.bodyFileName))
        try encodeMetadata(metadata).write(to: stage.appendingPathComponent(NoteFile.jsonFileName))

        let base = NoteFile.folderBase(created: created, device: metadata.device, timeZone: timeZone)
        for attempt in 1...10_000 {
            let candidate = attempt == 1 ? base : "\(base)-\(attempt)"
            if taken.contains(candidate) { continue }
            let dest = notesRoot.appendingPathComponent(candidate, isDirectory: true)
            let rc = renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, dest.path, UInt32(RENAME_EXCL))
            if rc == 0 {
                moved = true
                return dest
            }
            let err = errno
            if err == EEXIST {
                continue
            }
            if err == ENOTSUP || err == EINVAL {
                do {
                    try fm.moveItem(at: stage, to: dest)
                    moved = true
                    return dest
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    continue
                }
            }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        throw NoteStoreError.folderAllocationFailed(base)
    }

    /// Read and strictly validate one note folder from disk. Rejects symlinks,
    /// non-regular files, bodies > 2 MiB, and invalid metadata. When
    /// `createMissingMetadata` is true and a valid `note.md` exists without
    /// `note.json`, writes `note.json` atomically.
    static func read(
        in dir: URL, defaultDevice: HubDevice, createMissingMetadata: Bool = false
    ) throws -> LoadedNote? {
        let dirValues = try probeValues(at: dir, keys: [.isSymbolicLinkKey, .isDirectoryKey])
        if dirValues.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(dir.lastPathComponent) }
        guard dirValues.isDirectory == true else { return nil }

        let jsonURL = URL(fileURLWithPath: dir.appendingPathComponent(NoteFile.jsonFileName).path)
        let mdURL = URL(fileURLWithPath: dir.appendingPathComponent(NoteFile.bodyFileName).path)
        let hasJSON = entryExists(at: jsonURL)
        let hasMD = entryExists(at: mdURL)
        guard hasJSON || hasMD else { return nil }
        guard hasMD else { throw NoteStoreError.missingBodyFile(dir.lastPathComponent) }

        let mdValues = try mdURL.resourceValues(
            forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey])
        if mdValues.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(NoteFile.bodyFileName) }
        guard mdValues.isRegularFile == true else { throw NoteStoreError.notARegularFile(NoteFile.bodyFileName) }
        if let size = mdValues.fileSize, size > NoteFile.maxBodyBytes {
            throw NoteStoreError.bodyTooLarge(size)
        }
        let bodyData = try Data(contentsOf: mdURL)
        if bodyData.count > NoteFile.maxBodyBytes {
            throw NoteStoreError.bodyTooLarge(bodyData.count)
        }
        guard let body = String(data: bodyData, encoding: .utf8) else {
            throw NoteStoreError.invalidUTF8(NoteFile.bodyFileName)
        }

        if hasJSON {
            let jsonValues = try jsonURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            if jsonValues.isSymbolicLink == true { throw NoteStoreError.symlinkNotAllowed(NoteFile.jsonFileName) }
            guard jsonValues.isRegularFile == true else { throw NoteStoreError.notARegularFile(NoteFile.jsonFileName) }
            if let size = jsonValues.fileSize, size > NoteFile.maxBodyBytes {
                throw NoteStoreError.invalidMetadata("exceeds max size")
            }
            let jsonData = try Data(contentsOf: jsonURL)
            var meta = try JSONDecoder().decode(NoteFile.self, from: jsonData)
            guard meta.schema_version >= 1 else {
                throw NoteStoreError.invalidMetadata("schema_version must be >= 1")
            }
            guard let canonicalID = HubNames.sessionID(meta.id) else {
                throw NoteStoreError.invalidMetadata("id is not a UUID")
            }
            meta.id = canonicalID
            meta.title = try NoteFile.cleanTitle(meta.title)
            guard NoteFile.parseISO8601(meta.created) != nil else {
                throw NoteStoreError.invalidMetadata("created is not valid ISO 8601")
            }
            guard NoteFile.parseISO8601(meta.updated) != nil else {
                throw NoteStoreError.invalidMetadata("updated is not valid ISO 8601")
            }
            guard !NoteFile.isEmpty(title: meta.title, body: body) else {
                throw HubError.emptyNote
            }
            return LoadedNote(metadata: meta, body: body, bodyModified: mdValues.contentModificationDate)
        }

        guard !NoteFile.isEmpty(title: nil, body: body) else {
            throw HubError.emptyNote
        }
        let createdDate = mdValues.creationDate ?? mdValues.contentModificationDate ?? Date()
        let updatedDate = mdValues.contentModificationDate ?? createdDate
        let meta = NoteFile(
            id: UUID().uuidString,
            title: nil,
            created: NoteFile.formatISO8601(createdDate),
            updated: NoteFile.formatISO8601(updatedDate),
            device: defaultDevice
        )
        if createMissingMetadata {
            try writeMetadata(meta, to: dir)
        }
        return LoadedNote(metadata: meta, body: body, bodyModified: mdValues.contentModificationDate)
    }

    /// List all live notes on disk under `<root>/notes/`, newest `updated`
    /// first. Used in standalone mode and CLI fallback.
    static func listOnDisk(root: URL, defaultDevice: HubDevice) -> [HubNote] {
        let fm = FileManager.default
        let dir = notesRoot(in: root)
        guard !isSymbolicLink(dir) else { return [] }
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        var notes: [HubNote] = []
        for folder in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let loaded = try? read(in: folder, defaultDevice: defaultDevice, createMissingMetadata: true) else { continue }
            notes.append(hubNote(folderName: folder.lastPathComponent, metadata: loaded.metadata, body: loaded.body))
        }
        return notes.sorted { ($0.updated, $0.name) > ($1.updated, $1.name) }
    }

    /// Create or update a note directly on disk under `<root>/notes/` (used in
    /// standalone mode and CLI fallback when the hub daemon is stopped).
    @discardableResult
    static func saveOnDisk(
        root: URL, id rawID: String, title rawTitle: String?, body: String, created rawCreated: String? = nil,
        device: HubDevice, now: Date = Date()
    ) throws -> HubNote {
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

        let dirRoot = notesRoot(in: root)
        if let existing = findFolderOnDisk(root: root, id: id) {
            let nowStr = NoteFile.formatISO8601(now)
            if existing.metadata.title == title && existing.body == body {
                return hubNote(folderName: existing.dir.lastPathComponent, metadata: existing.metadata, body: existing.body)
            }
            let updatedMeta = NoteFile(
                id: id,
                title: title,
                created: existing.metadata.created,
                updated: nowStr,
                device: existing.metadata.device
            )
            try write(metadata: updatedMeta, body: body, to: existing.dir)
            return hubNote(folderName: existing.dir.lastPathComponent, metadata: updatedMeta, body: body)
        }

        let createdDate = parsedCreated ?? now
        let createdStr = NoteFile.formatISO8601(createdDate)
        let updatedStr = NoteFile.formatISO8601(now)
        let meta = NoteFile(id: id, title: title, created: createdStr, updated: updatedStr, device: device)
        let folder = try create(in: dirRoot, metadata: meta, body: body, created: createdDate)
        return hubNote(folderName: folder.lastPathComponent, metadata: meta, body: body)
    }

    /// Remove a note folder directly from `<root>/notes/`.
    @discardableResult
    static func deleteOnDisk(root: URL, id rawID: String) throws -> HubNote {
        guard let id = HubNames.sessionID(rawID), let existing = findFolderOnDisk(root: root, id: id) else {
            throw HubError.noteNotFound
        }
        guard verifyOwnership(of: existing.dir, expectedID: id) else {
            throw HubError.noteNotFound
        }
        try FileManager.default.removeItem(at: existing.dir)
        return HubNote(
            id: id,
            name: existing.dir.lastPathComponent,
            device: existing.metadata.device,
            title: nil,
            body: "",
            preview: "",
            created: existing.metadata.created,
            updated: NoteFile.formatISO8601(Date()),
            revision: 0,
            deleted: true
        )
    }

    static func hubNote(folderName: String, metadata: NoteFile, body: String, revision: Int64 = 0) -> HubNote {
        HubNote(
            id: HubNames.sessionID(metadata.id) ?? metadata.id,
            name: folderName,
            device: metadata.device,
            title: metadata.title,
            body: body,
            preview: NoteFile.preview(of: body),
            created: metadata.created,
            updated: metadata.updated,
            revision: revision,
            deleted: false
        )
    }

    private static func findFolderOnDisk(root: URL, id: String) -> (dir: URL, metadata: NoteFile, body: String)? {
        let fm = FileManager.default
        let dirRoot = notesRoot(in: root)
        guard !isSymbolicLink(dirRoot) else { return nil }
        guard let entries = try? fm.contentsOfDirectory(at: dirRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }
        for folder in entries {
            guard !isSymbolicLink(folder) else { continue }
            guard let meta = readMetadata(in: folder), HubNames.sessionID(meta.id) == id else { continue }
            let body = readBody(in: folder) ?? ""
            return (folder, meta, body)
        }
        return nil
    }
}
