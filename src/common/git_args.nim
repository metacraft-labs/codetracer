## common/git_args.nim — the arguments CodeTracer starts `git` with.
##
## git takes settings from the repository it works in. What CodeTracer asks by
## itself should be answered the same way for every repository, by git alone, so
## every git command line is built here, with the settings that matter given as
## arguments. `-c` wins over the repository's own
## (https://git-scm.com/docs/git#Documentation/git.txt--cltnamegtltvaluegt), and
## arguments travel through every way CodeTracer has of starting a process.
##
## Two lists, and a caller says which:
##
## - `gckRead`, for what CodeTracer asks by itself or only reads: a status,
##   a diff, a refresh, a fetch the interface makes on its own.
## - `gckUser`, for what the user started and what changes something: stage,
##   commit, checkout, fetch, push. Never for a refresh or a read that follows.
##
## `gitCallEnv` is the environment that goes with each call.
##
## git hands its `-c` settings and its environment on to the hooks it runs. So a
## commit, checkout or push the user starts leaves the network, the credential
## helper and missing objects as they are: a hook that clones or fetches works
## as it does when the user types the command.
##
## A read that compares the files of a folder is made with settings of
## CodeTracer's own (`common/git_own_settings`), so a content filter
## (gitattributes(5)) takes no part in it. Unstaging, which the user starts,
## runs none either: which there are is asked first (`GitFilterNamesArgs`), and
## each is given empty. What writes a file's content into the repository or back
## to the folder (stage, commit, checkout, discard, apply) uses them, as when
## typed.
##
## The settings above are those of git 2.36 and newer. So a read is made only
## when git's version is known and new enough (`needsGitVersion`,
## `gitRefusal`); it is asked once per process, which runs on one host.
##
## Any backend. `common/git_process_env` starts a native git with all of this,
## and `common/git_version_queue` is for callers that do not wait.

import std/strutils

type
  GitCallKind* = enum
    gckRead
      ## Asked by CodeTracer itself, or only reading.
    gckUser
      ## Started by the user, and changing something.

const
  GitNoLazyFetch = (key: "GIT_NO_LAZY_FETCH", value: "1")
    ## A missing object is not fetched
    ## (https://git-scm.com/docs/git#Documentation/git.txt-codeGITNOLAZYFETCHcode).

  GitNoTransports = (key: "GIT_ALLOW_PROTOCOL", value: ":")
    ## The list of allowed transports, with none in it. When it is set, git looks
    ## at no `protocol` setting, so it also covers a transport CodeTracer has no
    ## name for, and a list from the user's own environment
    ## (https://git-scm.com/docs/git#Documentation/git.txt-codeGITALLOWPROTOCOLcode).

  GitQuietOptions = ["--no-pager",
                     "-c", "core.fsmonitor=false",
                     "-c", "log.showSignature=false"]
    ## git looks at the files itself, and prints commits without a signature
    ## check.

  GitNoHooksOptions = ["-c", "core.hooksPath=/dev/null"]
    ## No folder, so no hook is found, on Windows too.

  GitTransports = ["ssh", "ext", "fd", "file", "git", "http", "https", "ftp",
                   "ftps"]
    ## Set by name besides `protocol.allow`, which is only the default for those
    ## without a setting of their own
    ## (https://git-scm.com/docs/git-config#Documentation/git-config.txt-protocolallow).

  HookSubcommands = ["commit", "checkout", "push"]
    ## What runs the project's hooks when the user starts it, with the network,
    ## the user's credential helper and missing objects.

  RemoteSubcommands = ["fetch", "push"]
    ## What reaches another repository when the user starts it, with the user's
    ## credential helper.

  GitRemoteOptions = ["-c", "protocol.ext.allow=never",
                      "-c", "protocol.file.allow=user"]
    ## For those: no `ext::` remotes, and a folder on this computer as git's own
    ## default has it.

  PatchSubcommands = ["diff", "show", "log"]
    ## What prints patches: git's own.

  GitFilterNamesArgs* = ["config", "-z", "--name-only", "--list"]
    ## The names of all settings, of which `gitFilterNames` takes the filters.

  GitVersionArgs* = ["--version"]
    ## The question about the version, which reads no repository.

  OldestGit = (major: 2, minor: 36)

  FilterFreeSubcommands = ["", "rev-parse", "symbolic-ref", "config", "remote",
                           "branch", "log", "show", "cat-file", "ls-files",
                           "for-each-ref",
                           "diff-tree", "init", "fetch", "push"]
    ## What never compares or converts a file of the folder. A command not listed
    ## here is asked about filters first: also one that only writes the index,
    ## for which git compares the files that are as new as the index.

  HelperArguments = ["--textconv", "--ext-diff", "--show-signature"]
    ## What asks git for a helper by name. No read has them.

type
  GitAnswer* = tuple[code: int; output: string]
    ## A finished git: its exit code and what it printed.

  GitCommandLine* = object
    ## The arguments of one git call, complete. Only this module makes one.
    ok: bool
    args: seq[string]
    problem: string
    env: seq[tuple[key, value: string]]

