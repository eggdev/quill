import XCTest

@testable import QuillKit

private let noteJSON = """
    {
      "id": "0B5C6E0E-6E0B-4B0C-9A39-1C5B0C2E7D11",
      "name": "2026.12.17-1500-iphone",
      "device": { "id": "7F1D", "name": "iPhone", "kind": "iphone", "os": "iOS 27" },
      "title": "Project ideas",
      "body": "First line\\nSecond line",
      "preview": "First line Second line",
      "created": "2026-12-17T20:00:00Z",
      "updated": "2026-12-17T20:02:11Z",
      "revision": 43,
      "deleted": false,
      "future_field": true
    }
    """

private let phone = HubDevice(id: "PHONE", name: "iPhone", kind: "iphone")
private let mac = HubDevice(id: "MAC", name: "MacBook Pro", kind: "mac")

private func json(_ s: String) -> Data { Data(s.utf8) }

private func hubNote(
    _ id: String, revision: Int, title: String? = nil, body: String = "Body", preview: String = "",
    created: String = "2026-12-17T10:00:00Z", updated: String = "2026-12-17T10:00:00Z",
    device: HubDevice = phone, deleted: Bool = false
) -> HubNote {
    HubNote(
        id: id, name: id, device: device, title: title, body: body, preview: preview,
        created: created, updated: updated, revision: revision, deleted: deleted)
}

private func utcDate(_ iso: String) -> Date {
    ISO8601DateFormatter().date(from: iso)!
}

final class NoteModelTests: XCTestCase {
    func testDecodesContractNoteAndIgnoresUnknownFields() throws {
        let note = try JSONDecoder().decode(HubNote.self, from: json(noteJSON))
        XCTAssertEqual(note.id, "0B5C6E0E-6E0B-4B0C-9A39-1C5B0C2E7D11")
        XCTAssertEqual(note.name, "2026.12.17-1500-iphone")
        XCTAssertEqual(note.device, HubDevice(id: "7F1D", name: "iPhone", kind: "iphone"))
        XCTAssertEqual(note.title, "Project ideas")
        XCTAssertEqual(note.body, "First line\nSecond line")
        XCTAssertEqual(note.preview, "First line Second line")
        XCTAssertEqual(note.revision, 43)
        XCTAssertFalse(note.deleted)
        XCTAssertEqual(note.createdAt, utcDate("2026-12-17T20:00:00Z"))
        XCTAssertEqual(note.updatedAt, utcDate("2026-12-17T20:02:11Z"))
    }

    func testDefaultsDeletedAndOptionalFieldsWhenAbsent() throws {
        let minimal = """
            {
              "id": "A",
              "device": { "id": "D", "name": "Mac", "kind": "mac" },
              "created": "2026-12-17T20:00:00.250Z",
              "updated": "2026-12-17T20:02:11Z",
              "revision": 5
            }
            """
        let note = try JSONDecoder().decode(HubNote.self, from: json(minimal))
        XCTAssertEqual(note.name, "")
        XCTAssertNil(note.title)
        XCTAssertEqual(note.body, "")
        XCTAssertEqual(note.preview, "")
        XCTAssertFalse(note.deleted)
        XCTAssertNotNil(note.createdAt)
        XCTAssertNotNil(note.updatedAt)
    }

