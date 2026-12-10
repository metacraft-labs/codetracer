## history_oracle.nim — LAW-H1's ORACLE: the document an undo must produce,
## computed by deleting the undone edits' unique markers.
##
## NOT-A-TEST-LANE-FILE: the oracle `../unit/test_editor_history_laws.nim`
## grades the history layer against — in `LAW-H1`, in `LAW-H4` and in the
## dropped-event case. The assertions are in that suite.
##
## =========================================================================
## A MODULE OF ITS OWN, AND IT IMPORTS ONLY `std`
## =========================================================================
##
## The oracle must not be a second call to the model. The natural way to
## compute "the document after k undos" is to invert the recorded changes and
## map them past whatever came later, which is exactly what the history layer
## does, and an oracle built that way agrees with it on every input anybody
## tests. So every local edit the population draws inserts a unique marker,
## and the expected document after k undos is the final one with the k newest
## markers deleted: `find` and slicing, a different KIND of computation from
## the one under test.
##
## The suite reads this routine's body for the spellings a second call to the
## model would need (`rebase`, `mapPos`, `invert`, `ChangeSet`, …). That scan
## reads text, and text can be walked past: a helper under a name the list
## does not hold, called from the oracle, reaches the model with the scan
## green. While the oracle lived in the suite — which imports `history` and the
## generator, and through them the editor model — that took one helper and
## nothing noticed. Here it takes an import of the model, and the suite
## asserts, through `ci/test/oracle-import-closure.sh`, that this module's
## transitive import closure holds no module of the editor model. A module
## this one cannot import is a module it cannot call, under any name.

import std/strutils

proc withoutMarkers*(doc: string; markers: seq[string]): string =
  ## **THE ORACLE.** The document you get by removing these exact substrings.
  ##
  ## A local edit inserts a unique marker; undoing it must remove exactly that
  ## marker and nothing else. So the expected document after k undos is the
  ## final document with the k newest markers deleted — computed here by
  ## `find` and slicing, which is a different KIND of computation from the one
  ## under test. Nothing in this body maps a position, inverts a change set or
  ## rebases anything, and the case "the oracle is not a second call to the
  ## model" asserts that by reading this routine's own source.
  result = doc
  for m in markers:
    let i = result.find(m)
    if i < 0: return "ORACLE-FAILED: " & m & " is not in the document"
    result = result[0 ..< i] & result[i + m.len ..< result.len]
