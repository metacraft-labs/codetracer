## test_project_actions.nim
##
## VN-M3 deliverable 1: "Verno invoked as a **project-defined action**, using
## the mechanism the IDE already surfaces rather than a bespoke one" —
## `Noir-Studio.md` §9.3.
##
## §9.3 names the mechanism and then constrains it twice, and both constraints
## are properties rather than prose:
##
##   "**The shape is `tasks.json` and `package.json` scripts** … which requires
##    the studio to define no schema of its own — the project declares its
##    actions or it does not."
##
##   "**Actions are the project's**, not ours. We surface what a project
##    declares and invent no manifest of our own."
##
## So the suite below checks what is read, and — at least as importantly —
## that nothing is invented: no default action, no guessed command line, and
## no silently dropped declaration.
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_project_actions.nim

import std/[options, strutils, unittest]

import ../../store/types
import ../../viewmodels/project_actions

const ExampleTasksJson =
  staticRead("../../../../../test-programs/noir_verification/.vscode/tasks.json")

suite "VN-M3 project actions are read from the two forms §9.3 names":

  test "a real tasks.json in this repository is read into runnable actions":
    let declared = parseTasksJson(ExampleTasksJson)
    check declared.problems.len == 0
    check declared.actions.len == 3

    let verify = declared.actions[0]
    check verify.id == "tasks.json:Verify with Verno"
    check verify.label == "Verify with Verno"
    check verify.command == "verno"
    check verify.args == @["--program-dir", ".", "formal-verify", "--", "--rlimit", "60"]
    check verify.group == pagTest
    check not verify.isBackground
    check verify.detail.len > 0
    check verify.source == pasTasksJson
    check commandLine(verify) == "verno --program-dir . formal-verify -- --rlimit 60"

    check declared.actions[1].isBackground

  test "package.json scripts are read, and kept as whole shell lines":
    # An npm script is a shell string. Splitting `verno fv && echo ok` on
    # whitespace would produce a command the project did not write.
    let declared = parsePackageScripts("""
      {"name": "demo",
       "scripts": {"verify": "verno --program-dir . formal-verify && echo ok"}}
    """)
    check declared.problems.len == 0
    check declared.actions.len == 1
    check declared.actions[0].source == pasPackageJson
    check declared.actions[0].label == "verify"
    check declared.actions[0].command ==
      "verno --program-dir . formal-verify && echo ok"
    check declared.actions[0].args.len == 0

  test "both forms are collected, and neither shadows the other":
    let both = collectProjectActions(
      """{"tasks": [{"label": "verify", "command": "verno", "args": []}]}""",
      """{"scripts": {"verify": "npm run something-else"}}""")
    check both.actions.len == 2
    check both.actions[0].id == "tasks.json:verify"
    check both.actions[1].id == "package.json:verify"
    check actionById(both, "package.json:verify").isSome
    check actionById(both, "nonexistent").isNone

  test "VS Code's object form of `group` is read as well as the string form":
    let declared = parseTasksJson("""
      {"tasks": [{"label": "t", "command": "c",
                  "group": {"kind": "test", "isDefault": true}}]}""")
    check declared.actions.len == 1
    check declared.actions[0].group == pagTest

  test "`options.cwd` is carried, unresolved":
    let declared = parseTasksJson("""
      {"tasks": [{"label": "t", "command": "c", "options": {"cwd": "packages/a"}}]}""")
    check declared.actions[0].cwd == "packages/a"

