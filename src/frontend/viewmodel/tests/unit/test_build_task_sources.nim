## test_build_task_sources.nim — which files declare a project's build tasks,
## in which order, and which task is the default: the rule the desktop, the
## terminal and the GPUI window all apply through
## `build_tasks.loadProjectBuildTasks`.
##
## LANE: `vm-unit`, `vm-unit-js` and `vm-unit-wasm`, by the directory glob.
##
## The rule asserted, in the order the loader applies it:
##
##   1. A `tasks.json` — `.vscode/tasks.json`, else the root `tasks.json`,
##      the first that exists — contributes its tasks whose group kind is
##      `build` (an npm task, `"type": "npm"`, runs `npm run <script>`),
##      and a `package.json` with a `build` script contributes one
##      task that runs `npm run build` — unless a tasks.json build task is
##      already called `npm: build`, which is then the project's own way to
##      run that script, not a second task. A tasks.json task's arguments are
##      quoted for the shell that runs it, and its `cwd` is taken as written
##      when it is absolute by POSIX or by Windows rules.
##   2. `.codetracer/build.yaml` is used only when neither of those declares
##      a build task, and is read as it always was (the control case). Beside
##      declared build tasks it is said to be ignored, naming the file that
##      declares them.
##   3. With no task from any file, and no `build.yaml`, the session's own
##      build command is the one task, `default`.
##   4. With none of these there is no task, and the sentence that says so
##      names `tasks.json` first.
##   5. The default task: the tasks.json build task with `isDefault`, or the
##      build.yaml task with `default: true`. Two of either make no default —
##      not even a task named `default` or the only build task stands in —
##      the picker asks, and a problem names the tasks.
##   6. A file the loader read and could not use is a problem the picker
##      shows; it never hides the tasks another file declares. Only build
##      tasks' problems are the picker's: a test task's are not.
##   7. A `tasks.json` is read as VS Code reads it: comments and trailing
##      commas are allowed on every backend, and the variables the host can
##      give a value to are substituted; a build task that needs another (an
##      open editor's `${file}`) is refused, saying so, and the order goes on.
##
## Each case hands the loader a project folder through a reader — the seam
## every front-end installs over its own file access — so what the loader read
## and did not read is observable. On the native and WebAssembly backends one
## case also reads a real folder on disk, as the terminal and GPUI hosts do.

import std/[strutils, tables, unittest]
import ../../../../common/assertion_tally

import ../../viewmodels/omnibar_vm
import ../../viewmodels/build_tasks

when not defined(js):
  import std/[os, tempfiles]

var asserted = 0

template ck(condition: untyped) =
  inc asserted
  check condition

const ExpectedAssertions = when defined(js): 144 else: 148

