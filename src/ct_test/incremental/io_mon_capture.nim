## io-mon live read-file capture for MATERIALIZED-trace recorders — the M6b
## deliverable of the Incremental-Test-Runner campaign.
##
## # Why a second read-file source
##
## M6a derives a test's READ-FILE dependency set from the RECORDING itself: the
## native / Multi-Core-Recorder (MCR) and rr backends capture every mapped/opened
## file (with its record-time stat) in the standard trace format, and
## `native_readfiles.nim` extracts it from the `native_readfiles.json` projection.
##
## MATERIALIZED-trace recorders (Python, Ruby, JavaScript — the engine's
## `tbSourceInterpreted` backend) carry NO such syscall/accessed-file record in
## the trace. The trace records the executed source, not the files the process
## read off disk. So for those recorders the runner must CAPTURE the read files a
## different way: by running the recorded process under the shared `io-mon`
## filesystem monitor (M5/M6b), whose syscall-interpose shim observes every
## `open`/`read`/`stat` the process performs and writes them to a binary iomon
## depfile.
##
## # One fold, two sources (the invariant this module preserves)
##
## The captured read-file set must fold into the EXACT SAME machinery M6a wired:
## the M4a `CtfsStore` file index, the M4b `foldFileInvalidation`, and the per-test
## root hash (`root_hash.rootHashOfDepsAndReadFiles`). Rather than add a parallel
## fold, this module CONVERTS the io-mon capture into the SAME
## `native_readfiles.json` projection M6a's extractor (`readFileDepsNativeOrEmpty`)
## already consumes, and writes it into the materialized trace dir. From that point
## the read-file set flows through one code path regardless of which source
## produced it — a changed captured read file re-runs its reader test through the
## identical M4b invalidation + root-hash fold, with the M6a fail-safe intact.
##
## # The read/write classification (DRY with the shim's own model)
##
## io-mon's depfile records each filesystem observation with an
## `observationKind`. The interpose shim tags a file opened/`read` as
## `moFileOpen`/`moFileRead` and a file written/created/truncated/appended as
## `moFileWrite` (see io_mon/shim/{macos_interpose,linux_preload,windows_interpose}).
## A READ-FILE DEPENDENCY is a path whose PRIOR content could have influenced
## the process: a path read before it was written remains an input dependency,
## even if the process later rewrites it. A path first written and only then read
## is output churn, not a dependency on prior content. Pure writes are likewise
## excluded. This mirrors the standard build-system depfile model while
## preserving the read-before-write hazard.
##
## # Launched binaries are part of the dependency set (spec §16.7.8)
##
## Per `Nim-Parallel-Test-Framework.md` §16.7.8, a test's invalidation set is
##   code deps ∪ read-file deps ∪ LAUNCHED-BINARY deps,
## transitive over the whole process tree. A launched binary (e.g. the compiler a
## test shells out to) loads via mmap/dyld, so it NEVER shows up as an
## `open`/`read` — io-mon records it as a process spawn/exec record
## (`mrProcessSpawn`/`mrProcessExec`, observation `moExecute`, binary path in
## `record.path`). `launchedBinaryPathsFromDepFile` extracts the successful,
## de-duplicated, path-sorted launched-binary set, and `readFilesFromDepFile`
## folds it into the SAME `ReadFile` dependency set as the read files (path +
## content signature). A changed launched binary thus invalidates every test that
## launched it, through the identical M4b store + root-hash fold. A
## SIP-rewritten exec path (a transient `CT_SANDBOX_TOOLS_DIR` copy the §16.7.8
## SIP redirection produced) is mapped BACK to the original system path
## (`unrewriteSipPath`), so the dependency is keyed on the real binary identity.
##
## # Live capture is GATED (the platform shim), never faked
##
## Driving the live interpose end-to-end (the shim actually injecting into a real
## recorded process via DYLD_INSERT_LIBRARIES / LD_PRELOAD) needs the platform
## shim shared library (`librepro_monitor_shim.{dylib,so,dll}`) built and, on
## macOS, the process must not be SIP-protected / hardened in a way that strips
## the injection. When the shim is unavailable, `captureReadFilesLive` returns an
## HONEST `Err` (the caller re-runs the test — fail-safe — and the live e2e is
## gated), NEVER a fabricated capture. The depfile→read-file-set conversion
## (`readFilesFromDepFile`, `writeReadFilesProjection`) is platform-independent and
## is exercised over a controlled depfile even where live injection cannot run.
##
## # Fail-safe invariant (NON-NEGOTIABLE — never a false skip)
##
## Every failure mode — shim missing, snoop run failed, depfile unreadable/corrupt,
## a captured path that cannot be stat'd now — yields an `Err`. The caller
## (`buildArtifactMaterialized`) turns that into a re-run, never a silent skip.

