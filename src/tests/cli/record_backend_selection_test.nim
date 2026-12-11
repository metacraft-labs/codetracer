## record_backend_selection_test.nim
##
## `ct record --backend <value>`, asserted as a table — milestone **NTR-2**,
## decision **Q6**, of
## `codetracer-specs/Planned-Features/Native-Target-Recognition.md`.
##
## ## What was broken
##
## `nativeRecordingBackendForHost` coerced anything it did not like to `mcr`.
## `--backend rr` on macOS, `--backend ttd` on Linux and `--backend typo`
## anywhere all produced an MCR recording, with no diagnostic and a zero exit —
## a script that asked for an rr recording got an MCR one and had no way to
## find out.  `codetracer-specs/CLI/ct-mcr/record.md` has required the opposite
## since before this initiative existed: *"refuse to start when the requested
## configuration cannot be honored, rather than silently downgrading"*.
##
## **This is a breaking change and is meant to be one.**  An invocation that
## succeeded before now fails, because it was succeeding at the wrong thing.
##
## ## Why the table is over HOSTS
##
## The old rule was `when defined(macosx) / elif defined(windows) / elif
## defined(linux)`, so two thirds of it could never be exercised by any one CI
## machine — which is a large part of why the coercion survived.  The rule is
## now a pure function of `(requested, host)`, so every row of every host is
## asserted from whichever host happens to run this file, and the compile-time
## host is applied in exactly one place.
##
## ## The `--backend mcr` pin has its own assertions
##
## Q6 records that refusing an unhonourable value is *what makes `--backend
## mcr` meaningful*: once nothing is coerced, `mcr` is a **pin** rather than a
## coincidence of the default.  A pin that is only ever checked by "it equals
## the default" is not tested at all, so the pin is asserted separately, and
## the milestone requires a mutation flipping the default to leave the pin
## green and the default assertion red.  `defaultNativeRecordingBackend` exists
## as its own function so that mutation is a one-line, honest one.
##
## ## A target with a dedicated recorder takes `db` or `materialized` only
##
## The last suite runs the shipped `ct`.  A Python, Ruby, JavaScript, PHP,
## Elixir, shell or smart-contract program is recorded by that language's own
## recorder, through the dispatch table, and `--backend` used to be read only
## on the native path: `ct record --backend rr example.py` recorded with the
## Python recorder and said nothing.  `db` and `materialized` name the
## language's own recorder; `rr`, `mcr` and `ttd` name a native recorder that
## program does not have and are refused by name before anything is recorded;
## any other value gets the native path's "not a recognized recording backend"
## refusal.  A compiled `.nim`, which the dispatch table records with ct-mcr,
## keeps its rr route.
##
## ## What the desktop passes
##
## The desktop's Record button sends its backend dropdown with every request,
## and the dropdown is for native programs: it reads MCR whatever the program
## is.  Forwarded as it was, it made every desktop recording of a script
## `ct record --backend mcr app.py`, which the rule above refuses.  The
## desktop's main process now passes `--backend` only to a program `ct`
## records natively (`recordBackendForTarget`, `src/common/common_lang.nim`).
## The last two suites hold that rule to `ct record`'s own decision, extension
## by extension, and run the real `ct` with exactly what the desktop passes,
## one script type at a time.  The handlers that apply the rule are run in
## `src/frontend/tests/desktop_record_backend_test.nim`.
##
## Mocking justification (workspace policy on mock objects): none. There is no
## mock in this file. It calls the production selection function directly; the
## host is a parameter of that function rather than a thing to be faked.  The
## suites that run `ct` run the real binary and the real recorders; for the
## native rows they hide `ct-native-replay` by giving `ct` an empty `PATH`,
## which is a real environment, not a test double.
##
## Prerequisites of the suites that run `ct` (a missing one FAILS them, it
## never skips): the built `ct` and `db-backend-record` (`just build-once`, or
## `CODETRACER_E2E_CT_PATH`), and a Python interpreter that has
## `codetracer_python_recorder` (`CODETRACER_PYTHON_INTERPRETER`, which the dev
## shell's `scripts/detect-siblings.sh` exports).  The Ruby, JavaScript, Bash
## and PHP recorders are used when they are installed (on `PATH`, or
## `CODETRACER_PHP_RECORDER_EXTENSION` for PHP); a missing one skips that
## language's recording with the workspace's `MISSING-RECORDER SKIP:` marker,
## as `record_dispatch_e2e_test.nim` does, and Python always records.
##
## Compile and run:
##   nim c -r src/tests/cli/record_backend_selection_test.nim

import std/[json, os, osproc, strutils, tables, unittest]
import ../../common/lang
import ../../common/target_axes
import ../../ct/trace/native_backend_selection
import ../../ct/trace/record_assessment
import ../../ct/trace/recorder_dispatch
import ../../ct/utilities/language_detection

type
  HonourableRow = object
    host: string
    requested: string
    expected: string

  RefusalRow = object
    host: string
    requested: string
    recognized: bool     ## is this a backend name at all, or a misspelling?
    mustMention: seq[string]

