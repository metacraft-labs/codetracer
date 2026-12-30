## The desktop's About CodeTracer dialog states the shared About model: the
## title, the Version and Build fields, every license notice and the Close
## button (codetracer-pm GUI/About-Dialog.md).
##
## LANE: `frontend-js` (listed in `ci/lib/test-lane-files.sh`).
##
## Compile and run:
##   nim js -d:nodejs -r --path:src/frontend/viewmodel src/frontend/tests/about_dialog_test.nim
##
## `buildAboutDialog` is the whole dialog as a value and `mountShortcutDialog`
## walks it with no per-row logic, so asserting the tree asserts what a user
## sees. The menu wiring is read from `ui_js.nim`'s live lines, as
## `test_every_status_surface_has_an_entry_point` reads the others.
##
## No mocks: the shipped model, the shipped notices (compiled into this
## program as they are into the desktop's bundle) and the shipped builder.

import std/[os, strutils, unittest]
import ../../common/assertion_tally

import ../ui/shortcut_dialog
import ../ui/about_dialog
import ../viewmodel/viewmodels/about_vm

var countedAssertions = 0
const ExpectedAssertions = 19

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc find(n: DialogNode; attr, value: string): seq[DialogNode] =
  for (k, v) in n.attrs:
    if k == attr and (value.len == 0 or v == value):
      result.add n
  for c in n.children:
    result.add c.find(attr, value)

proc attrOf(n: DialogNode; attr: string): string =
  for (k, v) in n.attrs:
    if k == attr: return v

proc liveLineContains(source, needle: string): bool =
  ## Whether a line of `source` that is not a comment contains `needle`. A
  ## proc over a parameter, evaluated at compile time below: iterating a
  ## `staticRead` const at run time is quadratic on the JS backend.
  for line in source.splitLines:
    if not line.strip.startsWith("#") and line.contains(needle):
      return true

proc textOf(n: DialogNode): string =
  result = n.text
  for c in n.children:
    let t = c.textOf
    if t.len > 0:
      result.add (if result.len > 0: "\n" else: "") & t

suite "the dialog":
  let model = aboutModel(afDesktop, loadNotices(), platform = "linux-x64")
  let tree = buildAboutDialog(model)

  test "a dialog titled About CodeTracer":
    ck tree.attrOf("role") == "dialog"
    ck tree.attrOf("aria-label") == "About CodeTracer"
    ck tree.children[0].tag == "h2"
    ck tree.children[0].text == "About CodeTracer"

  test "the Version and Build fields, with the model's values":
    let version = tree.find("data-about-field", "Version")
    let build = tree.find("data-about-field", "Build")
    ck version.len == 1 and version[0].textOf == "Version\n" & model.version
    ck build.len == 1 and build[0].textOf == "Build\n" & model.build
    ck model.build.startsWith("Desktop · ")
    ck model.build.endsWith(" · linux-x64")

  test "every shipped notice, under the Licenses heading":
    let n = loadNotices()
    ck n.problem == ""
    let section = tree.find("data-about-licenses", "")
    ck section.len == 1
    ck section.len == 1 and section[0].attrOf("data-about-licenses") == $n.entries.len
    ck tree.find("data-about-license", "").len == n.entries.len
    ck tree.find("data-about-license-text", "").len == n.texts.len
    ck tree.textOf.contains("\nLicenses\n")

  test "a Close button":
    let close = tree.find("data-about-close", "true")
    ck close.len == 1 and close[0].tag == "button" and close[0].text == "Close"
    # The pointer router runs the operation it carries; the dialog holds no
    # click handler of its own.
    ck close.len == 1 and close[0].attrOf("data-ct-operation") == "about-dialog.close"

  test "notices that could not be read say why":
    let broken = buildAboutDialog(aboutModel(afWeb, platform = "",
                                             notices = Notices(problem: "not found")))
    ck broken.find("class", "about-licenses-problem").len == 1

suite "the menu reaches it":
  test "aAbout opens the dialog on the desktop":
    # Read and searched when this suite is compiled: the JavaScript backend
    # has no files, and a 400 kB literal is slow to walk there.
    const uiJs = staticRead(currentSourcePath().parentDir.parentDir / "ui_js.nim")
    const live = liveLineContains(uiJs, "data.actions[ClientAction.aAbout] =")
    const opens = uiJs.contains("  openAboutDialog()")
    ck live
    ck opens

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
