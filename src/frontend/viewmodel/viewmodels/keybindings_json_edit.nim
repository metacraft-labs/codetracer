## viewmodels/keybindings_json_edit.nim — edits ROWS of a user's
## `keybindings.json` IN ITS TEXT, the way `config_toml.updateTomlKey` edits a
## key of `config.toml`: every byte outside the rows an edit touches — the
## user's comments, blank lines, row order, formatting, include rows, rows
## for other operations and other `when` scopes — is kept as written.
##
## The Settings page's Keyboard Shortcuts category (`settings_page_vm`) edits
## the file through this module only. An edit of a file that is not a JSONC
## array (a hand edit left half-done) is REFUSED with the reason
## (`KbEdit.ok == false`), never answered by writing a fresh file over it.
##
## `keybindings.json` is JSONC (VS Code's format): `//` and `/* */` comments
## and trailing commas are allowed (`user_keymap.stripJsonc`).
##
## Pure: no I/O. C and JavaScript backends.

import std/[json, strutils]

import ../keymap/user_keymap

type
  KbRowSpan* = object
    ## One element of the top-level array, located in the text.
    start*, stop*: int
      ## `[start, stop)`: the element's own bytes (`{ ... }`).
    isObject*: bool
    command*, key*, whenText*, base*: string
      ## The row's fields ("" when absent or not strings).

  KbScan* = object
    ok*: bool
    error*: string
    empty*: bool
      ## The text holds nothing but whitespace and comments (a file not yet
      ## written, or emptied by hand): an edit starts a new array.
    openBracket*, closeBracket*: int
    rows*: seq[KbRowSpan]

  KbEdit* = object
    ok*: bool
    text*: string
      ## The edited text (`ok`), or the input unchanged (`not ok`).
    error*: string

proc skipTrivia(text: string; i: var int) =
  ## Whitespace and JSONC comments.
  while i < text.len:
    let c = text[i]
    if c in {' ', '\t', '\r', '\n'}:
      inc i
    elif c == '/' and i + 1 < text.len and text[i + 1] == '/':
      while i < text.len and text[i] != '\n': inc i
    elif c == '/' and i + 1 < text.len and text[i + 1] == '*':
      i += 2
      while i + 1 < text.len and not (text[i] == '*' and text[i + 1] == '/'):
        inc i
      i = min(text.len, i + 2)
    else:
      break

proc skipValue(text: string; i: var int): bool =
  ## Past one JSON value starting at `i` (strings, nesting and comments
  ## respected). False when the text ends inside it.
  var depth = 0
  var inString = false
  while i < text.len:
    let c = text[i]
    if inString:
      if c == '\\': i += 2; continue
      if c == '"': inString = false
      inc i
      if depth == 0 and not inString: return true
      continue
    case c
    of '"':
      inString = true
      inc i
    of '{', '[':
      inc depth
      inc i
    of '}', ']':
      if depth == 0: return true    # end of an enclosing array
      dec depth
      inc i
      if depth == 0: return true
    of ',':
      if depth == 0: return true
      inc i
    of '/':
      if i + 1 < text.len and text[i + 1] in {'/', '*'}:
        if depth == 0: return true
        skipTrivia(text, i)
      else:
        inc i
    of ' ', '\t', '\r', '\n':
      if depth == 0: return true
      inc i
    else:
      inc i
  depth == 0 and not inString

proc fieldStr(n: JsonNode; k: string): string =
  if n.kind == JObject and n.hasKey(k) and n[k].kind == JString: n[k].getStr
  else: ""

