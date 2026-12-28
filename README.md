# Cairn

Zig HTTP REST API, MIME parser, and embedded single-page Web UI built on top of a local **Neverest** `pimdir` store (`~/.local/state/neverest`).

- **Reads** query `pimdir.db` using statically linked SQLite in read-only mode (with a 5-second busy timeout) and parse raw RFC 5322 email blobs directly from `objects/` using `src/mime.zig`.
- **Writes** are never applied to `pimdir.db` directly; they are staged into Neverest's `queue` table via `himalaya --json` and pushed/applied by `neverest --json sync` (with credentials managed in macOS Keychain).
- **Pending flags** from `queue` (`action = 'set-flags'`) are replayed in `id ASC` order so `/accounts`, `/mailboxes`, `/emails`, and `/emails/{id}` stay consistent across page reloads before Sync.

## Prerequisites

- Zig `0.17.1`
- Neverest and Himalaya account configuration (with the `pimdir` store at `~/.local/state/neverest`)
- Build tools: Bash, curl, tar, unzip, file, and SHA-256 checksum utility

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
node --test src/web/tests/state.test.cjs
# macOS native logic tests
swiftc macos/CairnBackendState.swift macos/tests/main.swift -o /tmp/cairn-native-tests
/tmp/cairn-native-tests
```

Every build embeds Neverest v1.0.0 and Himalaya v3.0.0 from pinned official release archives for the target architecture (ARM64 or x86_64 on macOS and Linux). The first build downloads and verifies their SHA-256 digests; Zig caches the extracted executables. Override either source with `-Dembedded-neverest=/path/to/neverest` or `-Dembedded-himalaya=/path/to/himalaya`. The resulting single binary invokes the embedded programs without requiring either CLI on PATH. SQLite 3.53.4 is also compiled from its pinned official amalgamation into Cairn, including for cross-compilation and tests.

## Run

```sh
zig build run
# Custom options:
zig build run -- --store ~/.local/state/neverest --host 127.0.0.1 --port 3579 --default-account gmail
```

Environment variables: `NEVEREST_STORE`, `HTTP_HOST`, `HTTP_PORT`, `HTTP_ALLOWED_HOSTS`, `DEFAULT_ACCOUNT`, `API_TOKEN`, `XDG_CONFIG_HOME`.

Cairn and the macOS App share the persistent API token at `$XDG_CONFIG_HOME/cairn/api-token` (default: `~/.config/cairn/api-token`). The first launch creates the file with owner-only permissions. The CLI uses `--token` first, then a nonempty `API_TOKEN`, then the saved token. Pass `--token ""` to explicitly disable authentication on loopback without reverse-proxy hosts.

Binding to a non-loopback host (e.g. `0.0.0.0`) requires an API token. Loopback listeners reject non-local HTTP Host headers by default. For a trusted reverse proxy, configure `--allowed-hosts mail.example.com` (or `HTTP_ALLOWED_HOSTS=mail.example.com`). Preserve the public Host header so same-origin requests continue to work.

### Storage and Configuration Directories

A complete Cairn installation uses four persistent directories by default on Linux and macOS. The embedded Neverest and Himalaya executables share one local mail store.

| Default directory | Contents | Purpose |
| --- | --- | --- |
| `~/.config/cairn/` | `api-token` | Persistent API authentication shared by the server and macOS App. Cairn creates this file automatically with permissions `0600`. |
| `~/.config/neverest/` | `config.toml` | Neverest account configuration, including remote mail servers, authentication and sync settings. |
| `~/.config/himalaya/` | `config.toml` | Himalaya account configuration, sender identity and the local pimdir backend used for queued mail operations. |
| `~/.local/state/neverest/` | `pimdir.db`, `objects/` and other Neverest-managed files | Shared mail database, message bodies, local drafts, queued changes and synchronization state. |

The mail store may also contain SQLite sidecar files (`pimdir.db-wal`, `pimdir.db-shm`), index files, lock files and the `local/` directory. Keep the entire store together so that its database, queued operations and message objects stay consistent. Account credentials are managed by the authentication methods configured in Neverest.

To use a custom layout, set an absolute `XDG_CONFIG_HOME` for the three configuration directories. The account config lookup checks `$XDG_CONFIG_HOME/<tool>/config.toml` first and falls back to `~/.config/<tool>/config.toml` when the file is missing. Set `--store <path>` or `NEVEREST_STORE` to override the mail store. Cairn's default mail store is fixed at `~/.local/state/neverest`, regardless of `XDG_STATE_HOME`.

For each account, both tools must use the same store path and account name as Cairn. For example, include the following settings in the existing account configurations.

`~/.config/neverest/config.toml`

```toml
[accounts.gmail]
store.root = "~/.local/state/neverest"
```

`~/.config/himalaya/config.toml`

```toml
[accounts.gmail]
email = "you@example.com"
pimdir.root = "~/.local/state/neverest"
pimdir.account = "gmail"
```

Cairn checks the resolved paths before invoking either tool. Dotted keys and account subtables are supported.

To print the effective API token and exit without starting the server, run either command.

```sh
cairn --print-token
# When running from the source checkout:
./zig-out/bin/cairn --print-token
```

This command follows the same token precedence as server startup and creates the persistent token on first use. It automatically honors `XDG_CONFIG_HOME` and prints the token to standard output followed by a newline.

The Web UI remembers tokens entered in a browser using per-origin local storage. Use **Settings → API Token → Reset** to clear the browser's saved token. Cairn.app reads the shared token file on startup and supplies the token to its Web UI.

Additional automatically managed storage includes the following.

- **Temporary executables:** `$TMPDIR/cairn-tools-<random>/` (fallback: `/tmp`) holds the extracted Neverest and Himalaya binaries during execution. The macOS App creates its own temporary `cairn-server-<UUID>/` directory for these files and `server.log`.
- **macOS preferences:** `~/Library/Preferences/com.cairn.desktop.plist` stores native preferences, including the allowed HTTP hosts, menu bar icon and window frame.
- **Web UI data:** The browser or macOS WebKit manages local storage for themes, layout, saved browser tokens and compose autosaves. On macOS this includes `~/Library/WebKit/com.cairn.desktop/` and system-managed cache and HTTP storage directories.

## Desktop App (macOS)

Cairn includes a native macOS desktop app (`zig-out/Cairn.app`) built with Swift + AppKit + `WKWebView` and bundling a single ReleaseSafe `cairn-server` binary with embedded Neverest and Himalaya executables.

### Build & Install

GitHub releases include separate Apple Silicon and Intel macOS App ZIP archives. Extract the archive for your architecture to install `Cairn.app`. The app requires macOS 14 or later.

```sh
./macos/build_app.sh
open zig-out/Cairn.app
# Optional: install into /Applications
cp -R zig-out/Cairn.app /Applications/
```

The desktop build uses the same pinned CLI binaries as `zig build`. Set `NEVEREST_BIN` and `HIMALAYA_BIN` when building to override the sources. The resulting app extracts these tools into a private temporary directory at launch and invokes them by absolute path. No Nix installation or CLI packages are needed at runtime. Existing Neverest and Himalaya account configuration, mail store, and credentials are still used.

For a reverse proxy serving Cairn.app, open **Cairn → Remote Access…**, enter the public hostname and restart the app. The **Copy API Token** menu item copies the token for browser sign-in. The app generates a token once and reuses it across restarts and updates. It is stored at `$XDG_CONFIG_HOME/cairn/api-token` (default `~/.config/cairn/api-token`) with permissions `0600`.

### Features

- **Native notifications & Dock badge**: Connects to `/events` (SSE) and checks `/emails?scope=inboxes` for new unread emails. Uses `UNUserNotificationCenter` to deliver macOS banners (sender, account, subject) and updates the Dock unread badge. Clicking a notification activates Cairn and opens that email directly. Test anytime via **Cairn → Send Test Notification** (if blocked, enable in **System Settings → Notifications → Cairn**).
- **Single-click launch**: `Cairn.app` launches and supervises its bundled `cairn-server` automatically, using a free port if `3579` is busy and reusing its private API token. It checks the backend protocol before loading and retries unexpected process exits. The app stops its server on `Cmd+Q`.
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

Load with `launchctl load ~/Library/LaunchAgents/com.cairn.server.plist`. The server uses the shared API token file by default.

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
- All other endpoints require `Authorization: Bearer <token>` (or `?token=<token>` on `/events`) by default.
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
| `POST` | `/sync?account=<name>&queue_only=0` | Run sync; use `queue_only=1` to apply the local queue, or `intents_only=1` to process queued intents. JSON includes `ok`, `exit_code`, `status`, `report` and `events`. |
| `GET` | `/mailboxes?account=<name>` | List mailboxes with total and unread counts |
| `GET` | `/emails?account=<name>&mailbox=INBOX&limit=20&offset=0&q=<query>&scope=mailbox\|account\|all\|inboxes` | List/search email summaries globally across `pimdir.db` (`scope=inboxes` merges all accounts' `INBOX`) |
| `GET` | `/emails/{id}?account=<name>&mailbox=<mb>` | Read full parsed email (`?mailbox=` disambiguates multi-label Gmail IDs; returns `409` if ambiguous) |
| `POST` | `/accounts/{name}/emails/{id}/flags` | Stage flag changes via `himalaya pimdir flag add/remove` (`{"mailbox":"INBOX","add":["\\Seen"],"remove":[]}`) |
| `POST` | `/accounts/{name}/emails/{id}/move` | Stage message move via `himalaya -b pimdir message move` (`{"from":"INBOX","to":"Archive"}`) |
| `DELETE` | `/accounts/{name}/emails/{id}?mailbox=<mb>` | Stage message deletion (trash-first) via `himalaya -b pimdir message delete` (`?mailbox=` is required) |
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
