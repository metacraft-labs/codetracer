## M7: Help Assembly Implementation (CodeTracer Launcher campaign)
##
## codetracer-desktop is the **help delegate** for the ``ct`` launcher.
## The launcher, which is stack-only and very small (see
## ``codetracer-launcher/src/launcher.nim``), delegates help assembly
## and shell completion to whichever installed component declares
## ``help-delegate`` in its capabilities file -- in our distribution,
## that component is codetracer-desktop, the binary built from this
## repository.
##
## This module implements the two help subcommands exposed by the help
## delegate, as specified in
## ``codetracer-specs/Planned-Features/CodeTracer-Launcher.md`` §2.6:
##
## * ``ct-describe-commands`` -- emit a line-oriented description of
##   every command this binary handles, with file-types,
##   project-markers and dynamic notes.
## * ``ct-help`` -- run ``ct-describe-commands`` on every installed
##   component, read the registry and per-component ``latest`` files,
##   merge the resulting :type:`RuntimeCommandSurface` values and
##   render a unified help screen with Installed / Not installed /
##   Commands-available-with-upgrade sections.
##
## Shell completion is not here.  The launcher passes ``ct completion
## <shell>`` and ``ct __complete <shell> <words...>`` to the help delegate
## unchanged, and the desktop answers both from its own command-line
## description through clispec's engine (``cli/ct_completion.nim`` and
## ``codetracerconf.ctAnswerCompletionRequest``).
##
## Both subcommands are built on the M6 runtime-surface API
## (``confutils/runtime_surface``) -- we do not reimplement the
## render/merge algorithms here. Surfaces are constructed from:
##
## * the compile-time-typed :type:`CodetracerConf` (via
##   ``surfaceFromType``) -- ground truth for codetracer-desktop's
##   own commands;
## * the line-oriented output of other components' ``ct-describe-commands``
##   (parsed by :proc:`parseDescribeCommandsOutput`);
## * the registry file at ``~/.codetracer/registry/v1/registry.txt``
##   (parsed by :proc:`readRegistry`); and
## * per-component ``latest`` files (parsed by :proc:`readLatestVersion`).
##
## Component-directory discovery mirrors the launcher's algorithm in
## ``codetracer-launcher/src/launcher.nim`` (``collectLevels``):
## ``CODETRACER_COMPONENTS_ROOT`` if set, otherwise
## ``$HOME/.codetracer/components/v1`` plus
## ``CODETRACER_COMPONENTS_PATH`` and the system + distro defaults.
## The override variables (``CODETRACER_COMPONENTS_ROOT``,
## ``CODETRACER_REGISTRY_PATH``) keep the test fixtures isolated from
## the user's real install -- this matches the launcher convention.

import ../../common/tool_lookup
import
  std/[ os, osproc, streams, strutils, tables, algorithm ],
  ../../common/ct_home,
  ../../common/paths,
  ../codetracerconf,
  ../ui_selection,
  ../version,
  ../cli/ct_file_types,
  confutils/[ defs, runtime_surface, clispec_config ]

# Only the launcher's per-level version choice. A plain `import` would also
# bring `component_roots`' level list and env-var constants, which this module
# still spells itself (with no "self" level).
from ./plugin_components import selectedVersionsAt, loadCtrcPins
from ../../common/plugin_model import CtrcPin

export defs, runtime_surface, ct_file_types

const
  helpDelegateComponentName* = "codetracer-desktop"
    ## The component name codetracer-desktop publishes in its
    ## capabilities file. Used as the "self" entry when assembling
    ## the Installed section and matched by the launcher's
    ## help-delegate scan.

  registryEnvVar* = "CODETRACER_REGISTRY_PATH"
    ## Test-only override: forces a specific registry root -- the DIRECTORY
    ## holding ``registry.txt``. The launcher's ``CODETRACER_REGISTRY_PATH``
    ## names the ``registry.txt`` file itself (see :proc:`registryRoot`).

  launcherUserRootEnvVar = "CODETRACER_USER_ROOT"
    ## The launcher's user root, which holds the registry when the override
    ## above is unset (grant_store's ``userRootEnvVar`` is the same name).

  componentsRootEnvVar* = "CODETRACER_COMPONENTS_ROOT"
    ## Test-only override: forces a specific components root. Matches
    ## the launcher's ``CODETRACER_COMPONENTS_ROOT`` convention.

  componentsPathEnvVar* = "CODETRACER_COMPONENTS_PATH"
    ## Colon-separated extra component directories. Honoured for
    ## parity with the launcher.

# ---------------------------------------------------------------------------
# Self-surface construction (the compile-time typed CodetracerConf -> runtime
# surface bridge from M6 does the heavy lifting).
# ---------------------------------------------------------------------------

# The file types of `record`, `run`, `record-test` and `review` live in
# `cli/ct_file_types.nim` (imported and re-exported above), which the
# completers of ct's command-line description share with this module.

func uiSelectionFlag(): RuntimeFlag =
  ## PLAT-1's `--ui`, as a flag of the help surface.
  ##
  ## IT HAS TO BE ADDED BY HAND, and the reason is the whole shape of the
  ## feature: `--ui` is intercepted in `codetracer.nim`'s prologue and removed
  ## from argv BEFORE confutils sees it (ui-selection.md §3.1 requires the
  ## decision to be taken before anything else), so it is not a field of
  ## `CodetracerConf` and the compile-time bridge cannot know about it.
  ## Without this, a published flag would be invisible to `ct --help` —
  ## which is the "published and undiscoverable" state
  ## `PlannedOptions` in the TUI's own `app/cli.nim` exists to prevent, one
  ## binary over.
  ##
  ## `gpui` IS listed now — PLAT-20 added it to `AcceptedUiValues`, and the
  ## rule this comment used to state cuts both ways: a help screen that offered
  ## a value the binary refuses is advertising a refusal, and one that withheld
  ## an accepted value would be the "published and undiscoverable" state above.
  ##
  ## The list is built from `AcceptedUiValues` rather than typed, so the two
  ## cannot part: the previous spelling was a literal that had to be edited by
  ## hand every time the set moved, which is a second copy of the table
  ## (Verification-Harness-Traps §14) living in the one place nothing compiles
  ## against.
  newRuntimeFlag(
    name = "ui",
    description = "front-end to present the session in: " &
                  acceptedUiValuesText(),
    typeHint = "FRONT-END",
    default = "electron")

