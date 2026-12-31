## common/git_own_settings.nim — a read that compares the files of a folder,
## made with settings of CodeTracer's own.
##
## git takes the settings of a repository from its common directory. For a read
## that looks into the folder's files CodeTracer gives git one of its own
## (`GIT_COMMON_DIR`, https://git-scm.com/docs/git#Documentation/git.txt-codeGITCOMMONDIRcode):
## a new directory with a `config` written here. HEAD and the index stay the
## repository's, its objects are only read, and whatever its settings say at the
## moment of the read, or what the user's and the system's say, takes no part.
##
## What changes the ANSWER is handed over by value: the settings of
## `SettingKinds`, each checked for its kind, the ignore and attribute files of
## the git directory, the current branch and its upstream. A driver an attribute
## names is then one nobody defined, and git reads the file as it is.
##
## `OwnSettings` is the sequence of steps, for every caller the same: `next`
## question, `told` its answer, until there is none; then `files` in an empty
## private directory, and the read with `ownCommandLine`. The caller starts the
## processes and writes the files.
##
## Pure: any backend.

import std/[sequtils, strutils]
import ./git_args

type
  SettingKind* = enum
    skBool, skNumber, skWord, skPath

  OwnFile* = object
    ## One file of the directory: `content`, or the copy of the file `source`
    ## when there is one. Only an ordinary file is copied.
    path*, content*, source*: string

  OwnSettings* = object
    args: seq[string]
    answers: seq[string]
    problem*: string
      ## Why the read is not to be made, once one of the steps says so.
    gitDir, commonDir, toplevel, format: string
    settings: seq[tuple[key, value: string]]
    head, headCommit, upstream, upstreamCommit: string

const
  SettingKinds* = {
    # How a file's content and name are compared.
    "core.filemode": (skBool, ""), "core.ignorecase": (skBool, ""),
    "core.symlinks": (skBool, ""), "core.precomposeunicode": (skBool, ""),
    "core.protecthfs": (skBool, ""), "core.protectntfs": (skBool, ""),
    "core.trustctime": (skBool, ""), "core.checkstat": (skWord, "default minimal"),
    "core.autocrlf": (skWord, "input"), "core.eol": (skWord, "lf crlf native"),
    "core.safecrlf": (skWord, "warn"), "core.bigfilethreshold": (skNumber, ""),
    "core.excludesfile": (skPath, ""), "core.attributesfile": (skPath, ""),
    "core.sparsecheckout": (skBool, ""), "core.sparsecheckoutcone": (skBool, ""),
    "index.sparse": (skBool, ""),
    # How the answer is printed.
    "core.quotepath": (skBool, ""), "core.abbrev": (skNumber, "auto no"),
    "status.showuntrackedfiles": (skWord, "no normal all"),
    "status.relativepaths": (skBool, ""), "status.renames": (skWord, "copies copy"),
    "status.renamelimit": (skNumber, ""), "status.aheadbehind": (skBool, ""),
    "diff.renames": (skWord, "copies copy"), "diff.renamelimit": (skNumber, ""),
    "diff.algorithm": (skWord, "default myers minimal patience histogram"),
    "diff.context": (skNumber, ""), "diff.interhunkcontext": (skNumber, ""),
    "diff.mnemonicprefix": (skBool, ""), "diff.noprefix": (skBool, ""),
    "diff.indentheuristic": (skBool, ""), "diff.suppressblankempty": (skBool, "")}

  Extensions = ["objectformat", "partialclone", "worktreeconfig", "noop",
                "preciousobjects", "refstorage", "relativeworktrees"]
    ## What a repository may say about its format
    ## (https://git-scm.com/docs/git-config#Documentation/git-config.txt-extensionsobjectFormat).
    ## The object format is handed over; the others concern what is not read
    ## here. With any other the repository is not read.

  SettingsQuestion = ["config", "-z", "--get-regexp",
    # The first is on every command line of ours, so there is always an answer,
    # and none is a failure. Its value is not used.
    "^(core\\.fsmonitor|extensions\\..*|" &
    SettingKinds.mapIt(it[0].replace(".", "\\.")).join("|") & ")$"]
  PlacesQuestion = ["rev-parse", "--path-format=absolute", "--git-dir",
                    "--git-common-dir", "--show-toplevel", "--show-object-format"]
  HeadQuestion = ["for-each-ref",
    "--format=%(HEAD) %(objectname) %(refname) %(upstream)", "refs/heads"]

  BoolWords = ["true", "false", "yes", "no", "on", "off", "1", "0", ""]

func ownSettings*(args: openArray[string]): OwnSettings =
  ## The steps of the read `args`, a git command line without the program name.
  OwnSettings(args: @args)