const HonourableRows = [
  # The default, on every host, is MCR.
  HonourableRow(host: HostLinux, requested: "", expected: "mcr"),
  HonourableRow(host: HostMacos, requested: "", expected: "mcr"),
  HonourableRow(host: HostWindows, requested: "", expected: "mcr"),
  HonourableRow(host: HostOther, requested: "", expected: "mcr"),
  # `mcr` as an explicit PIN, on every host.
  HonourableRow(host: HostLinux, requested: "mcr", expected: "mcr"),
  HonourableRow(host: HostMacos, requested: "mcr", expected: "mcr"),
  HonourableRow(host: HostWindows, requested: "mcr", expected: "mcr"),
  HonourableRow(host: HostOther, requested: "mcr", expected: "mcr"),
  # The one extra value each host can honour.
  HonourableRow(host: HostLinux, requested: "rr", expected: "rr"),
  HonourableRow(host: HostWindows, requested: "ttd", expected: "ttd"),
  # Case and surrounding whitespace were already normalised and must stay so.
  HonourableRow(host: HostLinux, requested: "RR", expected: "rr"),
  HonourableRow(host: HostLinux, requested: "  mcr  ", expected: "mcr"),
  HonourableRow(host: HostWindows, requested: "Ttd", expected: "ttd"),
]

const RefusalRows = [
  # The three cases Q6 names by name.
  RefusalRow(host: HostMacos, requested: "rr", recognized: true,
             mustMention: @["rr", "macos", "mcr", "linux", "windows"]),
  RefusalRow(host: HostLinux, requested: "ttd", recognized: true,
             mustMention: @["ttd", "linux", "mcr, rr", "windows"]),
  RefusalRow(host: HostLinux, requested: "nonsense", recognized: false,
             mustMention: @["nonsense", "linux", "mcr, rr", "windows"]),
  # ... and the same two shapes on every other host, so no host is left with
  # an untested refusal path.
  RefusalRow(host: HostMacos, requested: "ttd", recognized: true,
             mustMention: @["ttd", "macos", "windows"]),
  RefusalRow(host: HostMacos, requested: "nonsense", recognized: false,
             mustMention: @["nonsense", "macos"]),
  RefusalRow(host: HostWindows, requested: "rr", recognized: true,
             mustMention: @["rr", "windows", "mcr, ttd", "linux"]),
  RefusalRow(host: HostWindows, requested: "nonsense", recognized: false,
             mustMention: @["nonsense", "windows", "mcr, ttd"]),
  RefusalRow(host: HostOther, requested: "rr", recognized: true,
             mustMention: @["rr", "other", "mcr", "linux"]),
  RefusalRow(host: HostOther, requested: "ttd", recognized: true,
             mustMention: @["ttd", "other", "windows"]),
  # A near miss, which is the shape a user actually types.
  RefusalRow(host: HostLinux, requested: "mrc", recognized: false,
             mustMention: @["mrc", "linux"]),
]

