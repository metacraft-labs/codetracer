## key_names.nim — THE CANONICAL KEY NAME: one modifier order, one spelling
## function, the terminal's byte decoder, and the one predicate that decides
## whether a key stands for a character.
##
## Owns:
##
##   * `chordName` — the ONLY function that spells a key with its modifiers.
##     Every decoder (the terminal's bytes here, GPUI's keystrokes in
##     `gpui/app/gpui_keys.nim`, the desktop's `KeyboardEvent` in
##     `key_event_names.nim`) and every reader of a written chord
##     (`normalizeChord`) ends in it, so `Ctrl+Shift+Alt+Up` written in a file,
##     decoded from `CSI 1 ; 8 A` and delivered by GPUI as `up` + three
##     modifiers are one string.
##   * `keyName` — the byte-token → canonical-name decoder for the terminal.
##   * `keyCharacter` / `isTextKey` — the text-entry predicate
##     (`GUI/Editing-Operations-And-Keymaps.md` §4.3).
##
## ## THE ORDER IS VS CODE'S: Ctrl, Shift, Alt, Meta
##
## Base-Keymaps-And-Layer-Stack.md §2 measured the table this module replaced
## (`ModifierNames`) ordering `Shift` before `Alt` in `Shift+Alt` and after it
## in `Ctrl+Alt+Shift`, so VS Code's Linux copy-line chord `Ctrl+Shift+Alt+Up`
## could never equal what the decoder produced. One order, one function.
##
## ## LETTERS AND SHIFT
##
## A terminal sends `A`, not "Shift+a", so an unmodified or Shift-only letter
## is the letter in its case (`a`, `A`) and a shifted US symbol is the shifted
## symbol (`?`). As soon as `Ctrl`, `Alt` or `Meta` is held the key is the
## UNSHIFTED key and `Shift` is spelled: `Ctrl+Shift+k`, `Shift+Alt+a`,
## `Ctrl+Shift+[`. That is the only reading under which xterm's legacy
## `ESC A`, the Kitty protocol's `CSI 97 ; 4 u` and GPUI's `a` + alt + shift
## are the same chord.
##
## ## NOTHING HERE READS A TERMINAL
##
## A pure function over strings: no `std/os`, no clock, no FFI, so it compiles
## on the C, JS and wasm32 backends the ViewModel suites run on. The terminal's
## erase byte (termios `VERASE`) is a PARAMETER of `keyName`, supplied by the
## driver that read it, rather than something this module asks a tty.

import std/[strutils, tables]

type
  KeyModifier* = enum
    ## Declared in the canonical order; `chordName` spells a set in this
    ## order and in no other.
    kmodCtrl = "Ctrl"
    kmodShift = "Shift"
    kmodAlt = "Alt"
    kmodMeta = "Meta"

  KeyModifiers* = set[KeyModifier]

  KeyProtocol* = enum
    ## How chords reach a front-end (Base-Keymaps-And-Layer-Stack.md §7): the
    ## `keyProtocol` context key. Here, beside the decoder whose input it
    ## describes, so the terminal's capability negotiation and the shared
    ## keymap read ONE enum.
    kpLegacy = "legacy"
      ## The classic xterm encoding: modified keys that have no byte of their
      ## own (`Ctrl+Shift+K`, `Shift+Enter`) cannot be typed.
    kpKitty = "kitty"
      ## The Kitty keyboard protocol, flag 1 (disambiguate escape codes).
    kpModifyOtherKeys = "modify-other-keys"
      ## xterm's `modifyOtherKeys` level 2.
    kpNative = "native"
      ## A front-end that receives keys, not bytes: GPUI and the desktop.

