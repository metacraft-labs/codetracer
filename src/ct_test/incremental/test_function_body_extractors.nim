## `test_function_body_extractors` — where a function's body begins and ends.
##
## When a test is recorded, the incremental runner notes the functions it
## executed; on the next run it hashes each one's current source text and skips
## the test only when none of those hashes changed. `extractors` supplies that
## text: given a source file split on `\n` and the 1-based line the trace
## records for a function's definition, `extractFunctionBody` returns the
## function's body, choosing the extraction rule by the file's lowercased
## extension.
##
## This suite pins the body BOUNDARY, because a wrong boundary is a wrong hash:
##
##   * a body cut short leaves its tail out of the hash, so an edit there goes
##     unnoticed and the test is skipped when it should run (a false skip);
##   * a body that runs on into the next function pulls that function's text
##     into the hash, so editing it re-runs tests that never called it.
##
## The documented rules asserted here, each against the exact extracted text:
##
##   * `.py`, `.rb` and `.nim` use indentation. The body is the definition line
##     plus every following line indented deeper than it, and ends before the
##     next non-blank line at the same or a shallower indentation (a sibling
##     definition, or Ruby's closing `end`). Blank lines inside the body are
##     kept; blank lines trailing it are dropped.
##   * `.js` uses brace matching. The body runs from the definition line to the
##     line holding the `}` that closes the first `{` at or after it. Braces
##     inside strings, template literals, regex literals and comments are not
##     counted, and a `/` after a value (a non-keyword identifier, a number, a
##     string or template literal, a `]`, or the `)` of a call or grouping) is
##     division rather than the start of a regex.
##   * Whatever cannot be read safely is an error, never a guess: an unknown or
##     missing extension, a definition line outside the file, a function with
##     no opening brace or with braces that never balance, or an unterminated
##     string, template, regex or comment. The engine turns every such error
##     into its reserved "missing" hash, so the test re-runs.
##
## Fixtures are inline source text, split the way the engine splits a file read
## from disk: text that ends in a newline yields a trailing empty line.

import std/[unittest, strutils]
import results
import extractors

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc splitSource(text: string): seq[string] =
  ## Split source text the way the engine splits a file read from disk: on
  ## `\n`, so text ending in a newline yields a trailing empty line.
  text.split('\n')

proc linesThrough(source: seq[string]; first, last: int): string =
  ## Lines `first` through `last` of `source` (1-based, inclusive) joined with
  ## `\n`: the exact text of a body that spans those lines.
  source[first - 1 .. last - 1].join("\n")

proc textOf(extracted: Result[string, string]): string =
  ## The extracted body, or a marker carrying the extractor's reason when it
  ## returned an error, so a failed comparison shows why.
  if extracted.isOk:
    result = extracted.value
  else:
    result = "<no body: " & extracted.error & ">"

proc bodyOf(file: string; source: seq[string]; defLine: int): string =
  ## `extractFunctionBody` for `file`, rendered by `textOf`.
  textOf(extractFunctionBody(file, source, defLine))

proc jsFunctionAround(statement: string): seq[string] =
  ## A three-line JavaScript function whose only statement is `statement`.
  @["function f(x, n, arr) {", "  " & statement, "}"]

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

const twoPythonDefs = """
def first(a):
    total = a + 1

    return total


def second(b):
    return b * 2
"""

const pythonClass = """
class Greeter:
    def hello(self):
        return "hi"

    @staticmethod
    def shout(word):
        return word.upper()


def top_level():
    return Greeter()
"""

const rubyFunctions = """
def used_a
  1 + 1
end

def used_b
  x = 2

  x + 2
end
"""

const rubyClass = """
class Account
  def balance(x)
    if x > 0
      x
    else
      -x
    end
  end

  def owner
    @owner
  end
end
"""

const nimRoutines = """
proc double(x: int): int =
  result = x * 2

func triple(x: int): int =
  x * 3

template twice(body: untyped) =
  body

  body
"""

const siblingFunctionsJs = """
function first(items) {
  for (const item of items) {
    if (item.ok) {
      return item;
    }
  }
  return null;
}

function second() {
  return { kind: "object literal" };
}
"""

const quotedBracesJs = """
function quoted(s) {
  const close = '}';
  const open = "{";
  const escaped = 'it\'s } still a string';
  const dq = "say \"}\" twice";
  return s + close + open + escaped + dq;
}
"""

const lineCommentJs = """
function commented(x) {
  // a stray } in a line comment is not code
  const y = x + 1; // nor is this } one
  return y;
}
"""

