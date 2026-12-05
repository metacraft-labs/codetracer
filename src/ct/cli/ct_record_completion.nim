## Completion of a `ct record` line past its program: the desktop hands the
## request on to the recorder `ct record` would run for that program.
##
## `ct record prog.c --<Tab>` is answered by the desktop, because the
## launcher routes a completion request by its command word alone, and
## `record` with no further argument routes to the desktop.  The flags that
## matter after the program, though, are the recorder's: for a native
## program, `ct-mcr`'s.  So for a `record` line whose program comes before
## the word under the cursor, the desktop:
##
## 1. finds the program, reading the words before the cursor with `record`'s
##    parameters in ct's description (`recordTargetBeforeCursor`);
## 2. chooses the recorder with the tables `ct record` dispatches on
##    (`delegatedCompletionRecorder`), fed only with what is known without
##    running anything: `--lang`, `--backend`, the extension, a directory's
##    manifests, or an existing executable file;
## 3. runs it as `<recorder> __complete <shell> <words...>`, the request
##    unchanged, with `CODETRACER_COMPLETION_DELEGATED=1` in its environment,
##    and accepts its answer only when it exits 0 within one second having
##    written at most 1 MiB (`runCompletionDelegate`);
## 4. answers its own candidates followed by the recorder's candidates it
##    does not already offer (`mergeCompletionAnswers`).
##
## Anything else (no program yet, a `--` before the cursor, the value of one
## of `record`'s own flags under the cursor, a target that cannot be
## identified without the recognizer, a route whose recorder does not answer
## the protocol, a missing, failing, slow or noisy recorder) leaves the
## desktop's own answer.  The protocol is nim-cli-spec's `clispec/completion`
## (each line of an answer is one candidate in the shell's form, so two
## answers to the same request merge line by line).
##
## The CLI spec of `ct` describes the rules ("Shell completion", "`record`
## hands the rest of its line to the recorder").

import std/[base64, options, os, osproc, sets, streams, strtabs, strutils, times]
when defined(posix):
  import std/posix

import confutils/clispec_config
import ../codetracerconf
import ../../common/[lang, paths, target_axes]
import ../utilities/language_detection
import ../trace/[native_backend_selection, record_assessment,
                 recorder_dispatch]

const
  CompletionDelegatedEnvVar* = "CODETRACER_COMPLETION_DELEGATED"
    ## Set to `1` in a recorder's environment when the desktop hands it a
    ## completion request.  A desktop that sees it set hands nothing on, so a
    ## recorder variable that names `ct` itself cannot make a request recurse.
  CompletionDelegateTimeoutMs* = 1000
    ## How long a recorder may take to answer, from its start to its exit.
    ## A Tab must never hang on a recorder: past this the desktop kills it
    ## and answers alone.
  CompletionDelegateMaxOutput* = 1 shl 20
    ## The most a recorder may write; an answer over it is discarded.

type
  RecordTarget* = object
    ## What a `record` line names before the word under the cursor.
    found*: bool
      ## The line is a `record` line with a program before the cursor, and
      ## the word under the cursor may be handed to the recorder.
    program*: string
    lang*: string
      ## The value of `--lang` typed before the cursor, or "".
    backend*: string
      ## The value of `--backend` typed before the cursor, or "".

proc requestWords*(argv: openArray[string]): Option[seq[string]] {.raises: [].} =
  ## The words of the line a completion request (`argv` without the
  ## program name: `__complete <shell> <arguments...>`) carries, after the
  ## program name, the last being the word under the cursor; none for an
  ## unknown shell or a malformed request.  Bash's line is split as
  ## clispec's engine splits it (`cliReadShellLine`), and PowerShell's
  ## `:`-and-base64 words are decoded, as in the protocol table of
  ## `clispec/completion`.
  if argv.len < 2:
    return none(seq[string])
  var shell: CliShell
  if not cliParseShell(argv[1], shell):
    return none(seq[string])
  var words: seq[string] = @[]
  case shell
  of cshBash:
    if argv.len < 4:
      return none(seq[string])
    let line = cliReadShellLine(argv[3])
    if line.words.len < 2:
      return none(seq[string])
    words = line.words[1 .. ^1]
  of cshZsh, cshFish:
    words = argv[2 .. ^1]
  of cshPowerShell:
    for a in argv[2 .. ^1]:
      if not a.startsWith(":"):
        return none(seq[string])
      try:
        words.add decode(a[1 .. ^1])
      except CatchableError:
        return none(seq[string])
  if words.len == 0:
    return none(seq[string])
  some(words)

