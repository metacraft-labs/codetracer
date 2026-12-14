## Headless regression tests for the New Trace tab and caption chrome contract.
##
## The runtime code that creates a new trace tab lives in the JS/Electron
## frontend and is coupled to DOM and GoldenLayout objects, so this test keeps
## the guard headless by checking the production source contract that the
## Electron path must satisfy:
##
## - createNewSession creates an empty welcome-screen session, not a blank
##   non-trace session.
## - createNewSession inherits the current menu model so the welcome tab keeps
##   the CodeTracer icon/menu instead of rendering a chrome-less blank bar.
## - createNewSession initializes the shared caption chrome components for the
##   newly-active session.
## - switchSession routes empty welcome sessions through initLayout so the
##   welcome surface and shared chrome are mounted.
## - initLayout installs shared chrome renderers before taking the welcome
##   screen early return.
## - the welcome-screen channel reaches ``ui_js.onWelcomeScreen``, the handler
##   of the welcome screen a LAUNCH opens on, and that handler runs
##   ``session_switch.ensureLaunchCaptionModel`` unconditionally, before its
##   first layout (issue #884). What the helper builds is RUN, not grepped, in
##   ``frontend/tests/launch_welcome_caption_model_test.nim`` (``renderer-dom``).
## - switchSession fills the debug toolbar's host for the target tab, and the
##   toolbar's replay routes read the tab on screen when they are dispatched
##   rather than capturing one. That the routes then really reach the tab on
##   screen is RUN, not grepped, in ``frontend/tests/
##   debug_toolbar_follows_active_tab_test.nim`` (the ``renderer-dom`` lane).
##
## The rendered DOM shape for the menu/debug/controls hosts is covered in
## ``views/isonim_views_test.nim``.  Together these tests catch the regressions
## where clicking "+" / "New Trace" produced a blank screen and the caption bar
## lost the CodeTracer menu, omnibox, or debug toolbar hosts.
##
## One contract here is *not* a source contract: the edit-mode layout
## sanitiser is JavaScript (``index/layout_config_repair.nim``), so it is
## executed for real in the ``nim js`` suite at the top of the file, and the
## native suite only asserts what a native run can — which panels edit mode
## declares hidden, and that the production call sites route through that
## module.  It used to grep the sanitiser's implementation text out of
## ``index/config.nim``, which broke the moment issue #608 moved that text
## without changing what it does.

import std/[algorithm, sequtils, strutils, unittest]

# ISSUE #735. The welcome screen's start-option enum and the two arms' HANDLED
# sets, so the `case` in the renderer can be checked against them instead of
# being trusted. See "the desktop start-option arms and DesktopHandledStart
# Options name the same keys" below, and the paragraph in
# `GUI/Welcome-And-Sessions/Welcome-Screen.md` §"The invariant" that this
# replaces.
import viewmodels/welcome_screen_vm

const
  SessionSwitchPath = "src/frontend/ui/session_switch.nim"
  LayoutPath = "src/frontend/ui/layout.nim"
  RendererPath = "src/frontend/renderer.nim"
  DebugToolbarPath = "src/frontend/ui/debug_toolbar.nim"
  IndexPath = "src/frontend/index.nim"
  IndexTracesPath = "src/frontend/index/traces.nim"
  IndexConfigPath = "src/frontend/index/config.nim"
  ## `editModeHiddenContentIds` MOVED, and this grep did not follow it.
  ##
  ## It was `index/config.nim`'s until `42991d08`, which relocated it beside the
  ## `Content` enum it describes — `index/config.nim` imports `electron_lib`,
  ## which is `{.error.}` under `-d:ctWeb`, so the web build could not ask which
  ## panes edit mode hides without either importing Electron or writing the list
  ## a second time. It also gained an export marker on the way, so the old
  ## literal `proc editModeHiddenContentIds(): seq[int] =` now matches at
  ## NEITHER location.
  FrontendFeaturesPath =
    "src/common/common_types/codetracer_features/frontend.nim"
  UiJsPath = "src/frontend/ui_js.nim"
  WelcomeScreenUiPath = "src/frontend/ui/welcome_screen.nim"
  IndexIpcUtilsPath = "src/frontend/index/ipc_utils.nim"

proc sectionBetween(source, startMarker, endMarker: string): string =
  ## RAISES on a marker it cannot find, and that is the fix rather than a
  ## style preference.
  ##
  ## This used `check` and then carried on with a fallback slice. `check`
  ## expands against the `testStatusIMPL` of the `test` block it is written
  ## in; from a top-level proc there is no such block, so a failed `check`
  ## here did NOT fail the calling test. Measured 2026-09-02: the second
  ## caller below printed
  ##
  ##   Check failed: stop > bodyStart
  ##   stop was -1
  ##
  ## and the case reported `[OK]` anyway, because its own in-block checks then
  ## ran against the fallback slice — the whole rest of the file — and passed.
  ## A grep for a proc body that silently becomes "the entire module" cannot
  ## fail the way the product fails: it went on passing after the proc it was
  ## reading had moved to another file.
  ##
  ## `raise` cannot be swallowed that way: unittest catches it and fails the
  ## case that called this.
  let start = source.find(startMarker)
  if start < 0:
    raise newException(ValueError,
      "sectionBetween: start marker not found: " & startMarker)

  let bodyStart = start + startMarker.len
  if endMarker.len == 0:
    return source[bodyStart .. ^1]

  let stop = source.find(endMarker, bodyStart)
  if stop <= bodyStart:
    raise newException(ValueError,
      "sectionBetween: end marker not found after the start marker: " & endMarker)

  source[bodyStart ..< stop]

proc indexOfRequired(source, needle: string): int =
  result = source.find(needle)
  check result >= 0