proc scanKeybindingsText*(text: string): KbScan =
  ## Locate every element of the file's top-level array. `ok` false (with
  ## `error`) for a file that is not a JSONC array.
  var i = 0
  skipTrivia(text, i)
  if i >= text.len:
    return KbScan(ok: true, empty: true, openBracket: -1, closeBracket: -1)
  # The whole file must parse first: the spans below are only trusted over
  # text a JSON parser accepts.
  try:
    let whole = parseJson(stripJsonc(text))
    if whole.kind != JArray:
      return KbScan(ok: false, error: "keybindings.json is not a JSON array")
  except CatchableError as e:
    return KbScan(ok: false, error: "keybindings.json does not parse: " & e.msg)
  if text[i] != '[':
    return KbScan(ok: false, error: "keybindings.json is not a JSON array")
  result = KbScan(ok: true, openBracket: i)
  inc i
  while true:
    skipTrivia(text, i)
    if i >= text.len:
      return KbScan(ok: false, error: "keybindings.json: unterminated array")
    if text[i] == ']':
      result.closeBracket = i
      break
    let start = i
    if not skipValue(text, i):
      return KbScan(ok: false, error: "keybindings.json: unterminated value")
    var row = KbRowSpan(start: start, stop: i)
    try:
      let node = parseJson(stripJsonc(text[start ..< i]))
      row.isObject = node.kind == JObject
      row.command = fieldStr(node, "command")
      row.key = fieldStr(node, "key")
      row.whenText = fieldStr(node, "when")
      row.base = fieldStr(node, "base")
    except CatchableError:
      discard
    result.rows.add row
    skipTrivia(text, i)
    if i < text.len and text[i] == ',':
      inc i

proc rowJsonText*(operation, chordText: string; whenText = "";
                  baseFilter = ""): string =
  ## One row, on one line, keys in VS Code's order.
  result = "{ \"key\": " & escapeJson(chordText) & ", \"command\": " &
           escapeJson(operation)
  if whenText.len > 0: result.add ", \"when\": " & escapeJson(whenText)
  if baseFilter.len > 0: result.add ", \"base\": " & escapeJson(baseFilter)
  result.add " }"

proc removeSpans(text: string; scan: KbScan; drop: seq[int]): string =
  ## `text` without the elements whose indices are in `drop`, each with the
  ## separator and line it stood on. Removes back to front so the spans stay
  ## valid.
  result = text
  for idx in countdown(scan.rows.high, 0):
    if idx notin drop: continue
    var s = scan.rows[idx].start
    var e = scan.rows[idx].stop
    # Forward: the comma that follows (if any) and the rest of the line.
    var j = e
    while j < result.len and result[j] in {' ', '\t'}: inc j
    var hadComma = false
    if j < result.len and result[j] == ',':
      hadComma = true
      inc j
      e = j
      while j < result.len and result[j] in {' ', '\t', '\r'}: inc j
      if j < result.len and result[j] == '\n':
        e = j + 1
    # Backward: the indentation, when the row starts its line.
    var k = s
    while k > 0 and result[k - 1] in {' ', '\t'}: dec k
    if k == 0 or result[k - 1] == '\n':
      s = k
      if not hadComma and k > 0:
        # The last element: the line break before it goes too.
        s = k - 1
        if s > 0 and result[s - 1] == '\r': dec s
    if not hadComma:
      # The last element: the comma before it, when only whitespace
      # separates them, would now trail; JSONC allows a trailing comma, but
      # not one followed by a comment, so it goes.
      var b = s - 1
      while b >= 0 and result[b] in {' ', '\t', '\r', '\n'}: dec b
      if b >= 0 and result[b] == ',':
        result = result[0 ..< b] & result[b + 1 ..< s] & result[e .. ^1]
        continue
    result = result[0 ..< s] & result[e .. ^1]

