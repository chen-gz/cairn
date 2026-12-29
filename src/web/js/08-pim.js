  const pimView = {
    kind: "contacts", collections: [], accounts: [], offset: 0,
    limit: 50, total: 0, sequence: 0, detailSequence: 0, syncing: false,
    searchTimer: null,
  };

  function pimDate(value, tzid = "") {
    if (!value) return "";
    const raw = String(value);
    const match = /^(\d{4})-?(\d{2})-?(\d{2})(?:T(\d{2}):?(\d{2})(?::?\d{2})?(Z)?)?$/.exec(raw);
    if (!match) return raw + (tzid ? " " + tzid : "");
    const date = match[1] + "-" + match[2] + "-" + match[3];
    if (!match[4]) return date + " (all day)";
    return date + " " + match[4] + ":" + match[5] + (match[6] ? " UTC" : tzid ? " " + tzid : "");
  }

  // iCalendar and vCard both fold long content lines and escape text values.
  // Parse only the fields we display; URLs and attachments remain inert.
  function pimProperties(body) {
    const lines = String(body || "").replace(/\r?\n[ \t]/g, "").split(/\r?\n/);
    const properties = [];
    for (const line of lines) {
      let colon = -1, quoted = false;
      for (let i = 0; i < line.length; i++) {
        if (line[i] === '"') quoted = !quoted;
        else if (line[i] === ":" && !quoted) { colon = i; break; }
      }
      if (colon < 1) continue;
      const head = line.slice(0, colon);
      const name = head.split(";")[0].split(".").pop().toUpperCase();
      const tzid = /(?:^|;)TZID=(?:"([^"]*)"|([^;]*))/i.exec(head);
      const value = line.slice(colon + 1).replace(/\\([nN,;\\])/g, (_, char) => /n/i.test(char) ? "\n" : char);
      properties.push({ name, value, tzid: tzid ? (tzid[1] || tzid[2]) : "" });
    }
    return properties;
  }

  function pimDetailFields(body, kind) {
    const properties = pimProperties(body);
    const labels = kind === "contacts"
      ? { FN: "Name", NICKNAME: "Nickname", ORG: "Organization", TITLE: "Position", EMAIL: "Email", TEL: "Phone", ADR: "Address", BDAY: "Birthday", URL: "Website", NOTE: "Notes" }
      : { SUMMARY: "Title", DTSTART: "Starts", DTEND: "Ends", DUE: "Due", LOCATION: "Location", DESCRIPTION: "Notes", RRULE: "Recurrence", RDATE: "Additional dates", EXDATE: "Excluded dates", "RECURRENCE-ID": "Recurrence exception", STATUS: "Status", ORGANIZER: "Organizer", ATTENDEE: "Attendee" };
    const sections = [];
    const stack = [];
    let section = null;
    for (const prop of properties) {
      if (prop.name === "BEGIN") {
        const component = prop.value.toUpperCase();
        stack.push(component);
        if ((kind === "contacts" && component === "VCARD") ||
            (kind === "calendar" && ["VEVENT", "VTODO", "VJOURNAL"].includes(component))) {
          section = { component, fields: [] };
          sections.push(section);
        }
        continue;
      }
      if (prop.name === "END") {
        if (section && stack.at(-1) === section.component) section = null;
        stack.pop();
        continue;
      }
      if (!section || stack.at(-1) !== section.component || !Object.hasOwn(labels, prop.name)) continue;
      const isDate = ["DTSTART", "DTEND", "DUE", "RECURRENCE-ID"].includes(prop.name);
      let value = isDate ? pimDate(prop.value, prop.tzid) : prop.value;
      if (prop.name === "ADR" || prop.name === "ORG") value = value.split(";").filter(Boolean).join(", ");
      if (value) section.fields.push({ label: labels[prop.name], value });
    }
    return sections;
  }

  function setPimStatus(message, error = false) {
    $("pimStatus").textContent = message;
    $("pimStatus").dataset.error = String(error);
  }

  function closePimModal() {
    $("pimModal").hidden = true;
    ++pimView.sequence;
    ++pimView.detailSequence;
    clearTimeout(pimView.searchTimer);
    pimView.searchTimer = null;
    $(pimView.kind === "contacts" ? "contactsBtn" : "calendarBtn").focus();
  }

  function pimRenderSelectors() {
    const media = pimView.kind === "contacts" ? "text/vcard" : "text/calendar";
    const collection = $("pimCollection");
    const previous = collection.value;
    collection.replaceChildren(new Option(pimView.kind === "contacts" ? "All address books" : "All calendars", ""));
    for (const item of pimView.collections.filter(item => item.kind === media)) {
      collection.add(new Option(`${item.account} · ${item.name || item.id} (${item.total})`, item.id));
    }
    if (Array.from(collection.options).some(option => option.value === previous)) collection.value = previous;

    const account = $("pimAccount");
    const previousAccount = account.value;
    const enabled = pimView.accounts.filter(item => item[pimView.kind]);
    account.replaceChildren(...enabled.map(item => new Option(item.name, item.name)));
    if (!enabled.length) account.add(new Option("No configured account", ""));
    else if (enabled.some(item => item.name === previousAccount)) account.value = previousAccount;
    const collectionAccount = pimView.collections.find(item => item.id === collection.value)?.account;
    if (collectionAccount && enabled.some(item => item.name === collectionAccount)) account.value = collectionAccount;
    $("pimSyncBtn").disabled = pimView.syncing || !account.value;
  }

  async function refreshPimOverview() {
    const sequence = ++pimView.sequence;
    try {
      const result = await api("/pim");
      if (sequence !== pimView.sequence || $("pimModal").hidden) return;
      pimView.collections = result.collections || [];
      pimView.accounts = result.accounts || [];
      pimRenderSelectors();
      await loadPimItems();
    } catch (error) {
      if (sequence === pimView.sequence && !$("pimModal").hidden) setPimStatus(error.message, true);
    }
  }

  async function openPimModal(kind) {
    setMobileDrawerOpen(false);
    pimView.kind = kind;
    pimView.offset = 0;
    pimView.total = 0;
    $("pimTitle").textContent = kind === "contacts" ? "Contacts" : "Calendar";
    $("pimSearch").value = "";
    $("pimCollection").replaceChildren();
    $("pimAccount").replaceChildren();
    $("pimSyncBtn").disabled = true;
    $("pimItems").replaceChildren();
    $("pimDetail").textContent = "Select an item.";
    $("pimModal").hidden = false;
    setPimStatus("Loading…");
    await refreshPimOverview();
    if (!$("pimModal").hidden) $("pimSearch").focus();
  }

  async function loadPimItems() {
    const sequence = ++pimView.sequence;
    const kind = pimView.kind;
    ++pimView.detailSequence;
    $("pimDetail").textContent = "Select an item.";
    $("pimItems").replaceChildren();
    $("pimPrevBtn").disabled = true;
    $("pimNextBtn").disabled = true;
    const params = new URLSearchParams({ limit: pimView.limit, offset: pimView.offset });
    if ($("pimCollection").value) params.set("collection", $("pimCollection").value);
    if ($("pimSearch").value.trim()) params.set("q", $("pimSearch").value.trim());
    try {
      const result = await api(`/pim/${kind}?${params}`);
      if (sequence !== pimView.sequence || $("pimModal").hidden) return;
      pimView.total = result.total;
      if (pimView.offset > 0 && !result.items.length && result.total > 0) {
        pimView.offset = Math.floor((result.total - 1) / pimView.limit) * pimView.limit;
        return loadPimItems();
      }
      const collectionNames = new Map(pimView.collections.map(item => [item.id, item.name]));
      for (const item of result.items) {
        const row = document.createElement("button");
        row.type = "button";
        row.className = "pim-item";
        const label = item.title || (kind === "contacts" ? "Unnamed contact" : "Untitled event");
        const sub = kind === "contacts" ? item.org : [pimDate(item.dtstart, item.dtstart_tzid), item.location, item.recurring ? "Repeating" : ""].filter(Boolean).join(" · ");
        row.innerHTML = `<strong>${esc(label)}</strong><span>${esc(sub || collectionNames.get(item.collection) || item.account)}</span>`;
        row.addEventListener("click", () => showPimDetail(item, row));
        $("pimItems").append(row);
      }
      $("pimPage").textContent = result.total ? `${pimView.offset + 1}–${pimView.offset + result.items.length} of ${result.total}` : "0 records";
      $("pimPrevBtn").disabled = pimView.offset === 0;
      $("pimNextBtn").disabled = pimView.offset + result.items.length >= result.total;
      if (!pimView.accounts.some(item => item[kind]) && !pimView.collections.some(item => item.kind === (kind === "contacts" ? "text/vcard" : "text/calendar"))) {
        setPimStatus("Enable iCloud sync in account setup or add the corresponding sync setting to Cairn's config.json.");
      } else if (!result.items.length) {
        setPimStatus($("pimSearch").value ? "No matching records." : "No synced records yet. Select an account and sync.");
      } else if (!pimView.syncing) {
        setPimStatus("");
      }
    } catch (error) {
      if (sequence === pimView.sequence && !$("pimModal").hidden) setPimStatus(error.message, true);
    }
  }

  async function showPimDetail(item, row) {
    const sequence = ++pimView.detailSequence;
    const kind = pimView.kind;
    $("pimItems").querySelector(".active")?.classList.remove("active");
    row.classList.add("active");
    $("pimDetail").textContent = "Loading…";
    try {
      const detail = await api(`/pim/${kind}/${encodeURIComponent(item.id)}`);
      if (sequence !== pimView.detailSequence || $("pimModal").hidden) return;
      const target = $("pimDetail");
      target.replaceChildren();
      const title = document.createElement("h2");
      title.textContent = item.title || (kind === "contacts" ? "Contact" : "Calendar item");
      target.append(title);
      for (const section of pimDetailFields(detail.body, kind)) {
        const list = document.createElement("dl");
        if (section.component !== "VCARD") {
          const heading = document.createElement("h3");
          heading.textContent = section.component === "VEVENT" ? "Event" : section.component === "VTODO" ? "Task" : "Journal";
          target.append(heading);
        }
        for (const field of section.fields) {
          const dt = document.createElement("dt"), dd = document.createElement("dd");
          dt.textContent = field.label;
          dd.textContent = field.value;
          list.append(dt, dd);
        }
        target.append(list);
      }
      const raw = document.createElement("details");
      const summary = document.createElement("summary"), pre = document.createElement("pre");
      summary.textContent = kind === "contacts" ? "vCard source" : "iCalendar source";
      pre.textContent = detail.body;
      raw.append(summary, pre);
      target.append(raw);
    } catch (error) {
      if (sequence === pimView.detailSequence && !$("pimModal").hidden) $("pimDetail").textContent = error.message;
    }
  }

  async function syncPimAccount() {
    const account = $("pimAccount").value;
    if (!account || pimView.syncing) return;
    if (state.syncing) { setPimStatus("Another sync is already running.", true); return; }
    pimView.syncing = true;
    $("pimSyncBtn").disabled = true;
    setPimStatus(`Synchronizing ${account}…`);
    let message = "", warning = false;
    try {
      const result = await api("/pim/sync", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ account }) });
      warning = result.exit_code !== 0;
      message = result.message || (warning ? "Sync completed with warnings." : "Sync complete.");
      if (!$("pimModal").hidden) await refreshPimOverview();
    } catch (error) {
      warning = true;
      message = error.message;
    } finally {
      pimView.syncing = false;
      $("pimSyncBtn").disabled = !$("pimAccount").value;
      if (!$("pimModal").hidden) setPimStatus(message, warning);
      setStatus(message, warning ? "warn" : "ok");
    }
  }

  $("contactsBtn").addEventListener("click", () => openPimModal("contacts"));
  $("calendarBtn").addEventListener("click", () => openPimModal("calendar"));
  $("closePimBtn").addEventListener("click", closePimModal);
  $("pimModal").addEventListener("click", event => { if (event.target === $("pimModal")) closePimModal(); });
  $("pimCollection").addEventListener("change", () => { pimView.offset = 0; pimRenderSelectors(); loadPimItems(); });
  $("pimAccount").addEventListener("change", () => { $("pimSyncBtn").disabled = pimView.syncing || !$("pimAccount").value; });
  $("pimSearch").addEventListener("input", () => {
    clearTimeout(pimView.searchTimer);
    ++pimView.sequence;
    pimView.searchTimer = setTimeout(() => { pimView.offset = 0; loadPimItems(); }, 200);
  });
  $("pimPrevBtn").addEventListener("click", () => { pimView.offset = Math.max(0, pimView.offset - pimView.limit); loadPimItems(); });
  $("pimNextBtn").addEventListener("click", () => { pimView.offset += pimView.limit; loadPimItems(); });
  $("pimSyncBtn").addEventListener("click", syncPimAccount);
  $("pimRefreshBtn").addEventListener("click", refreshPimOverview);
