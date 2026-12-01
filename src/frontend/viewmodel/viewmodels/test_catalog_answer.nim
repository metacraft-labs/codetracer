## NOT-A-TEST-LANE-FILE: this is the Test Results pane's CATALOG ANSWER —
## production frontend code named after the tests it discovers, which is why
## its basename matches the guard's `test_*` name arm. It imports no
## `unittest` and declares no `suite`/`test` block. It is asserted by
## `src/frontend/viewmodel/tests/unit/test_plat53_test_results.nim`, which the
## `vm-unit` and `vm-unit-js` lanes run.

## viewmodels/test_catalog_answer.nim — which tests a project has, and when
## there is no answer, the sentence that says why.
##
## Spec: `GUI/Core-Panes/Test-Results-Pane.md` §8.2.
##
## ONE RULE, EVERY HOST. The desktop's main process answers
## `CODETRACER::ns9-panes` with it (`index/ns9_panes.nim`, over node's `fs`),
## and the terminal and the GPUI window answer their own Test Results pane
## with it (`host/native_test_host.nim`, over `std/os`). Each host does only
## what its platform must — say whether the marker file exists, and read the
## `.nr` sources under `src/` — and the decision of what the pane is told is
## made here, once. Until PLAT-53 it was written inline in `ns9_panes`, where
## a second front-end could only have copied it.
##
## The ORDER of the arms is the desktop's, and it is the order a user can act
## on: no folder at all, a Noir crate (its catalog, or why discovery failed),
## a Nim project (the same), and a folder that is neither.
##
## Pure; C and JavaScript backends.

import ../../../ct_test/contracts
import ../../../ct_test/frameworks/noir_test_syntax
import ../../../ct_test/frameworks/nim_test_syntax
from ./no_project_folder import NoProjectFolderText

export contracts, NoirSourceFile, NoirProjectMarker, NimSourceFile,
  isNimProjectMarker, isNimTestSourcePath, NimTestsDir

const
  NoTestProviderText* =
    "This project has no " & NoirProjectMarker & " and no Nim tests, so " &
    "CodeTracer has no test provider for it yet. Noir and Nim are wired into " &
    "this pane; the `ct test` framework already has providers for many more."
    ## A folder that is neither a Noir crate nor a Nim project. Not an
    ## error: a statement about which languages this pane has a provider for.
  TestsOnlyAsk* = "tests"
    ## `CODETRACER::ns9-panes`' `only` for a tab that holds a recording made
    ## in a project folder: it asks for the folder's tests and nothing about
    ## the circuit, whose numbers in that tab are the recording's
    ## (`constraints_answer.ConstraintsOnlyAsk` is the other half).
  DiscoveryFailedStem* = "Test discovery failed for this project: "
    ## A project whose sources could not be read into a catalog; the reason
    ## follows.

type
  TestCatalogAnswer* = object
    ## What a host tells the pane: a catalog, or the reason there is none.
    hasCatalog*: bool
    catalog*: TestCatalog
    absence*: string
      ## "" when `hasCatalog`; installed as the pane's `runAbsence`.

  NoirSourcesReader* = proc(): seq[NoirSourceFile]
    ## Every readable `.nr` under the project's `src/`, named by its
    ## project-relative path with `/` separators. The host's walk; called only
    ## once the folder is known to be a crate.

  NimSourcesReader* = proc(): seq[NimSourceFile]
    ## Every readable Nim test source (`isNimTestSourcePath`) the host found
    ## in the project's root and under its `tests` folder, named by its
    ## project-relative path with `/` separators. Called only once the folder
    ## is known to be a Nim project.

proc testCatalogAnswer*(folder: string; hasMarker: bool;
                        sources: NoirSourcesReader;
                        hasNimMarker = false;
                        nimSources: NimSourcesReader = nil): TestCatalogAnswer =
  ## The answer for `folder`. `hasMarker`: whether `<folder>/Nargo.toml`
  ## exists; `hasNimMarker`: whether the folder's root holds a Nim project
  ## file (`isNimProjectMarker`) or a Nim test source. A Noir crate wins: a
  ## folder that is both is answered as the crate it says it is.
  if folder.len == 0:
    return TestCatalogAnswer(absence: NoProjectFolderText)
  if hasMarker:
    try:
      return TestCatalogAnswer(hasCatalog: true,
                               catalog: noirCatalogFromSources(sources()))
    except CatchableError:
      return TestCatalogAnswer(absence: DiscoveryFailedStem &
                                        getCurrentExceptionMsg())
  if hasNimMarker and not nimSources.isNil:
    try:
      return TestCatalogAnswer(hasCatalog: true,
                               catalog: nimCatalogFromSources(nimSources()))
    except CatchableError:
      return TestCatalogAnswer(absence: DiscoveryFailedStem &
                                        getCurrentExceptionMsg())
  TestCatalogAnswer(absence: NoTestProviderText)
