## active_link_divergence_test.nim — an EXPECTED DIVERGENCE, pinned
## PENDING THE OWNER'S DECISION. This suite documents a disagreement; it does
## not endorse it, and nothing here is a requirement.
##
## The record is `issues/2026-12-11-version-choice-ignores-the-active-link-ct-
## install-writes.md`. Read it before changing anything this suite touches.
##
## ## WHAT IS PINNED
##
## `ct install <name>@<version>` records the version it installed as a
## symlink in the launcher's USER ROOT: `<user root>/active/<name>`, pointing
## at `../components/v1/<name>@<version>` (the installer's `ln -sfn`, quoted
## in `plugin_components_test.nim`'s `makeActive`). CodeTracer's version
## choice (`plugin_model.selectVersion`, fed by
## `plugin_components.activeVersionAt`) looks for that link at
## `<level>/active/<name>`, and the user level is `<user root>/components/v1`:
## one directory below the place `ct install` writes it.
##
## So when two versions are installed and the user's link names the LOWER
## one, CodeTracer never sees the link and takes the HIGHEST version
## (`vsrHighest`), and so do the three readers built on that choice:
##
##   * the plugins a running CodeTracer loads (`discoverPlugins`, through
##     `discoverInstalledPlugins` in the frontend host);
##   * `ct plugins status` (the same `discoverInstalledPlugins`);
##   * `ct --help` and shell completion
##     (`help_delegate.scanInstalledComponents` lists the commands of the
##     version it selects).
##
## The launcher itself is reported to follow the link when it routes
## `ct <word>`, which would make it run the linked version while CodeTracer
## loads and describes the highest one. That half is NOT measured here (this
## suite never runs the launcher); the issue records why, together with the
## conflicting note in `plugin_distribution_e2e_test.nim`.
##
## ## WHY IT IS PINNED RATHER THAN FIXED
##
## Which order is intended (follow the link, highest version wins, or an
## explicit setting) is the owner's call: the issue's "Decision needed".
## Until then the behaviour stays exactly as it is, and this suite holds it
## there so that it cannot change by accident.
##
## ## WHEN A CASE HERE FAILS
##
## The divergence cases fail as soon as CodeTracer's choice stops ignoring the
## user's link (or stops falling back to the highest version). Every one of
## them prints `PendingDecisionNote` first, so the failure says what it means:
## if the change carries out the owner's decision, convert this suite into an
## agreement test and close the issue (delete its file) in the same commit; if
## it does not, the change is a regression. The control case prints
## `ControlNote`, and the last case (`IssueClosedNote`) fails when the issue
## file is closed while this suite still says "pending", so neither can be
## retired without the other.
##
## ## WHAT IS REAL
##
## Real directories, a real symlink the kernel resolves, and the production
## `activeVersionAt`, `selectedVersionsAt`, `discoverPlugins` and
## `scanInstalledComponents`, pointed at the fixture through
## `CODETRACER_COMPONENTS_ROOT`, the override the launcher honours too. No
## mocks. Every assertion helper is a `template`: `check` inside a plain `proc`
## cannot fail the case that called it.
##
## Compile and run:
##   nim c -r --mm:refc src/ct/launch/active_link_divergence_test.nim

import std/[os, strutils, unittest]
import ../../common/assertion_tally

import ./plugin_components
import ./help_delegate, ./help_delegate_test_support
import ../../common/plugin_model

const ExpectedAssertions = 54
  ## Written from a run, and asserted against the tally at the end of the file.

const
  DivergenceIssue =
    "issues/2026-12-11-version-choice-ignores-the-active-link-ct-install-" &
    "writes.md"
    ## Repository-relative. The issue that records the divergence and the
    ## decision it waits for.

  PendingDecisionNote =
    "EXPECTED DIVERGENCE, PENDING THE OWNER'S DECISION (" & DivergenceIssue &
    "). This case pins today's behaviour and is not a requirement. It fails " &
    "because CodeTracer's version choice no longer ignores the 'active' link " &
    "'ct install' writes in the user root. If that change carries out the " &
    "owner's decision, convert this suite into an agreement test and close " &
    "the issue in the same commit; if it does not, it is a regression."

  ControlNote =
    "CONTROL for the expected divergence (" & DivergenceIssue & "). It pins " &
    "WHERE CodeTracer reads the 'active' link today " &
    "('<level>/active/<name>'), and that the link is followed there. If the " &
    "owner's decision moved that " &
    "place, update this case with the rest of the suite; otherwise the " &
    "active-link rule itself has regressed."

  IssueClosedNote =
    "The issue that records this divergence is closed or no longer open, but " &
    "this suite still calls the behaviour pending. Carry out the decision " &
    "here as well: turn the suite into an agreement test, or delete it if " &
    "the decision's own tests replace it."

  LowerVersion = "1.0.0"
  HigherVersion = "2.0.0"
    ## Chosen so that the lexicographic order the launcher compares and the
    ## semantic order agree, keeping the 1.10-sorts-below-1.9 trap out of it.

  PluginName = "demo-plugin"
  ToolName = "demo-tool"

  EnvNames = ["CODETRACER_COMPONENTS_ROOT", "CODETRACER_COMPONENTS_PATH",
              "CODETRACER_COMPONENT_DIR", "CODETRACER_CTRC_PATH"]
    ## Every variable the level list and the `.ctrc` walk read. All four are
    ## saved and restored around each case.

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template ckEq(a, b: untyped) =
  inc countedAssertions
  check a == b

