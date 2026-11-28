## viewmodels/agent_workspace_vm.nim
##
## AgentWorkspaceVM — ViewModel for the Agent Workspace panel.
##
## The viewmodel itself now lives in nim-agents-isonim-viewmodels
## (`agent_panels/agent_workspace_vm`, CTF-M1 D87 (a)). This module keeps the
## old import path and the old surface, and `createAgentWorkspaceVM`, which
## gives the viewmodel CodeTracer's `ReplayDataStore`.
##
## The legacy ``AgentWorkspaceComponent`` remains the ACP/DeepReview IPC
## state carrier and Monaco owner.  The viewmodel carries the platform-neutral
## DOM snapshot rendered by ``isonim_agent_workspace_view``: workspace
## metadata, summary counts, file rows, selected file, overlay toggle,
## and notification count.

import ../store/replay_data_store
import nim_agents_isonim_viewmodels/agent_panels/agent_workspace_vm as
  moved_agent_workspace_vm

export moved_agent_workspace_vm

proc createAgentWorkspaceVM*(store: ReplayDataStore): AgentWorkspaceVM =
  newAgentWorkspaceVM(store)
