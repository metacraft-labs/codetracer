## View > Theme (and the shell UI's Themes folder) ticks the theme in force,
## as View > Fonts ticks the code face (D-81, `ui/code_font`): every menu's
## chosen row carries the check (Nikolay, 2026-12-21).
##
## `aTheme0`..`aTheme3` load `themeNames[0..3]` (`renderer.loadThemeForIndex`),
## whose stylesheet names are below in the same order; `data.config.theme`
## holds the stylesheet name of the theme in force.
##
## Desktop only: the shared tree (`product_menu`) keeps plain items, because
## the terminal and GPUI front ends do not tick a theme; `markThemeChecked`
## makes the desktop's rows toggles when the menu is built.

import ../types

proc seqIsNil[T](s: seq[T]): bool {.importjs: "(# == null)".}

const ThemeActionSheets* = ["mac_classic", "default_white", "default_black",
                            "default_dark"]
  ## The stylesheet each `aThemeN` loads, by N (`renderer.themeProgramNames`
  ## of `renderer.themeNames[N]`).

func themeIndexOfAction*(action: string): int =
  ## N for `aThemeN`, -1 for any other action.
  for i in 0 .. ThemeActionSheets.high:
    if action == "aTheme" & $i: return i
  -1

proc isThemeAction*(node: MenuNode): bool =
  not node.isNil and themeIndexOfAction($node.action) >= 0

proc isThemeChecked*(node: MenuNode; theme: cstring): bool =
  ## Whether `node` loads `theme`, the stylesheet name in force.
  let i = themeIndexOfAction($node.action)
  i >= 0 and $theme == ThemeActionSheets[i]

proc markThemeChecked*(node: MenuNode; theme: cstring) =
  ## Tick the theme in force, and only it (the native macOS menu is built
  ## from this tree; the in-page menu asks `isThemeChecked`).
  if node.isNil: return
  if themeIndexOfAction($node.action) >= 0:
    node.checkable = true
    node.checked = isThemeChecked(node, theme)
  if not seqIsNil(node.elements):
    for child in node.elements:
      markThemeChecked(child, theme)
