## ``tool_lookup`` for JavaScript that runs on Node: the Electron processes and
## ``ct host``. The rules are the same, the files are Node's.
##
## ``child_process`` given a bare name searches ``PATH`` itself, empty and relative
## entries included, so a project's own ``git`` could start. No bare name is handed
## to it: ``programToStart`` stands at every start whose program may be one.

when not defined(js):
  {.error: "tool_lookup_node.nim is for JavaScript; native code uses tool_lookup.nim".}

import std/jsffi
import ./tool_lookup

proc processPath(): cstring {.importjs: "((typeof process !== 'undefined' && process.env && process.env.PATH) || '')@".}
  ## Empty where there is no Node: `paths.nim` is loaded there too.
proc pathOfOptions(options: JsObject): cstring {.importjs: """((o) => {
  const own = (o && o.env) || {};
  return String(own.PATH || own.Path || process.env.PATH || '');
})(#)""".}
proc joined(folder, file: cstring): cstring {.importjs: "require('path').join(#, #)".}
proc executableFile(path: cstring): bool {.importjs: """((p) => {
  try {
    const fs = require('fs');
    if (!fs.statSync(p).isFile()) return false;
    if (process.platform !== 'win32') fs.accessSync(p, fs.constants.X_OK);
    return true;
  } catch (e) { return false; }
})(#)""".}
proc nowhere(name: cstring): cstring {.importjs: """((n) =>
  typeof process !== 'undefined' && process.platform === 'win32'
  ? process.execPath + '\\not-on-the-search-path\\' + n
  : '/not-on-the-search-path/' + n)(#)""".}
  ## A path at which no project can put a file: in the root folder, and on Windows
  ## below a file.

proc searchPathOf*(options: JsObject): string =
  ## The ``PATH`` that ``child_process`` searches for a start with ``options``:
  ## the one of ``options.env``, else this process's.
  $pathOfOptions(options)

proc findToolOnNode*(name: string, searchPath = $processPath()): string =
  ## ``tool_lookup.findTool``: the absolute path of the tool ``name``, or "".
  if name.len == 0: return ""
  if name.hasFolder:
    return if name.isFullyQualified and executableFile(cstring(name)): name else: ""
  for folder in searchFolders(searchPath):
    for file in fileNames(name):
      let candidate = joined(cstring(folder), cstring(file))
      if executableFile(candidate): return $candidate

proc programToStart*(command: string, searchPath = $processPath()): string =
  ## What to hand to ``child_process`` for ``command``. One with a folder in it
  ## stays as it is written: a setting's has been judged before
  ## (``relativePathProblem``), a user's own is theirs. A bare name is looked up;
  ## where there is none, the answer names a file that does not exist, so Node
  ## reports ``ENOENT`` in the way that each call reports it.
  if command.len == 0 or command.hasFolder: return command
  result = findToolOnNode(command, searchPath)
  if result.len == 0: result = $nowhere(cstring(command))

proc programToStart*(command: cstring): cstring =
  cstring(programToStart($command))

proc configuredProgram*(setting, value: string): string =
  ## ``programToStart`` for what a variable or a key of the configuration names. A
  ## relative path is refused with a message, and nothing is started in its place.
  let problem = relativePathProblem(setting, value)
  if problem.len == 0: return programToStart(value)
  refuseSetting(problem)
  $nowhere(cstring(setting))

proc withoutNowhere(text: cstring): cstring {.importjs: """((t) => String(t).split(
  typeof process !== 'undefined' && process.platform === 'win32'
    ? process.execPath + '\\not-on-the-search-path\\'
    : '/not-on-the-search-path/').join(''))(#)""".}

proc asNodeSays*(text: cstring): cstring =
  ## What Node says about a start, with the bare name back in it: the user has
  ## not asked for the path that stands for "there is none".
  text.withoutNowhere

proc asNodeSays*(error: JsObject): JsObject =
  ## The same for an error object, which is changed.
  proc rename(e: JsObject; text: cstring) {.importjs:
    "((e, t) => { try { e.message = t; } catch (_) {} })(#, #)".}
  proc messageOf(e: JsObject): cstring {.importjs:
    "((e) => (e && e.message) ? String(e.message) : '')(#)".}
  let said = error.messageOf
  if said.len > 0: error.rename(said.withoutNowhere)
  error

proc searchPathIn*[T](env: openArray[T]): string =
  ## The ``PATH`` that a start with the additional variables ``env`` searches:
  ## theirs, where they have one, else this process's.
  result = $processPath()
  for pair in env:
    if pair[0] == "PATH": result = pair[1]