func augmentSelfCommand(cmd: var RuntimeCommand) =
  ## Add file-type and description metadata to commands of the
  ## self-surface that are not captured by the {.command.} discriminator
  ## (confutils' bridge does not currently carry per-command file types
  ## or human descriptions for case-object branches). The metadata
  ## values below mirror the spec §2.6 examples for
  ## codetracer-desktop.
  # PLAT-1 / ui-selection.md §6: the four commands that PRESENT a session, and
  # only those. A help screen that offered `--ui` on `ct record` would be
  # advertising a usage error.
  if cmd.name in ["replay", "run", "edit", "review"]:
    var declared = false
    for flag in cmd.flags:
      if flag.name == "ui":
        declared = true
    if not declared:
      cmd.flags.add uiSelectionFlag()
  case cmd.name
  of "record":
    if cmd.description.len == 0:
      cmd.description = "Record a program execution"
    if cmd.fileTypes.len == 0:
      cmd.fileTypes = @recordFileTypes
  of "record-test":
    if cmd.description.len == 0:
      cmd.description = "Record a test execution"
    if cmd.fileTypes.len == 0:
      cmd.fileTypes = @recordTestFileTypes
  of "run":
    if cmd.description.len == 0:
      cmd.description = "Record and immediately replay"
    if cmd.fileTypes.len == 0:
      cmd.fileTypes = @recordFileTypes
  of "replay":
    if cmd.description.len == 0:
      cmd.description = "Replay a recorded trace"
  of "list":
    if cmd.description.len == 0:
      cmd.description = "List recorded traces"
  of "print":
    if cmd.description.len == 0:
      cmd.description = "Print trace events in human-readable format"
  of "install":
    if cmd.description.len == 0:
      cmd.description = "Install CodeTracer integration into the host environment"
  of "host":
    if cmd.description.len == 0:
      cmd.description = "Host a trace for remote replay"
  of "upload":
    if cmd.description.len == 0:
      cmd.description = "Upload a recorded trace"
  of "download":
    if cmd.description.len == 0:
      cmd.description = "Download a shared trace"
  of "login":
    if cmd.description.len == 0:
      cmd.description = "Sign in to CodeTracer cloud"
  of "edit":
    if cmd.description.len == 0:
      cmd.description = "Open a file or folder in CodeTracer"
  # RV-1: DeepReview's whole command-line surface.  Without a description
  # here the launcher's help screen would show a bare `review` next to the
  # commands that do carry one.
  of "review":
    if cmd.description.len == 0:
      cmd.description =
        "Review a diff with its recorded executions (collect, inspect, open)"
    if cmd.fileTypes.len == 0:
      cmd.fileTypes = @reviewFileTypes
  of "import":
    if cmd.description.len == 0:
      cmd.description = "Import a previously exported trace archive"
  of "ci":
    if cmd.description.len == 0:
      cmd.description = "Manage CodeTracer CI runs"
  of "help":
    if cmd.description.len == 0:
      cmd.description = "Show help"
  of "remote":
    if cmd.description.len == 0:
      cmd.description = "Manage remote trace sharing"
  of "activate":
    if cmd.description.len == 0:
      cmd.description = "Activate a CodeTracer license"
  of "check-license":
    if cmd.description.len == 0:
      cmd.description = "Check the current license status"
  # P7.1 user-facing wrappers around recorder-internal tools.
  # The launcher's help screen needs human descriptions for these
  # so they don't show up as bare command names in the desktop
  # ``ct --help`` rendering.
  of "trace":
    if cmd.description.len == 0:
      cmd.description = "Post-process a recorded trace (extract-gfx, export)"
  of "gfx-replay":
    if cmd.description.len == 0:
      cmd.description = "Replay an extracted graphics stream"
  of "doctor":
    if cmd.description.len == 0:
      cmd.description = "Check recorder readiness (per-language probes)"
  of "plugins":
    if cmd.description.len == 0:
      cmd.description = "Show installed plugins, their grants and faults"
  of "trust":
    if cmd.description.len == 0:
      cmd.description = "Trust a folder's projects to run programs, list, remove"
  else:
    discard

proc selfSurface*(): RuntimeCommandSurface =
  ## Build the :type:`RuntimeCommandSurface` describing the commands
  ## that codetracer-desktop itself handles. We start from M6's
  ## compile-time bridge (``surfaceFromType``), then annotate the
  ## per-command file-types and descriptions that the confutils
  ## case-object discriminator does not carry.  CS-M10: the surface comes
  ## from ct's clispec description (`surfaceFromModel` gives what
  ## `surfaceFromType` gave for the equivalent confutils type).
  result = CtCli.surfaceFromModel(helpDelegateComponentName,
                                  defaultCommandName = "noCommand")
  result.version = version.CodeTracerVersionStr
  result.description = "CodeTracer - the user-friendly time-travelling debugger"
  for i in 0 ..< result.commands.len:
    augmentSelfCommand(result.commands[i])

# ---------------------------------------------------------------------------
# ct-describe-commands output: serialiser + parser.
# ---------------------------------------------------------------------------

