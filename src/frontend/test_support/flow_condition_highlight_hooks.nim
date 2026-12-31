## Test support over `viewmodel/viewmodels/flow_condition_highlight`.

import std/tables
import ../viewmodel/viewmodels/flow_condition_highlight
import ../../common/flow_condition_types

proc clearAstConditionExtractor*() =
  ## Unregister the global AST condition extractor (primarily for tests).
  registerAstConditionExtractor(nil)

proc computeConditionHighlights*(
    lineText: string;
    branchTaken: bool;
    varValues: Table[string, string] = initTable[string, string]();
    languageId: string = ""):
    seq[ConditionHighlightSpan] =
  ## Compute exact 1-based inline condition highlight spans for a single branch
  ## line (delegates to the shared multi-line planner on a 1-line slice).
  let outcomes = {1: branchTaken}.toTable
  let valsByLine = {1: varValues}.toTable
  let planned = computeFileConditionHighlights(
    [lineText], languageId, outcomes, valsByLine, firstLine = 1,
    astExtractor = nil)
  planned.getOrDefault(1, @[])
