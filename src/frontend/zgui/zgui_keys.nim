## zgui_keys.nim — THE ZGUI WINDOW'S KEYSTROKE DECODER: one zgui key press
## into its canonical key name (`key_names`).
##
## Owns: zgui's key event shape — the key in the DOM's spelling
## (`KeyboardEvent.key`) and a modifier bitmask, with no physical `code` —
## and its decoding. One decoder per device (the keymap gate's §2): GPUI has
## `gpui/app/gpui_keys`, the desktop `common/key_event_names`, the terminal
## `common/key_names`; zgui reports neither a terminal's bytes nor a
## `KeyboardEvent` with its `code`, so it has its own.
##
## Refuses to own: what a key does (the router over the base keymap) and the
## canonical spelling (`key_names.chordName`).

import std/tables

import ../../common/key_names

const DomNamedKeys* = {
  "Escape": "Esc", "Enter": "Enter", "Backspace": "Backspace", "Tab": "Tab",
  " ": "Space", "Delete": "Delete", "Home": "Home", "End": "End",
  "PageUp": "PageUp", "PageDown": "PageDown", "Insert": "Insert",
  "ArrowUp": "Up", "ArrowDown": "Down", "ArrowLeft": "Left",
  "ArrowRight": "Right", "F1": "F1", "F2": "F2", "F3": "F3", "F4": "F4",
  "F5": "F5", "F6": "F6", "F7": "F7", "F8": "F8", "F9": "F9", "F10": "F10",
  "F11": "F11", "F12": "F12"}.toTable
  ## zgui reports keys in the DOM's spelling (`KeyboardEvent.key`).

const
  ModShift* = 1'u32
  ModCtrl* = 2'u32
  ModAlt* = 4'u32
  ModMeta* = 8'u32

proc canonicalKeyOfZgui*(key: string; modifiers: uint32): string =
  ## The canonical name of one zgui key press, or "" when there is none.
  var mods: KeyModifiers
  if (modifiers and ModCtrl) != 0: mods.incl kmodCtrl
  if (modifiers and ModAlt) != 0: mods.incl kmodAlt
  if (modifiers and ModMeta) != 0: mods.incl kmodMeta
  if DomNamedKeys.hasKey(key):
    if (modifiers and ModShift) != 0: mods.incl kmodShift
    return chordName(mods, DomNamedKeys[key])
  if key.len == 1 and key[0] >= ' ' and key[0] <= '~':
    # A printable key arrives already shifted (`G`, `{`); `chordName` folds
    # the shift into it.
    return chordName(mods, key)
  ""