suite "VN-M3 nothing is invented and nothing is silently dropped":

  test "a project that declares nothing gets nothing":
    check collectProjectActions("", "").actions.len == 0
    check parseTasksJson("{}").actions.len == 0
    check parsePackageScripts("""{"name": "x"}""").actions.len == 0

  test "an unreadable declaration is reported rather than skipped":
    # The worst bug shape available here is an action the developer can see in
    # their own editor and cannot find in ours, with nothing saying why.
    let declared = parseTasksJson("""
      {"tasks": [
        {"command": "verno"},
        {"label": "no command"},
        {"label": "objectified args", "command": "verno",
         "args": [{"value": "-x", "quoting": "escape"}]},
        {"label": "fine", "command": "verno", "args": ["fv"]}
      ]}""")
    check declared.actions.len == 1
    check declared.actions[0].label == "fine"
    check declared.problems.len == 3
    check declared.problems[0].contains("no `label`")
    check declared.problems[1].contains("no `command`")
    check declared.problems[2].contains("cannot read verbatim")

  test "invalid JSON is a stated problem, not an empty action list":
    let broken = parseTasksJson("{ this is not json")
    check broken.actions.len == 0
    check broken.problems.len == 1
    check broken.problems[0].contains("not valid JSON")

    let brokenPackage = parsePackageScripts("{ nope")
    check brokenPackage.actions.len == 0
    check brokenPackage.problems.len == 1

  test "unknown VS Code fields are ignored without complaint":
    # CodeTracer does not implement VS Code's task semantics. Ignoring
    # `dependsOn` quietly is right; *reporting* it as a problem would tell the
    # developer their file is wrong when it is not.
    let declared = parseTasksJson("""
      {"tasks": [{"label": "t", "command": "c",
                  "dependsOn": ["other"], "problemMatcher": ["$tsc"],
                  "presentation": {"reveal": "always"}}]}""")
    check declared.actions.len == 1
    check declared.problems.len == 0

  test "arguments are preserved verbatim, in order, including empty ones":
    let declared = parseTasksJson("""
      {"tasks": [{"label": "t", "command": "verno",
                  "args": ["--program-dir", "a b", "", "--rlimit", "60"]}]}""")
    check declared.actions[0].args == @["--program-dir", "a b", "", "--rlimit", "60"]
    # Display quoting only, and only where it is needed to stay readable.
    check commandLine(declared.actions[0]) ==
      "verno --program-dir \"a b\" \"\" --rlimit 60"

suite "VN-M3 declared actions are reachable from the omnibar":
  ## §9.3: "project-defined actions reachable from the omnibar". The palette's
  ## own vocabulary is the compiled-in `ClientAction` enum, so a runtime-read
  ## action needs a row kind of its own — `cprkProjectAction` — rather than
  ## being disguised as one of the six legacy query kinds.

  test "each declared action becomes one palette row, saying what it will run":
    let entries = paletteEntries(parseTasksJson(ExampleTasksJson))
    check entries.len == 3
    check entries[0].kind == cprkProjectAction
    check entries[0].level == cpnlInfo
    # The label is the developer's, unrewritten...
    check entries[0].value == "Verify with Verno"
    # ...and the row says what picking it will do, before it does it.
    check entries[0].snippetSource ==
      "verno --program-dir . formal-verify -- --rlimit 60"

  test "the query filters over label and command line, in declaration order":
    let declared = parseTasksJson(ExampleTasksJson)
    check paletteEntries(declared, "verno").len == 2
    check paletteEntries(declared, "nargo").len == 1
    check paletteEntries(declared, "nargo")[0].value == "Record with nargo"
    # Matching the command line, not just the label: a developer who remembers
    # the flag and not the name still finds it.
    check paletteEntries(declared, "rlimit 600").len == 1
    check paletteEntries(declared, "no such thing").len == 0
    # Declaration order — the project's, and therefore predictable.
    check paletteEntries(declared)[2].value == "Record with nargo"

  test "an unreadable declaration surfaces as a warning row, where it was looked for":
    let declared = parseTasksJson("""{"tasks": [{"command": "verno"}]}""")
    check paletteEntries(declared).len == 0
    let problems = paletteProblemEntries(declared)
    check problems.len == 1
    check problems[0].kind == cprkProjectAction
    check problems[0].level == cpnlWarning
    check problems[0].value.contains("no `label`")

proc knownVars(windows = false): TaskVariables =
  ## A host that knows its folder, its platform and its environment, in which
  ## only `CC` is set.
  TaskVariables(
    workspaceFolder: if windows: "C:\\dev\\proj" else: "/home/dev/proj",
    windows: windows,
    env: proc(name: string): string = (if name == "CC": "clang" else: ""))

