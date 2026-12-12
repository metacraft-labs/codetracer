## emacs_keymap.nim — THE EMACS BASE KEYMAP, as data.
##
## Owns: the rows of `codetracer-specs/spec/GUI/Emacs-Keymap.md` §3 — GNU
## Emacs's default keys for every scope this product has
## (Base-Keymaps-And-Layer-Stack.md §3.2): the editor, isearch (the find
## widget's layer), the minibuffer (single-line inputs), the completion list
## (the palette's layer), list buffers, windows and buffers (panes and session
## tabs), GUD's `C-x C-a` prefix and the desktop's F-key set for stepping.
##
## Refuses to own: what the rows mean (`editor/operations.nim`,
## `operation_catalogue.nim`) and how a row becomes a binding
## (`base_rows.nim`).
##
## **NOTHING HERE BUT DATA** (Base-Keymaps §8 item 3), compared row by row with
## Emacs-Keymap.md by `test_plat68_cua_oracle.nim`.
##
## THE ACTIVE MARK IS `visual` MODE. `C-SPC` (`set-mark`) collapses the region
## to the point and enters `visual`; every motion is two rows, the `move-` form
## while the mark is inactive and the `extend-` form while it is active, told
## apart by `editorMode` — the editor's own state (Editing-Operations §3), not
## a flag of this table's.
##
## SHIFT-SELECTION. GNU's `shift-select-mode` (on by default) extends the
## region from any command whose `interactive` spec begins with `^`:
## https://www.gnu.org/software/emacs/manual/html_node/emacs/Shift-Selection.html
## This base shift-selects with the arrows and Home / End, and with the
## paging, buffer and word keys: `scroll-up-command` / `scroll-down-command`
## (PageDown / PageUp), `beginning-of-buffer` / `end-of-buffer` (C-Home /
## C-End) and `right-word` / `left-word` (C-Right / C-Left). GNU's other
## shift-selected keys (C-S-f/b/n/p/a/e, M-S-f/b, C-S-v, M-S-v) are not bound
## here, and neither are the unshifted C-Right / C-Left.
##
## A KEY THAT IS TWO OPERATIONS IS A MACRO ROW: the row binds
## `editor.replay-macro(<id>)` and the steps are `EmacsMacros`, data beside
## the rows (`base_rows.definitionOf` refuses a base whose macro rows and
## macros do not hold together).

import ./base_rows
import ./when_expr