# ---------------------------------------------------------------------------
# Fixture: the tree `ct install` leaves
# ---------------------------------------------------------------------------

proc repoRoot(): string =
  ## The checkout this file belongs to, found from the source path so the
  ## answer does not depend on the working directory a runner chose.
  var dir = currentSourcePath().parentDir
  while true:
    if dirExists(dir / "issues") and fileExists(dir / "justfile"):
      return dir
    let parent = dir.parentDir
    if parent == dir: break
    dir = parent
  raise newException(IOError,
    "could not locate the codetracer checkout from " & currentSourcePath())

proc commandFor(version: string): string =
  ## Each version of the tool declares a command of its own, so the command a
  ## scan lists shows which version it took.
  "cmd-v" & version.split('.')[0]

proc installLikeCtInstall(userRoot, name, version: string; plugin: bool) =
  ## What `ct install <name>@<version>` leaves behind: the component directory
  ## under `<user root>/components/v1/`, and then the installer's
  ## `ln -sfn "../components/v1/<name>@<version>" "<user root>/active/<name>"`,
  ## which replaces any earlier link for the name.
  let dir = userRoot / "components" / "v1" / (name & "@" & version)
  createDir(dir)
  if plugin:
    writeFile(dir / PluginManifestFile,
              "{\"id\": \"" & name & "\", \"version\": \"" & version &
              "\", \"activation\": [{\"event\": \"trace-opened\"}]}\n")
  else:
    writeFile(dir / CapabilityFile,
              "name " & name & "\nversion " & version & "\nbin " & name &
              "\n" & commandFor(version) & "\n")
  let link = userRoot / "active" / name
  createDir(link.parentDir)
  if symlinkExists(link): removeFile(link)
  createSymlink("../components/v1/" & name & "@" & version, link)

proc linkedVersion(userRoot, name: string): string =
  ## The version the user's link names: the text after the last `@` of its
  ## target, which is how the target is read on both sides.
  let target = expandSymlink(userRoot / "active" / name)
  target[target.rfind('@') + 1 .. ^1]

proc selectionFor(level, name: string): VersionSelection =
  ## CodeTracer's choice for `name` at `level`, as every consumer reads it.
  result = VersionSelection(rule: vsrNone, version: "")
  for entry in selectedVersionsAt(level, []):
    if entry.name == name: return entry.selection

proc toolEntries(): seq[InstalledComponent] =
  ## What `ct --help` lists for the tool, through the production scan.
  for c in scanInstalledComponents():
    if c.name == ToolName: result.add c

var caseNo = 0

# ---------------------------------------------------------------------------

