# caller_argument_on_call_line — Python
# A parameter's value is the argument written in the call that entered the
# function, on the line that made that call: whatever other calls the line
# makes, and also when the argument is passed by keyword.


def scale(values: list[int], factor: int) -> list[int]:
    scaled = [v * factor for v in values]
    return scaled


def total(values: list[int]) -> int:
    return sum(values)


def double(v: int) -> int:
    return v * 2


def main() -> None:
    prices = [3, 4]
    rate = 2
    sizes = scale(prices, factor=rate)
    print(total(sizes))
    print(list(map(double, sizes)))


if __name__ == "__main__":
    main()