const
  Writable = "editorTextFocus && !editorReadOnly"
  Inactive = "editorTextFocus && editorMode != visual"
  Active = "editorTextFocus && editorMode == visual"
  InputWhen = "textInputFocus && !editorTextFocus"
  Debug = "productMode == debug"
  G = GlobalTable

  EmacsUpcaseWordMacro = "base:emacs-upcase-word"
    ## `M-u`, GNU's `upcase-word`.
  EmacsDowncaseWordMacro = "base:emacs-downcase-word"
    ## `M-l`, GNU's `downcase-word`.

  EmacsMacros*: seq[BaseMacro] = @[
    ## The bodies of the macro rows below. The vocabulary has no word-case
    ## operation, so the run of characters at the caret is selected
    ## (`select-inner-word`), its case changed (`upper-case` / `lower-case`,
    ## which leave the changed text selected), and the mark deactivated
    ## (`deactivate-mark`): the selection collapses to its head, the end of
    ## that run, and the editor is back in insert mode, as after GNU's
    ## command, which deactivates the mark like any other buffer change. One
    ## key is one undo step, and undo gives back the caret, not the selected
    ## word (`replay-macro`).
    ##
    ## GNU's `upcase-word` / `downcase-word` change the text from the point to
    ## the end of the NEXT word, so they differ from these bodies wherever the
    ## caret is not at the start of a word
    ## (https://www.gnu.org/software/emacs/manual/html_node/emacs/Case.html):
    ##
    ## * inside a word, the whole word changes, not only the part after the
    ##   caret;
    ## * on whitespace or punctuation, the run at the caret is selected and
    ##   nothing changes, where GNU changes the next word (`hello| world`,
    ##   `foo|(bar)`, `foo|, bar`), so pressing the key again from a word's
    ##   end does not reach the next word — GNU's `M-u M-u M-u` changes three
    ##   words, these bodies two of them;
    ## * at the end of a line the newline is selected and the caret moves to
    ##   the next line, where GNU changes that line's first word;
    ## * at the end of the buffer, after a word, that word changes, where GNU
    ##   changes nothing.
    ##
    ## The word differs too, from any caret: the vocabulary's word takes in
    ## `_`, so `snake_case` is one word to these bodies (and to `M-f` / `M-b`,
    ## `M-d`, `M-DEL` and `C-S-Right` / `C-S-Left`). GNU's default syntax
    ## tables make `_` a symbol character, not a word one, so GNU's `M-u` at
    ## the start of `snake_case` changes `snake` only; only `superword-mode`
    ## treats a symbol as one word
    ## (https://www.gnu.org/software/emacs/manual/html_node/emacs/Misc-for-Programs.html).
    BaseMacro(id: EmacsUpcaseWordMacro,
              steps: @["select-inner-word", "upper-case", "deactivate-mark"]),
    BaseMacro(id: EmacsDowncaseWordMacro,
              steps: @["select-inner-word", "lower-case", "deactivate-mark"]),
  ]

  EmacsRows*: seq[BaseRow] = @[
    # --- §3.1 Motion, with the mark inactive and active --------------------
    BaseRow(chords: "Ctrl+F", operation: "editor.move-char-forward", whenText: Inactive),
    BaseRow(chords: "Ctrl+F", operation: "editor.extend-char-forward", whenText: Active),
    BaseRow(chords: "Ctrl+B", operation: "editor.move-char-backward", whenText: Inactive),
    BaseRow(chords: "Ctrl+B", operation: "editor.extend-char-backward", whenText: Active),
    BaseRow(chords: "Ctrl+N", operation: "editor.move-line-down", whenText: Inactive),
    BaseRow(chords: "Ctrl+N", operation: "editor.extend-line-down", whenText: Active),
    BaseRow(chords: "Ctrl+P", operation: "editor.move-line-up", whenText: Inactive),
    BaseRow(chords: "Ctrl+P", operation: "editor.extend-line-up", whenText: Active),
    BaseRow(chords: "Ctrl+A", operation: "editor.move-line-start", whenText: Inactive),
    BaseRow(chords: "Ctrl+A", operation: "editor.extend-line-start", whenText: Active),
    BaseRow(chords: "Ctrl+E", operation: "editor.move-line-end", whenText: Inactive),
    BaseRow(chords: "Ctrl+E", operation: "editor.extend-line-end", whenText: Active),
    # `M-m`, `back-to-indentation`: the first non-blank of the line. The
    # vocabulary's motion is smart Home's, so a second `M-m` from there goes
    # to column 0, where GNU's stays.
    BaseRow(chords: "Alt+M", operation: "editor.move-line-start-smart", whenText: Inactive),
    BaseRow(chords: "Alt+M", operation: "editor.extend-line-start-smart", whenText: Active),
    BaseRow(chords: "Alt+F", operation: "editor.move-group-forward", whenText: Inactive),
    BaseRow(chords: "Alt+F", operation: "editor.extend-group-forward", whenText: Active),
    BaseRow(chords: "Alt+B", operation: "editor.move-group-backward", whenText: Inactive),
    BaseRow(chords: "Alt+B", operation: "editor.extend-group-backward", whenText: Active),
    BaseRow(chords: "Alt+<", operation: "editor.move-doc-start", whenText: Inactive),
    BaseRow(chords: "Alt+<", operation: "editor.extend-doc-start", whenText: Active),
    BaseRow(chords: "Alt+>", operation: "editor.move-doc-end", whenText: Inactive),
    BaseRow(chords: "Alt+>", operation: "editor.extend-doc-end", whenText: Active),
    BaseRow(chords: "Ctrl+V", operation: "editor.move-page-down", whenText: Inactive),
    BaseRow(chords: "Ctrl+V", operation: "editor.extend-page-down", whenText: Active),
    BaseRow(chords: "Alt+V", operation: "editor.move-page-up", whenText: Inactive),
    BaseRow(chords: "Alt+V", operation: "editor.extend-page-up", whenText: Active),
    BaseRow(chords: "Alt+}", operation: "editor.move-paragraph-forward", whenText: Inactive),
    BaseRow(chords: "Alt+}", operation: "editor.extend-paragraph-forward", whenText: Active),
    BaseRow(chords: "Alt+{", operation: "editor.move-paragraph-backward", whenText: Inactive),
    BaseRow(chords: "Alt+{", operation: "editor.extend-paragraph-backward", whenText: Active),
    BaseRow(chords: "Right", operation: "editor.move-char-right", whenText: Inactive),
    BaseRow(chords: "Right", operation: "editor.extend-char-right", whenText: Active),
    BaseRow(chords: "Left", operation: "editor.move-char-left", whenText: Inactive),
    BaseRow(chords: "Left", operation: "editor.extend-char-left", whenText: Active),
    BaseRow(chords: "Down", operation: "editor.move-line-down", whenText: Inactive),
    BaseRow(chords: "Down", operation: "editor.extend-line-down", whenText: Active),
    BaseRow(chords: "Up", operation: "editor.move-line-up", whenText: Inactive),
    BaseRow(chords: "Up", operation: "editor.extend-line-up", whenText: Active),
    BaseRow(chords: "Home", operation: "editor.move-line-start", whenText: Inactive),
    BaseRow(chords: "Home", operation: "editor.extend-line-start", whenText: Active),
    BaseRow(chords: "End", operation: "editor.move-line-end", whenText: Inactive),
    BaseRow(chords: "End", operation: "editor.extend-line-end", whenText: Active),
    BaseRow(chords: "Ctrl+Home", operation: "editor.move-doc-start", whenText: Inactive),
    BaseRow(chords: "Ctrl+Home", operation: "editor.extend-doc-start", whenText: Active),
    BaseRow(chords: "Ctrl+End", operation: "editor.move-doc-end", whenText: Inactive),
    BaseRow(chords: "Ctrl+End", operation: "editor.extend-doc-end", whenText: Active),
    BaseRow(chords: "PageDown", operation: "editor.move-page-down", whenText: Inactive),
    BaseRow(chords: "PageDown", operation: "editor.extend-page-down", whenText: Active),
    BaseRow(chords: "PageUp", operation: "editor.move-page-up", whenText: Inactive),
    BaseRow(chords: "PageUp", operation: "editor.extend-page-up", whenText: Active),
    # --- §3.2 Shift-selection (`shift-select-mode`, on by default) ---------
    # A shift row extends whatever region there is: after `C-SPC` it extends
    # the region the mark started, where GNU's `handle-shift-selection` starts
    # a new region at the point.
    BaseRow(chords: "Shift+Right", operation: "editor.extend-char-right", whenText: "editorTextFocus"),
    BaseRow(chords: "Shift+Left", operation: "editor.extend-char-left", whenText: "editorTextFocus"),
    BaseRow(chords: "Shift+Down", operation: "editor.extend-line-down", whenText: "editorTextFocus"),
    BaseRow(chords: "Shift+Up", operation: "editor.extend-line-up", whenText: "editorTextFocus"),
    BaseRow(chords: "Shift+Home", operation: "editor.extend-line-start", whenText: "editorTextFocus"),
    BaseRow(chords: "Shift+End", operation: "editor.extend-line-end", whenText: "editorTextFocus"),
    BaseRow(chords: "Shift+PageDown", operation: "editor.extend-page-down",
            whenText: "editorTextFocus"),
    BaseRow(chords: "Shift+PageUp", operation: "editor.extend-page-up",
            whenText: "editorTextFocus"),
    BaseRow(chords: "Ctrl+Shift+Home", operation: "editor.extend-doc-start",
            whenText: "editorTextFocus"),
    BaseRow(chords: "Ctrl+Shift+End", operation: "editor.extend-doc-end",
            whenText: "editorTextFocus"),
    # `right-word` / `left-word`: `forward-word` / `backward-word` in
    # left-to-right text, so `M-f` / `M-b`'s operations, which also stop at
    # the start of a word: from the end of `alpha` in `alpha beta` the next
    # press goes to `beta`'s start, where GNU's goes on to its end. Their word
    # takes in `_`, where GNU's does not (`EmacsMacros`).
    BaseRow(chords: "Ctrl+Shift+Right", operation: "editor.extend-group-forward",
            whenText: "editorTextFocus"),
    BaseRow(chords: "Ctrl+Shift+Left", operation: "editor.extend-group-backward",
            whenText: "editorTextFocus"),

    # --- §3.3 The mark and the kill ring -----------------------------------
    BaseRow(chords: "Ctrl+Space", operation: "editor.set-mark", whenText: "editorTextFocus"),
    BaseRow(chords: "Ctrl+G", operation: "editor.deactivate-mark", whenText: "editorTextFocus"),
    BaseRow(chords: "Ctrl+X Ctrl+X", operation: "editor.exchange-point-and-mark", whenText: "editorTextFocus"),
    BaseRow(chords: "Ctrl+X H", operation: "editor.select-all", whenText: "editorTextFocus"),
    BaseRow(chords: "Ctrl+K", operation: "editor.kill-line", whenText: Writable),
    BaseRow(chords: "Ctrl+W", operation: "editor.kill-region", whenText: Writable),
    BaseRow(chords: "Alt+W", operation: "editor.copy-region", whenText: "editorTextFocus"),
    BaseRow(chords: "Ctrl+Y", operation: "editor.yank", whenText: Writable),
    BaseRow(chords: "Alt+Y", operation: "editor.yank-pop", whenText: Writable),

    # --- §3.4 Editing --------------------------------------------------------
    BaseRow(chords: "Ctrl+D", operation: "editor.delete-char-forward", whenText: Writable),
    BaseRow(chords: "Delete", operation: "editor.delete-char-forward", whenText: Writable),
    BaseRow(chords: "Backspace", operation: "editor.delete-char-backward", whenText: Writable),
    BaseRow(chords: "Alt+D", operation: "editor.delete-group-forward", whenText: Writable),
    BaseRow(chords: "Alt+Backspace", operation: "editor.delete-group-backward", whenText: Writable),
    BaseRow(chords: "Enter", operation: "editor.insert-newline-and-indent", whenText: Writable),
    BaseRow(chords: "Ctrl+O", operation: "editor.split-line", whenText: Writable),
    BaseRow(chords: "Ctrl+T", operation: "editor.transpose-chars", whenText: Writable),
    BaseRow(chords: "Tab", operation: "editor.insert-tab", whenText: Writable),
    BaseRow(chords: "Ctrl+X Tab", operation: "editor.indent-selection", whenText: Writable),
    BaseRow(chords: "Alt+;", operation: "editor.toggle-comment", whenText: Writable),
    BaseRow(chords: "Ctrl+X Ctrl+U", operation: "editor.upper-case", whenText: Writable),
    BaseRow(chords: "Ctrl+X Ctrl+L", operation: "editor.lower-case", whenText: Writable),
    # `upcase-word` / `downcase-word`: macro rows (`EmacsMacros`).
    BaseRow(chords: "Alt+U", operation: "editor.replay-macro(" & EmacsUpcaseWordMacro & ")",
            whenText: Writable),
    BaseRow(chords: "Alt+L", operation: "editor.replay-macro(" & EmacsDowncaseWordMacro & ")",
            whenText: Writable),
    # `transpose-lines`: the caret's line and the one above trade places, as
    # `swap-line-up` moves them. The caret stays on the moved line, where GNU
    # puts the point on the line after the pair, so pressing it again moves
    # the same line further up (GNU's drags it down); on the first line it
    # does nothing (GNU's swaps the first two lines), and on a last line with
    # no final newline it adds none (GNU's adds one).
    BaseRow(chords: "Ctrl+X Ctrl+T", operation: "editor.swap-line-up", whenText: Writable),
    # `delete-indentation`: GNU joins the caret's line to the PREVIOUS one;
    # `join-lines` joins the next line to the caret's. So on the buffer's
    # last line, whose next line is the empty one after the final newline, it
    # removes that newline and leaves a trailing space (GNU's joins the last
    # line to the one above). `join-lines` also leaves a trailing space when
    # the next line is blank, and with the mark active it joins every line of
    # the region and the line after it.
    BaseRow(chords: "Alt+^", operation: "editor.join-lines", whenText: Writable),
    # `comment-line`. GNU's moves the point to the next line, so repeated
    # presses comment successive lines; `toggle-comment` leaves the caret on
    # its line, so a second press uncomments it.
    BaseRow(chords: "Ctrl+X Ctrl+;", operation: "editor.toggle-comment", whenText: Writable),
    # `kill-whole-line`, without the kill ring (as `M-d`'s word, above).
    BaseRow(chords: "Ctrl+Shift+Backspace", operation: "editor.delete-line",
            whenText: Writable),
    BaseRow(chords: "Ctrl+/", operation: "editor.undo", whenText: Writable),
    BaseRow(chords: "Ctrl+X U", operation: "editor.undo", whenText: Writable),
    BaseRow(chords: "Ctrl+Shift+/", operation: "editor.redo", whenText: Writable),

    # --- §3.5 Files ------------------------------------------------------------
    BaseRow(chords: "Ctrl+X Ctrl+S", operation: "editor.save",
            whenText: "editorFocus && productMode == edit"),
    BaseRow(chords: "Ctrl+X Ctrl+W", operation: "editor.save-as",
            whenText: "editorFocus && productMode == edit"),
    BaseRow(chords: "Ctrl+X S", operation: "editor.save-all", whenText: "productMode == edit"),

    # --- §3.6 Search, the palette and the editor pane --------------------------
    BaseRow(chords: "Ctrl+S", operation: "find.open", whenText: "editorFocus"),
    BaseRow(chords: "Ctrl+R", operation: "find.open-backward", whenText: "editorFocus"),
    # PLAT-70 Part C (§4.5): `M-s .`, `isearch-forward-symbol-at-point`.
    BaseRow(chords: "Alt+S .", operation: "find.open-symbol-at-caret",
            whenText: "editorFocus"),
    BaseRow(chords: "Alt+%", operation: "find.open-replace",
            whenText: "editorFocus && !editorReadOnly"),
    BaseRow(chords: "Alt+G G", operation: "palette.go-to-line", whenText: "editorFocus"),
    # `next-error` / `previous-error`: in Emacs they walk `grep` output.
    BaseRow(chords: "Alt+G N", operation: "search.next-result", table: G),
    BaseRow(chords: "Alt+G P", operation: "search.previous-result", table: G),
    # Find in Files' field: isearch's `M-c` / `M-r`, and `M-w` for the word
    # toggle (isearch's `M-s w` is a prefix the field does not have).
    BaseRow(chords: "Alt+C", operation: "search.toggle-case",
            whenText: "searchInputFocus", table: G),
    BaseRow(chords: "Alt+W", operation: "search.toggle-whole-word",
            whenText: "searchInputFocus", table: G),
    BaseRow(chords: "Alt+R", operation: "search.toggle-regex",
            whenText: "searchInputFocus", table: G),
    BaseRow(chords: "Ctrl+L", operation: "editor.center-on-pointer", whenText: "editorTextFocus"),
    BaseRow(chords: "Alt+X", operation: "palette.open-commands", table: G),
    # GNU binds `<menu>` to `execute-extended-command` (PLAT-70 Part E): under
    # this base the application key is `M-x`, and the context menu is the
    # palette's Show Context Menu.
    BaseRow(chords: "Menu", operation: "palette.open-commands", table: G),

    # --- §3.7 Windows, buffers and the session ---------------------------------
    BaseRow(chords: "Alt+`", operation: "menu.open", table: G),
    BaseRow(chords: "Ctrl+X O", operation: "layout.focus-next-pane", table: G),
    BaseRow(chords: "Ctrl+X 1", operation: "layout.maximize-pane", table: G),
    # Layout-Gestures §5.4 (D1): unbound in Emacs 30.1's `window-prefix-map`.
    BaseRow(chords: "Ctrl+X W A", operation: "layout.arrange-mode", table: G),
    # Layout-Gestures §5.4: GNU Emacs 30.1's window bindings (`lisp/window.el`).
    BaseRow(chords: "Ctrl+X 2", operation: "layout.split-out-down", table: G),
    BaseRow(chords: "Ctrl+X 3", operation: "layout.split-out-right", table: G),
    BaseRow(chords: "Ctrl+X +", operation: "layout.equalize", table: G),
    BaseRow(chords: "Ctrl+X ^", operation: "layout.grow-down(edge)", table: G),
    BaseRow(chords: "Ctrl+X }", operation: "layout.grow-right(edge)", table: G),
    BaseRow(chords: "Ctrl+X {", operation: "layout.shrink-right(edge)", table: G),
    BaseRow(chords: "Ctrl+X W ^ F", operation: "layout.move-pane-to-new-window", table: G),
    BaseRow(chords: "Ctrl+X W 2", operation: "layout.move-to-edge-down", table: G),
    BaseRow(chords: "Ctrl+X W 3", operation: "layout.move-to-edge-right", table: G),
    BaseRow(chords: "Ctrl+X B", operation: "session-tabs.next-recent", table: G),
    BaseRow(chords: "Ctrl+X Right", operation: "session-tabs.next", table: G),
    BaseRow(chords: "Ctrl+X Left", operation: "session-tabs.previous", table: G),
    BaseRow(chords: "Ctrl+X K", operation: "session-tabs.close", table: G),
    BaseRow(chords: "Ctrl+X Ctrl+F", operation: "session.open-file", table: G),
    BaseRow(chords: "Ctrl+X Ctrl+Q", operation: "editor.toggle-read-only", table: G),
    BaseRow(chords: "Ctrl+X Ctrl+C", operation: "app.quit", table: G),
    # PLAT-70 (Horizontal-Overflow.md §4.4): GNU `scroll-left` (`C-x <`) moves
    # the TEXT left, so the view right; `scroll-right` the other way.
    BaseRow(chords: "Ctrl+X <", operation: "view.scroll-right-half",
            whenText: OutputPanesWhen, table: G),
    BaseRow(chords: "Ctrl+X >", operation: "view.scroll-left-half",
            whenText: OutputPanesWhen, table: G),
    BaseRow(chords: "Ctrl+G", operation: "layout.cancel-drag", whenText: "dragActive", table: G),

    # --- §3.8 Debugging: GUD's prefix and the desktop's F-keys ------------------
    BaseRow(chords: "Ctrl+X Ctrl+A Ctrl+N", operation: "debugger.step-over", whenText: Debug,
            table: G),
    BaseRow(chords: "Ctrl+X Ctrl+A Ctrl+S", operation: "debugger.step-into", whenText: Debug,
            table: G),
    BaseRow(chords: "Ctrl+X Ctrl+A Ctrl+F", operation: "debugger.step-out", whenText: Debug,
            table: G),
    BaseRow(chords: "Ctrl+X Ctrl+A Ctrl+R", operation: "debugger.continue", whenText: Debug,
            table: G),
    BaseRow(chords: "Ctrl+X Ctrl+A Ctrl+B", operation: "editor.toggle-breakpoint",
            whenText: "editorFocus", table: G),
    # Editor-Pane.md § Inline breakpoints: GUD names no column breakpoint, so
    # the desktop's F-key (§3.8's rule).
    BaseRow(chords: "Shift+F9", operation: "editor.toggle-inline-breakpoint",
            whenText: "editorFocus", table: G),
    BaseRow(chords: "Enter", operation: "editor.toggle-tracepoint",
            whenText: "editorTextFocus && editorReadOnly && " & Debug),
    BaseRow(chords: "F8", operation: "debugger.continue", whenText: Debug, table: G),
    BaseRow(chords: "F2", operation: "debugger.continue", whenText: Debug, table: G),
    BaseRow(chords: "Shift+F8", operation: "debugger.reverse-continue", whenText: Debug, table: G),
    BaseRow(chords: "F10", operation: "debugger.step-over", whenText: Debug, table: G),
    BaseRow(chords: "Shift+F10", operation: "debugger.reverse-step-over", whenText: Debug,
            table: G),
    BaseRow(chords: "F11", operation: "debugger.step-into", whenText: Debug, table: G),
    BaseRow(chords: "Shift+F11", operation: "debugger.reverse-step-into", whenText: Debug,
            table: G),
    BaseRow(chords: "F12", operation: "debugger.step-out", whenText: Debug, table: G),
    BaseRow(chords: "Shift+F12", operation: "debugger.reverse-step-out", whenText: Debug,
            table: G),
    BaseRow(chords: "Alt+F10", operation: "debugger.step-over-statement", whenText: Debug,
            table: G),
    BaseRow(chords: "Alt+Shift+F10", operation: "debugger.reverse-step-over-statement",
            whenText: Debug, table: G),
    BaseRow(chords: "Shift+F5", operation: "debugger.stop", whenText: Debug, table: G),
    BaseRow(chords: "F5", operation: "debugger.continue", whenText: Debug, table: G),
    BaseRow(chords: "Ctrl+Shift+F5", operation: "debugger.restart", whenText: Debug, table: G),
    BaseRow(chords: "Ctrl+F5", operation: "session.toggle-product-mode", table: G),
    # PLAT-70 Part E: the desktop's chord for the focused variable's value
    # origin (no GNU equivalent), as this section takes the desktop's F-keys.
    BaseRow(chords: "Ctrl+Shift+O", operation: "variables.show-value-origin",
            whenText: "productMode == debug && listFocus && !textInputFocus && paneKind == state",
            table: G),

    # --- §3.9 isearch: the find widget's layer ----------------------------------
    BaseRow(chords: "Ctrl+S", operation: "find.next", whenText: "findWidgetVisible",
            table: FindTable),
    BaseRow(chords: "Ctrl+R", operation: "find.previous", whenText: "findWidgetVisible",
            table: FindTable),
    BaseRow(chords: "Alt+C", operation: "find.toggle-case", whenText: "findWidgetVisible",
            table: FindTable),
    BaseRow(chords: "Alt+R", operation: "find.toggle-regex", whenText: "findWidgetVisible",
            table: FindTable),
    # PLAT-70 Part C (Find-And-Incremental-Search.md §3.5, §4.5): `RET`
    # accepts (`isearch-exit`), `C-g` restores the starting point
    # (`isearch-abort`, which `find.close` did not), `C-w` pulls the next
    # word of the buffer into the query (`isearch-yank-word-or-char`) — in
    # this layer only, so `kill-region` is unaffected outside it.
    BaseRow(chords: "Enter", operation: "find.accept", whenText: "findInputFocus",
            table: FindTable),
    BaseRow(chords: "Ctrl+G", operation: "find.cancel", whenText: "findWidgetVisible",
            table: FindTable),
    BaseRow(chords: "Ctrl+W", operation: "find.yank-word", whenText: "findWidgetVisible",
            table: FindTable),

    # --- §3.10 The minibuffer: single-line inputs --------------------------------
    BaseRow(chords: "Ctrl+F", operation: "input.move-right", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Right", operation: "input.move-right", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Ctrl+B", operation: "input.move-left", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Left", operation: "input.move-left", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Alt+F", operation: "input.move-word-right", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Alt+B", operation: "input.move-word-left", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Ctrl+A", operation: "input.move-start", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Home", operation: "input.move-start", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Ctrl+E", operation: "input.move-end", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "End", operation: "input.move-end", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Backspace", operation: "input.delete-backward", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Ctrl+D", operation: "input.delete-forward", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Delete", operation: "input.delete-forward", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Alt+Backspace", operation: "input.delete-word-backward", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Alt+D", operation: "input.delete-word-forward", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Ctrl+Y", operation: "input.paste", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Ctrl+/", operation: "input.undo", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Alt+P", operation: "input.history-previous", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Up", operation: "input.history-previous", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Alt+N", operation: "input.history-next", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Down", operation: "input.history-next", whenText: InputWhen,
            table: InputTable),
    BaseRow(chords: "Tab", operation: "input.complete", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Enter", operation: "input.commit", whenText: InputWhen, table: InputTable),
    BaseRow(chords: "Ctrl+G", operation: "input.cancel", whenText: InputWhen, table: InputTable),

    # --- §3.11 Completions: the palette's layer ----------------------------------
    BaseRow(chords: "Ctrl+N", operation: "palette.focus-next", table: PaletteTable),
    BaseRow(chords: "Down", operation: "palette.focus-next", table: PaletteTable),
    BaseRow(chords: "Ctrl+P", operation: "palette.focus-previous", table: PaletteTable),
    BaseRow(chords: "Up", operation: "palette.focus-previous", table: PaletteTable),
    BaseRow(chords: "Ctrl+V", operation: "palette.focus-page-down", table: PaletteTable),
    BaseRow(chords: "Alt+V", operation: "palette.focus-page-up", table: PaletteTable),
    BaseRow(chords: "Enter", operation: "palette.accept", table: PaletteTable),
    BaseRow(chords: "Ctrl+G", operation: "palette.close", table: PaletteTable),

    # --- §3.12 List buffers and menus ---------------------------------------------
    BaseRow(chords: "Up", operation: "list.focus-previous", whenText: "listFocus", table: ListTable),
    BaseRow(chords: "Ctrl+P", operation: "list.focus-previous", whenText: "listFocus",
            table: ListTable),
    BaseRow(chords: "Down", operation: "list.focus-next", whenText: "listFocus", table: ListTable),
    BaseRow(chords: "Ctrl+N", operation: "list.focus-next", whenText: "listFocus",
            table: ListTable),
    BaseRow(chords: "PageUp", operation: "list.focus-page-up", whenText: "listFocus",
            table: ListTable),
    BaseRow(chords: "PageDown", operation: "list.focus-page-down", whenText: "listFocus",
            table: ListTable),
    BaseRow(chords: "Home", operation: "list.focus-first", whenText: "listFocus", table: ListTable),
    BaseRow(chords: "End", operation: "list.focus-last", whenText: "listFocus", table: ListTable),
    BaseRow(chords: "Left", operation: "list.collapse", whenText: "treeFocus", table: ListTable),
    BaseRow(chords: "Right", operation: "list.expand", whenText: "treeFocus", table: ListTable),
    BaseRow(chords: "Space", operation: "list.toggle-expand", whenText: "treeFocus",
            table: ListTable),
    BaseRow(chords: "Enter", operation: "list.activate", whenText: "listFocus", table: ListTable),
    BaseRow(chords: "Ctrl+G", operation: "list.clear-selection",
            whenText: "listFocus && !dragActive",
            table: ListTable),
    BaseRow(chords: "Ctrl+S", operation: "list.filter", whenText: "listFocus", table: ListTable),
    # PLAT-70 Part B (Horizontal-Overflow.md §5.3): `display-local-help`, the
    # help at point — the focused row's full text under it.
    BaseRow(chords: "Ctrl+H .", operation: "list.show-detail", whenText: "listFocus",
            table: ListTable),
    BaseRow(chords: "Up", operation: "context-menu.focus-previous", table: ContextMenuTable),
    BaseRow(chords: "Ctrl+P", operation: "context-menu.focus-previous", table: ContextMenuTable),
    BaseRow(chords: "Down", operation: "context-menu.focus-next", table: ContextMenuTable),
    BaseRow(chords: "Ctrl+N", operation: "context-menu.focus-next", table: ContextMenuTable),
    BaseRow(chords: "Right", operation: "context-menu.enter-submenu", table: ContextMenuTable),
    BaseRow(chords: "Left", operation: "context-menu.leave-submenu", table: ContextMenuTable),
    BaseRow(chords: "Enter", operation: "context-menu.accept", table: ContextMenuTable),
    BaseRow(chords: "Ctrl+G", operation: "context-menu.close", table: ContextMenuTable),
  ]
