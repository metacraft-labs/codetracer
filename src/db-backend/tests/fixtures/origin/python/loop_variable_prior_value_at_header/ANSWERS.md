# Expected Origin Chain — python / loop_variable_prior_value_at_header

**Query target:** local `x` at the loop header `for x in limits:` of
`last_limit`, on its first stop (before the loop binds `x`).

**Expected chain shape:**

```
hop 0: target=x   rhs=0   OriginKind=Literal   (line 8, `x = 0`)
```

**Termination:** `Literal` at `x = 0`.

**Not:** `x <- limits` (`IndexAccess`, the loop header itself).

**Notes:**
- At its first stop the header has not bound `x` yet; `x` still holds the
  value of the statement before the loop.
