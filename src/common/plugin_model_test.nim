## plugin_model_test.nim — PLAT-7's contract suite for the PURE half of the
## plugin substrate: the manifest, its load-time validation, the DAG resolver
## and the activation planner.
##
## ## NO MOCKS
##
## There is no mock in this file and none is justified, because there is
## nothing to mock. `common/plugin_model` imports `std/[json, strutils,
## tables, sets, algorithm]` and `common/view_vocabulary`, and nothing else.
## Every manifest below is a JSON string — the same bytes a plugin would ship
## — not a stand-in for a collaborator. There is no clock, no filesystem, no
## process and no reactive graph here; those live on the other side of
## `plugin_host/`, and `test_plugin_lifecycle.nim` drives them for real.
##
## ## TRAP 13 (Verification-Harness-Traps §13)
##
## `unittest.check` inside a plain `proc` assigns a MODULE-LEVEL
## `testStatusIMPL` and leaves the running test's own status untouched — the
## test prints its failed comparison and still reports `[OK]`. **Every
## assertion helper in this file is a `template`.** The two sweeps PLAT-7 ran
## are recorded in the milestone: a direct one for `check` inside `proc`, and
## a WRAPPER-AWARE one, because a suite that asserts only through `ck` is
## invisible to a scanner looking for the word `check`.
##
## ## COUNTED ASSERTIONS (Verification-Harness-Traps §4c)
##
## Every assertion goes through `ck`, and a whole-run check after the last test asserts the tally
## against a number written from a run. A branch that returned early, a loop
## that skipped an entry, or a `continue` that dropped a case cannot reach the
## end of this file with the right count.
##
## ## THE ERROR SWEEP, AND ITS CONTROL
##
## §4.1's rule is that a load-time error NAMES THE EXTENSION. Asserting that
## per case would assert it for the cases somebody remembered. Instead every
## error this file constructs is accumulated in `allErrorsSeen` and swept at
## the end — and the sweep's own positive control is one hand-built error with
## an empty `plugin`, which `namesPlugin` must answer `false` for. A sweep
## that could only say yes is Verification-Harness-Traps §4 with a different
## coat on.

import std/[strutils, tables, unittest]
import assertion_tally

import plugin_model

var countedAssertions = 0
var allErrorsSeen: seq[PluginError] = @[]

template ck(condition: untyped) =
  inc countedAssertions
  check condition

template remember(errs: seq[PluginError]) =
  ## Feed the end-of-file sweep. A template rather than a proc for trap 13's
  ## reason even though it contains no `check` today — a helper that grows an
  ## assertion later must not have to be converted then.
  for e in errs:
    allErrorsSeen.add e

template ckRefused(errs: seq[PluginError]; expected: PluginErrorCode) =
  ## A refusal asserted AS a refusal — by code, never by "there was an error".
  ## Verification-Harness-Traps §4b: a test that checks only `errs.len > 0`
  ## passes when the manifest was refused for an unrelated reason.
  let es = errs
  remember(es)
  checkpoint("errors were:\n" & renderAll(es))
  var got = false
  for e in es:
    if e.code == expected: got = true
  ck got

template ckAccepted(p: ParsedManifest) =
  let parsed = p
  remember(parsed.errors)
  checkpoint("errors were:\n" & renderAll(parsed.errors))
  ck parsed.isOk

const CoreVersion = semver(1, 4, 0)

# ---------------------------------------------------------------------------
# Fixtures. Written as JSON text because that is what a plugin ships; a
# fixture built as a Nim object would skip the parser that half these cases
# are about.
# ---------------------------------------------------------------------------

proc manifestText(id: string; version = "1.0.0"; body = ""): string =
  result = "{\n  \"id\": \"" & id & "\",\n  \"version\": \"" & version & "\""
  if body.len > 0:
    result.add ",\n" & body
  result.add "\n}"

proc parseOne(id: string; version = "1.0.0"; body = ""): ParsedManifest =
  parseManifest(manifestText(id, version, body), id & ".json")

proc resolveOf(ms: varargs[ParsedManifest]): Resolution =
  var all: seq[ParsedManifest] = @[]
  for m in ms: all.add m
  resolve(all, CoreVersion)

# ---------------------------------------------------------------------------

