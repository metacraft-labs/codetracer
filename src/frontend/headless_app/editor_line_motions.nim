## headless_app/editor_line_motions.nim — DM-AREQ5: THE EDITOR'S LINE
## MOTIONS, as one descriptor every front-end's Debug-mode editor menu is
## built from (`Editor-Pane.md` § Line motions).
##
## The desktop builds its editor menu in `ui/editor.createContextMenuItems`
## (Monaco, the DOM), the terminal and GPUI theirs from
## `pane_clicks.editorTextContextMenu`; both take the line-motion entries —
## labels, order, actions and HINTS — from `editorLineMotionEntries` here, so
## a motion offered on one front-end is offered on all three, and none spells
## a chord: every chord in a hint is the live keymap router's (`ChordOf`),
## shown beside the pointer gesture the entry documents (`editorGestureOf`).
##
## Kept apart from `pane_clicks` (which re-exports it) because the desktop's
## renderer compiles to JavaScript and must not take `pane_clicks`' native
## SDK imports with it. Pure data: native and JavaScript.

import std/unicode

import ./context_menu_model

const
  JumpToLineLabel* = "Jump to line"
    ## DM-AREQ5: the editor's line motions (`editorLineMotionEntries`).
  RunToCursorLabel* = "Run to Cursor"
  ReverseRunToCursorLabel* = "Reverse Run to Cursor"
  JumpToCallLabel* = "Jump to call"
  JumpForwardToCallLabel* = "Jump forward to call"
  JumpBackwardToCallLabel* = "Jump backward to call"
  JumpToValueOriginLabel* = "Jump to Value Origin"

func isWordRune*(r: Rune): bool =
  ## Monaco's default word definition, for source text: a run of anything
  ## that is not white space or one of its separators
  ## (`` `~!@#$%^&*()-=+[{]}\|;:'",.<>/? ``,
  ## https://github.com/microsoft/vscode/blob/main/src/vs/editor/common/core/wordHelper.ts
  ## `USUAL_WORD_SEPARATORS`).
  if r.isWhiteSpace:
    return false
  if r.int32 < 128:
    return char(r.int32) notin "`~!@#$%^&*()-=+[{]}\\|;:'\",.<>/?"
  true

const SourceKeywords = [
  # The reserved words of the languages CodeTracer records that read as
  # names (Python, Ruby, JavaScript, Rust, Go, C/C++, Nim, Noir, Solidity):
  # a word that is one names no value, so it has no origin to jump to.
  "and", "as", "async", "await", "begin", "break", "case", "catch", "class",
  "const", "continue", "def", "defer", "del", "do", "elif", "else", "elsif",
  "end", "enum", "except", "export", "extern", "false", "False", "finally",
  "fn", "for", "from", "func", "function", "global", "go", "if", "impl",
  "import", "in", "is", "lambda", "let", "loop", "match", "mod", "module",
  "mut", "new", "nil", "None", "nonlocal", "not", "null", "of", "or",
  "pass", "proc", "pub", "raise", "return", "static", "struct", "switch",
  "template", "then", "throw", "trait", "true", "True", "try", "type",
  "typeof", "unless", "until", "use", "var", "void", "when", "where",
  "while", "with", "yield"]

func valueSymbolAt*(lineText: string; column: int): string =
  ## DM-AREQ5: the INSPECTABLE symbol under the pointer — what the editor
  ## menu's "Jump to Value Origin" asks the origin of. The word the press is
  ## on (Monaco's word, as `callTokenAt` reads it) when it is a NAME (it
  ## starts with a letter or `_`, and is no reserved word of the languages
  ## CodeTracer records) and not a call's callee (the next
  ## non-blank character after it is not `(`): a number has no origin, and a
  ## callee names code, not a value. "" when the press is on neither.
  let runes = lineText.toRunes
  if column < 1 or runes.len == 0:
    return ""
  var at = min(column - 1, runes.len)
  if at >= runes.len or not runes[at].isWordRune:
    if at > 0 and runes[at - 1].isWordRune:
      dec at
    else:
      return ""
  var first = at
  var last = at
  while first > 0 and runes[first - 1].isWordRune:
    dec first
  while last + 1 < runes.len and runes[last + 1].isWordRune:
    inc last
  let lead = runes[first]
  if not (lead == Rune('_') or lead.isAlpha):
    return ""
  let word = $runes[first .. last]
  if word in SourceKeywords:
    return ""
  var next = last + 1
  while next < runes.len and runes[next].isWhiteSpace:
    inc next
  if next < runes.len and runes[next] == Rune('('):
    return ""
  word

type
  ChordOf* = proc(operation: string): string
    ## DM-AREQ5: the chord the LIVE keymap router runs `operation` with where
    ## the focus is now — the user's `keybindings.json` rows included, a
    ## shadowed row never — or "" when no key reaches it: GPUI's and the
    ## terminal's `keymap_router.chordFor`, the desktop's
    ## `key_router.chordForOperation`. A menu built with none shows no hints.

func editorHintOperationOf*(action: ContextAction): string =
  ## The operation whose chord an editor-menu entry shows as its hint: the
  ## entry's own (`ContextActionOperations`), except a line breakpoint's
  ## add / delete, which IS the line's toggle (`editor.toggle-breakpoint`,
  ## CUA's `F9`).
  case action
  of caAddBreakpoint, caDeleteBreakpoint: "editor.toggle-breakpoint"
  else: ContextActionOperations[action]

const EditorHintSeparator* = " · "
  ## Between an entry's chord and its pointer gesture (`joinEditorHint`).

