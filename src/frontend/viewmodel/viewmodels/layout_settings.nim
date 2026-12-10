## viewmodels/layout_settings.nim — PLAT-51 deliverables 9 and 11: the
## LAYOUT PREFERENCES the native front-ends share, as values.
##
##   * `focus-highlight` (Native-Front-End-Parity.md §2): whether the focused
##     pane's tab strip takes the focus colour and its ring is drawn;
##   * `live-resize` (Layout-ViewModel §4.3a): whether dragging a divider
##     reflows the panes at every pointer position (the default) or draws a
##     guide and reflows on release;
##   * `overflow-markers` (PLAT-70, Horizontal-Overflow.md §4.6): whether a
##     text pane's rows cut by its horizontal view show `‹` / `›`. On by
##     default in the terminal, off in GPUI (OQ-H1) — the one setting whose
##     default is the front-end's (`defaultLayoutSettings(overflowMarkers)`);
##   * the scrollbar options (PLAT-70 Part H, Scrollbar-Scrubbers.md §7.1):
##     `scrollbar-thickness` (hairline | thin | thick | full),
##     `scrollbar-fade`, `scrollbar-track`, `scrollbar-click` (jump | page)
##     and `modern-unicode`;
##   * the TERMINAL settings (PLAT-71, CodeTracer-TUI-Terminal-Adaptation.md
##     §5.3): `glyphs` (auto | ascii | basic | extended), `modern-unicode`
##     (off | on | auto — it governs ALL chrome, not only the scrollbars,
##     OQ-T9), `ambiguous-width` (auto | narrow | wide), `colors` (auto |
##     truecolor | 256 | 16 | mono), `terminal-probe` (on | off),
##     `reduce-motion` (auto | on | off), `screen-reader` (auto | on | off,
##     PLAT-72), `terminal-hints` (on | off) and `clipboard-osc52` (auto |
##     on | off: whether a copy is also written to the terminal's clipboard
##     with OSC 52, §8 — writes only; a paste never asks the terminal).
##     They are the TERMINAL's (`isTerminalSetting`): the window front-end
##     draws with real fonts and offers none of them. Any of them may be
##     scoped to one terminal by a `[terminal "<glob>"]` section of the
##     remembered file (`ScopedSettings`, OQ-T6).
##   * the editor pointer's (Editor-Pane.md MC.1, MC.3):
##     `multi-click-interval`, in milliseconds, and `word-separators`, the
##     characters that end a word under a double click. They take any value
##     of their kind, not a word from a list, so `settingValues` is what the
##     omnibox offers and `parseValue` is what is accepted.
##
## A setting is on / off, or takes one of a list of VALUES
## (`settingValues`); every text form — the flag, the `:set` line, the
## omnibox target and the remembered `name=value` line — carries the value's
## word, so the two kinds share one parser.
##
## Each is decided three ways, in increasing order of reach: a CLI flag
## (`--focus-highlight=on|off`, `--live-resize=on|off`) for one session; a
## command (`:set focus-highlight off`, the same through the omnibox's
## commands) that also REMEMBERS the choice; and the remembered preference,
## read at start-up (`host/layout_preferences.nim`, beside each product's
## remembered layout). The flag beats the preference for its session.
##
## Pure: the terminal and the GPUI window parse the same words and offer the
## same omnibox commands. C and JavaScript backends.

import std/strutils

import ../editor/word_classifier
import ../input/click_counter
import ./scrollbar_interaction

export scrollbar_interaction