    func testNoteListAndSyncStateRoundTrip() throws {
        let list = try JSONDecoder().decode(
            HubNoteList.self,
            from: json(#"{"notes":[\#(noteJSON)],"revision":43,"catalog":"C1","extra":1}"#))
        XCTAssertEqual(list.notes.count, 1)
        XCTAssertEqual(list.revision, 43)
        XCTAssertEqual(list.catalog, "C1")

        let note = list.notes[0]
        XCTAssertEqual(try JSONDecoder().decode(HubNote.self, from: JSONEncoder().encode(note)), note)

        let state = HubNoteSyncState(
            revision: 43, notes: [note.id: note], catalog: "C1", deletedRevisions: ["OLD": 12])
        XCTAssertEqual(
            try JSONDecoder().decode(HubNoteSyncState.self, from: JSONEncoder().encode(state)), state)

        let upsert = PendingNoteMutation.upsert(
            id: "A", title: "Draft", body: "Hello", created: utcDate("2026-12-17T10:00:00Z"),
            updated: utcDate("2026-12-17T10:05:00Z"), device: phone, isNew: false, failure: "offline",
            deletedConflict: true)
        let deletion = PendingNoteMutation.delete(id: "B", updated: utcDate("2026-12-17T11:00:00Z"))
        XCTAssertEqual(upsert.id, "A")
        XCTAssertEqual(upsert.updated, utcDate("2026-12-17T10:05:00Z"))
        XCTAssertEqual(deletion.id, "B")
        XCTAssertEqual(deletion.updated, utcDate("2026-12-17T11:00:00Z"))
        XCTAssertEqual(
            try JSONDecoder().decode([PendingNoteMutation].self, from: JSONEncoder().encode([upsert, deletion])),
            [upsert, deletion])

        // Legacy persisted upsert without isNew / deletedConflict defaults to isNew=true, deletedConflict=false.
        let legacyUpsertJSON = """
            {
              "upsert": {
                "id": "OLD",
                "title": "Legacy",
                "body": "Body",
                "created": 0,
                "updated": 10,
                "device": { "id": "PHONE", "name": "iPhone", "kind": "iphone" }
              }
            }
            """
        let decodedLegacy = try JSONDecoder().decode(PendingNoteMutation.self, from: json(legacyUpsertJSON))
        XCTAssertEqual(
            decodedLegacy,
            .upsert(
                id: "OLD", title: "Legacy", body: "Body",
                created: Date(timeIntervalSinceReferenceDate: 0),
                updated: Date(timeIntervalSinceReferenceDate: 10),
                device: phone, isNew: true, failure: nil, deletedConflict: false))
    }

    func testUpsertEncodesExplicitNullForNilTitle() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        let cleared = HubNoteUpsert(title: nil, body: "Just body")
        let clearedData = try encoder.encode(cleared)
        XCTAssertEqual(String(decoding: clearedData, as: UTF8.self), #"{"body":"Just body","title":null}"#)
        XCTAssertEqual(try JSONDecoder().decode(HubNoteUpsert.self, from: clearedData), cleared)

        let full = HubNoteUpsert(
            title: "Ideas", body: "a/b", created: HubTime.format(utcDate("2026-12-17T20:00:00Z")), device: phone)
        let fullData = try encoder.encode(full)
        XCTAssertEqual(
            String(decoding: fullData, as: UTF8.self),
            #"{"body":"a/b","created":"2026-12-17T20:00:00Z","device":{"id":"PHONE","kind":"iphone","name":"iPhone"},"title":"Ideas"}"#)
        XCTAssertEqual(try JSONDecoder().decode(HubNoteUpsert.self, from: fullData), full)
    }
}

final class NoteTitleTests: XCTestCase {
    func testTrimmedTitle() {
        XCTAssertEqual(NoteTitle.trimmedTitle("  Project ideas  "), "Project ideas")
        XCTAssertEqual(NoteTitle.trimmedTitle("\n  Hello \t\n"), "Hello")
        XCTAssertNil(NoteTitle.trimmedTitle(""))
        XCTAssertNil(NoteTitle.trimmedTitle("   \n\t  "))
    }

    func testTitleProblemMatchesHubRules() {
        XCTAssertNil(NoteTitle.titleProblem(""))
        XCTAssertNil(NoteTitle.titleProblem("   "))
        XCTAssertNil(NoteTitle.titleProblem("Project ideas 🙂"))
        // Joined emoji contains U+200D (format character, category Cf), which is allowed.
        XCTAssertNil(NoteTitle.titleProblem("👩🏽\u{200D}⚕️"))
        XCTAssertNil(NoteTitle.titleProblem(String(repeating: "a", count: 200)))
        XCTAssertNil(NoteTitle.titleProblem("  " + String(repeating: "a", count: 200) + "  "))
        XCTAssertNil(NoteTitle.titleProblem(String(repeating: "👩🏽\u{200D}⚕️", count: 200)))

        XCTAssertEqual(NoteTitle.titleProblem(String(repeating: "a", count: 201)), .tooLong)
        XCTAssertEqual(NoteTitle.titleProblem("Line 1\nLine 2"), .controlCharacter)
        XCTAssertEqual(NoteTitle.titleProblem("Line 1\n"), .controlCharacter)
        XCTAssertEqual(NoteTitle.titleProblem("Line 1\r\nLine 2"), .controlCharacter)
        XCTAssertEqual(NoteTitle.titleProblem("Bell\u{0007}"), .controlCharacter)
        XCTAssertEqual(NoteTitle.titleProblem("Tab\there"), .controlCharacter)
        XCTAssertEqual(NoteTitle.titleProblem("Line\u{2028}sep"), .controlCharacter)
        XCTAssertEqual(NoteTitle.titleProblem("Para\u{2029}sep"), .controlCharacter)
    }

    func testIsEmptyChecksBothTitleAndBody() {
        XCTAssertTrue(NoteTitle.isEmpty(title: "", body: ""))
        XCTAssertTrue(NoteTitle.isEmpty(title: "  \n ", body: "\t  \n"))
        XCTAssertFalse(NoteTitle.isEmpty(title: "Title", body: ""))
        XCTAssertFalse(NoteTitle.isEmpty(title: "", body: "Body"))
        XCTAssertFalse(NoteTitle.isEmpty(title: "Title", body: "Body"))
    }

    func testPreviewCollapsesWhitespaceAndTruncatesTo200() {
        XCTAssertEqual(NoteTitle.preview(of: "  First   line\n\nSecond\tline  "), "First line Second line")
        XCTAssertEqual(NoteTitle.preview(of: "   \n\t  "), "")
        let long = String(repeating: "x", count: 250)
        XCTAssertEqual(NoteTitle.preview(of: "  \(long)  ").count, 200)
    }
}

final class NoteAPITests: XCTestCase {
    private let api = HubAPI(base: URL(string: "https://mac.tailnet.ts.net:8090")!)

    func testNoteRequests() throws {
        let list = api.notes(after: 42)
        XCTAssertEqual(list.url?.absoluteString, "https://mac.tailnet.ts.net:8090/v1/notes?after=42&limit=500")
        XCTAssertEqual(list.httpMethod, "GET")

        let paged = api.notes(after: 10, limit: 25)
        XCTAssertEqual(paged.url?.absoluteString, "https://mac.tailnet.ts.net:8090/v1/notes?after=10&limit=25")

        let get = api.note(id: "ABC")
        XCTAssertEqual(get.url?.absoluteString, "https://mac.tailnet.ts.net:8090/v1/notes/ABC")
        XCTAssertEqual(get.httpMethod, "GET")

        let put = api.putNote(id: "ABC", upsert: HubNoteUpsert(title: nil, body: "hello/world"))
        XCTAssertEqual(put.url?.absoluteString, "https://mac.tailnet.ts.net:8090/v1/notes/ABC")
        XCTAssertEqual(put.httpMethod, "PUT")
        XCTAssertEqual(put.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(put.httpBody)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"body":"hello/world","title":null}"#)

        let delete = api.deleteNote(id: "ABC")
        XCTAssertEqual(delete.url?.absoluteString, "https://mac.tailnet.ts.net:8090/v1/notes/ABC")
        XCTAssertEqual(delete.httpMethod, "DELETE")

        let proxied = HubAPI(base: URL(string: "https://proxy.example/quill")!)
        XCTAssertEqual(proxied.note(id: "ABC").url?.absoluteString, "https://proxy.example/quill/v1/notes/ABC")
    }

    func testNoteSaveAnswers() throws {
        let id = "0B5C6E0E-6E0B-4B0C-9A39-1C5B0C2E7D11"
        let note = try JSONDecoder().decode(HubNote.self, from: json(noteJSON))

        XCTAssertEqual(HubResponse.noteSave(status: 201, body: json(noteJSON), noteID: id), .saved(note))
        XCTAssertEqual(HubResponse.noteSave(status: 200, body: json(noteJSON), noteID: id.lowercased()), .saved(note))
        XCTAssertEqual(HubResponse.noteSave(status: 200, body: json(noteJSON), noteID: "OTHER"), .failed(status: 200))
        XCTAssertEqual(HubResponse.noteSave(status: 201, body: json("<html>"), noteID: id), .failed(status: 201))

        XCTAssertEqual(
            HubResponse.noteSave(status: 400, body: json(#"{"error":"bad_title","message":"too long"}"#), noteID: id),
            .badTitle)
        XCTAssertEqual(
            HubResponse.noteSave(status: 400, body: json(#"{"error":"empty_note","message":"empty"}"#), noteID: id),
            .emptyNote)
        XCTAssertEqual(
            HubResponse.noteSave(
                status: 409, body: json(#"{"error":"already_deleted","message":"gone"}"#), noteID: id),
            .alreadyDeleted)
        XCTAssertEqual(HubResponse.noteSave(status: 404, body: Data(), noteID: id), .unsupported)
        XCTAssertEqual(
            HubResponse.noteSave(status: 404, body: json(#"{"error":"not_found"}"#), noteID: id), .unsupported)
        XCTAssertEqual(
            HubResponse.noteSave(
                status: 400, body: json(#"{"error":"bad_request","message":"missing device"}"#), noteID: id),
            .rejected("missing device"))
        XCTAssertEqual(
            HubResponse.noteSave(status: 422, body: json(#"{"error":"unprocessable"}"#), noteID: id),
            .rejected("unprocessable"))
        XCTAssertEqual(HubResponse.noteSave(status: 400, body: json("<html>"), noteID: id), .failed(status: 400))
        XCTAssertEqual(HubResponse.noteSave(status: 502, body: json("<html>"), noteID: id), .failed(status: 502))
    }

    func testNoteDeleteAnswers() throws {
        let tombstoneID = "0B5C6E0E-6E0B-4B0C-9A39-1C5B0C2E7D11"
        let tombstoneJSON = """
            {
              "id": "\(tombstoneID)", "name": "", "device": { "id": "D", "name": "iPhone", "kind": "iphone" },
              "title": null, "body": "", "preview": "",
              "created": "2026-12-17T20:00:00Z", "updated": "2026-12-17T20:05:00Z",
              "revision": 9, "deleted": true
            }
            """
        let notDeletedJSON = """
            {
              "id": "\(tombstoneID)", "name": "", "device": { "id": "D", "name": "iPhone", "kind": "iphone" },
              "title": null, "body": "Still here", "preview": "",
              "created": "2026-12-17T20:00:00Z", "updated": "2026-12-17T20:05:00Z",
              "revision": 9, "deleted": false
            }
            """
        let tombstone = try JSONDecoder().decode(HubNote.self, from: json(tombstoneJSON))

        // 200 requires matching UUID (case-insensitive) AND deleted == true.
        XCTAssertEqual(
            HubResponse.noteDelete(status: 200, body: json(tombstoneJSON), noteID: tombstoneID),
            .deleted(tombstone))
        XCTAssertEqual(
            HubResponse.noteDelete(status: 200, body: json(tombstoneJSON), noteID: tombstoneID.lowercased()),
            .deleted(tombstone))
        XCTAssertEqual(
            HubResponse.noteDelete(status: 200, body: json(tombstoneJSON), noteID: "OTHER-ID"),
            .failed(status: 200))
        XCTAssertEqual(
            HubResponse.noteDelete(status: 200, body: json(notDeletedJSON), noteID: tombstoneID),
            .failed(status: 200))
        XCTAssertEqual(
            HubResponse.noteDelete(status: 200, body: Data(), noteID: tombstoneID),
            .failed(status: 200))
        XCTAssertEqual(
            HubResponse.noteDelete(status: 200, body: json("<html>ok</html>"), noteID: tombstoneID),
            .failed(status: 200))

        // 404 is notFound only for JSON {"error":"not_found"}, otherwise unsupported.
        XCTAssertEqual(
            HubResponse.noteDelete(status: 404, body: json(#"{"error":"not_found"}"#), noteID: tombstoneID),
            .notFound)
        XCTAssertEqual(
            HubResponse.noteDelete(status: 404, body: Data(), noteID: tombstoneID),
            .unsupported)
        XCTAssertEqual(
            HubResponse.noteDelete(status: 404, body: json("<html>404 Not Found</html>"), noteID: tombstoneID),
            .unsupported)
        XCTAssertEqual(
            HubResponse.noteDelete(status: 404, body: json(#"{"error":"unknown_route"}"#), noteID: tombstoneID),
            .unsupported)

        XCTAssertEqual(HubResponse.noteDelete(status: 500, body: Data(), noteID: tombstoneID), .failed(status: 500))
    }
}

final class NoteSyncTests: XCTestCase {
    func testIncrementalSyncAndTombstoneRemoval() {
        var state = HubNoteSyncState()
        XCTAssertFalse(
            state.apply(
                HubNoteList(
                    notes: [hubNote("A", revision: 1, title: "v1"), hubNote("B", revision: 2)], revision: 2,
                    catalog: "C1"),
                after: 0))
        XCTAssertEqual(state.revision, 2)
        XCTAssertEqual(Set(state.notes.keys), ["A", "B"])

        XCTAssertFalse(
            state.apply(
                HubNoteList(
                    notes: [
                        hubNote("A", revision: 3, title: "v2"),
                        hubNote("B", revision: 4, body: "", deleted: true),
                    ], revision: 4, catalog: "C1"),
                after: 2))
        XCTAssertEqual(state.revision, 4)
        XCTAssertEqual(Array(state.notes.keys), ["A"])
        XCTAssertEqual(state.notes["A"]?.title, "v2")
        XCTAssertEqual(state.deletedRevisions["B"], 4)
    }

    func testOutOfOrderProtectionPreventsStaleOverwriteOrResurrection() {
        var state = HubNoteSyncState(revision: 10, notes: ["A": hubNote("A", revision: 8, title: "new")])

        // Older live note and older tombstone cannot overwrite revision 8.
        XCTAssertFalse(state.update(hubNote("A", revision: 5, title: "old")))
        XCTAssertFalse(state.update(hubNote("A", revision: 7, deleted: true)))
        XCTAssertEqual(state.notes["A"]?.title, "new")

        // Tombstone at revision 9 removes A.
        XCTAssertTrue(state.update(hubNote("A", revision: 9, deleted: true)))
        XCTAssertNil(state.notes["A"])
        XCTAssertEqual(state.deletedRevisions["A"], 9)

        // Older or same-revision live copies cannot resurrect A.
        XCTAssertFalse(state.update(hubNote("A", revision: 8, title: "stale")))
        XCTAssertFalse(state.update(hubNote("A", revision: 9, title: "same")))
        XCTAssertFalse(state.update(hubNote("A", revision: 7, deleted: true)))
        XCTAssertNil(state.notes["A"])
        XCTAssertEqual(state.deletedRevisions["A"], 9)
    }

    func testFullPagePaginationThenShortPage() {
        var state = HubNoteSyncState()
        let full = HubNoteList(notes: [hubNote("A", revision: 1), hubNote("B", revision: 2)], revision: 9, catalog: "C1")
        XCTAssertTrue(state.apply(full, after: 0, limit: 2))
        XCTAssertEqual(state.revision, 2)

        let short = HubNoteList(notes: [hubNote("C", revision: 9)], revision: 9, catalog: "C1")
        XCTAssertFalse(state.apply(short, after: 2, limit: 2))
        XCTAssertEqual(state.revision, 9)
        XCTAssertEqual(Set(state.notes.keys), ["A", "B", "C"])
    }

    func testFullPageThatDoesNotAdvanceStops() {
        var state = HubNoteSyncState(revision: 2)
        let page = HubNoteList(notes: [hubNote("A", revision: 1), hubNote("B", revision: 2)], revision: 2)
        XCTAssertFalse(state.apply(page, after: 2, limit: 2))
        XCTAssertEqual(state.revision, 2)
    }

    func testDifferentCatalogResetsNotesRevisionAndTombstones() throws {
        var state = HubNoteSyncState(
            revision: 500, notes: ["A": hubNote("A", revision: 500)], catalog: "C1", deletedRevisions: ["B": 400])
        let rebuilt = HubNoteList(notes: [], revision: 900, catalog: "C2")
        XCTAssertTrue(state.apply(rebuilt, after: 500))
        XCTAssertEqual(state, HubNoteSyncState(catalog: "C2"))

        XCTAssertFalse(
            state.apply(HubNoteList(notes: [hubNote("B", revision: 3)], revision: 900, catalog: "C2"), after: 0))
        XCTAssertEqual(Array(state.notes.keys), ["B"])
        XCTAssertEqual(state.revision, 900)
        XCTAssertEqual(state.catalog, "C2")
    }

    func testSameCatalogFullFetchDropsAbsentNotesAndTombstones() {
        var state = HubNoteSyncState(
            revision: 10,
            notes: ["A": hubNote("A", revision: 1), "B": hubNote("B", revision: 2)],
            catalog: "C1",
            deletedRevisions: ["OLD": 5])

        XCTAssertFalse(
            state.apply(
                HubNoteList(notes: [hubNote("A", revision: 1), hubNote("C", revision: 12)], revision: 12, catalog: "C1"),
                after: 0))
        XCTAssertEqual(Set(state.notes.keys), ["A", "C"])
        XCTAssertEqual(state.revision, 12)
        XCTAssertEqual(state.catalog, "C1")
        XCTAssertTrue(state.deletedRevisions.isEmpty)
    }

    func testSameCatalogMultiPageFullFetchReplacesWithoutDroppingEarlierPages() {
        var state = HubNoteSyncState(
            revision: 10,
            notes: ["STALE": hubNote("STALE", revision: 1)],
            catalog: "C1",
            deletedRevisions: ["OLD": 3])

        let page1 = HubNoteList(
            notes: [hubNote("A", revision: 2), hubNote("B", revision: 4)], revision: 9, catalog: "C1")
        XCTAssertTrue(state.apply(page1, after: 0, limit: 2))
        XCTAssertEqual(Set(state.notes.keys), ["A", "B"])
        XCTAssertEqual(state.revision, 4)
        XCTAssertTrue(state.deletedRevisions.isEmpty)

        let page2 = HubNoteList(notes: [hubNote("C", revision: 9)], revision: 9, catalog: "C1")
        XCTAssertFalse(state.apply(page2, after: 4, limit: 2))
        XCTAssertEqual(Set(state.notes.keys), ["A", "B", "C"])
        XCTAssertEqual(state.revision, 9)
    }

    func testLegacyCacheWithoutDeletedRevisionsDecodes() throws {
        let old = try JSONDecoder().decode(
            HubNoteSyncState.self, from: json(#"{"revision":4,"notes":{},"catalog":"C1"}"#))
        XCTAssertEqual(old, HubNoteSyncState(revision: 4, notes: [:], catalog: "C1"))
    }
}

final class NoteSummaryTests: XCTestCase {
    func testMergesHubAndPendingMutations() {
        let t1 = "2026-12-17T10:00:00Z"
        let t2 = "2026-12-17T11:00:00Z"
        let t3 = "2026-12-17T12:00:00Z"
        let t4 = "2026-12-17T13:00:00Z"

        let hubNotes = [
            hubNote(
                "H1", revision: 1, title: "Mac note", body: "Original body", preview: "Original body",
                created: t1, updated: t1, device: mac),
            hubNote(
                "H2", revision: 2, title: "To edit", body: "Old text", preview: "Old text",
                created: t1, updated: t2, device: mac),
            hubNote("H3", revision: 3, title: "To delete", body: "Bye", created: t1, updated: t2, device: phone),
            hubNote("H4", revision: 4, title: nil, body: "", created: t1, updated: t2, device: phone, deleted: true),
        ]

        let pending: [String: PendingNoteMutation] = [
            "H2": .upsert(
                id: "H2", title: nil, body: "  \nUpdated line\nMore", created: utcDate(t3),
                updated: utcDate(t3), device: phone),
            "H3": .delete(id: "H3", updated: utcDate(t3)),
            "LOCAL": .upsert(
                id: "LOCAL", title: "  Offline draft  ", body: "Quick thought", created: utcDate(t4),
                updated: utcDate(t4), device: phone, failure: "Hub unreachable"),
        ]

        let rows = NoteSummary.merge(hub: hubNotes, pending: pending, thisDevice: "PHONE")
        XCTAssertEqual(rows.map(\.id), ["LOCAL", "H2", "H1"])

        // New local failed note.
        XCTAssertEqual(rows[0].title, "Offline draft")
        XCTAssertEqual(rows[0].displayTitle, "Offline draft")
        XCTAssertEqual(rows[0].preview, "Quick thought")
        XCTAssertEqual(rows[0].source, .iphone)
        XCTAssertNil(rows[0].deviceName)
        XCTAssertEqual(rows[0].deviceDescription, "this iPhone")
        XCTAssertEqual(rows[0].syncState, .failed("Hub unreachable"))
        XCTAssertTrue(rows[0].searchText.contains("offline draft"))
        XCTAssertTrue(rows[0].searchText.contains("quick thought"))

        // Pending edit preserves hub createdAt & creating device, updates content & title fallback.
        XCTAssertNil(rows[1].title)
        XCTAssertEqual(rows[1].displayTitle, "Updated line")
        XCTAssertEqual(rows[1].preview, "Updated line More")
        XCTAssertEqual(rows[1].createdAt, utcDate(t1))
        XCTAssertEqual(rows[1].updatedAt, utcDate(t3))
        XCTAssertEqual(rows[1].source, .mac)
        XCTAssertEqual(rows[1].deviceName, "MacBook Pro")
        XCTAssertEqual(rows[1].deviceDescription, "MacBook Pro")
        XCTAssertEqual(rows[1].syncState, .pending)

        // Synced hub note.
        XCTAssertEqual(rows[2].title, "Mac note")
        XCTAssertEqual(rows[2].syncState, .synced)
        XCTAssertEqual(rows[2].deviceDescription, "MacBook Pro")
    }

    func testDeletedConflictMapsToConflictSyncState() {
        let t1 = utcDate("2026-12-17T10:00:00Z")
        let t2 = utcDate("2026-12-17T11:00:00Z")
        let pending: [String: PendingNoteMutation] = [
            "C1": .upsert(
                id: "C1", title: "Edited", body: "My preserved text", created: t1, updated: t2, device: phone,
                isNew: false, failure: "Deleted on another device.", deletedConflict: true),
            "C2": .upsert(
                id: "C2", title: nil, body: "Default message", created: t1, updated: t1, device: phone,
                isNew: false, failure: nil, deletedConflict: true),
        ]

        let rows = NoteSummary.merge(hub: [], pending: pending, thisDevice: "PHONE")
        XCTAssertEqual(rows.map(\.id), ["C1", "C2"])
        XCTAssertEqual(rows[0].syncState, .conflict("Deleted on another device."))
        XCTAssertEqual(rows[0].body, "My preserved text")
        XCTAssertEqual(rows[1].syncState, .conflict("Deleted on another device."))
    }

    func testDisplayTitleAndDeviceDescriptionFallbacks() {
        let unnamedMac = HubDevice(id: "M2", name: "", kind: "mac")
        let empty = NoteSummary.merge(
            hub: [hubNote("E", revision: 1, title: nil, body: "  \n ", device: unnamedMac)],
            pending: [:])
        XCTAssertEqual(empty[0].displayTitle, "Untitled Note")
        XCTAssertEqual(empty[0].deviceDescription, "a Mac")
    }

    func testSortsByUpdatedAtThenCreatedAtThenID() {
        let t1 = "2026-12-17T10:00:00Z"
        let t2 = "2026-12-17T11:00:00Z"
        let rows = NoteSummary.merge(
            hub: [
                hubNote("B", revision: 1, created: t1, updated: t2),
                hubNote("A", revision: 2, created: t1, updated: t2),
                hubNote("C", revision: 3, created: t2, updated: t2),
            ], pending: [:])
        XCTAssertEqual(rows.map(\.id), ["C", "A", "B"])
    }

    func testGroupsByUpdatedDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = utcDate("2026-12-17T18:00:00Z")

        func row(_ id: String, updated iso: String) -> NoteSummary {
            NoteSummary(
                id: id, title: nil, body: id, preview: id, createdAt: utcDate("2025-01-01T00:00:00Z"),
                updatedAt: utcDate(iso), source: .iphone, deviceName: nil, syncState: .synced, searchText: "")
        }

        let groups = NoteDayGroup.group(
            [
                row("1", updated: "2026-12-17T15:00:00Z"),
                row("2", updated: "2026-12-17T09:00:00Z"),
                row("3", updated: "2026-12-16T09:00:00Z"),
                row("4", updated: "2026-12-10T09:00:00Z"),
                row("5", updated: "2025-11-01T09:00:00Z"),
            ], now: now, calendar: calendar)

        XCTAssertEqual(groups.map(\.notes.count), [2, 1, 1, 1])
        XCTAssertEqual(Array(groups.map(\.title).prefix(2)), ["Today", "Yesterday"])
        XCTAssertTrue(groups[2].title.contains("December 10"))
        XCTAssertTrue(groups[3].title.contains("2025"))
    }
}
