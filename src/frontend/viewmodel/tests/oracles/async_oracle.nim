## async_oracle.nim — LAW-V5's ORACLE: where an evidence region is, found by
## re-scanning a document for the two sentinels that bracket it.
##
## NOT-A-TEST-LANE-FILE: the oracle `../generators/async_generator.nim` builds
## PLAT-29's population around, and `../unit/test_editor_async_laws.nim` and
## `../unit/test_editor_async_examples.nim` grade the reconciler against. The
## assertions are in those suites.
##
## =========================================================================
## A MODULE OF ITS OWN, AND IT IMPORTS ONLY `std`
## =========================================================================
##
## The oracle must not be the reconciler: the subject of LAW-V5 is *"did a
## stale result get applied"*, and the obvious oracle for that is a second
## copy of the staleness decision, which would agree with the reconciler on
## every input anybody tests. So the oracle is `string.find` and `==` over
## bytes:
##
##     ... prefix [[L1]]REGION[[R1]] gap [[L2]]REGION[[R2]] ...
##                       ^^^^^^ the evidence region
##
##   * both markers present -> the region still exists, and the bytes between
##     them are the region's current text;
##   * those bytes equal to the issue-time region -> the text under the
##     evidence did NOT change;
##   * a marker missing -> the region was destroyed.
##
## The suite reads this module's code for the spellings a second copy of the
## reconciler would need (`mapPos`, `ChangeSet`, `sections`, `rebase(`, …).
## That scan reads text, and text can be walked past: a helper under a name
## the list does not hold, called from the oracle, reaches the reconciler with
## the scan green. While the oracle lived in the generator — which imports
## `change_set` and `reconcile` because the schedule needs them — that took
## one helper and nothing noticed. Here it takes an import of the model, and
## the suite asserts, through `ci/test/oracle-import-closure.sh`, that this
## module's transitive import closure holds no module of the editor model. A
## module this one cannot import is a module it cannot call, under any name.
##
## So everything the oracle reads is plain data defined in this file: the
## sites, the view and the edit shapes. A model type in a signature here would
## mean importing the model, and the closure check would say so.

import std/strutils

type
  EditShape* = enum
    ## What happened to a site between a request being issued and its answer
    ## arriving. Closed; the suite sweeps every member.
    esNone      ## nothing was applied — the `roApplied` arm
    esOutside   ## an edit that touched no site
    esInside    ## an edit strictly inside one site's region
    esDestroy   ## an edit that removed one site's whole block

  AsyncSite* = object
    ## One evidence region, bracketed by two sentinels.
    index*: int
    leftMarker*, rightMarker*: string
    regionText*: string
      ## The bytes between the markers AT THE MOMENT THE SITE WAS BUILT. The
      ## oracle compares against this and against nothing derived.

  SiteView* = object
    ## Where a site is in SOME document, found by re-scanning for its markers.
    present*: bool
    regionFrom*, regionTo*: int   ## the half-open evidence region
    blockFrom*, blockTo*: int     ## the whole `[[L..]] … [[R..]]` span
    text*: string                 ## the bytes between the markers

# ---------------------------------------------------------------------------
# THE ORACLE — `string.find` and `==`, and nothing else
# ---------------------------------------------------------------------------

proc oracleSite*(text: string; site: AsyncSite): SiteView =
  ## Where `site` is in `text`, by looking for its two markers.
  ##
  ## **THIS IS THE ORACLE.** It knows nothing about change sets, sections,
  ## sides or positions-that-moved; it re-reads the document that is in front
  ## of it and reports what it finds. That is what makes it evidence about the
  ## reconciler rather than a second call to it.
  ##
  ## Deliberately naive and deliberately slow: two whole-document scans per
  ## site per step. A faster version would have to remember where the markers
  ## used to be, and remembering where something used to be is the reconciler's
  ## job.
  let l = text.find(site.leftMarker)
  let r = text.find(site.rightMarker)
  if l < 0 or r < 0 or r < l:
    return SiteView(present: false)
  let regionFrom = l + site.leftMarker.len
  SiteView(present: true, regionFrom: regionFrom, regionTo: r,
           blockFrom: l, blockTo: r + site.rightMarker.len,
           text: text[regionFrom ..< r])

proc oracleShape*(before, after: string; site: AsyncSite): EditShape =
  ## What the ORACLE says happened to `site` between two documents.
  ##
  ## The classifier, and it is not the constructor: it reads two documents and
  ## reports, and `witnessShape` in the suite compares its verdict against the
  ## shape the schedule asked for. A generator that labelled its own output
  ## would make the label true by construction, which is §34's third rule and
  ## the defect `G3` performs in PLAT-28's harness.
  let b = oracleSite(before, site)
  let a = oracleSite(after, site)
  if not a.present: return esDestroy
  if not b.present: return esDestroy   # unreachable under the edit rule; see
                                       # the suite's totality case
  if a.text != b.text: return esInside
  if before == after: return esNone
  esOutside
