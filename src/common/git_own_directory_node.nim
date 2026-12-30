## common/git_own_directory_node.nim — the directory of `git_own_settings`, made
## and removed by node, on the machine git runs on.

when defined(ctWeb):
  {.error: "common/git_own_directory_node.nim makes a directory with node's " &
           "`fs` and `os`, on the machine git runs on. It is absent from a web " &
           "build because a tab has no such machine: " &
           "`capProcessArbitraryPrograms` is absent there, so no git runs to " &
           "read the directory. `ui/git_cli.nim` imports it only off the web " &
           "arm, and its web arm answers the read with no directory, which is " &
           "how a git that could not run already answers.".}

import std/jsffi
import ./git_own_settings

proc newDirectory(): cstring {.importjs: """((() => {
  const fs = require('fs'), os = require('os'), path = require('path');
  // `ct_home.ctCacheDir`, which the renderer cannot ask: with CodeTracer's
  // data, not in the common temporary folder.
  const absolute = (name) => {
    const value = process.env[name] || '';
    return path.isAbsolute(value) ? value : '';
  };
  const base = absolute('CODETRACER_HOME')
    ? path.join(absolute('CODETRACER_HOME'), 'cache')
    : path.join(absolute('XDG_CACHE_HOME') || path.join(os.homedir(), '.cache'), 'codetracer');
  fs.mkdirSync(path.join(base, 'git'), { recursive: true });
  return fs.mkdtempSync(path.join(base, 'git', 'read-'));   // 0700
})())@""".}
proc removeTree(directory: cstring) {.importjs:
  "require('fs').rmSync(#, { recursive: true, force: true })".}
proc writeInto(directory, path, content: cstring) {.importjs: """((d, p, c) => {
  const target = require('path').join(d, p);
  require('fs').mkdirSync(require('path').dirname(target), { recursive: true });
  require('fs').writeFileSync(target, c);
})(#, #, #)""".}
proc copyInto(directory, path, source: cstring) {.importjs: """((d, p, s) => {
  const fs = require('fs'), target = require('path').join(d, p);
  const there = fs.statSync(s, { throwIfNoEntry: false });
  if (there === undefined || !there.isFile()) return;
  fs.mkdirSync(require('path').dirname(target), { recursive: true });
  fs.copyFileSync(s, target);
})(#, #, #)""".}
proc isNoOrdinaryFile(path: cstring): bool {.importjs: """((p) => {
  const full = p.startsWith('~/') ? require('path').join(require('os').homedir(), p.slice(2)) : p;
  const there = require('fs').statSync(full, { throwIfNoEntry: false });
  return there === undefined || !there.isFile();
})(#)""".}

proc removeOwnDirectory*(directory: string) =
  ## After the read, whatever came of it.
  if directory.len > 0:
    try: removeTree(cstring(directory))
    except: discard

proc makeOwnDirectory*(own: var OwnSettings): tuple[directory, problem: string] =
  ## A new directory with the files of `own` in it.
  try:
    result.directory = $newDirectory()
    for path in own.settingPaths:
      if isNoOrdinaryFile(cstring(path)): own.withoutPath(path)
    for file in own.files:
      if file.source.len > 0:
        copyInto(cstring(result.directory), cstring(file.path), cstring(file.source))
      else:
        writeInto(cstring(result.directory), cstring(file.path), cstring(file.content))
  except:
    result.problem = getCurrentExceptionMsg()
    removeOwnDirectory(result.directory)
    result.directory = ""
