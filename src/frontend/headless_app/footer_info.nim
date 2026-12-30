## headless_app/footer_info.nim — THE STATUS BAR'S FILE INFO, for the native
## front-ends.
##
## The desktop's status bar opens with the current file's language and
## encoding (`isonim_status_view`: `#file-info-status`, "Python | UTF-8";
## `ui/status.statusBaseModel` reads `toName(editor.lang)` and the editor's
## encoding, which is always UTF-8 — `utils.nim`), and only AFTER them come
## the bottom auto-hide labels (`#auto-hide-bottom-strip`), then the location
## on the right — measured on the real desktop
## (`plat49-panes-capture.spec.ts`: file info at x 10..327, the labels from
## 327). The terminal's status row and GPUI's footer keep that order, from
## this one answer: the language is `common_lang`'s name for the file's
## extension, the table the desktop's `fromPath` reads.

import std/strutils

from ../../common/lang import LangUnknown, toLangFromFilename, toName

const
  FooterEncoding* = "UTF-8"
    ## The editor's encoding on every front-end (`utils.nim`'s
    ## `encoding: "UTF-8"`).
  FooterInfoSeparator* = " | "
    ## The desktop's `.separate-bar` between language and encoding.

proc footerLanguageName*(path: string): string =
  ## The status bar's display language name for `path`: `common/lang`'s
  ## canonical name for recordable languages, with friendly display names for
  ## stylesheet, GPU shader, and web/config formats that the editor highlights
  ## even though `common/lang.Lang` only enumerates recordable languages.
  let lang = toLangFromFilename(path)
  if lang != LangUnknown:
    return toName(lang)
  var base = path
  for i in countdown(base.high, 0):
    if base[i] == '/' or base[i] == '\\':
      base = base[i + 1 .. ^1]
      break
  let dot = base.rfind('.')
  if dot <= 0 or dot == base.high:
    return toName(LangUnknown)
  case base[dot .. ^1].toLowerAscii()
  of ".css": "CSS"
  of ".scss": "SCSS"
  of ".less": "Less"
  of ".styl": "Stylus"
  of ".glsl", ".vert", ".frag", ".comp", ".geom", ".tesc", ".tese": "GLSL"
  of ".wgsl": "WGSL"
  of ".hlsl": "HLSL"
  of ".slang": "Slang"
  of ".shader": "Shader"
  of ".ts", ".tsx", ".mts", ".cts": "TypeScript"
  of ".json": "JSON"
  of ".yaml", ".yml": "YAML"
  of ".toml": "TOML"
  of ".md", ".markdown": "Markdown"
  of ".html", ".htm": "HTML"
  of ".xml", ".svg": "XML"
  else: toName(LangUnknown)

proc footerFileInfoParts*(path: string): seq[string] =
  ## The file info's parts for the file at `path`: its language's name and
  ## the encoding. Empty with no file (the desktop draws `_` placeholders
  ## there; a native footer draws nothing and the labels start the row).
  if path.strip.len == 0:
    return @[]
  @[footerLanguageName(path), FooterEncoding]

proc footerFileInfoText*(path: string): string =
  ## `Python | UTF-8`, or "" with no file.
  footerFileInfoParts(path).join(FooterInfoSeparator)
