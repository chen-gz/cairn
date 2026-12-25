  function highlightSearchText(text, query) {
    const raw = String(text || "");
    const q = String(query || "").trim();
    if (!q) return esc(raw);
    const lowRaw = raw.toLowerCase();
    const lowQ = q.toLowerCase();
    if (lowRaw.length !== raw.length) return esc(raw);
    let out = "";
    let pos = 0;
    let idx = lowRaw.indexOf(lowQ, pos);
    while (idx !== -1) {
      out += esc(raw.slice(pos, idx));
      out += `<mark class="search-hl">${esc(raw.slice(idx, idx + q.length))}</mark>`;
      pos = idx + q.length;
      idx = lowRaw.indexOf(lowQ, pos);
    }
    out += esc(raw.slice(pos));
    return out;
  }

  function renderGlobalSearchScopes() {
    const el = $("globalSearchScopes");
    if (!el) return;
    const opts = [{ key: "all", scope: "all", account: null, label: "All accounts" }];
    for (const acc of state.accounts) {
      opts.push({ key: `account:${acc.name}`, scope: "account", account: acc.name, label: formatAccountName(acc.name) });
    }
    if (!state.unifiedInbox && state.mailbox) {
      opts.push({ key: "mailbox", scope: "mailbox", account: state.account, label: formatMailboxName(state.mailbox) });
    }
    const curKey = state.globalSearchScope === "account"
      ? `account:${state.globalSearchAccount || state.account || ""}`
      : state.globalSearchScope;
    if (!opts.some((o) => o.key === curKey)) {
      state.globalSearchScope = "all";
      state.globalSearchAccount = null;
    }
    const activeKey = state.globalSearchScope === "account"
      ? `account:${state.globalSearchAccount || state.account || ""}`
      : state.globalSearchScope;
    el.innerHTML = "";
    for (const o of opts) {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "scope-chip" + (activeKey === o.key ? " active" : "");
      btn.textContent = o.label;
      btn.onclick = () => {
        state.globalSearchScope = o.scope;
        state.globalSearchAccount = o.account;
        renderGlobalSearchScopes();
        runGlobalSearch({ immediate: true });
        $("globalSearchInput").focus();
      };
      el.appendChild(btn);
    }
  }

  function getGlobalSearchItems() {
    if (state.globalSearchQuery.length > 0) return state.globalSearchResults;
    return state.emails.slice(0, 8);
  }

  function renderGlobalSearchResults(opts = {}) {
    const el = $("globalSearchResults");
    const meta = $("globalSearchMeta");
    const viewAllBtn = $("globalSearchViewAllBtn");
    if (!el) return;
    const q = state.globalSearchQuery;
    const items = getGlobalSearchItems();
    const loading = Boolean(opts.loading);
    const errMsg = opts.error || "";

    if (items.length === 0) state.globalSearchActiveIdx = 0;
    else state.globalSearchActiveIdx = Math.max(0, Math.min(items.length - 1, state.globalSearchActiveIdx));

    if (meta) {
      if (loading) meta.textContent = "Searching...";
      else if (errMsg) meta.textContent = "Error";
      else if (q.length > 0) meta.textContent = `${state.globalSearchTotal} match${state.globalSearchTotal === 1 ? "" : "es"}`;
      else meta.textContent = items.length > 0 ? "Recent" : "";
    }
    if (viewAllBtn) {
      viewAllBtn.hidden = !(q.length > 0 && state.globalSearchTotal > 0);
      if (!viewAllBtn.hidden) {
        viewAllBtn.textContent = state.globalSearchTotal > items.length
          ? `View all ${state.globalSearchTotal} in list`
          : "View in list";
      }
    }

    if (loading) {
      el.innerHTML = `<div class="search-modal-empty">Searching...</div>`;
      return;
    }
    if (errMsg) {
      el.innerHTML = `<div class="search-modal-empty">${esc(errMsg)}</div>`;
      return;
    }
    if (items.length === 0) {
      el.innerHTML = `<div class="search-modal-empty">${q.length > 0 ? "No matching emails" : "Type to search subject, sender, or recipient..."}</div>`;
      return;
    }

    el.innerHTML = "";
    if (q.length === 0) {
      const lbl = document.createElement("div");
      lbl.className = "search-modal-section-label";
      lbl.textContent = "Recent";
      el.appendChild(lbl);
    }

    items.forEach((m, idx) => {
      const isUnread = !(m.flags || []).includes("\\Seen");
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "search-result-row" + (isUnread ? " unread" : "") + (idx === state.globalSearchActiveIdx ? " active" : "");
      const sender = m.from_name || m.from || "(unknown)";
      const badge = `${formatAccountName(m.account)} · ${formatMailboxName(m.mailbox)}`;
      btn.innerHTML =
        `<div class="search-result-top">` +
          `<div class="search-result-subject-wrap">` +
            (isUnread ? `<span class="unread-dot"></span>` : "") +
            `<span class="search-result-subject">${highlightSearchText(m.subject || "(no subject)", q)}</span>` +
          `</div>` +
          `<span class="row-date">${esc(formatDate(m.date))}</span>` +
        `</div>` +
        `<div class="search-result-sub">` +
          `<span class="search-result-sender">${highlightSearchText(sender, q)}</span>` +
          `<span class="search-result-badge">${esc(badge)}</span>` +
        `</div>`;
      btn.addEventListener("mouseenter", () => {
        if (state.globalSearchActiveIdx === idx) return;
        state.globalSearchActiveIdx = idx;
        updateGlobalSearchActiveRow();
      });
      btn.addEventListener("click", () => openGlobalSearchItem(m));
      el.appendChild(btn);
    });
  }

  function updateGlobalSearchActiveRow() {
    const rows = Array.from($("globalSearchResults").querySelectorAll(".search-result-row"));
    rows.forEach((r, i) => {
      const active = i === state.globalSearchActiveIdx;
      r.classList.toggle("active", active);
      if (active) r.scrollIntoView({ block: "nearest" });
    });
  }

  function runGlobalSearch(opts = {}) {
    clearTimeout(state.globalSearchTimer);
    const input = $("globalSearchInput");
    const q = (input ? input.value : "").trim();
    state.globalSearchQuery = q;
    state.globalSearchActiveIdx = 0;

    if (q.length === 0) {
      ++state.globalSearchReqSeq;
      state.globalSearchResults = [];
      state.globalSearchTotal = 0;
      renderGlobalSearchResults();
      return;
    }

    const execute = async () => {
      const seq = ++state.globalSearchReqSeq;
      renderGlobalSearchResults({ loading: true });
      try {
        const params = new URLSearchParams({
          q,
          scope: state.globalSearchScope,
          limit: "20",
          offset: "0",
        });
        const targetAcc = state.globalSearchAccount || state.account;
        if (state.globalSearchScope !== "all" && targetAcc) params.set("account", targetAcc);
        if (state.globalSearchScope === "mailbox" && state.mailbox) params.set("mailbox", state.mailbox);
        const data = await api(`/emails?${params.toString()}`);
        if (seq !== state.globalSearchReqSeq || $("searchModal").hidden) return;
        state.globalSearchResults = data.emails || [];
        state.globalSearchTotal = data.total || 0;
        renderGlobalSearchResults();
      } catch (err) {
        if (seq !== state.globalSearchReqSeq || $("searchModal").hidden) return;
        state.globalSearchResults = [];
        state.globalSearchTotal = 0;
        renderGlobalSearchResults({ error: err.message });
      }
    };

    if (opts.immediate) execute();
    else state.globalSearchTimer = setTimeout(execute, 180);
  }

  function openGlobalSearchItem(m) {
    closeSearchModal();
    if (isMobileViewport()) setMobileDrawerOpen(false);
    selectEmail(m.id, m.account, m.mailbox);
    if (!isMobileViewport()) setFocusedPane(2);
  }

  function applyGlobalSearchToList() {
    const q = $("globalSearchInput").value.trim();
    const scope = state.globalSearchScope;
    const targetAcc = state.globalSearchAccount;
    closeSearchModal();
    if (isMobileViewport()) {
      setMobileDrawerOpen(false);
      setMobileReading(false);
    }
    if (scope === "account" && targetAcc && targetAcc !== state.account) {
      state.account = targetAcc;
      state.unifiedInbox = false;
      renderAccounts();
      loadMailboxes({ forceRender: true }).catch(() => {});
    }
    state.searchScope = scope;
    state.searchQuery = q;
    state.offset = 0;
    $("scopeSelect").value = scope;
    $("filterInput").value = q;
    loadEmails().catch((err) => setStatus(err.message, "err"));
  }

  function openSearchModal(opts = {}) {
    clearPendingKey();
    setMobileDrawerOpen(false);
    const modal = $("searchModal");
    if (!modal) return;
    if (state.focusedPane === 2) window.focus();
    state.globalSearchScope = "all";
    state.globalSearchAccount = null;
    state.globalSearchActiveIdx = 0;
    state.globalSearchIgnoreSlashUntil = opts.fromSlash ? Date.now() + 150 : 0;
    const input = $("globalSearchInput");
    input.value = state.searchQuery || "";
    state.globalSearchQuery = input.value.trim();
    modal.hidden = false;
    renderGlobalSearchScopes();
    if (state.globalSearchQuery.length > 0) {
      runGlobalSearch({ immediate: true });
    } else {
      state.globalSearchResults = [];
      state.globalSearchTotal = 0;
      renderGlobalSearchResults();
    }
    requestAnimationFrame(() => {
      input.focus();
      input.select();
    });
  }

  function closeSearchModal() {
    clearTimeout(state.globalSearchTimer);
    ++state.globalSearchReqSeq;
    const modal = $("searchModal");
    if (modal) modal.hidden = true;
  }

  function toggleGlobalSearchModal() {
    if ($("searchModal").hidden) openSearchModal();
    else closeSearchModal();
  }

  function focusGlobalSearch(opts = {}) {
    if ($("searchModal").hidden) openSearchModal(opts);
    else closeSearchModal();
  }

