# Expected Origin Chain — python / loop_variable_empty_loop

**Query target:** local `last` at the `return last` line of `last_item`,
which is called with an empty list.

**Expected chain shape:**

```
hop 0: target=last   rhs=None   OriginKind=Literal   (line 7, `last = None`)
```

**Termination:** `Literal` at `last = None`.

**Not:** `last <- items` (`IndexAccess`, the loop header): the loop runs no
iteration, so its header never binds `last`.