import std/[algorithm, os, osproc, sets, strtabs, tables, times]
import results

import io_mon/depfile  # the format-only surface (readMonitorDepFile /
                       # MonitorDepFile / MonitorRecord / depFileFromRecords /
                       # findShimLibrary) — NOT the `io_mon` umbrella, which
                       # pulls in `fs_snoop` and its by-value `=destroy` that the
                       # refc `ct` build rejects. This module only reads/writes
                       # the depfile and locates the shim; capture itself runs in
                       # a subprocess `io-mon run` (see incremental_cli.nim).
import native_readfiles  # ReadFile, signatureOf, NativeReadFilesFile, the shared fold input
import stackable_hooks/propagation as ct_propagation
  # sandboxToolsDir / unrewriteSipPath: map a SIP-rewritten exec path (a transient
  # CT_SANDBOX_TOOLS_DIR copy) BACK to the original system binary identity, so a
  # launched-binary dependency is recorded against the REAL binary, not the copy.

export results
export native_readfiles.ReadFile
# Re-export the shim locator so the CLI can pin REPRO_MONITOR_SHIM_LIB for the
# out-of-process snoop child it spawns in the recorder dev shell (M8).
export depfile.findShimLibrary
# Re-export the depfile reader + type so the CLI can perform the §16.7.8
# process-tree confirmation check (`unconfirmedSpawnedSubtrees`) on the captured
# depfile without importing io-mon directly — this module is the single seam
# between ct_test and io-mon's capture format.
export depfile.MonitorDepFile
export depfile.readMonitorDepFile

type
  CapturedReadSet* = object
    ## The read-file dependency set captured for a materialized-recorder run,
    ## ready to fold into the SAME file index + root hash M6a feeds.
    reads*: seq[ReadFile]

const
  IoMonShimEnvVar* = "REPRO_MONITOR_SHIM_LIB"
    ## The env var io-mon's `findShimLibrary` honours first when locating the
    ## interpose shim shared library. Re-exported so the runner / tests can pin a
    ## freshly-built shim without an install step.

  IoMonSnoopEnvVar* = "IO_MON"
    ## Env override for the standalone `io-mon` CLI binary path. Honoured
    ## first by `findSnoopCli`; falls back to the binary name on PATH
    ## (`io-mon`, the M8 nimble `buildSnoop` output). Set by the codetracer
    ## dev shell / `ct_test` build env when the io-mon sibling is present, and by
    ## the M8 tests to pin a freshly-built binary without an install step.

  IoMonSnoopBinaryName* = "io-mon"
    ## The PATH-discoverable name of the standalone snoop CLI (io-mon's
    ## `nimble buildSnoop` output). The runner resolves the live-capture entry
    ## point by this name when `$IO_MON` is unset.