func takesNextWord(p: CliGrammarParam): bool =
  ## A flag written alone takes the next word as its value (clispec's own
  ## rule in `clispec/completion`, which does not export it).
  not (p.isSwitch or p.counted or p.hasOptionalValue) and
    p.format == cafSeparate

proc recordTargetBeforeCursor*(words: openArray[string]): RecordTarget
    {.raises: [].} =
  ## Reads `words` (a request's words after the program name, the last being
  ## the word under the cursor) as a `record` line.  `found` only when the
  ## first word is `record` (the command word as the launcher reads it), a
  ## program comes before the word under the cursor, no `--` does (the words
  ## after it are the program's own arguments) and the word under the cursor
  ## is not the value of one of `record`'s flags, in the next word or in the
  ## same one (`--lang=<partial>`, `-o<partial>`).
  ##
  ## The words before the cursor are read with `record`'s parameters in ct's
  ## description, as its parser would place them: a flag's value is passed
  ## over (`--lang c`, `--lang=c`, `--lang= c` under `equalsTakesNext`,
  ## `-o dir`), a word starting with `-` that names no flag of `record` is
  ## passed over as a switch (a recorder's own flag, say), and the first
  ## other word is the program.
  if words.len < 3 or words[0] != "record":
    return
  let g = CtCli.cliGrammar
  var node = -1
  for k in g.commands[0].children:
    if g.commands[k].name == "record":
      node = k
  if node < 0:
    return
  let scope = g.commands[node].params
  var pending = -1
  var pendingIfNotFlag = false
  var target = RecordTarget()
  proc assign(t: var RecordTarget; id: int; value: string) =
    case g.params[id].name
    of "recordLang": t.lang = value
    of "recordBackend": t.backend = value
    else: discard
  for i in 1 ..< words.high:
    let w = words[i]
    if pending >= 0:
      let id = pending
      pending = -1
      if not (pendingIfNotFlag and w.startsWith("-")):
        assign(target, id, w)
        continue
    if w == "--":
      return
    if w.startsWith("-"):
      let m = cliMatchFlagWord(g, scope, w)
      if m.found and not m.negated:
        let p = g.params[m.id]
        if w.startsWith("--") and cliValueSeparator(g, w) == w.high:
          # `--flag=` with the value in the next word (`equalsTakesNext`),
          # unless that word starts with `-`.
          pending = m.id
          pendingIfNotFlag = true
        elif m.attached.isSome:
          assign(target, m.id, m.attached.get)
        elif takesNextWord(p):
          pending = m.id
          pendingIfNotFlag = false
      continue
    if target.program.len == 0:
      target.program = w
  if pending >= 0 and not (pendingIfNotFlag and words[^1].startsWith("-")):
    # The word under the cursor is the value of one of `record`'s flags.
    return
  let last = words[^1]
  if last.startsWith("-"):
    # The word under the cursor is one of `record`'s flags with its value
    # written in the same word (`--lang=<partial>`, or `-o<partial>`, read as
    # a short flag followed by its value): that value is ct's, and a
    # recorder flag of the same spelling (`ct-mcr` has a `-o` of its own)
    # means something else.
    let m = cliMatchFlagWord(g, scope, last)
    if m.found and not m.negated and m.attached.isSome:
      return
    if not last.startsWith("--") and last.len > 2:
      let id = cliFindShort(g, scope, last[1])
      if id >= 0 and takesNextWord(g.params[id]):
        return
  if target.program.len == 0:
    return
  target.found = true
  target

proc isExecutableFile(path: string): bool {.raises: [].} =
  try:
    if not fileExists(path):
      return false
    when defined(windows):
      true
    else:
      let perms = getFilePermissions(path)
      fpUserExec in perms or fpGroupExec in perms or fpOthersExec in perms
  except CatchableError:
    false