when defined(js):
  ## Nim's JavaScript backend does not provide the filesystem reads the source
  ## contracts below need, and the structural caption DOM checks run on this
  ## backend through ``views/isonim_views_test.nim``.  What *can* only run
  ## here is the edit-layout sanitiser itself: it is JavaScript
  ## (``index/layout_config_repair.nim`` is an ``importjs`` body over
  ## ``std/jsffi``), so this is the backend on which its behaviour is real.
  import std/jsffi
  import ../../../../frontend/index/layout_config_repair

  # ``Content`` ordinals, mirrored as literals so this test keeps the
  # dependency-free property of the module under test — the same convention
  # ``layout/layout_config_roundtrip_test.nim`` uses.  Source of truth:
  # ``src/common/common_types/codetracer_features/frontend.nim`` (``Content``).
  # The corresponding *names* are asserted against
  # ``index/config.nim``'s ``editModeHiddenContentIds()`` by the native suite
  # below, which is what keeps these numbers honest.
  const
    ContentTrace = 1
    ContentEditorView = 2
    ContentState = 4
    ContentCalltrace = 6
    ContentFilesystem = 9
    ContentTraceLog = 22
    ContentRetiredCalltraceEditorPanel = 23
    ContentTerminalOutput = 24
    ContentNoInfo = 34
    ContentAgentActivity = 35

    EditModeHiddenContents = @[
      ContentTrace,
      ContentState,
      ContentCalltrace,
      ContentTraceLog,
      ContentRetiredCalltraceEditorPanel,
      ContentTerminalOutput,
      ContentAgentActivity
    ]

  proc component(content: int; title: cstring; componentType: cstring): js =
    js{
      "type": cstring"component",
      "componentType": componentType,
      "componentState": js{"id": 0, "label": title, "content": content},
      "title": title
    }

  proc editorTab(title: cstring): js =
    component(ContentEditorView, title, cstring"editorComponent")

  proc genericTab(content: int; title: cstring): js =
    component(content, title, cstring"genericUiComponent")

  proc stackOf(activeItemIndex: int; children: seq[js]): js =
    js{
      "type": cstring"stack",
      "activeItemIndex": activeItemIndex,
      "content": children
    }

  proc debuggerLayout(): js =
    ## A layout saved by a replay session: an editor stack holding a source
    ## tab next to "CALLS" and "NO SOURCE", a side stack holding the
    ## Filesystem panel next to the debugger-only State panel, and a bottom
    ## stack carrying the remaining replay-only panels.  Every id in
    ## `EditModeHiddenContents` is present on purpose, so the assertions
    ## below cannot pass by asserting the absence of something that was never
    ## there.
    var replayOnly: seq[js] = @[]
    for hiddenContent in EditModeHiddenContents:
      if hiddenContent != ContentState and
          hiddenContent != ContentRetiredCalltraceEditorPanel and
          hiddenContent != ContentTerminalOutput:
        replayOnly.add genericTab(hiddenContent, cstring"REPLAY PANEL")
    js{
      "root": js{
        "type": cstring"row",
        "content": @[
          stackOf(1, @[
            genericTab(ContentFilesystem, cstring"FILES"),
            genericTab(ContentState, cstring"STATE")]),
          stackOf(2, @[
            editorTab(cstring"main.rb"),
            genericTab(ContentRetiredCalltraceEditorPanel, cstring"CALLS"),
            genericTab(ContentNoInfo, cstring"NO SOURCE"),
            genericTab(ContentTerminalOutput, cstring"OUTPUT")]),
          stackOf(0, replayOnly)
        ]
      }
    }

  suite "New Trace session chrome contract":

    test "edit layout sanitizer removes debugger-only panels":
      ## An edit session has no recording behind it, so the panels that only
      ## mean something during replay must not come back when the layout a
      ## replay session saved is reopened in edit mode.
      ##
      ## This used to be asserted by grepping the sanitiser's source text out
      ## of ``index/config.nim``; the implementation moved to
      ## ``index/layout_config_repair.nim`` (issue #608) and the grep failed
      ## while the behaviour was intact.  It is executed here instead, against
      ## the real production module.
      let before = debuggerLayout()
      for hiddenContent in EditModeHiddenContents:
        check layoutContainsContentId(before, hiddenContent)
      check layoutContainsContentId(before, ContentEditorView)

      let sanitized = sanitizeLayoutConfig(
        before, ContentEditorView, EditModeHiddenContents)

      for hiddenContent in EditModeHiddenContents:
        check not layoutContainsContentId(sanitized, hiddenContent)
      # The per-trace editor tabs go too: their `componentState.fullPath`
      # names a source file of whatever program was being debugged.
      check not layoutContainsContentId(sanitized, ContentEditorView)

      # Everything that is not debugger-only survives — the sanitiser must
      # not be "reset the layout" wearing a different name.
      check layoutContainsContentId(sanitized, ContentFilesystem)
      check layoutContainsContentId(sanitized, ContentNoInfo)

      # …and what survives is loadable: issue #608 is a stack whose
      # `activeItemIndex` still points past the tabs that were removed, which
      # GoldenLayout rejects in `Stack.init`.
      check stackActiveItemIndexInRange(sanitized)

    test "replay mode keeps the debugger-only panels the edit mode hides":
      ## The same call with an empty hidden set is the replay-mode save path
      ## (`sanitizeDefaultLayoutJson`).  Asserting both directions is what
      ## makes the test above a statement about the *edit-mode hidden set*
      ## rather than about the sanitiser dropping panels in general.
      let sanitized = sanitizeLayoutConfig(
        debuggerLayout(), ContentEditorView, @[])

      for hiddenContent in EditModeHiddenContents:
        check layoutContainsContentId(sanitized, hiddenContent)
      check not layoutContainsContentId(sanitized, ContentEditorView)
      check stackActiveItemIndexInRange(sanitized)