const blockCommentJs = """
function blockCommented(x) {
  /* a stray } in a block comment */
  /*
   * and another } spanning
   * several lines
   */
  return x;
}
"""

const templateLiteralJs = """
function greet(user) {
  const greeting = `hi ${user.name} } and ${ {a: 1}.a } done`;
  const banner = `first line }
second line {`;
  return greeting + banner;
}
"""

const regexLiteralJs = """
function hasBrace(s) {
  if (s) /}/.test(s);
  return /[}]/g.test(s) || /\}/.test(s);
}
"""

# ---------------------------------------------------------------------------
# Indentation rule
# ---------------------------------------------------------------------------

suite "function body extraction: indentation rule (.py, .rb, .nim)":

  test "python_def_ends_before_the_next_def_at_the_same_indent":
    let source = twoPythonDefs.splitSource()
    # `first` stops before `def second`, which sits at its own indentation. The
    # blank line inside it stays; the two blank lines after it are dropped.
    let expectedFirst = ["def first(a):",
                         "    total = a + 1",
                         "",
                         "    return total"].join("\n")
    check bodyOf("calc.py", source, 1) == expectedFirst
    # `second` runs to the end of the file; the empty line after the file's
    # final newline is dropped as well.
    let expectedSecond = ["def second(b):",
                          "    return b * 2"].join("\n")
    check bodyOf("calc.py", source, 7) == expectedSecond

  test "python_method_ends_at_its_next_sibling_and_excludes_decorators":
    let source = pythonClass.splitSource()
    # `hello` ends at the decorator of the next method, which is at the same
    # indentation as `def hello`.
    let expectedHello = ["    def hello(self):",
                         "        return \"hi\""].join("\n")
    check bodyOf("greeter.py", source, 2) == expectedHello
    # `shout` starts at its own `def` line, so the decorator above it is not
    # part of the body; the blank lines before `top_level` are dropped.
    let expectedShout = ["    def shout(word):",
                         "        return word.upper()"].join("\n")
    check bodyOf("greeter.py", source, 6) == expectedShout
    let expectedTop = ["def top_level():",
                       "    return Greeter()"].join("\n")
    check bodyOf("greeter.py", source, 10) == expectedTop

  test "trailing_blank_lines_are_dropped_and_interior_ones_kept":
    # The empty line between the two statements stays. A whitespace-only line
    # counts as blank, so it is dropped with the other blank lines trailing the
    # last statement, before the next definition and at the end of the file.
    let source = @[
      "def padded(x):",
      "    y = x * 2",
      "",
      "    return y",
      "    ",
      "",
      "def after():",
      "    return 0",
      "",
      ""]
    let expectedPadded = ["def padded(x):",
                          "    y = x * 2",
                          "",
                          "    return y"].join("\n")
    check bodyOf("padded.py", source, 1) == expectedPadded
    let expectedAfter = ["def after():",
                         "    return 0"].join("\n")
    check bodyOf("padded.py", source, 7) == expectedAfter

  test "ruby_def_body_stops_before_its_closing_end":
    let source = rubyFunctions.splitSource()
    # The `end` at the def's own indentation closes it and is not captured.
    let expectedUsedA = ["def used_a",
                         "  1 + 1"].join("\n")
    check bodyOf("three_funcs.rb", source, 1) == expectedUsedA
    let expectedUsedB = ["def used_b",
                         "  x = 2",
                         "",
                         "  x + 2"].join("\n")
    check bodyOf("three_funcs.rb", source, 5) == expectedUsedB

  test "ruby_method_keeps_nested_ends_and_stops_at_its_own":
    let source = rubyClass.splitSource()
    # The `if … end` inside `balance` is indented deeper than the method, so it
    # stays; the method's own `end`, at the method's indentation, closes it.
    let expectedBalance = ["  def balance(x)",
                           "    if x > 0",
                           "      x",
                           "    else",
                           "      -x",
                           "    end"].join("\n")
    check bodyOf("account.rb", source, 2) == expectedBalance
    let expectedOwner = ["  def owner",
                         "    @owner"].join("\n")
    check bodyOf("account.rb", source, 10) == expectedOwner

  test "nim_routine_ends_before_the_next_routine":
    let source = nimRoutines.splitSource()
    let expectedDouble = ["proc double(x: int): int =",
                          "  result = x * 2"].join("\n")
    check bodyOf("routines.nim", source, 1) == expectedDouble
    let expectedTriple = ["func triple(x: int): int =",
                          "  x * 3"].join("\n")
    check bodyOf("routines.nim", source, 4) == expectedTriple
    # The blank line between the two statements of `twice` is inside it.
    let expectedTwice = ["template twice(body: untyped) =",
                         "  body",
                         "",
                         "  body"].join("\n")
    check bodyOf("routines.nim", source, 7) == expectedTwice

  test "a_body_changes_with_its_own_edits_and_not_with_a_siblings":
    let original = rubyFunctions.splitSource()
    let before = bodyOf("three_funcs.rb", original, 1)

    # Editing the next function leaves `used_a`'s captured text unchanged.
    var siblingEdited = original
    siblingEdited[7] = "  x + 3"             # inside `used_b`
    check bodyOf("three_funcs.rb", siblingEdited, 1) == before

    # Editing the body or the signature of `used_a` changes it.
    var bodyEdited = original
    bodyEdited[1] = "  1 + 2"
    check bodyOf("three_funcs.rb", bodyEdited, 1) != before
    var signatureEdited = original
    signatureEdited[0] = "def used_a(scale)"
    check bodyOf("three_funcs.rb", signatureEdited, 1) != before

