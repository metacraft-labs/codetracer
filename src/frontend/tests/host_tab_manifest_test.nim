## host_tab_manifest_test.nim — the tab manifest a `ct host` page presents
## (`ct_tabs`), as both halves read it (`index/host_tab_manifest`).
##
## A reload resumes every tab the page lists, and a reload without `ct_tabs`
## is a manifest of the first tab. The handshake parameter is whatever the
## connecting page sends, so the reading is bounded and ids follow
## `ct_client`'s grammar; a malformed entry is ignored rather than failing
## the rest, and a tab the reloading client does not hold is never resumed.
## The whole path, against the real `ct host`, is
## `src/tests/ct_host/test_ct_host_reload_resumes_every_listed_tab.nim`.
##
## Lane: `frontend-native-units` (the module is pure Nim; the page and the
## server compile it to JS).

import std/[json, strutils, unittest]
import ../../common/assertion_tally
import ../index/host_tab_manifest

# One line: `ci/lib/run-nim-test-lane.sh` reads this spelling as the runtime
# assertion count.
const ExpectedAssertions = 55

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Recording = "0193b5a2-7c1d-7f00-8a00-0123456789ab"

proc entry(tab: int; recording = Recording): TabManifestEntry =
  TabManifestEntry(tab: tab, recording: recording)

proc tabsOf(manifest: TabManifest): seq[int] =
  for e in manifest.entries:
    result.add e.tab

