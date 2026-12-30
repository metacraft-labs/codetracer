## headless_app/agent_session_model.nim -- what an opened Agent Harbor
## session's tab shows, as values (CTF-M3, manager decision D88: an opened
## Agent Harbor session is a tab of the one strip, with no recording behind
## it). The host fills it (`agent_harbor_host.viewOf`); each front-end draws
## it (the terminal's `tui/app/views/agent_session_view`, the window's
## `gpui/agent_harbor/ah_agent_session_tab`). Pure.

type
  AgentSessionFact* = object
    label*: string
    value*: string

  AgentSessionView* = object
    ## What an opened Agent Harbor session's tab shows: its title, then one
    ## line per fact the session list knows about it (its state, why it
    ## waits, where it was started, its initiative, its id), then a note.
    ## A front-end draws it; `shown` is false when no such tab is shown.
    shown*: bool
    title*: string
    facts*: seq[AgentSessionFact]
      ## In order; a fact with an empty value is not drawn.
    note*: string
      ## One muted line under the facts ("" for none).
