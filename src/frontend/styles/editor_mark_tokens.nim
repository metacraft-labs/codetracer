## styles/editor_mark_tokens.nim — the colours and attributes of the editor's
## display marks on the native front ends, in ONE place.
##
## The desktop's Monaco draws three marks in its theme's own colours, which
## the design system has no tokens for yet: rendered whitespace
## (`editorWhitespace.foreground`), the occurrence highlight
## (`editor.wordHighlightBackground`) and the matching-bracket box
## (`editorBracketMatch.border`). Tokens for them are proposed to the design
## system's owner (`editor-theme/whitespace`, `editor-theme/wordHighlight`,
## `editor-theme/bracketMatch`). Until they exist, the terminal, GPUI and zgui
## draw the INTERIM choices below. When the tokens land, this file is the
## one that changes. It sits beside `contrast_floors.nim` as a constant every
## front end shares, outside the SDK, so a renderer's role table reads it
## without the facade.
##
## * Whitespace glyphs: the line-number grey, the nearest faint neutral.
## * Occurrences: an UNDERLINE in the text's own colour, with no ground, so
##   an occurrence can never be mistaken for a find match (which takes the
##   find-match ground).
## * The bracket pair: bold and underlined, in the line-number grey on the
##   window front ends' box border.

import ./generated/design_tokens

const
  WhitespaceMarkToken* = dtEditorThemeLineNumber
    ## Interim for `editor-theme/whitespace`.
  BracketMatchBorderToken* = dtEditorThemeLineNumber
    ## Interim for `editor-theme/bracketMatch` (a window front end's box).
  OccurrenceUnderlined* = true
    ## Interim for `editor-theme/wordHighlight`: an underline, no ground.
  BracketMatchBold* = true
  BracketMatchUnderlined* = true