func question(own: OwnSettings): seq[string] =
  # Statements, not a `case` expression: Nim's JS backend leaves the value of a
  # branch out that is a constant array.
  if own.answers.len == 0: result.add PlacesQuestion
  elif own.answers.len == 1: result.add SettingsQuestion
  elif own.answers.len == 2: result.add HeadQuestion
  elif own.answers.len == 3 and own.upstream.len > 0:
    result.add ["rev-parse", "--quiet", "--verify", own.upstream & "^{commit}"]

proc next*(own: OwnSettings): tuple[more: bool; args: seq[string];
                                    line: GitCommandLine] =
  ## The next question to ask in the repository, while there is one. It looks at
  ## no file of the folder.
  if own.problem.len > 0: return
  let args = own.question
  if args.len > 0:
    result = (true, args, gitCommandLineFor(gckRead, args))

func isObjectName(text: string): bool =
  text.len in [40, 64] and text.allCharsInSet(HexDigits)

func readSetting(own: var OwnSettings; key, value: string) =
  if key.startsWith("extensions."):
    if key["extensions.".len .. ^1] notin Extensions:
      own.problem = "the repository uses `" & key & "`, which CodeTracer does not know"
    return
  for (name, kind) in SettingKinds:
    if name != key: continue
    let word = value.toLowerAscii
    let fits = case kind[0]
      of skBool: word in BoolWords
      of skWord: word in BoolWords or word in kind[1].split(' ')
      of skNumber:
        word in kind[1].split(' ') or
          (word.len in 1 .. 12 and word.strip(leading = false, chars = {'k', 'm', 'g'}).
             strip(trailing = false, chars = {'-'}).allCharsInSet(Digits))
      of skPath: '\0' notin value and '\n' notin value
    if not fits:
      own.problem = "the setting `" & key & "` has a value CodeTracer does not know"
      return
    # git takes a relative path from the top of the folder.
    let whole = kind[0] != skPath or value.len == 0 or value[0] in {'/', '~', '\\'} or
                value.continuesWith(":", 1)
    own.settings.add (key, if whole: value else: own.toplevel & "/" & value)

func told*(own: var OwnSettings; answer: GitAnswer) =
  ## The answer to the question `next` gave.
  let step = own.answers.len
  own.answers.add answer.output
  case step
  of 0:
    let lines = answer.output.strip(leading = false, chars = {'\n', '\r'}).split('\n').
      mapIt(it.strip(leading = false, chars = {'\r'}))
    # A path with a line break in it would be five lines.
    if answer.code != 0 or lines.len != 4 or lines.anyIt(it.len == 0):
      own.problem = "the repository's directories could not be read"
      return
    own.gitDir = lines[0]
    own.commonDir = lines[1]
    own.toplevel = lines[2]
    own.format = lines[3]
    if own.format notin ["sha1", "sha256"]:
      own.problem = "the repository's object format is not known to CodeTracer"
  of 1:
    if answer.code != 0:
      own.problem = "the repository's settings could not be read"
      return
    for record in answer.output.split('\0'):
      if record.len == 0: continue
      let at = record.find('\n')
      # A key alone is `true`.
      if at < 0: own.readSetting(record, "true")
      else: own.readSetting(record[0 ..< at], record[at + 1 .. ^1])
      if own.problem.len > 0: return
  of 2:
    if answer.code != 0:
      own.problem = "the repository's branches could not be read"
      return
    for line in answer.output.splitLines:
      if not line.startsWith("* "): continue
      let parts = line[2 .. ^1].split(' ')
      if parts.len < 2 or not isObjectName(parts[0]) or not parts[1].startsWith("refs/heads/"):
        own.problem = "the repository's current branch could not be read"
        return
      own.headCommit = parts[0]
      own.head = parts[1]
      if parts.len > 2 and parts[2].startsWith("refs/"): own.upstream = parts[2]
  of 3:
    # An upstream that is gone is none: git prints its name all the same.
    let commit = answer.output.strip()
    if answer.code == 0 and isObjectName(commit): own.upstreamCommit = commit
  else: discard

func quoted(value: string): string =
  ## A value of git's `config`
  ## (https://git-scm.com/docs/git-config#_syntax).
  result = "\""
  for ch in value:
    case ch
    of '"': result.add "\\\""
    of '\\': result.add "\\\\"
    of '\n': result.add "\\n"
    of '\t': result.add "\\t"
    else: result.add ch
  result.add '"'

func settingPaths*(own: OwnSettings): seq[string] =
  ## The files the settings name. One that is there and is no ordinary file is
  ## not read (`withoutPath`).
  for (key, value) in own.settings:
    if key in ["core.excludesfile", "core.attributesfile"]: result.add value

func withoutPath*(own: var OwnSettings; path: string) =
  own.settings.keepItIf(it.value != path)

