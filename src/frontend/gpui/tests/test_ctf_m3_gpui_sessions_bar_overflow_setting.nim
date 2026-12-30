## CTF-M3 slice 4e, GPUI: the caption bar follows the `sessionsBarOverflow`
## setting (ACI-AREQ6, ACI-AREQ9: the same settings in every front-end). The
## window reads it once, from the user's configuration (`captionOverflow`,
## `captionOverflowOf` for a given file), and lays its strip out by it: under
## `rows` the tabs that do not fit go onto rows above the bar, under `popup`
## they stay behind the `+N` chip.
##
## Real files in a temporary directory, the layout's pure function; no
## window.

import std/[os, unittest]
import codetracer_embed
import headless_app/session_tabs
import ../window_top_bar

proc folderWith(name, config: string): string =
  result = getTempDir() / ("ct-gpui-sb-overflow-" & name & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)
  if config.len > 0:
    writeFile(result / ".config.yaml", config)

proc tabs(n: int): seq[SessionTabView] =
  for i in 0 ..< n:
    result.add SessionTabView(title: "session " & $i, active: i == 0,
                              closable: true)

proc layout(overflow: SessionsBarOverflow): GTopLayout =
  gpuiTopBarLayout(newMenuVM(nativeFrontEndMenu("calc")), newOmnibarVM(),
                   tabs(30), 1440, canAddTab = true, overflow = overflow)

suite "CTF-M3 4e GPUI: the caption bar follows the sessions bar's overflow setting":
  test "the window's setting is the configuration file's":
    let popup = folderWith("popup", "sessionsBarOverflow: popup\n")
    let rows = folderWith("rows", "sessionsBarOverflow: rows\n")
    defer:
      removeDir(popup)
      removeDir(rows)
    check captionOverflowOf(popup / ".config.yaml") == sboPopup
    check captionOverflowOf(rows / ".config.yaml") == sboRows

  test "under rows the tabs go onto rows; under popup they stay behind +N":
    let rows = layout(captionOverflowOf(folderWith("rows2",
                                                   "sessionsBarOverflow: rows\n") / ".config.yaml"))
    check rows.rowsBandPx > 0
    let popup = layout(captionOverflowOf(folderWith("popup2",
                                                    "sessionsBarOverflow: popup\n") / ".config.yaml"))
    check popup.rowsBandPx == 0
    check popup.segOf(gtTabMore).rect.w > 0
    check popup.hiddenTabs.len > 0
