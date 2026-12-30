## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
##
## A module here may import `codetracer_embed`, `headless_app`, `isonim`,
## `isonim_tui` and `std/*` modules that touch neither a process nor a
## terminal. Nothing else. In particular it may not import
## `backend/stdio_backend`, `viewmodel/headless_session`, `std/osproc` or
## `std/posix` — those are `src/frontend/tui/host/`'s, and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` walks this directory's
## import graph on every run to keep the rule a fact rather than a convention.
##
## app/cli.nim — the command line, as a value.
##
## ## What this is
##
## `parseTuiCommand` turns `argv` into a `TuiCommand` and does nothing else: it
## opens no trace, prints nothing, and exits nowhere. That is what makes the
## whole command surface testable without a terminal, and it is the same shape
## the layer rule above asks for one level up — the decision lives in `app/`,
## the effect lives in `host/`.
##
## CTUI-0 recognised `--help` and `--version` and nothing more, by design: a
## flag accepted before the machinery behind it exists would be a promise the
## binary cannot keep. A trace path IS recognised — as `tckOpenTrace` — because
## refusing to parse it would leave `main.nim` unable to say "not yet" with a
## useful message, and "unknown argument" is the wrong diagnosis for an
## argument that is merely not implemented.
##
## ## CTUI-11 adds four flags; CTUI-14 adds the last four, and the list is now
## ## §6.2 ENTIRE
##
## §6.2 lists eleven options. CTUI-11 owned `--truecolor`, `--no-color`,
## `--ascii-borders` and `--no-mouse` — the capability overrides — alongside
## `--headless`. CTUI-14 adds `-t/--theme`, `--goto`, `--record-keys` and
## `--replay-keys`, which empties `PlannedOptions` for the first time in this
## campaign. That is the interesting fact about this file now: **there is no
## published option this binary refuses**, and the machinery that reported the
## refusals is kept rather than deleted, because it is the shape the NEXT
## published-before-built option needs and because
## `app/tests/test_capability_resolution.nim` asserts the rule it enforces.
##
## The four this milestone adds are not all the same kind of thing, and the type
## says so:
##
##   * `--theme` is a CAPABILITY override like the other four. It lands in
##     `CapabilityFlags` and `app/theme/degradation` decides what it means.
##   * `--goto` is a STARTUP NAVIGATION. It is a tick, it is applied once before
##     the first debugger frame, and nothing reads it afterwards.
##   * `--record-keys` / `--replay-keys` are an INPUT SOURCE and an input SINK.
##     They are the pair §6.2 publishes together and they are what makes a
##     hundred-step benchmark or a reported bug reproducible key for key.
##
## The overrides land in a `CapabilityFlags` value and nothing else. Deciding
## what they MEAN is `app/theme/capabilities.resolveCapabilities`, which is a
## pure function of that value and of the environment; this module does not
## know what a colour depth is.

import std/strutils

import ./theme/capabilities
import ./theme/roles
import ./theme/terminal_settings
import codetracer_embed   # `layout_settings` (PLAT-51)

export layout_settings

# The product's own version, not a second one. `src/ct/version.nim` imports
# `strutils` and nothing else, so reaching it costs nothing and cannot drag a
# host dependency into this layer. Spelled relatively because `src/` is not on
# this lane's module path, and adding it would put 40 top-level module names
# one ambiguous import away.
import ../../../ct/version

