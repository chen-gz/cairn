  function handleKeydown(e) {
    if (!$("pimModal").hidden) {
      if (e.key === "Escape" || e.code === "Escape") {
        e.preventDefault();
        closePimModal();
      }
      return;
    }
    if (!$("setupModal").hidden) {
      if (e.key === "Escape" || e.code === "Escape") {
        e.preventDefault();
        closeSetupModal();
      }
      return;
    }
    if ((e.metaKey || e.ctrlKey) && !e.altKey && !e.shiftKey) {
      const mk = shortcutKey(e).toLowerCase();
      if (mk === "k" || e.code === "KeyK") {
        if (!$("helpModal").hidden || !$("settingsModal").hidden || !$("queueModal").hidden || !$("composeModal").hidden) return;
        e.preventDefault();
        toggleGlobalSearchModal();
        return;
      }
    }

    if (e.ctrlKey && !e.metaKey && !e.altKey) {
      const ck = shortcutKey(e).toLowerCase();
      if (ck === "h" || ck === "l" || e.code === "KeyH" || e.code === "KeyL") {
        const isRight = (ck === "l" || e.code === "KeyL");
        e.preventDefault();
        clearPendingKey();
        if (!$("helpModal").hidden || !$("settingsModal").hidden || !$("queueModal").hidden || !$("composeModal").hidden || !$("searchModal").hidden) return;
        if (isEditableTarget(document.activeElement)) document.activeElement.blur();
        if (state.focusedPane === 2) window.focus();
        stopAllKeyHolds();
        setFocusedPane(state.focusedPane + (isRight ? 1 : -1));
        return;
      }
      return;
    }

    if (e.metaKey || e.altKey) return;

    if (e.key === "Escape" || e.code === "Escape") {
      clearPendingKey();
      if (!$("searchModal").hidden) { e.preventDefault(); closeSearchModal(); return; }
      if (!$("settingsModal").hidden) { e.preventDefault(); $("settingsModal").hidden = true; return; }
      if (!$("helpModal").hidden) { e.preventDefault(); $("helpModal").hidden = true; return; }
      if (!$("queueModal").hidden) {
        e.preventDefault();
        if (state.queuePreview) {
          state.queuePreview = null;
          renderQueueModal();
        } else {
          $("queueModal").hidden = true;
        }
        return;
      }
      if (!$("composeModal").hidden) { e.preventDefault(); closeComposeModal(); return; }
      if (state.mobileDrawerOpen) { e.preventDefault(); setMobileDrawerOpen(false); return; }
      if (isMobileViewport() && state.mobileReading) { e.preventDefault(); handleMobileBack(); return; }
      if (isEditableTarget(document.activeElement)) {
        e.preventDefault();
        document.activeElement.blur();
      }
      return;
    }

    if (isEditableTarget(e.target)) return;

    const k = shortcutKey(e);
    if (e.repeat && ["d", "e", "r", "s", "*", "S", "A", "u", "c", "R", "f"].includes(k)) {
      e.preventDefault();
      return;
    }

    // Helix/Vim `g` chord: `gg` (top), `ge` (bottom)
    if (state.pendingKey === "g") {
      clearPendingKey();
      if (k === "g") {
        e.preventDefault();
        if (state.focusedPane === 0) focusSidebarItem(0);
        else if (state.focusedPane === 2) scrollReaderEdge(false);
        else jumpEmail(0);
        return;
      }
      if (k === "e") {
        e.preventDefault();
        if (state.focusedPane === 0) focusSidebarItem(getSidebarItems().length - 1);
        else if (state.focusedPane === 2) scrollReaderEdge(true);
        else jumpEmail(state.emails.length - 1);
        return;
      }
    }

    if (k === "g") {
      e.preventDefault();
      clearPendingKey();
      state.pendingKey = "g";
      state.pendingKeyTimer = setTimeout(clearPendingKey, 600);
      return;
    }

    if (!$("composeModal").hidden || !$("searchModal").hidden || !$("settingsModal").hidden) return;

    if (k === "?") {
      e.preventDefault();
      $("helpModal").hidden = !$("helpModal").hidden;
      return;
    }

    if (!$("helpModal").hidden) return;

    if (k === "q") {
      e.preventDefault();
      const modal = $("queueModal");
      state.queuePreview = null;
      modal.hidden = !modal.hidden;
      if (!modal.hidden) loadQueue().then(renderQueueModal);
      return;
    }

    if (!$("queueModal").hidden) return;

    if (k === "j" || k === "ArrowDown") {
      e.preventDefault();
      if (state.focusedPane === 0) stepSidebar(1);
      else if (state.focusedPane === 2) pressReaderScrollKey(1, e);
      else stepEmail(1, { repeat: e.repeat });
      return;
    }
    if (k === "k" || k === "ArrowUp") {
      e.preventDefault();
      if (state.focusedPane === 0) stepSidebar(-1);
      else if (state.focusedPane === 2) pressReaderScrollKey(-1, e);
      else stepEmail(-1, { repeat: e.repeat });
      return;
    }
    if (k === "G") {
      e.preventDefault();
      if (state.focusedPane === 0) focusSidebarItem(getSidebarItems().length - 1);
      else if (state.focusedPane === 2) scrollReaderEdge(true);
      else jumpEmail(state.emails.length - 1);
      return;
    }
    if ((k === "o" || k === "Enter") && state.focusedPane === 0) {
      const items = getSidebarItems();
      const active = items[state.sidebarIndex];
      if (active) { e.preventDefault(); active.click(); }
      return;
    }
    if (k === "n") { e.preventDefault(); stepEmail(1); return; }
    if (k === "p") { e.preventDefault(); stepEmail(-1); return; }
    if (k === "h" || k === "[") { e.preventDefault(); changePage(-1); return; }
    if (k === "l" || k === "]") { e.preventDefault(); changePage(1); return; }
    if (k === "J") { e.preventDefault(); pressReaderScrollKey(1, e); return; }
    if (k === "K") { e.preventDefault(); pressReaderScrollKey(-1, e); return; }
    if (k === "/") { e.preventDefault(); focusGlobalSearch({ fromSlash: true }); return; }
    if (k === "c") { e.preventDefault(); openCompose(); return; }
    if (k === "S") { e.preventDefault(); runSync(false); return; }
    if (k === "A") { e.preventDefault(); runSync(true); return; }
    if (k === "u" && state.lastUndo) { e.preventDefault(); undoLastAction(); return; }

    if (k === "0") { e.preventDefault(); selectAllInboxes(); return; }
    if (k === "b") { e.preventDefault(); toggleSidebar(); return; }
    if (k === "a") {
      if (state.accounts.length === 0) return;
      e.preventDefault();
      if (state.unifiedInbox) {
        selectAccount(state.accounts[0].name);
      } else {
        const curIdx = state.accounts.findIndex((acc) => acc.name === state.account);
        const nextIdx = (curIdx + 1) % state.accounts.length;
        selectAccount(state.accounts[nextIdx].name);
      }
      return;
    }
    if (k >= "1" && k <= "9") {
      const idx = parseInt(k, 10) - 1;
      if (idx < state.mailboxes.length) {
        e.preventDefault();
        selectMailbox(state.mailboxes[idx].name);
      }
      return;
    }

    const m = state.currentEmail;
    if (!m || m.id !== state.selectedId || m.account !== state.selectedAccount || m.mailbox !== state.selectedMailbox) {
      if (["d", "e", "r", "s", "*", "R", "f"].includes(k)) e.preventDefault();
      return;
    }

    if (k === "R") { e.preventDefault(); openReply(m); return; }
    if (k === "f") { e.preventDefault(); openForward(m); return; }
    if (k === "r") {
      e.preventDefault();
      toggleFlag(m, "\\Seen", !(m.flags || []).includes("\\Seen"));
      return;
    }
    if (k === "s" || k === "*") {
      e.preventDefault();
      toggleFlag(m, "\\Flagged", !(m.flags || []).includes("\\Flagged"));
      return;
    }
    if (k === "d") { e.preventDefault(); deleteCurrentEmail(m); return; }
    if (k === "e") { e.preventDefault(); archiveCurrentEmail(m); return; }
    if (k === "v") {
      e.preventDefault();
      state.viewMode = state.viewMode === "html" ? "text" : "html";
      renderReader();
      return;
    }
    if (k === "i") {
      if (m.html_body && /https?:\/\//i.test(m.html_body)) {
        e.preventDefault();
        state.allowRemoteImages = !state.allowRemoteImages;
        renderReader();
        setStatus(state.allowRemoteImages ? "Remote images enabled for this email" : "Remote images blocked", "ok");
      }
      return;
    }
  }

  function handleKeyup(e) {
    const code = (e && e.code) || "";
    stopReaderHold(code);
    if (code === "KeyJ" || code === "KeyK" || code === "ArrowDown" || code === "ArrowUp") {
      flushPendingStepEmail();
    }
  }

  function focusedEmailFrame() {
    const frame = document.activeElement;
    return frame && frame.matches("iframe.html-frame") ? frame : null;
  }

  // WebKit suppresses even parent-installed listeners inside a sandboxed
  // document without allow-scripts. The native app forwards those keys here.
  function reportEmailFrameFocus() {
    const frame = focusedEmailFrame();
    if (frame && frame.closest("#readerBody")) setFocusedPane(2);
    const handler = window.webkit?.messageHandlers?.cairnApp;
    if (handler) handler.postMessage({ action: "emailFrameFocus", focused: Boolean(frame) });
  }

  window.__cairnHandleEmailFrameKey = (detail) => {
    const frame = focusedEmailFrame();
    if (!frame) {
      reportEmailFrameFocus();
      return false;
    }
    try {
      const doc = frame.contentDocument;
      if (!doc || isEditableTarget(doc.activeElement)) return false;
    } catch { return false; }
    const event = new KeyboardEvent(detail.type, { ...detail, bubbles: true, cancelable: true });
    if (detail.type === "keyup") {
      handleKeyup(event);
      return true;
    }
    handleKeydown(event);
    return event.defaultPrevented;
  };

  window.addEventListener("blur", reportEmailFrameFocus);
  window.addEventListener("focus", reportEmailFrameFocus);
  document.addEventListener("focusin", reportEmailFrameFocus);

  document.addEventListener("keydown", handleKeydown);
  document.addEventListener("keyup", handleKeyup);
  window.addEventListener("blur", stopAllKeyHolds);
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "hidden") stopAllKeyHolds();
  });