const
  TwoBuildTasksJson = """{
  "version": "2.0.0",
  "tasks": [
    {"label": "compile", "type": "shell", "command": "make",
     "args": ["-C", "src", "all"], "group": "build"},
    {"label": "release", "type": "shell", "command": "make release",
     "options": {"cwd": "packages/app"},
     "group": {"kind": "build", "isDefault": true}},
    {"label": "unit tests", "type": "shell", "command": "make check",
     "group": {"kind": "test", "isDefault": true}}
  ]
}"""
    ## Two build tasks, the second the default, and a test task that is not a
    ## build task.

  RootTasksJson = """{"version": "2.0.0", "tasks": [
    {"label": "build app", "command": "cargo", "args": ["build"],
     "group": "build"}]}"""

  OnlyTestTasksJson = """{"version": "2.0.0", "tasks": [
    {"label": "check", "command": "make check", "group": "test"}]}"""

  BuildYaml = """tasks:
  default:
    command: "nim c -o:./build/app src/main.nim"
    problemMatcher: nim
  lint:
    command: "nimpretty --check src/main.nim"
    group: none
"""

  PackageJsonWithBuild = """{"name": "demo",
    "scripts": {"build": "tsc -p .", "test": "jest"}}"""

  PackageJsonWithoutBuild = """{"name": "demo", "scripts": {"test": "jest"}}"""

  VsCodeTemplateTasksJson = """{
	// See https://go.microsoft.com/fwlink/?LinkId=733558
	// for the documentation about the tasks.json format
	"version": "2.0.0",
	"tasks": [
		{
			"label": "build",
			"type": "shell",
			"command": "make",
			"group": {
				"kind": "build",
				"isDefault": true
			},
			/* the problem matcher is the shared scanner's */
			"problemMatcher": [],
		},
	]
}"""
    ## VS Code's own template, as "Tasks: Configure Task" writes it, with the
    ## block comment and trailing commas VS Code also reads.

  CppActiveFileTasksJson = """{
	"tasks": [
		{
			"type": "cppbuild",
			"label": "C/C++: g++ build active file",
			"command": "/usr/bin/g++",
			"args": [
				"-fdiagnostics-color=always",
				"-g",
				"${file}",
				"-o",
				"${fileDirname}/${fileBasenameNoExtension}"
			],
			"options": {
				"cwd": "${fileDirname}"
			},
			"problemMatcher": [
				"$gcc"
			],
			"group": {
				"kind": "build",
				"isDefault": true
			},
			"detail": "compiler: /usr/bin/g++"
		}
	],
	"version": "2.0.0"
}"""
    ## The task VS Code's C/C++ extension generates: it builds whichever file
    ## the editor has open, which a build started from CodeTracer has not.

  WorkspaceFolderTasksJson = """{"version": "2.0.0", "tasks": [
    {"label": "app", "type": "shell", "command": "make",
     "args": ["-C", "${workspaceFolder}/src", "CFLAGS=${env:CT_TEST_FLAGS}"],
     "options": {"cwd": "${workspaceFolder}/packages/app"},
     "group": {"kind": "build", "isDefault": true}}]}"""

  TestTaskProblemsJson = """{"version": "2.0.0", "tasks": [
    {"label": "current test", "command": "pytest", "args": ["${file}"],
     "group": "test"},
    {"label": "watch", "group": "test"},
    {"label": "compile", "command": "make", "group": "build"}]}"""
    ## Two test tasks the build picker cannot use, beside one build task.

  NoTasksSentence = "No build tasks: add a tasks.json build task or " &
                    ".codetracer/build.yaml to the project"
    ## Spelled out rather than taken from `NoBuildTasksText`, so a change to
    ## the sentence is a change to this suite too.

const YamlIgnoredForTasksJson = ".codetracer/build.yaml is ignored: " &
  ".vscode/tasks.json declares the build tasks"
  ## What the picker says when tasks.json's build tasks win over build.yaml.

type Folder = Table[string, string]
  ## A project folder: each file's text by its path relative to the folder.

proc readerOf(folder: Folder; asked: ref seq[string] = nil): BuildTaskFileReader =
  ## The host's reader over `folder`; every path the loader asked for is
  ## added to `asked`.
  result = proc(relative: string): BuildTaskFileRead =
    if not asked.isNil:
      asked[].add relative
    if relative in folder: BuildTaskFileRead(found: true, text: folder[relative])
    else: BuildTaskFileRead(found: false)

proc projectVars(): TaskVariables =
  ## What a host knows for VS Code's variables in the folder `/p` (the
  ## folder `recordingHost` runs tasks in), with one environment variable set.
  TaskVariables(workspaceFolder: "/p", env: proc(name: string): string =
    if name == "CT_TEST_FLAGS": "-O2" else: "")

proc load(folder: Folder; inferred = ""): BuildTaskConfig =
  loadProjectBuildTasks(readerOf(folder), projectVars(), inferred)

proc names(c: BuildTaskConfig): seq[string] =
  for t in c.tasks: result.add t.name

proc labels(entries: seq[OmnibarEntry]): seq[string] =
  for e in entries: result.add e.label

proc recordingHost(log: ref seq[string]): BuildTaskHost =
  ## A front-end's seam that records what it was asked to start.
  result.projectDir = "/p"
  result.start = proc(command, dir, task, matcher: string): string =
    log[].add command & " @ " & dir & " [" & task & "]"
    ""
  result.openPicker = proc(): string =
    log[].add "picker"
    ""

