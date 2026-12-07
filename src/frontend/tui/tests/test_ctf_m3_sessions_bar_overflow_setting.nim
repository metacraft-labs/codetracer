## CTF-M3 slice 4e: the caption strip follows the `sessionsBarOverflow`
## setting (ACI-AREQ6, ACI-AREQ9: the same settings in every front-end).
##
## - The reader (`headless_app/sessions_bar_config`): a configuration file
##   gives `rows` or `popup`; no file, or a value the setting does not know,
##   gives the default (`rows`), the second with a problem naming it. The
##   file is the user's own: a `.config.yaml` in the working folder is never
##   the one read.
## - The terminal: the app's setting is the top bar's (`TuiApp.sessionsBar`
##   into `TopBarModel.stripOverflow`), and under `popup` the tabs that do not
##   fit stay behind the `+N` chip where under `rows` they go onto rows.
##
## Real files in a temporary directory; no doubles.

import std/[os, strutils, unittest]

import codetracer_embed
import headless_app/session_tabs
import headless_app/sessions_bar_config
import ../../../common/config
import ../app/tui_app
import ../app/views/shell
import ../app/views/top_bar

proc folderWith(name, config: string): string =
  ## A fresh folder holding `config` as its `.config.yaml` ("" for none).
  result = getTempDir() / ("ct-sb-overflow-" & name & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)
  if config.len > 0:
    writeFile(result / ".config.yaml", config)

suite "CTF-M3 4e: the sessions bar's overflow setting is read from the configuration":
  test "popup and rows as the configuration file says":
    let popup = folderWith("popup", "sessionsBarOverflow: popup\n")
    let rows = folderWith("rows", "sessionsBar: top\nsessionsBarOverflow: rows\n")
    defer:
      removeDir(popup)
      removeDir(rows)
    let p = sessionsBarSettingOfFile(popup / ".config.yaml")
    check p.setting.overflow == sboPopup and p.problems.len == 0
    let r = sessionsBarSettingOfFile(rows / ".config.yaml")
    check r.setting.overflow == sboRows and r.setting.placement == sbpTop
    check r.problems.len == 0

  test "an unknown value leaves the default, and says so":
    let bad = folderWith("bad", "sessionsBarOverflow: sideways\n")
    defer: removeDir(bad)
    let b = sessionsBarSettingOfFile(bad / ".config.yaml")
    check b.setting.overflow == DefaultSessionsBarSetting.overflow
    check b.problems.len == 1 and "sideways" in b.problems[0]

  test "no file gives the default and no problem":
    let none = sessionsBarSettingOfFile("")
    check none.setting == DefaultSessionsBarSetting and none.problems.len == 0
    let missing = sessionsBarSettingOfFile(getTempDir() / "ct-sb-no-such-file.yaml")
    check missing.setting == DefaultSessionsBarSetting and missing.problems.len == 0

  test "a .config.yaml in the working folder is never the file read":
    # Settings come only from the user's configuration: a folder's file, here
    # the working folder's, is not consulted, whatever it says.
    let here = folderWith("cwd", "sessionsBarOverflow: popup\n")
    let before = getCurrentDir()
    defer:
      setCurrentDir(before)
      removeDir(here)
    setCurrentDir(here)
    let file = sessionsBarConfigFile()
    check file != here / ".config.yaml"
    check file.len == 0 or file == userConfigDir / ".config.yaml"

suite "CTF-M3 4e: the terminal's top bar follows the setting":
  proc tabs(n: int): seq[SessionTabView] =
    for i in 0 ..< n:
      result.add SessionTabView(title: "session " & $i, active: i == 0,
                                closable: true)

  test "the app's setting is the top bar's":
    let app = newTuiApp()
    check app.shellModel(160, 40).topBar.stripOverflow == sboRows
    app.sessionsBar.overflow = sboPopup
    check app.shellModel(160, 40).topBar.stripOverflow == sboPopup

  test "under rows the tabs go onto rows; under popup they stay behind +N":
    var m = TopBarModel(menu: newMenuVM(nativeFrontEndMenu("calc")),
                        omnibar: newOmnibarVM(), hoveredControl: -1,
                        canAddTab: true, tabs: tabs(30))
    m.stripOverflow = sboRows
    let rows = topBarLayout(m, 160)
    check rows.barRow > 0
    m.stripOverflow = sboPopup
    let popup = topBarLayout(m, 160)
    check popup.barRow == 0
    check popup.segmentOf(tpTabMore).width > 0
    check popup.hiddenTabs.len > 0
