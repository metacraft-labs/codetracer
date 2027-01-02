## index/workspace_trust.nim — the desktop asks whether a workspace is trusted,
## and offers the trust dialog (Workspace-Trust.md §2.3, §2.5, §2.7).
##
## ONE IMPLEMENTATION OF THE ANSWER. The main process does not decide trust
## itself: it runs CodeTracer's own `ct`, by its absolute path, as
## `ct trust answer --json -- <folder>`, and records a decision by running
## `ct trust add|decline -- <folder>`. Folder identity, the volumes that keep
## no decision and the ledger's lock live in `ct/launch/workspace_trust_store`
## only; a second copy compiled to JavaScript could not read macOS's mount
## names, and two copies would be two places to get round.
##
## ANYTHING BUT A CLEAN ANSWER IS "RESTRICTED". A `ct` that is missing, not
## given by an absolute path, fails, runs past `AnswerTimeoutMs` or prints
## something that is not the expected JSON gives `tsUnread`: restricted, and
## the mark says the decision could not be read.
##
## THE DIALOG is a small window of the main process (`TrustDialogPage`), shown
## without taking the focus; the project's page can neither draw, answer nor
## change it. A stray key or click must not answer it, so `DialogGuard`
## accepts an answer only from that window, once, for the question and the
## folder identity it asked about, and only after `QuietMs` of quiet since the
## window was shown, focused, uncovered, moved or typed into. The time is
## counted here, not in the page.
##
## The pure parts (reading an answer, the guard, the shown text) compile under
## `-d:server` for the `main-process` test lane; the windows do not.

import std/[asyncjs, jsffi, json, os, sequtils, strutils, tables, unicode]
import ../lib/[jslib, electron_lib]
import ../../common/[ct_logging, paths, workspace_trust_gate,
                     workspace_trust_words]
from ../../common/workspace_trust import ctWorkspaceTrust
export ctWorkspaceTrust, workspace_trust_gate

type
  TrustState* = enum
    tsRestricted  ## no decision covers the workspace
    tsTrusted
    tsUnread      ## the answer could not be had: restricted

  TrustLevel* = object
    ## A folder the dialog can offer, the workspace first, then each folder
    ## above it. `refusal` is "" when it can be trusted.
    folder*, refusal*: string

  TrustView* = object
    ## What the window knows about its workspace's trust.
    state*: TrustState
    workspace*: string   ## the real path that was asked about
    identity*: string    ## the folder's identity at the time of the answer
    folder*: string      ## the folder the applying decision is about
    since*: string       ## when that decision was taken (ISO time)
    answered*: bool      ## "not now" was said: the dialog is not offered
    unkept*: bool        ## no decision is kept for this volume (§2.7)
    unkeptWhy*: string
    problem*: string     ## why there is no answer, when `tsUnread`
    levels*: seq[TrustLevel]
    ledger*: string      ## the ledger's path, to watch it

const
  AnswerTimeoutMs* = 5000
    ## How long `ct trust answer` may take. The window is usable and
    ## restricted while it runs; past it the answer is `tsUnread`.
  MaxAnswerBytes* = 1_000_000
    ## An answer longer than this is not read: `ct` writes a few hundred bytes.
  QuietMs* = 1000.0
    ## How long the dialog's buttons take no input after it is shown, focused,
    ## uncovered, moved or typed into (Firefox's security dialogs use the same
    ## second).

func unread*(problem: string): TrustView =
  TrustView(state: tsUnread, problem: problem)

func answerArgs*(folder: string): seq[string] =
  ## The words after `ct`. Given as a list, never through a shell; the `--`
  ## keeps a folder whose name begins with `-` a folder.
  @["trust", "answer", "--json", "--", folder]

func decisionArgs*(choice: TrustChoice; folder: string): seq[string] =
  ## The words after `ct` that record a choice of the dialog.
  case choice
  of tcThisFolder, tcFolderAbove: @["trust", "add", "--", folder]
  of tcNotNow: @["trust", "decline", "--", folder]

proc readTrustAnswer*(output: string): TrustView =
  ## The answer `ct trust answer --json` printed, or `tsUnread` when it is not
  ## exactly that. Every field must be there with its type: a field that is
  ## missing is not read as "false".
  if output.len > MaxAnswerBytes: return unread("the answer was too long")
  var node: JsonNode
  try:
    node = parseJson(output)
  except:
    # On this backend `JSON.parse` raises JavaScript's own `SyntaxError`,
    # which is no `CatchableError`.
    return unread("the answer was not JSON")
  if node.kind != JObject: return unread("the answer was not a JSON object")
  template need(name: string; k: JsonNodeKind): JsonNode =
    let v = node.getOrDefault(name)
    if v.isNil or v.kind != k:
      return unread("the answer has no " & name)
    v
  result.workspace = need("workspace", JString).getStr
  result.identity = need("identity", JString).getStr
  result.folder = need("folder", JString).getStr
  result.since = need("since", JString).getStr
  result.answered = need("answered", JBool).getBool
  result.unkept = need("unkept", JBool).getBool
  result.unkeptWhy = need("unkeptWhy", JString).getStr
  result.problem = need("problem", JString).getStr
  result.ledger = need("ledger", JString).getStr
  let trusted = need("trusted", JBool).getBool
  for level in need("levels", JArray):
    if level.kind != JObject: return unread("the answer has a bad level")
    let folder = level.getOrDefault("folder")
    let refusal = level.getOrDefault("refusal")
    if folder.isNil or folder.kind != JString or refusal.isNil or
        refusal.kind != JString:
      return unread("the answer has a bad level")
    result.levels.add TrustLevel(folder: folder.getStr, refusal: refusal.getStr)
  if result.problem.len > 0 or result.workspace.len == 0 or
      result.identity.len == 0:
    result.state = tsUnread
    if result.problem.len == 0: result.problem = "the folder has no identity"
  elif trusted:
    result.state = tsTrusted
  else:
    result.state = tsRestricted

# ---------------------------------------------------------------------------
# What the dialog shows: text, never HTML.

func visibleTokens(s: string): seq[string] =
  ## `s` as the dialog shows it, one entry per character: control characters,
  ## line and paragraph separators and the marks that reorder text made
  ## visible, so a folder name cannot hide or rearrange what the dialog says.
  ## Not UTF-8: every byte above ASCII is shown as a number.
  func hidden(c: int): bool =
    c < 0x20 or c == 0x7f or c in 0x80 .. 0x9f or c == 0x061c or
      c in 0x200b .. 0x200f or c in 0x2028 .. 0x202e or c in 0x2060 .. 0x2069 or
      c == 0xfeff
  if validateUtf8(s) >= 0:
    for c in s:
      if c < ' ' or c >= '\x7f': result.add "\\x" & c.ord.toHex(2).toLowerAscii
      else: result.add $c
    return
  for r in s.runes:
    let c = r.int
    if not hidden(c): result.add r.toUTF8
    elif c < 0x100: result.add "\\x" & c.toHex(2).toLowerAscii
    else: result.add "\\u{" & c.toHex(4).toLowerAscii & "}"

