# Cairn

Zig HTTP REST API, MIME parser, and embedded single-page Web UI built on top of a local **Neverest** `pimdir` store (`~/.local/state/neverest`). Cairn supports email, synchronized contacts, and calendar browsing.

- **Reads** query `pimdir.db` using statically linked SQLite in read-only mode (with a 5-second busy timeout) and parse raw RFC 5322 email blobs directly from `objects/` using `src/mime.zig`.
- **Writes** are never applied to `pimdir.db` directly; they are staged into Neverest's `queue` table via `himalaya --json` and pushed/applied by `neverest --json sync` (with credentials managed in macOS Keychain).
- **Pending flags** from `queue` (`action = 'set-flags'`) are replayed in `id ASC` order so `/accounts`, `/mailboxes`, `/emails`, and `/emails/{id}` stay consistent across page reloads before Sync.

## Prerequisites

- Zig `0.17.1`
- Mail account credentials (Gmail and iCloud app passwords, or a registered Google or Microsoft OAuth client)
- Build tools: Bash, curl, tar, unzip, file, Git, patch, and a SHA-256 checksum utility
- Rust and Cargo for the patched Neverest build. Install the corresponding Rust target with `rustup target add <target>` when cross-compiling (`aarch64-unknown-linux-musl`, `x86_64-unknown-linux-musl`, `aarch64-apple-darwin` or `x86_64-apple-darwin`). A compatible prebuilt Neverest may be supplied with `-Dembedded-neverest` instead.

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
- `macos/` — Native macOS desktop app sources (`CairnApp.swift`, `CairnBackendState.swift`, `generate_icon.swift`) built directly by `build.zig` with Swift, AppKit, `WKWebView`, and `UserNotifications`

## Build & Test

```sh
zig build                # on native macOS, also bundles zig-out/Cairn.app
zig build -Dmacos-app=false
zig build app
zig build test --summary all
node --test src/web/tests/state.test.cjs
# macOS native logic tests
swiftc macos/CairnBackendState.swift macos/tests/main.swift -o /tmp/cairn-native-tests
/tmp/cairn-native-tests
```

Every build embeds Neverest v1.0.0 with Cairn's [pull-only patch](tools/patches/neverest-pull-only.patch), Himalaya v3.0.0 and Carillon v1.0.0 for the target architecture (ARM64 or x86_64 on macOS and Linux). Neverest is built from the pinned upstream commit with Cargo's locked dependencies. Himalaya and Carillon come from their SHA-256-verified official release archives. Zig caches all three executables. Overrides are available through `-Dembedded-neverest=/path/to/neverest`, `-Dembedded-himalaya=/path/to/himalaya`, and `-Dembedded-carillon=/path/to/carillon`. The Neverest override must support `sync --pull-only`. The resulting single binary works without Rust, Nix or the CLI programs installed at runtime. SQLite 3.53.4 is also compiled from its pinned official amalgamation into Cairn.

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

A complete Cairn installation uses five persistent directories by default on Linux and macOS. The embedded Neverest and Himalaya executables share one local mail store.

| Default directory | Contents | Purpose |
| --- | --- | --- |
| `~/.config/cairn/` | `api-token`, `config.json`, `accounts.local.json`, optional `credentials/` | Shared API token and declarative or locally initialized accounts. Fallback credential files use permissions `0600`. |
| `~/.config/neverest/` | `config.toml`, generated `cairn.toml` | Neverest account configuration, including remote mail servers, authentication and sync settings. |
| `~/.config/himalaya/` | `config.toml`, generated `cairn.toml` | Himalaya account configuration, sender identity and the local pimdir backend used for queued mail operations. |
| `~/.config/carillon/` | `config.toml`, generated `cairn.toml` | IMAP and Graph background mailbox watcher configuration. |
| `~/.local/state/neverest/` | `pimdir.db`, `objects/` and other Neverest-managed files | Shared mail, contact and calendar data, message bodies, local drafts, queued changes and synchronization state. |

The mail store may also contain SQLite sidecar files (`pimdir.db-wal`, `pimdir.db-shm`), index files, lock files and the `local/` directory. Keep the entire store together so that its database, queued operations and message objects stay consistent. Account credentials are managed by the authentication methods configured in Neverest.

To use a custom layout, set an absolute `XDG_CONFIG_HOME` for the four configuration directories. Cairn's own directory (`api-token`, `config.json`, `accounts.local.json`, and `credentials/`) strictly uses `$XDG_CONFIG_HOME/cairn/` when `XDG_CONFIG_HOME` is absolute (otherwise `~/.config/cairn/`). For Neverest, Himalaya and Carillon, the account config lookup checks `$XDG_CONFIG_HOME/<tool>/config.toml` first and falls back to `~/.config/<tool>/config.toml` when the file is missing. Set `--store <path>` or `NEVEREST_STORE` to override the mail store. Cairn's default mail store is fixed at `~/.local/state/neverest`, regardless of `XDG_STATE_HOME`.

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

