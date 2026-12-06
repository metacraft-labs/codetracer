## CTF-P1b — the GPUI captures of the Agent Harbor stories, as REAL WINDOWS.
##
## GPUI has no headless renderer off macOS, so on Linux a GPUI capture is
## what a user would see: a window on a compositor — GuiAssert's headless sway
## target — read back with the compositor's own capture. This is PLAT-35's
## window path (`plat35_gpui_window_capture.nim`) for a different window: the
## story host `codetracer-gpui-story`
## (`src/frontend/gpui/agent_harbor/ah_story_window.nim`), which opens ONE
## story of the `CodeTracer/Agent Harbor` section in a colour mode and at a
## size.
##
## For every story the host lists (`--list`: the section's own declaration,
## so a story added there is captured here on the day it is declared), in
## each theme and at each size: launch the window with the region declaration,
## wait until the compositor reports it at exactly the size asked for and its
## pixels have settled, write `<out>/<capture id>.ppm`, and wait for the
## regions file the window writes once its layout has settled
## (`<capture id>.regions.json`). The capture id is the web capture's
## (`capture-storybook.mjs`): `agent-harbor-<story>-<size>-<theme>`, so the two
## captures of one story pair by name.
##
## The window floats (so sway does not tile it) under server-side decorations
## that the headless sway draws as nothing, so its frame IS the story's
## viewport — the extent of the web capture's CSS viewport.
##
## Environment (set by `ci/test/ctf-p1b-gpui-story-capture.sh`):
##   CTF_P1B_STORY_BIN, CTF_P1B_GPUI_LD_LIBRARY_PATH, CTF_P1B_REGIONS (the
##   declaration), CTF_P1B_OUT; optional CTF_P1B_ONLY (comma-separated
##   substrings of the story ids to keep), CTF_P1B_SIZES (default `laptop,sidebar`,
##   and `panel` too for the session activity timeline's and the suggested
##   UI actions' stories; `laptop,wide` for the sessions bar's frames, which
##   draw a whole window; the control center's `wide` is not taken: the
##   web record holds no `wide` capture to judge it against),
##   CTF_P1B_THEMES (default `dark,light`), CTF_P1B_MOMENTS, CTF_P1B_SHARD.
##
## With `CTF_P1B_SHARD=<i>/<n>` it takes only its share of the captures:
## every capture it would take, in the order it would take them, is dealt
## round robin over n shards, and this run takes the i-th one's. The whole
## set is about 1,400 windows at about 8 s each, three hours on one runner,
## which no CI job's bound holds (codetracer-specs issues/2026-11-24-gpui-
## window-captures-shard-1-runs-out-of-its-150-minute-bound-in-the-ctf-p1b-
## step.md), so CI spreads it over the GPUI shards and judges the union of
## their frames in one job (`.github/workflows/gpui-window-captures.yml`).
## The deal is by position in one listing that every shard computes from the
## same build, so the n shares are disjoint and cover the set exactly
## (`ci/test/ctf-p1b-gpui-capture-shards-test.sh`).
##
## With `CTF_P1B_MOMENTS=1` (CTF-P1c, `just ctf-p1c-gpui-captures`) it
## captures each PLAYBACK story at each named moment of its scenario instead
## of each story at its first frame: the host lists a story's moments
## (`--list-moments`, from the scenario itself; a story that is not a
## playback story lists none and is not captured) and opens each with
## `--moment=<name>`, paused there. The capture id names the moment,
## `agent-harbor-<story>-at-<moment>-<size>-<theme>`, as the web capture's
## (`capture-storybook.mjs --moments`) does, so the two captures of one story
## at one moment pair by name.
##
## A capture that produces no settled frame at its size, or no regions, fails
## the run by name; nothing is skipped.

import std/[os, osproc, strutils, times]
import gui_assert/desktop_env
import gui_assert/desktop_env/sway

const
  AppId = "codetracer-story"
  StoryIdPrefix = "codetracer-agent-harbor--"
  ViewPrefix = "agent-harbor-"
  # The design brief's named sizes, as `capture-storybook.mjs` names them.
  Sizes = [("laptop", 1440, 900), ("panel", 760, 640), ("sidebar", 360, 900),
           ("wide", 1920, 1080)]

proc need(name: string): string =
  result = getEnv(name)
  if result.len == 0: quit("ctf_p1b_gpui_story_capture: " & name & " is not set", 2)

