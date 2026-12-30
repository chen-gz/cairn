# Native Neverest

A Zig synchronization owner for the pimdir storage format used by Cairn and
native Himalaya. Its library and standalone executable read the same account
configuration and operate on the same database and content-addressed objects.

Build with `zig build neverest` from the Cairn repository, or `zig build` in
this package. The standalone CLI reads the native Himalaya `config.toml` and
`cairn.toml` layers, including IMAP authentication and `pimdir.root`.

Currently implemented commands are `account list`, `account check`, `init`,
`sync --declare-only`, `sync --queue-only`,
`sync --intents-only`, inbox `sync --pull-only`, all-mailbox
`sync --pull-only --all-mailboxes`, `sync --pim-pull-only`, and `sync`.
Gmail and iCloud account setup uses IMAP and SMTP. Accounts configured with
`gmail.auth.token.command` or `.raw` can use Gmail REST directly, and
Outlook accounts with `msgraph.mail = true` use Microsoft Graph for mail.
The local drain applies mail, contact and calendar queue
actions atomically with receipts, summaries and body pins. Contact and
calendar flags remain local tags.
IMAP full sync submits mail over SMTP when configured, then
enumerates mailboxes, imports and reconciles placements, copies or appends
to the remote mailbox, updates flags, and expunges individual UIDs where
the server offers UIDPLUS. Already hydrated messages refresh flags in UID
batches. Servers supporting CONDSTORE use the stored HIGHESTMODSEQ and
CHANGEDSINCE to receive only changes, with a complete UID listing to
reconcile remote deletions. A successful mailbox pass publishes the new
checkpoint, and unchanged flags require no local item update. A server
without CONDSTORE, or one refusing its incremental command, uses batched
flags instead. Empty mailboxes confirmed by EXAMINE need no SEARCH.
Extended UID search responses are supported, and a missing result on a
nonempty mailbox falls back to a UID-only listing verified against EXISTS.
An incomplete result cannot authorize local removals. A legacy synthetic
duplicate binding retires locally only after the listing confirms one real
peer with the same verified body and flags, without pending producer
actions or conflicts on the shadow. A lost creation response leaves an
outstanding delivery record that can be confirmed by a later listing. SMTP uses
the shared `smtp.server`, `smtp.starttls` and `smtp.sasl.*` account
settings, including platform credential commands and XOAUTH2. A sent
copy is queued only after submission succeeds, with Gmail's automatic
Sent filing recognized. Definitive transient errors remain pending.
A lost SMTP response after handover parks the submission as unconfirmed
to prevent repeated delivery. Graph uses the shared `msgraph.user-id`
and `msgraph.auth.token.command` or `.raw` settings for HTTPS requests,
discovers localized and nested folders, and persists compatible
`ids` or `summary` message delta links. Expired links trigger a complete
listing that reuses existing message bodies. Full Graph sync applies read
and follow-up flags, remote copies and moves, MIME draft creation,
deletion and MIME submission. It files successful submissions through
the provider's own Sent Items, preserves ambiguous deliveries, and
reconciles uncontested remote draft edits. Pull-only preserves the producer
queue for both providers. Future-version actions remain queued.
The Gmail REST connector uses `gmail.user-id` (default `me`), the shared
OAuth credential, per-source proxy and CA settings, and
`gmail.units-per-minute` for cancelable quota pacing. It declares the five
system collections and user labels using Neverest's existing label-name
collection IDs, stores the decimal Gmail history ID in each source
checkpoint, follows paginated mailbox history, and rebuilds membership
when a history ID expires. Messages shared by labels reuse the same MIME
object. The REST collection set follows the legacy Gmail connector; an
archive mailbox alias identifies a user label when configured. A receive-only
inbox sync also reconciles global read, starred and
important flags of already-known placements without consuming the local
queue. Full sync applies label copies and moves, imports MIME drafts and
other messages, removes labels, restores mail from Trash, and permanently
deletes only an explicitly removed Trash placement. Accepted imports and
ambiguous submissions have durable holds. Gmail's own `messages.send`
files Sent mail directly; an additional requested label is resumed by its
confirmed message ID after a lost response without retransmitting the
message. An explicitly configured SMTP table overrides Gmail submission.
Different provider IDs with identical message content are kept separate.
A relocation with ambiguous origin IDs is held, and a confirmed import
whose MIME differs from the local body retains both versions under the
server-assigned identity.
The Gmail connector currently fetches messages individually with one
request in flight and supports the existing `gmail.units-per-minute` limit.
With `msgraph.contact = true`, `sync --pim-pull-only` reads Graph's default
and nested contact folders, preserves stored vCard UIDs and extension
properties, and resumes contact delta links independently of the mail queue.
With `msgraph.calendar = true`, the same command also reads Outlook's
calendars, all-day events, recurring series, cancelled occurrences, and
exceptions. It restores original Windows/IANA wall-clock zones from Graph's
UTC responses and includes VTIMEZONE rules from the system TZif database.
Bounded series enumerate all their instances in windows of at most five
years. Open-ended series inspect exceptions within five years of today on
each side, matching the upstream window. Clean missing collections retire
only after a complete nonempty listing. Collections with queued operations
or unsynchronized edits remain intact.
Google accounts configured with `gpeople.auth.token.command` or `.raw`
and `gcal.auth.token.command` or `.raw` use the same `sync --pim-pull-only`
entry point. People restores the existing Cardamum vCard stash, reads
contacts in batches, and handles explicit removals and expired sync tokens.
Calendar imports all-day and zoned events, groups masters and exceptions
into one iCalendar resource, preserves Calendula extended-property stashes,
and stores the compatible joined series revision. An exception-only delta
refreshes the complete series before it commits. Google and Microsoft
requests share an origin-bound HTTPS transport.
Full `sync` also creates, edits and deletes Google People and Outlook
contacts. It writes changed provider fields, retains the vCard UID and
unmapped properties in the provider's existing stash, and preserves
unrelated People client data. A durable creation identifier confirms a
server-assigned contact ID after an interrupted POST, including when the
local contact was edited again while the first upload was in flight.
Remote revisions guard updates where the provider supports them. A fresh
read checks the revision before other mutations, and divergent content
or a provider dropping stashed properties leaves both versions available.
Google Calendar full sync writes all-day, timed, zoned and recurring events,
including moved and cancelled occurrences and explicit EXDATE exclusions.
It anchors floating times in the destination calendar's zone, preserves
unmapped calendar and event properties in the Calendula stash, and uses
conditional requests against event and instance revisions. A partial series
is resumed only when each observed component still matches the saved base
or the intended edit. Scheduled series defer the initial invitation until
their exceptions have landed. Removing a standalone override without an
explicit exclusion or removal of the recurrence rule is held because the
provider has no direct operation to restore the generated occurrence.
Outlook Calendar full sync also writes events and supported Graph recurring
patterns, preserves calendar and per-occurrence extensions in its existing
extended property, and applies moved or cancelled instances through their
own identities. The master and instance versions are checked independently
before writes, including deletion of a complete series. An HTTP ETag guards
writes when Graph supplies one; otherwise a fresh changeKey is checked and
the result read back. The initial inherited attendee invitation of a series
is deferred until its exceptions land and a lost invitation response can be
confirmed by a later read. Graph cannot suppress meeting notifications for
silent attendees, nor directly restore a cancelled occurrence or reset a
modified instance, so those unsupported requests are held without sending
unintended invitations or deleting unrelated events.
`account check` connects to the configured sources and verifies access.
`sync --declare-only` initializes the store and declares the discovered
collections without fetching bodies or processing pending producer actions.
Each native source reads its existing `collection.filter.include` or
`collection.filter.exclude`, matched against stable remote collection IDs
case-insensitively, as well as `collection.capped`, `item.create`,
`item.delete`, `item.update` and `flag.update`. Microsoft Graph also accepts
the legacy domain table form, for example `[accounts.work.msgraph.contact]`.
Excluded collections retain their local data. A capped enumeration preserves
unlisted members, while explicit remote removals are still processed.
An account configured with `one-way = true` receives remote changes without
propagating local item or flag edits. Pending local operations remain stored,
including operations already applied locally before a permission change.
Restoring permission allows these operations to resume. Explicit send intents
can still submit messages under these settings.

