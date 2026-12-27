## test_ctf_m6_session_parts_keys.nim -- the key that switches an opened
## Agent Harbor session's tab between its activity and its changes (CTF-M6;
## Agent-Harbor-Front-End.md "A session's changes in its tab").
##
## Pinned under every base (CUA, Emacs, Vim, Kakoune) and as both native
## hosts deliver keys: `c` in the activity shows the changes, `c` in the
## changes shows the activity, and neither is taken outside the tab or while
## the composer's field is typed into.
##
## No mocks: the real router over each base's real rows.

import std/unittest
import ../../keymap/[base_keymaps, context_keys, keymap_router, scope_path, editing_keymap]
import ../../../../common/key_names
import ../../../headless_app/agent_harbor_session_parts
from ../../views/agent_harbor_session_composer_words import SessionComposerFieldInput

const
  Bases = [bkCua, bkEmacs, bkVim, bkKakoune]
  Deliveries = [
    KeyDelivery(frontEnd: feGpui, platform: pkLinux, keyProtocol: kpNative),
    KeyDelivery(frontEnd: feTerminal, platform: pkLinux, keyProtocol: kpKitty)]

let window = element(ekWindow, "window")

proc resolved(base: BaseKeymap; path: ScopePath; delivery: KeyDelivery): EditingResolution =
  var router = initKeymapRouter(base, delivery)
  router.route(SessionFacts(), path, nmNormal, "c", 0)

suite "CTF-M6: switching a session's tab between its activity and its changes":
  test "c shows the other part, under every base":
    for delivery in Deliveries:
      for base in Bases:
        checkpoint $base & " " & $delivery.frontEnd
        let toChanges = resolved(base, @[window, pane(SessionActivityScope)], delivery)
        check toChanges.kind == erOperation
        check toChanges.operation == showOperation(spChanges)
        let toActivity = resolved(base, @[window, pane(ChangesPanelScope)], delivery)
        check toActivity.kind == erOperation
        check toActivity.operation == showOperation(spActivity)

  test "c is typed in the composer's field, and is not the tab's outside it":
    for delivery in Deliveries:
      for base in Bases:
        checkpoint $base & " " & $delivery.frontEnd
        check resolved(base, @[window, pane(SessionComposerScope),
          element(ekInput, SessionComposerFieldInput)], delivery).kind == erCharacter
        check resolved(base, @[window], delivery).operation notin
          [showOperation(spChanges), showOperation(spActivity)]