type
  LayoutSetting* = enum
    lsFocusHighlight = "focus-highlight"
    lsLiveResize = "live-resize"
    lsOverflowMarkers = "overflow-markers"
    lsScrollbarThickness = "scrollbar-thickness"
    lsScrollbarFade = "scrollbar-fade"
    lsScrollbarTrack = "scrollbar-track"
    lsScrollbarClick = "scrollbar-click"
    lsModernUnicode = "modern-unicode"
    lsGlyphs = "glyphs"
    lsAmbiguousWidth = "ambiguous-width"
    lsColors = "colors"
    lsTerminalProbe = "terminal-probe"
    lsReduceMotion = "reduce-motion"
    lsPointerShapes = "pointer-shapes"
    lsScreenReader = "screen-reader"
    lsTerminalHints = "terminal-hints"
    lsClipboardOsc52 = "clipboard-osc52"
      ## Terminal-Adaptation §5.3 / §8: whether a copy is also written to the
      ## terminal's clipboard with OSC 52. `auto` is §8's rule (the
      ## terminal's identity, or tmux's `set-clipboard`); `on` and `off`
      ## override it. It governs WRITES only: a paste takes the in-app
      ## register and never asks the terminal for its clipboard.
    lsMultiClickInterval = "multi-click-interval"
    lsWordSeparators = "word-separators"
    lsResizeStep = "resize-step"
      ## Layout-Gestures §5.5 (D11): a keyboard resize step, percent of the
      ## container, 1–50, default 5.
    lsModifierDrag = "modifier-drag"
      ## §5.5 (D5): modifier + drag in a pane's body moves it (as a tab
      ## drag), modifier + right-drag resizes; off by default.
    lsTabStripWheel = "tab-strip-wheel"
      ## §5.5 (D10): the wheel over a tab strip steps the tabs; off by
      ## default.

  TerminalSettingWords* = object
    ## The terminal settings' value words (PLAT-71). `modern-unicode` lives
    ## here as a WORD (`off`, `on`, `auto`): what it resolves to on a given
    ## terminal is the capability profile's decision, which then sets
    ## `ScrollbarOptions.modernUnicode`.
    glyphs*: string
    modernUnicode*: string
    ambiguousWidth*: string
    colors*: string
    terminalProbe*: string
    reduceMotion*: string
    pointerShapes*: string
    screenReader*: string
      ## PLAT-72 (Terminal-Adaptation §9.4 SR-D1): `auto`, `on`, `off`.
    terminalHints*: string
    clipboardOsc52*: string
      ## §5.3 / §8: `auto`, `on`, `off`.

  ScopedSettings* = object
    ## A `[terminal "<glob>"]` section: the settings it scopes to the
    ## terminals whose identity matches `glob`.
    glob*: string
    values*: seq[(LayoutSetting, string)]

  LayoutSettings* = object
    focusHighlight*: bool
    liveResize*: bool
    overflowMarkers*: bool
    scrollbars*: ScrollbarOptions
    terminal*: TerminalSettingWords
    scoped*: seq[ScopedSettings]
    multiClickIntervalMs*: int
    wordSeparators*: string
    resizeStepPercent*: int
    modifierDrag*: bool
    tabStripWheel*: bool

  SettingOverride* = enum
    ## A CLI flag's answer for one setting. The zero value is "not given".
    soUnset = "unset"
    soOn = "on"
    soOff = "off"

  SetLine* = object
    ## `:set <name> <value>`, parsed.
    isSet*: bool
      ## The line is a `set` command at all.
    ok*: bool
    setting*: LayoutSetting
    value*: string
      ## The value's word (`on`, `off`, `thick` …).
    on*: bool
      ## An on / off setting's value, as a bool.
    message*: string
      ## Why it was refused, or what it reports when it only asked.

const
  LayoutSettingCommandPrefix* = "layoutSetting:"
    ## The omnibox entries' target prefix: `layoutSetting:<name>:<on|off>`.
  LayoutSettingTogglePrefix* = "layoutSettingToggle:"
    ## A palette entry that FLIPS a setting: `layoutSettingToggle:<name>`
    ## (**View: Toggle Overflow Markers**).
  ToggleOverflowMarkersLabel* = "View: Toggle Overflow Markers"
    ## Horizontal-Overflow.md §4.6's palette entry.
  TogglePointerShapesLabel* = "View: Toggle Pointer Shapes"
    ## Pointer-Affordances.md §5.6's palette entry.

