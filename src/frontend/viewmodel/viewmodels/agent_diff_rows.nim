## viewmodels/agent_diff_rows.nim
##
## An agent evidence diff as the rows CodeTracer's VCS panel (`VCSDiffLineRow`,
## hunk headers kept) and DeepReview panel (`DeepReviewDiffLineEntry`, hunk
## headers dropped) show. The walk itself -- each raw line's kind and its line
## numbers in the old and new file, read from the hunk headers
## (codetracer-pm spec/DeepReview/Agentic-Coding-Integration.md §4.5) -- is
## `nim_agents/diff_walk`; these are the two adapters onto CodeTracer's row
## types, pinned by `tests/unit/test_agent_diff_rows.nim`. Both take a line's
## kind from the walk, never by re-reading its prefix: only the walk knows
## whether a `---` line is a file header or a removed line inside a hunk.

import nim_agents/diff_walk

import ../store/types
import vcs_vm

proc diffRows*(diff: string): seq[VCSDiffLineRow] =
  ## The VCS panel's rows: every line, hunk headers included.
  for line in walkDiffLines(diff):
    let lineType =
      case line.kind
      of wlHunk: "hunk"
      of wlAdded: "add"
      of wlRemoved: "delete"
      of wlContext: "context"
    result.add VCSDiffLineRow(lineType: lineType, content: line.content,
      oldLine: line.oldLine, newLine: line.newLine)

proc deepReviewWord(kind: WalkedLineKind): string =
  ## The DeepReview panel's word for a walked line's kind (a hunk header reads
  ## "context" here; `deepReviewLines` drops hunk headers before asking).
  case kind
  of wlAdded: "added"
  of wlRemoved: "removed"
  of wlHunk, wlContext: "context"

proc deepReviewLineType*(line: string): string =
  ## The DeepReview panel's word for one raw line read on its own, outside a
  ## hunk's body (`diff_walk.kindOf`): `+++` / `---` read "context".
  deepReviewWord(line.kindOf())

proc deepReviewLines*(diff: string): seq[DeepReviewDiffLineEntry] =
  ## The DeepReview panel's lines: hunk headers dropped.
  for line in walkDiffLines(diff):
    if line.kind == wlHunk:
      continue
    result.add DeepReviewDiffLineEntry(lineType: deepReviewWord(line.kind),
      content: line.content, oldLine: line.oldLine, newLine: line.newLine)