proc delegatedCompletionRecorder*(target: RecordTarget): string
    {.raises: [].} =
  ## The recorder a `record` line's completion is handed to: the path of
  ## the program `ct record` would run to record `target.program`, when that
  ## program answers clispec's completion protocol, else "".
  ##
  ## The route is `ct record`'s (`trace/record.nim`): the assessment, the
  ## dispatch table, `--backend` as `honouringBackend` reads it and, on the
  ## native path, the host's backend.  What feeds it is narrower, because a
  ## completion request runs no recognizer: an explicit `--lang`, else a
  ## directory's manifests, else the extension, else an existing executable
  ## file (which `ct record` would hand to the native recognizer, and which
  ## takes the native path as an unrecognised target does).  A target none
  ## of these identifies hands nothing on.  The one known divergence from
  ## `ct record`: an extension-less executable that the recognizer would name
  ## as a language whose native default is not MCR (`McrUnsuitableLangs`, a
  ## compiled Lean program, which takes rr where the host has it) is still
  ## handed to `ct-mcr` here, unless `--backend` or `--lang` says otherwise.
  ##
  ## Only the MCR routes delegate (`ct-mcr`, for a native program recorded
  ## with MCR and for a compiled `.nim`).  Every other recorder is added
  ## here when its command line answers the protocol.
  if not target.found:
    return ""
  try:
    # The shell expands a leading `~` before `ct record` runs, but a
    # completion request carries the word as typed (bash's line and zsh's
    # words keep it; fish's are expanded already).
    let program = expandTilde(target.program)
    let explicit = target.lang.len > 0
    var lang = LangUnknown
    if explicit:
      if not isKnownLangSpelling(target.lang):
        return ""
      lang = toLang(target.lang)
    elif dirExists(program):
      let folder = assessFolder(program)
      if folder.ambiguity.len > 0 or folder.lang == LangUnknown:
        return ""
      lang = folder.lang
    else:
      let name = program.extractFilename
      if "." in name:
        lang = detectLangFromPath(name)
      if lang == LangUnknown and not isExecutableFile(program):
        return ""
    let assessment = assessRecordingTarget(program, lang,
      languageWasExplicit = explicit,
      isaOverride = targetIsaSpelling(target.lang))
    if assessment.isAmbiguous:
      return ""
    let sel = recorderSelectorFor(assessment, lang).
      honouringBackend(target.backend)
    let tool = recorderToolFor(sel)
    let viaMcr =
      if tool.isDeclared:
        # The dispatch table's one MCR row: a compiled `.nim`, built with
        # `nim c` and recorded with `ct-mcr record`.
        tool.supported and sel.language == slNim and
          sel.targetIsa == tiNative and sel.approach == raMcr
      else:
        # The native path: the backend `ct record` would resolve for this
        # host (`--backend`, or the default for the language).
        let selection = resolveNativeRecordingBackend(target.backend,
          hostRecordingPlatform(), lang)
        selection.ok and selection.approach == raMcr
    if not viaMcr:
      return ""
    let exe = mcrRecorderExe()
    # Only an absolute path is run.  `findExe` returns a relative one for a
    # relative `PATH` entry (`.`) and, on Windows, for a `ct-mcr.exe` in the
    # working directory, which it searches before `PATH`: a Tab must not run
    # a program that the directory the user stands in happens to hold.
    if exe.len == 0 or not exe.isAbsolute or not isExecutableFile(exe):
      return ""
    exe
  except CatchableError:
    ""

proc readAnswer(p: Process; deadline: float): tuple[ok: bool, text: string]
    {.raises: [].} =
  ## Reads the child's stdout until it ends, the deadline (`epochTime`)
  ## passes or the answer exceeds `CompletionDelegateMaxOutput`.  `ok` only
  ## when the stream ended in time and within the limit.
  var text = ""
  try:
    when defined(posix):
      let fd = cint(p.outputHandle)
      var buf: array[4096, char]
      while true:
        let left = int((deadline - epochTime()) * 1000)
        if left <= 0:
          return (false, "")
        var pfd = TPollfd(fd: fd, events: POLLIN)
        let ready = poll(addr pfd, 1, cint(left))
        if ready < 0:
          if errno == EINTR: continue
          return (false, "")
        if ready == 0:
          return (false, "")
        let n = posix.read(fd, addr buf[0], buf.len)
        if n < 0:
          if errno == EINTR: continue
          return (false, "")
        if n == 0:
          return (true, text)
        if text.len + n > CompletionDelegateMaxOutput:
          return (false, "")
        let start = text.len
        text.setLen(start + n)
        copyMem(addr text[start], addr buf[0], n)
    else:
      # `hasData` peeks at the pipe (`PeekNamedPipe`), so the read below
      # returns what is there without waiting for more.
      let s = p.outputStream
      var buf: array[4096, char]
      while true:
        if epochTime() >= deadline:
          return (false, "")
        if p.hasData:
          let n = s.readData(addr buf[0], buf.len)
          if n <= 0:
            return (true, text)
          if text.len + n > CompletionDelegateMaxOutput:
            return (false, "")
          let start = text.len
          text.setLen(start + n)
          copyMem(addr text[start], addr buf[0], n)
        elif p.peekExitCode != -1:
          if not p.hasData:
            return (true, text)
        else:
          sleep(5)
  except CatchableError:
    return (false, "")

