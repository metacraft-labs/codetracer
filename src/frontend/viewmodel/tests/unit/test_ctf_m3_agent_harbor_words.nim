## test_ctf_m3_agent_harbor_words.nim — CTF-M3: what every front-end's
## session list item and its error say (`headless_app/agent_harbor_words`).
##
## The words are a manager decision (Note 465, provisional, awaiting the
## operator; `spec/GUI/Agent-Harbor-Front-End.md` "The item's words"): the
## product's name, capitalized, with a short form for a bar with no room.
## The terminal brackets the same words. Pure; no mocks.

import std/[strutils, unittest]
import ../../../headless_app/agent_harbor_words

suite "CTF-M3: the Agent Harbor item's words":
  test "sessions waiting in the list, in full and short":
    check agentHarborItemWords(2, unavailable = false) ==
      (full: "2 Agent Harbor sessions", short: "2 AH")
    check agentHarborItemWords(1, unavailable = false) ==
      (full: "1 Agent Harbor session", short: "1 AH")

  test "no session waiting: no item":
    check agentHarborItemWords(0, unavailable = false) == (full: "", short: "")

  test "a server that refused or cannot be read says so, whatever is listed":
    check agentHarborItemWords(0, unavailable = true) ==
      (full: "Agent Harbor unavailable", short: "AH off")
    check agentHarborItemWords(5, unavailable = true) ==
      (full: "Agent Harbor unavailable", short: "AH off")

  test "the terminal's form is the same words in brackets":
    check terminalItemWords(2, unavailable = false) ==
      (full: "[2 Agent Harbor sessions]", short: "[2 AH]")
    check terminalItemWords(0, unavailable = true) ==
      (full: "[Agent Harbor unavailable]", short: "[AH off]")
    check terminalItemWords(0, unavailable = false) == (full: "", short: "")

suite "CTF-M3: the session list's words when it cannot list":
  test "a refusal (401) is a configuration to fix in Agent Harbor":
    check agentHarborErrorWords("Harbor session list failed (HTTP 401): no") ==
      "Agent Harbor must be configured for this client"
  test "anything else could not be read":
    check agentHarborErrorWords("connection refused") ==
      "Agent Harbor could not be read"

suite "CTF-M3: which server an opened session's view names":
  test "the server's address, with where CodeTracer found it":
    check agentHarborServerLabel("http://127.0.0.1:4111", "configuration") ==
      "http://127.0.0.1:4111 (configuration)"
    check agentHarborServerNote(agentHarborServerLabel(
      "http://127.0.0.1:4111", "local daemon")) ==
      "Server: http://127.0.0.1:4111 (local daemon)."
  test "the note says Server once, whatever the label holds":
    # The desktop's note once read "Server: live: http://…": the main
    # process's label carried a word of its own and the note added another.
    let note = agentHarborServerNote(agentHarborServerLabel("http://h:1", "configuration"))
    check note.count("Server") == 1
    check "live:" notin note
  test "no server: no note":
    check agentHarborServerNote("") == ""
