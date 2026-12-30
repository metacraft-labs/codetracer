## The code font CodeTracer reads from the system instead of shipping: SF Mono,
## from Terminal.app's own copy, on every macOS since 10.15 (Catalina).
##
## The one list of these files. `ui/code_font.nim` names them in the page's
## `@font-face` rules, and `index/page_policy.nim` lets the window load exactly
## them, although they lie outside the app: so neither can name a file the
## other does not know.

type SystemFontFace* = object
  weight*: int
  style*, file*, postScriptName*: string

const
  SystemFontPlatform* = "darwin"
    ## Node's `process.platform` where these files are.
  SystemFontFamily* = "SF Mono"
  SystemFontMimeType* = "font/otf"
  SystemFontFolder* = "/System/Applications/Utilities/Terminal.app/Contents/Resources/Fonts"
    ## In macOS's sealed system volume: no program and no recording writes there.
  SystemFontFaces* = [
    SystemFontFace(weight: 400, style: "normal", file: "SF-Mono-Regular.otf", postScriptName: "SFMono-Regular"),
    SystemFontFace(weight: 700, style: "normal", file: "SF-Mono-Bold.otf", postScriptName: "SFMono-Bold"),
    SystemFontFace(weight: 400, style: "italic", file: "SF-Mono-RegularItalic.otf", postScriptName: "SFMono-RegularItalic"),
    SystemFontFace(weight: 700, style: "italic", file: "SF-Mono-BoldItalic.otf", postScriptName: "SFMono-BoldItalic")]

func path*(face: SystemFontFace): string = SystemFontFolder & "/" & face.file

func isSystemFontFile*(resolvedPath, resourceType, platform: string): bool =
  ## Whether a request may read this file: one of the four, by its RESOLVED
  ## path, asked for as a font, on macOS.
  if platform != SystemFontPlatform or resourceType != "font": return false
  for face in SystemFontFaces:
    if resolvedPath == face.path: return true

func systemFontCss*(): string =
  ## The `@font-face` rules: the installed font first, then the file.
  for face in SystemFontFaces:
    result.add "@font-face { font-family: '" & SystemFontFamily & "'; font-weight: " &
      $face.weight & "; font-style: " & face.style & "; font-display: swap; src: local('" &
      face.postScriptName & "'), url('file://" & face.path & "') format('opentype'); }\n"
