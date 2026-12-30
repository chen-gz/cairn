  function enqueueWrite(fn) {
    const next = state.writeChain.then(fn, fn);
    state.writeChain = next.catch(() => {});
    return next;
  }

  function isCurrentEmail(m) {
    return Boolean(
      state.currentEmail &&
      state.currentEmail.id === m.id &&
      state.currentEmail.account === m.account &&
      state.currentEmail.mailbox === m.mailbox
    );
  }

  async function refreshCurrentEmail() {
    const current = state.currentEmail;
    if (!current) return;
    const seq = ++state.readerReqSeq;
    const stillSelected = () => seq === state.readerReqSeq && isCurrentEmail(current);
    const mailbox = encodeURIComponent(current.mailbox);
    try {
      const refreshed = await api(`/accounts/${encodeURIComponent(current.account)}/emails/${current.id}?mailbox=${mailbox}`);
      if (stillSelected() && pendingFlagWrites === 0 && !sameFlags(refreshed.flags, state.currentEmail.flags)) {
        state.currentEmail = refreshed;
        renderReader();
      }
    } catch (err) {
      // A missing body or a failed request does not establish that the item is gone.
      if (!stillSelected() || err.status !== 404 || err.message !== "email not found") return;
      cancelAutoRead();
      clearDeleteArm();
      state.selectedId = null;
      state.selectedAccount = null;
      state.selectedMailbox = null;
      state.currentEmail = null;
      setMobileReading(false);
      renderEmailList();
      renderReader();
      setStatus("Message was moved or deleted from this mailbox.");
    }
  }

  async function cancelQueueRow(row, accountName) {
    const acc = accountName || state.account;
    try {
      await api(`/accounts/${encodeURIComponent(acc)}/queue/${encodeURIComponent(row)}`, { method: "DELETE" });
      setStatus("Cancelled queued action", "ok");
      await loadAccounts();
      await loadMailboxes();
      await loadQueue();
      await loadEmails();
    } catch (err) {
      setStatus("Cancel failed: " + err.message, "err");
    }
  }

  function adjustUnreadCounts(accountName, mailboxName, delta) {
    const acc = state.accounts.find((a) => a.name === accountName);
    if (acc) acc.unread = Math.max(0, (acc.unread || 0) + delta);
    if (mailboxName && mailboxName.toUpperCase() === "INBOX") {
      state.inboxUnreadTotal = Math.max(0, (state.inboxUnreadTotal || 0) + delta);
    }
    if (state.account === accountName) {
      const mb = state.mailboxes.find((b) => b.name === mailboxName);
      if (mb) mb.unread = Math.max(0, (mb.unread || 0) + delta);
    }
    renderAccounts();
    renderMailboxes();
  }

  let pendingFlagWrites = 0;

  async function toggleFlag(m, flag, add) {
    if (flag === "\\Seen") cancelAutoRead();
    const prevFlags = (m.flags || []).slice();
    const wasSeen = prevFlags.includes("\\Seen");
    const nextSet = new Set(prevFlags);
    if (add) nextSet.add(flag); else nextSet.delete(flag);
    const nextFlags = Array.from(nextSet);
    const isSeenNow = nextFlags.includes("\\Seen");
    const unreadDelta = (flag === "\\Seen" && wasSeen !== isSeenNow) ? (isSeenNow ? -1 : 1) : 0;

    // Optimistically update UI immediately (only touch reader if still viewing this exact email).
    m.flags = nextFlags;
    const listRow = state.emails.find((e) => e.id === m.id && e.account === m.account && e.mailbox === m.mailbox);
    if (listRow) listRow.flags = nextFlags.slice();
    if (isCurrentEmail(m)) state.currentEmail.flags = nextFlags.slice();
    if (unreadDelta !== 0) adjustUnreadCounts(m.account, m.mailbox, unreadDelta);
    renderEmailList();
    if (isCurrentEmail(m)) renderReader();

    pendingFlagWrites += 1;
    try {
      const result = await enqueueWrite(() =>
        api(`/accounts/${encodeURIComponent(m.account)}/emails/${m.id}/flags`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ mailbox: m.mailbox, add: add ? [flag] : [], remove: add ? [] : [flag] }),
        })
      );
      if (result?.mirrored || result?.ok === false) {
        await Promise.allSettled([
          loadQueue(), loadAccounts(), loadMailboxes(),
          loadEmails({ silent: true }), refreshUnifiedInboxCounts(),
        ]);
      } else {
        await loadQueue();
      }
      if (result?.ok === false) {
        const actual = state.emails.find((e) => e.id === m.id && e.account === m.account && e.mailbox === m.mailbox);
        if (actual && isCurrentEmail(m)) {
          state.currentEmail.flags = (actual.flags || []).slice();
          syncReaderFlagsInPlace(state.currentEmail);
        }
        setStatus("Flag update incomplete; check Queue", "err");
      } else {
        setStatus(`Queued ${add ? "+" : "-"}${flag} (click Sync to push)`, "ok");
      }
    } catch (err) {
      m.flags = prevFlags;
      const r = state.emails.find((e) => e.id === m.id && e.account === m.account && e.mailbox === m.mailbox);
      if (r) r.flags = prevFlags.slice();
      if (isCurrentEmail(m)) state.currentEmail.flags = prevFlags.slice();
      if (unreadDelta !== 0) adjustUnreadCounts(m.account, m.mailbox, -unreadDelta);
      renderEmailList();
      if (isCurrentEmail(m)) renderReader();
      setStatus("Flag failed: " + err.message, "err");
    } finally {
      pendingFlagWrites -= 1;
    }
  }

  function removeEmailFromView(m) {
    const idx = state.emails.findIndex(
      (e) => e.id === m.id && e.account === m.account && e.mailbox === m.mailbox
    );
    if (idx !== -1) {
      state.emails.splice(idx, 1);
      state.total = Math.max(0, state.total - 1);
    }

    const wasSelected = state.selectedId === m.id && state.selectedAccount === m.account && state.selectedMailbox === m.mailbox;
    if (!wasSelected) { renderEmailList(); return; }
    cancelAutoRead();
    if (isMobileViewport() && !state.mobileReading) {
      if (wasSelected) {
        state.selectedId = null;
        state.selectedAccount = null;
        state.selectedMailbox = null;
        state.currentEmail = null;
        renderReader();
      }
      renderEmailList();
      return;
    }

    if (state.emails.length > 0) {
      const nextIdx = idx === -1 ? 0 : Math.min(idx, state.emails.length - 1);
      const next = state.emails[nextIdx];
      renderEmailList();
      selectEmail(next.id, next.account, next.mailbox);
    } else {
      state.selectedId = null;
      state.selectedAccount = null;
      state.selectedMailbox = null;
      state.currentEmail = null;
      setMobileReading(false);
      renderEmailList();
      renderReader();
    }
  }

  function isTrashMailbox(name) {
    const folder = state.mailboxes?.find(m => m.name === name);
    const low = String(folder?.display_name || name || "").toLowerCase();
    return folder?.role === "trash" || low.includes("trash") || low.includes("deleted") || low === "bin" || low.endsWith("/bin");
  }

  function isUntrustedMailbox(name) {
    const low = String(name || "").toLowerCase();
    return isTrashMailbox(name) || low.includes("spam") || low.includes("junk");
  }

  function clearDeleteArm() {
    state.deleteArmedKey = null;
    if (state.deleteArmedTimer) {
      clearTimeout(state.deleteArmedTimer);
      state.deleteArmedTimer = null;
    }
  }

  function hideUndoToast() {
    if (state.undoToastTimer) {
      clearTimeout(state.undoToastTimer);
      state.undoToastTimer = null;
    }
    $("undoToast").hidden = true;
    state.lastUndo = null;
  }

  function showUndoToast(message, undoInfo) {
    if (state.undoToastTimer) clearTimeout(state.undoToastTimer);
    state.lastUndo = undoInfo;
    $("undoToastMsg").textContent = message;
    $("undoToast").hidden = false;
    state.undoToastTimer = setTimeout(hideUndoToast, 6000);
  }

  function findQueueHandleForItem(actions, itemId, mailbox, kind) {
    const target = String(itemId);
    const allowedKinds = Array.isArray(kind) ? kind : (kind ? [kind] : null);
    for (let i = actions.length - 1; i >= 0; i--) {
      const r = actions[i];
      if (!r || r.itemId == null || String(r.itemId) !== target) continue;
      if (allowedKinds && r.kind && !allowedKinds.includes(r.kind)) continue;
      if (mailbox && r.collection && r.collection !== mailbox && shortMailbox(r.collection) !== mailbox) continue;
      return String(r.handle ?? r.row);
    }
    return null;
  }

  async function undoLastAction() {
    const u = state.lastUndo;
    if (!u) return;
    hideUndoToast();
    try {
      const qData = await api(`/accounts/${encodeURIComponent(u.account)}/queue`);
      const actions = (qData && qData.actions) || [];
      const handle = findQueueHandleForItem(actions, u.id, u.mailbox, u.kind);
      if (!handle) {
        setStatus("Nothing to undo (already applied or synced)", "err");
        return;
      }
      await api(`/accounts/${encodeURIComponent(u.account)}/queue/${encodeURIComponent(handle)}`, {
        method: "DELETE",
      });
      await loadAccounts();
      await loadMailboxes();
      await loadQueue();
      await loadEmails();
      setStatus(`Undid ${u.label}`, "ok");
    } catch (err) {
      setStatus("Undo failed: " + err.message, "err");
    }
  }

  function getArchiveMailbox(accountName, fromMailbox = null) {
    if (accountName === state.account && state.mailboxes.length > 0) {
      const origin = state.mailboxes.find((b) => b.name === fromMailbox);
      const candidates = origin?.source ? state.mailboxes.filter((b) => b.source === origin.source) : state.mailboxes;
      const arch = candidates.find((b) => b.role === "archive" || (b.display_name || b.name).toLowerCase() === "archive");
      if (arch) return arch.name;
      const allMail = candidates.find((b) => {
        const low = (b.display_name || b.name).toLowerCase();
        return low === "[gmail]/all mail" || low === "all mail";
      });
      if (allMail) return allMail.name;
      if (origin?.source && state.mailboxes.some((b) => b.source && b.source !== origin.source)) return null;
    }
    const low = String(accountName || "").toLowerCase();
    if (low === "gmail") return "[Gmail]/All Mail";
    if (low === "icloud") return "Archive";
    return "Archive";
  }

  const pendingMessageActions = new Set();

  function currentListScopeKey() {
    return JSON.stringify([state.unifiedInbox, state.account, state.mailbox, state.searchQuery, state.searchScope]);
  }

  function snapshotEmailRemoval(m) {
    const idx = state.emails.findIndex(
      (e) => e.id === m.id && e.account === m.account && e.mailbox === m.mailbox
    );
    const wasUnread = !(m.flags || []).includes("\\Seen");
    return {
      scopeKey: currentListScopeKey(),
      idx,
      row: idx !== -1 ? state.emails[idx] : m,
      wasSelected: state.selectedId === m.id && state.selectedAccount === m.account && state.selectedMailbox === m.mailbox,
      wasUnread,
      account: m.account,
      mailbox: m.mailbox,
    };
  }

  function restoreEmailRemoval(snap) {
    if (snap.wasUnread) adjustUnreadCounts(snap.account, snap.mailbox, 1);
    if (currentListScopeKey() !== snap.scopeKey) return;
    const exists = state.emails.some(
      (e) => e.id === snap.row.id && e.account === snap.row.account && e.mailbox === snap.row.mailbox
    );
    if (!exists && snap.idx !== -1) {
      state.emails.splice(Math.min(snap.idx, state.emails.length), 0, snap.row);
      state.total += 1;
    }
    renderEmailList();
    if (snap.wasSelected && !state.currentEmail) {
      selectEmail(snap.row.id, snap.row.account, snap.row.mailbox);
    }
  }

  async function archiveCurrentEmail(m) {
    const key = JSON.stringify([m.account, m.mailbox, m.id]);
    if (pendingMessageActions.has(key)) return;
    const targetMailbox = getArchiveMailbox(m.account, m.mailbox);
    if (!targetMailbox || m.mailbox === targetMailbox) {
      setStatus("Already in Archive");
      return;
    }
    clearDeleteArm();
    cancelAutoRead();
    const shouldRemove = (!state.searchQuery && state.unifiedInbox) || state.searchScope === "mailbox" || state.searchQuery.length === 0;
    const snap = shouldRemove ? snapshotEmailRemoval(m) : null;
    if (snap) {
      if (snap.wasUnread) adjustUnreadCounts(m.account, m.mailbox, -1);
      removeEmailFromView(m);
    }
    pendingMessageActions.add(key);
    try {
      await enqueueWrite(() => api(`/accounts/${encodeURIComponent(m.account)}/emails/${m.id}/move`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ from: m.mailbox, to: targetMailbox }),
      }));
      await Promise.allSettled([
        loadQueue(),
        loadAccounts(),
        loadMailboxes(),
        refreshUnifiedInboxCounts(),
      ]);
      const shortSubj = (m.subject || "(no subject)").slice(0, 36);
      const targetLabel = formatMailboxName(targetMailbox);
      showUndoToast(`Archived "${shortSubj}" → ${targetLabel}`, {
        account: m.account,
        mailbox: m.mailbox,
        id: m.id,
        kind: "move",
        label: "archive",
      });
      setStatus(`Queued archive to ${targetLabel} (u to undo, Sync to push)`, "ok");
    } catch (err) {
      if (snap) restoreEmailRemoval(snap);
      setStatus("Archive failed: " + err.message, "err");
    } finally { pendingMessageActions.delete(key); }
  }

  function updateDeleteBtnState() {
    const btn = $("deleteBtn");
    if (!btn || !state.currentEmail) return;
    const m = state.currentEmail;
    const armed = state.deleteArmedKey === `${m.account}:${m.mailbox}:${m.id}`;
    btn.classList.toggle("armed", armed);
    const label = btn.querySelector("span");
    if (label) label.textContent = armed ? "Confirm? (d)" : "Delete";
    else btn.textContent = armed ? "Confirm? (d)" : "Delete";
  }

  async function deleteCurrentEmail(m, opts = {}) {
    const key = JSON.stringify([m.account, m.mailbox, m.id]);
    if (pendingMessageActions.has(key)) return;
    const inTrash = isTrashMailbox(m.mailbox);
    const delKey = `${m.account}:${m.mailbox}:${m.id}`;
    if (inTrash && !opts.confirmed && state.deleteArmedKey !== delKey) {
      clearDeleteArm();
      state.deleteArmedKey = delKey;
      state.deleteArmedTimer = setTimeout(() => {
        if (state.deleteArmedKey === delKey) {
          clearDeleteArm();
          updateDeleteBtnState();
        }
      }, 3000);
      updateDeleteBtnState();
      setStatus("Press d or click Confirm? again to delete from Trash");
      return;
    }

    clearDeleteArm();
    cancelAutoRead();
    const snap = snapshotEmailRemoval(m);
    if (snap.wasUnread) adjustUnreadCounts(m.account, m.mailbox, -1);
    removeEmailFromView(m);
    pendingMessageActions.add(key);
    try {
      await enqueueWrite(() => api(`/accounts/${encodeURIComponent(m.account)}/emails/${m.id}?mailbox=${encodeURIComponent(m.mailbox)}`, {
        method: "DELETE",
      }));
      await Promise.allSettled([
        loadQueue(),
        loadAccounts(),
        loadMailboxes(),
        refreshUnifiedInboxCounts(),
      ]);
      const shortSubj = (m.subject || "(no subject)").slice(0, 36);
      showUndoToast(`Deleted "${shortSubj}"`, {
        account: m.account,
        mailbox: m.mailbox,
        id: m.id,
        kind: inTrash ? "remove" : "move",
        label: "delete",
      });
      setStatus("Queued delete (u to undo, Sync to push)", "ok");
    } catch (err) {
      restoreEmailRemoval(snap);
      setStatus("Delete failed: " + err.message, "err");
    } finally { pendingMessageActions.delete(key); }
  }

  async function runSync(queueOnly = false) {
    if (state.syncing) return;
    const syncBtn = $("syncBtn");
    const applyBtn = $("applyLocalBtn");
    const syncNowBtn = $("syncNowBtn");
    syncBtn.disabled = true;
    applyBtn.disabled = true;
    syncNowBtn.disabled = true;
    state.syncing = true;
    if (liveRefreshTimer) {
      clearTimeout(liveRefreshTimer);
      liveRefreshTimer = null;
    }
    const syncAll = state.unifiedInbox;
    const syncLabel = syncAll ? "all accounts" : (state.account || "all");
    setStatus(queueOnly ? `Applying local queue (${syncLabel})...` : `Syncing ${syncLabel}...`);
    try {
      const base = (!syncAll && state.account) ? `/accounts/${encodeURIComponent(state.account)}/sync` : "/sync";
      const url = queueOnly ? `${base}?queue_only=1` : base;
      const result = await enqueueWrite(() => api(url, { method: "POST" }));
      await Promise.all([
        loadAccounts(),
        loadMailboxes(),
        loadEmails({ silent: true }),
        loadQueue(),
      ]);
      await refreshCurrentEmail();
      if (result?.message) setStatus(result.message, result.status === "partial" ? "warn" : "err");
      else if (result?.status === "retryable") setStatus("Sync incomplete; retry when available", "err");
      else if (result?.ok !== true) setStatus("Sync incomplete; check Queue", "warn");
      else setStatus(queueOnly ? "Applied local queue" : "Synced", "ok");
    } catch (err) {
      setStatus("Sync failed: " + err.message, "err");
    } finally {
      state.syncing = false;
      state.ignoreEventsUntil = Date.now() + 1000;
      if (liveRefreshPending) scheduleLiveRefresh();
      syncBtn.disabled = false;
      applyBtn.disabled = false;
      syncNowBtn.disabled = false;
      if (!$("passwordModal").hidden && !passwordBusy) {
        $("submitPasswordBtn").disabled = false;
        $("retryPasswordCheckBtn").disabled = false;
        if ($("updatePasswordStatus").textContent.startsWith("Sync is currently running.")) {
          $("updatePasswordStatus").textContent = "";
          $("updatePasswordStatus").dataset.error = "false";
        }
      }
    }
  }

  async function loadAccounts() {
    const seq = ++state.accountsReqSeq;
    const data = await api("/accounts");
    if (seq !== state.accountsReqSeq) return;
    const nextAccounts = data.accounts || [];
    const prevSig = JSON.stringify(state.accounts);
    const nextSig = JSON.stringify(nextAccounts);
    const needDefault = !state.account && nextAccounts.length > 0;
    state.accounts = nextAccounts;
    if (needDefault) {
      const def = state.accounts.find((a) => a.is_default) || state.accounts[0];
      state.account = def.name;
    }
    if (needDefault || prevSig !== nextSig) {
      renderAccounts();
    }
  }

  async function loadMailboxes(opts = {}) {
    if (!state.account) return;
    const forceRender = Boolean(opts && opts.forceRender);
    const seq = ++state.mailboxesReqSeq;
    const reqAccount = state.account;
    const data = await api(`/accounts/${encodeURIComponent(reqAccount)}/mailboxes`);
    if (seq !== state.mailboxesReqSeq || state.account !== reqAccount) return;
    const nextMailboxes = sortMailboxes((data.mailboxes || []).filter((m) => !isHiddenMailbox(m.display_name || m.name, reqAccount)));
    const prevSig = JSON.stringify([state.mailboxes, state.mailbox]);
    state.mailboxes = nextMailboxes;
    if (!state.mailboxes.some((m) => m.name === state.mailbox)) {
      const inbox = state.mailboxes.find((m) => m.role === "inbox") || state.mailboxes.find((m) => (m.display_name || m.name).toUpperCase() === "INBOX") || state.mailboxes[0];
      state.mailbox = inbox ? inbox.name : "INBOX";
    }
    const nextSig = JSON.stringify([state.mailboxes, state.mailbox]);
    if (forceRender || prevSig !== nextSig) {
      renderMailboxes();
    }
  }

  async function refreshUnifiedInboxCounts() {
    const seq = ++state.inboxCountsReqSeq;
    try {
      const data = await api("/emails?scope=inboxes&limit=1&offset=0");
      if (seq !== state.inboxCountsReqSeq) return;
      const nextTotal = data.total || 0;
      const nextUnread = data.unread || 0;
      if (nextTotal !== state.inboxTotal || nextUnread !== state.inboxUnreadTotal) {
        state.inboxTotal = nextTotal;
        state.inboxUnreadTotal = nextUnread;
        renderAccounts();
      }
    } catch {}
  }

  async function loadEmails(opts = {}) {
    const silent = Boolean(opts && opts.silent);
    if (!state.account && state.searchScope !== "all" && !state.unifiedInbox) return;
    const seq = ++state.emailsReqSeq;
    if (!silent) {
      $("emailList").innerHTML = `<div class="empty">Loading...</div>`;
    }
    let url;
    if (state.searchQuery.length > 0) {
      const params = new URLSearchParams({
        q: state.searchQuery,
        scope: state.searchScope,
        limit: String(PAGE_SIZE),
        offset: String(state.offset),
      });
      if (state.searchScope !== "all" && state.account) params.set("account", state.account);
      if (state.searchScope === "mailbox") params.set("mailbox", state.mailbox);
      url = `/emails?${params.toString()}`;
    } else if (state.unifiedInbox) {
      url = `/emails?scope=inboxes&limit=${PAGE_SIZE}&offset=${state.offset}`;
    } else {
      url = `/accounts/${encodeURIComponent(state.account)}/emails?mailbox=${encodeURIComponent(state.mailbox)}&limit=${PAGE_SIZE}&offset=${state.offset}`;
    }
    const data = await api(url);
    if (seq !== state.emailsReqSeq) return;
    const nextEmails = data.emails || [];
    const nextTotal = data.total || 0;
    const nextUnread = data.unread || 0;
    const changed = nextTotal !== state.total || JSON.stringify(nextEmails) !== JSON.stringify(state.emails);
    state.emails = nextEmails;
    state.total = nextTotal;
    if (!state.searchQuery && state.unifiedInbox) {
      if (nextTotal !== state.inboxTotal || nextUnread !== state.inboxUnreadTotal) {
        state.inboxTotal = nextTotal;
        state.inboxUnreadTotal = nextUnread;
        renderAccounts();
      }
    }
    if (!silent || changed) {
      renderEmailList();
    }
    if (state.currentEmail && pendingFlagWrites === 0) {
      const cur = state.currentEmail;
      const updated = nextEmails.find((x) => x.id === cur.id && x.account === cur.account && x.mailbox === cur.mailbox);
      if (updated && !sameFlags(cur.flags, updated.flags)) {
        cur.flags = (updated.flags || []).slice();
        syncReaderFlagsInPlace(cur);
      } else if (!updated && silent && !state.syncing) {
        // A list page can change when new mail arrives. Check the item itself
        // before clearing the reader.
        await refreshCurrentEmail();
      }
    }
  }

  async function selectAllInboxes() {
    cancelAutoRead();
    clearDeleteArm();
    setMobileDrawerOpen(false);
    setMobileReading(false);
    state.unifiedInbox = true;
    state.offset = 0;
    state.selectedId = null;
    state.currentEmail = null;
    state.searchQuery = "";
    $("filterInput").value = "";
    renderAccounts();
    renderMailboxes();
    renderReader();
    await loadEmails();
    await loadQueue();
  }

  function cancelAutoRead() {
    if (state.autoReadTimer) {
      clearTimeout(state.autoReadTimer);
      state.autoReadTimer = null;
    }
  }

  function scheduleAutoRead(m) {
    cancelAutoRead();
    if ((m.flags || []).includes("\\Seen")) return;
    const targetId = m.id;
    const targetAccount = m.account;
    const targetMailbox = m.mailbox;
    state.autoReadTimer = setTimeout(() => {
      state.autoReadTimer = null;
      if (
        !state.currentEmail ||
        state.currentEmail.id !== targetId ||
        state.currentEmail.account !== targetAccount ||
        state.currentEmail.mailbox !== targetMailbox
      ) return;
      if ((state.currentEmail.flags || []).includes("\\Seen")) return;
      toggleFlag(state.currentEmail, "\\Seen", true);
    }, 350);
  }

  async function selectAccount(name) {
    cancelAutoRead();
    setMobileDrawerOpen(false);
    setMobileReading(false);
    const sameAccount = state.account === name;
    state.unifiedInbox = false;
    state.account = name;
    state.offset = 0;
    state.selectedId = null;
    state.currentEmail = null;
    state.searchQuery = "";
    $("filterInput").value = "";
    renderAccounts();
    if (sameAccount) renderMailboxes();
    renderReader();
    await loadMailboxes({ forceRender: true });
    await loadEmails();
    await loadQueue();
  }

  async function selectMailbox(name) {
    cancelAutoRead();
    setMobileDrawerOpen(false);
    setMobileReading(false);
    state.unifiedInbox = false;
    state.mailbox = name;
    state.offset = 0;
    state.selectedId = null;
    state.currentEmail = null;
    state.searchQuery = "";
    $("filterInput").value = "";
    renderAccounts();
    renderMailboxes();
    renderReader();
    await loadEmails();
    await loadQueue();
  }

  async function selectEmail(id, accountName, mailboxName) {
    cancelAutoRead();
    cancelReaderImageLoading();
    clearDeleteArm();
    const acc = accountName || state.account;
    const mb = mailboxName || state.mailbox;
    const seq = ++state.readerReqSeq;
    state.currentEmail = null;
    state.selectedId = id;
    state.selectedAccount = acc;
    state.selectedMailbox = mb;
    state.allowRemoteImages = !isUntrustedMailbox(mb);
    setMobileReading(true);
    renderEmailList();
    $("reader").innerHTML =
      `<div class="reader-header"><div class="reader-mobile-bar"><button id="mobileBackBtn" class="mobile-back-btn" type="button" aria-label="Back to list"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="m15 18-6-6 6-6"/></svg><span>Back</span></button></div></div>` +
      `<div class="empty">Loading message...</div>`;
    const loadingBackBtn = $("mobileBackBtn");
    if (loadingBackBtn) loadingBackBtn.onclick = handleMobileBack;
    try {
      const qs = mb ? `?mailbox=${encodeURIComponent(mb)}` : "";
      const data = await api(`/accounts/${encodeURIComponent(acc)}/emails/${id}${qs}`);
      if (seq !== state.readerReqSeq || state.selectedId !== id || state.selectedAccount !== acc || state.selectedMailbox !== mb) return;
      state.currentEmail = data;
      renderReader();
      scheduleAutoRead(data);
    } catch (err) {
      if (seq !== state.readerReqSeq || state.selectedId !== id || state.selectedAccount !== acc || state.selectedMailbox !== mb) return;
      $("reader").innerHTML =
        `<div class="reader-header"><div class="reader-mobile-bar"><button id="mobileBackBtn" class="mobile-back-btn" type="button" aria-label="Back to list"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="m15 18-6-6 6-6"/></svg><span>Back</span></button></div></div>` +
        `<div class="empty">Failed to load email: ${esc(err.message)}</div>`;
      const errBackBtn = $("mobileBackBtn");
      if (errBackBtn) errBackBtn.onclick = handleMobileBack;
      setStatus(err.message, "err");
    }
  }

  function triggerSearch() {
    clearTimeout(state.searchTimer);
    state.searchTimer = setTimeout(() => {
      state.searchQuery = $("filterInput").value.trim();
      state.offset = 0;
      loadEmails().catch((err) => setStatus(err.message, "err"));
    }, 220);
  }

  $("filterInput").addEventListener("input", triggerSearch);
  $("filterInput").addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      $("filterInput").value = "";
      triggerSearch();
    }
  });
  $("scopeSelect").addEventListener("change", () => {
    state.searchScope = $("scopeSelect").value;
    if (state.searchQuery.length > 0) {
      state.offset = 0;
      loadEmails().catch((err) => setStatus(err.message, "err"));
    }
  });
  $("prevBtn").addEventListener("click", () => {
    state.offset = Math.max(0, state.offset - PAGE_SIZE);
    loadEmails();
  });
  $("nextBtn").addEventListener("click", () => {
    if (state.offset + PAGE_SIZE < state.total) {
      state.offset += PAGE_SIZE;
      loadEmails();
    }
  });