### Account Setup

On first launch, Cairn opens **Set up email account**. Choose a provider and enter the primary login email address. Gmail and iCloud accept app passwords. iCloud uses the local part of the primary address for IMAP login, the complete primary address for SMTP login, and an optional **Send as** address for the message sender. Use an alias or custom-domain address authorized by iCloud.

Gmail also supports OAuth sign-in. Outlook.com and Microsoft 365 accounts use OAuth and Microsoft Graph for mail, sending, contacts and calendars.

Cairn generates the Neverest provider settings and Himalaya's pimdir account and mailbox aliases, initializes the shared store with Neverest, and declares the mailboxes. A freshly added first account begins its initial mail synchronization automatically. Existing accounts can be added or initialized through **Settings → Accounts**.

The UI stores account definitions in `~/.config/cairn/accounts.local.json` and saves app passwords using the platform's credential store.

- macOS uses the default Keychain (normally the login Keychain) through Security.framework. Neverest retrieves the password with `/usr/bin/security find-generic-password`.
- Linux uses the desktop Secret Service through `secret-tool` (from libsecret) when available. On systems without a Secret Service, Cairn saves passwords in individual owner-only files under `~/.config/cairn/credentials/`. Locked or inaccessible keyrings produce a setup error.

Cairn combines saved definitions with the optional declarative `config.json` and generates `cairn.toml` for each embedded CLI. Generated Neverest configuration stores password retrieval commands for its authenticated sources. Existing `config.toml` files, including Nix-managed symlinks, are loaded first and the generated file second.

### Contacts and Calendar

Open **Contacts** or **Calendar** in the sidebar to browse synchronized address books and calendar items. Choose a configured account and select **Sync account** to initialize or synchronize it using Neverest. The account sync includes all its configured sources, and the engine owns the shared queue and conflict handling. Both the web UI and the macOS App browse the same offline store. Contacts include names, email addresses, phone numbers and other vCard fields. Calendar items include event and task details, time zones, recurring series and recurrence exceptions. This initial interface provides local browsing of synced records and account synchronization.

When setting up an iCloud account, select **Sync iCloud Contacts** and/or **Sync iCloud Calendar** to reuse the app-specific password for CardDAV and CalDAV. In existing declarative iCloud accounts, add the following fields to the account definition.

```nix
sync_contacts = true;
sync_calendar = true;
```

Cairn generates CardDAV configuration for `https://contacts.icloud.com/` and CalDAV for `https://caldav.icloud.com/`. Authentication uses the primary iCloud login address and the existing password retrieval command.

Google Contacts and Calendar require OAuth access tokens. Cairn can manage these tokens through its OAuth sign-in flow (see below). The declarative account can also use existing commands that return refreshed access tokens. Neverest uses the Google People and Google Calendar APIs with the corresponding authorization scopes.

```nix
contacts_token_command = "/path/to/contacts-token-helper";
calendar_token_command = "/path/to/calendar-token-helper";
```

Existing Neverest CardDAV, CalDAV, Google People and Google Calendar sources in `config.toml` also appear in the Contacts and Calendar views. Configure any other DAV server directly there.

The authenticated HTTP API provides `GET /pim` for configured accounts and collections, `GET /pim/contacts` and `GET /pim/calendar` for paginated lists (`collection`, `q`, `limit`, `offset`), and `GET /pim/{contacts|calendar}/{id}` for the corresponding original vCard or iCalendar data. `POST /pim/sync` accepts a JSON object with an `account` name and returns the normal sync status.

### OAuth and Outlook

In **Account Setup**, select Gmail with **OAuth sign-in**, or select **Outlook / Microsoft 365**. Enter a registered OAuth client ID and its secret if required, or leave those fields empty to use Cairn's declarative client settings. Select the optional contact and calendar permissions, start OAuth, and open the authorization page in the system browser. Cairn validates the returned account identity and completes setup after the callback.

Register your own OAuth application with the provider.

- **Google:** Create an OAuth desktop client for local use and enable the Gmail, People and Calendar APIs as needed. The default callback for port 3579 is `http://127.0.0.1:3579/oauth/callback`. For remote access, use a registered web application client and its exact HTTPS callback URI.
- **Microsoft:** Register an application supporting your desired account types (personal Outlook.com accounts and/or Microsoft Entra organizations). Configure a public mobile/desktop client for the loopback callback `http://localhost:3579/oauth/callback`. Add delegated Graph permissions `User.Read`, `Mail.ReadWrite`, `Mail.Send`, and optionally `Contacts.ReadWrite` and `Calendars.ReadWrite`. Cairn requests `offline_access` for refresh tokens. An HTTPS web callback requires a corresponding web client registration and its client secret.

