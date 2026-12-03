/* ==========================================================================
   DotCore OS Alpine Bento Launcher — Frontend Controller
   - Zero external JS dependencies
   - Real-Time Multi-Display Mirror Sync over SSE (/api/events)
   - Offline Alpine TTS (Piper / espeak-ng) + Browser Web Speech fallback
   ========================================================================== */

(() => {
  const ICONS = {
    terminal: '<path d="M4 17l6-6-6-6M12 19h8" />',
    globe: '<circle cx="12" cy="12" r="9" /><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18" />',
    folder: '<path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7z" />',
    play: '<path d="M7 5l12 7-12 7V5z" />',
    tv: '<rect x="3" y="6" width="18" height="12" rx="2" /><path d="M8 21h8" />',
    gamepad: '<rect x="3" y="8" width="18" height="9" rx="4" /><path d="M8 10v4M6 12h4M16 11h.01M18 13h.01" />',
    home: '<path d="M4 11l8-7 8 7v9a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1v-9z" />',
    shield: '<path d="M12 3l8 3v6c0 5-3.5 8-8 9-4.5-1-8-4-8-9V6l8-3z" />',
  };

  const clientId = `c-${Math.random().toString(36).slice(2, 10)}`;
  const isLocalKiosk = ["127.0.0.1", "localhost"].includes(window.location.hostname);
  let appLaunchTarget = isLocalKiosk ? "hdmi" : "both";
  let currentView = "overview";
  let currentAppCategory = "ALL";
  let mirrorSync = true;
  let ttsEnabled = true;
  let syncedDisplays = 1;
  let lastState = null;
  let pendingPowerAction = null;
  let sseSource = null;
  let sseConnected = false;
  let sseFallbackTimer = null;

  // Monotonic sync state: guarantees rapid taps never revert to stale echoes or telemetry
  let localSeq = 0;
  let lastAppliedRev = 0;
  let pushInFlight = false;
  let queuedPatch = null;

  // DOM diff signatures to prevent destructive innerHTML rebuilds on Pi 3B+ WebKitGTK
  let lastServicesSig = "";
  let lastAppsSig = "";
  let lastSpecsSig = "";
  let lastOtaMetaSig = "";
  let lastOtaSnapsSig = "";
  let lastWifiStaSig = "";
  let lastWifiApSig = "";
  let hsConcurrent = true;
  let hsNat = true;

  const $ = (id) => document.getElementById(id);

  /* Inline Status (No Toasts — DotCore Industrial Spec) */
  function setStatus(msg, tone = "neutral") {
    const el = $("inline-status");
    el.textContent = `[${msg.toUpperCase()}]`;
    el.classList.remove("is-alert", "is-ok");
    if (tone === "alert") el.classList.add("is-alert");
    if (tone === "ok") el.classList.add("is-ok");
  }

  /* Optional Browser Speech Fallback when running in Preview Mode */
  function speakInBrowserIfNeeded(ttsPayload) {
    if (!ttsPayload || !ttsPayload.spoken || !ttsPayload.text) return;
    if (ttsPayload.engine !== "BROWSER SPEECH") return;
    if (!("speechSynthesis" in window)) return;
    try {
      window.speechSynthesis.cancel();
      const utter = new SpeechSynthesisUtterance(ttsPayload.text);
      utter.lang = "es-ES";
      utter.rate = 1.05;
      window.speechSynthesis.speak(utter);
    } catch (_) {}
  }

  function updateSyncBadge(count) {
    if (typeof count === "number" && count >= 1) {
      syncedDisplays = count;
    }
    $("sync-label").textContent = mirrorSync ? `SYNC // ${syncedDisplays}` : "SYNC OFF";
    $("sync-toggle").classList.toggle("is-synced", mirrorSync);
  }

  /* Shared UI State Sync (Serialized + Coalesced — last tap always wins) */
  function pushUiPatch(patch) {
    if (!mirrorSync && !("mirror_sync" in patch) && !("tts_enabled" in patch)) return;
    queuedPatch = queuedPatch ? { ...queuedPatch, ...patch } : { ...patch };
    if (!pushInFlight) {
      void flushUiPatchQueue();
    }
  }

  async function flushUiPatchQueue() {
    if (pushInFlight) return;
    pushInFlight = true;
    try {
      while (queuedPatch) {
        const nextPatch = queuedPatch;
        queuedPatch = null;
        const seq = ++localSeq;
        try {
          const data = await postJson(
            "/api/ui",
            { ...nextPatch, source: clientId, seq },
            false
          );
          if (data && data.ui && typeof data.ui.revision === "number") {
            if (data.ui.revision > lastAppliedRev) {
              lastAppliedRev = data.ui.revision;
            }
          }
        } catch (_) {
          // Next SSE state/resync will converge if connection blipped
        }
      }
    } finally {
      pushInFlight = false;
    }
  }

  function flashSignalLed() {
    const dot = $("signal-dot");
    if (!dot) return;
    dot.classList.add("is-tx");
    setTimeout(() => dot.classList.remove("is-tx"), 140);
  }

  /* Synchronized Wayland <-> Web Launch Curtain Choreography */
  let curtainTimer = null;
  function playLaunchCurtain(name, subtitle) {
    const curtain = $("launch-curtain");
    const bar = $("launch-curtain-bar");
    if (!curtain || !bar) return;

    $("launch-curtain-name").textContent = (name || "APP").toUpperCase();
    $("launch-curtain-sub").textContent = `[${(subtitle || "WAYLAND SURFACE").toUpperCase()}]`;
    curtain.hidden = false;

    const steps = [25, 55, 85, 100];
    steps.forEach((pct, idx) => {
      setTimeout(() => renderSegmentedBar(bar, pct, 24, "neutral"), idx * 75);
    });

    if (curtainTimer) clearTimeout(curtainTimer);
    curtainTimer = setTimeout(() => {
      curtain.hidden = true;
    }, 520);
  }

  function applySyncedUi(ui, { fromTelemetry = false } = {}) {
    if (!ui) return;

    if (typeof ui.synced_displays === "number") {
      updateSyncBadge(ui.synced_displays);
    }

    // Never let periodic telemetry clobber an in-flight local interaction
    if (fromTelemetry && (pushInFlight || queuedPatch !== null)) {
      return;
    }

    const rev = typeof ui.revision === "number" ? ui.revision : 0;
    if (rev > 0) {
      if (rev < lastAppliedRev) return;
      if (fromTelemetry && rev === lastAppliedRev) return;
    }

    // Ignore stale echoes from our own earlier taps while newer local taps exist
    if (ui.origin === clientId && typeof ui.seq === "number" && ui.seq < localSeq) {
      return;
    }

    if (rev > lastAppliedRev) {
      lastAppliedRev = rev;
    }

    if (typeof ui.mirror_sync === "boolean") {
      mirrorSync = ui.mirror_sync;
    }
    if (typeof ui.tts_enabled === "boolean") {
      ttsEnabled = ui.tts_enabled;
      $("tts-toggle").classList.toggle("is-on", ttsEnabled);
      $("tts-label").textContent = ttsEnabled ? "TTS ON" : "TTS OFF";
    }
    if (ui.motion) {
      document.documentElement.setAttribute("data-motion", ui.motion);
    }

    updateSyncBadge(ui.synced_displays);

    if (!mirrorSync) return;

    // If this event is our own latest tap echoed back, local DOM is already up to date
    if (ui.origin === clientId && ui.seq === localSeq) return;

    if (ui.theme && document.documentElement.getAttribute("data-theme") !== ui.theme) {
      applyThemeLocal(ui.theme);
    }
    if (ui.view && ui.view !== currentView) {
      setViewLocal(ui.view);
    }
    if (ui.app_category && ui.app_category !== currentAppCategory) {
      setCategoryLocal(ui.app_category);
    }
  }

  function stopFallbackPolling() {
    if (sseFallbackTimer) {
      clearInterval(sseFallbackTimer);
      sseFallbackTimer = null;
    }
  }

  function startFallbackPolling() {
    if (sseFallbackTimer) return;
    sseFallbackTimer = setInterval(() => {
      if (!sseConnected) refresh();
    }, 4000);
  }

  /* Connect SSE Stream for Instant Real-Time Mirroring (Zero Polling) */
  function connectSSE() {
    if (sseSource) sseSource.close();
    sseSource = new EventSource("/api/events");

    sseSource.onopen = () => {
      sseConnected = true;
      stopFallbackPolling();
    };

    sseSource.addEventListener("state", (evt) => {
      sseConnected = true;
      stopFallbackPolling();
      try {
        const data = JSON.parse(evt.data);
        render(data, { fromTelemetry: false });
      } catch (err) {
        console.error("[DOTCORE] state render error:", err);
        setStatus("RENDER ERROR", "alert");
      }
    });

    sseSource.addEventListener("telemetry", (evt) => {
      sseConnected = true;
      stopFallbackPolling();
      try {
        const data = JSON.parse(evt.data);
        render(data, { fromTelemetry: true });
      } catch (err) {
        console.error("[DOTCORE] telemetry render error:", err);
      }
    });

    sseSource.addEventListener("ui_sync", (evt) => {
      flashSignalLed();
      try {
        const ui = JSON.parse(evt.data);
        applySyncedUi(ui, { fromTelemetry: false });
      } catch (_) {}
    });

    sseSource.addEventListener("presence", (evt) => {
      try {
        const info = JSON.parse(evt.data);
        updateSyncBadge(info.synced_displays);
      } catch (_) {}
    });

    sseSource.addEventListener("resync", () => {
      refresh();
    });

    sseSource.addEventListener("launch_transition", (evt) => {
      flashSignalLed();
      try {
        const info = JSON.parse(evt.data);
        playLaunchCurtain(info.name, info.subtitle);
      } catch (_) {}
    });

    sseSource.addEventListener("state_dirty", (evt) => {
      try {
        const info = JSON.parse(evt.data);
        if (info.status) setStatus(info.status, "ok");
        if (info.tts) speakInBrowserIfNeeded(info.tts);
      } catch (_) {}
      if (!sseConnected) refresh();
    });

    sseSource.addEventListener("tts_speak", (evt) => {
      try {
        const tts = JSON.parse(evt.data);
        setStatus(`TTS // ${tts.engine}`, "ok");
        speakInBrowserIfNeeded(tts);
      } catch (_) {}
    });

    sseSource.onerror = () => {
      sseConnected = false;
      setStatus("SYNC RECONNECTING", "alert");
      startFallbackPolling();
    };
  }

  /* Theme Handling */
  function applyThemeLocal(theme) {
    document.documentElement.setAttribute("data-theme", theme);
    $("theme-label").textContent = theme.toUpperCase();
    try {
      localStorage.setItem("dotcore-theme", theme);
    } catch (_) {}
  }

  function toggleTheme() {
    const cur = document.documentElement.getAttribute("data-theme") || "dark";
    const next = cur === "dark" ? "light" : "dark";
    applyThemeLocal(next);
    setStatus(`MODE // ${next}`);
    pushUiPatch({ theme: next });
  }

  /* Navigation */
  function setViewLocal(viewName) {
    currentView = viewName;
    document.querySelectorAll(".view").forEach((v) => {
      v.classList.toggle("is-active", v.id === `view-${viewName}`);
    });
    document.querySelectorAll(".nav-item").forEach((btn) => {
      const name = btn.dataset.view;
      const active = name === viewName;
      btn.classList.toggle("is-active", active);
      btn.textContent = active ? `[ ${name.toUpperCase()} ]` : name.toUpperCase();
    });
  }

  function setView(viewName) {
    setViewLocal(viewName);
    pushUiPatch({ view: viewName });
  }

  function setCategoryLocal(cat) {
    currentAppCategory = cat;
    document.querySelectorAll("#app-filter .seg-opt").forEach((b) => {
      b.classList.toggle("is-active", b.dataset.cat === cat);
    });
    if (lastState) renderAllApps(lastState.apps);
  }

  function setCategory(cat) {
    setCategoryLocal(cat);
    pushUiPatch({ app_category: cat });
  }

  /* Segmented Progress Bar Builder */
  function renderSegmentedBar(container, percent, count, mode = "auto") {
    if (container.childElementCount !== count) {
      container.innerHTML = "";
      for (let i = 0; i < count; i++) {
        const block = document.createElement("span");
        block.className = "seg-block";
        container.appendChild(block);
      }
    }
    const filledCount = Math.round((Math.max(0, Math.min(100, percent)) / 100) * count);
    let fillClass = "is-filled";
    if (mode === "auto") {
      if (percent >= 85) fillClass = "is-hot";
      else if (percent >= 68) fillClass = "is-warn";
      else fillClass = "is-filled";
    } else if (mode === "good") {
      fillClass = "is-good";
    }

    Array.from(container.children).forEach((el, idx) => {
      el.className = idx < filledCount ? `seg-block ${fillClass}` : "seg-block";
    });
  }

  /* Sparkline Builder */
  function renderSparkline(history) {
    if (!history || !history.length) return;
    const width = 320;
    const height = 76;
    const step = width / Math.max(history.length - 1, 1);
    const pts = history
      .map((val, idx) => {
        const x = (idx * step).toFixed(1);
        const y = (height - (Math.max(0, Math.min(100, val)) / 100) * (height - 8) - 4).toFixed(1);
        return `${x},${y}`;
      })
      .join(" ");
    $("cpu-poly").setAttribute("points", pts);

    const avg = Math.round(history.reduce((a, b) => a + b, 0) / history.length);
    const avgY = (height - (avg / 100) * (height - 8) - 4).toFixed(1);
    $("cpu-avg-line").setAttribute("y1", avgY);
    $("cpu-avg-line").setAttribute("y2", avgY);
    $("cpu-avg-label").textContent = `AVG ${avg}%`;
  }

  /* Thermal Circular Gauge */
  function renderThermalGauge(tempC) {
    const circumference = 2 * Math.PI * 56;
    const clamped = Math.max(20, Math.min(85, tempC));
    const ratio = (clamped - 20) / 65;
    const offset = circumference * (1 - ratio);
    const arc = $("thermal-arc");
    const valEl = $("temp-val");
    const stateEl = $("temp-state");

    arc.style.strokeDashoffset = offset.toFixed(1);
    valEl.textContent = tempC.toFixed(1);

    valEl.classList.remove("val-good", "val-warn", "val-hot");
    stateEl.classList.remove("val-good", "val-warn", "val-hot");

    if (tempC >= 72) {
      arc.style.stroke = "var(--accent)";
      valEl.classList.add("val-hot");
      stateEl.classList.add("val-hot");
      stateEl.textContent = "HOT";
    } else if (tempC >= 60) {
      arc.style.stroke = "var(--warning)";
      valEl.classList.add("val-warn");
      stateEl.classList.add("val-warn");
      stateEl.textContent = "WARM";
    } else {
      arc.style.stroke = "var(--text-display)";
      stateEl.classList.add("val-good");
      stateEl.textContent = "NOMINAL";
    }
  }

  /* App Card Builder */
  function createAppCard(app) {
    const btn = document.createElement("button");
    btn.className = "app-card";
    btn.type = "button";
    btn.innerHTML = `
      <div class="app-card-top">
        <svg class="app-icon" viewBox="0 0 24 24">${ICONS[app.icon] || ICONS.terminal}</svg>
        <span class="mono-label muted">${app.category}</span>
      </div>
      <div>
        <div class="app-title">${app.name}</div>
        <div class="mono-label muted">${app.subtitle}</div>
      </div>
    `;
    btn.addEventListener("click", () => launchApp(app));
    return btn;
  }

  /* Service Row Builder */
  function createServiceRow(svc) {
    const row = document.createElement("div");
    row.className = "service-row";
    row.innerHTML = `
      <div class="service-meta">
        <span class="mono-val">${svc.label}</span>
        <span class="mono-label muted">${svc.detail} // <span class="${svc.active ? "val-good" : ""}">${svc.active ? "ON" : "OFF"}</span></span>
      </div>
      <button type="button" class="service-toggle-btn ${svc.active ? "is-on" : ""}" aria-pressed="${svc.active}">
        <span class="switch-track"><span class="switch-thumb"></span></span>
      </button>
    `;
    row.querySelector("button").addEventListener("click", () => toggleService(svc.id));
    return row;
  }

  /* Access Lock & Password Gate */
  let authToken = "";
  let authResolver = null;

  function updateLockPill() {
    const btn = $("auth-lock-btn");
    const lbl = $("auth-lock-label");
    if (!btn || !lbl) return;
    const unlocked = Boolean(authToken);
    btn.classList.toggle("is-synced", unlocked);
    lbl.textContent = unlocked ? "UNLOCKED" : "LOCKED";
  }

  function requestPasswordUnlock() {
    return new Promise((resolve) => {
      authResolver = resolve;
      $("auth-error-msg").hidden = true;
      $("auth-password-input").value = "";
      $("auth-modal").hidden = false;
      setTimeout(() => $("auth-password-input").focus(), 40);
    });
  }

  function closeAuthModal(resultToken = "") {
    $("auth-modal").hidden = true;
    if (authResolver) {
      const fn = authResolver;
      authResolver = null;
      fn(resultToken);
    }
  }

  /* API Actions */
  async function postJson(url, payload, allowPrompt = true) {
    const headers = { "Content-Type": "application/json" };
    if (authToken) headers["X-DotCore-Token"] = authToken;
    const res = await fetch(url, {
      method: "POST",
      headers,
      body: JSON.stringify(payload),
    });
    const data = await res.json();
    if (data && data.auth_required && allowPrompt) {
      authToken = "";
      updateLockPill();
      setStatus("PASSWORD REQUIRED", "alert");
      const newToken = await requestPasswordUnlock();
      if (!newToken) {
        return { ok: false, error: "CANCELLED" };
      }
      return postJson(url, payload, false);
    }
    return data;
  }

  async function authFetch(url, allowPrompt = true) {
    const headers = {};
    if (authToken) headers["X-DotCore-Token"] = authToken;
    const res = await fetch(url, { headers, cache: "no-store" });
    if (res.status === 401 && allowPrompt) {
      authToken = "";
      updateLockPill();
      setStatus("PASSWORD REQUIRED", "alert");
      const newToken = await requestPasswordUnlock();
      if (!newToken) return null;
      return authFetch(url, false);
    }
    return res;
  }

  function resolveWebAppUrl(app) {
    if (app.web_port) {
      const proto = window.location.protocol || "http:";
      const host = window.location.hostname || "10.42.0.1";
      const portPart = app.web_port === 80 ? "" : `:${app.web_port}`;
      return `${proto}//${host}${portPart}${app.web_path || "/"}`;
    }
    return app.url || "";
  }

  async function launchApp(app) {
    const target = isLocalKiosk ? "hdmi" : appLaunchTarget;
    setStatus(`LAUNCHING ${app.name} [${target.toUpperCase()}]...`);
    try {
      const data = await postJson("/api/apps/launch", { id: app.id, target });
      setStatus(data.message || `LAUNCHED ${app.name}`, data.ok ? "ok" : "alert");
      if (!data.ok) return;

      if (!isLocalKiosk && target !== "hdmi") {
        const mode = data.web_mode || app.web_mode || "screen";
        if (mode === "terminal") {
          openWorkspace("terminal");
        } else if (mode === "files") {
          openWorkspace("files");
        } else if (mode === "url") {
          const url = resolveWebAppUrl(app);
          if (url) window.open(url, "_blank", "noopener");
        } else {
          openWorkspace("screen");
        }
      }
    } catch (_) {
      setStatus("ERROR: LAUNCH FAILED", "alert");
    }
  }

  /* ========================================================================
     Dual-Environment Workspace (Web Terminal / Web Files / Live Wayland Screen)
     ======================================================================== */
  let wsCurrentTab = "terminal";
  let wsFilesPath = "";
  let wsFilesParent = "";
  let wsTermHistory = [];
  let wsTermHistIdx = -1;
  let wsScreenTimer = null;
  let wsScreenPaused = false;
  let wsScreenBlobUrl = "";

  function stopScreenStream() {
    if (wsScreenTimer) {
      clearInterval(wsScreenTimer);
      wsScreenTimer = null;
    }
  }

  function closeWorkspace() {
    stopScreenStream();
    const modal = $("workspace-modal");
    if (modal) modal.hidden = true;
  }

  function openWorkspace(tab = "terminal") {
    const modal = $("workspace-modal");
    if (!modal) return;
    modal.hidden = false;
    setWorkspaceTab(tab);
  }

  function setWorkspaceTab(tab) {
    wsCurrentTab = tab;
    stopScreenStream();
    document.querySelectorAll("#ws-tabs .seg-opt").forEach((b) => {
      b.classList.toggle("is-active", b.dataset.ws === tab);
    });
    ["terminal", "files", "screen"].forEach((name) => {
      const pane = $(`ws-pane-${name}`);
      if (pane) pane.hidden = name !== tab;
    });
    if (tab === "terminal") {
      void initTerminalPane();
    } else if (tab === "files") {
      void loadFiles(wsFilesPath);
    } else if (tab === "screen") {
      wsScreenPaused = false;
      const tgl = $("ws-screen-toggle");
      if (tgl) tgl.textContent = "PAUSE";
      void initScreenPane();
    }
  }

  async function initTerminalPane() {
    try {
      const res = await fetch("/api/terminal/status", { cache: "no-store" });
      const st = await res.json();
      if (st.cwd && $("ws-term-cwd")) $("ws-term-cwd").textContent = st.cwd;
      const ttydLink = $("ws-ttyd-link");
      if (ttydLink) {
        if (st.ttyd_active) {
          ttydLink.href = `http://${window.location.hostname}:${st.ttyd_port || 7681}`;
          ttydLink.hidden = false;
        } else {
          ttydLink.hidden = true;
        }
      }
    } catch (_) {}
    setTimeout(() => $("ws-term-input")?.focus(), 40);
  }

  async function runTerminalCommand(cmd) {
    const clean = (cmd || "").trim();
    if (!clean) return;
    const outEl = $("ws-term-output");
    wsTermHistory.unshift(clean);
    if (wsTermHistory.length > 40) wsTermHistory.pop();
    wsTermHistIdx = -1;

    if (outEl) {
      outEl.textContent += `\n$ ${clean}\n`;
      outEl.scrollTop = outEl.scrollHeight;
    }
    try {
      const res = await postJson("/api/terminal/exec", { command: clean });
      if (res.cwd && $("ws-term-cwd")) $("ws-term-cwd").textContent = res.cwd;
      if (outEl) {
        outEl.textContent += res.output || (res.error ? `[ERROR] ${res.error}\n` : "");
        outEl.scrollTop = outEl.scrollHeight;
      }
    } catch (_) {
      if (outEl) outEl.textContent += "[ERROR: TERMINAL REQUEST FAILED]\n";
    }
  }

  function formatBytes(n) {
    if (!n) return "0 B";
    if (n < 1024) return `${n} B`;
    if (n < 1048576) return `${(n / 1024).toFixed(1)} KB`;
    return `${(n / 1048576).toFixed(1)} MB`;
  }

  async function loadFiles(relPath = "") {
    const list = $("ws-files-list");
    if (!list) return;
    list.innerHTML = '<div class="ws-file-row"><span class="mono-label muted">LOADING...</span></div>';
    const res = await authFetch(`/api/files/list?path=${encodeURIComponent(relPath)}`);
    if (!res) {
      list.innerHTML = '<div class="ws-file-row"><span class="mono-label muted">UNLOCK REQUIRED</span></div>';
      return;
    }
    const data = await res.json();
    if (!data.ok) {
      list.innerHTML = `<div class="ws-file-row"><span class="mono-label val-hot">${data.error || "ERROR"}</span></div>`;
      return;
    }
    wsFilesPath = data.path || "";
    wsFilesParent = data.parent || "";
    if ($("ws-files-path")) {
      $("ws-files-path").textContent = wsFilesPath ? `${data.root}/${wsFilesPath}` : data.root;
    }
    list.innerHTML = "";
    if (!data.entries.length) {
      list.innerHTML = '<div class="ws-file-row"><span class="mono-label muted">EMPTY DIRECTORY</span></div>';
      return;
    }
    data.entries.forEach((entry) => {
      const row = document.createElement("div");
      row.className = "ws-file-row";
      const nameBtn = document.createElement("button");
      nameBtn.type = "button";
      nameBtn.className = "ws-file-name";
      nameBtn.textContent = entry.is_dir ? `[DIR] ${entry.name}/` : entry.name;
      nameBtn.addEventListener("click", () => {
        if (entry.is_dir) void loadFiles(entry.path);
        else void downloadFile(entry.path, entry.name);
      });

      const meta = document.createElement("span");
      meta.className = "mono-label muted";
      meta.textContent = entry.is_dir ? entry.mtime : `${formatBytes(entry.size)} // ${entry.mtime}`;

      const actions = document.createElement("div");
      actions.className = "ws-quick-btns";
      if (!entry.is_dir) {
        const dlBtn = document.createElement("button");
        dlBtn.type = "button";
        dlBtn.className = "ghost-link";
        dlBtn.textContent = "GET";
        dlBtn.addEventListener("click", () => void downloadFile(entry.path, entry.name));
        actions.appendChild(dlBtn);
      }
      const delBtn = document.createElement("button");
      delBtn.type = "button";
      delBtn.className = "ghost-link";
      delBtn.textContent = "DEL";
      delBtn.addEventListener("click", async () => {
        const r = await postJson("/api/files/delete", { path: entry.path });
        setStatus(r.message || r.error || "DONE", r.ok ? "ok" : "alert");
        if (r.ok) void loadFiles(wsFilesPath);
      });
      actions.appendChild(delBtn);

      row.appendChild(nameBtn);
      row.appendChild(meta);
      row.appendChild(actions);
      list.appendChild(row);
    });
  }

  async function downloadFile(relPath, filename) {
    const res = await authFetch(`/api/files/download?path=${encodeURIComponent(relPath)}`);
    if (!res || !res.ok) return;
    const blob = await res.blob();
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url;
    a.download = filename;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  }

  async function uploadSelectedFile(file) {
    if (!file) return;
    if (file.size > 10 * 1024 * 1024) {
      setStatus("MAX UPLOAD 10MB", "alert");
      return;
    }
    setStatus(`UPLOADING ${file.name}...`);
    const reader = new FileReader();
    reader.onload = async () => {
      const result = String(reader.result || "");
      const b64 = result.includes(",") ? result.split(",", 2)[1] : result;
      const res = await postJson("/api/files/upload", {
        path: wsFilesPath,
        filename: file.name,
        content_b64: b64,
      });
      setStatus(res.message || res.error || "UPLOADED", res.ok ? "ok" : "alert");
      if (res.ok) void loadFiles(wsFilesPath);
    };
    reader.readAsDataURL(file);
  }

  async function initScreenPane() {
    try {
      const res = await fetch("/api/screen/status", { cache: "no-store" });
      const st = await res.json();
      const host = window.location.hostname || "10.42.0.1";
      const vncTxt = st.wayvnc_active ? `WAYVNC LIVE (${host}:${st.wayvnc_port})` : `VNC PORT ${st.wayvnc_port}`;
      const capTxt = st.grim_available ? "GRIM LIVE" : "PREVIEW";
      if ($("ws-screen-meta")) {
        $("ws-screen-meta").textContent = `${capTxt} // ${vncTxt}`;
      }
    } catch (_) {}
    await fetchScreenFrame();
    stopScreenStream();
    wsScreenTimer = setInterval(() => {
      if (!wsScreenPaused && wsCurrentTab === "screen") {
        void fetchScreenFrame();
      }
    }, 1200);
  }

  async function fetchScreenFrame() {
    const res = await authFetch(`/api/screen/frame?t=${Date.now()}`);
    if (!res || !res.ok) {
      stopScreenStream();
      return;
    }
    const blob = await res.blob();
    const img = $("ws-screen-img");
    if (!img) return;
    const nextUrl = URL.createObjectURL(blob);
    img.src = nextUrl;
    if (wsScreenBlobUrl) URL.revokeObjectURL(wsScreenBlobUrl);
    wsScreenBlobUrl = nextUrl;
  }

  async function sendScreenInput(action, text) {
    const res = await postJson("/api/screen/input", { action, text });
    setStatus(res.message || res.error || "SENT", res.ok ? "ok" : "alert");
    if (res.ok) setTimeout(() => void fetchScreenFrame(), 250);
  }

  async function toggleService(id) {
    setStatus(`TOGGLING ${id}...`);
    try {
      const data = await postJson("/api/services/toggle", { id });
      setStatus(`${id} ${data.message || "UPDATED"}`, data.ok ? "ok" : "alert");
      if (!sseConnected) await refresh();
    } catch (_) {
      setStatus("ERROR: SERVICE FAIL", "alert");
    }
  }

  async function runScript(script) {
    setStatus(`RUNNING ${script.name}...`);
    try {
      const data = await postJson("/api/scripts/run", { id: script.id });
      setStatus(data.message || "DONE", data.ok ? "ok" : "alert");
    } catch (_) {
      setStatus("ERROR: SCRIPT FAIL", "alert");
    }
  }

  async function adjustAudio(patch) {
    try {
      await postJson("/api/audio", patch);
      if (!sseConnected) await refresh();
    } catch (_) {
      setStatus("ERROR: AUDIO", "alert");
    }
  }

  async function triggerMedia(action) {
    try {
      await postJson("/api/media", { action });
      if (!sseConnected) await refresh();
    } catch (_) {
      setStatus("ERROR: MEDIA", "alert");
    }
  }

  async function sendCommand(text) {
    const clean = text.trim();
    if (!clean) return;
    setStatus(`EXEC // ${clean.slice(0, 18)}`);
    try {
      const data = await postJson("/api/command", { text: clean });
      setStatus(data.message || "OK", data.ok ? "ok" : "alert");
      if (!sseConnected) await refresh();
    } catch (_) {
      setStatus("ERROR: COMMAND FAIL", "alert");
    }
  }

  /* Browser Mic Speech-to-Command (Hands-free remote control from phone/PC) */
  function startVoiceInput() {
    const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
    if (!SR) {
      setStatus("MIC UNSUPPORTED — TYPE CMD", "alert");
      $("command-input").focus();
      return;
    }
    const rec = new SR();
    rec.lang = "es-ES";
    rec.interimResults = false;
    rec.maxAlternatives = 1;
    const btn = $("mic-btn");
    btn.classList.add("is-listening");
    setStatus("LISTENING...", "alert");

    rec.onresult = (e) => {
      const transcript = e.results[0][0].transcript;
      $("command-input").value = transcript;
      sendCommand(transcript);
    };
    rec.onerror = () => setStatus("MIC ERROR", "alert");
    rec.onend = () => btn.classList.remove("is-listening");
    rec.start();
  }

  /* Render Full State */
  function render(state, { fromTelemetry = false } = {}) {
    if (!state || !state.time || !state.cpu || !state.memory) return;
    lastState = state;

    $("device-name").textContent = state.device?.name || "DCORE-PI3B+";
    $("runtime-mode").textContent = `[${state.runtime_mode}]`;
    applySyncedUi(state.ui, { fromTelemetry });

    // Clock & Hero
    $("hero-clock").textContent = state.time.hhmm;
    $("hero-seconds").textContent = state.time.seconds;
    $("hero-date").textContent = state.time.date;
    $("hero-ip").textContent = state.network.ip;
    $("hero-uptime").textContent = state.uptime;
    $("hero-link").textContent = state.network.link;

    // Thermal + CPU
    renderThermalGauge(state.cpu.temp_c);
    $("cpu-val").textContent = Math.round(state.cpu.percent);
    renderSparkline(state.cpu.history);

    // Memory & Storage
    $("ram-readout").textContent = `${state.memory.used_mb} / ${state.memory.total_mb} MB`;
    $("zram-readout").textContent = `${state.memory.zram_mb} MB`;
    renderSegmentedBar($("ram-bar"), state.memory.percent, 24, "auto");

    $("disk-readout").textContent = `${state.storage.used_gb} / ${state.storage.total_gb} GB`;
    renderSegmentedBar($("disk-bar"), state.storage.percent, 24, "auto");

    // Featured Apps
    const featWrap = $("featured-apps");
    if (featWrap.childElementCount === 0) {
      state.apps.filter((a) => a.featured).slice(0, 4).forEach((app) => {
        featWrap.appendChild(createAppCard(app));
      });
    }

    renderAllApps(state.apps);

    // Services (diffed — only rebuild DOM when a service state actually changes)
    const onCount = state.services.filter((s) => s.active).length;
    $("svc-count").textContent = `${onCount}/${state.services.length} ON`;
    $("services-view-status").textContent = `[${onCount} ACTIVE]`;

    const servicesSig = state.services
      .map((s) => `${s.id}:${s.active ? 1 : 0}:${s.detail}`)
      .join("|");
    if (servicesSig !== lastServicesSig) {
      lastServicesSig = servicesSig;
      const ovSvc = $("overview-services");
      ovSvc.innerHTML = "";
      state.services.slice(0, 4).forEach((s) => ovSvc.appendChild(createServiceRow(s)));

      const fullSvc = $("full-services-list");
      fullSvc.innerHTML = "";
      state.services.forEach((s) => fullSvc.appendChild(createServiceRow(s)));
    }

    // Scripts
    const scriptsWrap = $("scripts-list");
    if (scriptsWrap.childElementCount === 0) {
      state.custom_scripts.forEach((sc) => {
        const row = document.createElement("div");
        row.className = "script-row";
        row.innerHTML = `
          <div class="service-meta">
            <span class="mono-val">${sc.name}</span>
            <span class="mono-label muted">${sc.subtitle}</span>
          </div>
          <button type="button" class="pill-btn-secondary">RUN</button>
        `;
        row.querySelector("button").addEventListener("click", () => runScript(sc));
        scriptsWrap.appendChild(row);
      });
    }

    // Media & Audio
    $("media-source").textContent = state.media.source;
    $("media-state").textContent = state.media.state;
    $("media-title").textContent = state.media.title;
    $("media-artist").textContent = state.media.artist;
    $("media-play-btn").textContent = state.media.state === "PLAYING" ? "PAUSE" : "PLAY";
    renderSegmentedBar($("media-progress"), state.media.position_pct, 32, "neutral");

    const volEl = $("vol-val");
    volEl.textContent = state.audio.muted ? "MUTE" : `${state.audio.volume}%`;
    volEl.classList.toggle("val-hot", state.audio.muted);

    // System Specs (diffed)
    const specs = [
      ["DEVICE", state.device?.model || "RASPBERRY PI 3B+"],
      ["OPERATING SYSTEM", state.device?.os || "ALPINE LINUX AARCH64"],
      ["PROCESSOR", `BCM2837B0 // ${state.cpu.cores}X CORTEX-A53 @ ${state.cpu.freq_ghz} GHZ`],
      ["MEMORY", `${state.memory.total_mb} MB LPDDR2 + ZRAM`],
      ["GRAPHICS", "VIDEOCORE IV // VC4-KMS-V3D (WAYLAND)"],
      ["LIVE MIRROR", `SSE // ${state.ui?.synced_displays || syncedDisplays} DISPLAY(S) SYNCED`],
      ["TTS ENGINE", state.ui?.tts_engine || "PIPER / ESPEAK-NG"],
      ["NETWORK ADDRESS", `${state.network.ip} (${state.network.link})`],
    ];
    const specsSig = specs.map(([k, v]) => `${k}=${v}`).join("|");
    if (specsSig !== lastSpecsSig) {
      lastSpecsSig = specsSig;
      $("system-specs").innerHTML = specs
        .map(
          ([k, v]) =>
            `<div class="stat-row"><span class="mono-label muted">${k}</span><span class="mono-val">${v}</span></div>`
        )
        .join("");
    }

    if (state.wifi) renderWifi(state.wifi);
    if (state.ota) renderOTA(state.ota);
  }

  function renderWifi(wifi) {
    if (!wifi || !wifi.sta || !wifi.hotspot) return;
    const { sta, hotspot: hs } = wifi;

    const staBadge = $("wifi-sta-badge");
    if (staBadge) {
      staBadge.classList.remove("val-good", "val-warn", "val-hot");
      if (sta.connected) {
        staBadge.textContent = `[CONNECTED // ${sta.band || "WIFI"}]`;
        staBadge.classList.add("val-good");
      } else {
        staBadge.textContent = "[DISCONNECTED]";
      }
    }

    const staRows = [
      ["CLIENT SSID", sta.connected ? sta.ssid : wifi.saved_ssid ? `${wifi.saved_ssid} (SAVED)` : "NONE"],
      ["CLIENT IP", sta.ip || "---"],
      ["BAND / CHANNEL", sta.channel ? `${sta.band || "2.4GHz"} // CH ${sta.channel}` : "---"],
      ["SIGNAL", sta.connected && sta.signal_dbm ? `${sta.signal_dbm} DBM` : "---"],
    ];
    const staSig = staRows.map(([k, v]) => `${k}=${v}`).join("|");
    if (staSig !== lastWifiStaSig && $("wifi-sta-rows")) {
      lastWifiStaSig = staSig;
      $("wifi-sta-rows").innerHTML = staRows
        .map(
          ([k, v]) =>
            `<div class="stat-row"><span class="mono-label muted">${k}</span><span class="mono-val">${v}</span></div>`
        )
        .join("");
    }

    const apBadge = $("wifi-ap-badge");
    if (apBadge) {
      apBadge.classList.remove("val-good", "val-warn", "val-hot");
      apBadge.textContent = `[${hs.mode || (hs.active ? "ACTIVE" : "OFF")}]`;
      if (hs.active) apBadge.classList.add(hs.mode === "DUAL-RADIO" || hs.mode === "AP+STA" ? "val-good" : "val-warn");
    }

    const apRows = [
      ["HOTSPOT SSID", hs.ssid || "DotCore-OS"],
      ["AP INTERFACE", `${(hs.iface || "wlan0").toUpperCase()} (${hs.ip || "10.42.0.1"})`],
      ["RADIO / CHANNEL", hs.active ? `${hs.band || "2.4GHz"} // CH ${hs.channel || 6}` : "INACTIVE"],
      ["INTERNET SHARING", hs.nat ? "NAT ENABLED" : "LOCAL ONLY"],
      ["USB DUAL-BAND", hs.has_usb_wifi ? "WLAN1 DETECTED" : "INTERNAL SINGLE-RADIO"],
    ];
    const apSig = apRows.map(([k, v]) => `${k}=${v}`).join("|");
    if (apSig !== lastWifiApSig && $("wifi-ap-rows")) {
      lastWifiApSig = apSig;
      $("wifi-ap-rows").innerHTML = apRows
        .map(
          ([k, v]) =>
            `<div class="stat-row"><span class="mono-label muted">${k}</span><span class="mono-val">${v}</span></div>`
        )
        .join("");
    }

    const hsSsidInput = $("hs-ssid-input");
    if (hsSsidInput && document.activeElement !== hsSsidInput && hs.ssid && !hsSsidInput.value) {
      hsSsidInput.value = hs.ssid;
    }
    if (typeof hs.concurrent === "boolean") {
      hsConcurrent = hs.concurrent;
      const btn = $("hs-concurrent-btn");
      if (btn) {
        btn.classList.toggle("is-on", hsConcurrent);
        btn.setAttribute("aria-pressed", String(hsConcurrent));
      }
    }
    if (typeof hs.nat === "boolean") {
      hsNat = hs.nat;
      const btn = $("hs-nat-btn");
      if (btn) {
        btn.classList.toggle("is-on", hsNat);
        btn.setAttribute("aria-pressed", String(hsNat));
      }
    }
  }

  async function scanWifi() {
    const list = $("wifi-scan-list");
    if (!list) return;
    setStatus("SCANNING WI-FI...");
    list.innerHTML = '<div class="mono-label muted">SCANNING 2.4 / 5 GHZ SPECTRUM...</div>';
    try {
      const res = await fetch("/api/wifi/scan", { cache: "no-store" });
      const data = await res.json();
      const nets = data.networks || [];
      if (!nets.length) {
        list.innerHTML = '<div class="mono-label muted">NO NETWORKS FOUND</div>';
        setStatus(data.error || "NO NETWORKS FOUND", "alert");
        return;
      }
      list.innerHTML = "";
      nets.forEach((n) => {
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "wifi-net-row";
        btn.innerHTML = `
          <div class="service-meta">
            <span class="mono-val">${n.ssid}</span>
            <span class="mono-label muted">${n.band} // CH ${n.channel || "-"} // ${n.secured ? "WPA2" : "OPEN"}</span>
          </div>
          <span class="mono-label ${n.signal >= 65 ? "val-good" : n.signal >= 40 ? "val-warn" : "muted"}">${n.signal}%</span>
        `;
        btn.addEventListener("click", () => {
          $("wifi-ssid-input").value = n.ssid;
          $("wifi-pass-input").focus();
          setStatus(`SELECTED // ${n.ssid}`);
        });
        list.appendChild(btn);
      });
      setStatus(`FOUND ${nets.length} NETWORKS`, "ok");
    } catch (_) {
      list.innerHTML = '<div class="mono-label muted">SCAN FAILED</div>';
      setStatus("ERROR: WIFI SCAN FAIL", "alert");
    }
  }

  async function connectWifi(e) {
    e.preventDefault();
    const ssid = ($("wifi-ssid-input")?.value || "").trim();
    const password = $("wifi-pass-input")?.value || "";
    if (!ssid) {
      setStatus("ENTER WI-FI SSID", "alert");
      return;
    }
    setStatus(`CONNECTING ${ssid}...`);
    try {
      const res = await postJson("/api/wifi/connect", {
        ssid,
        password,
        keep_hotspot: hsConcurrent,
      });
      if (res.ok) $("wifi-pass-input").value = "";
      if (res.wifi) renderWifi(res.wifi);
      setStatus(res.message || res.error || "UPDATED", res.ok ? "ok" : "alert");
    } catch (_) {
      setStatus("ERROR: WIFI CONNECT FAIL", "alert");
    }
  }

  async function disconnectWifi() {
    setStatus("DISCONNECTING WI-FI...");
    try {
      const res = await postJson("/api/wifi/disconnect", {});
      if (res.wifi) renderWifi(res.wifi);
      setStatus(res.message || res.error || "DISCONNECTED", res.ok ? "ok" : "alert");
    } catch (_) {
      setStatus("ERROR: WIFI DISCONNECT FAIL", "alert");
    }
  }

  async function saveHotspotConfig(e) {
    e.preventDefault();
    setStatus("UPDATING HOTSPOT...");
    const payload = {
      ssid: ($("hs-ssid-input")?.value || "").trim() || "DotCore-OS",
      password: ($("hs-pass-input")?.value || "").trim(),
      concurrent: hsConcurrent,
      nat: hsNat,
      apply: true,
    };
    try {
      const res = await postJson("/api/wifi/hotspot", payload);
      if (res.ok && $("hs-pass-input")) $("hs-pass-input").value = "";
      if (res.wifi) renderWifi(res.wifi);
      setStatus(res.message || res.error || "HOTSPOT SAVED", res.ok ? "ok" : "alert");
    } catch (_) {
      setStatus("ERROR: HOTSPOT SAVE FAIL", "alert");
    }
  }

  function renderOTA(ota) {
    const repoInput = $("ota-repo");
    const branchInput = $("ota-branch");
    if (document.activeElement !== repoInput && ota.repo && !repoInput.value) {
      repoInput.value = ota.repo;
    }
    if (document.activeElement !== branchInput && ota.branch) {
      branchInput.value = ota.branch;
    }

    const badge = $("ota-badge");
    badge.classList.remove("val-good", "val-warn", "val-hot");
    if (ota.update_available) {
      badge.textContent = "[UPDATE READY]";
      badge.classList.add("val-warn");
    } else if (ota.repo) {
      badge.textContent = "[UP TO DATE]";
      badge.classList.add("val-good");
    } else {
      badge.textContent = "[UNCONFIGURED]";
    }

    $("ota-current-ver").textContent = `ACTIVE: ${ota.current || "---"}`;

    const meta = [
      ["CURRENT RELEASE", ota.current || "---"],
      ["REMOTE COMMIT", ota.remote ? `${ota.remote} (${ota.remote_message || "GITHUB"})` : "NOT CHECKED"],
      ["AUTH MODE", ota.has_token ? "PRIVATE PAT CONFIGURED" : "PUBLIC HTTPS"],
      ["WATCHDOG", "AUTO-ROLLBACK ARMED"],
    ];
    const metaSig = meta.map(([k, v]) => `${k}=${v}`).join("|");
    if (metaSig !== lastOtaMetaSig) {
      lastOtaMetaSig = metaSig;
      $("ota-meta-rows").innerHTML = meta
        .map(
          ([k, v]) =>
            `<div class="stat-row"><span class="mono-label muted">${k}</span><span class="mono-val">${v}</span></div>`
        )
        .join("");
    }

    const snaps = ota.snapshots || [];
    const snapsSig = snaps.map((s) => `${s.id}:${s.active ? 1 : 0}`).join("|");
    if (snapsSig !== lastOtaSnapsSig) {
      lastOtaSnapsSig = snapsSig;
      const snapWrap = $("ota-snapshots");
      snapWrap.innerHTML = "";
      snaps.forEach((snap) => {
        const row = document.createElement("div");
        row.className = "snapshot-row";
        row.innerHTML = `
          <div class="service-meta">
            <span class="mono-val">${snap.id}</span>
            <span class="mono-label ${snap.active ? "val-good" : "muted"}">${snap.active ? "ACTIVE SLOT" : "RECOVERY SNAPSHOT"}</span>
          </div>
          ${
            snap.active
              ? '<span class="mono-label val-good">[LIVE]</span>'
              : '<button type="button" class="ghost-link">RESTORE →</button>'
          }
        `;
        const btn = row.querySelector("button");
        if (btn) {
          btn.addEventListener("click", () => triggerRollback(snap.id));
        }
        snapWrap.appendChild(row);
      });
    }
  }

  async function saveOtaConfig(e) {
    e.preventDefault();
    setStatus("SAVING OTA CONFIG...");
    const payload = {
      repo: $("ota-repo").value,
      branch: $("ota-branch").value || "main",
      token: $("ota-token").value,
      auto_reboot: true,
    };
    try {
      const res = await postJson("/api/ota/config", payload);
      $("ota-token").value = "";
      setStatus(res.ok ? "OTA CONFIG SAVED" : `ERROR: ${res.error}`, res.ok ? "ok" : "alert");
      await refresh();
    } catch (_) {
      setStatus("ERROR: OTA SAVE FAIL", "alert");
    }
  }

  async function checkOta() {
    setStatus("CHECKING GITHUB...");
    try {
      const res = await postJson("/api/ota/check", {});
      setStatus(
        res.ok ? (res.update_available ? "UPDATE AVAILABLE" : "UP TO DATE") : `ERROR: ${res.error}`,
        res.ok ? "ok" : "alert"
      );
      await refresh();
    } catch (_) {
      setStatus("ERROR: GITHUB CHECK FAIL", "alert");
    }
  }

  async function runOtaUpdate() {
    setStatus("UPDATING + FAST REBOOT...");
    try {
      const res = await postJson("/api/ota/update", {});
      setStatus(
        res.ok ? `UPDATED // ${res.updated_to}` : `ERROR: ${res.error}`,
        res.ok ? "ok" : "alert"
      );
      await refresh();
    } catch (_) {
      setStatus("ERROR: OTA UPDATE FAIL", "alert");
    }
  }

  async function triggerRollback(targetId = null) {
    setStatus("EXECUTING ROLLBACK...");
    try {
      const res = await postJson("/api/ota/rollback", targetId ? { id: targetId } : {});
      setStatus(
        res.ok ? `RECOVERED // ${res.rolled_back_to}` : `ERROR: ${res.error}`,
        res.ok ? "ok" : "alert"
      );
      await refresh();
    } catch (_) {
      setStatus("ERROR: ROLLBACK FAIL", "alert");
    }
  }

  function renderAllApps(apps) {
    const filtered = apps.filter((a) => {
      if (currentAppCategory === "ALL") return true;
      if (currentAppCategory === "SERVER") return a.category === "SERVER" || a.category === "DOMOTICS";
      return a.category === currentAppCategory;
    });
    const sig = `${currentAppCategory}::${filtered.map((a) => a.id).join(",")}`;
    if (sig === lastAppsSig) return;
    lastAppsSig = sig;
    const grid = $("all-apps-grid");
    grid.innerHTML = "";
    filtered.forEach((app) => grid.appendChild(createAppCard(app)));
  }

  async function refresh() {
    try {
      const res = await fetch("/api/state", { cache: "no-store" });
      if (!res.ok) throw new Error("HTTP error");
      const data = await res.json();
      render(data, { fromTelemetry: Boolean(lastState) });
    } catch (_) {
      setStatus("LINK LOST // RETRYING", "alert");
    }
  }

  /* Power Modal */
  function openPowerModal(action) {
    pendingPowerAction = action;
    $("modal-title").textContent = `CONFIRM ${action.toUpperCase()}`;
    $("modal-desc").textContent =
      action === "reboot"
        ? "REBOOT RASPBERRY PI 3B+ NOW? ALL PERSISTENT EXT4 DATA WILL BE SYNCED SAFELY."
        : "POWER OFF RASPBERRY PI 3B+ SAFELY NOW?";
    $("power-modal").hidden = false;
  }

  function closePowerModal() {
    pendingPowerAction = null;
    $("power-modal").hidden = true;
  }

  /* Event Bindings */
  function init() {
    const savedTheme = (() => {
      try {
        return localStorage.getItem("dotcore-theme");
      } catch (_) {
        return null;
      }
    })();
    applyThemeLocal(savedTheme || "dark");

    $("theme-toggle").addEventListener("click", toggleTheme);
    updateLockPill();

    $("auth-lock-btn").addEventListener("click", async () => {
      if (authToken) {
        await fetch("/api/auth/lock", { method: "POST" });
        authToken = "";
        updateLockPill();
        setStatus("SYSTEM LOCKED");
      } else {
        await requestPasswordUnlock();
      }
    });

    $("auth-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const pw = $("auth-password-input").value;
      try {
        const res = await fetch("/api/auth/unlock", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ password: pw }),
        });
        const data = await res.json();
        if (data.ok && data.token) {
          authToken = data.token;
          updateLockPill();
          setStatus("ACCESS UNLOCKED", "ok");
          closeAuthModal(data.token);
        } else {
          $("auth-error-msg").hidden = false;
          setStatus("INVALID PASSWORD", "alert");
        }
      } catch (_) {
        $("auth-error-msg").hidden = false;
      }
    });

    $("auth-modal-close").addEventListener("click", () => closeAuthModal(""));
    $("auth-modal-cancel").addEventListener("click", () => closeAuthModal(""));

    $("sync-toggle").addEventListener("click", () => {
      mirrorSync = !mirrorSync;
      updateSyncBadge();
      pushUiPatch({ mirror_sync: mirrorSync });
      setStatus(mirrorSync ? "MIRROR SYNC ON" : "MIRROR SYNC OFF");
    });

    $("tts-toggle").addEventListener("click", () => {
      ttsEnabled = !ttsEnabled;
      $("tts-toggle").classList.toggle("is-on", ttsEnabled);
      $("tts-label").textContent = ttsEnabled ? "TTS ON" : "TTS OFF";
      pushUiPatch({ tts_enabled: ttsEnabled });
      setStatus(ttsEnabled ? "TTS ENABLED" : "TTS MUTED");
    });

    $("tts-status-btn").addEventListener("click", () => sendCommand("estado"));
    $("mic-btn").addEventListener("click", startVoiceInput);

    $("command-form").addEventListener("submit", (e) => {
      e.preventDefault();
      const input = $("command-input");
      sendCommand(input.value);
      input.value = "";
    });

    document.querySelectorAll(".nav-item").forEach((btn) => {
      btn.addEventListener("click", () => setView(btn.dataset.view));
    });

    document.querySelectorAll("[data-jump]").forEach((btn) => {
      btn.addEventListener("click", () => setView(btn.dataset.jump));
    });

    document.querySelectorAll("#app-filter .seg-opt").forEach((btn) => {
      btn.addEventListener("click", () => setCategory(btn.dataset.cat));
    });

    document.querySelectorAll("#app-target-filter .seg-opt").forEach((btn) => {
      btn.classList.toggle("is-active", btn.dataset.target === appLaunchTarget);
      btn.addEventListener("click", () => {
        appLaunchTarget = btn.dataset.target;
        document.querySelectorAll("#app-target-filter .seg-opt").forEach((b) => {
          b.classList.toggle("is-active", b.dataset.target === appLaunchTarget);
        });
        setStatus(`APP TARGET // ${appLaunchTarget.toUpperCase()}`);
      });
    });

    const onEarly = (id, ev, fn) => {
      const el = $(id);
      if (el) el.addEventListener(ev, fn);
    };
    onEarly("open-live-screen-btn", "click", () => openWorkspace("screen"));
    onEarly("ws-close-btn", "click", closeWorkspace);
    document.querySelectorAll("#ws-tabs .seg-opt").forEach((btn) => {
      btn.addEventListener("click", () => setWorkspaceTab(btn.dataset.ws));
    });
    onEarly("ws-term-form", "submit", (e) => {
      e.preventDefault();
      const inp = $("ws-term-input");
      if (!inp) return;
      void runTerminalCommand(inp.value);
      inp.value = "";
    });
    onEarly("ws-term-input", "keydown", (e) => {
      if (e.key === "ArrowUp" && wsTermHistory.length) {
        e.preventDefault();
        wsTermHistIdx = Math.min(wsTermHistory.length - 1, wsTermHistIdx + 1);
        e.target.value = wsTermHistory[wsTermHistIdx];
      } else if (e.key === "ArrowDown") {
        e.preventDefault();
        wsTermHistIdx = Math.max(-1, wsTermHistIdx - 1);
        e.target.value = wsTermHistIdx >= 0 ? wsTermHistory[wsTermHistIdx] : "";
      }
    });
    onEarly("ws-term-clear", "click", () => {
      if ($("ws-term-output")) $("ws-term-output").textContent = "";
    });
    document.querySelectorAll("[data-term-cmd]").forEach((btn) => {
      btn.addEventListener("click", () => void runTerminalCommand(btn.dataset.termCmd));
    });
    onEarly("ws-files-up", "click", () => void loadFiles(wsFilesParent));
    onEarly("ws-files-refresh", "click", () => void loadFiles(wsFilesPath));
    onEarly("ws-files-mkdir", "click", async () => {
      const name = window.prompt("NEW FOLDER NAME:");
      if (!name) return;
      const r = await postJson("/api/files/mkdir", { path: wsFilesPath, name });
      setStatus(r.message || r.error || "DONE", r.ok ? "ok" : "alert");
      if (r.ok) void loadFiles(wsFilesPath);
    });
    onEarly("ws-files-upload-btn", "click", () => $("ws-files-upload-input")?.click());
    onEarly("ws-files-upload-input", "change", (e) => {
      const f = e.target.files?.[0];
      if (f) void uploadSelectedFile(f);
      e.target.value = "";
    });
    onEarly("ws-screen-toggle", "click", () => {
      wsScreenPaused = !wsScreenPaused;
      const tgl = $("ws-screen-toggle");
      if (tgl) tgl.textContent = wsScreenPaused ? "RESUME" : "PAUSE";
    });
    onEarly("ws-screen-refresh", "click", () => void fetchScreenFrame());
    document.querySelectorAll("[data-ws-key]").forEach((btn) => {
      btn.addEventListener("click", () => void sendScreenInput("key", btn.dataset.wsKey));
    });
    onEarly("ws-screen-type-form", "submit", (e) => {
      e.preventDefault();
      const inp = $("ws-screen-type-input");
      if (!inp || !inp.value) return;
      void sendScreenInput("type", inp.value);
      inp.value = "";
    });

    document.querySelectorAll("[data-media]").forEach((btn) => {
      btn.addEventListener("click", () => triggerMedia(btn.dataset.media));
    });

    $("vol-down").addEventListener("click", () => {
      const cur = lastState?.audio?.volume ?? 50;
      adjustAudio({ volume: Math.max(0, cur - 5), muted: false });
    });

    $("vol-up").addEventListener("click", () => {
      const cur = lastState?.audio?.volume ?? 50;
      adjustAudio({ volume: Math.min(100, cur + 5), muted: false });
    });

    $("vol-mute").addEventListener("click", () => {
      const muted = !(lastState?.audio?.muted ?? false);
      adjustAudio({ muted });
    });

    const on = (id, ev, fn) => {
      const el = $(id);
      if (el) el.addEventListener(ev, fn);
    };

    on("btn-reboot", "click", () => openPowerModal("reboot"));
    on("btn-poweroff", "click", () => openPowerModal("poweroff"));
    on("wifi-scan-btn", "click", scanWifi);
    on("wifi-connect-form", "submit", connectWifi);
    on("wifi-disconnect-btn", "click", disconnectWifi);
    on("hotspot-config-form", "submit", saveHotspotConfig);
    on("hs-concurrent-btn", "click", () => {
      hsConcurrent = !hsConcurrent;
      const btn = $("hs-concurrent-btn");
      if (btn) {
        btn.classList.toggle("is-on", hsConcurrent);
        btn.setAttribute("aria-pressed", String(hsConcurrent));
      }
    });
    on("hs-nat-btn", "click", () => {
      hsNat = !hsNat;
      const btn = $("hs-nat-btn");
      if (btn) {
        btn.classList.toggle("is-on", hsNat);
        btn.setAttribute("aria-pressed", String(hsNat));
      }
    });
    on("ota-config-form", "submit", saveOtaConfig);
    on("ota-check-btn", "click", checkOta);
    on("ota-update-btn", "click", runOtaUpdate);
    on("ota-rollback-btn", "click", () => triggerRollback(null));
    on("modal-close", "click", closePowerModal);
    on("modal-cancel", "click", closePowerModal);
    on("modal-confirm", "click", async () => {
      const act = pendingPowerAction;
      closePowerModal();
      if (!act) return;
      const res = await postJson("/api/power", { action: act });
      setStatus(res.message || act, "alert");
    });

    window.addEventListener("keydown", (e) => {
      if (e.target.tagName === "INPUT" || e.target.tagName === "TEXTAREA") return;
      if (e.key === "1") setView("overview");
      if (e.key === "2") setView("apps");
      if (e.key === "3") setView("services");
      if (e.key === "4") setView("system");
      if (e.key.toLowerCase() === "t") toggleTheme();
      if (e.key === "Escape") {
        closePowerModal();
        closeWorkspace();
      }
    });

    connectSSE();
    // Single bootstrap fallback only if SSE hasn't delivered initial `state` within 1.5s
    setTimeout(() => {
      if (!lastState) refresh();
    }, 1500);
  }

  document.addEventListener("DOMContentLoaded", init);
})();
