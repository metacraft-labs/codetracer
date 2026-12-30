## Both shapes of an agent evidence diff (`viewmodels/agent_diff_rows`): the VCS
## panel's rows, hunk headers kept, and the DeepReview panel's lines, hunk
## headers dropped, numbered as the files are (codetracer-pm
## spec/DeepReview/Agentic-Coding-Integration.md §4.5): a hunk's lines from the
## starts its `@@ -a,b +c,d @@` header gives, and no number (0) on file
## headers, hunk headers and the empty string after a trailing newline. Before
## codetracer-pm issue
## 2026-11-26-agent-workspace-diffs-number-lines-from-zero-not-from-the-hunk
## both counters ran from 0 and ignored the headers. Every expectation is
## written out by hand.

import std/unittest
import store/types
import viewmodels/[vcs_vm, agent_diff_rows]

const Sample = "--- a/x.nim\n+++ b/x.nim\n@@ -10,3 +10,4 @@ proc f\n keep\n-old\n+new\n+more\n tail\n"
const TwoHunks = "@@ -1 +1 @@\n-a\n+b\n@@ -40 +40 @@\n c\n"

proc v(t, c: string; o, n: int): VCSDiffLineRow =
  VCSDiffLineRow(lineType: t, content: c, oldLine: o, newLine: n)
proc d(t, c: string; o, n: int): DeepReviewDiffLineEntry =
  DeepReviewDiffLineEntry(lineType: t, content: c, oldLine: o, newLine: n)

suite "agent evidence diff rows":
  test "VCS rows keep the hunk header and number from it":
    check diffRows(Sample) == @[
      v("context", "--- a/x.nim", 0, 0), v("context", "+++ b/x.nim", 0, 0),
      v("hunk", "@@ -10,3 +10,4 @@ proc f", 0, 0), v("context", " keep", 10, 10),
      v("delete", "-old", 11, 0), v("add", "+new", 0, 11), v("add", "+more", 0, 12),
      v("context", " tail", 12, 13), v("context", "", 0, 0)]
    check diffRows(TwoHunks) == @[
      v("hunk", "@@ -1 +1 @@", 0, 0), v("delete", "-a", 1, 0), v("add", "+b", 0, 1),
      v("hunk", "@@ -40 +40 @@", 0, 0), v("context", " c", 40, 40),
      v("context", "", 0, 0)]

  test "DeepReview lines drop the hunk header and number from it":
    check deepReviewLines(Sample) == @[
      d("context", "--- a/x.nim", 0, 0), d("context", "+++ b/x.nim", 0, 0),
      d("context", " keep", 10, 10), d("removed", "-old", 11, 0),
      d("added", "+new", 0, 11), d("added", "+more", 0, 12),
      d("context", " tail", 12, 13), d("context", "", 0, 0)]
    check deepReviewLines(TwoHunks) == @[
      d("removed", "-a", 1, 0), d("added", "+b", 0, 1),
      d("context", " c", 40, 40), d("context", "", 0, 0)]

  test "a removed line reading `--- x` inside a hunk is removed in both panels":
    const DashDash = "@@ -7,2 +7 @@\n--- x\n-y\n+z\n"
    check diffRows(DashDash) == @[
      v("hunk", "@@ -7,2 +7 @@", 0, 0), v("delete", "--- x", 7, 0),
      v("delete", "-y", 8, 0), v("add", "+z", 0, 7), v("context", "", 0, 0)]
    check deepReviewLines(DashDash) == @[
      d("removed", "--- x", 7, 0), d("removed", "-y", 8, 0),
      d("added", "+z", 0, 7), d("context", "", 0, 0)]

  test "the empty diff and a bare sign carry no number":
    check diffRows("") == @[v("context", "", 0, 0)]
    check deepReviewLines("") == @[d("context", "", 0, 0)]
    check deepReviewLines("+\n-") == @[d("added", "+", 0, 0), d("removed", "-", 0, 0)]
    check deepReviewLineType("+++ b") == "context"
    check deepReviewLineType("---") == "context"
