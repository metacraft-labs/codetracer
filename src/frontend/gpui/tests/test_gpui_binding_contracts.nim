## test_gpui_binding_contracts.nim — what the PLAT-21 GPUI binding
## (`frontend/view_vocabulary/gpui_binding`) promises beyond the cases its own
## suites drive, held through the real isonim-gpui shim.
##
## `test_gpui_vocabulary_binding.nim` and `test_gpui_key_delivery.nim` render
## one all-entries view and send keys through the binding's own encoder, edit
## ASCII values, and never read a column width or a picture error on an image
## without a picture. The cases here hold the rest of the documented contract:
##
##   * **a compositor key, as GPUI names it, means the key it is.** The shim
##     hands `gpui::Keystroke.key` through verbatim, and gpui's Linux platform
##     names the keys in `keystroke_from_xkb` (vendored in isonim-gpui at
##     `rust/vendor/gpui-pre-linux/src/linux/platform.rs`): `Keysym::Return`
##     is `"enter"`, `Keysym::BackSpace` is `"backspace"`, and so on. A payload
##     spelled that way must decode to the vocabulary's key and act;
##   * an `Input` edited on GPUI moves over grapheme CLUSTERS, as the web's
##     and the terminal's do: Backspace after `e` + U+0301 deletes both runes;
##   * `tableColumnWidthsPx` sizes every column but the last, which takes the
##     rest of the row;
##   * `PictureErrorAttribute` is set only on an `Image` whose picture did not
##     decode — an `Image` with no picture draws its alt text and reports no
##     error;
##   * a re-render releases the OLD tree's focus: the element that held focus
##     before the re-render holds none after it.
##
## Like the suites it extends, this file has no mocks: `GpuiRenderer` and the
## element tree are isonim-gpui's own, reached through the Rust shim's
## `extern "C"` surface (built without `gpui-backend`, so a shadow tree and a
## render plan, not a window).
##
## ## COUNTED ASSERTIONS (Verification-Harness-Traps §4c)

import std/[tables, unittest]
import ../../../common/assertion_tally

import isonim_gpui/renderer
import isonim_gpui/bindings

import ../../../common/view_vocabulary
import ../../../common/png
import ../../view_vocabulary/gpui_binding as gbind

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 50
  ## Written from a run; see the whole-run check at the end of the file.

proc fresh(view: ViewNode): GpuiBinding =
  ## A new element store per case, so no case reads another's elements,
  ## listeners or focus.
  gpui_reset_tree()
  resetCallbacks()
  renderGpui(GpuiRenderer(), view)

proc says(b: GpuiBinding; key: string): string =
  ## One fact (`id.field`) as the shim's element store holds it.
  for f in b.readGpuiFacts():
    if f.id & "." & f.field == key: return f.value
  "<absent>"

const GpuiKeyNames = [
  ## gpui's own names (`keystroke_from_xkb`, see the header) for every named
  ## key of the vocabulary that a keysym produces without a modifier.
  ("enter", kEnter), ("space", kSpace), ("escape", kEscape),
  ("tab", kTab), ("backspace", kBackspace), ("delete", kDelete),
  ("left", kLeft), ("right", kRight), ("up", kUp), ("down", kDown),
  ("home", kHome), ("end", kEnd)]

suite "a key spelled the way GPUI spells it":

  test "every named key decodes from GPUI's own name, and encodes back to it":
    for (name, k) in GpuiKeyNames:
      checkpoint "gpui key name: " & name
      ck keyFromGpuiKeystroke(GpuiKeystroke(name: name)).key == k
      ck gpuiKeystroke(k).name == name
    # A back-tab is gpui's `tab` with the shift modifier
    # (`Keysym::ISO_Left_Tab => "tab"`), not a name of its own.
    ck keyFromGpuiKeystroke(
      GpuiKeystroke(name: "tab", modifiers: {gmShift})).key == kBackTab

  test "a compositor's Return, delivered as GPUI names it, toggles a Checkbox":
    let b = fresh(viewCollapsible("form", "Form",
      @[viewCheckbox("wrap", "Wrap long values")], expanded = true))
    ck b.says("wrap.checked") == "false"
    # The payload a window's key event carries, written out rather than
    # built with `gpuiPayloadFor`, so the binding's encoder is not the one
    # spelling it.
    ck fireEvent(b.nodes["wrap"], KeyDownEventName,
                 GpuiEvent(kind: gekKeyDown, key: "enter")) == 1
    ck b.nodes["wrap"].lastEventKey() == "enter"
    ck b.lastOutcome.handled
    ck b.lastOutcome.transition == trCheck
    b.rerender()
    ck b.says("wrap.checked") == "true"

suite "an Input on GPUI edits what a reader sees as characters":

  test "Backspace after a combining sequence deletes the whole character":
    # `cafe` + U+0301 reads as four characters, the last of them
    # two runes; the caret stands after it.
    let b = fresh(viewInput("name", "cafe\u0301", cursor = 4))
    ck b.says("name.cursor") == "4"
    let o = b.sendKey("name", kBackspace)
    ck o.handled
    ck b.says("name.text") == "caf"
    ck b.says("name.cursor") == "3"

suite "a table's columns line up across rows":

  test "every column but the last is as wide as its widest cell":
    let v = viewTable("tbl", @["name", "value", "note"],
                      @[@["alpha", "1", "first"], @["b", "12345678", "x"]])
    let widths = tableColumnWidthsPx(v)
    # The LAST column is unsized: it takes the rest of the row.
    ck widths.len == 2
    ck widths[0] == 5 * TableCellEmPx   # "alpha", wider than its header
    ck widths[1] == 8 * TableCellEmPx   # "12345678"

suite "an Image without a picture is not a broken picture":

  test "no picture: the alt text is drawn and no picture error is reported":
    let b = fresh(viewCollapsible("pics", "pictures", @[
      viewImage("none", "image/png", "no picture", 2048),
      viewImage("bad", "image/png", "a broken picture",
                picture = PngSignature & "not a png body")], expanded = true))
    # The positive control: a picture that does not decode says why.
    ck renderer.getAttribute(b.nodes["bad"], PictureErrorAttribute).len > 0
    ck renderer.getAttribute(b.nodes["none"], PictureErrorAttribute) == ""
    ck renderer.getAttribute(b.nodes["none"], "data-gpui-image") == ""
    ck b.ownTextOf("none") == "no picture"

suite "a re-render and focus":

  test "the element that held focus before a re-render holds none after it":
    let b = fresh(viewCollapsible("form", "Form",
      @[viewCheckbox("wrap", "Wrap long values")], expanded = true))
    let before = b.nodes["wrap"]
    ck b.focusNode("wrap")
    ck isFocused(before)
    # A handled key re-renders the view into a NEW element tree.
    ck b.sendKey("wrap", kSpace).handled
    ck not sameNode(b.nodes["wrap"], before)
    ck not isFocused(before)
    # The new tree's element can take focus, and is then the one holder.
    ck b.focusNode("wrap")
    ck isFocused(b.nodes["wrap"])
    ck focusedCount() == 1

whenEveryTestRan "every assertion above ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
