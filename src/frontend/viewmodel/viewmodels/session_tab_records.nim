## viewmodels/session_tab_records.nim -- what the window's tab bar holds, as
## plain records: the recordings' session tabs with their trace sub-tabs, the
## opened Agent Harbor sessions' tabs, the bar's Agent Harbor item and its
## inbox group.
##
## These are ViewModel data (Front-End-Layering.md section 2): the desktop's
## renderer derives them (`ui/session_tabs`, `viewmodels/agent_harbor_tab_records`)
## and the IsoNim tab bar view (`views/isonim_session_tabs_view`, which
## re-exports this module) draws them. They live here rather than in the view
## so a ViewModel can build them without importing a view.
##
## Pure: native and JavaScript.

type
  SessionSubTabState* = enum
    sstReady = "ready"
    sstLoading = "loading"
    sstFailed = "failed"

  SessionSubTabRecord* = object
    ## One numbered trace sub-tab inside a same-workspace session tab
    ## (Multi-Window-Tab-Management.md §"Same-workspace trace sub-tabs and
    ## calm in-place loading").
    id*: string
    sessionIndex*: int
    number*: int
    label*: string
    tooltip*: string
    kind*: string
    state*: SessionSubTabState
    active*: bool

  SessionTabRecord* = object
    label*: string
    agentSession*: bool
      ## An opened Agent Harbor session's tab (CTF-M3, manager decision D88):
      ## a tab of the one strip with no recording behind it. It is drawn even
      ## when it is the strip's only tab, and is always closable (closing it
      ## sends the session back to the session list).
    tooltip*: string
      ## The tab's tooltip ("" for none): an Agent Harbor tab's is the
      ## session's state.
    sessionIndex*: int = -1
    subTabs*: seq[SessionSubTabRecord]

  AgentHarborItemRecord* = object
    ## The bar's Agent Harbor item: how many sessions wait in the session
    ## list, which it opens. "" draws no item. The caller picks the full or
    ## short words for the room the bar has ("2 Agent Harbor sessions",
    ## "2 AH"; `spec/GUI/Agent-Harbor-Front-End.md`, "The item's words").
    text*: string
    tooltip*: string

  InboxGroupRecord* = object
    ## The bar's inbox group (CTF-M7 4b; CTF-P1d step 8, D32): the bell with
    ## the inbox's count, Previous and Next, and the auto-switch mark,
    ## right-aligned after the Agent Harbor item. Not drawn unless `shown`.
    ## Every front-end reads the same state and words
    ## (`agent_harbor_sessions_bar_words`); `viewmodels/agent_harbor_tab_records`
    ## builds this from the window's `InboxVM`.
    shown*: bool
    muted*: bool          ## nothing waits: the bell in the quiet ink, no count
    badge*: string        ## the count beside the bell; "" for none
    badgeRole*: string    ## the count's ink: `warning`, `info` or `quiet`
    prevEnabled*, nextEnabled*: bool
    autoOn*: bool         ## auto-switch is on: the mark beside the bell
    bellTitle*, prevTitle*, nextTitle*: string
