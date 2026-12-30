  const PAGE_SIZE = 30;
  const state = {
    token: window.cairnDesktopToken || localStorage.getItem("cairn_token") || "",
    accounts: [],
    account: null,
    mailboxes: [],
    mailbox: "INBOX",
    unifiedInbox: true,
    inboxUnreadTotal: 0,
    inboxTotal: 0,
    offset: 0,
    total: 0,
    emails: [],
    selectedId: null,
    selectedAccount: null,
    selectedMailbox: null,
    currentEmail: null,
    readerReqSeq: 0,
    accountsReqSeq: 0,
    queueReqSeq: 0,
    inboxCountsReqSeq: 0,
    composeBusy: false,
    viewMode: "html",
    allowRemoteImages: true,
    darkEmailMode: true,
    searchQuery: "",
    searchScope: "all",
    searchTimer: null,
    autoReadTimer: null,
    syncing: false,
    ignoreEventsUntil: 0,
    writeChain: Promise.resolve(),
    pendingKey: "",
    pendingKeyTimer: null,
    focusedPane: 1, // 0: sidebar, 1: list, 2: reader
    sidebarIndex: 0,
    sidebarHidden: localStorage.getItem("cairn_sidebar_hidden") === "1",
    mobileDrawerOpen: false,
    mobileReading: false,
    sidebarWidth: Math.max(160, Math.min(460, parseInt(localStorage.getItem("cairn_sidebar_w") || "230", 10) || 230)),
    listWidth: Math.max(240, Math.min(680, parseInt(localStorage.getItem("cairn_list_w") || "340", 10) || 340)),
    deleteArmedKey: null,
    deleteArmedTimer: null,
    lastUndo: null,
    undoToastTimer: null,
    composeInReplyTo: "",
    composeReferences: "",
    composeForwardHtml: "",
    composeForwardHeader: "",
    editingDraft: null,
    editingQueueHandle: null,
    composeDirty: false,
    composeAutosaveTimer: null,
    queuePreview: null,
    globalSearchScope: "all",
    globalSearchAccount: null,
    globalSearchQuery: "",
    globalSearchIgnoreSlashUntil: 0,
    globalSearchResults: [],
    globalSearchTotal: 0,
    globalSearchActiveIdx: 0,
    globalSearchTimer: null,
    globalSearchReqSeq: 0,
    emailsReqSeq: 0,
    mailboxesReqSeq: 0,
    queue: { actions: [], parked: [], errors: [], refused: [] },
  };

  const $ = (id) => document.getElementById(id);

  function setStatus(msg, kind = "") {
    const el = $("status");
    el.textContent = msg;
    el.className = "status-bar" + (kind ? " " + kind : "");
  }

  function esc(s) {
    return String(s ?? "")
      .replaceAll("&", "&amp;")
      .replaceAll("<", "&lt;")
      .replaceAll(">", "&gt;")
      .replaceAll('"', "&quot;")
      .replaceAll("'", "&#39;");
  }

  function formatDate(iso) {
    if (!iso) return "";
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso;
    const now = new Date();
    const sameDay = d.toDateString() === now.toDateString();
    return sameDay
      ? d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })
      : d.toLocaleDateString([], { month: "short", day: "numeric", year: d.getFullYear() !== now.getFullYear() ? "numeric" : undefined });
  }

  function formatSize(bytes) {
    if (!bytes) return "";
    if (bytes < 1024) return bytes + " B";
    if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + " KB";
    return (bytes / (1024 * 1024)).toFixed(1) + " MB";
  }

  let tokenPromptPromise = null;

  function promptForToken() {
    if (!tokenPromptPromise) {
      tokenPromptPromise = Promise.resolve().then(() => {
        const entered = prompt("API token required:");
        const trimmed = entered ? entered.trim() : "";
        if (trimmed) {
          state.token = trimmed;
          localStorage.setItem("cairn_token", state.token);
          connectEventStream();
          return true;
        }
        return false;
      }).finally(() => {
        tokenPromptPromise = null;
      });
    }
    return tokenPromptPromise;
  }

  async function api(path, opts = {}, responseType = "json") {
    const usedToken = state.token;
    const headers = Object.assign({}, opts.headers);
    if (usedToken) headers["Authorization"] = "Bearer " + usedToken;
    const res = await fetch(path, Object.assign({}, opts, { headers }));
    if (res.status === 401) {
      if (window.cairnDesktopToken) throw new Error("Desktop backend authorization failed");
      if (state.token && state.token !== usedToken) {
        return api(path, opts, responseType);
      }
      const ok = await promptForToken();
      if (ok) {
        return api(path, opts, responseType);
      }
      throw new Error("Unauthorized");
    }
    if (res.ok && responseType === "blob") return res.blob();
    const text = await res.text();
    let data = null;
    try { data = text ? JSON.parse(text) : null; } catch {
      if (res.ok) throw new Error("Invalid API response");
    }
    if (!res.ok) {
      const error = new Error((data && data.error) || ("HTTP " + res.status));
      error.status = res.status;
      throw error;
    }
    return data;
  }

  const MAILBOX_LABELS = {
    "inbox": "Inbox",
    "starred": "Starred",
    "important": "Important",
    "sent mail": "Sent",
    "sent messages": "Sent",
    "sent items": "Sent",
    "sent": "Sent",
    "drafts": "Drafts",
    "archive": "Archive",
    "all mail": "All Mail",
    "spam": "Spam",
    "junk": "Junk",
    "junk email": "Junk",
    "trash": "Trash",
    "bin": "Trash",
    "deleted messages": "Trash",
    "deleted items": "Trash",
    "deleted": "Trash",
  };

  const MAILBOX_ORDER = {
    "Inbox": 0,
    "Starred": 1,
    "Important": 2,
    "Sent": 3,
    "Drafts": 4,
    "Archive": 5,
    "All Mail": 6,
    "Spam": 7,
    "Junk": 7,
    "Trash": 8,
  };

  function formatAccountName(raw) {
    const low = String(raw || "").toLowerCase();
    if (low === "gmail") return "Gmail";
    if (low === "icloud") return "iCloud";
    if (low === "outlook") return "Outlook";
    return raw;
  }

  function formatMailboxName(raw, role = null) {
    const s = String(raw || "");
    const mailbox = state.mailboxes.find((b) => b.name === s && b.display_name);
    if (mailbox) return formatMailboxLabel(mailbox);
    const stripped = s.startsWith("[Gmail]/") ? s.slice("[Gmail]/".length) : s;
    const mapped = MAILBOX_LABELS[stripped.toLowerCase()];
    return mapped || MAILBOX_LABELS[role] || stripped;
  }

  function formatMailboxLabel(mailbox) {
    const raw = mailbox.display_name || mailbox.name;
    const stripped = raw.startsWith("[Gmail]/") ? raw.slice("[Gmail]/".length) : raw;
    const label = MAILBOX_LABELS[stripped.toLowerCase()] || MAILBOX_LABELS[mailbox.role] || stripped;
    return mailbox.display_name && mailbox.source ? `${label} (${mailbox.source})` : label;
  }

  function isHiddenMailbox(name, accountName) {
    const low = String(name || "").toLowerCase();
    if (low === "[gmail]/important") return true;
    return String(accountName || "").toLowerCase() === "gmail" && low === "important";
  }

  function sortMailboxes(list) {
    return list.slice().sort((a, b) => {
      const la = formatMailboxLabel(a);
      const lb = formatMailboxLabel(b);
      const ra = MAILBOX_ORDER[la] ?? 99;
      const rb = MAILBOX_ORDER[lb] ?? 99;
      if (ra !== rb) return ra - rb;
      return la.localeCompare(lb);
    });
  }

  function updateSyncButtonLabel() {
    const btn = $("syncBtn");
    if (!btn) return;
    const syncAll = state.unifiedInbox || !state.account;
    const scopeLabel = syncAll ? "all accounts" : formatAccountName(state.account);
    btn.textContent = syncAll && state.accounts.length > 1 ? "Sync All" : "Sync";
    btn.title = `Sync ${scopeLabel} (S)`;
    btn.setAttribute("aria-label", `Sync ${scopeLabel}`);
  }

  function renderAccounts() {
    const allBtn = $("allInboxesBtn");
    if (allBtn) allBtn.classList.toggle("active", state.unifiedInbox);
    const allBadge = $("allInboxesBadge");
    if (allBadge) {
      const unreadSum = state.inboxUnreadTotal;
      const totalSum = state.inboxTotal;
      allBadge.textContent = String(unreadSum > 0 ? unreadSum : totalSum);
      allBadge.classList.toggle("unread", unreadSum > 0);
    }

    const el = $("accounts");
    el.innerHTML = "";
    for (const acc of state.accounts) {
      const btn = document.createElement("button");
      btn.className = "nav-item" + (!state.unifiedInbox && acc.name === state.account ? " active" : "");
      btn.title = acc.name;
      btn.innerHTML = `<span class="nav-name">${esc(formatAccountName(acc.name))}</span>` +
        `<span class="badge${acc.unread > 0 ? " unread" : ""}">${acc.unread > 0 ? acc.unread : acc.total}</span>`;
      btn.onclick = () => selectAccount(acc.name);
      el.appendChild(btn);
    }
    updateSyncButtonLabel();
  }

  function renderMailboxes() {
    const el = $("mailboxes");
    el.innerHTML = "";
    for (const mb of state.mailboxes) {
      const btn = document.createElement("button");
      btn.className = "nav-item" + (!state.unifiedInbox && mb.name === state.mailbox ? " active" : "");
      btn.title = mb.name;
      btn.innerHTML = `<span class="nav-name">${esc(formatMailboxLabel(mb))}</span>` +
        `<span class="badge${mb.unread > 0 ? " unread" : ""}">${mb.unread > 0 ? mb.unread : mb.total}</span>`;
      btn.onclick = () => selectMailbox(mb.name);
      el.appendChild(btn);
    }
  }

  function hasQueuedAction(m) {
    const actions = (state.queue && state.queue.actions) || [];
    const targetId = String(m.id);
    return actions.some((r) => {
      if (!r || r.itemId == null || String(r.itemId) !== targetId) return false;
      const rowAcc = r._account || state.account;
      if (rowAcc !== m.account) return false;
      if (!r.collection) return true;
      return r.collection === m.mailbox || shortMailbox(r.collection) === m.mailbox;
    });
  }

  function renderEmailList() {
    const el = $("emailList");
    const searching = state.searchQuery.length > 0;
    const scopeLabel = state.searchScope === "all"
      ? "All accounts"
      : state.searchScope === "account"
        ? `${formatAccountName(state.account)} (all)`
        : formatMailboxName(state.mailbox);

    $("listTitle").textContent = searching
      ? `Search: ${scopeLabel}`
      : state.unifiedInbox
        ? "All Inboxes"
        : formatMailboxName(state.mailbox);
    $("listMeta").textContent = `${state.total} ${searching ? "matches" : "total"}`;

    const start = state.total === 0 ? 0 : state.offset + 1;
    const end = Math.min(state.offset + state.emails.length, state.total);
    $("pageInfo").textContent = state.total === 0 ? "0" : `${start}-${end} / ${state.total}`;
    $("prevBtn").disabled = state.offset === 0;
    $("nextBtn").disabled = state.offset + PAGE_SIZE >= state.total;

    if (state.emails.length === 0) {
      el.innerHTML = `<div class="empty">${searching ? "No matching emails" : "No emails in this mailbox"}</div>`;
      return;
    }

    el.innerHTML = "";
    for (const m of state.emails) {
      const isUnread = !(m.flags || []).includes("\\Seen");
      const wrap = document.createElement("div");
      wrap.className = "email-swipe-wrap";

      const archiveTarget = getArchiveMailbox(m.account, m.mailbox);
      const canArchive = Boolean(archiveTarget) && archiveTarget !== m.mailbox;
      const rightBg = document.createElement("div");
      rightBg.className = "email-swipe-bg email-swipe-bg-right" + (canArchive ? "" : " read-toggle");
      rightBg.setAttribute("aria-hidden", "true");
      rightBg.innerHTML = canArchive
        ? `${READER_ICONS.archive}<span>Archive</span>`
        : `${isUnread ? READER_ICONS.mailOpen : READER_ICONS.mail}<span>${isUnread ? "Read" : "Unread"}</span>`;

      const leftBg = document.createElement("div");
      leftBg.className = "email-swipe-bg email-swipe-bg-left";
      leftBg.setAttribute("aria-hidden", "true");
      leftBg.innerHTML = `<span>Delete</span>${READER_ICONS.trash}`;

      const btn = document.createElement("button");
      btn.className = "email-row" + (isUnread ? " unread" : "") + (m.id === state.selectedId && m.mailbox === state.selectedMailbox && m.account === state.selectedAccount ? " active" : "");
      const sender = m.from_name || m.from || "(unknown)";
      const extras = [];
      if (searching && state.searchScope === "all") extras.push(`${formatAccountName(m.account)} · ${formatMailboxName(m.mailbox)}`);
      else if (searching && state.searchScope === "account") extras.push(formatMailboxName(m.mailbox));
      else if (!searching && state.unifiedInbox) extras.push(formatAccountName(m.account));
      if (hasQueuedAction(m)) extras.push("queued");
      if (m.has_attachment) extras.push("📎 attachment");
      if (m.size) extras.push(formatSize(m.size));
      btn.innerHTML =
        `<div class="row-top">` +
          `<span class="row-sender">${isUnread ? '<span class="unread-dot"></span>' : ""}<span class="row-sender-text">${esc(sender)}</span></span>` +
          `<span class="row-date">${esc(formatDate(m.date))}</span>` +
        `</div>` +
        `<div class="row-subject">${esc(m.subject || "(no subject)")}</div>` +
        (extras.length ? `<div class="row-meta">${esc(extras.join(" · "))}</div>` : "");
      btn.dataset.id = String(m.id);
      btn.dataset.account = m.account;
      btn.dataset.mailbox = m.mailbox;
      attachEmailRowSwipe(btn, rightBg, leftBg, m, canArchive, isUnread);
      wrap.appendChild(rightBg);
      wrap.appendChild(leftBg);
      wrap.appendChild(btn);
      el.appendChild(wrap);
    }
    const active = el.querySelector(".email-row.active");
    if (active) active.scrollIntoView({ block: "nearest" });
  }

  const SWIPE_ACTION_THRESHOLD = 88;
  const SWIPE_LOCK_DISTANCE = 10;

  function attachEmailRowSwipe(btn, rightBg, leftBg, m, canArchive, isUnread) {
    let startX = 0;
    let startY = 0;
    let dx = 0;
    let mode = null; // null | "h" | "v"
    let active = false;
    let suppressClickUntil = 0;

    btn.onclick = () => {
      if (Date.now() < suppressClickUntil) return;
      selectEmail(m.id, m.account, m.mailbox);
    };

    const resetVisual = (animate = true) => {
      btn.classList.remove("swiping");
      if (animate) btn.classList.add("swipe-settle");
      btn.style.transform = "translateX(0)";
      rightBg.style.opacity = "0";
      leftBg.style.opacity = "0";
      rightBg.classList.remove("ready");
      leftBg.classList.remove("ready");
    };

    btn.addEventListener("touchstart", (e) => {
      if (!isMobileViewport() || !e.touches || e.touches.length !== 1) return;
      const t = e.touches[0];
      // Leave left edge to the drawer-open edge gesture.
      if (t.clientX <= 26) return;
      startX = t.clientX;
      startY = t.clientY;
      dx = 0;
      mode = null;
      active = true;
      btn.classList.remove("swipe-settle");
    }, { passive: true });

    btn.addEventListener("touchmove", (e) => {
      if (!active || !e.touches || e.touches.length !== 1) return;
      const t = e.touches[0];
      const curDx = t.clientX - startX;
      const curDy = t.clientY - startY;
      if (!mode) {
        if (Math.abs(curDx) < SWIPE_LOCK_DISTANCE && Math.abs(curDy) < SWIPE_LOCK_DISTANCE) return;
        mode = Math.abs(curDx) > Math.abs(curDy) * 1.25 ? "h" : "v";
        if (mode === "h") btn.classList.add("swiping");
      }
      if (mode !== "h") return;
      e.preventDefault();
      dx = Math.max(-160, Math.min(160, curDx));
      btn.style.transform = `translateX(${dx}px)`;
      const progress = Math.min(1, Math.abs(dx) / SWIPE_ACTION_THRESHOLD);
      const ready = Math.abs(dx) >= SWIPE_ACTION_THRESHOLD;
      if (dx > 0) {
        rightBg.style.opacity = String(0.25 + progress * 0.75);
        leftBg.style.opacity = "0";
        rightBg.classList.toggle("ready", ready);
        leftBg.classList.remove("ready");
      } else if (dx < 0) {
        leftBg.style.opacity = String(0.25 + progress * 0.75);
        rightBg.style.opacity = "0";
        leftBg.classList.toggle("ready", ready);
        rightBg.classList.remove("ready");
      } else {
        rightBg.style.opacity = "0";
        leftBg.style.opacity = "0";
      }
    }, { passive: false });

    const finishSwipe = () => {
      if (!active) return;
      active = false;
      if (mode !== "h") {
        resetVisual(false);
        return;
      }
      suppressClickUntil = Date.now() + 360;
      const finalDx = dx;
      dx = 0;
      mode = null;

      if (finalDx <= -SWIPE_ACTION_THRESHOLD) {
        if (isTrashMailbox(m.mailbox) && !window.confirm("Delete this email from Trash permanently?")) {
          resetVisual(true);
          return;
        }
        btn.classList.remove("swiping");
        btn.classList.add("swipe-settle");
        btn.style.transform = "translateX(-110%)";
        leftBg.style.opacity = "1";
        setTimeout(() => deleteCurrentEmail(m, { confirmed: true }), 150);
        return;
      }

      if (finalDx >= SWIPE_ACTION_THRESHOLD) {
        if (canArchive) {
          btn.classList.remove("swiping");
          btn.classList.add("swipe-settle");
          btn.style.transform = "translateX(110%)";
          rightBg.style.opacity = "1";
          setTimeout(() => archiveCurrentEmail(m), 150);
        } else {
          resetVisual(true);
          toggleFlag(m, "\\Seen", isUnread);
        }
        return;
      }

      resetVisual(true);
    };

    btn.addEventListener("touchend", finishSwipe, { passive: true });
    btn.addEventListener("touchcancel", () => {
      if (!active) return;
      active = false;
      mode = null;
      dx = 0;
      resetVisual(true);
    }, { passive: true });
  }

