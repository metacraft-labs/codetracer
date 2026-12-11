## The browser's Web Locks as `platform/writer_lock.WebLocks`: the lock a tab
## takes a project's writer role under, so that of two tabs opening a project
## at the same moment exactly one becomes the writer.
##
## Browser code, and testable under node for the reason `opfs_volume.nim` is:
## every call reads `navigator.locks` from the global object when it is made,
## so `tests/unit/test_web_locks.nim` installs a fake lock manager there and
## drives this module's real code paths.
##
## ## How a Web Lock is held, which is not how most locks are
##
## `navigator.locks.request(name, options, callback)`
## (https://w3c.github.io/web-locks/#api-lock-manager-request) grants the lock
## by calling `callback`, and keeps it held until the promise `callback`
## returned settles. So "held until `release`" is a promise made in the
## callback and resolved by `release`; its resolver is kept per lock name in
## the instance's `held` map.
##
## One request answers twice, at different times:
##
## - **the grant**: the callback runs with a lock (granted), or with `null`
##   when `ifAvailable` found the lock held by another context. `request`
##   answers then, and never waits for a held lock to come free.
## - **the end**: `request`'s own promise settles when the lock goes — it
##   resolves after `release`, and REJECTS with `AbortError` when another
##   context stole it. That rejection is the expected end of a stolen lock,
##   not a failure; it is where the held entry is dropped, so a later
##   `release` from the tab that lost the lock gives back nothing, and in
##   particular not the lock its stealer now holds.
##
## Each request carries its own token, so one request's end cannot drop a
## later request's entry: a tab that takes over a project whose lock it already
## holds steals it from itself, and is granted the new lock while the old one
## is still ending.

when not defined(js):
  {.error: "web_locks.nim binds the browser's navigator.locks; native " &
           "builds take the writer role under platform/writer_lock's " &
           "process mutex".}

import std/[jsffi, asyncjs]

import ../platform/outcome
import ../platform/writer_lock

export writer_lock

proc jsHasWebLocks(): bool =
  var available = false
  {.emit: """
  try {
    `available` = (typeof navigator !== 'undefined') && navigator !== null &&
                  !!navigator.locks &&
                  (typeof navigator.locks.request === 'function');
  } catch (e) {
    `available` = false;
  }
  """.}
  available

proc jsNewHeldMap(): JsObject {.importjs: "(new Map())".}

proc jsRequest(held: JsObject; name: cstring; steal: bool): Future[JsObject]
  {.importjs: """
(function (held, name, steal) {
  return new Promise(function (answer) {
    var answered = false;
    var reply = function (value) {
      if (!answered) { answered = true; answer(value); }
    };
    var failure = function (e) {
      return {ok: false, kind: String((e && e.name) || 'Error'),
              message: String((e && e.message) || e)};
    };
    var token = {};
    var dropOwnEntry = function () {
      var entry = held.get(name);
      if (entry && entry.token === token) { held.delete(name); }
    };
    var options = steal ? {mode: 'exclusive', steal: true}
                        : {mode: 'exclusive', ifAvailable: true};
    var ended;
    try {
      ended = navigator.locks.request(name, options, function (lock) {
        if (lock === null) {
          reply({ok: true, granted: false});
          return undefined;
        }
        return new Promise(function (release) {
          held.set(name, {token: token, release: release});
          reply({ok: true, granted: true});
        });
      });
    } catch (e) {
      reply(failure(e));
      return;
    }
    Promise.resolve(ended).then(function () {
      dropOwnEntry();
      reply({ok: true, granted: false});
    }, function (e) {
      dropOwnEntry();
      reply(failure(e));
    });
  });
})(#, #, #)""".}
  ## Answers `{ok, granted}` at the grant, or `{ok: false, kind, message}`
  ## when the request itself failed before any grant. The `reply` after the
  ## end is a no-op for a request that was answered at its grant, which is
  ## every request the browser serves.

proc jsRelease(held: JsObject; name: cstring) {.importjs: """
(function (held, name) {
  var entry = held.get(name);
  if (entry) { held.delete(name); entry.release(); }
})(#, #)""".}

proc lockErrorKind(domName: string): PlatformErrorKind =
  ## The exceptions `request` rejects with before a grant, per the
  ## specification linked above.
  case domName
  of "AbortError": pkCancelled
  of "NotSupportedError": pkNotSupported
  of "SecurityError", "NotAllowedError": pkAccessDenied
  of "TypeError": pkInvalidArgument
  else: pkFailed

proc grantOf(answer: Future[JsObject]; name: string
            ): PlatformFuture[PlatformOutcome[bool]] =
  ## Deliberately NOT `newCompletedFuture`, for the reason
  ## `opfs_volume.settle` gives: the grant is genuinely pending, and stamping
  ## the future settled would deliver an answer the browser has not given.
  newPromise(proc(resolve: proc(value: PlatformOutcome[bool])) =
    discard answer.then(proc(reply: JsObject) =
      var ok = false
      var granted = false
      {.emit: "`ok` = !!`reply`.ok; `granted` = !!`reply`.granted;".}
      if ok:
        resolve(succeeded(granted))
      else:
        var domName: cstring = ""
        var message: cstring = ""
        {.emit: "`domName` = String(`reply`.kind || 'Error'); `message` = String(`reply`.message || '');".}
        resolve(failed[bool](lockErrorKind($domName),
          "the lock " & name & " could not be requested", $message))))

proc newBrowserWebLocks*(): WebLocks =
  ## This tab's Web Locks, or `noWebLocks` when the browser has none — the
  ## store then takes the writer role under its in-process mutex, which
  ## excludes this tab's own sessions and no other tab's.
  if not jsHasWebLocks():
    return noWebLocks("this browser has no Web Locks (navigator.locks)")
  let held = jsNewHeldMap()
  WebLocks(
    available: true,
    description: "the browser's Web Locks (navigator.locks)",
    request: proc(name: string; steal: bool
                 ): PlatformFuture[PlatformOutcome[bool]] =
      grantOf(jsRequest(held, name.cstring, steal), name),
    release: proc(name: string): PlatformFuture[PlatformOutcome[Nothing]] =
      # Resolving the held promise is the release; the browser frees the lock
      # once it sees it settle. Nothing is held under a stolen lock's name.
      jsRelease(held, name.cstring)
      resolvedOk())