const describeIgnoredCommands* = [
    "noCommand",
    "",
    # Help-delegate plumbing subcommands. They are an internal
    # protocol between the launcher and codetracer-desktop -- the
    # user should never see them in help/completion output.
    "ct-describe-commands",
    "ct-help",
    # `completion <shell>` is NOT hidden: the launcher passes `ct completion`
    # to the help delegate unchanged, so it is a command `ct --help` lists.
    # Implementation-detail subcommands: useful for the desktop app
    # internals or tests, not user-facing.
    "electron",
    "trace-metadata",
    "start_backend",
  ]
  ## ``noCommand`` is confutils' sentinel for "no subcommand provided".
  ## It must never appear in the public describe output. The
  ## ``ct-*`` subcommands are reserved for the launcher-delegate
  ## protocol and are deliberately hidden from the user-facing
  ## help lists.

func formatDescribeBlock*(cmd: RuntimeCommand): string =
  ## Render one command block in the line-oriented format from spec
  ## §2.6. Blocks end with a blank line.
  if cmd.name.len == 0: return ""
  if cmd.name in describeIgnoredCommands: return ""
  result.add "command " & cmd.name & "\n"
  if cmd.description.len > 0:
    result.add "description " & cmd.description & "\n"
  if cmd.fileTypes.len > 0:
    result.add "file-types " & cmd.fileTypes.join(" ") & "\n"
  if cmd.projectMarkers.len > 0:
    result.add "project-markers " & cmd.projectMarkers.join(" ") & "\n"
  if cmd.note.len > 0:
    result.add "note " & cmd.note & "\n"
  result.add "\n"

proc renderDescribeCommands*(surface: RuntimeCommandSurface): string =
  ## Render the full ``ct-describe-commands`` output for a surface.
  for cmd in surface.commands:
    result.add formatDescribeBlock(cmd)

proc parseDescribeCommandsOutput*(
    output: string,
    programName = "<component>"): RuntimeCommandSurface =
  ## Parse the line-oriented output produced by another component's
  ## ``ct-describe-commands``. The grammar is documented in
  ## launcher spec §2.6 -- we are deliberately tolerant: blank lines
  ## separate blocks, ``key value`` syntax, unknown keys are ignored
  ## for forward compatibility.
  result.programName = programName
  var current = newRuntimeCommand("")
  template flushBlock =
    if current.name.len > 0 and current.name notin describeIgnoredCommands:
      result.commands.add current
    current = newRuntimeCommand("")
  for rawLine in output.splitLines:
    let line = rawLine.strip(trailing = true)
    if line.len == 0 or line.startsWith("#"):
      if line.len == 0:
        flushBlock()
      continue
    let spaceIdx = line.find(' ')
    let key = if spaceIdx < 0: line else: line[0 ..< spaceIdx]
    let rest = if spaceIdx < 0: "" else: line[spaceIdx + 1 .. ^1].strip()
    case key
    of "command":
      flushBlock()
      current = newRuntimeCommand(rest)
    of "description":
      current.description = rest
    of "file-types":
      current.fileTypes = @[]
      for tok in rest.splitWhitespace:
        if tok.len > 0:
          current.fileTypes.add tok
    of "project-markers":
      current.projectMarkers = @[]
      for tok in rest.splitWhitespace:
        if tok.len > 0:
          current.projectMarkers.add tok
    of "note":
      current.note = rest
    else:
      discard
  flushBlock()

# ---------------------------------------------------------------------------
# Capability-file parsing (component dirs)
# ---------------------------------------------------------------------------

type
  InstalledComponent* = object
    name*: string         ## component name (from ``name`` line)
    version*: string      ## installed version (from ``version`` line or dir)
    binPath*: string      ## absolute path to the component binary
    capPath*: string      ## absolute path to the capabilities file
    levelIdx*: int        ## 0 = user, 1 = $COMPONENTS_PATH, 2 = system, 3 = distro
    levelLabel*: string   ## human label for the provenance column
    isHelpDelegate*: bool ## true if the capabilities file declares help-delegate
    relisted*: bool
      ## true for a later directory's version of a name an earlier directory
      ## already lists (see :proc:`scanInstalledComponents`).
    shadowedCommands*: seq[string]
      ## commands this entry's capabilities file declares that the launcher
      ## runs from another entry (an earlier one, or one with a stronger
      ## match), so they are not in ``declaredCommands`` and are dropped from
      ## ``surface`` (see :proc:`scanInstalledComponents`).
    description*: string  ## description from the capabilities file (when present)
    declaredCommands*: seq[string]
      ## command names declared in the capabilities file, in the order
      ## they appear, less ``shadowedCommands``: after
      ## :proc:`scanInstalledComponents`, exactly the commands the launcher
      ## runs from this entry. Populated by :proc:`parseCapabilitiesFile` from
      ## lines of the form ``<command> [.ext1 .ext2 ...]`` (i.e. lines
      ## whose first token is not a reserved capability-file keyword).
      ## Read by :proc:`restrictSurfacesToRouting`, which keeps in each
      ## entry's surface only the commands the launcher runs from it.
    surface*: RuntimeCommandSurface
      ## populated by :proc:`collectComponentSurfaces` after running
      ## ``<binPath> ct-describe-commands`` -- left empty by the
      ## capability-file parser.

  ComponentLevel = object
    path: string
    label: string

const reservedCapabilityKeywords* = [
    "name", "version", "bin", "description", "help-delegate",
    "licensed", "project", "known-extensions"
  ]
  ## Capability-file line keywords that are *not* command
  ## declarations. Every other first-token is treated as a command
  ## name (spec §2.3: ``<command> [.ext ...]`` lines).
  ## Forward-compatible: future capability keywords should be added
  ## here so they are not taken for commands.

