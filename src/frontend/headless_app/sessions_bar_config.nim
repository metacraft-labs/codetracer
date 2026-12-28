## headless_app/sessions_bar_config.nim
##
## The sessions bar's setting (`sessionsBar:` and `sessionsBarOverflow:`,
## ACI-AREQ6) as the user's own CodeTracer configuration gives it
## (`config.findUserConfig`), the same file the Agent Harbor host reads its
## server from (`agent_harbor_host.configuredAgentHarbor`). Settings come only
## from the user's configuration: a `.config.yaml` in or above the working
## folder is never read. The rule for reading the entries is
## `sessions_bar_setting.sessionsBarSettingOfConfigText`; GPUI's caption bar
## and the terminal's top bar place their session tabs by its `overflow`.

import std/os

import ../../common/config
import ../../common/view_vocabulary/sessions_bar_setting

export sessions_bar_setting

proc sessionsBarConfigFile*(): string =
  ## The configuration file the setting is read from: the user's own
  ## (`findUserConfig`), or "" when there is none.
  findUserConfig()

proc sessionsBarSettingOfFile*(file: string): tuple[
    setting: SessionsBarSetting; problems: seq[string]] =
  ## The sessions bar's setting as `file` gives it: the default for "" or a
  ## missing file, or when the file cannot be read (that one problem said); a
  ## value the file names that the setting does not know leaves the default,
  ## with a problem naming it (`sessionsBarSettingOfConfigText`).
  if file.len == 0 or not fileExists(file):
    return (DefaultSessionsBarSetting, @[])
  try:
    result = sessionsBarSettingOfConfigText(readFile(file))
  except IOError as e:
    result = (DefaultSessionsBarSetting,
              @[file & ": cannot be read (" & e.msg & ")"])

proc configuredSessionsBarSetting*(): tuple[
    setting: SessionsBarSetting; problems: seq[string]] =
  ## The sessions bar's setting from the user's configuration
  ## (`sessionsBarSettingOfFile` of `sessionsBarConfigFile`).
  sessionsBarSettingOfFile(sessionsBarConfigFile())
