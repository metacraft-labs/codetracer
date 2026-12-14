## test_zgui_low_level_columns.nim — the Low Level Code pane's address column
## in the zgui front end, as the desktop lays it out
## (`styles/components/low_level_editor.styl`): the column fits the address
## (it is at least 5em wide), and 1em separates the address from the
## mnemonic beside it.
##
## A native listing's offset is the instruction's runtime address, 15 to 20
## decimal digits. A fixed column cut a long one off under the mnemonic and
## left a short one far from it.
##
## What is measured is zgui's own layout: where an address's text run ends
## and where the instruction's text box starts, in device pixels, at the
## pane's 13px code face (1em = 13px).
##
## Run (needs the isonim-zgui shim on the library path, as `just test-zgui`
## puts it):
##   nim c -r --path:src/frontend/viewmodel src/frontend/zgui/tests/test_zgui_low_level_columns.nim
##
## ## The one stand-in
##
## The listing is the shipped `LowLevelCodeVM`'s, built from a real
## disassembly answer through `applyAsmAnswer`. Its store needs a backend to
## exist, and nothing here sends a request, so the store gets
## `MockBackendService`, the stand-in the ViewModel testing architecture names
## for that. zgui is the real runtime on its headless platform (`zrNowhere`:
## every stage but drawing).

import std/[json, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[renderer, testing]
import isonim/viewmodel

import ../../viewmodel/backend/[backend_service, mock_backend]
import ../../viewmodel/store/[replay_data_store, types]
import viewmodels/low_level_code_vm
import ../app/zgui_low_level

var countedAssertions = 0
const ExpectedAssertions = 8

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Em = 13'f32
    ## The pane's code face size (`.ct-ll-rows`).
  ## Three addresses: 15 digits (an ASLR address), 19 digits (the widest a
  ## signed 64-bit offset prints in), and 15 digits again for the row after.
  Listing = """{"address":140737353879552,"error":"","instructions":[
    {"name":"push","args":"rbp","other":"","offset":140737353879552,"highLevelPath":"main.c","highLevelLine":13},
    {"name":"mov","args":"rbp,rsp","other":"","offset":9223372036854775800,"highLevelPath":"main.c","highLevelLine":13},
    {"name":"ret","args":"","other":"","offset":140737353879553,"highLevelPath":"main.c","highLevelLine":14}]}"""

proc listing(): LowLevelCodeVM =
  let mock = newMockBackendService(autoRespond = true)
  result = createLowLevelCodeVM(createReplayDataStore(mock.toBackendService()))
  result.applyAsmAnswer(parseJson(Listing),
                        AsmFunctionLocation(path: "main.c", name: "main", line: 13))

proc childWithClass(r: ZguiRenderer; n: ZguiNode; cls: string): ZguiNode =
  var c = r.firstChild(n)
  while not c.isNil:
    if getAttribute(c, "class") == cls: return c
    c = r.nextSibling(c)
  noNode

type Measured = object
  address: string
  addressEnd, mnemonicStart, offsetEnd, offsetWidth: float32

const ProbeCss = """
.ct-ll-probe { position: absolute; left: 0; top: 0; display: inline-block;
  font-family: monospace; font-size: 13px; white-space: pre; padding: 0;
  border: 0; }
"""
  ## A run of the pane's code face on its own, as wide as its text: what an
  ## address takes to draw, whatever box the pane gives it.

proc textWidth(r: ZguiRenderer; root: ZguiNode; text: string): float32 =
  let probe = r.createElement("span")
  r.setAttribute(probe, "class", "ct-ll-probe")
  r.appendChild(probe, r.createTextNode(text))
  root.mount(probe)
  discard settle()
  let box = probe.borderBox()
  doAssert box.ok, "the probe is not laid out"
  result = box.w
  r.removeChild(root, probe)

proc measure(r: ZguiRenderer; root, row: ZguiNode): Measured =
  ## Where the address's text ends (its cell's text starts at the cell's
  ## content box, and runs as wide as the code face draws it), where the cell
  ## ends, and where the instruction's text starts.
  let offset = r.childWithClass(row, "ct-ll-offset")
  let text = r.childWithClass(row, "ct-ll-text")
  doAssert not offset.isNil and not text.isNil, "the row has no offset or text cell"
  let address = textContent(offset)
  let width = r.textWidth(root, address)
  let content = offset.contentBox()
  let cell = offset.borderBox()
  let start = text.contentBox()
  doAssert content.ok and cell.ok and start.ok, "the row is not laid out"
  Measured(address: address, addressEnd: content.x + width,
           mnemonicStart: start.x, offsetEnd: cell.x + cell.w,
           offsetWidth: cell.w)

suite "the Low Level Code pane's address column":
  test "every address fits its column, with 1em before the mnemonic":
    withHeadless(ZguiLowLevelCss & ProbeCss, zrNowhere, root):
      let r = ZguiRenderer()
      let vm = listing()
      defer: vm.dispose()
      let pane = renderLowLevel(r, vm)
      root.mount(pane.el)
      discard settle()
      var instructions: seq[ZguiNode]
      for i, row in pane.rows:
        if row.kind == lrkInstruction: instructions.add pane.rowEls[i]
      ck instructions.len == 3
      for el in instructions:
        let m = r.measure(root, el)
        let said = m.address & ": address ends at " & $m.addressEnd &
                   ", its cell at " & $m.offsetEnd &
                   ", the mnemonic starts at " & $m.mnemonicStart
        echo "    ", said
        checkpoint(said)
        # The whole address is drawn inside its cell, not under the mnemonic.
        ck m.addressEnd <= m.offsetEnd + 0.5
        # 1em separates it from the mnemonic: no less (a single space, or
        # none), and no more (a fixed column a short address does not fill).
        ck abs((m.mnemonicStart - m.addressEnd) - Em) <= 1.0
      # The column holds at least 5em, as the desktop's minmax(5em, …).
      ck r.measure(root, instructions[0]).offsetWidth >= 5 * Em - 0.5

  whenEveryTestRan "every assertion ran":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
