# ADR-006 :: Manual notes

Last updated: `2026.12.17`

> People can write manual text notes alongside recorded meetings. Notes live
> inside the same Quill docs root (`<recordings>/notes/`) so everything stays in
> one archive, while remaining cleanly separate from recording sessions on disk,
> in the hub API, and in the UI.

## 1. Decision

- Manual notes live under `<recordings>/notes/`, alongside the timestamped
  recording session folders in `<recordings>`.
- Each note is a folder `<recordings>/notes/<yyyy.MM.dd-HHmm[-deviceTag]>/`
  containing:
  - `note.md`: the note's exact UTF-8 Markdown / plain text body;
  - `note.json`: metadata (`schema_version: 1`, `id`, `title`, `created`,
    `updated`, `device`).
- The hub indexes notes in a `notes` table in `hub.sqlite`, sharing the hub's
  single monotonic `revision` counter and `catalog_id` with `sessions`. As with
  sessions, the folders on disk are the source of truth and `reconcile()`
  rebuilds the catalog on startup.
- Clients create, update, delete, and sync notes through `/v1/notes`
  ([hub-api.md](../hub-api.md)). Deleting a note removes its folder on disk and
  leaves a tombstone row in `hub.sqlite` so incremental sync clients learn of
  the deletion.
- Clients generate each note's UUID locally, save changes to local storage
  immediately so writing works offline, and sync pending creates, edits, and
  deletes to the hub when reachable.
- On iPhone, Notes live in their own tab beside Recordings. On Mac, notes can
  be written and edited from the menu bar (**New note…** / **Notes…**) or the
  CLI (`quill note`).

## 2. Rationale

- **One Quill docs archive, clean separation.** Storing notes in
  `<recordings>/notes/` keeps all Quill content (transcripts and typed notes)
  under one directory for backup, search, and downstream tools, without mixing
  notes into recording folders or risking the transcription queue picking them
  up (`meta.json` identifies recordings; `notes/` has none).
- **Clean Markdown on disk.** Keeping metadata in `note.json` leaves `note.md`
  as pure UTF-8 text with no synthetic frontmatter. Edits made directly to
  `note.md` on the hub Mac are picked up on restart via a SHA-256 content hash
  and propagate to clients on the next sync.
- **Tombstones fit the existing sync model.** Because `hub.sqlite` already uses
  a hub-wide revision counter and a `catalog_id` that resets clients on full
  rebuild, marking deleted notes with `deleted = 1` in SQLite lets incremental
  clients drop deleted notes cleanly without keeping zombie folders on disk.
- **Offline-first writing.** Typing a quick note on an iPhone cannot wait for a
  Tailscale round trip. Saving locally first with a client-generated UUID makes
  editing instant and retries idempotent.

## 3. Design implications

- `"notes"` is reserved and cannot be used as a recording session folder name.
- `PUT /v1/notes/{id}` returns `409 already_deleted` if a note was deleted on
  the hub, preventing stale offline retries from resurrecting deleted notes.
- Older hubs without `/v1/notes` return 404; iOS treats that gracefully so
  recordings still sync while local notes wait until the hub is updated.
- Last-write-wins at the note level is sufficient for single-user notes across
  a user's own devices.

## 4. When to Revisit

Reconsider if collaborative multi-user editing or conflict merging is needed, or
if notes need rich attachments (images/files) beyond plain Markdown text.
