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
## Target-neutral (no `os`, no `jsffi`): the native and the JavaScript loaders
## share this one list.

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