proc findSnoopCli*(): string =
  ## Locate the standalone `io-mon` CLI binary (the M8 out-of-process snoop
  ## entry point), so the runner can drive a LIVE capture in a clean subprocess
  ## rather than in-process. Lookup order:
  ##   1. `$IO_MON` (operator / dev-shell / test pin) — used as-is if it
  ##      names an existing file.
  ##   2. `io-mon` beside the running executable, for an install that puts
  ##      the CLI next to `ct-test` with the shim in the `lib/` io-mon's own
  ##      discovery reads (`<bin>/../lib`). The Nix package does not: it keeps
  ##      the pair private under `libexec/codetracer/{bin,lib}` and its
  ##      `ct-test` wrapper pins `$IO_MON` (step 1) and
  ##      `$REPRO_MONITOR_SHIM_LIB` to them, so the CLI and the shim found are
  ##      still the pair that shipped together.
  ##   3. `io-mon` on `$PATH` (the dev shell prepends io-mon's build/bin
  ##      when the sibling is present).
  ## Returns the absolute path of the first existing candidate, or "" when no
  ## snoop CLI is locatable (⇒ the live arm gates / fails safe — never faked).
  let pinned = getEnv(IoMonSnoopEnvVar)
  if pinned.len > 0 and fileExists(pinned):
    return absolutePath(pinned)
  let beside = getAppDir() / addFileExt(IoMonSnoopBinaryName, ExeExt)
  if fileExists(beside):
    return beside
  let onPath = findExe(IoMonSnoopBinaryName)
  if onPath.len > 0:
    return onPath
  ""

proc isReadObservation(kind: MonitorObservationKind): bool =
  ## True for the observation kinds that denote a file the process READ (an
  ## input). `moFileOpen` is a read-flagged open (the shim emits `moFileWrite`
  ## for write/create/truncate/append opens — see `observationForOpen` in the
  ## shim), and `moFileRead` is an explicit read.
  kind == moFileOpen or kind == moFileRead

proc isWriteObservation(kind: MonitorObservationKind): bool =
  ## True for the observation kinds that denote a file the process WROTE (an
  ## output). A path that was written is excluded from the read-dependency set.
  kind == moFileWrite

proc readPathsFromDepFile*(dep: MonitorDepFile): seq[string] =
  ## Derive the READ-FILE path set from a captured io-mon depfile. A path is an
  ## input iff it has a successful read observation before any successful write
  ## observation for the same path. Read-before-write stays an input dependency
  ## because the old file content may have affected the process; write-before-read
  ## output churn and pure writes are excluded. Results are de-duplicated and
  ## path-sorted. Empty paths are dropped (a record with no resolved path, e.g. a
  ## read on an anonymous fd, is not a file dependency).
  var writtenBeforeRead = initHashSet[string]()
  var reads = initOrderedTable[string, bool]()
  for rec in dep.records:
    if rec.path.len == 0:
      continue
    if isReadObservation(rec.observationKind):
      if rec.result < 0:
        continue  # a failed open/read names no real input file
      if rec.path notin writtenBeforeRead:
        reads[rec.path] = true
    elif isWriteObservation(rec.observationKind) and rec.result >= 0:
      if rec.path notin reads:
        writtenBeforeRead.incl rec.path
  result = @[]
  for path in reads.keys:
    result.add path
  result.sort(cmp)

proc requireCompleteDepFile(dep: MonitorDepFile): Result[void, string] =
  ## io-mon's explicit completeness signal is authoritative. An incomplete
  ## depfile may have missed dependencies, so any consumer conversion must fail
  ## safe instead of publishing a partial read set that could later false-skip.
  if dep.completeness != mcComplete:
    return err("io-mon depfile is incomplete (completeness=" &
      $dep.completeness & ")")
  ok()

proc isLaunchObservation(kind: MonitorObservationKind): bool =
  ## True for the observation kind that denotes a LAUNCHED binary — a
  ## process spawn/exec. The shim tags both `mrProcessSpawn` (posix_spawn /
  ## fork) and `mrProcessExec` (execve) with `moExecute`, carrying the launched
  ## binary path in `record.path`.
  kind == moExecute

