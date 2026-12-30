# Himalaya for Cairn

A Zig mail frontend for the Neverest pimdir store. It provides an importable library and a local command line. Neverest owns remote sync; this project stages mail actions using the pimdir storage-v1 queue contract.

## Build

Requires Zig 0.17.1. The build downloads and compiles the pinned SQLite amalgamation. From the Cairn repository root:

```sh
zig build himalaya
zig-out/bin/himalaya --help
```

The subproject can also be built and tested independently:

```sh
cd himalaya
zig build
zig build test
```

## Command line

The CLI supports local pimdir account checks, mailbox and envelope lists, message reads, message add/send/move/copy/delete, flag changes, and queue inspection and cancellation. Use `--json` for machine-readable output. It shares `config.toml` and Cairn-generated `cairn.toml` with Zig Neverest under `$XDG_CONFIG_HOME/cairn/himalaya/` (default `~/.config/cairn/himalaya/`); repeat `-c` to specify configuration files explicitly. Cairn privately imports legacy configuration on startup, including external Neverest settings.

```sh
himalaya --json account list
himalaya --json -a personal -b pimdir envelope list -m inbox
himalaya --json -a personal pimdir flag add -m inbox -f seen 42
himalaya --json -a personal pimdir queue list
himalaya --json -a personal pimdir message send < message.eml
```

Message IDs are local collection sequence numbers. Queue handles include the store identity and incarnation to prevent operating on stale rows after a store reset. Neverest performs remote synchronization and applies the staged operations.

## Library

Add the subproject as a Zig package dependency and import its `himalaya` module. Cairn uses this directly from its backend, including the macOS app.

```zig
const himalaya = @import("himalaya");

const client: himalaya.Client = .{
    .io = io,
    .root = "/absolute/path/to/neverest",
    .account = "personal",
};
const result = try client.flag(arena, "inbox", &.{42}, &.{"seen"}, .add);
```

The library uses prepared SQLite statements, store-scoped transactions, and the object and owner locks shared with Neverest. It supports local mail operations for the accounts configured in Cairn, including Gmail, iCloud and Outlook backed by Microsoft Graph. Authentication, remote mailbox discovery, and transport are provided by Neverest.