# ---------------------------------------------------------------------------
# Brace rule
# ---------------------------------------------------------------------------

suite "function body extraction: brace rule (.js)":

  test "js_body_runs_from_the_def_line_to_its_matching_brace":
    let source = siblingFunctionsJs.splitSource()
    # Nested blocks open and close inside `first`; its body ends at the brace
    # that closes the function itself, before `second` begins.
    check bodyOf("lookup.js", source, 1) == source.linesThrough(1, 8)
    check bodyOf("lookup.js", source, 10) == source.linesThrough(10, 12)

    # Methods of a class are extracted the same way.
    let methods = @[
      "class Counter {",
      "  increment() {",
      "    this.count += 1;",
      "  }",
      "",
      "  reset() {",
      "    this.count = 0;",
      "  }",
      "}"]
    check bodyOf("counter.js", methods, 2) == methods.linesThrough(2, 4)
    check bodyOf("counter.js", methods, 6) == methods.linesThrough(6, 8)

  test "js_body_starts_at_the_first_brace_at_or_after_the_def_line":
    # The signature spans several lines before its `{`; the body still starts
    # at the definition line, and the closing line is captured whole.
    let source = @[
      "const handler = function (",
      "  event,",
      "  options",
      ") {",
      "  return event;",
      "};"]
    check bodyOf("handler.js", source, 1) == source.join("\n")

  test "braces_inside_quoted_strings_are_not_counted":
    # Single- and double-quoted strings, with escaped quotes inside them.
    let source = quotedBracesJs.splitSource()
    check bodyOf("quoted.js", source, 1) == source.linesThrough(1, 7)

  test "braces_inside_line_comments_are_not_counted":
    let source = lineCommentJs.splitSource()
    check bodyOf("commented.js", source, 1) == source.linesThrough(1, 5)

  test "braces_inside_block_comments_are_not_counted":
    # On one line, and across several lines.
    let source = blockCommentJs.splitSource()
    check bodyOf("commented.js", source, 1) == source.linesThrough(1, 8)

  test "braces_inside_template_literals_are_not_counted":
    # Raw template text, `${ … }` interpolations holding their own braces, and a
    # template that spans two lines.
    let source = templateLiteralJs.splitSource()
    check bodyOf("greet.js", source, 1) == source.linesThrough(1, 6)

  test "braces_inside_regex_literals_are_not_counted":
    # Regexes after a control-flow head, after `return` and after an operator,
    # with a character class, an escaped brace and a flag.
    let source = regexLiteralJs.splitSource()
    check bodyOf("match.js", source, 1) == source.linesThrough(1, 4)

  test "a_slash_after_an_identifier_is_division":
    # Each statement has a single `/`. Read as a regex it would never close on
    # its line, and the extraction would fail instead of returning the body.
    for statement in ["return x / n;",
                      "const half = x / 2;",
                      "return this.total / n;"]:
      checkpoint("statement: " & statement)
      let source = jsFunctionAround(statement)
      check bodyOf("math.js", source, 1) == source.join("\n")

  test "a_slash_after_a_literal_or_a_closing_bracket_is_division":
    # Each statement has a single `/` following a value: a grouping `)`, a call
    # `)`, a number, a `]`, a string and a template literal.
    for statement in ["return (x + 1) / 2;",
                      "return f(x) / 2;",
                      "return 10 / n;",
                      "return arr[0] / 4;",
                      "return \"8\" / 2;",
                      "return `8` / 2;"]:
      checkpoint("statement: " & statement)
      let source = jsFunctionAround(statement)
      check bodyOf("math.js", source, 1) == source.join("\n")

  test "unreadable_constructs_fail_safe_with_an_error":
    # Each `}` below sits inside a construct that never closes; counting it as
    # the function's end would return a body cut short.
    let failures = @[
      (what: "braces that never balance", source: @[
        "function open(x) {",
        "  if (x) {",
        "    return 1;",
        "}"]),
      (what: "no opening brace", source: @[
        "const answer = 42;",
        "export default answer;"]),
      (what: "unterminated single-quoted string", source: @[
        "function f(x) {",
        "  const s = 'never closed };",
        "  return s;",
        "}"]),
      (what: "unterminated double-quoted string", source: @[
        "function f(x) {",
        "  const s = \"never closed };",
        "  return s;",
        "}"]),
      (what: "unterminated template literal", source: @[
        "function f(x) {",
        "  const t = `never closed };",
        "  return t;",
        "}"]),
      (what: "unterminated block comment", source: @[
        "function f(x) {",
        "  /* never closed }",
        "  return x;",
        "}"]),
      (what: "unterminated regex literal", source: @[
        "function f(s) {",
        "  return /never closed }.test(s);",
        "}"])]
    for failure in failures:
      checkpoint(failure.what)
      check extractFunctionBody("broken.js", failure.source, 1).isErr

