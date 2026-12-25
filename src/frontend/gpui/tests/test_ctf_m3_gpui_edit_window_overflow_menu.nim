## CTF-M3 slice 4e, GPUI: in an Edit window the caption strip's `+N` menu
## lists the tabs its chip hides, counting the editor's own tab (manager
## decision D91) as the strip does.
##
## While an Agent Harbor session's tab is open in an Edit window, the strip
## starts with the editor's tab (`stripTabsOf`'s `editorTitle`, the window's
## `stripEditorTitle`). The fit's `hiddenTabs` index THAT strip, so the menu
## must be built from it too. Built from the strip without the editor's tab,
## every entry shows the label of the tab after the one it opens and the
## last hidden tab has no entry. The terminal's twin is
## `tui/tests/test_ctf_m3_tui_overflow_menu_counts_editor_tab.nim`.
##
## Through the SHIPPED `codetracer-gpui --edit`'s window plan
## (`--report-window-plan --window-ops=…`: the window's own root builder and
## pointer handlers). An Edit window gets session tabs only from the Agent
## Harbor server it follows (no op or fixture opens one), so the server is a
## private, real `ah server` (nim-agent-harbor's `testing/real_server`) with
## `Sessions` sessions created through its REST API, named to the plan run
## with `--follow-agent-harbor`, as
## `test_ctf_m3_gpui_edit_window_follows_agent_harbor.nim` does. A plan run
## reads no user configuration, so the strip is under the default
## `sessionsBarOverflow` (`rows`), where the chip ends the last of the
## window's three rows: a narrow window makes it appear.
##
## The ops: every session opened from the item's list (`ah:item`,
## `ctx:<label>`), the editor's tab pressed (`tab:0`) in a wide window where
## every tab is drawn, then the window narrowed (`resize:`) so the strip's
## tail hides behind the chip, then the chip pressed where the plan drew it
## (`press:`/`release:`). The strip's full order is read from the wide
## window's plan, the drawn tabs and the menu's entries from the narrow
## one's. No mocks. When no `ah` binary is available the case is skipped
## with the reason printed.
##
## Falsifying mutation: build the menu in `main.toggleOverflowMenu` from
## `stripTabsOf(gWelcomeTabs)` without `editorTitle`; the menu has one entry
## fewer than the chip counts and its labels are the next tabs'.

import std/[json, os, osproc, sequtils, streams, strtabs, strutils, tempfiles,
            unittest]
import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agent_harbor/testing/server_launch
import ./gpui_child_env

const
  WideW = 1440
    ## Every tab of the strip drawn (on the line or on rows): the strip's
    ## order is read here.
  NarrowW = 640
    ## Three tabs to a row, three rows, the last ending in the chip: the
    ## strip's tail hides behind it.
  H = 900
  Sessions = 12
  ApiKey = "codetracer-gpui-edit-overflow-key"
  EditorFile = "main.nim"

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
  ## A folder the Edit window opens: one source file, so the editor's tab
  ## is called by its name.
  result = createTempDir("ctf-m3-gpui-edit-overflow-project-", "")
  writeFile(result / EditorFile, "echo \"hello\"\n")

proc editWindow(folder, ops, baseUrl: string): JsonNode =
  ## The shipped binary's Edit window plan over `folder` after `ops`,
  ## following the server at `baseUrl` and nothing else: its own state,
  ## configuration and `AH_HOME` directories, so neither this host's Agent
  ## Harbor daemon nor the developer's configuration is reached. The run
  ## must succeed.
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let state = createTempDir("ctf-m3-gpui-edit-overflow-", "")
  defer: removeDir(state)
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  createDir(state / "ah-home")
  env["AH_HOME"] = state / "ah-home"
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env["CODETRACER_TUI_LAYOUT_DIR"] = state
  env["XDG_STATE_HOME"] = state
  env["XDG_CONFIG_HOME"] = state / "config"
  env["XDG_DATA_HOME"] = state / "data"
  env["CODETRACER_HOME"] = state / "ct-home"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  env["CODETRACER_AGENT_HARBOR_URL"] = baseUrl
  env["CODETRACER_AGENT_HARBOR_API_KEY"] = ApiKey
  let args = @["--edit", "--report-window-plan",
               "--width=" & $WideW, "--height=" & $H,
               "--follow-agent-harbor", "--window-ops=" & ops, folder]
  let errFile = genTempPath("ctf-m3-gpui-edit-overflow-", ".err")
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin] & args,
    env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  let err = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  checkpoint("ops " & ops & ": " & err)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & err)
    raise newException(IOError, "the plan run failed: " & ops)
  parseJson(output)

proc attr(n: JsonNode; name: string): string =
  if n{"attributes"}.kind == JObject: n["attributes"]{name}.getStr else: ""

