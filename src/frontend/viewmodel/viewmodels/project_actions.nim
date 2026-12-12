## viewmodels/project_actions.nim
##
## VN-M3 — the project's own actions, read rather than invented.
##
## `codetracer-specs/Planned-Features/Noir-Studio.md` §9.3 is unusually
## prescriptive about this, and the prescription is a refusal:
##
##   "**The shape is `tasks.json` and `package.json` scripts**, which is a form
##    developers already understand and which requires the studio to define no
##    schema of its own — the project declares its actions or it does not."
##
##   "**Actions are the project's**, not ours. We surface what a project
##    declares and invent no manifest of our own."
##
## So this module has no opinion about verification, about Noir, or about
## Verno. It reads two file formats developers already write and produces a
## flat list of things the omnibar can run. `verification_vm` then *recognises*
## one of those actions as a Verno invocation, which is an adapter noticing its
## own producer — not a manifest field CodeTracer asked the project to add.
## Delete `verification_vm` and this module still works; delete the project's
## `tasks.json` and CodeTracer offers nothing, which is the correct behaviour
## rather than a gap.
##
## Two consequences worth stating, because both are deliberate:
##
## 1. **No built-in action exists.** There is no `defaultActions()`, no
##    "Verify" entry synthesised for Noir packages. A project with no
##    declaration yields an empty set. Inventing an action would mean
##    inventing the command line to run it with, and a wrong command line
##    surfaced as an IDE feature is worse than no feature.
##
## 2. **A malformed declaration is reported, not skipped.** `problems` carries
##    one line per declaration this module could not use. Silently dropping a
##    task the developer wrote produces the worst bug shape there is: the
##    action they can see in their editor is missing from ours and nothing
##    says why.
##
## Everything here is pure and plain-valued — `string`, `bool`, `seq`, no
## `cstring`, no file access — so it compiles and is asserted on both the C
## (`vm-unit`) and JS (`vm-unit-js`) backends. Reading the files off disk and
## running one of them is a host concern and lives in
## `../host/project_action_runner.nim`. The one thing a host hands in rather
## than a value is `TaskVariables.env`, its own environment lookup, for
## `${env:NAME}`.

import std/[json, options, strutils]

import ../store/types

type
  ProjectActionSource* = enum
    ## Which of §9.3's two forms declared this action.
    pasTasksJson = "tasks.json"
    pasPackageJson = "package.json"

  ProjectActionGroup* = enum
    ## VS Code's `group` field, narrowed to the values it defines plus
    ## "unset". Nothing in CodeTracer branches on this; it exists so the
    ## omnibar can sort and label rows the way the project meant them.
    pagNone = ""
    pagBuild = "build"
    pagTest = "test"

  ProjectAction* = object
    ## One runnable action a project declared.
    id*: string
      ## Stable identity, `<source>:<label>`. Used as the omnibar row key and
      ## as the run id, so two runs of the same action are the same row.
    label*: string
      ## What the developer called it. Never rewritten. An npm task with no
      ## `label` has the name VS Code gives it (`NpmTask.defaultLabel`).
    detail*: string
      ## VS Code's `detail`, or the raw script body for a `package.json`
      ## script — in both cases the project's own words.
    command*: string
      ## The executable. For a `package.json` script this is the whole script
      ## line, because npm scripts are shell strings and splitting one
      ## correctly is a shell parser's job, not ours.
    args*: seq[string]
      ## Arguments, verbatim, in order. Empty for `package.json` scripts.
    cwd*: string
      ## `options.cwd` when the task set one, otherwise empty, meaning "the
      ## project root". Not resolved here — resolution needs a filesystem.
    group*: ProjectActionGroup
    isDefault*: bool
      ## VS Code's `group.isDefault`. Only the object spelling can set it:
      ## `"group": "build"` is the bare form and carries no such flag, so it
      ## reads as `false`.
      ##
      ## Carried rather than dropped because it is what makes
      ## `Edit-Mode-Toolbar.md` §7.1 step 1 — *"`group.kind == build` **and**
      ## `isDefault`"* — expressible at all. `parseGroup` used to read `kind`
      ## and discard this, so selection had nothing to select on and the only
      ## remaining rule would have been array position. §7.2 is explicit that
      ## it must never be: a build that silently ran a different task after
      ## somebody reordered the file leaves no trace in the UI.
    isBackground*: bool
      ## The task declared itself long-running. Advisory only: §9.3's process
      ## model treats *every* action as potentially long-running, because a
      ## proof attempt that takes four minutes is not distinguishable up front
      ## from one that takes four seconds.
    source*: ProjectActionSource

  ProjectActionSet* = object
    actions*: seq[ProjectAction]
    problems*: seq[string]
      ## One line per declaration that could not be read. See rule 2 above.

  TaskVariables* = object
    ## What the host knows for the VS Code variables a `tasks.json` task may
    ## write in its `command`, `args` and `options.cwd`
    ## (https://code.visualstudio.com/docs/reference/variables-reference).
    ## `parseTasksJson` substitutes the ones whose value needs no open editor
    ## and no VS Code setting; a task that uses any other is reported and not
    ## offered (`substituteTaskVariables`), because running it with the
    ## variable left in would run a different command than VS Code runs.
    ##
    ## The default value knows nothing: every variable then refuses its task,
    ## which is what a reader with no project folder can honestly do.
    workspaceFolder*: string
      ## The project folder, as the host names it (`${workspaceFolder}`,
      ## `${cwd}`, and the folder's name for `${workspaceFolderBasename}`).
      ## "" when the host knows no folder.
    windows*: bool
      ## The task runs on Windows: `${pathSeparator}` and `${/}` are `\`
      ## there and `/` elsewhere, and `\` also separates the folder's name.
    env*: proc(name: string): string {.closure.}
      ## The value of an environment variable of the process the task runs
      ## under, "" when it is unset (as VS Code reads `${env:NAME}`). `nil`
      ## when the host cannot read its environment.

