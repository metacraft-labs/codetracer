## viewmodels/terminal_output_model.nim — the Terminal Output pane's MODEL,
## shared by the desktop, the terminal and the GPUI window.
##
## Spec: `codetracer-specs/spec/GUI/Core-Panes/Terminal-Output-Pane.md`.
##
## Pure: no ViewModel, no renderer, no signal, no `when defined(js)`. It
## compiles for the C and the JavaScript backends alike, and every front-end
## reads the SAME answers from it — so the desktop's spans, the terminal's
## cells and the window's text runs cannot disagree about which characters a
## program wrote in which colour, or what its screen looked like at a tick.
##
## ## What it holds
##
##  1. **An ANSI scanner** (`AnsiScanner`): the recorded byte stream split into
##     text, C0 controls, CSI and ESC sequences — streaming, so a sequence a
##     program split across two writes is still one sequence.
##  2. **SGR decoding** (`applySgr`): the attributes a run was written in, as
##     DATA (`types.TermAttrs`) — foreground, background, bold, faint, italic,
##     underline, blink, reverse, hidden, strike. The desktop used to keep
##     `ansi_up`'s HTML here, which only a browser can draw.
##  3. **The line view** (`buildTerminalLines`): the output split into lines and
##     each line into fragments — one styled run of one write — exactly the
##     grouping the desktop's line cache made, with every escape sequence that
##     is not SGR dropped and tabs expanded to the next multiple of eight.
##  4. **The screen view** (`TermScreen`, `TerminalScreenModel`): a terminal
##     emulator state machine over the same stream — cursor addressing, erase,
##     insert / delete, scroll regions, the alternate screen, autowrap — with
##     PERIODIC SNAPSHOTS, so the screen at any write is reconstructed by
##     replaying only from the nearest snapshot (§3 "Cost"), never from byte 0.
##     Its semantics follow libvterm's (`nim-libvterm`), which the tests use as
##     the reference emulator.
##  5. **The built-in scrubber's range and marks** — the writes, first to last,
##     and where the program cleared the screen or switched to / from the
##     alternate screen.

import std/[algorithm, base64, hashes, json, math, options, sets, strutils,
            tables, unicode]

import ../store/types

# ---------------------------------------------------------------------------
# 1. The scanner
# ---------------------------------------------------------------------------

type
  AnsiState = enum
    asGround, asEscape, asEscInter, asCsi, asOsc, asOscEsc, asString,
    asStringEsc, asCharset

  AnsiTokenKind* = enum
    atText      ## printable text (UTF-8)
    atControl   ## a C0 control byte (`ch`)
    atCsi       ## `ESC [ <private> <params> <inter> <final>`
    atEsc       ## `ESC <inter> <final>`; an OSC string (`ESC ] … BEL` /
                ## `ST`) as `ch` `]` with its payload in `text`

  AnsiToken* = object
    kind*: AnsiTokenKind
    text*: string
    ch*: char
      ## The control byte, or the sequence's final byte.
    params*: seq[seq[int]]
      ## CSI parameters: one group per `;`, sub-parameters per `:`; an
      ## omitted parameter is -1.
    private*: char
      ## `?`, `>`, `<` or `=` right after `CSI`, else `'\0'`.
    inter*: string
      ## Intermediate bytes (0x20..0x2f).
    byteOffset*: int
      ## Start byte offset within the `data` chunk passed to `scanAnsi`.
    byteLen*: int
      ## Byte length spanned in the `data` chunk (for APC/DCS, `payloadBytes`
      ## holds the total payload size even when `text` is truncated).
    payloadBytes*: int
      ## Total payload byte length for OSC / APC / DCS strings.

  AnsiScanner* = object
    ## The scanner's state BETWEEN writes, so an escape sequence split across
    ## two writes is read as one.
    state: AnsiState
    groups: seq[seq[int]]
    cur: int
    hasCur: bool
    private: char
    inter: string
    osc: string
      ## The OSC string being read (bounded: `MaxOscBytes`).
    strKind: char
      ## Introducer for `asString`: `'P'` (DCS), `'_'` (APC), `'X'` (SOS), `'^'` (PM).
    strBuf: string
      ## Captured prefix of an APC / DCS string (bounded: `MaxStringCaptureBytes`).
    strPayloadBytes: int
      ## Total payload bytes seen in the current `asString` sequence.
    seqStartOffset: int
      ## Start offset within the current `data` chunk (0 if started in a prior chunk).

const
  MaxOscBytes = 4096
    ## An OSC string longer than this is cut (a title, a hyperlink, the Shell
    ## pane's action marks are far shorter); the rest is still consumed.
  MaxStringCaptureBytes = 8192
    ## Prefix kept from APC/DCS payloads (Kitty header + 4096B base64 chunk,
    ## Sixel header + band markers) so full Kitty PNG chunks reassemble cleanly
    ## while still bounding arbitrary DCS strings.

proc flushParam(sc: var AnsiScanner; newGroup: bool) =
  if sc.groups.len == 0:
    sc.groups.add @[]
  sc.groups[^1].add(if sc.hasCur: sc.cur else: -1)
  sc.cur = 0
  sc.hasCur = false
  if newGroup:
    sc.groups.add @[]

proc scanAnsi*(sc: var AnsiScanner; data: string): seq[AnsiToken] =
  ## Split `data` into tokens, continuing from where the previous write left
  ## the scanner.
  var text = ""
  var textStart = 0
  if sc.state != asGround:
    sc.seqStartOffset = 0
  template flushText() =
    if text.len > 0:
      result.add AnsiToken(kind: atText, text: text,
                           byteOffset: textStart, byteLen: text.len)
      text = ""
  for idx, c in data:
    let b = ord(c)
    case sc.state
    of asGround:
      if c == '\x1b':
        flushText()
        sc.state = asEscape
        sc.inter = ""
        sc.seqStartOffset = idx
      elif b < 0x20:
        flushText()
        result.add AnsiToken(kind: atControl, ch: c,
                             byteOffset: idx, byteLen: 1)
      elif b == 0x7f:
        discard
      else:
        if text.len == 0:
          textStart = idx
        text.add c
    of asEscape:
      case c
      of '[':
        sc.state = asCsi
        sc.groups = @[]
        sc.cur = 0
        sc.hasCur = false
        sc.private = '\0'
        sc.inter = ""
      of ']':
        sc.state = asOsc
        sc.osc = ""
      of 'P', 'X', '^', '_':
        sc.state = asString
        sc.strKind = c
        sc.strBuf = ""
        sc.strPayloadBytes = 0
      of '(', ')', '*', '+', '-', '.', '/':
        sc.state = asCharset
      of '\x1b':
        sc.state = asEscape
        sc.seqStartOffset = idx
      else:
        if b >= 0x20 and b <= 0x2f:
          sc.inter.add c
          sc.state = asEscInter
        elif b >= 0x30 and b <= 0x7e:
          result.add AnsiToken(kind: atEsc, ch: c, inter: sc.inter,
                               byteOffset: sc.seqStartOffset,
                               byteLen: idx - sc.seqStartOffset + 1)
          sc.state = asGround
        elif b < 0x20:
          result.add AnsiToken(kind: atControl, ch: c,
                               byteOffset: idx, byteLen: 1)
        else:
          sc.state = asGround
    of asEscInter:
      if b >= 0x20 and b <= 0x2f:
        sc.inter.add c
      elif b >= 0x30 and b <= 0x7e:
        result.add AnsiToken(kind: atEsc, ch: c, inter: sc.inter,
                             byteOffset: sc.seqStartOffset,
                             byteLen: idx - sc.seqStartOffset + 1)
        sc.state = asGround
      else:
        sc.state = asGround
    of asCharset:
      sc.state = asGround
    of asCsi:
      if c >= '0' and c <= '9':
        sc.cur = sc.cur * 10 + (b - ord('0'))
        if sc.cur > 1_000_000: sc.cur = 1_000_000
        sc.hasCur = true
      elif c == ';':
        sc.flushParam(newGroup = true)
      elif c == ':':
        sc.flushParam(newGroup = false)
      elif c in {'?', '>', '<', '='} and sc.groups.len == 0 and
           not sc.hasCur and sc.private == '\0':
        sc.private = c
      elif b >= 0x20 and b <= 0x2f:
        sc.inter.add c
      elif b >= 0x40 and b <= 0x7e:
        if sc.hasCur or sc.groups.len > 0:
          sc.flushParam(newGroup = false)
        result.add AnsiToken(kind: atCsi, ch: c, params: sc.groups,
                             private: sc.private, inter: sc.inter,
                             byteOffset: sc.seqStartOffset,
                             byteLen: idx - sc.seqStartOffset + 1)
        sc.state = asGround
      elif c == '\x1b':
        sc.state = asEscape
        sc.inter = ""
        sc.seqStartOffset = idx
      elif b < 0x20:
        # A C0 control inside a CSI sequence is executed (xterm, libvterm).
        result.add AnsiToken(kind: atControl, ch: c,
                             byteOffset: idx, byteLen: 1)
      else:
        sc.state = asGround
    of asOsc:
      if c == '\x07':
        result.add AnsiToken(kind: atEsc, ch: ']', text: sc.osc,
                             byteOffset: sc.seqStartOffset,
                             byteLen: idx - sc.seqStartOffset + 1,
                             payloadBytes: sc.osc.len)
        sc.state = asGround
      elif c == '\x1b':
        sc.state = asOscEsc
      elif sc.osc.len < MaxOscBytes:
        sc.osc.add c
    of asOscEsc:
      if c == '\\':
        result.add AnsiToken(kind: atEsc, ch: ']', text: sc.osc,
                             byteOffset: sc.seqStartOffset,
                             byteLen: idx - sc.seqStartOffset + 1,
                             payloadBytes: sc.osc.len)
        sc.state = asGround
      else:
        sc.state = asOsc
    of asString:
      if c == '\x1b':
        sc.state = asStringEsc
      else:
        inc sc.strPayloadBytes
        if sc.strBuf.len < MaxStringCaptureBytes:
          sc.strBuf.add c
    of asStringEsc:
      if c == '\\':
        if sc.strKind in {'_', 'P'}:
          result.add AnsiToken(kind: atEsc, ch: sc.strKind, text: sc.strBuf,
                               byteOffset: sc.seqStartOffset,
                               byteLen: idx - sc.seqStartOffset + 1,
                               payloadBytes: sc.strPayloadBytes)
        sc.state = asGround
      else:
        inc sc.strPayloadBytes
        if sc.strBuf.len < MaxStringCaptureBytes:
          sc.strBuf.add '\x1b'
        if sc.strBuf.len < MaxStringCaptureBytes:
          sc.strBuf.add c
        sc.state = asString
  flushText()

func csiParam*(t: AnsiToken; i: int; default: int): int =
  ## The `i`-th parameter's first value, or `default` when omitted / zero
  ## where the sequence treats 0 as 1 (the caller decides by `default`).
  if i < t.params.len and t.params[i].len > 0 and t.params[i][0] >= 0:
    t.params[i][0]
  else:
    default

# ---------------------------------------------------------------------------
# 2. SGR
# ---------------------------------------------------------------------------

func termIndexed*(i: int): TermColor = TermColor(kind: tckIndexed, index: i)
func termRgbColor*(r, g, b: int): TermColor =
  TermColor(kind: tckRgb, r: r, g: g, b: b)

proc hash*(c: TermColor): Hash =
  !$(hash(ord(c.kind)) !& hash(c.index) !& hash(c.r) !& hash(c.g) !&
     hash(c.b))

proc hash*(a: TermAttrs): Hash =
  !$(hash(a.fg) !& hash(a.bg) !& hash(a.bold) !& hash(a.faint) !&
     hash(a.italic) !& hash(a.underline) !& hash(a.blink) !&
     hash(a.reverse) !& hash(a.hidden) !& hash(a.strike))

proc applySgr*(attrs: var TermAttrs; t: AnsiToken) =
  ## Apply one `CSI ... m` to `attrs`.
  if t.params.len == 0:
    attrs = TermAttrs()
    return
  # Flatten `;`-separated groups, keeping each `:`-group whole for 38/48/58.
  var i = 0
  var flat: seq[seq[int]] = t.params
  proc v(g: seq[int]): int = (if g.len > 0 and g[0] >= 0: g[0] else: 0)
  while i < flat.len:
    let g = flat[i]
    let n = v(g)
    case n
    of 0: attrs = TermAttrs()
    of 1: attrs.bold = true
    of 2: attrs.faint = true
    of 3: attrs.italic = true
    of 4:
      attrs.underline = not (g.len > 1 and g[1] == 0)
    of 5, 6: attrs.blink = true
    of 7: attrs.reverse = true
    of 8: attrs.hidden = true
    of 9: attrs.strike = true
    of 21: attrs.underline = true
    of 22:
      attrs.bold = false
      attrs.faint = false
    of 23: attrs.italic = false
    of 24: attrs.underline = false
    of 25: attrs.blink = false
    of 27: attrs.reverse = false
    of 28: attrs.hidden = false
    of 29: attrs.strike = false
    of 30 .. 37: attrs.fg = termIndexed(n - 30)
    of 39: attrs.fg = TermColor()
    of 40 .. 47: attrs.bg = termIndexed(n - 40)
    of 49: attrs.bg = TermColor()
    of 90 .. 97: attrs.fg = termIndexed(n - 90 + 8)
    of 100 .. 107: attrs.bg = termIndexed(n - 100 + 8)
    of 38, 48, 58:
      var colour = TermColor()
      var ok = false
      if g.len > 1:
        # The `:` form: 38:5:n, 38:2:r:g:b or 38:2::r:g:b.
        if g[1] == 5 and g.len >= 3:
          colour = termIndexed(max(0, g[2]) and 255); ok = true
        elif g[1] == 2 and g.len >= 5:
          let o = if g.len >= 6: 3 else: 2
          colour = termRgbColor(max(0, g[o]) and 255, max(0, g[o+1]) and 255,
                            max(0, g[o+2]) and 255)
          ok = true
      else:
        # The `;` form consumes the following groups.
        if i + 1 < flat.len:
          let mode = v(flat[i+1])
          if mode == 5 and i + 2 < flat.len:
            colour = termIndexed(v(flat[i+2]) and 255); ok = true
            i += 2
          elif mode == 2 and i + 4 < flat.len:
            colour = termRgbColor(v(flat[i+2]) and 255, v(flat[i+3]) and 255,
                              v(flat[i+4]) and 255)
            ok = true
            i += 4
          else:
            i += 1
      if ok:
        if n == 38: attrs.fg = colour
        elif n == 48: attrs.bg = colour
    else:
      discard
    inc i

