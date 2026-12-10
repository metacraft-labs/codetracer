## decoration_oracle.nim — LAW-D1's ORACLE: where an anchor's sentinel marker
## is in a new document, found by a naive byte scan.
##
## NOT-A-TEST-LANE-FILE: the oracle `../generators/decoration_generator.nim`
## plants PLAT-28's sentinels for, and `../unit/test_editor_decoration_laws.nim`
## grades the anchor mapping against. The assertions are in that suite.
##
## =========================================================================
## A MODULE OF ITS OWN, AND IT IMPORTS ONLY `std`
## =========================================================================
##
## The oracle must not be the mapping function: a correct re-derivation on the
## oracle's side of the comparison makes both sides agree whatever the mapping
## does, and no assertion about the answer can see it. So the oracle is a
## literal search of the new document for the anchor's own marker, and it
## knows nothing about change sets, sections or `mapPos`. The generator's
## header says why each site carries TWO markers, `L` and `R`, and why that
## makes an anchor's side something this search can observe.
##
## The suite reads this module's code for the spellings a second call to the
## mapping would need (`mapPos`, `mapAnchor`, `ChangeSet`, `sections`, …).
## That scan reads text, and text can be walked past: a helper under a name
## the list does not hold, called from the oracle, reaches the mapping with
## the scan green. While the oracle lived in the generator — which imports
## `anchor`, `change_set`, `decoration` and `transaction` because the
## population needs them — that took one helper and nothing noticed. Here it
## takes an import of the model, and the suite asserts, through
## `ci/test/oracle-import-closure.sh`, that this module's transitive import
## closure holds no module of the editor model. A module this one cannot
## import is a module it cannot call, under any name.
##
## So the oracle never sees an `Anchor`: that is a model type, and naming it
## here would mean importing the model. It takes the anchor's site and a
## `MarkerSide`, and the generator's `markerSideOf` is the one translation
## from an anchor's declared side — it reads that field and nothing else.

import std/options

type
  SentinelSite* = object
    ## One anchored point of a generated document.
    index*: int
    left*, right*: string
    blockStart*, anchorPos*, blockEnd*: int
      ## In the document AS BUILT. After an edit these are stale by design —
      ## re-finding them is the oracle's job, not a field's.

  MarkerSide* = enum
    ## Which of a site's two abutting markers an anchor sticks to, and the
    ## whole of what the oracle knows about the anchor's side.
    msLeft   ## sticks to the text BEFORE it: the answer is where `left` ends
    msRight  ## sticks to the text AFTER it: the answer is where `right` begins

func occurrences*(hay, needle: string): int =
  ## **THE ORACLE'S COUNTER, AND IT IS DELIBERATELY NAIVE.** A linear scan with
  ## no index, no cache and no knowledge of the edit. See the header.
  if needle.len == 0: return 0
  var i = 0
  while i + needle.len <= hay.len:
    if hay[i ..< i + needle.len] == needle:
      inc result
      i += needle.len
    else:
      inc i

func findMarker*(hay, needle: string): int =
  ## **THE ORACLE.** `-1` when the marker is not there. Also deliberately
  ## naive; `strutils.find` would be faster and would still be an oracle, and
  ## this is spelled out so the source scan that grades the oracle has a body
  ## to read rather than a call to somebody else's.
  result = -1
  if needle.len == 0: return
  var i = 0
  while i + needle.len <= hay.len:
    if hay[i ..< i + needle.len] == needle: return i
    inc i

func oracleOf*(site: SentinelSite; side: MarkerSide;
               newDoc: string): Option[int] =
  ## **`LAW-D1`'s ORACLE.** `none` means *"the text this anchor sat in is
  ## gone"*; a value is the byte the anchor's own marker now begins (or ends)
  ## at.
  ##
  ## Two `find`s and one addition. No change set, no section, no side
  ## arithmetic — the SIDE picks which marker to look for and nothing else.
  if side == msLeft:
    let i = findMarker(newDoc, site.left)
    if i < 0: none(int) else: some(i + site.left.len)
  else:
    let i = findMarker(newDoc, site.right)
    if i < 0: none(int) else: some(i)
