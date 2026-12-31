## Runs a project's command without letting it hold up the caller.
##
## The callback always comes, and soon after the command is done:
##
## - A process that the command left behind may keep the command's output open.
##   The callback does not wait for it, and it is not stopped: it may go on
##   printing for as long as this process runs, and what it prints is dropped.
## - A command that runs too long is asked to stop, and killed when it does not.
##   Both reach every process it started, except one that moved itself to a
##   process group of its own.
## - A command that still runs when this process exits is ended the same way.
##   The exit does not wait for it.
## - Output is only for messages. What exceeds the limit is dropped, and the
##   command runs on.

import std/jsffi
import ../../common/tool_lookup_node

type CommandOutcome* = ref object
  timedOut*: bool
  error*: cstring
    ## Why the command could not be started, or `""`.
  stdout*, stderr*: cstring

proc runResolved(command: cstring, args: JsObject, cwd: cstring,
                 timeoutMs, hardKillMs: int, posixShell, taskkill, sleep: cstring,
                 done: proc(outcome: CommandOutcome)) {.importjs: """
  (function (command, args, cwd, timeoutMs, hardKillMs, posixShell, taskkill, sleep, done) {
    var childProcess = require('child_process');
    var posix = process.platform !== 'win32';
    var outcome = {timedOut: false, error: '', stdout: '', stderr: ''};
    var finished = false, limit = null, drain = null, watch = null;
    // On POSIX the command leads a process group of its own.
    var child = childProcess.spawn(command, args, {
      cwd: cwd || undefined, detached: posix, windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe']});
    function finish() {
      if (finished) { return; }
      finished = true;
      process.removeListener('exit', endAtExit);
      clearTimeout(limit); clearTimeout(drain); clearInterval(watch);
      // Closing the output would end a process that was left behind, at the
      // next line it prints. So it is read on, for nothing.
      [child.stdout, child.stderr].forEach(function (stream) {
        if (stream) { stream.resume(); stream.unref(); }
      });
      done(outcome);
    }
    function collect(name) {
      if (!child[name]) { return; }  // the command could not be started
      child[name].setEncoding('utf8');
      child[name].on('error', function () {});
      child[name].on('data', function (text) {
        if (finished) { return; }
        outcome[name] += text.slice(0, 65536 - outcome[name].length);
      });
    }
    function signalAll(signal) {
      if (posix) {
        try { process.kill(-child.pid, signal); } catch (e) {}
      } else {
        childProcess.spawn(taskkill, ['/pid', String(child.pid), '/t', '/f'],
          {windowsHide: true, stdio: 'ignore'}).on('error', function () { child.kill(); });
      }
    }
    function endAtExit() {
      if (child.pid === undefined) { return; }
      signalAll('SIGTERM');
      if (posix) {  // this process is gone before the time is up
        // No `--` before the group: dash and busybox do not take it.
        childProcess.spawn(posixShell, ['-c',
          'n=$$2; while kill -0 "-$$1" 2>/dev/null; do ' +
          'if [ $$n -le 0 ]; then kill -9 "-$$1"; exit; fi; n=$$((n - 1)); "$$3" 0.1 || n=0; done',
          'sh', String(child.pid), String(Math.ceil(hardKillMs / 100)), sleep],
          {detached: true, stdio: 'ignore'});
      }
    }
    function anyAlive() {
      if (!posix) { return child.exitCode === null && child.signalCode === null; }
      try { process.kill(-child.pid, 0); return true; } catch (e) { return e.code === 'EPERM'; }
    }
    process.on('exit', endAtExit);
    collect('stdout'); collect('stderr');
    child.on('error', function (e) { outcome.error = e.message; finish(); });
    child.on('exit', function () {
      if (outcome.timedOut) { return; }
      process.removeListener('exit', endAtExit);  // what is left may stay
      clearTimeout(limit);
      drain = setTimeout(finish, 500);
    });
    child.on('close', function () { if (!outcome.timedOut) { finish(); } });
    limit = setTimeout(function () {
      var killAt = Date.now() + hardKillMs, killed = false;
      outcome.timedOut = true;
      signalAll('SIGTERM');
      watch = setInterval(function () {
        var late = Date.now() - killAt;
        if (!anyAlive() || late > 1000) { finish(); }
        else if (late >= 0 && !killed) { killed = true; signalAll('SIGKILL'); }
      }, 50);
    }, timeoutMs);
  })(#, #, #, #, #, #, #, #, #)""".}

proc runCommand*(command: cstring, args: JsObject, cwd: cstring,
                 timeoutMs, hardKillMs: int, posixShell: cstring,
                 done: proc(outcome: CommandOutcome)) =
  runResolved(programToStart(command), args, cwd, timeoutMs, hardKillMs,
    programToStart(posixShell), programToStart(cstring"taskkill"),
    programToStart(cstring"sleep"), done)