proc parseCapabilitiesFile(content: string,
                            comp: var InstalledComponent) =
  ## Extract the structured fields we care about from a capabilities
  ## file. Format mirrors the launcher's strict byte parser
  ## (``codetracer-launcher/src/caps.nim``) but with full string
  ## tolerance: blank lines, ``#`` comments, ``key value`` shape.
  ##
  ## Beyond the structured fields, we also collect command-name
  ## declarations into ``declaredCommands``, which say where the launcher
  ## routes each command (see :proc:`scanInstalledComponents`).
  for rawLine in content.splitLines:
    let line = rawLine.strip()
    if line.len == 0 or line.startsWith("#"): continue
    let spaceIdx = line.find(' ')
    let key = if spaceIdx < 0: line else: line[0 ..< spaceIdx]
    let rest = if spaceIdx < 0: "" else: line[spaceIdx + 1 .. ^1].strip()
    case key
    of "name":
      if comp.name.len == 0:
        comp.name = rest
    of "version":
      if comp.version.len == 0:
        comp.version = rest
    of "bin":
      if rest.len > 0 and comp.binPath.len == 0:
        # bin <name> refers to a binary inside the component's
        # bin/ subdirectory.
        let compDir = comp.capPath.parentDir
        let candidate = compDir / "bin" / rest
        if fileExists(candidate):
          comp.binPath = candidate
        else:
          # Fall back to the bare name -- caller may still resolve it
          # via PATH when running.
          comp.binPath = rest
    of "help-delegate":
      comp.isHelpDelegate = true
    of "description":
      if comp.description.len == 0:
        comp.description = rest
    else:
      # Anything that is not a reserved keyword is a command
      # declaration (spec §2.3: ``<cmd> [.ext ...]`` lines).
      if key.len > 0 and key notin reservedCapabilityKeywords and
         key notin describeIgnoredCommands and
         key notin comp.declaredCommands:
        comp.declaredCommands.add key

proc collectComponentLevels(): seq[ComponentLevel] =
  ## Build the list of search roots in launcher priority order.
  ## ``CODETRACER_COMPONENTS_ROOT`` suppresses the real user/system/distro
  ## paths (so tests stay isolated); ``CODETRACER_COMPONENTS_PATH`` is
  ## always honoured.
  let rootOverride = getEnv(componentsRootEnvVar, "")
  if rootOverride.len > 0:
    let root = configuredFolder(componentsRootEnvVar, rootOverride)
    if root.len > 0:
      result.add ComponentLevel(path: root, label: "user")
  else:
    # `$CODETRACER_HOME/launcher`, else `$HOME/.codetracer` exactly as this
    # site always spelt it (unlike `ctLauncherUserRootDefault`, it never
    # stripped a trailing `/`, so `HOME=/` still means `/.codetracer`).
    let home = getEnv("HOME", "")
    let userRoot = ctHomeAreaOr(chaLauncher,
      if home.len > 0: home / ".codetracer" else: "")
    if userRoot.len > 0:
      result.add ComponentLevel(
        path: userRoot / "components" / "v1",
        label: "user")
  let extraPaths = getEnv(componentsPathEnvVar, "")
  if extraPaths.len > 0:
    for seg in extraPaths.split(':'):
      if configuredFolder(componentsPathEnvVar, seg).len > 0:
        result.add ComponentLevel(path: seg, label: "system")
  if rootOverride.len == 0:
    when defined(macosx):
      result.add ComponentLevel(
        path: "/usr/local/lib/codetracer/components/v1",
        label: "system")
      result.add ComponentLevel(
        path: "/Library/Application Support/CodeTracer/components/v1",
        label: "distro")
    else:
      result.add ComponentLevel(
        path: "/usr/local/lib/codetracer/components/v1",
        label: "system")
      result.add ComponentLevel(
        path: "/usr/lib/codetracer/components/v1",
        label: "distro")

proc noFileRank(capabilities, cmd: string): int =
  ## How strongly the capabilities text ``capabilities`` claims ``cmd`` when
  ## ``ct <cmd>`` is run with no file argument, as codetracer-launcher's
  ## ``caps.matches`` decides it with no extension and the ``noext``
  ## fallback on: 3 for a ``<cmd> ... noext`` line (an extension-rank match),
  ## 1 for a bare ``<cmd>`` line (unqualified), 0 when every ``<cmd>`` line
  ## lists extensions only (no match: the command runs from here only with a
  ## file argument), and -1 when no line declares ``cmd``. The best line
  ## counts.
  result = -1
  for rawLine in capabilities.splitLines:
    let toks = rawLine.splitWhitespace()
    if toks.len == 0 or toks[0].startsWith("#") or toks[0] != cmd: continue
    let rank =
      if "noext" in toks[1 .. ^1]: 3
      elif toks.len == 1: 1
      else: 0
    result = max(result, rank)

