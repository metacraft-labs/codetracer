# Expected Origin Chains — python / method_receiver

**Query 1:** parameter `price` at `self.prices.append(price)` in
`Basket.add`, entered from `basket.add(unit_price)`.

```
hop 0: target=price        source=unit_price   ParameterPass (main -> Basket.add)
hop 1: target=unit_price   rhs=3               Literal
```

**Query 2:** loop variable `price` at `amount += price` in `Basket.total`
(first iteration), entered from `print(basket.total())`.

```
hop 0: target=price   source=self.prices   IndexAccess, source variable `self`
hop 1: target=self    source=basket        ParameterPass (main -> Basket.total)
```

**Not:** `self <- basket.total()`, the first positional argument of the
line's first call (`print`).