type
  TuiCommandKind* = enum
    ## What `argv` asked for.
    tckHelp
    tckVersion
    tckOpenTrace
      ## A trace path was given. CTUI-0 parses it and `main.nim` reports that
      ## opening is not wired yet; CTUI-1 gives it fixtures and CTUI-3 gives it
      ## a screen.
    tckHeadless
      ## `--headless`. Render one settled §3.1 screen as plain text and exit.
      ##
      ## §6.2 publishes it ("run headlessly without opening a terminal window
      ## (for CI)") and it is the answer to a real dead end: `codetracer-tui
      ## <trace> | cat` used to exit 3 with "there is nothing to draw on", which
      ## is true and unhelpful.
    tckEditProject
      ## PLAT-16. `--edit <project>`. Open the project in EDIT mode rather than
      ## opening a recording in Debug mode.
      ##
      ## A COMMAND KIND RATHER THAN A FLAG ON `tckOpenTrace`, and the reason is
      ## the one `TuiCommand`'s own comment gives about `--help`: the fields
      ## differ. A trace folder and a project folder are different arguments
      ## resolved against different things — `host/native_host.traceFolderProblem`
      ## refuses a folder that holds no recording, which is exactly what a project
      ## is — and `--goto` is meaningless for one of them. A shared branch with
      ## a boolean on it would let `--goto 500 --edit .` parse.
    tckCapabilities
      ## PLAT-68: `--capabilities`. Negotiate with the terminal exactly as a
      ## session would — the start-up query round included — and print what
      ## was decided and why, the key protocol among it
      ## (Base-Keymaps-And-Layer-Stack.md §7.2), then exit.
    tckPaneServer
      ## HSF-E1: `--pane-server`. Serve an editor that hosts CodeTracer's
      ## panes over stdio (`host/pane_server.nim`, Editor-Hosted-Front-Ends
      ## §E1). Takes no trace: the editor opens sessions over the protocol.
    tckUsageError
      ## The arguments do not name a command. Carries the message a user reads.

  TuiCommand* = object
    ## The parsed command line. A value, so a test can assert on it without a
    ## process.
    ##
    ## The two trace-opening arms share one branch, so a caller can read
    ## `tracePath` and `flags` off either without knowing which mode it got.
    ## `--help` and `--version` are NOT in that branch: a colour depth is not a
    ## property of either, and the type is what says so.
    keymap*: string
      ## PLAT-68: `--keymap=<cua|emacs|vim|kakoune>` — the base keymap for THIS
      ## session only, beating the stored preference and never written to it
      ## (Base-Keymaps-And-Layer-Stack.md §3.6); "" when absent. Validated here
      ## by `keymap_selection.selectKeymap`, the one function a name goes
      ## through.
    case kind*: TuiCommandKind
    of tckOpenTrace, tckHeadless, tckCapabilities:
      tracePath*: string
      flags*: CapabilityFlags
        ## §6.2's five capability overrides, as a value — the four CTUI-11
        ## parsed plus CTUI-14's `--theme`.
      gotoTick*: int64
        ## `--goto=<tick>`, or `NoGotoTick` when it was not given.
        ##
        ## SIGNED, and the parser refuses a negative one, so "not given" and
        ## "given as 0" are different values: tick 0 is the entry point of every
        ## recording and is a perfectly ordinary thing to ask for.
      recordKeys*: string
      replayKeys*: string
        ## `--record-keys=<file>` and `--replay-keys=<file>`, or "".
      reviewSession*: string
        ## PLAT-54: `--review-session=<file>` — the agent session `ct review`
        ## resolved for the review this window opens (the desktop's
        ## `--review-session`), loaded into Agent Activity; "" when absent.
      reviewDataset*: string
        ## PLAT-54: `--deepreview=<dataset>` — the review the window opens on
        ## (the desktop's `--deepreview`), entered into the VCS pane; "".
      collabJoin*: string
        ## `--collab-join <url>` — connect this TUI session to a live
        ## cross-surface collaboration room hub (`ws://.../collab/ws/<room>` or
        ## `http://.../collab/join/<room>`).
      collabName*: string
        ## `--collab-name <name>` — display name shown to other room peers.
      collabSurface*: string
        ## `--collab-surface <tui|nvim|emacs>` — surface identifier advertised
        ## to the room hub (default `"tui"`).
      dividers*: DividerChoice
        ## PLAT-50: `--dividers=strip|subtle` — the colour a pane divider is
        ## drawn in (`roles.DividerChoice`); `strip` when absent.
      focusHighlight*: SettingOverride
        ## PLAT-51: `--focus-highlight=on|off` for this session, beating the
        ## remembered preference; `soUnset` when absent.
      liveResize*: SettingOverride
        ## PLAT-51: `--live-resize=on|off`, likewise.
      overflowMarkers*: SettingOverride
        ## PLAT-70: `--overflow-markers=on|off` (Horizontal-Overflow.md §4.6),
        ## likewise.
      layoutFlags*: array[LayoutSetting, string]
        ## Every layout setting's flag value word for this session — the
        ## three above and PLAT-70 Part H's scrollbar options
        ## (`--scrollbar-thickness=thin` …) — "" when absent.
      noFlowOverlay*: bool
        ## `--no-flow-overlay` — the flow overlay hidden for this session.
        ## PLAT-42 built the overlay on both native front-ends and shows it by
        ## default (`FlowOverlayShownByDefault`); this is the GPUI binary's
        ## flag of the same name, so the two can be asked for the same screen.
      capabilitiesJson*: bool
        ## PLAT-71: `--capabilities=json` — the report as JSON, every axis
        ## with its `from` (Terminal-Adaptation §10.1, TA-13).
      capabilitiesCard*: bool
        ## PLAT-71: `--card` (with `--capabilities`; what `ct doctor
        ## terminal` passes) — the glyph test card after the report (§10.3).
      layoutBinding*: bool
        ## `--layout-binding` — accepted, and since PLAT-45 it asks for what
        ## is already the default.
        ##
        ## PLAT-6 made the rearrangeable layout an opt-in: with the flag the
        ## `:` prompt's layout verbs and the mouse reached a `LayoutBinding`,
        ## and the arrangement was remembered per recording. PLAT-45
        ## deliverable 8 made both the DEFAULT — every product lets the user
        ## rearrange freely and remembers its own last layout — so the shipped
        ## binary enables the binding on every interactive session and keeps
        ## one document per product mode for the terminal
        ## (`host/layout_store.nim`). The flag
        ## still parses, still needs a trace and still contradicts
        ## `--headless` (a settled screen has no prompt to rearrange from), so
        ## a command line written for PLAT-6 means what it meant.
    of tckEditProject:
      projectPath*: string
        ## The project folder, exactly as it was written. Resolved by `host/`,
        ## on the same rule `tracePath` states.
      editFlags*: CapabilityFlags
        ## §6.2's capability overrides apply to Edit mode too: a terminal's
        ## colour depth is a property of the terminal and not of the product
        ## mode.
    of tckUsageError:
      message*: string
    else:
      discard

