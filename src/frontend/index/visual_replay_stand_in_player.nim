## A stand-in for the visual replay player, for the end-to-end suites.
##
## The production dependencies (`defaultVisualReplayPlayerDeps`) start the
## real player: `ct-mcr extract-gfx`, then `ct-gfx-player --http`. A suite
## that has no recording with graphics streams, or that tests the pane's
## failure state, needs a player that is up at once with fixed answers, or
## one that never starts. This module replaces the process starter and the
## readiness probe of a set of dependencies with such a stand-in; everything
## else stays the production one.
##
## The end-to-end suites drive a built CodeTracer, so the only thing they can
## hand it is its environment: `CODETRACER_VISUAL_REPLAY_FAKE_PLAYER` names
## the stand-in (`ready` or `fail`), and the host reads it once, where it
## composes the player's dependencies (`visualReplayPlayerDepsForHost`).
## Nothing else reads it.

import isonim/core/async_compat

import ./visual_replay_player

type
  VisualReplayStandIn* = enum
    vrsNone   ## the real player
    vrsReady  ## a player that is up at once, answering fixed frames
    vrsFail   ## a player that never starts

const VisualReplayStandInVariable* = "CODETRACER_VISUAL_REPLAY_FAKE_PLAYER"
  ## The environment variable that names the stand-in.

proc parseVisualReplayStandIn*(value: string): VisualReplayStandIn =
  ## The stand-in `value` names; anything else is the real player.
  case value
  of "ready": vrsReady
  of "fail": vrsFail
  else: vrsNone

proc withVisualReplayStandIn*(deps: VisualReplayPlayerDeps;
                              standIn: VisualReplayStandIn;
                              startStandIn: VisualReplayProcessStarter):
    VisualReplayPlayerDeps =
  ## `deps` with the player replaced by `standIn`: `vrsReady` starts
  ## `startStandIn` and is ready without asking it, `vrsFail` starts
  ## nothing, so the start fails. `vrsNone` leaves `deps` as they are.
  result = deps
  case standIn
  of vrsNone:
    discard
  of vrsReady:
    result.startProcess = startStandIn
    result.probeInfo = proc(url: string): PlatformFuture[bool] =
      newCompletedFuture(true)
  of vrsFail:
    result.startProcess = proc(tracePath: string; port: int):
        PlatformFuture[VisualReplayPlayerProcess] =
      newCompletedFuture[VisualReplayPlayerProcess](nil)