const
  UsShiftedSymbols* = {
    '`': '~', '1': '!', '2': '@', '3': '#', '4': '$', '5': '%', '6': '^',
    '7': '&', '8': '*', '9': '(', '0': ')', '-': '_', '=': '+', '[': '{',
    ']': '}', '\\': '|', ';': ':', '\'': '"', ',': '<', '.': '>',
    '/': '?'}.toTable
    ## The US layout's shifted symbols. A keystroke may arrive as the
    ## unshifted key plus Shift (GPUI, Kitty) or as the shifted character
    ## (a terminal's plain bytes); both spell the same name.

  NamedKeys* = [
    "Esc", "Enter", "Tab", "Backspace", "Delete", "Insert", "Space",
    "Home", "End", "PageUp", "PageDown", "Up", "Down", "Left", "Right",
    "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11",
    "F12", "Alt", "Menu",
    "Click", "DoubleClick", "TripleClick", "QuadrupleClick", "MiddleClick",
    "RightClick", "BackClick", "ForwardClick"]
    ## Every canonical non-character key name. Closed: `normalizeChord`
    ## refuses anything that is neither one of these nor one printable
    ## character.
    ##
    ## `Alt` is the Alt key PRESSED AND RELEASED ALONE — VS Code's
    ## "Alt focuses the menu bar" gesture (CUA-Keymap.md §3.8). A front-end
    ## that can see a modifier on its own (the desktop's keydown / keyup, GPUI's
    ## modifier changes) delivers it; a terminal cannot, and never does.
    ##
    ## `Menu` is the application (context-menu) key — VS Code's and
    ## Windows's context-menu key, `KeyboardEvent.key` `ContextMenu`; xterm
    ## sends `CSI 29 ~` and the Kitty protocol `CSI 57363 u` (PLAT-70 Part E,
    ## Variable-State-Pane.md § Value origin from the keyboard).
    ##
    ## `Click` and its siblings are POINTER GESTURES: a binding's "key" can be
    ## one (`Ctrl+Click`), so a modifier click is data, resolved by the one
    ## resolver and rebound like any chord (Input-Routing-And-Keymaps.md §5.1).
    ## No keyboard decoder produces them. `BackClick` and `ForwardClick` are
    ## the mouse's side buttons (`MouseEvent.button` 3 and 4, the platform's
    ## Back and Forward).

  KeyAliases = {
    "escape": "Esc", "esc": "Esc", "return": "Enter", "enter": "Enter",
    "tab": "Tab", "backspace": "Backspace", "bs": "Backspace",
    "delete": "Delete", "del": "Delete", "insert": "Insert", "ins": "Insert",
    "space": "Space", "spc": "Space", "home": "Home", "end": "End",
    "pageup": "PageUp", "pgup": "PageUp", "pagedown": "PageDown",
    "pgdn": "PageDown", "up": "Up", "uparrow": "Up", "down": "Down",
    "downarrow": "Down", "left": "Left", "leftarrow": "Left",
    "right": "Right", "rightarrow": "Right", "backquote": "`",
    "alt": "Alt", "menu": "Menu", "contextmenu": "Menu", "apps": "Menu",
    "application": "Menu", "click": "Click", "doubleclick": "DoubleClick",
    "tripleclick": "TripleClick", "quadrupleclick": "QuadrupleClick",
    "middleclick": "MiddleClick", "rightclick": "RightClick",
    "backclick": "BackClick", "forwardclick": "ForwardClick"}.toTable
    ## Spellings `normalizeChord` accepts for a key, lower-cased: this
    ## product's own, VS Code's (`escape`, `pageup`), and GPUI's.

  ModifierAliases = {
    "ctrl": kmodCtrl, "control": kmodCtrl, "ctrlcmd": kmodCtrl,
    "shift": kmodShift, "alt": kmodAlt, "option": kmodAlt, "opt": kmodAlt,
    "meta": kmodMeta, "cmd": kmodMeta, "win": kmodMeta, "super": kmodMeta}.toTable
    ## `CtrlCmd` is VS Code's "Ctrl, or Cmd on macOS"; every terminal and
    ## this decoder resolve it to `Ctrl` (Base-Keymaps §7.4).

func shiftedOf(c: char): char =
  if c in 'a'..'z': chr(ord(c) - 32)
  elif UsShiftedSymbols.hasKey(c): UsShiftedSymbols[c]
  else: '\0'