proc scanInstalledComponents*(): seq[InstalledComponent] =
  ## Enumerate the installed components under the configured component
  ## roots, as the launcher resolves them. Higher-priority directories come
  ## first, and so does the directory whose version of a component the
  ## launcher prefers.
  ##
  ## A NAME CAN BE LISTED MORE THAN ONCE, because the launcher routes by
  ## command and not by name. As ``plugin_components`` describes it, it takes
  ## the first directory whose selected version of some component declares
  ## the command. With ``foo@2`` declaring only ``cmd-v2`` in the user
  ## directory and ``foo@1`` declaring ``cmd-v1`` in a system one,
  ## ``ct cmd-v1`` then runs ``foo@1``. So a later directory's version of an
  ## already listed name is listed too (``relisted``), when a command it
  ## declares reaches it (below). A later version of a listed name that no
  ## command reaches is left out.
  ##
  ## EVERY ENTRY'S ``declaredCommands`` ARE ONLY THE COMMANDS THAT REACH IT,
  ## the ones the launcher runs from that entry when ``ct <command>`` is typed
  ## with no file argument. Its ``scanLevelForCommand`` (codetracer-launcher
  ## ``src/launcher.nim``) ranks the matching capabilities lines -- a line
  ## carrying ``noext`` above a bare ``<command>`` line, and a line that only
  ## lists extensions not at all (``noFileRank``) -- and at equal rank keeps
  ## the first entry in this list's order: levels in priority order, and
  ## within a level the directory-listing order ``selectedVersionsAt``
  ## returns. An entry whose capabilities name no ``bin`` runs nothing. A
  ## command only extension lines declare, which runs only with a file
  ## argument, stays with the first such entry, so it is still described. Every
  ## other declared command of an entry is moved to ``shadowedCommands``:
  ## another entry runs it, from a higher root or listed earlier in the same
  ## root, whatever the component's name. Before this, only a relisted entry
  ## was filtered: with ``foo@1`` declaring ``shared`` in the user root and
  ## ``bar@1`` in a system root, ``ct --help`` described ``shared`` with
  ## ``bar``'s text although the launcher runs ``foo`` (reprobuild-pm
  ## issues/2026-11-21-ct-help-describes-a-command-with-a-component-the-
  ## launcher-does-not-run-for-it.md). An entry that is the first of its name
  ## is listed even when nothing reaches it: it is installed, and the
  ## Installed section says so. Consumers take the entry whose
  ## ``declaredCommands`` hold a command; there is at most one.
  ##
  ## Not modelled: a component whose ``project`` markers for the command
  ## match nothing around the working directory, which the launcher passes
  ## over, and one whose markers match, which it ranks above a bare line.
  ##
  ## The help delegate itself is never relisted: its commands come from the
  ## running binary, whichever versions are installed.
  ##
  ## Within one directory the version is the launcher's choice
  ## (``plugin_components.selectedVersionsAt``: a ``.ctrc`` pin, then
  ## ``active/<name>``, then the highest), made before its ``capabilities``
  ## file is read. It used to be whichever ``<name>@<version>`` the
  ## directory listing returned first, which is not an order.
  let levels = collectComponentLevels()
  var pins: seq[CtrcPin] = @[]
  try:
    discard loadCtrcPins(getCurrentDir(), pins)
  except CatchableError:
    # No working directory: no `.ctrc` walk, as the launcher's own
    # `getcwd` failure gives none. `CODETRACER_CTRC_PATH` was the
    # other way to reach one, and `loadCtrcPins` read it first.
    pins = @[]
  var seen = initTable[string, bool]()
  # Every entry the launcher could run something from, in its order, with
  # each declared command's no-file rank (see `noFileRank`).
  var cands: seq[tuple[comp: InstalledComponent; later: bool;
                       ranks: Table[string, int]]]
  for idx, lvl in levels:
    if not dirExists(lvl.path): continue
    let firstAtLevel = cands.len
    for entry in selectedVersionsAt(lvl.path, pins):
      # An empty version: this level offers nothing for the name
      # (a pin or `active` link naming an absent version).
      if entry.selection.version.len == 0: continue
      let capPath = lvl.path / (entry.name & "@" & entry.selection.version) /
                    "capabilities"
      if not fileExists(capPath): continue
      var comp = InstalledComponent(
        capPath: capPath,
        levelIdx: idx,
        levelLabel: lvl.label)
      comp.name = entry.name
      comp.version = entry.selection.version
      var content = ""
      try:
        content = readFile(capPath)
        parseCapabilitiesFile(content, comp)
      except CatchableError:
        # Best-effort: corrupt files are skipped rather than crashing
        # the whole help screen. This matches the launcher's "fail
        # safe and keep going" stance.
        continue
      if comp.name.len == 0: continue
      let later = seen.getOrDefault(comp.name, false)
      # The name is listed from an earlier directory. The help delegate is
      # not listed again (see above); any other version is, below, for the
      # commands that reach it.
      if later and comp.name == helpDelegateComponentName: continue
      var ranks = initTable[string, int]()
      for c in comp.declaredCommands:
        # The launcher skips a component whose capabilities name no `bin`.
        ranks[c] = if comp.binPath.len == 0: -1 else: noFileRank(content, c)
      cands.add (comp: comp, later: later, ranks: ranks)
    # A name occurs once per directory (one selected version), so marking it
    # seen only after the directory changes nothing for names; it keeps
    # "relisted" meaning "from a later directory".
    for i in firstAtLevel ..< cands.len:
      seen[cands[i].comp.name] = true
  # The entry each command runs from: the highest rank, and at equal rank the
  # first in the launcher's order -- the higher level, then the directory
  # listing. An entry that cannot run it (rank -1) never wins.
  var winner = initTable[string, int]()
  for i, cand in cands:
    for c, rank in cand.ranks:
      if rank < 0: continue
      let w = winner.getOrDefault(c, -1)
      if w < 0 or rank > cands[w].ranks[c]:
        winner[c] = i
  for i, cand in cands:
    var comp = cand.comp
    var reached: seq[string] = @[]
    for c in comp.declaredCommands:
      if winner.getOrDefault(c, -1) == i: reached.add c
      else: comp.shadowedCommands.add c
    comp.declaredCommands = reached
    if cand.later:
      # A later version of a listed name is listed only for the commands
      # that reach it.
      if reached.len == 0: continue
      comp.relisted = true
    result.add comp

# ---------------------------------------------------------------------------
# Component binary execution: run `<binary> ct-describe-commands`.
# ---------------------------------------------------------------------------

