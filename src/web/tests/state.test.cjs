const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

function source(file, start, end) {
  const text = fs.readFileSync(path.join(__dirname, "../js", file), "utf8");
  const first = text.indexOf(start);
  const last = text.indexOf(end, first);
  assert(first >= 0 && last > first);
  return text.slice(first, last);
}

function harness() {
  const nodes = new Map();
  const requests = [];
  const statuses = [];
  const deleted = [];
  const state = {
    currentEmail: { id: 1, account: "gmail", mailbox: "INBOX", flags: [] },
    selectedId: 1, selectedAccount: "gmail", selectedMailbox: "INBOX",
    readerReqSeq: 0, pendingKey: "", focusedPane: 1,
    account: "gmail", unifiedInbox: false, composeBusy: false,
    editingDraft: null, editingQueueHandle: null, writeChain: Promise.resolve(),
  };
  const ctx = {
    state, setTimeout, clearTimeout,
    $: id => {
      if (!nodes.has(id)) nodes.set(id, { hidden: true, innerHTML: "", value: "", dataset: {}, focus() {} });
      return nodes.get(id);
    },
    document: { activeElement: null },
    cancelAutoRead() {}, cancelReaderImageLoading() {}, clearDeleteArm() {}, setMobileReading() {}, renderEmailList() {},
    renderReader() {}, scheduleAutoRead() {}, handleMobileBack() {},
    isUntrustedMailbox() { return false; }, isEditableTarget() { return false; },
    shortcutKey(e) { return e.key; }, esc(s) { return s; },
    setStatus(msg) { statuses.push(msg); },
    api(url, opts) { return new Promise((resolve, reject) => requests.push({ url, opts, resolve, reject })); },
    deleteCurrentEmail(m) { deleted.push(m.id); },
    getComposeHtmlBody() { return ""; }, persistComposeAutosave() {},
    clearComposeAutosave() {}, formatAccountName(name) { return name; },
    loadQueue: async () => {}, loadEmails: async () => {}, loadAccounts: async () => {}, loadMailboxes: async () => {},
  };
  vm.createContext(ctx);
  return { ctx, nodes, state, requests, statuses, deleted };
}

const tick = () => new Promise(resolve => setImmediate(resolve));
const message = id => ({ id, account: "gmail", mailbox: "INBOX", flags: [] });

test("duplicate named mailboxes identify their sources and archive within the originating endpoint", () => {
  const { ctx, state } = harness();
  state.account = "named";
  state.mailboxes = [
    { name: "named/personal/Archive", source: "personal", display_name: "Archive", role: "archive" },
    { name: "named/office/INBOX", source: "office", display_name: "INBOX" },
    { name: "named/office/Archive", source: "office", display_name: "Archive" },
  ];
  ctx.MAILBOX_LABELS = { inbox: "Inbox", archive: "Archive" };
  vm.runInContext(source("01-core.js", "  function formatMailboxName(", "  function isHiddenMailbox("), ctx);
  vm.runInContext(source("04-actions.js", "  function getArchiveMailbox(", "  const pendingMessageActions"), ctx);
  assert.equal(ctx.formatMailboxName("named/office/INBOX"), "Inbox (office)");
  assert.equal(ctx.getArchiveMailbox("named", "named/office/INBOX"), "named/office/Archive");
  state.mailboxes.pop();
  assert.equal(ctx.getArchiveMailbox("named", "named/office/INBOX"), null);
});

test("account setup keeps iCloud sending address separate from the login", () => {
  const { ctx } = harness();
  vm.runInContext(source("09-settings-init.js", "  function setupPayload(", "  async function submitAccountSetup("), ctx);
  const icloud = ctx.setupPayload("icloud", " login@icloud.com ", "test-secret", " alias@example.com ");
  assert.equal(icloud.email, "login@icloud.com");
  assert.equal(icloud.from_email, "alias@example.com");
  assert.equal(icloud.app_password, "test-secret");
  assert.equal(ctx.setupPayload("gmail", "test@gmail.com", "secret", "alias@example.com").from_email, null);
  assert.equal(ctx.setupPayload("icloud", "login@icloud.com", "secret", "", true, true).sync_contacts, true);
  assert.equal(ctx.setupPayload("icloud", "login@icloud.com", "secret", "", true, true).sync_calendar, true);
  assert.equal(ctx.setupPayload("gmail", "test@gmail.com", "secret", "", true, true).sync_calendar, false);
});

