import std/unittest
import ../../../../frontend/ui/flow_value_change_tracker
import ../../../../frontend/test_support/flow_value_change_tracker_hooks

suite "inline flow value change tracker":
  test "first render establishes baseline without flashing":
    var tracker = initFlowValueChangeTracker("rec-1")
    check not tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 210")
    check not tracker.observeChipValue("src/settlement.nr", 21, "remaining_vault", "1000 => 790")
    check not tracker.observeChipValue("src/settlement.nr", 25, "min_reserve", "50")

  test "stepping loop iterations flashes only changed chips while unchanged stay calm":
    var tracker = initFlowValueChangeTracker("rec-1")
    # Iteration 0 baseline
    check not tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 210")
    check not tracker.observeChipValue("src/settlement.nr", 21, "remaining_vault", "1000 => 790")
    check not tracker.observeChipValue("src/settlement.nr", 25, "min_reserve", "50")

    # Iteration 1: debit and remaining_vault change, min_reserve stays 50
    check tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 610")
    check tracker.observeChipValue("src/settlement.nr", 21, "remaining_vault", "790 => 180")
    check not tracker.observeChipValue("src/settlement.nr", 25, "min_reserve", "50")

    # Fallback redraw of iteration 1 with identical text must NOT double-flash
    check not tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 610")
    check not tracker.observeChipValue("src/settlement.nr", 21, "remaining_vault", "790 => 180")

  test "switching recording resets baselines so new trace does not flash everything":
    var tracker = initFlowValueChangeTracker("rec-1")
    discard tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 210")
    tracker.syncRecording("rec-2")
    check not tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 999")
    check tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 500")

  test "clearFile drops only that file's baselines":
    var tracker = initFlowValueChangeTracker("rec-1")
    discard tracker.observeChipValue("src/settlement.nr", 19, "debit", "210")
    discard tracker.observeChipValue("src/main.nr", 10, "vault", "1000")
    tracker.clearFile("src/settlement.nr")
    check not tracker.observeChipValue("src/settlement.nr", 19, "debit", "430")
    check tracker.observeChipValue("src/main.nr", 10, "vault", "270")

  test "mid-flight redraws report exact elapsed ms across full animation duration and stop after completion":
    var tracker = initFlowValueChangeTracker("rec-1")
    check tracker.observeChipValueElapsed("src/settlement.nr", 19, "debit", "0 => 300", nowMs = 1000.0) < 0.0
    # Optimistic loop-arrow step at t=2000ms starts at elapsed = 0ms
    check tracker.observeChipValueElapsed("src/settlement.nr", 19, "debit", "0 => 250", nowMs = 2000.0) == 0.0
    # Authoritative flow redraw 60ms later continues seamlessly at elapsed = 60ms
    check tracker.observeChipValueElapsed("src/settlement.nr", 19, "debit", "0 => 250", nowMs = 2060.0) == 60.0
    # Late DOM redraw at 520ms (past the old 350ms cutoff) still continues smoothly at elapsed = 520ms
    check tracker.observeChipValueElapsed("src/settlement.nr", 19, "debit", "0 => 250", nowMs = 2520.0) == 520.0
    # Redraw right near the tail (900ms < 950ms) preserves the final 50ms of decay
    check tracker.observeChipValueElapsed("src/settlement.nr", 19, "debit", "0 => 250", nowMs = 2900.0) == 900.0
    # Redraw at/after full duration expires cleanly (no double-flash)
    check tracker.observeChipValueElapsed("src/settlement.nr", 19, "debit", "0 => 250", nowMs = 2000.0 + FlowValueFlashDurationMs) < 0.0
    check not tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 250", nowMs = 3100.0)
