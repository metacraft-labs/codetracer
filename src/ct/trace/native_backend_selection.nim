## native_backend_selection.nim
##
## Which native recording backend `ct record --backend <value>` selects, and
## what happens when the host cannot honour the value — milestone **NTR-2**,
## decision **Q6**, of
## `codetracer-specs/Planned-Features/Native-Target-Recognition.md`.
##
## ## The defect this module removes
##
## `nativeRecordingBackendForHost` used to be four lines that coerced anything
## it did not like to `mcr`:
##
## ```nim
## when defined(macosx):   "mcr"
## elif defined(windows):  if normalized == "ttd": "ttd" else: "mcr"
## elif defined(linux):    if normalized == "rr":  "rr"  else: "mcr"
## else:                   "mcr"
## ```
##
## So `--backend rr` on macOS, `--backend ttd` on Linux and `--backend typo`
## anywhere all produced an MCR recording with no diagnostic at all — a script
## asking for an rr recording got an MCR one and believed it had what it asked
## for.  That contradicts `codetracer-specs/CLI/ct-mcr/record.md`'s standing
## rule to *"refuse to start when the requested configuration cannot be
## honored, rather than silently downgrading"*.
##
## **This is a breaking change**, deliberately: an invocation that succeeded
## before now fails.  That is the point — it was succeeding at the wrong thing.
##
## One value is exempt, and it is exempt for a measured reason rather than a
## tidy one: `db`, the desktop's materialized-recorder sentinel, which the
## product itself puts on the `ct record` command line.  See
## `MaterializedBackendNames`.
##
## A target that a dedicated recorder records (Python, Ruby, JavaScript, …)
## never reaches the native rule.  `--backend` there takes `db` or
## `materialized` and nothing else; `dedicatedRecorderBackendRefusal` refuses
## the rest.
##
## ## Why the host is a parameter
##
## `when defined(macosx)` cannot be tested from Linux, so the old shape could
## only ever be exercised on one third of the matrix.  The rule is a pure
## function of `(requested, host)` here, so one table test covers every host
## from any host, and the compile-time host is applied exactly once, at the
## edge.

import std/[strutils]
import ../../common/target_axes
import ../../common/lang

const
  BackendMcr* = token(raMcr)   ## "mcr"
  BackendRr* = token(raRr)     ## "rr"
  BackendTtd* = token(raTtd)   ## "ttd"
    ## The three spellings are the `RecordingApproach` tokens, not a second
    ## vocabulary: since LRS-2B the rule below is expressed over the enum and
    ## these strings are its wire/CLI spellings.

  NativeReplayApproaches* = [raMcr, raRr, raTtd]
    ## The enum form of `NativeRecordingBackends`, in the same order.

  NativeRecordingBackends* = [BackendMcr, BackendRr, BackendTtd]
    ## Every value that names a native recording backend at all.  A value
    ## outside this set is a *misspelling*; a value inside it that this host
    ## cannot run is *unavailable here*.  The two get different first lines,
    ## because "did I typo it or is it simply not available?" is the question a
    ## user actually has.

  MaterializedBackendNames* = ["db", "materialized"]
    ## **Not** native backends, and not misspellings either: these are the
    ## desktop's spelling for "record with the dedicated, materialized-trace
    ## recorder".  `recordBackendWireName` emits `db` and
    ## `recordBackendChoiceFromWireName` reads back both
    ## (`src/frontend/viewmodel/viewmodels/welcome_screen_vm.nim`).  The
    ## welcome screen's view model sends `db` for **every** recording whose
    ## target it did not classify as native (`effectiveRecordBackend`), and
    ## the backend dropdown sends it when Materialized is picked.  The
    ## desktop's main process drops it for a target whose name says `ct`
    ## records it with a recorder of its own (`desktopRecordBackend`,
    ## `src/frontend/index/traces.nim`) and passes it on for every other
    ## target, a native program, a `.lua` script and a folder among them.
    ##
    ## That set is *not* the same set as the core's
    ## `usesMaterializedTraces`, and the difference is not hypothetical: the
    ## GUI classifies a file with an unrecognised extension (`myapp.bin`,
    ## `a.out`) as `recordTargetAuto` and a `.lua` script as
    ## `recordTargetMaterializedLive`, sending `--backend db` for both, while
    ## the core resolves them to `LangC` / `LangLua`, neither of which uses a
    ## materialized trace.  Those recordings therefore arrive on the **native**
    ## path carrying `db`.  Refusing them would break a GUI recording the user
    ## never typed a flag for, so the sentinel is accepted, the default applies,
    ## and a note says so — which is the same "the flag names nothing this
    ## recorder can act on" treatment it already gets on the materialized path,
    ## made visible instead of silent.

  HostMacos* = "macos"
  HostLinux* = "linux"
  HostWindows* = "windows"
  HostOther* = "other"