suite "tasks.json and package.json come first":

  test ".vscode/tasks.json beside build.yaml: its build tasks only, isDefault the default":
    let asked = new seq[string]
    let c = loadProjectBuildTasks(readerOf({
      ".vscode/tasks.json": TwoBuildTasksJson,
      BuildTasksFile: BuildYaml}.toTable, asked), projectVars())
    checkpoint(c.problems.join(" | "))
    ck c.problems.len == 0
    # The test-group task is not a build task; build.yaml's are not listed.
    ck c.names == @["compile", "release"]
    ck c.source == ".vscode/tasks.json"
    ck not c.inferred
    let d = c.defaultTask
    ck d.found
    ck d.task.name == "release"
    ck d.task.command == "make release"
    ck d.task.cwd == "packages/app"
    ck d.task.group == btgBuild
    # A task's arguments follow its command on the shell line.
    ck c.tasks[0].command == "make -C src all"
    ck not c.tasks[0].isDefault
    # build.yaml's tasks are not used when tasks.json declares a build task:
    # it is asked for only to say that it is ignored.
    ck asked[] == @[".vscode/tasks.json", "package.json", BuildTasksFile]
    # The picker: the default first, then the file's order, then the words.
    ck labels(buildTaskEntries(c)) ==
      @["release", "compile", "stop", "clear", "history"]
    ck pickerNote(c) == YamlIgnoredForTasksJson

  test "`:build` runs the tasks.json default, in its cwd":
    let c = load({".vscode/tasks.json": TwoBuildTasksJson}.toTable)
    let log = new seq[string]
    let host = recordingHost(log)
    ck runBuildVerb(host, c, parseBuildVerb(":build")) ==
      "running task release: make release"
    ck log[] == @["make release @ /p/packages/app [release]"]
    ck runBuildVerb(host, c, parseBuildVerb(":build: compile")) ==
      "running task compile: make -C src all"
    ck log[^1] == "make -C src all @ /p [compile]"

  test "only package.json with a build script: that task, run with npm":
    let asked = new seq[string]
    let c = loadProjectBuildTasks(readerOf({
      "package.json": PackageJsonWithBuild}.toTable, asked), projectVars())
    checkpoint(c.problems.join(" | "))
    ck c.problems.len == 0
    ck c.names == @["npm: build"]
    ck c.tasks[0].command == "npm run build"
    ck c.tasks[0].group == btgBuild
    ck c.tasks[0].cwd == ""
    ck c.source == "package.json"
    # The only build task is the default.
    ck c.defaultTask.found
    ck c.defaultTask.task.name == "npm: build"
    ck pickerNote(c) == ""
    # build.yaml is asked for only to say whether it is ignored: it is not
    # there, so nothing is said.
    ck asked[] == @[".vscode/tasks.json", "tasks.json", "package.json",
                    BuildTasksFile]
    let log = new seq[string]
    ck runBuildVerb(recordingHost(log), c, parseBuildVerb(":build: npm: build")) ==
      "running task npm: build: npm run build"
    ck log[] == @["npm run build @ /p [npm: build]"]

  test "a root tasks.json is read when .vscode/tasks.json is absent":
    let asked = new seq[string]
    var c = loadProjectBuildTasks(readerOf({
      "tasks.json": RootTasksJson, BuildTasksFile: BuildYaml}.toTable, asked),
      projectVars())
    ck c.names == @["build app"]
    ck c.tasks[0].command == "cargo build"
    ck c.source == "tasks.json"
    ck c.defaultTask.task.name == "build app"
    ck asked[] == @[".vscode/tasks.json", "tasks.json", "package.json",
                    BuildTasksFile]
    # The note names the file that declared the tasks, the root one here.
    ck pickerNote(c) == BuildTasksFile &
                        " is ignored: tasks.json declares the build tasks"
    # Both exist: `.vscode/tasks.json` is the project's, and the root one is
    # not read.
    asked[].setLen(0)
    c = loadProjectBuildTasks(readerOf({
      ".vscode/tasks.json": TwoBuildTasksJson,
      "tasks.json": RootTasksJson}.toTable, asked), projectVars())
    ck c.names == @["compile", "release"]
    ck "tasks.json" notin asked[]

  test "tasks.json and package.json together: both, tasks.json's first":
    var c = load({".vscode/tasks.json": TwoBuildTasksJson,
                  "package.json": PackageJsonWithBuild,
                  BuildTasksFile: BuildYaml}.toTable)
    ck c.names == @["compile", "release", "npm: build"]
    ck c.defaultTask.task.name == "release"
    # No isDefault and more than one build task: no default, `:build` asks.
    c = load({"tasks.json": RootTasksJson,
              "package.json": PackageJsonWithBuild}.toTable)
    ck c.names == @["build app", "npm: build"]
    ck not c.defaultTask.found
    let log = new seq[string]
    discard runBuildVerb(recordingHost(log), c, parseBuildVerb(":build"))
    ck log[] == @["picker"]

  test "a tasks.json task called npm: build is the script's, not a second task":
    let c = load({".vscode/tasks.json": """{"tasks": [
      {"label": "npm: build", "type": "shell", "group": "build",
       "command": "npm run build -- --mode production"}]}""",
                  "package.json": PackageJsonWithBuild}.toTable)
    checkpoint(c.problems.join(" | "))
    ck c.problems.len == 0
    ck c.names == @["npm: build"]
    ck c.tasks.len == 1 and
      c.tasks[0].command == "npm run build -- --mode production"
    ck c.source == ".vscode/tasks.json"

  test "an npm task in tasks.json runs its script, and stands for package.json's":
    let c = load({".vscode/tasks.json": """{"tasks": [
      {"type": "npm", "script": "build",
       "group": {"kind": "build", "isDefault": true}},
      {"type": "npm", "script": "bundle", "path": "web/", "group": "build"}]}""",
                  "package.json": PackageJsonWithBuild}.toTable)
    checkpoint(c.problems.join(" | "))
    ck c.problems.len == 0
    # Named as VS Code names them; the first is package.json's build script,
    # so that script is not listed a second time.
    ck c.names == @["npm: build", "npm: bundle - web"]
    ck c.defaultTask.task.name == "npm: build"
    let log = new seq[string]
    let host = recordingHost(log)
    ck runBuildVerb(host, c, parseBuildVerb(":build")) ==
      "running task npm: build: npm run build"
    ck runBuildVerb(host, c, parseBuildVerb(":build: npm: bundle - web")) ==
      "running task npm: bundle - web: npm run bundle"
    # The second runs in the folder its `path` names.
    ck log[] == @["npm run build @ /p [npm: build]",
                  "npm run bundle @ /p/web [npm: bundle - web]"]