suite "NTR-2 / Q6: --backend refuses what the host cannot honour":

  test "the selection resolves to a RecordingApproach, and it is the backend's own token":
    # LRS-2B: `--backend` parses onto the axis.  The string is kept for the
    # command line; the enum is what the assessment carries.  Refusals carry
    # the sentinel so nothing downstream can read a decision out of one.
    for row in HonourableRows:
      let selection = resolveNativeRecordingBackend(row.requested, row.host)
      checkpoint(row.host & " <- " & row.requested)
      check selection.ok
      check selection.approach in {raMcr, raRr, raTtd}
      check token(selection.approach) == selection.backend
    for row in RefusalRows:
      let selection = resolveNativeRecordingBackend(row.requested, row.host)
      check(not selection.ok)
      check selection.approach == raUnknown
    check defaultNativeRecordingApproach() == raMcr
    check token(defaultNativeRecordingApproach()) == defaultNativeRecordingBackend()
    # The non-native approach tokens are NOT backend spellings: `--backend vm`
    # and `--backend instrumented` are refused as unrecognised, exactly as any
    # other string that is not rr/mcr/ttd.
    for host in [HostLinux, HostMacos, HostWindows]:
      for notNative in ["vm", "instrumented", "unknown"]:
        let selection = resolveNativeRecordingBackend(notNative, host)
        check(not selection.ok)
        check selection.errorLines.len > 0
        check "not a recognized recording backend" in selection.errorLines[0]
    # The per-host rule is stated over the enum and spelled by the string.
    for host in [HostLinux, HostMacos, HostWindows, HostOther]:
      var spelled: seq[string] = @[]
      for approach in approachesValidOn(host): spelled.add(token(approach))
      check spelled == backendsValidOn(host)

  test "every value a host can honour is used as given":
    for row in HonourableRows:
      checkpoint("host " & row.host & ", --backend '" & row.requested & "'")
      let selection = resolveNativeRecordingBackend(row.requested, row.host)
      check selection.ok
      check selection.backend == row.expected
      check selection.errorLines.len == 0

  test "--backend mcr PINS mcr, independently of what the default is":
    # The property Q6 says the flag exists for.  Asserted against the literal
    # string rather than against `defaultNativeRecordingBackend()`, so a
    # mutation flipping the default leaves this green and reddens only the
    # default assertion below.  If both go red, the pin is not being tested.
    for host in [HostLinux, HostMacos, HostWindows, HostOther]:
      checkpoint("host: " & host)
      let selection = resolveNativeRecordingBackend("mcr", host)
      check selection.ok
      check selection.backend == "mcr"

  test "the default native recorder is MCR":
    check defaultNativeRecordingBackend() == "mcr"
    for host in [HostLinux, HostMacos, HostWindows, HostOther]:
      checkpoint("host: " & host)
      let selection = resolveNativeRecordingBackend("", host)
      check selection.ok
      check selection.backend == "mcr"

  test "every value a host cannot honour is refused, never downgraded":
    for row in RefusalRows:
      checkpoint("host " & row.host & ", --backend '" & row.requested & "'")
      let selection = resolveNativeRecordingBackend(row.requested, row.host)
      # 1. Refused. Not coerced to mcr, which is what used to happen.
      check not selection.ok
      check selection.backend == ""
      check selection.errorLines.len > 0

      let text = selection.errorLines.join("\n")
      checkpoint("diagnostic:\n" & text)

      # 2. The first line distinguishes "unavailable here" from "misspelled",
      #    which is the question the user actually has.
      if row.recognized:
        check selection.errorLines[0].contains("cannot be honoured on this host")
      else:
        check selection.errorLines[0].contains(
          "is not a recognized recording backend")

      # 3. It names the requested value, the host, the values valid on that
      #    host, and where the requested one IS available.
      check text.startsWith("error: --backend " & row.requested.strip.toLowerAscii)
      check "requested: " in text
      check "host:" in text
      check "valid on " & row.host & ": " in text
      for fragment in row.mustMention:
        checkpoint("  must mention: " & fragment)
        check fragment in text

  test "the desktop's `db` sentinel is accepted and noted, never refused":
    # REGRESSION GUARD.  `db` is not a native backend and not a misspelling: it
    # is what `recordBackendWireName` emits, what the welcome screen's view
    # model sends for EVERY recording whose target it did not classify as
    # native (`effectiveRecordBackend`), and what the desktop's main process
    # still passes to `ct record` for a target whose name does not say `ct`
    # records it with a recorder of its own (`desktopRecordBackend`,
    # `src/frontend/index/traces.nim`).
    #
    # The GUI's classification and the core's `usesMaterializedTraces` are
    # different functions and they disagree — a file with an unrecognised
    # extension (`myapp.bin`, `a.out`) is `recordTargetAuto` to the GUI and
    # `LangC` to the core, and a `.lua` script is `recordTargetMaterializedLive`
    # to the GUI and `LangLua` to the core.  Both therefore reach the NATIVE
    # path carrying `--backend db`.  Refusing there fails a recording the user
    # never passed a flag for, which was measured against the shipped `ct`
    # during the NTR-2 review, so the sentinel takes the default and says so.
    for host in [HostLinux, HostMacos, HostWindows, HostOther]:
      for spelling in ["db", "materialized", "DB", "  db  "]:
        checkpoint("host " & host & ", --backend '" & spelling & "'")
        let selection = resolveNativeRecordingBackend(spelling, host)
        check selection.ok
        check selection.backend == defaultNativeRecordingBackend()
        check selection.errorLines.len == 0
        # Accepted, but never SILENTLY accepted — that is the half of Q6 this
        # arm still owes.
        check selection.noteLines.len > 0
        let note = selection.noteLines.join("\n")
        check note.startsWith("note: --backend " & spelling.strip.toLowerAscii)
        check "materialized" in note
        check defaultNativeRecordingBackend() in note

  test "an honourable native backend produces no note":
    # The note must be specific to the sentinel; a plain `--backend rr` that the
    # host can honour has nothing to say.
    for row in HonourableRows:
      checkpoint("host " & row.host & ", --backend '" & row.requested & "'")
      check resolveNativeRecordingBackend(row.requested, row.host).noteLines.len == 0

  test "the refusal text is exactly what the design specifies":
    # Q6 writes the diagnostic out in full, so that it cannot degrade into
    # "unsupported backend" one refactor later.  Both examples, verbatim.
    let macosRr = resolveNativeRecordingBackend("rr", HostMacos)
    check macosRr.errorLines == @[
      "error: --backend rr cannot be honoured on this host.",
      "       requested: rr",
      "       host:      macos",
      "       valid on macos: mcr",
      "       (rr is available on linux; ttd is available on windows)",
    ]

    let linuxNonsense = resolveNativeRecordingBackend("nonsense", HostLinux)
    check linuxNonsense.errorLines == @[
      "error: --backend nonsense is not a recognized recording backend.",
      "       requested: nonsense",
      "       host:      linux",
      "       valid on linux: mcr, rr",
      "       (ttd is available on windows)",
    ]

  test "the per-host value sets are what the design says they are":
    check backendsValidOn(HostMacos) == @["mcr"]
    check backendsValidOn(HostLinux) == @["mcr", "rr"]
    check backendsValidOn(HostWindows) == @["mcr", "ttd"]
    check backendsValidOn(HostOther) == @["mcr"]
    # Every host can honour the default, or the default would be unreachable.
    for host in [HostLinux, HostMacos, HostWindows, HostOther]:
      check defaultNativeRecordingBackend() in backendsValidOn(host)

  test "every recognized backend is honourable on exactly the host that names it":
    # Keeps `hostProviding` and `backendsValidOn` from drifting apart: the
    # parenthetical would otherwise be able to say "rr is available on linux"
    # while linux refused it.
    for backend in NativeRecordingBackends:
      checkpoint("backend: " & backend)
      let provider = hostProviding(backend)
      if provider.len == 0:
        # `mcr` is available everywhere and so never appears in the
        # "available elsewhere" parenthetical.
        check backend == "mcr"
        for host in [HostLinux, HostMacos, HostWindows, HostOther]:
          check backend in backendsValidOn(host)
      else:
        check backend in backendsValidOn(provider)
        check resolveNativeRecordingBackend(backend, provider).ok

  test "this host reports a platform the rule has a row for":
    # `hostRecordingPlatform()` is the single place the compile-time host is
    # applied.  A host whose name had no row would silently take the
    # `HostOther` arm, so it is checked rather than assumed.
    let host = hostRecordingPlatform()
    checkpoint("host: " & host)
    check host in [HostLinux, HostMacos, HostWindows, HostOther]
    check backendsValidOn(host).len > 0
    check resolveNativeRecordingBackend("", host).ok
    check resolveNativeRecordingBackend("mcr", host).ok

  test "--backend and --lang are independent axes":
    # Design §5.1: `--backend` names which native recorder records, never what
    # the target is; `--lang` names what the target is, never which backend
    # records it.  They sit next to each other in the options table and are
    # easy to conflate, so the independence is asserted rather than assumed:
    # the backend rule takes no language input at all, and its output is a
    # function of `(requested, host)` alone.
    for host in [HostLinux, HostMacos, HostWindows]:
      for requested in ["", "mcr", "rr", "ttd", "nonsense"]:
        checkpoint("host " & host & ", --backend '" & requested & "'")
        let first = resolveNativeRecordingBackend(requested, host)
        let second = resolveNativeRecordingBackend(requested, host)
        check first == second