suite "a page's tab manifest, as ct host reads it":

  test "what the page writes reads back as it was, in its order":
    let written = encodeTabManifest([entry(2), entry(0), entry(5, "")])
    let read = parseTabManifest(written)
    ck read.present
    ck read.entries == @[entry(2), entry(0), entry(5, "")]
    # The form the handshake carries: an array of {"tab", "recording"}.
    ck parseJson(written) == %*[{"tab": 2, "recording": Recording},
                                {"tab": 0, "recording": Recording},
                                {"tab": 5, "recording": ""}]

  test "no manifest, or one that is not an array, keeps the first tab alone":
    for raw in ["", "not json", "{\"tab\": 1}", "[", "null", "3", "\"[]\""]:
      let read = parseTabManifest(raw)
      ck not read.present
      ck read.listedTabs(0) == @[0]

  test "an empty manifest lists no tab":
    let read = parseTabManifest("[]")
    ck read.present
    ck read.listedTabs(0).len == 0

  test "a tab is a non-negative integer, as a number or a string of one":
    let read = parseTabManifest("""[
      {"tab": 1, "recording": "r1"},
      {"tab": "2", "recording": "r2"},
      {"tab": -3}, {"tab": 4.5}, {"tab": "x"}, {"tab": "1e3"},
      {"tab": "4294967296"}, {"tab": true}, {"tab": null}, {"tab": [5]},
      {"recording": "no-tab"}, 6, "7", null, [8]
    ]""")
    ck read.present
    ck read.tabsOf == @[1, 2]
    ck read.entries[0].recording == "r1" and read.entries[1].recording == "r2"

  test "a recording follows the client id's grammar, or the entry is ignored":
    let long = repeat('a', MaxHostIdLength)
    let read = parseTabManifest($ %*[
      {"tab": 1, "recording": long},
      {"tab": 2, "recording": long & "a"},
      {"tab": 3, "recording": "../etc/passwd"},
      {"tab": 4, "recording": 17},
      {"tab": 5, "recording": nil},
      {"tab": 6}])
    ck read.tabsOf == @[1, 5, 6]
    ck read.entries[0].recording == long
    ck read.entries[1].recording == "" and read.entries[2].recording == ""

  test "a tab listed twice is kept once, where it was first listed":
    let read = parseTabManifest($ %*[
      {"tab": 2, "recording": "a"}, {"tab": 0, "recording": "b"},
      {"tab": 2, "recording": "c"}])
    ck read.tabsOf == @[2, 0]
    ck read.entries[0].recording == "a"

  test "the manifest is read only up to its bounds":
    # More tabs than are read, each short enough that the whole manifest is
    # within the length bound.
    var many = newJArray()
    for tab in 0 ..< MaxManifestTabs + 10:
      many.add %*{"tab": tab, "recording": "r"}
    ck ($many).len <= MaxTabManifestLength
    let read = parseTabManifest($many)
    ck read.present
    ck read.entries.len == MaxManifestTabs
    ck read.entries.len > 0 and read.entries[^1].tab == MaxManifestTabs - 1
    # Longer than any handshake carries: read as no manifest at all.
    let oversized = "[" & repeat("{\"tab\": 1},", MaxTabManifestLength div 10) &
      "{\"tab\": 1}]"
    ck oversized.len > MaxTabManifestLength
    ck not parseTabManifest(oversized).present
    # Nested deeper than any manifest is: not an array of entries.
    let deep = repeat("[", 5000) & repeat("]", 5000)
    ck parseTabManifest(deep).tabsOf.len == 0

  test "encoding leaves out what reading would ignore":
    let written = encodeTabManifest([entry(1), entry(-1), entry(1, "other"),
                                     entry(2, "bad id!"), entry(3, "")])
    ck parseTabManifest(written).entries == @[entry(1), entry(3, "")]

  test "the page presents no more than its handshake can carry":
    # The handshake query's encoding (`encodeURIComponent`): one character
    # for each of `A-Za-z0-9-_.!~*'()`, three for any other.
    proc encodedLen(text: string): int =
      for ch in text:
        if ch in {'A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '!', '~', '*',
                  '\'', '(', ')'}:
          result += 1
        else:
          result += 3
    # As many tabs as a manifest holds, each naming the longest recording.
    let long = repeat('r', MaxHostIdLength)
    var entries: seq[TabManifestEntry] = @[]
    for tab in 0 ..< MaxManifestTabs:
      entries.add entry(tab, long)
    let written = encodeTabManifest(entries)
    ck encodedLen(written) <= MaxTabManifestQueryLength
    # The first entries that fit are kept, in order, and the server reads
    # every one of them...
    let read = parseTabManifest(written)
    ck read.present
    ck read.entries.len > 0 and read.entries.len < MaxManifestTabs
    ck read.entries == entries[0 ..< read.entries.len]
    # ...and the next one would not have fit.
    let next = "{\"tab\":" & $read.entries.len & ",\"recording\":\"" & long &
      "\"}"
    ck encodedLen(written) + encodedLen("," & next) > MaxTabManifestQueryLength
    # A manifest within the bound is written whole.
    ck parseTabManifest(encodeTabManifest(entries[0 ..< 3])).entries ==
      entries[0 ..< 3]

  test "ids follow ct_client's grammar":
    ck isHostId("client-1_A")
    ck isHostId(repeat('z', MaxHostIdLength))
    ck not isHostId("")
    ck not isHostId(repeat('z', MaxHostIdLength + 1))
    ck not isHostId("a.b")
    ck not isHostId("a b")
    ck not isHostId("ä")

suite "which tabs a reload resumes":

  test "every listed tab the client holds, in the page's order":
    let manifest =
      parseTabManifest(encodeTabManifest([entry(2), entry(0), entry(1)]))
    ck manifest.resumedTabs([0, 1, 2], 0) == @[2, 0, 1]

  test "a tab left out of the manifest is not resumed":
    let manifest = parseTabManifest(encodeTabManifest([entry(0), entry(2)]))
    ck manifest.resumedTabs([0, 1, 2], 0) == @[0, 2]

  test "a listed tab the client does not hold is ignored":
    # Unknown to this client, or another client's: tab ids are the page's
    # own, and a reload looks them up in the reloading client's tabs only.
    let manifest =
      parseTabManifest(encodeTabManifest([entry(0), entry(7), entry(9)]))
    ck manifest.resumedTabs([0, 1, 2], 0) == @[0]
    ck manifest.resumedTabs(newSeq[int](), 0).len == 0

  test "no manifest resumes the first tab alone, when the client holds it":
    let manifest = parseTabManifest("")
    ck manifest.resumedTabs([0, 1, 2], 0) == @[0]
    ck manifest.resumedTabs([1, 2], 0).len == 0

  test "an empty manifest resumes nothing":
    ck parseTabManifest("[]").resumedTabs([0, 1, 2], 0).len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
