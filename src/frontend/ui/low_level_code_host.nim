## ui/low_level_code_host.nim — Desktop/web host decorator for the Low Level
## Code GoldenLayout pane (`CT-UI-AREQ7`, `Generated-Code-Listing.md`).
##
## Owns three browser-host behaviours registered via `setPanelDecorator`:
##   1. Generated C (`llkGeneratedC`): mounts a regular read-only `SharedEditor`
##      inside `.low-level-code-editor-host` matching the active source editor's
##      font family/size, line height, compact gutter, vertical separator,
##      overview-ruler scrollbar, C syntax highlighting, execution-line highlight,
##      and cursor cross-referencing — with zero per-line horizontal separators.
##   2. GoldenLayout tab title: keeps `.lm_title` synced to
##      `LowLevelCodeVM.lowLevelTabTitle()` (generated C filename such as
##      `@mframecodec.nim.c`, or disassembly module name such as
##      `framecodec (asm)`).
##   3. Tab-title Sync toggle: places a compact reactive `Sync: on` / `Sync: off`
##      button directly in `.lm_tab` next to `.lm_title` (before pin/close),
##      keeping both the Generated C editor body and the Disassembly header
##      uncluttered.

when defined(js):
  import std/jsffi
  import isonim/core/[owner, signals, computation]
  from isonim/web/dom_api import nil

  import ../types
  import ../viewmodel/session_vm
  import ../viewmodel/viewmodels/low_level_code_vm
  import ../view_vocabulary/[editor_dom_frame, editor_replay_classes]
  import ./[panel_host, shared_editor, editor_chrome]
  import ../viewmodel/input/dom_pointer

  const LowLevelSyncOperation* = "low-level-code.toggle-sync"
    ## The operation the tab's sync toggle carries (`data-ct-operation`).

  proc runTabSyncToggle(press: ElementPress): bool =
    ## Its procedure: the toggle `ensureTabSyncButton` installed on the button.
    var ran = false
    {.emit: [ran, " = (function(b) { if (b && typeof b.__ctToggleSync === 'function') { b.__ctToggleSync(); return true; } return false; })(", press.element, ");"].}
    ran

  registerElementOperation(LowLevelSyncOperation, runTabSyncToggle)

  type
    LowLevelEditorStyle* = object
      fontSize*: int
      fontFamily*: string
      darkTheme*: bool
      chrome*: EditorChromeSettings

    LowLevelEditorStyleProvider* = proc(): LowLevelEditorStyle

  var editorStyleProvider: LowLevelEditorStyleProvider = nil

  proc setLowLevelEditorStyleProvider*(p: LowLevelEditorStyleProvider) =
    ## Installed by `ui_js` so Generated C's `SharedEditor` inherits the exact
    ## active editor font, theme, and chrome settings.
    editorStyleProvider = p

  proc defaultEditorStyle(): LowLevelEditorStyle =
    if not editorStyleProvider.isNil:
      return editorStyleProvider()
    var dark = true
    {.emit: """
      if (typeof document !== 'undefined' && document.body) {
        var cls = document.body.className || '';
        if (cls.indexOf('white-theme') >= 0 || cls.indexOf('light-theme') >= 0) {
          `dark` = false;
        }
      }
    """.}
    LowLevelEditorStyle(
      fontSize: 14,
      fontFamily: "\"SpaceMono\", \"FiraMono\", monospace",
      darkTheme: dark,
      chrome: DefaultEditorChromeSettings)

  proc jsNullish(v: JsObject): bool {.importjs: "(# == null)".}
  proc jsSetTimeout(cb: proc(); ms: int) {.importjs: "setTimeout(#, #)".}

  proc queryOne(root: JsObject; selector: cstring): JsObject {.
    importjs: "((r, s) => (r && r.querySelector) ? r.querySelector(s) : null)(#, #)".}

  proc createDiv(cls: cstring): JsObject {.importjs: """
    (function(c) {
      var d = document.createElement('div');
      d.className = c;
      return d;
    })(#)""".}

  proc appendChildJs(parent, child: JsObject) {.importjs: "#.appendChild(#)".}

  proc setAttrJs(el: JsObject; k, v: cstring) {.importjs: "#.setAttribute(#, #)".}

  proc setCssVarJs(el: JsObject; k, v: cstring) {.
    importjs: "((e, k, v) => { if (e && e.style) e.style.setProperty(k, v); })(#, #, #)".}

  proc isMacNavigator(): bool {.
    importjs: "(typeof navigator !== 'undefined' && /Mac|iPhone|iPad|iPod/i.test(navigator.platform || ''))".}

  proc toggleClassJs(el: JsObject; cls: cstring; on: bool) {.
    importjs: "((e, c, on) => { if (e && e.classList) e.classList.toggle(c, on); })(#, #, #)".}

  proc revealDisassemblyActiveRow(panel: JsObject): bool {.importjs: """
    (function(panel) {
      if (!panel || !panel.querySelector) return false;
      var row = panel.querySelector('.low-level-code-instructions .execution-pointer') ||
                panel.querySelector('.low-level-code-instructions .active-instruction');
      if (!row) return false;
      var pr = panel.getBoundingClientRect ? panel.getBoundingClientRect() : null;
      var rr = row.getBoundingClientRect ? row.getBoundingClientRect() : null;
      if (pr && rr && pr.height > 0 && rr.height > 0) {
        var header = panel.querySelector('.low-level-code-header');
        var headerH = (header && header.getBoundingClientRect) ? (header.getBoundingClientRect().height || 0) : 0;
        var visibleH = Math.max(1, pr.height - headerH);
        var rowTopInScroll = (rr.top - pr.top) + (panel.scrollTop || 0);
        var target = Math.max(0, rowTopInScroll - headerH - Math.floor((visibleH - rr.height) / 2));
        panel.scrollTop = target;
        panel.scrollLeft = 0;
      } else if (typeof row.scrollIntoView === 'function') {
        row.scrollIntoView({ block: 'center', inline: 'nearest' });
      }
      return true;
    })(#)""".}

  proc scheduleAnimationFrameJs(cb: proc()) {.importjs: """
    (function(fn) {
      if (typeof requestAnimationFrame === 'function') {
        requestAnimationFrame(fn);
      } else {
        setTimeout(fn, 0);
      }
    })(#)""".}

  proc findLowLevelTabForHost(host: JsObject): JsObject {.importjs: """
    (function(h) {
      if (!h || !h.closest) return null;
      var stack = h.closest('.lm_stack');
      if (!stack) return null;
      var tab = stack.querySelector(':scope > .lm_header .lm_tab[data-ct-panel-content="LowLevelCode"]');
      if (tab) return tab;
      var items = Array.from(stack.querySelectorAll(':scope > .lm_items > .lm_item_container'));
      var ownItem = h.closest('.lm_item_container');
      var idx = items.indexOf(ownItem);
      if (idx >= 0) {
        var tabs = stack.querySelectorAll(':scope > .lm_header .lm_tab');
        if (idx < tabs.length) return tabs[idx];
      }
      return null;
    })(#)""".}

  proc updateTabTitleText(tabEl: JsObject; title: cstring) {.importjs: """
    (function(t, txt) {
      if (!t || !t.querySelector) return;
      var el = t.querySelector('.lm_title');
      if (el && el.textContent !== txt) {
        el.textContent = txt;
      }
      t.setAttribute('title', txt);
    })(#, #)""".}

  proc ensureTabSyncButton(tabEl: JsObject; onToggle: proc()): JsObject {.importjs: """
    (function(t, onToggle) {
      if (!t || !t.querySelector) return null;
      var btn = t.querySelector('.lm-tab-sync-toggle');
      if (!btn) {
        btn = document.createElement('button');
        btn.type = 'button';
        btn.className = 'low-level-code-sync lm-tab-sync-toggle sync-on';
        btn.setAttribute('data-ct-low-level-sync', 'true');
        btn.setAttribute('title', 'Toggle source synchronization');
        btn.addEventListener('mousedown', function(e) {  // ir1-gate: propagation
          e.stopPropagation();
        });
        // Its press is the pointer router's (`dom_pointer`): the button
        // carries the operation, and `LowLevelSyncOperation`'s procedure
        // runs the toggle installed below.
        btn.setAttribute('data-ct-operation', 'low-level-code.toggle-sync');
        var pin = t.querySelector('.lm_pin_tab');
        var closeBtn = t.querySelector('.lm_close_tab');
        var anchor = pin || closeBtn || null;
        if (anchor) {
          t.insertBefore(btn, anchor);
        } else {
          t.appendChild(btn);
        }
      }
      btn.__ctToggleSync = onToggle;
      return btn;
    })(#, #)""".}

  proc updateSyncButton(btn: JsObject; enabled: bool; label: cstring) {.importjs: """
    (function(b, on, txt) {
      if (!b) return;
      b.textContent = txt;
      b.classList.toggle('sync-on', on);
      b.classList.toggle('sync-off', !on);
      b.setAttribute('aria-pressed', on ? 'true' : 'false');
    })(#, #, #)""".}

  proc syncLowLevelTabChrome*(tabEl: JsObject; vm: LowLevelCodeVM) =
    ## Synchronize the GoldenLayout tab title and tab-title Sync toggle button
    ## to `vm`'s current state. Safe to call repeatedly (idempotent).
    if jsNullish(tabEl) or vm.isNil:
      return
    let title = vm.lowLevelTabTitle()
    updateTabTitleText(tabEl, cstring(title))
    let btn = ensureTabSyncButton(tabEl, proc() =
      vm.setSyncEnabled(not vm.syncSettings.val.enabled))
    let enabled = vm.syncSettings.val.enabled
    updateSyncButton(btn, enabled, cstring(syncToggleLabel(enabled)))

  proc extractCursorLine(ev: JsObject): int {.importjs: """
    (function(e) {
      if (!e || !e.position) return 0;
      return (e.position.lineNumber | 0);
    })(#)""".}

  proc makeEditorOptions(style: LowLevelEditorStyle): JsObject =
    let opts = newJsObject()
    opts["readOnly"] = true
    opts["language"] = cstring"c"
    opts["fontSize"] = style.fontSize
    opts["fontFamily"] = cstring(style.fontFamily)
    opts["lineNumbers"] = cstring"on"
    opts["glyphMargin"] = true
    opts["folding"] = true
    opts

  proc decorateLowLevelCode*(host: dom_api.Element; session: SessionViewModel) =
    ## PanelDecorator for `Content.LowLevelCode`:
    ## - mounts a regular read-only `SharedEditor` for Generated C listings;
    ## - keeps the GoldenLayout tab title and tab-title Sync toggle synced.
    if session.isNil or session.lowLevelCodeVM.isNil:
      return
    let vm = session.lowLevelCodeVM
    let hostJs = cast[JsObject](host)
    let panelEl = queryOne(hostJs, cstring".low-level-code")
    if jsNullish(panelEl):
      return

    var editorHost = queryOne(panelEl, cstring".low-level-code-editor-host")
    if jsNullish(editorHost):
      editorHost = createDiv(cstring"low-level-code-editor-host")
      appendChildJs(panelEl, editorHost)

    var editor: SharedEditor = nil
    var lastText = ""
    var lastPath = ""
    var lastRevealedLine = 0
    var lastRevealedAsmKey = ""
    var decoIds: seq[string] = @[]
    var disposed = false

    proc syncTabNow() =
      if disposed:
        return
      let tabEl = findLowLevelTabForHost(hostJs)
      if not jsNullish(tabEl):
        syncLowLevelTabChrome(tabEl, vm)
        toggleClassJs(panelEl, cstring"low-level-code--tab-sync", true)

    # GoldenLayout's `tab` event can run right after the component mounts, so
    # retry once on the next macrotask if the `.lm_tab` is not attached yet.
    syncTabNow()
    jsSetTimeout(proc() = syncTabNow(), 0)

    # Reactive GoldenLayout tab title + Sync toggle effect.
    createEffect proc() =
      discard vm.listingKind.val
      discard vm.cSourcePath.val
      discard vm.activePath.val
      discard vm.instructions.val
      discard vm.syncSettings.val
      if not vm.store.isNil:
        discard vm.store.stop.val
      syncTabNow()

    # Reactive Generated C SharedEditor effect.
    createEffect proc() =
      let kind = vm.listingKind.val
      let rows = vm.instructions.val
      let cPath = vm.cSourcePath.val
      let activeLine = vm.generatedCActiveLine()
      let linkedLines = vm.generatedCLinkedLines()
      let useEditor = kind == llkGeneratedC and rows.len > 0

      let style = defaultEditorStyle()
      let lh = defaultLineHeight(style.fontSize, isMacNavigator())
      setCssVarJs(panelEl, cstring"--ct-ll-font-size", cstring($style.fontSize & "px"))
      setCssVarJs(panelEl, cstring"--ct-ll-line-height", cstring($lh & "px"))
      toggleClassJs(panelEl, cstring"low-level-code--editor-active", useEditor)
      if not useEditor:
        setAttrJs(editorHost, cstring"data-ct-line-count", cstring"0")
        setAttrJs(editorHost, cstring"data-ct-active-line", cstring"0")
        # Subscribe to stop/active signals so disassembly & IR listings scroll
        # the active `.execution-pointer` / `.active-instruction` row into view
        # whenever a function listing loads or the debugger moves (including
        # Nim-compiled C functions where the active line is deep below prologue).
        let activeAsmLine = vm.activeLine.val
        let activeAsmPath = vm.activePath.val
        let activeAsmOffset = vm.activeOffset.val
        let asmAddr = vm.address.val
        let stopPc = if vm.store.isNil: -1'i64 else: vm.store.stop.val.frameOffset
        let execIdx = vm.executionIndex()
        if rows.len > 0 and (execIdx >= 0 or activeAsmLine > 0 or activeAsmOffset >= 0):
          let asmKey = $asmAddr & ":" & $rows.len & ":" & $execIdx & ":" &
                       $activeAsmLine & ":" & activeAsmPath & ":" & $stopPc
          if asmKey != lastRevealedAsmKey:
            lastRevealedAsmKey = asmKey
            let expectedKey = asmKey
            scheduleAnimationFrameJs(proc() =
              if disposed or lastRevealedAsmKey != expectedKey:
                return
              if not revealDisassemblyActiveRow(panelEl):
                # Command-frame (`wasm-panes`) renders asynchronously after the
                # signal update; retry once on a short timer if the active row
                # has not landed in the DOM yet.
                jsSetTimeout(proc() =
                  if not disposed and lastRevealedAsmKey == expectedKey:
                    discard revealDisassemblyActiveRow(panelEl), 60))
        else:
          lastRevealedAsmKey = ""
        return

      let text = vm.generatedCEditorText()
      let pathStr = if cPath.len > 0: cPath else: vm.generatedCFilename()
      if editor.isNil:
        let opts = makeEditorOptions(style)
        editor = newSharedEditor(
          editorHost, text, pathStr, "c",
          readOnly = true,
          fontSize = style.fontSize,
          fontFamily = style.fontFamily,
          darkTheme = style.darkTheme,
          options = opts)
        editor.setChromeSettings(style.chrome)
        editor.observeSize()
        discard editor.on("cursorPosition", toJs(proc(ev: JsObject) =
          let ln = extractCursorLine(ev)
          if ln > 0 and vm.listingKind.val == llkGeneratedC:
            vm.selectInstruction(ln - 1)))
        lastText = text
        lastPath = pathStr
      else:
        editor.setDarkTheme(style.darkTheme)
        editor.setFont(style.fontSize, style.fontFamily)
        editor.setChromeSettings(style.chrome)
        if text != lastText:
          editor.replaceAll(text)
          lastText = text
          lastRevealedLine = 0
        if pathStr != lastPath:
          editor.path = pathStr
          setAttrJs(editor.root, cstring"data-uri", cstring(pathStr))
          lastPath = pathStr

      setAttrJs(editorHost, cstring"data-ct-line-count", cstring($rows.len))
      setAttrJs(editorHost, cstring"data-ct-active-line", cstring($activeLine))

      # Apply execution-line and cross-reference decorations.
      var reqs: seq[DecoRequest] = @[]
      let maxLine = max(1, editor.lineCount())
      if activeLine >= 1 and activeLine <= maxLine:
        let line0 = activeLine - 1
        reqs.add DecoRequest(
          fromOffset: editor.lineStartOffset(line0),
          toOffset: editor.lineEndOffset(line0),
          options: DecoOptions(
            className: executionLineClass(activeLine),
            isWholeLine: true))
      for ln in linkedLines:
        if ln >= 1 and ln <= maxLine and ln != activeLine:
          let line0 = ln - 1
          reqs.add DecoRequest(
            fromOffset: editor.lineStartOffset(line0),
            toOffset: editor.lineEndOffset(line0),
            options: DecoOptions(
              className: "low-level-cross-ref-line",
              isWholeLine: true))
      decoIds = editor.deltaDecorationOffsets(decoIds, reqs)

      if activeLine >= 1 and activeLine <= maxLine and activeLine != lastRevealedLine:
        lastRevealedLine = activeLine
        editor.revealLine(activeLine, center = true)

    onCleanup proc() =
      disposed = true
      if not editor.isNil:
        editor.dispose()
        editor = nil

  setPanelDecorator(Content.LowLevelCode, decorateLowLevelCode)