func unshiftedOf(c: char): char =
  ## The key that, with Shift, produces `c`; `'\0'` when `c` is not a shifted
  ## character.
  if c in 'A'..'Z': return chr(ord(c) + 32)
  for k, v in UsShiftedSymbols:
    if v == c: return k
  '\0'

func chordName*(mods: KeyModifiers; key: string): string =
  ## **THE ONE SPELLING.** A key name with its modifiers, in the canonical
  ## order. `key` is a `NamedKeys` member or one printable character, in
  ## either case; "" yields "".
  if key.len == 0:
    return ""
  var m = mods
  var k = key
  if k.len == 1:
    var c = k[0]
    if c < ' ' or c > '~':
      return ""
    if c == ' ':
      k = "Space"
    else:
      # Fold a shifted character back to its key plus Shift…
      let un = unshiftedOf(c)
      if un != '\0':
        c = un
        m.incl kmodShift
      # …then, with no command modifier, Shift is spelled by the character.
      if (m * {kmodCtrl, kmodAlt, kmodMeta}) == {}:
        if kmodShift in m:
          let s = shiftedOf(c)
          if s != '\0':
            return $s
        return (if kmodShift in m: "Shift+" else: "") & $c
      k = $c
  result = ""
  for mo in KeyModifier:
    if mo in m:
      result.add $mo
      result.add '+'
  result.add k

func normalizeChord*(text: string): string =
  ## One written chord (`Ctrl+Shift+K`, `ctrl+shift+k`, `Escape`,
  ## `Shift+Alt+A`) → its canonical name, or "" when it names no key.
  ## Case-insensitive in the modifiers and the named keys. **A letter is a
  ## KEY, whatever case it is written in, and Shift is written explicitly** —
  ## VS Code's notation, which CUA-Keymap.md and `keybindings.json` use:
  ## `Ctrl+K S` is the S key, `Ctrl+K Shift+O` the shifted O. (This product's
  ## own canonical names spell a shifted letter as the capital, `G`; those are
  ## names, already canonical, and never go through this function.)
  if text.len == 0:
    return ""
  var parts: seq[string] = @[]
  var cur = ""
  for i, ch in text:
    # A literal `+` key is the last token: `Ctrl++`.
    if ch == '+' and cur.len > 0:
      parts.add cur
      cur = ""
    else:
      cur.add ch
  parts.add cur
  var mods: KeyModifiers = {}
  for i in 0 ..< parts.len - 1:
    let p = parts[i].toLowerAscii
    if not ModifierAliases.hasKey(p):
      return ""
    mods.incl ModifierAliases[p]
  var key = parts[^1]
  if key.len == 1:
    var c = key[0]
    if c in 'A'..'Z':
      c = chr(ord(c) + 32)
    return chordName(mods, $c)
  let lower = key.toLowerAscii
  if KeyAliases.hasKey(lower):
    return chordName(mods, KeyAliases[lower])
  if lower.len >= 2 and lower[0] == 'f':
    try:
      let n = parseInt(lower[1 .. ^1])
      if n >= 1 and n <= 12:
        return chordName(mods, "F" & $n)
    except ValueError:
      discard
  ""

func bindingKeyName*(text: string): string =
  ## A key as a PLUGIN'S binding writes it (Extensibility-Model.md §11.7.2),
  ## in its canonical name — what `keyName` produces for the key pressed, so
  ## the two compare by equality.
  ##
  ## THE MODIFIERS' SPELLING IS FOLDED, THE KEY'S CASE IS NOT. `ctrl+alt+m`,
  ## `Ctrl+Alt+M` and `control+option+m` are one chord (`Ctrl+Alt+m`: with a
  ## command modifier held a letter is its key, `normalizeChord`'s reading),
  ## and `escape` is `Esc`. But a bare letter is the character it names: `J`
  ## is Shift+j, which a terminal sends as `J`, and is NOT `j` — folding it
  ## made a plugin binding `J` take `j` (`editor.scroll-line-down`) as well.
  ## `shift+j` is the same `J`.
  ##
  ## A sequence (`escape escape escape`) is each of its chords, so `Esc Esc
  ## Esc`. A spelling that names no key is returned as written, so it
  ## matches nothing rather than something else.
  let t = text.strip()
  if ' ' in t:
    var parts: seq[string] = @[]
    for c in t.splitWhitespace(): parts.add bindingKeyName(c)
    return parts.join(" ")
  if t.len == 1:
    let c = t[0]
    if c >= '!' and c <= '~':
      return $c
  let n = normalizeChord(t)
  if n.len > 0: n else: t

