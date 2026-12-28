  function populateComposeAccounts(selectedAccount) {
    const sel = $("composeAccount");
    sel.innerHTML = "";
    for (const acc of state.accounts) {
      const opt = document.createElement("option");
      opt.value = acc.name;
      const label = formatAccountName(acc.name);
      opt.textContent = acc.email ? `${label} <${acc.email}>` : label;
      if (acc.name === selectedAccount) opt.selected = true;
      sel.appendChild(opt);
    }
  }

  const HTML_BLOCK_TAGS = new Set([
    "P", "DIV", "TR", "LI", "H1", "H2", "H3", "H4", "H5", "H6",
    "BLOCKQUOTE", "SECTION", "ARTICLE", "HEADER", "FOOTER", "TABLE", "HR", "BR",
  ]);
  const HTML_SKIP_TAGS = new Set(["STYLE", "SCRIPT", "NOSCRIPT", "HEAD", "TITLE", "TEMPLATE", "SVG"]);

  function htmlToReadableText(html) {
    if (!html) return "";
    try {
      const doc = new DOMParser().parseFromString(html, "text/html");
      const root = doc.body;
      if (!root) return "";
      const chunks = [];
      const walk = (node) => {
        if (!node) return;
        if (node.nodeType === 3) {
          const val = (node.nodeValue || "").replace(/[\u00a0\u200b\u200c\u200d\ufeff]+/g, " ");
          if (val) chunks.push(val);
          return;
        }
        if (node.nodeType !== 1) return;
        const tag = node.tagName;
        if (HTML_SKIP_TAGS.has(tag)) return;
        if (node.hasAttribute && node.hasAttribute("hidden")) return;
        const styleAttr = (node.getAttribute && node.getAttribute("style") || "").toLowerCase();
        if (/display\s*:\s*none/.test(styleAttr) || /visibility\s*:\s*hidden/.test(styleAttr)) return;

        const isBlock = HTML_BLOCK_TAGS.has(tag);
        if (tag === "BR" || tag === "HR") {
          chunks.push("\n");
          return;
        }
        if (isBlock) chunks.push("\n");
        else if (tag === "TD" || tag === "TH") chunks.push(" ");

        for (let child = node.firstChild; child; child = child.nextSibling) {
          walk(child);
        }

        if (isBlock) chunks.push("\n");
      };
      walk(root);
      const rawLines = chunks.join("").split(/\r?\n/);
      const out = [];
      let prevBlank = true;
      for (const line of rawLines) {
        const cleaned = line.replace(/[ \t]+/g, " ").trim();
        if (!cleaned) {
          if (!prevBlank) {
            out.push("");
            prevBlank = true;
          }
        } else {
          out.push(cleaned);
          prevBlank = false;
        }
      }
      while (out.length > 0 && out[out.length - 1] === "") out.pop();
      return out.join("\n");
    } catch {
      return "";
    }
  }

  function countReadableChars(text) {
    return String(text || "")
      .replace(/https?:\/\/\S+/gi, "")
      .replace(/[=\-_]{3,}/g, "")
      .replace(/\s+/g, "")
      .length;
  }

  function shouldPreferHtmlText(textBody, htmlText) {
    if (!htmlText) return false;
    if (!textBody || !textBody.trim()) return true;
    const textLen = countReadableChars(textBody);
    const htmlLen = countReadableChars(htmlText);
    const looksLikeStub = /view\s+(full\s+message|as\s+a\s+web\s*page|this\s+(email|message)\s+in\s+(your|a)\s+browser|html\s+version)/i.test(textBody);
    if (looksLikeStub && htmlLen > textLen + 40) return true;
    if (textLen < 160 && htmlLen > textLen * 1.8 && htmlLen > 80) return true;
    if (htmlLen > textLen * 2.5 && htmlLen - textLen > 200) return true;
    return false;
  }

  function extractComposeBody(m) {
    const textBody = m.text_body || "";
    const htmlText = m.html_body ? htmlToReadableText(m.html_body) : "";
    if (shouldPreferHtmlText(textBody, htmlText)) return htmlText;
    return textBody || htmlText;
  }

  const COMPOSE_AUTOSAVE_KEY = "cairn_compose_autosave";

  function loadComposeAutosave() {
    try {
      const raw = localStorage.getItem(COMPOSE_AUTOSAVE_KEY);
      if (!raw) return null;
      const d = JSON.parse(raw);
      if (!d || typeof d !== "object") return null;
      if (!d.to && !d.cc && !d.subject && !(d.body || "").trim()) return null;
      return d;
    } catch {
      return null;
    }
  }

  function clearComposeAutosave() {
    if (state.composeAutosaveTimer) {
      clearTimeout(state.composeAutosaveTimer);
      state.composeAutosaveTimer = null;
    }
    state.composeDirty = false;
    try {
      localStorage.removeItem(COMPOSE_AUTOSAVE_KEY);
    } catch {}
    const bar = $("composeAutosaveBar");
    if (bar) bar.hidden = true;
  }

  function persistComposeAutosave(showHint = true) {
    if ($("composeModal").hidden || !state.composeDirty) return;
    const to = $("composeTo").value.trim();
    const cc = $("composeCc").value.trim();
    const subject = $("composeSubject").value.trim();
    const body = $("composeBody").value;
    if (!to && !cc && !subject && !body.trim()) {
      clearComposeAutosave();
      if (showHint) $("composeHint").textContent = "";
      return;
    }
    const now = new Date();
    const payload = {
      account: $("composeAccount").value,
      to,
      cc,
      subject,
      body,
      title: $("composeTitle").textContent || "New Email",
      inReplyTo: state.composeInReplyTo || "",
      references: state.composeReferences || "",
      editingDraft: state.editingDraft || null,
      editingQueueHandle: state.editingQueueHandle || null,
      updatedAt: now.toISOString(),
    };
    try {
      localStorage.setItem(COMPOSE_AUTOSAVE_KEY, JSON.stringify(payload));
      if (showHint) {
        const hhmmss = now.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" });
        $("composeHint").textContent = `Auto-saved locally at ${hhmmss}`;
      }
    } catch {}
  }

  function scheduleComposeAutosave() {
    state.composeDirty = true;
    if (state.composeAutosaveTimer) clearTimeout(state.composeAutosaveTimer);
    state.composeAutosaveTimer = setTimeout(() => {
      state.composeAutosaveTimer = null;
      persistComposeAutosave(true);
    }, 500);
  }

  function flushComposeAutosave() {
    if (state.composeAutosaveTimer) {
      clearTimeout(state.composeAutosaveTimer);
      state.composeAutosaveTimer = null;
      persistComposeAutosave(false);
    }
  }

  function closeComposeModal() {
    if (state.composeBusy) return;
    flushComposeAutosave();
    $("composeModal").hidden = true;
  }

  function openCompose(opts = {}) {
    if (state.composeBusy) return;
    clearPendingKey();
    setMobileDrawerOpen(false);
    if (state.composeAutosaveTimer) {
      clearTimeout(state.composeAutosaveTimer);
      state.composeAutosaveTimer = null;
    }
    const isFresh = !opts.to && !opts.cc && !opts.subject && !opts.body && !opts.editingDraft && !opts.editingQueueHandle;
    const saved = isFresh ? loadComposeAutosave() : null;
    const src = saved || opts;

    const acc = src.account || state.account || (state.accounts[0] && state.accounts[0].name) || "gmail";
    populateComposeAccounts(acc);
    $("composeTitle").textContent = src.title || "New Email";
    $("composeTo").value = src.to || "";
    $("composeCc").value = src.cc || "";
    $("composeSubject").value = src.subject || "";
    $("composeBody").value = src.body || "";
    $("composeHint").textContent = "";
    state.composeInReplyTo = src.inReplyTo || "";
    state.composeReferences = src.references || "";
    state.composeForwardHtml = src.forwardHtml || "";
    state.composeForwardHeader = src.forwardHeader || "";
    state.editingDraft = src.editingDraft || null;
    state.editingQueueHandle = src.editingQueueHandle || null;
    state.composeDirty = Boolean(saved);

    const htmlBar = $("composeHtmlBar");
    const includeHtmlCb = $("composeIncludeHtml");
    if (htmlBar && includeHtmlCb) {
      const hasHtml = Boolean(state.composeForwardHtml);
      htmlBar.hidden = !hasHtml;
      includeHtmlCb.checked = hasHtml;
    }

    if (saved) {
      const ts = formatQueueTime(saved.updatedAt);
      $("composeAutosaveMsg").textContent = ts ? `Restored unsaved draft (${ts})` : "Restored unsaved draft";
      $("composeAutosaveBar").hidden = false;
    } else {
      $("composeAutosaveBar").hidden = true;
    }

    $("composeModal").hidden = false;
    setTimeout(() => {
      if (src.to || src.editingDraft || src.editingQueueHandle || saved) $("composeBody").focus();
      else $("composeTo").focus();
    }, 0);
  }

  function openDraft(m) {
    openCompose({
      title: "Edit Draft",
      account: m.account,
      to: m.to || "",
      cc: m.cc || "",
      subject: m.subject || "",
      body: extractComposeBody(m),
      inReplyTo: findEmailHeader(m, "In-Reply-To"),
      references: findEmailHeader(m, "References"),
      forwardHtml: m.html_body || "",
      editingDraft: { account: m.account, mailbox: m.mailbox, id: m.id },
    });
  }

  function findEmailHeader(m, name) {
    const lower = name.toLowerCase();
    const hdr = (m.headers || []).find((h) => (h.name || "").toLowerCase() === lower);
    return hdr ? hdr.value : "";
  }

  function openReply(m) {
    const replyTo = findEmailHeader(m, "Reply-To") || m.from || "";
    const rawSubj = m.subject || "";
    const subj = /^re:/i.test(rawSubj.trim()) ? rawSubj : `Re: ${rawSubj}`;
    const msgId = m.message_id || "";
    const prevRefs = findEmailHeader(m, "References");
    const refs = [prevRefs, msgId].filter(Boolean).join(" ").trim();
    const rawBody = extractComposeBody(m).trim();
    const snippet = rawBody
      ? rawBody
          .split(/\r?\n/)
          .slice(0, 40)
          .map((line) => "> " + line)
          .join("\n")
      : "";
    const body = snippet ? `\n\nOn ${m.date || ""}, ${m.from || ""} wrote:\n${snippet}\n` : "";
    openCompose({
      title: "Reply",
      account: m.account,
      to: replyTo,
      subject: subj,
      body,
      inReplyTo: msgId,
      references: refs,
    });
  }

  const FORWARD_MARKER = "---------- Forwarded message ---------";

  function buildForwardedHtml(plainBody, forwardHtml, forwardHeader) {
    if (!forwardHtml) return "";
    // If editing a draft that already holds standalone HTML and no forward header marker, send it as-is.
    if (!forwardHeader) return forwardHtml;

    const markerIdx = String(plainBody || "").indexOf(FORWARD_MARKER);
    const noteText = markerIdx > 0 ? plainBody.slice(0, markerIdx).trim() : "";
    const noteHtml = noteText
      ? `<div style="margin:0 0 14px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;font-size:14px;line-height:1.5;">${esc(noteText).replace(/\r?\n/g, "<br>")}</div>`
      : "";
    const hdrHtml =
      `<div style="margin:0 0 12px;padding:8px 0 8px 12px;border-left:2px solid #cbd5e1;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;font-size:12.5px;line-height:1.45;color:#4b5563;">` +
      esc(forwardHeader).replace(/\r?\n/g, "<br>") +
      `</div>`;
    const prefix = noteHtml + hdrHtml;

    // Insert cleanly inside <body> when forwarding a full HTML document so structure/styles stay valid.
    const bodyMatch = /<body\b[^>]*>/i.exec(forwardHtml);
    if (bodyMatch) {
      const insertAt = bodyMatch.index + bodyMatch[0].length;
      return forwardHtml.slice(0, insertAt) + prefix + forwardHtml.slice(insertAt);
    }
    return `<div>${prefix}${forwardHtml}</div>`;
  }

  function getComposeHtmlBody(plainBody) {
    const includeHtmlCb = $("composeIncludeHtml");
    if (!state.composeForwardHtml || (includeHtmlCb && !includeHtmlCb.checked)) return "";
    return buildForwardedHtml(plainBody, state.composeForwardHtml, state.composeForwardHeader);
  }

  function openForward(m) {
    const rawSubj = m.subject || "";
    const subj = /^fwd?:/i.test(rawSubj.trim()) ? rawSubj : `Fwd: ${rawSubj}`;
    const headerLines = [FORWARD_MARKER];
    if (m.from) headerLines.push(`From: ${m.from}`);
    if (m.date) headerLines.push(`Date: ${m.date}`);
    if (rawSubj) headerLines.push(`Subject: ${rawSubj}`);
    if (m.to) headerLines.push(`To: ${m.to}`);
    if (m.cc) headerLines.push(`Cc: ${m.cc}`);
    const headerBlock = headerLines.join("\n");
    const origBody = extractComposeBody(m).trim();
    const body = `\n\n${headerBlock}\n\n${origBody}\n`;
    openCompose({
      title: "Forward",
      account: m.account,
      to: "",
      subject: subj,
      body,
      inReplyTo: "",
      references: "",
      forwardHtml: m.html_body || "",
      forwardHeader: m.html_body ? headerBlock : "",
    });
    if ((m.attachments || []).length > 0) {
      $("composeHint").textContent = "Note: attachments are not included when forwarding yet.";
    }
  }

  function setComposeBusy(busy) {
    state.composeBusy = busy;
    $("saveDraftBtn").disabled = busy;
    $("queueSendBtn").disabled = busy;
    $("sendNowBtn").disabled = busy;
  }

  async function cleanupReplacedDraft() {
    const oldDraft = state.editingDraft;
    if (oldDraft) {
      await api(
        `/accounts/${encodeURIComponent(oldDraft.account)}/emails/${oldDraft.id}?mailbox=${encodeURIComponent(oldDraft.mailbox)}`,
        { method: "DELETE" }
      );
      state.editingDraft = null;
      if (state.currentEmail && state.currentEmail.account === oldDraft.account && state.currentEmail.mailbox === oldDraft.mailbox && state.currentEmail.id === oldDraft.id) {
        state.currentEmail = null;
        renderReader();
      }
    }

  }

  async function cancelReplacedQueuedSend() {
    const old = state.editingQueueHandle;
    if (!old) return;
    await api(`/accounts/${encodeURIComponent(old.account)}/queue/${encodeURIComponent(old.handle)}`, { method: "DELETE" });
    state.editingQueueHandle = null;
    state.composeDirty = true;
    persistComposeAutosave(false);
  }

  async function saveDraftFromCompose() {
    if (state.composeBusy) return;
    const account = $("composeAccount").value;
    const to = $("composeTo").value.trim();
    const cc = $("composeCc").value.trim();
    const subject = $("composeSubject").value.trim();
    const body = $("composeBody").value;
    if (!to && !cc && !subject && !body.trim()) {
      $("composeHint").textContent = "Write something before saving a draft.";
      return;
    }

    setComposeBusy(true);
    $("composeHint").textContent = "Saving draft...";
    let staged = false;
    try {
      await enqueueWrite(async () => {
        await cancelReplacedQueuedSend();
        await api(`/accounts/${encodeURIComponent(account)}/drafts`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            to,
            cc,
            subject,
            body,
            html_body: getComposeHtmlBody(body),
            in_reply_to: state.composeInReplyTo,
            references: state.composeReferences,
          }),
        });
        staged = true;
        await cleanupReplacedDraft();
      });
      clearComposeAutosave();
      $("composeModal").hidden = true;
      await loadAccounts();
      await loadMailboxes();
      await loadEmails();
      await loadQueue();
      setStatus(`Draft saved to ${formatAccountName(account)} queue (press q to inspect or Sync to push)`, "ok");
    } catch (err) {
      if (staged) {
        clearComposeAutosave();
        $("composeModal").hidden = true;
        setStatus("Draft saved; refresh or cleanup failed: " + err.message, "err");
        return;
      }
      $("composeHint").textContent = "Save draft failed: " + err.message;
      setStatus("Save draft failed: " + err.message, "err");
    } finally {
      setComposeBusy(false);
    }
  }

  async function submitCompose(syncAfter) {
    if (state.composeBusy) return;
    const account = $("composeAccount").value;
    const to = $("composeTo").value.trim();
    const cc = $("composeCc").value.trim();
    const subject = $("composeSubject").value.trim();
    const body = $("composeBody").value;
    if (!to) {
      $("composeHint").textContent = "Recipient 'To' is required.";
      $("composeTo").focus();
      return;
    }

    setComposeBusy(true);
    $("composeHint").textContent = syncAfter ? "Queueing & syncing via SMTP..." : "Queueing email...";
    let staged = false;
    try {
      await enqueueWrite(async () => {
        await cancelReplacedQueuedSend();
        await api(`/accounts/${encodeURIComponent(account)}/send`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            to,
            cc,
            subject,
            body,
            html_body: getComposeHtmlBody(body),
            in_reply_to: state.composeInReplyTo,
            references: state.composeReferences,
          }),
        });
        staged = true;
        await cleanupReplacedDraft();
      });
      clearComposeAutosave();
      $("composeModal").hidden = true;
      await loadQueue();
      if (syncAfter) {
        const result = await enqueueWrite(() => api(`/accounts/${encodeURIComponent(account)}/sync?intents_only=1`, { method: "POST" }));
        await loadAccounts();
        await loadMailboxes();
        await loadEmails();
        await loadQueue();
        if (result?.ok === true) setStatus(`Send queue processed via ${formatAccountName(account)}`, "ok");
        else setStatus("Send pending or incomplete; check Queue", "err");
      } else {
        await loadEmails();
        setStatus(`Queued send via ${formatAccountName(account)} (click Sync or q to inspect)`, "ok");
      }
    } catch (err) {
      if (staged) {
        clearComposeAutosave();
        $("composeModal").hidden = true;
        setStatus("Message queued; send, refresh or cleanup incomplete: " + err.message, "err");
        return;
      }
      $("composeHint").textContent = "Send failed: " + err.message;
      setStatus("Send failed: " + err.message, "err");
    } finally {
      setComposeBusy(false);
    }
  }

  $("composeBtn").addEventListener("click", () => openCompose());
  $("closeComposeBtn").addEventListener("click", closeComposeModal);
  $("composeModal").addEventListener("click", (e) => {
    if (e.target === $("composeModal")) closeComposeModal();
  });
  $("discardAutosaveBtn").addEventListener("click", () => {
    clearComposeAutosave();
    $("composeTitle").textContent = "New Email";
    $("composeTo").value = "";
    $("composeCc").value = "";
    $("composeSubject").value = "";
    $("composeBody").value = "";
    state.composeInReplyTo = "";
    state.composeReferences = "";
    state.composeForwardHtml = "";
    state.composeForwardHeader = "";
    const htmlBar = $("composeHtmlBar");
    if (htmlBar) htmlBar.hidden = true;
    state.editingDraft = null;
    state.editingQueueHandle = null;
    $("composeHint").textContent = "Discarded local draft";
    $("composeTo").focus();
  });
  ["composeAccount", "composeTo", "composeCc", "composeSubject", "composeBody"].forEach((id) => {
    $(id).addEventListener(id === "composeAccount" ? "change" : "input", scheduleComposeAutosave);
  });
  window.addEventListener("beforeunload", flushComposeAutosave);
  $("saveDraftBtn").addEventListener("click", saveDraftFromCompose);
  $("queueSendBtn").addEventListener("click", () => submitCompose(false));
  $("sendNowBtn").addEventListener("click", () => submitCompose(true));
  $("composeModal").addEventListener("keydown", (e) => {
    if ((e.ctrlKey || e.metaKey) && e.key === "Enter") {
      e.preventDefault();
      submitCompose(false);
    } else if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "s") {
      e.preventDefault();
      saveDraftFromCompose();
    }
  });

