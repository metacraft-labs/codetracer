## test_zgui_editor_one_path.nim — the zgui window's editor and the zgui story
## host draw the editor through the same model and the same view.
##
## ## The rule
##
## The zgui app's editor (`zgui/app/zgui_editor_frame.nim`) and the story host's
## editor story (`stories/story_mount.nim`) must stay one editor path:
##
##   * both DERIVE the frame through one model module: the app calls `frameOf`,
##     the story `editorFrameOfText`, and both must come from the same file,
##     where `editorFrameOfText` itself derives through that file's `frameOf`;
##   * both DRAW it through one view module: `buildEditorSkeleton` and
##     `renderEditorFrame` from the same file in both, and the app's
##     `updateEditorFrame` (its later frames) from that file too;
##   * neither defines any of those names itself.
##
## Story parity measures the story host; the window users run is the app. If
## the two drew through different code, a green parity floor would say nothing
## about the window, which is how the story-parity arm once measured a host
## that did not draw what users saw.
##
## ## How it is checked
##
## Structurally, with Nim's own parser: each module is parsed by
## `macros.parseStmt` at compile time, its `import` / `from` / `include`
## specs are resolved to files in this checkout (relative to the importer,
## then on the lane's module path), and each frame name a host calls is traced
## to the file that defines it: an imported module that defines it exported,
## or one that re-exports (`export`) the module defining it. Names an
## `import ... except` hides or a `from ... import` leaves out are not
## visible through that import. A module outside this checkout (std,
## isonim_zgui) supplies nothing here.
##
## ## The planted arms
##
## The checker takes a table of planted files that stand in for the files on
## disk, so the same code that grades the real modules grades:
##
##   * the app importing a different frame module (a fork of the model that
##     defines its own `frameOf` and `buildEditorSkeleton`) — divergence;
##   * the app defining its own `renderEditorFrame` — reported as local;
##   * the story host with the model's import removed — no supplier;
##   * the app no longer calling `updateEditorFrame` — the call is missing;
##   * the model's `editorFrameOfText` no longer deriving through `frameOf`.
##
## Each arm must be reported; the real modules must not be.
##
## No mocks: the real modules on disk, parsed by the real parser. The planted
## files are text handed to the same checker, not stand-ins for any code under
## test.

import std/[macros, sequtils, strutils, tables, unittest]
import ../../../common/assertion_tally
from std/os import parentDir, normalizedPath, `/`, isAbsolute, splitPath

var countedAssertions = 0
const ExpectedAssertions = 14

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  FrontendDir = currentSourcePath().parentDir() / ".." / ".."
  AppEditor = FrontendDir / "zgui" / "app" / "zgui_editor_frame.nim"
  StoryHost = FrontendDir / "stories" / "story_mount.nim"
  Derivations = ["frameOf", "editorFrameOfText"]
  ViewNames = ["buildEditorSkeleton", "renderEditorFrame", "updateEditorFrame"]
  AppCalls = ["frameOf", "buildEditorSkeleton", "renderEditorFrame",
              "updateEditorFrame"]
  StoryCalls = ["editorFrameOfText", "buildEditorSkeleton", "renderEditorFrame"]
  SearchRoots = [FrontendDir / "viewmodel", FrontendDir, FrontendDir / ".."]
    ## The lane's module path (`--path:src/frontend/viewmodel`), then the
    ## roots a non-relative in-tree spec resolves against.

type
  Planted = seq[tuple[path, text: string]]
    ## Files that stand in for the ones on disk at the same path.

  Import = object
    file: string
      ## The resolved file in this checkout.
    only: seq[string]
      ## `from X import a, b`: the names visible through it (empty: all).
    hidden: seq[string]
      ## `import X except a`: the names it hides.

  Parsed = object
    imports: seq[Import]
    defined: seq[tuple[name: string; exported: bool]]
    exported: seq[string]
      ## The module names an `export` statement re-exports.
    calls: seq[string]
    callsIn: seq[tuple[routine, callee: string]]
      ## Each top-level routine's callees.

# ---------------------------------------------------------------------------
# Parsing, at compile time
# ---------------------------------------------------------------------------

proc existsInTree(path: string; planted: Planted): bool {.compileTime.} =
  for p in planted:
    if p.path == path: return true
  when declared(fileExists):
    fileExists(path)
  else:
    gorgeEx("test -f '" & path & "'").exitCode == 0