proc listOf(name, default: string): seq[string] =
  for part in getEnv(name, default).split(','):
    if part.strip.len > 0: result.add part.strip

proc writePpm(img: RgbImage; path: string) =
  var s = "P6\n" & $img.width & " " & $img.height & "\n255\n"
  s.setLen(s.len + img.data.len)
  let off = s.len - img.data.len
  for i, b in img.data: s[off + i] = char(b)
  writeFile(path, s)

let bin = need("CTF_P1B_STORY_BIN")
let libs = need("CTF_P1B_GPUI_LD_LIBRARY_PATH")
let regionsDecl = need("CTF_P1B_REGIONS")
let outDir = need("CTF_P1B_OUT")
let only = listOf("CTF_P1B_ONLY", "")
let sizes = listOf("CTF_P1B_SIZES", "laptop,sidebar")
let sizesGiven = getEnv("CTF_P1B_SIZES").len > 0
const PanelFamilies = [StoryIdPrefix & "session-activity",
                       StoryIdPrefix & "suggested-actions"]
  ## The stories also taken at the `panel` size unless CTF_P1B_SIZES names
  ## the sizes: the session activity timeline's (the timeline is a panel),
  ## and the suggested UI actions' (the P2c study's captures list them at
  ## `panel`; the web record holds them there).

const WindowFamilies = [StoryIdPrefix & "sessions-bar"]
  ## The stories that draw a whole window (the sessions bar's frames),
  ## taken at the laptop's and the wide window's sizes instead unless
  ## CTF_P1B_SIZES names the sizes: a window is not drawn at a panel's or a
  ## sidebar's (the web record holds them at `laptop` and `wide`).

proc sizesFor(id: string): seq[string] =
  result = sizes
  if not sizesGiven:
    for family in WindowFamilies:
      if id.startsWith(family): return @["laptop", "wide"]
    for family in PanelFamilies:
      if id.startsWith(family):
        result.add "panel"
        break
let themes = listOf("CTF_P1B_THEMES", "dark,light")
let atMoments = getEnv("CTF_P1B_MOMENTS") == "1"

proc shardOf(spec: string): (int, int) =
  ## `i/n` with 1 <= i <= n; `1/1` (all of it) when unset. Anything else
  ## stops the run: a malformed share must not quietly capture nothing.
  if spec.len == 0: return (1, 1)
  let parts = spec.split('/')
  var i, n: int
  try:
    if parts.len != 2: raise newException(ValueError, "not i/n")
    i = parseInt(parts[0])
    n = parseInt(parts[1])
  except ValueError:
    quit("ctf_p1b_gpui_story_capture: CTF_P1B_SHARD is '" & spec & "', not <i>/<n>", 2)
  if n < 1 or i < 1 or i > n:
    quit("ctf_p1b_gpui_story_capture: CTF_P1B_SHARD " & spec & " is out of range", 2)
  (i, n)
let (shard, shards) = shardOf(getEnv("CTF_P1B_SHARD"))

proc momentsOf(story: string): seq[string] =
  ## The named moments the host lists for `story` (none for a story that is
  ## not a playback story). A host that cannot list them fails the run.
  let (listing, rc) = execCmdEx(quoteShellCommand(
    ["env", "LD_LIBRARY_PATH=" & libs, bin, "--story=" & story, "--list-moments"]))
  if rc != 0:
    quit("ctf_p1b_gpui_story_capture: " & bin & " --story=" & story &
         " --list-moments exited " & $rc & ":\n" & listing, 1)
  for line in listing.splitLines:
    if line.strip.len > 0: result.add line.strip

# The stories, from the host itself (the section's declaration).
let (listing, listRc) = execCmdEx(quoteShellCommand(
  ["env", "LD_LIBRARY_PATH=" & libs, bin, "--list"]))
if listRc != 0:
  quit("ctf_p1b_gpui_story_capture: " & bin & " --list exited " & $listRc &
       ":\n" & listing, 1)
var stories: seq[string]
for line in listing.splitLines:
  let id = line.strip
  if not id.startsWith(StoryIdPrefix): continue
  var keep = only.len == 0
  for o in only:
    if o in id: keep = true
  if keep: stories.add id
if stories.len == 0:
  quit("ctf_p1b_gpui_story_capture: no story selected (listing:\n" & listing & ")", 1)
for s in sizes:
  var known = false
  for (name, _, _) in Sizes:
    if name == s: known = true
  if not known: quit("ctf_p1b_gpui_story_capture: unknown size " & s, 2)