proc launchedBinaryPathsFromDepFile*(dep: MonitorDepFile): seq[string] =
  ## Derive the LAUNCHED-BINARY path set from a captured io-mon depfile: every
  ## successful spawn/exec (`moExecute`) record's binary path, de-duplicated and
  ## path-sorted. Per spec §16.7.8 a test's invalidation set is
  ##   code deps ∪ read-file deps ∪ LAUNCHED-BINARY deps,
  ## transitive over the whole process tree — a launched binary loads via
  ## mmap/dyld, so it NEVER appears as an `open`/`read` and must be folded from
  ## the spawn/exec records explicitly.
  ##
  ## Filtering:
  ##   * `moExecute` records only (spawn / exec).
  ##   * a non-empty path (a spawn with no resolved binary path is not a usable
  ##     dependency — e.g. a bare `fork` with no exec carries no binary).
  ##   * `result >= 0`: a failed spawn names no launched binary. (The shim only
  ##     records a `posix_spawn` when it succeeded, and a `fork` parent record
  ##     carries the child pid (>0); `execve` records carry the default 0. A
  ##     negative result would denote a failed launch and is excluded.)
  ##
  ## SANDBOX → ORIGINAL mapping (spec §16.7.8 SIP redirection): a SIP-protected
  ## sub-target is redirected at spawn time to its injectable
  ## `CT_SANDBOX_TOOLS_DIR` copy, so the recorded exec path may be the transient
  ## sandbox copy. We map it BACK to the original system path so the dependency
  ## is recorded against the REAL binary identity (a change to the real
  ## `/bin/sh` must invalidate, not a change to a throwaway copy).
  let sandboxDir = ct_propagation.sandboxToolsDir()
  var launched = initOrderedTable[string, bool]()
  for rec in dep.records:
    if rec.path.len == 0:
      continue
    if not isLaunchObservation(rec.observationKind):
      continue
    if rec.result < 0:
      continue  # a failed spawn/exec names no launched binary
    # Map a sandbox-rewritten path back to the original system binary identity.
    let original = ct_propagation.unrewriteSipPath(rec.path, sandboxDir)
    launched[original] = true
  result = @[]
  for path in launched.keys:
    result.add path
  result.sort(cmp)

proc unconfirmedSpawnedSubtrees*(dep: MonitorDepFile): seq[uint64] =
  ## Return the child pids of every spawn/exec the monitor OBSERVED but whose
  ## child process never confirmed it was itself monitored. This is the
  ## fail-safe guard for the §16.7.8 process-tree completeness invariant: a
  ## test's invalidation set is transitive over the WHOLE tree, so if a
  ## spawned child ran UNMONITORED, any file IT (or its own descendants) read
  ## is silently MISSING from the captured read-file set — and folding only the
  ## launched BINARY identity is not enough (the child could read a config file
  ## that changes without the binary changing). Such a capture must be treated
  ## as INCOMPLETE ⇒ re-run, never a false skip.
  ##
  ## How confirmation works: every INJECTED process emits an `mrProcessStart`
  ## ("shim-loaded") record carrying its OWN pid in `osPid` (see the shim's
  ## `recordProcessStart`). A spawn record carries the spawned child's pid in
  ## `childOsPid`. So a spawned child is "confirmed monitored" iff some
  ## `mrProcessStart` record has `osPid == childOsPid`. A spawn whose child pid
  ## never appears as a process-start osPid is an UNCONFIRMED subtree.
  ##
  ## Scope of detection: this only flags spawns the monitor actually SAW (so a
  ## fully-blind subtree the monitor never observed at all is out of reach here
  ## — that case is caught upstream by the empty-capture gate, since a genuinely
  ## monitored parent always reads at least its own inputs). What it adds is the
  ## crucial middle case: the parent WAS monitored and reported a spawn, but the
  ## CHILD was not injected (e.g. a SIP exec with no resolvable non-SIP drop-in,
  ## or any platform path where injection across the spawn failed). Without this
  ## guard such a capture looks "complete" (the parent's reads are non-empty) yet
  ## is missing the child subtree's reads — the precise false-skip hazard.
  ##
  ## A `childOsPid` of 0 is ignored: an `execve` record (process REPLACEMENT,
  ## not a new child) carries no child pid — the exec'd image runs under the
  ## SAME pid, and its own reads are attributed to that already-confirmed pid, so
  ## there is no separate subtree to confirm.
  var startedPids = initHashSet[uint64]()
  for rec in dep.records:
    if rec.kind == mrProcessStart and rec.osPid != 0:
      startedPids.incl rec.osPid
  var unconfirmed = initOrderedTable[uint64, bool]()
  for rec in dep.records:
    if rec.kind != mrProcessSpawn:
      continue
    if rec.result < 0:
      continue  # a failed spawn launched no child subtree to monitor
    if rec.childOsPid == 0:
      continue  # no distinct child pid (e.g. an in-place exec record)
    if rec.childOsPid notin startedPids:
      unconfirmed[rec.childOsPid] = true
  result = @[]
  for pid in unconfirmed.keys:
    result.add pid

