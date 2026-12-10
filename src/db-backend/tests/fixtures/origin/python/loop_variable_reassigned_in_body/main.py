# loop_variable_reassigned_in_body — Python
# The loop body assigns the loop variable again, so after the loop the
# variable holds what the body wrote on the last iteration, not the element
# the loop header bound.


def last_stripped(lines: list[str]) -> str:
    for line in lines:
        line = line.strip()
    return line


def main() -> None:
    print(last_stripped(["  first  ", " second "]))


if __name__ == "__main__":
    main()