suite "PLAT-7 manifest: identity, version, capabilities, contributions":

  test "a complete manifest parses, and every field survives the round trip":
    let p = parseOne("acme.heatmap", "2.3.1", """
  "displayName": "Heat map",
  "requires": { "core": ">=1.0.0 <2.0.0" },
  "capabilities": ["trace", "socket:local"],
  "activation": [
    { "event": "trace-opened" },
    { "event": "language", "value": "rust" },
    { "event": "command", "value": "acme.heatmap.show" }
  ],
  "contributes": {
    "pane": [ { "id": "acme.heatmap.pane", "views": ["Table", "Text"] } ],
    "command": [ { "id": "acme.heatmap.show", "title": "Show heat map" } ],
    "viewModel": [ { "id": "acme.heatmap.model", "version": "1.1.0" } ],
    "marker": [ { "id": "acme.heatmap.gutter" } ],
    "statusItem": [ { "id": "acme.heatmap.status" } ]
  }""")
    ckAccepted p
    let m = p.manifest
    ck m.id == "acme.heatmap"
    ck $m.version == "2.3.1"
    ck m.displayName == "Heat map"
    ck m.capabilities == {capTrace, capSocketLocal}
    ck m.activation.len == 3
    ck m.contributions.len == 5
    ck m.contributionsOf(ckPane).len == 1
    ck m.contributionsOf(ckPane)[0].views == @[pkTable, pkText]
    ck m.commandIds() == @["acme.heatmap.show"]
    ck m.contributionsOf(ckViewModel)[0].version == semver(1, 1, 0)
    # THE CAPABILITY THAT IS NOT THERE. §8.1.2's grants are separate, and a
    # manifest declaring two of six must not acquire a third.
    ck capSocketRemote notin m.capabilities
    ck capProcess notin m.capabilities

  test "the six capability names are the spec's own spellings":
    # §8.1.2's table. Written out here rather than derived, because this is
    # the one place where a copy is the point: if the enum's string values
    # were renamed, every manifest in the wild would break and this case is
    # what says so.
    var seen = 0
    for c in Capability:
      ck ($c) in ["process", "socket:local", "socket:remote", "fs:read",
                  "fs:write", "trace"]
      inc seen
    ck seen == 6

  test "an unknown capability is refused, naming the plugin and the set":
    let p = parseOne("acme.rogue", body = """
  "capabilities": ["trace", "kernel"]""")
    ckRefused p.errors, pecUnknownCapability
    ck renderAll(p.errors).contains("acme.rogue")
    ck renderAll(p.errors).contains("socket:remote")

  test "an unknown contribution surface is refused":
    let p = parseOne("acme.rogue", body = """
  "contributes": { "sidebar": [ { "id": "x" } ] }""")
    ckRefused p.errors, pecUnknownContribution

  test "a malformed version is refused rather than defaulted":
    ckRefused parseOne("acme.x", "2.3").errors, pecBadVersion
    ckRefused parseOne("acme.x", "v2.3.1").errors, pecBadVersion
    ckRefused parseOne("acme.x", "2.3.1-rc1").errors, pecBadVersion
    ckAccepted parseOne("acme.x", "0.0.1")

  test "a manifest with no id still produces an error that names something":
    let p = parseManifest("""{ "version": "1.0.0" }""", "nameless.json")
    ckRefused p.errors, pecMissingField
    ck p.errors[0].plugin == UnknownPluginId
    ck render(p.errors[0]).contains("nameless.json")

  test "text that is not JSON at all is a manifest error, not a crash":
    ckRefused parseManifest("not json", "broken.json").errors,
      pecMalformedManifest
    ckRefused parseManifest("[1, 2, 3]", "array.json").errors,
      pecMalformedManifest

