## Where the design system's fonts are looked for, by the GPUI front-end
## (`frontend/gpui/design_fonts`) and the rich-document renderer
## (`rich_html/truetype_raster`). Every folder is named by its full path.

import std/os
when defined(ctCheckoutFonts):
  import std/strutils

const FontDirEnv* = "CODETRACER_FONT_DIR"

var warned = false

proc configuredFontDir*(): string =
  ## `$CODETRACER_FONT_DIR`, or "" when it is not set. A relative value is
  ## ignored, with one warning: it would name another folder in every working
  ## directory.
  result = getEnv(FontDirEnv)
  if result.len > 0 and not result.isAbsolute:
    if not warned:
      warned = true
      stderr.writeLine "codetracer: " & FontDirEnv & "=" & result &
        " is ignored: it has to be a full path"
    result = ""

proc programFolder*(): string =
  ## The folder of the running program, or "" when its full path is not known.
  result = getAppDir()
  if not result.isAbsolute: result = ""

proc designFontCandidates*(file: string): seq[string] =
  ## Where the GPUI front-end looks for `file`, in order: the configured folder
  ## (flat), then `<exe dir>/../share/codetracer/fonts`, where a package installs
  ## it. A program built with `-d:ctCheckoutFonts`, as the development recipes
  ## do, then looks in the checkout it was built from; a package's build does
  ## not set that.
  let dir = configuredFontDir()
  if dir.len > 0: result.add dir / file
  let own = programFolder()
  if own.len > 0:
    result.add own.parentDir / "share" / "codetracer" / "fonts" / file
  when defined(ctCheckoutFonts):
    const checkoutFonts = currentSourcePath().parentDir.parentDir.parentDir /
      "libs" / "codetracer-design-system" / "SpaceGrotesk_Complete" / "Fonts"
    let sub = if file.startsWith("SpaceMono"): "Space_Mono" else: "SpaceGrotesk_OTF"
    result.add checkoutFonts / sub / file
