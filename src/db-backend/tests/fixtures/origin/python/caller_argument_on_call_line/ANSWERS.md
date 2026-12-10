# Expected Origin Chains — python / caller_argument_on_call_line

**Query 1:** parameter `factor` at `return scaled` in `scale`.

```
hop 0: target=factor   source=rate   ParameterPass (main -> scale), passed as `factor=rate`
hop 1: target=rate     rhs=2         Literal
```

**Query 2:** parameter `values` at `return sum(values)` in `total`, entered
from `print(total(sizes))`.

```
hop 0: target=values   source=sizes   ParameterPass (main -> total)
```

**Not:** `values <- total(sizes)`, the argument of the line's first call
(`print`).

**Query 3:** parameter `v` at `return v * 2` in `double`, which `map`
calls back from `print(list(map(double, sizes)))`.

No call on that line is made through the name `double`, so the line does
not show which argument `v` was: the chain stops at the parameter
(`UnknownSource`, expression `v`) instead of naming an argument of another
call.
