## Two behaviours of the device authorization grant (`device_grant.nim`) that
## a mutation of the module once got past without any suite noticing.
##
##   * The reason the person is given names exactly the half of the capability
##     probe it is about. When one half measured NO, the sentence says that
##     half failed and says nothing about the other; when one half could not be
##     measured, the sentence names that half as unchecked and not the other.
##     A sentence naming the wrong half, or both, would report a failure that
##     nobody measured — and the probe has three answers instead of two
##     precisely so that "could not" and "did not check" are never confused.
##   * A device authorization response whose `expires_in` is negative is
##     refused, like one with no `expires_in` at all, instead of being stored
##     as a polling deadline that has already passed.
##
## Pure functions of their arguments, the clock included: no network, no
## sleeps.

import std/[json, strutils, unittest]

import ../../identity/device_grant

const T0 = 1_787_875_200'i64

proc authJson(expiresIn: int): string =
  ## RFC 8628 section 3.2's response, written out from the RFC's field names.
  $(%*{
    "device_code": "dev-code-8f21",
    "user_code": "WDJB-MJHT",
    "verification_uri": "https://ide.codetracer.com/device",
    "expires_in": expiresIn,
    "interval": 5
  })

proc parseError(payload: string): string =
  ## The parser's error sentence, or "" when the response was accepted.
  var auth = DeviceAuthorization()
  parseDeviceAuthorization(payload, T0, auth)

proc reasonFor(loopback, browser: ProbeAnswer): string =
  CapabilityProbe(loopback: loopback, browser: browser).verdictReason()

suite "the probe's reason names the half it is about":
  test "one half measured NO is named, and the other is not":
    let noLoopback = reasonFor(paNo, paYes)
    check "loopback" in noLoopback
    check "browser" notin noLoopback

    let noBrowser = reasonFor(paYes, paNo)
    check "browser" in noBrowser
    check "loopback" notin noBrowser

    # A NO settles the verdict even when the other half was not measured, and
    # the reason still claims only the NO.
    let noLoopbackBrowserUnchecked = reasonFor(paNo, paUndetermined)
    check "loopback" in noLoopbackBrowserUnchecked
    check "browser" notin noLoopbackBrowserUnchecked

    let noBrowserLoopbackUnchecked = reasonFor(paUndetermined, paNo)
    check "browser" in noBrowserLoopbackUnchecked
    check "loopback" notin noBrowserLoopbackUnchecked

    # When both halves measured NO, both are named.
    let neither = reasonFor(paNo, paNo)
    check "loopback" in neither
    check "browser" in neither

  test "one half not measured is named as unchecked, and the other is not":
    let loopbackUnchecked = reasonFor(paUndetermined, paYes)
    check "could not be checked" in loopbackUnchecked
    check "loopback" in loopbackUnchecked
    check "browser" notin loopbackUnchecked

    let browserUnchecked = reasonFor(paYes, paUndetermined)
    check "could not be checked" in browserUnchecked
    check "browser" in browserUnchecked
    check "loopback" notin browserUnchecked

suite "a device authorization window lies ahead":
  test "a negative expires_in is refused like a missing one":
    # The deadline is stored as an absolute time; a negative lifetime would
    # store one already in the past, so the person would be shown a code that
    # can no longer be entered.
    check parseError(authJson(expiresIn = 900)) == ""
    check parseError(authJson(expiresIn = 1)) == ""
    check "expires_in" in parseError(authJson(expiresIn = -1))
    check "expires_in" in parseError(authJson(expiresIn = -900))
