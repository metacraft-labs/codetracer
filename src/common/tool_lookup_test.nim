## Tests of ``tool_lookup``: no tool is ever taken from the working
## directory.  Real files, no mocks: a scratch "checkout" holds planted
## programs, and the test works inside it as ``ct`` does in a project.
##
## Compile and run:
##   nim c -r src/common/tool_lookup_test.nim

import std/[ os, osproc, sequtils, strutils, unittest ]
import command_start, tool_lookup

const Repo = currentSourcePath().parentDir.parentDir.parentDir

let
  scratch = getTempDir() / "ct-find-program-test-" & $getCurrentProcessId()
  checkout = scratch / "checkout"
  installed = scratch / "installed"

proc plant(folder, name: string) =
  createDir(folder)
  # A program that says where it lies.
  when defined(windows):
    copyFile(getEnv("SystemRoot") / "System32" / "where.exe", folder / name & ".exe")
  else:
    writeFile(folder / name, "#!/bin/sh\necho '" & folder & "'\n")
    setFilePermissions(folder / name, {fpUserRead, fpUserWrite, fpUserExec})

for name in ["git", "ct-mcr", "ct-native-replay"]:
  plant(checkout, name)
plant(installed, "ct-mcr")
let before = getCurrentDir()
setCurrentDir(checkout)

