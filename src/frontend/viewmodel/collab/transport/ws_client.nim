## Cross-surface WebSocket collaboration client & native status-bar indicator
## for CodeTracer Desktop (Electron), Web (Chromium), and VS Code.
##
## Speaks the `ct host` room hub protocol (`ws://.../collab/ws/<roomId>`):
##   - Bidirectional sync of SHARED state:
##       * execution position (`tick` / `rrTicks`, `file`, `line`, `frameId`)
##       * breakpoints & tracepoints
##       * watch expressions
##       * calltrace selection / expansion
##   - Strict isolation of LOCAL state:
##       * viewport scroll, open non-active files, GoldenLayout panel sizes,
##         theme, and local Variable tree expansion are NEVER broadcast.
##   - Follow / Unfollow toggle with 1-click snap-back to shared execution step.

when defined(js):
  import std/jsffi

  proc installWebCollabClient*(handlers: JsObject): JsObject =
    ## Install the client (once per page) and answer its API object.
    ##
    ## The client is part of the bundle: it is emitted as ordinary code, not
    ## compiled from a string at run time, so a page whose Content Security
    ## Policy refuses `eval` and `new Function` still runs it.
    {.emit: [result, """ = (function (handlers) {
    if (typeof window === "undefined") return null;
    if (window.__ctCollab && window.__ctCollab.__installed) {
      window.__ctCollab.setHandlers(handlers);
      return window.__ctCollab;
    }

    const SURFACE_LABELS = {
      desktop: "Desktop",
      web: "Web",
      vscode: "VS Code",
      tui: "TUI",
      nvim: "Neovim",
      emacs: "Emacs"
    };

    function detectSurface() {
      try {
        if (window.CODETRACER_COLLAB_SURFACE) return String(window.CODETRACER_COLLAB_SURFACE).toLowerCase();
        if (window.location && window.location.search) {
          const qp = new URLSearchParams(window.location.search);
          if (qp.get("collabSurface")) return String(qp.get("collabSurface")).toLowerCase();
        }
        if (typeof acquireVsCodeApi === "function" || (window.location && window.location.protocol === "vscode-webview:")) {
          return "vscode";
        }
        const isElectron =
          (typeof navigator !== "undefined" && /Electron/i.test(navigator.userAgent || "")) ||
          (typeof process !== "undefined" && process && process.versions && !!process.versions.electron) ||
          (window.location && window.location.protocol === "file:");
        return isElectron ? "desktop" : "web";
      } catch (_err) {
        return "web";
      }
    }

    function randomId(prefix) {
      const chars = "abcdefghijklmnopqrstuvwxyz0123456789";
      let out = prefix + "-";
      for (let i = 0; i < 6; i++) {
        out += chars[Math.floor(Math.random() * chars.length)];
      }
      return out;
    }

    function surfaceLabel(s) {
      const k = String(s || "web").toLowerCase();
      return SURFACE_LABELS[k] || k;
    }

    function normalizeRoomTarget(rawInput) {
      const raw = String(rawInput || "").trim();
      if (!raw) return null;

      // Full ws:// or wss:// URL
      if (raw.startsWith("ws://") || raw.startsWith("wss://")) {
        try {
          const u = new URL(raw);
          const prefix = "/collab/ws/";
          const roomId = u.pathname.startsWith(prefix) ? decodeURIComponent(u.pathname.slice(prefix.length)) : "default";
          const httpProto = u.protocol === "wss:" ? "https:" : "http:";
          const joinUrl = httpProto + "//" + u.host + "/collab/join/" + encodeURIComponent(roomId) + u.search;
          return { wsUrl: raw, joinUrl, roomId, httpOrigin: httpProto + "//" + u.host, search: u.search };
        } catch (_err) {
          return null;
        }
      }

      // Full http:// or https:// URL (either /collab/join/<room> or base host URL)
      if (raw.startsWith("http://") || raw.startsWith("https://")) {
        try {
          const u = new URL(raw);
          const wsProto = u.protocol === "https:" ? "wss:" : "ws:";
          const joinPrefix = "/collab/join/";
          let roomId = "live";
          if (u.pathname.startsWith(joinPrefix)) {
            roomId = decodeURIComponent(u.pathname.slice(joinPrefix.length).split("/")[0] || "live");
          } else if (u.searchParams.get("room")) {
            roomId = u.searchParams.get("room");
          }
          const wsUrl = wsProto + "//" + u.host + "/collab/ws/" + encodeURIComponent(roomId) + u.search;
          const joinUrl = u.origin + "/collab/join/" + encodeURIComponent(roomId) + u.search;
          return { wsUrl, joinUrl, roomId, httpOrigin: u.origin, search: u.search };
        } catch (_err) {
          return null;
        }
      }

      // Bare room ID -> connect to current page's ct host
      if (window.location && (window.location.protocol === "http:" || window.location.protocol === "https:")) {
        const wsProto = window.location.protocol === "https:" ? "wss:" : "ws:";
        const search = window.location.search || "";
        const wsUrl = wsProto + "//" + window.location.host + "/collab/ws/" + encodeURIComponent(raw) + search;
        const joinUrl = window.location.origin + "/collab/join/" + encodeURIComponent(raw) + search;
        return { wsUrl, joinUrl, roomId: raw, httpOrigin: window.location.origin, search };
      }

      return null;
    }

    const state = {
      __installed: true,
      handlers: handlers || {},
      surface: detectSurface(),
      clientId: randomId(detectSurface()),
      displayName: surfaceLabel(detectSurface()),
      ws: null,
      connected: false,
      connecting: false,
      roomId: "",
      wsUrl: "",
      joinUrl: "",
      tracePath: "",
      following: true,
      revision: 0,
      seq: 0,
      participants: [],
      latestSharedPosition: null,
      sharedBreakpoints: [],
      sharedTracepoints: [],
      sharedWatches: [],
      seenOpIds: new Set(),
      applyingRemote: false,
      lastRemoteSeekTick: -1,
      lastRemoteSeekAt: 0,
      pendingSnapshot: null,
      popoverOpen: false,
      errorMsg: "",
      copiedLabel: "",
      reconnectTimer: null,
      manualDisconnect: false
    };

    function markSeenOp(opId) {
      if (!opId) return true;
      if (state.seenOpIds.has(opId)) return false;
      state.seenOpIds.add(opId);
      if (state.seenOpIds.size > 1500) {
        const first = state.seenOpIds.values().next().value;
        state.seenOpIds.delete(first);
      }
      return true;
    }

    function withRemoteGuard(fn) {
      state.applyingRemote = true;
      try {
        return fn();
      } finally {
        setTimeout(() => {
          state.applyingRemote = false;
        }, 260);
      }
    }

    function isSessionReady() {
      try {
        return !!(state.handlers && typeof state.handlers.isReady === "function" && state.handlers.isReady());
      } catch (_err) {
        return false;
      }
    }

    function sendRaw(obj) {
      if (!state.ws || state.ws.readyState !== 1) return false;
      try {
        state.ws.send(JSON.stringify(obj));
        return true;
      } catch (_err) {
        return false;
      }
    }

    let reconcileTimer = null;
    function schedulePositionReconcile() {
      if (reconcileTimer) clearTimeout(reconcileTimer);
      reconcileTimer = setTimeout(() => {
        reconcileTimer = null;
        if (!state.connected || !state.following || !state.latestSharedPosition) return;
        const target = state.latestSharedPosition;
        const wantTick = Number(target.rrTicks !== undefined ? target.rrTicks : (target.tick || 0));
        if (wantTick <= 0) return;
        const cur = (state.handlers && typeof state.handlers.getCurrentPosition === "function")
          ? state.handlers.getCurrentPosition()
          : null;
        const curTick = cur ? Number(cur.rrTicks !== undefined ? cur.rrTicks : (cur.tick || 0)) : -1;
        if (curTick !== wantTick) {
          state.lastRemoteSeekTick = wantTick;
          state.lastRemoteSeekAt = Date.now();
          withRemoteGuard(() => {
            if (state.handlers && typeof state.handlers.applyPosition === "function") {
              state.handlers.applyPosition(target);
            }
          });
        }
      }, 320);
    }

    function applyRemotePosition(pos) {
      if (!pos || typeof pos !== "object") return;
      state.latestSharedPosition = pos;
      if (!state.following) {
        renderUI();
        return;
      }
      const tick = Number(pos.rrTicks !== undefined ? pos.rrTicks : (pos.tick || 0));
      state.lastRemoteSeekTick = tick;
      state.lastRemoteSeekAt = Date.now();
      withRemoteGuard(() => {
        if (state.handlers && typeof state.handlers.applyPosition === "function") {
          state.handlers.applyPosition(pos);
        }
      });
      schedulePositionReconcile();
      renderUI();
    }

    function applyRemoteOp(msg) {
      if (!msg || typeof msg !== "object") return;
      if (msg.actorId && msg.actorId === state.clientId) return;
      if (msg.opId && !markSeenOp(msg.opId)) return;
      if (typeof msg.revision === "number") state.revision = msg.revision;

      const kind = String(msg.kind || "");
      const p = msg.payload || {};

      if (kind === "position") {
        applyRemotePosition(p);
        return;
      }

      if (kind === "breakpoint_set") {
        withRemoteGuard(() => {
          if (state.handlers && typeof state.handlers.applyBreakpoint === "function") {
            state.handlers.applyBreakpoint(String(p.file || ""), Number(p.line || 0), true, String(p.condition || ""));
          }
        });
        renderUI();
        return;
      }

      if (kind === "breakpoint_remove") {
        withRemoteGuard(() => {
          if (state.handlers && typeof state.handlers.applyBreakpoint === "function") {
            state.handlers.applyBreakpoint(String(p.file || ""), Number(p.line || 0), false, "");
          }
        });
        renderUI();
        return;
      }

      if (kind === "tracepoint_set" || kind === "tracepoint_remove") {
        const present = kind === "tracepoint_set";
        withRemoteGuard(() => {
          if (state.handlers && typeof state.handlers.applyTracepoint === "function") {
            state.handlers.applyTracepoint(String(p.file || ""), Number(p.line || 0), present);
          }
        });
        renderUI();
        return;
      }

      if (kind === "watch_add" || kind === "watch_remove") {
        const present = kind === "watch_add";
        withRemoteGuard(() => {
          if (state.handlers && typeof state.handlers.applyWatch === "function") {
            state.handlers.applyWatch(String(p.expression || ""), present);
          }
        });
        renderUI();
        return;
      }

      if (kind === "calltrace_select") {
        if (state.following) {
          withRemoteGuard(() => {
            if (state.handlers && typeof state.handlers.applyCalltrace === "function") {
              state.handlers.applyCalltrace(p);
            }
          });
        }
        return;
      }
    }

    function applySnapshotNow(snap) {
      if (!snap || typeof snap !== "object") return;
      state.revision = Number(snap.revision || 0);
      if (Array.isArray(snap.participants)) {
        state.participants = snap.participants;
      }
      if (snap.tracePath) state.tracePath = String(snap.tracePath);
      const st = snap.state || {};
      if (!isSessionReady()) {
        state.pendingSnapshot = snap;
        renderUI();
        return;
      }
      state.pendingSnapshot = null;

      withRemoteGuard(() => {
        if (Array.isArray(st.breakpoints) && state.handlers.applyBreakpoint) {
          for (const bp of st.breakpoints) {
            state.handlers.applyBreakpoint(String(bp.file || ""), Number(bp.line || 0), bp.enabled !== false, String(bp.condition || ""));
          }
        }
        if (Array.isArray(st.tracepoints) && state.handlers.applyTracepoint) {
          for (const tp of st.tracepoints) {
            state.handlers.applyTracepoint(String(tp.file || ""), Number(tp.line || 0), true);
          }
        }
        if (Array.isArray(st.watches) && state.handlers.applyWatch) {
          for (const expr of st.watches) {
            state.handlers.applyWatch(String(expr || ""), true);
          }
        }
      });

      if (st.position) {
        applyRemotePosition(st.position);
      } else if (state.handlers && typeof state.handlers.getCurrentPosition === "function") {
        // First peer in a fresh room publishes initial position so late joiners snap cleanly.
        const cur = state.handlers.getCurrentPosition();
        if (cur && (Number(cur.line || 0) > 0 || Number(cur.rrTicks || 0) > 0)) {
          emitOp("position", cur);
        }
      }
      renderUI();
    }

    function emitOp(kind, payload) {
      if (!state.connected) return false;
      if (state.applyingRemote) return false;
      if (kind === "position") {
        const tick = Number(payload && (payload.rrTicks !== undefined ? payload.rrTicks : payload.tick));
        if (tick === state.lastRemoteSeekTick && (Date.now() - state.lastRemoteSeekAt) < 1500) {
          return false;
        }
        state.latestSharedPosition = payload;
        if (!state.following) {
          // Explicit local step re-engages shared driving/following.
          state.following = true;
          sendRaw({ type: "awareness", clientId: state.clientId, surface: state.surface, following: true });
        }
      }
      state.seq += 1;
      const opId = state.clientId + ":" + state.seq;
      markSeenOp(opId);
      return sendRaw({
        type: "op",
        opId,
        actorId: state.clientId,
        surface: state.surface,
        seq: state.seq,
        kind,
        payload: payload || {}
      });
    }

    // The desktop window (a `file:` page) connects to no other machine: its
    // Content Security Policy refuses it. Say so instead of trying, and open
    // the popover, since a session named at start has nobody looking at it.
    function refusedInThisWindow() {
      if (!window.location || window.location.protocol !== "file:") return false;
      state.connecting = false;
      state.errorMsg = "Live sessions are not available in the desktop app in this version. " +
        "Open the session's link in a browser instead.";
      state.popoverOpen = true;
      renderUI();
      return true;
    }

    function connect(targetInput, opts) {
      if (refusedInThisWindow()) return false;
      const options = opts || {};
      const resolved = normalizeRoomTarget(targetInput);
      if (!resolved) {
        state.errorMsg = "Enter a valid room URL (http://.../collab/join/... or ws://.../collab/ws/...)";
        renderUI();
        return false;
      }
      if (options.surface) {
        state.surface = String(options.surface).toLowerCase();
        state.clientId = randomId(state.surface);
      }
      if (options.displayName) {
        state.displayName = String(options.displayName);
      } else {
        state.displayName = surfaceLabel(state.surface);
      }

      disconnect(true);
      state.manualDisconnect = false;
      state.errorMsg = "";
      state.connecting = true;
      state.roomId = resolved.roomId;
      state.wsUrl = resolved.wsUrl;
      state.joinUrl = resolved.joinUrl;
      renderUI();

      let ws;
      try {
        ws = new WebSocket(resolved.wsUrl);
      } catch (err) {
        state.connecting = false;
        state.errorMsg = "WebSocket error: " + String(err && err.message || err);
        renderUI();
        return false;
      }

      state.ws = ws;
      ws.addEventListener("open", () => {
        if (state.ws !== ws) return;
        state.connecting = false;
        state.connected = true;
        state.errorMsg = "";
        const tracePath = (state.handlers && typeof state.handlers.getTracePath === "function")
          ? String(state.handlers.getTracePath() || "")
          : "";
        sendRaw({
          type: "hello",
          clientId: state.clientId,
          displayName: state.displayName,
          surface: state.surface,
          tracePath,
          following: state.following
        });
        renderUI();
      });

      ws.addEventListener("message", (ev) => {
        if (state.ws !== ws) return;
        let msg;
        try {
          msg = JSON.parse(String(ev.data || ""));
        } catch (_err) {
          return;
        }
        if (!msg || typeof msg !== "object") return;
        if (msg.type === "snapshot") {
          applySnapshotNow(msg);
        } else if (msg.type === "presence") {
          if (Array.isArray(msg.participants)) {
            state.participants = msg.participants;
            renderUI();
          }
        } else if (msg.type === "op") {
          applyRemoteOp(msg);
        }
      });

      ws.addEventListener("close", () => {
        if (state.ws !== ws) return;
        state.connected = false;
        state.connecting = false;
        state.ws = null;
        renderUI();
        if (!state.manualDisconnect && state.wsUrl) {
          clearTimeout(state.reconnectTimer);
          state.reconnectTimer = setTimeout(() => {
            if (!state.manualDisconnect && !state.connected && state.wsUrl) {
              connect(state.wsUrl, { displayName: state.displayName, surface: state.surface });
            }
          }, 1500);
        }
      });

      ws.addEventListener("error", () => {
        if (state.ws !== ws) return;
        state.errorMsg = "Could not connect to collaboration room hub";
        renderUI();
      });

      return true;
    }

    function disconnect(silent) {
      state.manualDisconnect = true;
      clearTimeout(state.reconnectTimer);
      if (state.ws) {
        try { state.ws.close(); } catch (_err) {}
        state.ws = null;
      }
      state.connected = false;
      state.connecting = false;
      if (!silent) {
        state.roomId = "";
        state.wsUrl = "";
        state.joinUrl = "";
        state.participants = [];
        state.latestSharedPosition = null;
        state.errorMsg = "";
      }
      renderUI();
    }

    async function startRoom(opts) {
      if (refusedInThisWindow()) return null;
      const options = opts || {};
      state.errorMsg = "";
      const hubBase = options.hubUrl ||
        ((window.location && (window.location.protocol === "http:" || window.location.protocol === "https:"))
          ? window.location.origin
          : (window.CODETRACER_COLLAB_HUB_URL || ""));
      if (!hubBase) {
        state.errorMsg = "Start `ct host` or paste a room URL below to connect.";
        renderUI();
        return null;
      }
      const search = options.search !== undefined
        ? options.search
        : (window.location ? (window.location.search || "") : "");
      const tracePath = (state.handlers && typeof state.handlers.getTracePath === "function")
        ? String(state.handlers.getTracePath() || "")
        : "";
      try {
        const resp = await fetch(hubBase + "/api/v1/collab/rooms" + search, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            roomId: options.roomId || "",
            tracePath,
            displayName: options.displayName || state.displayName,
            surface: state.surface
          })
        });
        if (!resp.ok) {
          state.errorMsg = "Room hub returned HTTP " + resp.status;
          renderUI();
          return null;
        }
        const room = await resp.json();
        connect(room.wsUrl, options);
        return room;
      } catch (err) {
        state.errorMsg = "Could not reach room hub: " + String(err && err.message || err);
        renderUI();
        return null;
      }
    }

    function setFollow(nextFollow) {
      const want = Boolean(nextFollow);
      if (state.following === want) return;
      state.following = want;
      sendRaw({
        type: "awareness",
        clientId: state.clientId,
        surface: state.surface,
        following: state.following
      });
      if (state.following && state.latestSharedPosition) {
        applyRemotePosition(state.latestSharedPosition);
      }
      renderUI();
    }

    function onSessionReady() {
      if (state.pendingSnapshot) {
        applySnapshotNow(state.pendingSnapshot);
      } else if (state.connected && !state.latestSharedPosition &&
                 state.handlers && typeof state.handlers.getCurrentPosition === "function") {
        const cur = state.handlers.getCurrentPosition();
        if (cur && (Number(cur.line || 0) > 0 || Number(cur.rrTicks || 0) > 0)) {
          emitOp("position", cur);
        }
      }
    }

    // -----------------------------------------------------------------------
    // Native Status-Bar Indicator & Menu Popup (100% styled by status_bar.styl)
    // -----------------------------------------------------------------------
    const ICON_PEERS_SVG =
      '<svg class="ct-collab-status-icon" width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">' +
        '<circle cx="6" cy="5.5" r="2.25" stroke="currentColor" stroke-width="1.3"/>' +
        '<path d="M2 13c0-2.1 1.75-3.5 4-3.5s4 1.4 4 3.5" stroke="currentColor" stroke-width="1.3" stroke-linecap="round"/>' +
        '<circle cx="11.25" cy="6" r="1.75" stroke="currentColor" stroke-width="1.25"/>' +
        '<path d="M10.75 9.7c1.65.15 3.25 1.25 3.25 3.3" stroke="currentColor" stroke-width="1.25" stroke-linecap="round"/>' +
      '</svg>';

    const ICON_COPY_SVG =
      '<svg class="ct-collab-btn-icon" width="12" height="12" viewBox="0 0 16 16" fill="none" aria-hidden="true">' +
        '<rect x="5.5" y="5.5" width="8" height="8" rx="1.2" stroke="currentColor" stroke-width="1.3"/>' +
        '<path d="M10.5 5.5V3.7c0-.66-.54-1.2-1.2-1.2H3.7c-.66 0-1.2.54-1.2 1.2v5.6c0 .66.54 1.2 1.2 1.2h1.8" stroke="currentColor" stroke-width="1.3"/>' +
      '</svg>';

    const ICON_START_SVG =
      '<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">' +
        '<circle cx="8" cy="8" r="2" fill="currentColor"/>' +
        '<path d="M4.8 11.2a4.5 4.5 0 0 1 0-6.4M11.2 4.8a4.5 4.5 0 0 1 0 6.4" stroke="currentColor" stroke-width="1.3" stroke-linecap="round"/>' +
      '</svg>';

    const ICON_LEAVE_SVG =
      '<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">' +
        '<path d="M6.5 2.5H3.7c-.66 0-1.2.54-1.2 1.2v8.6c0 .66.54 1.2 1.2 1.2h2.8" stroke="currentColor" stroke-width="1.3" stroke-linecap="round"/>' +
        '<path d="M10.5 5.25L13.5 8l-3 2.75M13.25 8H6.5" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round"/>' +
      '</svg>';

    function escapeHtml(s) {
      return String(s || "")
        .replace(/&/g, "&amp;")
        .replace(/</g, "&lt;")
        .replace(/>/g, "&gt;")
        .replace(/"/g, "&quot;");
    }

    function shortFile(f) {
      if (!f) return "";
      const parts = String(f).replace(/\\/g, "/").split("/");
      return parts[parts.length - 1] || f;
    }

    let statusObserver = null;
    let dismissListenersInstalled = false;

    function installDismissListeners() {
      if (dismissListenersInstalled || typeof document === "undefined") return;
      dismissListenersInstalled = true;
      document.addEventListener("mousedown", (ev) => {
        if (!state.popoverOpen) return;
        const host = document.getElementById("ct-collab-status-host");
        if (host && host.contains(ev.target)) return;
        state.popoverOpen = false;
        renderUI();
      });
      document.addEventListener("keydown", (ev) => {
        if (!state.popoverOpen) return;
        if (ev.key === "Escape") {
          state.popoverOpen = false;
          renderUI();
          const btn = document.getElementById("ct-collab-toggle-btn");
          if (btn) btn.focus();
        }
      });
    }

    function ensureStatusObserver() {
      if (statusObserver || typeof MutationObserver === "undefined" || !document.body) return;
      const target = document.getElementById("status") || document.body;
      statusObserver = new MutationObserver(() => {
        const host = findStatusHost();
        if (host && !host.querySelector("#ct-collab-toggle-btn")) {
          renderUI();
        }
      });
      statusObserver.observe(target, { childList: true, subtree: true });
    }

    function findStatusHost() {
      let host = document.getElementById("ct-collab-status-host");
      if (host) return host;
      const statusRight = document.querySelector("#status-base .status-right");
      if (!statusRight) return null;
      host = document.createElement("span");
      host.id = "ct-collab-status-host";
      host.className = "ct-collab-status-host";
      const locStatus = statusRight.querySelector("#location-status");
      if (locStatus) statusRight.insertBefore(host, locStatus);
      else statusRight.appendChild(host);
      return host;
    }

    function ensureDom() {
      if (!document.body) return null;
      installDismissListeners();
      ensureStatusObserver();
      const host = findStatusHost();
      if (!host) return null;
      let btnWrap = host.querySelector(":scope > .ct-collab-status-slot");
      if (!btnWrap) {
        btnWrap = document.createElement("span");
        btnWrap.className = "ct-collab-status-slot";
        host.appendChild(btnWrap);
      }
      let pop = host.querySelector(":scope > #ct-collab-popover");
      if (!pop) {
        pop = document.createElement("div");
        pop.id = "ct-collab-popover";
        pop.className = "ct-collab-popover";
        pop.setAttribute("role", "menu");
        host.appendChild(pop);
      }
      return { host, btnWrap, pop };
    }

    function copyText(text, label) {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).catch(() => {});
      }
      state.copiedLabel = label;
      renderUI();
      setTimeout(() => {
        if (state.copiedLabel === label) {
          state.copiedLabel = "";
          renderUI();
        }
      }, 1500);
    }

    function renderUI() {
      if (typeof document === "undefined" || !document.body) return;
      const dom = ensureDom();
      if (!dom) return;

      const peerCount = state.participants.length;
      dom.host.setAttribute("data-collab-connected", state.connected ? "true" : "false");
      dom.host.setAttribute("data-collab-peers", String(peerCount));
      dom.host.setAttribute("data-collab-following", state.following ? "true" : "false");
      dom.host.setAttribute("data-collab-open", state.popoverOpen ? "true" : "false");

      // Compact native status-bar trigger: monochrome icon + peer count when live
      const triggerClasses = ["ct-collab-status-trigger", "status-inline"];
      if (state.connected) triggerClasses.push("ct-collab-status-trigger--live");
      if (state.popoverOpen) triggerClasses.push("ct-collab-status-trigger--open");
      if (state.connected && !state.following) triggerClasses.push("ct-collab-status-trigger--local");

      let triggerTextHtml = "";
      let triggerTitle = "";
      if (state.connected) {
        const countStr = String(peerCount);
        triggerTextHtml = '<span class="ct-collab-status-count">' + escapeHtml(countStr) + '</span>';
        triggerTitle = "Live session · " + countStr + " connected" +
          (state.following ? "" : " (Local view)") + " — Click to view peers";
      } else if (state.connecting) {
        triggerTextHtml = '<span class="ct-collab-status-label">…</span>';
        triggerTitle = "Connecting to live session…";
      } else {
        triggerTextHtml = '<span class="ct-collab-status-label">Share</span>';
        triggerTitle = "Live session — Click to start or join";
      }

      dom.btnWrap.innerHTML =
        '<button id="ct-collab-toggle-btn" type="button" class="' + triggerClasses.join(" ") + '"' +
          ' title="' + escapeHtml(triggerTitle) + '"' +
          ' aria-haspopup="menu" aria-expanded="' + (state.popoverOpen ? "true" : "false") + '">' +
          ICON_PEERS_SVG +
          triggerTextHtml +
        '</button>';

      const toggleBtn = document.getElementById("ct-collab-toggle-btn");
      if (toggleBtn) {
        toggleBtn.onclick = (ev) => {
          ev.stopPropagation();
          state.popoverOpen = !state.popoverOpen;
          renderUI();
        };
      }

      // Native upward popup menu
      if (!state.popoverOpen) {
        dom.pop.className = "ct-collab-popover";
        dom.pop.innerHTML = "";
        return;
      }
      dom.pop.className = "ct-collab-popover open";

      if (!state.connected) {
        dom.pop.innerHTML =
          '<div class="ct-collab-pop-header">' +
            '<span class="ct-collab-pop-title">Live Session</span>' +
          '</div>' +
          '<div class="ct-collab-pop-divider"></div>' +
          '<button id="ct-collab-start-btn" type="button" class="ct-menu-item ct-collab-action-row" role="menuitem">' +
            '<span class="ct-menu-item-icon">' + ICON_START_SVG + '</span>' +
            '<span class="ct-menu-item-label">Start live session</span>' +
          '</button>' +
          '<div class="ct-collab-pop-divider"></div>' +
          '<div class="ct-collab-join-section">' +
            '<div class="ct-collab-join-label">Join session</div>' +
            '<div class="ct-collab-join-row">' +
              '<input id="ct-collab-join-input" class="ct-input-panel ct-collab-join-input" type="text" placeholder="Room URL or ID" value="' + escapeHtml(state.wsUrl || state.joinUrl) + '"/>' +
              '<button id="ct-collab-join-btn" type="button" class="ct-collab-join-btn">Join</button>' +
            '</div>' +
            (state.errorMsg ? ('<div class="ct-collab-err">' + escapeHtml(state.errorMsg) + '</div>') : '') +
          '</div>';

        const startBtn = document.getElementById("ct-collab-start-btn");
        if (startBtn) startBtn.onclick = () => { startRoom(); };
        const joinBtn = document.getElementById("ct-collab-join-btn");
        const joinInput = document.getElementById("ct-collab-join-input");
        const doJoin = () => {
          if (joinInput && joinInput.value.trim()) {
            connect(joinInput.value.trim());
          }
        };
        if (joinBtn) joinBtn.onclick = doJoin;
        if (joinInput) {
          joinInput.onkeydown = (e) => { if (e.key === "Enter") doJoin(); };
        }
      } else {
        const peersHtml = state.participants.map((p) => {
          const s = String(p.surface || "web").toLowerCase();
          const surfText = surfaceLabel(s);
          const rawName = String(p.displayName || surfText);
          const isMe = p.clientId === state.clientId;
          const isFollowing = p.following !== false;
          const dotClass = isFollowing
            ? "ct-collab-peer-dot ct-collab-peer-dot--following"
            : "ct-collab-peer-dot ct-collab-peer-dot--local";
          const statusText = isFollowing ? "following" : "local view";
          const showSurfMeta = rawName.toLowerCase() !== surfText.toLowerCase();
          const subText = showSurfMeta ? (surfText + " · " + statusText) : statusText;
          return '<div class="ct-menu-item ct-collab-peer-row" role="menuitem">' +
            '<span class="ct-menu-item-icon"><span class="' + dotClass + '"></span></span>' +
            '<span class="ct-menu-item-label">' + escapeHtml(rawName) +
              (isMe ? '<span class="ct-collab-peer-you"> (you)</span>' : '') +
            '</span>' +
            '<span class="ct-menu-item-sublabel ct-collab-peer-meta">' + escapeHtml(subText) + '</span>' +
          '</div>';
        }).join("");

        const sharedStop = state.latestSharedPosition && state.latestSharedPosition.file
          ? (shortFile(state.latestSharedPosition.file) + ":" + Number(state.latestSharedPosition.line || 0))
          : "";
        const followLabel = state.following ? "Follow shared cursor" : "Snap & Follow";
        const followMeta = sharedStop || (state.following ? "Active" : "Local view");

        dom.pop.innerHTML =
          '<div class="ct-collab-pop-header">' +
            '<span class="ct-collab-pop-heading">' +
              '<span class="ct-collab-pop-title">Live Session</span>' +
              '<span class="ct-collab-pop-count">· ' + peerCount + ' connected</span>' +
            '</span>' +
            '<button id="ct-collab-copy-join" type="button" class="ct-collab-copy-btn" title="' + escapeHtml(state.joinUrl || "Copy invite URL") + '">' +
              ICON_COPY_SVG +
              '<span>' + (state.copiedLabel === "join" ? "Copied" : "Copy URL") + '</span>' +
            '</button>' +
          '</div>' +
          '<div class="ct-collab-pop-divider"></div>' +
          '<div class="ct-collab-peer-list">' +
            (peersHtml || '<div class="ct-collab-empty">No peers connected</div>') +
          '</div>' +
          '<div class="ct-collab-pop-divider"></div>' +
          '<button id="ct-collab-pop-follow" type="button" class="ct-menu-item ct-collab-action-row" role="menuitemcheckbox" aria-checked="' + (state.following ? "true" : "false") + '">' +
            '<span class="ct-menu-item-check">' + (state.following ? "✓" : "") + '</span>' +
            '<span class="ct-menu-item-label">' + escapeHtml(followLabel) + '</span>' +
            '<span class="ct-menu-item-sublabel ct-collab-stop-meta">' + escapeHtml(followMeta) + '</span>' +
          '</button>' +
          '<button id="ct-collab-leave-btn" type="button" class="ct-menu-item ct-collab-action-row ct-collab-leave-row" role="menuitem">' +
            '<span class="ct-menu-item-icon">' + ICON_LEAVE_SVG + '</span>' +
            '<span class="ct-menu-item-label">Leave session</span>' +
          '</button>';

        const copyJoin = document.getElementById("ct-collab-copy-join");
        if (copyJoin) copyJoin.onclick = () => copyText(state.joinUrl || state.wsUrl, "join");
        const popFollow = document.getElementById("ct-collab-pop-follow");
        if (popFollow) popFollow.onclick = () => setFollow(!state.following);
        const leaveBtn = document.getElementById("ct-collab-leave-btn");
        if (leaveBtn) leaveBtn.onclick = () => { state.popoverOpen = false; disconnect(false); };
      }
    }

    const api = {
      __installed: true,
      setHandlers(h) { state.handlers = h || {}; },
      connect,
      join: connect,
      startRoom,
      disconnect,
      setFollow,
      emitOp,
      onSessionReady,
      openPopover() { state.popoverOpen = true; renderUI(); },
      closePopover() { state.popoverOpen = false; renderUI(); },
      renderUI,
      getState() {
        return {
          connected: state.connected,
          connecting: state.connecting,
          roomId: state.roomId,
          wsUrl: state.wsUrl,
          joinUrl: state.joinUrl,
          clientId: state.clientId,
          surface: state.surface,
          displayName: state.displayName,
          following: state.following,
          revision: state.revision,
          participants: state.participants.slice(),
          latestSharedPosition: state.latestSharedPosition,
          popoverOpen: state.popoverOpen,
          errorMsg: state.errorMsg
        };
      }
    };

    window.__ctCollab = api;
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", renderUI, { once: true });
    } else {
      setTimeout(renderUI, 0);
    }

    // Auto-join from Web URL `/collab/join/<roomId>` or `?collab=<wsUrl>`
    try {
      const loc = window.location;
      if (loc && (loc.protocol === "http:" || loc.protocol === "https:")) {
        const params = new URLSearchParams(loc.search || "");
        const surfOverride = params.get("collabSurface") || undefined;
        if (params.get("collab")) {
          connect(params.get("collab"), {
            displayName: params.get("collabName") || undefined,
            surface: surfOverride
          });
        } else if (loc.pathname && loc.pathname.startsWith("/collab/join/")) {
          const roomId = decodeURIComponent(loc.pathname.slice("/collab/join/".length).split("/")[0] || "");
          if (roomId) {
            connect(roomId, {
              displayName: params.get("collabName") || undefined,
              surface: surfOverride
            });
          }
        }
      }
    } catch (_err) {}

    return api;
  })(""", handlers, ");"].}