for th in themes:
  if th notin ["dark", "light"]: quit("ctf_p1b_gpui_story_capture: unknown theme " & th, 2)

var shots: seq[(string, string)]
  ## Each (story, moment) to capture; "" is the story's first frame.
for id in stories:
  if atMoments:
    for moment in momentsOf(id): shots.add (id, moment)
  else:
    shots.add (id, "")
if shots.len == 0:
  quit("ctf_p1b_gpui_story_capture: no playback story among the selected stories", 1)

createDir(outDir)
let t = newSwayTarget(2560, 1440, floatingAppIds = @[AppId])
t.start()
# The pointer rests in the output's far corner, outside every window this
# takes: a window opens centred on the output and is then moved to 0,0, and
# none is larger than 1440x900, so the pointer is never over a story. A
# window under the pointer would show the hover label of the element there
# (`ah_hover_label`: a tooltip, 500 ms after the pointer rests) over the
# story, which the web capture, taken with no pointer on the page, never
# draws.
t.pointerMove(t.width - 1, t.height - 1)
var failed: seq[string]
var captured = 0
var dealt = 0
  ## The position of the next capture in the whole listing; this run takes
  ## the ones at `shard - 1` modulo `shards`.
try:
  for (id, moment) in shots:
    let view = ViewPrefix & id[StoryIdPrefix.len .. ^1] &
               (if moment.len > 0: "-at-" & moment else: "")
    for (sizeName, w, h) in Sizes:
      if sizeName notin sizesFor(id): continue
      for theme in themes:
        let captureId = view & "-" & sizeName & "-" & theme
        inc dealt
        if (dealt - 1) mod shards != shard - 1: continue
        let regionsOut = outDir / (captureId & ".regions.json")
        removeFile(regionsOut)
        removeFile(outDir / (captureId & ".ppm"))
        echo "=== ", captureId
        let argv = @[bin, "--story=" & id, "--theme=" & theme, "--width=" & $w,
                     "--height=" & $h, "--regions=" & regionsDecl,
                     "--regions-out=" & regionsOut, "--quit-after-ms=600000"] &
                    (if moment.len > 0: @["--moment=" & moment] else: @[])
        let p = t.spawn(@["/bin/sh", "-c", "exec \"$0\" \"$@\" >" &
                          quoteShell(outDir / (captureId & ".run.log")) & " 2>&1"] & argv,
          extraEnv = [("LD_LIBRARY_PATH", libs),
                      # Server-side decorations, which the headless sway
                      # draws as nothing (no border, no title bar): the
                      # window's frame is the story's viewport. Client-side
                      # ones would make the shim draw its fallback title bar
                      # over a story that declares none.
                      ("ISONIM_GPUI_DECORATIONS", "server")])
        try:
          let win = t.waitWindow(AppId, timeout = initDuration(seconds = 120),
            until = proc(x: EnvWindow): bool = x.rect.w == w and x.rect.h == h)
          t.placeWindow(win, 0, 0)
          t.waitUntil("the window at 0,0", proc(): bool =
            let r = t.window(AppId).rect
            r.x == 0 and r.y == 0)
          let img = t.captureSettled(t.window(AppId).rect, agree = 4,
                                     intervalMs = 300, timeout = initDuration(seconds = 60))
          t.waitUntil("the window's regions in " & regionsOut,
                      proc(): bool = fileExists(regionsOut),
                      timeout = initDuration(seconds = 60))
          img.writePpm(outDir / (captureId & ".ppm"))
          inc captured
          echo "  captured ", captureId
        except EnvError as e:
          echo "  FAILED: ", e.msg
          failed.add captureId
        p.terminate()
        discard p.waitForExit(10000)
        p.close()
        # The next window must not be mistaken for this one.
        try:
          t.waitUntil("the window closed", proc(): bool = not t.findWindow(AppId)[0],
                      timeout = initDuration(seconds = 20))
        except EnvError as e:
          echo "  FAILED: ", e.msg
          failed.add captureId & " (did not close)"
finally:
  t.stop()
echo "ctf_p1b_gpui_story_capture: ", captured, " captures of ", stories.len, " stories",
  (if atMoments: " at " & $shots.len & " (story, moment) pairs" else: ""),
  (if shards > 1: ", shard " & $shard & "/" & $shards & " of " & $dealt & " captures" else: "")
if failed.len > 0:
  quit("ctf_p1b_gpui_story_capture: no frame or no regions for " & failed.join(", "), 1)
