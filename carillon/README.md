# Carillon for Cairn

A native Zig inbox watcher for Cairn. IMAP IDLE watches run in the backend process for all providers, and an arrival or reconnect requests a pull-only Neverest sync. The watcher itself performs read-only network operations.

## Build

Requires Zig 0.17.1. From the repository root:

```sh
zig build carillon
zig-out/bin/carillon --json account list
zig-out/bin/carillon --json watch
```

Or run `zig build` and `zig build test` inside this subproject.

## Configuration

Cairn generates the watcher configuration from its declarative `config.json` or saved account definitions. The native CLI reads optional `config.toml` followed by generated `cairn.toml` in `$XDG_CONFIG_HOME/cairn/carillon/` (default `~/.config/cairn/carillon/`). Repeat `-c` to specify configuration files and use `-a ACCOUNT` to select an account. Legacy standalone Carillon files are imported by Cairn on startup.

For a standalone IMAP watcher:

```toml
[accounts.gmail]
imap.server = "imaps://imap.gmail.com:993"
imap.mailbox = "INBOX"
imap.sasl.xoauth2.username = "you@gmail.com"
imap.sasl.xoauth2.token.command = "cairn --oauth-token gmail you@gmail.com"
imap.watch.idle.timeout = "10m"
```

App-password accounts use `imap.sasl.plain.username` and `imap.sasl.plain.password.command`. For Outlook:

```toml
[accounts.outlook]
imap.server = "imaps://outlook.office365.com:993"
imap.mailbox = "INBOX"
imap.sasl.xoauth2.username = "you@outlook.com"
imap.sasl.xoauth2.token.command = "cairn --oauth-token outlook-imap you@outlook.com"
imap.watch.idle.timeout = "10m"
```

The watcher retrieves credentials when needed, verifies TLS certificates, and uses IMAP IDLE exclusively. Each account independently reconnects with backoff after a network failure. If a server does not accept IDLE, its watcher stops until the configuration is reloaded. Outlook requires IMAP access and OAuth consent for Exchange IMAP; Graph remains the email synchronization backend.

## Library

Import the `carillon` Zig module and call `watch` with an account configuration and an event listener. The listener receives a `session_opened` or `mail_arrived` event. Cairn coalesces arrivals and retains pending pulls when a foreground sync is running. The macOS app and web UI receive refresh events after the pull.

The standalone CLI emits JSON watcher events; remote notification hooks are handled by the Cairn application's refresh and notification path.