type
  NativeBackendSelection* = object
    ok*: bool
    backend*: string
      ## Meaningful only when `ok`.  The CLI spelling of `approach`.
    approach*: RecordingApproach
      ## Meaningful only when `ok`: the resolved native replay approach, one
      ## of `raMcr`, `raRr`, `raTtd`.  `raUnknown` on refusal.  This is what
      ## the assessment carries (`src/ct/trace/record_assessment.nim`);
      ## `backend` is kept for the callers that put it on a command line.
    errorLines*: seq[string]
      ## The refusal, already formatted.  Empty when `ok`.
    noteLines*: seq[string]
      ## A diagnostic that is **not** a refusal: the value was understood and
      ## deliberately not acted on.  Empty unless the materialized sentinel was
      ## passed on the native path.

proc hostRecordingPlatform*(): string =
  ## The host this build runs on, in the spelling the diagnostic prints.
  when defined(macosx): HostMacos
  elif defined(windows): HostWindows
  elif defined(linux): HostLinux
  else: HostOther

proc approachesValidOn*(host: string): seq[RecordingApproach] =
  ## MCR is the default native recorder on every host.  Linux can additionally
  ## select rr and Windows TTD; macOS has only MCR.  Order matters: it is the
  ## order the diagnostic lists them in, so it must be stable.  This is the
  ## rule; `backendsValidOn` is its spelling.
  case host
  of HostLinux: @[raMcr, raRr]
  of HostWindows: @[raMcr, raTtd]
  of HostMacos: @[raMcr]
  else: @[raMcr]

proc backendsValidOn*(host: string): seq[string] =
  ## `approachesValidOn`, spelled for the command line and the diagnostic.
  result = @[]
  for approach in approachesValidOn(host):
    result.add(token(approach))

proc hostProviding*(approach: RecordingApproach): string =
  ## Where an approach that is not available here *is* available.  `raMcr`
  ## returns `""` because it is available everywhere and therefore never
  ## appears in the "available elsewhere" parenthetical.
  case approach
  of raRr: HostLinux
  of raTtd: HostWindows
  of raMcr, raUnknown, raInstrumentedRuntime, raVmEmulation: ""

proc hostProviding*(backend: string): string =
  ## The string form of `hostProviding`, for callers holding the CLI spelling.
  var approach: RecordingApproach
  if parseRecordingApproach(backend, approach): hostProviding(approach)
  else: ""

proc defaultNativeRecordingApproach*(): RecordingApproach =
  ## The default when `--backend` is not given.  Stated once, here, so the
  ## `--backend mcr` *pin* can be asserted independently of it: a mutation that
  ## flips this default must leave the pin's assertion green.
  raMcr

proc defaultNativeRecordingBackend*(): string =
  ## `defaultNativeRecordingApproach`, spelled for the command line.
  token(defaultNativeRecordingApproach())

