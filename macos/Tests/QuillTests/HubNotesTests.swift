import ArgumentParser
import GRDB
import XCTest

@testable import quill

/// Manual notes: validation, SQLite catalog v5, HubService disk layout &
/// reconcile, HTTP `/v1/notes*` endpoints, HubClient round-trips, and
/// standalone disk/router helpers.
final class HubNotesTests: XCTestCase {
    private let macDevice = HubDevice(id: "7F1D0000-0000-0000-0000-000000000001", name: "Sam's MacBook Pro", kind: .mac)
    private let iphoneDevice = HubDevice(id: "8A2E0000-0000-0000-0000-000000000002", name: "iPhone", kind: .iphone)

    // MARK: - NoteFile validation & encoding

    func testTitleValidationAndPreview() throws {
        XCTAssertNil(try NoteFile.cleanTitle(nil))
        XCTAssertNil(try NoteFile.cleanTitle(""))
        XCTAssertNil(try NoteFile.cleanTitle("   "))
        XCTAssertEqual(try NoteFile.cleanTitle("  Project ideas  "), "Project ideas")

        // 200 grapheme clusters allowed after trimming; 201 rejected.
        let maxOK = String(repeating: "x", count: 200)
        XCTAssertEqual(try NoteFile.cleanTitle(" \(maxOK) "), maxOK)
        XCTAssertThrowsError(try NoteFile.cleanTitle(String(repeating: "x", count: 201))) { error in
            XCTAssertEqual(error as? HubError, .badTitle)
        }

        // Format characters (ZWJ emoji) allowed; control chars & line separators rejected.
        XCTAssertEqual(try NoteFile.cleanTitle("👩🏽‍⚕️ Meeting"), "👩🏽‍⚕️ Meeting")
        XCTAssertEqual(try NoteFile.cleanTitle(String(repeating: "👩🏽‍⚕️", count: 200))?.count, 200)

        for bad in ["Line 1\nLine 2", "Title\r", "Title\n", "Bad\u{7}Bell", "Bad\u{85}Nel", "Line\u{2028}Sep", "Para\u{2029}Sep", "A\tB"] {
            XCTAssertThrowsError(try NoteFile.cleanTitle(bad), bad) { error in
                XCTAssertEqual(error as? HubError, .badTitle, bad)
            }
        }

        // Empty note validation.
        XCTAssertThrowsError(try NoteFile.validateNonEmpty(title: nil, body: "")) { error in
            XCTAssertEqual(error as? HubError, .emptyNote)
        }
        XCTAssertThrowsError(try NoteFile.validateNonEmpty(title: nil, body: "  \n\t\r\n  ")) { error in
            XCTAssertEqual(error as? HubError, .emptyNote)
        }
        XCTAssertNoThrow(try NoteFile.validateNonEmpty(title: "Only title", body: ""))
        XCTAssertNoThrow(try NoteFile.validateNonEmpty(title: nil, body: "Only body"))

        // Preview collapses runs of whitespace/newlines, trims ends, prefixes 200 chars.
        XCTAssertEqual(NoteFile.preview(of: "  First line\n\n\t  Second   line \r\n "), "First line Second line")
        XCTAssertEqual(NoteFile.preview(of: "   \n\t  "), "")
        let longBody = String(repeating: "word ", count: 80)
        let preview = NoteFile.preview(of: longBody)
        XCTAssertEqual(preview.count, 200)
        XCTAssertFalse(preview.hasPrefix(" "))

        // Content hash distinguishes nil vs non-nil title and different boundaries.
        XCTAssertNotEqual(NoteFile.contentHash(title: nil, body: "ab"), NoteFile.contentHash(title: "", body: "ab"))
        XCTAssertNotEqual(NoteFile.contentHash(title: "a", body: "bc"), NoteFile.contentHash(title: "ab", body: "c"))
        XCTAssertEqual(NoteFile.contentHash(title: "a", body: "b").count, 64)
    }

    func testNoteObjectSpellsOutNullTitle() throws {
        let note = HubNote(
            id: UUID().uuidString,
            name: "2026.12.17-1500-iphone",
            device: iphoneDevice,
            title: nil,
            body: "Hello",
            preview: "Hello",
            created: "2026-12-17T20:00:00Z",
            updated: "2026-12-17T20:00:00Z",
            revision: 1,
            deleted: false
        )
        let data = try JSONEncoder().encode(note)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(object["title"] is NSNull)
        XCTAssertEqual(object["deleted"] as? Bool, false)
    }

    func testNotesFolderNameIsReservedForRecordings() {
        for reserved in ["notes", "Notes", "NOTES"] {
            XCTAssertFalse(HubNames.isValidFolder(reserved), reserved)
        }
        XCTAssertTrue(HubNames.isValidFolder("2026.12.17-1500"))
        XCTAssertTrue(HubNames.isValidFolder("my-notes"))
    }

    // MARK: - HubCatalog v5

