## codetracer/docs/book-isonim -- thin SSG entry.

when defined(js):
  {.error: "build.nim is a C-target (SSG) entry; not for the JS target".}

import std/[os, strutils]
import docs_scaffold
import core/base_path
import ./docs_config
import ./theme_tokens
import ./redirects

const legacySummaryPath = "../book/src/SUMMARY.md"
const basePathEnvVar* = "CT_DOCS_BASE_PATH"

proc routePathForHtml(publicDir, htmlPath: string): string =
  let rel = htmlPath.relativePath(publicDir).replace('\\', '/')
  if rel == "index.html":
    return "/"
  if rel.endsWith("/index.html"):
    return "/" & rel[0 ..< rel.len - "/index.html".len]
  "/" & rel

proc pruneNonPublicAssetDocs(publicDir: string) =
  ## Removes contributor-only README files copied from `static/` so internal
  ## asset-capture notes never ship into the published site output.
  let assetsDir = publicDir / "assets"
  if not dirExists(assetsDir): return
  var toRemove: seq[string] = @[]
  for path in walkDirRec(assetsDir, yieldFilter = {pcFile}):
    if extractFilename(path).toLowerAscii == "readme.md":
      toRemove.add path
  for path in toRemove:
    removeFile(path)

proc appendBookCssOverrides(publicDir: string) =
  ## Appends `bookCssOverrides` AFTER `isonim-docs`'s base stylesheet so
  ## responsive mobile/desktop layout and media rules win the CSS cascade.
  let assetsDir = publicDir / "assets"
  if not dirExists(assetsDir): return
  for kind, path in walkDir(assetsDir):
    if kind != pcFile: continue
    let name = extractFilename(path)
    if name == "style.css" or (name.startsWith("style.") and name.endsWith(".css")):
      let raw = readFile(path)
      if "/* CodeTracer book layout" notin raw:
        writeFile(path, raw & "\n" & bookCssOverrides)

proc polishBuiltHtmlTree(publicDir: string) =
  for path in walkDirRec(publicDir, yieldFilter = {pcFile}):
    if not path.endsWith(".html"): continue
    let raw = readFile(path)
    if isRedirectStub(raw): continue
    let route = routePathForHtml(publicDir, path)
    let polished = polishRenderedHtml(raw, route)
    if polished != raw:
      writeFile(path, polished)