proc runCompletionDelegate*(exe: string; argv: openArray[string];
                            timeoutMs = CompletionDelegateTimeoutMs):
    tuple[ok: bool, text: string] {.raises: [].} =
  ## Runs `exe argv` (`argv` being the request, `__complete <shell> ...`)
  ## with the desktop's environment plus `CompletionDelegatedEnvVar=1`,
  ## stdin closed and stderr unread, and returns its stdout.  `ok` only when
  ## it started, ended its stdout and exited 0 within `timeoutMs` of its
  ## start, having written at most `CompletionDelegateMaxOutput` bytes.
  ## Otherwise the process is killed (the process started here, not its
  ## children) and its output dropped.
  var env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    env[k] = v
  env[CompletionDelegatedEnvVar] = "1"
  var p: Process
  try:
    p = startProcess(exe, args = @argv, env = env, options = {})
  except CatchableError:
    return (false, "")
  let deadline = epochTime() + timeoutMs.float / 1000
  var answer = (ok: false, text: "")
  try:
    p.inputStream.close()
    answer = readAnswer(p, deadline)
    var code = -1
    if answer.ok:
      # The stream ended; the exit follows it, within what is left.
      while true:
        code = p.peekExitCode
        if code != -1 or epochTime() >= deadline:
          break
        sleep(2)
    if code == -1:
      p.kill()
      discard p.waitForExit()
      answer = (false, "")
    elif code != 0:
      answer = (false, "")
  except CatchableError:
    try: p.kill() except CatchableError: discard
    answer = (false, "")
  try:
    p.close()
  except CatchableError:
    discard
  answer

func candidateKey(shell: CliShell; line: string): string =
  ## What a line of an answer offers, for telling two answers' candidates
  ## apart: bash's whole line (the replacement text), else the first
  ## tab-separated field (zsh's and fish's value, PowerShell's completion
  ## text), so the same flag with two descriptions is offered once.
  case shell
  of cshBash: line
  of cshZsh, cshFish, cshPowerShell:
    let tab = line.find('\t')
    if tab < 0: line else: line[0 ..< tab]

proc mergeCompletionAnswers*(shell: CliShell; own, delegated: string): string
    {.raises: [].} =
  ## `own`'s lines, then each of `delegated`'s whose candidate neither
  ## answer has offered yet, each ending in a line break.  A line of either
  ## answer is one whole candidate in the shell's form, and both answer the
  ## same request, so a line is kept or dropped whole and never rewritten.
  var seen = initHashSet[string]()
  var lines: seq[string] = @[]
  for answer in [own, delegated]:
    for raw in answer.splitLines:
      let line = raw.strip(leading = false, trailing = true, chars = {'\r'})
      if line.len > 0 and not seen.containsOrIncl(candidateKey(shell, line)):
        lines.add line
  if lines.len == 0: "" else: lines.join("\n") & "\n"

proc ctAnswerCompletion*(argv: openArray[string];
                         otherCommands: openArray[CtOtherCommand] = []):
    bool {.raises: [].} =
  ## Answers a completion request (`argv` without the program name) as
  ## `codetracerconf.ctAnswerCompletionRequest` does, and for a `record`
  ## line past its program also hands the request to the recorder and adds
  ## its answer (see the module documentation).  False, with nothing
  ## written, when `argv` is not a completion request.  The caller exits 0
  ## after a true return.
  if not cliIsCompletionRequest(argv, ctCliOptions("")):
    return false
  var text = ctCompletionAnswer(argv, otherCommands)
  if not existsEnv(CompletionDelegatedEnvVar):
    let words = requestWords(argv)
    if words.isSome:
      let exe = delegatedCompletionRecorder(
        recordTargetBeforeCursor(words.get))
      if exe.len > 0:
        let delegated = runCompletionDelegate(exe, argv)
        var shell: CliShell
        if delegated.ok and delegated.text.len > 0 and
            cliParseShell(argv[1], shell):
          text = mergeCompletionAnswers(shell, text, delegated.text)
  try:
    stdout.write text
    stdout.flushFile()
  except IOError:
    discard
  true
