  async function loadQueue() {
    const seq = ++state.queueReqSeq;
    const scope = JSON.stringify([state.unifiedInbox, state.account]);
    const isLatest = () => seq === state.queueReqSeq && scope === JSON.stringify([state.unifiedInbox, state.account]);
    const targetAccounts = state.unifiedInbox
      ? state.accounts.map((a) => a.name)
      : (state.account ? [state.account] : []);
    if (targetAccounts.length === 0) {
      state.queue = { actions: [], parked: [], unpushed: [], errors: [], refused: [] };
      $("queueCount").textContent = "0";
      const qBtn = $("queueBtn");
      if (qBtn) {
        qBtn.classList?.remove("has-issues");
        qBtn.title = "Pending local queue (q)";
      }
      return;
    }
    try {
      const results = await Promise.all(
        targetAccounts.map(async (acc) => {
          const data = await api(`/accounts/${encodeURIComponent(acc)}/queue`);
          const tag = (rows) => (rows || []).map((r) => ({ ...r, _account: acc }));
          return {
            actions: tag(data && data.actions),
            parked: tag(data && data.parked),
            unpushed: tag(data && data.unpushed),
            errors: tag((data && data.errors || []).map(error => typeof error === "string" ? { error } : error)),
            refused: tag(data && data.refused),
          };
        })
      );
      if (!isLatest()) return;
      const merged = { actions: [], parked: [], unpushed: [], errors: [], refused: [] };
      for (const q of results) {
        merged.actions.push(...q.actions);
        merged.parked.push(...q.parked);
        merged.unpushed.push(...q.unpushed);
        merged.errors.push(...q.errors);
        merged.refused.push(...q.refused);
      }
      const prevSig = JSON.stringify([state.queue.actions, state.queue.parked, state.queue.unpushed, state.queue.refused, state.queue.errors]);
      const nextSig = JSON.stringify([merged.actions, merged.parked, merged.unpushed, merged.refused, merged.errors]);
      const qChanged = prevSig !== nextSig;
      state.queue = merged;
      const count = merged.actions.length + merged.parked.length + merged.unpushed.length;
      const issueCount = merged.parked.length + merged.refused.length + merged.errors.length;
      $("queueCount").textContent = String(count);
      const qBtn = $("queueBtn");
      if (qBtn) {
        qBtn.classList?.toggle("has-issues", issueCount > 0);
        const parts = [];
        if (merged.actions.length) parts.push(`${merged.actions.length} queued`);
        if (merged.parked.length) parts.push(`${merged.parked.length} parked`);
        if (merged.refused.length) parts.push(`${merged.refused.length} refused`);
        if (merged.errors.length) parts.push(`${merged.errors.length} error(s)`);
        qBtn.title = parts.length ? `Queue (q): ${parts.join(", ")}` : "Pending local queue (q)";
      }
      if (qChanged && state.emails.length > 0) renderEmailList();
      if (qChanged && !$("queueModal").hidden) renderQueueModal();
    } catch (err) {
      if (isLatest()) {
        state.queue = { actions: [], parked: [], unpushed: [], refused: [], errors: [{ error: err.message, subject: "Unable to load queue" }] };
        $("queueCount").textContent = "?";
        const qBtn = $("queueBtn");
        if (qBtn) {
          qBtn.classList?.add("has-issues");
          qBtn.title = `Queue (q): unable to load (${err.message})`;
        }
        if (!$("queueModal").hidden) renderQueueModal();
      }
    }
  }

  function formatQueueLabel(r, fallbackTitle) {
    const kind = r.kind || fallbackTitle;
    let detail = r.detail || "";
    if (kind === "set-flags") {
      if (detail === "+\\Seen") return { badge: "Mark Read", detail: "+\\Seen", cls: "seen" };
      if (detail === "-\\Seen") return { badge: "Mark Unread", detail: "-\\Seen", cls: "unseen" };
      if (detail === "+\\Flagged") return { badge: "Star", detail: "+\\Flagged", cls: "" };
      if (detail === "-\\Flagged") return { badge: "Unstar", detail: "-\\Flagged", cls: "unseen" };
      return { badge: "Flags", detail: detail || "set-flags", cls: "" };
    }
    if (kind === "move") {
      if (detail.includes(" -> ")) {
        const [fromMb, toMb] = detail.split(" -> ");
        detail = `${formatMailboxName(fromMb)} → ${formatMailboxName(toMb)}`;
      }
      return { badge: "Move", detail, cls: "" };
    }
    if (kind === "remove") {
      if (detail.startsWith("Delete from ")) {
        detail = `Delete from ${formatMailboxName(detail.slice("Delete from ".length))}`;
      }
      return { badge: "Delete", detail, cls: "del" };
    }
    if (kind === "add" || kind === "append") {
      const col = shortMailbox(r.collection);
      const isDraftAdd = /(^|\/)drafts$/i.test(col);
      return { badge: isDraftAdd ? "Draft" : "Add", detail: detail || (col ? `Save to ${formatMailboxName(col)}` : ""), cls: "" };
    }
    if (kind === "submit") return { badge: "Send", detail: detail || "Send email", cls: "" };
    return { badge: kind, detail, cls: "" };
  }

  function shortMailbox(col) {
    const s = String(col || "");
    const idx = s.indexOf("/imap/");
    return idx >= 0 ? s.slice(idx + 6) : s;
  }

  function formatQueueTime(iso) {
    if (!iso) return "";
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso;
    return d.toLocaleString([], { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit", second: "2-digit" });
  }

  function isUnconfirmedSend(row) {
    return row.kind === "submit" && (row.unconfirmed === true || String(row.error || "").startsWith("unconfirmed: "));
  }

  function queueRecoveryHint(row, section) {
    if (isUnconfirmedSend(row)) {
      return "This message may already have been sent. Check Sent Mail or confirm delivery before sending it again. Dismissing the record cannot recall the message.";
    }
    if (section === "Refused") {
      return "The server refused this change. Check the reason and correct the affected item or account permissions.";
    }
    if (section !== "Parked") return "";
    const reason = String(row.error || "").toLowerCase();
    if (reason.includes("unknown seq")) {
      return "The original mailbox item is unavailable. Check other folders and cancel this action if it is no longer needed.";
    }
    if (reason.includes("conflict") || reason.includes("diverg")) {
      return "Sync automatically merges compatible changes. This action remains parked.";
    }
    return "This action is paused. Review the error and cancel the obsolete record before repeating the action.";
  }

  async function viewQueueEmail(row, metaInfo) {
    const handle = String(row.handle ?? row.row);
    const acc = row._account || state.account;
    try {
      setStatus("Loading queued email...");
      const data = await api(`/accounts/${encodeURIComponent(acc)}/queue/${encodeURIComponent(handle)}`);
      state.queuePreview = {
        account: acc,
        handle,
        row,
        metaInfo,
        email: data,
      };
      renderQueueModal();
      setStatus("Loaded queued email", "ok");
    } catch (err) {
      setStatus("Failed to load queued email: " + err.message, "err");
    }
  }

  function renderQueueModal() {
    const body = $("queueBody");
    if (state.queuePreview) {
      const { account: previewAcc, handle, row, email: m } = state.queuePreview;
      const lbl = formatQueueLabel(row, row.kind || "Queued");
      $("queueModalTitle").textContent = `Queued ${lbl.badge} #${m.row} (${formatAccountName(previewAcc)})`;
      body.innerHTML = "";

      const bar = document.createElement("div");
      bar.className = "queue-preview-toolbar";
      const backBtn = document.createElement("button");
      backBtn.type = "button";
      backBtn.textContent = "← Back to Queue";
      backBtn.onclick = () => { state.queuePreview = null; renderQueueModal(); };
      bar.appendChild(backBtn);

      const actionsWrap = document.createElement("div");
      actionsWrap.className = "pills";
      const editBtn = document.createElement("button");
      editBtn.type = "button";
      editBtn.textContent = "Edit in Compose";
      editBtn.onclick = () => {
        if (isUnconfirmedSend(row) && !window.confirm("This message may already have been sent. Verify delivery before creating a replacement. Continue to Compose?")) return;
        $("queueModal").hidden = true;
        state.queuePreview = null;
        openCompose({
          title: m.kind === "submit" ? "Edit Queued Send" : "Edit Queued Draft",
          account: m.account,
          to: m.to || "",
          cc: m.cc || "",
          subject: m.subject || "",
          body: extractComposeBody(m),
          inReplyTo: findEmailHeader(m, "In-Reply-To"),
          references: findEmailHeader(m, "References"),
          editingQueueHandle: { account: m.account, handle },
        });
      };
      actionsWrap.appendChild(editBtn);

      const cancelBtn = document.createElement("button");
      cancelBtn.type = "button";
      cancelBtn.className = "danger-btn";
      cancelBtn.textContent = isUnconfirmedSend(row) ? "Dismiss Send Record" : m.kind === "submit" ? "Cancel Send" : "Cancel";
      cancelBtn.onclick = async () => {
        state.queuePreview = null;
        await cancelQueueRow(handle, previewAcc);
      };
      actionsWrap.appendChild(cancelBtn);
      bar.appendChild(actionsWrap);
      body.appendChild(bar);

      const header = document.createElement("div");
      const attHtml = (m.attachments || [])
        .map((a) => `<span class="pill">📎 ${esc(a.filename)} (${esc(formatSize(a.size))})</span>`)
        .join("");
      header.innerHTML =
        `<div class="queue-kind" style="margin-bottom:6px;">` +
          `<span class="queue-badge${lbl.cls ? " " + lbl.cls : ""}">${esc(lbl.badge)}</span>` +
          (lbl.detail ? `<span>${esc(lbl.detail)}</span>` : "") +
          `<span class="queue-meta">${esc(formatQueueTime(row.queuedAt))}</span>` +
        `</div>` +
        `<h2 class="reader-subject" style="font-size:17px;">${esc(m.subject || "(no subject)")}</h2>` +
        `<div class="meta-grid">` +
          `<span>From</span><span class="meta-val">${esc(m.from || "")}</span>` +
          (m.to ? `<span>To</span><span class="meta-val">${esc(m.to)}</span>` : "") +
          (m.cc ? `<span>Cc</span><span class="meta-val">${esc(m.cc)}</span>` : "") +
          (m.date ? `<span>Date</span><span class="meta-val">${esc(m.date)}</span>` : "") +
          `<span>Target</span><span class="meta-val">${esc(formatMailboxName(m.collection || ""))}</span>` +
        `</div>` +
        (attHtml ? `<div class="pills" style="margin-top:8px;">${attHtml}</div>` : "");
      body.appendChild(header);

      const recoveryHint = queueRecoveryHint(row, row.unconfirmed || row.error ? "Parked" : "");
      if (row.error || recoveryHint) {
        const warning = document.createElement("div");
        warning.className = "queue-meta";
        warning.textContent = [row.error, recoveryHint].filter(Boolean).join(" · ");
        body.appendChild(warning);
      }

      const previewBody = document.createElement("div");
      previewBody.className = "queue-preview-body";
      if (m.text_body) {
        const pre = document.createElement("pre");
        pre.className = "text-body";
        pre.textContent = m.text_body;
        previewBody.appendChild(pre);
      } else if (m.html_body) {
        const iframe = document.createElement("iframe");
        iframe.className = "html-frame";
        iframe.style.minHeight = "260px";
        iframe.setAttribute("sandbox", "allow-same-origin");
        const csp = buildEmailCsp(false);
        iframe.srcdoc = injectCsp(m.html_body, csp);
        wireIframeLinks(iframe);
        previewBody.appendChild(iframe);
      } else {
        previewBody.innerHTML = `<div class="empty">(empty body)</div>`;
      }
      body.appendChild(previewBody);
      return;
    }

    $("queueModalTitle").textContent = state.unifiedInbox
      ? "Pending Queue (All Accounts)"
      : `Pending Queue (${formatAccountName(state.account)})`;
    const actions = state.queue.actions || [];
    const parked = state.queue.parked || [];
    const unpushed = state.queue.unpushed || [];
    const refused = state.queue.refused || [];
    const errors = state.queue.errors || [];

    if (actions.length === 0 && parked.length === 0 && unpushed.length === 0 && refused.length === 0 && errors.length === 0) {
      body.innerHTML = `<div class="empty">No pending local changes</div>`;
      return;
    }

    body.innerHTML = "";
    const addSection = (title, rows, cancellable) => {
      if (rows.length === 0) return;
      const h = document.createElement("div");
      h.className = "section-label";
      h.style.paddingLeft = "0";
      h.textContent = `${title} (${rows.length})`;
      body.appendChild(h);
      for (const r of rows) {
        const div = document.createElement("div");
        div.className = "queue-row";
        const lbl = formatQueueLabel(r, title);
        const canPreview = Boolean(r.has_body);
        const rowAcc = r._account || state.account;
        const meta = [
          state.unifiedInbox ? formatAccountName(rowAcc) : "",
          formatMailboxName(shortMailbox(r.collection)),
          r.itemId != null ? `#${r.itemId}` : "",
          formatQueueTime(r.queuedAt || r.refusedAt),
          r.error || r.reason || "",
        ].filter(Boolean).join(" · ");
        const info = document.createElement("div");
        info.className = "queue-info";
        const recoveryHint = queueRecoveryHint(r, title);
        info.innerHTML =
          `<div class="queue-kind">` +
            `<span class="queue-badge${lbl.cls ? " " + lbl.cls : ""}">${esc(lbl.badge)}</span>` +
            (lbl.detail ? `<span>${esc(lbl.detail)}</span>` : "") +
          `</div>` +
          `<div class="queue-sub${canPreview ? " clickable" : ""}">${esc(r.subject || "(no subject)")}</div>` +
          `<div class="queue-meta">${esc(meta)}</div>` +
          (recoveryHint ? `<div class="queue-meta">${esc(recoveryHint)}</div>` : "");
        if (canPreview) {
          info.querySelector(".queue-sub").onclick = () => viewQueueEmail(r, meta);
        }
        div.appendChild(info);

        if (canPreview || cancellable) {
          const btnWrap = document.createElement("div");
          btnWrap.className = "pills";
          if (canPreview) {
            const viewBtn = document.createElement("button");
            viewBtn.textContent = "View";
            viewBtn.onclick = () => viewQueueEmail(r, meta);
            btnWrap.appendChild(viewBtn);
          }
          if (cancellable) {
            const btn = document.createElement("button");
            btn.className = "danger-btn";
            btn.textContent = isUnconfirmedSend(r) ? "Dismiss" : "Cancel";
            btn.onclick = () => cancelQueueRow(String(r.handle ?? r.row), rowAcc);
            btnWrap.appendChild(btn);
          }
          div.appendChild(btnWrap);
        }
        body.appendChild(div);
      }
    };

    addSection("Queued Actions", actions, true);
    addSection("Pending Push to Remote", unpushed, false);
    addSection("Parked", parked, true);
    addSection("Refused", refused, false);
    addSection("Errors", errors, false);
  }

