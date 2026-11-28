## The terminal's Agent Harbor source: which server it follows, and the
## session strip and session list it keeps live from that server.
##
## No mocks: server choice reads real files (a daemon's published endpoint
## written under a temporary directory) through an injected environment,
## and the live cases start a private, real `ah server` through
## nim-agent-harbor's `testing/real_server`. The test is the host and calls
## `tick`, as the terminal's loop does.
##
## Checks sit outside closures: a `check` inside one records its failure in
## a global and the case still reports OK.
##
## When no `ah` binary is available the live cases are skipped with the
## reason printed.

import std/[monotimes, os, sequtils, strutils, tables, tempfiles, times, unittest]
import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agents_isonim_viewmodels

import ../host/agent_harbor_source

const apiKey = "codetracer-tui-fleet-key"

proc lookup(vars: openArray[(string, string)]): EnvLookup =
  let table = vars.toTable
  result = proc(name: string): string = table.getOrDefault(name, "")

proc published(dir: string; port: int) =
  writeFile(dir / "server.pid",
    """{"pid": 1, "rest": {"host": "127.0.0.1", "port": """ & $port & "}}")

suite "which Agent Harbor server the terminal follows":
  test "the environment overrides the configuration":
    let choice = chooseServer("http://config:1", "config-key",
      lookup({"CODETRACER_AGENT_HARBOR_URL": "http://env:2",
              "CODETRACER_AGENT_HARBOR_API_KEY": "env-key"}))
    check choice.found
    check choice.baseUrl == "http://env:2"
    check choice.apiKey == "env-key"
    check choice.origin == soEnvironment

  test "the configuration wins over the local daemon":
    let dir = createTempDir("ctah", "")
    defer: removeDir(dir)
    published(dir, 4111)
    let choice = chooseServer("http://config:1", "", lookup({"AH_HOME": dir}))
    check choice.baseUrl == "http://config:1"
    check choice.origin == soConfiguration

  test "with neither, the local daemon's published endpoint, with no key":
    let dir = createTempDir("ctah", "")
    defer: removeDir(dir)
    published(dir, 4111)
    let choice = chooseServer("", "a-key-for-a-configured-server",
      lookup({"AH_HOME": dir}))
    check choice.found
    check choice.baseUrl == "http://127.0.0.1:4111"
    check choice.origin == soLocalDaemon
    check choice.apiKey == ""

  test "no server at all: not found, with the reason":
    let dir = createTempDir("ctah", "")
    defer: removeDir(dir)
    let choice = chooseServer("", "", lookup({"AH_HOME": dir}))
    check not choice.found
    check "server.pid" in choice.reason
    check newAgentHarborSource(choice).isNil

let binary = serverBinary()

template needsServer(body: untyped) =
  if binary.len == 0:
    echo "SKIPPED: no Agent Harbor server binary: `ah` is not on PATH and " &
      "AH_SERVER_BIN is unset"
    skip()
  else:
    body

proc tickUntil(source: AgentHarborSource; done: proc(): bool;
               seconds = 30): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard source.tick()
    if done(): return true
    sleep(20)
  false

suite "the terminal's Agent Harbor source, against a real server":
  test "sessions are listed, and get a tab only when opened":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      let ready = source.tickUntil(proc(): bool =
        source.strip.state.val == asReady and source.live.connected)
      let repo = server.root / "repo"
      createDir(repo)
      discard execShellCmd("git init -q -b main " & quoteShell(repo) &
        " && git -C " & quoteShell(repo) &
        " -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m i")
      let creator = newHarborClient(server.baseUrl, nativeTransport(),
        apiKeyAuth(apiKey))
      let id = creator.createTask(probeTask(repo, "tui probe")).sessionIds[0]
      let listed = source.tickUntil(proc(): bool = source.listedCount == 1)
      let tabsBefore = source.strip.tabs.len
      let opened = source.strip.openSession(id)
      let tabsAfter = source.strip.tabs.mapIt(it.id)
      check ready
      check listed
      check tabsBefore == 0
      check opened
      check tabsAfter == @[id]
      check source.listedCount == 0
      check source.itemLabel == ""

  test "the top bar's item counts the sessions waiting in the list":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      discard source.tickUntil(proc(): bool = source.strip.state.val == asReady)
      let empty = source.itemLabel
      let repo = server.root / "repo"
      createDir(repo)
      discard execShellCmd("git init -q -b main " & quoteShell(repo) &
        " && git -C " & quoteShell(repo) &
        " -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m i")
      let creator = newHarborClient(server.baseUrl, nativeTransport(),
        apiKeyAuth(apiKey))
      for i in 0 ..< 2:
        discard creator.createTask(probeTask(repo, "tui probe " & $i))
      discard source.tickUntil(proc(): bool = source.listedCount == 2)
      check empty == ""
      check source.itemLabel == "[2 Agent Harbor sessions]"

  test "a refused server is an error the item says, not an empty fleet":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, origin: soLocalDaemon))   # no key
      defer: source.close()
      discard source.tickUntil(proc(): bool = source.strip.state.val != asLoading)
      check source.strip.state.val == asError
      check "401" in source.strip.error.val
      check "agent harbor" in source.itemLabel.toLowerAscii
      check "unavailable" in source.itemLabel
      # OPERATOR DIRECTION 2026-11-27 (Note 460): CodeTracer sends only what
      # its own surfaces set, so a refusal says Agent Harbor must be
      # configured for this client; the session list opens on that error.
      let menu = source.sessionsMenu
      check menu.entries.len >= 1
      check menu.entries[0].label == AgentHarborNotConfigured
      check not menu.entries[0].enabled
      check "401" in menu.entries[0].reason

  test "a server that cannot be read is an error the session list says":
    # A port nothing listens on: not a refusal, so not the configuration's.
    let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
      baseUrl: "http://127.0.0.1:" & $freePort().int, origin: soConfiguration))
    defer: source.close()
    discard source.tickUntil(proc(): bool = source.strip.state.val != asLoading)
    let menu = source.sessionsMenu
    check source.strip.state.val == asError
    check menu.entries.len >= 1
    check menu.entries[0].label == AgentHarborUnreadable
    check not menu.entries[0].enabled
    check menu.entries[0].reason.len > 0
