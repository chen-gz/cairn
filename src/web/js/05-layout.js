  function clearPendingKey() {
    state.pendingKey = "";
    if (state.pendingKeyTimer) {
      clearTimeout(state.pendingKeyTimer);
      state.pendingKeyTimer = null;
    }
  }

  let pendingStepEmailTarget = null;
  let pendingStepEmailTimer = null;

  function flushPendingStepEmail() {
    if (pendingStepEmailTimer) {
      clearTimeout(pendingStepEmailTimer);
      pendingStepEmailTimer = null;
    }
    const target = pendingStepEmailTarget;
    pendingStepEmailTarget = null;
    if (target && target.id === state.selectedId && target.account === state.selectedAccount && target.mailbox === state.selectedMailbox) selectEmail(target.id, target.account, target.mailbox);
  }

  function stepEmail(delta, opts = {}) {
    if (state.emails.length === 0) return;
    let idx = state.emails.findIndex(
      (e) => e.id === state.selectedId && e.account === state.selectedAccount && e.mailbox === state.selectedMailbox
    );
    if (idx === -1) {
      idx = delta >= 0 ? 0 : state.emails.length - 1;
    } else {
      idx = Math.max(0, Math.min(state.emails.length - 1, idx + delta));
    }
    const target = state.emails[idx];
    if (opts.repeat) {
      cancelAutoRead();
      clearDeleteArm();
      state.readerReqSeq++;
      state.currentEmail = null;
      renderReader();
      state.selectedId = target.id;
      state.selectedAccount = target.account;
      state.selectedMailbox = target.mailbox;
      const rows = $("emailList").querySelectorAll(".email-row");
      rows.forEach((r) => {
        const match = r.dataset.id === String(target.id) && r.dataset.account === target.account && r.dataset.mailbox === target.mailbox;
        r.classList.toggle("active", match);
        if (match) r.scrollIntoView({ block: "nearest" });
      });
      pendingStepEmailTarget = target;
      if (pendingStepEmailTimer) clearTimeout(pendingStepEmailTimer);
      pendingStepEmailTimer = setTimeout(flushPendingStepEmail, 120);
      return;
    }
    pendingStepEmailTarget = null;
    if (pendingStepEmailTimer) {
      clearTimeout(pendingStepEmailTimer);
      pendingStepEmailTimer = null;
    }
    selectEmail(target.id, target.account, target.mailbox);
  }

  function jumpEmail(idx) {
    if (state.emails.length === 0) return;
    const clamped = Math.max(0, Math.min(state.emails.length - 1, idx));
    const target = state.emails[clamped];
    selectEmail(target.id, target.account, target.mailbox);
  }

  function changePage(delta) {
    const nextOffset = state.offset + delta * PAGE_SIZE;
    if (nextOffset < 0 || nextOffset >= state.total) return;
    state.offset = nextOffset;
    loadEmails();
  }

  const PANES = ["sidebarPane", "listPane", "reader"];
  const mobileMediaQuery = window.matchMedia("(max-width: 720px)");

  function isMobileViewport() {
    return mobileMediaQuery.matches;
  }

  function applyLayout() {
    const app = $("app");
    app.classList.toggle("sidebar-hidden", state.sidebarHidden);
    app.classList.toggle("mobile-drawer-open", isMobileViewport() && state.mobileDrawerOpen);
    app.classList.toggle("mobile-reading", isMobileViewport() && state.mobileReading);
    app.style.setProperty("--sidebar-w", state.sidebarWidth + "px");
    app.style.setProperty("--list-w", state.listWidth + "px");
    if (state.sidebarHidden && state.focusedPane === 0) {
      setFocusedPane(1);
    }
  }

  function setMobileDrawerOpen(open) {
    state.mobileDrawerOpen = Boolean(open) && isMobileViewport();
    applyLayout();
  }

  function setMobileReading(reading, opts = {}) {
    const next = Boolean(reading) && isMobileViewport();
    const prev = state.mobileReading;
    state.mobileReading = next;
    applyLayout();
    if (opts.history === false) return;
    if (next && !prev) {
      try { history.pushState({ cairnMobileReader: true }, ""); } catch {}
    } else if (!next && prev) {
      try {
        if (history.state && history.state.cairnMobileReader) {
          history.back();
        }
      } catch {}
    }
  }

  function handleMobileBack() {
    cancelAutoRead();
    clearDeleteArm();
    try {
      if (history.state && history.state.cairnMobileReader) {
        history.back();
        return;
      }
    } catch {}
    setMobileReading(false, { history: false });
  }

  window.addEventListener("popstate", () => {
    if (state.mobileReading) {
      cancelAutoRead();
      clearDeleteArm();
      state.mobileReading = false;
      applyLayout();
    }
  });
  mobileMediaQuery.addEventListener("change", () => {
    if (!isMobileViewport()) state.mobileDrawerOpen = false;
    applyLayout();
  });

  // Mobile edge swipe gestures: open drawer, close drawer, swipe back from reader.
  function setupEdgeSwipe(el, opts) {
    if (!el) return;
    let sx = 0;
    let sy = 0;
    let tracking = false;
    el.addEventListener("touchstart", (e) => {
      if (!isMobileViewport() || !e.touches || e.touches.length !== 1) return;
      if (opts.guard && !opts.guard()) return;
      const t = e.touches[0];
      if (opts.edgeLeft && t.clientX > 28) return;
      sx = t.clientX;
      sy = t.clientY;
      tracking = true;
    }, { passive: true });
    el.addEventListener("touchend", (e) => {
      if (!tracking || !e.changedTouches || e.changedTouches.length !== 1) return;
      tracking = false;
      const t = e.changedTouches[0];
      const dx = t.clientX - sx;
      const dy = t.clientY - sy;
      if (Math.abs(dx) < Math.abs(dy) * 1.4) return;
      if (opts.onRight && dx >= 68) opts.onRight();
      else if (opts.onLeft && dx <= -60) opts.onLeft();
    }, { passive: true });
  }
  setupEdgeSwipe($("listPane"), {
    edgeLeft: true,
    guard: () => !state.mobileDrawerOpen && !state.mobileReading && $("searchModal").hidden && $("composeModal").hidden && $("queueModal").hidden && $("helpModal").hidden,
    onRight: () => setMobileDrawerOpen(true),
  });
  setupEdgeSwipe($("sidebarPane"), {
    edgeLeft: false,
    guard: () => state.mobileDrawerOpen,
    onLeft: () => setMobileDrawerOpen(false),
  });
  setupEdgeSwipe($("reader"), {
    edgeLeft: true,
    guard: () => state.mobileReading && !state.mobileDrawerOpen && $("searchModal").hidden && $("composeModal").hidden && $("queueModal").hidden && $("helpModal").hidden,
    onRight: () => handleMobileBack(),
  });

  function toggleSidebar() {
    if (isMobileViewport()) {
      setMobileDrawerOpen(!state.mobileDrawerOpen);
      return;
    }
    state.sidebarHidden = !state.sidebarHidden;
    localStorage.setItem("cairn_sidebar_hidden", state.sidebarHidden ? "1" : "0");
    applyLayout();
  }

  function setupResizer(handleId, options) {
    const handle = $(handleId);
    handle.addEventListener("dblclick", () => {
      state[options.stateKey] = options.defaultWidth;
      localStorage.setItem(options.storageKey, String(options.defaultWidth));
      applyLayout();
    });
    handle.addEventListener("mousedown", (e) => {
      e.preventDefault();
      const startX = e.clientX;
      const startW = state[options.stateKey];
      handle.classList.add("dragging");
      document.body.classList.add("resizing");

      const onMove = (ev) => {
        const delta = ev.clientX - startX;
        const nextW = Math.max(options.min, Math.min(options.max, startW + delta));
        state[options.stateKey] = nextW;
        $("app").style.setProperty(options.cssVar, nextW + "px");
      };
      const onUp = () => {
        handle.classList.remove("dragging");
        document.body.classList.remove("resizing");
        localStorage.setItem(options.storageKey, String(state[options.stateKey]));
        document.removeEventListener("mousemove", onMove);
        document.removeEventListener("mouseup", onUp);
      };
      document.addEventListener("mousemove", onMove);
      document.addEventListener("mouseup", onUp);
    });
  }

  applyLayout();
  $("toggleSidebarBtn").addEventListener("click", toggleSidebar);
  $("drawerBackdrop").addEventListener("click", () => setMobileDrawerOpen(false));
  $("mobileDrawerCloseBtn").addEventListener("click", () => setMobileDrawerOpen(false));
  $("mobileComposeBtn").addEventListener("click", () => openCompose());
  setupResizer("sidebarResizer", {
    stateKey: "sidebarWidth",
    storageKey: "cairn_sidebar_w",
    cssVar: "--sidebar-w",
    defaultWidth: 230,
    min: 160,
    max: 460,
  });
  setupResizer("listResizer", {
    stateKey: "listWidth",
    storageKey: "cairn_list_w",
    cssVar: "--list-w",
    defaultWidth: 340,
    min: 240,
    max: 680,
  });

  function setFocusedPane(idx) {
    const minPane = state.sidebarHidden ? 1 : 0;
    const clamped = Math.max(minPane, Math.min(PANES.length - 1, idx));
    state.focusedPane = clamped;
    PANES.forEach((id, i) => {
      const el = $(id);
      if (el) el.classList.toggle("focused", i === clamped);
    });
    if (clamped === 0) {
      focusSidebarItem(state.sidebarIndex);
    } else if (document.activeElement && document.activeElement.classList && document.activeElement.classList.contains("nav-item")) {
      document.activeElement.blur();
    }
  }

  function getSidebarItems() {
    return Array.from($("sidebarPane").querySelectorAll(".nav-item"));
  }

  function focusSidebarItem(idx) {
    const items = getSidebarItems();
    if (items.length === 0) return;
    const clamped = Math.max(0, Math.min(items.length - 1, idx));
    state.sidebarIndex = clamped;
    items[clamped].focus({ preventScroll: false });
    items[clamped].scrollIntoView({ block: "nearest" });
  }

  function stepSidebar(delta) {
    const items = getSidebarItems();
    if (items.length === 0) return;
    const activeIdx = items.indexOf(document.activeElement);
    const cur = activeIdx >= 0 ? activeIdx : state.sidebarIndex;
    focusSidebarItem(cur + delta);
  }

  const readerScroll = {
    rafId: 0,
    target: null,
    targetEl: null,
    max: 0,
    targetY: 0,
    heldDir: 0,
    heldCode: "",
    heldSince: 0,
    lastFrameAt: 0,
    lastRenderedY: -1,
    pos: 0,
  };

  function cancelReaderScroll() {
    if (readerScroll.rafId) {
      cancelAnimationFrame(readerScroll.rafId);
      readerScroll.rafId = 0;
    }
    readerScroll.target = null;
    readerScroll.targetEl = null;
    readerScroll.heldDir = 0;
    readerScroll.heldCode = "";
    readerScroll.lastFrameAt = 0;
    readerScroll.lastRenderedY = -1;
  }

  function stopReaderHold(code) {
    if (!readerScroll.heldDir) return;
    if (code && readerScroll.heldCode && code !== readerScroll.heldCode) return;
    readerScroll.heldDir = 0;
    readerScroll.heldCode = "";
    if (readerScroll.target) {
      readerScroll.targetY = Math.max(0, Math.min(readerScroll.max, readerScroll.pos));
    }
  }

  function stopAllKeyHolds() {
    stopReaderHold();
    flushPendingStepEmail();
  }

  function setElementScrollTopInstant(win, se, y) {
    if (win) {
      try {
        win.scrollTo({ top: y, behavior: "instant" });
        return;
      } catch {}
      try { win.scrollTo(0, y); return; } catch {}
    }
    se.scrollTop = y;
  }

  function getReaderScrollTarget() {
    const pre = document.querySelector("#readerBody .text-body");
    if (pre) {
      return {
        el: pre,
        getTop: () => pre.scrollTop,
        setTop: (y) => { pre.scrollTop = y; },
        getMax: () => Math.max(0, pre.scrollHeight - pre.clientHeight),
        getViewH: () => pre.clientHeight || 400,
      };
    }
    const iframe = document.querySelector("#readerBody .html-frame");
    if (iframe && iframe.contentWindow) {
      try {
        const win = iframe.contentWindow;
        const doc = iframe.contentDocument;
        const se = (doc && doc.scrollingElement) || (doc && doc.documentElement) || (doc && doc.body);
        if (se) {
          return {
            el: se,
            getTop: () => win.scrollY || se.scrollTop || 0,
            setTop: (y) => setElementScrollTopInstant(win, se, y),
            getMax: () => Math.max(0, se.scrollHeight - (win.innerHeight || se.clientHeight || 0)),
            getViewH: () => win.innerHeight || se.clientHeight || 400,
          };
        }
      } catch {}
    }
    return null;
  }

  function writeReaderScrollPos(y) {
    const t = readerScroll.target;
    if (!t) return;
    const rounded = Math.round(y);
    if (rounded === readerScroll.lastRenderedY) return;
    readerScroll.lastRenderedY = rounded;
    t.setTop(rounded);
  }

  function ensureReaderScrollLoop() {
    if (readerScroll.rafId) return;
    readerScroll.lastFrameAt = performance.now();
    const tick = (now) => {
      const t = readerScroll.target;
      if (!t || !t.el || !t.el.isConnected) {
        cancelReaderScroll();
        return;
      }
      const dt = Math.min(0.05, Math.max(0, (now - readerScroll.lastFrameAt) / 1000));
      readerScroll.lastFrameAt = now;
      const max = readerScroll.max;

      if (readerScroll.heldDir !== 0 && now - readerScroll.heldSince >= 140) {
        // Continuous 60/120fps hold scrolling independent of OS key-repeat cadence,
        // with cached scroll container & max height (zero per-frame layout reflow).
        const holdElapsed = (now - readerScroll.heldSince - 140) / 1000;
        const speed = 560 + Math.min(540, holdElapsed * 900); // ramps smoothly 560 -> 1100 px/s
        readerScroll.pos = Math.max(0, Math.min(max, readerScroll.pos + readerScroll.heldDir * speed * dt));
        readerScroll.targetY = readerScroll.pos;
        writeReaderScrollPos(readerScroll.pos);
        if ((readerScroll.heldDir > 0 && readerScroll.pos >= max) || (readerScroll.heldDir < 0 && readerScroll.pos <= 0)) {
          // Re-check max height once when hitting the bottom edge in case remote images grew the page.
          if (readerScroll.heldDir > 0) {
            const freshMax = t.getMax();
            if (freshMax > readerScroll.max) {
              readerScroll.max = freshMax;
              readerScroll.rafId = requestAnimationFrame(tick);
              return;
            }
          }
          readerScroll.heldDir = 0;
          readerScroll.heldCode = "";
          readerScroll.rafId = 0;
          return;
        }
        readerScroll.rafId = requestAnimationFrame(tick);
        return;
      }

      const diff = readerScroll.targetY - readerScroll.pos;
      if (Math.abs(diff) < 1.0) {
        readerScroll.pos = readerScroll.targetY;
        writeReaderScrollPos(readerScroll.pos);
        if (readerScroll.heldDir === 0) {
          readerScroll.rafId = 0;
          return;
        }
        readerScroll.rafId = requestAnimationFrame(tick);
        return;
      }
      // Frame-rate-independent exponential ease.
      const alpha = 1 - Math.exp(-16 * dt);
      readerScroll.pos = Math.max(0, Math.min(max, readerScroll.pos + diff * alpha));
      writeReaderScrollPos(readerScroll.pos);
      readerScroll.rafId = requestAnimationFrame(tick);
    };
    readerScroll.rafId = requestAnimationFrame(tick);
  }

  function pressReaderScrollKey(direction, e) {
    const code = (e && e.code) || "";
    const isRepeat = Boolean(e && e.repeat);
    // While key is already held in this direction, skip DOM queries entirely and let rAF drive.
    if (isRepeat && readerScroll.heldDir === direction && readerScroll.target) {
      ensureReaderScrollLoop();
      return;
    }

    const t = getReaderScrollTarget();
    if (!t) return;
    const max = t.getMax();
    if (max <= 0) return;

    const now = performance.now();
    const viewH = t.getViewH();
    const step = Math.max(150, Math.min(300, Math.round(viewH * 0.28)));

    if (readerScroll.targetEl !== t.el || !readerScroll.rafId) {
      readerScroll.target = t;
      readerScroll.targetEl = t.el;
      readerScroll.pos = t.getTop();
      readerScroll.lastRenderedY = Math.round(readerScroll.pos);
      readerScroll.targetY = readerScroll.pos;
    }
    readerScroll.max = max;
    readerScroll.heldDir = direction;
    readerScroll.heldCode = code;
    readerScroll.heldSince = now;
    readerScroll.targetY = Math.max(0, Math.min(max, readerScroll.targetY + direction * step));
    ensureReaderScrollLoop();
  }

  function scrollReaderEdge(bottom) {
    cancelReaderScroll();
    const t = getReaderScrollTarget();
    if (!t) return;
    const max = t.getMax();
    const dest = bottom ? max : 0;
    readerScroll.target = t;
    readerScroll.targetEl = t.el;
    readerScroll.max = max;
    readerScroll.pos = dest;
    readerScroll.lastRenderedY = dest;
    readerScroll.targetY = dest;
    t.setTop(dest);
  }

  PANES.forEach((id, i) => {
    $(id).addEventListener("mousedown", () => {
      if (i !== 0 && document.activeElement && document.activeElement.classList && document.activeElement.classList.contains("nav-item")) {
        document.activeElement.blur();
      }
      if (state.focusedPane !== i) {
        state.focusedPane = i;
        PANES.forEach((pid, pi) => $(pid).classList.toggle("focused", pi === i));
      }
    });
  });

  function isEditableTarget(el) {
    if (!el) return false;
    const tag = el.tagName;
    return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || el.isContentEditable;
  }

  function shortcutKey(e) {
    const raw = e.key || "";
    // Normal ASCII shortcut characters work directly (preserves non-QWERTY layouts like Dvorak/Colemak).
    if (raw.length === 1 && raw.charCodeAt(0) >= 0x20 && raw.charCodeAt(0) <= 0x7e) {
      return raw;
    }
    // Common full-width punctuation emitted by Chinese IMEs directly.
    if (raw === "？") return "?";
    if (raw === "【") return "[";
    if (raw === "】") return "]";
    if (raw === "、") return "/";
    // Fall back to physical key code when IME reports "Process" / "Unidentified" / non-ASCII.
    const c = e.code || "";
    if (c.startsWith("Key") && c.length === 4) {
      const ch = c[3];
      return e.shiftKey ? ch.toUpperCase() : ch.toLowerCase();
    }
    if (c.startsWith("Digit") && c.length === 6) {
      const d = c[5];
      if (d === "8" && e.shiftKey) return "*";
      return d;
    }
    if (c === "Slash") return e.shiftKey ? "?" : "/";
    if (c === "BracketLeft") return "[";
    if (c === "BracketRight") return "]";
    return raw;
  }