test("Outlook account setup uses OAuth and clears credentials after starting authorization", async () => {
  const { ctx, requests } = harness();
  ctx.window = { isSecureContext: true };
  ctx.setTimeout = () => 1;
  ctx.clearTimeout = () => {};
  ctx.$("accountSetupForm").querySelectorAll = () => [];
  vm.runInContext("let setupBusy = false;\n" + source("09-settings-init.js", "  let setupOAuthFlow", "  function closeSetupModal("), ctx);
  vm.runInContext(source("09-settings-init.js", "  async function startOAuthSetup(", '  $("addAccountBtn")'), ctx);
  ctx.$("setupProvider").value = "outlook";
  ctx.$("setupPassword").value = "app-password";
  ctx.updateSetupProvider();
  assert.equal(ctx.setupUsesOAuth(), true);
  assert.equal(ctx.$("setupPasswordField").hidden, true);
  assert.equal(ctx.$("setupPassword").value, "");
  assert.equal(ctx.$("setupOAuthField").hidden, false);
  assert.equal(ctx.$("setupOutlookImapHint").hidden, false);
  assert.equal(ctx.$("setupPimField").hidden, false);
  ctx.$("setupEmail").value = " me@outlook.com ";
  ctx.$("setupContacts").checked = true;
  ctx.$("setupCalendar").checked = false;
  ctx.$("setupOAuthClientId").value = "test-client";
  ctx.$("setupOAuthClientSecret").value = "test-secret";
  const pending = ctx.startOAuthSetup();
  assert.equal(requests[0].url, "/oauth/start");
  assert.deepEqual(JSON.parse(requests[0].opts.body), {
    provider: "outlook", email: "me@outlook.com", sync_contacts: true,
    sync_calendar: false, client_id: "test-client", client_secret: "test-secret",
  });
  assert.equal(ctx.$("setupOAuthClientSecret").value, "");
  requests[0].resolve({ state: "test-state", url: "https://login.microsoftonline.com/authorize" });
  await pending;
  assert.equal(ctx.$("setupOAuthAuthorizeBtn").hidden, false);
  ctx.clearOAuthFlow();
  assert.equal(ctx.$("setupOAuthAuthorizeBtn").hidden, true);
});

test("PIM details unfold contact fields and preserve recurring calendar exceptions", () => {
  const { ctx } = harness();
  vm.runInContext(source("08-pim.js", "  function pimDate(", "  function setPimStatus("), ctx);
  const card = ctx.pimDetailFields("BEGIN:VCARD\r\nFN:Alice\r\nitem1.EMAIL:alice@example.com\r\nNOTE:Long\r\n  note\\nLine two\r\nEND:VCARD", "contacts");
  assert.equal(card[0].fields.find(field => field.label === "Email").value, "alice@example.com");
  assert.equal(card[0].fields.find(field => field.label === "Notes").value, "Long note\nLine two");
  const events = ctx.pimDetailFields("BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nDTSTART;TZID=Asia/Shanghai:20261220T090000\r\nRRULE:FREQ=WEEKLY\r\nBEGIN:VALARM\r\nDESCRIPTION:Alarm\r\nEND:VALARM\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nRECURRENCE-ID:20261227T010000Z\r\nDTSTART:20261227T020000Z\r\nEND:VEVENT\r\nEND:VCALENDAR", "calendar");
  assert.equal(events.length, 2);
  assert.equal(events[0].fields.find(field => field.label === "Starts").value, "2026-12-20 09:00 Asia/Shanghai");
  assert.equal(events[0].fields.find(field => field.label === "Recurrence").value, "FREQ=WEEKLY");
  assert.equal(events[0].fields.some(field => field.value === "Alarm"), false);
  assert.equal(events[1].fields.find(field => field.label === "Recurrence exception").value, "2026-12-27 01:00 UTC");
});

