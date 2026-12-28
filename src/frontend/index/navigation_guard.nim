## index/navigation_guard.nim — a page never leaves the application's window,
## and nothing opens outside it without the user's yes.
##
## A window of CodeTracer shows CodeTracer's own page and no other. Links also
## stand in text it only displays — a hover a language server wrote, a recorded
## program's output, a conversation — so whether one opens is the user's
## decision, taken with the address in view.
##
## The guard holds for EVERY web contents the process creates, now or later,
## because it is installed on the app's `web-contents-created` event
## (https://www.electronjs.org/docs/latest/tutorial/security, points 13 to 15):
##
##   * a window the page asks for (`window.open`, `target="_blank"`, a link in
##     Monaco) is not created;
##   * a navigation, or a redirect, to anything but the page the window already
##     shows is stopped; a frame inside the page shows only what the page wrote
##     into it. The page may reload itself;
##   * where the address the page wanted is `http`, `https` or `mailto`, the
##     user is asked, with the whole address on show, and on their yes the
##     system's browser or mail program opens it. A mail link keeps only its
##     recipients. An address of any other scheme does not open;
##   * a `<webview>` is not attached, and nothing is downloaded: the
##     application writes its files itself;
##   * `about:blank`, which Electron does not ask about, is answered with the
##     application's page again;
##   * every permission a page can ask for is refused, except writing to the
##     clipboard, which the panes' "copy" buttons need, and that for our own
##     page only. Chromium's hand-over of a scheme it does not know is such
##     a permission (`openExternal`). Copying and pasting with the keys, and the
##     application's own menus, ask for none.
##
## A page the main process loads itself (`loadURL`) is not asked about; where a
## server then redirects it is.
##
## An address that leads nowhere outside the page is no concern of this module;
## which addresses become links is decided where links are drawn. Links the
## application builds itself are opened by `viewmodel/host/desktop_electron.nim`;
## every other link goes through `window.open`.
##
## `ct host` serves the same page to an ordinary browser, where the browser's
## own rules hold and none of this runs.

import std/[asyncjs, jsffi, strutils]
import ../lib/jslib
import ./electron_vars
import ../../common/ct_logging

type
  LinkAnswer* = enum
    ## What becomes of an address the page wants opened outside itself.
    laAsk = "ask"        ## the user decides; the system's program opens it
    laRefuse = "refuse"

const
  MaxShownAddress* = 1000
    ## The longest address, in characters, the question can show whole. A
    ## longer one is refused: a user cannot agree to what they cannot see.
  ShownLine* = 80
    ## An address is shown in lines of this many characters: a message box may
    ## cut off a word that is wider than itself.
  OpenButton* = 0
  CancelButton* = 1

proc parseUrl(address: cstring): JsObject {.importjs: """
((a) => { try { return new URL(a); } catch (e) { return null; } })(#)""".}
  ## The address as the browser will read it, or null
  ## (https://url.spec.whatwg.org/).

proc hostOf*(address: cstring): cstring =
  ## The site an address leads to, without a user name put before it
  ## (`https://trusted.example@other.example/` leads to `other.example`). A
  ## mail link has none.
  let url = parseUrl(address)
  if url.isNull: cstring"" else: url.host.to(cstring)

proc decoded(text: cstring): cstring {.importjs: """
((t) => { try { return decodeURIComponent(t); } catch (e) { return ''; } })(#)""".}

func isPlainRecipient(text: string): bool =
  ## One ordinary mail address: what a mail program, and the scripts that start
  ## one, read exactly as the user does.
  let at = text.find('@')
  at > 0 and at < text.high and
    text[0 ..< at].allCharsInSet(Letters + Digits + {'.', '_', '+', '-'}) and
    text[at + 1 .. ^1].allCharsInSet(Letters + Digits + {'.', '-'})