const
  TasksJsonNames* = [".vscode/tasks.json", "tasks.json"]
    ## §9.3's task files, relative to the project root, in order of
    ## preference: a host reads the first that exists.
  PackageJsonName* = "package.json"

proc `==`*(a, b: ProjectAction): bool {.noSideEffect.} =
  a.id == b.id and a.label == b.label and a.detail == b.detail and
    a.command == b.command and a.args == b.args and a.cwd == b.cwd and
    a.group == b.group and a.isDefault == b.isDefault and
    a.isBackground == b.isBackground and a.source == b.source

proc commandLine*(action: ProjectAction): string {.noSideEffect.} =
  ## The action as one line, for display and for the `commandLine` field of a
  ## run summary. Quoted only where an argument contains a space, because the
  ## point is to be readable and recognisable, not to be re-parsed.
  result = action.command
  for arg in action.args:
    result.add ' '
    if arg.len == 0 or arg.contains(' '):
      result.add '"' & arg & '"'
    else:
      result.add arg

proc launchArgv*(action: ProjectAction; windows: bool): seq[string]
    {.noSideEffect.} =
  ## The argv this action becomes, on every host that launches one.
  ##
  ## A `tasks.json` task is a program plus arguments and is launched directly —
  ## no shell, so no quoting hazard. A `package.json` script is a shell string
  ## by definition (`verno fv && echo ok` is a legal one), so it goes to the
  ## platform's shell verbatim rather than being split on whitespace into a
  ## command the project did not write.
  case action.source
  of pasTasksJson:
    @[action.command] & action.args
  of pasPackageJson:
    if windows: @["cmd", "/C", action.command]
    else: @["/bin/sh", "-c", action.command]

proc readJson(text, what: string; doc: var JsonNode): string =
  ## Parse, or say why not. Returns "" on success and a problem line
  ## otherwise.
  ##
  ## The two handlers are not belt and braces. On the C backend `parseJson`
  ## raises a Nim `JsonParsingError`, which `CatchableError` catches. On the
  ## JS backend it delegates to `JSON.parse`, whose throw arrives as a
  ## **foreign** exception that no typed Nim handler catches at all — so
  ## without the bare `except` below, a malformed `tasks.json` takes down the
  ## renderer instead of producing a problem line. That is a real defect this
  ## module shipped with until the `vm-unit-js` lane ran the same suite on the
  ## backend the web debugger actually uses.
  try:
    doc = parseJson(text)
    return ""
  except CatchableError as err:
    return what & " is not valid JSON: " & err.msg
  except:
    return what & " is not valid JSON"