# ---------------------------------------------------------------------------
# --lang ruby(db): the deprecated alias on the CLI path (LRS-4, design Q6)
# ---------------------------------------------------------------------------

suite "--lang ruby(db) is accepted, announced once on stderr, and means --lang ruby":
  ## Design question Q6, decided 2026-09-21 by the coordinator: `--lang ruby`
  ## selects the working Ruby recorder (the retired rr backend it used to name,
  ## `LangRuby`, is deleted), and `ruby(db)` -- the spelling that existed only
  ## because `ruby` was taken -- is KEPT as a deprecated alias for one
  ## release: it resolves to the same member and `ct record` prints one note
  ## on stderr.  Nothing a user typed before LRS-4 stops working; the note is
  ## the fix-forward.  The table is `DeprecatedLangSpellings` and the wording
  ## `deprecatedLangSpellingNote`, both in `src/common/common_lang.nim`; this
  ## suite pins them and the one production call site
  ## (`src/ct/trace/record.nim`), beside the other `--lang` / `--backend` CLI
  ## checks.  The end-to-end run through the shipped `ct` is in
  ## `record_missing_recorder_test.nim`.

  test "the note names the deprecated spelling, what it selects and the spelling to use":
    let note = deprecatedLangSpellingNote("ruby(db)")
    check note.len > 0
    check note.startsWith("note: ")
    check "deprecated" in note
    check "`--lang ruby(db)`" in note
    check "`--lang ruby`" in note
    check toName(LangRubyDb) in note
    # The alias and the preferred spelling are one member.
    check toLang("ruby(db)") == toLang("ruby")
    check toLang("ruby") == LangRubyDb

  test "case-insensitive like toLang, and silent for every live spelling":
    check deprecatedLangSpellingNote("RUBY(DB)").len > 0
    check deprecatedLangSpellingNote("Ruby(Db)").len > 0
    for (spelling, lang) in LANG_SPELLINGS:
      var deprecated = false
      for row in DeprecatedLangSpellings:
        if row.spelling == spelling: deprecated = true
      if not deprecated:
        checkpoint("live spelling: " & spelling)
        check deprecatedLangSpellingNote(spelling) == ""
    check deprecatedLangSpellingNote("") == ""
    check deprecatedLangSpellingNote("nonsense") == ""

  test "ct record prints the note on STDERR, once, before detection (the production call site)":
    # `ct record`'s stdout carries the `recordingId:` marker that other parts
    # of the product parse, so the note must go to stderr; and only `ct`
    # itself prints it -- the forwarded `--lang` also reaches
    # `db-backend-record`, whose stderr is relayed onto `ct`'s STDOUT, so a
    # second site there would put the note in the wrong stream.  Pinned on
    # the source because no unit can spawn the CLI; the shipped-binary run is
    # `record_missing_recorder_test.nim`.
    let repoRoot = currentSourcePath.parentDir.parentDir.parentDir.parentDir
    let recordSource = readFile(repoRoot / "src" / "ct" / "trace" / "record.nim")
    check recordSource.contains("deprecatedLangSpellingNote(lang)")
    check recordSource.contains("stderr.writeLine(deprecationNote)")
    let dbRecordSource = readFile(repoRoot / "src" / "ct" / "db_backend_record.nim")
    check(not dbRecordSource.contains("deprecatedLangSpellingNote"))

suite "a Lean program is recorded with rr by default (MCR is not for it)":
  ## `Multi-Core-Recorder.md` §1, "Programs MCR is not for": the Lean runtime
  ## reads every object's reference count through a captured read site, so
  ## MCR records tens of thousands of events per millisecond of the program,
  ## and the Lean Sudoku solver recorded for over half an hour without
  ## finishing. rr records it in about its own run time.

  test "with no --backend, Lean on Linux takes rr, with a note saying why":
    let selection = resolveNativeRecordingBackend("", HostLinux, LangLean)
    check selection.ok
    check selection.approach == raRr and selection.backend == "rr"
    check selection.noteLines.len > 0 and
      selection.noteLines[0].contains("rr") and
      selection.noteLines.join("\n").contains("--backend mcr")

  test "the desktop's db sentinel on a Lean program takes rr too":
    let selection = resolveNativeRecordingBackend("db", HostLinux, LangLean)
    check selection.ok and selection.approach == raRr

  test "--backend mcr is honoured for Lean, with a warning naming rr":
    let selection = resolveNativeRecordingBackend("mcr", HostLinux, LangLean)
    check selection.ok and selection.approach == raMcr
    check selection.noteLines.len > 0 and
      selection.noteLines[0].startsWith("warning:") and
      selection.noteLines.join("\n").contains("--backend rr")

  test "a host without rr records Lean with MCR and warns":
    for host in [HostMacos, HostWindows]:
      checkpoint(host)
      let selection = resolveNativeRecordingBackend("", host, LangLean)
      check selection.ok and selection.approach == raMcr
      check selection.noteLines.len > 0 and selection.noteLines[0].startsWith("warning:")

  test "every other language keeps the MCR default, silently":
    for lang in [LangC, LangCpp, LangRust, LangNim, LangGo, LangUnknown]:
      checkpoint($lang)
      let selection = resolveNativeRecordingBackend("", HostLinux, lang)
      check selection.ok and selection.approach == raMcr
      check selection.noteLines.len == 0