const
  MaxMultiClickIntervalMs* = 5000
  DefaultResizeStep* = 5
    ## D11: 5% of the container.
  MaxResizeStep* = 50

const
  DefaultTerminalSettingWords* = TerminalSettingWords(
    glyphs: "auto", modernUnicode: "off", ambiguousWidth: "auto",
    colors: "auto", terminalProbe: "on", reduceMotion: "auto",
    pointerShapes: "auto", screenReader: "auto",
    terminalHints: "on", clipboardOsc52: "auto")
    ## §5.3's defaults. `modern-unicode` is `off` (the user's decision).

func defaultLayoutSettings*(overflowMarkers = true): LayoutSettings =
  ## The highlight shows, the divider reflows live; the overflow markers are
  ## the front-end's default (on in the terminal, off in GPUI — OQ-H1).
  LayoutSettings(focusHighlight: true, liveResize: true,
                 overflowMarkers: overflowMarkers,
                 scrollbars: DefaultScrollbarOptions,
                 terminal: DefaultTerminalSettingWords,
                 multiClickIntervalMs: DefaultMultiClickIntervalMs,
                 wordSeparators: UsualWordSeparators,
                 resizeStepPercent: DefaultResizeStep,
                 modifierDrag: false, tabStripWheel: false)

func isTerminalSetting*(which: LayoutSetting): bool =
  ## PLAT-71: a setting only the terminal front-end has (§5.3).
  which in {lsModernUnicode, lsGlyphs, lsAmbiguousWidth, lsColors,
            lsTerminalProbe, lsReduceMotion, lsPointerShapes, lsScreenReader,
            lsTerminalHints, lsClipboardOsc52}

func isOnOff*(which: LayoutSetting): bool =
  ## Whether the setting is on / off (else it takes `settingValues`).
  which notin {lsScrollbarThickness, lsScrollbarClick, lsModernUnicode,
               lsGlyphs, lsAmbiguousWidth, lsColors, lsReduceMotion,
               lsPointerShapes, lsScreenReader, lsClipboardOsc52,
               lsMultiClickInterval, lsWordSeparators, lsResizeStep}

func settingValues*(which: LayoutSetting): seq[string] =
  ## The words the setting takes, in the order the omnibox lists them.
  case which
  of lsScrollbarThickness:
    for t in BarThickness: result.add $t
  of lsScrollbarClick:
    for r in TrackClickRule: result.add $r
  of lsModernUnicode: result = @["off", "on", "auto"]
  of lsGlyphs: result = @["auto", "ascii", "basic", "extended"]
  of lsAmbiguousWidth: result = @["auto", "narrow", "wide"]
  of lsColors: result = @["auto", "truecolor", "256", "16", "mono"]
  of lsReduceMotion: result = @["auto", "on", "off"]
  of lsPointerShapes: result = @["auto", "on", "off"]
  of lsScreenReader: result = @["auto", "on", "off"]
  of lsClipboardOsc52: result = @["auto", "on", "off"]
  of lsMultiClickInterval: result = @["300", "400", "500", "600"]
  of lsResizeStep: result = @["5", "10", "20"]
  of lsWordSeparators:
    # The default, and the default with `-` a word character (kebab-case names).
    result = @[UsualWordSeparators, UsualWordSeparators.replace("-", "")]
  else: result = @["on", "off"]

func valuesText(which: LayoutSetting): string =
  if which == lsMultiClickInterval:
    return "a time in milliseconds, 1 to " & $MaxMultiClickIntervalMs
  if which == lsResizeStep:
    return "a percent of the container, 1 to " & $MaxResizeStep
  if which == lsWordSeparators:
    return "the characters that separate words, with no spaces"
  let v = settingValues(which)
  if v.len == 2: v[0] & " or " & v[1]
  else: v[0 ..< v.len - 1].join(", ") & " or " & v[^1]

func settingNames*(): string =
  var parts: seq[string] = @[]
  for s in LayoutSetting:
    parts.add $s
  parts.join(", ")

