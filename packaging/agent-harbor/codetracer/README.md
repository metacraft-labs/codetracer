# CodeTracer Extension for Agent Harbor

`extension.toml` packages CodeTracer's MCP server (`session-manager trace mcp`,
see `docs/book/src/reference/mcp-tools.md`) as an Agent Harbor Extension named
`codetracer`. A task that attaches it (`extensions.with: ["codetracer"]`) gets the
server under the name `codetracer`, so a tool allow-list names its tools
`mcp__codetracer__trace_info`, `mcp__codetracer__exec_script`, and so on.

## Installing

```sh
ah extensions install codetracer --from packaging/agent-harbor/codetracer --yes
ah extensions remove codetracer   # only from the default set; the copy stays installed
ah extensions options codetracer --scope org \
  --set session_manager=/abs/path/to/session-manager \
  --set replay_server=/abs/path/to/replay-server
```

`install` also adds the Extension to the default set, which attaches it to
every session of that Agent Harbor home. `remove` without `--purge` takes it
out of that set again, so only a task that names it gets it.

The first two options name the binaries the agent's session starts; their
defaults are the bare names `session-manager` and `replay-server`, found on the
agent's `PATH`.

Four more options carry the licence a session's replays run under, which an
agent's environment does not carry: `license_file` (the licence file, as
`CODETRACER_LICENSE_FILE`), `data_home` (CodeTracer's data directory, where the
replay keeps its per-user state, as `CODETRACER_DATA_HOME`), `lease_file` (an
Enterprise lease that a process outside the session checked out for it, as
`CODETRACER_ENTERPRISE_HELD_LEASE_FILE`; the replay reads it only when its
licence needs a lease, and then makes no lease call of its own) and
`dev_license_verifying_key` (the base64 public key a development build of the
replay verifies licences against, as
`CODETRACER_DEV_LICENSE_VERIFYING_KEY_BASE64`; release builds ignore it). Each
is empty by default, which leaves the replay's own defaults. The first three are
meant to be set per task, inside a directory made for that task (`lease_file`
only for an Enterprise licence):

```json
"extensions": {"with": [{"name": "codetracer",
  "options": {"license_file": "/run/task/licence/licence.ctl",
              "data_home": "/run/task/licence/codetracer",
              "lease_file": "/run/task/licence/lease.json"}}]}
```

Agent Harbor gives the server every `env` entry of the manifest, with an
option that is not set interpolated as the empty string, so each of these four
is a CodeTracer variable that CodeTracer reads as unset when it is empty: the
replay then uses its own defaults (the default licence path; the data directory
`$CODETRACER_HOME/data`, else `$XDG_DATA_HOME/codetracer`, else
`~/.local/share/codetracer`). None of them is a variable other programs read, so
the agent's own `XDG_DATA_HOME` reaches the server and everything it starts
unchanged.

Agent Harbor keeps one installed copy per Extension name and resolves
a session's request to it by name, so a session relaunched later runs
whatever copy is installed then: install once per environment, from the build
that environment runs.

## What the server is started with

The server is started with no option. It is never given
`--allow-unconfined-scripts` or `--allow-host-source-reads`: without them,
`exec_script` runs scripts confined (and is refused on a host that cannot
confine them; `session-manager trace check-confinement` says whether this host
can), and source reads serve only a recording's own copies of its files.
