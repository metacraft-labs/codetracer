## A build's source list that cannot be used is refused, never read as an empty
## list. Real files, read through the desktop's own file facade.

import std/[jsffi, strutils, unittest]
import ../[build_sources, platform_host]
import ../viewmodel/host/[desktop_electron, electron_profile]

# Under node there is no Electron, so the facade is installed by hand.
let profile = electronDesktopProfile(false)
var desktop = newPlatform(profile)
desktop.fs = electronFileSystem(profile)
installPlatform(desktop)

proc nodeModule(name: cstring): JsObject {.importjs: "require(#)".}  # unittest has a `require` of its own

let fs = nodeModule("fs")
let scratch = $(fs.mkdtempSync(nodeModule("path").join(nodeModule("os").tmpdir(), cstring"ct-build-sources-")).to(cstring))

proc file(name, text: string): string =
  result = scratch & "/" & name
  fs.writeFileSync(cstring(result), cstring(text))

proc answer(path: string): string =
  ## The list as it was read, or "refused" with the reason.
  try:
    let sources = listedBuildSources(path)
    "list of " & $sources.len & ": " & sources.join(",")
  except:
    "refused: " & getCurrentExceptionMsg()

proc refusedFor(path, reason: string): bool =
  let said = answer(path)
  result = said.startsWith("refused: ") and reason in said
  if not result: echo "    said: ", said

suite "a build's source list":
  test "a whole list is read, and an empty list is a list":
    check answer(file("whole.json", """["/a/x.nim", "/a/y.nim"]""")) == "list of 2: /a/x.nim,/a/y.nim"
    check answer(file("none.json", "[]")) == "list of 0: "

  test "a list that cannot be read is refused":
    let locked = file("locked.json", """["/a/x.nim"]""")
    fs.chmodSync(cstring(locked), 0)
    check refusedFor(locked, "pkAccessDenied")
    fs.chmodSync(cstring(locked), 0o600)
    check answer(locked) == "list of 1: /a/x.nim"
    check refusedFor(scratch & "/absent.json", "pkNotFound")
    check refusedFor(scratch, "cannot read")

  test "an empty file is refused":
    check refusedFor(file("empty.json", ""), "JSON")

  test "a list that was cut off is refused":
    let whole = """["/a/x.nim", "/a/y.nim"]"""
    for length in 1 ..< whole.len:
      check refusedFor(file("cut.json", whole[0 ..< length]), "JSON")

  test "JSON that is no list is refused":
    for text in ["null", "{}", "\"/a/x.nim\"", "0"]:
      check refusedFor(file("other.json", text), "it is not a list")

fs.rmSync(cstring(scratch), js{recursive: true, force: true})
