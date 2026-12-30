## ui/project_visualisers.nim — the desktop reads the recording's checkout's
## per-type visualisers when a trace opens, and installs them on the one door
## every desktop value surface renders through (`presented_value`).
##
## PLAT-12 built `setActiveVisualisers` and left it uncalled: the desktop
## rendered every value with the built-in table whatever the checkout
## declared. This is its caller.
##
## ## WHAT IS READ, AND HOW IT IS CONTAINED
##
## The DECLARATIVE files only (`visualisers.toml`), at the checkout root
## (`trace.workdir`), through the same pure loader the native front-ends use
## (`project_definitions.loadProjectDefinitions`, then
## `value_visualisers.visualisersFor`). An executable definition is never read
## here — the renderer holds no trust ledger, and §2.3's grant is the native
## host's decision, made where the ledger lives.
##
## The read is contained the way `ct/launch/project_definitions_dir` contains
## it, in node's words: the checkout and the candidate are both resolved
## (`fs.realpathSync`), and the file is read only when its resolved path is
## exactly `<resolved checkout>/.codetracer/visualisers.toml` — a symlink
## anywhere in between makes the two differ and the file is not read. The
## size is taken from a `stat` before the read, against the loader's own
## `MaxDefinitionBytes`.

from ../platform_host import ctPlatform, ctAwaitSync
from ../viewmodel/platform/fs import fekMissing, fekFile

import ../../common/project_definitions
import ../../common/value_presentation
import ../../common/value_visualisers
import ./presented_value

type
  ContainedRead* = object
    present*: bool
    text*: string
    refusal*: string
      ## Why the file was not read although it exists.

proc readContained*(root, rel: string): ContainedRead =
  ## `<root>/<rel>`, read only when it is exactly where it says it is.
  ##
  ## Through the platform's file facade, not Node's `fs`
  ## (ci/test/renderer-host-reach-budget.sh): a platform that cannot resolve
  ## or read files answers "not present", as the browser did before. The rule
  ## is the one the Node version had: the file must exist, resolve to the
  ## same place under the checkout's real root (no link out of the checkout),
  ## be a regular file and fit `MaxDefinitionBytes`.
  let fs = ctPlatform().fs
  let realRoot = ctAwaitSync(fs.realPath(root))
  if not realRoot.ok:
    return ContainedRead(present: false)
  let path = root & "/" & rel
  let entry = ctAwaitSync(fs.stat(path))
  if not entry.ok or entry.value.kind == fekMissing:
    return ContainedRead(present: false)
  let real = ctAwaitSync(fs.realPath(path))
  if not real.ok:
    return ContainedRead(present: true, refusal: "it does not resolve")
  let expected = realRoot.value & "/" & rel
  if real.value != expected:
    return ContainedRead(present: true,
      refusal: "it resolves to " & real.value & ", outside the checkout")
  let st = ctAwaitSync(fs.stat(real.value))
  if not st.ok or st.value.kind != fekFile:
    return ContainedRead(present: true, refusal: "it is not a file")
  if st.value.size > MaxDefinitionBytes:
    return ContainedRead(present: true, refusal: $st.value.size &
      " bytes; the bound is " & $MaxDefinitionBytes)
  let text = ctAwaitSync(fs.readText(real.value))
  if not text.ok:
    return ContainedRead(present: true, refusal: text.error.message)
  ContainedRead(present: true, text: text.value)

proc visualisersFromText*(text: string): tuple[visualisers: seq[Visualiser],
                                                problems: seq[string]] =
  ## A checkout's `visualisers.toml`, as the desktop's tier: the loader the
  ## native hosts use, over the text the renderer read.
  let loaded = loadProjectDefinitions([DefinitionFile(kind: dfkVisualisers,
    origin: doProject, scope: "",
    path: ProjectDefinitionDir & "/" & definitionFileName(dfkVisualisers),
    text: text)])
  result.visualisers = visualisersFor(loaded)
  for p in loaded.problems: result.problems.add render(p)

proc installProjectVisualisers*(workdir: string): seq[string] =
  ## Read `workdir`'s declared visualisers and install them on the desktop's
  ## value door. ALWAYS installs — `@[]` for a checkout that declares none, a
  ## refusal, or no checkout at all — so a session never renders with the
  ## previous session's rules. Answers what a log should say ("" lines none).
  if workdir.len == 0:
    setActiveVisualisers(@[])
    return
  let rel = ProjectDefinitionDir & "/" & definitionFileName(dfkVisualisers)
  let read = readContained(workdir, rel)
  if not read.present:
    setActiveVisualisers(@[])
    return
  if read.refusal.len > 0:
    setActiveVisualisers(@[])
    return @[rel & " was not read: " & read.refusal]
  let (visualisers, problems) = visualisersFromText(read.text)
  setActiveVisualisers(visualisers)
  result = problems