proc appendRow(text: string; scan: KbScan; row: string): string =
  ## `text` with `row` as the array's last element.
  if scan.empty:
    return "[\n  " & row & "\n]\n"
  if scan.rows.len == 0:
    let inner = text[scan.openBracket + 1 ..< scan.closeBracket]
    if inner.strip().len == 0:
      return text[0 .. scan.openBracket] & "\n  " & row & "\n" &
             text[scan.closeBracket .. ^1]
    # Only comments inside: keep them, the row goes after.
    return text[0 ..< scan.closeBracket].strip(leading = false) & "\n  " &
           row & "\n" & text[scan.closeBracket .. ^1]
  let last = scan.rows[^1]
  var j = last.stop
  while j < text.len and text[j] in {' ', '\t'}: inc j
  if j < text.len and text[j] == ',':
    # A trailing comma already separates: the row goes after it, with one —
    # after the rest of that line when it is only a `//` note, so the note
    # stays with the row it was written for.
    var eol = j + 1
    while eol < text.len and text[eol] != '\n': inc eol
    let rest = text[j + 1 ..< eol].strip()
    if eol < text.len and (rest.len == 0 or rest.startsWith("//")):
      return text[0 .. eol] & "  " & row & ",\n" & text[eol + 1 .. ^1]
    return text[0 .. j] & "\n  " & row & "," & text[j + 1 .. ^1]
  text[0 ..< last.stop] & ",\n  " & row & text[last.stop .. ^1]

proc sameScope(r: KbRowSpan; whenText, baseFilter: string): bool =
  r.whenText.strip() == whenText.strip() and r.base == baseFilter

proc upsertKeybindingRow*(text, operation, chordText: string;
                          whenText = ""; baseFilter = ""): KbEdit =
  ## `operation` bound to `chordText` in the scope `whenText` / `baseFilter`:
  ## the user's rows for `operation` (and its `-operation` removals) IN THAT
  ## SCOPE are replaced by one row; rows for other scopes and every other
  ## byte of the file are kept.
  let scan = scanKeybindingsText(text)
  if not scan.ok:
    return KbEdit(ok: false, text: text, error: scan.error &
      " — nothing was written; fix the file (or remove it) and try again")
  var drop: seq[int] = @[]
  for idx, r in scan.rows:
    if r.isObject and (r.command == operation or r.command == "-" & operation) and
       r.sameScope(whenText, baseFilter):
      drop.add idx
  let row = rowJsonText(operation, chordText, whenText, baseFilter)
  let without = removeSpans(text, scan, drop)
  let rescan = scanKeybindingsText(without)
  if not rescan.ok:
    return KbEdit(ok: false, text: text, error: rescan.error)
  KbEdit(ok: true, text: appendRow(without, rescan, row))

proc removeKeybindingRows*(text, operation: string;
                           whenText = ""; baseFilter = "";
                           anyScope = false): KbEdit =
  ## The user's rows for `operation` (and `-operation` removals) in the scope
  ## `whenText` / `baseFilter` (every scope when `anyScope`) taken out; every
  ## other byte kept.
  let scan = scanKeybindingsText(text)
  if not scan.ok:
    return KbEdit(ok: false, text: text, error: scan.error &
      " — nothing was written; fix the file (or remove it) and try again")
  if scan.empty:
    return KbEdit(ok: true, text: text)
  var drop: seq[int] = @[]
  for idx, r in scan.rows:
    if r.isObject and (r.command == operation or r.command == "-" & operation) and
       (anyScope or r.sameScope(whenText, baseFilter)):
      drop.add idx
  if drop.len == 0:
    return KbEdit(ok: true, text: text)
  KbEdit(ok: true, text: removeSpans(text, scan, drop))

proc unbindKeybindingRow*(text, operation, chordText: string;
                          whenText = ""): KbEdit =
  ## `operation` unbound from `chordText` in `whenText`: the user's rows for
  ## it in that scope replaced by one `-operation` removal row.
  let removed = removeKeybindingRows(text, operation, whenText)
  if not removed.ok or chordText.len == 0:
    return removed
  let scan = scanKeybindingsText(removed.text)
  if not scan.ok:
    return KbEdit(ok: false, text: text, error: scan.error)
  KbEdit(ok: true, text: appendRow(removed.text, scan,
    rowJsonText("-" & operation, chordText, whenText)))