func visibleRunes(s: string): string = visibleTokens(s).join

func shortenedTokens(tokens: seq[string]; most: int): string =
  ## `tokens` cut in the middle to at most `most` of them, with "…" where the
  ## middle was: the start and the end of a path are what tell two apart.
  ## A character made visible is one token, so it is never cut in half.
  if tokens.len <= most or most < 3: return tokens.join
  let head = (most - 1) div 2
  let tail = most - 1 - head
  tokens[0 ..< head].join & "…" & tokens[tokens.len - tail .. ^1].join

func shortenedMiddle*(s: string; most: int): string =
  ## `s` cut in the middle to at most `most` characters.
  var tokens: seq[string]
  for r in s.runes: tokens.add r.toUTF8
  shortenedTokens(tokens, most)

func shownPath*(path: string; most = 80): tuple[short, whole: string] =
  ## A path as the dialog shows it: shortened, and whole for selecting.
  let tokens = visibleTokens(path)
  (shortenedTokens(tokens, most), tokens.join)

type StartCommand* = object
  ## What "Run this once" would run, as the dialog shows it (§2.3): the exact
  ## command, its folder and its environment changes.
  program*: string
  args*: seq[string]
  cwd*: string
  env*: seq[tuple[name, value: string]]
    ## The variables it sets or changes, not the whole environment.
  envHidden*: bool
    ## It also takes variables of this process's environment away, which
    ## `env` cannot show: "Run this once" is not offered for it (§2.3).
  also*: seq[StartCommand]
    ## Programs the same start runs beside it (a coordinator, a server).

const RunOnceChoice* = "run-once"
  ## The dialog's answer for "Run this once". Not a `TrustChoice`: nothing is
  ## recorded for it.

func shownWord(word: string): string =
  ## One word of a command, made visible, and quoted when a shell would split
  ## or expand it, so the line reads as the words that are run.
  const Plain = {'a'..'z', 'A'..'Z', '0'..'9', '/', '.', '_', '-', '+', ',',
                 ':', '@', '%', '='}
  let v = visibleRunes(word)
  if word.len > 0 and word.allCharsInSet(Plain): v
  else: "'" & v.replace("'", "'\\''") & "'"

func shownLine(c: StartCommand): string =
  var words = @[shownWord(c.program)]
  for a in c.args: words.add shownWord(a)
  words.join(" ")

func shownCommand*(c: StartCommand): JsonNode =
  ## The part of the question that offers "Run this once".
  var also = newJArray()
  for other in c.also: also.add %(AlsoStarts & shownLine(other))
  var env = newJArray()
  for (name, value) in c.env: env.add %(visibleRunes(name) & "=" & shownWord(value))
  %*{"label": RunOnceLabel, "detail": RunOnceDetail,
     "command": shownLine(c), "folder": shownPath(c.cwd).whole, "env": env,
     "also": also}

# ---------------------------------------------------------------------------
# The guard: which answer is accepted.

type DialogGuard* = object
  ## One question of the dialog. Kept in the main process.
  question*: int       ## a number of its own for each question asked
  identity*: string    ## the folder identity the question is about
  contentsId*: int     ## the dialog window's web contents
  quietUntil*: float   ## no answer is accepted before this time (ms)
  answered*: bool

func startGuard*(question: int; identity: string; contentsId: int;
                 now: float): DialogGuard =
  DialogGuard(question: question, identity: identity, contentsId: contentsId,
              quietUntil: now + QuietMs)

func rearm*(g: var DialogGuard; now: float) =
  ## The window was shown, focused, uncovered or moved, or a key was pressed
  ## in it: no answer for another `QuietMs`.
  g.quietUntil = max(g.quietUntil, now + QuietMs)

func keyPressed*(g: var DialogGuard; now: float) =
  ## A key in the quiet second starts it again; a key after it does not, or
  ## the key that answers (Return or Space on a chosen button) would always
  ## come too early.
  if now < g.quietUntil: g.rearm(now)

func mayAccept*(g: DialogGuard; now: float; contentsId: int;
                mainFrame: bool; question: int; identity: string): bool =
  ## An answer counts once, from the dialog's own main frame, for this
  ## question and folder, after the quiet time.
  not g.answered and contentsId == g.contentsId and mainFrame and
    question == g.question and identity == g.identity and
    now >= g.quietUntil

func chosenFolder*(view: TrustView; choice: TrustChoice;
                   level: int): string =
  ## The folder a choice is about, from the levels the main process asked
  ## `ct` for: never a path the page sent. "" when the choice is not one the
  ## dialog offered.
  case choice
  of tcNotNow: view.workspace
  of tcThisFolder:
    if view.levels.len > 0 and view.levels[0].refusal.len == 0:
      view.levels[0].folder
    else: ""
  of tcFolderAbove:
    if level >= 1 and level < view.levels.len and
        view.levels[level].refusal.len == 0:
      view.levels[level].folder
    else: ""

# ---------------------------------------------------------------------------
# Running `ct`.