suite "tasks.json is read as VS Code reads it":

  test "comments and trailing commas are read, and strings are left alone":
    let declared = parseTasksJson("""{
      // See https://go.microsoft.com/fwlink/?LinkId=733558
      "version": "2.0.0", /* a block
      comment over two lines */
      "tasks": [
        {"label": "fetch", "command": "curl", // the program
         "args": ["https://example.com//a", "/* kept */", "a,]",
                  "say \"hi\" // still text",],
         "group": "build",},
      ],
    }""")
    check declared.problems.len == 0
    check declared.actions.len == 1
    check declared.actions[0].args == @["https://example.com//a", "/* kept */",
                                        "a,]", "say \"hi\" // still text"]
    check declared.actions[0].group == pagBuild

  test "what is blanked keeps every line and column where the developer wrote it":
    let text = "{\"a\": 1, // one\n /* two\n three */ \"b\": [2,],\n}"
    let json = jsoncAsJson(text)
    check json.len == text.len
    check json.count('\n') == text.count('\n')
    check json == "{\"a\": 1,       \n       \n          \"b\": [2 ] \n}"
    # An unclosed comment swallows the rest, which is then reported.
    let broken = parseTasksJson("{\"tasks\": [] /* never closed")
    check broken.actions.len == 0
    check broken.problems.len == 1
    check broken.problems[0].contains("not valid JSON")

  test "the variables the host knows are substituted in command, args and cwd":
    let declared = parseTasksJson("""{"tasks": [{"label": "b", "command": "${env:CC}",
      "args": ["-o", "${workspaceFolder}${/}out${pathSeparator}${workspaceFolderBasename}",
               "${env:UNSET}x", "${workspaceRoot}", "${workspaceRootFolderName}"],
      "options": {"cwd": "${cwd}/sub"}}]}""", knownVars())
    check declared.problems.len == 0
    check declared.actions.len == 1
    check declared.actions[0].command == "clang"
    check declared.actions[0].args == @["-o", "/home/dev/proj/out/proj", "x",
                                        "/home/dev/proj", "proj"]
    check declared.actions[0].cwd == "/home/dev/proj/sub"
    # On Windows the separator is `\`, which also ends the folder's name.
    let windows = parseTasksJson("""{"tasks": [{"label": "b", "command": "cl",
      "args": ["${workspaceFolder}${/}out", "${workspaceFolderBasename}"]}]}""",
      knownVars(windows = true))
    check windows.actions[0].args == @["C:\\dev\\proj\\out", "proj"]

  test "a value is substituted once, and an unclosed variable is not one":
    let vars = TaskVariables(workspaceFolder: "/p", env: proc(name: string): string =
      "${workspaceFolder}")
    let once = substituteTaskVariables("${env:X}/a", vars)
    check once.text == "${workspaceFolder}/a"
    check once.refused == ""
    let unclosed = substituteTaskVariables("cost ${5 and $HOME", vars)
    check unclosed.text == "cost ${5 and $HOME"
    check unclosed.refused == ""
    # A trailing separator is not the folder's name.
    let name = substituteTaskVariables("${workspaceFolderBasename}",
                                       TaskVariables(workspaceFolder: "/p/proj/"))
    check name.text == "proj"
    check name.refused == ""

  test "a variable CodeTracer cannot substitute refuses its task, and says which":
    let cases = @[
      ("${file}", knownVars()), ("${fileBasenameNoExtension}", knownVars()),
      ("${input:target}", knownVars()), ("${command:pickProcess}", knownVars()),
      ("${config:cmake.buildDirectory}", knownVars()),
      ("${workspaceFolder:other}", knownVars()), ("${HOME}", knownVars()),
      ("${}", knownVars()), ("${env:}", knownVars()),
      # What the host does not know: its environment, or a folder.
      ("${env:CC}", TaskVariables(workspaceFolder: "/p")),
      ("${workspaceFolder}", TaskVariables()), ("${cwd}", TaskVariables()),
      ("${workspaceFolderBasename}", TaskVariables())]
    for (variable, vars) in cases:
      for field in ["command", "arg", "cwd"]:
        let task =
          case field
          of "command": "\"command\": \"run " & variable & "\""
          of "arg": "\"command\": \"run\", \"args\": [\"a\", \"" & variable & "\"]"
          else: "\"command\": \"run\", \"options\": {\"cwd\": \"" & variable & "\"}"
        let declared = parseTasksJson("{\"tasks\": [{\"label\": \"t\", " & task &
          "}, {\"label\": \"ok\", \"command\": \"make\"}]}", vars)
        checkpoint(variable & " in " & field)
        check declared.actions.len == 1
        check declared.actions[0].label == "ok"
        check declared.problems == @["tasks.json: task \"t\" uses " & variable &
          ", which CodeTracer cannot substitute; not offered"]
    # A reader that passes no variables at all refuses even the folder.
    check collectProjectActions(
      """{"tasks": [{"label": "t", "command": "${workspaceFolder}/go"}]}""",
      "").actions.len == 0

  test "a reader of one group is told only about that group's tasks":
    let text = """{"tasks": [
      {"label": "current test", "command": "pytest", "args": ["${file}"],
       "group": "test"},
      {"label": "watch", "group": "test"},
      {"label": "b", "command": "make", "group": "build"},
      {"label": "no command", "group": {"kind": "build"}},
      {"command": "unlabelled", "group": "build"},
      42]}"""
    let all = parseTasksJson(text, knownVars())
    check all.actions.len == 1
    check all.problems.len == 5
    let builds = parseTasksJson(text, knownVars(), some(pagBuild))
    check builds.actions.len == 1
    check builds.actions[0].label == "b"
    check builds.problems == @[
      "tasks.json: task \"no command\" has no `command`",
      "tasks.json: task #4 has no `label`",
      "tasks.json: task #5 is not an object"]
    # And package.json, read for one script.
    let package = """{"scripts": {"lint": 5, "build": "tsc", "test": ""}}"""
    check parsePackageScripts(package).problems.len == 2
    let onlyBuild = parsePackageScripts(package, onlyScript = "build")
    check onlyBuild.problems.len == 0
    check onlyBuild.actions.len == 1
    check onlyBuild.actions[0].command == "tsc"
    check parsePackageScripts("{ nope", onlyScript = "build").problems.len == 1