proc sourceOf(path: string; planted: Planted): string {.compileTime.} =
  for p in planted:
    if p.path == path: return p.text
  staticRead(path)

proc nameOf(n: NimNode): string {.compileTime.} =
  case n.kind
  of nnkIdent, nnkSym: n.strVal
  of nnkPostfix: nameOf(n[1])
  of nnkAccQuoted: (if n.len > 0: nameOf(n[0]) else: "")
  of nnkPragmaExpr: nameOf(n[0])
  else: ""

proc expandSpec(spec: string): seq[string] {.compileTime.} =
  ## `a/[b, c]` as `a/b` and `a/c`; a quoted spec without its quotes.
  let s = spec.multiReplace(("\"", ""), (" ", ""), ("\n", ""))
  let open = s.find('[')
  if open < 0: return @[s]
  let close = s.rfind(']')
  let prefix = s[0 ..< open]
  for part in s[open + 1 ..< close].split(','):
    if part.len > 0: result.add prefix & part

proc specText(n: NimNode): string {.compileTime.} =
  ## A module spec as written, `as` alias dropped.
  if n.kind == nnkInfix and n[0].nameOf == "as": return specText(n[1])
  if n.kind in {nnkStrLit, nnkRStrLit, nnkTripleStrLit}: return n.strVal
  n.repr

proc resolve(spec, importer: string; planted: Planted): string {.compileTime.} =
  ## The file `spec` names, imported from `importer`; "" when it is not in
  ## this checkout.
  let rel = if spec.endsWith(".nim"): spec else: spec & ".nim"
  if rel.startsWith("."):
    let p = normalizedPath(importer.parentDir() / rel)
    return (if existsInTree(p, planted): p else: "")
  if rel.isAbsolute: return ""
  for root in SearchRoots:
    let p = normalizedPath(root / rel)
    if existsInTree(p, planted): return p
  ""

var parsedOnDisk {.compileTime.} = initTable[string, Parsed]()
  ## The modules parsed from disk, by path (a planted file is parsed each time).

proc parseModule(path: string; planted: Planted): Parsed {.compileTime.} =
  let onDisk = planted.allIt(it.path != path)
  if onDisk and parsedOnDisk.hasKey(path): return parsedOnDisk[path]
  let tree = parseStmt(sourceOf(path, planted))
  var routine = ""
  proc walk(n: NimNode; res: var Parsed; depth: int) =
    case n.kind
    of nnkImportStmt, nnkIncludeStmt:
      for spec in n:
        for s in expandSpec(specText(spec)):
          let f = resolve(s, path, planted)
          if f.len > 0: res.imports.add Import(file: f)
      return
    of nnkImportExceptStmt:
      var hidden: seq[string] = @[]
      for i in 1 ..< n.len: hidden.add nameOf(n[i])
      for s in expandSpec(specText(n[0])):
        let f = resolve(s, path, planted)
        if f.len > 0: res.imports.add Import(file: f, hidden: hidden)
      return
    of nnkFromStmt:
      var only: seq[string] = @[]
      for i in 1 ..< n.len: only.add nameOf(n[i])
      for s in expandSpec(specText(n[0])):
        let f = resolve(s, path, planted)
        if f.len > 0: res.imports.add Import(file: f, only: only)
      return
    of nnkExportStmt:
      for e in n: res.exported.add nameOf(e)
      return
    of RoutineNodes:
      let name = nameOf(n[0])
      if name.len > 0:
        res.defined.add (name, n[0].kind == nnkPostfix or
                               (n[0].kind == nnkPragmaExpr and n[0][0].kind == nnkPostfix))
      if depth == 0:
        let outer = routine
        routine = name
        for c in n: walk(c, res, depth + 1)
        routine = outer
        return
    of nnkCall, nnkCommand, nnkCallStrLit:
      var callee = n[0]
      if callee.kind == nnkBracketExpr: callee = callee[0]
      if callee.kind == nnkDotExpr: callee = callee[1]
      let name = nameOf(callee)
      if name.len > 0:
        res.calls.add name
        if routine.len > 0: res.callsIn.add (routine, name)
    else: discard
    for c in n: walk(c, res, if n.kind == nnkStmtList and depth == 0: 0 else: depth + 1)
  walk(tree, result, 0)
  if onDisk: parsedOnDisk[path] = result

