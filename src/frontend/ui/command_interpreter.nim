import
  ui_imports,
  editor

from ../viewmodel/viewmodels/omnibar_vm import classifyOmnibarQuery,
  desktopKindOf, OmnibarMode, omCommand, omProgram, omSymbol, omAgent, omFile,
  omRecording, omBuildTask,
  omTick, CommandPrefix
from ../viewmodel/viewmodels/fuzzy_marks import markMatches, matchPositions

let
  COMMAND_FUZZY_OPTIONS = FuzzyOptions(
    limit: 20,
    allowTypo: true,
    threshold: -10000,
    all: false
  )
  SUBCOMMANDS_FUZZY_OPTIONS = FuzzyOptions(
    limit: 20,
    allowTypo: true,
    threshold: -10000,
    all: true
  )
  # Nothing typed after `:` lists every command, in the menu's order (D-112):
  # `all` returns the whole collection for an empty query.
  ALL_COMMANDS_OPTIONS = FuzzyOptions(
    limit: 1000,
    allowTypo: true,
    threshold: -10000,
    all: true
  )
  # File search matches the path inside the project, so the folders every file
  # shares cannot match a query by themselves (D-112).
  FILE_FUZZY_OPTIONS = FuzzyOptions(
    limit: 20,
    allowTypo: false,
    threshold: -10000,
    all: false
  )

proc clearEmptyTokens(tokens: var seq[string]): seq[string] =
  var whiteSpaceIndex = tokens.find(cstring(" "))

  while whiteSpaceIndex != -1:
    tokens.delete(whiteSpaceIndex)
    whiteSpaceIndex = tokens.find(cstring(" "))

  var emptyIndex = tokens.find(cstring(""))

  while emptyIndex != -1:
    tokens.delete(emptyIndex)
    emptyIndex = tokens.find(cstring(""))

  return tokens

proc parseCommandQuery(self: CommandInterpreter, query: cstring): SearchQuery =
  var tokens = ($query).split(":", 1).mapIt(it.strip())
  let commandName = tokens[0]
  let expectArgs =
    if tokens.len > 1 and self.commands.hasKey(commandName):
      true
    else:
      false

  tokens = tokens.clearEmptyTokens()

  # get args/subcommands if there are any
  let args: seq[cstring] =
    if tokens.len > 1:
      tokens[1].split(",").mapIt(cstring(it.strip()))
    else:
      @[]

  SearchQuery(
    kind: CommandQuery,
    value: commandName,
    args: args,
    expectArgs: expectArgs)

proc parseFileQuery(self: CommandInterpreter, query: cstring): SearchQuery =
  SearchQuery(
    kind: FileQuery,
    value: query)

proc parseAgentQuery(self: CommandInterpreter, query: cstring): SearchQuery =
  SearchQuery(
    kind: AgentQuery,
    value: query
  )

proc parseQuery*(self: CommandInterpreter, query: cstring): SearchQuery =
  ## What an omnibar query means. PLAT-48: the MODE is decided by the shared
  ## Omnibar ViewModel's `classifyOmnibarQuery` — the same function the
  ## terminal's and the GPUI window's omnibars call — so a query cannot mean
  ## one thing here and another there. This keeps only the desktop's own
  ## construction of each mode's `SearchQuery` (the value is the query past
  ## its first character, as it always was). The desktop has no tick search:
  ## `desktopKindOf` keeps `#…` a file query here.
  if $query == CommandPrefix:
    # `:` alone: every command (D-112). The shared classification keeps a bare
    # prefix a file query, as the terminal's omnibar still wants it.
    return SearchQuery(kind: CommandQuery, value: cstring"", args: @[],
                       expectArgs: false)
  let classified = classifyOmnibarQuery($query)
  case desktopKindOf(classified.mode)
  of omCommand, omRecording, omAttach, omAttachRecording, omBuildTask:
    # (`desktopKindOf` keeps `:open …` a command here: the desktop's "+"
    # opens a tab on its welcome screen; and `:attach …`, the native
    # front-ends' stand-in for the agent prompt's file dialog.)
    self.parseCommandQuery(cstring(($query).substr(1)))
  of omProgram:
    # The PATTERN, which is the shared classification's needle: the rest of
    # the line after `:grep`, trimmed (Find-And-Incremental-Search.md §5.1).
    # (It was the query past its first character — `grep foo` for
    # `:grep foo` — so the desktop searched for the word `grep` too.)
    SearchQuery(kind: ProgramQuery, value: cstring(classified.needle))
  of omSymbol:
    SearchQuery(kind: SymbolQuery, value: cstring(($query).substr(1)))
  of omAgent:
    self.parseAgentQuery(cstring($query))
  of omFile, omTick:
    self.parseFileQuery(cstring($query))

proc searchProgram*(self: CommandInterpreter, query: cstring) =
  self.data.services.search.searchProgram(query)