else:
  proc nimCodeOnly(source: string): string =
    ## `source` with everything that is not Nim CODE blanked to spaces: line
    ## comments (`#`, `##`), block comments (`#[ … ]#`, nested, and the
    ## `##[ … ]##` doc form) and the contents of triple-quoted strings. Every
    ## line break is kept, so line numbers and indentation keep their meaning.
    ## Ordinary string literals are kept, since a contract may name one (a
    ## channel, a menu title).
    ##
    ## This is what makes a scan read CODE: a handler whose comment explains a
    ## call keeps a comment-matching scan satisfied after the call is deleted
    ## (Verification-Harness-Traps.md §4d), and a call parked in a block comment
    ## or a `discard """…"""` keeps a line-matching scan satisfied after it no
    ## longer runs. It is a scanner, not Nim's lexer: it knows `"…"` with `\`
    ## escapes, raw and generalised raw literals (`r"…"`, `cstring"…"`, where
    ## `\` is not an escape and `""` is a quote), `"""…"""`, and `'x'` / `'\x'`
    ## character literals. An ordinary string ends at its line's end at the
    ## latest, so a misread literal cannot swallow the lines after it.
    var i = 0
    var blockDepth = 0
    result = newStringOfCap(source.len)
    template blank(c: char) =
      result.add(if c == '\n': '\n' else: ' ')
    while i < source.len:
      let c = source[i]
      if blockDepth > 0:
        if c == '#' and i + 1 < source.len and source[i + 1] == '[':
          inc blockDepth
          blank(c); blank(source[i + 1]); i += 2
        elif c == ']' and i + 1 < source.len and source[i + 1] == '#':
          dec blockDepth
          blank(c); blank(source[i + 1]); i += 2
        else:
          blank(c); inc i
      elif c == '#':
        if i + 1 < source.len and source[i + 1] == '[':
          blockDepth = 1
          blank(c); blank(source[i + 1]); i += 2
        elif i + 2 < source.len and source[i + 1] == '#' and source[i + 2] == '[':
          blockDepth = 1
          blank(c); blank(source[i + 1]); blank(source[i + 2]); i += 3
        else:
          while i < source.len and source[i] != '\n':
            blank(source[i]); inc i
      elif c == '"' and source.continuesWith("\"\"\"", i):
        result.add "\"\"\""
        i += 3
        while i < source.len and not source.continuesWith("\"\"\"", i):
          blank(source[i]); inc i
        if i < source.len:
          result.add "\"\"\""
          i += 3
      elif c == '"':
        let raw = i > 0 and source[i - 1] in IdentChars
        result.add c
        inc i
        while i < source.len and source[i] != '\n':
          let d = source[i]
          if not raw and d == '\\' and i + 1 < source.len and source[i + 1] != '\n':
            result.add d; result.add source[i + 1]; i += 2
          elif raw and d == '"' and i + 1 < source.len and source[i + 1] == '"':
            result.add "\"\""; i += 2
          elif d == '"':
            result.add d; inc i
            break
          else:
            result.add d; inc i
      elif c == '\'' and i + 2 < source.len and
          (source[i + 2] == '\'' or (source[i + 1] == '\\' and i + 3 < source.len and
                                     source[i + 3] == '\'')):
        let n = (if source[i + 1] == '\\': 4 else: 3)
        result.add source[i ..< i + n]
        i += n
      else:
        result.add c
        inc i

  proc requiredIndex(source, needle: string): int =
    ## The offset of `needle` in `source`, RAISING when it is absent.
    ## `indexOfRequired` above reports a missing needle with a `check` inside a
    ## plain proc, which sets unittest's global status and not the running
    ## test's (Verification-Harness-Traps.md §29), and then returns -1, which
    ## an ordering check `-1 < later` accepts. A raise fails the test that
    ## called it.
    result = source.find(needle)
    if result < 0:
      raise newException(ValueError, "required code not found: " & needle)

  proc topLevelProcLines(code, name: string): seq[string] =
    ## The lines of the top-level definition `proc <name>(` in `code` (already
    ## through `nimCodeOnly`): its header, through the line that ends in `=`
    ## (a header may close its parameter list in column 0, `) =`), then every
    ## line up to the next one that starts in column 0. Bounded by
    ## INDENTATION, not by the name of the proc that follows it, so a helper
    ## inserted after the handler is not read as the handler's code. A forward
    ## declaration (no `=` before the next top-level item) is not the
    ## definition. RAISES unless exactly one definition exists.
    let header = "proc " & name & "("
    let lines = code.splitLines()
    var found = false
    for at, line in lines:
      if not line.startsWith(header):
        continue
      var bodyAt = -1
      for j in at ..< lines.len:
        if j > at and lines[j].len > 0 and lines[j][0] notin Whitespace and
            lines[j][0] != ')':
          break
        if lines[j].strip(leading = false).endsWith("="):
          bodyAt = j + 1
          break
      if bodyAt < 0:
        continue
      if found:
        raise newException(ValueError,
          "more than one top-level definition `" & header & "`")
      found = true
      result = lines[at ..< bodyAt]
      for index in bodyAt ..< lines.len:
        let bodyLine = lines[index]
        if bodyLine.len > 0 and bodyLine[0] notin Whitespace:
          break
        result.add bodyLine
    if not found:
      raise newException(ValueError,
        "no top-level definition `" & header & "`")

  proc ownStatementLine(procLines: seq[string]; prefix: string): int =
    ## The index in `procLines` of the proc's own statement that begins with
    ## `prefix`: a line indented by exactly two spaces, so directly in the
    ## proc's statement list — not under an `if`, `when`, `case`, `for`,
    ## `while`, `block` or `try`, and not in a nested proc. A one-line
    ## `when false: <call>` or `if x: <call>` begins with its keyword and
    ## does not match. RAISES unless exactly one line matches.
    result = -1
    for index, line in procLines:
      if line.startsWith("  " & prefix) and not line.startsWith("   "):
        if result >= 0:
          raise newException(ValueError,
            "more than one statement beginning `" & prefix & "`")
        result = index
    if result < 0:
      raise newException(ValueError,
        "no statement of the proc's own begins `" & prefix & "`")

  proc ipcHandlerNameFor(channel: string): string =
    ## The handler `ui_js.uiIpcHandlers` calls for a channel listed by name:
    ## `toCamelCase("on-" & channel)`, the rule in `types.toCamelCase` (split
    ## on `-`, every token after the first capitalised).
    let tokens = ("on-" & channel).split("-")
    result = tokens[0]
    for token in tokens[1 .. ^1]:
      result.add token.capitalizeAscii

  proc launchWelcomeHandlerLines(): seq[string] =
    ## The code of `ui_js.onWelcomeScreen`, the renderer's handler for the
    ## launch into a welcome screen (`CODETRACER::welcome-screen`), comments
    ## removed, one entry per line.
    topLevelProcLines(nimCodeOnly(readFile(UiJsPath)), "onWelcomeScreen")

  suite "New Trace session chrome contract":

    test "createNewSession creates a welcome-screen session":
      let source = readFile(SessionSwitchPath)
      let body = sectionBetween(source,
        "proc createNewSession*(data: Data) =",
        "proc closeSession*(data: Data, targetIndex: int) =")

      check body.contains("session.startOptions = StartOptions(")
      check body.contains("welcomeScreen: true")
      check body.contains("screen: true")
      check body.contains("trace.isNil") == false

    test "createNewSession initializes shared caption and welcome components":
      let source = readFile(SessionSwitchPath)
      let body = sectionBetween(source,
        "proc createNewSession*(data: Data) =",
        "proc closeSession*(data: Data, targetIndex: int) =")

      # NO DEBUG COMPONENT, because there is none to make. The toolbar became
      # one ViewModel and view for the whole window (`ui/debug_toolbar.nim`):
      # the menu shell creates its host and `switchSession` fills it — see
      # "switchSession fills the debug toolbar host for the target tab".
      let activateIndex = indexOfRequired(body, "data.activeSessionIndex = index")
      let menuIndex = indexOfRequired(body, "discard data.makeMenuComponent()")
      let commandPaletteIndex =
        indexOfRequired(body, "discard data.makeCommandPaletteComponent()")
      let welcomeIndex = indexOfRequired(body, "discard data.makeWelcomeScreenComponent()")
      let restoreIndex =
        indexOfRequired(body, "data.activeSessionIndex = previousActiveSessionIndex")

      check not body.contains("makeDebugComponent")
      check activateIndex < menuIndex
      check activateIndex < commandPaletteIndex
      check activateIndex < welcomeIndex
      check menuIndex < restoreIndex
      check commandPaletteIndex < restoreIndex
      check welcomeIndex < restoreIndex

    test "createNewSession inherits menu state for welcome tab chrome":
      let source = readFile(SessionSwitchPath)
      let body = sectionBetween(source,
        "proc createNewSession*(data: Data) =",
        "proc closeSession*(data: Data, targetIndex: int) =")

      let componentsIndex = indexOfRequired(body, "session.ui = Components(")
      let menuNodeIndex = indexOfRequired(body, "session.ui.menuNode = data.ui.menuNode")
      let launchConfigsIndex =
        indexOfRequired(body, "session.ui.launchConfigs = data.ui.launchConfigs")
      let mappingIndex = indexOfRequired(body, "for content in Content:")

      check componentsIndex < menuNodeIndex
      check menuNodeIndex < mappingIndex
      check componentsIndex < launchConfigsIndex
      check launchConfigsIndex < mappingIndex

    test "switchSession mounts empty welcome sessions through initLayout":
      let source = readFile(SessionSwitchPath)
      let body = sectionBetween(source,
        "proc switchSession*(data: Data, targetIndex: int) =",
        "")

      let branchIndex =
        indexOfRequired(body, "elif session.ui.layout.isNil and session.startOptions.welcomeScreen:")
      let initIndex =
        indexOfRequired(body, "callInitLayoutSafe(session.savedLayoutConfig, targetContainer)")
      let redrawIndex =
        indexOfRequired(body, "data.activeSession.startOptions.welcomeScreen")

      check branchIndex < initIndex
      check initIndex < redrawIndex

    test "switchSession refreshes the global welcome host for welcome tabs":
      let source = readFile(SessionSwitchPath)
      let body = sectionBetween(source,
        "proc switchSession*(data: Data, targetIndex: int) =",
        "")

      let welcomeBranchIndex =
        indexOfRequired(body, "if data.activeSession.startOptions.welcomeScreen:")
      let showWelcomeIndex =
        indexOfRequired(body, "data.ui.welcomeScreen.showWelcomeView()")
      let renderWelcomeIndex =
        indexOfRequired(body, "data.ui.welcomeScreen.requestWelcomeScreenRender()")
      let clearIndex =
        indexOfRequired(body, "welcome_screen.clearIsoNimWelcomeScreen()")

      check welcomeBranchIndex < showWelcomeIndex
      check showWelcomeIndex < renderWelcomeIndex
      check welcomeBranchIndex < clearIndex

    test "trace and edit session entry clear the global welcome host":
      let source = readFile(UiJsPath)
      let helperBody = sectionBetween(source,
        "proc hideWelcomeScreenSurface() =",
        "# ---------------------------------------------------------------------------")
      check helperBody.contains("data.ui.welcomeScreen.resetView()")
      check helperBody.contains("welcome_screen.clearIsoNimWelcomeScreen()")

      let traceLoadedBody = sectionBetween(source,
        "proc onTraceLoaded(",
        "proc onStartShellUi*")
      let traceLoadedClearIndex =
        indexOfRequired(traceLoadedBody, "hideWelcomeScreenSurface()")
      let traceAssignmentIndex =
        indexOfRequired(traceLoadedBody, "data.trace = response.trace")
      check traceLoadedClearIndex < traceAssignmentIndex

      let noTraceBody = sectionBetween(source,
        "proc onNoTrace(",
        "proc invalidPath(")
      check noTraceBody.contains("hideWelcomeScreenSurface()")

    test "the welcome host marks itself shown for the caption bar's height":
      ## The caption bar is 38px over a welcome screen and 34px over panels,
      ## and the stylesheet tells the two apart by `data-welcome-shown` on
      ## `#welcomeScreen` (`shared_widgets.styl`). It used to read the host's
      ## inline `style` from a `:root:has()`, which re-evaluated on every
      ## inline-style write in the document and restyled all of it each time.
      ## The attribute is only as good as the two procs that keep it: set once
      ## the view is in the host, on both of `mountWelcomeScreen`'s paths, and
      ## removed where the host is hidden and emptied. That the selector then
      ## switches the height is RUN, not grepped, by
      ## `storybook/scripts/check-style-invalidation.mjs` (the caption arm).
      let source = readFile(WelcomeScreenUiPath)
      check source.contains(
        "const WelcomeShownAttribute = cstring\"data-welcome-shown\"")
      let mountBody = sectionBetween(source,
        "proc mountWelcomeScreen*() =",
        "proc clearIsoNimWelcomeScreen*() =")
      let setMarker =
        "isonim_dom.setAttribute(container, WelcomeShownAttribute, cstring\"\")"
      let earlyReturnIndex = indexOfRequired(mountBody,
        "welcomeScreenMountedComponentRef == welcomeScreenComponentRef:")
      let earlySetIndex = indexOfRequired(mountBody, setMarker)
      let returnIndex =
        indexOfRequired(mountBody, "      return\n    container.innerHTML")
      check earlyReturnIndex < earlySetIndex
      check earlySetIndex < returnIndex
      let mountIndex =
        indexOfRequired(mountBody, "mountIsoNimWelcomeScreen(container,")
      check mountBody.find(setMarker, mountIndex) > mountIndex

      let clearBody = sectionBetween(source,
        "proc clearIsoNimWelcomeScreen*() =",
        "when not defined(js):")
      let emptyIndex =
        indexOfRequired(clearBody, "container.innerHTML = cstring\"\"")
      let removeIndex = indexOfRequired(clearBody,
        "isonim_dom.removeAttribute(container, WelcomeShownAttribute)")
      check emptyIndex < removeIndex

      let styles =
        readFile("src/frontend/styles/components/shared_widgets.styl")
      check styles.contains("body:has(> #welcomeScreen[data-welcome-shown])")

    test "the welcome loading overlay ends with the welcome surface":
      ## Every tab's welcome surface is drawn from one ViewModel, while the
      ## loading overlay belongs to the tab that started the load. Switching
      ## to a replay tab clears the surface; if the overlay survived that, a
      ## refused load reaching the replay tab would find it and redraw the
      ## welcome screen over the replay. So clearing the surface ends the
      ## overlay in the ViewModel, after the host is emptied, and keeps the
      ## components' observer copy equal to it. A refusal is applied, and the
      ## surface redrawn, only when the ViewModel says it concerns the
      ## welcome surface.
      let source = readFile(WelcomeScreenUiPath)
      let clearBody = sectionBetween(source,
        "proc clearIsoNimWelcomeScreen*() =",
        "when not defined(js):")
      let emptyIndex =
        indexOfRequired(clearBody, "container.innerHTML = cstring\"\"")
      let endIndex = indexOfRequired(clearBody,
        "welcomeScreenVMInstance.applyLoadEvent(loadEnded())")
      let copyIndex = indexOfRequired(clearBody,
        "component.loading = welcomeScreenVMInstance.loading.val")
      check emptyIndex < endIndex
      check endIndex < copyIndex

      let refuseBody = sectionBetween(source,
        "proc refuseWelcomeLoad*(",
        "proc showNewRecordView*(")
      let decideIndex = indexOfRequired(refuseBody,
        "if self.applyWelcomeLoadEvent(")
      let errorIndex = indexOfRequired(refuseBody, "self.loadError = message")
      check decideIndex < errorIndex
      check not refuseBody.contains("self.loading")

      let handlerBody = sectionBetween(readFile(UiJsPath),
        "proc onTraceLoadError*(", "cwarn \"trace-load-error: \"")
      check handlerBody.contains(
        "data.ui.welcomeScreen.refuseWelcomeLoad(errorMsg, response.preserveLoading)")
      check not handlerBody.contains(".loading")

    test "switchSession fills the debug toolbar host for the target tab":
      ## These two cases replace the ones that asserted
      ## `debug.rewireDebugControlsBridgeForActiveSession`, deleted with
      ## `ui/debug.nim` when the toolbar became one ViewModel for the window.
      ## The contract they guarded — the toolbar acts on the tab on screen —
      ## did not go away with the component: a switch still has to put the
      ## toolbar in the target tab's chrome (this case), and its replay
      ## actions still have to reach the target tab's replay (the next).
      let source = readFile(SessionSwitchPath)
      let body = sectionBetween(source,
        "proc switchSession*(data: Data, targetIndex: int) =",
        "")

      let activateIndex =
        indexOfRequired(body, "data.activeSessionIndex = targetIndex")
      let tabBarIndex = indexOfRequired(body, "refreshSessionTabBar()")
      let ensureIndex =
        indexOfRequired(body, "debug_toolbar.ensureDebugToolbar()")
      let redrawIndex =
        indexOfRequired(body, "if not data.activeSession.ui.layout.isNil")

      check activateIndex < ensureIndex
      check tabBarIndex < ensureIndex
      check ensureIndex < redrawIndex

    test "debug toolbar replay routes read the tab on screen when dispatched":
      ## The source half of `frontend/tests/debug_toolbar_follows_active_tab_
      ## test.nim`, which runs the routes against two tabs: here, that no
      ## route is handed a mediator when the routes are built — the window
      ## builds them once, while its first tab is on screen — and that the
      ## mediator they look up is the active tab's.
      let source = readFile(DebugToolbarPath)
      let lookupBody = sectionBetween(source,
        "proc toolbarApiFor*(data: Data): MediatorWithSubscribers =",
        "proc desktopDebugCommands*")
      check lookupBody.contains("data.activeSession")
      check lookupBody.contains("session.viewsApi")

      let commandsBody = sectionBetween(source,
        "proc desktopDebugCommands*(data: Data; store: ReplayDataStore): DebugCommands =",
        "proc settleToolbarTestRun*")
      check commandsBody.count("toolbarApiFor(data)") == 3

      let uiJsSource = readFile(UiJsPath)
      check not uiJsSource.contains("cstring\"debug toolbar api\"")

    test "folder edit mode opens an indexed project file":
      let source = readFile(UiJsPath)
      let body = sectionBetween(source,
        "proc onNoTrace(",
        "configureShortcuts()")

      let filenameFallbackIndex = indexOfRequired(body, "chooseInitialEditPath(")
      let openIndex = indexOfRequired(body, "data.openTab(initialEditPath, ViewSource)")

      check filenameFallbackIndex < openIndex
      check body.contains("let requestedEditPath =")
      check body.contains("$data.startOptions.name")

    test "folder edit mode publishes the selected folder to renderer state":
      ## ISSUE #735 MOVED THE SUBJECT, and this scan had to follow it.
      ##
      ## The two lines below used to sit in `initEditModeForFolder`. "New file"
      ## enters edit mode with NO folder, and rather than write a second copy of
      ## the `no-trace` assembly for that case, `initEditModeForFolder` became a
      ## one-line delegation to `initEditMode(sender, folders: seq[cstring])`,
      ## which the new `onNewFile` calls with `@[]`. So the scan now reads the
      ## proc that holds the lines, and asserts the delegation separately —
      ## without that second check a refactor could leave `initEditMode` correct
      ## and `initEditModeForFolder` pointed somewhere else entirely, and this
      ## case would still pass.
      let indexTracesSource = readFile(IndexTracesPath)
      let initEditBody = sectionBetween(indexTracesSource,
        "proc initEditMode(sender: js; folders: seq[cstring]) {.async.} =",
        "proc initEditModeForFolder")

      check initEditBody.contains("data.startOptions.folder = folder")
      check initEditBody.contains("path: folder")

      let delegationBody = sectionBetween(indexTracesSource,
        "proc initEditModeForFolder(sender: js; folder: cstring) {.async.} =",
        "proc onInitEditMode*")
      check delegationBody.contains("await initEditMode(sender, @[folder])")

      let uiSource = readFile(UiJsPath)
      let noTraceBody = sectionBetween(uiSource,
        "proc onNoTrace(",
        "proc invalidPath(")
      let startOptionsIndex =
        indexOfRequired(noTraceBody, "data.startOptions = response.startOptions")
      let tabRenderIndex =
        indexOfRequired(noTraceBody, "requestSessionTabsRender(data)")
      check startOptionsIndex < tabRenderIndex

    test "edit mode declares every debugger-only panel hidden":
      ## The *names* half of the edit-mode sanitiser contract.  Which panels
      ## count as "debugger-only" is a product decision that can only be read
      ## off `editModeHiddenContentIds()`; the matching *behavioural* half —
      ## that the sanitiser really drops them, and keeps them in replay mode —
      ## runs on the JavaScript backend at the top of this file against the
      ## real `index/layout_config_repair` module.  The two halves are paired
      ## by these `Content` members and their ordinals.
      let source = readFile(FrontendFeaturesPath)
      # The proc is the last declaration in that module, so the section runs to
      # end of file; an empty end marker is what `sectionBetween` takes for
      # that, rather than naming whatever happens to follow it today.
      let hiddenBody = sectionBetween(source,
        "proc editModeHiddenContentIds*(): seq[int] =",
        "")

      for contentName in [
        "Content.Trace",
        "Content.State",
        "Content.Calltrace",
        "Content.RetiredCalltraceEditorPanel",
        "Content.TraceLog",
        "Content.AgentActivity",
        "Content.TerminalOutput"
      ]:
        check hiddenBody.contains(contentName)

    test "edit layout save and load route through the repair module":
      ## What replaced two greps for the sanitiser's *implementation text*
      ## (`Number(state.content) === editorContent`, `hidden.has(...)`).  That
      ## text moved out of `index/config.nim` when issue #608 extracted the
      ## logic into `index/layout_config_repair.nim`, and the test failed even
      ## though the behaviour it named was intact — a test keyed to how a
      ## thing is written cannot survive it being rewritten.
      ##
      ## The behaviour is now asserted by executing it (JS suite above).  What
      ## is left here is the one thing a native run can still establish: the
      ## production call sites are wired to the module that owns that
      ## behaviour, and every edit-mode entry point passes the hidden set —
      ## an edit session that forgets it restores the debugger panels it must
      ## not have.
      let source = readFile(IndexConfigPath)
      check source.contains("./layout_config_repair,")

      # The end marker used to be `proc editModeHiddenContentIds(): seq[int] =`,
      # which left this module with the proc and so matched nothing — and the
      # `check` that noticed could not fail this case (see `sectionBetween`).
      # `proc stringifyJson` is the next declaration after
      # `sanitizeEditLayoutConfig` and is still here.
      let sanitizeBody = sectionBetween(source,
        "proc sanitizeEditLayoutConfig*(config: js; editorContent: int;",
        "proc stringifyJson")
      check sanitizeBody.contains("sanitizeLayoutConfig(config, editorContent, hiddenContents)")

      # Every edit-mode call site — the save path, both load paths and (since
      # RV-2) the reset path — hands the sanitiser the editor content id AND a
      # hidden set.
      #
      # RV-2 turned the hidden set into a *parameter* of
      # `loadEditLayoutConfig`, defaulting to `editModeHiddenContentIds()`, so
      # a review can share the loader with its own set (edit mode's, minus
      # DeepReview's Agent Activity pillar).  The three edit-mode paths inside
      # the loader therefore spell it `hiddenContents` and the save path still
      # names the set directly.  The count is asserted per spelling rather
      # than in total so neither can quietly become zero.
      check source.count(
        "ord(Content.EditorView), editModeHiddenContentIds())") == 1
      check source.count("ord(Content.EditorView), hiddenContents)") == 3

      # The parameter defaults to the edit-mode set, so every edit-mode caller
      # keeps the set it always had without naming it.
      check source.contains(
        "hiddenContents: seq[int] = editModeHiddenContentIds()")

    test "delegated ct edit opens a populated edit session":
      let indexSource = readFile(IndexPath)
      let secondInstanceBody = sectionBetween(indexSource,
        "electron_vars.app.on(\"second-instance\")",
        "electron_vars.app.on(\"window-all-closed\")")

      let editBranchIndex =
        indexOfRequired(secondInstanceBody, "argText == \"edit\"")
      let argvScanIndex =
        indexOfRequired(secondInstanceBody, "for i in 2 ..< argvLen:")
      let editEventIndex =
        indexOfRequired(secondInstanceBody,
          "\"CODETRACER::open-edit-folder-in-tab-ready\"")
      let traceEventIndex =
        indexOfRequired(secondInstanceBody,
          "\"CODETRACER::open-trace-in-tab-ready\"")

      check argvScanIndex < editBranchIndex
      check editBranchIndex < editEventIndex
      check editEventIndex < traceEventIndex

      let uiSource = readFile(UiJsPath)
      let handlerBody = sectionBetween(uiSource,
        "proc onOpenEditFolderInTabReady*(",
        "proc onTraceLoadError*")
      check handlerBody.contains("createNewSession(data)")
      check handlerBody.contains("CODETRACER::init-edit-mode")
      check handlerBody.contains("response.folderPath")

      let noTraceBody = sectionBetween(uiSource,
        "proc onNoTrace(",
        "proc invalidPath(")
      check noTraceBody.contains("hideWelcomeScreenSurface()")
      check noTraceBody.contains("filesystem.refreshIsoNimFilesystemPanel()")
      check noTraceBody.contains("vcs.resetAndRefreshVCS(")

      let ipcBody = sectionBetween(uiSource,
        "proc configureIPC(data: Data) =",
        "duration(\"configureIPCRun\")")
      check ipcBody.contains("\"open-edit-folder-in-tab-ready\"")

    test "window close snapshots current splitter and panel sizes":
      let source = readFile(RendererPath)
      let body = sectionBetween(source,
        "proc saveCurrentLayoutConfig*(data: Data) =",
        "proc redrawAll*")

      let guardIndex = indexOfRequired(body, "data.ui.layout.isNil")
      let saveLayoutIndex =
        indexOfRequired(body, "data.ui.resolvedConfig = data.ui.layout.saveLayout()")
      let saveConfigIndex =
        indexOfRequired(body, "data.saveConfig(data.ui.layoutConfig.fromResolved")
      let beforeUnloadIndex =
        indexOfRequired(body, "window.addEventListener(cstring\"beforeunload\"")

      check guardIndex < saveLayoutIndex
      check saveLayoutIndex < saveConfigIndex
      check saveConfigIndex < beforeUnloadIndex

    test "initLayout installs shared chrome before welcome early return":
      let source = readFile(LayoutPath)
      let body = sectionBetween(source,
        "proc initLayout*(initialLayout: GoldenLayoutResolvedConfig,",
        "let root = if not containerElement.isNil:")

      let sharedIndex = indexOfRequired(body, "ensureSharedRenderers()")
      let welcomeIndex =
        indexOfRequired(body, "if data.startOptions.welcomeScreen and data.trace.isNil:")
      let mountIndex =
        indexOfRequired(body, "welcome_screen.mountWelcomeScreen()")

      check sharedIndex < welcomeIndex
      check welcomeIndex < mountIndex

    # ISSUE #884: THE WELCOME SCREEN A LAUNCH OPENS ON. `ui_js.onWelcomeScreen`
    # (`CODETRACER::welcome-screen`, sent by `index/startup.nim` when nothing
    # is to be opened) is the only route into a welcome screen that neither
    # `createUIComponents` (`onInit`, `onNoTrace`) nor `createNewSession` (the
    # "+" tab) runs before, so it has to make the caption bar's model itself.
    # Its first `tryInitLayout` runs `ensureSharedRenderers` ONCE
    # (`sharedRenderersInitialised`), and that renders the menu shell — the
    # navigation menu, `#isonim-debug-controls`, `#debug`, the session tabs'
    # host and (Linux, Windows) the window buttons — only
    # `if not data.ui.menu.isNil`, and shows the navigation menu only for a
    # non-nil `data.ui.menuNode`.
    #
    # WHAT THE MODEL IS, and that it is complete, is executed, on a fresh
    # window `Data`, by `src/frontend/tests/launch_welcome_caption_model_test.nim`
    # (`renderer-dom`): `session_switch.ensureLaunchCaptionModel`. These two
    # cases hold what that suite cannot, because `ui_js` is the renderer's entry
    # module and no suite imports it: that the welcome-screen channel reaches
    # this handler, and that the handler runs the helper unconditionally and
    # before its first layout. They read CODE (`nimCodeOnly`: comments, block
    # comments and triple-quoted strings blanked), bound the handler by
    # indentation, and accept only a statement of the handler's own (two-space
    # indent), so a call under `if`/`when false:`, in a block comment, after
    # `tryInitLayout`, or in a helper placed after the handler, fails them.
    # They do not show that Electron draws the shell: that is the menu shell
    # view's (`views/isonim_views_test.nim`) and, on a desktop build, the
    # scenario `session-chrome/new-tab-opens-welcome-under-intact-caption.yaml`'s.
    test "the welcome-screen channel is answered by the launch welcome screen's handler":
      let code = nimCodeOnly(readFile(UiJsPath))
      # The macro names a listed channel's handler by rule, not by a table.
      let macroCode = sectionBetween(code,
        "macro uiIpcHandlers*(", "\nproc ")
      discard requiredIndex(macroCode,
        "handler = ((\"on-\" & $message).toCamelCase).ident")
      check ipcHandlerNameFor("welcome-screen") == "onWelcomeScreen"
      # The window's one registration lists the channel by name.
      let registration = topLevelProcLines(code, "configureIPC")
      let listAt = ownStatementLine(registration,
                                    "uiIpcHandlers(\"CODETRACER::\"):")
      var listed = false
      for line in registration[listAt + 1 .. ^1]:
        if line.strip.len == 0:
          continue
        if not line.startsWith("    "):
          break
        if line.strip == "\"welcome-screen\"":
          listed = true
      check listed
      # And the handler it names is one top-level proc (raises otherwise).
      check launchWelcomeHandlerLines().len > 1

    test "the launch welcome screen builds its caption model before its first layout":
      let handler = launchWelcomeHandlerLines()
      let modelAt = ownStatementLine(handler,
        "data.ensureLaunchCaptionModel(data.webTechMenu(cstring\"CodeTracer\"))")
      let paletteAt = ownStatementLine(handler,
                                       "data.refreshCommandPaletteMenuIndex()")
      let layoutAt = ownStatementLine(handler, "data.tryInitLayout()")
      check modelAt < paletteAt
      check paletteAt < layoutAt
      # Nothing of the handler's own leaves it before the model is made.
      for line in handler[1 ..< modelAt]:
        check not line.startsWith("  return")

    test "the desktop start-option arms and DesktopHandledStartOptions name the same keys":
      ## ISSUE #735 — THE HUMAN OBLIGATION M52 RECORDED, MADE STRUCTURAL.
      ##
      ## `DesktopHandledStartOptions` is what `desktopWelcomeStartOptions`
      ## derives every row's `inactive` flag from, and it is a hand-written
      ## mirror of the `case` in `ui/welcome_screen.triggerWelcomeStartOption`.
      ## Nothing related the two: the ViewModel suite that owns the invariant
      ## cannot import that module — it is a `when defined(js)` renderer that
      ## pulls in kdom and Electron — so deleting an arm from the `case`
      ## without shrinking the set would render a live button with nothing
      ## behind it, which is issue #734 exactly, and would redden nothing.
      ##
      ## This lane can relate them, because it is native and can read the
      ## renderer as TEXT while importing the set as a VALUE. It is a source
      ## scan and carries a source scan's limits — it reads the arm labels, not
      ## what the arms do — but the failure it is here for is a MISSING or
      ## EXTRA arm, and that is exactly what a label list shows.
      let source = readFile(WelcomeScreenUiPath)
      let body = sectionBetween(source,
        "proc triggerWelcomeStartOption*(self: WelcomeScreenComponent; key: string) =",
        "proc resetView*(self: WelcomeScreenComponent) =")

      var armKeys: seq[string] = @[]
      for rawLine in body.splitLines:
        let line = rawLine.strip
        if line.startsWith("of \"") and line.endsWith("\":"):
          armKeys.add(line["of \"".len ..< line.len - 2])

      var handledKeys: seq[string] = @[]
      for kind in WelcomeStartOptionKind:
        if kind in DesktopHandledStartOptions:
          handledKeys.add(startOptionKey(kind))

      # A POSITIVE CONTROL ON THE SCAN ITSELF, first: a marker pair that
      # silently matched the wrong region, or an `of` spelling this parser does
      # not recognise, would give an EMPTY `armKeys` — and an empty list
      # compared against an empty set would pass. `handledKeys` is non-empty by
      # construction, so the equality below cannot be satisfied vacuously; this
      # line says so out loud rather than leaving it to be re-derived.
      check armKeys.len > 0
      check armKeys.sorted == handledKeys.sorted

    test "New file enters edit mode through the no-trace door on both arms":
      ## ISSUE #735. Three hops the runtime suites cannot reach: the renderer
      ## sends, the main process answers with an EMPTY project, and the
      ## renderer's `onNoTrace` recognises that state and opens one untitled
      ## buffer. Every one of them is Electron or DOM coupled.
      let welcomeSource = readFile(WelcomeScreenUiPath)
      let dispatchBody = sectionBetween(welcomeSource,
        "proc triggerWelcomeStartOption*(self: WelcomeScreenComponent; key: string) =",
        "proc resetView*(self: WelcomeScreenComponent) =")
      check dispatchBody.contains("self.data.ipc.send \"CODETRACER::new-file\"")

      # The main process has to be subscribed, or the send reaches nothing —
      # which is the shape of #734's dead click one layer down.
      check readFile(IndexIpcUtilsPath).contains("\"new-file\"")

      let tracesSource = readFile(IndexTracesPath)
      let newFileBody = sectionBetween(tracesSource,
        "proc onNewFile*(sender: js, response: js) {.async.} =",
        "proc onNewRecord*")
      check newFileBody.contains("await initEditMode(sender, @[])")

      let noTraceBody = sectionBetween(readFile(UiJsPath),
        "proc onNoTrace(",
        "proc invalidPath(")
      # The branch, and what distinguishes it: edit mode with no folder. A
      # payload flag would be a second statement of the same fact.
      check noTraceBody.contains(
        "elif data.startOptions.edit and data.startOptions.folder.len == 0:")
      check noTraceBody.contains("data.openNewTab()")

    test "openNewTab creates the editor view instead of asking showTab for one":
      ## ISSUE #735 — THE DEFECT UNDER THE FEATURE, guarded.
      ##
      ## `openNewTab` registered its `TabInfo` in `services.editor.open` and
      ## then called `data.openTab`, whose first branch is "not open yet ->
      ## create the view" and whose second is "already open -> show it". The
      ## registration on the line above forced the second, `showTab` found no
      ## entry in `data.ui.editors`, logged `tabs: no editor in showTab for
      ## #untitled0` and returned — so no component and no layout container
      ## were ever made, and the `data.ui.editors[path]` on the next line was
      ## `undefined`. The menu's New File action produced a console error and
      ## nothing else.
      ##
      ## `openNewEditorView` is not the answer either: it `await`s a `tab-load`
      ## for a path no filesystem has. An untitled buffer's content is the empty
      ## string by construction, so it goes straight to the half that runs after
      ## the source arrives.
      let body = sectionBetween(readFile(RendererPath),
        "proc openNewTab*(data: Data) {.locks: 0.} =",
        "proc getMonacoOfActiveEditor(data: Data): MonacoEditor =")
      check body.contains("data.makeEditorViewDetailed(path, ViewSource, tabInfo, location)")
      check not body.contains("data.openTab(path, ViewSource)")

    test "caption-bar CodeTracer logo preserves uncropped contain mask and #F3F3F3 dark luminance":
      let menuStyles = readFile("src/frontend/styles/components/menu_bar.styl")
      let logoRule = sectionBetween(menuStyles,
        "    #menu-logo-img",
        "    #menu-root-name")
      check logoRule.contains(
        "background-color: by-mode(colors-grey-50, colors-ui-icon-primary-default)")
      check logoRule.contains("center / contain no-repeat")
      check not logoRule.contains("center / cover")

      let logoSvg = readFile("src/public/resources/menu/ct_logo_dark.svg")
      check logoSvg.contains("viewBox=\"0 0 20 21\"")
      check logoSvg.contains("fill=\"#F3F3F3\"")