suite "PLAT-7 manifest: a manifest naming something that does not exist":

  test "a pane naming a view outside PLAT-3's sixteen fails, naming both":
    let p = parseOne("acme.sparkles", body = """
  "contributes": {
    "pane": [ { "id": "acme.sparkles.pane", "views": ["Text", "Sparkline"] } ]
  }""")
    ckRefused p.errors, pecUnknownView
    let text = renderAll(p.errors)
    # The plugin, the surface, the offending entry, and the closed set.
    ck text.contains("acme.sparkles")
    ck text.contains("acme.sparkles.pane")
    ck text.contains("Sparkline")
    ck text.contains("ProgressIndicator")

  test "all sixteen of PLAT-3's entries are accepted by name":
    # DERIVED FROM THE VOCABULARY, not from a list written here. A
    # seventeenth entry admitted by PLAT-3 lands in this case without an
    # edit, and a renamed one reddens it.
    var names: seq[string] = @[]
    for n in knownViewNames():
      names.add "\"" & n & "\""
    ck names.len == 16
    let p = parseOne("acme.everything", body = """
  "contributes": {
    "pane": [ { "id": "acme.everything.pane", "views": [""" &
      names.join(", ") & """] } ]
  }""")
    ckAccepted p
    ck p.manifest.contributionsOf(ckPane)[0].views.len == 16

  test "an unknown activation event is refused, listing the declared set":
    let p = parseOne("acme.guess", body = """
  "activation": [ { "event": "on-tuesday" } ]""")
    ckRefused p.errors, pecUnknownActivation
    ck renderAll(p.errors).contains("trace-opened")

  test "an activation event that needs an argument and has none is refused":
    ckRefused parseOne("acme.a", body = """
  "activation": [ { "event": "language" } ]""").errors,
      pecActivationValueMissing
    ckRefused parseOne("acme.b", body = """
  "activation": [ { "event": "command" } ]""").errors,
      pecActivationValueMissing
    # `trace-opened` needs none, and must not be refused for lacking one.
    ckAccepted parseOne("acme.c", body = """
  "activation": [ { "event": "trace-opened" } ]""")

  test "activating on a command nobody contributes is a load-time error":
    # The same rule as the unknown view, one level up: a plugin whose only
    # activation event can never occur would never activate, and "never
    # activates" IS the silently missing feature §4.1 forbids.
    let p = parseOne("acme.ghost", body = """
  "activation": [ { "event": "command", "value": "acme.ghost.nowhere" } ]""")
    ckAccepted p                       # the manifest itself is well-formed
    let r = resolveOf(p)
    remember r.errors
    ck not r.isLoadable("acme.ghost")
    ck r.failureFor("acme.ghost").code == pecUnknownCommand
    ck render(r.failureFor("acme.ghost")).contains("acme.ghost.nowhere")

  test "the same activation is fine when a plugin contributes the command":
    let provider = parseOne("acme.tools", body = """
  "contributes": { "command": [ { "id": "acme.tools.run" } ] }""")
    let user = parseOne("acme.ghost", body = """
  "activation": [ { "event": "command", "value": "acme.tools.run" } ]""")
    let r = resolveOf(provider, user)
    remember r.errors
    ck r.errors.len == 0
    ck r.isLoadable("acme.ghost")

suite "PLAT-7: lazy by default, eager only with a stated reason":

  test "eager activation without a reason is refused at load":
    let p = parseOne("acme.greedy", body = """
  "activation": [ { "event": "startup" } ]""")
    ckRefused p.errors, pecEagerWithoutReason
    ck renderAll(p.errors).contains("slow startup")

  test "eager activation with a reason is accepted and the reason is kept":
    let p = parseOne("acme.greedy", body = """
  "activation": [ { "event": "startup",
                    "reason": "installs the trace-format decoder that every other plugin resolves against" } ]""")
    ckAccepted p
    ck p.manifest.activatesEagerly()
    ck p.manifest.eagerReasons()["startup"].contains("decoder")

  test "a plugin with no startup event is lazy, and is not in the eager plan":
    let lazy = parseOne("acme.lazy", body = """
  "activation": [ { "event": "trace-opened" } ]""")
    let eager = parseOne("acme.eager", body = """
  "activation": [ { "event": "startup", "reason": "owns the command palette" } ]""")
    let r = resolveOf(lazy, eager)
    remember r.errors
    ck r.errors.len == 0
    ck eagerPlan(r) == @["acme.eager"]
    ck lazyPlugins(r) == @["acme.lazy"]
    ck eagerReasonsIn(r).len == 1
    ck eagerReasonsIn(r)["acme.eager"] == "owns the command palette"

  test "a plugin activates on the event it declared and on no other":
    let p = parseOne("acme.noir", body = """
  "activation": [ { "event": "language", "value": "noir" } ]""")
    let r = resolveOf(p)
    remember r.errors
    ck plan(r, occurrence(aeLanguage, "noir")) == @["acme.noir"]
    ck plan(r, occurrence(aeLanguage, "rust")).len == 0
    ck plan(r, occurrence(aeTraceOpened)).len == 0
    ck plan(r, occurrence(aeStartup)).len == 0

