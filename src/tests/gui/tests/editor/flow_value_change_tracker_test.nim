import std/unittest
import ../../../../frontend/ui/flow_value_change_tracker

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

  test "rapid post-step redraw within grace window preserves flash without double-flashing later":
    var tracker = initFlowValueChangeTracker("rec-1")
    check not tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 300", nowMs = 1000.0)
    # Optimistic loop-arrow step at t=2000ms
    check tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 250", nowMs = 2000.0)
    # Authoritative flow redraw 60ms later preserves the active flash
    check tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 250", nowMs = 2060.0)
    # Redraw after grace window expires stays calm (no double-flash)
    check not tracker.observeChipValue("src/settlement.nr", 19, "debit", "0 => 250", nowMs = 2600.0)