const McrUnsuitableLangs* = {LangLean}
  ## Languages whose programs MCR does not record in a usable time
  ## (`codetracer-specs/Recording-Backends/Multi-Core-Recorder/
  ## Multi-Core-Recorder.md` §1, "Programs MCR is not for"; see
  ## `mcrUnsuitableLines`). For them rr is the default where the host has it.

proc defaultNativeRecordingApproachFor*(lang: Lang; host: string): RecordingApproach =
  ## The default when `--backend` is not given, for a program in `lang` on
  ## `host`: rr for a language MCR is not for, where the host has rr; the
  ## general default (`defaultNativeRecordingApproach`) otherwise.
  if lang in McrUnsuitableLangs and raRr in approachesValidOn(host): raRr
  else: defaultNativeRecordingApproach()

proc mcrUnsuitableLines(lang: Lang; chosen: RecordingApproach; host: string;
                        requested: bool): seq[string] =
  ## Why `lang` is not recorded with MCR, as the note (rr was chosen for it)
  ## or the warning (MCR was asked for, or is all the host has) `ct record`
  ## prints. Empty for every other language.
  if lang notin McrUnsuitableLangs:
    return @[]
  let name = toName(lang)
  let why = "MCR records every reference-count access the " & name &
    " runtime makes (versioned reads); a " & name &
    " program that runs for more than a fraction of a second records for a" &
    " very long time and leaves a very large trace."
  if chosen == raRr:
    @["note: recording this " & name & " program with rr.",
      "      " & why,
      "      pass --backend mcr to record it with MCR anyway."]
  elif requested:
    @["warning: --backend mcr for a " & name & " program.",
      "         " & why,
      "         --backend rr records it in about the program's own run time."]
  else:
    @["warning: recording this " & name & " program with MCR, the only native recorder on " & host & ".",
      "         " & why,
      "         rr records it in about the program's own run time; rr is available on " & HostLinux & "."]

proc normalizedBackendName(requested: string): string =
  ## A `--backend` value as every rule here compares it: surrounding
  ## whitespace and letter case are not significant, so ` RR ` is `rr`.
  requested.strip.toLowerAscii

proc unrecognizedBackendLine(normalized: string): string =
  ## The first line of the refusal of a value that names no recording backend
  ## at all.  The native path and a dedicated recorder's path print the same
  ## line, so a misspelling reads the same wherever it is caught and is never
  ## reported as a backend that is merely unavailable.
  "error: --backend " & normalized & " is not a recognized recording backend."

proc availableElsewhere(host: string): string =
  ## "rr is available on linux; ttd is available on windows" — every backend
  ## this host cannot honour, and where it can be.
  let valid = approachesValidOn(host)
  var parts: seq[string] = @[]
  for approach in NativeReplayApproaches:
    if approach in valid:
      continue
    let provider = hostProviding(approach)
    if provider.len > 0:
      parts.add(token(approach) & " is available on " & provider)
  parts.join("; ")

