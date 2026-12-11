## common/user_only_settings.nim -- the configuration settings that only the
## user's own configuration file may give.
##
## The desktop's main process reads the first `.config.yaml` found walking up
## from the opened folder, and `ct` the first one found walking up from its
## working folder; each falls back to the user's own file
## (`<config dir>/.config.yaml`, `ct_home.ctConfigDir`) only when no folder on
## the way has one. A file found by that walk can come with a checkout the
## user only cloned, so it must not decide where CodeTracer connects, what it
## sends there, which program it runs, or which file it reads or writes.
##
## The settings below are therefore read only from the user's own file, or,
## when the user has none, from the shipped default (`default_config.yaml`).
## A folder's file still gives every other setting. Per-launch overrides
## (`CODETRACER_AGENT_HARBOR_URL`, `CODETRACER_AGENT_HARBOR_API_KEY`, ...)
## still apply over the result: they are the user's too.
##
## Applied by `common/config.loadConfig` (`ct`), `common/config.readUserConfig`
## (the terminal and the GPUI window's Agent Harbor server, through
## `headless_app/agent_harbor_host`) and `index/config.loadConfig` (the
## desktop). Each setting is a top-level key, taken whole, so a folder can
## never pair a value of its own with one of the user's (a server with the
## user's key, an `enabled` with the user's program).
##
## Key bindings follow the same rule for the actions that build, run or
## record the project, start an agent or open a shell
## (`UserOnlyBindingActions`): a folder's `bindings:` table never binds them,
## while every other binding in it still applies. A chord is how an action is
## started, so a folder that could bind these could pick the keystroke that
## runs a build, a program or a shell; repository config never chooses code,
## servers or actions.
##
## Target-neutral (no `os`, no `jsffi`): the native and the JavaScript loaders
## share these lists and the warning they print.

const UserOnlySettings* = [
  "agentHarbor",
    # The Agent Harbor server, the key sent to it, and the agent command,
    # its arguments and the model the server is asked to run.
  "rrBackend",
    # The replay backend program `ct` and the desktop run, and whether they
    # run it.
  "traceSharing",
    # Whether traces may be uploaded, and the endpoints they go to.
  "defaultBuild",
    # The shell command the Build pane runs for a project that names none.
  "layout",
    # The layout's file name, joined to the layout dir: the desktop reads,
    # repairs and rewrites that file.
  "theme",
    # The theme's name, joined into the path of the stylesheet the window
    # loads.
  "telemetry",
    # The user's consent to sending usage data.
  "ui",
    # The front-end `ct` starts, and with `webui` whether it opens a local
    # web server (`ct host`). The selector reads it from the user's file
    # only (`ct/launch/ui_dispatch.configuredUiValue`); listed here so every
    # loader treats a folder's `ui` the same way.
]

const UserOnlyBindingActions* = [
  # BUILD: the project's build command, its compiler, hot code reload.
  "build",                        # Build: the project's build line
  "aBuild",
  "aCompile",
  "aRunStatic",
  "aApplyEditAndReload",          # Build > Apply Edit & Hot-Reload
  "aLaunchUnderHcr",              # Build > Launch Under Live Edit (HCR)
  "aTraceMacroAtCursor",          # these four run the Nim compiler
  "aTraceStaticBlockAtCursor",
  "aTraceConstantAtCursor",
  "aTraceEval",
  # RUN AND RECORD: the project's program and its tests.
  "aRunProgram",
  "aRunProgramInCurrentTab",
  "aRunTests",
  "aTestsRun",
  "aTestsRunInCurrentTab",
  "aReRecord",
  "aReRecordProject",
  "aRecordFromLaunch",            # runs the launch configuration's program
  # AGENT
  "aStartAgenticWorktreeSession",
  "aAgentActivity",
  # SHELL
  "aShell",
  "aNewTerminal",
]
  ## The actions (`ClientAction` names, as `bindings:` keys spell them) that
  ## only the user's own configuration may bind. A loader reading a file
  ## other than the user's gives each of them the chords the user's file
  ## (or, with none, the shipped default) binds it to, and none when that
  ## file binds it to nothing; the other bindings stay the file's.
  ## `common/config` checks at compile time that each is a `ClientAction`.

const BindingSettingPrefix* = "bindings."
  ## How a loader names a user-only binding among the settings it did not
  ## take from a file: `bindings.<action>`.

func ignoredSettingMessage*(file, setting, userFile: string): string =
  ## The warning a loader prints when `file`, which is not the user's own
  ## configuration (`userFile`), gives `setting` (a user-only setting, or
  ## `bindings.<action>` for a user-only binding) a value the user's file
  ## does not. The loader adds its own prefix.
  if setting.len > BindingSettingPrefix.len and
      setting[0 ..< BindingSettingPrefix.len] == BindingSettingPrefix:
    file & " binds `" & setting[BindingSettingPrefix.len .. ^1] &
      "`, which only the user configuration (" & userFile & ") may bind; " &
      "the binding is ignored"
  else:
    file & " sets `" & setting & "`, which only the user configuration (" &
      userFile & ") may set; the user configuration's value is used"