proc runDescribeCommands*(component: InstalledComponent): RuntimeCommandSurface =
  ## Spawn ``<component.binPath> ct-describe-commands`` and parse its
  ## stdout into a :type:`RuntimeCommandSurface`. On any failure --
  ## missing binary, non-zero exit code, parse error -- we return an
  ## empty surface so the help delegate degrades gracefully (the
  ## component still appears in the Installed section with whatever
  ## metadata its capabilities file carried).
  result = newRuntimeCommandSurface(component.name, version = component.version)
  if component.binPath.len == 0: return
  var args: seq[string] = @["ct-describe-commands"]
  try:
    let p = startProcess(resolvedTool(component.binPath), args = args,
                         options = {poStdErrToStdOut})
    let outp = p.outputStream.readAll()
    let code = waitForExit(p)
    close p
    if code != 0:
      return
    let parsed = parseDescribeCommandsOutput(outp, component.name)
    result.commands = parsed.commands
  except CatchableError:
    discard

# ---------------------------------------------------------------------------
# Registry parsing: read ~/.codetracer/registry/v1/registry.txt and the
# cached per-component "latest" files.
# ---------------------------------------------------------------------------

type
  RegistryEntry* = object
    name*: string
    description*: string
    installHint*: string
    tier*: string
    latest*: string
    commands*: seq[string]
    fileTypes*: seq[string]

proc registryRoot*(): string =
  ## The registry root -- the DIRECTORY holding `registry.txt` and the cached
  ## `latest/<component>` files -- where the launcher keeps it:
  ##
  ## 1. `$CODETRACER_REGISTRY_PATH`, verbatim. Here it names that directory;
  ##    the launcher's variable of the same name names the `registry.txt`
  ##    FILE itself (codetracer-launcher `src/ct_home.nim`, `ulRegistryFile`).
  ##    The two spellings are not interchangeable.
  ## 2. `$CODETRACER_USER_ROOT/registry/v1`: the registry lives inside the
  ##    launcher's user root, so moving the root moves it -- the launcher's
  ##    `ct install` / `ct update` and its own suggestion read it there.
  ## 3. `$CODETRACER_HOME/launcher/registry/v1`, else
  ##    `$HOME/.codetracer/registry/v1`.
  let override = getEnv(registryEnvVar, "")
  if override.len > 0:
    return override
  let launcherRoot = getEnv(launcherUserRootEnvVar, "")
  if launcherRoot.len > 0:
    return launcherRoot / "registry" / "v1"
  # `$CODETRACER_HOME/launcher`, else `$HOME/.codetracer` exactly as this
  # site always spelt it (no trailing-`/` strip: `HOME=/` is `/.codetracer`).
  let home = getEnv("HOME", "")
  let userRoot = ctHomeAreaOr(chaLauncher,
    if home.len > 0: home / ".codetracer" else: "")
  if userRoot.len == 0: return ""
  userRoot / "registry" / "v1"

proc readRegistry*(path = ""): seq[RegistryEntry] =
  ## Parse the registry file. The grammar is the one emitted by the
  ## test mirror fixture generator (see
  ## ``codetracer-test-mirror/server/fixture_gen.py::write_registry``)
  ## and consumed by the launcher (``launcher.nim::tryRegistrySuggest``).
  ## We accept both 2-space and tab-indented "subkeys" inside a
  ## component block.
  let p = if path.len > 0: path
          else: registryRoot() / "registry.txt"
  if p.len == 0 or not fileExists(p): return
  var content: string
  try:
    content = readFile(p)
  except CatchableError:
    return
  var current = RegistryEntry()
  template flushEntry =
    if current.name.len > 0:
      result.add current
    current = RegistryEntry()
  for rawLine in content.splitLines:
    let stripped = rawLine.strip(leading = false, trailing = true)
    if stripped.len == 0: continue
    if stripped.strip().startsWith("#"): continue
    let indent =
      block:
        var n = 0
        while n < stripped.len and (stripped[n] == ' ' or stripped[n] == '\t'):
          inc n
        n
    let line = stripped.strip()
    let spaceIdx = line.find(' ')
    let key = if spaceIdx < 0: line else: line[0 ..< spaceIdx]
    let rest = if spaceIdx < 0: "" else: line[spaceIdx + 1 .. ^1].strip()
    if indent == 0:
      case key
      of "component":
        flushEntry()
        current.name = rest
      of "description":
        current.description = rest
      of "install-hint":
        current.installHint = rest
      of "tier":
        current.tier = rest
      of "latest":
        current.latest = rest
      else:
        discard
    else:
      case key
      of "commands":
        for tok in rest.splitWhitespace:
          if tok.len > 0:
            current.commands.add tok
      of "file-types":
        for tok in rest.splitWhitespace:
          if tok.len > 0:
            current.fileTypes.add tok
      else:
        discard
  flushEntry()

proc readLatestVersion*(component: string): string =
  ## Return the version string cached in
  ## ``<registry-root>/latest/<component>`` (or "" when absent).
  let root = registryRoot()
  if root.len == 0: return ""
  let path = root / "latest" / component
  if not fileExists(path): return ""
  try:
    result = readFile(path).strip()
  except CatchableError:
    discard

# ---------------------------------------------------------------------------
# Aggregation: collect surfaces from every installed component + the
# registry, then merge them into a single view.
# ---------------------------------------------------------------------------

type
  HelpAssembly* = object
    ## The fully aggregated view used to render ``ct-help``.
    installed*: seq[InstalledComponent]
    registry*: seq[RegistryEntry]
    merged*: RuntimeCommandSurface
    latestByComponent*: Table[string, string]
    upgradeCommands*: seq[tuple[component, version: string, cmd: RuntimeCommand]]

