# Cairn

Zig HTTP REST API, MIME parser, and embedded single-page Web UI built on top of a local **Neverest** `pimdir` store (`~/.local/state/neverest`). Cairn supports email, synchronized contacts, and calendar browsing.

- **Reads** query `pimdir.db` using statically linked SQLite in read-only mode, with cancelable queries, a 5-second lock-wait budget, and pooled connections. Raw RFC 5322 email blobs are parsed directly from `objects/` using `src/mime.zig`.
- **Writes** are staged into Neverest's `queue` table by the native Zig Himalaya library and applied by the in-process Zig Neverest synchronization engine, with credentials managed by the platform credential store.
- **Pending flags** from `queue` (`action = 'set-flags'`) are replayed in `id ASC` order so `/accounts`, `/mailboxes`, `/emails`, and `/emails/{id}` stay consistent across page reloads before Sync.

## Prerequisites

- Zig `0.17.1`
- Mail account credentials (Gmail and iCloud app passwords, or a registered Google or Microsoft OAuth client)
- Bash, curl, unzip, and a SHA-256 checksum utility for fetching the pinned SQLite amalgamation

## Structure

- `src/root.zig` — Public library module (`cairn`) exporting `neverest`, `mime`, `watcher`, and `server`
- `src/neverest.zig` — `pimdir` store reader, local queue presentation and native Neverest/Himalaya integration
- `neverest/` — Zig synchronization library and optional standalone CLI
- `src/mime.zig` — Pure Zig RFC 5322 / MIME parser (folded headers, RFC 2047 `Q`/`B` decoding, multipart traversal, `base64` / `quoted-printable`, attachment metadata)
- `src/watcher.zig` — Cancelable `std.Io` task watching `pimdir.db` / `pimdir.db-wal` via `kqueue` on macOS or `inotify` on Linux, with a stat fallback and `EventHub` SSE broadcaster
- `carillon/` and `src/carillon.zig` — Native IMAP IDLE inbox monitoring for every provider, with an event-driven pull-only sync scheduler
- `src/server.zig` — Concurrent HTTP REST API server (`std.http.Server` with bounded `std.Io` connection tasks, cancelable socket timeouts, SSE `/events` stream, CSRF/Origin checks, non-loopback auth guard, keep-alive body draining)
- `src/web/` — Split frontend assets embedded directly into the Zig binary with zero build tooling:
  - `src/web/index.html` — Page skeleton and modals
  - `src/web/styles.css` — Theme variables, desktop 3-pane layout, reader, modals, search popup, settings
  - `src/web/mobile.css` — Responsive mobile layout (`<= 720px`), slide-over drawer, swipe styles
  - `src/web/js/` — Ordered JS modules (`01-core.js` .. `09-settings-init.js`) comptime-joined into `/assets/app.js`
- `src/main.zig` — Server executable configured via CLI flags or environment variables
- `src/tests.zig` — Cross-module integration tests (SQLite store, MIME, HTTP server round-trip, `EventHub`, and embedded web asset checks)
- `macos/` — Native macOS desktop app sources built directly by `build.zig` with Swift, AppKit, `WKWebView`, and `UserNotifications`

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

Every build compiles the Zig [Neverest](neverest/README.md), [Himalaya](himalaya/README.md), and [Carillon](carillon/README.md) libraries and SQLite 3.53.4 directly into Cairn for the selected architecture. The resulting single binary supports macOS and Linux without Rust, Nix or separately installed mail CLI programs.

Build the optional standalone native tools with `zig build neverest`, `zig build himalaya` or `zig build carillon`. Neverest and Himalaya read the same account configuration and use the same pimdir storage.

Native Neverest supports IMAP, Gmail REST and Outlook Graph mail synchronization, SMTP and provider-native submission, bidirectional Google People and Outlook contact synchronization, Google Calendar and Outlook calendar synchronization, and bidirectional CardDAV and CalDAV synchronization. IMAP UIDVALIDITY changes recover automatically when message identities can be established safely. Named sources can share an account and store while retaining distinct remote identities and credentials. `zig build test-neverest-e2e` exercises the synchronization library against isolated fake servers. See the [Neverest README](neverest/README.md) for the current provider capabilities.

### Isolated end-to-end test

Run the Zig end-to-end test using the bundled [io-pimdir 1.0.0 storage schema](neverest/src/schema/0001_init.sql):

```sh
zig build test-e2e
# For a CLI-only build:
zig build test-e2e -Dmacos-app=false
```