suite "build.yaml, then the session's command, then nothing":

  test "control: only build.yaml lists its tasks, as it always did":
    let c = load({BuildTasksFile: BuildYaml}.toTable)
    ck c == loadBuildTasks(BuildYaml, fileFound = true)
    ck c.names == @["default", "lint"]
    ck c.source == BuildTasksFile
    ck c.defaultTask.task.name == "default"
    ck c.tasks[0].problemMatcher == "nim"
    ck c.tasks[1].group == btgNone
    ck c.tasks[0].line == 2

  test "build.yaml when tasks.json and package.json declare no build task":
    var c = load({".vscode/tasks.json": OnlyTestTasksJson,
                  "package.json": PackageJsonWithoutBuild,
                  BuildTasksFile: BuildYaml}.toTable)
    ck c.names == @["default", "lint"]
    ck c.source == BuildTasksFile
    ck c.problems.len == 0
    # And then the session's build command, when there is no build.yaml.
    c = load({".vscode/tasks.json": OnlyTestTasksJson}.toTable,
             inferred = "make app")
    ck c.inferred
    ck c.names == @["default"]
    ck c.defaultTask.task.command == "make app"
    # A build.yaml, even an empty one, is the project's word: nothing is
    # inferred.
    c = load({BuildTasksFile: ""}.toTable, inferred = "make app")
    ck c.tasks.len == 0
    ck not c.inferred
    # A declared build task outranks the session's command too.
    c = load({"package.json": PackageJsonWithBuild}.toTable,
             inferred = "make app")
    ck c.names == @["npm: build"]
    ck not c.inferred

  test "build.yaml beside declared build tasks is ignored, and the picker says so":
    var c = load({".vscode/tasks.json": TwoBuildTasksJson,
                  BuildTasksFile: BuildYaml}.toTable)
    ck c.names == @["compile", "release"]
    ck c.problems.len == 0
    ck c.notes == @[YamlIgnoredForTasksJson]
    ck pickerNote(c) == YamlIgnoredForTasksJson
    # package.json alone declares one: the note names package.json.
    c = load({"package.json": PackageJsonWithBuild,
              BuildTasksFile: BuildYaml}.toTable)
    ck c.names == @["npm: build"]
    ck c.notes == @[".codetracer/build.yaml is ignored: " &
                    "package.json declares the build tasks"]
    # A problem is said first, and the note is counted after it.
    c = load({".vscode/tasks.json": TwoBuildTasksJson,
              "package.json": "{ not json",
              BuildTasksFile: BuildYaml}.toTable)
    ck c.problems.len == 1
    ck pickerNote(c) == c.problems.join & " (and 1 more)"
    # No build.yaml, or build.yaml used: nothing to say.
    ck load({".vscode/tasks.json": TwoBuildTasksJson}.toTable).notes.len == 0
    ck load({BuildTasksFile: BuildYaml}.toTable).notes.len == 0

  test "no file and no command: no task, and the sentence names tasks.json first":
    let asked = new seq[string]
    let c = loadProjectBuildTasks(readerOf(initTable[string, string](), asked),
                                  projectVars())
    ck c.tasks.len == 0
    ck c.problems.len == 0
    ck c.source == ""
    ck asked[] == @[".vscode/tasks.json", "tasks.json", "package.json",
                    BuildTasksFile]
    ck NoBuildTasksText == NoTasksSentence
    ck pickerNote(c) == NoTasksSentence
    let log = new seq[string]
    ck runBuildVerb(recordingHost(log), c, parseBuildVerb(":build")) ==
      NoTasksSentence
    ck log[].len == 0
    # A host with no reader has no folder to read: no task either.
    ck loadProjectBuildTasks(nil, projectVars()).tasks.len == 0

