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

- `src/root.zig` — Public library module (`cairn`) exporting `neverest`, `mime`, `watcher`, and `server`
- `src/neverest.zig` — Neverest `pimdir` store reader (read-only SQLite + `objects/` blob loader + `queue` flag overlay & detail enrichment), `himalaya` write queue wrappers, and `neverest sync` runner
- `src/mime.zig` — Pure Zig RFC 5322 / MIME parser (folded headers, RFC 2047 `Q`/`B` decoding, multipart traversal, `base64` / `quoted-printable`, attachment metadata)
- `src/watcher.zig` — Background `pimdir.db` / `pimdir.db-wal` file watcher (`kqueue` on macOS, `inotify` on Linux, stat fallback) and `EventHub` SSE broadcaster
- `src/server.zig` — Concurrent HTTP REST API server (`std.http.Server` with bounded worker threads, poll-based socket timeouts, SSE `/events` stream, CSRF/Origin checks, non-loopback auth guard, keep-alive body draining)
- `src/web/` — Split frontend assets embedded directly into the Zig binary with zero build tooling:
  - `src/web/index.html` — Page skeleton and modals
  - `src/web/styles.css` — Theme variables, desktop 3-pane layout, reader, modals, search popup, settings
  - `src/web/mobile.css` — Responsive mobile layout (`<= 720px`), slide-over drawer, swipe styles
  - `src/web/js/` — Ordered JS modules (`01-core.js` .. `09-settings-init.js`) comptime-joined into `/assets/app.js`
- `src/main.zig` — Server executable configured via CLI flags or environment variables
- `src/tests.zig` — Cross-module integration tests (SQLite store, MIME, HTTP server round-trip, `EventHub`, and embedded web asset checks)
- `macos/` — Native macOS desktop app wrapper (`CairnApp.swift`, `generate_icon.swift`, `build_app.sh`) built with Swift, AppKit, `WKWebView`, and `UserNotifications`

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

Environment variables: `NEVEREST_STORE`, `HTTP_HOST`, `HTTP_PORT`, `DEFAULT_ACCOUNT`, `API_TOKEN`, `XDG_CONFIG_HOME`.
For security, binding to a non-loopback host (e.g. `0.0.0.0`) requires `--token` / `API_TOKEN`.

## Desktop App (macOS)

Cairn includes a lightweight native macOS desktop app (`zig-out/Cairn.app`, ~2.2 MB) built with Swift + AppKit + `WKWebView` and bundling the ReleaseSafe `cairn-server` binary.

### Build & Install

```sh
./macos/build_app.sh
open zig-out/Cairn.app
# Optional: install into /Applications
cp -R zig-out/Cairn.app /Applications/
```

### Features

- **Native notifications & Dock badge**: Connects to `/events` (SSE) and checks `/emails?scope=inboxes` for new unread emails. Uses `UNUserNotificationCenter` to deliver macOS banners (sender, account, subject) and updates the Dock unread badge. Clicking a notification activates Cairn and opens that email directly. Test anytime via **Cairn → Send Test Notification** (if blocked, enable in **System Settings → Notifications → Cairn**).
- **Single-click launch**: If a server is already running on `http://127.0.0.1:3579`, `Cairn.app` reuses it and leaves it running when you quit. Otherwise, `Cairn.app` launches its bundled `cairn-server` automatically (picking a free port if `3579` is busy) and stops it cleanly on `Cmd+Q`.
- **Standard macOS background behavior**: Closing the window (`✕` or `Cmd+W`) keeps `Cairn.app` running in the Dock so notifications and SSE monitoring stay active; clicking the Dock icon (or a notification) reopens the window. Only `Cmd+Q` (**Cairn → Quit Cairn**) terminates the app.
- **Optional menu bar icon**: Displays a monochrome template Cairn icon and live unread count in the macOS menu bar with quick actions (**Open Cairn**, **Sync Now**, **Send Test Notification**, **Quit Cairn**). Toggle anytime via **Cairn → Show Menu Bar Icon**, the menu bar item itself, or **Settings → Menu Bar Icon** inside `Cairn.app` (persisted in `UserDefaults`).
- **Native integration**: Standard `Edit`/`View`/`Window` menus (`Cmd+C`/`V`/`X`/`A`/`Z`, `Cmd+R`, zoom, full screen), window frame persistence, `Cmd+K` forwarded directly to the global search popup, and external links opened in your default browser.