suite "an npm task names a package.json script":

  test "it runs npm run with the script, named as VS Code names it":
    let declared = parseTasksJson("""{"tasks": [
      {"type": "npm", "script": "build", "group": "build"},
      {"type": "npm", "script": "compile", "path": "packages/app/",
       "group": "build"},
      {"type": "npm", "script": "watch", "label": "watch the app",
       "command": "not this", "args": ["nor", "these"],
       "options": {"cwd": "${workspaceFolder}/web"}}]}""", knownVars())
    check declared.problems.len == 0
    check declared.actions.len == 3
    if declared.actions.len == 3:
      let build = declared.actions[0]
      check build.label == "npm: build"
      check build.command == "npm"
      check build.args == @["run", "build"]
      check build.cwd == ""
      check build.group == pagBuild
      check commandLine(build) == "npm run build"
      check launchArgv(build, windows = false) == @["npm", "run", "build"]
      # A `path` is where its package.json is, and is in its name.
      check declared.actions[1].label == "npm: compile - packages/app"
      check declared.actions[1].cwd == "packages/app"
      # A label of its own is kept; a command or args beside the script are
      # not what VS Code runs, and are not what we run either.
      check declared.actions[2].label == "watch the app"
      check declared.actions[2].command == "npm"
      check declared.actions[2].args == @["run", "watch"]
      check declared.actions[2].cwd == "/home/dev/proj/web"

  test "an npm task that names no script is said, not run":
    let declared = parseTasksJson("""{"tasks": [
      {"type": "npm", "group": "build"},
      {"type": "npm", "label": "lint", "script": 3},
      {"type": "shell", "label": "make", "command": "make"}]}""", knownVars())
    check declared.actions.len == 1
    check declared.problems == @[
      "tasks.json: task #0 is an npm task that names no script",
      "tasks.json: task \"lint\" is an npm task that names no script"]