proc jsoncAsJson*(text: string): string {.noSideEffect.} =
  ## `text`, a JSON-with-comments document as VS Code reads `tasks.json`
  ## (https://code.visualstudio.com/docs/languages/json#_json-with-comments),
  ## as strict JSON: every `//` and `/* */` comment outside a string, and
  ## every comma that only a `}` or `]` follows, turned into spaces.
  ##
  ## Needed because the two backends disagree: on the C backend `parseJson`
  ## skips comments and a trailing comma, while on the JavaScript backend it
  ## is `JSON.parse`, which refuses both. VS Code's own template opens with a
  ## `//` line, so without this the desktop read the most common `tasks.json`
  ## there is as invalid JSON while the terminal read it. A comment's line
  ## breaks are kept, and nothing moves, so a parse error still points at
  ## the line and column the developer wrote. Strings are copied untouched,
  ## escapes included, so `"https://…"` keeps its `//`.
  var blanked = newStringOfCap(text.len)
  var i = 0
  var inString = false
  while i < text.len:
    let c = text[i]
    if inString:
      blanked.add c
      if c == '\\' and i + 1 < text.len:
        blanked.add text[i + 1]
        i += 2
        continue
      if c == '"':
        inString = false
      inc i
    elif c == '"':
      inString = true
      blanked.add c
      inc i
    elif c == '/' and i + 1 < text.len and text[i + 1] == '/':
      while i < text.len and text[i] notin {'\n', '\r'}:
        blanked.add ' '
        inc i
    elif c == '/' and i + 1 < text.len and text[i + 1] == '*':
      blanked.add "  "
      i += 2
      while i < text.len and not (text[i] == '*' and i + 1 < text.len and
                                  text[i + 1] == '/'):
        blanked.add(if text[i] in {'\n', '\r'}: text[i] else: ' ')
        inc i
      if i < text.len:
        # The closing `*/`. An unclosed comment runs to the end of the text,
        # which then is not a whole document and is reported as such.
        blanked.add "  "
        i += 2
    else:
      blanked.add c
      inc i
  # A second pass, over text with no comments left, so a comment between a
  # comma and the `}` it precedes does not hide that the comma is trailing.
  result = blanked
  inString = false
  i = 0
  while i < blanked.len:
    let c = blanked[i]
    if inString:
      if c == '\\':
        inc i
      elif c == '"':
        inString = false
    elif c == '"':
      inString = true
    elif c == ',':
      var next = i + 1
      while next < blanked.len and blanked[next] in {' ', '\t', '\n', '\r'}:
        inc next
      if next < blanked.len and blanked[next] in {'}', ']'}:
        result[i] = ' '
    inc i

proc folderName(folder: string; windows: bool): string {.noSideEffect.} =
  ## The last segment of `folder`, ignoring a trailing separator.
  let separators = if windows: {'/', '\\'} else: {'/'}
  var last = folder.len
  while last > 0 and folder[last - 1] in separators:
    dec last
  var first = last
  while first > 0 and folder[first - 1] notin separators:
    dec first
  folder[first ..< last]

proc taskVariableValue(name: string; vars: TaskVariables): Option[string] =
  ## The value of the variable written `${name}`, or none when CodeTracer
  ## cannot know it. The names VS Code gives a value without an open editor
  ## or a setting, with its deprecated spellings of the first two
  ## (`workspaceRoot`, `workspaceRootFolderName`); `${cwd}` is the folder,
  ## which is what VS Code gives a task that belongs to one.
  case name
  of "workspaceFolder", "workspaceRoot", "cwd":
    if vars.workspaceFolder.len > 0: some(vars.workspaceFolder)
    else: none(string)
  of "workspaceFolderBasename", "workspaceRootFolderName":
    if vars.workspaceFolder.len > 0:
      some(folderName(vars.workspaceFolder, vars.windows))
    else: none(string)
  of "pathSeparator", "/":
    some(if vars.windows: "\\" else: "/")
  else:
    const EnvPrefix = "env:"
    if name.len > EnvPrefix.len and name.startsWith(EnvPrefix) and
       not vars.env.isNil:
      some(vars.env(name[EnvPrefix.len .. ^1]))
    else:
      # `${file}` and the other editor variables, `${input:…}`,
      # `${command:…}`, `${config:…}`, a folder named in a multi-root
      # workspace, and any name VS Code does not define (which VS Code would
      # leave for the shell, and our quoting would not).
      none(string)