func editorGestureOf*(action: ContextAction): string =
  ## The POINTER GESTURE an editor-menu entry documents beside its chord —
  ## the menu's hints are the only in-app description of the editor's
  ## gestures (`Editor-Pane.md` § "The in-app documentation of these
  ## gestures"), so they stay. A gesture is no keyboard chord: DM-AREQ5
  ## forbids spelling a CHORD (the router's job, `editorMenuHint`), not
  ## naming the click that does the same thing. "" for an entry with none.
  case action
  of caAddBreakpoint: "<click left of the line number>"
  of caDeleteBreakpoint: "<click on the red dot>"
  of caJumpToLine: "<Middle click on line>, CTRL+<click on line>"
  of caJumpToCall: "CTRL+ALT+<click function name>"
  of caAddTracepoint: "Enter<on line>"
  else: ""

func joinEditorHint*(chord, gesture: string): string =
  ## An editor-menu hint from its two parts: `chord · gesture` when both
  ## exist, either alone otherwise, "" when neither does.
  if chord.len == 0: gesture
  elif gesture.len == 0: chord
  else: chord & EditorHintSeparator & gesture

proc editorMenuChord*(action: ContextAction; chordOf: ChordOf): string =
  ## DM-AREQ5: THE ROUTER'S chord for an editor-menu entry's operation,
  ## never a spelled literal, so a rebinding shows at the next menu and an
  ## unbound operation (or a menu built with no router) shows none.
  if chordOf.isNil:
    return ""
  let operation = editorHintOperationOf(action)
  if operation.len == 0: "" else: chordOf(operation)

proc editorMenuHint*(action: ContextAction; chordOf: ChordOf): string =
  ## DM-AREQ5 + `Editor-Pane.md` § "The in-app documentation of these
  ## gestures": an editor-menu entry's hint — the router's chord
  ## (`editorMenuChord`) beside the entry's pointer gesture
  ## (`editorGestureOf`), joined by `joinEditorHint`.
  var gesture = editorGestureOf(action)
  # MUTATION ARM (H1, `run-dm-m3-m4-mutations.py`):
  # `-d:dmM4FalsifyDropGestureHints` drops the gestures, as the first
  # DM-M4 cut did; `test_editor_context_menu_line_motions_vm` and
  # `test_plat50_click_models` must turn RED under it.
  when defined(dmM4FalsifyDropGestureHints):
    gesture = ""
  joinEditorHint(editorMenuChord(action, chordOf), gesture)

func lineJumpBehaviourOfOperation*(operation: string): string =
  ## The `ct/source-line-jump` behaviour a line-motion operation asks for, as
  ## `HeadlessDebugSession.sourceLineJump` spells it: Run to Cursor
  ## `forward`, Reverse Run to Cursor `backward` (DM-AREQ5: never forward),
  ## anything else — Smart Jump — `smart`.
  case operation
  of "debugger.run-to-cursor": "forward"
  of "debugger.reverse-run-to-cursor": "backward"
  else: "smart"

func lineJumpBehaviourOf*(action: ContextAction): string =
  ## `lineJumpBehaviourOfOperation` for a line-motion menu entry.
  lineJumpBehaviourOfOperation(ContextActionOperations[action])

proc editorLineMotionEntries*(symbol = ""; chordOf: ChordOf = nil):
    seq[ContextMenuEntry] =
  ## DM-AREQ5 (`Editor-Pane.md` § Line motions) — **THE EDITOR'S LINE
  ## MOTIONS, ONE DESCRIPTOR**: the entries every front-end's Debug-mode
  ## editor menu offers to move the replay to the menu's line, in order —
  ## the desktop's (`ui/editor.createContextMenuItems`) and, through
  ## `editorTextContextMenu`, the terminal's and GPUI's:
  ##
  ##   * "Jump to line" — `SmartJump`, the nearest visit either way;
  ##   * "Run to Cursor" — `ForwardJump`, forward only;
  ##   * "Reverse Run to Cursor" — `BackwardJump`, backward only: a line the
  ##     recording reaches only later is refused, never run forward to;
  ##   * the three call jumps on the word under the pointer (the host
  ##     refuses them, by name, when the word is no callee);
  ##   * "Jump to Value Origin" on the inspectable `symbol` under the
  ##     pointer (`valueSymbolAt`) — absent when there is none.
  ##
  ## Each hint is the router's chord for the entry's operation, beside the
  ## entry's pointer gesture when it has one (`editorMenuHint`).
  template motion(title: string; act: ContextAction): ContextMenuEntry =
    ContextMenuEntry(label: title, action: act, enabled: true,
                     hint: editorMenuHint(act, chordOf))
  # MUTATION ARMS (DM-M4 verification
  # `test_editor_context_menu_line_motions_and_live_shortcuts`): each define
  # below must turn `test_editor_context_menu_line_motions_vm.nim` RED; a
  # green run under either means its assertions measure nothing.
  #   * `-d:dmM4FalsifyHardcodedRunToCursorHint`: Run to Cursor's hint is the
  #     old literal rather than the router's chord.
  #   * `-d:dmM4FalsifyOmitReverseRunToCursor`: Reverse Run to Cursor is not
  #     offered.
  var runToCursor = motion(RunToCursorLabel, caRunToCursor)
  when defined(dmM4FalsifyHardcodedRunToCursorHint):
    runToCursor.hint = "CTRL+F10"
  result = @[motion(JumpToLineLabel, caJumpToLine), runToCursor]
  when not defined(dmM4FalsifyOmitReverseRunToCursor):
    result.add motion(ReverseRunToCursorLabel, caReverseRunToCursor)
  result.add [
    motion(JumpToCallLabel, caJumpToCall),
    motion(JumpForwardToCallLabel, caJumpForwardToCall),
    motion(JumpBackwardToCallLabel, caJumpBackwardToCall)]
  if symbol.len > 0:
    result.add motion(JumpToValueOriginLabel, caJumpToValueOrigin)
