## viewmodels/about_vm.nim — the About CodeTracer dialog, as one value every
## front end renders.
##
## The dialog answers three questions, and nothing else:
##
## * **Version** — the release number every CodeTracer program reports
##   (`ct/version.CodeTracerVersionStr`, the one `ct --version` prints), with
##   the source revision the build was compiled from when the build knew it.
## * **Build** — which front end this is, how it was compiled (release or
##   debug) and, where the front end can tell cheaply, the platform. The GPUI
##   and zgui windows draw the same panes in the same design, so this line is
##   how a user tells them apart.
## * **Licenses** — the notices the licenses of the third-party software
##   CodeTracer ships require us to reproduce (the MIT and BSD copyright and
##   permission notices, Apache-2.0 NOTICE files, …). They are generated at
##   build time from what is shipped (`scripts/third-party-notices.py`) into
##   `resources/third-party-notices.json`. This module parses and lays out
##   that file's content; it does not read the file on a native front end,
##   which passes the notices in (`host/native_notices.loadNotices`), so the
##   model stays host-free. The JavaScript front ends carry the file in their
##   bundle (`loadNotices` below).
##
## Policy lives here and nowhere else: the labels, the order of the fields,
## how the build line is spelled and how a notice is laid out as text. A front
## end draws `AboutModel` (the desktop as a dialog, the terminal as its content
## overlay, the GPUI and zgui windows as their own dialog) and decides nothing.
##
## Portable: plain Nim over strings and `std/json`; compiles on the C and the
## JavaScript backends (the vm-unit and vm-unit-js lanes run its suite).

import std/[json, os, strutils]

from ../../../ct/version import CodeTracerVersionStr

const
  AboutMenuLabel* = "About CodeTracer"
    ## The Help menu's item (and, on macOS, the application menu's).
  AboutAction* = "aAbout"
    ## Its `ClientAction` (`help.about` in the operation catalogue).
  AboutTitle* = "About CodeTracer"
  AboutVersionLabel* = "Version"
  AboutBuildLabel* = "Build"
  AboutLicensesLabel* = "Licenses"
  AboutCloseLabel* = "Close"
  NoticesFileName* = "third-party-notices.json"
  NoticesSchema* = "codetracer.third-party-notices.v1"

# ---------------------------------------------------------------------------
# What the build stamps
# ---------------------------------------------------------------------------

const ctBuildCommit {.strdefine.} = ""
  ## The source revision, when the build passes it (`-d:ctBuildCommit=<sha>`;
  ## a Nix build has no `.git` to read, so it has to be told).

const sourceRoot = currentSourcePath().parentDir.parentDir.parentDir.parentDir.parentDir
  ## The checkout this module was compiled from.

const CheckoutNoticesPath* = sourceRoot / "resources" / NoticesFileName
  ## The notices file in that checkout: what the JavaScript bundles carry, and
  ## a native development build's fallback (`host/native_notices`).

proc gitRevisionAtCompileTime(): string {.compileTime.} =
  ## The checkout's `HEAD`, read by the compiler. "" outside a git checkout.
  # Quoted by hand: `quoteShell` is not available to the JavaScript backend.
  let quoted = "'" & sourceRoot.replace("'", "'\\''") & "'"
  let res = gorgeEx("git -C " & quoted & " rev-parse --short=12 HEAD")
  if res.exitCode == 0 and res.output.strip.len >= 7 and
      res.output.strip.allCharsInSet(HexDigits):
    res.output.strip
  else:
    ""

const BuildCommit* =
  if ctBuildCommit.len > 0: ctBuildCommit else: gitRevisionAtCompileTime()
  ## The revision this build was compiled from, or "" when it did not know.

const BuildProfile* =
  when defined(danger): "release"
  elif defined(release): "release"
  else: "debug"
  ## How the program carrying this module was compiled.

type
  AboutFrontEnd* = enum
    afDesktop = "Desktop"
    afWeb = "Web"
    afGpui = "GPUI"
    afZgui = "zgui"
    afTerminal = "Terminal"

proc nativePlatform*(): string =
  ## The platform a native front end was compiled for (`linux-amd64`).
  ## The JavaScript front ends pass theirs instead (the desktop reads the
  ## Electron process's; the web build has none worth naming).
  when defined(js): ""
  else: hostOS & "-" & hostCPU

# ---------------------------------------------------------------------------
# The notices
# ---------------------------------------------------------------------------