const AnsiPalette16*: array[16, (int, int, int)] = [
  (0, 0, 0), (187, 0, 0), (0, 187, 0), (187, 187, 0),
  (0, 0, 187), (187, 0, 187), (0, 187, 187), (255, 255, 255),
  (85, 85, 85), (255, 85, 85), (0, 255, 0), (255, 255, 85),
  (85, 85, 255), (255, 85, 255), (85, 255, 255), (255, 255, 255)]
  ## The sixteen ANSI colours — the desktop's palette (`ansi_up` 6.0.6's
  ## `setup_palettes`), so the terminal and GPUI draw a recorded program's
  ## red in the red the desktop has always drawn it in.

func termColorRgb*(c: TermColor): (int, int, int) =
  ## The colour as RGB, through the desktop's palette (16 named colours, the
  ## 6x6x6 cube and the grey ramp of the 256-colour table). `tckDefault` has
  ## no RGB: the caller draws its surface's own colour.
  case c.kind
  of tckDefault: (0, 0, 0)
  of tckRgb: (c.r, c.g, c.b)
  of tckIndexed:
    let i = c.index
    if i < 16: AnsiPalette16[max(0, i)]
    elif i < 232:
      const levels = [0, 95, 135, 175, 215, 255]
      let j = i - 16
      (levels[j div 36], levels[(j div 6) mod 6], levels[j mod 6])
    else:
      let g = 8 + (i - 232) * 10
      (g, g, g)

func termHex*(c: TermColor): string =
  ## `#rrggbb`, or "" for the default colour.
  if c.kind == tckDefault:
    return ""
  let (r, g, b) = termColorRgb(c)
  "#" & toHex(r, 2).toLowerAscii & toHex(g, 2).toLowerAscii &
    toHex(b, 2).toLowerAscii

func drawnColours*(a: TermAttrs): tuple[fg, bg: TermColor] =
  ## The colours a run is DRAWN in: reverse video swaps them, a default one
  ## swapped becomes the palette's black / white (as `ansi_up` drew it). Every
  ## front-end that draws colours itself (the desktop's CSS, GPUI's runs)
  ## reads this; the terminal hands `reverse` to the terminal instead.
  var fg = a.fg
  var bg = a.bg
  if a.reverse:
    swap(fg, bg)
    if fg.kind == tckDefault: fg = termIndexed(0)
    if bg.kind == tckDefault: bg = termIndexed(7)
  (fg, bg)

func cssOf*(a: TermAttrs): string =
  ## The desktop's inline style for a run — the declarations `ansi_up` wrote
  ## (`color:rgb(r,g,b)`, `background-color:...`, `font-weight:bold`,
  ## `opacity:0.7`, `font-style:italic`, `text-decoration:underline`), plus
  ## the attributes `ansi_up` dropped (reverse, strike, hidden).
  let (fg, bg) = drawnColours(a)
  var parts: seq[string] = @[]
  if fg.kind != tckDefault:
    let (r, g, b) = termColorRgb(fg)
    parts.add "color:rgb(" & $r & "," & $g & "," & $b & ")"
  if bg.kind != tckDefault:
    let (r, g, b) = termColorRgb(bg)
    parts.add "background-color:rgb(" & $r & "," & $g & "," & $b & ")"
  if a.bold: parts.add "font-weight:bold"
  if a.faint: parts.add "opacity:0.7"
  if a.italic: parts.add "font-style:italic"
  var deco: seq[string] = @[]
  if a.underline: deco.add "underline"
  if a.strike: deco.add "line-through"
  if deco.len > 0: parts.add "text-decoration:" & deco.join(" ")
  if a.hidden: parts.add "visibility:hidden"
  parts.join(";")

func ansiClassOf*(a: TermAttrs): string =
  ## The desktop's classes for a run drawn in one of the sixteen named
  ## colours: `ansi-fg-N` / `ansi-bg-N`, N the palette index (0-15). The
  ## inline colour `cssOf` writes stays the dark themes' colour; the light
  ## theme repaints these classes in its own palette (`ansi_palette.styl`,
  ## D-79). Colours from the 256-colour cube and 24-bit colours are the
  ## program's exact choice and get no class.
  let (fg, bg) = drawnColours(a)
  var parts: seq[string] = @[]
  if fg.kind == tckIndexed and fg.index in 0 .. 15:
    parts.add "ansi-fg-" & $fg.index
  if bg.kind == tckIndexed and bg.index in 0 .. 15:
    parts.add "ansi-bg-" & $bg.index
  parts.join(" ")

func describe*(a: TermAttrs): string =
  ## One line, for a test's failure message and a capture's JSON.
  var parts: seq[string] = @[]
  if a.fg.kind != tckDefault: parts.add "fg=" & termHex(a.fg)
  if a.bg.kind != tckDefault: parts.add "bg=" & termHex(a.bg)
  for (on, name) in [(a.bold, "bold"), (a.faint, "faint"),
                     (a.italic, "italic"), (a.underline, "underline"),
                     (a.blink, "blink"), (a.reverse, "reverse"),
                     (a.hidden, "hidden"), (a.strike, "strike")]:
    if on: parts.add name
  if parts.len == 0: "plain" else: parts.join(" ")

# ---------------------------------------------------------------------------
# Decoding `ct/loaded-terminal`
# ---------------------------------------------------------------------------

