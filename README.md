# Cairn

Zig HTTP REST API, MIME parser, and embedded single-page Web UI built on top of a local **Neverest** `pimdir` store (`~/.local/state/neverest`).

- **Reads** query `pimdir.db` via `sqlite3 -json` (with `.timeout 5000` and `PRAGMA query_only = ON`) and parse raw RFC 5322 email blobs directly from `objects/` using `src/mime.zig`.
- **Writes** are never applied to `pimdir.db` directly; they are staged into Neverest's `queue` table via `himalaya --json` and pushed/applied by `neverest --json sync` (with credentials managed in macOS Keychain).
- **Pending flags** from `queue` (`action = 'set-flags'`) are replayed in `id ASC` order so `/accounts`, `/mailboxes`, `/emails`, and `/emails/{id}` stay consistent across page reloads before Sync.

## Prerequisites

- Zig `0.17.1`
- `sqlite3` (CLI, built-in on macOS)
- `neverest` (configured with `~/.local/state/neverest`)
- `himalaya` (configured with the `pimdir` backend)

## Structure

- `src/root.zig` — Public library module (`cairn`) exporting `neverest`, `mime`, and `server`
- `src/neverest.zig` — Neverest `pimdir` store reader (read-only SQLite + `objects/` blob loader + `queue` flag overlay & detail enrichment), `himalaya` write queue wrappers, and `neverest sync` runner
- `src/mime.zig` — Pure Zig RFC 5322 / MIME parser (folded headers, RFC 2047 `Q`/`B` decoding, multipart traversal, `base64` / `quoted-printable`, attachment metadata)
- `src/server.zig` — Concurrent HTTP REST API server (`std.http.Server` with bounded worker threads, CSRF/Origin checks, non-loopback auth guard, keep-alive body draining)
- `src/ui.html` — Embedded single-page Web UI (account/mailbox switcher, global search, CSP-isolated HTML/text reader, Auto-read ON/OFF pill, Trash inline double-confirm, non-blocking Undo Toast, enriched Queue modal, Vim/Helix keyboard shortcuts including `Ctrl+h`/`Ctrl+l`)
- `src/main.zig` — Server executable configured via CLI flags or environment variables

## Build & Test

```sh
zig build
zig build test --summary all
```

## Run

```sh
zig build run
# Custom options:
zig build run -- --store ~/.local/state/neverest --host 127.0.0.1 --port 3579 --default-account gmail
```

Environment variables: `NEVEREST_STORE`, `HTTP_HOST`, `HTTP_PORT`, `DEFAULT_ACCOUNT`, `API_TOKEN`.
For security, binding to a non-loopback host (e.g. `0.0.0.0`) requires `--token` / `API_TOKEN`.

## Auth & CSRF Protection

- `GET /`, `GET /index.html`, and `GET /health` are always exempt from Bearer auth (so the Web UI shell can load and prompt for the token).
- When `--token` / `API_TOKEN` is set, all other endpoints require `Authorization: Bearer <token>`.
- Mutating routes (`POST` / `DELETE`) reject cross-origin `Origin` headers that do not match `Host`.
- JSON `POST` routes (`/flags`, `/move`) require `Content-Type: application/json`.

## Endpoints

All `/accounts/{name}/...` routes also accept `?account=<name>` on the non-prefixed path.

| Method | Path | Description |
| --- | --- | --- |
| `GET` | `/` (or `/index.html`) | Embedded single-page Web UI (exempt from Bearer auth) |
| `GET` | `/health` | Health check (exempt from Bearer auth) |
| `GET` | `/events` | Server-Sent Events stream driven by `kqueue` (macOS) / `inotify` (Linux) on `pimdir.db` & `-wal` |
| `GET` | `/accounts` | List accounts with mailbox/total/unread counts |
| `POST` | `/sync?account=<name>&queue_only=0` | Run `neverest --json [-a <name>] sync [--queue-only]` |
| `GET` | `/mailboxes?account=<name>` | List mailboxes with total and unread counts |
| `GET` | `/emails?account=<name>&mailbox=INBOX&limit=20&offset=0&q=<query>&scope=mailbox\|account\|all\|inboxes` | List/search email summaries globally across `pimdir.db` (`scope=inboxes` merges all accounts' `INBOX`) |
| `GET` | `/emails/{id}?account=<name>&mailbox=<mb>` | Read full parsed email (`?mailbox=` disambiguates multi-label Gmail IDs; returns `409` if ambiguous) |
| `POST` | `/accounts/{name}/emails/{id}/flags` | Stage flag changes via `himalaya pimdir flag add/remove` (`{"mailbox":"INBOX","add":["\\Seen"],"remove":[]}`) |
| `POST` | `/accounts/{name}/emails/{id}/move` | Stage message move via `himalaya message move` (`{"from":"INBOX","to":"Archive"}`) |
| `DELETE` | `/accounts/{name}/emails/{id}?mailbox=<mb>` | Stage message deletion (trash-first) via `himalaya message delete` (`?mailbox=` is required) |
| `POST` | `/accounts/{name}/send` | Queue outbound email via `himalaya pimdir message send` (`{"to","cc","subject","body","in_reply_to","references"}`) |
| `POST` | `/accounts/{name}/drafts` | Stage draft email in Drafts mailbox via `himalaya pimdir message add -f draft` (`to` is optional) |
| `GET` | `/accounts/{name}/queue` | List pending/parked/refused local writes with exact flag diffs, move targets, recipients & `has_body` |
| `GET` | `/accounts/{name}/queue/{row}` | Inspect the parsed headers/body of a queued send or draft email (accepts numeric row or himalaya handle) |
| `DELETE` | `/accounts/{name}/queue/{row}` | Cancel a queued/parked action via `himalaya pimdir queue cancel -y` |

## Limitations

- Not yet implemented: forwarding, attachment downloads, raw `.eml` export, bulk actions, and CJK legacy charset transcoding (ISO-8859-1 / Windows-1252 are converted to UTF-8; unknown invalid bytes fall back to `U+FFFD`).
- `src/mime.zig` extracts attachment metadata (`filename`, `content_type`, `size`) without returning binary payloads.

## License

Licensed under the [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) (`SPDX-License-Identifier: LicenseRef-MITNC-1.0`).