func files*(own: OwnSettings): seq[OwnFile] =
  ## What is in the directory. `refs` and `objects/info` are folders in it.
  var config = "[diff]\n\tautorefreshindex = false\n[core]\n\trepositoryformatversion = " &
    (if own.format == "sha1": "0\n" else: "1\n") & "\tbare = false\n"
  if own.format != "sha1":
    config.add "[extensions]\n\tobjectformat = " & own.format & "\n"
  for (key, value) in own.settings:
    let at = key.find('.')
    config.add "[" & key[0 ..< at] & "]\n\t" & key[at + 1 .. ^1] & " = " &
      quoted(value) & "\n"
  var refs = "# pack-refs with: peeled fully-peeled sorted \n"
  var named: seq[tuple[name, commit: string]]
  if own.head.len > 0: named.add (own.head, own.headCommit)
  if own.upstreamCommit.len > 0 and own.upstream != own.head:
    named.add (own.upstream, own.upstreamCommit)
  # git reads the file as sorted by name.
  if named.len == 2 and named[1].name < named[0].name: swap(named[0], named[1])
  for (name, commit) in named: refs.add commit & " " & name & "\n"
  if own.upstream.len > 0:
    config.add "[branch " & quoted(own.head["refs/heads/".len .. ^1]) &
      "]\n\tremote = \".\"\n\tmerge = " & quoted(own.upstream) & "\n"
  @[OwnFile(path: "config", content: config),
    OwnFile(path: "packed-refs", content: refs),
    OwnFile(path: "none", content: ""),
    # New objects, of a tree that is written, stay in the directory.
    OwnFile(path: "objects/info/alternates",
            content: quoted(own.commonDir & "/objects") & "\n"),
    OwnFile(path: "refs/none", content: ""),
    OwnFile(path: "info/exclude", source: own.commonDir & "/info/exclude"),
    OwnFile(path: "info/attributes", source: own.commonDir & "/info/attributes")]

proc ownCommandLine*(own: OwnSettings; directory: string;
                     args: openArray[string]): GitCommandLine =
  ## `args` with the settings in `directory`, where `files` are. The line has an
  ## environment of its own to start with (`GitCommandLine.env`).
  if own.problem.len > 0: return refusedLine(own.problem)
  if own.next.more: return refusedLine("the repository was not asked for its settings")
  ownDirectoryLine(args, [
    (key: "GIT_DIR", value: own.gitDir),
    (key: "GIT_COMMON_DIR", value: directory),
    (key: "GIT_WORK_TREE", value: own.toplevel),
    # A read writes no index and takes no lock on it.
    (key: "GIT_OPTIONAL_LOCKS", value: "0"),
    (key: "GIT_CONFIG_NOSYSTEM", value: "1"),
    (key: "GIT_CONFIG_GLOBAL", value: directory & "/none")])

proc ownCommandLine*(own: OwnSettings; directory: string): GitCommandLine =
  ownCommandLine(own, directory, own.args)

const
  # The directory's place is `ct_home.ctCacheDir`'s, there: `CODETRACER_HOME`,
  # `XDG_CACHE_HOME`, the home; a relative value of either is ignored.
  OwnDirectoryScript = """
folders= rest="$PATH:"
while [ -n "$rest" ]; do
  case ${rest%%:*} in /*) folders="$folders${folders:+:}${rest%%:*}" ;; esac
  rest=${rest#*:}
done
PATH=${folders:-/nonexistent}
umask 077
base="$HOME/.cache/codetracer"
case ${XDG_CACHE_HOME-} in /*) base="$XDG_CACHE_HOME/codetracer" ;; esac
case ${CODETRACER_HOME-} in /*) base="$CODETRACER_HOME/cache" ;; esac
base="$base/git"
mkdir -p "$base" && directory="$(mktemp -d "$base/read-XXXXXX")" || exit 125
trap 'rm -rf "$directory"' EXIT
trap 'exit 125' HUP INT TERM
while [ "$1" != -- ]; do
  target="$directory/$2"
  mkdir -p "${target%/*}"
  case $1 in
    write) printf %s "$3" >"$target" ;;
    copy) [ ! -f "$3" ] || cp "$3" "$target" ;;
    check)
      case $3 in "~/"*) named="$HOME/${3#??}" ;; *) named=$3 ;; esac
      if [ -e "$named" ] && [ ! -f "$named" ]; then exit 125; fi ;;
  esac || exit 125
  shift 3
done
shift
GIT_COMMON_DIR="$directory" GIT_CONFIG_GLOBAL="$directory/none" git "$@"
"""

proc ownScriptArguments*(own: OwnSettings): tuple[args: seq[string]; line: GitCommandLine] =
  ## The same for git on another machine, in one process there: the arguments
  ## of `sh`, which makes the directory, runs git and removes it.
  result.args = @["-c", OwnDirectoryScript, "sh"]
  for path in own.settingPaths: result.args.add ["check", "-", path]
  for file in own.files:
    if file.source.len > 0: result.args.add ["copy", file.path, file.source]
    else: result.args.add ["write", file.path, file.content]
  result.line = ownCommandLine(own, "")
  result.args.add "--"
  result.args.add result.line.args