test("email links open through the native bridge or a parent-document anchor", () => {
  const opened = [], status = [];
  let nativeMessages = [], currentAnchor;
  const ctx = {
    URL,
    window: { __cairnDesktop: {}, webkit: { messageHandlers: { cairnApp: { postMessage(message) { nativeMessages.push(message); } } } } },
    document: {
      createElement(tag) {
        assert.equal(tag, "a");
        currentAnchor = { click() { opened.push(this.href); }, remove() { this.removed = true; } };
        return currentAnchor;
      },
      body: { appendChild() {} },
    },
    setStatus(message) { status.push(message); },
    handleKeydown() {}, handleKeyup() {}, stopAllKeyHolds() {},
  };
  vm.createContext(ctx);
  vm.runInContext(source("02-reader.js", "  function emailLinkURL(", "  const READER_ICONS ="), ctx);
  const signed = "https://example.invalid/view?token=a%2Fb%3D&next=%2Fmessage";
  ctx.openEmailLink(signed);
  assert.equal(nativeMessages.length, 1);
  assert.equal(nativeMessages[0].action, "openEmailLink");
  assert.equal(nativeMessages[0].url, signed);
  ctx.openEmailLink("javascript:alert(1)");
  assert.equal(nativeMessages.length, 1);
  assert.match(status.at(-1), /unsafe/);
  const makeLink = attributes => ({
    attributes,
    getAttribute(name) { return this.attributes[name] ?? null; },
    setAttribute(name, value) { this.attributes[name] = value; },
    removeAttribute(name) { delete this.attributes[name]; },
  });
  const safe = makeLink({ href: signed, target: "_blank", ping: "https://example.invalid/track", download: "bad" });
  const unsafe = makeLink({ href: "javascript:alert(1)", target: "_blank" });
  const fragment = makeLink({ href: "#section", target: "_blank" });
  const links = { querySelectorAll() { return [safe, unsafe, fragment]; } };
  ctx.prepareIframeLinks(links);
  assert.equal(safe.attributes.target, "_self");
  assert.equal(safe.attributes.href, signed);
  assert.equal(safe.attributes.ping, undefined);
  assert.equal(safe.attributes.download, undefined);
  assert.equal(unsafe.attributes.href, undefined);
  assert.equal(fragment.attributes.target, "_self");
  ctx.window = {};
  ctx.prepareIframeLinks(links);
  assert.equal(safe.attributes.target, "_blank");
  assert.equal(safe.attributes.rel, "noopener noreferrer");
  ctx.openEmailLink(signed);
  assert.deepEqual(opened, [signed]);
  assert.equal(currentAnchor.target, "_blank");
  assert.equal(currentAnchor.rel, "noopener noreferrer");
  assert.equal(currentAnchor.removed, true);
  ctx.openEmailLink("mailto:alice@example.invalid");
  assert.equal(opened.at(-1), "mailto:alice@example.invalid");
  const listeners = {};
  let load;
  ctx.wireIframeLinks({
    contentDocument: { querySelectorAll() { return []; }, addEventListener(name, fn) { listeners[name] = fn; } },
    addEventListener(name, fn) { assert.equal(name, "load"); load = fn; },
  });
  load();
  let prevented = false;
  listeners.click({ button: 0, target: { closest: () => ({ getAttribute: () => signed }) }, preventDefault() { prevented = true; } });
  assert.equal(prevented, true);
  assert.equal(opened.at(-1), signed);
  prevented = false;
  listeners.click({ button: 0, target: { closest: () => ({ getAttribute: () => "#section" }) }, preventDefault() { prevented = true; } });
  assert.equal(prevented, false);
});

test("password update posts to account password endpoint and clears input", async () => {
  const { ctx, nodes, requests, statuses } = harness();
  ctx.enqueueWrite = fn => fn();
  ctx.setStatus = msg => statuses.push(msg);
  ctx.state.syncing = false;
  ctx.window = { isSecureContext: true };
  ctx.location = { hostname: "127.0.0.1" };
  ctx.$("updatePasswordForm").querySelectorAll = () => [];
  vm.runInContext(source("09-settings-init.js", "  let passwordBusy = false;", "  async function loadSettingsAccounts("), ctx);
  ctx.openPasswordModal("gmail", "keychain");
  assert.equal(nodes.get("passwordModal").hidden, false);
  assert.equal(nodes.get("updatePasswordAccount").value, "gmail");
  nodes.get("updatePasswordInput").value = "new-app-pw";
  const pending = ctx.submitPasswordUpdate({ preventDefault() {} });
  assert.equal(requests.length, 1);
  assert.equal(requests[0].url, "/accounts/gmail/password");
  assert.equal(requests[0].opts.method, "POST");
  assert.deepEqual(JSON.parse(requests[0].opts.body), { password: "new-app-pw" });
  requests[0].resolve({ account: "gmail", saved: true, verified: true, store: "keychain" });
  await pending;
  assert.equal(nodes.get("updatePasswordInput").value, "");
  assert.equal(nodes.get("passwordModal").hidden, true);
  assert.match(statuses.at(-1), /Updated password for gmail/);
});