Named sources may be defined using dotted keys or nested TOML tables in the
same Himalaya account. Each source owns its own backend, credential layers,
collection filters, permissions, and SMTP channel. The following configuration
defines an office mail endpoint and an address book.

```toml
[accounts.work]
pimdir.root = "~/.local/state/neverest"
email = "alice@example.org"
sources.office.imap.server = "imap.example.org"
sources.office.imap.sasl.plain.username = "alice@example.org"
sources.office.imap.sasl.plain.password.command = ["/path/to/credential-command"]
sources.office.smtp.server = "smtp.example.org"
sources.office.smtp.sasl.plain.username = "alice@example.org"
sources.office.smtp.sasl.plain.password.command = ["/path/to/credential-command"]
sources.addressbook.carddav.home = "https://dav.example.org/cards/"
sources.addressbook.carddav.auth.bearer.token.command = ["/path/to/dav-token-command"]
mailbox.alias.inbox = "work/office/INBOX"
```

The source's name is its persistent identity, for example `work/office`
and `work/office/INBOX`. A named Microsoft Graph source contains one
domain (`mail`, `contact`, or `calendar`). Direct backend settings can
coexist with named sources when their source IDs are distinct. The
account's `mailbox.alias.*` can identify the preferred collection by its
full ID, because storage-v1 has one account-wide holder for each role.
Cairn exposes separate collection keys for folders sharing the same name.
Explicit full sync coordinates the sources under the same owner lock,
including cross-source copies and destination confirmation before remote
move deletion. A copy or move to another source uses its full collection
ID. Ordinary deletion uses the Trash collection on the message's own
source. Cairn also uses named IMAP credentials for its IDLE watcher
and pulls the account's mail sources without consuming local actions.