The build step compiles Cairn, the standalone Himalaya and Carillon CLIs, and the Zig test harness. The test uses the macOS app's bundled backend from the build cache by default on a free loopback port with temporary HOME, XDG directories and a generated API token. It exercises the following with disposable databases and fake credentials.

- API authorization, mail reading, flag changes, archive/trash, drafts, queued sends, cancellation and real Neverest offline queue processing.
- Native IMAP IDLE and reconnection, including a message arriving while the connection is down.
- Simultaneous IMAP IDLE notifications for Outlook and another IMAP account, with real Neverest Graph and IMAP synchronization preserving both local queues. The Graph fixture uses a loopback CONNECT proxy and its own temporary certificate authority.
- Concurrent queue updates, abrupt backend restart, rollback of an interrupted database transaction, and recovery of queued message bodies.
- On macOS, the real web application in a disposable WKWebView, with the native keyboard routing exercised using synthetic events in its own window.

The Zig unit tests also exercise implicit IMAP TLS, STARTTLS, certificate rejection, downgrade protection, expired OAuth credentials, separate Outlook Graph and IMAP token audiences, and rejected or unsupported IMAP IDLE. TLS fixtures require `openssl` and a system OpenSSL or LibreSSL library during testing. Test certificates are generated on demand and trusted only inside the fixture. The tests stop their process groups and remove the temporary directories when finished.

GitHub Actions runs `zig build test test-e2e -Doptimize=ReleaseSafe --summary all` on Linux, macOS ARM64 and macOS Intel on pushes and pull requests, and as part of the release jobs.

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

A complete Cairn installation uses two persistent directories by default on Linux and macOS. Neverest and Himalaya share one configuration and one local store.

| Default directory | Contents | Purpose |
| --- | --- | --- |
| `~/.config/cairn/` | `api-token`, `config.json`, `accounts.local.json`, optional `credentials/`, `himalaya/`, `carillon/` | Shared API token, declarative or locally initialized accounts, and native tool settings. Fallback credential files use permissions `0600`. |
| `~/.local/state/neverest/` | `pimdir.db`, `objects/` and other Neverest-managed files | Shared mail, contact and calendar data, message bodies, local drafts, queued changes and synchronization state. |

The mail store may also contain SQLite sidecar files (`pimdir.db-wal`, `pimdir.db-shm`), index files, lock files and the `local/` directory. Keep the entire store together so that its database, queued operations and message objects stay consistent. Account credentials are managed by the authentication methods configured in Neverest.

To use a custom layout, set an absolute `XDG_CONFIG_HOME`. Cairn uses `$XDG_CONFIG_HOME/cairn/` when it is absolute (otherwise `~/.config/cairn/`). Neverest and Himalaya both read `cairn/himalaya/config.toml` and the generated `cairn/himalaya/cairn.toml`, with the generated definitions taking precedence. Carillon reads its own watcher settings from `cairn/carillon/`. On first startup, Cairn privately imports legacy configuration, preserving the original files. Existing external Neverest settings are copied into `cairn/himalaya/legacy-neverest.toml` and, when no declarative account definitions supersede them, `legacy-neverest-managed.toml`. Both tools read these compatibility files before the shared configuration. Manage new accounts through Cairn's `config.json` or shared `config.toml`. Set `--store <path>` or `NEVEREST_STORE` to override the data directory. Cairn's default store is fixed at `~/.local/state/neverest`, regardless of `XDG_STATE_HOME`.

For each account, configure the store path and account name once in the shared file.

`~/.config/cairn/himalaya/config.toml`

```toml
[accounts.gmail]
email = "you@example.com"
pimdir.root = "~/.local/state/neverest"
pimdir.account = "gmail"
```

Cairn checks the resolved paths before synchronizing or staging mail operations. Dotted keys and account subtables are supported.
An account may set `mail.filter.since = "30d"`, a calendar date, or an RFC 3339 instant to limit mail hydration. The native Neverest command also accepts `sync --since` for a one-run override. Older stored messages remain available, and contact and calendar synchronization keeps its own coverage.

### Account Setup

On first launch, Cairn opens **Set up email account**. Choose a provider and enter the primary login email address. Gmail and iCloud accept app passwords. iCloud uses the local part of the primary address for IMAP login, the complete primary address for SMTP login, and an optional **Send as** address for the message sender. Use an alias or custom-domain address authorized by iCloud.