suite "PLAT-7: resolution is a DAG, and it is total":

  test "dependencies come first in the order, transitively":
    let a = parseOne("acme.a", body = """
  "requires": { "plugins": { "acme.b": "^1.0.0" } }""")
    let b = parseOne("acme.b", body = """
  "requires": { "plugins": { "acme.c": "^1.0.0" } }""")
    let c = parseOne("acme.c")
    let r = resolveOf(a, b, c)
    remember r.errors
    ck r.errors.len == 0
    ck r.order == @["acme.c", "acme.b", "acme.a"]
    ck r.dependencyClosure("acme.a") == @["acme.c", "acme.b", "acme.a"]
    ck r.dependencyClosure("acme.c") == @["acme.c"]

  test "an activation plan carries the dependency closure, in order":
    let a = parseOne("acme.a", body = """
  "requires": { "plugins": { "acme.b": "^1.0.0" } },
  "activation": [ { "event": "trace-opened" } ]""")
    let b = parseOne("acme.b")
    let r = resolveOf(a, b)
    remember r.errors
    # `acme.b` declares NO activation event and is still in the plan, because
    # `acme.a` cannot run without it. A plan that contained only the declaring
    # plugin would activate it half-alive.
    ck plan(r, occurrence(aeTraceOpened)) == @["acme.b", "acme.a"]

  test "a missing dependency fails the dependent, naming both":
    let a = parseOne("acme.a", body = """
  "requires": { "plugins": { "acme.missing": "^1.0.0" } }""")
    let r = resolveOf(a)
    remember r.errors
    ck not r.isLoadable("acme.a")
    ck r.failureFor("acme.a").code == pecMissingDependency
    let text = render(r.failureFor("acme.a"))
    ck text.contains("acme.a")
    ck text.contains("acme.missing")

  test "a dependency at an unacceptable version is a conflict, not a miss":
    let a = parseOne("acme.a", body = """
  "requires": { "plugins": { "acme.b": ">=2.0.0 <3.0.0" } }""")
    let b = parseOne("acme.b", "1.9.9")
    let r = resolveOf(a, b)
    remember r.errors
    ck r.failureFor("acme.a").code == pecVersionConflict
    ck render(r.failureFor("acme.a")).contains("1.9.9")
    # And the dependency itself is unharmed: §4.2's rule is per subtree, and
    # `acme.b` has no failing dependency.
    ck r.isLoadable("acme.b")

  test "a failure blocks every dependent transitively, all-or-nothing":
    let a = parseOne("acme.a", body = """
  "requires": { "plugins": { "acme.b": "^1.0.0" } }""")
    let b = parseOne("acme.b", body = """
  "requires": { "plugins": { "acme.c": "^1.0.0" } }""")
    let c = parseOne("acme.c", body = """
  "capabilities": ["telepathy"]""")     # the root cause
    let r = resolveOf(a, b, c)
    remember r.errors
    ck r.failureFor("acme.c").code == pecUnknownCapability
    ck r.failureFor("acme.b").code == pecBlockedByDependency
    ck r.failureFor("acme.a").code == pecBlockedByDependency
    ck r.order.len == 0
    # THE BLOCKED ERROR NAMES THE PLUGIN THAT FAILED, not "something upstream".
    ck render(r.failureFor("acme.b")).contains("acme.c")
    ck render(r.failureFor("acme.a")).contains("acme.b")

  test "a healthy sibling of a failed subtree still loads":
    let bad = parseOne("acme.bad", body = """
  "capabilities": ["telepathy"]""")
    let good = parseOne("acme.good")
    let r = resolveOf(bad, good)
    remember r.errors
    ck not r.isLoadable("acme.bad")
    ck r.isLoadable("acme.good")
    ck r.order == @["acme.good"]

  test "a two-plugin cycle is an error naming the cycle, on both plugins":
    let a = parseOne("acme.a", body = """
  "requires": { "plugins": { "acme.b": "^1.0.0" } }""")
    let b = parseOne("acme.b", body = """
  "requires": { "plugins": { "acme.a": "^1.0.0" } }""")
    let r = resolveOf(a, b)
    remember r.errors
    ck r.failureFor("acme.a").code == pecDependencyCycle
    ck r.failureFor("acme.b").code == pecDependencyCycle
    # Each names the WHOLE path, starting at the plugin the error is about.
    ck r.failureFor("acme.a").detail == "acme.a -> acme.b -> acme.a"
    ck r.failureFor("acme.b").detail == "acme.b -> acme.a -> acme.b"
    ck r.order.len == 0

  test "a three-plugin cycle names all three, in path order":
    let a = parseOne("acme.a", body = """
  "requires": { "plugins": { "acme.b": "^1.0.0" } }""")
    let b = parseOne("acme.b", body = """
  "requires": { "plugins": { "acme.c": "^1.0.0" } }""")
    let c = parseOne("acme.c", body = """
  "requires": { "plugins": { "acme.a": "^1.0.0" } }""")
    let r = resolveOf(a, b, c)
    remember r.errors
    ck r.failureFor("acme.a").detail == "acme.a -> acme.b -> acme.c -> acme.a"
    ck r.failureFor("acme.b").detail == "acme.b -> acme.c -> acme.a -> acme.b"
    ck r.failureFor("acme.c").detail == "acme.c -> acme.a -> acme.b -> acme.c"

  test "a self-dependency is a cycle of one, and says so":
    let a = parseOne("acme.a", body = """
  "requires": { "plugins": { "acme.a": "^1.0.0" } }""")
    let r = resolveOf(a)
    remember r.errors
    ck r.failureFor("acme.a").code == pecDependencyCycle
    ck r.failureFor("acme.a").detail == "acme.a -> acme.a"

  test "two manifests claiming one id is a duplicate error":
    let r = resolveOf(parseOne("acme.a", "1.0.0"), parseOne("acme.a", "2.0.0"))
    remember r.errors
    ck r.failureFor("acme.a").code == pecDuplicatePlugin

  test "a core requirement the host does not meet fails, naming both versions":
    let old = parseOne("acme.future", body = """
  "requires": { "core": ">=9.0.0" }""")
    let r = resolveOf(old)
    remember r.errors
    ck r.failureFor("acme.future").code == pecCoreTooOld
    ck render(r.failureFor("acme.future")).contains("9.0.0")
    ck render(r.failureFor("acme.future")).contains($CoreVersion)