Mail date scopes use the existing `mail.filter.since` account key. A date
such as `"2026-01-01"` starts at midnight UTC, an RFC 3339 instant includes
its offset, and durations such as `"30d"`, `"2w"`, `"6mo"` or `"1y"` count
back from the current UTC day. The standalone `sync --since` option
overrides the configured floor for that run, including `--pull-only`.
IMAP uses a conservative sent-date search and checks the RFC 5322 Date
header before downloading a new message; a server rejecting the date
search uses header inspection of its full UID enumeration. Graph and
Gmail inspect the actual Date header, fetching the raw MIME only for
selected new messages. An unknown Date is included when encountered.
All three use compatible `sources.covered_since` values. A narrowed
coverage reuses an existing compatible delta cursor, and a widened scope
rebuilds membership. A complete listing infers absence only within its
requested scope; explicit deletion notices still settle known identities.
An older unbound create with no confirmed remote origin waits until its
Date is covered. IMAP UIDVALIDITY recovery confirms surviving identities
through a complete scan, retaining excluded placements with no stale wire
UID and revisiting them automatically when coverage widens. A combined
account's contact and calendar sources continue synchronizing unbounded.
The date scope adds no timer-based synchronization.
The HTTPS connectors accept the source's existing `.proxy.url` and
`.tls.cert` settings for HTTP proxies and additional CA certificates.
CardDAV and CalDAV use the shared `carddav.server`/`caldav.server` or
explicit `.home` settings, and the platform's existing Basic password or
bearer credential command. Discovery supports iCloud's numbered service
hosts and well-known redirects. A source reads `sync-collection` reports,
continues truncated reports, restarts on expired tokens, and falls back to
Depth 1 PROPFIND when the server has no sync report. Bodies arrive through
multiget or individual GET, retaining compatible collection/member keys
and ETags. An explicitly configured HTTP server is supported as well.
Full `sync` also applies CardDAV and CalDAV changes using conditional PUT
and DELETE with strong ETags. Creation reserves a deterministic resource
address and the intended content before transmission. A later listing or
GET can confirm a creation after a lost response. A move creates its
destination before removing its source. If the server changes a resource
concurrently, both versions are preserved and the stale write is held.
Reversion to the original base or a confirmed matching deletion settles
the divergence automatically. `sync --pim-pull-only` still leaves the
producer queue untouched. Full sync supports configurations with only
contact or calendar sources in addition to combined mail/PIM accounts.
The native PIM storage layer imports vCards and iCalendar documents, updates
storage-v1 summaries and object references, and preserves divergent edits.
The storage schema, owner lock and content
hashes are compatible with the pinned Neverest v1.0.0 format. The IMAP
UIDVALIDITY checkpoint uses the same 12-byte representation. When an IMAP
mailbox changes epoch, a complete read-only scan rebinds existing items
whose exact bodies are unique on both sides, preserving their local
sequence and pending edits. Ambiguous or independently changed identities
remain held. The new mappings and checkpoint commit together, so an
interrupted scan never writes an operation to a reused UID.

Run `zig build test-neverest-e2e` from the Cairn root for isolated native
pull, full-sync, SMTP submission, HTTPS Gmail REST and Graph mail, Google
and Graph PIM,
and CardDAV/CalDAV tests. Cairn uses the same library in its server and
macOS backend, with a shared Himalaya configuration under
`$XDG_CONFIG_HOME/cairn/himalaya/`.

Target mirroring and JMAP are reported as unsupported configurations and
rejected before a sync changes local or remote state. The remaining
migration includes target mirroring, JMAP, collection lifecycle actions,
advanced remote conflict
reconciliation, and connector-specific remote mail body replacement and
other unsupported intents.