Gmail also supports OAuth sign-in. Outlook.com and Microsoft 365 accounts use OAuth and Microsoft Graph for mail, sending, contacts and calendars.

Cairn generates a shared Neverest and Himalaya account configuration containing remote provider settings, the pimdir account and mailbox aliases. It also generates Carillon's inbox watcher configuration from the same definition. It initializes the shared store and declares the mailboxes through the native synchronization library. A freshly added first account begins its initial mail synchronization automatically. Existing accounts can be added or initialized through **Settings → Accounts**.

The UI stores account definitions in `~/.config/cairn/accounts.local.json` and saves app passwords using the platform's credential store.

- macOS uses the default Keychain (normally the login Keychain) through Security.framework. Neverest retrieves the password with `/usr/bin/security find-generic-password`.
- Linux uses the desktop Secret Service through `secret-tool` (from libsecret) when available. On systems without a Secret Service, Cairn saves passwords in individual owner-only files under `~/.config/cairn/credentials/`. Locked or inaccessible keyrings produce a setup error.

Cairn combines saved definitions with the optional declarative `config.json` and writes the shared `himalaya/cairn.toml` and watcher `carillon/cairn.toml` inside Cairn's configuration directory. The shared configuration stores password retrieval commands for authenticated sources. Existing `config.toml` settings are loaded before the generated definition.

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
- **Microsoft:** Register an application supporting your desired account types (personal Outlook.com accounts and/or Microsoft Entra organizations). Configure a public mobile/desktop client for the loopback callback `http://localhost:3579/oauth/callback`. Add delegated Graph permissions `User.Read`, `Mail.ReadWrite`, `Mail.Send`, and optionally `Contacts.ReadWrite` and `Calendars.ReadWrite`. Also add the delegated Exchange Online `IMAP.AccessAsUser.All` permission (`https://outlook.office.com/IMAP.AccessAsUser.All`) and enable IMAP access for the mailbox. Cairn requests consent for both resources and `offline_access` for refresh tokens. An HTTPS web callback requires a corresponding web client registration and its client secret.

The callback defaults to the actual Cairn listening port. For a reverse proxy, set the exact registered `redirect_uri` to `https://your-host/oauth/callback` and add the hostname to Cairn's allowed hosts. OAuth authorization uses PKCE and single-use state. The callback is accessible to the provider without Cairn's API token; initiating and polling an authorization require the API token.

The platform Keychain or Secret Service holds a per-account encryption key (services `com.cairn.oauth.google.key` and `com.cairn.oauth.microsoft.key`). The authenticated-encrypted OAuth record is atomically saved under `$XDG_CONFIG_HOME/cairn/credentials/oauth-*.token`. Linux without an available secret service uses an owner-only fallback file. Neverest and the native Carillon watcher obtain fresh access tokens via Cairn's `--oauth-token <gmail|outlook|outlook-imap> <email>` helper. Outlook Graph and Exchange IMAP access tokens are cached separately and share a locked refresh record, so refresh token rotation and concurrent refreshes are handled automatically.

Gmail OAuth account setup preserves its existing IMAP collection IDs. Previously configured Gmail REST accounts can use the native Neverest connector through their shared `gmail.auth.token.command` and optional `gmail.user-id` settings. Gmail REST preserves the label-name collection IDs and history checkpoints. Outlook uses IMAP IDLE solely for incoming-mail notifications. Neverest discovers its folders, synchronizes mail, sends mail and optionally synchronizes contacts and calendars through Microsoft Graph. Existing Outlook OAuth accounts should be reauthorized in **Settings → Accounts** to grant the additional IMAP permission if it was not granted previously.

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

An externally managed OAuth flow may instead set `oauth_token_command` to a program that prints a valid access token. For Outlook, set `outlook_imap_token_command` to a separate program that prints an access token for Exchange IMAP if you want automatic receiving. A Graph-only external credential supports manual synchronization. The optional `outlook_folders` object specifies localized folder names (inbox, sent, drafts, trash, archive), which Cairn discovers automatically when authorizing through Graph.

#### Declarative Nix / Home Manager configuration

Define accounts in `$XDG_CONFIG_HOME/cairn/config.json` (default `~/.config/cairn/config.json`). Cairn reads the file on startup, regenerates the Neverest, Himalaya and Carillon configuration files, and initializes declared accounts that have no local mailboxes. The shared store follows Cairn's `--store` / `NEVEREST_STORE` setting.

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