type
  Disclosure* = object
    ## One shipped third-party component and the notice its license requires.
    name*: string
    version*: string
    ecosystem*: string
      ## Where it comes from: `cargo`, `npm`, `nim`, `vendored`.
    license*: string
      ## Its SPDX license expression.
    notice*: string
      ## The text to reproduce: the copyright lines and permission notice its
      ## license file carries, and a NOTICE file's text where it has one.

  LicenseText* = object
    ## The full text of one license, reproduced once for every component
    ## whose notice refers to it.
    id*: string
    text*: string

  Notices* = object
    entries*: seq[Disclosure]
    texts*: seq[LicenseText]
    problem*: string
      ## Why the notices could not be read, or "".

proc parseNotices*(text: string): Notices =
  ## The notices file's content, as values. A file that is not the
  ## generator's is reported in `problem`, never raised.
  var doc: JsonNode
  try:
    doc = parseJson(text)
  except:
    # Bare, because under the JavaScript backend the parser's failure is the
    # engine's own SyntaxError, which no Nim exception type matches.
    return Notices(problem: "the license notices are not valid JSON: " &
                   getCurrentExceptionMsg())
  if doc.kind != JObject or doc{"schema"}.getStr != NoticesSchema:
    return Notices(problem: "the license notices file is not " & NoticesSchema)
  # A notice several components share is written once, in `notices`, and an
  # entry names it by `noticeId`; an entry may also carry its own `notice`.
  let shared = doc{"notices"}
  for e in doc{"entries"}.getElems:
    var notice = e{"notice"}.getStr
    let id = e{"noticeId"}.getStr
    if notice.len == 0 and id.len > 0 and not shared.isNil and
        shared.kind == JObject:
      notice = shared{id}.getStr
    result.entries.add Disclosure(
      name: e{"name"}.getStr, version: e{"version"}.getStr,
      ecosystem: e{"ecosystem"}.getStr, license: e{"license"}.getStr,
      notice: notice)
  let texts = doc{"licenseTexts"}
  if not texts.isNil and texts.kind == JObject:
    for id, t in texts.pairs:
      result.texts.add LicenseText(id: id, text: t.getStr)

when defined(js) or defined(emscripten):
  const embeddedNotices = staticRead(CheckoutNoticesPath)
    ## The JavaScript front ends carry the file in their bundle: the desktop
    ## renderer and the web page have no install directory to read it from
    ## (nor has the WebAssembly core, whose file system is its own).

  proc loadNotices*(): Notices =
    ## The bundle's notices. A native front end reads the installed file
    ## instead: `host/native_notices.loadNotices`.
    parseNotices(embeddedNotices)

# ---------------------------------------------------------------------------
# The dialog
# ---------------------------------------------------------------------------

type
  AboutModel* = object
    title*: string
    version*: string
      ## The Version field's value.
    build*: string
      ## The Build field's value.
    notices*: Notices

proc versionText*(version, commit: string): string =
  if commit.len == 0: version else: version & " (" & commit & ")"

proc buildText*(frontEnd: AboutFrontEnd; profile, platform: string): string =
  ## `GPUI · release · linux-amd64`; the platform is left out when unknown.
  result = $frontEnd & " · " & profile
  if platform.len > 0:
    result.add " · " & platform

proc aboutModel*(frontEnd: AboutFrontEnd; notices: Notices;
                 platform = nativePlatform(); version = CodeTracerVersionStr;
                 commit = BuildCommit; profile = BuildProfile): AboutModel =
  ## The dialog `frontEnd` draws. `notices` is what the front end read: the
  ## bundle's (`loadNotices`) on the JavaScript backends, the installed file's
  ## (`host/native_notices.loadNotices`) on a native one.
  AboutModel(title: AboutTitle, version: versionText(version, commit),
             build: buildText(frontEnd, profile, platform), notices: notices)

proc disclosureHeading*(d: Disclosure): string =
  d.name & " " & d.version & " — " & d.license

proc licensesText*(n: Notices): string =
  ## The Licenses section as plain text: each component's heading and notice,
  ## then each license's full text once.
  if n.problem.len > 0:
    return n.problem
  var parts: seq[string]
  for d in n.entries:
    parts.add disclosureHeading(d) & "\n" & d.notice.strip(leading = false)
  for t in n.texts:
    parts.add t.id & "\n" & t.text.strip(leading = false)
  parts.join("\n\n")

proc fieldLines*(m: AboutModel): seq[(string, string)] =
  ## The two fields above the licenses, label and value.
  @[(AboutVersionLabel, m.version), (AboutBuildLabel, m.build)]

proc aboutText*(m: AboutModel): string =
  ## The whole dialog body as text, for the front ends that show text (the
  ## terminal's content overlay, the GPUI window's): the fields, then the
  ## Licenses section.
  let width = max(AboutVersionLabel.len, AboutBuildLabel.len) + 2
  for (label, value) in m.fieldLines:
    result.add (label & ":").alignLeft(width) & value & "\n"
  result.add "\n" & AboutLicensesLabel & "\n\n" & licensesText(m.notices)