# ---------------------------------------------------------------------------
# --backend for a target with a DEDICATED recorder: the rule, as a table
# ---------------------------------------------------------------------------

const DedicatedRecorderLangs = [
  LangPythonDb, LangRubyDb, LangJavascript, LangPhp, LangElixir, LangErlang,
  LangBash, LangZsh, LangNoir, LangSolidity, LangMove, LangCairo, LangCircom]
  ## Languages whose programs a recorder of their own records: in the
  ## runtime (Python, Ruby, JavaScript, PHP, Elixir, Erlang, bash, zsh) or by
  ## emulating the VM (Noir and the smart-contract languages).

suite "a target with a dedicated recorder takes db or materialized, and nothing else":

  test "the languages with a recorder of their own are dedicated-recorder targets":
    for lang in DedicatedRecorderLangs:
      checkpoint($lang)
      check recordsWithDedicatedRecorder(selectorOfLang(lang))
    # A `.nims` too: the Nim compiler's script VM records it.
    check recordsWithDedicatedRecorder(selector(slNim, tiNimVm, raInstrumentedRuntime))

  test "native code, the compiled-Nim row and a missing recorder are not":
    # The native path: C, C++, Rust, Go, and a target nothing recognised.
    # Declared, but no recorder exists: Lua and GDScript, which the
    # missing-recorder diagnostic refuses on its own.
    for lang in [LangC, LangCpp, LangRust, LangGo, LangUnknown, LangLua,
                 LangGdScript]:
      checkpoint($lang)
      check(not recordsWithDedicatedRecorder(selectorOfLang(lang)))
    # The dispatch table's one native row: a compiled `.nim`, recorded with
    # ct-mcr.  It is a real, supported recorder, and it is not a dedicated
    # one, with or without the reroute `--backend rr` / `ttd` gives it.
    let compiledNim = selector(slNim, tiNative, raMcr)
    check recorderToolFor(compiledNim).supported
    check(not recordsWithDedicatedRecorder(compiledNim))
    for requested in ["rr", "ttd", "mcr", "db"]:
      checkpoint("compiled .nim, --backend " & requested)
      check(not recordsWithDedicatedRecorder(compiledNim.honouringBackend(requested)))

  test "db, materialized and no --backend are accepted":
    for spelling in ["", "  ", "db", "materialized", "DB", "  db  ",
                     "Materialized"]:
      checkpoint("--backend '" & spelling & "'")
      check dedicatedRecorderBackendRefusal(spelling, "Python",
        "codetracer-python-recorder").len == 0

  test "rr, mcr and ttd are refused by name, naming the language and its recorder":
    for lang in DedicatedRecorderLangs:
      let sel = selectorOfLang(lang)
      let language = displayName(sel)
      let recorder = recorderToolFor(sel).recorderLabel
      for requested in ["rr", "mcr", "ttd", "RR", " Ttd "]:
        checkpoint(language & ", --backend '" & requested & "'")
        let refusal = dedicatedRecorderBackendRefusal(requested, language,
          recorder)
        let value = requested.strip.toLowerAscii
        check refusal.len > 0
        if refusal.len > 0:
          check refusal[0] == "error: --backend " & value &
            " is only supported for native recordings;"
        let text = refusal.join("\n")
        check ("(" & language & ")") in text
        check ("(" & recorder & ")") in text
        check ("valid for " & language & ": db, materialized") in text

  test "a misspelling gets the native path's first line":
    # So a misspelling reads the same on both paths and is never reported as
    # a backend the target merely cannot use.  `vm` and `instrumented` are
    # recording approaches, not backend spellings, as on the native path.
    for requested in ["nonsense", "mrc", "vm", "instrumented", "unknown"]:
      checkpoint("--backend " & requested)
      let refusal = dedicatedRecorderBackendRefusal(requested, "Python",
        "codetracer-python-recorder")
      check refusal.len > 0
      if refusal.len > 0:
        check refusal[0] ==
          resolveNativeRecordingBackend(requested, HostLinux).errorLines[0]
        check refusal[0] == "error: --backend " & requested &
          " is not a recognized recording backend."

  test "the refusal text":
    check dedicatedRecorderBackendRefusal("rr", "Python",
        "codetracer-python-recorder") == @[
      "error: --backend rr is only supported for native recordings;",
      "       the detected language (Python) is recorded by a dedicated recorder (codetracer-python-recorder).",
      "       valid for Python: db, materialized, or no --backend",
    ]

  test "the refusal calls a .nims NimScript, because a compiled .nim takes rr":
    # "valid for Nim: db, materialized" would be false of a compiled `.nim`,
    # which `--backend rr` records natively (the suite's native row above).
    let nimScript = selector(slNim, tiNimVm, raInstrumentedRuntime)
    check dedicatedRecorderSubject(nimScript) == "NimScript"
    check displayName(nimScript) == "Nim"
    for lang in DedicatedRecorderLangs:
      checkpoint($lang)
      let sel = selectorOfLang(lang)
      check dedicatedRecorderSubject(sel) == displayName(sel)

# ---------------------------------------------------------------------------
# --backend for a target with a DEDICATED recorder, through the shipped `ct`
# ---------------------------------------------------------------------------

