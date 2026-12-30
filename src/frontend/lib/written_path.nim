## The path a `file:` URL names, worked out from its TEXT alone.
##
## Asking the file system about a path is an act of its own: on Windows a path
## on another machine (`\\host\share`) sends the user's credentials there, and
## on macOS and Linux `/net/<host>` mounts one. So whoever judges a `file:`
## address judges what is written first, and asks the file system only about a
## path that passed (`index/page_policy.nim`).

import std/strutils

func decoded(text: string): tuple[ok: bool, text: string] =
  ## Percent-decoded once. Not ok when it is malformed, or when it hides a
  ## separator or a zero byte, which no address the app writes does.
  var i = 0
  while i < text.len:
    if text[i] == '%':
      if i + 2 >= text.len or text[i + 1] notin HexDigits or text[i + 2] notin HexDigits:
        return (false, "")
      let c = chr(fromHex[int](text[i + 1 .. i + 2]))
      if c in {'/', '\\', '\0'}: return (false, "")
      result.text.add c
      i += 3
    else:
      if text[i] == '\0': return (false, "")
      result.text.add text[i]
      inc i
  result.ok = true

func isDeviceName(name: string): bool =
  ## `NUL`, `CON`, `COM1` and the rest, with any extension: Windows opens the
  ## device, in whatever folder the name is written.
  let stem = name.split('.')[0].strip.toUpperAscii
  if stem in ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]: return true
  # A digit, or one of the superscript ones Windows counts as such.
  # https://learn.microsoft.com/windows/win32/fileio/naming-a-file
  stem.len > 3 and stem[0 .. 2] in ["COM", "LPT"] and
    stem[3 .. ^1] in ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "\u00B9", "\u00B2", "\u00B3"]

func plainPath*(path: string; windows = false): string =
  ## The absolute local `path` with `.`, `..` and doubled slashes worked out,
  ## in the system's own form (`C:\a\b` on Windows, the drive in capitals); ""
  ## for a UNC or device path, a Windows path without a drive, a stream
  ## (`a:b`), or a name Windows reads differently than written (`a.`, `a `, `NUL`).
  let text = if windows: path.replace('\\', '/') else: path
  if text.startsWith("//") or (not windows and not text.startsWith("/")): return ""
  var parts: seq[string]
  for part in text.split('/'):
    case part
    of "", ".": discard
    of "..":
      if parts.len <= (if windows: 1 else: 0): return ""
      discard parts.pop
    else: parts.add part
  if not windows: return "/" & parts.join("/")
  if parts.len == 0 or parts[0].len != 2 or parts[0][0] notin Letters or parts[0][1] != ':':
    return ""
  parts[0] = parts[0].toUpperAscii
  for i in 1 ..< parts.len:
    if parts[i][^1] in {'.', ' '} or parts[i].find({':', '?', '*', '<', '>', '|', '"'}) >= 0 or
        isDeviceName(parts[i]): return ""
  if parts.len == 1: parts[0] & "\\" else: parts.join("\\")

func writtenPath*(url: string; windows = false): string =
  ## The path the `file:` address `url` names, as `plainPath` gives it; "" for
  ## an address with a host, or one that is not a plain local file.
  if not url.toLowerAscii.startsWith("file://"): return ""
  var rest = url[len("file://") .. ^1]
  for mark in ['?', '#']:
    let at = rest.find(mark)
    if at >= 0: rest = rest[0 ..< at]
  if windows: rest = rest.replace('\\', '/')
  # No host, and not a second pair of slashes, which is where UNC hides.
  if not rest.startsWith("/") or rest.startsWith("//"): return ""
  let (ok, path) = decoded(rest)
  if ok: plainPath((if windows: path[1 .. ^1] else: path), windows) else: ""