proc recipientsOf*(address: cstring): seq[string] =
  ## Whom a mail link (`mailto:`, RFC 6068) writes to; nobody when it is no
  ## mail link, or when any part of its list is not an ordinary mail address.
  let url = parseUrl(address)
  if url.isNull or url.protocol.to(cstring) != cstring"mailto:" or
      url.host.to(cstring).len > 0 or url.hash.to(cstring).len > 0:
    return @[]
  for one in ($url.pathname.to(cstring)).split(','):
    let recipient = $decoded(cstring(one))
    if not recipient.isPlainRecipient:
      return @[]
    result.add recipient

proc openedAddress*(address: cstring): cstring =
  ## The address that is shown and opened: a web address as the browser reads
  ## it, and for a mail link a new one that holds its recipients alone. A
  ## subject, a text or anything else a link may carry for the mail program
  ## (https://www.rfc-editor.org/rfc/rfc6068#section-2) is left out. Empty for
  ## any other address.
  let url = parseUrl(address)
  if url.isNull:
    return cstring""
  let scheme = url.protocol.to(cstring)
  if scheme == cstring"mailto:":
    let recipients = recipientsOf(address)
    if recipients.len == 0: cstring"" else: cstring("mailto:" & recipients.join(","))
  elif (scheme == cstring"http:" or scheme == cstring"https:") and
      url.host.to(cstring).len > 0:
    url.href.to(cstring)
  else:
    cstring""

proc inLines*(text: cstring): cstring =
  ## `text` in lines of `ShownLine` characters.
  let whole = $text
  var lines: seq[string]
  var i = 0
  while i < whole.len:
    lines.add whole[i ..< min(i + ShownLine, whole.len)]
    i += ShownLine
  cstring(lines.join("\n"))

proc linkAnswer*(address: cstring): LinkAnswer =
  ## Only a web or mail address the question can show whole is worth asking about.
  let opened = openedAddress(address)
  if opened.len > 0 and opened.len <= MaxShownAddress: laAsk else: laRefuse

proc withoutFragment(url: JsObject): cstring {.importjs: """
((u) => { const c = new URL(u.href); c.hash = ''; return c.href; })(#)""".}

proc staysOnPage*(current, target: cstring): bool =
  ## Whether going from `current` to `target` stays on the application's own
  ## page: a reload, or a place within it. Two pages count for this: ours,
  ## which are files, and the developer tools', which navigate within
  ## themselves.
  let a = parseUrl(current)
  let b = parseUrl(target)
  if a.isNull or b.isNull:
    return false
  let scheme = b.protocol.to(cstring)
  if scheme == cstring"devtools:":
    return a.protocol.to(cstring) == scheme
  scheme == cstring"file:" and withoutFragment(a) == withoutFragment(b)

proc frameMayLoad*(target: cstring): bool =
  ## A frame INSIDE the page may hold what the page itself wrote into it
  ## (`srcdoc`: the Agent Harbor results draw boxes that way) and nothing from
  ## anywhere else. Its links lead nowhere.
  target == cstring"about:srcdoc" or target == cstring"about:blank"

const ClipboardWrite = cstring"clipboard-sanitized-write"
  ## `navigator.clipboard.writeText` (Electron's name for it).

proc mayHave*(permission, page: cstring; ofThePage: bool): bool =
  ## Whether `page` may have `permission`; `ofThePage`: it is the page itself
  ## that asks, not a frame inside it.
  permission == ClipboardWrite and ofThePage and staysOnPage(page, page)