const
  TuiProgramName* = "codetracer-tui"

  LauncherCommandNames*: array[2, string] = ["tui", "ct-tui"]
    ## The command words `packaging/codetracer-tui.caps` declares, and the
    ## reason this parser has to know them at all — CTUI-12.
    ##
    ## THE LAUNCHER DOES NOT STRIP THE COMMAND WORD. `codetracer-launcher/src/
    ## launcher.nim` overwrites `argv[0]` with the resolved binary path and
    ## `execv`s the ORIGINAL argv, so `ct tui <trace>` reaches this process as
    ## `[<binpath>, "tui", "<trace>"]`. That is the same contract the desktop
    ## core lives under (`ct record foo.py` arrives as `codetracer record
    ## foo.py`), and it is what "the launcher execs the binary, with no
    ## subprocess indirection" costs: there is no wrapper in between to rewrite
    ## the arguments. Measured, not assumed — before this, `ct tui <trace>`
    ## reported `expected at most one trace folder, got 'tui' and '<trace>'`.
    ##
    ## Only in FIRST position, so `codetracer-tui --no-mouse tui` still opens a
    ## folder named `tui`. A folder named `tui` or `ct-tui` in the working
    ## directory is shadowed when it is written first and bare; `./tui` names
    ## it unambiguously, the same escape the launcher's own `project ./Makefile`
    ## marker uses.

  DeprecatedCommandNames*: array[2, string] = ["tui", "ct-tui"]
    ## PLAT-1 (`codetracer-specs/CLI/ct/ui-selection.md` §7.1): the `tui`
    ## command word is REPLACED by `ct replay --ui=tui`, and kept as a
    ## deprecated alias **for one release** so every script written between
    ## CTUI-12 and this change keeps working.
    ##
    ## Deliberately a SECOND array with the same members as
    ## `LauncherCommandNames` rather than an alias of it, because the two say
    ## different things and stop being the same list at different times: the
    ## first says "the launcher passes this word through, drop it", which is
    ## true for as long as the caps file declares the word; the second says
    ## "warn about this word", which stops being true the release after next
    ## when the declarations are removed. Aliasing them would make deleting one
    ## silently delete the other.

  NoGotoTick* = -1'i64
    ## `--goto` was not given. See `TuiCommand.gotoTick`.

  PlannedOptions*: array[0, (string, string)] = []
    ## §6.2's options that are PUBLISHED AND NOT BUILT, each with the milestone
    ## that owns it.
    ##
    ## **EMPTY AS OF CTUI-14, and that is a state this list is written to be
    ## able to reach.** The four it carried are built: `--theme` selects a
    ## design-system colour mode (PLAT-46), `--goto` seeks before
    ## the first debugger frame, and `--record-keys` / `--replay-keys` are
    ## `host/key_journal.nim`. The mechanism is deliberately NOT deleted with
    ## its last entry — a published option that is not built is a state this
    ## product will be in again, and the rule
    ## `app/tests/test_capability_resolution.nim` enforces about owners is worth
    ## more than the four lines it costs to keep the list declarable.
    ##
    ## Refused by name rather than swallowed, and refused rather than accepted:
    ## the two failure modes this list is written against are a flag that parses
    ## and silently does nothing, and a flag from the published specification
    ## that reports "unknown option". Both leave a user unable to tell a gap in
    ## the product from a mistake in their command line.
    ##
    ## EVERY OWNER NAMES AN UNLANDED MILESTONE, OR NAMES NO MILESTONE AT ALL.
    ## That is the rule `app/tests/test_capability_resolution.nim` enforces, and
    ## it is what makes this list a promise rather than a fossil: a milestone
    ## that has landed — or that has been CUT — cannot owe anybody a flag. Two
    ## entries broke it and both are fixed here: `--goto` said "the flag is
    ## CTUI-12's entrypoint work" and CTUI-12 shipped without it (it is
    ## CTUI-14's now), and `--theme` credited CTUI-10 for a MEASUREMENT, which
    ## reads as ownership; that entry now states the finding and names no
    ## milestone, because none owns it.
    ##
    ## `--headless` IS OFF THIS LIST BECAUSE IT IS BUILT. It was labelled
    ## `CTUI-12, the launcher and packaging milestone` — but CTUI-12's
    ## Deliverables never named it, CTUI-12 is landed, and the message therefore
    ## told a user that a FINISHED milestone owed them a flag. It is now a
    ## parsed mode (`tckHeadless`, `host/headless.nim`).
    ##
    ## `--serve` IS OFF THIS LIST BECAUSE THE FEATURE WAS CUT, not built. CTUI-13
    ## would have served the session to a browser over `isonim-tui-serve`; it was
    ## withdrawn because `ct host` already serves a trace together with the
    ## replay front end, so a browser-hosted terminal emulator duplicated it with
    ## a worse UI. §6.4 of `codetracer-specs/Front-Ends/CodeTracer-TUI.md` points
    ## the reader at `ct host`, and the flag is deliberately absent from §6.2's
    ## published set rather than parked here: nothing owes it.

  ExitOk* = 0
  ExitUnhandled* = 1
  ExitUsage* = 2
  ExitNoTerminal* = 3
    ## There is a trace and there is no screen to draw it on. Distinguishable
    ## from a usage error on purpose: `codetracer-tui trace | cat` is a correct
    ## command line and an impossible request, and reporting it as a bad
    ## argument would send the user looking at their arguments.
    ##
    ## `--headless` gives that invocation an ANSWER, so the message behind this
    ## code names a flag that exists rather than a milestone.
    ##
    ## The exit codes live HERE rather than in `main.nim` because
    ## `host/headless.nim` returns them and `main.nim` imports it: a constant in
    ## the entrypoint would have to be duplicated by everything the entrypoint
    ## calls.
  ExitEngineStalled* = 4
    ## The folder has a recording's SHAPE, `replay-server` accepted it, and
    ## then the engine stopped answering — CTUI-14.
    ##
    ## Distinct from `ExitUsage` on purpose, and the distinction is measured
    ## rather than stylistic: `host/native_host.traceFolderProblem` refuses a
    ## folder that is not a recording (exit 2, on the ordinary screen, before
    ## anything is spawned), and this is what is left over — a garbage
    ## `trace.bin` passes every `stat` and stalls the DAP handshake. Reporting
    ## that as a usage error would send a user to inspect a command line that
    ## was correct.

  ExitUnreadableRecording* = 5
    ## A REAL recording, correctly written, that THIS BUILD cannot read — the
    ## engine opened it, found a container version outside the range it
    ## implements, and said so.
    ##
    ## Fourth code because fourth fact, and the three it is not are each a
    ## different message to send a user looking for. `ExitUsage` says "that is
    ## not a recording", which about a perfectly good older one is false.
    ## `ExitEngineStalled` says "the engine went quiet", which about an engine
    ## that answered with a reason is also false — and its remedy line invites
    ## a user to go run `replay-server` by hand to find out what it says, when
    ## it has already said it. `ExitUnhandled` says nobody considered this.
    ##
    ## Nothing the user can do to the FILE changes the outcome; the remedy is
    ## to re-record the program. A distinct code lets a script tell that apart
    ## from a bad path, which is the one of these four a script can retry.

  TuiVersionText* = TuiProgramName & " " & CodeTracerVersionStr
    ## Deliberately the CodeTracer version. The TUI is a front-end of this
    ## repository's debugger, not a separately versioned product, and a second
    ## version number would be a second thing to keep true.

  TuiHelpText* = """
CodeTracer TUI — omniscient time-travel debugging in the terminal.

usage:
  """ & TuiProgramName & """ [options] [<trace-folder>]

options:
  -h, --help         show this help and exit
  -v, --version      show the version and exit
  --truecolor        force 24-bit colour, overriding what the terminal claims
  --no-color         monochrome: weight, underline and glyph carry every state
  --ascii-borders    draw + - | instead of the Unicode box-drawing glyphs
  --no-mouse         do not ask the terminal for mouse reporting
  --no-extensions    start no plugin process this session (safe mode)
  --capabilities     negotiate with this terminal as a session would, print
                     what was decided (colours, mouse, key protocol) and exit
  --keymap=NAME      the base keymap for this session only: cua (default),
                     emacs, vim, kakoune; `:keymap NAME` remembers a choice
  -t, --theme=NAME   dark, light (the design system's two colour modes;
                     detected from the terminal's background when absent),
                     plain (no colour)
  --palette=NAME     design (default: the design system's colours, 24-bit
                     where the terminal has it) or terminal (only the sixteen
                     ANSI colours and the terminal's own foreground and
                     background, so your terminal theme decides)
  --image-tier=NAME  pin the image rendering tier: protocol, half-block,
                     quadrant, sextant, octant, braille, ascii (detected)
  --goto=TICK        seek to TICK before the first debugger frame
  --record-keys=FILE write every input token to FILE, one per line
  --replay-keys=FILE read input from FILE instead of the keyboard, then exit
  --deepreview=FILE  open the review dataset FILE in the VCS pane
  --review-session=FILE
                     show the agent session FILE (as `ct review` resolves
                     it) in Agent Activity
  --layout-binding   (default) : and the mouse rearrange panes; remembered
  --no-flow-overlay  do not dim the lines the run did not reach
  --dividers=NAME    strip (default: pane dividers in the tab strips' ground,
                     as the desktop's splitters) or subtle (a distinct line)
  --focus-highlight=on|off
                     the focused pane's tab strip and outline in the focus
                     colour (default on; remembered by :set focus-highlight)
  --live-resize=on|off
                     panes reflow while a divider is dragged (default on);
                     off draws a guide and reflows on release
  --overflow-markers=on|off
                     mark a text row cut by the pane's left or right edge
                     with ‹ / › (default on; remembered by :set
                     overflow-markers)
  --scrollbar-thickness=NAME  hairline (default), thin, thick or full
  --scrollbar-fade=on|off     fade out when left alone (default on)
  --scrollbar-track=on|off    a faint track under each thumb (default off)
  --scrollbar-click=NAME      a track press: jump (default) or page
  --modern-unicode=off|on|auto  Legacy Computing glyphs in all chrome
                     (default off; auto: only where the terminal draws them)
                     each of these five is remembered by :set <name> <value>
  --glyphs=NAME      auto (default), ascii, basic or extended chrome glyphs;
                     --ascii-borders is --glyphs=ascii
  --ambiguous-width=NAME  auto (measured, default), narrow or wide
  --colors=NAME      auto (default), truecolor, 256, 16 or mono
  --no-probe         ask the terminal nothing at start-up (--terminal-probe=off)
  --reduce-motion=NAME  auto (default: on over a slow link), on or off
  --capabilities=json   the --capabilities report as JSON
  --card             with --capabilities: the glyph test card after it
  --headless         render one screen as plain text and exit — for CI
  --pane-server      serve CodeTracer's panes to an editor over stdio
                     (JSON-RPC with LSP framing); started by the Neovim and
                     Emacs plugins

The capability flags always beat the environment probe. With none of them, the
colour depth comes from COLORTERM / TERM / TERM_PROGRAM, the border set from
the UTF-8 locale, and synchronized output (DEC 2026) from the terminal's own
identity; run with a flag to see the resolved set named on the status line.

Keys: q or Ctrl+c quits, n / F10 steps over, s / F11 steps into, f steps out,
c continues, p / b / rf / rc do each in reverse, [ ] { } seek by call and by
mutation, gg and G jump to the ends, Tab cycles panes, : opens the command
prompt and / searches. The full table is §4.2 of
codetracer-specs/Front-Ends/CodeTracer-TUI.md.
"""

