## sync/synced_signals.nim
##
## The registry of every signal a mirrored session carries: each writable
## `Signal` of the session's `ReplayDataStore` and of its panel ViewModels,
## found by walking their fields, with a JSON encoder and decoder for each.
##
## WHY WALKED AND NOT LISTED. A hand-written list of the fields to mirror
## falls behind the ViewModels the day one of them grows a signal, and a
## mirror that silently lacks a field shows a webview that disagrees with the
## primary in exactly that field. Walking the objects' fields means a new
## signal is mirrored without anyone remembering to, and the signals that
## cannot be (they hold closures) are reported by name rather than lost:
## `skippedKeys` is what a test asserts on.
##
## Memos are not registered — `Memo` is not a `Signal` — because they are
## computed: the mirror recomputes them from the mirrored inputs, which is
## both cheaper on the wire and what keeps the two sides' derivations the
## same code.
##
## Keys are `<owner>.<field>` (`store.calltrace.lines`, `calltrace.scrollPosition`),
## identical on every build of the same source, which is the one thing a
## primary and its mirrors must share: they are always the same bundle.
##
## Works on both the C and JS backends.

import std/[json, jsonutils, macros, options, sets, strutils, tables, typetraits]
  # `sets` and `tables` are not used by name: `jsonutils` finds its hooks for
  # `HashSet` and `Table` only when those modules are in scope where the
  # generic is instantiated. Without them a `HashSet` is written as an object
  # and read back as an array — a round trip that fails at runtime.

import isonim/core/[graph, signals]

import ../session_vm
import ../store/replay_data_store
import ../viewmodels/flow_layout
from ../viewmodels/chronology_presets import ChronologyPreset,
  ChronologySortCol

type
  SyncedSignal* = object
    ## One mirrored signal.
    key*: string
    read*: proc(): JsonNode
      ## Read the current value, encoded. Reading subscribes the caller's
      ## effect to the signal.
    track*: proc()
      ## Read the current value WITHOUT encoding it: subscribes the caller's
      ## effect to the signal, which is how the publisher observes it. The
      ## publisher encodes a changed signal once, when a batch is cut for a
      ## receiver (`sync_publisher.flush`), not on every write: encoding is
      ## the whole value (main's flow window in the Pascal sudoku solver is
      ## about 9 MB), and on every write it held the renderer's main thread
      ## for tens of seconds with nobody listening (codetracer-pm issue
      ## 2026-11-26-pascal-sudoku-flow-of-main-makes-the-renderer-unresponsive).
    write*: proc(value: JsonNode)
      ## Decode `value` and write it. A value that does not decode as this
      ## signal's type is ignored, so a mirror never crashes on a message
      ## from a primary it disagrees with.

  SyncRegistry* = object
    signals*: seq[SyncedSignal]
    index: Table[string, int]
    skippedKeys*: seq[string]
      ## Signals that exist but cannot be mirrored (their values hold
      ## closures or ViewModel references). Listed so a test can say which.

const
  EncodeOptions = ToJsonOptions(enumMode: joptEnumString)
  DecodeOptions = Joptions(allowMissingKeys: true, allowExtraKeys: true)

# A `Table` whose key is an enum, by its entries. `jsonutils` has hooks for
# string keys only, and without these the table went out as its internal
# layout — its `data` seq, each slot's `hcode` — which is not a value: a hash is
# an `int`, and a mirror whose `int` is 32 bits (a WebAssembly plugin) could not
# read a 64-bit primary's hashes at all (a RangeDefect on the first snapshot,
# measured on `state.originPreferences.eagerMode`). Both ends go through this
# module, so the encoding changes for both at once.
proc toJsonHook*[K: enum; V](t: Table[K, V]; opt = initToJsonOptions()): JsonNode =
  result = newJObject()
  for k, v in t:
    result[$k] = toJson(v, opt)

proc fromJsonHook*[K: enum; V](t: var Table[K, V]; jsonNode: JsonNode;
                               opt = Joptions()) =
  t = initTable[K, V]()
  if jsonNode.isNil or jsonNode.kind != JObject:
    raise newException(ValueError, "an enum-keyed table is a JSON object")
  for k, v in jsonNode:
    var value: V
    fromJson(value, v, opt)
    t[parseEnum[K](k)] = value

