## CTF-M3: the GPUI Edit window follows Agent Harbor with no recording open.
##
## `ct edit --ui=gpui <folder>` is the window an operator opens to manage
## Agent Harbor sessions beside their project; until now it never followed a
## server, because the window created its Agent Harbor source only on the
## replay path, after the Edit window had already taken over. The Edit window
## now follows the same server the replay window follows, chosen the same way
## (`CODETRACER_AGENT_HARBOR_URL`, the configuration's `agentHarbor.baseUrl`,
## the local daemon's published endpoint), and with none found draws nothing
## of Agent Harbor.
##
## Through the SHIPPED `codetracer-gpui --edit`'s window plan
## (`--report-window-plan --window-ops=…`: the window's own root builder, its
## own pointer handlers). A plan run follows no server unless a test names
## one explicitly with `--follow-agent-harbor` (then exactly that one, never
## the configuration's or the local daemon's; with none named the run is
## refused), so no other plan suite ever reaches one. The
## ops: `ah:wait:<n>` ticks the window's source as its loop does until the
## server lists `n` sessions; `ah:item` presses the caption bar's Agent Harbor
## item; `ctx:<label>` chooses an entry of the session list it opens;
## `tab-close:<i>` presses strip tab `i`'s close control.
##
## The server is a private, real `ah server` (nim-agent-harbor's
## `testing/real_server`) with two sessions created through its REST API; no
## mocks. The window's `AH_HOME` is an empty directory of the case's own and
## its configuration home another, so it can find neither this host's Agent
## Harbor daemon nor the developer's configuration. When no `ah` binary is
## available the server cases are skipped with the reason printed.

import std/[json, monotimes, nativesockets, net, os, osproc, sequtils, streams,
            strtabs, strutils, tempfiles, times, unittest]
import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agent_harbor/testing/server_launch
import ./gpui_child_env

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  ExpectedAssertions = 31
    ## Measured (2026-12-24): the `ck`s the four cases run with a server.
  W = 1440
  H = 900
  ApiKey = "codetracer-gpui-edit-follows-key"
  EditorFile = "main.nim"
  Marker = "ZqUnsavedMarker"
    ## Typed into the editor and never saved: it must still be there after
    ## an Agent Harbor tab opened over the editor and closed again.
  PromptRunS = 20.0
    ## How long a plan run may take while the server never answers: the
    ## window must not wait for it (a read that hung would hold the run to
    ## the child's ceiling).

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                     repo.parentDir / "isonim-gpui/rust/target/debug")
let serverBin = serverBinary()

template needsServer(body: untyped) =
  if serverBin.len == 0:
    echo "SKIPPED: no Agent Harbor server binary: `ah` is not on PATH and " &
      "AH_SERVER_BIN is unset"
    skip()
  else:
    body

proc gitRepo(dir: string) =
  createDir(dir)
  doAssert execShellCmd("git init -q -b main " & quoteShell(dir) &
    " && git -C " & quoteShell(dir) &
    " -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m i") == 0

proc project(): string =
  ## A folder the Edit window opens: one source file.
  result = createTempDir("ctf-m3-gpui-edit-project-", "")
  writeFile(result / EditorFile, "echo \"hello\"\n")

