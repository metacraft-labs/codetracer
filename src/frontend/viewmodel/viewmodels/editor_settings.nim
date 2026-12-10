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
## (`word_wrap_setting`) and `word-separators` (`layout_settings`). The other
## fields — tab size, indent unit, scroll margin, continuation indent, the
## undo grouping window — are the core's parameters at the values every front
## end has run at; they are fields so that one place holds them, and so that
## becoming a user setting is a parse rule here rather than a change in each
## front end.
##
## Pure and testable as a headless core: no clock, no filesystem, no global.
## A default value builds with nothing (`defaultEditorSettings`), which is
## what StoryBook and the IsoNim Editor stories use. C and JavaScript
## backends.

import ../editor/[editor_state, history, selection, word_classifier, wrap]
import ./word_wrap_setting
import ./layout_settings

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

  # CODETRACER'S OWN VALUES, NOT THE CORE'S. The editing core keeps a named
  # default for each of these (`editor_state.DefaultIndentUnit`,
  # `history.NewGroupDelayMs`) only as a convenience for a caller with no
  # opinion. CodeTracer has one, so it states it here and passes it in
  # (`editing_core.initEditingDocument`, `applyTo`): a change to a core
  # default must not move what CodeTracer does. The values are what every
  # front end has run at.

  DefaultEditorIndentUnit* = "    "
    ## What one level of indentation inserts: four spaces, the unit that
    ## matches `DefaultTabSize` and Monaco's `insertSpaces` default.

  DefaultUndoGroupDelayMs* = 500'i64
    ## The undo grouping window: two typed or deleted characters closer
    ## together than this are one undo step (CodeMirror's `newGroupDelay`).
    ## A value CodeTracer passes to the core, not a user setting.

func defaultEditorSettings*(): EditorSettings =
  EditorSettings(wordWrap: DefaultWordWrapSetting,
                 wordSeparators: UsualWordSeparators,
                 tabSize: DefaultTabSize,
                 indentUnit: DefaultEditorIndentUnit,
                 scrollMargin: 0,
                 wrapIndent: wiNone,
                 undoGroupDelayMs: DefaultUndoGroupDelayMs)

proc editorSettingsOfConfigText*(text: string;
                                 base = defaultEditorSettings()): tuple[
    settings: EditorSettings; problems: seq[string]] =
  ## `base` with the `editor:` block of a configuration file's text laid over
  ## it. The block's keys today are word wrap's.
  result.settings = base
  let (ww, problems) = wordWrapSettingOfConfigText(text)
  result.settings.wordWrap = ww
  result.problems = problems

func withLayoutSettings*(s: EditorSettings;
                         layout: LayoutSettings): EditorSettings =
  ## `s` with the editor settings the native layout preferences carry.
  result = s
  if layout.wordSeparators.len > 0:
    result.wordSeparators = layout.wordSeparators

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

func historyConfigOf*(s: EditorSettings): HistoryConfig =
  ## The editing core's history config: the undo grouping window.
  HistoryConfig(groupDelayMs: s.undoGroupDelayMs)

proc applyTo*(s: EditorSettings; st: var EditorState) =
  ## Put the settings that live on a document's state onto `st`: the indent
  ## unit, the word separators and the undo grouping window.
  ## `editing_core.initEditingDocument` opens a document at the indent unit
  ## and the window of the settings it is given; this puts a settings value
  ## on a state that already exists, as when a setting changes.
  st.indentUnit = s.indentUnit
  st.wordSeparators = s.wordSeparators
  st.history.groupDelayMs = s.historyConfigOf.groupDelayMs
