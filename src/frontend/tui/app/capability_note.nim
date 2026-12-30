## app/capability_note.nim — when a terminal's late answer may rewrite the
## status line.
##
## The status line holds one notification. The start-up frame writes the
## capability negotiation's note there (`bg: osc11 #1e1e2e -> dark`), and a
## terminal's answer that arrives after the start-up probe's bound re-decides
## the capabilities and writes the new note. That second write used to be
## unconditional, so it replaced whatever the line said by then. The message
## it replaced could be one the user had not read yet: a refused saved layout
## (`saved layout ignored (NotJson): …`), a refused setting, a refused
## column-width store (codetracer-pm issue 2026-11-18, "A late start-up answer
## replaces the corrupt-layout note on the terminal's status line").
##
## The rule here: a late answer rewrites the line only while the line still
## shows the capability note this session wrote last (or shows nothing). Any
## other message stays, and the re-decided note remains available from
## `:terminal-info` and `--capabilities`.
##
## ONE EXCEPTION, the open's position text (`describe(session)`, with the
## remedy that outlives frame 0). It is a routine fact, not a message the
## user has to read, and the open writes it over the start-up note — so an
## answer that missed the probe's bound (read only once the main loop runs,
## after the open) was never reported at all: on a slow link the user never
## learned where the background decision came from (codetracer-pm issue
## 2026-11-30, "A late OSC 11 answer is never reported on the terminal's
## status line"). The slot remembers that text (`positionNote`), and while
## the line still shows it a late answer's note is written AFTER it
## (`<position> | <note>`): the location stays where it was read, and the
## report is added rather than lost.

import std/strutils

type
  CapabilityNoteSlot* = object
    ## The capability note this session last wrote to the status line; ""
    ## before it wrote one.
    written*: string
    position*: string
      ## The open's position text this session last wrote (`positionNote`);
      ## while the line starts with it, a late answer's note follows it.

proc startupNote*(slot: var CapabilityNoteSlot; note, rest: string): string =
  ## The start-up frame's notification: `note`, then `rest` (already
  ## starting with its own separator, or ""). Remembers `note`.
  slot.written = note
  note & rest

proc positionNote*(slot: var CapabilityNoteSlot; text: string): string =
  ## The open's position text, as the status line's notification. Remembers
  ## it, so a late answer's note can follow it (`lateNote`).
  slot.position = text
  text

proc lateNote*(slot: var CapabilityNoteSlot; current, note: string):
    tuple[write: bool; text: string] =
  ## A late answer re-decided the capabilities and `note` describes them.
  ## Whether to replace `current`, the status line's notification, and with
  ## what: after the open's position text when `current` still starts with
  ## it; otherwise only when `current` is empty or is still the note this
  ## slot wrote (with whatever the start-up frame appended).
  if slot.position.len > 0 and current.startsWith(slot.position):
    # The open's position text, alone or with an earlier late note after it.
    slot.written = note
    return (true, slot.position & " | " & note)
  let ours = current.len == 0 or
             (slot.written.len > 0 and current.startsWith(slot.written))
  if not ours:
    return (false, current)
  slot.written = note
  (true, note)
