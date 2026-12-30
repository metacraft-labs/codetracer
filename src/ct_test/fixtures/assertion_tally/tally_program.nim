## A minimal `std/unittest` program with a whole-run assertion tally, built by
## `src/ct_test/ct_test_runs_each_own_test_alone_test.nim` to exercise
## `src/common/assertion_tally.nim` through the tests entry.
##
## Two tests count their checks; `whenEveryTestRan` compares the count with
## `ExpectedChecks` after both have run. The defines pick the variant under
## test, so one source gives every case the suite needs:
##
## * `-d:ExpectedChecks=<n>`: the declared count (3 is the true one);
## * `-d:failTwo`: test `two` fails one of its checks, still counting it.

import std/unittest
import ../../../common/assertion_tally

const ExpectedChecks {.intdefine.} = 3

var counted = 0

template ck(condition: untyped) =
  inc counted
  check condition

suite "s":
  test "one":
    ck 1 + 1 == 2
    ck "ab".len == 2

  test "two":
    when defined(failTwo):
      ck 2 * 2 == 5
    else:
      ck 2 * 2 == 4

whenEveryTestRan "the count":
  echo "CHECKS: " & $counted
  check counted == ExpectedChecks
