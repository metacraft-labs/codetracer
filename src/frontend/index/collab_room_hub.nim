## Cross-surface collaborative debugging room hub hosted inside `ct host`.
##
## Exposes:
##   - POST /api/v1/collab/rooms             create (or return) a live room
##   - GET  /api/v1/collab/rooms             list active rooms
##   - GET  /api/v1/collab/rooms/:roomId     inspect room + authoritative snapshot
##   - POST /api/v1/collab/invites/exchange  exchange room/invite token for bootstrap
##   - WS   /collab/ws/:roomId               real-time bidirectional op & presence hub
##
## Accepts connections from all 6 CodeTracer surfaces:
##   desktop (Electron), web (Chromium/Browser), vscode (VS Code), tui, nvim, emacs.

when defined(server):
  import std/jsffi

  proc installCollabRoomHub*(
    expressApp: JsObject;
    httpListener: JsObject;
    getBaseInfo: proc(): JsObject;
    checkAdmitted: proc(req: JsObject): bool;
    onActivity: proc()
  ): JsObject {.importjs: """
  (function(app, httpListener, getBaseInfo, checkAdmitted, onActivity) {
    const crypto = require("crypto");
    const { WebSocketServer } = require("ws");

    const rooms = new Map();

    function normalizePathKey(p) {
      if (!p || typeof p !== "string") return "";
      return p.replace(/\\/g, "/");
    }

    function sameFile(a, b) {
      const na = normalizePathKey(a);
      const nb = normalizePathKey(b);
      if (!na || !nb) return false;
      if (na === nb) return true;
      const ba = na.split("/").pop();
      const bb = nb.split("/").pop();
      return ba && bb && ba === bb;
    }

    function createRoomState(roomId, tracePath) {
      return {
        roomId: String(roomId),
        tracePath: String(tracePath || ""),
        revision: 0,
        createdAt: Date.now(),
        clients: new Map(), // clientId -> { ws, clientId, displayName, surface, role, following, localFile, localLine, joinedAt }
        seenOpIds: new Set(),
        seenOrder: [],
        state: {
          position: null,     // { tick, rrTicks, file, line, frameId, function, stepKind }
          breakpoints: [],    // [{ file, line, enabled, condition }]
          tracepoints: [],    // [{ file, line }]
          watches: [],        // [expression]
          calltrace: {
            selectedNodeId: "",
            selectedFunction: "",
            selectedTick: 0,
            expandedIds: []
          },
          viewOps: []         // bounded recent ViewOpEnvelopes
        }
      };
    }

    function ensureRoom(roomId, tracePath) {
      const id = String(roomId || "").trim() || ("ct-" + crypto.randomBytes(3).toString("hex"));
      let room = rooms.get(id);
      if (!room) {
        room = createRoomState(id, tracePath);
        rooms.set(id, room);
      } else if (tracePath && !room.tracePath) {
        room.tracePath = String(tracePath);
      }
      return room;
    }

    function serializeParticipants(room) {
      const out = [];
      for (const c of room.clients.values()) {
        out.push({
          clientId: c.clientId,
          displayName: c.displayName,
          surface: c.surface,
          role: c.role,
          following: c.following !== false,
          localFile: c.localFile || "",
          localLine: c.localLine || 0
        });
      }
      return out;
    }

    function buildRoomUrls(roomId) {
      const info = getBaseInfo() || {};
      const host = info.host || "127.0.0.1";
      const port = info.port || 0;
      const secret = info.secret || "";
      const q = secret ? ("?ct_session=" + encodeURIComponent(secret)) : "";
      return {
        httpUrl: "http://" + host + ":" + port,
        joinUrl: "http://" + host + ":" + port + "/collab/join/" + encodeURIComponent(roomId) + q,
        wsUrl: "ws://" + host + ":" + port + "/collab/ws/" + encodeURIComponent(roomId) + q
      };
    }

    function buildSnapshotPayload(room) {
      return {
        type: "snapshot",
        roomId: room.roomId,
        revision: room.revision,
        tracePath: room.tracePath,
        participants: serializeParticipants(room),
        state: {
          position: room.state.position,
          breakpoints: room.state.breakpoints.slice(),
          tracepoints: room.state.tracepoints.slice(),
          watches: room.state.watches.slice(),
          calltrace: {
            selectedNodeId: room.state.calltrace.selectedNodeId,
            selectedFunction: room.state.calltrace.selectedFunction,
            selectedTick: room.state.calltrace.selectedTick,
            expandedIds: room.state.calltrace.expandedIds.slice()
          },
          viewOps: room.state.viewOps.slice()
        }
      };
    }

    function sendJson(ws, obj) {
      if (!ws || ws.readyState !== 1) return;
      try {
        ws.send(JSON.stringify(obj));
      } catch (_err) {
        // Ignore broken pipe; close event will clean up.
      }
    }

    function broadcast(room, obj, excludeClientId) {
      const encoded = JSON.stringify(obj);
      for (const c of room.clients.values()) {
        if (excludeClientId && c.clientId === excludeClientId) continue;
        if (c.ws && c.ws.readyState === 1) {
          try {
            c.ws.send(encoded);
          } catch (_err) {
            // Ignore broken pipe.
          }
        }
      }
    }

    function broadcastPresence(room) {
      broadcast(room, {
        type: "presence",
        roomId: room.roomId,
        revision: room.revision,
        participants: serializeParticipants(room)
      }, null);
    }

    function recordSeenOp(room, opId) {
      if (!opId) return true;
      if (room.seenOpIds.has(opId)) return false;
      room.seenOpIds.add(opId);
      room.seenOrder.push(opId);
      if (room.seenOrder.length > 2000) {
        const old = room.seenOrder.shift();
        room.seenOpIds.delete(old);
      }
      return true;
    }

    function applyRoomOp(room, msg) {
      const kind = String(msg.kind || "");
      const p = msg.payload || {};
      switch (kind) {
        case "position": {
          const tick = Number(p.tick !== undefined ? p.tick : (p.rrTicks || 0));
          const rrTicks = Number(p.rrTicks !== undefined ? p.rrTicks : tick);
          room.state.position = {
            tick: Number.isFinite(tick) ? tick : 0,
            rrTicks: Number.isFinite(rrTicks) ? rrTicks : 0,
            file: String(p.file || ""),
            line: Number(p.line || 0),
            frameId: Number(p.frameId || 0),
            function: String(p.function || p.func || ""),
            stepKind: String(p.stepKind || "")
          };
          if (p.tracePath && !room.tracePath) {
            room.tracePath = String(p.tracePath);
          }
          return true;
        }
        case "breakpoint_set": {
          const file = String(p.file || "");
          const line = Number(p.line || 0);
          if (!file || line <= 0) return false;
          const enabled = p.enabled !== false;
          const condition = String(p.condition || "");
          const idx = room.state.breakpoints.findIndex((bp) => sameFile(bp.file, file) && bp.line === line);
          const entry = { file, line, enabled, condition };
          if (idx >= 0) room.state.breakpoints[idx] = entry;
          else room.state.breakpoints.push(entry);
          return true;
        }
        case "breakpoint_remove": {
          const file = String(p.file || "");
          const line = Number(p.line || 0);
          if (!file || line <= 0) return false;
          room.state.breakpoints = room.state.breakpoints.filter(
            (bp) => !(sameFile(bp.file, file) && bp.line === line)
          );
          return true;
        }
        case "breakpoint_toggle": {
          const file = String(p.file || "");
          const line = Number(p.line || 0);
          if (!file || line <= 0) return false;
          const idx = room.state.breakpoints.findIndex((bp) => sameFile(bp.file, file) && bp.line === line);
          if (idx >= 0) {
            room.state.breakpoints.splice(idx, 1);
            msg.kind = "breakpoint_remove";
          } else {
            room.state.breakpoints.push({ file, line, enabled: true, condition: String(p.condition || "") });
            msg.kind = "breakpoint_set";
            msg.payload = { file, line, enabled: true, condition: String(p.condition || "") };
          }
          return true;
        }
        case "tracepoint_set": {
          const file = String(p.file || "");
          const line = Number(p.line || 0);
          if (!file || line <= 0) return false;
          const exists = room.state.tracepoints.some((tp) => sameFile(tp.file, file) && tp.line === line);
          if (!exists) room.state.tracepoints.push({ file, line });
          return true;
        }
        case "tracepoint_remove": {
          const file = String(p.file || "");
          const line = Number(p.line || 0);
          if (!file || line <= 0) return false;
          room.state.tracepoints = room.state.tracepoints.filter(
            (tp) => !(sameFile(tp.file, file) && tp.line === line)
          );
          return true;
        }
        case "watch_add": {
          const expr = String(p.expression || "").trim();
          if (!expr) return false;
          if (!room.state.watches.includes(expr)) {
            room.state.watches.push(expr);
          }
          return true;
        }
        case "watch_remove": {
          const expr = String(p.expression || "").trim();
          if (!expr) return false;
          room.state.watches = room.state.watches.filter((w) => w !== expr);
          return true;
        }
        case "calltrace_select": {
          if (p.nodeId !== undefined) room.state.calltrace.selectedNodeId = String(p.nodeId || "");
          if (p.function !== undefined) room.state.calltrace.selectedFunction = String(p.function || "");
          if (p.tick !== undefined) room.state.calltrace.selectedTick = Number(p.tick || 0);
          if (typeof p.expanded === "boolean" && p.nodeId) {
            const nid = String(p.nodeId);
            const set = new Set(room.state.calltrace.expandedIds);
            if (p.expanded) set.add(nid);
            else set.delete(nid);
            room.state.calltrace.expandedIds = Array.from(set);
          }
          return true;
        }
        case "view_op": {
          if (p && typeof p === "object") {
            room.state.viewOps.push(p);
            if (room.state.viewOps.length > 200) {
              room.state.viewOps.shift();
            }
          }
          return true;
        }
        default:
          return false;
      }
    }

    function readJsonBody(req, cb) {
      if (req.body && typeof req.body === "object") {
        cb(req.body);
        return;
      }
      let raw = "";
      req.on("data", (chunk) => {
        raw += chunk;
        if (raw.length > 1024 * 1024) raw = raw.slice(0, 1024 * 1024);
      });
      req.on("end", () => {
        try {
          cb(raw.trim() ? JSON.parse(raw) : {});
        } catch (_err) {
          cb({});
        }
      });
    }

    function setCorsHeaders(req, res) {
      const origin = req.headers && req.headers.origin;
      if (origin === "null" || (typeof origin === "string" && (origin.startsWith("file://") || origin.startsWith("http://127.0.0.1:") || origin.startsWith("http://localhost:")))) {
        res.setHeader("Access-Control-Allow-Origin", origin);
        res.setHeader("Access-Control-Allow-Headers", "Content-Type, X-CodeTracer-Session");
        res.setHeader("Access-Control-Allow-Methods", "GET, POST, OPTIONS");
      }
    }

    app.use("/api/v1/collab", (req, res, next) => {
      setCorsHeaders(req, res);
      if (req.method === "OPTIONS") {
        res.status(204).end();
        return;
      }
      next();
    });

    app.post("/api/v1/collab/rooms", (req, res) => {
      if (!checkAdmitted(req)) {
        res.status(403).json({ error: "session secret required" });
        return;
      }
      onActivity();
      readJsonBody(req, (body) => {
        const info = getBaseInfo() || {};
        const room = ensureRoom(body.roomId, body.tracePath || info.tracePath || "");
        const urls = buildRoomUrls(room.roomId);
        res.json({
          roomId: room.roomId,
          tracePath: room.tracePath,
          joinUrl: urls.joinUrl,
          wsUrl: urls.wsUrl,
          httpUrl: urls.httpUrl,
          revision: room.revision,
          participants: serializeParticipants(room),
          state: buildSnapshotPayload(room).state
        });
      });
    });

    app.get("/api/v1/collab/rooms", (req, res) => {
      if (!checkAdmitted(req)) {
        res.status(403).json({ error: "session secret required" });
        return;
      }
      onActivity();
      const list = [];
      for (const room of rooms.values()) {
        const urls = buildRoomUrls(room.roomId);
        list.push({
          roomId: room.roomId,
          tracePath: room.tracePath,
          participantCount: room.clients.size,
          participants: serializeParticipants(room),
          revision: room.revision,
          joinUrl: urls.joinUrl,
          wsUrl: urls.wsUrl
        });
      }
      res.json({ rooms: list });
    });

    app.get("/api/v1/collab/rooms/:roomId", (req, res) => {
      if (!checkAdmitted(req)) {
        res.status(403).json({ error: "session secret required" });
        return;
      }
      onActivity();
      const roomId = String(req.params.roomId || "");
      const room = rooms.get(roomId);
      if (!room) {
        res.status(404).json({ error: "room not found", roomId });
        return;
      }
      const urls = buildRoomUrls(room.roomId);
      res.json({
        roomId: room.roomId,
        tracePath: room.tracePath,
        joinUrl: urls.joinUrl,
        wsUrl: urls.wsUrl,
        revision: room.revision,
        participants: serializeParticipants(room),
        state: buildSnapshotPayload(room).state
      });
    });

    app.post("/api/v1/collab/invites/exchange", (req, res) => {
      if (!checkAdmitted(req)) {
        res.status(403).json({ error: "session secret required" });
        return;
      }
      onActivity();
      readJsonBody(req, (body) => {
        const token = String(body.token || body.roomId || "").trim();
        if (!token) {
          res.status(400).json({ error: "missing room token" });
          return;
        }
        const info = getBaseInfo() || {};
        const room = ensureRoom(token, info.tracePath || "");
        const urls = buildRoomUrls(room.roomId);
        res.json({
          roomId: room.roomId,
          replayId: room.roomId,
          traceId: room.tracePath || room.roomId,
          traceIdentity: room.tracePath || room.roomId,
          tracePath: room.tracePath,
          wsUrl: urls.wsUrl,
          joinUrl: urls.joinUrl,
          initialGrants: [
            "observe", "publishAwareness", "mutateSharedViewState",
            "controlDebugger", "manageBreakpoints", "manageWatches", "manageLayout"
          ],
          participants: serializeParticipants(room),
          state: buildSnapshotPayload(room).state
        });
      });
    });

    const wss = new WebSocketServer({ noServer: true });

    function attachUpgradeListener(listener) {
      if (!listener || listener.__ctCollabWsAttached) return;
      listener.__ctCollabWsAttached = true;
      listener.on("upgrade", (req, socket, head) => {
        let parsed;
        try {
          parsed = new URL(req.url || "/", "http://127.0.0.1");
        } catch (_err) {
          socket.destroy();
          return;
        }
        const wsPrefix = "/collab/ws/";
        if (!parsed.pathname.startsWith(wsPrefix)) {
          return; // Not a collab WS upgrade; let other handlers (if any) handle it.
        }
        const roomPart = parsed.pathname.slice(wsPrefix.length);
        if (!roomPart || roomPart.includes("/")) {
          return;
        }
        if (!checkAdmitted(req)) {
          socket.write("HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\n\r\nForbidden\r\n");
          socket.destroy();
          return;
        }
        const roomId = decodeURIComponent(roomPart);
        wss.handleUpgrade(req, socket, head, (ws) => {
          wss.emit("connection", ws, req, roomId, parsed.searchParams);
        });
      });
    }

    if (httpListener) {
      attachUpgradeListener(httpListener);
    }

    wss.on("connection", (ws, req, roomId, searchParams) => {
      onActivity();
      const info = getBaseInfo() || {};
      const room = ensureRoom(roomId, info.tracePath || "");
      let clientRecord = null;

      function defaultSurfaceName(surface) {
        switch (surface) {
          case "desktop": return "Desktop";
          case "web": return "Web";
          case "vscode":
          case "vs-code":
          case "vs_code": return "VS Code";
          case "tui": return "TUI";
          case "nvim":
          case "neovim": return "Neovim";
          case "emacs": return "Emacs";
          default: return surface ? surface.toUpperCase() : "Peer";
        }
      }

      function registerClient(hello) {
        const cid = String((hello && hello.clientId) || (searchParams && searchParams.get("clientId")) || ("peer-" + crypto.randomBytes(3).toString("hex")));
        const rawSurface = String((hello && hello.surface) || (searchParams && searchParams.get("surface")) || "web").toLowerCase();
        const surface = (rawSurface === "vs-code" || rawSurface === "vs_code") ? "vscode" : (rawSurface === "neovim" ? "nvim" : rawSurface);
        const displayName = String((hello && hello.displayName) || (searchParams && searchParams.get("name")) || defaultSurfaceName(surface));
        const tracePath = String((hello && hello.tracePath) || "");
        if (tracePath && !room.tracePath) {
          room.tracePath = tracePath;
        }
        const isFirst = room.clients.size === 0;
        if (clientRecord && clientRecord.clientId !== cid) {
          room.clients.delete(clientRecord.clientId);
        }
        clientRecord = {
          ws,
          clientId: cid,
          displayName,
          surface,
          role: isFirst ? "host" : "driver",
          following: hello && hello.following !== undefined ? Boolean(hello.following) : true,
          localFile: String((hello && hello.localFile) || ""),
          localLine: Number((hello && hello.localLine) || 0),
          joinedAt: Date.now()
        };
        room.clients.set(cid, clientRecord);
        sendJson(ws, buildSnapshotPayload(room));
        broadcastPresence(room);
      }

      ws.on("message", (raw) => {
        onActivity();
        let msg;
        try {
          msg = JSON.parse(typeof raw === "string" ? raw : raw.toString("utf8"));
        } catch (_err) {
          return;
        }
        if (!msg || typeof msg !== "object") return;
        const msgType = String(msg.type || "");
        if (msgType === "hello") {
          registerClient(msg);
          return;
        }
        if (!clientRecord) {
          registerClient({ clientId: msg.actorId || msg.clientId, surface: msg.surface || "web" });
        }
        if (msgType === "ping") {
          sendJson(ws, { type: "pong", ts: Date.now() });
          return;
        }
        if (msgType === "awareness") {
          if (msg.following !== undefined) clientRecord.following = Boolean(msg.following);
          if (msg.localFile !== undefined) clientRecord.localFile = String(msg.localFile || "");
          if (msg.localLine !== undefined) clientRecord.localLine = Number(msg.localLine || 0);
          if (msg.displayName !== undefined) clientRecord.displayName = String(msg.displayName || clientRecord.displayName);
          broadcastPresence(room);
          return;
        }
        if (msgType === "op") {
          const actorId = String(msg.actorId || clientRecord.clientId);
          const opId = String(msg.opId || (actorId + ":" + Date.now() + ":" + Math.random().toString(36).slice(2, 7)));
          if (!recordSeenOp(room, opId)) return;
          if (!applyRoomOp(room, msg)) return;
          room.revision += 1;
          const outgoing = {
            type: "op",
            roomId: room.roomId,
            revision: room.revision,
            opId,
            actorId,
            surface: String(msg.surface || clientRecord.surface),
            kind: String(msg.kind || ""),
            payload: msg.payload || {}
          };
          broadcast(room, outgoing, actorId);
        }
      });

      ws.on("close", () => {
        if (clientRecord) {
          const existing = room.clients.get(clientRecord.clientId);
          if (existing && existing.ws === ws) {
            room.clients.delete(clientRecord.clientId);
            broadcastPresence(room);
          }
        }
      });

      ws.on("error", () => {
        if (clientRecord) {
          const existing = room.clients.get(clientRecord.clientId);
          if (existing && existing.ws === ws) {
            room.clients.delete(clientRecord.clientId);
            broadcastPresence(room);
          }
        }
      });
    });

    // Optional eager room creation from environment (e.g. CT_COLLAB_ROOM=demo)
    function maybePrecreateEnvRoom() {
      const envRoom = (process.env.CT_COLLAB_ROOM || "").trim();
      if (!envRoom) return null;
      const info = getBaseInfo() || {};
      const room = ensureRoom(envRoom, info.tracePath || "");
      return buildRoomUrls(room.roomId);
    }

    return {
      attachUpgradeListener,
      ensureRoom,
      buildRoomUrls,
      maybePrecreateEnvRoom,
      activePeerCount: function() {
        let total = 0;
        for (const r of rooms.values()) total += r.clients.size;
        return total;
      }
    };
  })(#, #, #, #, #)
  """.}