    func testCatalogMigrationFromV4AndSharedRevision() throws {
        let dir = try makeTempDir(self)
        let path = dir.appendingPathComponent("hub.sqlite")
        let old = try DatabaseQueue(path: path.path)
        try HubCatalog.migrator.migrate(old, upTo: "v4-transcript-hash")
        try old.write { db in
            try db.execute(sql: "UPDATE hub_state SET revision = 1 WHERE id = 1")
            try db.execute(
                sql: """
                    INSERT INTO sessions (id, name, source_name, device_id, device_name, device_kind, title, started,
                    duration_seconds, status, error, engine, model, preview, revision, updated, speakers, transcript_hash)
                    VALUES ('S1', 's1', 's1', 'd', 'Mac', 'mac', NULL, '2026-11-21T14:30:00Z', 60, 'queued', NULL, NULL,
                    NULL, '', 1, '2026-11-21T14:31:00Z', '{}', NULL)
                    """)
        }
        try old.close()

        let catalog = try HubCatalog(path: path)
        XCTAssertEqual(try catalog.session(id: "S1")?.revision, 1)

        // Notes share hub_state.revision with sessions.
        let noteID = UUID().uuidString
        let rawNote = HubNote(
            id: noteID, name: "2026.12.17-1500-iphone", device: iphoneDevice, title: "Ideas",
            body: "First line", preview: "First line", created: "2026-12-17T20:00:00Z",
            updated: "2026-12-17T20:00:00Z", revision: 0, deleted: false)
        let hash = NoteFile.contentHash(title: rawNote.title, body: rawNote.body)
        let saved = try catalog.saveNote(.init(note: rawNote, contentHash: hash))
        XCTAssertEqual(saved.revision, 2)
        XCTAssertEqual(try catalog.revision(), 2)

        // Idempotent save with identical content keeps revision.
        let again = try catalog.saveNote(.init(note: rawNote, contentHash: hash))
        XCTAssertEqual(again.revision, 2)
        XCTAssertEqual(try catalog.revision(), 2)

        // Deleting bumps revision, clears fields, and is idempotent.
        let dead = try XCTUnwrap(try catalog.deleteNote(id: noteID))
        XCTAssertTrue(dead.deleted)
        XCTAssertNil(dead.title)
        XCTAssertEqual(dead.body, "")
        XCTAssertEqual(dead.preview, "")
        XCTAssertEqual(dead.revision, 3)

        let deadAgain = try XCTUnwrap(try catalog.deleteNote(id: noteID))
        XCTAssertEqual(deadAgain.revision, 3)
        XCTAssertNil(try catalog.deleteNote(id: UUID().uuidString))

        // after == 0 excludes tombstones; after > 0 includes tombstones.
        let fullPage = try catalog.notesPage(after: 0, limit: 500)
        XCTAssertEqual(fullPage.notes, [])
        XCTAssertEqual(fullPage.revision, 3)

        let deltaPage = try catalog.notesPage(after: 2, limit: 500)
        XCTAssertEqual(deltaPage.notes.map(\.id), [noteID])
        XCTAssertEqual(deltaPage.notes.first?.deleted, true)
        XCTAssertEqual(deltaPage.revision, 3)

        // Partial unique index allows reusing folder name once previous note is deleted.
        let secondID = UUID().uuidString
        var second = rawNote
        second.id = secondID
        let savedSecond = try catalog.saveNote(.init(note: second, contentHash: hash))
        XCTAssertEqual(savedSecond.revision, 4)
        XCTAssertEqual(savedSecond.name, "2026.12.17-1500-iphone")

        // reconcileRemovedNotes tombstones live notes missing from liveIDs.
        try catalog.reconcileRemovedNotes(keeping: [])
        let removed = try XCTUnwrap(try catalog.note(id: secondID))
        XCTAssertTrue(removed.deleted)
        XCTAssertEqual(removed.revision, 5)
    }

    // MARK: - HubService disk layout & reconcile