proc substituteTaskVariables*(text: string; vars: TaskVariables):
    tuple[text, refused: string] =
  ## `text` with each `${name}` replaced by its value, once, left to right, as
  ## VS Code resolves them (a value is not searched for variables again).
  ## `refused` is the first variable CodeTracer cannot give a value to,
  ## written as in the file (`${file}`), and then `text` is not to be used;
  ## it is "" when every variable was substituted. A `${` with no `}` after
  ## it is not a variable and stays as written.
  var i = 0
  while i < text.len:
    if text[i] == '$' and i + 1 < text.len and text[i + 1] == '{':
      let close = text.find('}', i + 2)
      if close < 0:
        result.text.add text[i .. ^1]
        break
      let value = taskVariableValue(text[i + 2 ..< close], vars)
      if value.isNone:
        result.refused = text[i .. close]
        return
      result.text.add value.get
      i = close + 1
    else:
      result.text.add text[i]
      inc i

proc parseGroup(node: JsonNode): tuple[group: ProjectActionGroup;
                                       isDefault: bool] =
  ## VS Code allows `"group": "test"` and
  ## `"group": {"kind": "test", "isDefault": true}`. Both are common in the
  ## wild, so both are read.
  ##
  ## Returns a pair rather than a group: `isDefault` is the field §7.1's first
  ## selection step is written in terms of, and returning only the kind is what
  ## made that step inexpressible.
  if node.isNil:
    return (pagNone, false)
  var raw = ""
  var isDefault = false
  case node.kind
  of JString:
    raw = node.getStr
  of JObject:
    if node.hasKey("kind") and node["kind"].kind == JString:
      raw = node["kind"].getStr
    if node.hasKey("isDefault") and node["isDefault"].kind == JBool:
      isDefault = node["isDefault"].getBool
  else:
    return (pagNone, false)
  for value in ProjectActionGroup:
    if $value == raw:
      return (value, isDefault)
  # An unknown kind is `pagNone` and not a problem line (EMT-A10), and it
  # cannot be a default of a group CodeTracer does not understand.
  (pagNone, false)

type
  NpmTask = object
    ## VS Code's npm task, `"type": "npm"`: a `package.json` script named by
    ## `script`, run as `npm run <script>` in the folder `path` names (the
    ## project folder when there is none), instead of a `command`. VS Code
    ## writes one into `tasks.json` when a detected npm script is customised.
    ## https://code.visualstudio.com/docs/editor/tasks#_customizing-autodetected-tasks
    isNpm: bool
    script: string
    path: string
      ## Relative to the project folder, without the `/` VS Code ends it with.

proc npmTaskOf(entry: JsonNode): NpmTask =
  ## The npm task `entry` declares; `isNpm` false when it is another type.
  if not (entry.hasKey("type") and entry["type"].kind == JString and
          entry["type"].getStr == "npm"):
    return
  result.isNpm = true
  if entry.hasKey("script") and entry["script"].kind == JString:
    result.script = entry["script"].getStr
  if entry.hasKey("path") and entry["path"].kind == JString:
    result.path = entry["path"].getStr.strip(leading = false, chars = {'/', '\\'})

proc defaultLabel(npm: NpmTask): string =
  ## What VS Code calls an npm task that has no `label`: `npm: <script>`,
  ## with the folder after it when the `package.json` is not the project
  ## folder's (`npm: build - packages/app`).
  "npm: " & npm.script & (if npm.path.len > 0: " - " & npm.path else: "")