proc runEditWindow(folder, ops, baseUrl: string; follow = true;
                   configText = "";
                   daemonPid = ""): tuple[rc: int; output, err: string] =
  ## The shipped binary's Edit window plan over `folder` after `ops`, asked
  ## to follow (`follow`) the server at `baseUrl` ("" names none). Its own
  ## configuration home holds `configText` as the user's configuration and
  ## its `AH_HOME` the daemon PID file `daemonPid`, when given: what a run
  ## must never fall back to.
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let state = createTempDir("ctf-m3-gpui-edit-ah-", "")
  defer: removeDir(state)
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  # Only the server this case names, if any: never one the caller's
  # environment, configuration or local daemon would name.
  env.del("CODETRACER_AGENT_HARBOR_URL")
  env.del("CODETRACER_AGENT_HARBOR_API_KEY")
  createDir(state / "ah-home")
  env["AH_HOME"] = state / "ah-home"
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env["CODETRACER_TUI_LAYOUT_DIR"] = state
  env["XDG_STATE_HOME"] = state
  env["XDG_CONFIG_HOME"] = state / "config"
  env["XDG_DATA_HOME"] = state / "data"
  env["CODETRACER_HOME"] = state / "ct-home"
  # The window's gesture trace on stderr: what each op did, for a failure.
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  if configText.len > 0:
    createDir(state / "ct-home" / "config")
    writeFile(state / "ct-home" / "config" / ".config.yaml", configText)
  if daemonPid.len > 0:
    writeFile(state / "ah-home" / "server.pid", daemonPid)
  if baseUrl.len > 0:
    env["CODETRACER_AGENT_HARBOR_URL"] = baseUrl
    env["CODETRACER_AGENT_HARBOR_API_KEY"] = ApiKey
  var args = @["--edit", "--report-window-plan",
               "--width=" & $W, "--height=" & $H]
  if follow:
    args.add "--follow-agent-harbor"
  if ops.len > 0:
    args.add "--window-ops=" & ops
  args.add folder
  let errFile = genTempPath("ctf-m3-gpui-edit-ah-", ".err")
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin] & args,
    env = env, options = {})
  result.output = p.outputStream.readAll()
  result.rc = p.waitForExit()
  p.close()
  result.err = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)

proc editWindow(folder, ops, baseUrl: string; follow = true): JsonNode =
  ## The Edit window's plan over `folder` after `ops`, following the server
  ## at `baseUrl`; the run must succeed.
  let run = runEditWindow(folder, ops, baseUrl, follow)
  checkpoint("ops " & ops & ": " & run.err)
  if run.rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(run.rc) & ": " & run.err)
    raise newException(IOError, "the plan run failed: " & ops)
  parseJson(run.output)

proc attr(n: JsonNode; name: string): string =
  if n{"attributes"}.kind == JObject: n["attributes"]{name}.getStr else: ""

proc has(n: JsonNode; name: string): bool =
  n{"attributes"}.kind == JObject and n["attributes"].hasKey(name)

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  if plan.has(attribute): result.add plan
  for c in plan{"children"}.getElems:
    result.add nodesWith(c, attribute)

proc textOf(n: JsonNode): string =
  if n.isNil: return ""
  if n{"kind"}.getStr == "TextNode": return n{"text"}.getStr
  for c in n{"children"}.getElems: result.add textOf(c)

proc editorText(plan: JsonNode): string =
  ## Everything the editor pane draws, as text.
  for n in plan.nodesWith("data-ct-pane"):
    if n.attr("data-ct-pane") == "editor": result.add textOf(n)

proc sessionTabs(plan: JsonNode): seq[(string, bool)] =
  ## The caption strip's tabs: each one's title and whether it is active.
  for n in plan.nodesWith("data-ct-session-tab"):
    result.add (n.attr("data-ct-session-tab"),
                n.attr("data-ct-tab-active") == "true")