func deprecatedCommandWord*(args: openArray[string]): string =
  ## The deprecated launcher command word `args` begins with, or "".
  ##
  ## FIRST POSITION ONLY, exactly like `parseTuiCommand`'s own stripping — a
  ## folder called `tui` named later on the line is a folder, not a command
  ## word, and warning about it would be a message about somebody's directory.
  ##
  ## A `func` over an `openArray` and not a side effect: `main.nim` prints the
  ## line, `app/tests/test_cli_parsing.nim` asserts the decision, and there is
  ## no arrangement in which the warning can be emitted twice for one argv
  ## because the only caller is the entrypoint.
  if args.len == 0:
    return ""
  for name in DeprecatedCommandNames:
    if args[0] == name:
      return name
  ""

func deprecationLine*(word: string): string =
  ## The ONE line §7.1 asks for: it names the replacement and says when the
  ## alias goes away, and it is a single line because a paragraph on stderr in
  ## front of a full-screen application is noise a user cannot read anyway.
  TuiProgramName & ": warning: 'ct " & word & "' is deprecated and will be" &
  " removed after the next release; use 'ct replay --ui=tui <trace>'"

proc plannedOption(arg: string): (bool, string) =
  ## Whether `arg` names one of §6.2's published-but-unbuilt options, and the
  ## milestone that owns it.
  ##
  ## Matched on the option NAME, so `--goto=1200` is recognised as `--goto`
  ## rather than reported as an unknown option that happens to start the same
  ## way. That distinction is the reason this is a function and not an `in`.
  let name = if arg.contains('='): arg[0 ..< arg.find('=')] else: arg
  for (option, owner) in PlannedOptions:
    if name == option:
      return (true, owner)
  (false, "")

proc optionValue(arg: string; name: string): (bool, string) =
  ## `("--goto=17", "--goto")` -> `(true, "17")`. `(false, "")` for any other
  ## option.
  ##
  ## `--goto=<value>` ONLY, and never `--goto <value>`. §6.2 writes every one of
  ## these with an `=`, and accepting the separated spelling would make a
  ## mistyped flag swallow the trace path: `codetracer-tui --got 400 trace`
  ## would then be a run with two positional arguments rather than a named
  ## refusal.
  if arg == name:
    return (true, "")
  if arg.startsWith(name & "="):
    return (true, arg[name.len + 1 .. ^1])
  (false, "")

