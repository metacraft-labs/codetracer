# Expected Origin Chain — python / loop_variable_reassigned_in_body

**Query target:** local `line` at the `return line` line of `last_stripped`.

**Expected chain shape:**

```
hop 0: target=line   rhs=line.strip()   (the loop body's assignment, line 9)
```

**Not:** `line <- lines` (`IndexAccess`, the loop header on line 8).

**Notes:**
- Python's recorder snapshots variables when a line starts, so the value
  first seen at the loop header's last stop (the one that ends the loop) was
  written by the line before it: the body's `line = line.strip()` on the
  last iteration. A loop header is the writer only when it is the line
  BEFORE the step where the value is first seen (spec §6.1.0).