proc holdsNil(node: JsonNode): bool =
  ## Whether `node` is nil or holds a nil node at any depth.
  ##
  ## It reads the children in place, through `mvalues`. An iterator that
  ## takes the table by value (`json.pairs`, and `tables.values` under it)
  ## copied the WHOLE table, every key included, on each object it visited:
  ## for an object of 1000 members with 4000-byte keys, 20 walks took 1.05 s
  ## on the JS backend and 17.7 ms on C, against 0.36 ms and 0.12 ms through
  ## `mvalues` (a micro-benchmark at codetracer ef03225213). Nothing is
  ## written through it.
  if node.isNil:
    return true
  case node.kind
  of JObject:
    for child in node.fields.mvalues:
      if child.holdsNil:
        return true
  of JArray:
    for i in 0 ..< node.elems.len:
      if node.elems[i].holdsNil:
        return true
  else:
    discard
  false

macro hasCaseBranches(T: typedesc): bool =
  ## Whether object type `T` has a `case` section: `fields` reads only the
  ## fields of its default branch, so such a type is not read field by field.
  proc caseIn(n: NimNode): bool =
    if n.kind == nnkRecCase: return true
    for c in n:
      if caseIn(c): return true
    false
  newLit(caseIn(getTypeImpl(getTypeImpl(T)[1])))

var typesBeingRead {.compileTime.}: seq[string]
  ## The types `carriesJsonNode` is inside of, so that a type that holds
  ## itself (an object with a `seq` of its own type) ends the descent.

proc carriesJsonNode*(T: typedesc): bool {.compileTime.} =
  ## Whether a value of type `T` can carry a `JsonNode`, decided when the
  ## program is compiled. Only a carried `JsonNode` can put a nil inside an
  ## encoded tree: `jsonutils` writes a nil ref as `null` and builds every
  ## other node itself. A ref is not followed, and counts as carrying one.
  when T is JsonNode:
    true
  elif T is ref or T is ptr or T is pointer:
    true
  elif T is distinct:
    carriesJsonNode(distinctBase(T))
  elif T is (seq or array or openArray):
    carriesJsonNode(elementType(default(T)))
  elif T is Option:
    carriesJsonNode(typeof(default(T).get))
  elif T is (Table or OrderedTable):
    carriesJsonNode(typeof(block: (for v in default(T).values: v)))
  elif T is (object or tuple):
    let name = $T
    if name in typesBeingRead:
      false
    else:
      typesBeingRead.add name
      var carries = false
      when not hasCaseBranches(T) and
          compiles((for f in default(T).fields: discard)):
        for f in default(T).fields:
          # `if`, not `when`: the call runs once every instance of this
          # proc is compiled, which a type that holds itself needs.
          if carriesJsonNode(typeof(f)):
            carries = true
      else:
        # A case object: `fields` would read only its default branch.
        carries = true
      discard typesBeingRead.pop
      carries
  else:
    false

var encodesWalkedForNil*: int
  ## How many encodes walked their tree for a nil: the cost suites count
  ## these to show a type with no `JsonNode` is never walked.

proc toJsonHook*(node: JsonNode; opt: ToJsonOptions): JsonNode =
  ## A `JsonNode` inside a value, as the wire carries it: itself (the same
  ## reference, as `joptJsonNodeAsRef` passes it), and a nil one as a fresh
  ## `null`.
  ##
  ## `FlowValueText.value` is nil for a step that recorded no value, and a
  ## nil passed through as itself made `encode` copy the WHOLE encoded tree
  ## to replace it (`copyNilAsNull`): for main's flow window that was a deep
  ## copy of every value on every write. Written here, where the nil is met,
  ## no tree is copied, and the bytes are the same: the copy wrote the same
  ## `null` at the same place.
  if node.isNil: newJNull() else: node