# ---------------------------------------------------------------------------
# Strategy selection and line bounds
# ---------------------------------------------------------------------------

suite "function body extraction: strategy selection and line bounds":

  test "python_files_use_the_indentation_rule":
    # A Python body has no braces, so only the indentation rule reads it. The
    # extractor `extractorFor` hands back is the one `extractFunctionBody`
    # applies.
    let source = twoPythonDefs.splitSource()
    let selected = extractorFor("calc.py")
    require selected.isOk
    let extractor = selected.value
    let expectedSecond = ["def second(b):",
                          "    return b * 2"].join("\n")
    check textOf(extractor(source, 7)) == expectedSecond
    check bodyOf("calc.py", source, 7) == expectedSecond

  test "extension_matching_ignores_letter_case":
    let py = twoPythonDefs.splitSource()
    let expectedFirst = ["def first(a):",
                         "    total = a + 1",
                         "",
                         "    return total"].join("\n")
    for file in ["CALC.PY", "calc.Py", "src/Calc.pY"]:
      checkpoint("file: " & file)
      check extractorFor(file).isOk
      check bodyOf(file, py, 1) == expectedFirst
    # The other registered extensions keep their own rules when upper-cased.
    let js = quotedBracesJs.splitSource()
    check bodyOf("QUOTED.JS", js, 1) == js.linesThrough(1, 7)
    let rb = rubyFunctions.splitSource()
    let expectedUsedA = ["def used_a",
                         "  1 + 1"].join("\n")
    check bodyOf("THREE_FUNCS.RB", rb, 1) == expectedUsedA
    let nimSource = nimRoutines.splitSource()
    let expectedTriple = ["func triple(x: int): int =",
                          "  x * 3"].join("\n")
    check bodyOf("ROUTINES.Nim", nimSource, 4) == expectedTriple

  test "unknown_or_missing_extension_is_an_error":
    # Only the last extension counts, so a backup copy of a Python file is not
    # read as Python.
    let source = twoPythonDefs.splitSource()
    for file in ["notes.txt", "Makefile", "calc.py.orig"]:
      checkpoint("file: " & file)
      check extractorFor(file).isErr
      check extractFunctionBody(file, source, 1).isErr

  test "definition_line_must_lie_inside_the_file":
    let source = @["def only():", "    return 1"]
    for file in ["calc.py", "calc.rb", "calc.nim", "calc.js"]:
      checkpoint("file: " & file)
      check extractFunctionBody(file, source, 0).isErr
      check extractFunctionBody(file, source, -1).isErr
      check extractFunctionBody(file, source, source.len + 1).isErr
      check extractFunctionBody(file, newSeq[string](), 1).isErr
    # The last line is still inside the file.
    check bodyOf("calc.py", source, source.len) == "    return 1"
    let js = @["const a = 1;", "function f() { return a; }"]
    check bodyOf("calc.js", js, js.len) == "function f() { return a; }"