func normalizeChordSequence*(text: string): string =
  ## A space-separated chord sequence (`Ctrl+K Ctrl+C`), each chord through
  ## `normalizeChord`; "" when any chord names no key.
  var parts: seq[string] = @[]
  for c in text.splitWhitespace():
    let n = normalizeChord(c)
    if n.len == 0: return ""
    parts.add n
  parts.join(" ")

type
  PressButton* = enum
    ## The button of a press, as the pointer keymap names its gesture.
    prPrimary, prMiddle, prSecondary

func pointerGesture*(button: PressButton; ctrl, shift, alt: bool;
                     meta = false): string =
  ## A press as the pointer keymap names it (`Ctrl+Click`, `RightClick`):
  ## every front-end's hit test hands its press here, so the spelling is this
  ## module's, in the one modifier order.
  var mods: KeyModifiers = {}
  if ctrl: mods.incl kmodCtrl
  if shift: mods.incl kmodShift
  if alt: mods.incl kmodAlt
  if meta: mods.incl kmodMeta
  chordName(mods, case button
                  of prPrimary: "Click"
                  of prMiddle: "MiddleClick"
                  of prSecondary: "RightClick")

const PointerGestures* = ["Click", "DoubleClick", "TripleClick",
    "QuadrupleClick", "MiddleClick", "RightClick", "BackClick", "ForwardClick"]
  ## Every gesture the pointer keymap names, without its modifiers.

func pointerChord*(mods: KeyModifiers; gesture: string): string =
  ## A press as the pointer keymap names it, given its gesture
  ## (`PointerGestures`) and modifiers: `Ctrl+DoubleClick`, `BackClick`. The
  ## DOM front-ends' pointer routing hands its presses here, so the spelling
  ## is this module's, in the one modifier order; "" for a gesture the
  ## keymap does not name.
  if gesture notin PointerGestures:
    return ""
  chordName(mods, gesture)

func isPointerChord*(name: string): bool =
  ## Whether a canonical name is a pointer gesture, modifiers or not.
  let at = name.rfind('+')
  let key = if at < 0: name else: name[at + 1 .. ^1]
  key in PointerGestures

func isPrintableKey*(name: string): bool =
  ## Whether a canonical key name is a single printable character.
  ##
  ## `Esc`, `Enter`, `Tab`, `F10` and `Ctrl+p` are all multi-character names,
  ## so this needs no second list to know they are not characters. It is NOT
  ## the whole of the text-entry shadowing rule — see `keyCharacter`.
  name.len == 1 and name[0] >= ' ' and name[0] <= '~'

func keyCharacter*(name: string): string =
  ## The CHARACTER a canonical key name inserts into a text field, or "".
  ##
  ## Not `isPrintableKey`, because of exactly one key: `Space` is a five-letter
  ## NAME (CodeTracer-TUI.md §4.2 binds it, and a table cell reading ` ` would
  ## be unreadable), and under the narrower spelling a space typed at a `:`
  ## prompt was silently lost (CTUI-10, measured on a real pty). The editing
  ## keymap's text-entry scope asks the same question of the same names, which
  ## is why this is one function in a module both keymaps import.
  if name == "Space": " "
  elif isPrintableKey(name): name
  else: ""

func isTextKey*(name: string): bool =
  ## Whether a text field owns this key — `keyCharacter` with the character
  ## thrown away, named so a resolver reads as a rule.
  keyCharacter(name).len > 0

# ---------------------------------------------------------------------------
# The terminal's bytes
# ---------------------------------------------------------------------------

