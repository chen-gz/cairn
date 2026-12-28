  const THEME_KEY = "cairn_theme";
  const darkMediaQuery = window.matchMedia("(prefers-color-scheme: dark)");

  function getThemePreference() {
    const t = document.documentElement.dataset.theme;
    return t === "light" || t === "dark" ? t : "system";
  }

  function getEffectiveTheme() {
    const pref = getThemePreference();
    if (pref === "light" || pref === "dark") return pref;
    return darkMediaQuery.matches ? "dark" : "light";
  }

  function renderThemeOptions() {
    const pref = getThemePreference();
    document.querySelectorAll("[data-theme-option]").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.themeOption === pref);
    });
  }

  function setTheme(mode) {
    if (mode === "light" || mode === "dark") {
      document.documentElement.dataset.theme = mode;
      try { localStorage.setItem(THEME_KEY, mode); } catch {}
    } else {
      delete document.documentElement.dataset.theme;
      try { localStorage.removeItem(THEME_KEY); } catch {}
    }
    renderThemeOptions();
    if (state.currentEmail) renderReader();
  }

  renderThemeOptions();
  document.querySelectorAll("[data-theme-option]").forEach((btn) => {
    btn.addEventListener("click", () => setTheme(btn.dataset.themeOption));
  });
  darkMediaQuery.addEventListener("change", () => {
    if (getThemePreference() === "system" && state.currentEmail) renderReader();
  });

  function getDesktopBridge() {
    return window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cairnApp
      ? window.webkit.messageHandlers.cairnApp
      : null;
  }

  function renderDesktopSettings() {
    const row = $("menuBarSettingRow");
    if (!row) return;
    const bridge = getDesktopBridge();
    if (!bridge) {
      row.hidden = true;
      return;
    }
    row.hidden = false;
    const enabled = !(window.__cairnDesktop && window.__cairnDesktop.showMenuBarIcon === false);
    row.querySelectorAll("[data-menubar-option]").forEach((btn) => {
      btn.classList.toggle("active", (btn.dataset.menubarOption === "on") === enabled);
    });
  }

  document.querySelectorAll("[data-menubar-option]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const bridge = getDesktopBridge();
      if (!bridge) return;
      const enabled = btn.dataset.menubarOption === "on";
      window.__cairnDesktop = { ...(window.__cairnDesktop || {}), showMenuBarIcon: enabled };
      renderDesktopSettings();
      bridge.postMessage({ action: "setMenuBarIcon", enabled });
    });
  });
  window.addEventListener("cairn:desktop-settings", () => renderDesktopSettings());
  renderDesktopSettings();

  $("settingsBtn").addEventListener("click", () => {
    setMobileDrawerOpen(false);
    renderThemeOptions();
    renderDesktopSettings();
    $("settingsModal").hidden = false;
  });
  $("closeSettingsBtn").addEventListener("click", () => { $("settingsModal").hidden = true; });
  $("settingsModal").addEventListener("click", (e) => {
    if (e.target === $("settingsModal")) $("settingsModal").hidden = true;
  });

  $("globalSearchInput").addEventListener("beforeinput", (e) => {
    if (Date.now() < state.globalSearchIgnoreSlashUntil && e.data === "/") {
      e.preventDefault();
      state.globalSearchIgnoreSlashUntil = 0;
    }
  });
  $("globalSearchInput").addEventListener("input", () => {
    const input = $("globalSearchInput");
    if (Date.now() < state.globalSearchIgnoreSlashUntil && input.value === "/") {
      input.value = "";
      state.globalSearchIgnoreSlashUntil = 0;
    }
    runGlobalSearch();
  });
  $("globalSearchInput").addEventListener("keydown", (e) => {
    const items = getGlobalSearchItems();
    if (e.key === "ArrowDown" || (e.ctrlKey && !e.metaKey && !e.altKey && (e.key === "n" || e.key === "j"))) {
      e.preventDefault();
      if (items.length === 0) return;
      state.globalSearchActiveIdx = (state.globalSearchActiveIdx + 1) % items.length;
      updateGlobalSearchActiveRow();
      return;
    }
    if (e.key === "ArrowUp" || (e.ctrlKey && !e.metaKey && !e.altKey && e.key === "p")) {
      e.preventDefault();
      if (items.length === 0) return;
      state.globalSearchActiveIdx = (state.globalSearchActiveIdx - 1 + items.length) % items.length;
      updateGlobalSearchActiveRow();
      return;
    }
    if (e.key === "Enter") {
      e.preventDefault();
      if (e.shiftKey) {
        applyGlobalSearchToList();
        return;
      }
      const target = items[state.globalSearchActiveIdx];
      if (target) openGlobalSearchItem(target);
      else if (state.globalSearchQuery.length > 0) applyGlobalSearchToList();
    }
  });
  $("closeSearchModalBtn").addEventListener("click", closeSearchModal);
  $("globalSearchViewAllBtn").addEventListener("click", applyGlobalSearchToList);
  $("searchModal").addEventListener("click", (e) => {
    if (e.target === $("searchModal")) closeSearchModal();
  });

  $("allInboxesBtn").addEventListener("click", selectAllInboxes);
  $("helpBtn").addEventListener("click", () => { setMobileDrawerOpen(false); $("helpModal").hidden = !$("helpModal").hidden; });
  $("closeHelpBtn").addEventListener("click", () => { $("helpModal").hidden = true; });
  $("helpModal").addEventListener("click", (e) => {
    if (e.target === $("helpModal")) $("helpModal").hidden = true;
  });
  $("resetTokenBtn").addEventListener("click", () => {
    localStorage.removeItem("cairn_token");
    state.token = window.cairnDesktopToken || "";
    $("settingsModal").hidden = true;
    connectEventStream();
    setStatus("Saved API token cleared", "ok");
  });
  $("undoToastBtn").addEventListener("click", undoLastAction);
  $("undoToastClose").addEventListener("click", hideUndoToast);

  $("syncBtn").addEventListener("click", () => runSync(false));
  $("queueBtn").addEventListener("click", async () => {
    setMobileDrawerOpen(false);
    state.queuePreview = null;
    $("queueModal").hidden = false;
    await loadQueue();
    renderQueueModal();
  });
  $("closeQueueBtn").addEventListener("click", () => { state.queuePreview = null; $("queueModal").hidden = true; });
  $("queueModal").addEventListener("click", (e) => {
    if (e.target === $("queueModal")) { state.queuePreview = null; $("queueModal").hidden = true; }
  });
  $("refreshQueueBtn").addEventListener("click", loadQueue);
  $("applyLocalBtn").addEventListener("click", () => runSync(true));
  $("syncNowBtn").addEventListener("click", () => runSync(false));

  let eventSource = null;
  let eventSourceUrl = "";
  let sseNeedsCatchup = false;
  let liveRefreshTimer = null;
  let liveRefreshing = false;
  let liveRefreshPending = false;
  let appInitialized = false;

  function closeEventStream() {
    if (eventSource) {
      eventSource.close();
      eventSource = null;
    }
    eventSourceUrl = "";
  }

  async function refreshLiveState() {
    if (state.syncing) { liveRefreshPending = true; return; }
    if (Date.now() < (state.ignoreEventsUntil || 0)) {
      scheduleLiveRefresh();
      return;
    }
    if (document.visibilityState === "hidden") {
      liveRefreshPending = true;
      return;
    }
    if (liveRefreshing) {
      liveRefreshPending = true;
      return;
    }
    liveRefreshPending = false;
    liveRefreshing = true;
    try {
      const tasks = [
        loadAccounts(),
        loadEmails({ silent: true }),
        loadQueue(),
      ];
      if (!state.unifiedInbox) {
        tasks.push(loadMailboxes());
        tasks.push(refreshUnifiedInboxCounts());
      }
      await Promise.all(tasks);
    } catch {
      // Quietly ignore transient errors during background refresh.
    } finally {
      liveRefreshing = false;
      if (liveRefreshPending && document.visibilityState !== "hidden") {
        liveRefreshPending = false;
        scheduleLiveRefresh();
      }
    }
  }

  function scheduleLiveRefresh() {
    if (state.syncing) { liveRefreshPending = true; return; }
    const cooldownLeft = (state.ignoreEventsUntil || 0) - Date.now();
    const delay = Math.max(300, cooldownLeft > 0 ? cooldownLeft : 0);
    if (liveRefreshTimer) clearTimeout(liveRefreshTimer);
    liveRefreshTimer = setTimeout(() => {
      liveRefreshTimer = null;
      refreshLiveState();
    }, delay);
  }

  function connectEventStream() {
    if (typeof EventSource !== "function") return;
    const url = state.token ? `/events?token=${encodeURIComponent(state.token)}` : "/events";
    if (eventSource && eventSourceUrl === url && eventSource.readyState !== EventSource.CLOSED) {
      return;
    }
    closeEventStream();
    try {
      const es = new EventSource(url);
      eventSource = es;
      eventSourceUrl = url;
      es.addEventListener("change", () => {
        if (eventSource === es) scheduleLiveRefresh();
      });
      es.addEventListener("open", () => {
        if (eventSource !== es) return;
        if (sseNeedsCatchup) {
          sseNeedsCatchup = false;
          scheduleLiveRefresh();
        }
      });
      es.addEventListener("error", () => {
        if (eventSource !== es) return;
        sseNeedsCatchup = true;
      });
    } catch {}
  }

  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState !== "visible" || !appInitialized) return;
    liveRefreshPending = false;
    if (!eventSource || eventSource.readyState === EventSource.CLOSED) {
      connectEventStream();
    }
    scheduleLiveRefresh();
  });
  window.addEventListener("pagehide", closeEventStream);
  window.addEventListener("beforeunload", closeEventStream);
  window.addEventListener("pageshow", (e) => {
    if (e.persisted && appInitialized) {
      connectEventStream();
      scheduleLiveRefresh();
    }
  });
  window.addEventListener("cairn:open-email", (e) => {
    const d = e && e.detail;
    if (!d || d.id == null || !d.account || !d.mailbox) return;
    setMobileDrawerOpen(false);
    $("searchModal").hidden = true;
    $("settingsModal").hidden = true;
    $("helpModal").hidden = true;
    $("queueModal").hidden = true;
    selectEmail(d.id, d.account, d.mailbox);
    if (!isMobileViewport()) setFocusedPane(2);
  });

  (async () => {
    try {
      setStatus("Loading...");
      await loadAccounts();
      await loadMailboxes();
      await loadEmails();
      await loadQueue();
      if (!state.unifiedInbox) await refreshUnifiedInboxCounts();
      appInitialized = true;
      connectEventStream();
      setStatus("Ready", "ok");
    } catch (err) {
      setStatus(err.message, "err");
      $("emailList").innerHTML = `<div class="empty">${esc(err.message)}</div>`;
      if (err.message !== "Unauthorized") {
        appInitialized = true;
        connectEventStream();
      }
    }
  })();