proc has(n: JsonNode; name: string): bool =
  n{"attributes"}.kind == JObject and n["attributes"].hasKey(name)

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  if plan.has(attribute): result.add plan
  for c in plan{"children"}.getElems:
    result.add nodesWith(c, attribute)

proc px(n: JsonNode; names: varargs[string]): int =
  ## An absolutely placed box's style in pixels (the plan spells a size as
  ## the shim's `w` / `h`), the first of `names` it carries; -1 for none.
  for name in names:
    let v = n{"styles"}{name}.getStr
    if v.endsWith("px"):
      return parseInt(v[0 ..< v.len - 2])
  -1

proc tabTitles(plan: JsonNode): seq[string] =
  ## The caption strip's drawn tabs, in the order the plan holds them.
  for n in plan.nodesWith("data-ct-session-tab"):
    result.add n.attr("data-ct-session-tab")

suite "CTF-M3 4e GPUI, Edit window: the +N menu counts the editor's tab":
  test "each entry is the hidden strip tab's, the last hidden tab included":
    needsServer:
      let server = startServer(serverBin, ApiKey)
      defer: server.stop()
      gitRepo(server.root / "repo")
      let creator = newHarborClient(server.baseUrl, nativeTransport(),
                                    apiKeyAuth(ApiKey))
      for i in 0 ..< Sessions:
        discard creator.createTask(probeTask(server.root / "repo",
                                             "overflow probe " & $i))
      let folder = project()
      defer: removeDir(folder)
      let waited = "ah:wait:" & $Sessions

      # The session list's entries: what `ctx:` chooses to open each one.
      let list = editWindow(folder, waited & ",ah:item", server.baseUrl)
      var labels: seq[string]
      for n in list.nodesWith("data-ct-context-entry"):
        labels.add n.attr("data-ct-context-entry")
      check labels.len == Sessions
      # An op list is split at commas and an op at colons.
      check labels.allIt(',' notin it and ':' notin it)
      if labels.len == Sessions and labels.allIt(',' notin it and ':' notin it):
        var opened = waited
        for label in labels:
          opened.add ",ah:item,ctx:" & label
        opened.add ",tab:0"

        # Wide: every tab drawn, the editor's first and shown.
        let wide = editWindow(folder, opened, server.baseUrl)
        let strip = wide.tabTitles
        check strip.len == Sessions + 1
        check strip.deduplicate.len == strip.len
        if strip.len > 0:
          check strip[0] == EditorFile
        check wide.nodesWith("data-ct-session-tab-more").len == 0

        # Narrow: the tail behind the chip.
        let narrowed = opened & ",resize:" & $NarrowW & ":" & $H
        let narrow = editWindow(folder, narrowed, server.baseUrl)
        let chips = narrow.nodesWith("data-ct-session-tab-more")
        check chips.len == 1
        if strip.len == Sessions + 1 and chips.len == 1:
          let drawn = narrow.tabTitles
          var hidden: seq[int]
          for i, t in strip:
            if t notin drawn: hidden.add i
          check hidden.len > 0
          check $hidden.len == chips[0].attr("data-ct-session-tab-more")
          # The precondition that makes an off-by-one menu lose an entry:
          # the strip's last tab is behind the chip.
          check strip.high in hidden
          let chip = chips[0]
          let x = chip.px("left") + max(1, chip.px("w", "width")) div 2
          let y = chip.px("top") + max(1, chip.px("h", "height")) div 2
          check chip.px("left") >= 0 and chip.px("top") >= 0

          # The chip pressed where it is drawn, as the user presses it.
          let pressed = editWindow(folder, narrowed & ",press:" & $x & ":" &
            $y & ",release:" & $x & ":" & $y, server.baseUrl)
          let menus = pressed.nodesWith("data-ct-context-menu")
          check menus.len == 1
          if menus.len == 1:
            check menus[0].attr("data-ct-context-menu") ==
                  "session-tabs-overflow"
          var entries: seq[string]
          for n in pressed.nodesWith("data-ct-context-entry"):
            entries.add n.attr("data-ct-context-entry")
          # One entry per hidden tab, in strip order, each called by the
          # label of the tab it opens. Off by one, the strip's last label
          # still ends the list (on the entry that opens the tab before
          # it): what goes missing is an entry, and the first hidden tab's
          # label, so those are what is pinned.
          check entries.len == hidden.len
          for k, i in hidden:
            checkpoint "hidden strip tab " & $i
            if k < entries.len:
              check entries[k] == strip[i]
          check hidden.len > 0 and entries.len > 0 and
                entries[0] == strip[hidden[0]]
          check EditorFile notin entries