suite "EXPECTED DIVERGENCE (pending the owner's decision): the active link " &
      "`ct install` writes is not the one CodeTracer reads":

  setup:
    var savedEnv: seq[(string, bool, string)]
    for n in EnvNames:
      savedEnv.add((n, existsEnv(n), getEnv(n)))
      delEnv(n)
    inc caseNo
    let tmp = getTempDir() / ("ct-active-link-divergence-" &
                              $getCurrentProcessId() & "-" & $caseNo)
    removeDir(tmp)
    let userRoot = tmp / "user"
    let level = userRoot / "components" / "v1"
    # Higher first, then lower: the link ends on the LOWER version while the
    # higher one stays installed, which is where a rollback through
    # `ct install <name>@<older>` leaves it.
    for (name, plugin) in [(PluginName, true), (ToolName, false)]:
      installLikeCtInstall(userRoot, name, HigherVersion, plugin)
      installLikeCtInstall(userRoot, name, LowerVersion, plugin)
    putEnv("CODETRACER_COMPONENTS_ROOT", level)
    putEnv("CODETRACER_CTRC_PATH", tmp / "no-such.ctrc")

  teardown:
    for (n, had, value) in savedEnv:
      if had: putEnv(n, value) else: delEnv(n)
    removeDir(tmp)

  test "the fixture is the tree `ct install` leaves: the link is in the " &
       "user root, not in the level":
    for name in [PluginName, ToolName]:
      checkpoint "component " & name
      ck dirExists(level / (name & "@" & LowerVersion))
      ck dirExists(level / (name & "@" & HigherVersion))
      ck symlinkExists(userRoot / "active" / name)
      ckEq expandSymlink(userRoot / "active" / name),
           "../components/v1/" & name & "@" & LowerVersion
      ckEq linkedVersion(userRoot, name), LowerVersion
    # Nothing at `<level>/active/`: if the fixture ever put a link there, the
    # cases below would be measuring the rule CodeTracer already follows.
    ck not dirExists(level / "active")

  test "EXPECTED DIVERGENCE: CodeTracer finds no active link at the level":
    checkpoint PendingDecisionNote
    for name in [PluginName, ToolName]:
      checkpoint "component " & name
      ckEq activeVersionAt(level, name), ""

  test "EXPECTED DIVERGENCE: the choice is the highest version, not the one " &
       "the link names":
    checkpoint PendingDecisionNote
    for name in [PluginName, ToolName]:
      checkpoint "component " & name
      let sel = selectionFor(level, name)
      ckEq sel.rule, vsrHighest
      ckEq sel.version, HigherVersion
      # The divergence itself, stated as one: the version CodeTracer takes is
      # not the version the user's link names.
      ck sel.version != linkedVersion(userRoot, name)
      ck describe(sel, name).contains("the highest installed here")

  test "EXPECTED DIVERGENCE: a running CodeTracer loads the highest " &
       "version's plugin":
    checkpoint PendingDecisionNote
    let d = discoverPlugins(collectComponentLevels(), [])
    ckEq d.problems.len, 0
    ckEq d.plugins.len, 1
    if d.plugins.len == 1:
      let p = d.plugins[0]
      ckEq p.component.name, PluginName
      ckEq p.component.version, HigherVersion
      ckEq p.selection.rule, vsrHighest
      ckEq p.level, "user"
      ckEq p.dir, level / (PluginName & "@" & HigherVersion)
      ck p.component.version != linkedVersion(userRoot, PluginName)
    ck d.report().contains(PluginName & "@" & HigherVersion)
    ck not d.report().contains(PluginName & "@" & LowerVersion)

  test "EXPECTED DIVERGENCE: `ct --help` describes the tool at the highest " &
       "version":
    checkpoint PendingDecisionNote
    let entries = toolEntries()
    ckEq entries.len, 1
    if entries.len == 1:
      ckEq entries[0].version, HigherVersion
      ckEq entries[0].levelLabel, "user"
      ck commandFor(HigherVersion) in entries[0].declaredCommands
      ck commandFor(LowerVersion) notin entries[0].declaredCommands
    # The command only the HIGHER version declares is listed; the one only the
    # LINKED version declares is not listed anywhere.
    ckEq findComponentForCommand(commandFor(HigherVersion)).version,
         HigherVersion
    ckEq findComponentForCommand(commandFor(LowerVersion)).name, ""

  test "control: the same link inside the level IS followed, so only its " &
       "location differs":
    # Without this case the four above would also pass if the active-link
    # rule were broken outright. It also pins WHERE CodeTracer reads the link
    # today; a decision that moves that place changes this case too.
    checkpoint ControlNote
    createDir(level / "active")
    for name in [PluginName, ToolName]:
      createSymlink("../" & name & "@" & LowerVersion, level / "active" / name)
    for name in [PluginName, ToolName]:
      checkpoint "component " & name
      ckEq activeVersionAt(level, name), LowerVersion
      let sel = selectionFor(level, name)
      ckEq sel.rule, vsrActiveSymlink
      ckEq sel.version, LowerVersion
    let d = discoverPlugins(collectComponentLevels(), [])
    ckEq d.plugins.len, 1
    if d.plugins.len == 1:
      ckEq d.plugins[0].component.version, LowerVersion
      ckEq d.plugins[0].selection.rule, vsrActiveSymlink
    let entries = toolEntries()
    ckEq entries.len, 1
    if entries.len == 1:
      ckEq entries[0].version, LowerVersion
    ckEq findComponentForCommand(commandFor(LowerVersion)).version, LowerVersion
    ckEq findComponentForCommand(commandFor(HigherVersion)).name, ""

  test "the divergence is still recorded as an open issue":
    # This suite and the issue are retired together. A decision closes the
    # issue (deleting its file); this case then fails until the suite stops
    # calling the behaviour pending.
    let path = repoRoot() / DivergenceIssue
    checkpoint IssueClosedNote
    checkpoint "expected the open issue at " & path
    ck fileExists(path)
    var statusLine = ""
    if fileExists(path):
      for line in readFile(path).splitLines():
        if line.startsWith("| Status"):
          statusLine = line
          break
    checkpoint "its status row: '" & statusLine & "'"
    ck statusLine.len > 0
    ck statusLine.toLowerAscii.contains("| open")

# ---------------------------------------------------------------------------

whenEveryTestRan "the tally":
  # A `setup` that failed to build the tree, or a case that returned early,
  # cannot reach the end of this file with the right number.
  check countedAssertions == ExpectedAssertions