suite "PLAT-7: version ranges":

  test "the caret means the next major, and below 1.0.0 the next minor":
    var r: VersionRange
    ck parseVersionRange("^1.2.0", r)
    ck semver(1, 2, 0).satisfies(r)
    ck semver(1, 9, 9).satisfies(r)
    ck not semver(1, 1, 9).satisfies(r)
    ck not semver(2, 0, 0).satisfies(r)
    ck parseVersionRange("^0.2.0", r)
    ck semver(0, 2, 7).satisfies(r)
    ck not semver(0, 3, 0).satisfies(r)

  test "an explicit conjunction, an exact pin, and the wildcard":
    var r: VersionRange
    ck parseVersionRange(">=1.0.0 <1.5.0", r)
    ck semver(1, 4, 9).satisfies(r)
    ck not semver(1, 5, 0).satisfies(r)
    ck parseVersionRange("=1.4.0", r)
    ck semver(1, 4, 0).satisfies(r)
    ck not semver(1, 4, 1).satisfies(r)
    ck parseVersionRange("*", r)
    ck r.bounds.len == 0
    ck semver(99, 0, 0).satisfies(r)

  test "an unreadable range is refused rather than treated as permissive":
    var r: VersionRange
    ck not parseVersionRange("1.2.0", r)      # no operator
    ck not parseVersionRange("~1.2.0", r)     # tilde is not supported
    ck not parseVersionRange(">=1.2", r)      # not three components
    ck not parseVersionRange("", r)
    ckRefused parseOne("acme.a", body = """
  "requires": { "core": "~1.0.0" }""").errors, pecBadVersionRange

# ---------------------------------------------------------------------------
# How an error reads, how much a version may say, the spelling and shape a
# manifest must use, and what the resolver answers about plugins it refused
# or never saw. Every error below feeds the sweep at the end of the file.
# ---------------------------------------------------------------------------

