## `host/browser_tab.nim`'s `openExternalUrl` against a stubbed `window.open`.
##
## **JS only.** The subject is `{.importjs.}` that calls the browser's
## `window.open`; the C backend has no tab and does not compile this module.
## Discovery puts this file in `vm-unit-js` because it imports `std/jsffi`.
##
## ## The defect
##
## The HTML standard says `window.open` returns `null` whenever the features
## string includes `noopener`, even when the browsing context was created.
## `jsOpenExternal` treated that `null` as "the browser blocked the pop-up",
## so every successful web open was reported as a failure. The stub below
## returns `null` the way a conforming browser does, and the case asserts
## both the outcome and the three arguments: URL, `_blank`, and
## `noopener,noreferrer`. A throw from `window.open` is still a failure.
##
## Nothing in `browser_tab.nim` is replaced. The stub is the platform, which
## is the only absence a browser-API test can avoid.

when not defined(js):
  {.error: "test_browser_tab_open_external.nim drives the browser tab's " &
           "window.open path and runs on the JS backend only".}

import std/[jsffi, strutils, unittest]

import ../../platform/outcome
import ../../host/browser_tab

proc awaitOutcome[T](future: PlatformFuture[PlatformOutcome[T]]
                    ): PlatformOutcome[T] =
  var captured: PlatformOutcome[T]
  var settled = false
  proc onValue(value: PlatformOutcome[T]) =
    captured = value
    settled = true
  proc onFailure(message: string) =
    captured = failed[T](pkTransport, "the future failed", message)
    settled = true
  future.onComplete(onValue, onFailure)
  drainPlatformCallbacks()
  doAssert settled, "a facade future never settled"
  captured

proc installWindowOpenStub(throwing: bool) =
  ## Replaces `window.open` with a recorder. A conforming browser returns
  ## `null` when `noopener` is in the features string; this stub does the
  ## same, so a check that treated `null` as a blocked pop-up cannot pass.
  var shouldThrow = throwing
  {.emit: """
    if (typeof globalThis.window === 'undefined' || globalThis.window === null) {
      globalThis.window = globalThis;
    }
    globalThis.__ctWindowOpenCalls = [];
    globalThis.window.open = function (url, target, features) {
      globalThis.__ctWindowOpenCalls.push([
        String(url),
        target == null ? '' : String(target),
        features == null ? '' : String(features)
      ]);
      if (`shouldThrow`) {
        throw new Error('window.open threw');
      }
      return null;
    };
  """.}

proc windowOpenCallCount(): int =
  {.emit: "`result` = (globalThis.__ctWindowOpenCalls || []).length;".}

proc windowOpenCallArg(index: int; arg: int): string =
  var value: cstring = ""
  {.emit: """
    var row = (globalThis.__ctWindowOpenCalls || [])[`index`];
    `value` = row ? String(row[`arg`] || '') : '';
  """.}
  $value

suite "browser tab openExternalUrl":
  test "window.open returning null with noopener is success, and the arguments keep the protection":
    installWindowOpenStub(throwing = false)
    let bridge = newBrowserTabBridge()
    let outcome = awaitOutcome(
      bridge.openExternalUrl("https://example.test/docs"))
    check outcome.ok
    check windowOpenCallCount() == 1
    check windowOpenCallArg(0, 0) == "https://example.test/docs"
    check windowOpenCallArg(0, 1) == "_blank"
    check windowOpenCallArg(0, 2) == "noopener,noreferrer"

  test "a throw from window.open is still reported as a failure":
    installWindowOpenStub(throwing = true)
    let bridge = newBrowserTabBridge()
    let outcome = awaitOutcome(
      bridge.openExternalUrl("https://example.test/docs"))
    check not outcome.ok
    check outcome.error.kind == pkFailed
    check "window.open threw" in outcome.error.detail
    check windowOpenCallCount() == 1
    check windowOpenCallArg(0, 2) == "noopener,noreferrer"
