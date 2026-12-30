  function buildEmailCsp(allowRemote) {
    return allowRemote
      ? `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline' https: http:; img-src data: blob: https:; font-src data: https: http:; object-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none';">`
      : `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; object-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none';">`;
  }

  let readerImageWork = null;

  function cancelReaderImageLoading() {
    if (!readerImageWork) return;
    readerImageWork.controller.abort();
    readerImageWork.objectUrls.forEach(url => URL.revokeObjectURL(url));
    readerImageWork = null;
  }

  function httpImageUrl(raw) {
    const value = raw.trim();
    if (!/^http:\/\//i.test(value) && !(value.startsWith("//") && location.protocol === "http:")) return null;
    try {
      const url = new URL(value, location.href);
      if (url.protocol !== "http:" || url.username || url.password) return null;
      url.hash = "";
      return url.href;
    } catch {
      return null;
    }
  }

  function imageSourceSpans(value) {
    const url = httpImageUrl(value);
    return url ? [{ start: 0, end: value.length, url }] : [];
  }

  function srcsetImageSpans(value) {
    const spans = [];
    let i = 0;
    while (i < value.length) {
      while (i < value.length && /[\s,]/.test(value[i])) i++;
      const start = i;
      while (i < value.length && !/\s/.test(value[i])) i++;
      let end = i;
      while (end > start && value[end - 1] === ",") end--;
      const url = httpImageUrl(value.slice(start, end));
      if (url) spans.push({ start, end, url });
      if (end < i) continue;
      // The remaining portion is the candidate's width/density descriptor.
      let depth = 0;
      while (i < value.length) {
        const c = value[i++];
        if (c === "(") depth++;
        if (c === ")" && depth) depth--;
        if (c === "," && !depth) break;
      }
    }
    return spans;
  }

  function cssImageSpans(value) {
    const spans = [];
    const urls = /url\(\s*(?:"([^"]*)"|'([^']*)'|([^\s"'()]+))\s*\)/gi;
    for (const match of value.matchAll(urls)) {
      const raw = match[1] ?? match[2] ?? match[3];
      const url = httpImageUrl(raw);
      if (url) {
        const start = match.index + match[0].indexOf(raw, 4);
        spans.push({ start, end: start + raw.length, url });
      }
    }
    return spans;
  }

  function replaceImageSpans(value, spans, replacements) {
    let result = "";
    let start = 0;
    for (const span of spans) {
      result += value.slice(start, span.start) + (replacements.get(span.url) || value.slice(span.start, span.end));
      start = span.end;
    }
    return result + value.slice(start);
  }

  async function loadHttpImages(iframe, work) {
    const doc = iframe.contentDocument;
    if (!doc || work.controller.signal.aborted || !iframe.isConnected) return;
    const jobs = new Map();
    const replacements = new Map();
    function add(value, spans, apply) {
      if (!spans.length) return;
      const job = { value, spans, apply };
      for (const span of spans) {
        if (!jobs.has(span.url)) jobs.set(span.url, new Set());
        jobs.get(span.url).add(job);
      }
    }
    function addAttribute(selector, attribute, parse) {
      for (const element of doc.querySelectorAll(selector)) {
        const value = element.getAttribute(attribute);
        if (value !== null) add(value, parse(value), result => element.setAttribute(attribute, result));
      }
    }
    addAttribute("img[src], input[type=image][src]", "src", imageSourceSpans);
    addAttribute("img[srcset], picture source[srcset]", "srcset", srcsetImageSpans);
    addAttribute("[background]", "background", imageSourceSpans);
    addAttribute("video[poster]", "poster", imageSourceSpans);
    addAttribute("svg image", "href", imageSourceSpans);
    addAttribute("svg image", "xlink:href", imageSourceSpans);
    addAttribute("[style]", "style", cssImageSpans);
    for (const style of doc.querySelectorAll("style")) {
      const value = style.textContent;
      add(value, cssImageSpans(value), result => { style.textContent = result; });
    }

    const urls = Array.from(jobs.keys());
    let next = 0;
    async function worker() {
      while (next < urls.length && !work.controller.signal.aborted && iframe.isConnected) {
        const url = urls[next++];
        try {
          const blob = await api("/image-proxy", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ url }),
            signal: work.controller.signal,
          }, "blob");
          if (work.controller.signal.aborted || !iframe.isConnected) return;
          const objectUrl = URL.createObjectURL(blob);
          work.objectUrls.push(objectUrl);
          replacements.set(url, objectUrl);
          for (const job of jobs.get(url)) job.apply(replaceImageSpans(job.value, job.spans, replacements));
        } catch {
          // An unavailable image must not prevent the rest of the email loading.
        }
      }
    }
    await Promise.all(Array.from({ length: Math.min(4, urls.length) }, worker));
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

  function emailLinkURL(rawHref) {
    const raw = rawHref.trim();
    if (!/^(https?:\/\/|mailto:)/i.test(raw)) return null;
    try {
      const parsed = new URL(raw);
      if (parsed.protocol === "http:" || parsed.protocol === "https:") {
        return parsed.hostname ? parsed.href : null;
      }
      return parsed.protocol === "mailto:" ? raw : null;
    } catch {
      return null;
    }
  }

  function nativeEmailLinkBridge() {
    return window.__cairnDesktop && window.webkit?.messageHandlers?.cairnApp;
  }

  const EMAIL_LINK_SELECTOR = "a[href], area[href], a[xlink\\:href]";

  function prepareIframeLinks(doc) {
    const native = Boolean(nativeEmailLinkBridge());
    for (const link of doc.querySelectorAll(EMAIL_LINK_SELECTOR)) {
      const raw = (link.getAttribute("href") || link.getAttribute("xlink:href") || "").trim();
      const internal = raw.startsWith("#");
      const url = internal ? raw : emailLinkURL(raw);
      link.removeAttribute("xlink:href");
      link.removeAttribute("ping");
      link.removeAttribute("download");
      if (!url) {
        link.removeAttribute("href");
        continue;
      }
      link.setAttribute("href", url);
      // WebKit may suppress event listeners in a script-disabled document.
      // Native navigation delegates can still intercept a genuine link click.
      link.setAttribute("target", internal || native ? "_self" : "_blank");
      link.setAttribute("rel", "noopener noreferrer");
      link.setAttribute("referrerpolicy", "no-referrer");
    }
  }

  function openEmailLink(rawHref) {
    const url = emailLinkURL(rawHref);
    if (!url) {
      setStatus("Blocked invalid or unsafe link URL", "err");
      return;
    }
    const desktop = nativeEmailLinkBridge();
    if (desktop) {
      // Opening a popup from the sandboxed email frame is unreliable in
      // WKWebView. The main frame asks the native app to open the URL instead.
      desktop.postMessage({ action: "openEmailLink", url });
      return;
    }
    // Create the link in the trusted parent document while the user's click
    // is still active. The email iframe keeps its restrictive sandbox.
    const link = document.createElement("a");
    link.href = url;
    link.target = "_blank";
    link.rel = "noopener noreferrer";
    link.referrerPolicy = "no-referrer";
    link.hidden = true;
    document.body.appendChild(link);
    try {
      link.click();
    } finally {
      link.remove();
    }
  }

  function wireIframeLinks(iframe) {
    iframe.addEventListener("load", () => {
      try {
        const doc = iframe.contentDocument;
        if (!doc) return;
        prepareIframeLinks(doc);
        // Do not expose popup-capable links until this document is prepared.
        iframe.inert = false;
        if (iframe.style) iframe.style.pointerEvents = "";
        doc.addEventListener("keydown", handleKeydown);
        doc.addEventListener("keyup", handleKeyup);
        if (iframe.contentWindow) {
          iframe.contentWindow.addEventListener("blur", stopAllKeyHolds);
        }
        const handleLink = e => {
          const target = e.target?.closest ? e.target : e.target?.parentElement;
          const link = target?.closest(EMAIL_LINK_SELECTOR);
          if (!link) return;
          const rawHref = (link.getAttribute("href") || link.getAttribute("xlink:href") || "").trim();
          if (rawHref.startsWith("#")) return; // Keep in-email anchor jumps working.
          e.preventDefault();
          try {
            openEmailLink(rawHref);
          } catch {
            setStatus("Unable to open link", "err");
          }
        };
        doc.addEventListener("click", e => { if (e.button === 0) handleLink(e); }, true);
        doc.addEventListener("auxclick", e => { if (e.button === 1) handleLink(e); }, true);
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
    cancelReaderImageLoading();
    const el = $("reader");
    const m = state.currentEmail;
    if (!m) {
      el.innerHTML = `<div class="empty">Select an email to read</div>`;
      return;
    }

    const hasHtml = Boolean(m.html_body);
    const hasText = Boolean(m.text_body);
    const hasRemoteAssets = hasHtml && /https?:\/\/|["'(\s]\/\/[a-z0-9.-]/i.test(m.html_body);
    let mode = state.viewMode;
    if (mode === "html" && !hasHtml && hasText) mode = "text";
    if (mode === "text" && !hasText && hasHtml) mode = "html";

    const flags = m.flags || [];
    const isSeen = flags.includes("\\Seen");
    const isFlagged = flags.includes("\\Flagged");
    const isDraft = flags.includes("\\Draft") || /(^|\/)drafts$/i.test(m.mailbox || "");
    const delKey = `${m.account}:${m.mailbox}:${m.id}`;
    const isDeleteArmed = state.deleteArmedKey === delKey;
    const archiveTarget = getArchiveMailbox(m.account, m.mailbox);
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
      // Keep email scripts and form submissions disabled. Browser tabs may open
      // the validated links directly when the email document suppresses handlers.
      const native = Boolean(nativeEmailLinkBridge());
      iframe.setAttribute("sandbox", native
        ? "allow-same-origin"
        : "allow-same-origin allow-popups allow-popups-to-escape-sandbox");
      if (!native) {
        iframe.inert = true;
        iframe.style.pointerEvents = "none";
      }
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
      if (state.allowRemoteImages) {
        const work = { controller: new AbortController(), objectUrls: [] };
        readerImageWork = work;
        iframe.addEventListener("load", () => {
          // Work in the sandboxed, same-origin document. The remote URL is
          // fetched by the authenticated backend and replaced by a local blob.
          loadHttpImages(iframe, work).catch(() => {});
        }, { once: true });
      }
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