function imageHarness() {
  const calls = [];
  let nextBlob = 0;
  class TestURL extends URL {
    static createObjectURL() { return "blob:fixture-" + ++nextBlob; }
    static revokeObjectURL() {}
  }
  const ctx = {
    URL: TestURL,
    location: { protocol: "https:", href: "https://mail.example.com/" },
    api: async (url, opts, responseType) => {
      calls.push({ url, body: JSON.parse(opts.body), responseType });
      return new Blob(["image"], { type: "image/png" });
    },
    AbortController,
  };
  vm.createContext(ctx);
  vm.runInContext(source("02-reader.js", "  function buildEmailCsp(", "  function skipWsAndComments("), ctx);
  return { ctx, calls };
}

test("HTTP image references are replaced without changing HTTPS or inline image candidates", () => {
  const { ctx } = imageHarness();
  const srcset = "data:image/png;base64,AAA 1x, http://images.example/a.png 2x, https://images.example/b.png 3x";
  const replacements = new Map([["http://images.example/a.png", "blob:fixture"]]);
  assert.equal(ctx.replaceImageSpans(srcset, ctx.srcsetImageSpans(srcset), replacements),
    "data:image/png;base64,AAA 1x, blob:fixture 2x, https://images.example/b.png 3x");
  const css = "background-image: url('http://images.example/a.png');";
  assert.equal(ctx.replaceImageSpans(css, ctx.cssImageSpans(css), replacements), "background-image: url('blob:fixture');");
  assert.equal(ctx.httpImageUrl("https://images.example/a.png"), null);
  assert.equal(ctx.httpImageUrl("http://user:password@images.example/a.png"), null);
  assert.match(ctx.buildEmailCsp(true), /img-src data: blob: https:/);
  assert.match(ctx.buildEmailCsp(false), /img-src data:;/);
});

test("reader proxies HTTP images once and leaves HTTPS images alone", async () => {
  const { ctx, calls } = imageHarness();
  const image = source => ({
    src: source,
    getAttribute(name) { return this[name] ?? null; },
    setAttribute(name, value) { this[name] = value; },
  });
  const first = image("http://images.example/sale.png");
  const duplicate = image("http://images.example/sale.png");
  const secure = image("https://images.example/secure.png");
  const iframe = {
    isConnected: true,
    contentDocument: { querySelectorAll: selector => selector === "img[src], input[type=image][src]" ? [first, duplicate, secure] : [] },
  };
  const work = { controller: new AbortController(), objectUrls: [] };
  await ctx.loadHttpImages(iframe, work);
  assert.deepEqual(calls, [{ url: "/image-proxy", body: { url: "http://images.example/sale.png" }, responseType: "blob" }]);
  assert.equal(first.src, "blob:fixture-1");
  assert.equal(duplicate.src, first.src);
  assert.equal(secure.src, "https://images.example/secure.png");
  work.controller.abort();
  await ctx.loadHttpImages(iframe, work);
  assert.equal(calls.length, 1);
});

test("HTTP image loading does not update a detached reader", async () => {
  const { ctx } = imageHarness();
  let finish;
  ctx.api = () => new Promise(resolve => { finish = resolve; });
  const image = {
    src: "http://images.example/old.png",
    getAttribute(name) { return this[name] ?? null; },
    setAttribute(name, value) { this[name] = value; },
  };
  const iframe = {
    isConnected: true,
    contentDocument: { querySelectorAll: selector => selector === "img[src], input[type=image][src]" ? [image] : [] },
  };
  const work = { controller: new AbortController(), objectUrls: [] };
  const pending = ctx.loadHttpImages(iframe, work);
  iframe.isConnected = false;
  work.controller.abort();
  finish(new Blob(["old"], { type: "image/png" }));
  await pending;
  assert.equal(image.src, "http://images.example/old.png");
  assert.deepEqual(work.objectUrls, []);
});