when defined(ctIndex) or defined(ctTest):
  proc runCt*(ctExe: string; args: seq[string]; cwd: string;
              timeoutMs = AnswerTimeoutMs): Future[tuple[ok: bool, output: string]] =
    ## Run `ctExe` with `args`, without a shell, from `cwd`, for at most
    ## `timeoutMs`; its standard output once it has closed. `ok` is false for a
    ## `ctExe` that is not an absolute path (never one found on PATH), one that
    ## does not start, a non-zero exit, a signal or the time limit.
    proc isAbsolute(p: cstring): bool {.importjs: "require('path').isAbsolute(#)".}
    proc handler(resolve: proc(r: tuple[ok: bool, output: string])) =
      if ctExe.len == 0 or not isAbsolute(cstring(ctExe)):
        resolve((false, "ct is not given by an absolute path"))
        return
      proc setTimer(f: proc(); ms: int): JsObject {.importjs: "setTimeout(#, #)".}
      proc clearTimer(t: JsObject) {.importjs: "clearTimeout(#)".}
      var raw = cstring""
      var tooLong = false
      var done = false
      var timer: JsObject
      proc finish(r: tuple[ok: bool, output: string]) =
        if not done:
          done = true
          if not timer.isNil: clearTimer(timer)
          resolve(r)
      var argv: seq[cstring]
      for a in args: argv.add cstring(a)
      var child: JsObject
      try:
        child = nodeStartProcess.spawn(cstring(ctExe), argv, js{
          "cwd": cstring(cwd), "windowsHide": true, "shell": false,
          "stdio": [cstring"ignore", cstring"pipe", cstring"ignore"]}).toJs
      except:
        finish((false, "ct could not be started"))
        return
      # The time limit is kept here rather than by `spawn`'s `timeout`: that
      # one ends `ct`, but a process `ct` started can hold the output open,
      # and the answer would wait for it.
      timer = setTimer(proc() =
        discard child.kill(cstring"SIGKILL")
        discard child.stdout.destroy()
        finish((false, "ct trust answer ran past its time")), timeoutMs)
      discard child.stdout.setEncoding(cstring"utf8")
      child.stdout.on("data", proc(data: cstring) =
        if raw.len + data.len > MaxAnswerBytes: tooLong = true
        else: raw.add data)
      child.on("error", proc(error: JsObject) =
        finish((false, "ct could not be started")))
      # `close`, not `exit`: the output is complete only once the stream has
      # closed.
      child.on("close", proc(code: JsObject; signal: JsObject) =
        if tooLong: finish((false, "the answer was too long"))
        elif code.isNull or code.to(int) != 0:
          finish((false, "ct trust answer did not answer"))
        else: finish((true, $raw)))
    newPromise(handler)

  proc homeFolder(): string =
    proc homedir(): cstring {.importjs: "require('os').homedir()".}
    $homedir()

  proc askTrustWith*(ctExe, folder: string;
                     timeoutMs = AnswerTimeoutMs): Future[TrustView] {.async.} =
    ## Ask `ctExe` about `folder`. Run from the user's home, never from the
    ## workspace: nothing in the project is on the way.
    let r = await runCt(ctExe, answerArgs(folder), homeFolder(), timeoutMs)
    if not r.ok: return unread(r.output)
    return readTrustAnswer(r.output)

  var trustCt* = codetracerExe
    ## The `ct` the desktop asks: CodeTracer's own. A test points it at a
    ## stand-in; nothing a page or a project says can.

  proc askTrust*(folder: string): Future[TrustView] =
    askTrustWith(trustCt, folder)

  proc recordChoice*(ctExe: string; choice: TrustChoice;
                     folder: string): Future[bool] {.async.} =
    ## Record a choice by running `ct trust add|decline`. False when it was not
    ## recorded: the window stays as it was.
    let r = await runCt(ctExe, decisionArgs(choice, folder), homeFolder())
    if not r.ok: warnPrint "index: a trust decision could not be recorded"
    return r.ok

# ---------------------------------------------------------------------------
# The dialog's window and the windows' trust. Electron only.

const
  DialogPartition* = "ct-trust-dialog"
    ## The dialog's own session, kept in memory: nothing the project's page
    ## stored is in it, and nothing of it is kept.
  QuestionChannel* = "ct-trust-dialog:question"
  AnswerChannel* = "ct-trust-dialog:answer"
  DialogFiles* = ["trust/dialog.html", "trust/dialog.js", "trust/dialog.css",
                  "resources/fonts/SpaceGrotesk-Regular.woff2"]
    ## The page and what it loads, under `public/`. Nothing else is loaded in
    ## the dialog's session; its preload is read by Electron, not requested.

when defined(ctIndex) or defined(ctTest):
  proc fileUrl(path: cstring): cstring {.importjs:
    "require('url').pathToFileURL(#).href".}

  proc dialogMayLoad*(publicDir: string; url: cstring): bool =
    ## Only the dialog's own files under `publicDir`, by their exact
    ## addresses: the session refuses every other request of the dialog.
    for name in DialogFiles:
      if url == fileUrl(cstring(publicDir & "/" & name)):
        return true

func questionFor*(view: TrustView; question: int;
                  runOnce: JsonNode = nil): JsonNode =
  ## What the dialog's page is given: text only, made visible, and the
  ## levels' numbers. The page answers with a level's number, never a path.
  var levels = newJArray()
  for i, level in view.levels:
    let (short, whole) = shownPath(level.folder)
    levels.add %*{"level": i, "short": short, "whole": whole,
                  "refusal": visibleRunes(level.refusal),
                  "label": (if i == 0: ThisFolderLabel else: FolderAboveLabel),
                  "detail": (if i == 0: "" else: aboveDetail(short))}
  let (short, whole) = shownPath(view.workspace)
  %*{"question": question, "identity": view.identity, "title": DialogTitle,
     "message": dialogMessage(short), "whole": whole,
     "detail": dialogDetail(view.unkept, view.unkeptWhy),
     "trust": "Trust", "notNow": NotNowLabel, "levels": levels,
     "runOnce": (if runOnce.isNil: newJNull() else: runOnce)}

when defined(ctIndex):
  import ./electron_vars

  type
    StartGrant* = enum
      ## How a start may go ahead (`askToStart`).
      sgRefused   ## it does not
      sgTrusted   ## trust lets it: a withdrawal ends it (`endOnWithdrawal`)
      sgOnce      ## "Run this once": trust did not let it, nothing ends it

    StartAnswer* = object
      grant*: StartGrant
      verdict*: StartVerdict  ## the last verdict: why not, when refused
      folder*: string
        ## The folder that was judged for the start, links resolved, when
        ## one was: the start is given this path (`runIn`), not the one it
        ## named, so a link in that is not followed a second time. The
        ## program it starts is taken the same way (`resolvedBeforeAsking`):
        ## its folder, not the program's own name if that is a link.
        ## What this does not cover: a folder above the judged one swapped
        ## for a link before the start (the path is followed again then), the
        ## words of a build's shell command, a language server's command,
        ## every argument after the program (an edited file, a recorded
        ## program's arguments, the coordinator's) and the paths a start
        ## hands on in its environment (the hot code reload agent's library):
        ## they are passed as named.

  proc inRealFolder(path, cwd: cstring): cstring {.importjs: """(function (p, c) {
      const path = require('path');
      // Joined as written, not normalised: a `..` after a link is taken
      // from where the link leads, as the start itself would (`native` is
      // the system's realpath, which follows a link before the `..`).
      const full = path.isAbsolute(p) ? p : (c || process.cwd()) + path.sep + p;
      try { return path.join(require('fs').realpathSync.native(path.dirname(full)), path.basename(full)); }
      catch (e) { return ''; } })(#, #)""".}

  proc resolvedBeforeAsking*(path: string; cwd = ""): string =
    ## A program a start names by its path, taken before the question is
    ## asked: the folder that holds it with links followed, then its name as
    ## written. The start is given this, so a link re-pointed while the
    ## question is open does not change what starts. A relative path is taken
    ## in `cwd`, the folder the start runs in, as the start itself would
    ## ("" is this process's). The name itself is kept, not followed: a
    ## program that reads its own name (a compiler wrapper, a multi-call
    ## program) is started under the name it was given. A bare name
    ## (`python3`) is looked up on the PATH as before; a path whose folder
    ## does not resolve stays as it is. With the switch off nothing changes.
    when ctWorkspaceTrust:
      if path.len == 0 or ('/' notin path and '\\' notin path): return path
      let real = $inRealFolder(cstring(path), cstring(cwd))
      if real.len > 0: real else: path
    else:
      path

  proc runIn*(answer: StartAnswer; cwd: string): string =
    ## The folder a start that may go ahead runs in: the one judged, else
    ## the caller's own.
    if answer.folder.len > 0: answer.folder else: cwd

  proc processFolder(): cstring {.importjs: "process.cwd()".}
  proc processFolderIfAny(): cstring {.importjs:
    "(() => { try { return process.cwd(); } catch (e) { return ''; } })()".}
  proc platformShell(): cstring {.importjs: """(process.platform === 'win32'
    ? (process.env.ComSpec || 'cmd.exe') : '/bin/sh')""".}
  proc onWindows(): bool {.importjs: "(process.platform === 'win32')".}

  proc startFolder*(cwd: string): string =
    ## The folder a start runs in, as the dialog shows it: the main process's
    ## own when the caller names none, as a spawn without `cwd` does.
    if cwd.len > 0: cwd else: $processFolder()

  proc aboutFolder(cwd: string): string =
    ## ", about <the folder a start runs in>" for a refusal, never failing:
    ## the main process's own folder can be gone.
    let folder = if cwd.len > 0: cwd else: $processFolderIfAny()
    if folder.len > 0: ", about " & folder else: ""

  proc shellCommand*(command, cwd: string): StartCommand =
    ## What Node runs for `spawn(command, {shell: true})`, as the dialog
    ## shows it: the platform's shell, not a guess at one.
    let shell = $platformShell()
    if onWindows():
      StartCommand(program: shell, args: @["/d", "/s", "/c", "\"" & command & "\""],
                   cwd: cwd)
    else:
      StartCommand(program: shell, args: @["-c", command], cwd: cwd)

  proc notStarted*(answer: StartAnswer; what: string): string =
    ## The line a pane shows for a start that was refused.
    notStartedLine(what, answer.verdict.reason, answer.verdict.detail,
                   answer.verdict.lift)

