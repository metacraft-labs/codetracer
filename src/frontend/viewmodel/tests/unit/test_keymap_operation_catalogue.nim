## test_keymap_operation_catalogue.nim — the catalogue of named operations
## that a base's rows and a user's rows name (`operation_catalogue`), at the
## edges its header and doc comments promise:
##
##   * `argumentProblem`: a number argument is positive, and an operation
##     that acts on an element takes no literal argument;
##   * a vocabulary operation (no dot) is installed in the editor table and
##     labelled by its own name, where a catalogued one has its table and
##     its label.
##
## No mocks: the functions a user's file and the bases load through.

import std/unittest
import ../../../../common/assertion_tally

import ../../keymap/[operation_catalogue, scope_path]

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's runtime assertion count.
const ExpectedAssertions = 8

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Vocabulary = "move-char-left"
  ## An editing operation of the vocabulary: no namespace, not catalogued.

suite "an operation's argument":

  test "a number argument is positive":
    ck argumentProblem("layout.focus-pane-by-index", "0") ==
       "'layout.focus-pane-by-index' takes a positive number"
    ck argumentProblem("layout.focus-pane-by-index", "1") == ""

  test "an operation on an element takes no literal argument":
    ck argumentProblem("layout.close-pane", "calltrace") ==
       "'layout.close-pane' acts on an element, not on 'calltrace'"
    ck argumentProblem("layout.close-pane", "") == ""

suite "a vocabulary operation":

  test "is installed in the editor table":
    ck tableOfOperation(Vocabulary) == EditorTable
    ck tableOfOperation("layout.close-pane") == GlobalTable

  test "is labelled by its own name":
    ck operationLabelOf(Vocabulary) == Vocabulary
    ck operationLabelOf("layout.close-pane") == "Close Pane"

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
