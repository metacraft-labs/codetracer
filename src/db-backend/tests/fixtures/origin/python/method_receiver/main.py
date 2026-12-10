# method_receiver — Python
# A method's first parameter is bound to the object the call is made on,
# and its other parameters to the call's arguments, in order.


class Basket:
    def __init__(self) -> None:
        self.prices: list[int] = []

    def add(self, price: int) -> None:
        self.prices.append(price)

    def total(self) -> int:
        amount = 0
        for price in self.prices:
            amount += price
        return amount


def main() -> None:
    basket = Basket()
    unit_price = 3
    basket.add(unit_price)
    print(basket.total())


if __name__ == "__main__":
    main()