suite "diagnostics: an error reads plugin first, one per line":

  test "render puts the plugin first and keeps even a one-character detail":
    # `render`'s doc: "THE PLUGIN COMES FIRST. A reader scanning a column of
    # these must be able to attribute every line without reading to the end
    # of it." The detail, however short, ends the line.
    let err = pluginError("acme.a", pecUnknownCapability, "x")
    remember @[err]
    ck render(err).startsWith("plugin 'acme.a': ")
    ck render(err).contains(codeText(pecUnknownCapability))
    ck render(err).endsWith(": x")

  test "renderAll writes one error per line, in order":
    # The column `render` is written for: one line per error, each
    # attributable by its start.
    let errs = @[pluginError("acme.a", pecMissingField, "first"),
                 pluginError("acme.b", pecBadVersion, "second")]
    remember errs
    ck renderAll(errs).splitLines() == @[render(errs[0]), render(errs[1])]

suite "manifest: a version is three short decimal components":

  test "four components, an empty component or a long one are refused":
    # `parseSemVer`'s doc: three decimal components, "refusing the rest
    # rather than half-supporting it", and "a version component of a
    # thousand digits is refused as too long rather than raising".
    var v: SemVer
    ck not parseSemVer("1.2.3.4", v)
    ck not parseSemVer("1..0", v)
    ck not parseSemVer("1.2.", v)
    ck not parseSemVer("1234567890.0.0", v)
    ck not parseSemVer("1" & "0".repeat(999) & ".0.0", v)
    # Nine digits is the longest component accepted, and it is read exactly.
    ck parseSemVer("123456789.0.0", v)
    ck v == semver(123456789, 0, 0)
    ckRefused parseOne("acme.x", "1.2.3.4").errors, pecBadVersion
    ckRefused parseOne("acme.x", "1..0").errors, pecBadVersion

  test "a manifest with no version is told the field is missing":
    # `version` is required: leaving it out is a missing field, not a
    # malformed value, so the author is told what to add.
    let p = parseManifest("""{ "id": "acme.a" }""", "a.json")
    remember p.errors
    ck p.errors.len == 1
    ck p.errors[0].code == pecMissingField

  test "<= is the reflexive companion of <":
    ck semver(1, 2, 3) <= semver(1, 2, 3)
    ck semver(1, 2, 3) <= semver(1, 2, 4)
    ck not (semver(1, 3, 0) <= semver(1, 2, 9))

  test "an unconstrained range is described as '*', however it was made":
    # `*` is "no constraint, said out loud" (`parseVersionRange`), and a
    # range with no bounds, a default-constructed one included, is that
    # range.
    var r: VersionRange
    ck parseVersionRange("*", r)
    ck describe(r) == "*"
    ck describe(VersionRange()) == "*"
    ck semver(7, 0, 0).satisfies(VersionRange())

suite "manifest: closed sets are matched by their own spelling":

  test "a name in another letter case is unknown, not a near miss":
    # The manifest module's rule: each closed set is matched by its own
    # spellings, and "an unknown member of any of the four is a pecUnknown*
    # error" with no "unrecognised, ignored" arm. Folding case would accept
    # names that no vocabulary contains.
    ckRefused parseOne("acme.a", body = """
  "contributes": { "pane": [ { "id": "acme.a.pane", "views": ["table"] } ] }""").errors,
      pecUnknownView
    ckRefused parseOne("acme.a", body = """
  "capabilities": ["Trace"]""").errors, pecUnknownCapability
    ckRefused parseOne("acme.a", body = """
  "contributes": { "Command": [ { "id": "acme.a.run" } ] }""").errors,
      pecUnknownContribution
    ckRefused parseOne("acme.a", body = """
  "activation": [ { "event": "Trace-Opened" } ]""").errors,
      pecUnknownActivation
    ckRefused parseOne("acme.a", body = """
  "contributes": { "pane": [ { "id": "acme.a.pane", "views": ["Text"],
                               "nativeViews": ["GPUI"] } ] }""").errors,
      pecUnknownFrontEnd
    ckRefused parseOne("acme.a", body = """
  "contributes": { "pane": [ { "id": "acme.a.pane", "views": ["Text"],
                               "requirement": "Required" } ] }""").errors,
      pecUnknownRequirement

  test "the same names in their own spelling are accepted":
    # The control for the case above: those refusals are about the
    # spelling, not about the entries.
    ckAccepted parseOne("acme.a", body = """
  "capabilities": ["trace"],
  "activation": [ { "event": "trace-opened" } ],
  "contributes": {
    "pane": [ { "id": "acme.a.pane", "views": ["Table"],
                "nativeViews": ["gpui"], "requirement": "required" } ],
    "command": [ { "id": "acme.a.run" } ]
  }""")