proc getSortedFuzzyResults(
    self: CommandInterpreter,
    query: cstring,
    collection: seq[cstring],
    options: FuzzyOptions = COMMAND_FUZZY_OPTIONS): seq[FuzzyResult] =
  ## Run ``fuzzysort`` on ``collection`` and return the results sorted by score.
  ##
  ## ``collection`` is provided as raw strings and converted to freshly prepared
  ## ``fuzzysort`` objects on every call. This avoids reusing prepared results
  ## whose internal indexes caused stale highlights between searches.

  let prepared = collection.mapIt(fuzzysort.prepare(it))
  fuzzysort.go(query, prepared, options).sorted((x,y) => y.score - x.score)

proc highlightResult(fuzzyResult: FuzzyResult, open: cstring = cstring("<b>"), close: cstring = cstring("</b>")): cstring =
  ## Return ``fuzzyResult.target`` with the characters at ``fuzzyResult._indexes``
  ## wrapped in the provided ``open`` and ``close`` tags.
  ##
  ## This avoids using ``fuzzysort.highlight`` directly which mutates the
  ## ``FuzzyResult`` instance, leading to stale highlight ranges when the same
  ## prepared result is reused across searches. A multi-word query's indexes
  ## come word by word, out of order (``viewmodels/fuzzy_marks``).
  if fuzzyResult.target.len == 0:
    return fuzzyResult.target
  cstring(markMatches($fuzzyResult.target, fuzzyResult.`"_indexes"`,
                      $open, $close))

proc projectRoot(paths: seq[cstring]): string =
  ## The folder every file path starts with: the part a file search shows
  ## as the project, never matches against, and never repeats in a row.
  if paths.len == 0:
    return ""
  var root = $paths[0]
  for p in paths:
    let path = $p
    var n = 0
    while n < root.len and n < path.len and root[n] == path[n]:
      inc n
    root = root[0 ..< n]
  let slash = root.rfind('/')
  if slash < 0: "" else: root[0 .. slash]

proc relativeTo(path, root: string): string =
  if root.len > 0 and path.startsWith(root): path[root.len .. ^1] else: path

proc projectRootName(root: string): string =
  let trimmed = root.strip(leading = false, chars = {'/'})
  let i = trimmed.rfind('/')
  if i < 0: trimmed else: trimmed[i + 1 .. ^1]

proc fileResult*(self: CommandInterpreter; path: string; needle = "";
                 section = "Files"): CommandPanelResult =
  ## One file's row: its name, with the letters `needle` matched in it, and
  ## its folder inside the project as the dim detail (D-112). `value` is the
  ## path the file index knows, which is what choosing the row opens.
  let root = projectRoot(self.files.keys.toSeq())
  let relative = relativeTo(path, root)
  let slash = relative.rfind('/')
  let name = if slash < 0: relative else: relative[slash + 1 .. ^1]
  let folder = if slash < 0: projectRootName(root) else: relative[0 ..< slash]
  CommandPanelResult(
    kind: FileQuery,
    value: cstring(path),
    valueHighlighted: cstring(path),
    label: cstring(name),
    marks: matchPositions(name, needle),
    detail: cstring(folder),
    section: cstring(section),
    fullPath: if self.files.hasKey(cstring(path)): self.files[cstring(path)]
              else: cstring(path))

proc prepareCommandPanelResults(self: CommandInterpreter, kind: QueryKind, results: seq[FuzzyResult], needle: string; folder = ""): seq[CommandPanelResult] =
  ## `needle`: the typed text the rows matched, whose letters each row marks.
  ## `folder`: the menu folder whose items these are (`:View: `), if any.
  var queryResults: seq[CommandPanelResult] = @[]

  case kind:
  of CommandQuery:
    for result in results:
      let command = self.commands[result.target]
      # The menu it lives in, dim after its name, and its shortcut at the
      # right (D-113). A folder's own items are listed under the folder's
      # name, so they do not repeat it.
      let menu = if command.menu.isNil or folder.len > 0: cstring""
                 else: command.menu
      let queryResult = CommandPanelResult(
        kind: kind,
        value: command.name,
        valueHighlighted: highlightResult(result),
        marks: matchPositions($command.name, needle),
        opensMenu: command.kind == ParentCommand,
        detail: menu,
        section: cstring(if folder.len > 0: folder else: "Commands"))

      if command.kind == ActionCommand:
        queryResult.action = command.action
        queryResult.shortcut = command.shortcut
        if not command.shortcut.isNil:
          queryResult.keys = command.shortcut

      queryResults.add(queryResult)

  of FileQuery:
    let root = projectRoot(self.files.keys.toSeq())
    for result in results:
      let r = self.fileResult(root & $result.target, needle)
      r.valueHighlighted = highlightResult(result)
      queryResults.add(r)

  of SymbolQuery:
    for result in results:
      for symbol in self.symbols[$result.target]:
        queryResults.add(
          CommandPanelResult(
            kind: kind,
            value: result.target,
            valueHighlighted: highlightResult(result),
            marks: matchPositions($result.target, needle),
            section: cstring"Symbols",
            file: symbol.path,
            line: symbol.line,
            symbolKind: symbol.kind))

  of ProgramQuery:
    discard # should be unreachable: we should directly send results from backend?

  of TextSearchQuery:
    discard # should be unreachable: we should directly send results from backend?

  of AgentQuery:
    discard

  return queryResults

