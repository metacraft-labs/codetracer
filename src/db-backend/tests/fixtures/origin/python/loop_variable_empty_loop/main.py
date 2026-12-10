# loop_variable_empty_loop — Python
# A loop over an empty list never binds its target, so the variable keeps
# the value it had before the loop.


def last_item(items: list[int]) -> object:
    last = None
    for last in items:
        pass
    return last


def main() -> None:
    print(last_item([]))


if __name__ == "__main__":
    main()