test("selection blocks old-message shortcuts and stale success/failure responses", async () => {
  const { ctx, state, nodes, requests, deleted } = harness();
  vm.runInContext(
    source("04-actions.js", "  async function selectEmail(", "  function triggerSearch(") +
    source("07-shortcuts.js", "  function handleKeydown(", "  function handleKeyup("), ctx);
  const key = repeat => ctx.handleKeydown({ key: "d", code: "KeyD", repeat, preventDefault() {} });
  const first = ctx.selectEmail(2, "gmail", "INBOX");
  key(false);
  assert.deepEqual(deleted, []);
  requests[0].resolve(message(2));
  await first;
  key(true);
  assert.deepEqual(deleted, []);
  key(false);
  assert.deepEqual(deleted, [2]);
  const old = ctx.selectEmail(3, "gmail", "INBOX");
  const latest = ctx.selectEmail(4, "gmail", "INBOX");
  requests[1].reject(new Error("stale failure"));
  await old;
  assert(!nodes.get("reader").innerHTML.includes("stale failure"));
  requests[2].resolve(message(4));
  await latest;
  assert.equal(state.currentEmail.id, 4);
});

test("compose prevents concurrent keyboard submissions and reports partial sync", async () => {
  const { ctx, state, requests, statuses } = harness();
  vm.runInContext(
    source("04-actions.js", "  function enqueueWrite(", "  function isCurrentEmail(") +
    source("08-compose.js", "  function setComposeBusy(", '  $("composeBtn").addEventListener'), ctx);
  ctx.$("composeAccount").value = "gmail";
  ctx.$("composeTo").value = "recipient@example.invalid";
  const first = ctx.submitCompose(true);
  await ctx.submitCompose(true);
  await tick();
  assert.equal(requests.length, 1);
  assert.equal(state.composeBusy, true);
  requests[0].resolve({ queued: true });
  await tick();
  assert.match(requests[1].url, /sync\?intents_only=1/);
  requests[1].resolve({ ok: false, exit_code: 3 });
  await first;
  assert.equal(state.composeBusy, false);
  assert.match(statuses.at(-1), /pending or incomplete/);
});

test("old queued send is cancelled before replacement; cancellation failure prevents staging", async () => {
  const { ctx, state, requests, statuses } = harness();
  vm.runInContext(
    source("04-actions.js", "  function enqueueWrite(", "  function isCurrentEmail(") +
    source("08-compose.js", "  function setComposeBusy(", '  $("composeBtn").addEventListener'), ctx);
  ctx.$("composeAccount").value = "gmail";
  ctx.$("composeTo").value = "recipient@example.invalid";
  state.editingQueueHandle = { account: "gmail", handle: "old" };
  const pending = ctx.submitCompose(false);
  await tick();
  assert.equal(requests[0].opts.method, "DELETE");
  requests[0].reject(new Error("cannot cancel"));
  await pending;
  assert.equal(requests.length, 1);
  assert.equal(state.editingQueueHandle.handle, "old");
  assert.match(statuses.at(-1), /Send failed/);
});

test("completed delete of an old message does not navigate away from current selection", () => {
  const { ctx, state } = harness();
  vm.runInContext(source("04-actions.js", "  function removeEmailFromView(", "  function isTrashMailbox("), ctx);
  state.emails = [message(1), message(2)];
  state.total = 2;
  state.currentEmail = message(2);
  state.selectedId = 2;
  ctx.removeEmailFromView(message(1));
  assert.equal(state.selectedId, 2);
  assert.equal(state.currentEmail.id, 2);
  assert.deepEqual(state.emails.map(m => m.id), [2]);
});

test("queue response for an old account cannot replace the latest account queue", async () => {
  const { ctx, state, requests } = harness();
  state.queueReqSeq = 0;
  state.queue = { actions: [], parked: [], unpushed: [], refused: [], errors: [] };
  state.emails = [];
  vm.runInContext(source("03-queue.js", "  async function loadQueue(", "  function formatQueueLabel("), ctx);
  const old = ctx.loadQueue();
  state.account = "icloud";
  const latest = ctx.loadQueue();
  requests[1].resolve({ actions: [{ row: 2 }] });
  await latest;
  requests[0].resolve({ actions: [{ row: 1 }] });
  await old;
  assert.equal(state.queue.actions.length, 1);
  assert.equal(state.queue.actions[0]._account, "icloud");
});