func parseSettingName*(word: string): tuple[ok: bool; setting: LayoutSetting] =
  for s in LayoutSetting:
    if $s == word.strip.toLowerAscii:
      return (true, s)
  (false, lsFocusHighlight)

func parseOnOff*(word: string): tuple[ok: bool; on: bool] =
  case word.strip.toLowerAscii
  of "on", "true", "yes", "1": (true, true)
  of "off", "false", "no", "0": (true, false)
  else: (false, false)

func parseValue*(which: LayoutSetting; word: string):
    tuple[ok: bool; value: string] =
  ## A word for `which`, as its canonical value word.
  if which.isOnOff:
    let (ok, on) = parseOnOff(word)
    return (ok, (if on: "on" else: "off"))
  if which == lsWordSeparators:
    let w = word.strip
    return (w.len > 0, w)
  if which == lsResizeStep:
    try:
      let pct = parseInt(word.strip)
      if pct >= 1 and pct <= MaxResizeStep:
        return (true, $pct)
    except ValueError:
      discard
    return (false, "")
  if which == lsMultiClickInterval:
    try:
      let ms = parseInt(word.strip)
      if ms >= 1 and ms <= MaxMultiClickIntervalMs:
        return (true, $ms)
    except ValueError:
      discard
    return (false, "")
  let w = word.strip.toLowerAscii
  for v in settingValues(which):
    if v == w:
      return (true, v)
  (false, "")

func onOffWord(on: bool): string = (if on: "on" else: "off")

func valueText*(s: LayoutSettings; which: LayoutSetting): string =
  ## The setting's current value, as its word.
  case which
  of lsFocusHighlight: onOffWord(s.focusHighlight)
  of lsLiveResize: onOffWord(s.liveResize)
  of lsOverflowMarkers: onOffWord(s.overflowMarkers)
  of lsScrollbarThickness: $s.scrollbars.thickness
  of lsScrollbarFade: onOffWord(s.scrollbars.fade)
  of lsScrollbarTrack: onOffWord(s.scrollbars.track)
  of lsScrollbarClick: $s.scrollbars.click
  of lsModernUnicode: s.terminal.modernUnicode
  of lsGlyphs: s.terminal.glyphs
  of lsAmbiguousWidth: s.terminal.ambiguousWidth
  of lsColors: s.terminal.colors
  of lsTerminalProbe: s.terminal.terminalProbe
  of lsReduceMotion: s.terminal.reduceMotion
  of lsPointerShapes: s.terminal.pointerShapes
  of lsScreenReader: s.terminal.screenReader
  of lsTerminalHints: s.terminal.terminalHints
  of lsClipboardOsc52: s.terminal.clipboardOsc52
  of lsMultiClickInterval: $s.multiClickIntervalMs
  of lsWordSeparators: s.wordSeparators
  of lsResizeStep: $s.resizeStepPercent
  of lsModifierDrag: onOffWord(s.modifierDrag)
  of lsTabStripWheel: onOffWord(s.tabStripWheel)

