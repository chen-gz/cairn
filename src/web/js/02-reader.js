  function buildEmailCsp(allowRemote) {
    return allowRemote
      ? `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline' https: http:; img-src data: https: http:; font-src data: https: http:; object-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none';">`
      : `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; object-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none';">`;
  }

  function skipWsAndComments(str, idx) {
    const wsRe = /\s+/y;
    const cmtRe = /<!--(?:>|->|[\s\S]*?(?:--!?>|$))/y;
    let pos = idx;
    while (pos < str.length) {
      wsRe.lastIndex = pos;
      if (wsRe.exec(str)) {
        pos = wsRe.lastIndex;
        continue;
      }
      cmtRe.lastIndex = pos;
      if (cmtRe.exec(str)) {
        pos = cmtRe.lastIndex;
        continue;
      }
      break;
    }
    return pos;
  }

  function injectCsp(html, csp) {
    const doctypeRe = /<!doctype(?:\s+(?:"[^"]*"|'[^']*'|[^>"'])*)?>/yi;
    const htmlRe = /<html(?:\s+(?:"[^"]*"|'[^']*'|[^>"'])*)?>/yi;
    const headRe = /<head(?:\s+(?:"[^"]*"|'[^']*'|[^>"'])*)?>/yi;

    let pos = skipWsAndComments(html, 0);
    let injectPos = pos;

    doctypeRe.lastIndex = pos;
    if (doctypeRe.exec(html)) {
      const doctypeEnd = doctypeRe.lastIndex;
      pos = doctypeEnd;
      injectPos = pos;
      pos = skipWsAndComments(html, pos);
    }

    htmlRe.lastIndex = pos;
    if (htmlRe.exec(html)) {
      pos = htmlRe.lastIndex;
      injectPos = pos;
      pos = skipWsAndComments(html, pos);
    }

    headRe.lastIndex = pos;
    if (headRe.exec(html)) {
      pos = headRe.lastIndex;
      injectPos = pos;
    }

    return html.slice(0, injectPos) + csp + html.slice(injectPos);
  }

  function wireIframeLinks(iframe) {
    iframe.addEventListener("load", () => {
      try {
        const doc = iframe.contentDocument;
        if (!doc) return;
        doc.addEventListener("keydown", handleKeydown);
        doc.addEventListener("keyup", handleKeyup);
        if (iframe.contentWindow) {
          iframe.contentWindow.addEventListener("blur", stopAllKeyHolds);
        }
        doc.addEventListener("click", (e) => {
          const link = e.target && e.target.closest ? e.target.closest("a[href]") : null;
          if (!link) return;
          const rawHref = (link.getAttribute("href") || "").trim();
          if (!rawHref) return;
          if (rawHref.startsWith("#")) return; // Keep in-email anchor jumps working.
          e.preventDefault();
          try {
            if (!/^(https?:\/\/|mailto:)/i.test(rawHref)) {
              setStatus("Blocked unsafe or relative link URL", "err");
              return;
            }
            const parsed = new URL(rawHref);
            if (parsed.protocol === "https:" || parsed.protocol === "http:" || parsed.protocol === "mailto:") {
              const targetUrl = (parsed.protocol === "mailto:") ? rawHref : parsed.href;
              window.open(targetUrl, "_blank", "noopener,noreferrer");
            } else {
              setStatus(`Blocked unsafe link scheme: ${parsed.protocol}`, "err");
            }
          } catch {
            setStatus("Blocked invalid link URL", "err");
          }
        });
      } catch {}
    });
  }

  const READER_ICONS = {
    reply: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="9 17 4 12 9 7"/><path d="M20 18v-2a4 4 0 0 0-4-4H4"/></svg>`,
    forward: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="15 17 20 12 15 7"/><path d="M4 18v-2a4 4 0 0 1 4-4h12"/></svg>`,
    edit: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 20h9"/><path d="M16.5 3.5a2.12 2.12 0 0 1 3 3L7 19l-4 1 1-4Z"/></svg>`,
    mail: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect width="20" height="16" x="2" y="4" rx="2"/><path d="m22 7-8.97 5.7a1.94 1.94 0 0 1-2.06 0L2 7"/></svg>`,
    mailOpen: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21.2 8.4c.5.38.8.97.8 1.6v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V10a2 2 0 0 1 .8-1.6l8-6a2 2 0 0 1 2.4 0l8 6Z"/><path d="m22 10-8.97 5.7a1.94 1.94 0 0 1-2.06 0L2 10"/></svg>`,
    star: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polygon points="12 2 15.09 8.26 22 9.27 17 14.14 18.18 21.02 12 17.77 5.82 21.02 7 14.14 2 9.27 8.91 8.26 12 2"/></svg>`,
    starFilled: `<svg viewBox="0 0 24 24" fill="currentColor" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polygon points="12 2 15.09 8.26 22 9.27 17 14.14 18.18 21.02 12 17.77 5.82 21.02 7 14.14 2 9.27 8.91 8.26 12 2"/></svg>`,
    archive: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect width="20" height="5" x="2" y="3" rx="1"/><path d="M4 8v11a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8"/><path d="M10 12h4"/></svg>`,
    trash: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/></svg>`,
    moon: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z"/></svg>`,
    image: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect width="18" height="18" x="3" y="3" rx="2" ry="2"/><circle cx="9" cy="9" r="2"/><path d="m21 15-3.086-3.086a2 2 0 0 0-2.828 0L6 21"/></svg>`,
  };

  function sameFlags(a, b) {
    const sa = Array.from(new Set(a || [])).sort();
    const sb = Array.from(new Set(b || [])).sort();
    return sa.length === sb.length && sa.every((f, i) => f === sb[i]);
  }

  function syncReaderFlagsInPlace(m) {
    const flags = m.flags || [];
    const isSeen = flags.includes("\\Seen");
    const isFlagged = flags.includes("\\Flagged");
    const isDraft = flags.includes("\\Draft") || /(^|\/)drafts$/i.test(m.mailbox || "");
    const seenBtn = $("toggleSeenBtn");
    const starBtn = $("toggleStarBtn");
    if (!seenBtn || !starBtn || Boolean($("editDraftBtn")) !== isDraft) {
      renderReader();
      return;
    }
    const flagsHtml = flags.map((f) => `<span class="flag-chip">${esc(f)}</span>`).join("");
    const metaGrid = document.querySelector("#reader .meta-grid");
    const existingFlags = document.querySelector("#reader .meta-flags");
    const dateRow = document.querySelector("#reader .meta-date-row");
    if (flagsHtml) {
      if (existingFlags) {
        existingFlags.innerHTML = flagsHtml;
      } else if (dateRow) {
        const sp = document.createElement("span");
        sp.className = "meta-flags";
        sp.innerHTML = flagsHtml;
        dateRow.appendChild(sp);
      } else if (metaGrid) {
        renderReader();
        return;
      }
    } else if (existingFlags) {
      existingFlags.remove();
    }
    seenBtn.title = "Toggle read / unread (r)";
    seenBtn.innerHTML = `${isSeen ? READER_ICONS.mail : READER_ICONS.mailOpen}<span>${isSeen ? "Unread" : "Read"}</span>`;
    seenBtn.onclick = () => toggleFlag(m, "\\Seen", !isSeen);
    starBtn.classList.toggle("star-active", isFlagged);
    starBtn.title = `${isFlagged ? "Unstar" : "Star"} (s)`;
    starBtn.innerHTML = `${isFlagged ? READER_ICONS.starFilled : READER_ICONS.star}<span>${isFlagged ? "Starred" : "Star"}</span>`;
    starBtn.onclick = () => toggleFlag(m, "\\Flagged", !isFlagged);
  }

  function renderReader() {
    const el = $("reader");
    const m = state.currentEmail;
    if (!m) {
      el.innerHTML = `<div class="empty">Select an email to read</div>`;
      return;
    }

    const hasHtml = Boolean(m.html_body);
    const hasText = Boolean(m.text_body);
    const hasRemoteAssets = hasHtml && /https?:\/\//i.test(m.html_body);
    let mode = state.viewMode;
    if (mode === "html" && !hasHtml && hasText) mode = "text";
    if (mode === "text" && !hasText && hasHtml) mode = "html";

    const flags = m.flags || [];
    const isSeen = flags.includes("\\Seen");
    const isFlagged = flags.includes("\\Flagged");
    const isDraft = flags.includes("\\Draft") || /(^|\/)drafts$/i.test(m.mailbox || "");
    const delKey = `${m.account}:${m.mailbox}:${m.id}`;
    const isDeleteArmed = state.deleteArmedKey === delKey;
    const archiveTarget = getArchiveMailbox(m.account);
    const canArchive = Boolean(archiveTarget) && archiveTarget !== m.mailbox;
    const ICONS = READER_ICONS;
    const isDarkUi = getEffectiveTheme() === "dark";
    const useDarkEmail = isDarkUi && state.darkEmailMode && hasHtml;
    const flagsHtml = flags.map((f) => `<span class="flag-chip">${esc(f)}</span>`).join("");
    const attHtml = (m.attachments || [])
      .map((a) => `<span class="pill">📎 ${esc(a.filename)} (${esc(formatSize(a.size))})</span>`)
      .join("");
    const showSeg = hasHtml && hasText;

    el.innerHTML =
      `<div class="reader-header">` +
        `<div class="reader-mobile-bar">` +
          `<button id="mobileBackBtn" class="mobile-back-btn" type="button" aria-label="Back to list">` +
            `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="m15 18-6-6 6-6"/></svg>` +
            `<span>Back</span>` +
          `</button>` +
          `<span class="pill">${esc(formatMailboxName(m.mailbox))}</span>` +
        `</div>` +
        `<h1 class="reader-subject">${esc(m.subject || "(no subject)")}</h1>` +
        `<div class="meta-grid">` +
          `<span>From</span><span class="meta-val">${esc(m.from)}</span>` +
          (m.to ? `<span>To</span><span class="meta-val">${esc(m.to)}</span>` : "") +
          (m.cc ? `<span>Cc</span><span class="meta-val">${esc(m.cc)}</span>` : "") +
          (m.date || flagsHtml
            ? `<span>Date</span><span class="meta-val meta-date-row">${m.date ? `<span>${esc(m.date)}</span>` : ""}${flagsHtml ? `<span class="meta-flags">${flagsHtml}</span>` : ""}</span>`
            : "") +
        `</div>` +
        (attHtml ? `<div class="reader-attachments">${attHtml}</div>` : "") +
        `<div class="toolbar">` +
          `<div class="toolbar-group">` +
            (isDraft ? `<button id="editDraftBtn" class="act-btn primary-soft" title="Edit draft">${ICONS.edit}<span>Edit Draft</span></button>` : "") +
            `<button id="replyBtn" class="act-btn${isDraft ? "" : " primary-soft"}" title="Reply (R)">${ICONS.reply}<span>Reply</span></button>` +
            `<button id="forwardBtn" class="act-btn" title="Forward (f)">${ICONS.forward}<span>Forward</span></button>` +
            `<span class="toolbar-divider" aria-hidden="true"></span>` +
            `<button id="toggleSeenBtn" class="act-btn" title="Toggle read / unread (r)">${isSeen ? ICONS.mail : ICONS.mailOpen}<span>${isSeen ? "Unread" : "Read"}</span></button>` +
            `<button id="toggleStarBtn" class="act-btn${isFlagged ? " star-active" : ""}" title="${isFlagged ? "Unstar" : "Star"} (s)">${isFlagged ? ICONS.starFilled : ICONS.star}<span>${isFlagged ? "Starred" : "Star"}</span></button>` +
            (canArchive ? `<button id="archiveBtn" class="act-btn" title="Archive (e)">${ICONS.archive}<span>Archive</span></button>` : "") +
            `<button id="deleteBtn" class="act-btn danger-ghost${isDeleteArmed ? " armed" : ""}" title="Delete (d)">${ICONS.trash}<span>${isDeleteArmed ? "Confirm? (d)" : "Delete"}</span></button>` +
          `</div>` +
          `<div class="toolbar-group">` +
            (isDarkUi && hasHtml ? `<button id="toggleDarkEmailBtn" class="act-btn${state.darkEmailMode ? " img-active" : ""}" title="Toggle dark background for HTML email">${ICONS.moon}<span>${state.darkEmailMode ? "Dim" : "Original"}</span></button>` : "") +
            (hasHtml && hasRemoteAssets ? `<button id="toggleImagesBtn" class="act-btn${state.allowRemoteImages ? " img-active" : ""}" title="Toggle remote images (i)">${ICONS.image}<span>${state.allowRemoteImages ? "Images" : "Show images"}</span></button>` : "") +
            (showSeg
              ? `<div class="seg-group" role="group" aria-label="View mode">` +
                  `<button id="modeHtml" class="seg-btn${mode === "html" ? " active" : ""}" title="HTML view (v)">HTML</button>` +
                  `<button id="modeText" class="seg-btn${mode === "text" ? " active" : ""}" title="Plain text view (v)">Text</button>` +
                `</div>`
              : "") +
          `</div>` +
        `</div>` +
      `</div>` +
      `<div class="reader-body" id="readerBody"></div>`;

    const bodyEl = $("readerBody");
    if (mode === "html" && hasHtml) {
      const iframe = document.createElement("iframe");
      const supportsNativeDark = useDarkEmail && /prefers-color-scheme:\s*dark/i.test(m.html_body);
      iframe.className = "html-frame" + (useDarkEmail ? (supportsNativeDark ? " dark-email" : " dark-email-invert") : "");
      // Allow same-origin WITHOUT allow-scripts so keyboard scrolling works while all JS stays blocked.
      iframe.setAttribute("sandbox", "allow-same-origin");
      const csp = buildEmailCsp(state.allowRemoteImages);
      // Apply the invert filter on the viewport-sized iframe element (not root `html`)
      // so scrolling stays GPU-accelerated without re-filtering the entire document every frame.
      const darkEmailHead = useDarkEmail
        ? (supportsNativeDark
          ? `<meta name="color-scheme" content="light dark">`
          : `<style>html{min-height:100%!important;background:#fff!important;color:#000!important;color-scheme:light!important;}img,video,picture,svg,[style*="background-image"]{filter:invert(1) hue-rotate(180deg)!important;}</style>`)
        : "";
      iframe.srcdoc = injectCsp(m.html_body, csp + darkEmailHead);
      wireIframeLinks(iframe);
      iframe.addEventListener("load", () => {
        try {
          const doc = iframe.contentDocument;
          if (!doc) return;
          doc.addEventListener("mousedown", () => {
            if (state.focusedPane !== 2) {
              state.focusedPane = 2;
              PANES.forEach((pid, pi) => $(pid).classList.toggle("focused", pi === 2));
            }
          });
        } catch {}
      });
      bodyEl.appendChild(iframe);
    } else if (hasText) {
      const pre = document.createElement("pre");
      pre.className = "text-body";
      pre.textContent = m.text_body;
      bodyEl.appendChild(pre);
    } else {
      bodyEl.innerHTML = `<div class="empty">(empty body)</div>`;
    }

    const mobileBackBtn = $("mobileBackBtn");
    if (mobileBackBtn) mobileBackBtn.onclick = handleMobileBack;
    const darkEmailBtn = $("toggleDarkEmailBtn");
    if (darkEmailBtn) darkEmailBtn.onclick = () => { state.darkEmailMode = !state.darkEmailMode; renderReader(); };
    const imgBtn = $("toggleImagesBtn");
    if (imgBtn) imgBtn.onclick = () => { state.allowRemoteImages = !state.allowRemoteImages; renderReader(); };
    const htmlBtn = $("modeHtml");
    if (htmlBtn) htmlBtn.onclick = () => { state.viewMode = "html"; renderReader(); };
    const textBtn = $("modeText");
    if (textBtn) textBtn.onclick = () => { state.viewMode = "text"; renderReader(); };
    const editDraftBtn = $("editDraftBtn");
    if (editDraftBtn) editDraftBtn.onclick = () => openDraft(m);
    $("replyBtn").onclick = () => openReply(m);
    $("forwardBtn").onclick = () => openForward(m);
    $("toggleSeenBtn").onclick = () => toggleFlag(m, "\\Seen", !isSeen);
    $("toggleStarBtn").onclick = () => toggleFlag(m, "\\Flagged", !isFlagged);
    const archiveBtn = $("archiveBtn");
    if (archiveBtn) archiveBtn.onclick = () => archiveCurrentEmail(m);
    $("deleteBtn").onclick = () => deleteCurrentEmail(m);
  }