proc themeRefusal(name: string): string =
  ## Why `--theme=<name>` was refused: a RETIRED theme names its replacement
  ## (PLAT-46 retired `monokai`), anything else lists the valid names.
  let retired = retiredThemeMessage(name)
  if retired.len > 0:
    return retired
  "unknown theme '" & name & "'; pick one of " & themeNames()

proc parseTuiCommand*(args: openArray[string]): TuiCommand =
  ## Classify `args` — the arguments AFTER the program name.
  ##
  ## An empty command line is `tckHelp`: a debugger front-end launched with no
  ## trace has nothing to show, and printing the usage is more useful than an
  ## empty screen or an error.
  if args.len == 0:
    return TuiCommand(kind: tckHelp)

  # THE LAUNCHER'S COMMAND WORD, DROPPED HERE AND NOWHERE ELSE. See
  # `LauncherCommandNames`. `low(args)` rather than `0`: `args` is an
  # `openArray` and a caller may hand it a slice.
  var first = low(args)
  if args[first] in LauncherCommandNames:
    inc first
  if first > high(args):
    # `ct tui` with nothing after it. The same answer an empty command line
    # gets, for the same reason: a debugger front-end with no trace has
    # nothing to show.
    return TuiCommand(kind: tckHelp)

  # HSF-E1: `--pane-server` is the whole command line. The editor that
  # started it opens recordings over the protocol, and a terminal option
  # (a theme, a size, a trace) would be one it never reads.
  for i in first .. high(args):
    if args[i] == "--pane-server":
      if high(args) - first > 0:
        return TuiCommand(
          kind: tckUsageError,
          message: "'--pane-server' takes no other argument; the editor " &
                   "opens recordings over the protocol")
      return TuiCommand(kind: tckPaneServer)

  var tracePath = ""
  var flags = initCapabilityFlags()
  var mode = tckOpenTrace
  var gotoTick = NoGotoTick
  var recordKeys = ""
  var replayKeys = ""
  var reviewSession = ""
  var reviewDataset = ""
  var collabJoin = ""
  var collabName = ""
  var collabSurface = "tui"
  var layoutBinding = false
  var noFlowOverlay = false
  var dividers = dcStrip
  var settingOverrides: array[LayoutSetting, SettingOverride]
  var layoutFlags: array[LayoutSetting, string]
  var editProject = ""
  var editRequested = false
  var keymap = ""
  var capabilitiesRequested = false
  var capabilitiesJson = false
  var capabilitiesCard = false
  var i = first
  while i <= high(args):
    let arg = args[i]
    inc i
    case arg
    of "-h", "--help":
      return TuiCommand(kind: tckHelp)
    of "-v", "--version":
      return TuiCommand(kind: tckVersion)
    of "--truecolor":
      flags.forceTrueColor = true
    of "--no-color":
      flags.noColor = true
    of "--ascii-borders":
      flags.asciiBorders = true
    of "--no-mouse":
      flags.noMouse = true
    of "--no-extensions":
      flags.noExtensions = true
    of "--capabilities":
      capabilitiesRequested = true
    of "--capabilities=json":
      capabilitiesRequested = true
      capabilitiesJson = true
    of "--capabilities=text":
      capabilitiesRequested = true
    of "--card":
      capabilitiesCard = true
    of "--no-probe":
      # PLAT-71 (§4.8 rule 4): the escape hatch for a terminal that
      # misbehaves on a query — the same as `--terminal-probe=off`.
      layoutFlags[lsTerminalProbe] = "off"
    of "--edit":
      # PLAT-16 / ui-selection.md §6. `ct edit --ui=tui <project>` reaches this
      # binary as `codetracer-tui --edit <project>`.
      #
      # THE VALUE IS SEPARATED AND MAY ALSO BE ATTACHED (`--edit=<path>`, in
      # the `startsWith("-")` block below), because `ct`'s own `edit` takes a
      # POSITIONAL and `translateArgs` leaves positionals where they are — so
      # the handoff prepends the flag and the path arrives on its own.
      editRequested = true
    of "--no-flow-overlay":
      # The GPUI front-end's flag of the same name, with the same meaning: the
      # flow overlay (PLAT-42) is shown by default and this hides it for the
      # session. Idempotent, like the two flags around it.
      noFlowOverlay = true
    of "--layout-binding":
      # Idempotent, like `--headless`: asking for the same one thing twice is
      # not a contradiction and there is no second arrangement mode for it to
      # disagree with.
      layoutBinding = true
    of "--headless":
      # Idempotent rather than an error: `--headless --headless` asks for the
      # same one thing twice, and there is no second display mode left for it
      # to contradict.
      mode = tckHeadless
    of "--collab-join":
      if i > high(args):
        return TuiCommand(kind: tckUsageError, message: "'--collab-join' needs a room URL")
      collabJoin = args[i]
      inc i
    of "--collab-name":
      if i > high(args):
        return TuiCommand(kind: tckUsageError, message: "'--collab-name' needs a display name")
      collabName = args[i]
      inc i
    of "--collab-surface":
      if i > high(args):
        return TuiCommand(kind: tckUsageError, message: "'--collab-surface' needs a surface name (tui|nvim|emacs)")
      collabSurface = args[i]
      inc i
    of "-t":
      # THE ONLY SHORT OPTION §6.2 GIVES A VALUE TO, and it is written
      # `-t, --theme=<name>` there, so the separated spelling is the one a user
      # of the short form will type.
      if i > high(args):
        return TuiCommand(
          kind: tckUsageError,
          message: "'-t' needs a theme name (" & themeNames() & ")")
      let (ok, theme) = parseTheme(args[i])
      inc i
      if not ok:
        return TuiCommand(kind: tckUsageError,
                          message: themeRefusal(args[i - 1]))
      flags.theme = theme
      flags.themePinned = true
    else:
      if arg.startsWith("-"):
        block options:
          let (isEdit, editPath) = optionValue(arg, "--edit")
          if isEdit:
            editRequested = true
            if editPath.len > 0:
              editProject = editPath
            break options
          let (isKeymap, keymapName) = optionValue(arg, "--keymap")
          if isKeymap:
            let selection = selectKeymap(keymapName, "--keymap")
            if not selection.ok:
              return TuiCommand(kind: tckUsageError,
                                message: selection.refusal)
            keymap = keymapName
            break options
          let (isTheme, themeName) = optionValue(arg, "--theme")
          if isTheme:
            let (ok, theme) = parseTheme(themeName)
            if not ok:
              return TuiCommand(kind: tckUsageError,
                                message: themeRefusal(themeName))
            flags.theme = theme
            flags.themePinned = true
            break options
          # PLAT-51: the layout preferences, for this session (PLAT-70
          # Part H: and the scrollbar options).
          let flag = parseSettingFlag(arg)
          if flag.isFlag:
            if not flag.ok:
              return TuiCommand(kind: tckUsageError, message: flag.message)
            settingOverrides[flag.setting] = flag.value
            layoutFlags[flag.setting] = flag.word
            break options
          # PLAT-50: the divider colour, the user's open choice.
          let (isDividers, dividersName) = optionValue(arg, "--dividers")
          if isDividers:
            var known = false
            for c in DividerChoice:
              if $c == dividersName:
                dividers = c
                known = true
            if not known:
              return TuiCommand(
                kind: tckUsageError,
                message: "unknown dividers '" & dividersName &
                         "'; pick one of strip, subtle")
            break options
          # PLAT-46 deliverable 9.
          let (isPalette, paletteName) = optionValue(arg, "--palette")
          if isPalette:
            let (okPalette, palette) = parsePalette(paletteName)
            if not okPalette:
              return TuiCommand(
                kind: tckUsageError,
                message: "unknown palette '" & paletteName &
                         "'; pick one of " & paletteNames())
            flags.palette = palette
            break options
          # PLAT-14 / CodeTracer-TUI-Graphics.md §2.2. An explicit tier beats
          # every probe, including the multiplexer and SSH ones
          # (`app/theme/image_capability.nim`), which is why it lands in
          # `CapabilityFlags` beside `--truecolor` rather than in a second
          # options bag: one precedence rule, stated once, for every axis.
          let (isImageTier, tierText) = optionValue(arg, "--image-tier")
          if isImageTier:
            let (okTier, tier) = parseTierName(tierText)
            if not okTier:
              return TuiCommand(
                kind: tckUsageError,
                message: "unknown image tier '" & tierText &
                         "'; pick one of " & tierNames())
            flags.imageTier = tier
            flags.imageTierPinned = true
            break options
          let (isGoto, tickText) = optionValue(arg, "--goto")
          if isGoto:
            var tick = NoGotoTick
            try:
              tick = parseBiggestInt(tickText)
            except ValueError:
              return TuiCommand(
                kind: tckUsageError,
                message: "'--goto' takes a tick number, not '" & tickText & "'")
            if tick < 0:
              # A NEGATIVE TICK IS NOT A POSITION, and it is refused rather
              # than clamped to 0: `--goto=-1` is `NoGotoTick`'s own value, and
              # a clamp would make "seek to the start" and "do not seek"
              # indistinguishable inside the parsed command.
              return TuiCommand(
                kind: tckUsageError,
                message: "'--goto' takes a tick at or after 0, not '" &
                         tickText & "'")
            gotoTick = tick
            break options
          let (isRecord, recordPath) = optionValue(arg, "--record-keys")
          if isRecord:
            if recordPath.len == 0:
              return TuiCommand(
                kind: tckUsageError,
                message: "'--record-keys' needs a file to write to")
            recordKeys = recordPath
            break options
          let (isReplay, replayPath) = optionValue(arg, "--replay-keys")
          if isReplay:
            if replayPath.len == 0:
              return TuiCommand(
                kind: tckUsageError,
                message: "'--replay-keys' needs a file to read from")
            replayKeys = replayPath
            break options
          # PLAT-54: the review a window opens on, and its agent session —
          # the two arguments `ct review` hands the desktop.
          let (isSession, sessionPath) = optionValue(arg, "--review-session")
          if isSession:
            if sessionPath.len == 0:
              return TuiCommand(
                kind: tckUsageError,
                message: "'--review-session' needs the resolved session file")
            reviewSession = sessionPath
            break options
          let (isDataset, datasetPath) = optionValue(arg, "--deepreview")
          if isDataset:
            if datasetPath.len == 0:
              return TuiCommand(
                kind: tckUsageError,
                message: "'--deepreview' needs a review dataset")
            reviewDataset = datasetPath
            break options
          let (isCollabJoin, cJoinVal) = optionValue(arg, "--collab-join")
          if isCollabJoin:
            if cJoinVal.len == 0:
              return TuiCommand(kind: tckUsageError, message: "'--collab-join' needs a room URL")
            collabJoin = cJoinVal
            break options
          let (isCollabName, cNameVal) = optionValue(arg, "--collab-name")
          if isCollabName:
            collabName = cNameVal
            break options
          let (isCollabSurf, cSurfVal) = optionValue(arg, "--collab-surface")
          if isCollabSurf:
            if cSurfVal.len > 0:
              collabSurface = cSurfVal
            break options
          let (planned, owner) = plannedOption(arg)
          if planned:
            return TuiCommand(
              kind: tckUsageError,
              message: "'" & arg & "' is in CodeTracer-TUI.md §6.2 and is not" &
                       " built yet (" & owner & ")")
          return TuiCommand(
            kind: tckUsageError,
            message: "unknown option '" & arg & "'; try '" & TuiProgramName &
                     " --help'")
      else:
        # PLAT-16: with `--edit` given, THE POSITIONAL IS THE PROJECT and not a
        # trace folder. Decided by the flag rather than by looking at what is on
        # disk, on this layer's own rule: `app/cli.nim` does no filesystem I/O,
        # and a parser that guessed from the presence of a recording would
        # make the command line's meaning depend on the machine it runs on.
        if editRequested:
          if editProject.len > 0:
            return TuiCommand(
              kind: tckUsageError,
              message: "expected at most one project folder, got '" &
                       editProject & "' and '" & arg & "'")
          editProject = arg
        elif tracePath.len > 0:
          return TuiCommand(
            kind: tckUsageError,
            message: "expected at most one trace folder, got '" & tracePath &
                     "' and '" & arg & "'")
        else:
          tracePath = arg

  # CONTRADICTORY FLAGS ARE A USAGE ERROR, not a precedence rule. `--truecolor`
  # says "24-bit whatever the terminal claims" and `--no-color` says "no colour
  # at all"; any ordering `resolveCapabilities` chose between them would be this
  # program inventing an intent the user did not express, and the user would
  # learn which one lost only by looking at the screen.
  if flags.forceTrueColor and flags.noColor:
    return TuiCommand(
      kind: tckUsageError,
      message: "--truecolor and --no-color contradict each other; pass one")

  # `--theme=plain` IS A COLOUR DECISION, so it can contradict one. It resolves
  # the ladder to monochrome (`app/theme/capabilities.resolveColorDepth`), which
  # is the opposite of what `--truecolor` asks for; the two are refused together
  # for exactly the reason above rather than ordered.
  if flags.theme == utPlain and flags.forceTrueColor:
    return TuiCommand(
      kind: tckUsageError,
      message: "--theme=plain and --truecolor contradict each other; pass one")

  # …AND `--record-keys` / `--replay-keys` CONTRADICT EACH OTHER TOO, for a
  # different reason: `--replay-keys` reads a journal and exits, so a recording
  # made during it would be a copy of its own input file. Refused rather than
  # quietly producing one.
  if recordKeys.len > 0 and replayKeys.len > 0:
    return TuiCommand(
      kind: tckUsageError,
      message: "--record-keys and --replay-keys contradict each other;" &
               " a replay would only record its own input back")

  # PLAT-71: THE TERMINAL SETTINGS' FLAGS ARE RANK 2 OF THE PRECEDENCE
  # (Terminal-Adaptation §5.2), so they go to the capability resolver as well
  # as to the session's settings: `--glyphs=ascii`, `--modern-unicode=on`,
  # `--ambiguous-width=wide`, `--colors=16`, `--terminal-probe=off`,
  # `--reduce-motion=on`.
  for which in LayoutSetting:
    if which.isTerminalSetting and layoutFlags[which].len > 0:
      discard choicesOf(which, layoutFlags[which], flags.choices)
  # …and their contradictions are refused, not ordered (§5.2).
  if flags.choices.modernUnicode.isSome and
     flags.choices.modernUnicode.get == mcOn:
    if flags.asciiBorders or (flags.choices.glyphs.isSome and
                              flags.choices.glyphs.get != gcExtended):
      return TuiCommand(
        kind: tckUsageError,
        message: "--modern-unicode=on needs the extended glyphs; it " &
                 "contradicts " & (if flags.asciiBorders: "--ascii-borders"
                                   else: "--glyphs=" &
                                         $flags.choices.glyphs.get))
  if flags.asciiBorders and flags.choices.glyphs.isSome and
     flags.choices.glyphs.get != gcAscii:
    return TuiCommand(
      kind: tckUsageError,
      message: "--ascii-borders and --glyphs=" & $flags.choices.glyphs.get &
               " contradict each other; pass one")
  if flags.choices.colors.isSome:
    let c = flags.choices.colors.get
    if (flags.noColor and c != ccMono) or
       (flags.forceTrueColor and c != ccTrueColor):
      return TuiCommand(
        kind: tckUsageError,
        message: (if flags.noColor: "--no-color" else: "--truecolor") &
                 " and --colors=" & $c & " contradict each other; pass one")
  if capabilitiesCard and not capabilitiesRequested:
    return TuiCommand(
      kind: tckUsageError,
      message: "'--card' is the glyph test card of '--capabilities'; " &
               "pass them together (or run `ct doctor terminal`)")

  # PLAT-68: `--capabilities` reports the terminal and opens nothing.
  if capabilitiesRequested:
    if editRequested or tracePath.len > 0 or mode == tckHeadless:
      return TuiCommand(
        kind: tckUsageError,
        message: "'--capabilities' reports what this terminal negotiates and" &
                 " opens nothing; pass it without a trace, --edit or --headless")
    return TuiCommand(kind: tckCapabilities, flags: flags, keymap: keymap,
                      capabilitiesJson: capabilitiesJson,
                      capabilitiesCard: capabilitiesCard,
                      layoutFlags: layoutFlags)

  # PLAT-16's OWN CONTRADICTIONS, refused rather than ordered, on exactly the
  # rule the three blocks above follow.
  #
  # AHEAD OF THE `--headless`-WITH-NO-TRACE CHECK BELOW, AND THAT ORDER IS THE
  # ASSERTION `tests/real_terminal/test_real_edit_mode.nim` makes. Written
  # after it, `--edit <project> --headless` answered "'--headless' needs a
  # trace folder to open" — true of the parse and a diagnosis of the wrong
  # argument, sending a user to look for a recording they never asked for. The
  # more specific contradiction has to be reported first.
  if editRequested:
    if mode == tckHeadless:
      # CodeTracer-TUI-Edit-Mode.md §8 open decision 4: "Is Edit mode in scope
      # for `--headless`? Almost certainly not, and it should be an EXPLICIT
      # USAGE ERROR rather than an untested combination."
      return TuiCommand(
        kind: tckUsageError,
        message: "'--edit' and '--headless' contradict each other; --headless" &
                 " renders one settled screen and exits, and an editor nobody" &
                 " can type into is not edit mode")
    if tracePath.len > 0:
      return TuiCommand(
        kind: tckUsageError,
        message: "'--edit' opens a project and '" & tracePath & "' is being" &
                 " offered as a trace folder; pass one or the other")
    if gotoTick != NoGotoTick:
      return TuiCommand(
        kind: tckUsageError,
        message: "'--goto' seeks inside a recording and '--edit' opens a" &
                 " project, which has no ticks")
    if editProject.len == 0:
      # §8 open decision 1: "Does Edit mode require a project, or does a single
      # file suffice? … Recommendation: require a project, and refuse a bare
      # file with a message — an editor that cannot build is not this product."
      # The same argument refuses NO path at all, and here rather than in
      # `host/` because it is a statement about the command line.
      return TuiCommand(
        kind: tckUsageError,
        message: "'--edit' needs a project folder to open")
    return TuiCommand(kind: tckEditProject, projectPath: editProject,
                      editFlags: flags, keymap: keymap)

  # A DISPLAY MODE WITH NOTHING TO DISPLAY is a usage error rather than a help
  # screen. `codetracer-tui --headless` with no trace reached `tckHeadless` with
  # an empty path, and `host/headless` would then have reported the working
  # directory as an unopenable recording — a diagnosis about the wrong thing.
  if mode == tckHeadless and tracePath.len == 0:
    return TuiCommand(
      kind: tckUsageError,
      message: "'--headless' needs a trace folder to open")

  # `--headless` HAS NO INPUT LOOP, SO THE TWO JOURNAL FLAGS ARE REFUSED RATHER
  # THAN ACCEPTED AND IGNORED. This list's own rule (see `PlannedOptions`) is
  # that "a flag that parses and silently does nothing" is one of the two
  # failure modes it exists to prevent, and `--headless --replay-keys=f` was
  # exactly that: it parsed, it reached `tckHeadless`, and `host/headless.nim`
  # never read the field. The mode renders ONE settled screen as plain text and
  # exits; a replayed session's interest is in the frames BETWEEN its keys,
  # which one frame at the end throws away, and there is no keyboard for
  # `--record-keys` to record. Named individually so the message says which.
  #
  # `--goto` is NOT on this list, and the difference is the point: it is a
  # startup navigation applied before the first paint, and the one frame
  # `--headless` renders IS the first paint. It is honoured (`host/headless.
  # runHeadless` takes the tick and dispatches the same `kaSeekToTick`), which
  # is what makes `codetracer-tui --headless --goto=200 <trace>` a usable CI
  # assertion about a specific point in a recording.
  if mode == tckHeadless:
    for (given, option) in [(recordKeys.len > 0, "--record-keys"),
                            (replayKeys.len > 0, "--replay-keys")]:
      if given:
        return TuiCommand(
          kind: tckUsageError,
          message: "'" & option & "' and '--headless' contradict each other;" &
                   " --headless renders one settled screen and exits, so" &
                   " there is no input loop to " &
                   (if option == "--record-keys": "record from"
                    else: "replay into"))
    # `--layout-binding` IS ON THE SAME LIST AND FOR THE SAME REASON, not
    # accepted and ignored. What the flag buys is a `:` prompt that rearranges
    # the panes; `--headless` renders one settled screen and exits, so there is
    # no prompt to type into and the arrangement it would produce is the
    # default one it started from. That is precisely "a flag that parses and
    # silently does nothing" — see `PlannedOptions`' header on why this file
    # refuses instead.
    if layoutBinding:
      return TuiCommand(
        kind: tckUsageError,
        message: "'--layout-binding' and '--headless' contradict each other;" &
                 " --headless renders one settled screen and exits, so there" &
                 " is no `:` prompt to rearrange anything from")

  # THE SAME RULE FOR THE THREE OPTIONS THAT ACT ON A SESSION. `--goto`,
  # `--record-keys` and `--replay-keys` all describe something to do with a
  # trace, and every one of them is silently nothing without one. Named
  # individually rather than as "one of these", so the message says which.
  if tracePath.len == 0:
    for (given, option) in [(gotoTick != NoGotoTick, "--goto"),
                            (recordKeys.len > 0, "--record-keys"),
                            (replayKeys.len > 0, "--replay-keys"),
                            (layoutBinding, "--layout-binding")]:
      if given:
        return TuiCommand(
          kind: tckUsageError,
          message: "'" & option & "' needs a trace folder to open")
  # The path is returned exactly as it was written. Resolving it against the
  # process's working directory is `host/`'s job, along with deciding whether
  # it exists — this layer does no filesystem I/O, which is what lets the whole
  # command surface be asserted without one.
  # SPELLED AS A `case` rather than as `TuiCommand(kind: mode, …)`: nim will
  # not construct an object variant from a runtime discriminator unless it can
  # prove every branch that value could select carries the fields being set,
  # and `mode` is an ordinary `TuiCommandKind` as far as the compiler knows.
  # Two one-line arms are the price of not having to prove it.
  case mode
  of tckHeadless:
    TuiCommand(kind: tckHeadless, tracePath: tracePath, flags: flags,
               gotoTick: gotoTick, recordKeys: recordKeys,
               replayKeys: replayKeys, layoutBinding: layoutBinding,
               noFlowOverlay: noFlowOverlay, dividers: dividers,
               focusHighlight: settingOverrides[lsFocusHighlight],
               liveResize: settingOverrides[lsLiveResize],
               overflowMarkers: settingOverrides[lsOverflowMarkers],
               layoutFlags: layoutFlags, keymap: keymap,
               reviewSession: reviewSession, reviewDataset: reviewDataset,
               collabJoin: collabJoin, collabName: collabName,
               collabSurface: collabSurface)
  else:
    TuiCommand(kind: tckOpenTrace, tracePath: tracePath, flags: flags,
               gotoTick: gotoTick, recordKeys: recordKeys,
               replayKeys: replayKeys, layoutBinding: layoutBinding,
               noFlowOverlay: noFlowOverlay, dividers: dividers,
               focusHighlight: settingOverrides[lsFocusHighlight],
               liveResize: settingOverrides[lsLiveResize],
               overflowMarkers: settingOverrides[lsOverflowMarkers],
               layoutFlags: layoutFlags, keymap: keymap,
               reviewSession: reviewSession, reviewDataset: reviewDataset,
               collabJoin: collabJoin, collabName: collabName,
               collabSurface: collabSurface)