proc assignValue*(s: var LayoutSettings; which: LayoutSetting;
                  value: string): bool =
  ## Set `which` from a value word; false (and nothing changed) when the word
  ## is not one of its values.
  let (ok, v) = parseValue(which, value)
  if not ok:
    return false
  let on = v == "on"
  case which
  of lsFocusHighlight: s.focusHighlight = on
  of lsLiveResize: s.liveResize = on
  of lsOverflowMarkers: s.overflowMarkers = on
  of lsScrollbarFade: s.scrollbars.fade = on
  of lsScrollbarTrack: s.scrollbars.track = on
  of lsModernUnicode:
    s.terminal.modernUnicode = v
    # On an extended, narrow terminal `on` is what it resolves to; the
    # terminal front-end re-decides it from its profile (`auto` too).
    s.scrollbars.modernUnicode = v == "on"
  of lsGlyphs: s.terminal.glyphs = v
  of lsAmbiguousWidth: s.terminal.ambiguousWidth = v
  of lsColors: s.terminal.colors = v
  of lsTerminalProbe: s.terminal.terminalProbe = v
  of lsReduceMotion: s.terminal.reduceMotion = v
  of lsPointerShapes: s.terminal.pointerShapes = v
  of lsScreenReader: s.terminal.screenReader = v
  of lsTerminalHints: s.terminal.terminalHints = v
  of lsClipboardOsc52: s.terminal.clipboardOsc52 = v
  of lsMultiClickInterval: s.multiClickIntervalMs = parseInt(v)
  of lsWordSeparators: s.wordSeparators = v
  of lsResizeStep: s.resizeStepPercent = parseInt(v)
  of lsModifierDrag: s.modifierDrag = on
  of lsTabStripWheel: s.tabStripWheel = on
  of lsScrollbarThickness:
    for t in BarThickness:
      if $t == v: s.scrollbars.thickness = t
  of lsScrollbarClick:
    for r in TrackClickRule:
      if $r == v: s.scrollbars.click = r
  true

func valueOf*(s: LayoutSettings; which: LayoutSetting): bool =
  ## An on / off setting's value.
  s.valueText(which) == "on"

proc assign*(s: var LayoutSettings; which: LayoutSetting; on: bool) =
  ## Set an on / off setting.
  discard s.assignValue(which, onOffWord(on))

func describe*(which: LayoutSetting; value: string): string =
  $which & " " & value

func describe*(which: LayoutSetting; on: bool): string =
  describe(which, onOffWord(on))

func parseSetLine*(line: string): SetLine =
  ## `set focus-highlight off` (with or without the leading `:`). A line that
  ## is not a `set` command answers `isSet: false`; one that is, but names an
  ## unknown setting or value, is refused by name.
  var text = line.strip
  if text.startsWith(":"):
    text = text[1 .. ^1].strip
  var words = text.splitWhitespace()
  # `:set multi-click-interval=600` is the same line as with a space.
  if words.len == 2 and words[0] == "set":
    let eq = words[1].find('=')
    if eq > 0:
      words = @["set", words[1][0 ..< eq], words[1][eq + 1 .. ^1]]
  if words.len == 0 or words[0] != "set":
    return SetLine(isSet: false)
  result = SetLine(isSet: true)
  if words.len < 2:
    result.message = ":set needs a setting (" & settingNames() & ")"
    return
  let (known, which) = parseSettingName(words[1])
  if not known:
    result.message = "unknown setting '" & words[1] & "'; the settings are " &
                     settingNames()
    return
  result.setting = which
  if words.len < 3:
    result.message = ":set " & $which & " needs " & valuesText(which)
    return
  let (okValue, value) = parseValue(which, words[2])
  if not okValue:
    result.message = "unknown value '" & words[2] & "' for " & $which &
                     "; use " & valuesText(which)
    return
  result.ok = true
  result.value = value
  result.on = value == "on"

func parseSettingFlag*(arg: string): tuple[isFlag, ok: bool;
                                           setting: LayoutSetting;
                                           value: SettingOverride;
                                           word: string;
                                           message: string] =
  ## `--focus-highlight=on|off`, `--scrollbar-thickness=thin` … `value` is an
  ## on / off setting's answer (`soOn` for any value of a valued one); `word`
  ## the value's word for every setting.
  for which in LayoutSetting:
    let prefix = "--" & $which & "="
    if arg == "--" & $which:
      var choices: seq[string] = @[]
      for v in settingValues(which): choices.add "=" & v
      return (true, false, which, soUnset, "",
              "'" & arg & "' needs a value: " &
                choices[0 ..< choices.len - 1].join(", ") & " or " &
                choices[^1])
    if arg.startsWith(prefix):
      let (ok, value) = parseValue(which, arg[prefix.len .. ^1])
      if not ok:
        return (true, false, which, soUnset, "",
                "'" & arg & "': " & $which & " takes " & valuesText(which))
      let o = if which.isOnOff and value == "off": soOff else: soOn
      return (true, true, which, o, value, "")
  (false, false, lsFocusHighlight, soUnset, "", "")