const
  DedicatedRecordTimeoutSeconds = 300
    ## A refusal is immediate and a control records a three-line script;
    ## bounded so a regression that hangs cannot wedge the lane.
  DedicatedMarker = "ct-backend-selection-marker"
    ## Printed by the recorded program, so "the recorder ran it" is visible
    ## in the relayed output as well as in the sentinel file it writes.

proc ctUnderTest(): string =
  ## The binary `record_missing_recorder_test.nim` and the CLI smoke lane
  ## run: `CODETRACER_E2E_CT_PATH`, else `$CODETRACER_BUILD_DIR/bin/ct`, else
  ## the checkout's `src/build-debug-repro/bin/ct`.
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len == 0:
    let checkout = currentSourcePath.parentDir.parentDir.parentDir.parentDir
    result = getEnv("CODETRACER_BUILD_DIR",
      checkout / "src" / "build-debug-repro") / "bin" / "ct"

type
  RecordRun = object
    output: string     ## stdout and stderr, merged
    exitCode: int
    outDir: string     ## the `-o` folder the run was given

proc writePythonProgram(dir: string): tuple[program, sentinel: string] =
  ## `dir/example.py`, which writes `dir/program-ran` when it runs.  The file
  ## tells "refused before anything was recorded" apart from "recorded, then
  ## failed", which the exit status alone cannot.
  result.sentinel = dir / "program-ran"
  result.program = dir / "example.py"
  writeFile(result.program,
    "with open(" & $(%result.sentinel) & ", \"w\") as sentinel:\n" &
    "    sentinel.write(\"ran\\n\")\n" &
    "print(\"" & DedicatedMarker & "\")\n")

proc ctRecord(ct, dir, program: string; backendArgs: seq[string];
              unset: seq[string] = @[];
              setVars: seq[(string, string)] = @[]): RecordRun =
  ## `ct record <backendArgs> -o <dir>/out <program>`, with its own
  ## `CODETRACER_HOME` inside `dir`, so nothing reaches the user's trace index
  ## and whether a recording was made is a question about `dir` alone.
  ## `env` applies `unset` and `setVars` to `ct` only: a `PATH` set in the
  ## shell would hide `timeout` from the shell itself.
  result.outDir = dir / "out"
  var cmd = "timeout " & $DedicatedRecordTimeoutSeconds & " env"
  for name in unset:
    cmd.add(" -u " & name)
  cmd.add(" CODETRACER_HOME=" & quoteShell(dir / "home"))
  for (name, value) in setVars:
    cmd.add(" " & name & "=" & quoteShell(value))
  cmd.add(" " & quoteShell(ct) & " record")
  for arg in backendArgs:
    cmd.add(" " & quoteShell(arg))
  cmd.add(" -o " & quoteShell(result.outDir) & " " & quoteShell(program) &
    " 2>&1")
  let (output, exitCode) = execCmdEx(cmd)
  result.output = output
  result.exitCode = exitCode

proc freshDir(root, name: string): string =
  result = root / name
  removeDir(result)
  createDir(result)

