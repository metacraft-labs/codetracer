## test_about_vm.nim — the About CodeTracer dialog as one shared value
## (`viewmodels/about_vm`), and its place in the product menu.
##
## No mocks: the build stamp is the one this test program was compiled with,
## the notices are the shipped `resources/third-party-notices.json` (read from
## the checkout on the C backend by the native front ends' reader,
## `host/native_notices`, from the bundle on the JavaScript backend, exactly
## as the front ends read it), and the menu is the shipped
## `product_menu` tree.
##
## C and JavaScript backends.

import std/[strutils, unittest]

import ../../viewmodels/[about_vm, product_menu]
when not defined(js):
  import ../../host/native_notices   # `loadNotices`: the native front ends' reader
from ../../../../ct/version import CodeTracerVersionStr

proc findAction(item: MenuItem; action: string; path: var seq[string]): bool =
  if item.action == action:
    return true
  for c in item.children:
    path.add c.label
    if findAction(c, action, path):
      return true
    discard path.pop
  false

proc alternatives(expression: string): seq[seq[string]] =
  ## The top-level `OR` alternatives of an SPDX expression (an npm `A/B` is
  ## `A OR B`), each as its identifiers; `X WITH Y` is one identifier. The
  ## same reading `scripts/third-party-notices.py` (`alternatives`) gives:
  ## this suite holds the shipped file to the rule the generator's check
  ## enforces, read independently.
  var expr = expression.strip
  while expr.len >= 2 and expr[0] == '(' and expr[^1] == ')':
    var depth = 0
    var balanced = true
    for c in expr[1 .. ^2]:
      if c == '(': inc depth
      elif c == ')':
        dec depth
        if depth < 0: balanced = false
    if not balanced or depth != 0: break
    expr = expr[1 .. ^2].strip
  var parts: seq[string]
  var depth = 0
  var cur = ""
  var i = 0
  while i < expr.len:
    let c = expr[i]
    if c == '(': inc depth
    elif c == ')': dec depth
    if depth == 0 and c == '/':
      parts.add cur
      cur = ""
    elif depth == 0 and expr.continuesWith(" OR ", i):
      parts.add cur
      cur = ""
      i += 3
    else:
      cur.add c
    inc i
  parts.add cur
  for p in parts:
    var ids: seq[string]
    for t in p.replace(" WITH ", "\x00").split({' ', '(', ')', '\t', '\n'}):
      if t.len > 0 and t notin ["OR", "AND"]:
        ids.add t.replace("\x00", " WITH ")
    if ids.len > 0:
      result.add ids

proc wellFormed(n: Notices; d: Disclosure): bool =
  ## Every field a reader needs is present, and the license can be read: one
  ## alternative of its expression has all its texts in the notices, or the
  ## entry carries its own license verbatim.
  if d.name.len == 0 or d.version.len == 0 or d.ecosystem.len == 0 or
      d.license.len == 0:
    return false
  for alt in alternatives(d.license):
    var all = true
    for id in alt:
      var found = false
      for t in n.texts:
        if t.id == id: found = true
      if not found: all = false
    if all: return true
  d.notice.strip.len >= 40

proc folderOf(root: MenuItem; label: string; os: int): MenuItem =
  for c in root.children:
    if c.kind == mikFolder and c.label == label and c.os == os:
      return c

suite "the Version and Build fields":
  test "the version is the release number, with the revision when the build knew it":
    let m = aboutModel(afGpui, Notices(), platform = "linux-amd64")
    check m.version.startsWith(CodeTracerVersionStr)
    check m.version.len > 0
    if BuildCommit.len > 0:
      check m.version == CodeTracerVersionStr & " (" & BuildCommit & ")"
    else:
      check m.version == CodeTracerVersionStr

  test "the revision is the checkout's, read by the compiler":
    # This test program is compiled from a git checkout, as every lane's is.
    check BuildCommit.len >= 7
    check BuildCommit.allCharsInSet(HexDigits)

  test "the build line names the front end, the profile and the platform":
    for fe in AboutFrontEnd:
      let m = aboutModel(fe, Notices(), platform = "linux-amd64")
      check m.build == $fe & " · " & BuildProfile & " · linux-amd64"
    check aboutModel(afWeb, Notices(), platform = "").build == "Web · " & BuildProfile
    check BuildProfile in ["release", "debug"]

  test "every front end is named differently":
    var names: seq[string]
    for fe in AboutFrontEnd:
      check $fe notin names
      names.add $fe
    check names == @["Desktop", "Web", "GPUI", "zgui", "Terminal"]

  test "a native build names the platform it was compiled for":
    when defined(js):
      check nativePlatform() == ""
    else:
      check nativePlatform() == hostOS & "-" & hostCPU

  test "the fields are labelled Version and Build, in that order":
    let m = aboutModel(afTerminal, Notices(), platform = "linux-amd64")
    check m.title == "About CodeTracer"
    check m.fieldLines == @[("Version", m.version), ("Build", m.build)]