proc visible(imp: Import; name: string): bool {.compileTime.} =
  (imp.only.len == 0 or name in imp.only) and name notin imp.hidden

proc suppliersOf(module, name: string; planted: Planted;
                 hops = 0): seq[string] {.compileTime.} =
  ## The files defining `name` that `module` exports: its own exported
  ## definition, or one reached through its `export`s.
  if hops > 4: return
  let m = parseModule(module, planted)
  for d in m.defined:
    if d.name == name and d.exported: return @[module]
  for e in m.exported:
    for imp in m.imports:
      let base = imp.file.splitPath.tail
      if base == e & ".nim" and imp.visible(name):
        for s in suppliersOf(imp.file, name, planted, hops + 1):
          if s notin result: result.add s

type
  HostPath = object
    host: string
    supplier: seq[tuple[name, file: string]]
      ## Each frame name the host calls, with the file it comes from ("" when
      ## nothing it imports supplies it, "<local>" when it defines it).
    problems: seq[string]

proc pathOf(host: string; mustCall: openArray[string];
            planted: Planted): HostPath {.compileTime.} =
  result.host = host
  let m = parseModule(host, planted)
  for name in mustCall:
    if name notin m.calls:
      result.problems.add host.splitPath.tail & " no longer calls " & name
  for name in @Derivations & @ViewNames:
    if name notin m.calls: continue
    if m.defined.anyIt(it.name == name):
      result.supplier.add (name, "<local>")
      result.problems.add host.splitPath.tail & " defines its own " & name
      continue
    var found: seq[string] = @[]
    for imp in m.imports:
      if not imp.visible(name): continue
      for s in suppliersOf(imp.file, name, planted):
        if s notin found: found.add s
    if found.len != 1:
      result.problems.add host.splitPath.tail & ": " & name & " comes from " &
        (if found.len == 0: "nothing it imports" else: found.join(" and "))
    result.supplier.add (name, if found.len == 1: found[0] else: "")

proc fileOf(p: HostPath; name: string): string {.compileTime.} =
  for s in p.supplier:
    if s.name == name: return s.file

proc divergence(planted: Planted = @[]): seq[string] {.compileTime.} =
  ## Every way the app's editor and the story host's editor have stopped
  ## sharing one path; empty when they share it.
  let app = pathOf(AppEditor, AppCalls, planted)
  let story = pathOf(StoryHost, StoryCalls, planted)
  result = app.problems & story.problems
  let model = app.fileOf("frameOf")
  let storyModel = story.fileOf("editorFrameOfText")
  if model.len > 0 and storyModel.len > 0 and model != storyModel:
    result.add "the app derives its frame in " & model &
      ", the story host in " & storyModel
  if storyModel.len > 0 and storyModel != "<local>":
    let m = parseModule(storyModel, planted)
    if not m.callsIn.anyIt(it.routine == "editorFrameOfText" and it.callee == "frameOf"):
      result.add "editorFrameOfText in " & storyModel & " no longer derives through frameOf"
    elif m.defined.allIt(it.name != "frameOf"):
      result.add "the frameOf editorFrameOfText calls is not " & storyModel & "'s"
  for name in ["buildEditorSkeleton", "renderEditorFrame"]:
    let a = app.fileOf(name)
    let s = story.fileOf(name)
    if a.len > 0 and s.len > 0 and a != s:
      result.add "the app's " & name & " is " & a & ", the story host's " & s
  let upd = app.fileOf("updateEditorFrame")
  let ren = app.fileOf("renderEditorFrame")
  if upd.len > 0 and ren.len > 0 and upd != ren:
    result.add "the app's updateEditorFrame is " & upd & ", its renderEditorFrame " & ren
  for m in result.mitems:
    m = m.replace(normalizedPath(FrontendDir) & "/", "src/frontend/")

proc suppliedBy(host: string; calls: openArray[string]; name: string): string {.compileTime.} =
  pathOf(host, calls, @[]).fileOf(name)

# ---------------------------------------------------------------------------
# The planted files
# ---------------------------------------------------------------------------

const
  ForkModel = FrontendDir / "view_vocabulary" / "editor_frame_model_fork.nim"
    ## A second frame module, as a front end that forked the model would have.