proc captureSubtreeConfirmed*(dep: MonitorDepFile): bool =
  ## True iff every spawned child subtree the monitor observed was confirmably
  ## monitored (no `unconfirmedSpawnedSubtrees`). When false, the capture is
  ## INCOMPLETE over the process tree and the caller MUST fail safe (re-run),
  ## even if the captured read set is non-empty — an observed-but-unmonitored
  ## spawn is exactly the case where a non-empty parent capture would otherwise
  ## mask a missing child read (a false skip).
  unconfirmedSpawnedSubtrees(dep).len == 0

proc readFilesFromDepFile*(dep: MonitorDepFile): Result[seq[ReadFile], string] =
  ## Convert a captured io-mon depfile into the dependency SET in the SAME
  ## `ReadFile` shape M6a produces (path + mtime + content signature), so both
  ## sources feed one fold. This folds BOTH:
  ##   * read-file deps (read-not-written paths — `readPathsFromDepFile`), and
  ##   * LAUNCHED-BINARY deps (spawn/exec binaries — `launchedBinaryPathsFromDepFile`),
  ## per spec §16.7.8 (a test's invalidation set includes the binaries it
  ## launched, transitive over the process tree). A launched binary loads via
  ## mmap/dyld so it never appears as a read; folding it here means a changed
  ## launched binary (e.g. the compiler) invalidates every test that launched it,
  ## through the IDENTICAL M4b store + root-hash fold.
  ##
  ## io-mon captures at RUN TIME, so the "record-time" stat is the file's CURRENT
  ## on-disk stat at capture — exactly the baseline the M4b invalidation will
  ## later compare a subsequent on-disk stat against. A path (read file OR
  ## launched binary) that cannot be stat'd at capture (it vanished between
  ## observation and capture finalize) is an `Err` (⇒ re-run, fail-safe — never
  ## silently dropped). A launched binary that is ALSO a read path is folded
  ## once (the de-dup below keys on path).
  ? requireCompleteDepFile(dep)
  var acc: seq[ReadFile] = @[]
  var seenPaths = initHashSet[string]()

  proc addPathDep(path: string): Result[void, string] =
    ## Stat `path` at capture time and fold it as a `ReadFile` (path + mtime +
    ## content signature). Shared by the read-file and launched-binary folds so
    ## both carry the IDENTICAL content-signature shape (DRY). A path that cannot
    ## be stat'd ⇒ `Err` (fail-safe re-run). De-duplicated by path.
    if path in seenPaths:
      return ok()
    var size: int64 = 0
    var mtime: int64 = 0
    try:
      if fileExists(path):
        size = int64(getFileSize(path))
        mtime = getLastModificationTime(path).toUnix()
      else:
        # A captured dependency path that no longer exists at capture finalize:
        # we cannot establish a baseline, so be conservative (fail-safe).
        return err("captured dependency no longer present: " & path)
    except CatchableError as e:
      return err("failed to stat captured dependency " & path & ": " & e.msg)
    seenPaths.incl path
    acc.add ReadFile(path: path, mtime: mtime, hash: signatureOf(size, mtime))
    ok()

  for path in readPathsFromDepFile(dep):
    ? addPathDep(path)
  for path in launchedBinaryPathsFromDepFile(dep):
    ? addPathDep(path)
  acc.sort(proc (a, b: ReadFile): int = cmp(a.path, b.path))
  ok(acc)

