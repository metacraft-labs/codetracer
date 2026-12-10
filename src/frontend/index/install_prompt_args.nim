## The command lines of the desktop's first-run installation prompt.
##
## When CodeTracer starts and finds itself not installed (`install.nim`,
## `isCtInstalled`), it offers a dialog (`subwindow.nim`) with a box for each
## installation step. Accepting it makes `install.nim`
## (`onInstallCtFrontend`) run `ct install` at most twice:
##
## 1. as the user, for the steps that need no privileges: adding `ct` to
##    PATH and, on Linux, the `.desktop` file. BPF monitoring and Agent
##    Harbor are skipped there, because both need root.
## 2. on Linux, when the user ticked BPF monitoring or Agent Harbor, through
##    `pkexec`, for those two steps alone. PATH and the `.desktop` file are
##    skipped there, so nothing is installed into root's home.
##
## Both runs ask for newline-delimited JSON progress events (`--json`), which
## `install.nim` forwards to the dialog.
##
## The command lines are built here, apart from the Electron code that runs
## them, so that a native test can parse them with ct's own command-line
## description (`src/tests/cli/ct_install_switches_test.nim`): a spelling
## `ct install` refuses would otherwise only show as a dialog in which no step
## ever runs. This module therefore imports nothing and compiles for both the
## JavaScript and the C backend.

type
  InstallPromptChoices* = object
    ## The boxes the user left ticked in the installation dialog. A box the
    ## dialog does not offer on this platform counts as unticked.
    path*: bool         ## add `ct` to PATH
    desktop*: bool      ## the `.desktop` file (Linux only)
    bpf*: bool          ## BPF process monitoring (Linux only)
    agentHarbor*: bool  ## Agent Harbor (Linux only)

proc userInstallArgs*(choices: InstallPromptChoices): seq[string] =
  ## The arguments, after the program, of the unprivileged `ct install` run.
  ##
  ## BPF monitoring and Agent Harbor are always skipped here: they are the
  ## privileged run's. A ticked PATH or `.desktop` box is passed explicitly.
  result = @["install", "--no-bpf", "--no-agent-harbor", "--json"]
  if choices.desktop:
    result.add "--desktop"
  if choices.path:
    result.add "--path"

proc needsPrivilegedInstall*(choices: InstallPromptChoices): bool =
  ## Whether the user ticked a step that only the privileged run performs.
  choices.bpf or choices.agentHarbor

proc privilegedInstallArgs*(ctExe: string;
                            choices: InstallPromptChoices): seq[string] =
  ## The arguments of `pkexec` for the privileged run: `ctExe`, the `ct` to
  ## run, by its path, then the arguments of `ct install`.
  ##
  ## PATH and the `.desktop` file are skipped: the unprivileged run did them
  ## for the user. Each of BPF monitoring and Agent Harbor is passed
  ## explicitly, on or off, as the user chose.
  result = @[ctExe, "install", "--no-path", "--no-desktop", "--json"]
  result.add(if choices.bpf: "--bpf" else: "--no-bpf")
  result.add(if choices.agentHarbor: "--agent-harbor" else: "--no-agent-harbor")