The callback defaults to the actual Cairn listening port. For a reverse proxy, set the exact registered `redirect_uri` to `https://your-host/oauth/callback` and add the hostname to Cairn's allowed hosts. OAuth authorization uses PKCE and single-use state. The callback is accessible to the provider without Cairn's API token; initiating and polling an authorization require the API token.

The platform Keychain or Secret Service holds a per-account encryption key (services `com.cairn.oauth.google.key` and `com.cairn.oauth.microsoft.key`). The authenticated-encrypted OAuth record is atomically saved under `$XDG_CONFIG_HOME/cairn/credentials/oauth-*.token`. Linux without an available secret service uses an owner-only fallback file. Cairn's embedded CLIs obtain fresh access tokens via its own `--oauth-token <gmail|outlook> <email>` helper. Refresh token rotation and concurrent refreshes are handled automatically.

Gmail OAuth preserves its existing IMAP collection IDs. Outlook uses the Microsoft Graph backend; Neverest discovers its folders, sends mail via Graph and optionally synchronizes contacts and calendars.

Declare OAuth clients and accounts in Home Manager using the existing `cairn/config.json` definition.

```nix
oauth_clients = {
  google = {
    client_id = "your-google-oauth-client-id";
    client_secret_keyring = {
      service = "cairn-google-oauth-client";
      account = "client-secret";
    };
    # redirect_uri = "https://mail.example.com/oauth/callback";
  };
  microsoft = {
    client_id = "your-entra-application-client-id";
    # redirect_uri = "https://mail.example.com/oauth/callback";
  };
};
accounts = [
  {
    name = "gmail";
    provider = "gmail";
    email = "you@gmail.com";
    oauth = true;
    sync_contacts = true;
    sync_calendar = true;
    default = true;
  }
  {
    name = "outlook";
    provider = "outlook";
    email = "you@outlook.com";
    oauth = true;
    sync_contacts = true;
    sync_calendar = true;
  }
];
```

Client secrets may also be supplied by `client_secret_command`. Keep secret values outside the Nix store. A Gmail declaration can retain its existing `app_password_keyring` while enabling managed OAuth for contacts and calendar. Set `oauth = true` and remove the app-password source when switching Gmail mail itself to OAuth. Existing declarations can be authorized or reauthorized via **Settings → Accounts**. Restore the encrypted credential file together with its platform encryption key, or authorize the account on each machine.

An externally managed OAuth flow may instead set `oauth_token_command` to a program that prints a valid access token. For Outlook, the optional `outlook_folders` object specifies localized folder names (inbox, sent, drafts, trash, archive); Cairn discovers these names automatically when authorizing through Graph.

#### Declarative Nix / Home Manager configuration

Define accounts in `$XDG_CONFIG_HOME/cairn/config.json` (default `~/.config/cairn/config.json`). Cairn reads the file on startup, regenerates both CLI configuration files, and initializes declared accounts that have no local mailboxes. The shared store follows Cairn's `--store` / `NEVEREST_STORE` setting.

```nix
{
  xdg.configFile."cairn/config.json".text = builtins.toJSON {
    accounts = [
      {
        name = "gmail";
        provider = "gmail";
        email = "you@gmail.com";
        app_password_file = "/run/secrets/gmail-app-password";
        default = true;
      }
      {
        name = "icloud";
        provider = "icloud";
        email = "you@icloud.com";
        from_email = "you@example.com";
        sync_contacts = true;
        sync_calendar = true;
        app_password_keyring = {
          service = "himalaya-mail-password";
          account = "icloud";
        };
      }
    ];
  };
}
```

App-password accounts require one of these password sources. OAuth accounts use managed credentials or `oauth_token_command` as described above.

- `app_password_keyring` refers to an existing platform credential by its `service` and `account` identifiers. Cairn resolves the reference to a Keychain command on macOS or a `secret-tool lookup` command on Linux. The corresponding secret must exist in that machine's credential store. The keyring account identifier can differ from the email address.
- `app_password_file` is an absolute path to a secret file, such as a runtime secret managed by sops-nix. Neverest retrieves the password using a generated `cat` command.
- `app_password_command` is a custom command that prints the app password, executed by Neverest.

Keep the actual app password in the credential manager or runtime secret file so the Nix store contains only the secret reference. Account names are stable identifiers in the shared mail store, so retain the same names when moving the configuration between machines.

For example, the iCloud keyring reference above produces the following Neverest authentication settings on macOS.