proc writeReadFilesProjection*(traceDir: string;
                               reads: seq[ReadFile]): Result[void, string] =
  ## Persist a captured read-file set into the materialized trace dir as the SAME
  ## `native_readfiles.json` projection M6a's `readFileDepsNativeOrEmpty`
  ## consumes, so the io-mon-captured set folds through the IDENTICAL file index +
  ## root-hash path — only the SOURCE differs.
  ##
  ## Each read is emitted as a file-backed entry carrying an explicit
  ## `contentHash` (the capture-time signature) so the projection round-trips back
  ## to the same `ReadFile` set without re-deriving it. The JSON is written with
  ## explicit escaping (no `std/json` dependency cycle needed for this tiny
  ## shape).
  if not dirExists(traceDir):
    return err("trace dir not found: " & traceDir)
  proc esc(s: string): string =
    result = ""
    for c in s:
      case c
      of '"': result.add "\\\""
      of '\\': result.add "\\\\"
      of '\n': result.add "\\n"
      of '\r': result.add "\\r"
      of '\t': result.add "\\t"
      else: result.add c
  var body = "{\n  \"reads\": [\n"
  for i, rf in reads:
    body.add "    { \"path\": \"" & esc(rf.path) & "\", \"source\": \"file\", " &
      "\"statMTime\": " & $rf.mtime & ", \"contentHash\": \"" & esc(rf.hash) & "\" }"
    if i < reads.high:
      body.add ","
    body.add "\n"
  body.add "  ]\n}\n"
  try:
    writeFile(traceDir / NativeReadFilesFile, body)
  except CatchableError as e:
    return err("failed to write read-file projection: " & e.msg)
  ok()

proc depFileToProjection*(depfilePath, traceDir: string):
    Result[seq[ReadFile], string] =
  ## Read an io-mon depfile that was already produced OUT OF PROCESS (e.g. by the
  ## standalone `io-mon` CLI run inside a recorder's dev shell), convert it
  ## into the read-file dependency SET, and write it into `traceDir` as the SAME
  ## `native_readfiles.json` projection M6a folds. This is the seam the CLI's
  ## `captureMaterializedReadFiles` uses: the snoop runs in the recorder shell and
  ## writes the depfile; the runner converts + persists it here, in-process.
  ##
  ## Fail-safe: an unreadable/corrupt depfile, a vanished captured read file, or a
  ## projection write failure is an `Err` (⇒ the caller re-runs, never a false
  ## skip). An EMPTY captured set (the macOS chained-fixups interpose gap) is a
  ## valid `ok(@[])` — it writes an empty projection and contributes no read-file
  ## dependency; the CLI's `deterministic=false` capture-gate still re-runs such a
  ## test, so an empty capture is never mistaken for "no dependencies".
  var dep: MonitorDepFile
  try:
    dep = readMonitorDepFile(depfilePath)
  except CatchableError as e:
    return err("io-mon depfile unreadable: " & e.msg)
  let reads = ? readFilesFromDepFile(dep)
  ? writeReadFilesProjection(traceDir, reads)
  ok(reads)

proc ioMonShimAvailable*(): bool =
  ## True iff the io-mon interpose shim shared library is locatable (so the LIVE
  ## capture path can run). Gates the live-injection e2e: when false, the live
  ## capture is not runnable here and the caller falls back to the fail-safe
  ## re-run rather than faking a capture.
  findShimLibrary().len > 0