proc applyOverride*(s: var LayoutSettings; which: LayoutSetting;
                    o: SettingOverride) =
  case o
  of soUnset: discard
  of soOn: s.assign(which, true)
  of soOff: s.assign(which, false)

proc applyOverride*(s: var LayoutSettings; which: LayoutSetting;
                    word: string) =
  ## A flag's value word for any setting; "" leaves it.
  if word.len > 0:
    discard s.assignValue(which, word)

func encodeLayoutSettings*(s: LayoutSettings): string =
  ## The remembered preference's text: one `name=value` line per setting,
  ## then each `[terminal "<glob>"]` section with the settings it scopes.
  for which in LayoutSetting:
    result.add $which & "=" & s.valueText(which) & "\n"
  for scope in s.scoped:
    if scope.values.len == 0:
      continue
    result.add "[terminal \"" & scope.glob & "\"]\n"
    for (which, value) in scope.values:
      result.add $which & "=" & value & "\n"

func parseSectionHeader*(line: string): tuple[ok: bool; glob: string] =
  ## `[terminal "kitty*"]` -> `(true, "kitty*")`.
  let l = line.strip
  const prefix = "[terminal \""
  if l.startsWith(prefix) and l.endsWith("\"]") and
     l.len > prefix.len + 2:
    return (true, l[prefix.len ..< l.len - 2])
  (false, "")

proc setScoped*(s: var LayoutSettings; glob: string; which: LayoutSetting;
                value: string): bool =
  ## Remember `which = value` for the terminals `glob` matches (a
  ## `[terminal "<glob>"]` section). Only a terminal setting can be scoped.
  if not which.isTerminalSetting:
    return false
  let (ok, v) = parseValue(which, value)
  if not ok:
    return false
  for scope in s.scoped.mitems:
    if scope.glob == glob:
      for entry in scope.values.mitems:
        if entry[0] == which:
          entry[1] = v
          return true
      scope.values.add (which, v)
      return true
  s.scoped.add ScopedSettings(glob: glob, values: @[(which, v)])
  true

func decodeLayoutSettings*(text: string; defaults = defaultLayoutSettings()):
    tuple[ok: bool; settings: LayoutSettings; message: string] =
  ## The remembered preference, read back. Lines it does not know are
  ## refused by name (never silently dropped); a setting it does not mention
  ## keeps the default.
  result = (true, defaults, "")
  var section = ""
  for raw in text.splitLines():
    let line = raw.strip
    if line.len == 0 or line.startsWith("#"):
      continue
    if line.startsWith("["):
      let (isHeader, glob) = parseSectionHeader(line)
      if not isHeader:
        return (false, defaults, "not a section header: '" & line & "'")
      section = glob
      continue
    let at = line.find('=')
    if at < 0:
      return (false, defaults, "not a setting line: '" & line & "'")
    let (known, which) = parseSettingName(line[0 ..< at])
    if section.len > 0:
      if not known or not result.settings.setScoped(section, which,
                                                    line[at + 1 .. ^1]):
        return (false, defaults, "not a terminal setting in [terminal \"" &
                section & "\"]: '" & line & "'")
      continue
    if not known or not result.settings.assignValue(which, line[at + 1 .. ^1]):
      return (false, defaults,
              "unknown stored setting '" & line & "'")

func settingCommandTarget*(which: LayoutSetting; value: string): string =
  LayoutSettingCommandPrefix & $which & ":" & value

func settingCommandTarget*(which: LayoutSetting; on: bool): string =
  settingCommandTarget(which, onOffWord(on))

