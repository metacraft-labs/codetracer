## shrinking.nim — the shared half of the editor-model property harnesses'
## shrinking rule (§4.5): the greedy loop a generator's shrinker runs, and the
## two-form report every law and fuzz harness prints when a property fails.
##
## NOT-A-TEST-LANE-FILE: a helper for the generators and the law suites. It
## imports no `unittest` and asserts nothing; the shrinkers built on it are
## tested beside the laws that use them, each by a planted always-failing
## property whose minimal counterexample is known.
##
## =========================================================================
## WHAT THE RULE ASKS OF A HARNESS, AND WHY IT IS TWO PIECES HERE
## =========================================================================
##
## A counterexample hundreds of steps long is one nobody can debug, so a
## property harness that finds a failure must reduce it to a LOCALLY MINIMAL
## one — no single reduction of it still fails — and print the original input
## and the reduced one side by side. That is two obligations with two owners:
##
## 1. **A shrinker per generator.** Only the generator knows which reductions
##    of its INPUT keep the invariants its constructors establish (cluster
##    alignment, intact sentinel markers, a well-formed schedule), so each
##    generator exports `shrinkCandidates` and `shrink` for its own draw type.
##    The loop that turns candidates into a local minimum is the same for all
##    of them, and it is `greedyShrink` below — one loop, so a defect in it is
##    one defect rather than one per generator.
##
## 2. **A harness that calls it.** A law cell that notices a failure re-states
##    the SAME law as a predicate over the generator's input, hands the failing
##    input and that predicate to `shrinkFailure`, and prints `report` of the
##    result: the original input and the shrunk one, each through the
##    generator's own `describe`. `shrinkFailure` and `report` are generic and
##    resolve `shrink` and `describe` at the call site (`mixin`), so a suite
##    that imports two generators gets the overload for the draw it holds.
##
## =========================================================================
## THE PREDICATE MUST NOT DRAW
## =========================================================================
##
## A shrinker calls its predicate hundreds of times. A predicate that drew from
## the suite's PRNG would consume the stream the rest of the suite is measured
## over, and a red run would change every population after it. Every harness
## therefore captures whatever its law drew for the failing input (an
## operation, a change set, an edit site) and re-evaluates the law on each
## candidate with THOSE values. Shrinking runs only after a failure, so a
## green run draws exactly what it drew before this module existed.

type
  Shrunk*[D] = object
    ## A failing input and its locally minimal reduction, kept side by side
    ## because the harness prints BOTH.
    original*: D
    shrunk*: D
    stillFails*: bool
      ## The predicate re-evaluated on `shrunk`. A shrinker only accepts
      ## candidates that still fail, so this is `true` unless the predicate
      ## itself is not deterministic — which is a harness defect worth
      ## printing rather than hiding, since the shrunk input would then be a
      ## counterexample to nothing.
    shrinkError*: string
      ## Non-empty when the shrinker raised. The original is then reported as
      ## its own "shrunk" form, so a harness never loses the counterexample it
      ## already had to a failure in the machinery that was meant to improve
      ## it.

const ShrinkStepLimit* = 500
  ## How many reductions `greedyShrink` accepts before it stops. Every
  ## generator's candidates are strictly smaller than their parent by a
  ## measure that cannot fall forever, so the loop ends by itself; the limit
  ## is the bound that keeps a candidate function which broke that rule from
  ## hanging a red suite instead of reporting it.

proc greedyShrink*[D](draw: D;
                      candidates: proc (d: D): seq[D];
                      valid: proc (d: D): bool;
                      fails: proc (d: D): bool): D =
  ## A locally minimal failing input: accept the first candidate that is
  ## valid and STILL fails, start again from it, and stop when no candidate of
  ## the current input does. The result is minimal with respect to the
  ## candidate set — which is exactly what each generator's planted self-test
  ## re-checks by exhausting `shrinkCandidates` itself, rather than by
  ## trusting this loop to have checked itself.
  ##
  ## `candidates` should list the largest reductions first: the loop takes the
  ## first one that still fails, so the order decides how quickly it gets
  ## small, though not where it can end.
  result = draw
  var progress = true
  var accepted = 0
  while progress and accepted < ShrinkStepLimit:
    progress = false
    for cand in candidates(result):
      if valid(cand) and fails(cand):
        result = cand
        progress = true
        inc accepted
        break

proc shrinkFailure*[D](draw: D; fails: proc (d: D): bool): Shrunk[D] =
  ## Shrink a failing input with its generator's own `shrink`.
  ##
  ## `fails` is the law the harness was checking, restated as "this input is
  ## a counterexample". It must be deterministic and must not draw from the
  ## suite's PRNG — see the module header.
  mixin shrink
  result.original = draw
  try:
    result.shrunk = shrink(draw, fails)
    result.stillFails = fails(result.shrunk)
  except CatchableError as e:
    result.shrunk = draw
    result.stillFails = true
    result.shrinkError = $e.name & ": " & e.msg

proc report*[D](s: Shrunk[D]): string =
  ## The two forms, on two lines, each through the generator's `describe`.
  ## The prefixes are fixed text so a reader — or a test — can find both.
  mixin describe
  result = "original:  " & describe(s.original) & "\n" &
           "shrunk to: " & describe(s.shrunk)
  if s.shrinkError.len > 0:
    result.add "\n  (the shrinker raised " & s.shrinkError &
               "; the original is reported unshrunk)"
  elif not s.stillFails:
    result.add "\n  (THE SHRUNK INPUT NO LONGER FAILS: the harness's " &
               "predicate is not deterministic)"
