## The desktop/web front end's layout settings (Layout-Gestures §5.5), kept
## in the browser's storage.
##
## The native front ends remember theirs in a file beside the remembered
## layout (`viewmodel/host/layout_preferences.nim`); a renderer has no such
## file, so it keeps the same `name=value` text under one `localStorage` key,
## exactly as it keeps the base keymap (`ui/shortcut_preference.nim` says why
## `localStorage` is right for a preference this small). Losing it returns
## the defaults, which is what an unreadable value returns too.
##
## Only the settings the desktop has behaviour for are offered
## (`DesktopLayoutSettings`); the rest of the stored text is whatever the
## defaults are, and is kept as it is read.

import ../viewmodel/viewmodels/layout_settings

export layout_settings

const LayoutPreferenceStorageKey* = "codetracer.ui.layout"

proc jsReadLayoutPreference(key: cstring): cstring {.importjs: """
  (function(k) {
    try {
      if (typeof localStorage === 'undefined' || localStorage === null) return '';
      var v = localStorage.getItem(k);
      return (v === null || v === undefined) ? '' : v;
    } catch (e) { return ''; }
  })(#)""".}

proc jsWriteLayoutPreference(key, value: cstring) {.importjs: """
  (function(k, v) {
    try {
      if (typeof localStorage === 'undefined' || localStorage === null) return;
      localStorage.setItem(k, v);
    } catch (e) { }
  })(#, #)""".}

var cachedSettings: LayoutSettings
var cacheLoaded = false

proc desktopLayoutSettings*(): LayoutSettings =
  ## The settings in force, read from storage once.
  if not cacheLoaded:
    cachedSettings = storedLayoutSettings(
      $jsReadLayoutPreference(cstring(LayoutPreferenceStorageKey)),
      defaultLayoutSettings(overflowMarkers = false))
    cacheLoaded = true
  cachedSettings

proc setDesktopLayoutSetting*(which: LayoutSetting; value: string): bool =
  ## Set one setting and remember it; false (nothing changed) when `value`
  ## is not one of its values.
  var s = desktopLayoutSettings()
  if not s.assignValue(which, value):
    return false
  cachedSettings = s
  jsWriteLayoutPreference(cstring(LayoutPreferenceStorageKey),
                          cstring(encodeLayoutSettings(s)))
  true