suite "the default, ambiguity and what could not be read":

  test "two isDefault build tasks: neither is the default, and it is said":
    const TwoDefaults = """{"tasks": [
      {"label": "a", "command": "make a", "group": {"kind": "build", "isDefault": true}},
      {"label": "b", "command": "make b", "group": {"kind": "build", "isDefault": true}},
      {"label": "c", "command": "make c", "group": "build"}]}"""
    const Reordered = """{"tasks": [
      {"label": "c", "command": "make c", "group": "build"},
      {"label": "b", "command": "make b", "group": {"kind": "build", "isDefault": true}},
      {"label": "a", "command": "make a", "group": {"kind": "build", "isDefault": true}}]}"""
    for (text, named) in [(TwoDefaults, "\"a\" and \"b\""),
                          (Reordered, "\"b\" and \"a\"")]:
      let c = load({".vscode/tasks.json": text}.toTable)
      ck c.tasks.len == 3
      ck not c.defaultTask.found
      ck c.problems == @["tasks.json: tasks " & named &
                         " both say isDefault; none is the default"]
      ck pickerNote(c) == c.problems[0]
      let log = new seq[string]
      discard runBuildVerb(recordingHost(log), c, parseBuildVerb(":build"))
      ck log[] == @["picker"]

  test "two build.yaml defaults: none is the default, and the tasks are named":
    # A task named default, or the only build task, stands in for a default
    # the file did not mark; neither stands in for one it marked twice.
    const TwoDefaults = "tasks:\n" &
      "  debug:\n    command: make debug\n    default: true\n" &
      "  release:\n    command: make release\n    default: true\n" &
      "  default:\n    command: make\n"
    const TwoNamed = ".codetracer/build.yaml: tasks \"debug\" and " &
      "\"release\" both say default: true; none is the default"
    var c = load({BuildTasksFile: TwoDefaults}.toTable)
    ck c.names == @["debug", "release", "default"]
    ck not c.defaultTask.found
    ck c.problems == @[TwoNamed]
    ck pickerNote(c) == TwoNamed
    # The picker lists them as the file does, and `:build` opens it.
    ck labels(buildTaskEntries(c)) ==
      @["debug", "release", "default", "stop", "clear", "history"]
    let log = new seq[string]
    discard runBuildVerb(recordingHost(log), c, parseBuildVerb(":build"))
    ck log[] == @["picker"]
    # Three, one of them the only build task: none, and all three named.
    const ThreeDefaults = "tasks:\n" &
      "  build:\n    command: make\n    default: true\n" &
      "  check:\n    command: make check\n    group: test\n    default: true\n" &
      "  lint:\n    command: make lint\n    group: test\n    default: true\n"
    c = load({BuildTasksFile: ThreeDefaults}.toTable)
    ck not c.defaultTask.found
    ck c.problems == @[".codetracer/build.yaml: tasks \"build\", \"check\" " &
                       "and \"lint\" all say default: true; none is the default"]

  test "a broken tasks.json is said and does not hide build.yaml's tasks":
    let c = load({".vscode/tasks.json": "{ not json",
                  BuildTasksFile: BuildYaml}.toTable)
    ck c.names == @["default", "lint"]
    ck c.problems.len == 1
    ck c.problems[0].startsWith("tasks.json is not valid JSON")
    ck pickerNote(c) == c.problems[0]

  test "an unusable task is said and left out; the others are listed":
    let c = load({".vscode/tasks.json": """{"tasks": [
      {"label": "no command", "group": "build"},
      {"label": "ok", "command": "make", "group": "build"},
      {"label": "ok", "command": "make again", "group": "build"}]}""",
                  "package.json": """{"scripts": {"build": 7}}"""}.toTable)
    checkpoint(c.problems.join(" | "))
    ck c.names == @["ok"]
    ck c.tasks[0].command == "make"
    ck c.problems == @[
      "tasks.json: task \"no command\" has no `command`",
      "tasks.json: task \"ok\" is declared twice",
      "package.json: script \"build\" is not a command string"]
    # The one usable build task is the default.
    ck c.defaultTask.task.name == "ok"

  test "a cwd that is absolute on Windows is taken as written":
    # `${workspaceFolder}` on Windows is `C:\…`, so a task's cwd can be.
    for cwd in ["C:\\proj\\app", "d:/proj/app", "\\\\server\\share\\app",
                "\\proj\\app", "/proj/app"]:
      ck workingDirectoryOf(BuildTask(cwd: cwd), "C:\\proj") == cwd
    # A relative one is still under the project folder (Windows reads `/`).
    ck workingDirectoryOf(BuildTask(cwd: "app"), "C:\\proj") == "C:\\proj/app"

  test "arguments are quoted for the shell the task runs in":
    let c = load({"tasks.json": """{"tasks": [{"label": "q", "group": "build",
      "command": "gcc", "args": ["-o", "out dir/app", "it's.c", "a;b", "",
                                 "-DNAME=$HOME", "x.c"]}]}"""}.toTable)
    ck c.tasks.len == 1
    ck c.tasks[0].command ==
      "gcc -o 'out dir/app' 'it'\\''s.c' 'a;b' '' '-DNAME=$HOME' x.c"

  when not defined(js):
    test "a project folder on disk, read as the terminal and GPUI hosts read it":
      let dir = createTempDir("ct-build-task-sources-", "")
      defer: removeDir(dir)
      createDir(dir / ".vscode")
      createDir(dir / ".codetracer")
      writeFile(dir / ".vscode" / "tasks.json", TwoBuildTasksJson)
      writeFile(dir / BuildTasksFile, BuildYaml)
      let read = proc(relative: string): BuildTaskFileRead =
        let file = dir / relative
        if fileExists(file): BuildTaskFileRead(found: true, text: readFile(file))
        else: BuildTaskFileRead(found: false)
      let vars = TaskVariables(workspaceFolder: dir)
      var c = loadProjectBuildTasks(read, vars)
      ck c.names == @["compile", "release"]
      ck c.defaultTask.task.name == "release"
      # The files are read again whenever tasks are asked for: without
      # tasks.json, build.yaml's tasks are the project's.
      removeFile(dir / ".vscode" / "tasks.json")
      c = loadProjectBuildTasks(read, vars)
      ck c.names == @["default", "lint"]
      writeFile(dir / "package.json", PackageJsonWithBuild)
      c = loadProjectBuildTasks(read, vars)
      ck c.names == @["npm: build"]