proc terminalEventsFromJson*(body: JsonNode): seq[TerminalOutputEvent] =
  ## The writes of a `ct/load-terminal` answer (or `ct/loaded-terminal`
  ## event body): a JSON array of `ProgramEvent`s.
  if body.isNil or body.kind != JArray:
    return
  for i, e in body.getElems:
    var content = e{"content"}.getStr("")
    if e{"base64Encoded"}.getBool(false):
      try:
        content = decode(content)
      except CatchableError:
        discard
    result.add TerminalOutputEvent(
      content: content,
      rrTicks: uint64(max(0'i64, e{"directLocationRRTicks"}.getBiggestInt(0))),
      eventIndex: i,
      logIndex: e{"eventIndex"}.getInt(i),
      path: e{"highLevelPath"}.getStr(""),
      line: e{"highLevelLine"}.getInt(0),
      stdout: e{"stdout"}.getBool(true))

# ---------------------------------------------------------------------------
# 3. The line view
# ---------------------------------------------------------------------------

const TermTabStop* = 8

type
  TerminalTense* = enum
    ttPast = "past"
    ttActive = "active"
    ttFuture = "future"

func fragmentTense*(currentTicks, fragmentTicks: uint64): TerminalTense =
  ## Past / active / future against the debugger's position: the desktop's
  ## `.past` / `.active` / `.future` classes, which every front-end draws.
  if fragmentTicks < currentTicks: ttPast
  elif fragmentTicks == currentTicks: ttActive
  else: ttFuture

type
  TerminalLineBuilder* = object
    ## The line view built write by write.
    scanner: AnsiScanner
    attrs: TermAttrs
    col: int
    lines*: seq[TerminalLine]
    cur: seq[TerminalEventFragment]

proc addText(b: var TerminalLineBuilder; ev: TerminalOutputEvent;
             text: string) =
  if text.len == 0:
    return
  if b.cur.len > 0 and b.cur[^1].eventIndex == ev.eventIndex and
     b.cur[^1].style == b.attrs:
    b.cur[^1].text.add text
  else:
    b.cur.add TerminalEventFragment(text: text, style: b.attrs,
                                    eventIndex: ev.eventIndex,
                                    rrTicks: ev.rrTicks)
  b.col += text.runeLen

proc endLine(b: var TerminalLineBuilder; ev: TerminalOutputEvent) =
  if b.cur.len == 0:
    # An empty line still belongs to the write that ended it, so it can be
    # clicked (the desktop's line cache kept an empty fragment for it).
    b.cur.add TerminalEventFragment(text: "", style: b.attrs,
                                    eventIndex: ev.eventIndex,
                                    rrTicks: ev.rrTicks)
  b.lines.add TerminalLine(lineIndex: b.lines.len, fragments: b.cur)
  b.cur = @[]
  b.col = 0

proc addEvent*(b: var TerminalLineBuilder; ev: TerminalOutputEvent) =
  for t in b.scanner.scanAnsi(ev.content):
    case t.kind
    of atText:
      b.addText(ev, t.text)
    of atControl:
      case t.ch
      of '\n': b.endLine(ev)
      of '\t':
        b.addText(ev, spaces(TermTabStop - (b.col mod TermTabStop)))
      else: discard
    of atCsi:
      if t.ch == 'm' and t.private == '\0' and t.inter.len == 0:
        b.attrs.applySgr(t)
    of atEsc:
      if t.ch == 'c' and t.inter.len == 0:
        b.attrs = TermAttrs()

proc finishLines*(b: var TerminalLineBuilder): seq[TerminalLine] =
  result = b.lines
  if b.cur.len > 0:
    result.add TerminalLine(lineIndex: result.len, fragments: b.cur)

proc buildTerminalLines*(events: openArray[TerminalOutputEvent]):
    seq[TerminalLine] =
  ## The line view of `events`: lines, each a sequence of styled fragments.
  var b = TerminalLineBuilder()
  for ev in events:
    b.addEvent(ev)
  b.finishLines()

proc lineOfSegments*(index: int; prefix: string;
                     segments: openArray[TerminalOutputEvent]): TerminalLine =
  ## One line of a `ct/load-terminal-lines` answer, decoded by the same line
  ## builder a whole stream goes through: `prefix` (the SGR sequences in
  ## effect where the line starts) sets the colours, then each piece of a
  ## write is fed as that write. A line whose pieces put no text on it keeps
  ## one empty fragment of its last write, as `endLine` does.
  var b = TerminalLineBuilder()
  if prefix.len > 0:
    b.addEvent(TerminalOutputEvent(content: prefix, eventIndex: -1))
  for seg in segments:
    b.addEvent(seg)
  result = TerminalLine(lineIndex: index)
  for line in b.finishLines():
    result.fragments.add line.fragments
  if result.fragments.len == 0 and segments.len > 0:
    result.fragments.add TerminalEventFragment(
      text: "", style: b.attrs, eventIndex: segments[^1].eventIndex,
      rrTicks: segments[^1].rrTicks)

type
  TerminalLinesWindow* = object
    ## One `ct/load-terminal-lines` answer (Viewport-Driven-Loading Q3): a
    ## window of the output's lines and the totals.
    ok*: bool
    start*: int
    total*: int
      ## Lines in the whole output.
    writes*: int
      ## Writes in the whole output (the screen view's scrubber range).
    screenOffered*: bool
    currentLine*: int
      ## The line of the position the request named, -1 for none.
    lines*: seq[TerminalLine]
    namedWrites*: seq[TerminalOutputEvent]
      ## Each write the lines' pieces name, without its text: what a click
      ## on a fragment jumps to.

proc terminalLinesWindowFromJson*(body: JsonNode): TerminalLinesWindow =
  ## Decode a `ct/load-terminal-lines` answer body. `ok` is false when the
  ## body is not one.
  if body.isNil or body.kind != JObject or not body.hasKey("total"):
    return
  result.ok = true
  result.start = body{"start"}.getInt(0)
  result.total = body{"total"}.getInt(0)
  result.writes = body{"writes"}.getInt(0)
  result.screenOffered = body{"screenOffered"}.getBool(false)
  result.currentLine = body{"currentLine"}.getInt(-1)
  var seen = initHashSet[int]()
  for i, l in body{"lines"}.getElems:
    var segs: seq[TerminalOutputEvent]
    for s in l{"segments"}.getElems:
      let ev = TerminalOutputEvent(
        content: s{"content"}.getStr(""),
        rrTicks: uint64(max(0'i64, s{"directLocationRRTicks"}.getBiggestInt(0))),
        eventIndex: s{"write"}.getInt(0),
        logIndex: s{"eventIndex"}.getInt(0),
        path: s{"highLevelPath"}.getStr(""),
        line: s{"highLevelLine"}.getInt(0),
        stdout: s{"stdout"}.getBool(true))
      segs.add ev
      if ev.eventIndex notin seen:
        seen.incl ev.eventIndex
        var named = ev
        named.content = ""
        result.namedWrites.add named
    result.lines.add lineOfSegments(l{"index"}.getInt(result.start + i),
                                    l{"prefix"}.getStr(""), segs)

func lineText*(line: TerminalLine): string =
  for f in line.fragments:
    result.add f.text

func lineOfTick*(lines: openArray[TerminalLine]; ticks: uint64): int =
  ## The line holding the LAST fragment written at or before `ticks` — the
  ## line view's current-position mark — or -1 before the first write.
  result = -1
  for i, l in lines:
    for f in l.fragments:
      if f.rrTicks <= ticks:
        result = i

# ---------------------------------------------------------------------------
# 4. The screen
# ---------------------------------------------------------------------------

const
  DefaultScreenCols* = 80
  DefaultScreenRows* = 24
    ## A recording that carries no terminal size is reconstructed at 80x24
    ## (Terminal-Output-Pane.md §3 "Geometry").

type
  AttrTable* = ref object
    ## Every distinct attribute set the screen has used, so a cell holds a
    ## small index and a snapshot is cheap to keep. Append-only and SHARED by
    ## every snapshot of one model.
    items*: seq[TermAttrs]
    index: Table[TermAttrs, int32]

  TermCell* = object
    ch*: int32
      ## The character (a rune), 0 for an erased cell.
    attr*: int32
      ## Into the screen's `AttrTable`.
    wide*: int8
      ## 2 for the first cell of a double-width character, -1 for its second.

  SavedCursor = object
    row, col: int
    attrs: TermAttrs
    valid: bool

  OscSeen* = object
    line*, col*: int
      ## The cursor's absolute line (`scrolledOff + row`) and column.
    payload*: string

  # -------------------------------------------------------------------------
  # Terminal Output Pane Refinements (§§5-9): Attribution, Graphics, Resizes
  # -------------------------------------------------------------------------

  CellWriteKind* = enum
    ## What changed a terminal cell (Terminal-Output-Pane.md §5.2).
    cwkText       ## printable glyph / grapheme write (spec alias: `cwkGlyph`)
    cwkStyle      ## SGR / attribute-only update on an existing cell (`cwkStyleOnly`)
    cwkClear      ## ED / EL / ECH / DCH / RIS erase to blank cell (`cwkErase`)
    cwkScroll     ## line moved into `(col, row)` by scroll / SU / SD / IL / DL
    cwkAltScreen  ## alternate screen enter/leave (`?1049h` / `?1049l`)
    cwkResize     ## PTY geometry change (`TIOCSWINSZ`, §9)
    cwkGraphics   ## Kitty APC / Sixel DCS image placement covering `(col, row)` (§5.4)

  WriteAttributionMechanism* = enum
    ## How Level 2 originating call attribution was resolved (§6.2).
    wamFlushFallback      ## only Level 1 emission/flush is known (`alkEmissionOnly`)
    wamValueOrigin        ## Level 2 via Omniscience DB / Value Origin (Mechanism A)
    wamCompositorMarker   ## Level 2 via compositor / buffer provenance marker (Mechanism B)

  CellOriginLocation* = object
    file*: string
    line*: int
    procName*: string
    eventIndex*: int
    rrTicks*: uint64

  CellWriteAttribution* = object
    ## Two-level buffered-write attribution record (Terminal-Output-Pane.md §6.2).
    ## Level 1 (Emission / Flush) is always populated; Level 2 (Originating Call)
    ## is populated when Mechanism A or Mechanism B resolves behind the scenes.
    eventIndex*: int
    rrTicks*: uint64
    fd*: int                  ## 1 = stdout, 2 = stderr, or PTY fd
    stdout*: bool
    byteOffset*: int
    byteLen*: int
    flushLocation*: CellOriginLocation
    hasOrigin*: bool
    originLocation*: CellOriginLocation
    mechanism*: WriteAttributionMechanism

  CellWriteRef* = object
    ## Sparse per-cell write history record (zero overhead in `TermCell`, §5.2).
    col*, row*: int
    kind*: CellWriteKind
    beforeCh*: int32
    beforeAttr*: TermAttrs
    afterCh*: int32
    afterAttr*: TermAttrs
    attribution*: CellWriteAttribution
    graphicsLabel*: string
    resizeDetail*: string
    outOfBounds*: bool

  CellProvenanceRecord* = object
    ## Mechanism B out-of-band compositor provenance record (§6.2).
    eventIndex*: int
    col*, row*: int
    procName*: string
    file*: string
    line*: int
    originEventIndex*: int
    originRRTicks*: uint64

  OriginResolverProc* = proc(ev: TerminalOutputEvent; col, row: int;
                             byteOffset, byteLen: int):
      Option[CellOriginLocation] {.closure.}
    ## Mechanism A backward-provenance hook resolving a buffered write slice to
    ## its originating domain call site.

  TerminalResizeEvent* = object
    ## Recorded PTY geometry change (`TIOCGWINSZ` / `TIOCSWINSZ`, §9).
    eventIndex*: int
      ## Causal write slot: applied before write `eventIndex` (0..writes.len).
      ## When < 0 and `rrTicks > 0`, resolved chronologically by `rrTicks`.
    rrTicks*: uint64
    cols*: int
    rows*: int

  TerminalGraphicsProtocol* = enum
    tgpKitty = "kitty"
    tgpSixel = "sixel"

  TerminalGraphicsPlacement* = object
    ## Active Kitty APC or Sixel DCS image placement over the cell grid (§5.4).
    id*: uint32
    col*, row*: int
    cols*, rows*: int
    pixelWidth*, pixelHeight*: int
    payloadBytes*: int
    protocol*: TerminalGraphicsProtocol
    summary*: string
    imageDataUri*: string
      ## Optional `data:image/png;base64,...` payload assembled from Kitty
      ## `f=100` chunks so the GUI composites the real pixel raster directly
      ## onto `terminal-graphics-layer`.
    eventIndex*: int
    attribution*: CellWriteAttribution

  CellWriteSink = ref object
    ev: TerminalOutputEvent
    writeIdx: int
    curOffset, curLen: int
    resolver: OriginResolverProc
    compositor: Table[(int, int, int), CellProvenanceRecord]
    oscMarkers: Table[(int, int), CellOriginLocation]
    writes: Table[(int, int), seq[CellWriteRef]]

  TermScreen* = object
    ## A terminal's state: both buffers, the cursor, the pen, the scroll
    ## region and the scanner — a value, so a snapshot is a copy.
    cols*, rows*: int
    primary, alternate: seq[TermCell]
    altActive*: bool
    row*, col*: int
    wrapPending: bool
    pen*: TermAttrs
    saved: SavedCursor
    top, bottom: int
    autowrap: bool
    cursorVisible*: bool
    scanner: AnsiScanner
    table*: AttrTable
    # What the last `feed` saw.
    sawClear*, sawAltEnter*, sawAltLeave*, sawScreenControl*: bool
    # Active terminal graphics placements (§5.4, Kitty APC / Sixel DCS).
    # Empty for non-graphical recordings (zero per-cell overhead).
    graphics*: seq[TerminalGraphicsPlacement]
    kittyImages*: Table[uint32, string]
      ## Stored Kitty `f=100` PNG `data:image/png;base64,...` payloads by id,
      ## so `a=p` re-placements reuse uploaded images without re-transmitting.
    kittyPending*: bool
    kittyPendingId*: uint32
    kittyPendingAction*: char
    kittyPendingFormat*: int
    kittyPendingCol*, kittyPendingRow*, kittyPendingCols*, kittyPendingRows*: int
    kittyPendingPxW*, kittyPendingPxH*, kittyPendingBytes*: int
    kittyPendingSummary*: string
    kittyPendingBuf*: string
    kittyReplies*: seq[string]
      ## Terminal replies generated during `feed` (Kitty `a=q` OK + DA1 fence)
      ## for live PTY hosts to write back to the child.
    # A LIVE terminal's extras (the Shell pane, CodeTracer-Shell.md §7.2). A
    # recorded program's screen keeps none of them (`scrollbackLimit` 0,
    # `onlcr` on), so the Terminal Output pane's reconstruction is unchanged.
    onlcr*: bool
      ## A line feed also returns the carriage: the terminal device's ONLCR,
      ## which a RECORDED write never went through (`control`). A live pty
      ## has already applied it, so a bare LF the shell's line editor or a
      ## full-screen program writes is a line feed only.
    scrollbackLimit*: int
      ## How many lines that scrolled off the top of the main screen are
      ## kept in `scrollback`; 0 keeps none.
    scrollback*: seq[seq[TermCell]]
      ## The lines that left, oldest first — each `cols` wide when it left.
      ## Read through `keptLines` / `keptLine`: it may hold more than the
      ## limit between trims.
    appCursor*: bool
      ## DECCKM (`CSI ? 1 h`): the cursor keys send `ESC O A`, not `ESC [ A`
      ## — what a live terminal's KEYS must follow (`shell_vm.keyBytes`).
    oscSeen*: seq[OscSeen]
      ## The OSC strings the last `feed` read, where the cursor was — what a
      ## live terminal's owner reads marks from (the Shell pane's action
      ## marks, CodeTracer-Shell.md §7.4).
    scrolledOff*: int
      ## Every line that ever left the top of the main screen, kept or not:
      ## row `r` of the main screen is ABSOLUTE line `scrolledOff + r`, and
      ## `keptLine(i)` is line `scrolledOff - keptLines + i`.

const
  cwkGlyph* = cwkText
  cwkStyleOnly* = cwkStyle
  cwkErase* = cwkClear
  alkEmissionOnly* = wamFlushFallback
  alkOriginValueTrace* = wamValueOrigin
  alkOriginBufferMarker* = wamCompositorMarker

proc newAttrTable*(): AttrTable =
  result = AttrTable(items: @[TermAttrs()])
  result.index[TermAttrs()] = 0'i32

proc idOf(t: AttrTable; a: TermAttrs): int32 =
  if a in t.index:
    return t.index[a]
  result = int32(t.items.len)
  t.items.add a
  t.index[a] = result

proc newTermScreen*(cols = DefaultScreenCols; rows = DefaultScreenRows;
                    table: AttrTable = nil): TermScreen =
  result = TermScreen(cols: max(1, cols), rows: max(1, rows),
                      autowrap: true, cursorVisible: true, onlcr: true,
                      table: (if table.isNil: newAttrTable() else: table))
  result.primary = newSeq[TermCell](result.cols * result.rows)
  result.alternate = newSeq[TermCell](result.cols * result.rows)
  result.top = 0
  result.bottom = result.rows - 1

template buf(s: TermScreen): untyped =
  (if s.altActive: s.alternate else: s.primary)

proc cellAt*(s: TermScreen; row, col: int): TermCell =
  if row < 0 or row >= s.rows or col < 0 or col >= s.cols:
    return TermCell()
  if s.altActive: s.alternate[row * s.cols + col]
  else: s.primary[row * s.cols + col]

proc attrsOf*(s: TermScreen; c: TermCell): TermAttrs =
  if c.attr >= 0 and c.attr < s.table.items.len.int32:
    s.table.items[c.attr]
  else: TermAttrs()

proc buildAttribution(sink: CellWriteSink; col, row, byteOffset,
                      byteLen: int): CellWriteAttribution =
  ## Assemble Level 1 (emission/flush) + Level 2 (Mechanism A / Mechanism B)
  ## attribution for a cell mutation at `(col, row)`.
  let ev = sink.ev
  let flushProc =
    if ev.path.len > 0: "write" else: "write"
  result = CellWriteAttribution(
    eventIndex: ev.eventIndex,
    rrTicks: ev.rrTicks,
    fd: (if ev.stdout: 1 else: 2),
    stdout: ev.stdout,
    byteOffset: byteOffset,
    byteLen: byteLen,
    flushLocation: CellOriginLocation(
      file: ev.path,
      line: ev.line,
      procName: flushProc,
      eventIndex: ev.eventIndex,
      rrTicks: ev.rrTicks,
    ),
    hasOrigin: false,
    mechanism: wamFlushFallback,
  )
  # Mechanism B (in-band OSC 7770 compositor provenance marker)
  let oscKey = (col, row)
  if oscKey in sink.oscMarkers:
    result.hasOrigin = true
    result.originLocation = sink.oscMarkers[oscKey]
    result.mechanism = wamCompositorMarker
    return
  # Mechanism B (out-of-band CellProvenanceRecord table)
  let compKey = (ev.eventIndex, col, row)
  if compKey in sink.compositor:
    let rec = sink.compositor[compKey]
    result.hasOrigin = true
    result.originLocation = CellOriginLocation(
      file: rec.file,
      line: rec.line,
      procName: rec.procName,
      eventIndex: (if rec.originEventIndex >= 0: rec.originEventIndex else: ev.eventIndex),
      rrTicks: (if rec.originRRTicks > 0'u64: rec.originRRTicks else: ev.rrTicks),
    )
    result.mechanism = wamCompositorMarker
    return
  # Mechanism A (Omniscience DB / Value Origin backward provenance callback)
  if not sink.resolver.isNil:
    let resolved = sink.resolver(ev, col, row, byteOffset, byteLen)
    if resolved.isSome:
      result.hasOrigin = true
      result.originLocation = resolved.get
      result.mechanism = wamValueOrigin

proc recordCellWrite(s: TermScreen; sink: CellWriteSink; row, col: int;
                     kind: CellWriteKind; before, after: TermCell;
                     byteOffset, byteLen: int; graphicsLabel = "") =
  if sink.isNil:
    return
  let attr = buildAttribution(sink, col, row, byteOffset, byteLen)
  let entry = CellWriteRef(
    col: col,
    row: row,
    kind: kind,
    beforeCh: before.ch,
    beforeAttr: s.attrsOf(before),
    afterCh: after.ch,
    afterAttr: s.attrsOf(after),
    attribution: attr,
    graphicsLabel: graphicsLabel,
  )
  let key = (col, row)
  if key notin sink.writes:
    sink.writes[key] = @[entry]
  else:
    sink.writes[key].add entry

proc tryParseOscProvenance(payload: string): Option[tuple[col, row: int; loc: CellOriginLocation]] =
  ## Parse Mechanism B lightweight OSC provenance record:
  ## `7770;ct-cell-origin;row;col;proc;file;line[;originEventIndex;originRRTicks]`
  if not payload.startsWith("7770;ct-cell-origin;"):
    return none(tuple[col, row: int; loc: CellOriginLocation])
  let parts = payload.split(';')
  if parts.len < 7:
    return none(tuple[col, row: int; loc: CellOriginLocation])
  try:
    let row = parseInt(parts[2])
    let col = parseInt(parts[3])
    let procName = parts[4]
    let file = parts[5]
    let line = parseInt(parts[6])
    let evIdx = if parts.len >= 8 and parts[7].len > 0: parseInt(parts[7]) else: -1
    let ticks = if parts.len >= 9 and parts[8].len > 0: uint64(max(0, parseBiggestInt(parts[8]))) else: 0'u64
    return some((col: col, row: row, loc: CellOriginLocation(
      file: file, line: line, procName: procName,
      eventIndex: evIdx, rrTicks: ticks)))
  except ValueError:
    return none(tuple[col, row: int; loc: CellOriginLocation])

func formatByteSize*(bytes: int): string =
  if bytes < 1024:
    $bytes & " B"
  else:
    let tenths = (bytes * 10 + 512) div 1024
    $(tenths div 10) & "." & $(tenths mod 10) & " KB"

proc parseKittyControl*(payload: string; totalBytes: int):
    tuple[ok, isDelete, isContinuation: bool; id: uint32; action: char;
          format, pxW, pxH, cols, rows, more: int;
          dataPayload, summary: string] =
  ## Parse Kitty Graphics Protocol APC payload (`G<k=v,...>;<base64>`).
  if payload.len == 0 or payload[0] != 'G':
    return
  result.ok = true
  let semi = payload.find(';')
  let header = if semi >= 0: payload[1 ..< semi] else: payload[1 .. ^1]
  let dataPart = if semi >= 0 and semi + 1 < payload.len: payload[semi + 1 .. ^1] else: ""
  var mVal = 0
  var act = 'T'
  var fmt = 32
  var hasAction = false
  var idVal = 0'u32
  var pxW = 0
  var pxH = 0
  var cVal = 0
  var rVal = 0
  var dVal = ""
  for kv in header.split(','):
    let eq = kv.find('=')
    if eq <= 0 or eq + 1 >= kv.len: continue
    let k = kv[0 ..< eq]
    let v = kv[eq + 1 .. ^1]
    try:
      case k
      of "a":
        act = v[0]; hasAction = true
      of "f": fmt = parseInt(v)
      of "i": idVal = uint32(max(0, parseInt(v)))
      of "s": pxW = max(0, parseInt(v))
      of "v": pxH = max(0, parseInt(v))
      of "c": cVal = max(0, parseInt(v))
      of "r": rVal = max(0, parseInt(v))
      of "m": mVal = parseInt(v)
      of "d": dVal = v
      else: discard
    except ValueError:
      discard
  result.id = idVal
  result.action = act
  result.format = fmt
  result.pxW = pxW
  result.pxH = pxH
  result.cols = cVal
  result.rows = rVal
  result.more = mVal
  result.dataPayload = dataPart
  result.isDelete = hasAction and act == 'd'
  result.isContinuation = (not hasAction) and idVal == 0'u32 and pxW == 0 and pxH == 0 and cVal == 0 and rVal == 0 and mVal >= 0
  var label =
    if result.isContinuation:
      "KITTY chunk m=" & $mVal
    else:
      "KITTY a=" & $act & ",f=" & $fmt
  if idVal > 0'u32: label.add ",i=" & $idVal
  if pxW > 0 and pxH > 0:
    label.add " " & $pxW & "x" & $pxH
  elif cVal > 0 and rVal > 0:
    label.add " " & $cVal & "x" & $rVal & " cells"
  let dataBytes =
    if semi >= 0: max(0, totalBytes - (semi + 1))
    else: 0
  if dataBytes > 0:
    label.add " (" & formatByteSize(dataBytes) & ")"
  elif result.isDelete:
    label.add " d=" & (if dVal.len > 0: dVal else: "a")
  result.summary = label

proc parseSixelControl*(payload: string; totalBytes: int):
    tuple[ok: bool; pxW, pxH, cols, rows: int; summary: string] =
  ## Parse Sixel DCS payload (`<params>q<sixel-data>`).
  let qIdx = payload.find('q')
  if qIdx < 0:
    return
  # Ensure prefix before 'q' is digits and ';' (Sixel DCS parameter syntax).
  for i in 0 ..< qIdx:
    if payload[i] notin {'0'..'9', ';'}:
      return
  result.ok = true
  let params = payload[0 ..< qIdx]
  let body = payload[qIdx + 1 .. ^1]
  # Check optional raster attributes `"Pan;Pad;Ph;Pv`
  var pxW = 0
  var pxH = 0
  let quoteIdx = body.find('"')
  if quoteIdx >= 0:
    var j = quoteIdx + 1
    var nums: seq[int] = @[]
    var cur = 0
    var hasNum = false
    while j < body.len and body[j] in {'0'..'9', ';'}:
      if body[j] == ';':
        nums.add(if hasNum: cur else: 0)
        cur = 0; hasNum = false
      else:
        cur = cur * 10 + (ord(body[j]) - ord('0'))
        hasNum = true
      inc j
    if hasNum: nums.add cur
    if nums.len >= 4:
      pxW = nums[2]
      pxH = nums[3]
  var bands = 1
  for c in body:
    if c == '-': inc bands
  if pxH <= 0:
    pxH = bands * 6
  if pxW <= 0:
    pxW = max(8, min(640, body.len * 2))
  result.pxW = pxW
  result.pxH = pxH
  result.cols = max(1, (pxW + 7) div 8)
  result.rows = max(1, (pxH + 15) div 16)
  var label = "SIXEL P" & params & "q"
  if pxW > 0 and pxH > 0:
    label.add " " & $pxW & "x" & $pxH
  if totalBytes > 0:
    label.add " (" & formatByteSize(totalBytes) & ")"
  result.summary = label

proc setCell(s: var TermScreen; row, col: int; c: TermCell) =
  if row < 0 or row >= s.rows or col < 0 or col >= s.cols:
    return
  if s.altActive: s.alternate[row * s.cols + col] = c
  else: s.primary[row * s.cols + col] = c

proc blankCell(s: var TermScreen): TermCell =
  ## An erased cell carries the pen's colours and nothing else (libvterm's
  ## `erase_internal`).
  TermCell(ch: 0, attr: s.table.idOf(TermAttrs(fg: s.pen.fg, bg: s.pen.bg)))

proc eraseRect(s: var TermScreen; r0, c0, r1, c1: int;
               sink: CellWriteSink = nil) =
  ## Erase rows `r0..r1`, columns `c0 ..< c1` on each.
  let blank = s.blankCell()
  for r in max(0, r0) .. min(s.rows - 1, r1):
    for c in max(0, c0) ..< min(s.cols, c1):
      if not sink.isNil:
        let before = s.cellAt(r, c)
        if before.ch != blank.ch or before.attr != blank.attr:
          s.recordCellWrite(sink, r, c, cwkClear, before, blank,
                            sink.curOffset, sink.curLen)
      s.setCell(r, c, blank)

proc scrollUp(s: var TermScreen; top, bottom, n: int;
              sink: CellWriteSink = nil) =
  ## Scroll rows `top..bottom` up by `n`, erasing what comes in at the
  ## bottom.
  if n <= 0 or top > bottom: return
  let n = min(n, bottom - top + 1)
  for r in top .. bottom - n:
    for c in 0 ..< s.cols:
      let after = s.cellAt(r + n, c)
      if not sink.isNil:
        let before = s.cellAt(r, c)
        if before.ch != after.ch or before.attr != after.attr:
          s.recordCellWrite(sink, r, c, cwkScroll, before, after,
                            sink.curOffset, sink.curLen)
      s.setCell(r, c, after)
  s.eraseRect(bottom - n + 1, 0, bottom, s.cols, sink)

proc scrollDown(s: var TermScreen; top, bottom, n: int;
                sink: CellWriteSink = nil) =
  if n <= 0 or top > bottom: return
  let n = min(n, bottom - top + 1)
  for r in countdown(bottom, top + n):
    for c in 0 ..< s.cols:
      let after = s.cellAt(r - n, c)
      if not sink.isNil:
        let before = s.cellAt(r, c)
        if before.ch != after.ch or before.attr != after.attr:
          s.recordCellWrite(sink, r, c, cwkScroll, before, after,
                            sink.curOffset, sink.curLen)
      s.setCell(r, c, after)
  s.eraseRect(top, 0, top + n - 1, s.cols, sink)

proc keepScrolledOff(s: var TermScreen; n: int) =
  ## The main screen's top `n` rows are about to scroll off the top of the
  ## whole screen: count them, and keep them when the screen keeps scrollback.
  if s.altActive or s.top != 0 or n <= 0:
    return
  let n = min(n, s.bottom + 1)
  s.scrolledOff += n
  if s.scrollbackLimit <= 0:
    return
  for r in 0 ..< n:
    s.scrollback.add s.primary[r * s.cols ..< (r + 1) * s.cols]
  # Trimmed in batches, so a long stream costs O(1) per line: the seq may
  # hold up to twice the limit, and `keptLines` / `keptLine` read only the
  # newest `scrollbackLimit` of it.
  if s.scrollback.len >= 2 * s.scrollbackLimit:
    s.scrollback = s.scrollback[s.scrollback.len - s.scrollbackLimit .. ^1]

func keptLines*(s: TermScreen): int =
  ## How many lines above the screen are kept (at most `scrollbackLimit`).
  min(s.scrollback.len, max(0, s.scrollbackLimit))

func keptLine*(s: TermScreen; i: int): seq[TermCell] =
  ## Kept line `i`, oldest first (`0 ..< keptLines`): absolute line
  ## `scrolledOff - keptLines + i`.
  let k = s.keptLines
  if i < 0 or i >= k: return @[]
  s.scrollback[s.scrollback.len - k + i]

proc lineFeed(s: var TermScreen; sink: CellWriteSink = nil) =
  s.wrapPending = false
  if s.row == s.bottom:
    s.keepScrolledOff(1)
    s.scrollUp(s.top, s.bottom, 1, sink)
  elif s.row < s.rows - 1:
    inc s.row

proc reverseIndex(s: var TermScreen; sink: CellWriteSink = nil) =
  s.wrapPending = false
  if s.row == s.top:
    s.scrollDown(s.top, s.bottom, 1, sink)
  elif s.row > 0:
    dec s.row

func runeCells*(r: Rune): int =
  ## How many cells a character takes: 0 for a combining mark, 2 for an East
  ## Asian wide or fullwidth character or an emoji, else 1.
  let c = int(r)
  if c == 0: return 0
  if (c >= 0x0300 and c <= 0x036f) or (c >= 0x200b and c <= 0x200f) or
     (c >= 0xfe00 and c <= 0xfe0f):
    return 0
  if (c >= 0x1100 and c <= 0x115f) or (c >= 0x2e80 and c <= 0xa4cf and
     c != 0x303f) or (c >= 0xac00 and c <= 0xd7a3) or
     (c >= 0xf900 and c <= 0xfaff) or (c >= 0xfe30 and c <= 0xfe4f) or
     (c >= 0xff00 and c <= 0xff60) or (c >= 0xffe0 and c <= 0xffe6) or
     (c >= 0x1f300 and c <= 0x1f64f) or (c >= 0x1f900 and c <= 0x1f9ff) or
     (c >= 0x20000 and c <= 0x3fffd):
    return 2
  1

proc putRune(s: var TermScreen; r: Rune; sink: CellWriteSink = nil;
             byteOffset = 0; byteLen = 1) =
  let w = runeCells(r)
  if w == 0:
    return
  if s.wrapPending:
    if s.autowrap:
      s.col = 0
      s.lineFeed(sink)
    s.wrapPending = false
  if w == 2 and s.col == s.cols - 1:
    if s.autowrap:
      let blank = s.blankCell()
      if not sink.isNil:
        let before = s.cellAt(s.row, s.col)
        if before.ch != blank.ch or before.attr != blank.attr:
          s.recordCellWrite(sink, s.row, s.col, cwkClear, before, blank,
                            byteOffset, byteLen)
      s.setCell(s.row, s.col, blank)
      s.col = 0
      s.lineFeed(sink)
    else:
      return
  let a = s.table.idOf(s.pen)
  let after = TermCell(ch: int32(r), attr: a,
                       wide: (if w == 2: 2'i8 else: 0'i8))
  if not sink.isNil:
    let before = s.cellAt(s.row, s.col)
    let kind =
      if before.ch == after.ch and before.ch != 0 and before.attr != after.attr:
        cwkStyle
      else:
        cwkText
    s.recordCellWrite(sink, s.row, s.col, kind, before, after,
                      byteOffset, byteLen)
  s.setCell(s.row, s.col, after)
  if w == 2:
    let after2 = TermCell(ch: 0, attr: a, wide: -1)
    if not sink.isNil:
      let before2 = s.cellAt(s.row, s.col + 1)
      s.recordCellWrite(sink, s.row, s.col + 1, cwkText, before2, after2,
                        byteOffset, byteLen)
    s.setCell(s.row, s.col + 1, after2)
  if s.col + w >= s.cols:
    s.col = s.cols - 1
    s.wrapPending = true
  else:
    s.col += w

proc clampCursor(s: var TermScreen) =
  s.row = max(0, min(s.rows - 1, s.row))
  s.col = max(0, min(s.cols - 1, s.col))
  s.wrapPending = false

proc saveCursor(s: var TermScreen) =
  s.saved = SavedCursor(row: s.row, col: s.col, attrs: s.pen, valid: true)

proc restoreCursor(s: var TermScreen) =
  if s.saved.valid:
    s.row = s.saved.row
    s.col = s.saved.col
    s.pen = s.saved.attrs
  else:
    s.row = 0
    s.col = 0
    s.pen = TermAttrs()
  s.clampCursor()

proc setAlt(s: var TermScreen; on: bool; sink: CellWriteSink = nil) =
  if on == s.altActive:
    if on:
      # libvterm erases the alternate screen on every enable.
      s.eraseRect(0, 0, s.rows - 1, s.cols, sink)
    return
  if not sink.isNil:
    let blank = s.blankCell()
    for r in 0 ..< s.rows:
      for c in 0 ..< s.cols:
        let before = s.cellAt(r, c)
        let after = if on: blank else: s.primary[r * s.cols + c]
        if before.ch != after.ch or before.attr != after.attr:
          s.recordCellWrite(sink, r, c, cwkAltScreen, before, after,
                            sink.curOffset, sink.curLen)
  s.altActive = on
  if on:
    s.eraseRect(0, 0, s.rows - 1, s.cols)
    s.sawAltEnter = true
    s.sawClear = true
  else:
    s.sawAltLeave = true

proc fullReset(s: var TermScreen; sink: CellWriteSink = nil) =
  if not sink.isNil:
    let blank = TermCell()
    for r in 0 ..< s.rows:
      for c in 0 ..< s.cols:
        let before = s.cellAt(r, c)
        if before.ch != 0 or before.attr != 0:
          s.recordCellWrite(sink, r, c, cwkClear, before, blank,
                            sink.curOffset, sink.curLen)
  let table = s.table
  let scanner = s.scanner
  let live = (s.onlcr, s.scrollbackLimit, s.scrollback, s.scrolledOff,
              s.oscSeen)
  s = newTermScreen(s.cols, s.rows, table)
  s.scanner = scanner
  (s.onlcr, s.scrollbackLimit, s.scrollback, s.scrolledOff, s.oscSeen) = live
  s.sawClear = true

proc insertChars(s: var TermScreen; n: int; sink: CellWriteSink = nil) =
  let n = min(n, s.cols - s.col)
  for c in countdown(s.cols - 1, s.col + n):
    let after = s.cellAt(s.row, c - n)
    if not sink.isNil:
      let before = s.cellAt(s.row, c)
      if before.ch != after.ch or before.attr != after.attr:
        s.recordCellWrite(sink, s.row, c, cwkScroll, before, after,
                          sink.curOffset, sink.curLen)
    s.setCell(s.row, c, after)
  s.eraseRect(s.row, s.col, s.row, s.col + n, sink)

proc deleteChars(s: var TermScreen; n: int; sink: CellWriteSink = nil) =
  let n = min(n, s.cols - s.col)
  for c in s.col ..< s.cols - n:
    let after = s.cellAt(s.row, c + n)
    if not sink.isNil:
      let before = s.cellAt(s.row, c)
      if before.ch != after.ch or before.attr != after.attr:
        s.recordCellWrite(sink, s.row, c, cwkScroll, before, after,
                          sink.curOffset, sink.curLen)
    s.setCell(s.row, c, after)
  s.eraseRect(s.row, s.cols - n, s.row, s.cols, sink)

proc setMode(s: var TermScreen; t: AnsiToken; on: bool;
             sink: CellWriteSink = nil) =
  if t.private != '?':
    return
  for g in t.params:
    if g.len == 0: continue
    case g[0]
    of 1: s.appCursor = on
    of 7: s.autowrap = on
    of 25: s.cursorVisible = on
    of 47, 1047:
      s.sawScreenControl = true
      s.setAlt(on, sink)
    of 1048:
      if on: s.saveCursor() else: s.restoreCursor()
    of 1049:
      s.sawScreenControl = true
      if on:
        s.saveCursor()
        s.setAlt(true, sink)
      else:
        s.setAlt(false, sink)
        s.restoreCursor()
    else: discard

proc csi(s: var TermScreen; t: AnsiToken; sink: CellWriteSink = nil) =
  if t.inter.len > 0:
    return
  let n1 = max(1, t.csiParam(0, 1))
  case t.ch
  of 'm':
    if t.private == '\0': s.pen.applySgr(t)
  of 'h': s.setMode(t, true, sink)
  of 'l': s.setMode(t, false, sink)
  of 'A':
    s.row = (if s.row >= s.top: max(s.top, s.row - n1) else: s.row - n1)
    s.clampCursor()
  of 'B', 'e':
    s.row = (if s.row <= s.bottom: min(s.bottom, s.row + n1) else: s.row + n1)
    s.clampCursor()
  of 'C', 'a':
    s.col += n1
    s.clampCursor()
  of 'D':
    s.col -= n1
    s.clampCursor()
  of 'E':
    s.row = min(s.bottom, s.row + n1); s.col = 0; s.clampCursor()
  of 'F':
    s.row = max(s.top, s.row - n1); s.col = 0; s.clampCursor()
  of 'G', '`':
    s.col = n1 - 1
    s.clampCursor()
    s.sawScreenControl = true
  of 'd':
    s.row = n1 - 1
    s.clampCursor()
    s.sawScreenControl = true
  of 'H', 'f':
    if t.private == '\0':
      s.row = max(1, t.csiParam(0, 1)) - 1
      s.col = max(1, t.csiParam(1, 1)) - 1
      s.clampCursor()
      s.sawScreenControl = true
  of 'J':
    if t.private != '\0' and t.private != '?': return
    s.sawScreenControl = true
    case t.csiParam(0, 0)
    of 0:
      s.eraseRect(s.row, s.col, s.row, s.cols, sink)
      s.eraseRect(s.row + 1, 0, s.rows - 1, s.cols, sink)
    of 1:
      s.eraseRect(0, 0, s.row - 1, s.cols, sink)
      s.eraseRect(s.row, 0, s.row, s.col + 1, sink)
    of 2:
      s.eraseRect(0, 0, s.rows - 1, s.cols, sink)
      s.graphics.setLen(0)
      s.sawClear = true
    of 3:
      # xterm's "erase saved lines": the scrollback goes (`clear` writes it
      # after `ED 2`); the screen stays.
      s.scrollback.setLen(0)
    else: discard
    s.wrapPending = false
  of 'K':
    if t.private != '\0' and t.private != '?': return
    case t.csiParam(0, 0)
    of 0: s.eraseRect(s.row, s.col, s.row, s.cols, sink)
    of 1: s.eraseRect(s.row, 0, s.row, s.col + 1, sink)
    of 2: s.eraseRect(s.row, 0, s.row, s.cols, sink)
    else: discard
    s.wrapPending = false
  of 'X':
    s.eraseRect(s.row, s.col, s.row, s.col + n1, sink)
    s.wrapPending = false
  of 'c':
    # Primary Device Attributes (DA1) query (`CSI c` or `CSI 0 c`): reply with
    # VT220 + Sixel/graphics fence so live Kitty/graphics probes complete cleanly.
    if t.private == '\0' and (t.params.len == 0 or t.csiParam(0, 0) == 0):
      s.kittyReplies.add "\x1b[?62;4c"
  of '@':
    s.insertChars(n1, sink)
    s.wrapPending = false
  of 'P':
    s.deleteChars(n1, sink)
    s.wrapPending = false
  of 'L':
    if s.row >= s.top and s.row <= s.bottom:
      s.scrollDown(s.row, s.bottom, n1, sink)
      s.col = 0
    s.wrapPending = false
  of 'M':
    if s.row >= s.top and s.row <= s.bottom:
      s.scrollUp(s.row, s.bottom, n1, sink)
      s.col = 0
    s.wrapPending = false
  of 'S':
    if t.private == '\0':
      s.keepScrolledOff(n1)
      s.scrollUp(s.top, s.bottom, n1, sink)
  of 'T':
    if t.private == '\0' and t.params.len <= 1:
      s.scrollDown(s.top, s.bottom, n1, sink)
  of 'r':
    if t.private == '\0':
      let top = max(1, t.csiParam(0, 1)) - 1
      let bottom = (if t.csiParam(1, 0) <= 0: s.rows else: t.csiParam(1, 0)) - 1
      if top < bottom and bottom < s.rows:
        s.top = top
        s.bottom = bottom
      else:
        s.top = 0
        s.bottom = s.rows - 1
      s.row = 0
      s.col = 0
      s.wrapPending = false
  of 's':
    if t.private == '\0' and t.params.len == 0: s.saveCursor()
  of 'u':
    if t.private == '\0': s.restoreCursor()
  else:
    discard

proc control(s: var TermScreen; c: char; sink: CellWriteSink = nil) =
  case c
  of '\n':
    # The terminal device's output processing (ONLCR, on in every terminal a
    # program writes to): a line feed the program wrote reaches the terminal
    # as CR LF. A program's `print` therefore starts its next line at the
    # left edge, as the user saw it. A live pty has applied it already
    # (`onlcr` off).
    if s.onlcr:
      s.col = 0
    s.lineFeed(sink)
  of '\v', '\f': s.lineFeed(sink)
  of '\r':
    s.col = 0
    s.wrapPending = false
  of '\b':
    if s.col > 0: dec s.col
    s.wrapPending = false
  of '\t':
    s.col = min(s.cols - 1, (s.col div TermTabStop + 1) * TermTabStop)
    s.wrapPending = false
  else: discard

proc applyGraphicsPlacement(s: var TermScreen; p: TerminalGraphicsPlacement;
                            sink: CellWriteSink) =
  ## Add/update an image placement on `s.graphics` and attribute covered cells
  ## (`cwkGraphics`, Terminal-Output-Pane.md §5.4).
  if p.id > 0'u32:
    var updated = false
    for i in 0 ..< s.graphics.len:
      if s.graphics[i].id == p.id and s.graphics[i].protocol == p.protocol:
        s.graphics[i] = p
        updated = true
        break
    if not updated:
      s.graphics.add p
  else:
    s.graphics.add p
  if not sink.isNil:
    let rEnd = min(s.rows, p.row + max(1, p.rows))
    let cEnd = min(s.cols, p.col + max(1, p.cols))
    for r in max(0, p.row) ..< rEnd:
      for c in max(0, p.col) ..< cEnd:
        let cur = s.cellAt(r, c)
        s.recordCellWrite(sink, r, c, cwkGraphics, cur, cur,
                          sink.curOffset, sink.curLen,
                          graphicsLabel = p.summary)

proc feedImpl(s: var TermScreen; data: string; sink: CellWriteSink = nil) =
  ## Run `data` through the state machine, optionally recording sparse per-cell
  ## write history into `sink` (nil on the unattributed hot path).
  s.sawClear = false
  s.sawAltEnter = false
  s.sawAltLeave = false
  s.sawScreenControl = false
  s.oscSeen.setLen(0)
  s.kittyReplies.setLen(0)
  for t in s.scanner.scanAnsi(data):
    if not sink.isNil:
      sink.curOffset = t.byteOffset
      sink.curLen = t.byteLen
    case t.kind
    of atText:
      if sink.isNil:
        for r in t.text.runes:
          s.putRune(r)
      else:
        var pos = 0
        while pos < t.text.len:
          let startPos = pos
          var r: Rune
          fastRuneAt(t.text, pos, r, doInc = true)
          s.putRune(r, sink, byteOffset = t.byteOffset + startPos,
                    byteLen = pos - startPos)
    of atControl:
      s.control(t.ch, sink)
    of atCsi:
      s.csi(t, sink)
    of atEsc:
      if t.inter.len > 0: continue
      case t.ch
      of '7': s.saveCursor()
      of '8': s.restoreCursor()
      of 'D': s.lineFeed(sink)
      of 'E':
        s.col = 0
        s.lineFeed(sink)
      of 'M': s.reverseIndex(sink)
      of 'c':
        s.fullReset(sink)
        s.sawScreenControl = true
      of ']':
        s.oscSeen.add OscSeen(line: s.scrolledOff + s.row, col: s.col,
                              payload: t.text)
        if not sink.isNil:
          let prov = tryParseOscProvenance(t.text)
          if prov.isSome:
            var loc = prov.get.loc
            if loc.eventIndex < 0: loc.eventIndex = sink.ev.eventIndex
            if loc.rrTicks == 0'u64: loc.rrTicks = sink.ev.rrTicks
            sink.oscMarkers[(prov.get.col, prov.get.row)] = loc
      of '_':
        let k = parseKittyControl(t.text, t.payloadBytes)
        if k.ok:
          s.sawScreenControl = true
          if k.action == 'q' and not k.isContinuation:
            # Kitty Graphics Protocol capability query (`a=q`): confirm support!
            s.kittyReplies.add("\x1b_Gi=" & $k.id & ";OK\x1b\\")
          elif k.isDelete:
            s.kittyPending = false
            s.kittyPendingBuf.setLen(0)
            if k.id > 0'u32:
              var kept: seq[TerminalGraphicsPlacement] = @[]
              for g in s.graphics:
                if g.id != k.id or g.protocol != tgpKitty:
                  kept.add g
              s.graphics = kept
            else:
              s.graphics.setLen(0)
          elif k.isContinuation:
            if s.kittyPending:
              when defined(js):
                s.kittyPendingBuf = s.kittyPendingBuf & k.dataPayload
              else:
                s.kittyPendingBuf.add k.dataPayload
              s.kittyPendingBytes += t.payloadBytes
              if k.more == 0:
                let dataUri =
                  if s.kittyPendingFormat == 100 and s.kittyPendingBuf.len > 0:
                    "data:image/png;base64," & s.kittyPendingBuf
                  elif s.kittyPendingFormat == 32 and s.kittyPendingPxW > 0 and
                       s.kittyPendingPxH > 0 and s.kittyPendingBuf.len > 0:
                    "kitty-rgba:" & $s.kittyPendingPxW & "x" &
                      $s.kittyPendingPxH & ";" & s.kittyPendingBuf
                  else:
                    ""
                if s.kittyPendingId > 0'u32 and dataUri.len > 0:
                  s.kittyImages[s.kittyPendingId] = dataUri
                if s.kittyPendingAction == 'T':
                  let attr =
                    if not sink.isNil:
                      buildAttribution(sink, s.kittyPendingCol, s.kittyPendingRow,
                                       t.byteOffset, t.byteLen)
                    else:
                      CellWriteAttribution()
                  let placement = TerminalGraphicsPlacement(
                    id: s.kittyPendingId,
                    col: s.kittyPendingCol,
                    row: s.kittyPendingRow,
                    cols: min(s.kittyPendingCols, max(1, s.cols - s.kittyPendingCol)),
                    rows: min(s.kittyPendingRows, max(1, s.rows - s.kittyPendingRow)),
                    pixelWidth: s.kittyPendingPxW,
                    pixelHeight: s.kittyPendingPxH,
                    payloadBytes: s.kittyPendingBytes,
                    protocol: tgpKitty,
                    summary: s.kittyPendingSummary,
                    imageDataUri: dataUri,
                    eventIndex: (if not sink.isNil: sink.ev.eventIndex else: -1),
                    attribution: attr,
                  )
                  s.applyGraphicsPlacement(placement, sink)
                s.kittyPending = false
                s.kittyPendingBuf.setLen(0)
          elif k.action in {'T', 'p', 't'}:
            let cols =
              if k.cols > 0: k.cols
              elif k.pxW > 0: max(1, (k.pxW + 7) div 8)
              else: 1
            let rows =
              if k.rows > 0: k.rows
              elif k.pxH > 0: max(1, (k.pxH + 15) div 16)
              else: 1
            if k.action in {'T', 't'} and k.more == 1:
              s.kittyPending = true
              s.kittyPendingId = k.id
              s.kittyPendingAction = k.action
              s.kittyPendingFormat = k.format
              s.kittyPendingCol = s.col
              s.kittyPendingRow = s.row
              s.kittyPendingCols = cols
              s.kittyPendingRows = rows
              s.kittyPendingPxW = k.pxW
              s.kittyPendingPxH = k.pxH
              s.kittyPendingBytes = t.payloadBytes
              s.kittyPendingSummary = k.summary
              s.kittyPendingBuf = k.dataPayload
            else:
              s.kittyPending = false
              s.kittyPendingBuf.setLen(0)
              var dataUri = ""
              if k.action in {'T', 't'} and k.dataPayload.len > 0:
                if k.format == 100:
                  dataUri = "data:image/png;base64," & k.dataPayload
                elif k.format == 32 and k.pxW > 0 and k.pxH > 0:
                  dataUri = "kitty-rgba:" & $k.pxW & "x" & $k.pxH & ";" & k.dataPayload
                if dataUri.len > 0 and k.id > 0'u32:
                  s.kittyImages[k.id] = dataUri
              elif k.action == 'p' and k.id > 0'u32:
                dataUri = s.kittyImages.getOrDefault(k.id, "")
              if k.action in {'T', 'p'}:
                let attr =
                  if not sink.isNil:
                    buildAttribution(sink, s.col, s.row, t.byteOffset, t.byteLen)
                  else:
                    CellWriteAttribution()
                let placement = TerminalGraphicsPlacement(
                  id: k.id,
                  col: s.col,
                  row: s.row,
                  cols: min(cols, max(1, s.cols - s.col)),
                  rows: min(rows, max(1, s.rows - s.row)),
                  pixelWidth: k.pxW,
                  pixelHeight: k.pxH,
                  payloadBytes: t.payloadBytes,
                  protocol: tgpKitty,
                  summary: k.summary,
                  imageDataUri: dataUri,
                  eventIndex: (if not sink.isNil: sink.ev.eventIndex else: -1),
                  attribution: attr,
                )
                s.applyGraphicsPlacement(placement, sink)
      of 'P':
        let sx = parseSixelControl(t.text, t.payloadBytes)
        if sx.ok:
          s.sawScreenControl = true
          let attr =
            if not sink.isNil:
              buildAttribution(sink, s.col, s.row, t.byteOffset, t.byteLen)
            else:
              CellWriteAttribution()
          let placement = TerminalGraphicsPlacement(
            id: 0'u32,
            col: s.col,
            row: s.row,
            cols: min(sx.cols, max(1, s.cols - s.col)),
            rows: min(sx.rows, max(1, s.rows - s.row)),
            pixelWidth: sx.pxW,
            pixelHeight: sx.pxH,
            payloadBytes: t.payloadBytes,
            protocol: tgpSixel,
            summary: sx.summary,
            eventIndex: (if not sink.isNil: sink.ev.eventIndex else: -1),
            attribution: attr,
          )
          s.applyGraphicsPlacement(placement, sink)
      else: discard

proc feed*(s: var TermScreen; data: string) =
  ## Run `data` through the state machine, as the terminal received it (a
  ## line feed as CR LF — `control`).
  s.feedImpl(data, nil)

proc isScannerGround*(s: TermScreen): bool =
  ## True when the ANSI/APC/DCS scanner is not mid-escape-sequence.
  s.scanner.state == asGround

proc graphicsCovering*(s: TermScreen; col, row: int): seq[TerminalGraphicsPlacement] =
  ## Active Kitty/Sixel graphics placements covering cell `(col, row)` (§5.4).
  for g in s.graphics:
    if col >= g.col and col < g.col + g.cols and
       row >= g.row and row < g.row + g.rows:
      result.add g

proc resize*(s: var TermScreen; cols, rows: int) =
  ## The terminal took a new size (a live pty the pane resized). Rows keep
  ## their columns from the left (no re-wrap); a shorter screen pushes the
  ## rows above the cursor into the scrollback so the cursor stays on it, a
  ## taller one adds blank rows below. The scroll region resets.
  let cols = max(1, cols)
  let rows = max(1, rows)
  if cols == s.cols and rows == s.rows:
    return
  # Rows leaving at the top: as many as the cursor needs, on the main screen.
  let drop = max(0, s.row - (rows - 1))
  if drop > 0 and not s.altActive:
    s.keepScrolledOff(drop)
  proc remap(old: seq[TermCell]; oldCols, oldRows, skip: int): seq[TermCell] =
    result = newSeq[TermCell](cols * rows)
    for r in 0 ..< rows:
      let src = r + skip
      if src >= oldRows: break
      for c in 0 ..< min(cols, oldCols):
        result[r * cols + c] = old[src * oldCols + c]
  let skipPrimary = (if s.altActive: 0 else: drop)
  let skipAlt = (if s.altActive: drop else: 0)
  s.primary = remap(s.primary, s.cols, s.rows, skipPrimary)
  s.alternate = remap(s.alternate, s.cols, s.rows, skipAlt)
  s.cols = cols
  s.rows = rows
  s.row -= drop
  s.top = 0
  s.bottom = rows - 1
  s.clampCursor()

func cellsText*(cells: openArray[TermCell]): string =
  ## A row's characters, an erased cell as a space, a wide character once.
  for cell in cells:
    if cell.wide == -1: continue
    result.add(if cell.ch == 0: " " else: $Rune(cell.ch))

type
  ScreenRun* = object
    ## Adjacent cells of one row in one style, for a front-end to draw.
    col*: int
    cells*: int
    text*: string
    attrs*: TermAttrs

proc screenRowText*(s: TermScreen; row: int): string =
  ## A row's characters, an erased cell as a space, a wide character once.
  for c in 0 ..< s.cols:
    let cell = s.cellAt(row, c)
    if cell.wide == -1: continue
    result.add(if cell.ch == 0: " " else: $Rune(cell.ch))

proc cellsRuns*(s: TermScreen; cells: openArray[TermCell]): seq[ScreenRun] =
  ## Cells (a screen row, a scrollback line) as styled runs, left to right.
  var c = 0
  while c < cells.len:
    let cell = cells[c]
    if cell.wide == -1:
      inc c
      continue
    let a = s.attrsOf(cell)
    let w = if cell.wide == 2: 2 else: 1
    let txt = if cell.ch == 0: " " else: $Rune(cell.ch)
    if result.len > 0 and result[^1].attrs == a:
      result[^1].text.add txt
      result[^1].cells += w
    else:
      result.add ScreenRun(col: c, cells: w, text: txt, attrs: a)
    c += w

proc screenRowRuns*(s: TermScreen; row: int): seq[ScreenRun] =
  ## A row as styled runs, left to right, covering every column.
  var cells = newSeq[TermCell](s.cols)
  for c in 0 ..< s.cols:
    cells[c] = s.cellAt(row, c)
  s.cellsRuns(cells)

# ---------------------------------------------------------------------------
# 5. The screen over time, its snapshots, its scrubber, attribution & resizes
# ---------------------------------------------------------------------------

type
  ScreenMarkKind* = enum
    smClear = "clear"
      ## The program cleared the whole screen (`ED 2`, `RIS`).
    smAltEnter = "alt-enter"
      ## It switched to the alternate screen.
    smAltLeave = "alt-leave"
      ## It switched back to the main screen.
    smResize = "resize"
      ## The PTY geometry changed (`TIOCSWINSZ`, Terminal-Output-Pane.md §9).

  ScreenMark* = object
    write*: int
    kind*: ScreenMarkKind

  ResolvedResize = object
    slot: int           ## applied before write `slot` (0 .. writes.len)
    ev: TerminalResizeEvent
    oldCols, oldRows: int

  TerminalScreenModel* = ref object
    ## The recorded output as a screen, at every write.
    cols*, rows*: int
    writes*: seq[TerminalOutputEvent]
    resizes*: seq[TerminalResizeEvent]
    resolvedResizes: seq[ResolvedResize]
    snapshotEvery*: int
      ## `snapshots[j]` is the screen after the first `j * snapshotEvery`
      ## writes.
    snapshots: seq[TermScreen]
    marks*: seq[ScreenMark]
    offered*: bool
      ## The output contains screen control (the alternate screen, absolute
      ## cursor addressing, erase-in-display): the pane offers the screen view.
    replayed*: int
      ## How many writes the last `screenAfter` fed — the cost probe the
      ## tests read (§3 "Cost": never the whole stream per move).
    cacheWrite: int
    cache: TermScreen
    table: AttrTable
    # Sparse per-cell attribution sidecar (§5.2) — empty when disabled!
    cellAttribution*: bool
    cellWrites*: Table[(int, int), seq[CellWriteRef]]
    intervalWrites: seq[Table[(int, int), seq[CellWriteRef]]]
      ## Sparse sidecar per snapshot interval `[j * snapshotEvery ..< (j+1) * snapshotEvery]`,
      ## allocated ONLY when `cellAttribution` is enabled.
    snapshotOscCarry: seq[Table[(int, int), CellOriginLocation]]
      ## Carried OSC 7770 markers at each snapshot boundary (empty when attribution off).
    originResolver*: OriginResolverProc
    compositorProvenance*: Table[(int, int, int), CellProvenanceRecord]

const
  MaxSnapshots* = 256
  MinSnapshotEvery* = 16

proc rebuildCellAttribution*(m: TerminalScreenModel)

proc snapshotIntervalFor*(writes: int): int =
  ## Every N writes, N chosen so a model keeps at most `MaxSnapshots`.
  max(MinSnapshotEvery, (writes + MaxSnapshots - 1) div MaxSnapshots)

proc resolveResizes(events: openArray[TerminalOutputEvent];
                    resizes: openArray[TerminalResizeEvent];
                    initCols, initRows: int): seq[ResolvedResize] =
  var pairs: seq[tuple[slot: int; seqIdx: int; ev: TerminalResizeEvent]] = @[]
  for idx, r in resizes:
    var slot = r.eventIndex
    if slot < 0 and r.rrTicks > 0'u64:
      slot = events.len
      for i, ev in events:
        if ev.rrTicks >= r.rrTicks:
          slot = i
          break
    slot = max(0, min(events.len, slot))
    pairs.add (slot, idx, r)
  pairs.sort(proc(a, b: tuple[slot: int; seqIdx: int; ev: TerminalResizeEvent]): int =
    result = cmp(a.slot, b.slot)
    if result == 0:
      result = cmp(a.ev.rrTicks, b.ev.rrTicks)
    if result == 0:
      result = cmp(a.seqIdx, b.seqIdx))
  var curCols = max(1, initCols)
  var curRows = max(1, initRows)
  for p in pairs:
    let nc = max(1, p.ev.cols)
    let nr = max(1, p.ev.rows)
    result.add ResolvedResize(slot: p.slot, ev: p.ev,
                              oldCols: curCols, oldRows: curRows)
    curCols = nc
    curRows = nr

proc applyResizesAt(s: var TermScreen; resolved: seq[ResolvedResize];
                    slot: int): bool =
  for r in resolved:
    if r.slot == slot:
      s.resize(r.ev.cols, r.ev.rows)
      result = true

proc newTerminalScreenModel*(events: openArray[TerminalOutputEvent];
                             cols = DefaultScreenCols;
                             rows = DefaultScreenRows;
                             resizes: openArray[TerminalResizeEvent] = @[];
                             cellAttribution = false;
                             originResolver: OriginResolverProc = nil;
                             compositorProvenance: openArray[CellProvenanceRecord] = @[]):
    TerminalScreenModel =
  ## Build the model: one pass over every write, keeping a snapshot every
  ## `snapshotEvery` writes and noting the marks. When `cellAttribution` is
  ## false (the default), zero sidecar entries are allocated (§5.2).
  result = TerminalScreenModel(
    cols: cols,
    rows: rows,
    snapshotEvery: snapshotIntervalFor(events.len),
    cacheWrite: -2,
    table: newAttrTable(),
    cellAttribution: false,
    originResolver: originResolver,
  )
  result.writes = @events
  result.resizes = @resizes
  result.resolvedResizes = resolveResizes(events, resizes, cols, rows)
  for rec in compositorProvenance:
    result.compositorProvenance[(rec.eventIndex, rec.col, rec.row)] = rec

  var s = newTermScreen(cols, rows, result.table)
  # Initial snapshot before write 0 (before any slot-0 resize so resizes at slot 0
  # are applied identically during replay from snapshot 0).
  result.snapshots.add s
  for i, ev in events:
    if applyResizesAt(s, result.resolvedResizes, i):
      result.marks.add ScreenMark(write: i, kind: smResize)
      result.offered = true
    s.feed(ev.content)
    if s.sawScreenControl: result.offered = true
    if s.sawAltEnter: result.marks.add ScreenMark(write: i, kind: smAltEnter)
    if s.sawAltLeave: result.marks.add ScreenMark(write: i, kind: smAltLeave)
    if s.sawClear and not s.sawAltEnter:
      result.marks.add ScreenMark(write: i, kind: smClear)
    if (i + 1) mod result.snapshotEvery == 0:
      result.snapshots.add s
  if events.len > 0 and applyResizesAt(s, result.resolvedResizes, events.len):
    result.marks.add ScreenMark(write: events.len - 1, kind: smResize)
    result.offered = true
  if cellAttribution:
    result.cellAttribution = true
    result.rebuildCellAttribution()

proc rebuildCellAttribution*(m: TerminalScreenModel) =
  ## Populate the sparse per-cell sidecar (`cellWrites` + per-snapshot interval
  ## tables) deterministically when `m.cellAttribution` is true. Clears all
  ## sidecar memory when disabled.
  if m.isNil: return
  m.cellWrites.clear()
  m.intervalWrites.setLen(0)
  m.snapshotOscCarry.setLen(0)
  if not m.cellAttribution:
    return
  var s = newTermScreen(m.cols, m.rows, m.table)
  var curInterval = initTable[(int, int), seq[CellWriteRef]]()
  var oscCarry = initTable[(int, int), CellOriginLocation]()
  m.snapshotOscCarry.add oscCarry
  for i, ev in m.writes:
    discard applyResizesAt(s, m.resolvedResizes, i)
    let sink = CellWriteSink(
      ev: ev,
      writeIdx: i,
      resolver: m.originResolver,
      compositor: m.compositorProvenance,
      oscMarkers: oscCarry,
    )
    s.feedImpl(ev.content, sink)
    oscCarry = sink.oscMarkers
    for key, list in sink.writes.pairs:
      if key notin m.cellWrites:
        m.cellWrites[key] = list
      else:
        m.cellWrites[key].add list
      if key notin curInterval:
        curInterval[key] = list
      else:
        curInterval[key].add list
    if (i + 1) mod m.snapshotEvery == 0:
      m.intervalWrites.add curInterval
      curInterval = initTable[(int, int), seq[CellWriteRef]]()
      m.snapshotOscCarry.add oscCarry
  if curInterval.len > 0 or (m.writes.len mod m.snapshotEvery != 0):
    m.intervalWrites.add curInterval

proc enableCellAttribution*(m: TerminalScreenModel) =
  ## Turn on per-cell write history attribution and populate the sparse sidecar.
  if m.isNil: return
  if not m.cellAttribution:
    m.cellAttribution = true
  m.rebuildCellAttribution()

proc disableCellAttribution*(m: TerminalScreenModel) =
  ## Disable per-cell attribution and release all sidecar memory.
  if m.isNil: return
  m.cellAttribution = false
  m.cellWrites.clear()
  m.intervalWrites.setLen(0)
  m.snapshotOscCarry.setLen(0)

proc setOriginResolver*(m: TerminalScreenModel; resolver: OriginResolverProc) =
  ## Install Mechanism A Value Origin resolver callback; refreshes sidecar if active.
  if m.isNil: return
  m.originResolver = resolver
  if m.cellAttribution:
    m.rebuildCellAttribution()

proc registerCompositorProvenance*(m: TerminalScreenModel;
                                   rec: CellProvenanceRecord) =
  ## Register a Mechanism B out-of-band compositor provenance record; refreshes
  ## sidecar if active.
  if m.isNil: return
  m.compositorProvenance[(rec.eventIndex, rec.col, rec.row)] = rec
  if m.cellAttribution:
    m.rebuildCellAttribution()

proc resizeBoundaryRef(r: ResolvedResize; col, row: int): CellWriteRef =
  let nc = max(1, r.ev.cols)
  let nr = max(1, r.ev.rows)
  let oob = col < 0 or row < 0 or col >= nc or row >= nr
  let evIdx = r.ev.eventIndex
  CellWriteRef(
    col: col,
    row: row,
    kind: cwkResize,
    attribution: CellWriteAttribution(
      eventIndex: evIdx,
      rrTicks: r.ev.rrTicks,
      fd: 1,
      stdout: true,
      flushLocation: CellOriginLocation(
        procName: "ioctl(TIOCSWINSZ)",
        eventIndex: evIdx,
        rrTicks: r.ev.rrTicks,
      ),
      hasOrigin: false,
      mechanism: wamFlushFallback,
    ),
    resizeDetail: "resize " & $r.oldCols & "x" & $r.oldRows & " -> " &
                  $nc & "x" & $nr,
    outOfBounds: oob,
  )

proc interleaveResizes(m: TerminalScreenModel; col, row, maxWrite: int;
                       rawEntries: seq[CellWriteRef]): seq[CellWriteRef] =
  ## Interleave `cwkResize` boundary markers in causal order up to `maxWrite`
  ## without silently clamping out-of-bounds coordinates (§9).
  if m.resolvedResizes.len == 0:
    return rawEntries
  var rIdx = 0
  var eIdx = 0
  # Map write eventIndex -> position in `m.writes` for causal ordering.
  proc slotOf(entry: CellWriteRef): int =
    for i, w in m.writes:
      if w.eventIndex == entry.attribution.eventIndex:
        return i
    entry.attribution.eventIndex
  while rIdx < m.resolvedResizes.len or eIdx < rawEntries.len:
    let takeResize =
      if rIdx >= m.resolvedResizes.len: false
      elif m.resolvedResizes[rIdx].slot > maxWrite + 1:
        # Past requested horizon; stop considering remaining resizes.
        rIdx = m.resolvedResizes.len
        false
      elif eIdx >= rawEntries.len: true
      else:
        m.resolvedResizes[rIdx].slot <= slotOf(rawEntries[eIdx])
    if takeResize:
      let rr = m.resolvedResizes[rIdx]
      if rr.slot <= maxWrite or (maxWrite == m.writes.len - 1 and rr.slot == m.writes.len):
        result.add resizeBoundaryRef(rr, col, row)
      inc rIdx
    elif eIdx < rawEntries.len:
      result.add rawEntries[eIdx]
      inc eIdx

proc cellHistoryAt*(m: TerminalScreenModel; col, row: int;
                    upToWrite = -1): seq[CellWriteRef] =
  ## Reconstruct the sparse write history for cell `(col, row)` up to write
  ## `upToWrite` (inclusive; default -1 means all writes) using periodic
  ## snapshots + delta replay (§5.2). Produces byte-for-byte identical results
  ## to `cellHistoryFullReplay`.
  if m.isNil or m.writes.len == 0:
    return @[]
  if not m.cellAttribution:
    m.enableCellAttribution()
  let w = if upToWrite < 0: m.writes.len - 1 else: min(upToWrite, m.writes.len - 1)
  let j = (w + 1) div m.snapshotEvery
  let start = j * m.snapshotEvery
  let key = (col, row)
  var raw: seq[CellWriteRef] = @[]
  for k in 0 ..< min(j, m.intervalWrites.len):
    if key in m.intervalWrites[k]:
      raw.add m.intervalWrites[k][key]
  if start <= w:
    let snapIdx = min(j, m.snapshots.len - 1)
    var s = m.snapshots[snapIdx]
    var oscCarry =
      if snapIdx < m.snapshotOscCarry.len: m.snapshotOscCarry[snapIdx]
      else: initTable[(int, int), CellOriginLocation]()
    for i in start .. w:
      discard applyResizesAt(s, m.resolvedResizes, i)
      let sink = CellWriteSink(
        ev: m.writes[i],
        writeIdx: i,
        resolver: m.originResolver,
        compositor: m.compositorProvenance,
        oscMarkers: oscCarry,
      )
      s.feedImpl(m.writes[i].content, sink)
      oscCarry = sink.oscMarkers
      if key in sink.writes:
        raw.add sink.writes[key]
  m.interleaveResizes(col, row, w, raw)

proc cellHistoryFullReplay*(m: TerminalScreenModel; col, row: int;
                            upToWrite = -1): seq[CellWriteRef] =
  ## Reference oracle: full replay from byte 0 up to `upToWrite` for `(col, row)`.
  ## Used by headless tests to assert snapshot+delta parity (§11).
  if m.isNil or m.writes.len == 0:
    return @[]
  let w = if upToWrite < 0: m.writes.len - 1 else: min(upToWrite, m.writes.len - 1)
  var s = newTermScreen(m.cols, m.rows, m.table)
  var raw: seq[CellWriteRef] = @[]
  var oscCarry = initTable[(int, int), CellOriginLocation]()
  let key = (col, row)
  for i in 0 .. w:
    discard applyResizesAt(s, m.resolvedResizes, i)
    let sink = CellWriteSink(
      ev: m.writes[i],
      writeIdx: i,
      resolver: m.originResolver,
      compositor: m.compositorProvenance,
      oscMarkers: oscCarry,
    )
    s.feedImpl(m.writes[i].content, sink)
    oscCarry = sink.oscMarkers
    if key in sink.writes:
      raw.add sink.writes[key]
  m.interleaveResizes(col, row, w, raw)

proc writeCount*(m: TerminalScreenModel): int =
  if m.isNil: 0 else: m.writes.len

proc screenAfter*(m: TerminalScreenModel; write: int): TermScreen =
  ## The screen after write `write` (0-based) was applied; the blank screen
  ## for -1. Replays from the nearest snapshot — or from the last screen
  ## asked for, when that is nearer — and never more than `snapshotEvery`
  ## writes. Applies interleaved `TerminalResizeEvent` records deterministically.
  if m.isNil:
    return newTermScreen()
  let w = min(write, m.writes.len - 1)
  if w < 0:
    m.replayed = 0
    return newTermScreen(m.cols, m.rows, m.table)
  let j = (w + 1) div m.snapshotEvery
  var start = j * m.snapshotEvery
  var s: TermScreen
  if m.cacheWrite >= start - 1 and m.cacheWrite <= w:
    s = m.cache
    start = m.cacheWrite + 1
  else:
    s = m.snapshots[min(j, m.snapshots.len - 1)]
  m.replayed = 0
  for i in start .. w:
    discard applyResizesAt(s, m.resolvedResizes, i)
    s.feed(m.writes[i].content)
    inc m.replayed
  if w == m.writes.len - 1:
    discard applyResizesAt(s, m.resolvedResizes, m.writes.len)
  m.cache = s
  m.cacheWrite = w
  s

proc graphicsAt*(m: TerminalScreenModel; write, col, row: int):
    seq[TerminalGraphicsPlacement] =
  ## Active Kitty/Sixel image placements covering `(col, row)` at `write` (§5.4).
  if m.isNil: return @[]
  m.screenAfter(write).graphicsCovering(col, row)

proc writeAtTick*(m: TerminalScreenModel; ticks: uint64): int =
  ## The last write at or before `ticks`, -1 before the first: the screen
  ## "as the program left it at the current recording position".
  result = -1
  if m.isNil: return
  var lo = 0
  var hi = m.writes.len - 1
  while lo <= hi:
    let mid = (lo + hi) div 2
    if m.writes[mid].rrTicks <= ticks:
      result = mid
      lo = mid + 1
    else:
      hi = mid - 1

func writeAtFraction*(writes: int; fraction: float): int =
  ## The built-in scrubber's track, first write to last: the write a pointer
  ## at `fraction` (0..1) of the track names.
  if writes <= 0: return -1
  let f = max(0.0, min(1.0, fraction))
  int(round(f * float(writes - 1)))

func fractionOfWrite*(writes, write: int): float =
  ## Where write `write` sits on the track.
  if writes <= 1: 0.0
  else: max(0.0, min(1.0, float(write) / float(writes - 1)))

func markGlyph*(k: ScreenMarkKind): string =
  ## How a mark is drawn under a text-cell scrubber.
  case k
  of smClear: "c"
  of smAltEnter: "▲"
  of smAltLeave: "▼"
  of smResize: "⤢"

func markTitle*(k: ScreenMarkKind): string =
  case k
  of smClear: "screen cleared"
  of smAltEnter: "alternate screen"
  of smAltLeave: "main screen"
  of smResize: "terminal resized"

# ---------------------------------------------------------------------------
# The view choice, per recording
# ---------------------------------------------------------------------------

type
  TerminalView* = enum
    tvLines = "lines"
    tvScreen = "screen"
    tvRaw = "raw"

const
  tvmScreen* = tvScreen
  tvmLine* = tvLines
  tvmRaw* = tvRaw

func defaultViewFor*(offered: bool): TerminalView =
  ## A program that drives the terminal as a screen opens in the screen view;
  ## a plain line-oriented one in the line view (§3 "When it is offered").
  if offered: tvScreen else: tvLines

proc recordingKeyOf*(outputFolder: cstring): string =
  ## The key a recording's remembered view choice is filed under: its output
  ## folder, or "" when it has none.
  ##
  ## A recording made in a browser tab has NO output folder — it lives in the
  ## page, not on a disk — so its `Trace.outputFolder` arrives as `null`.
  ## Converting that with `$` raises under the JS backend, and the raise
  ## happened inside the terminal pane's load handler, so every in-browser
  ## Run reported an uncaught "Cannot read properties of null (reading
  ## 'length')". "" is the VM's own spelling of "no recording to remember
  ## for": `setView` still applies the choice, it only does not file it.
  if outputFolder.isNil: "" else: $outputFolder

proc viewMemoryFromJson*(text: string): Table[string, TerminalView] =
  ## The remembered choices, `{ "<recording>": "lines" | "screen" | "raw" }`;
  ## none for an empty or unreadable store. Checked BEFORE parsing: on the
  ## JavaScript backend `parseJson("")` throws the engine's own `SyntaxError`,
  ## which no `except CatchableError` catches (measured: the desktop's pane
  ## stopped loading on a fresh profile).
  if text.strip.len == 0 or text.strip[0] != '{':
    return
  try:
    let j = parseJson(text)
    if j.kind == JObject:
      for k, v in j.pairs:
        let s = v.getStr("")
        if s == $tvScreen: result[k] = tvScreen
        elif s == $tvLines: result[k] = tvLines
        elif s == $tvRaw: result[k] = tvRaw
  except:  # a bare `except` is the one that catches a JavaScript SyntaxError
    discard

proc viewMemoryToJson*(m: Table[string, TerminalView]): string =
  var j = newJObject()
  for k, v in m.pairs:
    j[k] = %($v)
  $j

# ---------------------------------------------------------------------------
# 6. Raw Output Stream Mode (`Raw` View, Terminal-Output-Pane.md §7)
# ---------------------------------------------------------------------------

type
  RawTokenKind* = enum
    rtText
    rtCsi
    rtSgr
    rtOsc
    rtControl
    rtKittyGraphics
    rtSixelGraphics
    rtEsc
    rtInvalidUtf8

  RawStreamFilter* = enum
    rsfAll = "all"
    rsfStdout = "stdout"
    rsfStderr = "stderr"

  RawOutputToken* = object
    kind*: RawTokenKind
    rawBytes*: string
    pill*: string
    eventIndex*: int
    rrTicks*: uint64
    stdout*: bool
    byteOffset*: int
    byteLen*: int
    collapsed*: bool
    sgrSwatchHex*: string

  HexDumpRow* = object
    eventIndex*: int
    rrTicks*: uint64
    stdout*: bool
    byteOffset*: int
    byteLen*: int
    hexText*: string
    asciiText*: string
    hasEscape*: bool

func c0ControlPill(c: char): string =
  case c
  of '\x00': "NUL"
  of '\x07': "BEL"
  of '\x08': "BS"
  of '\x09': "TAB"
  of '\x0a': "LF"
  of '\x0b': "VT"
  of '\x0c': "FF"
  of '\x0d': "CR"
  of '\x1b': "ESC"
  of '\x7f': "DEL"
  else: "0x" & toHex(ord(c), 2)

func utf8SeqLen(b0: uint8): int =
  if b0 < 0x80'u8: 1
  elif (b0 and 0xE0'u8) == 0xC0'u8: 2
  elif (b0 and 0xF0'u8) == 0xE0'u8: 3
  elif (b0 and 0xF8'u8) == 0xF0'u8: 4
  else: 0

func validUtf8At(s: string; pos: int): int =
  ## Return UTF-8 character byte length at `pos`, or 0 if invalid UTF-8.
  let b0 = uint8(s[pos])
  let n = utf8SeqLen(b0)
  if n == 0 or pos + n > s.len:
    return 0
  for k in 1 ..< n:
    if (uint8(s[pos + k]) and 0xC0'u8) != 0x80'u8:
      return 0
  # Reject overlong 2-byte sequences and UTF-16 surrogates.
  if n == 2 and b0 < 0xC2'u8: return 0
  if n == 3:
    let b1 = uint8(s[pos + 1])
    if b0 == 0xE0'u8 and b1 < 0xA0'u8: return 0
    if b0 == 0xED'u8 and b1 >= 0xA0'u8: return 0
  if n == 4:
    let b1 = uint8(s[pos + 1])
    if b0 == 0xF0'u8 and b1 < 0x90'u8: return 0
    if b0 > 0xF4'u8 or (b0 == 0xF4'u8 and b1 >= 0x90'u8): return 0
  n

proc sgrSwatchFor(seqBytes: string): string =
  ## Extract the colour swatch hex for an SGR sequence if it sets an explicit
  ## fg or bg colour.
  var sc = AnsiScanner()
  var attrs = TermAttrs()
  for t in sc.scanAnsi(seqBytes):
    if t.kind == atCsi and t.ch == 'm':
      attrs.applySgr(t)
  if attrs.bg.kind != tckDefault:
    return termHex(attrs.bg)
  if attrs.fg.kind != tckDefault:
    return termHex(attrs.fg)
  ""

proc passesFilter(ev: TerminalOutputEvent; filter: RawStreamFilter): bool =
  case filter
  of rsfAll: true
  of rsfStdout: ev.stdout
  of rsfStderr: not ev.stdout

proc tokenizeRawEvent(ev: TerminalOutputEvent): seq[RawOutputToken] =
  let s = ev.content
  let n = s.len
  var i = 0
  var textStart = -1
  template flushText(upTo: int) =
    if textStart >= 0 and upTo > textStart:
      let slice = s[textStart ..< upTo]
      result.add RawOutputToken(
        kind: rtText,
        rawBytes: slice,
        pill: slice,
        eventIndex: ev.eventIndex,
        rrTicks: ev.rrTicks,
        stdout: ev.stdout,
        byteOffset: textStart,
        byteLen: upTo - textStart,
      )
      textStart = -1

  while i < n:
    let c = s[i]
    let b = uint8(c)
    if c == '\x1b':
      flushText(i)
      let start = i
      if i + 1 >= n:
        result.add RawOutputToken(
          kind: rtControl, rawBytes: "\x1b", pill: "ESC",
          eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
          byteOffset: start, byteLen: 1)
        inc i
        continue
      let next = s[i + 1]
      case next
      of '[':
        # CSI sequence: ESC [ <params/private/inter> <final 0x40..0x7E>
        var j = i + 2
        while j < n and ord(s[j]) >= 0x20 and ord(s[j]) <= 0x3F:
          inc j
        if j < n and ord(s[j]) >= 0x40 and ord(s[j]) <= 0x7E:
          let fin = s[j]
          let endPos = j + 1
          let raw = s[start ..< endPos]
          let body = s[i + 2 ..< endPos]
          if fin == 'm':
            result.add RawOutputToken(
              kind: rtSgr, rawBytes: raw, pill: "SGR " & body,
              eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
              byteOffset: start, byteLen: endPos - start,
              sgrSwatchHex: sgrSwatchFor(raw))
          else:
            result.add RawOutputToken(
              kind: rtCsi, rawBytes: raw, pill: "CSI " & body,
              eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
              byteOffset: start, byteLen: endPos - start)
          i = endPos
        else:
          let raw = s[start ..< min(n, j)]
          result.add RawOutputToken(
            kind: rtCsi, rawBytes: raw, pill: "CSI " & s[i + 2 ..< min(n, j)],
            eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
            byteOffset: start, byteLen: raw.len)
          i = min(n, j)
      of ']':
        # OSC sequence: ESC ] ... (BEL | ESC \)
        var j = i + 2
        var term = ""
        while j < n:
          if s[j] == '\x07':
            term = "BEL"
            inc j
            break
          elif s[j] == '\x1b' and j + 1 < n and s[j + 1] == '\\':
            term = "ST"
            j += 2
            break
          inc j
        let raw = s[start ..< j]
        let payloadEnd =
          if term == "BEL": j - 1
          elif term == "ST": j - 2
          else: j
        let payload = s[i + 2 ..< max(i + 2, payloadEnd)]
        let pill = "OSC " & payload & (if term.len > 0: " " & term else: "")
        result.add RawOutputToken(
          kind: rtOsc, rawBytes: raw, pill: pill,
          eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
          byteOffset: start, byteLen: j - start)
        i = j
      of '_':
        # APC sequence (Kitty Graphics: ESC _ G ... ESC \)
        var j = i + 2
        var foundSt = false
        while j < n:
          if s[j] == '\x1b' and j + 1 < n and s[j + 1] == '\\':
            j += 2
            foundSt = true
            break
          inc j
        let raw = s[start ..< j]
        let payloadEnd = if foundSt: j - 2 else: j
        let payload = s[i + 2 ..< max(i + 2, payloadEnd)]
        let k = parseKittyControl(payload, payload.len)
        if k.ok:
          result.add RawOutputToken(
            kind: rtKittyGraphics, rawBytes: raw, pill: k.summary,
            eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
            byteOffset: start, byteLen: j - start, collapsed: true)
        else:
          result.add RawOutputToken(
            kind: rtEsc, rawBytes: raw, pill: "APC " & payload,
            eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
            byteOffset: start, byteLen: j - start)
        i = j
      of 'P':
        # DCS sequence (Sixel: ESC P ... q ... ESC \)
        var j = i + 2
        var foundSt = false
        while j < n:
          if s[j] == '\x1b' and j + 1 < n and s[j + 1] == '\\':
            j += 2
            foundSt = true
            break
          inc j
        let raw = s[start ..< j]
        let payloadEnd = if foundSt: j - 2 else: j
        let payload = s[i + 2 ..< max(i + 2, payloadEnd)]
        let sx = parseSixelControl(payload, payload.len)
        if sx.ok:
          result.add RawOutputToken(
            kind: rtSixelGraphics, rawBytes: raw, pill: sx.summary,
            eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
            byteOffset: start, byteLen: j - start, collapsed: true)
        else:
          result.add RawOutputToken(
            kind: rtEsc, rawBytes: raw, pill: "DCS " & payload,
            eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
            byteOffset: start, byteLen: j - start)
        i = j
      else:
        let endPos = i + 2
        let raw = s[start ..< endPos]
        result.add RawOutputToken(
          kind: rtEsc, rawBytes: raw, pill: "ESC " & $next,
          eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
          byteOffset: start, byteLen: 2)
        i = endPos
    elif b < 0x20'u8 or b == 0x7f'u8:
      flushText(i)
      result.add RawOutputToken(
        kind: rtControl, rawBytes: $c, pill: c0ControlPill(c),
        eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
        byteOffset: i, byteLen: 1)
      inc i
    else:
      let seqLen = validUtf8At(s, i)
      if seqLen > 0:
        if textStart < 0:
          textStart = i
        i += seqLen
      else:
        flushText(i)
        result.add RawOutputToken(
          kind: rtInvalidUtf8, rawBytes: $c,
          pill: "\\x" & toHex(int(b), 2).toLowerAscii,
          eventIndex: ev.eventIndex, rrTicks: ev.rrTicks, stdout: ev.stdout,
          byteOffset: i, byteLen: 1)
        inc i
  flushText(n)

proc tokenizeRawOutput*(events: openArray[TerminalOutputEvent];
                        filter = rsfAll): seq[RawOutputToken] =
  ## Pure Raw-mode tokenizer (Terminal-Output-Pane.md §7.2): emits clickable
  ## typed tokens with exact `(eventIndex, rrTicks, byteOffset, byteLen)` spans
  ## and collapsed Kitty APC / Sixel DCS graphic-chunk pills.
  for ev in events:
    if not passesFilter(ev, filter):
      continue
    result.add tokenizeRawEvent(ev)

proc formatRawHexAscii*(events: openArray[TerminalOutputEvent];
                        filter = rsfAll;
                        bytesPerRow = 16): seq[HexDumpRow] =
  ## Optional synchronized Hex + ASCII dump matching raw bytes 1-to-1 (§7.2).
  let step = max(1, bytesPerRow)
  for ev in events:
    if not passesFilter(ev, filter):
      continue
    var pos = 0
    while pos < ev.content.len:
      let chunkLen = min(step, ev.content.len - pos)
      var hexParts = newSeqOfCap[string](chunkLen)
      var ascii = newStringOfCap(chunkLen)
      var hasEsc = false
      for k in 0 ..< chunkLen:
        let b = ord(ev.content[pos + k])
        if b == 0x1b: hasEsc = true
        hexParts.add toHex(b, 2).toLowerAscii
        if b >= 0x20 and b <= 0x7e:
          ascii.add chr(b)
        else:
          ascii.add '.'
      result.add HexDumpRow(
        eventIndex: ev.eventIndex,
        rrTicks: ev.rrTicks,
        stdout: ev.stdout,
        byteOffset: pos,
        byteLen: chunkLen,
        hexText: hexParts.join(" "),
        asciiText: ascii,
        hasEscape: hasEsc,
      )
      pos += chunkLen

func rawTokenTense*(currentTicks: uint64; tok: RawOutputToken): TerminalTense =
  ## Past / active / future temporal styling for Raw tokens (§7.3).
  fragmentTense(currentTicks, tok.rrTicks)

func clickRawToken*(tokens: openArray[RawOutputToken]; idx: int): int =
  ## Map a click on Raw token `idx` to its emitting `eventIndex`, or -1.
  if idx < 0 or idx >= tokens.len: -1
  else: tokens[idx].eventIndex

# ---------------------------------------------------------------------------
# 7. Unified Live PTY <-> Recorded Output Mode State Machine (§8)
# ---------------------------------------------------------------------------

type
  TerminalPaneMode* = enum
    tmdLive = "live"
    tmdRecorded = "recorded"

  TerminalOutputModel* = ref object
    ## Unified headless model for Terminal Output Pane `Live` PTY <-> `Recorded`
    ## scrubbing, geometry sync, input forwarding, and Raw/Line/Screen views (§8).
    mode*: TerminalPaneMode
    hasLiveProcess*: bool
    liveScreen*: TermScreen
    livePendingBytes*: string
      ## Output emitted by the live child PTY while the user was inspecting in
      ## `Recorded` mode; drained into `liveScreen` upon `switchToLive()`.
    liveCols*, liveRows*: int
    liveResizePending*: bool
    recordedEvents*: seq[TerminalOutputEvent]
    recordedResizes*: seq[TerminalResizeEvent]
    recordedScreen*: TerminalScreenModel
    recordedView*: TerminalView
    scrubberWrite*: int
    inputForwarded*: bool
    liveInputLog*: seq[string]
    liveInputSink*: proc(data: string) {.closure.}
    liveResizeSink*: proc(cols, rows: int) {.closure.}
    rawFilter*: RawStreamFilter
    rawHexMode*: bool

const NoLiveProcessMessage* = "No live process attached"

proc newTerminalOutputModel*(events: openArray[TerminalOutputEvent] = @[];
                             cols = DefaultScreenCols;
                             rows = DefaultScreenRows;
                             resizes: openArray[TerminalResizeEvent] = @[];
                             hasLiveProcess = false): TerminalOutputModel =
  let liveScr = newTermScreen(cols, rows)
  var liveInit = liveScr
  liveInit.onlcr = false  # live PTY already applies ONLCR
  let recModel = newTerminalScreenModel(events, cols, rows, resizes)
  let initMode = if hasLiveProcess: tmdLive else: tmdRecorded
  result = TerminalOutputModel(
    mode: initMode,
    hasLiveProcess: hasLiveProcess,
    liveScreen: liveInit,
    liveCols: max(1, cols),
    liveRows: max(1, rows),
    recordedEvents: @events,
    recordedResizes: @resizes,
    recordedScreen: recModel,
    recordedView: defaultViewFor(recModel.offered),
    scrubberWrite: (if events.len > 0: events.len - 1 else: -1),
    inputForwarded: hasLiveProcess and initMode == tmdLive,
    rawFilter: rsfAll,
    rawHexMode: false,
  )

proc feedLiveOutput*(m: TerminalOutputModel; data: string) =
  ## Feed PTY output bytes from the running target process. In `Live` mode they
  ## update `liveScreen` immediately; in `Recorded` mode they buffer in
  ## `livePendingBytes` and drain cleanly when returning to `Live`.
  if m.isNil or data.len == 0:
    return
  if m.mode == tmdLive:
    m.liveScreen.feed(data)
  else:
    m.livePendingBytes.add data

proc encodeSgrMouse*(button, col, row: int; pressed: bool;
                     pixelMode = false): string =
  ## Encode an xterm SGR-1006 (cell) or SGR-1016 (pixel) mouse report (§8.1).
  ## Cell coordinates are 1-based; pixel coordinates are passed through as >= 1.
  let c = max(1, col)
  let r = max(1, row)
  let suffix = if pressed: "M" else: "m"
  discard pixelMode  # same wire grammar; caller passes pixel vs cell coords
  "\x1b[<" & $button & ";" & $c & ";" & $r & suffix

proc sendLiveKey*(m: TerminalOutputModel; data: string): bool =
  ## Forward keyboard bytes to the live child PTY. Refused in `Recorded` mode
  ## or for offline recordings.
  if m.isNil or not m.hasLiveProcess or m.mode != tmdLive or not m.inputForwarded:
    return false
  m.liveInputLog.add data
  if not m.liveInputSink.isNil:
    m.liveInputSink(data)
  true

proc sendLiveMouse*(m: TerminalOutputModel; button, col, row: int;
                    pressed: bool; pixelMode = false): bool =
  ## Forward SGR-1006 / SGR-1016 mouse bytes to the live child PTY.
  m.sendLiveKey(encodeSgrMouse(button, col, row, pressed, pixelMode))

proc resizePane*(m: TerminalOutputModel; cols, rows: int) =
  ## Resize the Terminal Output pane. In `Live` mode, propagates immediately to
  ## `liveScreen` and `liveResizeSink`; in `Recorded` mode, remembers the target
  ## dimensions and marks `liveResizePending` so `switchToLive()` re-syncs PTY size.
  if m.isNil: return
  let c = max(1, cols)
  let r = max(1, rows)
  m.liveCols = c
  m.liveRows = r
  if m.mode == tmdLive and m.hasLiveProcess:
    m.liveScreen.resize(c, r)
    m.liveResizePending = false
    if not m.liveResizeSink.isNil:
      m.liveResizeSink(c, r)
  elif m.hasLiveProcess:
    m.liveResizePending = true

proc switchToRecorded*(m: TerminalOutputModel; snapshotEventIndex = -1;
                       newEvents: seq[TerminalOutputEvent] = @[]): bool =
  ## Transition `Live -> Recorded` (§8.2): preserves live `(cols, rows)`, links
  ## any newly captured recorded events, disables live input forwarding, and
  ## positions the scrubber at `snapshotEventIndex` (or preserved / latest write).
  if m.isNil: return false
  if newEvents.len > 0:
    m.recordedEvents = newEvents
    m.recordedScreen = newTerminalScreenModel(
      m.recordedEvents, m.liveCols, m.liveRows, m.recordedResizes)
  elif m.recordedScreen.isNil:
    m.recordedScreen = newTerminalScreenModel(
      m.recordedEvents, m.liveCols, m.liveRows, m.recordedResizes)
  elif m.mode == tmdLive and
       (m.recordedScreen.cols != m.liveCols or m.recordedScreen.rows != m.liveRows):
    m.recordedScreen = newTerminalScreenModel(
      m.recordedEvents, m.liveCols, m.liveRows, m.recordedResizes)
  m.mode = tmdRecorded
  m.inputForwarded = false
  if snapshotEventIndex >= 0:
    var matched = -1
    for i, ev in m.recordedEvents:
      if ev.eventIndex == snapshotEventIndex:
        matched = i
        break
    if matched >= 0:
      m.scrubberWrite = matched
    elif m.recordedEvents.len > 0:
      m.scrubberWrite = min(snapshotEventIndex, m.recordedEvents.len - 1)
  elif m.scrubberWrite < 0 and m.recordedEvents.len > 0:
    m.scrubberWrite = m.recordedEvents.len - 1
  true

proc switchToLive*(m: TerminalOutputModel): tuple[ok: bool; reason: string] =
  ## Transition `Recorded -> Live` (§8.2): rejects offline traces cleanly,
  ## restores interactive input forwarding, drains buffered `livePendingBytes`
  ## into `liveScreen`, re-syncs PTY size if resized while inspecting, and
  ## preserves `scrubberWrite` for the next trip back to `Recorded`.
  if m.isNil or not m.hasLiveProcess:
    return (false, NoLiveProcessMessage)
  m.mode = tmdLive
  m.inputForwarded = true
  if m.liveResizePending:
    m.liveScreen.resize(m.liveCols, m.liveRows)
    m.liveResizePending = false
    if not m.liveResizeSink.isNil:
      m.liveResizeSink(m.liveCols, m.liveRows)
  if m.livePendingBytes.len > 0:
    let pending = m.livePendingBytes
    m.livePendingBytes.setLen(0)
    m.liveScreen.feed(pending)
  (true, "")

proc rawTokens*(m: TerminalOutputModel): seq[RawOutputToken] =
  if m.isNil: @[]
  else: tokenizeRawOutput(m.recordedEvents, m.rawFilter)

proc rawHexRows*(m: TerminalOutputModel; bytesPerRow = 16): seq[HexDumpRow] =
  if m.isNil: @[]
  else: formatRawHexAscii(m.recordedEvents, m.rawFilter, bytesPerRow)