func parseSettingCommandTarget*(target: string): tuple[ok: bool;
                                                      setting: LayoutSetting;
                                                      on: bool;
                                                      value: string] =
  ## `layoutSetting:<name>:<value>` -> its parts.
  if not target.startsWith(LayoutSettingCommandPrefix):
    return (false, lsFocusHighlight, false, "")
  # The value's own `:` stays with it (`word-separators` holds one).
  let rest = target[LayoutSettingCommandPrefix.len .. ^1].split(':', 1)
  if rest.len != 2:
    return (false, lsFocusHighlight, false, "")
  let (known, which) = parseSettingName(rest[0])
  if not known:
    return (false, lsFocusHighlight, false, "")
  let (okValue, value) = parseValue(which, rest[1])
  if not okValue:
    return (false, lsFocusHighlight, false, "")
  (true, which, value == "on", value)

func settingCommandLabel*(which: LayoutSetting; value: string): string =
  ## What the omnibox lists: `Focus highlight: off`, `Scrollbar thickness:
  ## thin`.
  let name = case which
    of lsFocusHighlight: "Focus highlight"
    of lsLiveResize: "Live resize"
    of lsOverflowMarkers: "Overflow markers"
    of lsScrollbarThickness: "Scrollbar thickness"
    of lsScrollbarFade: "Scrollbar fade"
    of lsScrollbarTrack: "Scrollbar track"
    of lsScrollbarClick: "Scrollbar click"
    of lsModernUnicode: "Modern Unicode glyphs"
    of lsGlyphs: "Terminal glyphs"
    of lsAmbiguousWidth: "Ambiguous-width characters"
    of lsColors: "Terminal colours"
    of lsTerminalProbe: "Terminal probe"
    of lsReduceMotion: "Reduce motion"
    of lsPointerShapes: "Pointer shapes"
    of lsScreenReader: "Screen reader"
    of lsTerminalHints: "Terminal hints"
    of lsClipboardOsc52: "Terminal clipboard (OSC 52)"
    of lsMultiClickInterval: "Multi-click interval"
    of lsWordSeparators: "Word separators"
    # The layout gestures' settings (Layout-Gestures §5.5); their omnibox
    # labels were approved on 2026-12-07.
    of lsResizeStep: "Resize step"
    of lsModifierDrag: "Modifier drag"
    of lsTabStripWheel: "Tab strip wheel"
  name & ": " & value

func settingCommandLabel*(which: LayoutSetting; on: bool): string =
  settingCommandLabel(which, onOffWord(on))

func settingToggleTarget*(which: LayoutSetting): string =
  LayoutSettingTogglePrefix & $which

func parseSettingToggleTarget*(target: string): tuple[ok: bool;
                                                     setting: LayoutSetting] =
  ## `layoutSettingToggle:<name>` -> the setting it flips.
  if not target.startsWith(LayoutSettingTogglePrefix):
    return (false, lsFocusHighlight)
  parseSettingName(target[LayoutSettingTogglePrefix.len .. ^1])

const
  DesktopLayoutSettings* = {lsResizeStep}
    ## The settings the desktop/web front end offers (Layout-Gestures §5.5):
    ## the ones whose behaviour it has. It keeps them in the browser's
    ## storage, as it keeps the base keymap (`ui/layout_preference.nim`).

func storedLayoutSettings*(text: string;
                           defaults = defaultLayoutSettings()): LayoutSettings =
  ## The settings a remembered text holds, or `defaults` when there is none
  ## or it cannot be read: a lost or unreadable preference returns the user
  ## to the defaults, never to a half-read set.
  if text.len == 0:
    return defaults
  let decoded = decodeLayoutSettings(text, defaults)
  if decoded.ok: decoded.settings else: defaults

func desktopSettingChoices*(): seq[tuple[setting: LayoutSetting;
                                         value, label: string]] =
  ## One palette entry per offered value of each desktop setting, labelled
  ## as the native front ends' omnibox labels it (`Resize step: 10`).
  for which in DesktopLayoutSettings:
    for value in settingValues(which):
      result.add (which, value, settingCommandLabel(which, value))