suite "manifest: a field of the wrong shape is refused, never read anyway":

  test "a top level that is not an object is malformed, whatever it is":
    for text in ["\"acme.a\"", "42", "true", "null"]:
      ckRefused parseManifest(text, "scalar.json").errors, pecMalformedManifest

  test "requires and capabilities of the wrong shape are malformed":
    ckRefused parseOne("acme.a", body = """
  "requires": []""").errors, pecMalformedManifest
    ckRefused parseOne("acme.a", body = """
  "requires": { "plugins": ["acme.b"] }""").errors, pecMalformedManifest
    ckRefused parseOne("acme.a", body = """
  "capabilities": "trace" """).errors, pecMalformedManifest

  test "a contribution without an id is refused, not registered nameless":
    ckRefused parseOne("acme.a", body = """
  "contributes": { "command": [ { "title": "Run" } ] }""").errors,
      pecMissingField

  test "a plugin id holding the pane separator is refused with a true reason":
    # parseManifest's own note: the pane-id wording says "more than one
    # '/'", which is false about a plugin id holding one, so this refusal is
    # worded for the plugin id. A refusal must be right about what it names.
    let p = parseOne("acme/tool")
    ckRefused p.errors, pecBadPluginId
    var detail = ""
    for e in p.errors:
      if e.code == pecBadPluginId: detail = e.detail
    ck detail.contains("'acme/tool'")
    ck not detail.contains("more than one")

  test "a pane activation needs its pane, and matches that pane only":
    # `pane` is one of the events whose meaning is entirely in the argument
    # (`EventsNeedingValue`), and matching is exact: a declared pane matches
    # that pane and nothing else.
    ckRefused parseOne("acme.a", body = """
  "activation": [ { "event": "pane" } ]""").errors,
      pecActivationValueMissing
    let p = parseOne("acme.p", body = """
  "activation": [ { "event": "pane", "value": "acme.p/acme.p.pane" } ],
  "contributes": { "pane": [ { "id": "acme.p.pane", "views": ["Text"] } ] }""")
    ckAccepted p
    let r = resolveOf(p)
    remember r.errors
    ck plan(r, occurrence(aePane, "acme.p/acme.p.pane")) == @["acme.p"]
    ck plan(r, occurrence(aePane, "acme.other/pane")).len == 0