proc gatherInstalledSurfaces(asm0: var HelpAssembly) =
  ## Run ``ct-describe-commands`` on each installed component and
  ## attach the resulting surface to the component entry. The surfaces are
  ## whole here; :proc:`restrictSurfacesToRouting` cuts them down.
  for i in 0 ..< asm0.installed.len:
    var comp = asm0.installed[i]
    if comp.name == helpDelegateComponentName:
      # We are the help delegate -- use our compile-time surface.
      comp.surface = selfSurface()
    else:
      comp.surface = runDescribeCommands(comp)
    asm0.installed[i] = comp

proc restrictSurfacesToRouting(asm0: var HelpAssembly) =
  ## Keep in each entry's surface only the commands the launcher runs from
  ## that entry, so that every help surface -- the Commands section,
  ## ``ct-describe-commands`` and the ``fileTypes`` / flags in
  ## ``asm0.merged`` -- describes a command with the component the launcher
  ## would run for it.
  ## ``runtime_surface.merge`` lets the LAST surface win, so leaving a
  ## command in two surfaces would describe it with the later, unrouted one
  ## (reprobuild-pm issues/2026-11-21-ct-help-describes-a-command-with-a-
  ## component-the-launcher-does-not-run-for-it.md).
  ##
  ## An entry keeps a command when its (reached) ``declaredCommands`` hold
  ## it. A command no scanned capabilities file declares is one the launcher
  ## routes nowhere; every surface that describes it keeps it, and the merge
  ## lets the last one win, as it always did (the synthesised help delegate
  ## below is last, so on an uninstalled checkout our own description wins).
  ## A relisted entry keeps only its reached declared commands. Runs after
  ## :proc:`ensureSelfPresent`, so a synthesised help delegate is held to the
  ## same rule.
  var declaredAnywhere = initTable[string, bool]()
  for comp in asm0.installed:
    for c in comp.declaredCommands: declaredAnywhere[c] = true
  for i in 0 ..< asm0.installed.len:
    var comp = asm0.installed[i]
    var kept: seq[RuntimeCommand] = @[]
    for c in comp.surface.commands:
      let keep =
        if c.name in comp.declaredCommands: true
        elif comp.relisted: false
        else: not declaredAnywhere.getOrDefault(c.name, false)
      if keep: kept.add c
    comp.surface.commands = kept
    asm0.installed[i] = comp

proc mergeInstalledIntoUnified(asm0: var HelpAssembly) =
  ## Merge every installed component's surface into ``asm0.merged``.
  ## The first component (highest priority) seeds program metadata.
  if asm0.installed.len == 0:
    asm0.merged = newRuntimeCommandSurface("ct")
    return
  asm0.merged = newRuntimeCommandSurface("ct")
  asm0.merged.description = "CodeTracer - the user-friendly time-travelling debugger"
  for comp in asm0.installed:
    asm0.merged = merge(asm0.merged, comp.surface)

proc detectUpgradeCommands(asm0: var HelpAssembly) =
  ## Identify commands listed in the registry's latest version for a
  ## given component but not present in the installed component's
  ## describe output. These are surfaced under
  ## "Commands (available with upgrade)" in the help screen.
  ##
  ## A component can be listed more than once (see
  ## ``scanInstalledComponents``). Its installed version is the first entry's,
  ## the one the launcher prefers, and a command any of its entries describes
  ## already runs and needs no upgrade. Nor does one an entry declares that
  ## another component shadows (``shadowedCommands``): it is installed, and
  ## ``ct <command>`` runs.
  var installedByName = initTable[string, InstalledComponent]()
  for comp in asm0.installed:
    if comp.name notin installedByName:
      installedByName[comp.name] = comp
  for entry in asm0.registry:
    let installed = installedByName.getOrDefault(entry.name)
    if installed.name.len == 0: continue
    if entry.latest.len == 0: continue
    if installed.version == entry.latest: continue
    for cmdName in entry.commands:
      var found = false
      for comp in asm0.installed:
        if comp.name != entry.name: continue
        if cmdName in comp.shadowedCommands:
          found = true
          break
        for c in comp.surface.commands:
          if c.name == cmdName:
            found = true
            break
        if found: break
      if not found:
        var rc = newRuntimeCommand(cmdName)
        for c2 in asm0.merged.commands:
          if c2.name == cmdName:
            rc.description = c2.description
            break
        asm0.upgradeCommands.add (entry.name, entry.latest, rc)

proc collectLatestCache(asm0: var HelpAssembly) =
  ## Populate ``latestByComponent`` from the registry's ``latest/``
  ## cache. Components without a cached entry simply do not appear in
  ## the table; the renderer treats absence as "no newer version known".
  for comp in asm0.installed:
    let v = readLatestVersion(comp.name)
    if v.len > 0:
      asm0.latestByComponent[comp.name] = v
  for entry in asm0.registry:
    if entry.name notin asm0.latestByComponent:
      let v = readLatestVersion(entry.name)
      if v.len > 0:
        asm0.latestByComponent[entry.name] = v
      elif entry.latest.len > 0:
        asm0.latestByComponent[entry.name] = entry.latest

proc ensureSelfPresent(asm0: var HelpAssembly) =
  ## If no installed-components scan found a codetracer-desktop
  ## entry, synthesise one from the running binary. Without this
  ## fallback, ``ct ct-help`` would emit empty
  ## output on a fresh checkout where the launcher has never been
  ## ``ct install``-ed -- which is exactly the configuration tests
  ## use, and also the most useful behaviour for a developer hacking
  ## on codetracer-desktop locally.
  for comp in asm0.installed:
    if comp.name == helpDelegateComponentName:
      return
  var self = InstalledComponent(
    name: helpDelegateComponentName,
    version: version.CodeTracerVersionStr,
    binPath: ctAppFilename(),
    levelLabel: "self",
    isHelpDelegate: true,
    description: "CodeTracer desktop application -- launcher help delegate",
    surface: selfSurface())
  asm0.installed.add self

