## viewmodels/editor_settings.nim — the editor's settings as ONE value, and
## the editing core's parameters derived from it.
##
## codetracer-pm `GUI/Editor-Configuration-Options.md` §2.2 and gap G20: the
## editor's options used to arrive through three channels — the configuration
## file's `editor:` block (word wrap), the native layout preferences
## (`word-separators`, `:set`), and literals at the desktop's call sites — and
## each front end turned them into core parameters its own way. This module
## is where a front end gets them instead: it builds an `EditorSettings` from
## the sources it has, and asks this module for the core's parameters
## (`columnPolicyOf`, `wrapSettingsOf`, `applyTo`, `scrollMarginOf`).
##
## WHAT IS A SETTING HERE AND WHAT IS NOT YET. Only what the user can already
## set is read from a source: the word-wrap keys of the `editor:` block
## (`word_wrap_setting`), `word-separators` (`layout_settings`, which every
## front end offers: the native ones as `:set word-separators` and the
## omnibox, the desktop in its command palette), and the options of a sourced
## Vim configuration that have a field here (`withVimOptions`). The other
## fields — tab size, continuation indent, the undo grouping window — are the
## core's parameters at the values every front end has run at; they are
## fields so that one place holds them, and so that becoming a user setting is
## a parse rule here rather than a change in each front end.
##
## ONE RESOLUTION, THEN PARAMETERS. Each source is laid over the value by one
## function here (`withLayoutSettings`, `withWordSeparators`,
## `withVimOptions`); a front end never assigns a field itself. A front end
## puts the result on a document with `applyTo` before every key or operation
## it hands the document, because a document can be opened before a setting
## changes and the core reads only what is on the document's state.
##
## Pure and testable as a headless core: no clock, no filesystem, no global.
## A default value builds with nothing (`defaultEditorSettings`), which is
## what StoryBook and the IsoNim Editor stories use. C and JavaScript
## backends.

import std/strutils

import ../editor/[editor_state, history, selection, word_classifier, wrap]
import ./word_wrap_setting
import ./layout_settings
from ../keymap/vim_import import VimOptionId, VimOptionValue

export WrapIndent

type
  EditorSettings* = object
    wordWrap*: WordWrapSetting
      ## `editor.wordWrap`, `editor.wordWrapColumn`,
      ## `editor.wordWrapPersistence` (Editor-Word-Wrap.md §4.1).
    wordSeparators*: string
      ## The characters that end a word for the pointer and the CUA word
      ## moves (Editor-Pane.md MC.3; `:set word-separators` natively).
    tabSize*: int
      ## Columns per tab stop: how a tab is DRAWN and measured, on every
      ## front end (Editor-Configuration-Options.md G1).
    indentUnit*: string
      ## What one level of indentation inserts.
    scrollMargin*: int
      ## Lines kept between the caret and the viewport's edges
      ## (`editing_core.followedViewportTop`).
    wrapIndent*: WrapIndent
      ## Where a wrapped line's continuation rows start.
    undoGroupDelayMs*: int64
      ## The undo grouping window (`history.groupDelayMs`).

const
  DefaultTabSize* = 4
    ## VS Code's, Sublime Text's and JetBrains' default, and the column
    ## policy the editing core has always measured by
    ## (`selection.DefaultColumnPolicy`).

func defaultEditorSettings*(): EditorSettings =
  EditorSettings(wordWrap: DefaultWordWrapSetting,
                 wordSeparators: UsualWordSeparators,
                 tabSize: DefaultTabSize,
                 indentUnit: DefaultIndentUnit,
                 scrollMargin: 0,
                 wrapIndent: wiNone,
                 undoGroupDelayMs: NewGroupDelayMs)

proc editorSettingsOfConfigText*(text: string;
                                 base = defaultEditorSettings()): tuple[
    settings: EditorSettings; problems: seq[string]] =
  ## `base` with the `editor:` block of a configuration file's text laid over
  ## it. The block's keys today are word wrap's.
  result.settings = base
  let (ww, problems) = wordWrapSettingOfConfigText(text)
  result.settings.wordWrap = ww
  result.problems = problems

func withWordSeparators*(s: EditorSettings;
                         separators: string): EditorSettings =
  ## `s` with `separators` as the characters that end a word. An empty value
  ## is no value — a source that does not name separators — and keeps the
  ## current ones: with none, every punctuation run would join its words.
  result = s
  if separators.len > 0:
    result.wordSeparators = separators

func withLayoutSettings*(s: EditorSettings;
                         layout: LayoutSettings): EditorSettings =
  ## `s` with the editor settings the layout preferences carry (the native
  ## front ends' `:set` and omnibox, the desktop's command palette).
  s.withWordSeparators(layout.wordSeparators)

# ---------------------------------------------------------------------------
# A sourced Vim configuration's options
# ---------------------------------------------------------------------------