### Keeping the Background Service Always Running (Optional)

If you want the HTTP server running persistently even when `Cairn.app` is closed (for example, to access Cairn from a phone on the LAN), run it via a macOS `launchd` LaunchAgent pointing at `zig-out/bin/cairn`:

```xml
<!-- ~/Library/LaunchAgents/com.cairn.server.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.cairn.server</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Users/YOU/Documents/email-tools/zig-out/bin/cairn</string>
    <string>--host</string><string>127.0.0.1</string>
    <string>--port</string><string>3579</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
```

Load with `launchctl load ~/Library/LaunchAgents/com.cairn.server.plist`. When binding to a non-loopback host for mobile access, also add `--token` / `API_TOKEN`.

> Note: macOS notifications depend on `Cairn.app` running so it can watch `/events` and receive new messages synced into `pimdir.db` (by `neverest sync`).

## Web & Mobile UI

- **Global Search Popup**: Press `Cmd+K`, `Ctrl+K`, or `/` (even inside the email body) to open the floating search modal with account/mailbox scope chips, live highlighted results, `↑`/`↓` navigation, `Enter` to open, and `Shift+Enter` to view all matches in the list.
- **Gmail Important Hidden**: `[Gmail]/Important` (and `Important` on the `gmail` account) is filtered out consistently across both backend API counts/listings and the UI sidebar. Other accounts' `Important` folders remain visible.
- **Mobile Layout (`<= 720px`)**: Single-pane list/reader navigation with `← Back`, browser history back support, slide-over sidebar drawer, full-screen modals (`Compose`, `Queue`, `Search`, `Help`), safe-area insets (`100dvh` + `viewport-fit=cover`), and `16px` inputs to prevent iOS auto-zoom.
- **Mobile Swipe Gestures**:
  - **Swipe left on email row** → Delete (confirms before deleting inside Trash).
  - **Swipe right on email row** → Archive (or toggle Read/Unread when already in Archive/All Mail).
  - **Left-edge swipe right on list** → Open drawer; **swipe left on drawer** → Close drawer.
  - **Left-edge swipe right on reader** → Back to list.

## Auth & CSRF Protection

- `GET /`, `GET /index.html`, `GET /assets/*`, and `GET /health` (and `HEAD` equivalents) are always exempt from Bearer auth (so the Web UI shell and assets can load and prompt for the token).
- When `--token` / `API_TOKEN` is set, all other endpoints require `Authorization: Bearer <token>` (or `?token=<token>` on `/events`).
- Mutating routes (`POST` / `DELETE`) reject cross-origin `Origin` headers that do not match `Host`.
- JSON `POST` routes (`/flags`, `/move`, `/send`, `/drafts`) require `Content-Type: application/json` (request body limit: `1 MiB`).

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

- Not yet implemented: attachment forwarding/downloads, raw `.eml` export, and bulk actions.
- Legacy charsets (ISO-8859-1 / Windows-1252 natively; GB2312 / GBK / GB18030 / Big5 / Shift_JIS / EUC-JP / EUC-KR / etc. via system `iconv`, toggleable with `-Diconv=false`) are converted to UTF-8; unknown invalid bytes fall back to `U+FFFD`.
- `src/mime.zig` extracts attachment metadata (`filename`, `content_type`, `size`) without returning binary payloads.

## License

Licensed under the [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) (`SPDX-License-Identifier: LicenseRef-MITNC-1.0`).