suite "resolution: what it answers about refused and unknown plugins":

  test "an id the registry never saw is not loadable, and asking why is safe":
    # `failureFor`'s doc: for an unknown id it answers an error whose code is
    # `pecMissingDependency`, so that a diagnostic path cannot crash a host.
    let r = resolveOf(parseOne("acme.a"))
    remember r.errors
    ck not r.isLoadable("acme.nobody")
    let why = r.failureFor("acme.nobody")
    remember @[why]
    ck why.code == pecMissingDependency
    ck why.plugin == "acme.nobody"

  test "the failure shown beside a plugin is the first one found":
    # `Resolution.failed`: "The FIRST error attributed to each plugin — what
    # a user is shown beside that plugin's name." A manifest with two
    # problems keeps the first; a refused plugin caught in a cycle keeps its
    # own fault, and the cycle is still reported.
    let two = parseManifest(
      """{ "id": "acme.two", "capabilities": ["telepathy"] }""", "two.json")
    let r = resolveOf(two)
    remember r.errors
    ck r.errors.len == 2
    ck r.errors[1].code == pecUnknownCapability
    ck r.failureFor("acme.two").code == pecMissingField
    let a = parseOne("acme.a", body = """
  "capabilities": ["telepathy"],
  "requires": { "plugins": { "acme.b": "^1.0.0" } }""")
    let b = parseOne("acme.b", body = """
  "requires": { "plugins": { "acme.a": "^1.0.0" } }""")
    let cyc = resolveOf(a, b)
    remember cyc.errors
    ck cyc.failureFor("acme.a").code == pecUnknownCapability
    ck cyc.failureFor("acme.b").code == pecDependencyCycle
    var cycleOnA = false
    for e in cyc.errors:
      if e.plugin == "acme.a" and e.code == pecDependencyCycle: cycleOnA = true
    ck cycleOnA

  test "a plugin that already failed collects no follow-on complaints":
    # resolve(): "Only the REPORTING is suppressed for an already-failed
    # plugin, so a manifest with a bad version does not also collect a
    # dependency complaint about itself." The core requirement, likewise, is
    # checked only for a plugin still standing.
    let g = parseOne("acme.g", body = """
  "capabilities": ["telepathy"],
  "requires": { "core": ">=9.0.0",
                "plugins": { "acme.gone": "^1.0.0", "acme.h": ">=2.0.0" } }""")
    let h = parseOne("acme.h")
    let r = resolveOf(g, h)
    remember r.errors
    var aboutG: seq[PluginErrorCode] = @[]
    for e in r.errors:
      if e.plugin == "acme.g": aboutG.add e.code
    ck pecCoreTooOld notin aboutG
    ck pecMissingDependency notin aboutG
    ck pecVersionConflict notin aboutG
    ck aboutG == @[pecUnknownCapability]
    ck r.isLoadable("acme.h")

  test "a plugin that failed has no closure to activate":
    # `dependencyClosure` is "what an activation must walk"; a plugin that
    # cannot load has nothing to walk, even when its dependencies are fine.
    let a = parseOne("acme.a", body = """
  "capabilities": ["telepathy"],
  "requires": { "plugins": { "acme.b": "^1.0.0" } }""")
    let b = parseOne("acme.b")
    let r = resolveOf(a, b)
    remember r.errors
    ck not r.isLoadable("acme.a")
    ck r.dependencyClosure("acme.a").len == 0
    ck r.dependencyClosure("acme.b") == @["acme.b"]

  test "the eager-reasons report covers exactly the plugins started eagerly":
    # The activation module: "the set of plugins paid for at startup is
    # exactly the set whose authors wrote down why, and `eagerReasonsIn` is
    # what a `--why-slow` style report reads." A plugin that failed to load
    # is never started, so its reason is not part of that report.
    let broken = parseOne("acme.eager", body = """
  "activation": [ { "event": "startup", "reason": "owns the command palette" } ],
  "requires": { "plugins": { "acme.gone": "^1.0.0" } }""")
    let fine = parseOne("acme.fine", body = """
  "activation": [ { "event": "startup", "reason": "draws the gutter" } ]""")
    let r = resolveOf(broken, fine)
    remember r.errors
    ck eagerPlan(r) == @["acme.fine"]
    ck eagerReasonsIn(r).len == 1
    ck not eagerReasonsIn(r).hasKey("acme.eager")
    ck eagerReasonsIn(r)["acme.fine"] == "draws the gutter"

suite "PLAT-7: every load-time error names the plugin":

  # A whole-run check, not a case: it sweeps what every case above
  # constructed, so it holds only of a run of every case (`ct test` runs each
  # case alone).
  whenEveryTestRan "the sweep over every error this file produced":
    # THE SWEEP. Not "the cases I remembered", but every error constructed
    # anywhere above — `ckRefused`, `ckAccepted` and `remember` all feed it.
    checkpoint("swept " & $allErrorsSeen.len & " errors")
    ck allErrorsSeen.len >= 25
    var offenders: seq[string] = @[]
    for e in allErrorsSeen:
      if not e.namesPlugin():
        offenders.add render(e)
    if offenders.len > 0:
      checkpoint(offenders.join("\n"))
    ck offenders.len == 0

  test "the sweep's own control: it can answer no":
    # Verification-Harness-Traps §4 — a scanner that finds nothing passes
    # every "must not contain" check. This is the same predicate, on the same
    # code path, handed an error it must reject.
    let anonymous = PluginError(plugin: "", code: pecMalformedManifest,
                                detail: "who wrote this")
    ck not anonymous.namesPlugin()
    ck pluginError("acme.a", pecMalformedManifest, "x").namesPlugin()

  test "every error code has its own text, and none is empty":
    var seen: Table[string, PluginErrorCode]
    seen = initTable[string, PluginErrorCode]()
    var n = 0
    for c in PluginErrorCode:
      let t = codeText(c)
      ck t.len > 0
      ck not seen.hasKey(t)
      seen[t] = c
      inc n
    ck n == 41

whenEveryTestRan "the tally":
  # Written from a run. See the header, Verification-Harness-Traps §4c.
  check countedAssertions == 275