proc ioMonLiveCaptureAvailable*(): bool =
  ## True iff BOTH halves of the M8 live-capture wiring are present: the
  ## interpose shim shared library (`ioMonShimAvailable`) AND the standalone
  ## `io-mon` CLI binary on PATH / `$IO_MON` (`findSnoopCli`). The
  ## out-of-process snoop binary is what lets the runner drive a live capture in
  ## a clean subprocess (the shim injected around the recorder's program, not
  ## around the runner). When either is absent the live arm gates and the caller
  ## fails safe to a re-run — NEVER a fabricated capture.
  ##
  ## NOTE (honest platform reality): availability here means the wiring is
  ## complete, NOT that the platform will actually capture. On macOS 26 / arm64e
  ## the `__DATA,__interpose` mechanism does not intercept libc calls from
  ## modern chained-fixups binaries, so a wired capture can still yield an EMPTY
  ## read set even for a freshly-built user binary. An empty captured set is
  ## still folded honestly (it just contributes no read-file dependency); the
  ## artifact's `deterministic=false` capture-gate fail-safe (in the CLI) ensures
  ## a materialized test whose reads could not be captured still re-runs.
  ioMonShimAvailable() and findSnoopCli().len > 0

proc captureViaSnoopBinary(snoopCli: string; command: seq[string];
                           depfilePath: string): Result[void, string] =
  ## Drive a live capture by invoking the standalone `io-mon` CLI OUT OF
  ## PROCESS (`snoopCli run --depfile <depfilePath> -- <command...>`). The snoop
  ## binary injects the shim around `command` in a clean subprocess and writes
  ## the iomon depfile. The shim shared library is located by the snoop binary via
  ## `$REPRO_MONITOR_SHIM_LIB` / the canonical layout; we forward an explicit pin
  ## when one is locatable so a non-installed dev-shell shim still resolves.
  ##
  ## A launch failure or a non-zero snoop exit is an `Err` (⇒ fail-safe re-run).
  var argv = @[snoopCli, "run", "--depfile", depfilePath, "--"]
  argv.add command
  # Pin the shim for the child so it resolves without inheriting an install.
  let shimLib = findShimLibrary()
  var childEnv = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    childEnv[k] = v
  if shimLib.len > 0:
    childEnv[IoMonShimEnvVar] = shimLib
  var exitCode: int
  try:
    let p = startProcess(argv[0], args = argv[1 .. ^1], env = childEnv,
      options = {poParentStreams})
    exitCode = waitForExit(p)
    close(p)
  except CatchableError as e:
    return err("io-mon snoop binary launch failed: " & e.msg)
  if exitCode != 0:
    return err("io-mon snoop binary exited non-zero (" & $exitCode & ")")
  ok()

