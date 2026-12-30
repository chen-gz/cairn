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

  let passwordBusy = false;
  let passwordTargetAccount = "";
  let passwordTargetStore = "keychain";

  function storeLabel(store) {
    if (store === "keychain") return "macOS Keychain";
    if (store === "keyring") return "Secret Service";
    if (store === "file") return "File-backed";
    if (store === "command") return "Custom command";
    if (store === "oauth") return "OAuth";
    return "Externally managed";
  }

  function setPasswordMessage(message, error = false) {
    const status = $("updatePasswordStatus");
    status.textContent = message;
    status.dataset.error = String(error);
  }

  function setPasswordBusy(busy) {
    passwordBusy = busy;
    $("updatePasswordForm").querySelectorAll("input, button").forEach(el => { el.disabled = busy; });
    $("closePasswordBtn").disabled = busy;
    if (!busy && state.syncing) {
      $("submitPasswordBtn").disabled = true;
      $("retryPasswordCheckBtn").disabled = true;
    }
  }

  function closePasswordModal() {
    if (passwordBusy) return;
    $("updatePasswordInput").value = "";
    $("retryPasswordCheckBtn").hidden = true;
    setPasswordMessage("");
    $("passwordModal").hidden = true;
  }

  function openPasswordModal(account, store) {
    passwordTargetAccount = account;
    passwordTargetStore = store || "keychain";
    $("settingsModal").hidden = true;
    $("updatePasswordAccount").value = account;
    $("updatePasswordInput").value = "";
    $("retryPasswordCheckBtn").hidden = true;
    const label = storeLabel(passwordTargetStore);
    $("submitPasswordBtn").textContent = `Save to ${label}`;
    $("updatePasswordHint").textContent = `Saved directly to ${label}, never as plaintext.`;
    const syncing = Boolean(state.syncing);
    $("submitPasswordBtn").disabled = syncing;
    setPasswordMessage(syncing ? "Sync is currently running. Wait for it to finish before updating the password." : "", syncing);
    $("passwordModal").hidden = false;
    if (!syncing) $("updatePasswordInput").focus();
  }

  async function retryPasswordCheck() {
    if (passwordBusy || state.syncing || !passwordTargetAccount) {
      setPasswordMessage("Wait for the current sync or setup operation to finish.", true);
      return;
    }
    setPasswordBusy(true);
    setPasswordMessage(`Checking ${passwordTargetAccount} connection…`);
    try {
      const result = await enqueueWrite(() => api(`/accounts/${encodeURIComponent(passwordTargetAccount)}/check`, {
        method: "POST",
      }));
      if (result.verified) {
        setStatus(`Connection verified for ${result.account}`, "ok");
        setPasswordBusy(false);
        closePasswordModal();
      } else {
        setPasswordMessage("Provider connection check still failed. Verify the app password and network connection.", true);
      }
    } catch (err) {
      setPasswordMessage(err.message, true);
    } finally {
      setPasswordBusy(false);
    }
  }

  async function submitPasswordUpdate(e) {
    e.preventDefault();
    if (passwordBusy || state.syncing) {
      setPasswordMessage("Wait for the current sync or setup operation to finish.", true);
      return;
    }
    if (window.isSecureContext === false && !["localhost", "127.0.0.1", "[::1]"].includes(location.hostname)) {
      setPasswordMessage("Open Cairn over HTTPS or on your local computer to update credentials.", true);
      return;
    }
    const password = $("updatePasswordInput").value;
    if (!password.trim()) {
      setPasswordMessage("Enter a new app password.", true);
      return;
    }
    setPasswordBusy(true);
    $("retryPasswordCheckBtn").hidden = true;
    setPasswordMessage(`Updating ${storeLabel(passwordTargetStore)} and checking connection…`);
    try {
      const result = await enqueueWrite(() => api(`/accounts/${encodeURIComponent(passwordTargetAccount)}/password`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ password }),
      }));
      if (result.verified) {
        setStatus(`Updated password for ${result.account}`, "ok");
        setPasswordBusy(false);
        closePasswordModal();
      } else {
        $("retryPasswordCheckBtn").hidden = false;
        setPasswordMessage(`Saved to ${storeLabel(result.store)}, but the provider connection check failed. You can retry the connection check below without re-entering the password.`, true);
      }
    } catch (err) {
      setPasswordMessage(err.message, true);
    } finally {
      $("updatePasswordInput").value = "";
      setPasswordBusy(false);
    }
  }

  async function loadSettingsAccounts() {
    const list = $("settingsAccountsList");
    if (!list) return;
    try {
      const status = await api("/setup");
      const items = status.accounts || [];
      if (!items.length) {
        list.hidden = true;
        list.replaceChildren();
        return;
      }
      list.replaceChildren();
      for (const acc of items) {
        const row = document.createElement("div");
        row.className = "settings-account-row";
        const info = document.createElement("div");
        info.className = "settings-account-info";
        const name = document.createElement("div");
        name.className = "settings-account-name";
        name.textContent = acc.name;
        const meta = document.createElement("div");
        meta.className = "settings-account-meta";
        const srcLabel = acc.source === "declarative" ? "Declarative" : acc.source === "local" ? "In-app" : "External";
        meta.textContent = `${storeLabel(acc.store)} · ${srcLabel}`;
        info.append(name, meta);
        row.appendChild(info);
        const btn = document.createElement("button");
        btn.type = "button";
        btn.textContent = acc.can_update_password ? "Change password" : "Read-only";
        btn.disabled = !acc.can_update_password;
        if (acc.can_update_password) {
          btn.addEventListener("click", () => openPasswordModal(acc.name, acc.store));
        } else {
          btn.title = "Only Keychain / Secret Service accounts can be updated from the UI.";
        }
        if (acc.can_update_password) row.appendChild(btn);
        if (acc.provider === "gmail" || acc.provider === "outlook") {
          const oauthBtn = document.createElement("button");
          oauthBtn.type = "button";
          oauthBtn.textContent = acc.oauth ? "Reauthorize" : "OAuth";
          oauthBtn.addEventListener("click", async () => {
            await openSetupModal();
            $("setupProvider").value = acc.provider;
            $("setupAuthMethod").value = "oauth";
            $("setupEmail").value = acc.email || "";
            $("setupContacts").checked = Boolean(acc.sync_contacts);
            $("setupCalendar").checked = Boolean(acc.sync_calendar);
            updateSetupProvider();
          });
          row.appendChild(oauthBtn);
        } else if (!acc.can_update_password) row.appendChild(btn);
        list.appendChild(row);
      }
      list.hidden = false;
    } catch {
      list.hidden = true;
    }
  }

  $("closePasswordBtn").addEventListener("click", closePasswordModal);
  $("retryPasswordCheckBtn").addEventListener("click", retryPasswordCheck);
  $("passwordModal").addEventListener("click", (e) => {
    if (e.target === $("passwordModal")) closePasswordModal();
  });
  $("updatePasswordForm").addEventListener("submit", submitPasswordUpdate);

  $("settingsBtn").addEventListener("click", () => {
    setMobileDrawerOpen(false);
    renderThemeOptions();
    renderDesktopSettings();
    $("settingsModal").hidden = false;
    loadSettingsAccounts();
  });
  $("closeSettingsBtn").addEventListener("click", () => { $("settingsModal").hidden = true; });
  $("settingsModal").addEventListener("click", (e) => {
    if (e.target === $("settingsModal")) $("settingsModal").hidden = true;
  });

  let setupBusy = false;
  let setupPollTimer = null;
  let setupOAuthFlow = null;
  let setupOAuthTimer = null;

  function setSetupMessage(message, error = false) {
    const status = $("setupStatus");
    status.textContent = message;
    status.dataset.error = String(error);
  }

  function setupUsesOAuth() {
    const provider = $("setupProvider").value;
    return provider === "outlook" || (provider === "gmail" && $("setupAuthMethod").value === "oauth");
  }

  function updateSetupProvider() {
    const provider = $("setupProvider").value;
    const icloud = provider === "icloud";
    const oauth = setupUsesOAuth();
    $("setupEmailLabel").textContent = icloud ? "Primary iCloud email address" : "Email address";
    $("setupEmail").placeholder = icloud ? "you@icloud.com" : provider === "outlook" ? "you@outlook.com" : "you@gmail.com";
    $("setupSenderField").hidden = !icloud;
    $("setupAuthField").hidden = provider !== "gmail";
    $("setupPasswordField").hidden = oauth;
    $("setupPassword").required = !oauth;
    $("setupOAuthField").hidden = !oauth;
    $("setupOutlookImapHint").hidden = provider !== "outlook";
    $("setupPimField").hidden = !icloud && !oauth;
    $("submitSetupBtn").textContent = oauth ? "Start OAuth sign-in" : "Connect account";
    if (oauth) $("setupPassword").value = "";
    if (!icloud) $("setupSender").value = "";
  }

  function clearOAuthFlow() {
    setupOAuthFlow = null;
    clearTimeout(setupOAuthTimer);
    setupOAuthTimer = null;
    $("setupOAuthAuthorizeBtn").hidden = true;
    $("setupOAuthClientSecret").value = "";
  }

  function setSetupBusy(busy) {
    setupBusy = busy;
    $("accountSetupForm").querySelectorAll("input, select, button").forEach(el => { el.disabled = busy; });
    $("setupPendingAccount").disabled = busy;
    $("initializeAccountBtn").disabled = busy;
    $("closeSetupBtn").disabled = busy;
  }

  function closeSetupModal() {
    if (setupBusy) return;
    clearTimeout(setupPollTimer);
    setupPollTimer = null;
    $("setupPassword").value = "";
    clearOAuthFlow();
    $("setupModal").hidden = true;
  }

  async function refreshSetupPending(extraAccount = null) {
    const status = await api("/setup");
    const names = new Set(status.pending || []);
    if (extraAccount) names.add(extraAccount);
    const select = $("setupPendingAccount");
    select.replaceChildren();
    for (const name of names) {
      const option = document.createElement("option");
      option.value = name;
      option.textContent = name;
      select.appendChild(option);
    }
    $("setupPending").hidden = names.size === 0;
    if (names.size && state.accounts.length === 0 && !setupPollTimer) {
      setupPollTimer = setTimeout(checkSetupProgress, 2000);
    }
  }

  async function checkSetupProgress() {
    setupPollTimer = null;
    if ($("setupModal").hidden) return;
    if (!setupBusy && !$("setupEmail").value && !$("setupPassword").value) {
      try {
        await loadAccounts();
        if (state.accounts.length) {
          closeSetupModal();
          await selectAccount(state.accounts[0].name);
          appInitialized = true;
          connectEventStream();
          setStatus("Account ready", "ok");
          return;
        }
      } catch {}
    }
    if (!state.accounts.length) setupPollTimer = setTimeout(checkSetupProgress, 2500);
  }

  async function openSetupModal() {
    setMobileDrawerOpen(false);
    $("settingsModal").hidden = true;
    $("setupModal").hidden = false;
    updateSetupProvider();
    setSetupMessage("");
    try {
      await refreshSetupPending();
    } catch (err) {
      setSetupMessage(err.message, true);
    }
  }

  function setupPayload(provider, email, password, sender, contacts = false, calendar = false) {
    return {
      provider,
      email: email.trim(),
      app_password: password,
      from_email: provider === "icloud" && sender.trim() ? sender.trim() : null,
      sync_contacts: provider === "icloud" && contacts,
      sync_calendar: provider === "icloud" && calendar,
    };
  }

  async function submitAccountSetup(path, payload) {
    if (setupBusy || state.syncing) {
      setSetupMessage("Wait for the current sync or account setup to finish.", true);
      return;
    }
    if (window.isSecureContext === false && !["localhost", "127.0.0.1", "[::1]"].includes(location.hostname)) {
      setSetupMessage("Open Cairn over HTTPS or on your local computer to enter account credentials.", true);
      return;
    }
    setSetupBusy(true);
    setSetupMessage("Checking provider and initializing mailboxes…");
    let firstSync = false;
    try {
      const result = await enqueueWrite(() => api(path, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      }));
      if (!result.ready) {
        setSetupMessage("Configuration saved. Mailbox initialization is incomplete. Retry using Initialize.", true);
        await refreshSetupPending(result.account);
        return;
      }
      await loadAccounts();
      await selectAccount(result.account);
      appInitialized = true;
      connectEventStream();
      await refreshUnifiedInboxCounts();
      firstSync = result.first_account;
      setStatus("Account ready", "ok");
      setSetupBusy(false);
      $("accountSetupForm").reset();
      closeSetupModal();
    } catch (err) {
      setSetupMessage(err.message, true);
      try { await refreshSetupPending(); } catch {}
    } finally {
      $("setupPassword").value = "";
      setSetupBusy(false);
    }
    // A new, empty store can safely download its first account automatically.
    // Existing accounts keep their pending local operations until normal sync.
    if (firstSync) await runSync(false);
  }

  async function startOAuthSetup() {
    if (setupBusy || state.syncing) return;
    if (window.isSecureContext === false && !["localhost", "127.0.0.1", "[::1]"].includes(location.hostname)) {
      setSetupMessage("Open Cairn over HTTPS or on your local computer to authorize an account.", true);
      return;
    }
    const payload = {
      provider: $("setupProvider").value,
      email: $("setupEmail").value.trim(),
      sync_contacts: $("setupContacts").checked,
      sync_calendar: $("setupCalendar").checked,
      client_id: $("setupOAuthClientId").value.trim() || null,
      client_secret: $("setupOAuthClientSecret").value || null,
    };
    clearOAuthFlow();
    setSetupBusy(true);
    setSetupMessage("Preparing OAuth authorization…");
    try {
      const flow = await api("/oauth/start", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      setupOAuthFlow = flow;
      $("setupOAuthAuthorizeBtn").hidden = false;
      setSetupMessage("Open the authorization page and approve access. Cairn will continue automatically.");
      setupOAuthTimer = setTimeout(pollOAuthSetup, 1500);
    } catch (error) {
      setSetupMessage(error.message, true);
    } finally {
      setSetupBusy(false);
    }
  }

  async function pollOAuthSetup() {
    const flow = setupOAuthFlow;
    if (!flow || $("setupModal").hidden) return;
    let firstSync = false;
    try {
      const result = await api("/oauth/status?state=" + encodeURIComponent(flow.state));
      if (setupOAuthFlow !== flow) return;
      if (result.phase === "pending" || result.phase === "processing") {
        if (result.phase === "processing") setSetupMessage("Checking authorization and initializing the account…");
        setupOAuthTimer = setTimeout(pollOAuthSetup, 1500);
        return;
      }
      clearOAuthFlow();
      if (result.phase !== "success") {
        setSetupMessage(result.message || "Authorization was not completed.", true);
        return;
      }
      if (!result.ready) {
        setSetupMessage("OAuth credentials saved. Retry mailbox initialization using Initialize.", true);
        await refreshSetupPending(result.account);
        return;
      }
      await loadAccounts();
      await selectAccount(result.account);
      appInitialized = true;
      connectEventStream();
      await refreshUnifiedInboxCounts();
      firstSync = result.first_account;
      setStatus("Account authorized", "ok");
      $("accountSetupForm").reset();
      closeSetupModal();
    } catch (error) {
      if (setupOAuthFlow !== flow && setupOAuthFlow !== null) return;
      clearOAuthFlow();
      setSetupMessage(error.message, true);
    }
    if (firstSync) await runSync(false);
  }

  $("addAccountBtn").addEventListener("click", openSetupModal);
  $("setupAccountBtn").addEventListener("click", openSetupModal);
  $("setupProvider").addEventListener("change", () => { clearOAuthFlow(); updateSetupProvider(); });
  $("setupAuthMethod").addEventListener("change", () => { clearOAuthFlow(); updateSetupProvider(); });
  $("closeSetupBtn").addEventListener("click", closeSetupModal);
  $("setupModal").addEventListener("click", e => { if (e.target === $("setupModal")) closeSetupModal(); });
  $("accountSetupForm").addEventListener("submit", e => {
    e.preventDefault();
    if (setupUsesOAuth()) startOAuthSetup();
    else submitAccountSetup("/setup", setupPayload($("setupProvider").value, $("setupEmail").value, $("setupPassword").value, $("setupSender").value, $("setupContacts").checked, $("setupCalendar").checked));
  });
  $("setupOAuthAuthorizeBtn").addEventListener("click", () => {
    if (setupOAuthFlow) openEmailLink(setupOAuthFlow.url);
  });
  $("initializeAccountBtn").addEventListener("click", () => {
    const account = $("setupPendingAccount").value;
    if (account) submitAccountSetup("/setup/initialize", { account });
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
      if (!state.accounts.length) {
        await loadAccounts();
        if (!state.accounts.length) return;
        appInitialized = true;
        await selectAccount(state.accounts[0].name);
        return;
      }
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
      if (!state.accounts.length) {
        $("emailList").innerHTML = `<div class="empty">Set up an account to get started.</div>`;
        setStatus("Add an account");
        appInitialized = true;
        connectEventStream();
        const pim = await api("/pim").catch(() => null);
        if (!pim?.accounts?.length && !pim?.collections?.length) await openSetupModal();
        return;
      }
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
