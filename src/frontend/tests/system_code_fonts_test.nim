## The one file rule outside the app: SF Mono's four files, on macOS, as fonts.
## Pure cases, the platform given, so they run on every host.

import std/[strutils, unittest]
import ../lib/system_code_fonts

const Files = ["SF-Mono-Regular.otf", "SF-Mono-Bold.otf", "SF-Mono-RegularItalic.otf", "SF-Mono-BoldItalic.otf"]
const Folder = "/System/Applications/Utilities/Terminal.app/Contents/Resources/Fonts/"

suite "SF Mono from the system":
  test "the four files load as fonts on macOS":
    for f in Files: check isSystemFontFile(Folder & f, "font", "darwin")

  test "the same four are refused on Linux and Windows":
    for f in Files:
      for platform in ["linux", "win32", ""]: check not isSystemFontFile(Folder & f, "font", platform)

  test "the same four are refused as anything but a font":
    for f in Files:
      for kind in ["script", "subFrame", "mainFrame", "stylesheet", "image", "xhr", "media", "object", "other", ""]:
        check not isSystemFontFile(Folder & f, kind, "darwin")

  test "another file of that folder, and a path that is not resolved, are refused":
    for path in [Folder & "SF-Mono-Light.otf", Folder & "x.js", Folder, Folder[0 .. ^2],
                 Folder & "../Fonts/SF-Mono-Regular.otf", Folder & "../../../../Other.app/SF-Mono-Regular.otf",
                 "/private" & Folder & "SF-Mono-Regular.otf", "/tmp/SF-Mono-Regular.otf",
                 Folder & "SF-Mono-Regular.otf/x", Folder & "sf-mono-regular.otf", ""]:
      check not isSystemFontFile(path, "font", "darwin")

  test "the page names exactly the files the rule allows":
    let css = systemFontCss()
    check css.count("url('") == Files.len
    for f in Files: check css.count("url('file://" & Folder & f & "')") == 1
