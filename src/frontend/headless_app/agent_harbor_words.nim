## headless_app/agent_harbor_words.nim — what the session list says when it
## cannot list Agent Harbor's sessions, for every front-end (the terminal,
## the window, the desktop app's renderer).
##
## CodeTracer sends only what its own surfaces set (OPERATOR DIRECTION
## 2026-11-27, `spec/GUI/Agent-Harbor-Front-End.md` "Connecting to Agent
## Harbor"), so a server that refuses CodeTracer (401) is remedied in Agent
## Harbor's configuration, and the list says so rather than showing an empty
## fleet. Pure: native and JavaScript.

import std/strutils

const
  AgentHarborNotConfigured* = "Agent Harbor must be configured for this client"
    ## What the session list says when the server refuses CodeTracer (401).
  AgentHarborUnreadable* = "Agent Harbor could not be read"
    ## What it says for any other failure to list the sessions.

proc agentHarborErrorWords*(error: string): string =
  ## The session list's words for the strip's `error`: the server's refusal
  ## (its answer names HTTP 401), or any other failure.
  if "401" in error: AgentHarborNotConfigured else: AgentHarborUnreadable

proc agentHarborItemWords*(listed: int; unavailable: bool): tuple[full, short: string] =
  ## The session list item's words in a window: how many sessions wait in
  ## the list (`listed`), or that the server refused or cannot be read; the
  ## short form for a bar with no room for the full one. ("", "") draws no
  ## item: no session waits.
  if unavailable: return ("Agent Harbor unavailable", "AH off")
  if listed <= 0: return ("", "")
  let full = if listed == 1: "1 Agent Harbor session"
             else: $listed & " Agent Harbor sessions"
  (full, $listed & " AH")

proc terminalItemWords*(listed: int; unavailable: bool): tuple[full, short: string] =
  ## The same words as the terminal's top bar draws them, in brackets.
  let words = agentHarborItemWords(listed, unavailable)
  if words.full.len == 0: return ("", "")
  ("[" & words.full & "]", "[" & words.short & "]")

proc agentHarborServerLabel*(baseUrl, origin: string): string =
  ## Which server a host follows, as its views name it: the address, and
  ## where CodeTracer found it (`origin`: "configuration", "environment",
  ## "local daemon"). The desktop's main process sends this to its windows.
  baseUrl & " (" & origin & ")"

proc agentHarborServerNote*(label: string): string =
  ## The opened session's view's note on its server, from the host's
  ## `agentHarborServerLabel`; "" when there is none.
  if label.len == 0: "" else: "Server: " & label & "."