type
  DecodedKey = object
    ok: bool
    mods: KeyModifiers
    key: string

func decoded(mods: KeyModifiers; key: string): DecodedKey =
  DecodedKey(ok: key.len > 0, mods: mods, key: key)

const NoKey = DecodedKey(ok: false, mods: {}, key: "")

func modifiersOfParam(param: string; ok: var bool): KeyModifiers =
  ## xterm's and the Kitty protocol's modifier parameter: `1 + bits`, with
  ## Shift 1, Alt 2, Ctrl 4, Super 8, Hyper 16, Meta 32, Caps Lock 64,
  ## Num Lock 128. Super and Meta both spell `Meta`; the two lock bits are
  ## STATE, not modifiers, and are ignored (a `Ctrl+c` typed with Num Lock on
  ## is `Ctrl+c`). Hyper names no key this product has, so a chord carrying
  ## it is not a key. A sub-parameter (`:event-type`) is ignored: only press
  ## events are requested.
  ok = true
  var p = param
  let colon = p.find(':')
  if colon >= 0: p = p[0 ..< colon]
  if p.len == 0:
    return {}
  var v = 0
  try:
    v = parseInt(p)
  except ValueError:
    ok = false
    return {}
  if v < 1:
    ok = false
    return {}
  let bits = v - 1
  if (bits and 16) != 0:
    ok = false
    return {}
  if (bits and 1) != 0: result.incl kmodShift
  if (bits and 2) != 0: result.incl kmodAlt
  if (bits and 4) != 0: result.incl kmodCtrl
  if (bits and (8 or 32)) != 0: result.incl kmodMeta

func codepointKey(code: int): string =
  ## A Unicode code point as the Kitty protocol and `modifyOtherKeys` report
  ## it → a key name. The functional keys the product names; any other code
  ## point outside printable ASCII names no key.
  case code
  of 9: "Tab"
  of 13, 57414: "Enter"     # 57414: the keypad's Enter
  of 27: "Esc"
  of 8, 127: "Backspace"
  of 32: "Space"
  of 57363: "Menu"          # the Kitty protocol's application key
  of 33 .. 126: $chr(code)
  else: ""

func singleByteKey(c: char; eraseByte: char): DecodedKey =
  case c
  of '\t': decoded({}, "Tab")
  of '\r', '\n': decoded({}, "Enter")
  of ' ': decoded({}, "Space")
  of '\x1b': decoded({}, "Esc")
  of '\0': decoded({kmodCtrl}, "Space")
  of '\x1c': decoded({kmodCtrl}, "\\")
  of '\x1d': decoded({kmodCtrl}, "]")
  of '\x1f': decoded({kmodCtrl}, "/")
  of '\x7f', '\b':
    # THE TERMINAL'S ERASE BYTE IS BACKSPACE AND THE OTHER ONE IS
    # Ctrl+Backspace. xterm sends `0x7f` for Backspace and `0x08` for
    # Ctrl+Backspace; a terminal whose `VERASE` is `0x08` swaps them. Folding
    # both into Backspace lost the one byte that tells them apart.
    if c == eraseByte: decoded({}, "Backspace")
    else: decoded({kmodCtrl}, "Backspace")
  of '\x01' .. '\x07', '\x0b', '\x0c', '\x0e' .. '\x1a':
    decoded({kmodCtrl}, $chr(ord('a') + ord(c) - 1))
  of '!' .. '~':
    decoded({}, $c)
  else: NoKey