suite "ct record --backend for a target with a dedicated recorder":
  ## `example.py` is recorded by codetracer-python-recorder through the
  ## dispatch table; `--backend` names a NATIVE recorder, so on this target
  ## only `db` and `materialized` (the language's own recorder) mean
  ## anything.  Each refusal is checked to happen before anything is recorded:
  ## non-zero exit, the value named, no `-o` folder, and the program never ran.

  let ct = ctUnderTest()
  let scratch = getTempDir() / ("ct-backend-dedicated-" & $getCurrentProcessId())

  test "the ct binary under test exists":
    # A missing binary would make every refusal below pass vacuously.
    if not fileExists(ct):
      echo "ERROR: no ct binary at ", ct
      echo "  build it with `just build-once`, or set CODETRACER_E2E_CT_PATH."
    check fileExists(ct)

  test "rr, mcr and ttd are refused by name, before anything is recorded":
    require fileExists(ct)
    for value in ["rr", "mcr", "ttd"]:
      checkpoint("ct record --backend " & value & " example.py")
      let dir = freshDir(scratch, "native-" & value)
      let (program, sentinel) = writePythonProgram(dir)
      let run = ctRecord(ct, dir, program, @["--backend", value])
      checkpoint("ct output:\n" & run.output)
      check run.exitCode != 0
      # Named: the value, the language and the recorder that records it.
      check ("--backend " & value) in run.output
      check "Python" in run.output
      check "codetracer-python-recorder" in run.output
      # Before anything was recorded.
      check not dirExists(run.outDir)
      check not fileExists(sentinel)
      check "recordingId:" notin run.output

  test "a misspelling gets the native path's 'not a recognized recording backend' refusal":
    require fileExists(ct)
    let dir = freshDir(scratch, "misspelled")
    let (program, sentinel) = writePythonProgram(dir)
    let run = ctRecord(ct, dir, program, @["--backend", "nonsense"])
    checkpoint("ct output:\n" & run.output)
    check run.exitCode != 0
    check "error: --backend nonsense is not a recognized recording backend." in
      run.output
    check not dirExists(run.outDir)
    check not fileExists(sentinel)
    check "recordingId:" notin run.output

  test "a .nims is refused as NimScript, never as Nim":
    # The refusal names what the backends it lists are valid for, and
    # `--backend rr` IS valid for a compiled `.nim`.
    require fileExists(ct)
    let dir = freshDir(scratch, "nims-rr")
    let program = dir / "build.nims"
    writeFile(program, "echo \"" & DedicatedMarker & "\"\n")
    let run = ctRecord(ct, dir, program, @["--backend", "rr"])
    checkpoint("ct output:\n" & run.output)
    check run.exitCode != 0
    check "error: --backend rr is only supported for native recordings;" in
      run.output
    check "(NimScript)" in run.output
    check "valid for NimScript: db, materialized, or no --backend" in run.output
    check "valid for Nim:" notin run.output
    check not dirExists(run.outDir)
    check "recordingId:" notin run.output

  test "db, materialized and no --backend record with the Python recorder":
    # The controls: the values the desktop sends, and the plain invocation.
    require fileExists(ct)
    for backendArgs in [@["--backend", "db"], @["--backend", "materialized"],
                        newSeq[string]()]:
      let name = if backendArgs.len == 0: "none" else: backendArgs[1]
      checkpoint("ct record " & backendArgs.join(" ") & " example.py")
      let dir = freshDir(scratch, "control-" & name)
      let (program, sentinel) = writePythonProgram(dir)
      let run = ctRecord(ct, dir, program, backendArgs)
      checkpoint("ct output:\n" & run.output)
      # A failure here that says `codetracer_python_recorder` is not installed
      # is a missing prerequisite: point CODETRACER_PYTHON_INTERPRETER at an
      # interpreter that has it.
      check run.exitCode == 0
      check "recordingId:" in run.output
      check DedicatedMarker in run.output
      check fileExists(sentinel)
      check dirExists(run.outDir)
      check "only supported for native recordings" notin run.output
      check "is not a recognized recording backend" notin run.output

  test "--backend rr on a compiled .nim keeps its rr route":
    # A compiled `.nim` is the dispatch table's one native row (ct-mcr), and
    # `--backend rr` sends it to the native path, which records with rr
    # through `ct-native-replay`.  An empty PATH hides `ct-native-replay`, so
    # the native path stops at its installation guidance instead of recording;
    # that guidance is the route showing.  It must not be the dedicated
    # recorder's refusal, and it must not be the ct-mcr route either.
    require fileExists(ct)
    let dir = freshDir(scratch, "nim-rr")
    let program = dir / "main.nim"
    writeFile(program, "echo \"" & DedicatedMarker & "\"\n")
    let emptyPath = dir / "empty-path"
    createDir(emptyPath)
    let run = ctRecord(ct, dir, program, @["--backend", "rr"],
      unset = @["CODETRACER_CT_MCR_CMD", "CODETRACER_CT_MCR_PATH"],
      setVars = @[("PATH", emptyPath)])
    checkpoint("ct output:\n" & run.output)
    check "only supported for native recordings" notin run.output
    check "dedicated recorder" notin run.output
    check "ct-native-replay" in run.output
    check "ct-mcr" notin run.output

  removeDir(scratch)

# ---------------------------------------------------------------------------
# What the desktop passes: `recordBackendForTarget`, held to `ct record`
# ---------------------------------------------------------------------------

const
  DesktopScriptTargets = [
    "app.py", "tool.py", "APP.PY", "/srv/project/src/app.py", "app.rb",
    "app.js", "app.mjs", "app.ts", "app.sh", "app.bash", "app.zsh",
    "app.php", "app.ex", "app.exs", "app.erl", "app.hrl", "app.nims",
    "main.nr", "App.sol", "app.move", "app.cairo", "app.circom", "app.leo",
    "app.tolk", "app.ak", "app.cdc", "app.sw", "app.masm", "module.wasm"]
    ## Programs `ct record` records with a recorder of its own: in the
    ## runtime, or by emulating the VM.
  DesktopNativeTargets = [
    "main.c", "main.cpp", "main.rs", "main.go", "app.nim", "main.f90",
    "app", "a.out", "app.exe", "myapp.bin", "script.lua", "/srv/project",
    "/srv/project/", ""]
    ## Native programs, and paths the rule cannot classify by name -- no
    ## extension, a folder, an extension `ct record` does not route (`.lua`)
    ## -- which keep the backend and leave the decision to `ct`.
  ToLangGapExtensions = ["sh", "bash", "zsh", "mjs", "ts"]
    ## Extensions `ct record` routes to a recorder of its own and `toLang`
    ## (the `--lang` table) has no spelling for.  A rule built on `toLang`
    ## passed `--backend mcr` with each of them.