suite "findTool (Path-Handling-Strategy 3.4)":
  test "the planted tools are there and run, and the standard search takes them":
    # The control: without it every case below could pass for want of a bait.
    let path = getEnv("PATH")
    putEnv("PATH", "." & PathSep & installed)
    let taken = findExe("ct-mcr")  # allowed: the control
    putEnv("PATH", path)
    check taken.len > 0 and not taken.isAbsolute
    check execProcess(taken.absolutePath, options = {}).strip == checkout

  test "a tool in the working directory is neither found nor run":
    for path in ["", ".", "." & PathSep, PathSep & ".", $PathSep, "../checkout", "./",
                 "~/" & checkout.extractFilename]:
      checkpoint "PATH=" & path
      for name in ["git", "ct-mcr", "ct-native-replay"]:
        check findTool(name, path) == ""
        let before = getEnv("PATH")
        putEnv("PATH", path)
        expect OSError: discard resolvedTool(name)
        putEnv("PATH", before)

  test "the same tool in an absolute entry is, behind an empty and a relative one":
    let found = findTool("ct-mcr", PathSep & "." & PathSep & installed)
    check found.isAbsolute and found.parentDir == installed
    check execProcess(found, options = {}).strip == installed

  test "a missing tool is an error that names it":
    try:
      discard resolvedTool("no-such-tool-anywhere")
      check false
    except OSError as e:
      check "no-such-tool-anywhere" in e.msg

  test "a name with a folder is that file, only when it is absolute":
    check findTool(checkout / "git", "") == checkout / "git"
    check findTool("." / "git", checkout) == ""
    check findTool(".." / "checkout" / "git", checkout) == ""
    check findTool(checkout / "no-such-tool", "") == ""
    check findTool("", installed) == ""
    writeFile(checkout / "text", "")
    when defined(posix):
      check findTool(checkout / "text", "") == ""

  test "a setting names an absolute path or a tool; a relative path is refused":
    check configuredTool("SETTING", checkout / "git") == checkout / "git"
    check configuredTool("SETTING", "." / "git") == ""
    # Nothing set names nothing, whatever lies in the working directory. With
    # Windows' names an empty one would be ``.exe``.
    let unnamed = checkout / ".exe"
    copyFileWithPermissions(checkout / "git".addFileExt(ExeExt), unnamed)
    for rules in LookupRules:
      check configuredPath("SETTING", "", rules = rules) == ""
      check configuredTool("SETTING", "", rules = rules) == ""
    removeFile(unnamed)
    writeFile(checkout / "plain", "")
    when defined(posix):
      # A file that cannot be started is no program, but it is a file.
      check configuredTool("SETTING", checkout / "plain") == ""
      check configuredPath("SETTING", checkout / "plain") == checkout / "plain"
    check configuredTool("SETTING", checkout / "nowhere") == ""
    when defined(windows):
      # Named without its extension, as programs usually are there.
      check configuredTool("SETTING", checkout / "git") == checkout / "git.exe"
    check configuredFolder("SETTING", checkout) == checkout
    check configuredFolder("SETTING", "folder") == ""
    check configuredFolder("SETTING", "./folder") == ""
    check "SETTING" in relativePathProblem("SETTING", "sub" / "git")
    check relativePathProblem("SETTING", checkout / "git") == ""
    check relativePathProblem("SETTING", "git") == ""
    let path = getEnv("PATH")
    putEnv("PATH", "." & PathSep & installed)
    check configuredTool("SETTING", "ct-mcr").parentDir == installed
    check configuredTool("SETTING", "git") == ""
    putEnv("PATH", path)

  test "the user's own command keeps its relative path, a bare name is a tool":
    check commandToStart("." / "git") == "." / "git"
    let path = getEnv("PATH")
    putEnv("PATH", ".")
    expect OSError: discard commandToStart("git")
    putEnv("PATH", path)

  when defined(posix):
    test "a file that cannot be executed and a folder are passed over, a link is kept":
      plant(scratch / "plain", "tool")
      setFilePermissions(scratch / "plain" / "tool", {fpUserRead})
      createDir(scratch / "folder" / "tool")
      plant(scratch / "real", "tool")
      createDir(scratch / "links")
      createSymlink("../real/tool", scratch / "links" / "tool")
      let path = [scratch / "plain", scratch / "folder", scratch / "links"].join($PathSep)
      check findTool("tool", path) == scratch / "links" / "tool"

  test "which entries are searched, on both systems":
    check searchFolders(":/a::b:./c:/d/:", unixRules) == @["/a", "/d/"]
    check searchFolders("~/bin:\"/q\":/x", unixRules) == @["/x"]
    check searchFolders("C:\\tools;;.;tools;\\tools;C:tools;\"D:\\with space\";\\\\server\\share;E:/x", windowsRules) ==
      @["C:\\tools", "D:\\with space", "\\\\server\\share", "E:/x"]
    check searchFolders("\\\\;\\\\\\x;C:;1:\\x", windowsRules).len == 0

  test "which file names match, on both systems":
    check fileNames("git", rules = unixRules) == @["git"]
    check fileNames("git", rules = windowsRules) == @["git.exe"]
    check fileNames("npm", batchFiles = true, rules = windowsRules) == @["npm.exe", "npm.cmd", "npm.bat"]
    check fileNames("Git.EXE", rules = windowsRules) == @["Git.EXE"]
    check fileNames("npm.cmd", rules = windowsRules) == @["npm.cmd.exe"]
    check fileNames("npm.cmd", batchFiles = true, rules = windowsRules) == @["npm.cmd"]
    check fileNames("python3.12", rules = windowsRules) == @["python3.12.exe"]

