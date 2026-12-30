## How a link drawn in a pane opens (`platform.paneLinkOpener`): on the
## desktop through the window opener the renderer hands in, never through the
## shell facade's `openExternalUrl`; on the other platforms through
## `openExternalUrl`. And the desktop's plugin panes take their opener from it.

import std/[strutils, unittest]
import ../../platform/platform

const PluginPanesSource = staticRead("../../../ui/plugin_panes.nim")

var asserted = 0
template ck(condition: untyped) =
  inc asserted
  check condition

proc recording(kind: PlatformKind; shellOpened: ref seq[string]): Platform =
  result = newPlatform(PlatformProfile(kind: kind))
  result.shell.openExternalUrl = proc(url: string): PlatformFuture[PlatformOutcome[Nothing]] =
    shellOpened[].add url
    refuseExternalUrl(url)

suite "a link drawn in a pane":
  test "on the desktop it goes to the window opener, never to openExternalUrl":
    let shellOpened = new seq[string]
    var windows: seq[string]
    let open = paneLinkOpener(recording(pkDesktop, shellOpened),
                              proc(url: string) = windows.add url)
    open("https://example.invalid/p")
    ck windows == @["https://example.invalid/p"]
    ck shellOpened[].len == 0

  test "elsewhere it goes to openExternalUrl, never to the window opener":
    for kind in [pkWeb, pkContainer, pkHeadless]:
      let shellOpened = new seq[string]
      var windows: seq[string]
      let open = paneLinkOpener(recording(kind, shellOpened),
                                proc(url: string) = windows.add url)
      open("https://example.invalid/q")
      ck shellOpened[] == @["https://example.invalid/q"]
      ck windows.len == 0

  test "the desktop's plugin panes take their link opener from it":
    ck "b.openLink = paneLinkOpener(ctPlatform()," in PluginPanesSource
    ck "shell.openExternalUrl" notin PluginPanesSource
    ck "window.open(#, '_blank', 'noopener')" in PluginPanesSource

  test "every assertion ran":
    echo "CHECKS: " & $asserted
    check asserted == 11