proc parseTasksJson*(text: string; vars = TaskVariables();
                     onlyGroup = none(ProjectActionGroup)): ProjectActionSet =
  ## Read a VS Code `tasks.json`.
  ##
  ## Deliberately tolerant in one direction only: an entry missing the fields
  ## needed to *run* it (a label, a command) is reported as a problem rather
  ## than guessed at, while unknown fields — `problemMatcher`, `presentation`,
  ## `dependsOn` and the rest — are ignored without comment. CodeTracer does
  ## not implement VS Code's task semantics and must not pretend a
  ## `dependsOn` chain was honoured.
  ##
  ## The one task type read for what it is: an npm task (`"type": "npm"`)
  ## names a `package.json` script instead of a command, and runs as
  ## `npm run <script>` (`NpmTask`). One that names no script is a problem.
  ##
  ## The file is read as VS Code reads it: comments and trailing commas are
  ## allowed (`jsoncAsJson`), and the variables `vars` can give a value to
  ## are substituted in `command`, `args` and `options.cwd`
  ## (`substituteTaskVariables`). A task that uses one it cannot is a problem
  ## and is not offered, like a task whose arguments cannot be read.
  ##
  ## `onlyGroup`, when given, reads only the tasks of that group: the others
  ## are neither returned nor reported, so a reader that wants the build
  ## tasks is not told what is wrong with a test task. A problem with the
  ## file itself, or with an entry that is not even an object, is reported
  ## either way.
  if text.strip().len == 0:
    return ProjectActionSet()
  var doc: JsonNode
  let problem = readJson(jsoncAsJson(text), "tasks.json", doc)
  if problem.len > 0:
    return ProjectActionSet(problems: @[problem])
  if doc.isNil or doc.kind != JObject:
    return ProjectActionSet(problems: @["tasks.json does not contain a JSON object"])
  if not doc.hasKey("tasks"):
    return ProjectActionSet()
  let tasks = doc["tasks"]
  if tasks.kind != JArray:
    return ProjectActionSet(problems: @["tasks.json: `tasks` is not an array"])

  for index, entry in tasks.getElems:
    if entry.kind != JObject:
      result.problems.add "tasks.json: task #" & $index & " is not an object"
      continue
    let parsedGroup = parseGroup(if entry.hasKey("group"): entry["group"] else: nil)
    if onlyGroup.isSome and parsedGroup.group != onlyGroup.get:
      continue   # another group's task: not this reader's to offer or report
    let npm = npmTaskOf(entry)
    var label =
      if entry.hasKey("label") and entry["label"].kind == JString: entry["label"].getStr
      else: ""
    if label.len == 0 and npm.script.len > 0:
      label = npm.defaultLabel
    if npm.isNpm and npm.script.len == 0:
      result.problems.add "tasks.json: " &
        (if label.len > 0: "task \"" & label & "\"" else: "task #" & $index) &
        " is an npm task that names no script"
      continue
    if label.len == 0:
      result.problems.add "tasks.json: task #" & $index & " has no `label`"
      continue
    let command =
      if npm.isNpm: "npm"
      elif entry.hasKey("command") and entry["command"].kind == JString: entry["command"].getStr
      else: ""
    if command.len == 0:
      result.problems.add "tasks.json: task \"" & label & "\" has no `command`"
      continue

    var args: seq[string] = @[]
    var argsUnreadable = false
    if npm.isNpm:
      args = @["run", npm.script]
    elif entry.hasKey("args"):
      let argsNode = entry["args"]
      if argsNode.kind != JArray:
        argsUnreadable = true
      else:
        for arg in argsNode.getElems:
          if arg.kind == JString:
            args.add arg.getStr
          else:
            argsUnreadable = true
            break
    if argsUnreadable:
      # VS Code permits `{"value": ..., "quoting": ...}` argument objects. We
      # do not implement its quoting rules, and running the task with those
      # arguments dropped would run a *different* command than the developer
      # wrote.
      result.problems.add "tasks.json: task \"" & label &
        "\" has arguments CodeTracer cannot read verbatim; not offered"
      continue

    var cwd = npm.path
    if cwd.len == 0 and entry.hasKey("options") and entry["options"].kind == JObject:
      let options = entry["options"]
      if options.hasKey("cwd") and options["cwd"].kind == JString:
        cwd = options["cwd"].getStr

    # The variables, in the three fields VS Code substitutes them in and
    # CodeTracer reads. The first that cannot be substituted refuses the task.
    let resolvedCommand = substituteTaskVariables(command, vars)
    var refused = resolvedCommand.refused
    var resolvedArgs: seq[string] = @[]
    for arg in args:
      let resolved = substituteTaskVariables(arg, vars)
      if refused.len == 0:
        refused = resolved.refused
      resolvedArgs.add resolved.text
    let resolvedCwd = substituteTaskVariables(cwd, vars)
    if refused.len == 0:
      refused = resolvedCwd.refused
    if refused.len > 0:
      result.problems.add "tasks.json: task \"" & label & "\" uses " & refused &
        ", which CodeTracer cannot substitute; not offered"
      continue

    result.actions.add ProjectAction(
      id: $pasTasksJson & ":" & label,
      label: label,
      detail:
        if entry.hasKey("detail") and entry["detail"].kind == JString: entry["detail"].getStr
        else: "",
      command: resolvedCommand.text,
      args: resolvedArgs,
      cwd: resolvedCwd.text,
      group: parsedGroup.group,
      isDefault: parsedGroup.isDefault,
      isBackground:
        entry.hasKey("isBackground") and entry["isBackground"].kind == JBool and
          entry["isBackground"].getBool,
      source: pasTasksJson,
    )