func csiKey(params: string; final: char): DecodedKey =
  ## `ESC [ <params> <final>`.
  if params.len > 0 and params[0] in {'?', '>', '<', '=', '$'}:
    # A REPLY (`CSI ? 1 u`, a DA report) or a mouse report — not a key.
    return NoKey
  let parts = params.split(';')
  var ok = true
  case final
  of 'A', 'B', 'C', 'D', 'H', 'F', 'P', 'Q', 'R', 'S', 'Z':
    # Cursor keys, Home/End, F1-F4, back-tab: plain (`CSI A`) or modified
    # (`CSI 1 ; m A`).
    let key = case final
              of 'A': "Up"
              of 'B': "Down"
              of 'C': "Right"
              of 'D': "Left"
              of 'H': "Home"
              of 'F': "End"
              of 'P': "F1"
              of 'Q': "F2"
              of 'R': "F3"
              of 'S': "F4"
              else: "Tab"
    var mods: KeyModifiers = if final == 'Z': {kmodShift} else: {}
    if params.len == 0:
      return decoded(mods, key)
    if parts.len == 2 and parts[0] == "1":
      mods = mods + modifiersOfParam(parts[1], ok)
      if ok: return decoded(mods, key)
    return NoKey
  of 'u':
    # The Kitty protocol: `CSI code[:alternates] [; mods[:event] [; text]] u`.
    var codeText = parts[0]
    let colon = codeText.find(':')
    if colon >= 0: codeText = codeText[0 ..< colon]
    var code = 0
    try:
      code = parseInt(codeText)
    except ValueError:
      return NoKey
    let mods = if parts.len >= 2: modifiersOfParam(parts[1], ok) else: {}
    if not ok: return NoKey
    return decoded(mods, codepointKey(code))
  of '~':
    var code = 0
    try:
      code = parseInt(parts[0])
    except ValueError:
      return NoKey
    if code == 27:
      # xterm's `modifyOtherKeys`: `CSI 27 ; <mods> ; <code point> ~`, for
      # every code point, not only Tab and Enter.
      if parts.len != 3: return NoKey
      let mods = modifiersOfParam(parts[1], ok)
      var cp = 0
      try:
        cp = parseInt(parts[2])
      except ValueError:
        return NoKey
      if not ok: return NoKey
      return decoded(mods, codepointKey(cp))
    let key = case code
              of 1, 7: "Home"
              of 4, 8: "End"
              of 2: "Insert"
              of 3: "Delete"
              of 5: "PageUp"
              of 6: "PageDown"
              of 11: "F1"
              of 12: "F2"
              of 13: "F3"
              of 14: "F4"
              of 15: "F5"
              of 17: "F6"
              of 18: "F7"
              of 19: "F8"
              of 20: "F9"
              of 21: "F10"
              of 23: "F11"
              of 24: "F12"
              of 29: "Menu"     # xterm's application (context-menu) key
              else: ""
    if key.len == 0: return NoKey
    if parts.len == 1: return decoded({}, key)
    if parts.len == 2:
      let mods = modifiersOfParam(parts[1], ok)
      if ok: return decoded(mods, key)
    return NoKey
  else:
    return NoKey

func decodeToken(token: string; eraseByte: char): DecodedKey =
  if token.len == 0:
    return NoKey
  if token.len == 1:
    return singleByteKey(token[0], eraseByte)
  if token[0] != '\x1b':
    return NoKey
  if token.len == 2:
    # `ESC <byte>`: Alt (Meta sends an ESC prefix) on top of whatever the
    # byte alone is — `ESC a` Alt+a, `ESC A` Shift+Alt+a, `ESC 0x01`
    # Ctrl+Alt+a, `ESC 0x7f` Alt+Backspace, `ESC CR` Alt+Enter.
    # `ESC ESC` is one Esc then the start of the next key, and `ESC [` is a
    # control sequence that never finished — neither is Alt on anything.
    if token[1] in {'\x1b', '['}:
      return NoKey
    var inner = singleByteKey(token[1], eraseByte)
    if not inner.ok: return NoKey
    inner.mods.incl kmodAlt
    return inner
  if token[1] == 'O' and token.len == 3:
    # SS3: F1-F4, Home/End and the cursor keys in application mode, and the
    # keypad's Enter.
    let key = case token[2]
              of 'P': "F1"
              of 'Q': "F2"
              of 'R': "F3"
              of 'S': "F4"
              of 'H': "Home"
              of 'F': "End"
              of 'A': "Up"
              of 'B': "Down"
              of 'C': "Right"
              of 'D': "Left"
              of 'M': "Enter"
              else: ""
    return decoded({}, key)
  if token[1] != '[' or token.len < 3:
    return NoKey
  csiKey(token[2 ..< token.len - 1], token[^1])

