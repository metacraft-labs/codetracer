## ``findTool``: the one place that finds a tool by its name.
##
## The rules are codetracer-pm ``spec/Architecture/Path-Handling-Strategy.md``
## section 3.4.  In short: a bare name is looked for in the absolute folders of
## the search path and nowhere else, never in the working directory.  ``ct`` runs
## in projects somebody else prepared, and a file there must not be taken for a
## tool because of its name.  ``std/os.findExe`` and a bare name handed to
## ``startProcess`` do not keep to that; ``tool_lookup_test.nim`` finds both in
## the sources, except a bare name that is held in a variable.
##
## A JavaScript build has the rules only: ``tool_lookup_node.nim`` finds tools with
## them where there is a Node, and a browser has no tools to find.

import std/strutils

type
  LookupRules* = enum
    ## Whose rules hold. A parameter, so that the rules of both systems are
    ## tested on either one; the shipped code never passes it.
    unixRules, windowsRules

when defined(js):
  proc onWindows(): bool {.importjs:
    "(typeof process !== 'undefined' && process.platform === 'win32')@".}
  let HostRules* = if onWindows(): windowsRules else: unixRules
else:
  const HostRules* = when defined(windows): windowsRules else: unixRules

func isFullyQualified*(folder: string, rules = HostRules): bool =
  ## An entry that names the same folder in every working directory. On Windows
  ## a drive with a root (``C:\tools``) or a UNC path: ``\tools`` and ``C:tools``
  ## depend on the current drive or its current directory.
  case rules
  of unixRules: folder.startsWith("/")
  of windowsRules:
    (folder.len >= 3 and folder[0] in Letters and folder[1] == ':' and
      folder[2] in {'\\', '/'}) or
    (folder.len >= 3 and folder[0] in {'\\', '/'} and folder[1] == folder[0] and
      folder[2] notin {'\\', '/'})

func searchFolders*(searchPath: string, rules = HostRules): seq[string] =
  ## The entries of ``searchPath`` that are searched, in order. Empty and
  ## relative ones mean the working directory or depend on it: skipped.
  let separator = if rules == windowsRules: ';' else: ':'
  for entry in searchPath.split(separator):
    var folder = entry
    if rules == windowsRules and folder.len >= 2 and folder[0] == '"' and
        folder[^1] == '"':
      folder = folder[1 .. ^2]
    if folder.isFullyQualified(rules):
      result.add folder

func fileNames*(name: string, batchFiles = false, rules = HostRules): seq[string] =
  ## The file names that match the tool ``name``, in order. On Windows from a
  ## fixed list, not from ``PATHEXT``, which a project's settings could change.
  if rules == unixRules:
    return @[name]
  let accepted = if batchFiles: @[".exe", ".cmd", ".bat"] else: @[".exe"]
  for extension in accepted:
    if name.toLowerAscii.endsWith(extension):
      return @[name]
  for extension in accepted:
    result.add name & extension

func hasFolder*(value: string, rules = HostRules): bool =
  ## Whether ``value`` names a file in some folder, and is not looked up.
  '/' in value or (rules == windowsRules and '\\' in value)

func relativePathProblem*(setting, value: string, rules = HostRules): string =
  ## Why ``value``, which ``setting`` gives for a program, is refused, or "".
  ## A path that is not absolute names another file in every folder.
  if value.hasFolder(rules) and not value.isFullyQualified(rules):
    setting & " is set to '" & value & "', which is not an absolute path. " &
      "Set it to the full path of the program."
  else: ""

func fullPathProblem*(setting, value: string, rules = HostRules): string =
  ## The same for a file that is not a program: nothing looks it up, so a bare
  ## name is a relative path too.
  if value.len > 0 and not value.isFullyQualified(rules):
    setting & " is set to '" & value & "', which is not an absolute path. " &
      "Set it to the full path of the file."
  else: ""