    func testServiceCreateUpdateDeleteAndReconcile() async throws {
        let base = try makeTempDir(self)
        let hub = try TestHub(base: base)
        let id = UUID().uuidString

        // Create writes <root>/notes/<folder>/note.json + note.md.
        let createResult = try await hub.service.upsertNote(
            id: id, title: "  Weekly ideas  ", body: "Line 1\n\nLine 2",
            created: "2026-12-17T20:00:00Z", device: iphoneDevice)
        guard case .created(let created) = createResult else { return XCTFail("expected created") }
        XCTAssertEqual(created.id, id)
        XCTAssertEqual(created.title, "Weekly ideas")
        XCTAssertEqual(created.preview, "Line 1 Line 2")
        XCTAssertTrue(created.name.hasSuffix("-iphone"), created.name)
        XCTAssertFalse(created.deleted)

        let dir = hub.service.noteFolder(of: created)
        XCTAssertEqual(dir.deletingLastPathComponent().lastPathComponent, "notes")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("note.md"), encoding: .utf8), "Line 1\n\nLine 2")
        let meta = try XCTUnwrap(NoteStore.readMetadata(in: dir))
        XCTAssertEqual(meta.schema_version, 1)
        XCTAssertEqual(meta.id, id)
        XCTAssertEqual(meta.title, "Weekly ideas")
        XCTAssertEqual(meta.device, iphoneDevice)

        // Same timestamp + device collides to -2.
        let id2 = UUID().uuidString
        guard case .created(let created2) = try await hub.service.upsertNote(
            id: id2, title: nil, body: "Second note", created: "2026-12-17T20:00:00Z", device: iphoneDevice)
        else { return XCTFail("expected created") }
        XCTAssertEqual(created2.name, "\(created.name)-2")

        // Unchanged update keeps revision; changed update preserves created & device.
        let revBefore = created.revision
        guard case .updated(let same) = try await hub.service.upsertNote(
            id: id, title: "Weekly ideas", body: "Line 1\n\nLine 2", created: "2025-01-01T00:00:00Z", device: macDevice)
        else { return XCTFail("expected updated") }
        XCTAssertEqual(same.revision, revBefore)

        guard case .updated(let edited) = try await hub.service.upsertNote(
            id: id, title: "Updated title", body: "Edited body", created: "2025-01-01T00:00:00Z", device: macDevice)
        else { return XCTFail("expected updated") }
        XCTAssertGreaterThan(edited.revision, revBefore)
        XCTAssertEqual(edited.created, created.created)
        XCTAssertEqual(edited.device, iphoneDevice)
        XCTAssertEqual(edited.name, created.name)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("note.md"), encoding: .utf8), "Edited body")

        // Reconcile when nothing changed on disk does not bump revision.
        let revAfterEdit = try hub.service.catalog.revision()
        let sessionsCount = await hub.service.reconcile()
        XCTAssertEqual(sessionsCount, 0)
        XCTAssertEqual(try hub.service.catalog.revision(), revAfterEdit)

        // Direct on-disk edit to note.md is detected on reconcile.
        try Data("Hand edited on disk".utf8).write(to: dir.appendingPathComponent("note.md"))
        await hub.service.reconcile()
        let handEdited = try await hub.service.liveNote(id: id)
        XCTAssertEqual(handEdited.body, "Hand edited on disk")
        XCTAssertEqual(handEdited.preview, "Hand edited on disk")
        XCTAssertGreaterThan(handEdited.revision, revAfterEdit)

        // Hand-created folder with note.md and no note.json gets note.json on reconcile.
        let rawDir = hub.service.notesRoot.appendingPathComponent("2026.12.17-1600-manual", isDirectory: true)
        try FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
        try Data("Dropped in Finder".utf8).write(to: rawDir.appendingPathComponent("note.md"))
        await hub.service.reconcile()
        let generatedMeta = try XCTUnwrap(NoteStore.readMetadata(in: rawDir))
        XCTAssertEqual(generatedMeta.device, TestHub.hubDevice)
        XCTAssertNil(generatedMeta.title)
        let manualNote = try await hub.service.liveNote(id: generatedMeta.id)
        XCTAssertEqual(manualNote.body, "Dropped in Finder")

        // Removing a folder directly on disk tombstones it on reconcile.
        try FileManager.default.removeItem(at: rawDir)
        await hub.service.reconcile()
        let tombstoned = try XCTUnwrap(try hub.service.catalog.note(id: generatedMeta.id))
        XCTAssertTrue(tombstoned.deleted)

        // Delete removes folder and blocks subsequent upserts with 409 already_deleted.
        let deleted = try await hub.service.deleteNote(id: id)
        XCTAssertTrue(deleted.deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        do {
            _ = try await hub.service.upsertNote(id: id, title: "Zombie", body: "Nope", created: nil, device: iphoneDevice)
            XCTFail("expected alreadyDeleted")
        } catch let error as HubError {
            XCTAssertEqual(error, .alreadyDeleted)
        }
    }

    // MARK: - HTTP endpoints & HubClient

    func testServerNotesEndpointsAndErrors() async throws {
        let base = try makeTempDir(self)
        let hub = try TestHub(base: base)
        try await hub.start()
        defer { hub.stop() }
        let http = HTTP(base: hub.url)

        let id = UUID().uuidString
        let createPayload: [String: Any] = [
            "title": "Project ideas",
            "body": "First line\nSecond line",
            "created": "2026-12-17T20:00:00Z",
            "device": ["id": iphoneDevice.id, "name": iphoneDevice.name, "kind": "iphone"],
        ]
        let createdReply = try await http.send(
            "PUT", "/v1/notes/\(id.lowercased())",
            body: try JSONSerialization.data(withJSONObject: createPayload))
        XCTAssertEqual(createdReply.status, 201, String(decoding: createdReply.data, as: UTF8.self))
        let created = try JSONDecoder().decode(HubNote.self, from: createdReply.data)
        XCTAssertEqual(created.id, id)
        XCTAssertEqual(created.title, "Project ideas")
        XCTAssertEqual(created.preview, "First line Second line")
        XCTAssertEqual(created.revision, 1)

        // GET /v1/notes/:id and /v1/notes/:id/note.md.
        let fetched = try await http.send("GET", "/v1/notes/\(id)")
        XCTAssertEqual(fetched.status, 200)
        XCTAssertEqual(try JSONDecoder().decode(HubNote.self, from: fetched.data), created)

        let md = try await http.send("GET", "/v1/notes/\(id)/note.md")
        XCTAssertEqual(md.status, 200)
        XCTAssertEqual(md.header("Content-Type"), "text/markdown; charset=utf-8")
        XCTAssertEqual(String(decoding: md.data, as: UTF8.self), "First line\nSecond line")

        // Update with omitted device and null title -> 200, title encodes as null.
        let updatePayload: [String: Any] = ["title": NSNull(), "body": "Updated body"]
        let updatedReply = try await http.send(
            "PUT", "/v1/notes/\(id)",
            body: try JSONSerialization.data(withJSONObject: updatePayload))
        XCTAssertEqual(updatedReply.status, 200)
        XCTAssertTrue(updatedReply.json["title"] is NSNull)
        let updated = try JSONDecoder().decode(HubNote.self, from: updatedReply.data)
        XCTAssertNil(updated.title)
        XCTAssertEqual(updated.body, "Updated body")
        XCTAssertEqual(updated.revision, 2)

        // Second note for paging test.
        let id2 = UUID().uuidString
        let create2: [String: Any] = [
            "title": "Second",
            "body": "Body 2",
            "device": ["id": macDevice.id, "name": macDevice.name, "kind": "mac"],
        ]
        let created2Reply = try await http.send(
            "PUT", "/v1/notes/\(id2)", body: try JSONSerialization.data(withJSONObject: create2))
        XCTAssertEqual(created2Reply.status, 201)

        // Paging with limit=1.
        let page1 = try await http.send("GET", "/v1/notes?after=0&limit=1")
        XCTAssertEqual(page1.status, 200)
        let list1 = try JSONDecoder().decode(HubNoteList.self, from: page1.data)
        XCTAssertEqual(list1.notes.map(\.id), [id])
        XCTAssertEqual(list1.revision, 3)
        XCTAssertEqual(list1.catalog, hub.service.catalog.id)

        let page2 = try await http.send("GET", "/v1/notes?after=\(list1.notes[0].revision)&limit=1")
        let list2 = try JSONDecoder().decode(HubNoteList.self, from: page2.data)
        XCTAssertEqual(list2.notes.map(\.id), [id2])

        // DELETE returns tombstone; GET returns 404; after=0 hides tombstone, after>0 includes it.
        let del = try await http.send("DELETE", "/v1/notes/\(id)")
        XCTAssertEqual(del.status, 200)
        let tomb = try JSONDecoder().decode(HubNote.self, from: del.data)
        XCTAssertTrue(tomb.deleted)
        XCTAssertNil(tomb.title)
        XCTAssertEqual(tomb.body, "")
        XCTAssertEqual(tomb.revision, 4)

        let delAgain = try await http.send("DELETE", "/v1/notes/\(id)")
        XCTAssertEqual(delAgain.status, 200)
        XCTAssertEqual(try JSONDecoder().decode(HubNote.self, from: delAgain.data).revision, 4)

        let getDeleted = try await http.send("GET", "/v1/notes/\(id)")
        XCTAssertEqual(getDeleted.status, 404)
        let getDeletedMD = try await http.send("GET", "/v1/notes/\(id)/note.md")
        XCTAssertEqual(getDeletedMD.status, 404)

        let liveOnly = try JSONDecoder().decode(HubNoteList.self, from: try await http.send("GET", "/v1/notes").data)
        XCTAssertEqual(liveOnly.notes.map(\.id), [id2])

        let withTomb = try JSONDecoder().decode(HubNoteList.self, from: try await http.send("GET", "/v1/notes?after=3").data)
        XCTAssertEqual(withTomb.notes.map(\.id), [id])
        XCTAssertEqual(withTomb.notes.first?.deleted, true)

        // 409 already_deleted on PUT to deleted note.
        let zombie = try await http.send(
            "PUT", "/v1/notes/\(id)", body: try JSONSerialization.data(withJSONObject: updatePayload))
        XCTAssertEqual(zombie.status, 409)
        XCTAssertEqual(zombie.json["error"] as? String, "already_deleted")

        // Validation & error responses.
        let badUUID = try await http.send("PUT", "/v1/notes/not-a-uuid", body: try JSONSerialization.data(withJSONObject: create2))
        XCTAssertEqual(badUUID.status, 400)
        XCTAssertEqual(badUUID.json["error"] as? String, "bad_request")

        let badJSON = try await http.send("PUT", "/v1/notes/\(UUID().uuidString)", body: Data("{".utf8))
        XCTAssertEqual(badJSON.status, 400)
        XCTAssertEqual(badJSON.json["error"] as? String, "bad_request")

        let noDevice = try await http.send(
            "PUT", "/v1/notes/\(UUID().uuidString)", body: try JSONSerialization.data(withJSONObject: ["body": "hi"]))
        XCTAssertEqual(noDevice.status, 400)
        XCTAssertEqual(noDevice.json["error"] as? String, "bad_request")

        let badCreated = try await http.send(
            "PUT", "/v1/notes/\(UUID().uuidString)",
            body: try JSONSerialization.data(withJSONObject: [
                "body": "hi", "created": "yesterday",
                "device": ["id": macDevice.id, "name": macDevice.name, "kind": "mac"],
            ]))
        XCTAssertEqual(badCreated.status, 400)
        XCTAssertEqual(badCreated.json["error"] as? String, "bad_request")

        let badTitle = try await http.send(
            "PUT", "/v1/notes/\(UUID().uuidString)",
            body: try JSONSerialization.data(withJSONObject: [
                "title": "Line 1\nLine 2", "body": "hi",
                "device": ["id": macDevice.id, "name": macDevice.name, "kind": "mac"],
            ]))
        XCTAssertEqual(badTitle.status, 400)
        XCTAssertEqual(badTitle.json["error"] as? String, "bad_title")

        let emptyNote = try await http.send(
            "PUT", "/v1/notes/\(UUID().uuidString)",
            body: try JSONSerialization.data(withJSONObject: [
                "title": "   ", "body": "\n ",
                "device": ["id": macDevice.id, "name": macDevice.name, "kind": "mac"],
            ]))
        XCTAssertEqual(emptyNote.status, 400)
        XCTAssertEqual(emptyNote.json["error"] as? String, "empty_note")

        let zeroLimit = try await http.send("GET", "/v1/notes?limit=0")
        XCTAssertEqual(zeroLimit.status, 400)
        let negAfter = try await http.send("GET", "/v1/notes?after=-1")
        XCTAssertEqual(negAfter.status, 400)
        let delBadUUID = try await http.send("DELETE", "/v1/notes/not-a-uuid")
        XCTAssertEqual(delBadUUID.status, 404)
        let delMissing = try await http.send("DELETE", "/v1/notes/\(UUID().uuidString)")
        XCTAssertEqual(delMissing.status, 404)

        // Commit session named "notes" is refused.
        let sessionDir = try makeSession(in: base.appendingPathComponent("client"), name: "notes")
        let commitData = try CommitRequest.body(
            id: UUID().uuidString, name: "notes", device: macDevice,
            files: [.init(name: "mic.caf", bytes: 4096), .init(name: "system.caf", bytes: 4096)],
            meta: try Data(contentsOf: sessionDir.appendingPathComponent("meta.json")))
        let reservedCommit = try await http.send("POST", "/v1/sessions", body: commitData)
        XCTAssertEqual(reservedCommit.status, 400)
        XCTAssertEqual(reservedCommit.json["error"] as? String, "bad_request")
    }

    func testHubClientNotesRoundTrip() async throws {
        let base = try makeTempDir(self)
        let hub = try TestHub(base: base)
        try await hub.start()
        defer { hub.stop() }
        let client = HubClient(base: hub.url)

        let id = UUID().uuidString
        let created = try await client.saveNote(
            id: id, title: "Client note", body: "Hello from client",
            created: "2026-12-17T20:00:00Z", device: macDevice)
        XCTAssertEqual(created.id, id)
        XCTAssertEqual(created.title, "Client note")

        let fetched = try await client.note(id: id)
        XCTAssertEqual(fetched, created)

        let updated = try await client.saveNote(id: id, title: nil, body: "Untitled body")
        XCTAssertNil(updated.title)
        XCTAssertEqual(updated.body, "Untitled body")
        XCTAssertGreaterThan(updated.revision, created.revision)

        let list = try await client.notes(after: 0, limit: 500)
        XCTAssertEqual(list.notes, [updated])
        XCTAssertEqual(list.catalog, hub.service.catalog.id)
        let allLive = try await client.allLiveNotes()
        XCTAssertEqual(allLive, [updated])

        let deleted = try await client.deleteNote(id: id)
        XCTAssertTrue(deleted.deleted)
        let afterDelete = try await client.note(id: id)
        XCTAssertNil(afterDelete)

        do {
            _ = try await client.saveNote(id: id, title: "Resurrect", body: "No")
            XCTFail("expected rejected already_deleted")
        } catch let error as HubClient.Failure {
            guard case .rejected(code: "already_deleted", _) = error else {
                return XCTFail("unexpected failure: \(error)")
            }
        }
    }

    func testStandaloneDiskStoreAndRouterResolution() throws {
        let root = try makeTempDir(self)
        let id = UUID().uuidString
        let saved = try NoteStore.saveOnDisk(
            root: root, id: id, title: "Standalone", body: "Local body",
            created: "2026-12-17T20:00:00Z", device: macDevice)
        XCTAssertEqual(saved.title, "Standalone")

        let listed = NoteStore.listOnDisk(root: root, defaultDevice: macDevice)
        XCTAssertEqual(listed.map(\.id), [id])

        // Resolve by full UUID, folder name, and unique prefix.
        XCTAssertEqual(try NoteRouter.resolve(id.lowercased(), in: listed).id, id)
        XCTAssertEqual(try NoteRouter.resolve(saved.name, in: listed).id, id)
        XCTAssertEqual(try NoteRouter.resolve(String(id.prefix(8)), in: listed).id, id)

        // Update in place on disk.
        let edited = try NoteStore.saveOnDisk(root: root, id: id, title: "Standalone 2", body: "New body", device: macDevice)
        XCTAssertEqual(edited.name, saved.name)
        XCTAssertEqual(edited.title, "Standalone 2")

        // Delete on disk.
        let removed = try NoteStore.deleteOnDisk(root: root, id: id)
        XCTAssertTrue(removed.deleted)
        XCTAssertTrue(NoteStore.listOnDisk(root: root, defaultDevice: macDevice).isEmpty)
    }

    // MARK: - Strict ISO 8601

    func testStrictISO8601Parsing() throws {
        // Valid RFC 3339 / ISO 8601 timestamps.
        let utc = try XCTUnwrap(NoteFile.parseISO8601("2026-12-17T20:00:00Z"))
        XCTAssertEqual(NoteFile.formatISO8601(utc), "2026-12-17T20:00:00Z")

        let frac = try XCTUnwrap(NoteFile.parseISO8601("2026-12-17T20:00:00.250Z"))
        XCTAssertEqual(frac.timeIntervalSince(utc), 0.25, accuracy: 0.0001)

        let plusTwo = try XCTUnwrap(NoteFile.parseISO8601("2026-12-17T22:00:00+02:00"))
        XCTAssertEqual(plusTwo.timeIntervalSince(utc), 0, accuracy: 0.0001)

        let minusFiveThirty = try XCTUnwrap(NoteFile.parseISO8601("2026-12-17T14:30:00.5-05:30"))
        XCTAssertEqual(minusFiveThirty.timeIntervalSince(utc), 0.5, accuracy: 0.0001)

        XCTAssertNotNil(NoteFile.parseISO8601("2024-02-29T00:00:00Z")) // leap year

        // Invalid calendar dates, offsets, and trailing/leading garbage.
        let invalid = [
            "2026-02-30T00:00:00Z",
            "2026-02-29T00:00:00Z", // non-leap year
            "2026-04-31T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "2026-00-10T00:00:00Z",
            "2026-12-17T24:00:00Z",
            "2026-12-17T20:60:00Z",
            "2026-12-17T20:00:60Z",
            "2026-12-17T20:00:00+24:00",
            "2026-12-17T20:00:00+02:60",
            "2026-12-17T20:00:00Ztrailing",
            "2026-12-17T20:00:00Z ",
            " 2026-12-17T20:00:00Z",
            "2026-12-17T20:00:00.",
            "2026-12-17T20:00:00",
            "2026-12-17",
            "yesterday",
            "",
        ]
        for raw in invalid {
            XCTAssertNil(NoteFile.parseISO8601(raw), "expected nil for \(raw)")
        }
    }

    // MARK: - C1: Safe reconciliation

    func testReconcilePreservesCorruptOrUnreadableFoldersAndTombstonesRemoved() async throws {
        let base = try makeTempDir(self)
        let hub = try TestHub(base: base)
        let id1 = UUID().uuidString
        let id2 = UUID().uuidString

        guard case .created(let note1) = try await hub.service.upsertNote(
            id: id1, title: "Note 1", body: "Body 1", created: "2026-12-17T18:00:00Z", device: macDevice)
        else { return XCTFail("expected created") }
        guard case .created(let note2) = try await hub.service.upsertNote(
            id: id2, title: "Note 2", body: "Body 2", created: "2026-12-17T18:05:00Z", device: macDevice)
        else { return XCTFail("expected created") }

        let dir1 = hub.service.noteFolder(of: note1)
        let dir2 = hub.service.noteFolder(of: note2)

        // Corrupt note1's note.json and remove note2's note.md (leaving note.json).
        try Data("{corrupt json".utf8).write(to: dir1.appendingPathComponent("note.json"))
        try FileManager.default.removeItem(at: dir2.appendingPathComponent("note.md"))

        await hub.service.reconcileNotes()

        // Neither note should be falsely tombstoned.
        XCTAssertNotNil(try hub.service.catalog.liveNote(id: id1))
        XCTAssertNotNil(try hub.service.catalog.liveNote(id: id2))

        // Unreadable notesRoot must not tombstone anything.
        let notesRoot = hub.service.notesRoot
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: notesRoot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: notesRoot.path) }
        let enumeratedCount = await hub.service.reconcileNotes()
        XCTAssertEqual(enumeratedCount, 0)
        XCTAssertNotNil(try hub.service.catalog.liveNote(id: id1))
        XCTAssertNotNil(try hub.service.catalog.liveNote(id: id2))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: notesRoot.path)

        // Genuinely deleting note2's folder DOES tombstone note2 while keeping note1.
        try FileManager.default.removeItem(at: dir2)
        await hub.service.reconcileNotes()
        XCTAssertNotNil(try hub.service.catalog.liveNote(id: id1))
        XCTAssertEqual(try hub.service.catalog.note(id: id2)?.deleted, true)

        // Removing the entire notes/ directory DOES tombstone remaining live notes.
        try FileManager.default.removeItem(at: notesRoot)
        await hub.service.reconcileNotes()
        XCTAssertEqual(try hub.service.catalog.note(id: id1)?.deleted, true)
    }

    // MARK: - C2: Displaced folder name tombstoning

    func testCatalogDisplacedFolderNameTombstonesOldUUID() async throws {
        let base = try makeTempDir(self)
        let hub = try TestHub(base: base)
        let idA = UUID().uuidString
        let idB = UUID().uuidString

        guard case .created(let noteA) = try await hub.service.upsertNote(
            id: idA, title: "Original", body: "From A", created: "2026-12-17T19:00:00Z", device: macDevice)
        else { return XCTFail("expected created") }
        let revA = noteA.revision

        // Replace note.json on disk at the SAME folder name with a different UUID.
        let dir = hub.service.noteFolder(of: noteA)
        let replacementMeta = NoteFile(
            id: idB,
            title: "Replacement",
            created: "2026-12-17T19:01:00Z",
            updated: "2026-12-17T19:01:00Z",
            device: iphoneDevice
        )
        try NoteStore.write(metadata: replacementMeta, body: "From B", to: dir)

        // Reconcile must tombstone idA and index idB with no SQLite UNIQUE violation.
        await hub.service.reconcileNotes()

        let deadA = try XCTUnwrap(try hub.service.catalog.note(id: idA))
        XCTAssertTrue(deadA.deleted)
        XCTAssertNil(deadA.title)
        XCTAssertEqual(deadA.body, "")
        XCTAssertEqual(deadA.preview, "")
        XCTAssertGreaterThan(deadA.revision, revA)

        let liveB = try XCTUnwrap(try hub.service.catalog.liveNote(id: idB))
        XCTAssertEqual(liveB.name, noteA.name)
        XCTAssertEqual(liveB.title, "Replacement")
        XCTAssertEqual(liveB.body, "From B")
        XCTAssertGreaterThan(liveB.revision, deadA.revision)

        // Incremental sync clients see both the tombstone for A and the live note B.
        let delta = try hub.service.catalog.notesPage(after: revA, limit: 500)
        XCTAssertEqual(delta.notes.map(\.id), [idA, idB])
        XCTAssertEqual(delta.notes.map(\.deleted), [true, false])
    }

    // MARK: - H8 / H11 / M9: Symlinks, validation, atomic staging, swapped-folder delete

    func testSymlinksInvalidMetadataAndSwappedFolderDeleteProtection() async throws {
        let base = try makeTempDir(self)
        let hub = try TestHub(base: base)
        let fm = FileManager.default
        try fm.createDirectory(at: hub.service.notesRoot, withIntermediateDirectories: true)

        // 1. Symlinked folder inside notes/ is skipped (never indexed).
        let outsideDir = base.appendingPathComponent("outside-secret", isDirectory: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideID = UUID().uuidString
        let outsideMeta = NoteFile(
            id: outsideID, title: "Outside", created: "2026-12-17T20:00:00Z", updated: "2026-12-17T20:00:00Z", device: macDevice)
        try NoteStore.write(metadata: outsideMeta, body: "Secret", to: outsideDir)
        let symlinkFolder = hub.service.notesRoot.appendingPathComponent("2026.12.17-1500-symlink")
        try fm.createSymbolicLink(at: symlinkFolder, withDestinationURL: outsideDir)

        // 2. Folder with symlinked note.md is rejected.
        let symlinkMDDir = hub.service.notesRoot.appendingPathComponent("2026.12.17-1501-symmd", isDirectory: true)
        try fm.createDirectory(at: symlinkMDDir, withIntermediateDirectories: true)
        let externalFile = base.appendingPathComponent("external.md")
        try Data("External file".utf8).write(to: externalFile)
        try fm.createSymbolicLink(at: symlinkMDDir.appendingPathComponent("note.md"), withDestinationURL: externalFile)

        // 3. Folders with invalid metadata are rejected.
        let badSchemaDir = hub.service.notesRoot.appendingPathComponent("2026.12.17-1502-badschema", isDirectory: true)
        try fm.createDirectory(at: badSchemaDir, withIntermediateDirectories: true)
        try Data("Hello".utf8).write(to: badSchemaDir.appendingPathComponent("note.md"))
        let badSchemaJSON = """
            {"schema_version":0,"id":"\(UUID().uuidString)","title":"T","created":"2026-12-17T20:00:00Z","updated":"2026-12-17T20:00:00Z","device":{"id":"\(macDevice.id)","name":"Mac","kind":"mac"}}
            """
        try Data(badSchemaJSON.utf8).write(to: badSchemaDir.appendingPathComponent("note.json"))

        let badDateDir = hub.service.notesRoot.appendingPathComponent("2026.12.17-1503-baddate", isDirectory: true)
        try fm.createDirectory(at: badDateDir, withIntermediateDirectories: true)
        try Data("Hello".utf8).write(to: badDateDir.appendingPathComponent("note.md"))
        let badDateJSON = """
            {"schema_version":1,"id":"\(UUID().uuidString)","title":"T","created":"2026-02-30T20:00:00Z","updated":"2026-12-17T20:00:00Z","device":{"id":"\(macDevice.id)","name":"Mac","kind":"mac"}}
            """
        try Data(badDateJSON.utf8).write(to: badDateDir.appendingPathComponent("note.json"))

        let badTitleDir = hub.service.notesRoot.appendingPathComponent("2026.12.17-1504-badtitle", isDirectory: true)
        try fm.createDirectory(at: badTitleDir, withIntermediateDirectories: true)
        try Data("Hello".utf8).write(to: badTitleDir.appendingPathComponent("note.md"))
        let badTitleJSON = """
            {"schema_version":1,"id":"\(UUID().uuidString)","title":"Line1\\nLine2","created":"2026-12-17T20:00:00Z","updated":"2026-12-17T20:00:00Z","device":{"id":"\(macDevice.id)","name":"Mac","kind":"mac"}}
            """
        try Data(badTitleJSON.utf8).write(to: badTitleDir.appendingPathComponent("note.json"))

        let oversizedDir = hub.service.notesRoot.appendingPathComponent("2026.12.17-1505-oversized", isDirectory: true)
        try fm.createDirectory(at: oversizedDir, withIntermediateDirectories: true)
        try Data(repeating: UInt8(ascii: "a"), count: NoteFile.maxBodyBytes + 1).write(
            to: oversizedDir.appendingPathComponent("note.md"))

        XCTAssertThrowsError(try NoteStore.read(in: symlinkFolder, defaultDevice: macDevice))
        XCTAssertThrowsError(try NoteStore.read(in: symlinkMDDir, defaultDevice: macDevice))
        XCTAssertThrowsError(try NoteStore.read(in: badSchemaDir, defaultDevice: macDevice))
        XCTAssertThrowsError(try NoteStore.read(in: badDateDir, defaultDevice: macDevice))
        XCTAssertThrowsError(try NoteStore.read(in: badTitleDir, defaultDevice: macDevice))
        XCTAssertThrowsError(try NoteStore.read(in: oversizedDir, defaultDevice: macDevice))

        await hub.service.reconcileNotes()
        let liveAfterInvalid = try await hub.service.allLiveNotes()
        XCTAssertTrue(liveAfterInvalid.isEmpty)
        XCTAssertNil(try hub.service.catalog.note(id: outsideID))
        XCTAssertTrue(NoteStore.listOnDisk(root: hub.root, defaultDevice: macDevice).isEmpty)

        // 4. Deleting a note when its folder was swapped with another UUID does NOT delete the wrong folder.
        let idA = UUID().uuidString
        let idB = UUID().uuidString
        guard case .created(let noteA) = try await hub.service.upsertNote(
            id: idA, title: "Note A", body: "Body A", created: "2026-12-17T20:00:00Z", device: macDevice)
        else { return XCTFail("expected created") }
        let dirA = hub.service.noteFolder(of: noteA)

        // Verify no leftover .tmp-* directories from atomic staging.
        let rawEntries = try fm.contentsOfDirectory(atPath: hub.service.notesRoot.path)
        XCTAssertFalse(rawEntries.contains(where: { $0.hasPrefix(".tmp-") }))

        // Swap folder contents on disk to belong to idB.
        let metaB = NoteFile(
            id: idB, title: "Note B", created: "2026-12-17T20:10:00Z", updated: "2026-12-17T20:10:00Z", device: macDevice)
        try NoteStore.write(metadata: metaB, body: "Body B", to: dirA)

        let deletedA = try await hub.service.deleteNote(id: idA)
        XCTAssertTrue(deletedA.deleted)
        // Folder belonging to idB MUST still exist on disk untouched!
        XCTAssertTrue(fm.fileExists(atPath: dirA.path))
        XCTAssertEqual(NoteStore.readMetadata(in: dirA)?.id, idB)
        XCTAssertEqual(NoteStore.readBody(in: dirA), "Body B")
    }

    // MARK: - M4: Direct on-disk edit timestamp & rebuild preservation

    func testDirectDiskEditUpdatesTimestampAndRebuildPreservesIt() async throws {
        let base = try makeTempDir(self)
        let hub = try TestHub(base: base)
        let id = UUID().uuidString

        guard case .created(let created) = try await hub.service.upsertNote(
            id: id, title: "M4 Test", body: "Initial", created: "2026-12-01T10:00:00Z", device: macDevice)
        else { return XCTFail("expected created") }

        let dir = hub.service.noteFolder(of: created)
        let oldTimestamp = "2026-12-01T10:00:00Z"
        let oldMeta = NoteFile(id: id, title: "M4 Test", created: oldTimestamp, updated: oldTimestamp, device: macDevice)
        try NoteStore.write(metadata: oldMeta, body: "Initial", to: dir)

        // Fresh catalog rebuild must preserve note.json's `updated` timestamp verbatim.
        let rebuiltCatalogPath = base.appendingPathComponent("support/rebuilt.sqlite")
        let rebuiltCatalog = try HubCatalog(path: rebuiltCatalogPath)
        let rebuiltService = HubService(root: hub.root, catalog: rebuiltCatalog, device: TestHub.hubDevice) { _ in }
        await rebuiltService.reconcileNotes()

        let rebuilt = try await rebuiltService.liveNote(id: id)
        XCTAssertEqual(rebuilt.updated, oldTimestamp)
        let revAfterRebuild = rebuilt.revision

        // Hand-edit note.md with a newer modification date -> reconcile updates `updated` and bumps revision.
        let mdURL = dir.appendingPathComponent("note.md")
        try Data("Edited directly in editor".utf8).write(to: mdURL)
        let newModDate = try XCTUnwrap(NoteFile.parseISO8601("2026-12-17T12:34:56Z"))
        try FileManager.default.setAttributes([.modificationDate: newModDate], ofItemAtPath: mdURL.path)

        await rebuiltService.reconcileNotes()
        let updated = try await rebuiltService.liveNote(id: id)
        XCTAssertEqual(updated.body, "Edited directly in editor")
        XCTAssertEqual(updated.updated, "2026-12-17T12:34:56Z")
        XCTAssertGreaterThan(updated.revision, revAfterRebuild)
        XCTAssertEqual(NoteStore.readMetadata(in: dir)?.updated, "2026-12-17T12:34:56Z")

        // Second reconcile with no changes does not bump revision.
        let revBeforeSecond = updated.revision
        await rebuiltService.reconcileNotes()
        let afterSecond = try await rebuiltService.liveNote(id: id)
        XCTAssertEqual(afterSecond.revision, revBeforeSecond)
    }

    // MARK: - H10 & Precedence: NoteRouter.resolve

    func testNoteRouterResolveValidationAndPrecedence() async throws {
        let base = try makeTempDir(self)
        let hub = try TestHub(base: base)
        try await hub.start()
        defer { hub.stop() }
        let client = HubClient(base: hub.url)

        let id1 = "AABBCCDD-0000-4000-8000-000000000001"
        let id2 = "AABBEEEE-0000-4000-8000-000000000002"
        let n1 = try await client.saveNote(
            id: id1, title: "First", body: "One", created: "2026-12-17T20:00:00Z", device: macDevice)
        let n2 = try await client.saveNote(
            id: id2, title: "Second", body: "Two", created: "2026-12-17T20:01:00Z", device: macDevice)
        let localNotes = [n1, n2]

        // Empty and whitespace-only identifiers are rejected locally and remotely.
        for bad in ["", "   ", "\n\t "] {
            XCTAssertThrowsError(try NoteRouter.resolve(bad, in: localNotes)) { error in
                XCTAssertTrue(error is ValidationError, "expected ValidationError for \(bad.debugDescription)")
            }
            do {
                _ = try await NoteRouter.resolve(bad, via: client)
                XCTFail("expected error for \(bad.debugDescription)")
            } catch {
                XCTAssertTrue(error is ValidationError)
            }
        }

        // Short UUID prefixes (< 4 chars) and hyphen-only strings are rejected.
        for short in ["A", "AA", "AAB", "----"] {
            XCTAssertThrowsError(try NoteRouter.resolve(short, in: localNotes)) { error in
                XCTAssertTrue(error is ValidationError, "expected ValidationError for \(short)")
            }
            do {
                _ = try await NoteRouter.resolve(short, via: client)
                XCTFail("expected error for \(short)")
            } catch {
                XCTAssertTrue(error is ValidationError)
            }
        }

        // Ambiguous >= 4-char prefix throws ValidationError.
        XCTAssertThrowsError(try NoteRouter.resolve("AABB", in: localNotes)) { error in
            XCTAssertTrue(error is ValidationError)
        }
        do {
            _ = try await NoteRouter.resolve("AABB", via: client)
            XCTFail("expected ambiguous error")
        } catch {
            XCTAssertTrue(error is ValidationError)
        }

        // Unique >= 4-char prefix, exact folder name, and exact UUID match identically locally and remotely.
        XCTAssertEqual(try NoteRouter.resolve("AABBC", in: localNotes).id, id1)
        let remotePrefix = try await NoteRouter.resolve("AABBC", via: client)
        XCTAssertEqual(remotePrefix.id, id1)
        XCTAssertEqual(try NoteRouter.resolve(n2.name, in: localNotes).id, id2)
        let remoteByName = try await NoteRouter.resolve(n2.name, via: client)
        XCTAssertEqual(remoteByName.id, id2)
        XCTAssertEqual(try NoteRouter.resolve(id1.lowercased(), in: localNotes).id, id1)
        let remoteByID = try await NoteRouter.resolve(id1.lowercased(), via: client)
        XCTAssertEqual(remoteByID.id, id1)
    }

    // MARK: - M3: HubClient.allLiveNotes catalog restart & non-advancing guard

    func testHubClientPaginationCatalogRestartAndNonAdvancingGuard() async throws {
        let baseURL = URL(string: "http://stub-hub.local")!

        func makeNote(id: String, name: String, rev: Int64) -> HubNote {
            HubNote(
                id: id, name: name, device: macDevice, title: name, body: "Body \(name)", preview: "Body \(name)",
                created: "2026-12-17T20:00:00Z", updated: "2026-12-17T20:00:0\(rev)Z", revision: rev, deleted: false)
        }

        // 1. Catalog change on page 2 discards stale page-1 notes and restarts from after=0.
        let idOld = UUID().uuidString
        let idNew = UUID().uuidString
        let encoder = JSONEncoder()
        let pages: [HubNoteList] = [
            HubNoteList(notes: [makeNote(id: idOld, name: "old", rev: 1)], revision: 2, catalog: "CAT-A"),
            HubNoteList(notes: [makeNote(id: UUID().uuidString, name: "mid", rev: 2)], revision: 2, catalog: "CAT-B"),
            HubNoteList(notes: [makeNote(id: idNew, name: "new", rev: 1)], revision: 1, catalog: "CAT-B"),
            HubNoteList(notes: [], revision: 1, catalog: "CAT-B"),
        ]
        let seenAfter = Recorder<String>()
        let idx = LockedCounter()
        let session = StubURLProtocol.makeSession { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let after = components.queryItems?.first(where: { $0.name == "after" })?.value ?? ""
            seenAfter.append(after)
            let i = idx.next()
            let data = try encoder.encode(pages[min(i, pages.count - 1)])
            return (200, data)
        }
        let client = HubClient(base: baseURL, session: session)
        let fetched = try await client.allLiveNotes(pageSize: 1)
        XCTAssertEqual(fetched.map(\.id), [idNew])
        XCTAssertEqual(seenAfter.values, ["0", "1", "0", "1"])

        // 2. Non-advancing full page throws unreachable("non-advancing page") instead of looping forever.
        let stuckNote = makeNote(id: UUID().uuidString, name: "stuck", rev: 5)
        let stuckSession = StubURLProtocol.makeSession { _ in
            let data = try encoder.encode(HubNoteList(notes: [stuckNote], revision: 5, catalog: "CAT-STUCK"))
            return (200, data)
        }
        let stuckClient = HubClient(base: baseURL, session: stuckSession)
        do {
            _ = try await stuckClient.allLiveNotes(pageSize: 1)
            XCTFail("expected non-advancing page error")
        } catch let error as HubClient.Failure {
            XCTAssertEqual(error, .unreachable("non-advancing page"))
        }
    }

    // MARK: - M5: Connection-refused vs server error fallback

    func testNoteRouterFallbackOnlyOnConnectionRefused() async throws {
        // Unbound port produces connectionRefused -> NoteRouter.run falls back to disk.
        let closedPort = try freePort()
        let fallbackRoot = try makeTempDir(self)
        let fellBack = try NoteRouter.run(
            out: nil,
            role: .hub(port: closedPort),
            hub: { client in
                _ = try await client.allLiveNotes()
                return false
            },
            disk: { _ in
                _ = fallbackRoot
                return true
            }
        )
        XCTAssertTrue(fellBack)

        // HTTP 500 maps to .unreachable (not .connectionRefused).
        let serverErrorSession = StubURLProtocol.makeSession { _ in
            (500, Data(#"{"error":"internal","message":"boom"}"#.utf8))
        }
        let errClient = HubClient(base: URL(string: "http://stub-hub.local")!, session: serverErrorSession)
        do {
            _ = try await errClient.allLiveNotes()
            XCTFail("expected unreachable")
        } catch let error as HubClient.Failure {
            guard case .unreachable = error else {
                return XCTFail("expected .unreachable, got \(error)")
            }
        }
    }

    // MARK: - H1 / H2: NotesViewModel stable draftID, editGeneration, and durable pending queue

    @MainActor
    func testNotesViewModelStableDraftIDEditGenerationAndPendingQueue() async throws {
        let base = try makeTempDir(self)
        let pendingFile = base.appendingPathComponent("pending-notes.json")
        let pendingStore = PendingNotesStore(fileURL: pendingFile)
        let hubPort = try freePort()
        let offlineURL = URL(string: "http://127.0.0.1:\(hubPort)")!

        let model = NotesViewModel(backend: .client(offlineURL), pendingStore: pendingStore)
        model.startNewNote()
        let allocatedID = try XCTUnwrap(model.draftID)
        XCTAssertFalse(model.canSave) // empty draft cannot be saved

        let gen0 = model.editGeneration
        model.draftTitle = "Offline Note"
        XCTAssertGreaterThan(model.editGeneration, gen0)
        model.draftBody = "Written while hub is down"
        XCTAssertTrue(model.canSave)

        // Save while hub is offline persists to pending-notes.json with the same draftID.
        let savedOffline = await model.performSave()
        XCTAssertTrue(savedOffline)
        XCTAssertEqual(model.draftID, allocatedID)
        let queued = pendingStore.load(for: offlineURL)
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(queued.first?.id, allocatedID)
        XCTAssertEqual(queued.first?.title, "Offline Note")

        // Editing again clears statusMessage, increments editGeneration, and keeps the SAME draftID on retry.
        let gen1 = model.editGeneration
        model.draftBody = "Edited again while offline"
        XCTAssertGreaterThan(model.editGeneration, gen1)
        XCTAssertNil(model.statusMessage)
        XCTAssertEqual(model.draftID, allocatedID)
        _ = await model.performSave()
        XCTAssertEqual(pendingStore.load(for: offlineURL).map(\.id), [allocatedID])
        XCTAssertEqual(pendingStore.load(for: offlineURL).first?.body, "Edited again while offline")

        // Start the hub on that port and refresh -> pending queue flushes with the same UUID and clears!
        let hub = try TestHub(base: base)
        try await hub.start(port: hubPort)
        defer { hub.stop() }

        await model.performRefresh()
        XCTAssertTrue(pendingStore.load(for: offlineURL).isEmpty)
        let synced = try await hub.service.liveNote(id: allocatedID)
        XCTAssertEqual(synced.title, "Offline Note")
        XCTAssertEqual(synced.body, "Edited again while offline")

        // Invalid unsaved edit triggers confirmation handler on transition; Cancel keeps edits.
        model.draftTitle = "Invalid\nTitle"
        XCTAssertFalse(model.canSave)
        var prompted = false
        model.confirmUnsavedHandler = { _, canSave in
            prompted = true
            XCTAssertFalse(canSave)
            return .cancel
        }
        model.startNewNote()
        XCTAssertTrue(prompted)
        XCTAssertEqual(model.draftTitle, "Invalid\nTitle")
        XCTAssertFalse(model.isNewDraft)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value += 1
        return current
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var handlers: [String: @Sendable (URLRequest) throws -> (Int, Data)] = [:]

        func set(_ token: String, handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) {
            lock.lock()
            handlers[token] = handler
            lock.unlock()
        }

        func get(_ token: String) -> (@Sendable (URLRequest) throws -> (Int, Data))? {
            lock.lock()
            defer { lock.unlock() }
            return handlers[token]
        }
    }

    private static let registry = Registry()

    static func makeSession(handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) -> URLSession {
        let token = UUID().uuidString
        registry.set(token, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Stub-Token": token]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-Stub-Token") ?? ""
        guard let handler = Self.registry.get(token) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