const
  VimOptionsWithSetting* = {voShiftwidth, voExpandtab, voScrolloff}
    ## The options a Vim configuration sets (`vim_import.VimOptionId`) that
    ## have a field here which every front end already hands to the core: the
    ## indent unit (`applyTo`) and the scroll margin (`scrollMarginOf`). A
    ## sourced configuration reports every other recognised option as ignored
    ## (`vim_import.ignoredOptions`), by line, rather than as handled:
    ## `tabstop` until a tab's drawn width is a parameter every front end
    ## passes, and `wrap`, `number`, `relativenumber`, `ignorecase`,
    ## `smartcase` and `timeoutlen` until a setting here holds them.

  MaxIndentUnitColumns* = 256
    ## The widest indent unit a configuration can ask for. A safety bound far
    ## above any real indentation, so a mistyped `shiftwidth` cannot make
    ## every indent insert megabytes.

func indentColumnsOf(s: EditorSettings): int =
  ## How many columns the current indent unit spans: its length when it is
  ## spaces, a tab stop otherwise.
  if s.indentUnit.len > 0 and s.indentUnit.allCharsInSet({' '}):
    s.indentUnit.len
  else:
    max(1, s.tabSize)

func withVimOptions*(s: EditorSettings;
                     options: array[VimOptionId, VimOptionValue]):
                       EditorSettings =
  ## `s` with the options of a Vim configuration (`vim_import.VimImport.
  ## options`, carried by `editing_core.SourcedConfig.options`) that have a
  ## setting here (`VimOptionsWithSetting`). An option the configuration does
  ## not set leaves its setting as it was. Vim's meaning, from `:help`:
  ##
  ## * `scrolloff` — lines kept between the cursor and the window's edges —
  ##   is the scroll margin. Vim's `scrolloff=999`, a caret kept in the
  ##   middle, is what `editing_core.followedViewportTop` makes of any margin
  ##   wider than half the viewport.
  ## * `shiftwidth` — the columns one indent step spans — and `expandtab` —
  ##   spaces instead of a tab — make the indent unit, what one level of
  ##   indentation inserts (`>>`, Tab). `expandtab` makes it `shiftwidth`
  ##   spaces and `noexpandtab` one tab. `shiftwidth=0` means one tab stop, as
  ##   in Vim, at `tabSize`. With only `shiftwidth` given the unit keeps its
  ##   kind, so a tab unit stays a tab. Vim's `noexpandtab` with a
  ##   `shiftwidth` narrower than a tab stop fills a level with spaces until
  ##   it reaches one; an indent unit is one fixed string, and one tab is its
  ##   nearest form.
  ##
  ## https://vimhelp.org/options.txt.html#%27scrolloff%27,
  ## https://vimhelp.org/options.txt.html#%27shiftwidth%27,
  ## https://vimhelp.org/options.txt.html#%27expandtab%27
  result = s
  let scrolloff = options[voScrolloff]
  if scrolloff.given:
    result.scrollMargin = max(0, scrolloff.number)
  let shiftwidth = options[voShiftwidth]
  let expandtab = options[voExpandtab]
  if shiftwidth.given or expandtab.given:
    let tabs = if expandtab.given: not expandtab.boolean
               else: s.indentUnit == "\t"
    if tabs:
      result.indentUnit = "\t"
    else:
      let columns =
        if shiftwidth.given and shiftwidth.number > 0: shiftwidth.number
        elif shiftwidth.given and shiftwidth.number == 0: max(1, s.tabSize)
        else: indentColumnsOf(s)
      result.indentUnit = spaces(min(columns, MaxIndentUnitColumns))

# ---------------------------------------------------------------------------
# The core's parameters
# ---------------------------------------------------------------------------

func columnPolicyOf*(s: EditorSettings;
                     ambiguous = DefaultColumnPolicy.ambiguous): ColumnPolicy =
  ## The column policy every motion measures and every front end draws by.
  ColumnPolicy(tabSize: s.tabSize, ambiguous: ambiguous)

func wrapSettingsOf*(s: EditorSettings; columns: int;
                     ambiguous = DefaultColumnPolicy.ambiguous): WrapSettings =
  ## The editing core's wrap settings at `columns` view columns (0 = no
  ## wrap): word breaks, as `word_wrap_setting.wrapSettingsFor`, plus the
  ## continuation indent.
  result = wrapSettingsFor(columns, s.columnPolicyOf(ambiguous))
  result.wrapIndent = s.wrapIndent

func scrollMarginOf*(s: EditorSettings): int = max(0, s.scrollMargin)

proc applyTo*(s: EditorSettings; st: var EditorState) =
  ## Put the settings that live on a document's state onto `st`: the indent
  ## unit, the word separators and the undo grouping window. A front end calls
  ## it before each key, operation or pointer gesture it hands a document, so
  ## the document runs at the settings in force at that moment.
  st.indentUnit = s.indentUnit
  st.wordSeparators = s.wordSeparators
  st.history.groupDelayMs = s.undoGroupDelayMs