# A flow value, by its recorded fields: not its presentation.
# `FlowValueText.presented` is the cache its text is presented into when it is
# first drawn (Omniscience-Flow.md "A flow value is presented when it is
# drawn"), shared by the copies of the value in one process. It is not a fact
# about the value. Written out, it put `"presented":null` into every encoded
# value (and, once a value was drawn, the presenter's output), so the wire
# changed under every mirror; the golden "the bytes are those the copying
# encoder wrote" in test_session_mirroring went red on agents `be80f5893`. A
# mirror presents its own copy when it draws it, so the decoder gives a value
# that recorded a tree a fresh, empty cache.
proc toJsonHook*(v: FlowValueText; opt: ToJsonOptions): JsonNode =
  result = newJObject()
  for name, field in v.fieldPairs:
    when name != "presented":
      result[name] = toJson(field, opt)

proc fromJsonHook*(v: var FlowValueText; jsonNode: JsonNode; opt = Joptions()) =
  v = FlowValueText()
  if jsonNode.isNil or jsonNode.kind != JObject:
    raise newException(ValueError, "a flow value is a JSON object")
  for name, field in v.fieldPairs:
    when name != "presented":
      if jsonNode.hasKey(name):
        fromJson(field, jsonNode[name], opt)
  if v.text.len == 0 and not v.value.isNil and v.value.kind != JNull:
    v.presented = FlowPresented()

# A chronology preset and a typed table's sort column, by their names. Both
# were enums with string values and were mirrored as those strings; agents
# `bdf58ebf7` made them `distinct string` (an open set: a registered typed
# table brings its own). The probe in `walk` stopped compiling for them
# (jsonutils' distinct path, `a.distinctBase.fromJson(b)`; most likely its
# private `distinctBase` meeting the `std/typetraits` one imported here), and
# `eventLog.presetSignal` and `eventLog.typedSortCol` went to `skippedKeys`: a
# mirror showed the primary's sort direction over its own sort column. A hook
# is tried before that path, in both directions, so the fix does not depend on
# the cause, and puts the same strings on the wire as the enums did.
proc toJsonHook*(v: ChronologyPreset; opt: ToJsonOptions): JsonNode =
  newJString(string(v))

proc fromJsonHook*(v: var ChronologyPreset; jsonNode: JsonNode;
                   opt = Joptions()) =
  if jsonNode.isNil or jsonNode.kind != JString:
    raise newException(ValueError, "a chronology preset is a JSON string")
  v = ChronologyPreset(jsonNode.getStr)

proc toJsonHook*(v: ChronologySortCol; opt: ToJsonOptions): JsonNode =
  newJString(string(v))

proc fromJsonHook*(v: var ChronologySortCol; jsonNode: JsonNode;
                   opt = Joptions()) =
  if jsonNode.isNil or jsonNode.kind != JString:
    raise newException(ValueError, "a typed table's sort column is a JSON string")
  v = ChronologySortCol(jsonNode.getStr)

proc copyNilAsNull(node: JsonNode): JsonNode =
  ## A copy of `node` in which every nil node is a JSON `null`.
  if node.isNil:
    return newJNull()
  case node.kind
  of JObject:
    result = newJObject()
    for key, child in node.pairs:
      result[key] = copyNilAsNull(child)
  of JArray:
    result = newJArray()
    for child in node.elems:
      result.add copyNilAsNull(child)
  else:
    result = node.copy

proc encode[T](value: T): JsonNode =
  ## `value` as the wire carries it.
  ##
  ## A NIL `JsonNode` INSIDE A VALUE IS WRITTEN AS `null`. A signal may hold
  ## one: `FlowValueText.value` is nil for a step that recorded no value.
  ## `jsonutils.toJson` passes a `JsonNode` through as the same reference
  ## (`joptJsonNodeAsRef`), so the encoded tree had a nil child, and
  ## `std/json`'s `$`, `copy` and `==` all dereference it. The publisher's
  ## snapshot and batches then raised, and every mirror of the session
  ## stayed at the last message it had received: under `ct host` the page's
  ## panes showed no stop and no watches. The tree is copied only when it
  ## holds a nil, and never changed in place, because its nodes are the
  ## signal's own value. A mirror decodes the `null` as a `JNull` node, which
  ## the readers of such a field treat as "no value" as they treat nil.
  ##
  ## A nil `JsonNode` FIELD is written as `null` by `toJsonHook` above, so
  ## the copy below is left for a nil inside a JSON tree a value carries,
  ## which no signal is known to hold.
  ##
  ## A value whose type carries no `JsonNode` cannot hold such a nil, and is
  ## not walked (`carriesJsonNode`): most signals are of such types.
  result = toJson(value, EncodeOptions)
  when carriesJsonNode(T):
    inc encodesWalkedForNil
    if result.holdsNil:
      result = copyNilAsNull(result)

