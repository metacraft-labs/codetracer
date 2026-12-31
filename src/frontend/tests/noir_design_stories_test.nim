import std/[sets, strutils, tables, unittest]

import ../stories/[codetracer_stories, noir_design_stories]
import ../ui/[agent_diff_review, flow_condition_highlight, flow_line_styles,
  flow_value_change_tracker, review_flow_selection]
import ../viewmodel/viewmodels/[diff_document, omniscience_options,
                                review_flow_overlay]

proc findCondSpan(decs: seq[ReviewFlowDecoration]; srcLine: int; cls: string;
                  doc: DiffDocument): seq[string] =
  for d in decs:
    if d.sourceLine == srcLine and d.inlineClassName == cls and d.startColumn > 0:
      result.add doc.lines[d.modelLine - 1].text[d.startColumn - 1 ..< d.endColumn - 1]

proc hasLineClass(decs: seq[ReviewFlowDecoration]; srcLine: int; cls: string): bool =
  for d in decs:
    if d.sourceLine == srcLine and d.inlineClassName == cls:
      return true
  false

suite "Noir design-iteration stories":
  test "story declaration stays valid and includes all Noir component and page stories":
    let sections = codeTracerStorySections()
    check validateStorySections(sections).len == 0
    var exports = initHashSet[string]()
    for section in sections:
      for story in section.stories:
        exports.incl story.exportName
    for required in [
      "OmniscienceIfExpressionsMonaco",
      "OmniscienceIfExpressionsSharedEditor",
      "OmniscienceIfExpressionsCompoundMonaco",
      "OmniscienceIfExpressionsCompoundSharedEditor",
      "LiveDiffNoirCall1",
      "LiveDiffNoirCall2",
      "LiveDiffNoirInline",
      "LiveDiffNoirTimeline",
      "LiveDiffNoirValuesBelowLines",
      "AgentActivityCardsCollapsed",
      "AgentActivityCardsExpanded",
      "AgentActivityNarrowCards",
      "NoirOmniscienceIfExpressions",
      "NoirLiveDiffReview",
      "NoirLiveDiffVideoRepro",
      "NoirAgentActivityCollapsed",
      "NoirAgentActivityExpanded",
    ]:
      check required in exports

  test "Flow: If Expressions (Compound & Short-Circuit) produces green, red, skipped, and dimmed else":
    clearReviewFlowSelections()
    defer: clearReviewFlowSelections()
    let scene = noirFlowIfScene("compound")
    let plans = reviewDisplayedPlansOf(scene.file, 0, scene.doc)
    check plans.len == 1
    let brKey = scene.file.path & ":" & plans[0].functionKey & ":" & $plans[0].executionIndex
    let decs = planLiveDiffFlowDecorations(
      scene.doc, 0, plans[0], @[], scene.branchesByKey.getOrDefault(brKey, @[]))

    proc lineContaining(needle: string): int =
      for i, ln in scene.doc.lines:
        if ln.text.contains(needle): return ln.newNumber
      raiseAssert "missing line: " & needle

    # Single if taken: green only over condition
    let singleIfLn = lineContaining("if vault_u64 >= total_debit {")
    check findCondSpan(decs, singleIfLn, FlowConditionTrueClass, scene.doc) ==
      @["vault_u64 >= total_debit"]
    # Plain else uncolored, body dimmed
    let plainElseBodyLn = lineContaining("tier = 0;")
    check hasLineClass(decs, plainElseBodyLn, FlowLineSkipClass)

    # Compound && mixed: a=true (green) + b=false (red)
    let andMixLn = lineContaining("if has_balance && within_limit {")
    check findCondSpan(decs, andMixLn, FlowConditionTrueClass, scene.doc) == @["has_balance"]
    check findCondSpan(decs, andMixLn, FlowConditionFalseClass, scene.doc) == @["within_limit"]

    # else if Noir `&` compound guard: note.is_active (green) + debit <= 250 (red)
    let noirAndLn = lineContaining("} else if note.is_active & (debit <= 250) {")
    check findCondSpan(decs, noirAndLn, FlowConditionTrueClass, scene.doc) == @["note.is_active"]
    check findCondSpan(decs, noirAndLn, FlowConditionFalseClass, scene.doc) == @["debit <= 250"]

    # Compound && short-circuit: is_verified=false (red) + debit <= vault_u64 (skipped)
    let andShortLn = lineContaining("if is_verified && debit <= vault_u64 {")
    check findCondSpan(decs, andShortLn, FlowConditionFalseClass, scene.doc) == @["is_verified"]
    check findCondSpan(decs, andShortLn, FlowConditionSkippedClass, scene.doc) == @["debit <= vault_u64"]

    # Compound || short-circuit: is_admin=true (green) + is_verified (skipped)
    let orShortLn = lineContaining("if is_admin || is_verified {")
    check findCondSpan(decs, orShortLn, FlowConditionTrueClass, scene.doc) == @["is_admin"]
    check findCondSpan(decs, orShortLn, FlowConditionSkippedClass, scene.doc) == @["is_verified"]

    # Compound || mixed: is_paused=false (red) + vault_u64 >= min_reserve (green)
    let orMixLn = lineContaining("if is_paused || vault_u64 >= min_reserve {")
    check findCondSpan(decs, orMixLn, FlowConditionFalseClass, scene.doc) == @["is_paused"]
    check findCondSpan(decs, orMixLn, FlowConditionTrueClass, scene.doc) == @["vault_u64 >= min_reserve"]

    # Standalone boolean comparison: green
    let retBoolLn = lineContaining("(vault_u64 - total_debit) >= min_reserve")
    check findCondSpan(decs, retBoolLn, FlowConditionTrueClass, scene.doc) ==
      @["(vault_u64 - total_debit) >= min_reserve"]

  test "LiveDiff Noir Call 1 / 2 <-> Call 2 / 2 flips condition highlights and flashes changed chip":
    clearReviewFlowSelections()
    defer: clearReviewFlowSelections()
    let dataset = noirLiveDiffDataset()
    let doc = buildDiffPair(@[dataset.row]).modified

    let zones1 = reviewInvocationZonesOf(dataset.file, 0, doc)
    var checkZone1: ReviewInvocationZone
    var foundCheck1 = false
    for z in zones1:
      if z.functionKey == "check_solvency":
        checkZone1 = z
        foundCheck1 = true
        break
    check foundCheck1
    check invocationSelectorLabel(checkZone1) == "check_solvency: call 1 / 2"

    var tracker = initFlowValueChangeTracker("noir-story-test")
    let anns1 = reviewValueAnnotationsOf(dataset.file, 0, doc, high(int16).int)
    check collectLiveDiffChangedChips(tracker, dataset.file.path, anns1, nowMs = 100.0).len == 0

    let plans1 = reviewDisplayedPlansOf(dataset.file, 0, doc)
    var decs1: seq[ReviewFlowDecoration] = @[]
    for p in plans1:
      let brKey = dataset.file.path & ":" & p.functionKey & ":" & $p.executionIndex
      decs1.add planLiveDiffFlowDecorations(doc, 0, p, reviewLoopIterationsOf(p),
        dataset.branchesByKey.getOrDefault(brKey, @[]))
    check findCondSpan(decs1, 15, FlowConditionTrueClass, doc) == @["vault_u64 >= total_debit"]
    check findCondSpan(decs1, 16, FlowConditionTrueClass, doc) ==
      @["(vault_u64 - total_debit) >= min_reserve"]
    check hasLineClass(decs1, 18, FlowLineSkipClass)

    # Switch to Call 2 / 2
    setReviewInvocationOrdinal(dataset.file.path, "check_solvency", checkZone1.nextOrdinal(1))
    let zones2 = reviewInvocationZonesOf(dataset.file, 0, doc)
    var checkZone2: ReviewInvocationZone
    var foundCheck2 = false
    for z in zones2:
      if z.functionKey == "check_solvency":
        checkZone2 = z
        foundCheck2 = true
        break
    check foundCheck2
    check invocationSelectorLabel(checkZone2) == "check_solvency: call 2 / 2"

    let plans2 = reviewDisplayedPlansOf(dataset.file, 0, doc)
    var decs2: seq[ReviewFlowDecoration] = @[]
    for p in plans2:
      let brKey = dataset.file.path & ":" & p.functionKey & ":" & $p.executionIndex
      decs2.add planLiveDiffFlowDecorations(doc, 0, p, reviewLoopIterationsOf(p),
        dataset.branchesByKey.getOrDefault(brKey, @[]))
    check findCondSpan(decs2, 15, FlowConditionFalseClass, doc) == @["vault_u64 >= total_debit"]
    check hasLineClass(decs2, 16, FlowLineSkipClass)
    check hasLineClass(decs2, 18, FlowLineHitClass)

    let anns2 = reviewValueAnnotationsOf(dataset.file, 0, doc, high(int16).int)
    let changed = collectLiveDiffChangedChips(tracker, dataset.file.path, anns2, nowMs = 1000.0)
    check (sourceLine: 15, name: "total_debit") in changed
    check (sourceLine: 15, name: "vault_u64") notin changed

  test "Noir Agent Activity fixtures carry all 5 MCP tools and structured details":
    let expanded = noirAgentConversation("expanded")
    check expanded.len == 2
    check expanded[1].diffs.len == 1
    let details = noirAgentToolDetails()
    check details.len == 5
    check details[1].rawOutput.contains("p - 250")
    check details[2].rawOutput.contains("#7")
    let collapsed = noirAgentConversation("collapsed")
    check collapsed.len == 4

  test "Noir video LiveDiff repro dataset matches +13 -3, 7 annotated lines, values beside their lines":
    clearReviewFlowSelections()
    defer: clearReviewFlowSelections()
    let dataset = noirVideoLiveDiffDataset()
    check dataset.row.path == NoirSettlementPath
    check dataset.row.additions == 13
    check dataset.row.deletions == 3
    check dataset.row.hunks.len >= 2
    check dataset.row.hunks[0].oldStart == 1
    check dataset.row.hunks[0].oldCount == 7
    check dataset.row.hunks[0].newStart == 1
    check dataset.row.hunks[0].newCount == 17

    let doc = buildDiffPair(@[dataset.row]).modified
    let zones1 = reviewInvocationZonesOf(dataset.file, 0, doc)
    var foundCheck = false
    var foundSettle = false
    var checkZone1: ReviewInvocationZone
    for z in zones1:
      if z.functionKey == "check_solvency":
        foundCheck = true
        checkZone1 = z
        check invocationSelectorLabel(z) == "check_solvency: call 1 / 2"
      elif z.functionKey == "settle_batch":
        foundSettle = true
        check invocationSelectorLabel(z) == "settle_batch: call 1 / 2"
    check foundCheck
    check foundSettle

    let anns1 = reviewValueAnnotationsOf(dataset.file, 0, doc, high(int16).int)
    var checkLines1: seq[int] = @[]
    var line11ChipNames: seq[string] = @[]
    for a in anns1:
      if a.sourceLine in 3..15:
        checkLines1.add a.sourceLine
      if a.sourceLine == 11:
        for ch in a.values:
          line11ChipNames.add ch.name
    check checkLines1 == @[4, 5, 6, 8, 9, 10, 11]
    check line11ChipNames == @["vault_u64", "total_debit", "min_reserve"]

    # What the story draws: `mountNoirLiveDiff` asks Inline or Timeline only of
    # the "inline" and "timeline" fixtures, so this one renders in the default
    # options' mode, Default, through `placeReviewOmniscience`. Default mode
    # puts each annotation's `values` in a content widget on the annotation's
    # own model line, after the code; nothing is placed below a line. So every
    # annotated line carries its chips, on the model line of that source line.
    var storyFixture = ""
    for section in codeTracerStorySections():
      for story in section.stories:
        if story.exportName == "LiveDiffNoirValuesBelowLines":
          storyFixture = story.fixture
    check storyFixture == "video-values-below"
    check storyFixture notin ["inline", "timeline"]
    let storyOpts = getDefaultOmniscienceOptions()
    check storyOpts.displayMode == odmDefault
    check storyOpts.labelAlignment == olaAfterCode
    for a in anns1:
      if a.sourceLine in 3..15:
        check a.values.len > 0
        check doc.lines[a.modelLine - 1].newNumber == a.sourceLine

    # Switch check_solvency to Call 2 / 2: line 11 band disappears, total_debit -> 1250
    setReviewInvocationOrdinal(dataset.file.path, "check_solvency", checkZone1.nextOrdinal(1))
    let anns2 = reviewValueAnnotationsOf(dataset.file, 0, doc, high(int16).int)
    var checkLines2: seq[int] = @[]
    var line10Debit = ""
    for a in anns2:
      if a.sourceLine in 3..15:
        checkLines2.add a.sourceLine
      if a.sourceLine == 10:
        for ch in a.values:
          if ch.name == "total_debit":
            line10Debit = ch.text
    check checkLines2 == @[4, 5, 6, 8, 9, 10]
    check line10Debit == "1250"

    let plans2 = reviewDisplayedPlansOf(dataset.file, 0, doc)
    var decs2: seq[ReviewFlowDecoration] = @[]
    for p in plans2:
      let brKey = dataset.file.path & ":" & p.functionKey & ":" & $p.executionIndex
      decs2.add planLiveDiffFlowDecorations(doc, 0, p, reviewLoopIterationsOf(p),
        dataset.branchesByKey.getOrDefault(brKey, @[]))
    check findCondSpan(decs2, 10, FlowConditionFalseClass, doc) == @["vault_u64 >= total_debit"]
    check hasLineClass(decs2, 11, FlowLineSkipClass)
    check hasLineClass(decs2, 13, FlowLineHitClass)