proc resolveNativeRecordingBackend*(requested: string, host: string;
                                    lang: Lang = LangUnknown):
    NativeBackendSelection =
  ## Q6, implemented.  An empty `requested` takes the default for `lang` on
  ## `host` (`defaultNativeRecordingApproachFor`); a value the host can honour
  ## is used as given — including `mcr`, which is therefore a **pin** rather
  ## than a coincidence of the default; anything else is refused. A language
  ## MCR is not for (`McrUnsuitableLangs`) gets a note or a warning saying why.
  let normalized = normalizedBackendName(requested)
  if normalized.len == 0:
    let approach = defaultNativeRecordingApproachFor(lang, host)
    return NativeBackendSelection(
      ok: true, backend: token(approach), approach: approach,
      noteLines: mcrUnsuitableLines(lang, approach, host, requested = false))

  if normalized in MaterializedBackendNames:
    # See `MaterializedBackendNames`.  This arm exists because the product
    # itself puts this value on the command line, so refusing it would fail a
    # recording the user never passed a flag for.  It is a note rather than
    # silence: Q6's rule is that a value is never *silently* not honoured.
    let approach = defaultNativeRecordingApproachFor(lang, host)
    return NativeBackendSelection(
      ok: true,
      backend: token(approach),
      approach: approach,
      noteLines: @[
        "note: --backend " & normalized &
          " names the materialized-trace recorder, and this target is native.",
        "      recording with " & token(approach) &
          " instead; pass --lang to record it as a materialized-trace language."] &
        mcrUnsuitableLines(lang, approach, host, requested = false))

  # Parsed onto the axis, then checked against the host's row.  A value that
  # parses as an approach but is not a NATIVE REPLAY one (`instrumented`,
  # `vm`) is not a native backend spelling and is refused as unrecognised,
  # exactly as before: `--backend` selects among rr/MCR/TTD and nothing else.
  var approach: RecordingApproach
  let isNative = parseRecordingApproach(normalized, approach) and
                 approach in NativeReplayApproaches
  let valid = backendsValidOn(host)
  if isNative and normalized in valid:
    return NativeBackendSelection(ok: true, backend: normalized, approach: approach,
      noteLines: mcrUnsuitableLines(lang, approach, host, requested = true))

  let known = isNative
  var lines: seq[string] = @[]
  if known:
    lines.add("error: --backend " & normalized &
      " cannot be honoured on this host.")
  else:
    lines.add(unrecognizedBackendLine(normalized))
  lines.add("       requested: " & normalized)
  lines.add("       host:      " & host)
  lines.add("       valid on " & host & ": " & valid.join(", "))
  let elsewhere = availableElsewhere(host)
  if elsewhere.len > 0:
    # Without this a user on macOS reading "valid on macos: mcr" cannot tell
    # whether `rr` was misspelled or merely unavailable here.
    lines.add("       (" & elsewhere & ")")
  NativeBackendSelection(ok: false, errorLines: lines)

proc dedicatedRecorderBackendRefusal*(requested, language,
                                      recorder: string): seq[string] =
  ## `--backend` for a target that a DEDICATED recorder records: the
  ## language's own recorder, which runs inside its runtime or emulates its VM
  ## (Python, Ruby, JavaScript, PHP, Elixir, the shell recorders, the
  ## smart-contract recorders; `recordsWithDedicatedRecorder` in
  ## `recorder_dispatch.nim` decides which targets those are).
  ##
  ## Such a target takes `db` or `materialized`, which both name that
  ## recorder, or no `--backend` at all; the result is then empty.  Anything
  ## else is refused with the lines returned here, before anything is
  ## recorded:
  ##
  ## * a native value (`rr`, `mcr`, `ttd`) names a recorder this target does
  ##   not have.  It is refused by name, the way `--use-interpose` is refused
  ##   for the same targets.
  ## * any other value is a misspelling, and its first line is the one the
  ##   native path prints for a misspelling (`unrecognizedBackendLine`).
  ##
  ## `language` and `recorder` are what the refusal names: the target's
  ## language and the recorder that records it.  Until this existed the value
  ## was not read at all on this path, so `ct record --backend rr example.py`
  ## recorded with the Python recorder and said nothing.
  let normalized = normalizedBackendName(requested)
  if normalized.len == 0 or normalized in MaterializedBackendNames:
    return @[]
  var approach: RecordingApproach
  let isNative = parseRecordingApproach(normalized, approach) and
                 approach in NativeReplayApproaches
  if isNative:
    result.add("error: --backend " & normalized &
      " is only supported for native recordings;")
  else:
    result.add(unrecognizedBackendLine(normalized))
  result.add("       the detected language (" & language &
    ") is recorded by a dedicated recorder (" & recorder & ").")
  result.add("       valid for " & language & ": " &
    MaterializedBackendNames.join(", ") & ", or no --backend")
