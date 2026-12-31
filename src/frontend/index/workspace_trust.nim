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
import ../../common/[ct_logging, paths, workspace_trust_words]
from ../../common/workspace_trust import ctWorkspaceTrust
export ctWorkspaceTrust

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

func questionFor*(view: TrustView; question: int): JsonNode =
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
     "trust": "Trust", "notNow": NotNowLabel, "levels": levels}

when defined(ctIndex) and not defined(server):
  import ./electron_vars

  type WindowTrust = ref object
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

  proc closeDialog(w: WindowTrust) =
    ## Close the dialog without an answer: nothing is recorded.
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
    if replaced:
      # Another folder now lies at this path: what was given for the old one
      # does not carry over, a question about the old one is over, and the
      # new one is asked about by itself.
      forgetWindowOnly(w.window.id.to(int))
      closeDialog(w)
      if not reoffer.isNil: reoffer(w)
    elif not w.dialog.isNil and
        (view.answered or effective(w).state == tsTrusted):
      # Decided elsewhere (another window, `ct trust`): the question is
      # over, and closing it records nothing.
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
      parseJsonToJs($questionFor(w.asking, w.guard.question)))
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
      closeDialog(w)
      discard accept(w, choice, level.to(int), asked, shown))

  proc openDialog(w: WindowTrust) =
    ## Offer the dialog, without taking the focus (§2.3).
    ensureDialogSession()
    ensureIpc()
    inc questions
    let dialog = jsnew electron.BrowserWindow(js{
      "title": cstring(DialogTitle), "width": 560, "height": 420,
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
        discard accept(w, tcNotNow, 0, w.guard.identity))
    discard dialog.loadFile(cstring(dialogDir() & "/dialog.html"))

  proc offerWorkspaceTrust*(window: JsObject; folder: string) {.async.} =
    ## Ask about the workspace a window opened, and offer the dialog when no
    ## decision covers it and "not now" was not said. The window is usable and
    ## restricted meanwhile. One dialog per workspace window.
    let id = window.id.to(int)
    var w = windows.getOrDefault(id)
    if w.isNil:
      w = WindowTrust(window: window, view: unread("not asked yet"))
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