- **Temporary runtime directory:** The macOS App creates a private `cairn-server-<UUID>/` directory for the backend's temporary files and `server.log`. Synchronization runs within the bundled `cairn-server` executable.
- **macOS preferences:** `~/Library/Preferences/com.cairn.desktop.plist` stores native preferences, including the allowed HTTP hosts, menu bar icon and window frame.
- **Web UI data:** The browser or macOS WebKit manages local storage for themes, layout, saved browser tokens and compose autosaves. On macOS this includes `~/Library/WebKit/com.cairn.desktop/` and system-managed cache and HTTP storage directories.

### Background mail receiving

The native Carillon watcher uses authenticated IMAP IDLE for Gmail, iCloud and Outlook, with an IMAP-specific OAuth token for Outlook. The event-driven scheduler sleeps until a new arrival, configuration reload, sync completion, or pending retry deadline. Connecting, reconnecting, or detecting a new message requests a Neverest `sync --pull-only` of the account's inbox. Outlook performs these pulls through Graph, and an account configured for Gmail REST performs them through Gmail's history API. Renewing IDLE maintains the existing connection without initiating a pull. Accounts whose servers do not support or accept IDLE can be synchronized manually. The actual collection role identifies the inbox, including localized Outlook folder names. New messages are downloaded to the shared store and the web UI and macOS App receive a refresh event. If another sync is running, the pending pull resumes on completion. A failed pull is retried with exponential backoff from 30 seconds up to five minutes. Contacts and calendars synchronize during an explicit full sync or their own Sync button.

Background pulls leave the shared local action queue intact, and never send queued messages or push local changes such as read flags, moves and deletions. Pending and parked queue entries remain available for the normal **Sync** action. For OAuth accounts, automatic receiving uses the same token helper and refreshes credentials as needed.

## Desktop App (macOS)

Cairn includes a native macOS desktop app (`zig-out/Cairn.app`) built with Swift + AppKit + `WKWebView` and bundling a single ReleaseSafe `cairn-server` binary with the compiled-in Zig Neverest, Himalaya and Carillon libraries.

### Build & Install

GitHub releases include separate Apple Silicon and Intel macOS App ZIP archives. Extract the archive for your architecture to install `Cairn.app`. The app requires macOS 14 or later.

```sh
zig build -Doptimize=ReleaseSafe
open zig-out/Cairn.app
# Optional: install into /Applications
cp -R zig-out/Cairn.app /Applications/
```

The desktop build uses the same synchronization engine, configuration and data directory as the Cairn command-line server. The backend executes synchronization within its own process, using the existing store and credentials. No Nix installation or additional mail CLI packages are needed at runtime.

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
| `POST` | `/accounts/{name}/emails/{id}/flags` | Stage flag changes via the native Himalaya library (`{"mailbox":"INBOX","add":["\\Seen"],"remove":[]}`) |
| `POST` | `/accounts/{name}/emails/{id}/move` | Stage message move via the native Himalaya library (`{"from":"INBOX","to":"Archive"}`) |
| `DELETE` | `/accounts/{name}/emails/{id}?mailbox=<mb>` | Stage message deletion (trash-first) via the native Himalaya library (`?mailbox=` is required) |
| `POST` | `/accounts/{name}/send` | Queue outbound email via the native Himalaya library (`{"to","cc","subject","body","in_reply_to","references"}`) |
| `POST` | `/accounts/{name}/drafts` | Stage draft email in Drafts mailbox via the native Himalaya library (`to` is optional) |
| `GET` | `/accounts/{name}/queue` | List pending/parked/refused local writes with exact flag diffs, move targets, recipients & `has_body` |
| `GET` | `/accounts/{name}/queue/{row}` | Inspect the parsed headers/body of a queued send or draft email (accepts numeric row or himalaya handle) |
| `DELETE` | `/accounts/{name}/queue/{row}` | Cancel a queued/parked action via the native Himalaya library |

## Limitations

- Not yet implemented: attachment forwarding/downloads, raw `.eml` export, and bulk actions.
- Legacy charsets (ISO-8859-1 / Windows-1252 natively; GB2312 / GBK / GB18030 / Big5 / Shift_JIS / EUC-JP / EUC-KR / etc. via system `iconv`, toggleable with `-Diconv=false`) are converted to UTF-8; unknown invalid bytes fall back to `U+FFFD`.
- `src/mime.zig` extracts attachment metadata (`filename`, `content_type`, `size`) without returning binary payloads.

## License

Licensed under the [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) (`SPDX-License-Identifier: LicenseRef-MITNC-1.0`).