when defined(js):
  var refusals: seq[string]

  proc writeError(line: cstring) {.importjs: "console.error(#)".}

  proc refuseSetting*(problem: string) =
    ## Says why a setting is refused, once, where the native programs say it: on
    ## standard error.
    if problem notin refusals:
      refusals.add problem
      writeError(cstring("error: " & problem))

  proc configuredFolder*(setting, value: string): string =
    ## As below. A folder of the machine Node runs on, whichever that is.
    let absolute = value.len > 0 and value[0] == '/' or
      value.len > 2 and value[1] == ':' and value[2] in {'/', '\\'} or
      value.len > 2 and value[0] == '\\' and value[1] == '\\'
    if absolute: value else: ""

when not defined(js):
  import std/os
  when defined(posix):
    import std/posix

  var toolSearches = 0

  proc toolSearchCount*(): int =
    ## How many searches this process has performed. ``paths_test.nim`` requires
    ## 0 before ``main``: no tool is looked for that the command does not need.
    toolSearches

  proc isExecutable(path: string): bool =
    ## A regular file, or a link to one, that this user may execute.
    if not fileExists(path):
      return false
    when defined(posix): access(path.cstring, X_OK) == 0
    else: true

  func isBareName*(value: string): bool =
    ## A name without a folder in it: the kind that is searched for.
    value.len > 0 and DirSep notin value and AltSep notin value

  proc findTool*(name: string, searchPath = getEnv("PATH"),
                 batchFiles = false): string =
    ## The absolute path of the tool ``name``, or "" when there is none.
    ##
    ## A ``name`` with a folder in it is that file and is not searched for; it
    ## has to be absolute. ``batchFiles`` accepts ``.cmd`` and ``.bat`` on
    ## Windows; start such a result only through the batch launcher.
    if name.len == 0:
      return ""
    if DirSep in name or AltSep in name:
      return if name.isFullyQualified and name.isExecutable: name else: ""
    inc toolSearches
    for folder in searchFolders(searchPath):
      for file in fileNames(name, batchFiles):
        let candidate = folder / file
        if candidate.isExecutable:
          return candidate

  proc resolvedTool*(name: string; batchFiles = false): string =
    ## The absolute path to start ``name`` by. A tool that does not resolve is an
    ## ``OSError`` that names it, as ``startProcess`` raises one: there is no
    ## fallback to the bare name.
    result = findTool(name, batchFiles = batchFiles)
    if result.len == 0:
      raise newException(OSError, "tool not found: " & name)

  var refusals {.threadvar.}: seq[string]
    ## What has been said, so that a setting read twice is refused in one line.

  proc refuse(problem: string) =
    if problem notin refusals:
      refusals.add problem
      try: stderr.writeLine "error: " & problem
      except IOError: discard

  proc configuredPath*(setting, value: string; searchPath = getEnv("PATH"),
                       batchFiles = false; rules = HostRules): string =
    ## The file that ``setting``, a variable or a key of the user's
    ## configuration, names: an absolute path as it is written, or a bare name
    ## looked up as every tool is. "" when there is none. A relative path is
    ## refused with a message (``relativePathProblem`` tells that apart from a
    ## bare name that is not there); the caller then looks nowhere else.
    ## For a file that is not started itself; for a program, ``configuredTool``.
    if value.len == 0: return ""
    let problem = relativePathProblem(setting, value)
    if problem.len > 0:
      refuse(problem)
      return ""
    if value.isBareName: return findTool(value, searchPath, batchFiles)
    # On Windows a program is usually named without its extension.
    if not fileExists(value):
      for file in fileNames(value, batchFiles, rules):
        if fileExists(file): return file
    value

  proc configuredTool*(setting, value: string; searchPath = getEnv("PATH"),
                       batchFiles = false; rules = HostRules): string =
    ## ``configuredPath`` for a program: "" also when the file it names cannot
    ## be started, which is said.
    result = configuredPath(setting, value, searchPath, batchFiles, rules)
    if result.len > 0 and not result.isExecutable:
      refuse(setting & " is set to '" & value & "', which is not a program " &
        "that can be started.")
      return ""

  proc configuredFolder*(setting, value: string): string =
    ## The folder that ``setting`` names, "" when it is not an absolute path:
    ## what is started from it would depend on the working directory.
    if value.len == 0 or value.isFullyQualified: return value
    refuse(setting & " names the folder '" & value & "', which is not an " &
      "absolute path. It is not used.")
    ""