func ok*(line: GitCommandLine): bool = line.ok
func args*(line: GitCommandLine): seq[string] = line.args
func problem*(line: GitCommandLine): string = line.problem
  ## Why there is no command line, when not `ok`: the call is not to be made.
func env*(line: GitCommandLine): seq[tuple[key, value: string]] = line.env
  ## What to set besides `gitCallEnv`, for a line of `git_own_settings`.

var seenGit: int
  ## The version this process's git gave: 0 before it was asked, -1 when its
  ## answer was no version, else major * 1000 + minor.

proc rememberGitVersion*(answer: GitAnswer) =
  ## The answer to `GitVersionArgs`. A git that could not be run says nothing
  ## about its version, and is asked again.
  if answer.code != 0: return
  seenGit = -1
  const start = "git version "
  if not answer.output.startsWith(start): return
  let numbers = answer.output[start.len .. ^1].split({'.', ' ', '-', '\n', '\r'})
  if numbers.len < 2: return
  for number in numbers[0 .. 1]:
    if number.len notin 1 .. 3 or not number.allCharsInSet(Digits): return
  seenGit = parseInt(numbers[0]) * 1000 + parseInt(numbers[1])

proc forgetGitVersion*() =
  ## For a suite that changes git under this process.
  seenGit = 0

proc gitRefusal*(): string =
  ## Why CodeTracer reads nothing with this git, as shown to the user; empty when
  ## it does, or when git was not asked yet.
  if seenGit == 0 or seenGit >= OldestGit.major * 1000 + OldestGit.minor: return ""
  "CodeTracer needs git " & $OldestGit.major & "." & $OldestGit.minor &
    " or newer, and " &
    (if seenGit < 0: "the git found here does not say which version it is"
     else: "found git " & $(seenGit div 1000) & "." & $(seenGit mod 1000)) &
    ". The git panels stay empty; everything else works."

proc needsGitVersion*(kind: GitCallKind; args: openArray[string]): bool =
  ## Whether `GitVersionArgs` is to be asked, and `rememberGitVersion` told,
  ## before this call.
  kind == gckRead and seenGit == 0 and @args != @GitVersionArgs

func gitSubcommandIndex*(args: openArray[string]): int =
  ## Where the subcommand is in `args`, a git command line without the program
  ## name; -1 when there is none. Skips git's global options, and the values of
  ## those that take one as a separate argument.
  var i = 0
  while i < args.len:
    if args[i] in ["-c", "-C", "--git-dir", "--work-tree", "--namespace",
                   "--super-prefix", "--config-env", "--exec-path"]:
      inc i, 2
    elif args[i].len > 0 and args[i][0] == '-':
      inc i
    else:
      return i
  -1

func looksAtFiles(args: openArray[string]): bool =
  let at = gitSubcommandIndex(args)
  let subcommand = if at < 0: "" else: args[at]
  if subcommand == "ls-files":
    # `-m` compares contents; short options may stand together (`-mz`).
    for arg in args[at + 1 .. ^1]:
      if arg == "--": break
      if arg.startsWith("--mod") or
         (arg.len > 1 and arg[0] == '-' and arg[1] != '-' and 'm' in arg):
        return true
  if subcommand == "cat-file" and "--filters" in args: return true
  # What it reads from its input has no path, so no attribute applies.
  if subcommand == "hash-object" and "--stdin" in args: return false
  subcommand notin FilterFreeSubcommands

func comparesFiles*(kind: GitCallKind; args: openArray[string]): bool =
  ## Whether the call is a read that compares files of the folder. It is made
  ## with settings of CodeTracer's own (`git_own_settings`).
  kind == gckRead and looksAtFiles(args)

func readsFilters*(kind: GitCallKind; args: openArray[string]): bool =
  ## Whether the filters' names are asked for before this call: for unstaging
  ## (`restore --staged`), which the user starts and which neither takes nor
  ## gives back a file's content.
  let at = gitSubcommandIndex(args)
  kind == gckUser and at >= 0 and args[at] == "restore" and "--staged" in args

func gitFilterNames*(answer: GitAnswer):
    tuple[ok: bool; names: seq[string]; problem: string] =
  ## The filters among the settings `GitFilterNamesArgs` printed.
  if answer.code != 0:
    return (false, @[], "the repository's settings could not be read")
  for key in answer.output.split('\0'):
    # `filter.<name>.<setting>`; the name may hold dots itself.
    let last = key.rfind('.')
    if not key.startsWith("filter.") or last <= "filter.".len: continue
    let name = key["filter.".len ..< last]
    if '=' in name:
      # `-c` ends a setting's name at the first `=`.
      return (false, @[], "the repository has a filter whose name holds `=`")
    if name notin result.names: result.names.add name
  result.ok = true

