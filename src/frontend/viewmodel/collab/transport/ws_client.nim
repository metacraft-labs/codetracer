## Cross-surface WebSocket collaboration client & native toolbar popover
## for CodeTracer Desktop (Electron) and Web (Chromium).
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

  proc execWsClient(code: cstring; handlers: JsObject): JsObject {.importjs: "(new Function('handlers', #))(#)".}

  const WsClientSource = """
    if (typeof window === "undefined") return null;
    if (window.__ctCollab && window.__ctCollab.__installed) {
      window.__ctCollab.setHandlers(handlers);
      return window.__ctCollab;
    }

    const SURFACE_LABELS = {
      desktop: "Desktop",
      web: "Web",
      tui: "TUI",
      nvim: "Neovim",
      emacs: "Emacs"
    };

    const SURFACE_COLORS = {
      desktop: "#58a6ff",
      web: "#3fb950",
      tui: "#d29922",
      nvim: "#7ee787",
      emacs: "#bc8cff"
    };

    function detectSurface() {
      try {
        if (window.CODETRACER_COLLAB_SURFACE) return String(window.CODETRACER_COLLAB_SURFACE).toLowerCase();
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
        }, 120);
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

    function connect(targetInput, opts) {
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
    // Native Toolbar Pill & Popover UI (matches CodeTracer dark chrome)
    // -----------------------------------------------------------------------
    function ensureStyles() {
      if (document.getElementById("ct-collab-styles")) return;
      const style = document.createElement("style");
      style.id = "ct-collab-styles";
      style.textContent = [
        "#ct-collab-anchor { position: fixed; top: 6px; right: 14px; z-index: 9500; display: flex; align-items: center; gap: 6px; font-family: -apple-system, BlinkMacSystemFont, 'Inter', 'Segoe UI', sans-serif; font-size: 12px; user-select: none; }",
        ".ct-collab-btn { display: inline-flex; align-items: center; gap: 6px; height: 24px; padding: 0 10px; border-radius: 5px; border: 1px solid rgba(255,255,255,0.12); background: #21252b; color: #d7dae0; font-size: 11.5px; font-weight: 500; cursor: pointer; transition: background 120ms ease, border-color 120ms ease; white-space: nowrap; }",
        ".ct-collab-btn:hover { background: #2c313a; border-color: rgba(255,255,255,0.22); }",
        ".ct-collab-btn.live { border-color: rgba(63,185,80,0.45); background: rgba(33,37,43,0.96); }",
        ".ct-collab-dot { width: 7px; height: 7px; border-radius: 50%; background: #6e7681; flex-shrink: 0; }",
        ".ct-collab-dot.live { background: #3fb950; box-shadow: 0 0 6px rgba(63,185,80,0.65); }",
        ".ct-collab-follow-chip { display: inline-flex; align-items: center; gap: 4px; height: 24px; padding: 0 8px; border-radius: 5px; border: 1px solid rgba(255,255,255,0.12); background: #1d2127; color: #9da5b4; font-size: 11px; font-weight: 500; cursor: pointer; }",
        ".ct-collab-follow-chip.following { color: #79c0ff; border-color: rgba(88,166,255,0.38); background: rgba(88,166,255,0.10); }",
        ".ct-collab-follow-chip.unfollowed { color: #e3b341; border-color: rgba(210,153,34,0.45); background: rgba(210,153,34,0.12); }",
        ".ct-collab-surf-pills { display: inline-flex; align-items: center; gap: 4px; margin-left: 2px; }",
        ".ct-collab-pill { display: inline-flex; align-items: center; gap: 3px; padding: 1px 6px; border-radius: 999px; font-size: 10.5px; font-weight: 500; background: rgba(255,255,255,0.06); color: #c9d1d9; border: 1px solid rgba(255,255,255,0.08); }",
        "#ct-collab-popover { position: fixed; top: 36px; right: 14px; z-index: 9600; width: 344px; border-radius: 8px; border: 1px solid rgba(255,255,255,0.14); background: #1b1f26; color: #d7dae0; box-shadow: 0 12px 32px rgba(0,0,0,0.52); padding: 12px 14px; font-family: -apple-system, BlinkMacSystemFont, 'Inter', 'Segoe UI', sans-serif; font-size: 12px; display: none; }",
        "#ct-collab-popover.open { display: block; }",
        ".ct-collab-hdr { display: flex; align-items: center; justify-content: space-between; margin-bottom: 10px; }",
        ".ct-collab-title { font-size: 13px; font-weight: 600; color: #f0f6fc; }",
        ".ct-collab-close { background: transparent; border: none; color: #8b949e; cursor: pointer; font-size: 15px; padding: 0 4px; }",
        ".ct-collab-close:hover { color: #f0f6fc; }",
        ".ct-collab-sec { margin-top: 10px; padding-top: 10px; border-top: 1px solid rgba(255,255,255,0.08); }",
        ".ct-collab-label { font-size: 10.5px; text-transform: uppercase; letter-spacing: 0.05em; color: #8b949e; margin-bottom: 6px; }",
        ".ct-collab-row { display: flex; gap: 6px; align-items: center; }",
        ".ct-collab-input { flex: 1; min-width: 0; height: 28px; padding: 0 8px; border-radius: 5px; border: 1px solid rgba(255,255,255,0.14); background: #12151a; color: #e6edf3; font-size: 11.5px; font-family: ui-monospace, 'Fira Mono', monospace; outline: none; }",
        ".ct-collab-input:focus { border-color: #58a6ff; }",
        ".ct-collab-primary { height: 28px; padding: 0 11px; border-radius: 5px; border: 1px solid rgba(88,166,255,0.5); background: #1f6feb; color: #ffffff; font-size: 11.5px; font-weight: 500; cursor: pointer; white-space: nowrap; }",
        ".ct-collab-primary:hover { background: #388bfd; }",
        ".ct-collab-secondary { height: 26px; padding: 0 9px; border-radius: 5px; border: 1px solid rgba(255,255,255,0.14); background: #262c36; color: #c9d1d9; font-size: 11px; cursor: pointer; white-space: nowrap; }",
        ".ct-collab-secondary:hover { background: #30363d; }",
        ".ct-collab-danger { height: 26px; padding: 0 9px; border-radius: 5px; border: 1px solid rgba(248,81,73,0.35); background: rgba(248,81,73,0.10); color: #f85149; font-size: 11px; cursor: pointer; }",
        ".ct-collab-danger:hover { background: rgba(248,81,73,0.18); }",
        ".ct-collab-peer { display: flex; align-items: center; justify-content: space-between; padding: 4px 6px; border-radius: 5px; background: rgba(255,255,255,0.03); margin-bottom: 4px; }",
        ".ct-collab-peer-left { display: flex; align-items: center; gap: 7px; }",
        ".ct-collab-peer-dot { width: 7px; height: 7px; border-radius: 50%; }",
        ".ct-collab-peer-meta { font-size: 10.5px; color: #8b949e; }",
        ".ct-collab-note { font-size: 11px; color: #8b949e; line-height: 1.45; }",
        ".ct-collab-err { margin-top: 8px; padding: 6px 8px; border-radius: 5px; background: rgba(248,81,73,0.12); color: #ffa198; font-size: 11px; }"
      ].join("\n");
      document.head.appendChild(style);
    }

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

    function ensureDom() {
      if (!document.body) return null;
      ensureStyles();
      let anchor = document.getElementById("ct-collab-anchor");
      if (!anchor) {
        anchor = document.createElement("div");
        anchor.id = "ct-collab-anchor";
        document.body.appendChild(anchor);
      }
      let pop = document.getElementById("ct-collab-popover");
      if (!pop) {
        pop = document.createElement("div");
        pop.id = "ct-collab-popover";
        document.body.appendChild(pop);
      }
      return { anchor, pop };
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

      // Compact topbar button + follow toggle
      const surfaces = [];
      const seenSurf = new Set();
      for (const p of state.participants) {
        const s = String(p.surface || "web").toLowerCase();
        if (!seenSurf.has(s)) {
          seenSurf.add(s);
          surfaces.push(s);
        }
      }

      if (state.connected) {
        const pillsHtml = surfaces.map((s) => {
          const c = SURFACE_COLORS[s] || "#8b949e";
          return '<span class="ct-collab-pill"><span style="width:6px;height:6px;border-radius:50%;background:' + c + ';display:inline-block;"></span>' + escapeHtml(surfaceLabel(s)) + '</span>';
        }).join("");
        const followClass = state.following ? "following" : "unfollowed";
        const followText = state.following ? "Following" : "Local view";
        dom.anchor.innerHTML =
          '<button id="ct-collab-toggle-btn" class="ct-collab-btn live" title="Live collaborative debugging session">' +
            '<span class="ct-collab-dot live"></span>' +
            '<span>Live · ' + state.participants.length + '</span>' +
            '<span class="ct-collab-surf-pills">' + pillsHtml + '</span>' +
          '</button>' +
          '<button id="ct-collab-follow-btn" class="ct-collab-follow-chip ' + followClass + '" title="Toggle following shared debugger steps">' +
            escapeHtml(followText) +
          '</button>';
      } else {
        dom.anchor.innerHTML =
          '<button id="ct-collab-toggle-btn" class="ct-collab-btn" title="Start or join a live collaborative debugging room">' +
            '<span class="ct-collab-dot"></span>' +
            '<span>' + (state.connecting ? "Connecting…" : "Collaborate") + '</span>' +
          '</button>';
      }

      const toggleBtn = document.getElementById("ct-collab-toggle-btn");
      if (toggleBtn) {
        toggleBtn.onclick = () => {
          state.popoverOpen = !state.popoverOpen;
          renderUI();
        };
      }
      const followBtn = document.getElementById("ct-collab-follow-btn");
      if (followBtn) {
        followBtn.onclick = () => {
          setFollow(!state.following);
        };
      }

      // Popover panel
      if (!state.popoverOpen) {
        dom.pop.className = "";
        return;
      }
      dom.pop.className = "open";

      if (!state.connected) {
        dom.pop.innerHTML =
          '<div class="ct-collab-hdr">' +
            '<div class="ct-collab-title">Live Collaboration</div>' +
            '<button id="ct-collab-close-btn" class="ct-collab-close" aria-label="Close">×</button>' +
          '</div>' +
          '<div class="ct-collab-note">Debug one recording together across Desktop, Web, TUI, Neovim, and Emacs.</div>' +
          '<div class="ct-collab-sec">' +
            '<button id="ct-collab-start-btn" class="ct-collab-primary" style="width:100%;">Start Live Session</button>' +
          '</div>' +
          '<div class="ct-collab-sec">' +
            '<div class="ct-collab-label">Join Existing Room</div>' +
            '<div class="ct-collab-row">' +
              '<input id="ct-collab-join-input" class="ct-collab-input" type="text" placeholder="Room URL or ID (ws:// or http://)" value="' + escapeHtml(state.wsUrl || state.joinUrl) + '"/>' +
              '<button id="ct-collab-join-btn" class="ct-collab-secondary">Join</button>' +
            '</div>' +
          '</div>' +
          (state.errorMsg ? ('<div class="ct-collab-err">' + escapeHtml(state.errorMsg) + '</div>') : '');

        const closeBtn = document.getElementById("ct-collab-close-btn");
        if (closeBtn) closeBtn.onclick = () => { state.popoverOpen = false; renderUI(); };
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
          const c = SURFACE_COLORS[s] || "#8b949e";
          const isMe = p.clientId === state.clientId;
          const status = p.following === false ? "exploring locally" : "following";
          return '<div class="ct-collab-peer">' +
            '<div class="ct-collab-peer-left">' +
              '<span class="ct-collab-peer-dot" style="background:' + c + ';"></span>' +
              '<span>' + escapeHtml(p.displayName || surfaceLabel(s)) + (isMe ? " (you)" : "") + '</span>' +
              '<span class="ct-collab-pill">' + escapeHtml(surfaceLabel(s)) + '</span>' +
            '</div>' +
            '<span class="ct-collab-peer-meta">' + escapeHtml(status) + '</span>' +
          '</div>';
        }).join("");

        const sharedStop = state.latestSharedPosition
          ? (shortFile(state.latestSharedPosition.file) + ":" + Number(state.latestSharedPosition.line || 0) + " · tick " + Number(state.latestSharedPosition.rrTicks || state.latestSharedPosition.tick || 0))
          : "waiting for step";

        dom.pop.innerHTML =
          '<div class="ct-collab-hdr">' +
            '<div class="ct-collab-title">Room · ' + escapeHtml(state.roomId) + '</div>' +
            '<button id="ct-collab-close-btn" class="ct-collab-close" aria-label="Close">×</button>' +
          '</div>' +
          '<div class="ct-collab-row" style="margin-bottom:8px;">' +
            '<input class="ct-collab-input" type="text" readonly value="' + escapeHtml(state.joinUrl) + '"/>' +
            '<button id="ct-collab-copy-join" class="ct-collab-secondary">' + (state.copiedLabel === "join" ? "Copied" : "Copy URL") + '</button>' +
          '</div>' +
          '<div class="ct-collab-row">' +
            '<input class="ct-collab-input" type="text" readonly value="' + escapeHtml(state.wsUrl) + '"/>' +
            '<button id="ct-collab-copy-ws" class="ct-collab-secondary">' + (state.copiedLabel === "ws" ? "Copied" : "Copy WS") + '</button>' +
          '</div>' +
          '<div class="ct-collab-sec">' +
            '<div class="ct-collab-label">Connected Surfaces (' + state.participants.length + ')</div>' +
            peersHtml +
          '</div>' +
          '<div class="ct-collab-sec">' +
            '<div class="ct-collab-row" style="justify-content:space-between;">' +
              '<div>' +
                '<div style="font-weight:500;color:#e6edf3;">' + (state.following ? "Following shared cursor" : "Exploring locally") + '</div>' +
                '<div class="ct-collab-peer-meta">Shared stop: ' + escapeHtml(sharedStop) + '</div>' +
              '</div>' +
              '<button id="ct-collab-pop-follow" class="ct-collab-secondary">' + (state.following ? "Unfollow" : "Snap & Follow") + '</button>' +
            '</div>' +
          '</div>' +
          '<div class="ct-collab-sec">' +
            '<div class="ct-collab-note"><strong style="color:#c9d1d9;">Shared:</strong> execution step, breakpoints, tracepoints, watches, calltrace.<br/><strong style="color:#c9d1d9;">Local:</strong> scroll, non-active tabs, layout, variables tree.</div>' +
          '</div>' +
          '<div class="ct-collab-sec" style="display:flex;justify-content:flex-end;">' +
            '<button id="ct-collab-leave-btn" class="ct-collab-danger">Leave Session</button>' +
          '</div>';

        const closeBtn = document.getElementById("ct-collab-close-btn");
        if (closeBtn) closeBtn.onclick = () => { state.popoverOpen = false; renderUI(); };
        const copyJoin = document.getElementById("ct-collab-copy-join");
        if (copyJoin) copyJoin.onclick = () => copyText(state.joinUrl, "join");
        const copyWs = document.getElementById("ct-collab-copy-ws");
        if (copyWs) copyWs.onclick = () => copyText(state.wsUrl, "ws");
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
        if (params.get("collab")) {
          connect(params.get("collab"), {
            displayName: params.get("collabName") || undefined
          });
        } else if (loc.pathname && loc.pathname.startsWith("/collab/join/")) {
          const roomId = decodeURIComponent(loc.pathname.slice("/collab/join/".length).split("/")[0] || "");
          if (roomId) {
            connect(roomId, {
              displayName: params.get("collabName") || undefined
            });
          }
        }
      }
    } catch (_err) {}

    return api;
  """

  proc installWebCollabClient*(handlers: JsObject): JsObject =
    execWsClient(WsClientSource.cstring, handlers)