```toml
[accounts.icloud]
imap.sasl.plain.password.command = "/usr/bin/security find-generic-password -s 'himalaya-mail-password' -a 'icloud' -w"
smtp.sasl.plain.password.command = "/usr/bin/security find-generic-password -s 'himalaya-mail-password' -a 'icloud' -w"
```

To print the effective API token and exit without starting the server, run either command.

```sh
cairn --print-token
# When running from the source checkout:
./zig-out/bin/cairn --print-token
```

This command follows the same token precedence as server startup and creates the persistent token on first use. It automatically honors `XDG_CONFIG_HOME` and prints the token to standard output followed by a newline.

The Web UI remembers tokens entered in a browser using per-origin local storage. Use **Settings → API Token → Reset** to clear the browser's saved token. Cairn.app reads the shared token file on startup and supplies the token to its Web UI.

Additional automatically managed storage includes the following.

- **Temporary executables:** `$TMPDIR/cairn-tools-<random>/` (fallback: `/tmp`) holds the extracted Neverest, Himalaya and Carillon binaries during execution. The macOS App creates its own temporary `cairn-server-<UUID>/` directory for these files and `server.log`.
- **macOS preferences:** `~/Library/Preferences/com.cairn.desktop.plist` stores native preferences, including the allowed HTTP hosts, menu bar icon and window frame.
- **Web UI data:** The browser or macOS WebKit manages local storage for themes, layout, saved browser tokens and compose autosaves. On macOS this includes `~/Library/WebKit/com.cairn.desktop/` and system-managed cache and HTTP storage directories.

### Background mail receiving

The embedded Carillon watcher uses IMAP IDLE for Gmail and iCloud and polls Outlook's Microsoft Graph inbox delta endpoint every 60 seconds. Connecting, reconnecting, or detecting a new message requests a Neverest `sync --pull-only` of the account's inbox. The actual collection role identifies the inbox, including localized Outlook folder names. New messages are downloaded to the shared store and the web UI and macOS App receive a refresh event. If another sync is running or a download needs a retry, the background pull stays pending until it can run again.

Background pulls leave the shared local action queue intact, and never send queued messages or push local changes such as read flags, moves and deletions. Pending and parked queue entries remain available for the normal **Sync** action. For OAuth accounts, automatic receiving uses the same token helper and refreshes credentials as needed.

## Desktop App (macOS)

Cairn includes a native macOS desktop app (`zig-out/Cairn.app`) built with Swift + AppKit + `WKWebView` and bundling a single ReleaseSafe `cairn-server` binary with embedded Neverest, Himalaya and Carillon executables.

### Build & Install

GitHub releases include separate Apple Silicon and Intel macOS App ZIP archives. Extract the archive for your architecture to install `Cairn.app`. The app requires macOS 14 or later.

```sh
zig build -Doptimize=ReleaseSafe
open zig-out/Cairn.app
# Optional: install into /Applications
cp -R zig-out/Cairn.app /Applications/
```

The desktop build uses the same pinned CLI binaries (`neverest`, `himalaya`, and `carillon`) as `zig build`. Pass `-Dembedded-neverest`, `-Dembedded-himalaya`, or `-Dembedded-carillon` to override any source. The resulting app extracts these tools into a private temporary directory at launch and invokes them by absolute path. No Nix installation or CLI packages are needed at runtime. Existing Cairn configuration, mail store, and credentials are still used.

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
    <string>/Users/YOU/Code/email-tools/zig-out/bin/cairn</string>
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
- **Remote email images**: When remote images are enabled, Cairn loads HTTP image URLs through its authenticated backend image proxy. This also works in HTTPS web sessions and the macOS App. HTTPS images load directly, and disabling remote images prevents proxy requests.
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
| `GET` | `/setup` | List configured accounts awaiting initialization and whether each account supports in-app password updates |
| `POST` | `/setup` | Check provider credentials and initialize an account (JSON: `{"provider":"gmail","email":"you@example.com","app_password":"…","from_email":null}`) |
| `POST` | `/setup/initialize` | Retry initialization for an existing configured account (JSON: `{"account":"gmail"}`) |
| `POST` | `/accounts/{name}/password` | Update an account's app password directly in the platform credential store (macOS Keychain / Linux Secret Service; never writes plaintext files). JSON: `{"password":"…"}`. Returns `{"account","saved","verified","store"}`. |
| `POST` | `/accounts/{name}/check` | Re-run Neverest's connection check for an existing account without re-entering the password. Returns `{"account","verified"}`. |
| `POST` | `/image-proxy` | Fetch a public remote HTTP(S) image for the mail reader (JSON: `{"url":"http://example.com/image.png"}`) |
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
