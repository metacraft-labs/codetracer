## test_ctf_m13_session_composer_keys.nim -- the keys of an opened Agent
## Harbor session's composer (CTF-M13 (b); Agent-Harbor-Front-End.md "Driving a
## session from its tab").
##
## What is pinned, under every base (CUA, Emacs, Vim, Kakoune):
##   * `a` in the session's activity is `session-composer.focus`: it gives the
##     composer's field the focus. Not `i`, which is INSPECT's entry under the
##     Vim and Kakoune bases (CodeTracer-TUI.md §4.1), and stays so outside the
##     activity;
##   * while the composer's field has the focus (an input on the focus path),
##     a printable key is typed, Enter is `input.commit` (Send) and the base's
##     cancel key, Escape (Ctrl+G under Emacs), is `input.cancel` (back to the
##     activity, nothing sent); the same for the held card's answer field.
##
## No mocks: the real router over each base's real rows.

import std/unittest
import ../../keymap/[base_keymaps, context_keys, keymap_router, scope_path, editing_keymap]
import ../../../../common/key_names
import ../../views/agent_harbor_session_composer_words

const
  Bases = [bkCua, bkEmacs, bkVim, bkKakoune]
  Deliveries = [
    KeyDelivery(frontEnd: feGpui, platform: pkLinux, keyProtocol: kpNative),
    KeyDelivery(frontEnd: feTerminal, platform: pkLinux, keyProtocol: kpKitty)]
    ## As the GPUI window and the terminal deliver keys (`edit_arm`'s
    ## `GpuiDelivery`; the terminal's detected protocol, kitty here as in
    ## `test_native_text_field_scope`).

let activityPath = @[element(ekWindow, "window"), pane(SessionActivityScope)]
let composerFieldPath = @[element(ekWindow, "window"), pane(SessionComposerScope),
                          element(ekInput, SessionComposerFieldInput)]
let answerFieldPath = @[element(ekWindow, "window"), pane(InboxPanelScope),
                        element(ekInput, InboxAnswerFieldInput)]

proc resolved(base: BaseKeymap; path: ScopePath; key: string;
              delivery = Deliveries[0]): EditingResolution =
  var router = initKeymapRouter(base, delivery)
  router.route(SessionFacts(), path, nmNormal, key, 0)

suite "focusing the composer":
  test "a in the activity gives the composer's field the focus, under every base":
    for delivery in Deliveries:
      for base in Bases:
        let res = resolved(base, activityPath, "a", delivery)
        checkpoint $base & " " & $delivery.frontEnd
        check res.kind == erOperation
        check res.operation == SessionComposerFocusOperation

  test "i is not taken from INSPECT outside the activity":
    for base in [bkVim, bkKakoune]:
      let res = resolved(base, @[element(ekWindow, "window")], "i")
      checkpoint $base
      check res.operation == "inspect.open"

suite "a focused field":
  test "a letter is typed, Enter sends and Escape leaves, under every base":
    for delivery in Deliveries:
      for path in [composerFieldPath, answerFieldPath]:
        for base in Bases:
          checkpoint $base & " " & $delivery.frontEnd & " " & $path[^1]
          check resolved(base, path, "x", delivery).kind == erCharacter
          check resolved(base, path, "a", delivery).kind == erCharacter
          let enter = resolved(base, path, "Enter", delivery)
          check enter.kind == erOperation and enter.operation == "input.commit"
          # The base's cancel key: Escape, or Ctrl+G under Emacs, which
          # leaves Escape unbound in a field (`emacs_keymap`'s input rows).
          let cancelKey = if base == bkEmacs: "Ctrl+g" else: "Esc"
          let escape = resolved(base, path, cancelKey, delivery)
          check escape.kind == erOperation and escape.operation == "input.cancel"
          let back = resolved(base, path, "Backspace", delivery)
          check back.kind == erOperation and back.operation == "input.delete-backward"