suite "the sources keep to it":
  # What a line can show. A bare name held in a variable is not seen here:
  # `tool_lookup_planted_test.nim` and `planted_starts_test.nim` start those.
  const
    Starters = ["startProcess(", "execProcess(", "execCmdEx(", "execCmd(",
                "execShellCmd(", "execCapturedShell(", "launchProcess(commandSpec("]
    # `execCaptured` of `ct test` is not among them: it looks its program up
    # with `findTool` itself, which `ct_test/planted_starts_test.nim` starts.
    # JavaScript, in Nim's `importjs` too: the name in any quotes.
    NodeStarters = ["spawn(", "spawnSync(", "execFile(", "execFileSync(",
                    "nodeExecWithEnvSync(", "execFileText("]
    Searches = ["findExe", "poUsePath", "openDefaultBrowser", "std/browsers",
                "resolveCommand("]
    Allowed = [
      ("src/common/tool_lookup.nim", "the lookup itself; it names findExe in its text"),
      ("src/common/command_start.nim",
        "poUsePath for a command that has a folder in it, so nothing is searched"),
      ("src/ct/online_sharing/open_browser.nim",
        "openDefaultBrowser on Windows only, where it starts no program by name"),
      ("src/frontend/viewmodel/plugin_host/process_link.nim",
        "a shell's exec of the plugin host, which `findPluginHost` names in full"),
      ("src/ct_test/process_exec.nim",
        "`cmd` on Windows, by way of `execCaptured`, which looks it up")]
    # Not converted: programs that no command of `ct` or `ct-test` runs.
    NotShipped: seq[string] = @[]

  func isTest(path: string): bool =
    let name = path.rsplit('/', 1)[^1]
    name.endsWith("_test.nim") or name.startsWith("test_") or
      name.startsWith("e2e_") or name.endsWith("_test_support.nim") or
      "/tests/" in path or "/benchmarks/" in path or "/testing/" in path

  func problems(lines: openArray[string]): seq[int] =
    ## The lines, from 1, that search for a program by themselves or start one
    ## by a bare name.
    var start = -1  # the last line that starts a program
    var shell = -1  # the last line whose shell starts what it is given
    for i, line in lines:
      let code = line.split("##")[0].split("# ")[0].strip
      if shell >= 0:
        # The shell would search for a bare name: what it gets is resolved.
        if "resolvedTool(" in code or "commandToStart(" in code: shell = -1
        elif i - shell > 8 or i == lines.high:
          result.add shell + 1
          shell = -1
      if "exec \\\"$0\\\"" in code and "resolvedTool(" notin code: shell = i
      var program = ""  # what follows the opening bracket
      for call in Starters:
        if call in code:
          start = i
          program = code.split(call, 1)[1].strip(chars = {'@', '[', '(', ' '})
      if i == start + 1 and start >= 0:
        program = code.strip(chars = {'@', '[', '(', ' '})
        if program.startsWith("argv = "): program = program[7 .. ^1].strip(chars = {'@', '['})
      for call in NodeStarters:
        if call in code:
          var name = code.split(call, 1)[1].strip
          name.removePrefix("cstring")
          if name.len > 1 and name[0] in {'"', '\''} and name[1] in Letters:
            program = "\"" & name[1 .. ^1]
      # A quoted name without a folder. "/bin/sh" is a path.
      let bare = program.len > 1 and program[0] == '"' and program[1] notin {'/', '"'}
      if bare: result.add i + 1
      else:
        for search in Searches:
          if search in code:
            result.add i + 1
            break

  test "the scan sees each way, and not the resolved ones":
    let shellOnly = "script = \"exec \\\"$0\\\" \\\"$@\\\"\""
    for (red, what) in {
        "let a = findExe(\"git\")": "findExe", "from std/os import findExe": "its import",
        "options = {poUsePath})": "poUsePath", "openDefaultBrowser(url)": "the browser",
        "startProcess(\"git\", args = a)": "a bare name",
        "launchProcess(commandSpec(\n  argv = @[\"git\", \"log\"]))": "a bare name in a list",
        "(output, code) = execCmdEx(\"tmux show-options\")": "a bare name for a shell",
        "startProcess(\n  \"nim\", args)": "a bare name on the next line",
        "const r = cp.spawnSync('nargo', args, {": "a bare name in JavaScript",
        "childProcess.spawn(cstring\"git\", argv)": "a bare name for Node",
        shellOnly & "\nstartProcess(\"/bin/sh\", args = @[script, nargo])": "a shell's exec"}:
      checkpoint what
      check problems(red.splitLines).len == 1
    for green in ["startProcess(\"/bin/sh\", args = a)", "startProcess(resolvedTool(\"git\"))",
        "cp.spawn(programToStart(cstring\"git\"), argv)", "cp.spawnSync(nargo, args)",
        "let x = findTool(\"git\")", "## uses findExe", "startProcess(exe, args = [])",
        shellOnly & "\nstartProcess(\"/bin/sh\", args = @[script, resolvedTool(nargo)])"]:
      checkpoint green
      check problems(green.splitLines).len == 0

  test "no shipped source searches for a program by itself or starts one by a bare name":
    var found: seq[string]
    var files = 0
    for top in ["src/ct", "src/common", "src/frontend", "src/ct_test"]:
      for file in walkDirRec(Repo / top):
        let path = file.relativePath(Repo).replace('\\', '/')
        if not path.endsWith(".nim") or path.isTest: continue
        inc files
        block judge:
          for (allowed, _) in Allowed:
            if path == allowed: break judge
          if path in NotShipped: break judge
          let lines = toSeq(file.lines)
          for number in problems(lines):
            found.add path & ":" & $number & ": " & lines[number - 1].strip
    check files > 500
    checkpoint found.join("\n")
    check found.len == 0

  func rustProblems(lines: openArray[string]): seq[int] =
    ## The same for Rust, up to the file's test module. Another module that only
    ## the unit tests have (`#[cfg(test)]`) is passed over to its closing brace.
    var testOnly = ""
    for i, line in lines:
      let code = line.strip
      if testOnly.len > 0:
        if line == testOnly: testOnly = ""
        continue
      if i > 0 and lines[i - 1].strip == "#[cfg(test)]" and code.startsWith("mod ") and
          code.endsWith("{") and "test" notin code:
        testOnly = line[0 ..< line.len - line.strip(trailing = false).len] & "}"
        continue
      if code.startsWith("mod ") and code.endsWith("{") and "test" in code: break
      if code.startsWith("//"): continue
      # The name may stand on the next line.
      let whole =
        if code.endsWith("Command::new(") and i < lines.high: code & lines[i + 1].strip
        else: code
      if "Command::new(\"" in whole:
        let name = whole.split("Command::new(\"", 1)[1]
        if name.len > 0 and name[0] in Letters: result.add i + 1
      # A variable's value that becomes a path to start without being judged.
      elif "env::var(" in code and "map(PathBuf::from)" in code: result.add i + 1

  test "the Rust programs start none by a bare name either":
    check rustProblems(["    Command::new(\"git\")", "// Command::new(\"git\")",
      "Command::new(\"/bin/sh\")", "Command::new(program)", "mod tests {",
      "Command::new(\"sh\")"]) == @[1]
    check rustProblems(["Command::new(", "    \"git\",", "Command::new(", "    program,",
      "exe: std::env::var(\"X\").ok().map(PathBuf::from),"]) == @[1, 5]
    # A module of the unit tests alone is passed over, what follows it is not.
    check rustProblems(["#[cfg(test)]", "mod programs {", "    Command::new(\"black\")", "    }",
      "    Command::new(\"npx\")", "}", "Command::new(\"git\")"]) == @[7]
    for red in ["mod programs {", "#[cfg(unix)]\nmod programs {", "#[cfg(any(test, unix))]\nmod programs {",
        "#[cfg(test)]\nmod programs;", "#[cfg(test)]\nfn start() {", "#[cfg(test)]\n\nmod programs {"]:
      checkpoint red
      check rustProblems((red & "\n    Command::new(\"git\")\n}").splitLines).len == 1
    var found: seq[string]
    var files = 0
    for top in ["src/backend-manager/src", "src/db-backend/src", "libs/ct-home/src"]:
      for file in walkDirRec(Repo / top):
        let path = file.relativePath(Repo).replace('\\', '/')
        if not path.endsWith(".rs") or path.endsWith("/tests.rs"): continue
        inc files
        for number in rustProblems(toSeq(file.lines)): found.add path & ":" & $number
    check files > 50
    checkpoint found.join("\n")
    check found.len == 0

setCurrentDir(before)
removeDir(scratch)