suite "the shipped license notices":
  let notices = loadNotices()

  test "the notices file is found and read":
    check notices.problem == ""
    check notices.entries.len > 100
    check notices.texts.len > 5

  test "every disclosure is well formed and its license can be read":
    var bad: seq[string]
    for d in notices.entries:
      if not notices.wellFormed(d):
        bad.add d.name & " " & d.version & " (" & d.license & ")"
    checkpoint bad.join(", ")
    check bad.len == 0

  test "no component is listed twice":
    var seen: seq[string]
    var dups: seq[string]
    for d in notices.entries:
      let k = d.ecosystem & ":" & d.name & "@" & d.version
      if k in seen: dups.add k
      seen.add k
    check dups.len == 0

  test "every license text is non-empty and named":
    for t in notices.texts:
      check t.id.len > 0
      check t.text.strip.len > 0

  test "the Nim runtime every native front end links is disclosed":
    var found = false
    for d in notices.entries:
      if d.name == "Nim" and d.ecosystem == "nim":
        found = true
        check "Andreas Rumpf" in d.notice
    check found

suite "the notices parser":
  test "a file that is not the generator's is refused by name, not raised":
    check parseNotices("not json").problem.len > 0
    check "codetracer.third-party-notices.v1" in
      parseNotices("""{"schema": "something-else"}""").problem

  test "an entry with no text for its license and no notice is not well formed":
    let n = parseNotices("""{"schema": "codetracer.third-party-notices.v1",
      "entries": [
        {"ecosystem": "npm", "name": "a", "version": "1", "license": "MIT", "notice": ""},
        {"ecosystem": "npm", "name": "b", "version": "1", "license": "X11", "notice": ""},
        {"ecosystem": "npm", "name": "c", "version": "1", "license": "MIT/X11", "notice": ""},
        {"ecosystem": "npm", "name": "", "version": "1", "license": "MIT", "notice": "x"}],
      "licenseTexts": {"MIT": "Permission is hereby granted"}}""")
    check n.problem == ""
    check n.entries.len == 4
    check n.wellFormed(n.entries[0])
    check not n.wellFormed(n.entries[1])
    check n.wellFormed(n.entries[2])
    check not n.wellFormed(n.entries[3])

  test "SPDX alternatives":
    check alternatives("MIT OR Apache-2.0") == @[@["MIT"], @["Apache-2.0"]]
    check alternatives("(MIT OR Apache-2.0)") == @[@["MIT"], @["Apache-2.0"]]
    check alternatives("(MIT OR Apache-2.0) AND NCSA") ==
      @[@["MIT", "Apache-2.0", "NCSA"]]
    check alternatives("Apache-2.0 WITH LLVM-exception OR MIT") ==
      @[@["Apache-2.0 WITH LLVM-exception"], @["MIT"]]
    check alternatives("MIT/X11") == @[@["MIT"], @["X11"]]

suite "the dialog as text":
  test "the fields come first, then the Licenses section with every notice":
    let n = parseNotices("""{"schema": "codetracer.third-party-notices.v1",
      "entries": [{"ecosystem": "cargo", "name": "serde", "version": "1.0.0",
                   "license": "MIT", "notice": "Copyright (c) Someone"}],
      "licenseTexts": {"MIT": "Permission is hereby granted"}}""")
    let m = aboutModel(afZgui, platform = "linux-amd64", notices = n,
                       version = "26.10.1", commit = "abcdef123456",
                       profile = "release")
    let lines = aboutText(m).splitLines
    check lines[0] == "Version: 26.10.1 (abcdef123456)"
    check lines[1] == "Build:   zgui · release · linux-amd64"
    check lines[3] == "Licenses"
    check lines[5] == "serde 1.0.0 — MIT"
    check lines[6] == "Copyright (c) Someone"
    check lines[8] == "MIT"
    check lines[9] == "Permission is hereby granted"

  test "notices that could not be read say why instead of an empty section":
    let m = aboutModel(afTerminal, notices = Notices(problem: "not found"))
    check aboutText(m).endsWith("Licenses\n\nnot found")

suite "the menu entry":
  test "Help > About CodeTracer closes the Help folder, after a separator":
    let help = productMenuTree("prog").folderOf("Help", OsNonMac)
    check help.children.len == 2
    check help.children[^1].label == "About CodeTracer"
    check help.children[^1].action == "aAbout"
    check help.children[^2].separatorAfter

  test "on macOS it is the application menu's first item, not a Help item":
    let root = productMenuTree("prog")
    let app = root.children[0]
    check app.os == OsMac
    check app.children[0].label == "About CodeTracer"
    check app.children[0].action == "aAbout"
    check app.children[0].role == ""
    for c in root.folderOf("Help", OsMac).children:
      check c.action != "aAbout"

  test "the native front ends show it under Help":
    var path: seq[string]
    check nativeFrontEndMenu("prog").findAction("aAbout", path)
    let root = nativeFrontEndMenu("prog")
    let help = root.folderOf("Help", OsNonMac)
    check not help.hidden
    check not help.children[^1].hidden
    check root.children[0].hidden   # the macOS application menu

  test "the shell interface has it too":
    let help = productMenuTree("prog", shellUi = true).folderOf("Help", OsNonMac)
    check help.children.len == 1
    check help.children[0].action == "aAbout"
