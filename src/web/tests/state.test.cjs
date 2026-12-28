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
      if (!nodes.has(id)) nodes.set(id, { hidden: true, innerHTML: "", value: "", focus() {} });
      return nodes.get(id);
    },
    document: { activeElement: null },
    cancelAutoRead() {}, clearDeleteArm() {}, setMobileReading() {}, renderEmailList() {},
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