suite "tasks.json as VS Code reads it":

  test "VS Code's template, comments and trailing commas, is read on every backend":
    let c = load({".vscode/tasks.json": VsCodeTemplateTasksJson,
                  BuildTasksFile: BuildYaml}.toTable)
    checkpoint(c.problems.join(" | "))
    ck c.problems.len == 0
    ck c.names == @["build"]
    ck c.source == ".vscode/tasks.json"
    ck c.defaultTask.task.name == "build"
    # No problem to say: the picker's line is the build.yaml beside it.
    ck pickerNote(c) == YamlIgnoredForTasksJson

  test "the folder and environment variables are substituted, and the task runs there":
    let c = load({".vscode/tasks.json": WorkspaceFolderTasksJson}.toTable)
    checkpoint(c.problems.join(" | "))
    ck c.problems.len == 0
    ck c.tasks[0].cwd == "/p/packages/app"
    ck c.tasks[0].command == "make -C /p/src CFLAGS=-O2"
    let log = new seq[string]
    ck runBuildVerb(recordingHost(log), c, parseBuildVerb(":build")) ==
      "running task app: make -C /p/src CFLAGS=-O2"
    ck log[] == @["make -C /p/src CFLAGS=-O2 @ /p/packages/app [app]"]
    # A host that knows no folder cannot run it, and says so.
    let blind = loadProjectBuildTasks(
      readerOf({".vscode/tasks.json": WorkspaceFolderTasksJson}.toTable),
      TaskVariables())
    ck blind.tasks.len == 0
    ck blind.problems == @["tasks.json: task \"app\" uses ${workspaceFolder}, " &
                           "which CodeTracer cannot substitute; not offered"]

  test "the C/C++ extension's active-file task is refused, and build.yaml is read":
    let c = load({".vscode/tasks.json": CppActiveFileTasksJson,
                  BuildTasksFile: BuildYaml}.toTable)
    ck c.names == @["default", "lint"]
    ck c.source == BuildTasksFile
    ck c.problems == @["tasks.json: task \"C/C++: g++ build active file\" " &
                       "uses ${file}, which CodeTracer cannot substitute; not offered"]
    ck pickerNote(c) == c.problems[0]
    # With no build.yaml either, nothing is run in its place.
    let alone = load({".vscode/tasks.json": CppActiveFileTasksJson}.toTable)
    ck alone.tasks.len == 0
    ck pickerNote(alone) == alone.problems[0]

  test "what is wrong with a test task or another script is not the build picker's":
    let c = load({".vscode/tasks.json": TestTaskProblemsJson,
                  "package.json": """{"scripts": {"lint": 3, "build": "tsc"}}"""}.toTable)
    checkpoint(c.problems.join(" | "))
    ck c.names == @["compile", "npm: build"]
    ck c.problems.len == 0
    ck pickerNote(c) == ""

whenEveryTestRan "every assertion ran":
  # The runtime count `ci/lib/run-nim-test-lane.sh` reads for this file.
  echo "CHECKS: " & $asserted
  checkpoint("asserted: " & $asserted)
  check asserted == ExpectedAssertions