func gitCallArgs(kind: GitCallKind; args, filters: openArray[string]): seq[string] =
  ## `args` — a git command line without the program name — with the options of
  ## its kind before it. Missing objects are not fetched for a read, which then
  ## fails as for any missing object.
  let at = gitSubcommandIndex(args)
  let subcommand = if at < 0: "" else: args[at]
  let runsHooks = kind == gckUser and subcommand in HookSubcommands
  let remote = kind == gckUser and subcommand in RemoteSubcommands
  result = @GitQuietOptions
  if not runsHooks:
    result.add GitNoHooksOptions
  if not runsHooks and not remote:
    result.add ["-c", "credential.helper=", "-c", "protocol.allow=never"]
    for name in GitTransports:
      result.add ["-c", "protocol." & name & ".allow=never"]
  if remote:
    result.add GitRemoteOptions
  for name in filters:
    for setting in ["clean=", "smudge=", "process=", "required=false"]:
      result.add ["-c", "filter." & name & "." & setting]
  for i, arg in args:
    result.add arg
    if i != at: continue
    if subcommand in PatchSubcommands:
      # A submodule is a pair of commits, never a diff made inside it.
      result.add ["--no-ext-diff", "--no-textconv", "--submodule=short"]
    if kind == gckRead and subcommand in ["status", "diff"]:
      # A submodule's commit is compared, not the files inside it, which have
      # settings of their own. A caller's own `--ignore-submodules` comes later
      # and wins.
      result.add "--ignore-submodules=dirty"

func gitCallEnv*(kind: GitCallKind;
                 args: openArray[string]): seq[tuple[key, value: string]] =
  ## What to set in the environment of the git that runs `args`. Nothing for the
  ## commands that run the project's hooks.
  let at = gitSubcommandIndex(args)
  if kind == gckRead or at < 0 or args[at] notin HookSubcommands:
    result.add GitNoLazyFetch
    if kind == gckRead or at < 0 or args[at] notin RemoteSubcommands:
      result.add GitNoTransports

proc commandLine(kind: GitCallKind; args: openArray[string]; own: bool;
                 answers: openArray[GitAnswer]): GitCommandLine =
  ## The command line of a call for which the filters' names were asked, once per
  ## folder the call reads.
  if needsGitVersion(kind, args):
    return GitCommandLine(problem: "git did not say which version it is")
  if kind == gckRead and @args != @GitVersionArgs and gitRefusal().len > 0:
    return GitCommandLine(problem: gitRefusal())
  if comparesFiles(kind, args) and not own:
    return GitCommandLine(problem: "a read of the folder's files needs settings of its own")
  if kind == gckRead:
    for i, arg in args:
      if arg == "--": break
      if arg in HelperArguments or (arg.startsWith("--") and "%G" in arg) or
         (arg in ["blame", "annotate"] and i == gitSubcommandIndex(args)):
        return GitCommandLine(problem: "`" & arg & "` is not among CodeTracer's reads")
  var names: seq[string]
  for answer in answers:
    let found = gitFilterNames(answer)
    if not found.ok: return GitCommandLine(problem: found.problem)
    names.add found.names
  if answers.len == 0 and readsFilters(kind, args):
    return GitCommandLine(problem: "the repository's filters were not asked for")
  GitCommandLine(ok: true, args: gitCallArgs(kind, args, names))

proc gitCommandLineFor*(kind: GitCallKind; args: openArray[string];
                        answers: varargs[GitAnswer]): GitCommandLine =
  ## The command line of a call that compares no files, or that the user starts.
  commandLine(kind, args, false, answers)

proc ownDirectoryLine*(args: openArray[string];
                       env: openArray[tuple[key, value: string]]): GitCommandLine =
  ## For `git_own_settings` alone: a read whose settings `env` gives.
  result = commandLine(gckRead, args, true, [])
  result.env = @env

func refusedLine*(problem: string): GitCommandLine = GitCommandLine(problem: problem)

func gitVersionLine*(): GitCommandLine =
  ## The question about the version.
  GitCommandLine(ok: true, args: gitCallArgs(gckRead, GitVersionArgs, []))

func gitFilterNamesLine*(): GitCommandLine =
  ## The question itself.
  GitCommandLine(ok: true, args: gitCallArgs(gckRead, GitFilterNamesArgs, []))

template gitCommandLineOf*(kind: GitCallKind; callArgs: openArray[string];
                           question, asking: untyped): GitCommandLine =
  ## The command line of a call, `asking` git for its version and about the
  ## filters first when the call needs it: `asking` runs the `GitCommandLine`
  ## `question` and is its `GitAnswer`.
  block:
    let theArgs = @callArgs
    if needsGitVersion(kind, theArgs):
      let question {.inject.} = gitVersionLine()
      rememberGitVersion(asking)
    if readsFilters(kind, theArgs) and not needsGitVersion(kind, theArgs) and
       (kind == gckUser or gitRefusal().len == 0):
      let question {.inject.} = gitFilterNamesLine()
      let answer: GitAnswer = asking
      gitCommandLineFor(kind, theArgs, answer)
    else:
      gitCommandLineFor(kind, theArgs)