when defined(ctIndex) and defined(server):
  # `ct host`: no window, and nobody at the host's screen to ask (§2.3). A
  # start goes ahead only when a decision covers both the open workspace and
  # the folder it runs in; otherwise it refuses and names the `ct trust add`
  # line for the first of them that none covers. Nothing is offered once.

  var openWorkspace*: proc(): string = nil
    ## The workspace the host has open ("" for none), told by the module that
    ## keeps it (`traces`). Until it is told, every start is refused.

  proc realDir(path: cstring): cstring {.importjs: """(function (p) {
      // `native`: the system's realpath, which follows a link before a `..`
      // after it, as a start in that folder does.
      try { const fs = require('fs'); const r = fs.realpathSync.native(p);
            return fs.statSync(r).isDirectory() ? r : ''; }
      catch (e) { return ''; } })(#)""".}

  proc refusedFor(reason, folder: string; lift = ""): StartAnswer =
    StartAnswer(grant: sgRefused, verdict: StartVerdict(reason: reason,
      detail: folder, lift: lift))

  proc judged(folder: string; kind: StartKind;
              ofStart: bool): Future[StartVerdict] {.async.} =
    ## The verdict for `folder`, a real folder, from a fresh answer of `ct`.
    let there = await askTrust(folder)
    var v =
      if there.state == tsUnread:
        # No answer: nothing in it, not even the folder, is read.
        StartVerdict(reason: Unreadable, detail: there.problem)
      else:
        verdictOf(StartFacts(workspace: there.workspace,
          identityNow: there.identity, trusted: there.state == tsTrusted,
          unkept: there.unkept), "", kind)
    if v.allowed and not withinFolder(folder, there.workspace):
      v = StartVerdict(reason: BeyondWorkspace)
    v.mayRunOnce = false
    if v.allowed: return v
    if ofStart and v.reason == Restricted: v.reason = StartFolderRestricted
    # Which folder it is about, whatever the reason.
    v.detail = (if v.detail.len > 0: v.detail & ", about " else: "") & folder
    # No line where none would help: undecidable decisions are read again
    # by the next start, and refused again.
    if v.lift.len == 0 and not there.unkept and v.reason != Unreadable:
      v.lift = trustCommandLine(folder)
    return v

  proc askToStart*(window: JsObject; kind: StartKind;
                   command: StartCommand): Future[StartAnswer] {.async.} =
    ## MAY THIS START RUN NOW under `ct host`. Asks nobody; never fails: a
    ## question that fails refuses. `window` is not used.
    try:
      if openWorkspace.isNil: return refusedFor(WorkspaceUnknown, "")
      let workspace = openWorkspace()
      # Every folder is resolved before the first question: what is judged
      # is what was named when the start asked, whatever a link says later.
      let asked = startFolder(command.cwd)
      let start = $realDir(cstring(asked))
      let real = if workspace.len > 0: $realDir(cstring(workspace)) else: ""
      var besides: seq[tuple[asked, real: string]]
      for other in command.also:
        # What runs beside it, in a folder of its own.
        let besideAsked = startFolder(other.cwd)
        besides.add (besideAsked, $realDir(cstring(besideAsked)))
      if workspace.len == 0 and start.len == 0:
        return refusedFor(NoFolderKnown, asked)
      if workspace.len > 0:
        if real.len == 0: return refusedFor(NotAFolder, workspace)
        let v = await judged(real, kind, ofStart = false)
        if not v.allowed: return StartAnswer(grant: sgRefused, verdict: v)
      if start.len == 0: return refusedFor(StartFolderMissing, asked)
      for beside in besides:
        if beside.real.len == 0:
          return refusedFor(StartFolderMissing, beside.asked)
        if beside.real != start:
          let v = await judged(beside.real, kind, ofStart = true)
          if not v.allowed: return StartAnswer(grant: sgRefused, verdict: v)
      let v = await judged(start, kind, ofStart = true)
      if not v.allowed: return StartAnswer(grant: sgRefused, verdict: v)
      return StartAnswer(grant: sgTrusted, verdict: v, folder: start)
    except:
      let problem = getCurrentExceptionMsg()
      errorPrint "ct host: workspace trust: the question failed: ", problem
      return StartAnswer(grant: sgRefused,
        verdict: StartVerdict(reason: Unreadable, detail: problem &
          aboutFolder(command.cwd)))

  proc askToStartMain*(kind: StartKind; command: StartCommand):
      Future[StartAnswer] =
    askToStart(mainWindow, kind, command)

  proc endOnWithdrawal*(window: JsObject; name: string; stop: proc()) =
    ## `ct host` does not watch for a withdrawal: each start asks afresh.
    discard

  proc forgetStart*(window: JsObject; name: string; stop: proc()) =
    discard