test("sync is non-reentrant and changes arriving during it schedule a catch-up", async () => {
  const { ctx, state, requests, statuses } = harness();
  state.syncing = false;
  state.currentEmail = null;
  ctx.liveRefreshTimer = null;
  ctx.liveRefreshPending = false;
  let catchups = 0;
  ctx.scheduleLiveRefresh = () => { catchups++; };
  vm.runInContext(
    source("04-actions.js", "  function enqueueWrite(", "  async function cancelQueueRow(") +
    source("04-actions.js", "  async function runSync(", "  async function loadAccounts("), ctx);
  const pending = ctx.runSync();
  await ctx.runSync();
  await tick();
  assert.equal(requests.length, 1);
  ctx.liveRefreshPending = true;
  requests[0].resolve({ ok: false, status: "retryable" });
  await pending;
  assert.equal(state.syncing, false);
  assert.equal(catchups, 1);
  assert.match(statuses.at(-1), /retry/);
});

test("reader clears only if the selected mailbox item actually disappeared", async () => {
  const { ctx, state, requests, statuses } = harness();
  ctx.pendingFlagWrites = 0;
  ctx.sameFlags = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  vm.runInContext(source("04-actions.js", "  function isCurrentEmail(", "  async function cancelQueueRow("), ctx);
  const missingBody = ctx.refreshCurrentEmail();
  requests[0].reject(Object.assign(new Error("email body not hydrated locally; run POST /sync"), { status: 404 }));
  await missingBody;
  assert.equal(state.currentEmail.id, 1);
  const gone = ctx.refreshCurrentEmail();
  requests[1].reject(Object.assign(new Error("email not found"), { status: 404 }));
  await gone;
  assert.equal(state.currentEmail, null);
  assert.equal(state.selectedId, null);
  assert.match(statuses.at(-1), /moved or deleted/);
});

test("late missing-message response cannot clear a new selection", async () => {
  const { ctx, state, requests } = harness();
  vm.runInContext(source("04-actions.js", "  function isCurrentEmail(", "  async function cancelQueueRow("), ctx);
  const first = ctx.refreshCurrentEmail();
  state.readerReqSeq++;
  state.currentEmail = message(2);
  state.selectedId = 2;
  requests[0].reject(Object.assign(new Error("email not found"), { status: 404 }));
  await first;
  assert.equal(state.currentEmail.id, 2);
});

test("live refresh verifies a missing list row before clearing the reader", async () => {
  const { ctx, state, requests } = harness();
  Object.assign(state, { mailbox: "INBOX", searchQuery: "", emails: [message(1)], total: 1, offset: 0, emailsReqSeq: 0 });
  ctx.PAGE_SIZE = 30;
  ctx.pendingFlagWrites = 0;
  ctx.sameFlags = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  vm.runInContext(
    source("04-actions.js", "  function isCurrentEmail(", "  async function cancelQueueRow(") +
    source("04-actions.js", "  async function loadEmails(", "  async function selectAllInboxes("), ctx);
  const shifted = ctx.loadEmails({ silent: true });
  requests[0].resolve({ emails: [message(2)], total: 2 });
  await tick();
  assert.match(requests[1].url, /emails\/1\?mailbox=INBOX$/);
  requests[1].resolve(message(1));
  await shifted;
  assert.equal(state.currentEmail.id, 1);

  const removed = ctx.loadEmails({ silent: true });
  requests[2].resolve({ emails: [message(2)], total: 1 });
  await tick();
  requests[3].reject(Object.assign(new Error("email not found"), { status: 404 }));
  await removed;
  assert.equal(state.currentEmail, null);
});

test("queue guidance distinguishes unknown items, conflicts and uncertain sends", () => {
  const { ctx } = harness();
  vm.runInContext(source("03-queue.js", "  function isUnconfirmedSend(", "  async function viewQueueEmail("), ctx);
  assert.match(ctx.queueRecoveryHint({ kind: "set-flags", error: "unknown seq 7" }, "Parked"), /original mailbox item is unavailable/);
  assert.match(ctx.queueRecoveryHint({ kind: "move", error: "item in conflict" }, "Parked"), /automatically merges compatible changes/);
  assert.match(ctx.queueRecoveryHint({ kind: "submit", unconfirmed: true }, "Parked"), /may already have been sent/);
  assert.equal(ctx.isUnconfirmedSend({ kind: "submit", error: "unconfirmed: disconnected" }), true);
  assert.match(ctx.queueRecoveryHint({ kind: "set-flags", reason: "NOPERM" }, "Refused"), /server refused/);
});