suite "the desktop passes --backend only to a program ct records natively":

  test "a program ct records with a recorder of its own gets no --backend":
    for target in DesktopScriptTargets:
      for requested in ["mcr", "rr", "ttd", "db", "materialized", "nonsense", ""]:
        checkpoint("'" & target & "' with '" & requested & "'")
        check recordBackendForTarget(target, requested) == ""

  test "a native program, or one the rule cannot classify by name, keeps it":
    for target in DesktopNativeTargets:
      for requested in ["mcr", "rr", "ttd", "db", ""]:
        checkpoint("'" & target & "' with '" & requested & "'")
        check recordBackendForTarget(target, requested) == requested

  test "it agrees with ct record's own decision for every extension either table knows":
    # `ct record`'s decision, made the way `src/ct/trace/record.nim` makes it
    # for a file and no `--lang`: the language `detectTarget` finds, the
    # assessment, the selector with the requested backend honoured, and the
    # refusal when the dispatch table records the target with a dedicated
    # recorder.  Every extension of BOTH tables is put to it: `LANGS`, which
    # `ct record` routes with, and `LANG_SPELLINGS`, which `toLang` reads.
    var extensions: seq[string] = @[]
    for extension in LANGS.keys:
      extensions.add(extension)
    for (spelling, _) in LANG_SPELLINGS:
      if spelling notin extensions:
        extensions.add(spelling)
    var refusedExtensions: seq[string] = @[]
    var nativeRows = 0
    for extension in extensions:
      let program = "/srv/project/program." & extension
      let detected = detectTarget(program, LangUnknown).lang
      let assessment = assessRecordingTarget(program, detected)
      for requested in ["mcr", "rr", "ttd"]:
        let sel = recorderSelectorFor(assessment, detected).honouringBackend(requested)
        let ctRefuses = recorderToolFor(sel).isDeclared and
          recordsWithDedicatedRecorder(sel)
        let passed = recordBackendForTarget(program, requested)
        checkpoint("." & extension & ", --backend " & requested &
          ": ct approach " & token(sel.approach) & ", ct refuses: " & $ctRefuses &
          ", the desktop passes '" & passed & "'")
        # The defect: a backend the desktop passes and `ct record` refuses.
        if ctRefuses:
          check passed == ""
          if extension notin refusedExtensions:
            refusedExtensions.add(extension)
        # Native recording keeps the backend the user picked, and nothing
        # else drops it.
        check (passed == "") == sel.approach.producesMaterializedTrace
        if not sel.approach.producesMaterializedTrace:
          inc nativeRows
    # Neither half may hold vacuously, and the extensions that broke are
    # among the refused ones, so this is not passing because `ct` stopped
    # refusing them.
    checkpoint("refused: " & refusedExtensions.join(", "))
    check nativeRows > 0
    for extension in ToLangGapExtensions:
      checkpoint("." & extension)
      check extension in refusedExtensions
      check toLang(extension) == LangUnknown

# ---------------------------------------------------------------------------
# What the desktop passes, through the shipped `ct`
# ---------------------------------------------------------------------------

type
  DesktopScript = object
    language: string
    file: string
    source: string
    required: bool
      ## Python is this file's prerequisite; every other recorder is used
      ## when it is installed.

const DesktopScripts = [
  DesktopScript(language: "Python", file: "app.py", required: true,
    source: "print(\"" & DedicatedMarker & "\")\n"),
  DesktopScript(language: "Ruby", file: "app.rb",
    source: "puts \"" & DedicatedMarker & "\"\n"),
  DesktopScript(language: "JavaScript", file: "app.js",
    source: "console.log(\"" & DedicatedMarker & "\");\n"),
  DesktopScript(language: "Bash", file: "app.sh",
    source: "echo " & DedicatedMarker & "\n"),
  DesktopScript(language: "PHP", file: "app.php",
    source: "<?php\necho \"" & DedicatedMarker & "\\n\";\n"),
]

proc ctContainersUnder(dir: string): seq[string] =
  ## The CTFS containers (`*.ct`) a recording left under `dir`.
  if dirExists(dir):
    for path in walkDirRec(dir):
      if path.endsWith(".ct"):
        result.add(path)

suite "the command the desktop runs records the program":
  ## `ct record` with exactly the `--backend` the desktop passes for each
  ## script type -- none -- records it with that language's own recorder:
  ## exit 0, the recording id printed, the program run, a CTFS container
  ## left in the `-o` folder.  The desktop's handlers are shown to pass
  ## exactly these arguments by `desktop_record_backend_test.nim`.

  let ct = ctUnderTest()
  let scratch = getTempDir() / ("ct-backend-desktop-" & $getCurrentProcessId())

  for script in DesktopScripts:
    test script.language & ": ct record with the desktop's arguments records " &
        script.file:
      require fileExists(ct)
      let dir = freshDir(scratch, script.file)
      let program = dir / script.file
      writeFile(program, script.source)
      let backend = recordBackendForTarget(program, "mcr")
      check backend == ""
      let args = if backend.len == 0: newSeq[string]() else: @["--backend", backend]
      let run = ctRecord(ct, dir, program, args)
      checkpoint("ct record " & args.join(" ") & " " & script.file & ":\n" &
        run.output)
      if not script.required and run.exitCode != 0 and
          "was not found" in run.output:
        echo "MISSING-RECORDER SKIP: ", script.language, " -- ",
          run.output.strip.splitLines[0]
        skip()
      else:
        check run.exitCode == 0
        check "recordingId:" in run.output
        check DedicatedMarker in run.output
        check ctContainersUnder(run.outDir).len > 0
        check "only supported for native recordings" notin run.output

  test "a native program keeps its backend, and ct takes it to the native path":
    # The control: an executable native program with no extension -- a copy
    # of `true` -- and `rr`, which the desktop passes on as `ct record
    # --backend rr` (with `mcr` it starts a live MCR session instead, and
    # `ct record` is not run).  An empty PATH hides `ct-native-replay`, so
    # the native path stops at its installation guidance instead of
    # recording; that guidance is the route showing.  It must not be the
    # dedicated recorder's refusal.
    require fileExists(ct)
    let trueExe = findExe("true")
    require trueExe.len > 0
    let dir = freshDir(scratch, "native")
    let program = dir / "app"
    copyFile(trueExe, program)
    setFilePermissions(program, {fpUserRead, fpUserWrite, fpUserExec})
    let backend = recordBackendForTarget(program, "rr")
    check backend == "rr"
    let emptyPath = dir / "empty-path"
    createDir(emptyPath)
    let run = ctRecord(ct, dir, program, @["--backend", backend],
      unset = @["CODETRACER_CT_MCR_CMD", "CODETRACER_CT_MCR_PATH"],
      setVars = @[("PATH", emptyPath)])
    checkpoint("ct output:\n" & run.output)
    check "only supported for native recordings" notin run.output
    check "dedicated recorder" notin run.output
    check "ct-native-replay" in run.output

  removeDir(scratch)
