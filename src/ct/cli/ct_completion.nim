## The shell completion `ct`'s command-line description declares, and the
## `ct completion <shell>` command.
##
## `ct`'s command line is a clispec description (`ct_cli_description.nim`),
## so its completion comes from clispec's engine: a shell's completion
## script runs `ct __complete <shell> <words...>` on every Tab, and the
## engine answers from the description (subcommands, flags, the closed value
## sets of enum-typed and `values =` parameters, and the completers named
## with `complete =`).  This module holds the two things ct adds:
##
## * the completers its path-taking parameters name: the files of the
##   directory being typed, narrowed to the extensions a command accepts
##   (`ctCompleteRecordable` for `ct record` / `ct run`,
##   `ctCompleteTestSources` for `ct record-test`, `ctCompleteReviewDatasets`
##   for `ct review`), and plain files or directories elsewhere;
## * `ctCompletionScript`, the text `ct completion <shell>` prints: clispec's
##   thin script for that shell (`cliCompletionScript`), which holds no
##   knowledge of the command line and so never needs regenerating.
## * `ctCompletionRegistration`, what `ct install` registers and
##   `ct uninstall` removes: that script for each shell on `PATH`, written
##   where the shell loads it, through nim-cli-spec's shared writer
##   (`clispec/completion_register`), which every program on clispec
##   installs its completion with; ct carries no writer of its own.
##
## The extension lists are the help delegate's (`ct_file_types.nim`), so
## what `ct --help` says a command accepts is what completion offers.
##
## Standard library and clispec only, so the description can name these
## completers without importing the rest of `ct`.

import std/[os, strutils]

import clispec

import ./ct_file_types

export ct_file_types

proc ctCompleteFilesOfTypes(ctx: CliCompletionContext;
                            fileTypes: openArray[string]):
    seq[CliCompletion] {.raises: [CatchableError].} =
  ## clispec's file candidates for the typed prefix (`cliCompleteFiles`:
  ## the entries of the directory the prefix names, sorted, dot-files only
  ## when the typed name starts with `.`, `~` expanded), less the files
  ## whose extension `fileTypes` does not list.  A directory (a candidate
  ## ending in `/`) is always kept, so the user can keep typing into it.
  ## An empty `fileTypes` keeps every file.  Extensions are compared with
  ## the dot and case-sensitively, as the launcher's router compares them.
  for c in cliCompleteFiles(ctx):
    if c.value.endsWith("/") or fileTypes.len == 0 or
        splitFile(c.value).ext in fileTypes:
      result.add(c)

proc ctCompleteRecordable*(ctx: CliCompletionContext): seq[CliCompletion] {.
    raises: [CatchableError].} =
  ## The program positional of `ct record` and `ct run`: directories, and
  ## the files whose extension a recorder is dispatched for.
  ctCompleteFilesOfTypes(ctx, recordFileTypes)

proc ctCompleteTestSources*(ctx: CliCompletionContext): seq[CliCompletion] {.
    raises: [CatchableError].} =
  ## The test source of `ct record-test`: directories, and the files of the
  ## languages `ct record-test` records.
  ctCompleteFilesOfTypes(ctx, recordTestFileTypes)

proc ctCompleteReviewDatasets*(ctx: CliCompletionContext):
    seq[CliCompletion] {.raises: [CatchableError].} =
  ## The dataset of `ct review`: a `review.json` file or a directory
  ## `ct review collect` produced.
  ctCompleteFilesOfTypes(ctx, reviewFileTypes)

const CtCompletionShells* = ["bash", "zsh", "fish", "powershell", "pwsh"]
  ## The shell names `ct completion` accepts, in the order help and
  ## completion list them: clispec's four shells, and `pwsh` (PowerShell
  ## 7's executable name) as a synonym of `powershell`, as `repro
  ## completion` accepts them.  The description's `values =` for the
  ## command's positional is this list.

func ctCompletionScript*(shellName, program: string;
                         options = CliOptions()): tuple[ok: bool,
                                                        script: string] =
  ## The completion script `<program> completion <shellName>` prints:
  ## clispec's thin script for the shell (`cliCompletionScript`), which
  ## registers completion for `program` and asks `program __complete ...`
  ## for the candidates (the entry word of `options`).  `ok` is false, and
  ## `script` empty, for a name clispec does not read as a shell
  ## (`cliParseShell`: one of `CtCompletionShells`, in any case).
  var shell: CliShell
  if not cliParseShell(shellName, shell):
    return (false, "")
  (true, cliCompletionScript(shell, program, options = options))

proc ctCompletionRegistration*(system: bool; prefix = ""):
    CliCompletionRegistration =
  ## The registration of ct's completion, for `ct install` and
  ## `ct uninstall`: the script `ct completion <shell>` prints, for every
  ## shell on `PATH`, per user or, with `system`, for every user of the
  ## machine (the local administrator's locations; on Windows under
  ## `prefix`, the installation's root, where the installer already put
  ## `share\ct\completions\ct.ps1`).
  ##
  ## `CODETRACER_COMPLETION_TEST_ROOT`, when set, becomes `systemRoot`: a
  ## verification run's only way to exercise `--system` (the real shells on
  ## `PATH`, their `$PSHOME` re-rooted) without writing the machine's own
  ## `$PSHOME\Profile.ps1`. Unset in every real install; never documented
  ## as a user-facing flag.
  cliCompletionRegistration("ct", (if system: cisSystem else: cisUser),
    proc (shell: CliShell): string = ctCompletionScript($shell, "ct").script,
    prefix = prefix, systemRoot = getEnv("CODETRACER_COMPLETION_TEST_ROOT"))