proc add[T](reg: var SyncRegistry; key: string; sig: Signal[T]) =
  let s = sig
  reg.index[key] = reg.signals.len
  reg.signals.add SyncedSignal(
    key: key,
    read: proc(): JsonNode = encode(s.val),
    # `trackRead`, not `discard s.val`: `val` returns the value, which on
    # the JS backend is a deep copy of an object (`nimCopy`): the very cost
    # `track` exists to avoid.
    track: proc() = trackRead(s),
    write: proc(value: JsonNode) =
      var decoded: T
      try:
        fromJson(decoded, value, DecodeOptions)
      except CatchableError, AssertionDefect:
        return
      s.val = decoded)

proc walk[T](reg: var SyncRegistry; prefix: string; x: T) =
  ## Register every `Signal` field of `x`, descending into plain object
  ## fields (the store's per-domain groups). Refs are not followed: they lead
  ## to other ViewModels, the backend and the collaboration core.
  for name, field in x.fieldPairs:
    when field is Signal:
      when compiles((var t = field.val; fromJson(t, newJNull());
                     discard toJson(t))):
        reg.add(prefix & name, field)
      else:
        reg.skippedKeys.add prefix & name
    elif field is object:
      reg.walk(prefix & name & ".", field)

template walkVM(reg: var SyncRegistry; prefix: string; vm: typed) =
  if not vm.isNil:
    reg.walk(prefix & ".", vm[])

proc syncedSignalsOf*(session: SessionViewModel): SyncRegistry =
  ## The registry for `session`: its store and every panel ViewModel it has.
  ## The same call on a primary and on its mirror yields the same keys,
  ## because both are built by `initializePanelViewModels`.
  result.index = initTable[string, int]()
  if session.isNil or session.store.isNil:
    return
  result.walk("store.", session.store[])
  result.walkVM("state", session.stateVM)
  result.walkVM("calltrace", session.calltraceVM)
  result.walkVM("eventLog", session.eventLogVM)
  result.walkVM("flow", session.flowVM)
  result.walkVM("editor", session.editorVM)
  result.walkVM("timeline", session.timelineVM)
  result.walkVM("debugControls", session.debugControlsVM)
  result.walkVM("search", session.searchVM)
  result.walkVM("searchResults", session.searchResultsVM)
  result.walkVM("pointList", session.pointListVM)
  result.walkVM("scratchpad", session.scratchpadVM)
  result.walkVM("shell", session.shellVM)
  result.walkVM("fileTree", session.fileTreeVM)
  result.walkVM("terminalOutput", session.terminalOutputVM)
  result.walkVM("traceLog", session.traceLogVM)
  result.walkVM("requestPanel", session.requestPanelVM)
  result.walkVM("originChain", session.originChainVM)
  # The Low Level Code panel (a VS Code webview draws it over a mirror).
  result.walkVM("lowLevelCode", session.lowLevelCodeVM)

proc find*(reg: SyncRegistry; key: string): Option[SyncedSignal] =
  ## The signal registered under `key`, if any.
  if reg.index.hasKey(key):
    some(reg.signals[reg.index[key]])
  else:
    none(SyncedSignal)

proc keys*(reg: SyncRegistry): seq[string] =
  for s in reg.signals:
    result.add s.key

proc snapshot*(reg: SyncRegistry): JsonNode =
  ## Every registered signal's current value, as `[{key, value}, …]`.
  result = newJArray()
  for s in reg.signals:
    result.add %*{"key": s.key, "value": s.read()}
