---
title: Not yet available
description: Explicit scope limits and deferred capabilities in LiveDiff so reviewers never misread unmeasured surfaces.
order: 5
kind: reference
persona: P2
---

# Not yet available

Everything on this page is real behaviour you will meet, written down so you do
not read it as a bug or, worse, as a measurement. It is deliberately a page of
its own rather than a footnote at the end of a longer one: the fastest way to
mislead a reviewer is to describe a surface that shows execution data without
saying which parts of it are not driven by the data yet.

## The trace-context selector names the recordings; it does not filter yet

Choosing a different context is remembered, but it does not re-drive the overlay
from that recording. Coverage counts are the **sum across every recording** in
the dataset, and the invocation stepper walks every recorded call of a function
regardless of which run it came from. The selector's entries also show labels
only (`run-1`) — both collectors leave each context's recording id empty.

## `ct review inspect` reads native datasets only

The materialised collector writes a single `review.json` and no `.dr` chunks, so
`inspect` over a materialised dataset reports a missing `manifest.dr`. On a
machine with no native backend installed it reports that instead. Open the
dataset with `ct review`, or read `review.json` directly — it is plain JSON.
[Collecting a review](/live_diff/collecting) shows both transcripts.

## Values are one strip per line, not the debugger's parallel value columns

A review renders every value a step recorded as chips at the end of the line.
Values also arrive from the collectors as pre-rendered strings, so a struct or a
vector shows its rendered text and does not expand.

## The loop control is a stepper, not a dragged slider

It has previous/next buttons and a counter. The debugger's draggable loop slider
is sized from measurements a review has no live flow component to take.

## Draggable context-boundary edge lines are not implemented

The `Expand N lines` buttons are the supported control.

## Coverage is what the recording observed

The materialised collector reports the lines a run actually executed, so the
badge reads `N/N` on a fully-covered file; a line no recording touched is absent
from the coverage list rather than listed as uncovered. `unreachable` is always
`false`: a trace can say a line was not observed, never that it cannot be
reached.

## Symbols carry no declared type or visibility

A materialised trace records that a function ran, not how it was declared, so
`typeDesc` and `visibility` are emitted empty rather than guessed.

## Flow is collected for functions the diff *changed*, not for everything they call

A changed line `let x = helper(y);` gets flow for its caller; `helper` gets a
call count and coverage, but no flow overlay of its own. Following callees would
pull an arbitrary depth of untouched code into the review.

## A review carries no test results

The review dataset schema has no test name, status or duration field, so nothing in a
review reports test results — and nothing invents a zero in their place.
`ct test` ships (`ct test discover` and `ct test verify` work from `ct`;
`ct test run` needs the standalone runner binary, which `ct` tells you when it
cannot run it), and a passing run of `ct test` issues a test certificate, but a
review dataset carries **no test certificates**: they stay in your local
store, and handing over a review does not hand them over. See
[ct test](/reference/ct_cli) for what they cover.

## Local `ct review` sharing vs. hosted LiveDiff

`ct review` itself has three forms — the launch form, `collect`, and `inspect`.
None of them packages a local dataset into a single archive or creates a share
link on its own; offline sharing means handing over the directory `collect`
wrote (or uploading it separately with `ct upload --artifact <dir> --kind review-dataset`
or publishing via CI to the [LiveDiff Cloud Service](/reference/livediff_api)
for the CodeTracer Browser Extension). Every local dataset carries the source
text of each changed file and the recorded variable values, so whoever receives
the directory gets all of it.

## See also

- [Introduction](/live_diff) — what LiveDiff is for.
- [Reading a review](/live_diff/reading) — the surfaces these limits apply to.