proc writeCompactLlmsTxt(publicDir, channelBase: string) =
  ## Emits a compact, llmstxt.org-compliant `/llms.txt` (< 2,500 tokens / 10,000 chars)
  ## with canonical install, verified CLI cheatsheet, critical disambiguations,
  ## and annotated links to each top-level section entry plus `/llms-full.txt`.
  let origin = docsSiteOrigin & channelBase
  let body = """# CodeTracer

> Time-travel debugger supporting record-once, replay-anywhere debugging, Omniscience inline Flow overlays, Edit Mode & Hot Code Reloading, Terminal Output Replay, Visual Replay, LiveDiff code review, and headless MCP trace querying.

## Install and Start

```sh
# Linux and macOS installer
curl -fsSL https://get.codetracer.com/sh | sh

# Verify installation and readiness
ct version
ct doctor python
ct doctor terminal

# Record and open in the Desktop GUI or Terminal UI
ct record -o ./my-trace -- ./target/debug/my_app --flag
ct replay --trace-folder=./my-trace
ct replay --ui=tui --trace-folder=./my-trace
```

## Canonical CLI Cheatsheet

- `ct record [options] <program> [-- <program-args>]`: Record execution (`--lang`, `-o`/`--output-folder`, `--backend mcr|rr|ttd`, `--server`, `--portable`, `--use-interpose`, `--upload`, `--with-diff`).
- `ct run [--ui=gui|electron|gpui|tui|webui] <program> [args]`: Record and immediately open in the selected UI front-end (`--ui` precedes `<program>`).
- `ct replay [--trace-folder=<DIR> | --id=<UUIDv7> | <pattern>] [--ui=gui|electron|gpui|tui|webui]`: Replay a recorded trace.
- `ct host --trace-path=<PATH> [--port <N>] [--bind <ADDR>]`: Serve a recording over HTTP to a browser tab.
- `ct trace extract-gfx -o <dir> <trace>` / `ct trace export --portable -o <out> <trace>`: Post-process `.ct` trace containers.
- `ct review collect (--repo <DIR> --diff <BASE..HEAD> | --diff-file <PATH>) --recordings <DIR> -o <DIR>`: Build a LiveDiff review dataset.
- `ct review <PATH>`: Open a LiveDiff review dataset in the Desktop GUI (`ct review inspect <PATH>` for native `rr` datasets only).
- `ct test discover --workspace <DIR>` / `ct test run --workspace <DIR>` / `ct test verify (--staged|--worktree|--commit <rev>)`: Workspace testing and content-bound test certificates.
- `ct test --incremental --language <python|ruby|native> --program <path>`: Trace-based incremental test selection.
- `session-manager trace mcp [--tools <list>]`: Start the stdio JSON-RPC 2.0 MCP server (`get_recording_digest`, `get_failure_path`, `get_value_origin`, `resolve_variable_step`, `exec_script`, boundary-session tools).
- `session-manager trace origin <trace> --variable <NAME>` / `session-manager trace exec --script <file.py> <trace>`: Run headless value-origin or Python replay-script queries.

## Critical Disambiguations

- **Program flags after `--`:** Place `ct record` options before `--` and target program flags after `--`.
- **`session-manager` vs `ct`:** Headless MCP (`trace mcp`), `trace origin`, and `trace exec` are subcommands of the installed `session-manager` binary; `ct trace` implements `extract-gfx`, `export`, and `omniscient-prep`.
- **`--portable` scope:** Supported on native MCR and `rr` recordings; refused by source-level recorders (e.g. Python).
- **Recording OS vs Replay OS:** Portable `.ct` traces replay on Linux, macOS, and Windows. Python, Ruby, PHP, Elixir, Go, and `rr` native recording target Linux (or containers/SSH); Browser JS/TS and WASM record cross-platform; native recording defaults to MCR (`--backend mcr`), with opt-in `rr` on Linux and `ttd` (Administrator shell + MSVC+PDB) on Windows.
- **Local LiveDiff vs Cloud API:** `ct review` reads local `review.json` directories offline today; `https://api.codetracer.com/v1` documents the preview Cloud Service API for the upcoming CodeTracer Browser Extension.

## Documentation Sections

- [Get Started](""" & origin & """/get_started.md): Choose Desktop GUI, Terminal UI, Web UI, or headless MCP; install CodeTracer; run the 2-minute quickstart; check supported languages and troubleshooting.
- [Core Debugging](""" & origin & """/core_debugging.md): Recording projects/containers, time-travel navigation, Omniscience & Flow, variables & memory, Call Trace, Value Origin Tracking, Tracepoints, terminal setup, and incremental testing.
- [Live Replay](""" & origin & """/live_replay.md): Edit Mode (`.codetracer/build.yaml`) & Reprobuild Hot Code Reloading, Terminal Output 2-row 3-scrubber & Cell History, Visual Replay (1 FPS Live Preview, Pixel Pick, Shader Debug), Live HTTP Requests, Browser JS/TS, and Multi-Process sessions.
- [LiveDiff](""" & origin & """/live_diff.md): Collecting and reading LiveDiff reviews, CodeTracer Browser Extension, calm headless-first AI Agent Activity workflow, MCP integration, and current scope limits.
- [Languages](""" & origin & """/languages.md): Mainstream guides (Python, JavaScript/TypeScript, Rust, C/C++, Go, Ruby, Nim, PHP, Elixir, WebAssembly) plus Smart Contracts & ZK (Noir, Solidity, Cairo, Move, Solana, Stylus, Circom, Sway, Aiken, Cadence, Leo, Miden, PolkaVM, Tolk).
- [Reference](""" & origin & """/reference.md): Complete `ct` CLI, Recorder CLIs, JSON-RPC / MCP API, LiveDiff REST API, Trace Format & Python SDK, Configuration files & env vars, Keyboard Shortcuts, Origin Kinds, Watchpoints, Plugins, and Glossary.

## Optional

- [Complete Documentation Corpus (llms-full.txt)](""" & origin & """/llms-full.txt): Single-file full-text Markdown reference of every page on this site.
"""
  writeFile(publicDir / "llms.txt", body)

when isMainModule:
  let channelBase = normalizeBasePath(getEnv(basePathEnvVar))
  let n = buildDocsSite(bookDocsConfig(channelBase),
                        docsTokensCss = bookDocsTokensCss(),
                        clientEntry = "src/main.nim",
                        manifest = bookManifest("content"))
  pruneNonPublicAssetDocs("public")
  appendBookCssOverrides("public")
  polishBuiltHtmlTree("public")
  writeCompactLlmsTxt("public", channelBase)
  let stubs = generateRedirects("public", legacySummaryPath, channelBase)
  echo "SSG: rendered ", n, " static pages into ./public/",
    (if channelBase.len > 0: " (hosted under " & channelBase & ")" else: "")
  echo "SSG: emitted ", stubs.legacy, " legacy-URL + ", stubs.moved,
    " moved-route redirect stubs + _redirects into ./public/"
