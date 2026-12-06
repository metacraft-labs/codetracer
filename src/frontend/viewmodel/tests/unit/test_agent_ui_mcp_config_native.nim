## test_agent_ui_mcp_config_native.nim
##
## `NativeAgentHost` builds the same ACP stdio `mcpServers` descriptor as the
## shared builder when it is configured, and none when it is not.
##
## A suite of its own because its subject, `host/native_agent_host.nim`, is a
## native host: its live worker (`host/agent_live_worker.nim`) runs on a
## `Thread`, which neither a wasm32 build (`--threads:off`) nor `nim js` has.
## The portable cases are `test_agent_ui_mcp_config.nim`, which runs on all
## three backends.

import std/[json, unittest]

import isonim/core/owner

import ../../agent_ui_mcp_config
import ../../backend/mock_backend
import ../../store/replay_data_store
import ../../host/native_agent_host

suite "FDR-4.5: the native host's ACP stdio mcpServers descriptor":
  test "NativeAgentHost builds identical ACP stdio mcpServers descriptor when configured":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let mockBackend = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mockBackend.toBackendService())
      let host = newNativeAgentHost(store)
      defer: host.close()

      # Unconfigured by default -> zero breaking changes to existing native hosts.
      check host.uiMcpServersJson() == newJArray()

      host.configureUiMcp(
        bridgeUrl = "http://127.0.0.1:45678",
        authToken = "secret-token-xyz",
        scriptPath = "/opt/codetracer/codetracer_ui_mcp_server.mjs",
        nodeCommand = "/usr/bin/node",
        sessionId = "native-tab-1")
      let expected = buildUiMcpServersArray(UiMcpServerConfig(
        serverName: CodetracerUiMcpServerName,
        nodeCommand: "/usr/bin/node",
        scriptPath: "/opt/codetracer/codetracer_ui_mcp_server.mjs",
        bridgeUrl: "http://127.0.0.1:45678",
        authToken: "secret-token-xyz",
        sessionId: "native-tab-1",
      ))
      check host.uiMcpServersJson() == expected