when not defined(server):
  var asking = false
    ## One question at a time: a page that asks for a hundred windows gets one
    ## question, not a hundred.

  proc askThenOpen(contents: JsObject; address: cstring) {.async.} =
    ## Ask the user about an address; have the system open it when they agree. "Cancel" is what Enter, Escape and closing the box choose.
    if asking:
      return
    asking = true
    try:
      let shown = openedAddress(address)
      let recipients = recipientsOf(address)
      let isMail = recipients.len > 0
      let options = js{
        "type": cstring"question",
        "title": cstring"CodeTracer",
        "message": (if isMail: cstring"Open this address in your mail program?"
                    else: cstring"Open this address in your browser?"),
        "detail": cstring((if isMail: "To: " & recipients.join("\nTo: ")
                           else: "Site: " & $hostOf(address)) &
                          "\n\n" & $inLines(shown)),
        "buttons": @[cstring"Open", cstring"Cancel"],
        "defaultId": CancelButton,
        "cancelId": CancelButton,
        "noLink": true
      }
      let window = electron.BrowserWindow.fromWebContents(contents)
      let answer =
        if window.isNull or window.isUndefined:
          await cast[Future[JsObject]](electron.dialog.showMessageBox(options))
        else:
          await cast[Future[JsObject]](electron.dialog.showMessageBox(window, options))
      if answer.response.to(int) == OpenButton:
        discard await cast[Future[JsObject]](electron.shell.openExternal(shown))
    except:
      errorPrint "index: an address could not be opened: ",
                 getCurrentExceptionMsg()
    finally:
      asking = false

  proc answerLink(contents: JsObject; address: cstring) =
    ## The page wanted to leave for `address`: ask, or say in the log that it
    ## was refused. Only the scheme is logged; an address can hold a secret.
    case linkAnswer(address)
    of laAsk:
      discard askThenOpen(contents, address)
    of laRefuse:
      let url = parseUrl(address)
      warnPrint "index: refused to leave the application's page for ",
                (if url.isNull: cstring"something that is no address"
                 else: cstring"a " & url.protocol.to(cstring) & cstring" address")

  proc guardContents(contents: JsObject) =
    contents.setWindowOpenHandler(proc(details: JsObject): JsObject =
      answerLink(contents, details.url.to(cstring))
      js{"action": cstring"deny"})

    # `will-frame-navigate` is raised for the page itself and for every frame
    # in it; `will-redirect` for a server that sends either elsewhere. Here
    # only the page itself gets a question: a frame loads without a click.
    proc stop(details: JsObject) =
      let target = details.url.to(cstring)
      let ofThePage = details.isMainFrame.to(bool)
      if (if ofThePage: staysOnPage(contents.getURL().to(cstring), target)
          else: frameMayLoad(target)):
        return
      details.preventDefault()
      if ofThePage:
        answerLink(contents, target)

    # `about:blank` replaces the page without a request, so `stop` is never
    # asked about it. The page is loaded again.
    var home = cstring""
    contents.on(cstring"did-navigate", proc(event: JsObject; url: cstring) =
      if staysOnPage(url, url):
        home = url
      elif home.len > 0 and url.toJs.startsWith(cstring"about:").to(bool):
        warnPrint "index: the application's page was replaced by an empty one; loading it again"
        discard contents.loadURL(home))

    contents.on(cstring"will-frame-navigate", stop)
    contents.on(cstring"will-redirect", stop)
    contents.on(cstring"will-attach-webview", proc(event: JsObject) =
      event.preventDefault()
      warnPrint "index: refused to attach a <webview>")

    # Electron grants every permission while no handler is set. A page asks in
    # two ways: whether it has one (`check`), and for one (`request`). A check
    # can come from no page at all.
    let session = contents.session
    session.setPermissionCheckHandler(
      proc(asker: JsObject; permission, origin: cstring; details: JsObject): bool =
        not asker.isNull and not asker.isUndefined and
          mayHave(permission, asker.getURL().to(cstring), details.isMainFrame.to(bool)))
    session.setPermissionRequestHandler(
      proc(asker: JsObject; permission: cstring; answer: proc(granted: bool);
           details: JsObject) =
        answer(not asker.isNull and not asker.isUndefined and
               mayHave(permission, asker.getURL().to(cstring),
                       details.isMainFrame.to(bool))))

  proc installNavigationGuard*() =
    ## Guard every web contents created from now on. Called once, before the
    ## first window exists (`index.nim`).
    app.js.on(cstring"web-contents-created",
      proc(event, contents: JsObject) = guardContents(contents))
    app.js.on(cstring"session-created", proc(session: JsObject) =
      session.on(cstring"will-download", proc(event: JsObject) =
        event.preventDefault()
        warnPrint "index: refused a download"))