when defined(js):
  proc processEnvValue(name: cstring): cstring {.importjs: """
    ((function(name) {
      return (typeof process !== "undefined" && process.env &&
              process.env[name]) || "";
    })(#))
  """.}

  # An HTTP server on `port` that answers the player's routes (`/info`,
  # `/frame`, `/draw-calls`, `/pixel-history`, `/shader-debug`) with a
  # fixed four-frame recording.
  proc startStandInPlayerJs(port: int):
      PlatformFuture[VisualReplayPlayerProcess] {.importjs: """
    (new Promise((resolve) => {
      const http = require("http");

      function corsHeaders(contentType) {
        return {
          "access-control-allow-origin": "*",
          "access-control-allow-methods": "GET, POST, OPTIONS",
          "access-control-allow-headers": "content-type",
          "content-type": contentType,
        };
      }

      function sendJson(res, value) {
        res.writeHead(200, corsHeaders("application/json"));
        res.end(JSON.stringify(value));
      }

      function frameSvg(geid, frame) {
        const fill = geid % 2 === 0 ? "%232c7be5" : "%23d9730d";
        const accent = geid % 3 === 0 ? "%23f4d35e" : "%234ade80";
        return "data:image/svg+xml;charset=utf-8," +
          "<svg xmlns='http://www.w3.org/2000/svg' width='320' height='180' viewBox='0 0 320 180'>" +
          "<rect width='320' height='180' fill='%230b1020'/>" +
          "<rect x='24' y='22' width='272' height='136' fill='" + fill + "'/>" +
          "<circle cx='" + (72 + (geid % 160)) + "' cy='88' r='42' fill='" + accent + "'/>" +
          "<text x='44' y='142' fill='%23ffffff' font-size='22'>GEID " + geid + " frame " + frame + "</text>" +
          "</svg>";
      }

      const server = http.createServer((req, res) => {
        const url = new URL(req.url || "/", "http://127.0.0.1");
        if (req.method === "OPTIONS") {
          res.writeHead(204, corsHeaders("text/plain"));
          res.end();
          return;
        }
        if (url.pathname === "/info") {
          sendJson(res, { frameCount: 4, width: 320, height: 180 });
          return;
        }
        if (url.pathname === "/draw-calls") {
          sendJson(res, [
            { index: 0, geid: 200, name: "glClear", pipeline: "Framebuffer clear" },
            { index: 1, geid: 210, name: "glDrawElements", pipeline: "Mesh pass" },
            { index: 2, geid: 220, name: "glDrawArrays", pipeline: "Overlay pass" },
          ]);
          return;
        }
        if (url.pathname === "/pixel-history") {
          const x = Number(url.searchParams.get("x") || 0);
          const y = Number(url.searchParams.get("y") || 0);
          const frame = Number(url.searchParams.get("frame") || 0);
          sendJson(res, {
            x,
            y,
            frame,
            modifications: [
              {
                geid: 210,
                draw_call_index: 1,
                fragment_index: 0,
                primitive_id: 12,
                pre_color: [0.04, 0.06, 0.12, 1.0],
                shader_output: [0.18, 0.48, 0.90, 1.0],
                post_color: [0.18, 0.48, 0.90, 1.0],
                pre_depth: 1.0,
                post_depth: 0.4,
                passed: true,
                failure_reason: "",
                testStatus: { depth: "pass", stencil: "pass", blend: "applied", cull: "pass" },
              },
              {
                geid: 220,
                draw_call_index: 2,
                fragment_index: 0,
                primitive_id: 18,
                pre_color: [0.18, 0.48, 0.90, 1.0],
                shader_output: [0.95, 0.36, 0.08, 1.0],
                post_color: [0.18, 0.48, 0.90, 1.0],
                pre_depth: 0.4,
                post_depth: 0.4,
                passed: false,
                failure_reason: "depth_failed",
                testStatus: { depth: "failed", stencil: "pass", blend: "unchanged", cull: "pass" },
              },
            ],
          });
          return;
        }
        if (url.pathname === "/shader-debug") {
          let raw = "";
          req.on("data", (chunk) => { raw += chunk; });
          req.on("end", () => {
            let body = {};
            try { body = raw ? JSON.parse(raw) : {}; } catch (_) { body = {}; }
            const x = Number(body.x || 0);
            const y = Number(body.y || 0);
            const frame = Number(body.frame || 0);
            const draw = Number(body.draw ?? body.draw_call_index ?? 1);
            const geid = Number(body.geid || (200 + draw * 10));
            sendJson(res, {
              stage: "fragment",
              entryPoint: "main",
              sourceLines: [
                String.fromCharCode(35) + "version 450",
                "layout(location = 0) in vec2 v_uv;",
                "layout(location = 0) out vec4 out_color;",
                "void main() {",
                "  vec4 base = vec4(v_uv, 0.25, 1.0);",
                "  out_color = base + vec4(0.10, 0.20, 0.00, 0.00);",
                "}",
              ],
              steps: [
                {
                  step: 0,
                  instruction: "OpLoad %v_uv",
                  line: 2,
                  variables: [
                    { name: "v_uv", type: "vec2", value: "[" + (x / 320).toFixed(3) + ", " + (y / 180).toFixed(3) + "]" },
                  ],
                  registers: [
                    { name: "%12", type: "ptr", value: "input.v_uv" },
                  ],
                },
                {
                  step: 1,
                  instruction: "OpCompositeConstruct %base",
                  line: 5,
                  variables: [
                    { name: "v_uv", type: "vec2", value: "[" + (x / 320).toFixed(3) + ", " + (y / 180).toFixed(3) + "]" },
                    { name: "base", type: "vec4", value: "[0.500, 0.500, 0.250, 1.000]" },
                  ],
                  registers: [
                    { name: "%18", type: "vec4", value: "base" },
                    { name: "%draw", type: "int", value: String(draw) },
                  ],
                },
                {
                  step: 2,
                  instruction: "OpStore %out_color",
                  line: 6,
                  variables: [
                    { name: "base", type: "vec4", value: "[0.500, 0.500, 0.250, 1.000]" },
                    { name: "out_color", type: "vec4", value: "[0.600, 0.700, 0.250, 1.000]" },
                  ],
                  registers: [
                    { name: "%out", type: "vec4", value: "rgba@GEID " + geid + " frame " + frame },
                  ],
                },
              ],
            });
          });
          return;
        }
        if (url.pathname === "/frame") {
          const hasDraw = url.searchParams.has("draw");
          const hasFrame = url.searchParams.has("frame");
          const hasGeid = url.searchParams.has("geid");
          const draw = hasDraw ? Number(url.searchParams.get("draw")) : NaN;
          const frameParam = hasFrame ? Number(url.searchParams.get("frame")) : NaN;
          const geidParam = hasGeid ? Number(url.searchParams.get("geid")) : NaN;
          const geid = hasDraw ? 200 + draw * 10 :
            (Number.isFinite(geidParam) ? geidParam :
              (hasFrame ? 120 + frameParam * 10 : 120));
          const frame = hasDraw ? draw :
            (hasFrame ? frameParam : geid % 4);
          sendJson(res, {
            imageSrc: frameSvg(geid, frame),
            geid,
            frame,
            width: 320,
            height: 180,
          });
          return;
        }
        res.writeHead(404, corsHeaders("text/plain"));
        res.end("not found");
      });

      server.on("error", () => resolve(null));
      server.listen(#, "127.0.0.1", () => {
        resolve({
          pid: 0,
          terminateProc: function() { server.close(); },
          runningProc: function() { return server.listening; },
        });
      });
    }))
  """.}

  proc startStandInPlayer*(tracePath: string; port: int):
      PlatformFuture[VisualReplayPlayerProcess] =
    ## The `vrsReady` player: the fixed-answer server on `port`.
    startStandInPlayerJs(port)

  proc visualReplayStandInFromEnvironment*(): VisualReplayStandIn =
    ## The stand-in the environment names (`VisualReplayStandInVariable`).
    parseVisualReplayStandIn($processEnvValue(cstring(VisualReplayStandInVariable)))

  proc visualReplayPlayerDepsForHost*(): VisualReplayPlayerDeps =
    ## The host's player: the production one, unless the environment names
    ## a stand-in.
    withVisualReplayStandIn(defaultVisualReplayPlayerDeps(),
                            visualReplayStandInFromEnvironment(),
                            startStandInPlayer)