proc parsePackageScripts*(text: string; onlyScript = ""): ProjectActionSet =
  ## Read the `scripts` map of a `package.json`.
  ##
  ## The whole script line becomes `command` with no `args`. npm scripts are
  ## shell strings — `verno fv && echo done` is a legal one — and a naive
  ## whitespace split would turn some of them into commands that are not what
  ## the project wrote. Handing the line to a shell is the host's job.
  ##
  ## `onlyScript`, when given, reads only the script of that name: the others
  ## are neither returned nor reported. A problem with the file itself is
  ## reported either way.
  if text.strip().len == 0:
    return ProjectActionSet()
  var doc: JsonNode
  let problem = readJson(text, "package.json", doc)
  if problem.len > 0:
    return ProjectActionSet(problems: @[problem])
  if doc.isNil or doc.kind != JObject:
    return ProjectActionSet(problems: @["package.json does not contain a JSON object"])
  if not doc.hasKey("scripts"):
    return ProjectActionSet()
  let scripts = doc["scripts"]
  if scripts.kind != JObject:
    return ProjectActionSet(problems: @["package.json: `scripts` is not an object"])

  for name, body in scripts.pairs:
    if onlyScript.len > 0 and name != onlyScript:
      continue
    if body.kind != JString or body.getStr.strip().len == 0:
      result.problems.add "package.json: script \"" & name & "\" is not a command string"
      continue
    result.actions.add ProjectAction(
      id: $pasPackageJson & ":" & name,
      label: name,
      detail: body.getStr,
      command: body.getStr,
      args: @[],
      cwd: "",
      group: pagNone,
      isBackground: false,
      source: pasPackageJson,
    )

proc collectProjectActions*(tasksJson: string; packageJson: string): ProjectActionSet =
  ## Everything a project declares, in the order §9.3 names the two forms.
  ##
  ## Both are read; neither shadows the other. Two actions can share a label
  ## across the two files and both are offered, distinguished by `id`, because
  ## the alternative is silently hiding one of the developer's own commands.
  let fromTasks = parseTasksJson(tasksJson)
  let fromPackage = parsePackageScripts(packageJson)
  result.actions = fromTasks.actions & fromPackage.actions
  result.problems = fromTasks.problems & fromPackage.problems

proc actionById*(actions: ProjectActionSet; id: string): Option[ProjectAction] {.noSideEffect.} =
  for action in actions.actions:
    if action.id == id:
      return some(action)
  none(ProjectAction)

# ---------------------------------------------------------------------------
# Surfacing — §9.3's "reachable from the omnibar"
# ---------------------------------------------------------------------------

proc matchesQuery*(action: ProjectAction; query: string): bool {.noSideEffect.} =
  ## Substring, case-insensitive, over the label and the command line.
  ##
  ## Not a fuzzy matcher. The palette's existing fuzzy ranking is applied by
  ## the legacy interpreter over its own result set, and re-implementing a
  ## second ranking here would be the bespoke mechanism §9.3 refuses. This is
  ## the filter, and the ordering is the project's own declaration order,
  ## which is the order the developer wrote and can predict.
  if query.len == 0:
    return true
  let needle = query.toLowerAscii
  action.label.toLowerAscii.contains(needle) or
    commandLine(action).toLowerAscii.contains(needle)

proc paletteEntries*(actions: ProjectActionSet;
                     query = ""): seq[CommandPaletteResultEntry] =
  ## The project's actions as omnibar rows.
  ##
  ## `value` is the developer's own label and `snippetSource` is the command
  ## it will run, so the row says what will happen before it happens. Neither
  ## is rewritten: an omnibar that renamed a project's task would make the
  ## action the user picked and the action the project declared two different
  ## things.
  for action in actions.actions:
    if not action.matchesQuery(query):
      continue
    result.add CommandPaletteResultEntry(
      value: action.label,
      valueHighlighted: action.label,
      kind: cprkProjectAction,
      level: cpnlInfo,
      snippetSource: commandLine(action),
    )

proc paletteProblemEntries*(actions: ProjectActionSet):
    seq[CommandPaletteResultEntry] =
  ## The declarations that could not be read, as warning rows.
  ##
  ## They belong in the same list as the actions themselves. A developer
  ## looking for a task they wrote and not finding it needs to be told why in
  ## the place they looked, not in a log.
  for problem in actions.problems:
    result.add CommandPaletteResultEntry(
      value: problem,
      valueHighlighted: problem,
      kind: cprkProjectAction,
      level: cpnlWarning,
    )