proc assembleHelp*(): HelpAssembly =
  ## End-to-end aggregation: scan installed components, run
  ## describe-commands on each, read the registry, read cached latest
  ## files, and merge everything into a unified
  ## :type:`RuntimeCommandSurface`. This is exposed publicly so tests
  ## (and future tooling) can inspect the assembled view without
  ## having to scrape ``ct-help`` output.
  result.installed = scanInstalledComponents()
  gatherInstalledSurfaces(result)
  ensureSelfPresent(result)
  restrictSurfacesToRouting(result)
  result.registry = readRegistry()
  collectLatestCache(result)
  mergeInstalledIntoUnified(result)
  detectUpgradeCommands(result)

# ---------------------------------------------------------------------------
# Help-screen rendering.
# ---------------------------------------------------------------------------

func padRight(s: string, width: int): string =
  if s.len >= width: return s
  s & spaces(width - s.len)

proc renderCommandsSection(asm0: HelpAssembly): string =
  if asm0.merged.commands.len == 0: return ""
  result.add "Commands:\n"
  var width = 12
  for cmd in asm0.merged.commands:
    if cmd.name.len > width: width = cmd.name.len
  let nameCol = width + 2
  for cmd in asm0.merged.commands:
    if cmd.name in describeIgnoredCommands: continue
    var line = "  " & padRight(cmd.name, nameCol)
    if cmd.description.len > 0:
      line.add cmd.description
    if cmd.note.len > 0:
      line.add "  [" & cmd.note & "]"
    result.add line & "\n"
  result.add "\n"

proc renderInstalledSection(asm0: HelpAssembly): string =
  if asm0.installed.len == 0: return ""
  result.add "Installed:\n"
  var nameWidth = 20
  for comp in asm0.installed:
    if comp.name.len > nameWidth: nameWidth = comp.name.len
  var versionWidth = 8
  for comp in asm0.installed:
    if comp.version.len > versionWidth: versionWidth = comp.version.len
  for comp in asm0.installed:
    var line = "  " & padRight(comp.name, nameWidth + 2)
    line.add padRight(comp.version, versionWidth + 2)
    line.add "(" & comp.levelLabel & ")"
    let latest = asm0.latestByComponent.getOrDefault(comp.name, "")
    # A relisted row is an older version kept for its own commands; the
    # component's first row says whether a newer one is available. Not when
    # the latest is itself a row below: `foo 1 (user) [3 available]` above
    # `foo 3 (system)` offered what is already installed.
    var latestListed = false
    for other in asm0.installed:
      if other.name == comp.name and other.version == latest:
        latestListed = true
    if latest.len > 0 and latest != comp.version and not comp.relisted and
       not latestListed:
      line.add "  [" & latest & " available]"
    result.add line & "\n"
  result.add "\n"

proc renderNotInstalledSection(asm0: HelpAssembly): string =
  var installedNames = initTable[string, bool]()
  for comp in asm0.installed:
    installedNames[comp.name] = true
  var rows: seq[tuple[name, hint, tier: string]]
  for entry in asm0.registry:
    if installedNames.getOrDefault(entry.name, false): continue
    rows.add (entry.name, entry.installHint, entry.tier)
  if rows.len == 0: return ""
  rows.sort do (a, b: tuple[name, hint, tier: string]) -> int:
    cmp(a.name, b.name)
  result.add "Not installed:\n"
  var nameWidth = 24
  for row in rows:
    if row.name.len > nameWidth: nameWidth = row.name.len
  for row in rows:
    var line = "  " & padRight(row.name, nameWidth + 2)
    if row.hint.len > 0:
      line.add row.hint
    if row.tier.len > 0 and row.tier != "free":
      line.add "  [" & row.tier & "]"
    result.add line & "\n"
  result.add "\n"

proc renderUpgradeSection(asm0: HelpAssembly): string =
  if asm0.upgradeCommands.len == 0: return ""
  result.add "Commands (available with upgrade):\n"
  for entry in asm0.upgradeCommands:
    var line = "  " & entry.cmd.name
    if entry.cmd.description.len > 0:
      line.add "  " & entry.cmd.description
    result.add line & "\n"
    result.add "    Available in " & entry.component &
               " " & entry.version & "\n"
    result.add "    Run: ct update " & entry.component & "\n"
  result.add "\n"

proc renderHelpScreen*(asm0: HelpAssembly): string =
  ## Render the full ``ct-help`` output. The structure follows the
  ## example in spec §2.6: header, Usage, Commands, Installed, Not
  ## installed, Commands (available with upgrade), tail tip.
  result.add "CodeTracer - the user-friendly time-travelling debugger\n\n"
  result.add "Usage: ct <command> [options] [args]\n\n"
  result.add renderCommandsSection(asm0)
  result.add renderInstalledSection(asm0)
  result.add renderNotInstalledSection(asm0)
  result.add renderUpgradeSection(asm0)
  result.add "Run 'ct <command> --help' for details on a specific command.\n"

# ---------------------------------------------------------------------------
# Subcommand entry points called from launch.nim.
# ---------------------------------------------------------------------------

proc runCtDescribeCommands*() =
  ## Entry point for ``codetracer ct-describe-commands``.
  ## Emits the line-oriented description of every command this binary
  ## handles, sourced from :proc:`selfSurface`.
  let surface = selfSurface()
  stdout.write renderDescribeCommands(surface)
  stdout.flushFile()

proc runCtHelp*() =
  ## Entry point for ``codetracer ct-help``.
  ## Assembles the full help screen and writes it to stdout.
  let asm0 = assembleHelp()
  stdout.write renderHelpScreen(asm0)
  stdout.flushFile()
