# loop_variable_prior_value_at_header — Python
# At the loop header's first stop the loop variable still holds the value
# the statement before the loop gave it: the header binds it only after
# that stop.


def last_limit(limits: list[int]) -> int:
    x = 0
    for x in limits:
        print(x)
    return x


def main() -> None:
    print(last_limit([3, 5]))


if __name__ == "__main__":
    main()