proc captureReadFilesLive*(command: seq[string];
                           depfilePath: string): Result[seq[ReadFile], string] =
  ## Run `command` (the recorded materialized-recorder process) under io-mon's
  ## LIVE interpose monitor, producing a depfile at `depfilePath`, then derive the
  ## read-file dependency set from it.
  ##
  ## M8 wiring: the capture runs OUT OF PROCESS through the standalone `io-mon`
  ## CLI (`findSnoopCli`) — the shim injected around `command` in a clean
  ## subprocess, the correct topology since the shim must wrap the recorder's
  ## program, not the runner. CodeTracer is a consumer of io-mon's depfile
  ## FORMAT (import io_mon/depfile), not of its in-process capture machinery, so
  ## when no standalone `io-mon` binary is locatable this gates with an honest
  ## Err rather than driving fs_snoop in-process; the earlier in-process fallback
  ## is what pulled `MonitorHandle`'s by-value `=destroy` into the refc `ct`
  ## build.
  ##
  ## GATED + FAIL-SAFE: requires at minimum the platform shim shared library
  ## (`ioMonShimAvailable`). When the shim is missing, returns an HONEST `Err`
  ## (⇒ the caller re-runs the test — fail-safe — and the live e2e is gated on
  ## this host) rather than a fabricated capture. A launch failure, a non-zero
  ## snoop exit, or an unreadable/corrupt depfile is likewise an `Err`. The
  ## platform may legitimately capture an EMPTY read set (macOS chained-fixups
  ## interpose gap) — that is returned as an empty-but-`ok` set, and the CLI's
  ## `deterministic=false` capture-gate keeps such a test re-running.
  if command.len == 0:
    return err("io-mon live capture: empty command")
  if not ioMonShimAvailable():
    return err("io-mon live capture gated: " & IoMonShimEnvVar &
      " unset and no librepro_monitor_shim found (build it via io-mon's " &
      "scripts/build_shim.sh)")
  let snoopCli = findSnoopCli()
  if snoopCli.len == 0:
    # No standalone `io-mon` binary is locatable. CodeTracer records THROUGH the
    # io-mon tool out of process (the correct topology — the shim must wrap the
    # recorder's program in a clean subprocess, not the runner) and then consumes
    # the depfile FORMAT; it does not drive capture in-process. Running fs_snoop
    # in-process here is what forced this module to import the io_mon capture
    # umbrella (`MonitorHandle` + its ARC/ORC by-value `=destroy`), which the
    # refc `ct` build rejects. Returning an honest gated Err instead keeps this
    # module a pure consumer of the format (import io_mon/depfile) and matches
    # the existing fail-safe contract: a missing capture tool gates the live arm
    # and the caller re-runs, never a fabricated capture.
    return err("io-mon live capture gated: no standalone `io-mon` binary found " &
      "(set " & IoMonSnoopEnvVar & " or put `io-mon` on PATH — the dev shell " &
      "prepends io-mon's build/bin when the sibling is present). CodeTracer " &
      "records via the io-mon tool out of process; it does not snoop in-process.")
  let ran = captureViaSnoopBinary(snoopCli, command, depfilePath)
  if ran.isErr:
    return err(ran.error)
  var dep: MonitorDepFile
  try:
    dep = readMonitorDepFile(depfilePath)
  except CatchableError as e:
    return err("io-mon depfile unreadable: " & e.msg)
  readFilesFromDepFile(dep)

proc capturedInputPaths*(dep: MonitorDepFile): Result[seq[string], string] =
  ## The files one monitored process tree consumed, for a JUDGEMENT rather
  ## than a fold: every path it read before writing it
  ## (``readPathsFromDepFile``) and every binary it launched
  ## (``launchedBinaryPathsFromDepFile``), as recorded, without the capture-time
  ## ``stat`` ``readFilesFromDepFile`` needs (a test may legitimately delete a
  ## file it read, and that must not turn the capture into a failure).
  ##
  ## Used by `ct test run`'s read-set capture (``certificate_issuance``,
  ## CTC-3g). A capture that cannot be trusted to be COMPLETE is an ``Err``,
  ## never a shorter set, because a missing read there is a missed untracked
  ## input:
  ##   * the depfile does not say it is complete (``requireCompleteDepFile``);
  ##   * no process in it announced that the shim loaded (no
  ##     ``mrProcessStart``): the root ran unmonitored — macOS strips the
  ##     injection from SIP-protected binaries, and a static binary never
  ##     loads it — so an empty set would mean "could not see", not "read
  ##     nothing";
  ##   * a spawned child never confirmed it was monitored
  ##     (``unconfirmedSpawnedSubtrees``).
  ? requireCompleteDepFile(dep)
  var started = false
  for rec in dep.records:
    if rec.kind == mrProcessStart:
      started = true
      break
  if not started:
    return err("the monitored process never reported that the io-mon shim " &
      "loaded in it, so what it read was not observed")
  let unconfirmed = unconfirmedSpawnedSubtrees(dep)
  if unconfirmed.len > 0:
    return err($unconfirmed.len & " process(es) the run spawned were not " &
      "monitored (pids " & $unconfirmed & "), so their reads were not observed")
  var paths = readPathsFromDepFile(dep)
  for path in launchedBinaryPathsFromDepFile(dep):
    if path notin paths:
      paths.add path
  paths.sort(cmp)
  ok(paths)
