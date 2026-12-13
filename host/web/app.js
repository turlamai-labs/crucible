(() => {
  "use strict";

  const state = {
    view: "bench",
    fixtures: [],
    selected: null,
    verification: null,
    bench: null,
    busy: false
  };
  const $ = (id) => document.getElementById(id);
  const statusNode = $("status-message");
  const planPath = $("plan-path");

  function setStatus(message, kind = "info") {
    statusNode.textContent = message;
    statusNode.dataset.kind = kind;
  }

  async function post(route, args = {}) {
    const response = await fetch("/api/" + route, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(args)
    });
    if (!response.ok) {
      throw new Error("Request failed (" + response.status + ").");
    }
    return await response.json();
  }

  function setBusy(value) {
    state.busy = value;
    $("refresh-status").disabled = value;
    $("validate-bench").disabled = value;
    $("read-dtcs").disabled = value;
    $("choose-plan").disabled = value;
    planPath.disabled = value;
    renderFixtures();
    renderSelection();
    renderVerification();
    renderEvidence();
  }

  function showView(view) {
    if (!["bench", "plans", "evidence"].includes(view)) return;
    state.view = view;
    for (const name of ["bench", "plans", "evidence"]) {
      $(name + "-view").hidden = name !== view;
    }
    for (const button of document.querySelectorAll("[data-view]")) {
      const active = button.dataset.view === view;
      button.classList.toggle("active", active);
      if (active) button.setAttribute("aria-current", "page");
      else button.removeAttribute("aria-current");
    }
    const headings = {
      bench: ["Bench", "Simulator readiness and diagnostics — this preview never contacts a physical ECU."],
      plans: ["Plans", "Select a bundled or local JSON plan, then verify it without ECU contact."],
      evidence: ["Evidence", "Review and export the immutable result of the latest verification."]
    };
    $("page-title").textContent = headings[view][0];
    $("page-subtitle").textContent = headings[view][1];
    $("window-section").textContent = headings[view][0];
    if (view === "plans") {
      const target = $("verify-plan").disabled ? $("choose-plan") : $("verify-plan");
      target.focus({ preventScroll: true });
    }
  }

  function badge(label, kind = "") {
    const node = document.createElement("span");
    node.className = "badge" + (kind ? " " + kind : "");
    node.textContent = label;
    return node;
  }

  function renderFixtures() {
    const list = $("fixture-list");
    list.replaceChildren();
    if (!state.fixtures.length) {
      const empty = document.createElement("div");
      empty.className = "empty";
      empty.textContent = "No bundled simulator plans are available. Choose a local JSON plan instead.";
      list.append(empty);
      return;
    }
    for (const fixture of state.fixtures) {
      const selected = state.selected && state.selected.kind === "fixture" &&
                       state.selected.id === fixture.id;
      const button = document.createElement("button");
      button.type = "button";
      button.className = "fixture-button";
      button.disabled = !fixture.available || state.busy;
      button.setAttribute("aria-pressed", selected ? "true" : "false");
      const info = document.createElement("span");
      const file = document.createElement("span");
      file.className = "fixture-name";
      file.textContent = fixture.file || fixture.id;
      const detail = document.createElement("span");
      detail.className = "fixture-detail";
      detail.textContent = [fixture.label, fixture.expected ? "expected " + fixture.expected : ""]
        .filter(Boolean).join(" · ");
      info.append(file, detail);
      const spacer = document.createElement("span");
      spacer.className = "sp";
      button.append(info, spacer, badge(fixture.available ? "simulator" : "unavailable",
                                        fixture.available ? "ci" : "danger"));
      button.addEventListener("click", () => selectFixture(fixture));
      list.append(button);
    }
  }

  function clearVerification() {
    state.verification = null;
    $("export-status").textContent = "";
    renderVerification();
    renderEvidence();
  }

  function selectFixture(fixture) {
    if (!fixture.available || state.busy) return;
    state.selected = {
      kind: "fixture",
      id: fixture.id,
      file: fixture.file,
      label: fixture.label
    };
    planPath.value = "";
    clearVerification();
    renderFixtures();
    renderSelection();
    setStatus("Selected " + fixture.file + ". Verify it before using the result.");
  }

  function selectPath(path) {
    const value = path.trim();
    state.selected = value
      ? { kind: "path", path: value, label: value.split(/[\\/]/).pop() || value }
      : null;
    clearVerification();
    renderFixtures();
    renderSelection();
  }

  function renderSelection() {
    const summary = $("selection-summary");
    summary.replaceChildren();
    const verify = $("verify-plan");
    verify.disabled = state.busy || !state.selected;
    if (!state.selected) {
      summary.className = "empty";
      summary.textContent = "Select a bundled plan or choose a local JSON file.";
      return;
    }
    summary.className = "stat";
    const title = document.createElement("div");
    title.className = "label";
    title.textContent = state.selected.kind === "fixture" ? "Bundled simulator plan" : "Local plan";
    const value = document.createElement("div");
    value.className = "value mono";
    value.textContent = state.selected.label || state.selected.file || state.selected.path;
    const provenance = document.createElement("div");
    provenance.className = "field-help";
    provenance.textContent = state.selected.kind === "fixture"
      ? "CI-simulated fixture. Verification reads the bundled plan and its referenced files."
      : "Local JSON plan. Referenced segment files are resolved relative to this plan.";
    summary.append(title, value, provenance);
  }

  function addFinding(container, finding) {
    const severity = String(finding.severity || "info").toLowerCase();
    const row = document.createElement("div");
    row.className = "find" + (severity === "error" ? " error" : severity === "warning" ? " warn" : "");
    const sev = document.createElement("span");
    sev.className = "sev";
    sev.textContent = severity.toUpperCase();
    const msg = document.createElement("span");
    msg.className = "msg";
    const code = finding.code || finding.kind;
    msg.textContent = (code ? code + " · " : "") + (finding.message || finding.summary || "No additional detail.");
    row.append(sev, msg);
    container.append(row);
  }

  function renderVerification() {
    const root = $("verification-result");
    root.replaceChildren();
    const result = state.verification;
    if (!result) {
      const empty = document.createElement("div");
      empty.className = "empty";
      empty.style.marginTop = "12px";
      empty.textContent = "No plan verified yet.";
      root.append(empty);
      return;
    }

    const head = document.createElement("div");
    head.className = "result-head";
    head.append(badge(result.ok ? "passed" : "failed", result.ok ? "ok" : "danger"));
    const file = document.createElement("span");
    file.className = "mono mute";
    file.textContent = result.file || result.fixtureId || "selected plan";
    const spacer = document.createElement("span");
    spacer.className = "sp";
    head.append(file, spacer);
    root.append(head);

    if (result.error && typeof result.error === "object" && result.error.kind) {
      const error = document.createElement("div");
      error.className = "find error";
      const sev = document.createElement("span");
      sev.className = "sev";
      sev.textContent = "ERROR";
      const message = document.createElement("span");
      message.className = "msg";
      message.textContent = result.error.kind + " · " + (result.error.message || "Verification could not complete.");
      error.append(sev, message);
      root.append(error);
    }

    for (const finding of (Array.isArray(result.findings) ? result.findings : [])) {
      addFinding(root, finding);
    }

    if (Array.isArray(result.segmentDetails) && result.segmentDetails.length) {
      const label = document.createElement("div");
      label.className = "field";
      label.style.marginTop = "12px";
      label.textContent = "Segment layout";
      root.append(label);
      for (const segment of result.segmentDetails) {
        const row = document.createElement("div");
        row.className = "segrow";
        const address = document.createElement("span");
        address.className = "mono";
        address.textContent = "0x" + Number(segment.address).toString(16).toUpperCase().padStart(8, "0");
        const spacer = document.createElement("span");
        spacer.className = "sp";
        const size = document.createElement("span");
        size.className = "mono";
        size.textContent = String(segment.bytes) + " B";
        const source = document.createElement("span");
        source.className = "field";
        source.textContent = segment.source || "inline";
        row.append(address, spacer, size, source);
        root.append(row);
      }
    }

    if (result.fingerprint) {
      const fingerprint = document.createElement("div");
      fingerprint.className = "field-help";
      fingerprint.textContent = "Fingerprint: " + result.fingerprint;
      root.append(fingerprint);
    }
    if (result.expected) {
      const expected = document.createElement("div");
      expected.className = "field-help";
      expected.textContent = "Expected fingerprint: " + result.expected +
        (result.match === true ? " · matches" : result.match === false ? " · mismatch" : "");
      root.append(expected);
    }

    const actions = document.createElement("div");
    actions.className = "action-row";
    const evidenceButton = document.createElement("button");
    evidenceButton.type = "button";
    evidenceButton.className = "btn";
    evidenceButton.textContent = "Export evidence…";
    evidenceButton.disabled = state.busy || !result.verificationId;
    evidenceButton.addEventListener("click", saveEvidence);
    const spacer2 = document.createElement("span");
    spacer2.className = "sp";
    const viewButton = document.createElement("button");
    viewButton.type = "button";
    viewButton.className = "btn";
    viewButton.textContent = "View evidence";
    viewButton.disabled = !result.verificationId;
    viewButton.addEventListener("click", () => showView("evidence"));
    actions.append(evidenceButton, spacer2, viewButton);
    root.append(actions);
  }

  function renderEvidence() {
    const result = state.verification;
    const empty = $("evidence-empty");
    const output = $("evidence-json");
    const exportButton = $("export-evidence");
    exportButton.disabled = state.busy || !result || !result.verificationId;
    if (!result) {
      empty.hidden = false;
      output.hidden = true;
      output.textContent = "";
      return;
    }
    empty.hidden = true;
    output.hidden = false;
    output.textContent = JSON.stringify(result, null, 2);
  }

  async function loadBench() {
    const data = await post("bench/status");
    state.bench = data;
    $("bench-ecu").textContent = data.ecu || "Unknown";
    $("bench-transport").textContent = data.transport || "—";
    $("bench-mode").textContent = data.mode || "unknown";
    $("bench-ready").textContent = data.ready ? "Ready · simulator" : "Not ready";
  }

  async function loadFixtures() {
    const data = await post("fixtures/catalog");
    state.fixtures = Array.isArray(data.fixtures) ? data.fixtures : [];
    renderFixtures();
    if (!state.selected) {
      const first = state.fixtures.find((fixture) => fixture.available);
      if (first) selectFixture(first);
    }
  }

  async function refreshStatus() {
    setBusy(true);
    try {
      await loadBench();
      setStatus("Simulator status refreshed.", "ok");
    } catch (error) {
      setStatus(error.message, "error");
    } finally {
      setBusy(false);
    }
  }

  async function validateBench() {
    setBusy(true);
    $("bench-result").textContent = "Validating simulator…";
    try {
      const result = await post("bench/validate");
      $("bench-result").textContent = JSON.stringify(result, null, 2);
      setStatus(result.ok ? "Simulator readiness check passed." : "Simulator readiness check failed.", result.ok ? "ok" : "error");
    } catch (error) {
      $("bench-result").textContent = error.message;
      setStatus(error.message, "error");
    } finally {
      setBusy(false);
    }
  }

  async function readDtcs() {
    setBusy(true);
    $("dtc-result").textContent = "Reading simulated DTCs…";
    try {
      const result = await post("bench/dtc-read");
      $("dtc-result").textContent = JSON.stringify(result, null, 2);
      setStatus("Simulated DTC read completed.", "ok");
    } catch (error) {
      $("dtc-result").textContent = error.message;
      setStatus(error.message, "error");
    } finally {
      setBusy(false);
    }
  }

  async function choosePlan() {
    if (state.busy) return;
    setBusy(true);
    setStatus("Opening the native plan picker…");
    try {
      const result = await post("plan/choose");
      if (result.status === "cancelled") {
        setStatus("Plan selection cancelled; the current selection is unchanged.");
      } else if (!result.ok || !result.path) {
        setStatus(result.error || result.status || "The native file picker is unavailable.", "error");
      } else {
        planPath.value = result.path;
        selectPath(result.path);
        setStatus("Selected " + result.path + ". Verify it before using the result.");
      }
    } catch (error) {
      setStatus(error.message, "error");
    } finally {
      setBusy(false);
    }
  }

  async function verifyPlan() {
    if (state.busy || !state.selected) return;
    setBusy(true);
    state.verification = null;
    renderVerification();
    renderEvidence();
    setStatus("Verifying the selected plan without ECU contact…");
    try {
      const result = state.selected.kind === "fixture"
        ? await post("fixtures/verify", { fixtureId: state.selected.id })
        : await post("plan/verify", { planPath: state.selected.path });
      state.verification = result;
      renderVerification();
      renderEvidence();
      setStatus(result.ok ? "Plan verification passed." : "Plan verification failed; inspect findings and recovery guidance.",
                result.ok ? "ok" : "error");
    } catch (error) {
      setStatus(error.message, "error");
    } finally {
      setBusy(false);
      renderVerification();
      renderEvidence();
    }
  }

  async function saveEvidence() {
    const result = state.verification;
    if (state.busy || !result || !result.verificationId) return;
    setBusy(true);
    $("export-status").textContent = "Waiting for the native save dialog…";
    try {
      const saved = await post("evidence/save-verification", { verificationId: result.verificationId });
      if (saved.status === "saved") {
        $("export-status").textContent = "Saved: " + saved.file;
        setStatus("Verification evidence exported.", "ok");
      } else if (saved.status === "cancelled") {
        $("export-status").textContent = "Export cancelled. No file was written.";
        setStatus("Evidence export cancelled.");
      } else {
        $("export-status").textContent = saved.status || "Export failed.";
        setStatus(saved.status || "Evidence export failed.", "error");
      }
    } catch (error) {
      $("export-status").textContent = error.message;
      setStatus(error.message, "error");
    } finally {
      setBusy(false);
      renderEvidence();
      renderVerification();
    }
  }

  $("theme-toggle").addEventListener("click", () => {
    const dark = $("app").classList.toggle("dark");
    $("theme-toggle").setAttribute("aria-label", dark ? "Switch to light theme" : "Switch to dark theme");
  });
  for (const button of document.querySelectorAll("[data-view]")) {
    button.addEventListener("click", () => showView(button.dataset.view));
  }
  $("refresh-status").addEventListener("click", refreshStatus);
  $("validate-bench").addEventListener("click", validateBench);
  $("read-dtcs").addEventListener("click", readDtcs);
  $("choose-plan").addEventListener("click", choosePlan);
  $("verify-plan").addEventListener("click", verifyPlan);
  $("export-evidence").addEventListener("click", saveEvidence);
  planPath.addEventListener("input", () => {
    selectPath(planPath.value);
    if (state.selected) setStatus("Local plan path changed. Verify it again before exporting evidence.");
  });

  document.addEventListener("keydown", (event) => {
    if (event.isComposing || event.keyCode === 229 || event.repeat ||
        event.metaKey || event.ctrlKey || event.altKey ||
        (event.target && event.target.closest("input,textarea,select,[contenteditable='true']")) ||
        document.querySelector("dialog[open]")) return;
    if (event.key === "Escape") {
      if (state.view === "evidence") showView("plans");
      else if (state.view === "plans") showView("bench");
      return;
    }
    if (event.key === "1") showView("bench");
    else if (event.key === "2") showView("plans");
    else if (event.key === "4") showView("evidence");
    else if (event.key.toLowerCase() === "o" && state.view === "plans") choosePlan();
    else if (event.key.toLowerCase() === "v" && state.view === "plans") verifyPlan();
    else if (event.key.toLowerCase() === "e" && state.verification) saveEvidence();
    else if (event.key === "?") setStatus("Shortcuts: 1 Bench · 2 Plans · V Verify · O Choose plan · 4 Evidence · E Export · Esc Back.");
  });

  renderSelection();
  renderFixtures();
  renderVerification();
  renderEvidence();
  Promise.allSettled([loadBench(), loadFixtures()]).then((results) => {
    const benchResult = results[0];
    const catalogResult = results[1];
    if (benchResult.status === "rejected") {
      $("bench-ecu").textContent = "Unavailable";
      $("bench-transport").textContent = "Unavailable";
      $("bench-ready").textContent = "Backend unavailable";
    }
    if (catalogResult.status === "rejected") {
      const empty = document.createElement("div");
      empty.className = "empty";
      empty.textContent = "Bundled plans could not be loaded. Check that the FlashPilot backend started, then retry the application.";
      $("fixture-list").replaceChildren(empty);
    }
    if (benchResult.status === "fulfilled" && catalogResult.status === "fulfilled") {
      setStatus("Simulator ready. Select or choose a plan to begin.");
    } else {
      const error = benchResult.status === "rejected" ? benchResult.reason : catalogResult.reason;
      setStatus("Backend initialization incomplete: " + (error && error.message ? error.message : String(error)), "error");
    }
  });
})();