suite "CTF-M3: the GPUI Edit window follows Agent Harbor with no recording":
  test "the item, the session list, a session's tab, and back to the editor":
    needsServer:
      let server = startServer(serverBin, ApiKey)
      defer: server.stop()
      gitRepo(server.root / "repo")
      let creator = newHarborClient(server.baseUrl, nativeTransport(),
                                    apiKeyAuth(ApiKey))
      for i in 0 ..< 2:
        discard creator.createTask(probeTask(server.root / "repo",
                                             "edit window probe " & $i))
      let folder = project()
      defer: removeDir(folder)

      # The caption bar's item says how many sessions are listed.
      let listed = editWindow(folder, "ah:wait:2", server.baseUrl)
      let items = listed.nodesWith("data-ct-agent-harbor-item")
      ck items.len == 1
      if items.len == 1:
        ck "2" in items[0].attr("data-ct-agent-harbor-item")
      # Nothing is opened until the operator opens it.
      ck listed.nodesWith("data-ct-agent-harbor-tab").len == 0

      # The item opens the session list, one entry per listed session.
      let menu = editWindow(folder, "ah:wait:2,ah:item", server.baseUrl)
      let entries = menu.nodesWith("data-ct-context-entry")
      ck entries.len == 2
      if entries.len == 2:
        let label = entries[0].attr("data-ct-context-entry")

        # Choosing one opens its tab and shows it; the editor's own tab
        # (D91) is in the strip, so the editor stays one press away.
        let opened = editWindow(folder, "ah:wait:2,ah:item,ctx:" & label,
                                server.baseUrl)
        ck opened.nodesWith("data-ct-agent-harbor-tab").len == 1
        let tabs = opened.sessionTabs
        ck tabs.len == 2
        if tabs.len == 2:
          ck tabs[0] == (EditorFile, false)
          ck tabs[1][1]
        ck opened.nodesWith("data-ct-pane").filterIt(
          it.attr("data-ct-pane") == "editor").len == 0

        # Closing it returns to the editor: no session is shown, and the
        # editor is drawn again.
        let closed = editWindow(folder,
          "ah:wait:2,ah:item,ctx:" & label & ",tab-close:1", server.baseUrl)
        ck closed.nodesWith("data-ct-agent-harbor-tab").len == 0
        ck closed.sessionTabs.filterIt(it[0] != EditorFile).len == 0
        ck closed.nodesWith("data-ct-pane").filterIt(
          it.attr("data-ct-pane") == "editor").len == 1

        # The editor comes back with its unsaved edits as they were: typed
        # before the session's tab opened over it, never saved. Without the
        # typing the marker is nowhere (it is not the fixture's).
        ck Marker notin closed.editorText
        let edited = editWindow(folder, "type:" & Marker &
          ",ah:wait:2,ah:item,ctx:" & label & ",tab-close:1", server.baseUrl)
        ck Marker in edited.editorText
        ck edited.nodesWith("data-ct-agent-harbor-tab").len == 0

        # The editor's own tab is in the strip while the session's is open,
        # and pressing it shows the editor, edits intact, the session's tab
        # kept.
        let back = editWindow(folder, "type:" & Marker &
          ",ah:wait:2,ah:item,ctx:" & label & ",tab:0", server.baseUrl)
        ck back.nodesWith("data-ct-agent-harbor-tab").len == 0
        ck Marker in back.editorText
        let backTabs = back.sessionTabs
        ck backTabs.len == 2
        if backTabs.len == 2:
          ck backTabs[0] == (EditorFile, true)
          ck not backTabs[1][1]

  test "the window draws and is edited in while the server never answers":
    # A loopback listener that takes the connection and never answers: the
    # source's first read waits on it for as long as the run lasts.
    let silent = newSocket()
    defer: silent.close()
    silent.setSockOpt(OptReuseAddr, true)
    silent.bindAddr(Port(0), "127.0.0.1")
    silent.listen()
    let port = silent.getLocalAddr()[1]
    let folder = project()
    defer: removeDir(folder)
    let started = getMonoTime()
    let plan = editWindow(folder, "type:" & Marker,
                          "http://127.0.0.1:" & $port)
    let took = (getMonoTime() - started).inMilliseconds.float / 1000.0
    checkpoint("the plan run took " & $took & " s")
    ck took < PromptRunS
    ck Marker in plan.editorText
    ck plan.nodesWith("data-ct-agent-harbor-tab").len == 0
    ck plan.sessionTabs.len == 0

  test "a plan run follows only a server its caller names, or is refused":
    # A configuration that names a server and a daemon that published one:
    # neither is ever used by a plan run. Named nowhere else, the run is
    # refused, and says why.
    let folder = project()
    defer: removeDir(folder)
    let refused = runEditWindow(folder, "", "", follow = true,
      configText = "agentHarbor:\n  baseUrl: http://127.0.0.1:9\n",
      daemonPid = "{\"pid\": 1, \"port\": 9}\n")
    ck refused.rc == 2
    ck "no server is named" in refused.err
    ck refused.output.len == 0

  test "with no server, nothing of Agent Harbor is drawn":
    let folder = project()
    defer: removeDir(folder)
    # A plan run asked to follow nothing contacts nothing, as a window that
    # finds no server draws nothing of Agent Harbor.
    let plan = editWindow(folder, "", "", follow = false)
    ck plan.nodesWith("data-ct-agent-harbor-item").len == 0
    ck plan.nodesWith("data-ct-agent-harbor-tab").len == 0
    ck plan.sessionTabs.len == 0
    # The editor is what the window shows.
    ck plan.nodesWith("data-ct-pane").filterIt(
      it.attr("data-ct-pane") == "editor").len == 1

  test "assertion count":
    if ExpectedAssertions > 0:
      check CHECKS == ExpectedAssertions
    echo "CHECKS: ", CHECKS