when defined(ctIndex) and not defined(server):
  type
    WindowTrust = ref object
      ## One project window's workspace and what is known about its trust.
      window: JsObject
      folder: string
      view: TrustView
      dialog: JsObject           ## the dialog's window, or nil
      guard: DialogGuard
      asking: TrustView          ## what the open question is about, as the page shows it
      declining: string          ## the folder a "not now" on its way is about:
                                 ## no new dialog for it meanwhile
      closing: bool              ## the project window closes: no "not now"
      asked: int                 ## asks started, numbered
      taken: int                 ## the number of the ask whose answer `view` is
      known: string              ## the identity of the folder at the path, once read
      offer: RunOnceOffer        ## a start waiting on the open question, or nil
      running: seq[tuple[name: string, stop: proc()]]
        ## How to end each start that trust let run, one entry per start,
        ## with the caller's name for it: a withdrawal ends them (§2.5).

    RunOnceOffer = ref object
      ## A start that asked, and the question that offers to run it once.
      question: int
      command: StartCommand
      settle: proc(ranOnce: bool)

  var
    windows = initTable[int, WindowTrust]()
      ## By the project window's id.
    thisWindowOnly = initTable[string, seq[int]]()
      ## Trust given on a volume that keeps none (§2.7), by folder identity:
      ## the windows open on it. It ends with the last of them.
    questions = 0
    dialogSessionReady = false
    ipcReady = false
    ledgerWatch: JsObject
    ledgerWatched = ""
      ## Which folder the watch is on (`folderKey`): one removed and made
      ## again is another folder, and the old watch hears nothing of it.
    ledgerBusy = false
      ## One ledger write of this process at a time (`takeLedgerTurn`).
    reoffer: proc(w: WindowTrust)
      ## `offerWorkspaceTrust` for a window already known; set below it.

  proc nowMs(): float {.importjs: "Date.now()".}
  proc dirExists(path: cstring): bool {.importjs:
    "(((p) => { try { return require('fs').statSync(p).isDirectory(); } catch (e) { return false; } })(#))".}
  proc fromMainFrame(event: JsObject): bool {.importjs: """
    ((event) => {
      try {
        const frame = event.senderFrame, main = event.sender.mainFrame;
        return !!frame && !!main && frame.processId === main.processId &&
          frame.routingId === main.routingId;
      } catch (e) { return false; }
    })(#)""".}

  var trustPublicDir* = codetracerExeDir & "/public"
    ## Where the dialog's files are: the application's own `public/`.

  proc dialogDir(): string = trustPublicDir & "/trust"

  proc effective(w: WindowTrust): TrustView =
    ## The window's trust: the stored decision, or trust given for this
    ## window on a volume that keeps none, while the folder is the same.
    result = w.view
    if result.state == tsRestricted and result.unkept and
        w.window.id.to(int) in thisWindowOnly.getOrDefault(result.identity):
      result.state = tsTrusted
      result.folder = result.workspace

  proc windowTrust*(window: JsObject): TrustView =
    ## What the gates of a window ask (piece 4). A window that was never asked
    ## about is restricted.
    let id = window.id.to(int)
    if id in windows: effective(windows[id]) else: unread("not asked yet")

  proc forgetWindowOnly(id: int) =
    for identity in toSeq(thisWindowOnly.keys):
      thisWindowOnly[identity].keepItIf(it != id)
      if thisWindowOnly[identity].len == 0: thisWindowOnly.del identity

  proc holdWindowOnly(w: WindowTrust) =
    ## This window holds the trust given for its folder on a volume that keeps
    ## none (§2.7), with the other windows open on it.
    let id = w.window.id.to(int)
    if id notin thisWindowOnly.getOrDefault(w.view.identity):
      thisWindowOnly.mgetOrPut(w.view.identity, @[]).add id

  proc settleOffer(w: WindowTrust; ranOnce: bool; question = 0) =
    ## The start waiting on the question (`question`, or any) learns how it
    ## ended. Each start learns it once.
    if not w.offer.isNil and (question == 0 or w.offer.question == question):
      let o = w.offer
      w.offer = nil
      o.settle(ranOnce)

  proc closeDialog(w: WindowTrust; settle = true) =
    ## Close the dialog without an answer: nothing is recorded, and a start
    ## waiting on it does not run once (`settle`).
    if settle: settleOffer(w, false)
    if not w.dialog.isNil:
      let d = w.dialog
      w.dialog = nil
      w.guard.answered = true
      if not d.isDestroyed().to(bool): d.destroy()

  proc ask(w: WindowTrust): Future[bool] {.async.} =
    ## Ask `ct` about the window's folder again. Answers can come back out of
    ## order: one is taken unless a newer one was taken already, so a late
    ## answer never replaces a newer one, and no ask cancels another: each
    ## caller goes on with the newest answer known. False when the window
    ## moved to another folder or began to close meanwhile.
    inc w.asked
    let mine = w.asked
    let folder = w.folder
    let view = await askTrust(folder)
    if folder != w.folder or w.closing: return false
    if mine <= w.taken: return true
    w.taken = mine
    w.view = view
    # An answer that could not be had says nothing about which folder is
    # there: the window is restricted meanwhile, and what was given for it
    # stays for the next answer.
    if view.state == tsUnread: return true
    let replaced = w.known.len > 0 and view.identity != w.known
    w.known = view.identity
    if not replaced and view.unkept and
        thisWindowOnly.getOrDefault(view.identity).len > 0:
      # Trust given in another window on this folder that is still open:
      # this window holds it too, until the last of them closes.
      holdWindowOnly(w)
    if w.running.len > 0 and (replaced or effective(w).state != tsTrusted):
      # Withdrawn, or another folder at the path: what trust let run ends at
      # once (§2.5). An answer that could not be read ends nothing (above):
      # the next one that can be read decides.
      let running = w.running
      w.running = @[]
      for (name, stop) in running:
        infoPrint "index: workspace trust: ending ", name, ": no longer trusted"
        try: stop()
        except: warnPrint "index: workspace trust: could not end ", name
    if replaced:
      # Another folder now lies at this path: what was given for the old one
      # does not carry over, a question about the old one is over, and the
      # new one is asked about by itself.
      forgetWindowOnly(w.window.id.to(int))
      closeDialog(w)
      if not reoffer.isNil: reoffer(w)
    elif not w.dialog.isNil and
        ((view.answered and w.offer.isNil) or effective(w).state == tsTrusted):
      # Decided elsewhere (another window, `ct trust`): the question is
      # over, and closing it records nothing. A question a start opened
      # stays open after "not now": it offers to run the start once.
      closeDialog(w)
    return true

  proc watchLedger(path: string)

  proc refresh(w: WindowTrust) {.async.} =
    ## Ask again: at focus, and when the ledger changed. A watch that was
    ## dropped is set up again from the answer.
    if await w.ask(): watchLedger(w.view.ledger)

  proc folderKey(path: cstring): cstring {.importjs: """(function (p) {
    try { var s = require('fs').statSync(p, { bigint: true });
          return s.dev + ':' + s.ino + ':' + s.birthtimeNs; }
    catch (e) { return ''; } })(#)""".}

  proc dropLedgerWatch() =
    if not ledgerWatch.isNil:
      discard ledgerWatch.close()
    ledgerWatch = nil
    ledgerWatched = ""

  proc watchLedger(path: string) =
    ## The fast way to notice a decision of another process. It can miss one
    ## (the file replaced, its folder not there yet), so every window asks
    ## again when it gets the focus as well, and each answer checks that the
    ## watch is still on the ledger's folder.
    if path.len == 0: return
    let dir = path.parentDir
    let key = $folderKey(cstring(dir))
    if not ledgerWatch.isNil:
      if key.len > 0 and key == ledgerWatched: return
      # On Linux and macOS a watched folder that is removed or moved rarely
      # ends the watch with an error: it only stops reporting.
      warnPrint "index: the trust ledger's folder changed; watching it again"
      dropLedgerWatch()
    if key.len == 0 or not dirExists(cstring(dir)): return
    try:
      ledgerWatch = fs.toJs.watch(cstring(dir), proc() =
        for w in toSeq(windows.values): discard refresh(w))
      ledgerWatched = key
      # The folder removed or moved ends the watch (an error on Windows): ask
      # at focus until the next window sets it up again. A late error of a
      # watch already replaced is about nothing watched now.
      let mine = ledgerWatch
      ledgerWatch.on(cstring"error", proc(e: JsObject) =
        warnPrint "index: the trust ledger is no longer watched"
        if ledgerWatch == mine: dropLedgerWatch())
    except:
      warnPrint "index: the trust ledger cannot be watched; asking at focus only"

  proc pause(ms: int): Future[void] {.importjs:
    "(new Promise((done) => setTimeout(done, #)))".}

  proc takeLedgerTurn() {.async.} =
    ## Wait until no other decision of this process is being recorded, then
    ## hold the turn. The ledger's last row wins, so two windows answering at
    ## once must not interleave: a "not now" holds the turn from its re-ask
    ## to its record, and a trust given meanwhile lands after it. Every `ct`
    ## run has a time limit, so a turn ends.
    while ledgerBusy: await pause(20)
    ledgerBusy = true

  proc accept(w: WindowTrust; choice: TrustChoice; level: int;
              identity: string; shown = "") {.async.} =
    ## Record the answer to the question about the folder `identity`.
    ## `shown` is the folder the dialog showed for the choice: a newer answer
    ## that offers another folder at that place is not answered by it.
    var holding = false
    # False while the click has neither been recorded nor answered by a new
    # dialog: a click that comes to nothing offers the question again, once
    # no "not now" holds it back any more.
    var settled = false
    try:
      if choice == tcNotNow:
        # A close or Escape can come after the folder was decided in another
        # window: ask first, and record nothing when it is no longer open, or
        # when the project window closes meanwhile.
        w.declining = identity
        await takeLedgerTurn()
        holding = true
        if not await w.ask(): return
        # A re-ask that failed cannot tell whether trust was given meanwhile:
        # recording "not now" could replace it (the last row wins), so
        # nothing is recorded and the next opening asks again.
        if w.view.answered or effective(w).state == tsTrusted:
          settled = true
          return
      elif not w.view.unkept:
        # The turn can take seconds behind another window's "not now": what
        # is recorded is checked against the answer known after it.
        await takeLedgerTurn()
        holding = true
      if w.view.identity != identity:
        # Another folder lies at the path now: the answer was not about it.
        warnPrint "index: the folder changed while the trust dialog was open"
        return
      let folder = w.view.chosenFolder(choice, level)
      if folder.len == 0 or
          (choice != tcNotNow and shown.len > 0 and folder != shown):
        # The folders offered changed since the dialog showed them: the
        # click was about another folder, so nothing is recorded and the
        # question is asked again with what holds now.
        warnPrint "index: the folders the trust dialog offered changed; asking again"
        return
      if w.view.unkept:
        # Nothing is stored for this volume: trust lasts while windows on
        # this folder are open, and "not now" is not remembered.
        if choice != tcNotNow:
          # Every window open on this folder holds it, until the last closes.
          for other in toSeq(windows.values):
            if other.view.identity == w.view.identity and not other.closing:
              holdWindowOnly(other)
              if other != w: closeDialog(other)
        settled = true
      else:
        if not holding:
          await takeLedgerTurn()
          holding = true
        let recorded = await recordChoice(trustCt, choice, folder)
        ledgerBusy = false
        holding = false
        settled = true
        if recorded: await refresh(w)
    finally:
      if w.declining == identity: w.declining = ""
      if holding: ledgerBusy = false
      if not settled and not w.closing and not reoffer.isNil: reoffer(w)
    infoPrint "index: workspace trust: ", $effective(w).state

  proc acceptThenSettle(w: WindowTrust; choice: TrustChoice; level: int;
                        identity: string; question: int;
                        shown = "") {.async.} =
    ## Record the answer, then let a start waiting on that question ask again
    ## (`askToStart`): trust given now lets it run.
    try:
      await accept(w, choice, level, identity, shown)
    finally:
      settleOffer(w, false, question)

  proc ensureDialogSession() =
    if dialogSessionReady: return
    dialogSessionReady = true
    let session = electron.session.fromPartition(cstring(DialogPartition))
    session.webRequest.onBeforeRequest(proc(details: JsObject; answer: JsObject) =
      let url = details.url.to(cstring)
      let allowed = dialogMayLoad(trustPublicDir, url)
      if not allowed: warnPrint "index: the trust dialog may not load that"
      discard answer.toJs.call(jsUndefined, js{"cancel": not allowed}))
    session.setPermissionRequestHandler(
      proc(c: JsObject; p: cstring; answer: proc(granted: bool); d: JsObject) =
        answer(false))
    session.setPermissionCheckHandler(
      proc(c: JsObject; p, o: cstring; d: JsObject): bool = false)

  proc parseJsonToJs(text: string): JsObject =
    proc parse(t: cstring): JsObject {.importjs: "JSON.parse(#)".}
    parse(cstring(text))

  proc dialogOf(event: JsObject): WindowTrust =
    let sender = event.sender.id.to(int)
    for w in windows.values:
      if not w.dialog.isNil and w.guard.contentsId == sender: return w

  proc ensureIpc() =
    if ipcReady: return
    ipcReady = true
    electron.ipcMain.handle(cstring(QuestionChannel), proc(event: JsObject): JsObject =
      let w = dialogOf(event)
      if w.isNil or not fromMainFrame(event): return jsNull
      let offered = not w.offer.isNil and w.offer.question == w.guard.question
      parseJsonToJs($questionFor(w.asking, w.guard.question,
        if offered: shownCommand(w.offer.command) else: nil)))
    electron.ipcMain.on(cstring(AnswerChannel), proc(event, answer: JsObject) =
      let w = dialogOf(event)
      if w.isNil: return
      proc field(a: JsObject; name: cstring): JsObject {.importjs:
        "((a, n) => (a !== null && typeof a === 'object' ? a[n] : undefined))(#, #)".}
      proc isInt(v: JsObject): bool {.importjs: "Number.isInteger(#)".}
      proc isText(v: JsObject): bool {.importjs: "(typeof # === 'string')".}
      let q = answer.field("question")
      let identity = answer.field("identity")
      let choiceText = answer.field("choice")
      let level = answer.field("level")
      if not (q.isInt and identity.isText and choiceText.isText and level.isInt):
        return
      if $choiceText.to(cstring) == RunOnceChoice:
        # Run the start that asked, once, for the folder that was shown;
        # nothing is recorded.
        if w.offer.isNil or w.offer.question != q.to(int): return
        if not w.guard.mayAccept(nowMs(), event.sender.id.to(int),
            fromMainFrame(event), q.to(int), $identity.to(cstring)):
          return
        if w.view.identity != w.guard.identity: return
        let o = w.offer
        w.offer = nil
        closeDialog(w)
        o.settle(true)
        return
      var choice: TrustChoice
      case $choiceText.to(cstring)
      of $tcThisFolder: choice = tcThisFolder
      of $tcFolderAbove: choice = tcFolderAbove
      of $tcNotNow: choice = tcNotNow
      else: return
      if not w.guard.mayAccept(nowMs(), event.sender.id.to(int),
          fromMainFrame(event), q.to(int), $identity.to(cstring)):
        return
      # A choice the dialog did not offer (a refused level, one that is not
      # there) is no answer: the question stays open.
      let shown = w.asking.chosenFolder(choice, level.to(int))
      if shown.len == 0:
        return
      # The newest answer is about the folder asked about: a replaced one
      # ended the question already (`ask`).
      if w.view.identity != w.guard.identity: return
      let asked = w.guard.identity
      let question = w.guard.question
      closeDialog(w, settle = false)
      discard acceptThenSettle(w, choice, level.to(int), asked, question, shown))

  proc openDialog(w: WindowTrust; offer: RunOnceOffer = nil) =
    ## Offer the dialog, without taking the focus (§2.3). With `offer`, it
    ## also offers to run that start once.
    ensureDialogSession()
    ensureIpc()
    inc questions
    if not offer.isNil:
      offer.question = questions
      w.offer = offer
    let dialog = jsnew electron.BrowserWindow(js{
      "title": cstring(DialogTitle), "width": 560,
      "height": (if offer.isNil: 420 else: 560),
      "show": false, "parent": w.window, "modal": false,
      "resizable": false, "minimizable": false, "maximizable": false,
      "fullscreenable": false, "focusable": true,
      "webPreferences": js{
        "sandbox": true, "contextIsolation": true, "nodeIntegration": false,
        "nodeIntegrationInSubFrames": false, "webviewTag": false,
        "devTools": false, "spellcheck": false, "navigateOnDragDrop": false,
        "partition": cstring(DialogPartition),
        "preload": cstring(dialogDir() & "/preload.js")}})
    w.dialog = dialog
    let contents = dialog.webContents
    w.guard = startGuard(questions, w.view.identity, contents.id.to(int), nowMs())
    w.asking = w.view
    contents.setWindowOpenHandler(proc(d: JsObject): JsObject =
      js{"action": cstring"deny"})
    contents.on(cstring"will-navigate", proc(e: JsObject) = e.preventDefault())
    contents.on(cstring"devtools-opened", proc() = contents.closeDevTools())
    # A key in the quiet second starts it again, counted here.
    contents.on(cstring"before-input-event", proc(e, input: JsObject) =
      w.guard.keyPressed(nowMs()))
    for event in ["show", "focus", "move", "moved", "restore", "resize"]:
      dialog.on(cstring(event), proc() = w.guard.rearm(nowMs()))
    dialog.once(cstring"ready-to-show", proc() =
      w.guard.rearm(nowMs())
      dialog.showInactive())
    let question = questions
    dialog.on(cstring"closed", proc() =
      # Escape and closing are "not now" (§2.2), unless the project window
      # closes, an answer was given or the question was closed by us. A
      # late event of an earlier dialog is about nothing open now.
      if w.guard.question != question: return
      let answered = w.guard.answered
      w.guard.answered = true
      if w.dialog == dialog: w.dialog = nil
      # Electron can close a window's children before the window's own
      # `closed` comes: "not now" asks `ct` first, and records nothing when
      # the project window began to close meanwhile (`ask`).
      if not answered and not w.closing:
        discard acceptThenSettle(w, tcNotNow, 0, w.guard.identity, question)
      elif w.closing:
        settleOffer(w, false, question))
    discard dialog.loadFile(cstring(dialogDir() & "/dialog.html"))

  proc openDialogFor(w: WindowTrust; offer: RunOnceOffer) = openDialog(w, offer)

  proc mayStart*(window: JsObject; kind: StartKind): Future[StartVerdict] {.
      async.} =
    ## MAY A PROGRAM THE PROJECT CHOSE START FOR THIS WINDOW NOW. Every start
    ## asks, and `ct` is asked afresh each time: a decision taken or taken back
    ## in another process counts though no watch saw it, and another folder
    ## put at the path starts nothing, whatever was decided about the old one.
    ## The verdict is `verdictOf`'s, as in every front end.
    let id = window.id.to(int)
    if id notin windows:
      # Never asked about: restricted.
      return StartVerdict(reason: Restricted, mayRunOnce: offersRunOnce(kind))
    let w = windows[id]
    let decided = w.known
    if not await w.ask():
      # The window moved to another folder, or closes.
      return StartVerdict(replaced: true, reason: FolderReplaced)
    let v = w.view
    if v.state == tsUnread:
      # The question failed: `ct` could not be started, failed, did not
      # answer in time, or its answer could not be read.
      # Nothing to run once: no folder is known that "Run this once" would
      # be for.
      let unread = StartVerdict(reason: Unreadable, detail: v.problem &
        (if w.folder.len > 0: ", about " & w.folder else: ""))
      infoPrint "index: workspace trust: no ", $kind, ": ", unread.reason,
        ": ", unread.detail
      return unread
    let facts = StartFacts(workspace: v.workspace, identityNow: v.identity,
      trusted: v.state == tsTrusted, unkept: v.unkept)
    let held = v.unkept and id in thisWindowOnly.getOrDefault(v.identity)
    # In an async proc `result` is the promise: the verdict is returned.
    let verdict = verdictOf(facts, decided, kind, held)
    if not verdict.allowed:
      infoPrint "index: workspace trust: no ", $kind, ": ", verdict.reason
    return verdict

  proc realFolder(path: cstring): cstring {.importjs: """(function (p) {
      // `native`, as `realDir`: a `..` after a link goes where the link leads.
      try { return require('fs').realpathSync.native(p); } catch (e) { return ''; } })(#)""".}

  proc trustReaches(window: JsObject; kind: StartKind; folder: string;
                    verdict: StartVerdict): Future[StartAnswer] {.async.} =
    ## A start the window's trust lets run, in `folder`. Trust does not cover
    ## what reaches beyond the workspace (§2.1): a folder outside it is judged
    ## by its own decision, with no dialog and nothing to run once.
    var trusted = StartAnswer(grant: sgTrusted, verdict: verdict)
    # No folder named: it runs in the main process's own, which the project
    # did not choose; only a folder the project names can reach beyond it.
    if folder.len == 0: return trusted
    let workspace = windowTrust(window).workspace
    let real = $realFolder(cstring(folder))
    trusted.folder = real  # what was judged is where it runs
    if real.len > 0 and withinFolder(real, workspace): return trusted
    let there = await askTrust(if real.len > 0: real else: folder)
    if there.state == tsTrusted and there.workspace.len > 0 and
        withinFolder(real, there.workspace):
      return trusted
    infoPrint "index: workspace trust: no ", $kind, ": ", BeyondWorkspace,
      ": ", folder
    return StartAnswer(grant: sgRefused, verdict: StartVerdict(
      reason: BeyondWorkspace,
      lift: trustCommandLine(if real.len > 0: real else: folder)))

  proc askToStartOrFail(window: JsObject; kind: StartKind;
                        command: StartCommand): Future[StartAnswer] {.async.} =
    ## MAY THIS START RUN NOW, asking the user where they can still say yes:
    ## a task, the build command or a recording that the verdict refuses opens
    ## the dialog, which offers "Run this once" with the exact command (§2.3).
    ## A second start asks again. The caller starts in the continuation of
    ## this answer, with nothing awaited in between.
    # In an async proc `result` is the promise: every exit returns `answer`.
    let verdict = await mayStart(window, kind)
    var answer = StartAnswer(grant: sgRefused, verdict: verdict)
    if verdict.allowed:
      return await trustReaches(window, kind, command.cwd, verdict)
    # "Run this once" shows the exact environment changes, or is not offered.
    if not verdict.mayRunOnce or command.envHidden: return answer
    let id = window.id.to(int)
    if id notin windows: return answer
    let w = windows[id]
    if w.closing or
        (w.declining.len > 0 and w.declining == w.view.identity): return answer
    let shown = w.view.identity
    var settled: proc(ranOnce: bool)
    var asShown = command  # the folder it runs in, also when the caller names none
    asShown.cwd = startFolder(command.cwd)
    for other in asShown.also.mitems: other.cwd = startFolder(other.cwd)
    let outcome = newPromise(proc(resolve: proc(ranOnce: bool)) =
      settled = resolve)
    closeDialog(w)  # an open question, and an older start's, end unanswered
    openDialogFor(w, RunOnceOffer(command: asShown, settle: settled))
    if await outcome:
      # Once, for the folder that was shown: not for another one put at the
      # path meanwhile, nor after the window began to close.
      if shown.len > 0 and (await w.ask()) and w.view.identity == shown:
        answer.grant = sgOnce
      else:
        answer.verdict = StartVerdict(replaced: true, reason: FolderReplaced)
      return answer
    # Answered otherwise: trust given now counts, "not now" does not.
    answer.verdict = await mayStart(window, kind)
    if answer.verdict.allowed:
      return await trustReaches(window, kind, command.cwd, answer.verdict)
    return answer

  proc askToStart*(window: JsObject; kind: StartKind;
                   command: StartCommand): Future[StartAnswer] {.async.} =
    ## `askToStartOrFail`, never failing: a question that fails starts
    ## nothing, and its caller is answered, so that no pane waits for ever.
    try:
      return await askToStartOrFail(window, kind, command)
    except:
      let problem = getCurrentExceptionMsg()
      errorPrint "index: workspace trust: the question failed: ", problem
      return StartAnswer(grant: sgRefused,
        verdict: StartVerdict(reason: Unreadable, detail: problem &
          aboutFolder(command.cwd)))

  proc askToStartMain*(kind: StartKind; command: StartCommand):
      Future[StartAnswer] =
    ## `askToStart` for the desktop's main window.
    askToStart(mainWindow, kind, command)

  proc endOnWithdrawal*(window: JsObject; name: string; stop: proc()) =
    ## A start that trust let run (`sgTrusted`), and how to end it: when the
    ## window's trust is withdrawn, or another folder lies at its path, it
    ## ends (§2.5). Each start has its own entry, whatever its `name`; the
    ## caller forgets it when it ends (`forgetStart`).
    let id = window.id.to(int)
    if id in windows: windows[id].running.add (name, stop)

  proc forgetStart*(window: JsObject; name: string; stop: proc()) =
    ## The start registered as `name` with `stop` has ended: a withdrawal no
    ## longer ends anything for it. Other starts, under any name, stay.
    let id = window.id.to(int)
    if id in windows:
      let w = windows[id]
      for i in countdown(w.running.high, 0):
        if w.running[i].name == name and w.running[i].stop == stop:
          w.running.delete i

  proc offerWorkspaceTrust*(window: JsObject; folder: string) {.async.} =
    ## Ask about the workspace a window opened, and offer the dialog when no
    ## decision covers it and "not now" was not said. The window is usable and
    ## restricted meanwhile. One dialog per workspace window.
    let id = window.id.to(int)
    var w = windows.getOrDefault(id)
    if w.isNil:
      w = WindowTrust(window: window, view: unread("not asked yet"),
                      running: @[])
      windows[id] = w
      window.on(cstring"focus", proc() = discard refresh(w))
      window.on(cstring"closed", proc() =
        w.closing = true
        closeDialog(w)
        forgetWindowOnly(id)
        windows.del id)
    elif w.folder != folder:
      closeDialog(w)
      forgetWindowOnly(id)
      # Nothing of the old folder holds for the new one while it is asked
      # about, and no answer about the old one is taken.
      w.known = ""
      w.view = unread("not asked yet")
      w.taken = w.asked
    w.folder = folder
    if not await w.ask(): return
    watchLedger(w.view.ledger)
    let now = effective(w)
    infoPrint "index: workspace trust: ", $now.state
    if now.state == tsRestricted and not w.view.answered and
        w.view.levels.len > 0 and w.dialog.isNil and not w.closing and
        w.declining != w.view.identity:
      openDialog(w)

  reoffer = proc(w: WindowTrust) =
    discard offerWorkspaceTrust(w.window, w.folder)
