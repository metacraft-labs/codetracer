import std/unittest
import ../../viewmodels/[flow_layout, omniscience_options]

suite "Omniscience Per-Editor Options & Multi-Select Context Menu":
  test "local editor modifications are isolated until Set as Default is invoked":
    var reg = initOmniscienceOptionsRegistry()
    var edA = reg.newLocalOptions()
    var edB = reg.newLocalOptions()

    check edA.displayMode == odmDefault
    check edA.valueFilter == fvdfBeforeAndAfter
    check edA.labelAlignment == olaAfterCode
    check reg.matchesDefaults(edA)
    check reg.matchesDefaults(edB)

    # Modify Editor A: align labels + switch to Timeline + After values
    let menu1 = buildOmniscienceContextMenuSpec(edA, reg)
    var alignItem, timelineItem, afterItem, setDefaultItem: OmniscienceMenuItemSpec
    var modeCount = 0
    for item in menu1:
      case item.kind
      of omaToggleLabelAlignment: alignItem = item
      of omaSetDisplayMode:
        inc modeCount
        if item.displayMode == odmTimeline: timelineItem = item
      of omaSetValueFilter:
        if item.valueFilter == fvdfAfter: afterItem = item
      of omaSetAsDefault: setDefaultItem = item
      else: discard

    # Consolidated to 3 modes: Default, Inline, Timeline (no separate Multiline)
    check modeCount == 3
    check timelineItem.label == "Timeline"

    # Every interactive option keeps menu open for multiple modifications!
    check alignItem.keepOpen
    check timelineItem.keepOpen
    check afterItem.keepOpen
    check setDefaultItem.keepOpen
    check setDefaultItem.disabled  # already matches defaults initially

    check applyMenuAction(edA, reg, alignItem)
    check applyMenuAction(edA, reg, timelineItem)
    check applyMenuAction(edA, reg, afterItem)

    check edA.labelAlignment == olaAlignedColumn
    check edA.displayMode == odmTimeline
    check edA.valueFilter == fvdfAfter

    # Editor B and global defaults are completely untouched!
    check edB.labelAlignment == olaAfterCode
    check edB.displayMode == odmDefault
    check edB.valueFilter == fvdfBeforeAndAfter
    check not reg.matchesDefaults(edA)

    # Now "Set as Default" is enabled in Editor A's menu
    let menu2 = buildOmniscienceContextMenuSpec(edA, reg)
    for item in menu2:
      if item.kind == omaSetAsDefault:
        setDefaultItem = item
    check not setDefaultItem.disabled
    check applyMenuAction(edA, reg, setDefaultItem)
    check reg.matchesDefaults(edA)

    # Newly opened Editor C inherits the new defaults; Editor B keeps its local settings!
    let edC = reg.newLocalOptions()
    check edC == edA
    check edB.labelAlignment == olaAfterCode

  test "serialization round-trip preserves all options":
    let opts = OmniscienceEditorOptions(
      displayMode: odmTimeline,
      valueFilter: fvdfBefore,
      labelAlignment: olaAlignedColumn)
    let enc = serializeOmniscienceOptions(opts)
    check parseOmniscienceOptions(enc) == opts
    check parseOmniscienceOptions("multiline|before|aligned-column").displayMode == odmTimeline
    check parseOmniscienceOptions("loop-timeline|before|aligned-column").displayMode == odmTimeline