func keyName*(token: string; eraseByte = '\x7f'): string =
  ## The canonical name of one complete input token — a byte, `ESC` plus a
  ## byte, or a whole escape sequence as `host/terminal_driver.feed` frames
  ## them — or "" for anything that is not a key (a mouse report, a reply to
  ## a query, a runaway sequence), so a caller can tell "not a key" from "a
  ## key nothing is bound to".
  ##
  ## `eraseByte` is the byte the terminal declares as Backspace (termios
  ## `VERASE`); xterm's `0x7f` unless the driver read otherwise.
  let d = decodeToken(token, eraseByte)
  if not d.ok: "" else: chordName(d.mods, d.key)

func legacyTokens(): seq[string] =
  ## Every token a terminal speaking the CLASSIC xterm encoding can send:
  ## the bytes, `ESC` + a byte, SS3, and the cursor / function-key control
  ## sequences, plain and with xterm's modifier parameter — and not the
  ## Kitty `CSI … u` nor `modifyOtherKeys`' `CSI 27 ; … ~`.
  result = @[]
  for b in 0 .. 127:
    result.add $chr(b)
    result.add "\x1b" & $chr(b)
  for f in "PQRSHFABCDM":
    result.add "\x1bO" & $f
  var mods = @[""]
  for m in 2 .. 16: mods.add "1;" & $m
  for f in "ABCDHFPQRSZ":
    for m in mods: result.add "\x1b[" & m & $f
  for code in [1, 2, 3, 4, 5, 6, 7, 8, 11, 12, 13, 14, 15, 17, 18, 19, 20,
               21, 23, 24, 29]:
    result.add "\x1b[" & $code & "~"
    for m in 2 .. 16: result.add "\x1b[" & $code & ";" & $m & "~"

func legacyEncodable*(name: string): bool =
  ## Whether a terminal WITHOUT extended key reporting can deliver the key
  ## `name` (Base-Keymaps-And-Layer-Stack.md §7.4): some classic token
  ## decodes to it. Derived from the decoder rather than listed, so the
  ## answer and what `keyName` produces cannot disagree. Both erase-byte
  ## conventions are asked.
  for t in legacyTokens():
    if keyName(t, '\x7f') == name or keyName(t, '\b') == name:
      return true
  false

func writtenChord*(name: string): string =
  ## A canonical key NAME (`G`, `Ctrl+w`, `{`) spelled in the written
  ## notation `normalizeChord` reads (`Shift+G`, `Ctrl+w`, `{`) — the
  ## inverse that lets a file of canonical names (`.cttui-keys`) be written
  ## as `keybindings.json`: a shifted letter is the only name the two spell
  ## differently (in written notation a letter is the KEY).
  if name.len == 1 and name[0] in {'A'..'Z'}: "Shift+" & name
  else: name

func writtenSequence*(names: string): string =
  var parts: seq[string] = @[]
  for n in names.splitWhitespace(): parts.add writtenChord(n)
  parts.join(" ")

func displayChord*(name: string): string =
  ## A canonical key NAME as a menu, a tooltip or the shortcut reference
  ## shows it — VS Code's spelling: a letter under Ctrl, Alt or Meta in upper
  ## case (`Ctrl+N`, `Ctrl+Shift+K`), a bare letter as typed (`n`) and a
  ## shifted one with its Shift (`Shift+G`).
  result = writtenChord(name)
  let modified = result.contains("Ctrl+") or result.contains("Alt+") or
                 result.contains("Meta+")
  if modified and result.len >= 2 and result[^2] == '+' and
     result[^1] in {'a'..'z'}:
    result[^1] = chr(ord(result[^1]) - 32)

func displaySequence*(names: openArray[string]): string =
  ## `displayChord` over a chord sequence (`Ctrl+K Ctrl+W`).
  var parts: seq[string] = @[]
  for n in names: parts.add displayChord(n)
  parts.join(" ")