proc autocompleteQuery*(self: CommandInterpreter, query: SearchQuery): seq[CommandPanelResult] =
  var fuzzyResults: seq[FuzzyResult] = @[]

  case query.kind:
  of CommandQuery:
    if query.expectArgs:
      # prepare search query
      # Nothing typed after `:View: `: every item of the folder (D-112).
      # A blank space as the query matched none of them.
      let subcommandSearchQuery =
        if query.args.len > 0:
          query.args[0]
        else:
          cstring("")

      # get command object from the interpreter register
      let inputCommand = self.commands[query.value]

      # prepare subcommand to be searched
      # and to be given as an argument to prepareCommandPanelResults() procedure
      # sort subcommands according to the input argument using the raw strings
      fuzzyResults =
        self.getSortedFuzzyResults(
          subcommandSearchQuery,
          inputCommand.subcommands,
          SUBCOMMANDS_FUZZY_OPTIONS)
    elif query.value.len == 0:
      # `:` alone: every command, in the menu's order (D-112). The sort by
      # score would shuffle a list whose scores are all equal.
      let prepared = self.commands.keys.toSeq().mapIt(fuzzysort.prepare(it))
      fuzzyResults = fuzzysort.go(cstring"", prepared, ALL_COMMANDS_OPTIONS)
    else:
      fuzzyResults =
        self.getSortedFuzzyResults(
          query.value,
          self.commands.keys.toSeq())

  of FileQuery:
    # Matched against the path inside the project (D-112): every absolute path
    # shares the user's home folder, whose letters matched any query.
    let root = projectRoot(self.files.keys.toSeq())
    fuzzyResults =
      self.getSortedFuzzyResults(
        query.value,
        self.files.keys.toSeq().mapIt(cstring(relativeTo($it, root))),
        FILE_FUZZY_OPTIONS)

  of SymbolQuery:
    if self.symbols.isNil or self.symbols.keys.toSeq().len == 0:
      # Say why nothing comes, rather than "No matching result" (D-112).
      return @[CommandPanelResult(
        kind: SymbolQuery,
        value: cstring"This recording has no symbol index yet",
        valueHighlighted: cstring"This recording has no symbol index yet",
        level: NotificationInfo,
        note: true)]
    if query.value.len > 4:
      fuzzyResults =
        self.getSortedFuzzyResults(
          ($query.value)[4 .. ^1],
          self.symbols.keys.toSeq())

  of ProgramQuery:
    # shouldn't be called! we should call directly searchProgram for now
    # and wait for its results/autocomplete event
    discard

  of TextSearchQuery:
    # shouldn't be called! we should call directly searchProgram for now
    # and wait for its results/autocomplete event
    discard

  of AgentQuery:
    discard

  let needle =
    case query.kind
    of CommandQuery:
      if query.expectArgs:
        (if query.args.len > 0: $query.args[0] else: "")
      else: $query.value
    of SymbolQuery:
      (if query.value.len > 4: ($query.value)[4 .. ^1] else: "")
    else: $query.value
  let folder =
    if query.kind == CommandQuery and query.expectArgs: $query.value else: ""
  self.prepareCommandPanelResults(query.kind, fuzzyResults, needle, folder)

proc runQueryCommand*(self: CommandInterpreter, res: CommandPanelResult) =
  let command = self.commands[res.value]
  if not command.run.isNil:
    command.run()
  else:
    self.data.actions[command.action](nil)

proc openFileQuery*(self: CommandInterpreter, res: CommandPanelResult) =
  self.data.openTab(self.files[res.value], ViewSource)

proc actOnProgramSearchResult*(self: CommandInterpreter, res: CommandPanelResult) =
  echo "# TODO most cases"
  discard

proc sourcePathOf(self: CommandInterpreter; file: cstring): cstring =
  ## The path to open for a result that names a source file (a symbol, a
  ## search hit). The file index (`files`, filled by
  ## `ui_js.refreshCommandPaletteFileIndex`) maps each path the trace lists to
  ## itself; a symbol carries the path its recorder wrote (`symbols.json`),
  ## which that index need not hold. Indexing the table with such a path
  ## answered `undefined`, and `openTab` died on it, so choosing a symbol in
  ## the palette did nothing at all. The result's own path is opened instead.
  if self.files.hasKey(file): self.files[file] else: file

proc runCommandPanelResult*(self: CommandInterpreter, commandResult: CommandPanelResult) =
  case commandResult.kind:
  of CommandQuery:
    self.runQueryCommand(commandResult)

  of FileQuery:
    self.openFileQuery(commandResult)

  of ProgramQuery:
    self.actOnProgramSearchResult(commandResult)

  of TextSearchQuery:
    self.data.openTab(self.sourcePathOf(commandResult.file), ViewSource,
                      line=commandResult.line)

  of SymbolQuery:
    self.data.openTab(self.sourcePathOf(commandResult.file), ViewSource,
                      line=commandResult.line)

  of AgentQuery:
    self.data.ui.commandPalette.inAgentMode = true