proc plantAppImporting(module: string): Planted {.compileTime.} =
  ## The app's editor with its model import pointed at `module`.
  let text = staticRead(AppEditor)
  doAssert "editor_frame_model" in text
  @[(AppEditor, text.replace("editor_frame_model,", module & ","))]

proc plantFork(): Planted {.compileTime.} =
  result = plantAppImporting("editor_frame_model_fork")
  result.add (ForkModel, """
import ./editor_frame_view
type EditorFrameModel* = ref object
proc frameOf*(m: EditorFrameModel): int = 0
proc buildEditorSkeleton*[R, N](r: R; s: int): int = 0
proc renderEditorFrame*[R, N](r: R; l: int; f: int): int = 0
proc updateEditorFrame*[R, N](r: R; l: int; p, n, f: int): int = 0
""")

proc plantLocalRender(): Planted {.compileTime.} =
  let text = staticRead(AppEditor)
  @[(AppEditor, text & """

proc renderEditorFrame*[R, N](r: R; layers: EditorLayers[N]; frame: EditorFrame): EditorFrameNodes[N] =
  discard
""")]

proc plantStoryWithoutModel(): Planted {.compileTime.} =
  let text = staticRead(StoryHost)
  doAssert "import ../view_vocabulary/editor_frame_model\n" in text
  @[(StoryHost, text.replace("import ../view_vocabulary/editor_frame_model\n", ""))]

proc plantAppWithoutUpdate(): Planted {.compileTime.} =
  let text = staticRead(AppEditor)
  doAssert "updateEditorFrame[" in text
  @[(AppEditor, text.replace("updateEditorFrame[", "renderEditorFrameRows["))]

proc plantModelNotDeriving(): Planted {.compileTime.} =
  let model = FrontendDir / "view_vocabulary" / "editor_frame_model.nim"
  let text = staticRead(model)
  let at = text.find("proc editorFrameOfText*")
  doAssert at >= 0
  @[(model, text[0 ..< at] & text[at .. ^1].replace("result = frameOf(m).frame",
                                                    "result = otherFrameOf(m).frame"))]

const
  Real = divergence()
  RealModel = suppliedBy(AppEditor, AppCalls, "frameOf")
  RealView = suppliedBy(AppEditor, AppCalls, "buildEditorSkeleton")
  Fork = divergence(plantFork())
  LocalRender = divergence(plantLocalRender())
  StoryWithoutModel = divergence(plantStoryWithoutModel())
  AppWithoutUpdate = divergence(plantAppWithoutUpdate())
  ModelNotDeriving = divergence(plantModelNotDeriving())

proc mentions(found: openArray[string]; parts: varargs[string]): bool =
  for f in found:
    if parts.allIt(it in f): return true
  false

suite "the app's editor and the story host's editor share one path":
  test "the real modules derive and draw through the same files":
    checkpoint("divergence: " & $Real)
    ck Real.len == 0
    ck RealModel.endsWith("view_vocabulary/editor_frame_model.nim")
    ck RealView.endsWith("view_vocabulary/editor_frame_view.nim")

suite "the planted divergences are reported":
  test "the app importing a forked frame model":
    checkpoint($Fork)
    ck Fork.mentions("derives its frame in", "editor_frame_model_fork.nim")
    ck Fork.mentions("buildEditorSkeleton is", "editor_frame_model_fork.nim")
    ck Fork.mentions("renderEditorFrame is", "editor_frame_model_fork.nim")

  test "the app defining its own renderEditorFrame":
    checkpoint($LocalRender)
    ck LocalRender.mentions("defines its own renderEditorFrame")
    ck LocalRender.len >= 1

  test "the story host without the model's import":
    checkpoint($StoryWithoutModel)
    ck StoryWithoutModel.mentions("story_mount.nim", "editorFrameOfText",
                                  "nothing it imports")
    ck StoryWithoutModel.mentions("buildEditorSkeleton", "nothing it imports")

  test "the app no longer drawing later frames through updateEditorFrame":
    checkpoint($AppWithoutUpdate)
    ck AppWithoutUpdate.mentions("no longer calls updateEditorFrame")
    ck AppWithoutUpdate.len == 1

  test "the model's editorFrameOfText not deriving through frameOf":
    checkpoint($ModelNotDeriving)
    ck ModelNotDeriving.mentions("no longer derives through frameOf")
    ck ModelNotDeriving.len == 1

whenEveryTestRan "the declared count was reached":
  check countedAssertions == ExpectedAssertions
