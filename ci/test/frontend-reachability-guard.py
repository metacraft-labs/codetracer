#!/usr/bin/env python3
"""frontend-reachability-guard.py — an exported symbol nothing reaches is a defect.

WHY THIS EXISTS
---------------
This campaign has now found twelve instances of ONE defect shape: a correct,
tested capability that no product code reaches.  The call trace.  The event log.
Locals' origin summary.  The origin chain.  The ``tasks.json`` parser.  Five
zero-caller storage sites.  ``setBreakpoints`` sent zero times.
``CalltraceVM.selectedEntry``, read and never written.  A 1043-line edit-mode
toolbar viewmodel imported by nothing.  A settings dialog whose toggle could
never open it.  ``build-clickable``, a row that looked clickable and did
nothing.  ``BuildLocationScanner``, the reader written to stop ``nargo``
warnings being reported as errors, reached only from its own unit test.

Their user-visible face is always the same: a feature that looks present and
does nothing.  Every one of them passed a structural check, because a
structural check asks whether the code EXISTS.  This asks whether anything
reaches it.

Twelve is enough to stop finding them one user report at a time.

THE RULE
--------
``*`` means "for other modules".  So for every exported symbol declared under
``src/frontend`` (test trees excluded), the question is: does a DIFFERENT
product module mention this name, outside an import list and outside a
comment?  If not, it is reported.  A product module is one under
``src/frontend`` that is not a test (a test tree, or a test's name that no
product module imports), or one elsewhere under ``src`` that imports a
frontend module; see `classify`.

The obvious weaker rule — "does any product file mention it" — was written
first and was measured against the campaign's canonical instance.  It ran
GREEN over ``BuildLocationScanner``, because that name appears on the
signature lines of ``reset`` and ``scan`` in its own module and those two were
themselves unreached.  A symbol propped up by its unreached siblings is not
reached.  A guard that says otherwise is precisely the coverage-that-is-not-
coverage this campaign exists to end, so the rule is cross-module.

Verified both ways on this tree: with ``ui/build.nim`` reverted to the state
in which nothing called the scanner, the guard reports
``BuildLocationScanner``; with the fix applied, it does not.

Nim identifier equality is honoured (style-insensitive: first character is
case-sensitive, the rest ignores case and underscores), so ``markStale`` and
``mark_stale`` are one symbol, as the compiler sees them.

WHAT IT DOES NOT CATCH
----------------------
Stated plainly, because a guard whose reach is overstated gets cited as
coverage it does not provide.

1. **It is name-based, not a call graph.**  Nim overloads freely and two
   modules may declare the same name, so a mention anywhere counts as a reach
   for every declaration of that name.  ``scan`` is a live example: another
   module in this tree uses that identifier for something else, so
   ``build_location_parser.scan`` reads as reached even when it is not.  The
   bias is CONSERVATIVE — it under-reports rather than crying wolf — but a
   non-finding is not proof of reachability.

2. **It is not transitive.**  A symbol called only from another unreached
   symbol in a DIFFERENT module counts as reached.  The cross-module rule
   closes the same-module case, which is where the observed instances lived,
   and not the general one.  A fixed-point over the mention graph is the
   obvious next increment; it is deliberately not attempted here rather than
   half-done.

   The ratchet suite's fixture carries exactly this case — ``alpha.
   reachedByBeta`` is called only by ``beta.betaEntry``, itself unreached —
   and until 2026-10-22 its comment expected ``reachedByBeta`` to be REPORTED.
   It was, but only because the call sat on a one-line declaration and every
   identifier on a declaration line was skipped (see ``mentions_in``).  The
   rule is cross-module, not transitive, and the fixture now says so.

3. **It cannot see reachability that is not a name.**  ``setBreakpoints`` sent
   zero times, a settings toggle that could never open its dialog, and a row
   that carries ``build-clickable`` with no listener behind it are defects in
   a WIRING — an event name, a click path — not in a symbol's caller count.
   Those need the assertion that drives the path and observes the effect, and
   this guard does not replace it.  It finds the subset that is a caller
   count, which was most of the twelve, not all of them.

REPORT, DO NOT FAIL
-------------------
The first run produces a backlog, and a guard that reddens CI on day one gets
disabled on day one.  So the default is ``--report``: it prints findings,
groups them by module, and exits 0.  ``--enforce`` exits non-zero and is what
CI switches to once the backlog is cleared.  ``--max <n>`` is the ratchet in
between: fail only if the count EXCEEDS a recorded ceiling, so the number can
only go down.

THE RATCHET POLICY, DECIDED 2026-09-12 — AND NOT IMPLEMENTED HERE
------------------------------------------------------------------
The ceiling has been red since 2026-09-05 and the reason is not a bad merge:
this repository lands large tested subsystems that nothing wires yet, so the
backlog grows by construction.  Three repairs were costed over the 45
first-parent commits since the ceiling was last set, and are written up in
PLAT-11's section of
``codetracer-specs/Planned-Work/CodeTracer-Platform.milestones.org``.

**The decision is (c): "no new findings in files this change touched."**  It is
recorded here, beside the instrument, rather than only in a milestone document,
because the next person to read this file is the next person tempted to move
the number.

Why (c), in the terms the three were costed in:

* Across all 45 commits, only **10 of 746** new findings (1.3%) appeared in a
  file the commit did not touch.  So it is not a weakened ratchet — it catches
  98.7% of the same additions, and it attributes each one to the commit that
  caused it, which no count can.
* It is the only one of the three that needs **no checked-in number that 29 of
  45 commits must edit**.  That is the property that matters most, because a
  number 64% of commits have to edit is a number that rots, and this ceiling
  rotting is the whole reason any of this was costed.

Why not the other two:

* **(b), a per-directory ratchet, is the one to drop.**  It buys LOCALITY and
  pays for it by reproducing the slack-side failure 10 or 26 times over —
  multiplying the one failure mode that has already fired — while editing
  exactly as many commits as (a).  "The same, but in more places" is not a
  repair.
* **(a), a checked-in baseline, has a silent hole.**  Its stated cost is size
  (1709 lines / 101 KB); its real cost is RESOLUTION.  It keys on
  ``path:symbol``, and 91 of the findings already share a key with another, so
  a newly-added **overload** of an already-baselined symbol passes UNSEEN.
  That is this repository's own trap §4 — a scan that finds nothing satisfying
  a "must not contain" check — installed deliberately.  Keying on the line
  number closes it and churns on every edit, which is the same trade in the
  other direction.

**IT IS DELIBERATELY NOT IMPLEMENTED IN THIS DIFF.**  (c) is a repo-wide policy
change: it needs a per-file diff scope, an escape hatch, and its own contract
suite proving it fires and can be seen to fire.  It also has an honest and
large cost — 15 of the last 20 commits would have failed it — which is the
backlog becoming visible rather than a defect in the rule, and is a
conversation this lane's owner should have before the switch is thrown.

**TWO THINGS CAME FIRST AND ARE DONE, because all three proposals were
otherwise costed against a miscounted bucket:**

1. ``--max`` is a CEILING again and not an equality (see the ratchet block near
   the bottom of this file).  The equality had already reddened CI for five
   hours over a tree that had got better.
2. The bucket-A reclassification is done (see the bucket order in ``main``).
   It moved 722 findings out of the counted total: 1800 -> **1078**.

The ceiling was NOT raised, and must not be.  A ceiling re-fitted to whatever
the tree carries converts a broken gate into a silent one.  Note the
consequence of the two changes above, stated rather than left to be found: at
1078 against a ceiling of 1226 the lane now passes with 148 slots of reported
slack.  That slack is exactly what (c) is for, and lowering the ceiling to the
measured number is the ratchet-policy pass's call, not this one's.

THE ALLOW-LIST IS THE PART THAT ROTS
------------------------------------
An allow-list that grows without review becomes the thing it was meant to
prevent.  So ``frontend-reachability-allowlist.txt`` requires a REASON on
every entry, and an entry without one fails the guard even in report mode —
that failure is about the allow-list's own hygiene, not about the backlog.
Entries that no longer match any declared symbol are also reported, so the
list cannot quietly accumulate names for code that has been deleted.

USAGE
    ci/test/frontend-reachability-guard.py                 # report, exit 0
    ci/test/frontend-reachability-guard.py --enforce       # exit 1 on findings
    ci/test/frontend-reachability-guard.py --max 400       # ratchet
    ci/test/frontend-reachability-guard.py --json out.json # machine-readable
    ci/test/frontend-reachability-guard.py --repo-root T --allowlist A
                                     # a synthetic tree T with its own list A
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path

# ---------------------------------------------------------------------------
# What counts as frontend, and what counts as a test
# ---------------------------------------------------------------------------

FRONTEND_ROOT = Path("src/frontend")

TEST_MARKERS = (
    "/tests/",
    "/test_suites/",
    "/stubs/",
    "/frontend/test_support/",
    "/frontend/tui/testing/",
)
"""Path fragments that make a file a non-product reader.

``frontend/test_support/`` and ``frontend/tui/testing/`` are test-support
trees, not product code, and are classified by what reads them: every module
that imports either is a suite, a suite's ``config.nims`` or the lane runner.
``tui/testing/`` says so in its own LAYER RULE (nothing under it is reachable
from the release entrypoint, which ``test_tui_build_prerequisites.nim``
asserts on every run), and ``test_support/`` exists to be force-imported into
the test trees (``state_isolation.nim``) or to locate a published oracle for a
suite (``spec_documents.nim``). Scanning them as PRODUCT counted a helper a
suite calls as "tested, and no product module reaches it" — a finding that can
only be closed by making a product module call test infrastructure.

``stubs/`` is here with the test trees deliberately: ``viewmodel/stubs`` exists
to poison declarations for the host-free build gate, so a mention there is a
compile-time assertion about a symbol, not a use of it.
"""

TEST_FILENAME_RE = re.compile(r"(^test_|_test\.nim$|_test_plan\.nim$|_probe\.nim$)")
"""A file NAMED like a test. Outside the test trees the name alone does not
decide: twelve product modules are named so (the Test Explorer's
``test_results_menu.nim``, ``test_results_source.nim``, ``test_explorer_vm.nim``
…, and the terminal's ``terminal_probe.nim`` / ``image_probe.nim``), and
counting them as tests hid their calls (2026-12-31:
``testResultsRowContextMenu`` and ``testResultsChordFor`` were reported
tested-only while a product module called each). Such a file is a test only
when no product module imports it; see `classify`."""


def is_test_tree_path(path: Path) -> bool:
    posix = "/" + path.as_posix().lstrip("/")
    return any(marker in posix for marker in TEST_MARKERS)


def is_test_path(path: Path) -> bool:
    """A test by its place or by its name, before imports are consulted."""
    return is_test_tree_path(path) or bool(TEST_FILENAME_RE.search(path.name))


# ---------------------------------------------------------------------------
# Nim identifier equality
# ---------------------------------------------------------------------------


def nim_key(ident: str) -> str:
    """Normalise an identifier the way the Nim compiler compares them.

    First character is case-sensitive; every later character is compared
    case-insensitively with underscores ignored.  ``markStale``,
    ``mark_stale`` and ``markstale`` are therefore one symbol here exactly as
    they are one symbol to the compiler — a guard that treated them as three
    would report two phantom findings for every snake_case call site.
    """
    if not ident:
        return ident
    return ident[0] + ident[1:].replace("_", "").lower()


# ---------------------------------------------------------------------------
# Declaration extraction
# ---------------------------------------------------------------------------

ROUTINE_KEYWORDS = (
    "proc",
    "func",
    "method",
    "iterator",
    "template",
    "macro",
    "converter",
)

# `proc foo*(...)`, `func foo*[T](...)`, ``proc `==`*(...)``
ROUTINE_RE = re.compile(
    r"^\s*(?:" + "|".join(ROUTINE_KEYWORDS) + r")\s+"
    r"(?:`(?P<op>[^`]+)`|(?P<name>[A-Za-z_][A-Za-z0-9_]*))\s*\*"
)

# `Foo* = object`, `Foo*[T] = ref object`, `Foo* {.pure.} = enum`
TYPE_RE = re.compile(
    r"^\s{2,}(?P<name>[A-Za-z_][A-Za-z0-9_]*)\s*\*"
    r"(?:\[[^\]]*\])?\s*(?:\{\.[^}]*\.\}\s*)?="
)

# `var foo*: T`, `let foo* = ...`, `const foo* = ...` — one-liner form.
SECTION_ONELINE_RE = re.compile(
    r"^\s*(?:var|let|const)\s+(?P<name>[A-Za-z_][A-Za-z0-9_]*)\s*\*"
)

# Inside an indented `var:` / `let:` / `const:` section body.
SECTION_BODY_RE = re.compile(r"^\s{2,}(?P<name>[A-Za-z_][A-Za-z0-9_]*)\s*\*\s*[:=]")

SECTION_OPEN_RE = re.compile(r"^\s*(?:var|let|const|type)\s*$")
TYPE_OPEN_RE = re.compile(r"^\s*type\s*$")

COMMENT_ONLY_RE = re.compile(r"^\s*#")


@dataclass
class Decl:
    name: str
    kind: str
    path: str
    line: int


@dataclass
class Finding:
    name: str
    kind: str
    path: str
    line: int
    bucket: str = ""


def strip_comment(line: str) -> str:
    """Drop a trailing ``#`` comment, respecting string literals crudely.

    Crudely is enough: this only feeds MENTION counting, and the failure mode
    of getting it slightly wrong is counting a mention inside a comment, which
    makes the guard more conservative rather than less.
    """
    out = []
    in_str = False
    quote = ""
    i = 0
    while i < len(line):
        ch = line[i]
        if in_str:
            if ch == "\\":
                out.append(ch)
                i += 1
                if i < len(line):
                    out.append(line[i])
                    i += 1
                continue
            if ch == quote:
                in_str = False
            out.append(ch)
        else:
            if ch in "\"'":
                in_str = True
                quote = ch
                out.append(ch)
            elif ch == "#":
                break
            else:
                out.append(ch)
        i += 1
    return "".join(out)


def declarations_in(path: Path, text: str) -> list[Decl]:
    decls: list[Decl] = []
    in_type_section = False
    in_value_section = False
    for lineno, raw in enumerate(text.splitlines(), start=1):
        if COMMENT_ONLY_RE.match(raw):
            continue
        line = strip_comment(raw)
        if not line.strip():
            continue

        indent = len(line) - len(line.lstrip())
        if indent == 0 and not SECTION_OPEN_RE.match(line):
            in_type_section = False
            in_value_section = False

        if TYPE_OPEN_RE.match(line):
            in_type_section = True
            in_value_section = False
            continue
        if SECTION_OPEN_RE.match(line):
            in_value_section = True
            in_type_section = False
            continue

        m = ROUTINE_RE.match(line)
        if m:
            name = m.group("op") or m.group("name")
            decls.append(Decl(name, "routine", str(path), lineno))
            continue

        m = SECTION_ONELINE_RE.match(line)
        if m:
            decls.append(Decl(m.group("name"), "value", str(path), lineno))
            continue

        # `type Foo* = object` on one line.
        if re.match(r"^\s*type\s+[A-Za-z_]", line):
            m = re.match(
                r"^\s*type\s+(?P<name>[A-Za-z_][A-Za-z0-9_]*)\s*\*"
                r"(?:\[[^\]]*\])?\s*(?:\{\.[^}]*\.\}\s*)?=",
                line,
            )
            if m:
                decls.append(Decl(m.group("name"), "type", str(path), lineno))
            continue

        if in_type_section:
            m = TYPE_RE.match(line)
            if m:
                decls.append(Decl(m.group("name"), "type", str(path), lineno))
                continue

        if in_value_section:
            m = SECTION_BODY_RE.match(line)
            if m:
                decls.append(Decl(m.group("name"), "value", str(path), lineno))
                continue

    return decls


# ---------------------------------------------------------------------------
# Mention counting
# ---------------------------------------------------------------------------

IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


IMPORT_OPEN_RE = re.compile(r"^\s*(?:import|export|from)\b")

# ---------------------------------------------------------------------------
# Readers that are not identifiers (added 2026-12-09)
# ---------------------------------------------------------------------------
#
# THREE KINDS OF EXPORT COULD NEVER BE REACHED, WHATEVER THE TREE DID, because
# their readers never spell them as an identifier and `IDENT_RE` is the only
# thing `mentions_in` counted. Measured at `7a4c75982` (1348 findings): 150
# operators and 19 setters, every one of them in bucket "nothing" by
# construction, and 24 IPC handlers allow-listed one at a time for the same
# reason. Earlier ceiling moves recorded the operator half as "a name scan
# cannot judge" and left them (`ci/lint/nim.sh`); the setter half and the IPC
# half were allow-listed entry by entry. Each is a reader the guard did not
# look for, not a reader that is absent, so each is now read the way the
# compiler reads it, at the same NAME resolution as every other mention (the
# guard's caveat 1: a use anywhere reaches every declaration of that name).
#
# 1. OPERATORS. `a == b`, `$x`, `a < b`, `xs[i]` call `==`, `$`, `<`, `[]`
#    without naming them. An operator token in code (string and character
#    literals blanked first) is a mention of that operator; a backticked name
#    (`mixin \`==\``, ``\`$\`(x)``) is a mention of what it quotes. Nim's own
#    desugarings are followed one step, because `system` defines them as
#    templates over the operator a module overloads: `!=` calls `==`, `>`
#    calls `<`, `>=` calls `<=`. `x[...]` after an identifier, `)` or `]` is a
#    mention of `[]` — which a generic instantiation `seq[int]` also is, the
#    same conservative bias as caveat 1.
#
#    What this still cannot see, stated: an operator reached only through a
#    GENERIC instantiation (`writeSignal` comparing `Signal[T]` values with
#    `==` — the reason `viewmodel/store/types.nim` declares its 22) is reached
#    through the operator's name being used by `writeSignal`'s module, which is
#    a different module, so it counts; but the guard cannot tell that use from
#    an `==` on integers.
#
# 2. SETTERS. `km.bindings = kept` calls `bindings=`; the identifier scan saw
#    `bindings`. A `.<name> =` assignment (not `==`) is now a mention of
#    `<name>=`. This is what `bindings=`'s allow-list entry recorded by hand.
#
# 3. IPC HANDLERS BUILT FROM A STRING. `indexIpcHandlers` (index/
#    base_handlers.nim) and `uiIpcHandlers` (ui_js.nim) turn each message
#    string in their block into the identifier `("on-" & message).toCamelCase`
#    at compile time, so `"keybindings-import"` reaches `onKeybindingsImport`
#    and no source line spells it. A string literal inside either macro's
#    block is now a mention of the handler it builds. A handler whose string
#    is not in a block is still unreached, and is still reported — the rule
#    reads the registration, it does not assume one.

OPERATOR_TOKEN_RE = re.compile(r"[=+\-*/<>@$~&%|!?^.:\\]+")
BACKTICK_RE = re.compile(r"`([^`]+)`")
SETTER_USE_RE = re.compile(r"\.\s*([A-Za-z_][A-Za-z0-9_]*)\s*=(?![=>])")
INDEX_USE_RE = re.compile(r"[A-Za-z0-9_)\]]\[")
STRING_LIT_RE = re.compile(r'"(?:\\.|[^"\\])*"' + r"|'(?:\\.|[^'\\])'")
OPERATOR_DESUGARS = {"!=": "==", ">": "<", ">=": "<="}
IPC_BLOCK_OPEN_RE = re.compile(r"^(?P<indent>\s*)(?:index|ui)IpcHandlers\s*\(.*\)\s*:\s*$")
IPC_MESSAGE_RE = re.compile(r'"([A-Za-z0-9_-]+)"')


def ipc_handler_key(message: str) -> str:
    """The ``nim_key`` of ``("on-" & message).toCamelCase``.

    ``types.toCamelCase`` splits on ``-`` and capitalises every token after the
    first. Under Nim identifier equality only the first character's case
    matters, and it is always ``o``, so the key is ``on`` plus the message
    with its dashes dropped.
    """
    return nim_key("on" + "".join(tok.capitalize() for tok in message.split("-")))


def non_identifier_mentions(line: str) -> set[str]:
    """The operator, backtick and setter mentions on one code line (rules 1-2)."""
    found: set[str] = set()
    for quoted in BACKTICK_RE.findall(line):
        found.add(nim_key(quoted.strip()))
    code = STRING_LIT_RE.sub('""', BACKTICK_RE.sub(" ", line))
    for token in OPERATOR_TOKEN_RE.findall(code):
        found.add(token)
        if token in OPERATOR_DESUGARS:
            found.add(OPERATOR_DESUGARS[token])
    if INDEX_USE_RE.search(code):
        found.add("[]")
    for name in SETTER_USE_RE.findall(code):
        found.add(nim_key(name) + "=")
    return found


def mentions_in(text: str, skip_lines: dict[int, set[str]]) -> set[str]:
    """Every identifier mentioned in ``text``, minus the mentions that are not uses.

    Three exclusions, and each one was a measured false negative rather than a
    precaution:

    * **The name a declaration line declares, and nothing else on it**, so a
      symbol does not count as reaching itself.  ``skip_lines`` maps a line
      number to the ``nim_key`` of every name declared ON that line; those
      names are dropped from that line and every other identifier on it is
      counted.

      THIS WAS THE WHOLE LINE UNTIL 2026-10-22, and the whole line was wrong.
      Dropping every identifier on a declaration line dropped everything a
      one-line declaration USES along with the name it declares: the
      parameter and return types of a one-line signature, a const's
      initializer, and the entire body of a one-line routine.  So
      ``CallRowPitch* = CallRowToggleEmRatio * float(CodeFontPx)`` in
      ``gpui/app/leaves.nim`` did not count as reaching ``CodeFontPx`` in
      ``gpui/chrome.nim`` (a genuine cross-module read), and
      ``proc noirTestArgs*(): seq[string] = @[noirTestSubcommand]`` did not
      count as reaching ``noirTestSubcommand``.  Measured at ``d46def9e3``
      as a diff of two runs, one per rule: 1298 findings under the old rule,
      1209 under this one — 89 false findings removed (64 types, 21 values,
      4 routines) and none added.  Of the 89, 13 now have a reader in another
      module (``CodeFontPx``), and 76 are read only on their own module's
      one-line declarations (``noirTestSubcommand``), so they moved to bucket
      C, "only its own module reaches it" — where the wrapped spelling of the
      same declaration already put them, and which is not counted by default.

      It was also INCONSISTENT, which is how it went unnoticed: the same
      signature wrapped over two lines had its continuation line counted, so
      whether a parameter type was "reached" depended on where a formatter
      broke the line.  Excluding only the declared name makes the two
      spellings one answer.

      What this deliberately still excludes: a name on its OWN declaration
      line, even when that line also uses it (``proc f*(x: int): int = f(x -
      1)`` does not reach ``f``).  A self-reference is not a reader, whichever
      line it sits on.  A self-reference on a body line below the signature
      counts, exactly as it did before; it can only ever make the declaring
      module a reader, which the cross-module rule in ``main`` discards.

    * **Comments and doc comments.**  ``BuildLocationScanner`` is named
      fourteen times in its own module's prose.  Counting prose would have
      declared it reached during the entire period when nothing called it —
      the guard would have been green over the defect it exists to find.

    * **`import` / `export` / `from` statements, including their continuation
      lines.**  This is the one that matters most and the one that is easiest
      to get wrong.  Naming a symbol in an import list is not calling it, and
      a guard that counts the mention reports an unreached symbol as reached,
      which is exactly backwards.

      The instance this rule was derived from: ``constraints_vm.markStale``
      then had ZERO call sites tree-wide, and its only mention outside its own
      declaration was ``ui/constraints.nim``'s `from ... import` list — a
      symbol imported, never applied, for the whole life of the pane whose
      staleness label it was supposed to set.  It has since been wired
      (`constraints_vm.noteSourceEdited` calls it, and `ui/constraints`
      imports THAT), and the import list no longer names it.  The example is
      kept because the rule is not: an import list still is not a call site.
    """
    found: set[str] = set()
    import_depth = 0
    in_import = False

    def continues(line: str, depth: int) -> bool:
        """Does this import statement carry on to the next line?

        Three real spellings in this tree, all of which must be followed:

            import
              ui_imports,
              ../[ types, communication ]

            from ../viewmodel/viewmodels/constraints_vm import
              ConstraintsVM, createConstraintsVM, setReport, setAbsence,
              noteSourceEdited

            import viewmodels/trace_log_vm except NO_SELECTED_INDEX

        The second is the one that matters: it ends on the keyword ``import``
        with nothing after it, so a continuation rule keyed only on a trailing
        comma stops at the wrong line and counts every name on the following
        line as reached.  When this was written that line ended in
        ``markStale``, a symbol with zero call sites, and counting it made the
        guard green over precisely the defect it exists to find.
        """
        tail = line.rstrip()
        if depth > 0:
            return True
        if tail.endswith(","):
            return True
        return bool(re.search(r"\b(?:import|export|from|except)\s*$", tail))

    # Rule 3 above: the indentation of the `*IpcHandlers(...):` line whose
    # block we are in, or None.
    ipc_indent: int | None = None

    for lineno, raw in enumerate(text.splitlines(), start=1):
        line = strip_comment(raw)
        stripped_raw = raw.strip()

        if ipc_indent is not None:
            if not line.strip():
                continue
            if len(line) - len(line.lstrip()) > ipc_indent:
                for message in IPC_MESSAGE_RE.findall(line):
                    found.add(ipc_handler_key(message))
                continue
            ipc_indent = None
        ipc_open = IPC_BLOCK_OPEN_RE.match(line)
        if ipc_open:
            ipc_indent = len(ipc_open.group("indent"))

        if in_import:
            import_depth += line.count("[") - line.count("]")
            if not continues(line, import_depth):
                in_import = False
                import_depth = 0
            continue

        if IMPORT_OPEN_RE.match(line):
            import_depth = line.count("[") - line.count("]")
            in_import = continues(line, import_depth)
            continue

        if stripped_raw.startswith("#"):
            continue
        # The names THIS line declares; empty for every non-declaration line.
        own = skip_lines.get(lineno, set())
        # Drop a `##` doc body trailing real code.
        line = re.split(r"##", line, maxsplit=1)[0]
        for ident in IDENT_RE.findall(line):
            key = nim_key(ident)
            if key not in own:
                found.add(key)
        for key in non_identifier_mentions(line):
            if key not in own:
                found.add(key)
    return found


# ---------------------------------------------------------------------------
# Allow-list
# ---------------------------------------------------------------------------


@dataclass
class AllowList:
    reasons: dict[str, str] = field(default_factory=dict)
    spelling: dict[str, str] = field(default_factory=dict)
    """Normalised key -> the spelling the file actually used, so a stale-entry
    report names the line a maintainer has to delete rather than its
    lower-cased shadow."""
    malformed: list[str] = field(default_factory=list)

    def allows(self, name: str) -> bool:
        return nim_key(name) in self.reasons


def load_allowlist(path: Path) -> AllowList:
    allow = AllowList()
    if not path.exists():
        return allow
    for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "#" not in line:
            allow.malformed.append(
                f"{path}:{lineno}: `{line}` has no reason. "
                f"Every entry must be `symbol  # why this is deliberate public API`."
            )
            continue
        symbol, reason = line.split("#", 1)
        symbol = symbol.strip()
        reason = reason.strip()
        if not symbol:
            allow.malformed.append(f"{path}:{lineno}: entry has no symbol.")
            continue
        if len(reason) < 12:
            allow.malformed.append(
                f"{path}:{lineno}: `{symbol}` has reason {reason!r}, which says nothing. "
                f"Write why an unreached export is correct here."
            )
            continue
        allow.reasons[nim_key(symbol)] = reason
        allow.spelling[nim_key(symbol)] = symbol
    return allow


# ---------------------------------------------------------------------------
# Imports, resolved to files
# ---------------------------------------------------------------------------

IMPORT_STMT_RE = re.compile(r"^\s*(?:import|from|include)\b")


def imported_modules(text: str, importer: Path, repo_root: Path) -> set[Path]:
    """The files `text`'s import, from and include statements name, repo-relative.

    A statement is followed onto its continuation lines by the same rule
    `mentions_in` uses. ``a/[b, c]`` names ``a/b`` and ``a/c``; ``from x import
    y`` names ``x``. A path is resolved against the importer's directory, then
    ``src/frontend`` (the root ``config.nims``), ``src/frontend/viewmodel`` (the
    ``--path`` most justfile recipes pass) and ``src``, and kept only when that
    file exists."""
    statements: list[str] = []
    current: list[str] | None = None
    depth = 0
    for raw in text.splitlines():
        line = strip_comment(raw)
        if current is not None:
            current.append(line)
            depth += line.count("[") - line.count("]")
        elif IMPORT_STMT_RE.match(line):
            current = [line]
            depth = line.count("[") - line.count("]")
        else:
            continue
        tail = line.rstrip()
        if not (depth > 0 or tail.endswith(",") or
                re.search(r"\b(?:import|export|from|except|include)\s*$", tail)):
            statements.append(" ".join(current))
            current = None
            depth = 0
    if current is not None:
        statements.append(" ".join(current))

    names: list[str] = []
    for st in statements:
        st = st.strip()
        kw, _, rest = st.partition(" ")
        if kw == "from":
            rest = re.split(r"\s+import\b", rest, maxsplit=1)[0]
        else:
            rest = re.split(r"\s+except\b", rest, maxsplit=1)[0]
        # `a / [b, c]` is `a/[b, c]` (73 files under src/ space it so).
        rest = re.sub(r"\s*/\s*", "/", rest)
        # Expand `prefix/[a, b]` before splitting on top-level commas.
        while True:
            m = re.search(r"([^\s,\[\]]*)/\[([^\[\]]*)\]", rest)
            if not m:
                break
            parts = [x.strip() for x in m.group(2).split(",") if x.strip()]
            rest = rest[:m.start()] + ", ".join(m.group(1) + "/" + x for x in parts) + rest[m.end():]
        for item in rest.split(","):
            item = item.strip().strip('"').strip("[] ")
            item = re.split(r"\s+as\s+", item)[0].strip()
            if item and not item.startswith(("std/", "pkg/")):
                names.append(item)

    found: set[Path] = set()
    roots = (repo_root / importer.parent, repo_root / FRONTEND_ROOT,
             repo_root / FRONTEND_ROOT / "viewmodel", repo_root / "src")
    for name in names:
        for root in roots:
            candidate = (root / (name + ".nim")).resolve()
            if candidate.is_file():
                try:
                    found.add(candidate.relative_to(repo_root))
                except ValueError:
                    pass
                break
    return found


def classify(repo_root: Path) -> tuple[list[tuple[Path, str]], list[tuple[Path, str]],
                                       list[tuple[Path, str]], list[tuple[Path, str]]]:
    """(frontend product, frontend tests, outside product readers, outside test readers).

    1. A frontend file under a test tree is a test. One merely NAMED like a test
       (`TEST_FILENAME_RE`) is a test unless a product module imports it; that is
       decided to a fixpoint, since a product module may be imported only by
       another such file.
    2. A module OUTSIDE ``src/frontend`` is a reader when it imports a frontend
       module: ``src/plugin_sdk/codetracer_plugin_sdk.nim`` calls
       ``editor_vm.documentVersion``, which the ct-lens plugin uses, and a scan
       of ``src/frontend`` alone reported it unreached (2026-12-31). It reads;
       it declares nothing the guard counts. It is a test reader by rule 1's
       test (test tree or test name, and no product importer here either).
    """
    def read(path: Path) -> str | None:
        try:
            return path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return None

    frontend: dict[Path, str] = {}
    for path in sorted((repo_root / FRONTEND_ROOT).rglob("*.nim")):
        text = read(path)
        if text is not None:
            frontend[path.relative_to(repo_root)] = text
    outside: dict[Path, str] = {}
    src = repo_root / "src"
    if src.is_dir():
        for path in sorted(src.rglob("*.nim")):
            rel = path.relative_to(repo_root)
            if rel.parts[:2] == FRONTEND_ROOT.parts:
                continue
            text = read(path)
            if text is not None:
                outside[rel] = text

    files = {**frontend, **outside}
    imports = {rel: imported_modules(text, rel, repo_root) for rel, text in files.items()}
    named_only = {rel for rel in files
                  if not is_test_tree_path(rel) and TEST_FILENAME_RE.search(rel.name)}
    product = {rel for rel in files if not is_test_path(rel)}
    changed = True
    while changed:
        changed = False
        for rel in sorted(named_only - product):
            if any(rel in imports[p] for p in product):
                product.add(rel)
                changed = True

    def reads_frontend(rel: Path) -> bool:
        return any(m.parts[:2] == FRONTEND_ROOT.parts for m in imports[rel])

    fp = [(r, t) for r, t in frontend.items() if r in product]
    ft = [(r, t) for r, t in frontend.items() if r not in product]
    op = [(r, t) for r, t in outside.items() if r in product and reads_frontend(r)]
    ot = [(r, t) for r, t in outside.items() if r not in product and reads_frontend(r)]
    return fp, ft, op, ot


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def collect(repo_root: Path) -> tuple[list[Decl], dict[str, set[str]], set[str]]:
    """Returns (declarations, key -> product modules mentioning it, keys tests mention)."""
    product_files, test_files, outside_readers, outside_tests = classify(repo_root)

    decls: list[Decl] = []
    # path -> line -> the names declared ON that line. Per line and per name,
    # not a set of lines: see the first exclusion in `mentions_in` for the 89
    # false findings that skipping whole lines produced.
    decl_lines: dict[str, dict[int, set[str]]] = defaultdict(lambda: defaultdict(set))
    for rel, text in product_files:
        for decl in declarations_in(rel, text):
            decls.append(decl)
            decl_lines[str(rel)][decl.line].add(nim_key(decl.name))
    # An outside reader's own declarations are not counted, but their lines
    # are not uses either: the plugin SDK declares a `handleReport*` of its
    # own, and that line is no read of the plugin host's.
    for rel, text in outside_readers:
        for decl in declarations_in(rel, text):
            decl_lines[str(rel)][decl.line].add(nim_key(decl.name))

    # WHICH MODULES mention a name, not merely whether any does. The
    # distinction is the whole accuracy of this guard; see `main`.
    mentioned_by: dict[str, set[str]] = defaultdict(set)
    for rel, text in product_files + outside_readers:
        for key in mentions_in(text, decl_lines[str(rel)]):
            mentioned_by[key].add(str(rel))

    tested: set[str] = set()
    for rel, text in test_files + outside_tests:
        tested |= mentions_in(text, {})

    return decls, mentioned_by, tested


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--enforce", action="store_true",
                        help="exit non-zero when there are findings")
    parser.add_argument("--max", type=int, default=None,
                        help="ratchet: exit non-zero only above this count")
    parser.add_argument("--json", type=Path, default=None,
                        help="also write findings as JSON")
    parser.add_argument("--kind", action="append", default=None,
                        choices=["routine", "type", "value"],
                        help="restrict to one declaration kind (repeatable)")
    parser.add_argument("--include-own-module", action="store_true",
                        help="also report exports only their own module reaches "
                             "(bucket C: large, low-yield, off by default)")
    parser.add_argument("--repo-root", type=Path,
                        default=Path(__file__).resolve().parents[2])
    parser.add_argument("--allowlist", type=Path, default=None,
                        help="allow-list to read instead of the repository's "
                             "(a contract suite's synthetic tree needs its own)")
    args = parser.parse_args()

    repo_root = args.repo_root.resolve()
    # WHICH ALLOW-LIST, AND WHY IT IS AN OPTION (added 2026-10-22). This was
    # always the repository's file, whatever `--repo-root` named. So the moment
    # the list gained its first entry, `reachability-ratchet-test.sh`'s
    # synthetic tree reported that entry as STALE (it names no symbol in the
    # fixture) and the contract suite exited 2 on every arm — a suite that
    # could only stay green while the allow-list stayed empty, which
    # `.agents/codebase-insights.txt` had recorded as advice not to use it.
    # A tree's allow-list belongs to that tree, so a suite passes its own.
    #
    # An EXPLICIT path that does not exist is an error rather than an empty
    # list: a typo there would otherwise run the guard with no allow-list and
    # report the difference as findings, or — the worse direction — a suite
    # would believe it was isolated when it was not. The default path keeps
    # its old behaviour (absent means empty).
    if args.allowlist is not None:
        allow_path = args.allowlist
        if not allow_path.is_file():
            print(f"frontend reachability guard: --allowlist {allow_path} is not a file",
                  file=sys.stderr)
            return 2
    else:
        allow_path = Path(__file__).resolve().parent / "frontend-reachability-allowlist.txt"
    allow = load_allowlist(allow_path)

    decls, mentioned_by, tested = collect(repo_root)

    declared_keys = {nim_key(d.name) for d in decls}
    wanted_kinds = set(args.kind) if args.kind else {"routine", "type", "value"}

    # THE RULE, and the correction that made this guard worth having.
    #
    # The first cut asked "does any product file mention this name". It ran
    # green over `BuildLocationScanner` — the campaign's canonical instance,
    # which at the time had no product caller at all. The name appears on the
    # signature lines of `reset` and `scan` in its OWN module, and those two
    # were themselves unreached. A symbol propped up only by its unreached
    # siblings is not reached, and a guard that says otherwise is exactly the
    # coverage-that-is-not-coverage this campaign exists to stop.
    #
    # So: `*` means "for other modules". An exported symbol is reached when a
    # DIFFERENT product module mentions it. That single change turns the
    # canonical instance from a miss into a finding, and it is honest about
    # what it means — it is a statement about the export, not a whole-program
    # liveness proof.
    findings: list[Finding] = []
    allowed_hits: set[str] = set()
    for decl in decls:
        if decl.kind not in wanted_kinds:
            continue
        key = nim_key(decl.name)
        readers = mentioned_by.get(key, set())
        external = readers - {decl.path}
        if external:
            continue
        if allow.allows(decl.name):
            allowed_hits.add(key)
            continue
        # THE BUCKET ORDER, CORRECTED 2026-09-12. This read `if key in tested`
        # FIRST, so any symbol its own module already used was RELABELLED the
        # moment a test mentioned its name — moved out of bucket C ("only its
        # own module reaches it", deliberately not counted) and into bucket A
        # ("tested, and no product module reaches it", counted). Bucket A's
        # printed sentence was then false for 722 of its 1167 entries: a
        # product module did reach them, namely the declaring one.
        #
        # `ci/lint/nim.sh`'s own header had argued for this correction and
        # measured it at 355 of the then-1226; it is 722 of 1800 now, and the
        # growth is the point — this campaign GENERATES the shape by design,
        # building and testing a ViewModel before any front-end wires it.
        #
        # The two buckets are different defects and the difference is what a
        # reader does about them. Bucket A is "a tested capability that is dead
        # in the product" — wire it, delete it, or allow-list it. Bucket C is
        # "an export nobody outside needs" — drop the `*`. Counting the second
        # as the first inflates the number the ratchet enforces AND makes the
        # triage advice wrong for most of the rows it is printed beside.
        #
        # `readers` is product-module mentions only (`collect` builds
        # `mentioned_by` from product files and `tested` from test files), and
        # by this line `external` is empty — so `readers` non-empty means
        # exactly "the declaring module mentions it", which is bucket C's
        # definition. Asking that first is the whole fix.
        if readers:
            bucket = "own-module-only"
        elif key in tested:
            bucket = "tested-only"
        else:
            bucket = "nothing"
        findings.append(Finding(decl.name, decl.kind, decl.path, decl.line, bucket))

    def bucketed(name: str) -> list[Finding]:
        return [f for f in findings if f.bucket == name]

    tested_only = bucketed("tested-only")
    own_module_only = bucketed("own-module-only")
    nothing = bucketed("nothing")

    # BUCKET C IS OFF BY DEFAULT, and that is a triage decision rather than a
    # softening. It is 1473 entries against A+B's 1180, and almost all of it is
    # a module's own helpers carrying a `*` nobody outside needs — a style
    # debt, not a feature that looks present and does nothing. Counting it in
    # the headline would bury the bucket that matters under more than half the
    # report, and a report nobody reads is the failure mode this guard is meant
    # to end. `--include-own-module` when you want the style pass.
    counted = tested_only + nothing
    if args.include_own_module:
        counted = counted + own_module_only

    stale_allow = sorted(
        allow.spelling.get(key, key)
        for key in allow.reasons
        if key not in declared_keys
    )

    # ---- report ----------------------------------------------------------
    print("frontend reachability guard")
    print("=" * 72)
    print(f"scanned      : {FRONTEND_ROOT} ({len(decls)} exported declarations)")
    print(f"allow-listed : {len(allow.reasons)} entries, {len(allowed_hits)} matched")
    print(f"findings     : {len(counted)}")
    print(f"  [A] tested, no product module reaches it : {len(tested_only)}")
    print(f"  [B] nothing reaches it at all            : {len(nothing)}")
    print(f"  [C] only its own module reaches it       : {len(own_module_only)}"
          + ("" if args.include_own_module else "   (not counted; --include-own-module)"))
    print()

    sections = [
        (
            tested_only,
            "[A] TESTED, AND NO PRODUCT MODULE REACHES IT",
            [
                "This is the shape of all twelve instances: a correct, tested",
                "capability that no product code calls. A test proves it works;",
                "nothing proves anyone can get to it. TRIAGE THIS BUCKET FIRST.",
            ],
        ),
        (
            nothing,
            "[B] NOTHING REACHES IT AT ALL",
            [
                "Not product, not tests. Either delete it or wire it. An unreached",
                "implementation is worse than an absent one, because the next",
                "reader believes the capability is present.",
            ],
        ),
        (
            own_module_only if args.include_own_module else [],
            "[C] ONLY ITS OWN MODULE REACHES IT",
            [
                "The `*` has no product reader. Often harmless (an export kept for",
                "a sibling that was deleted), sometimes the same defect one level",
                "in. Lowest priority; drop the `*` or allow-list it with a reason.",
            ],
        ),
    ]

    for items, title, blurb in sections:
        if not items:
            continue
        print(f"-- {title} " + "-" * max(0, 68 - len(title)))
        for sentence in blurb:
            print(f"   {sentence}")
        print()
        by_module: dict[str, list[Finding]] = defaultdict(list)
        for f in items:
            by_module[f.path].append(f)
        for module in sorted(by_module):
            print(f"  {module}  ({len(by_module[module])})")
            for f in sorted(by_module[module], key=lambda x: x.line):
                print(f"    {f.line:>5}  {f.kind:<8} {f.name}")
        print()

    exit_code = 0

    if allow.malformed:
        print("-- ALLOW-LIST IS MALFORMED -------------------------------------------")
        print("   An allow-list that grows without review becomes the thing it was")
        print("   meant to prevent, so a reason is mandatory. These fail the guard")
        print("   regardless of --report/--enforce: this is the list's own hygiene,")
        print("   not the backlog.")
        for problem in allow.malformed:
            print(f"   {problem}")
        print()
        exit_code = 2

    if stale_allow:
        print("-- ALLOW-LIST HAS STALE ENTRIES --------------------------------------")
        print("   These name no declared symbol. Delete them, or the list becomes a")
        print("   record of code that no longer exists.")
        for name in stale_allow:
            print(f"   {name}")
        print()
        exit_code = max(exit_code, 2)

    if args.json:
        args.json.write_text(
            json.dumps(
                {
                    "declarations": len(decls),
                    "findings": [f.__dict__ for f in counted],
                    "tested_only": [f.__dict__ for f in tested_only],
                    "nothing": [f.__dict__ for f in nothing],
                    "own_module_only": [f.__dict__ for f in own_module_only],
                    "allowlist_entries": len(allow.reasons),
                    "allowlist_malformed": allow.malformed,
                    "allowlist_stale": stale_allow,
                },
                indent=2,
            ),
            encoding="utf-8",
        )

    # THE RATCHET IS A CEILING. IT WAS AN EQUALITY FOR SEVEN DAYS AND THE
    # EQUALITY COST MORE THAN THE SLACK IT CLOSED (changed 2026-09-12).
    #
    # The equality landed for a real reason, and the reason still reads well:
    # `ci/lint/nim.sh` had recorded, in its own words, "WHEN YOU DELETE OR WIRE A
    # SYMBOL, LOWER THIS NUMBER. Nothing forces that yet ... so slack accumulates
    # silently under it." It had: the ceiling went 1224 -> 1226 -> 1228 in
    # twenty-nine minutes on 2026-09-04, the backlog was then brought DOWN to 1223
    # by deleting dead entry points, and nobody lowered the ceiling — five free
    # slots for five new unreached exports. The shell-gate inventory next door
    # refuses exactly that budget, in a sentence this file copied:
    #
    #     "Not `<=`: slack under a ceiling is a budget for new dark gates, and the
    #      cheapest way to make this guard green has always been to append a line."
    #
    # WHAT THE EQUALITY ACTUALLY DID, MEASURED. `f274fa68` and `ab7ce4c1`
    # (2026-09-05) carry 1225 findings against a ceiling of 1226 and BOTH EXIT 1,
    # with `RATCHET SLACK`. CI was red for five hours because somebody had made
    # the tree better, and it went green again when an unrelated commit put the
    # count back up to exactly 1226. That is not a hypothetical cost of the
    # equality; it is a gate whose failure told a developer to undo an
    # improvement.
    #
    # AND IT IS THE FAILURE MODE THIS WHOLE FILE EXISTS TO AVOID. Its own header
    # says a guard that reddens CI on day one gets disabled on day one. A guard
    # that reddens CI for the tree getting BETTER teaches the same lesson faster,
    # because the developer it fires on has no repair to make — the only way to
    # clear it is to edit a number in a different file, or to put the finding
    # back.
    #
    # SO THE SLACK IS ANSWERED BY REPORTING IT LOUDLY RATHER THAN BY FAILING ON
    # IT. The message below is unchanged and still names the value to lower the
    # ceiling to; what changed is that it no longer sets the exit code. The
    # budget that leaves is real and is not the permanent answer — see "THE
    # RATCHET POLICY, DECIDED" in this file's header for what is, and why it
    # needs a pass of its own rather than a line here.
    over_ceiling = args.max is not None and len(counted) > args.max
    under_ceiling = args.max is not None and len(counted) < args.max

    if over_ceiling:
        print(f"RATCHET: {len(counted)} findings exceeds the recorded ceiling of {args.max}.")
        print(f"         {len(counted) - args.max} more than the tree is allowed to carry.")
        print()
        print("         WHAT TO DO — in this order:")
        print()
        print("           1. Wire or delete the new symbols. Each unreached export is a")
        print("              candidate for deletion or wiring; raising the ceiling should")
        print("              be the last resort, not the first.")
        print()
        print("           2. If the ceiling must rise, NAME THE NEW SYMBOLS FIRST.")
        print("              Run a two-run diff to find them:")
        print()
        print("                # on this tree:")
        print("                python3 ci/test/frontend-reachability-guard.py \\")
        print("                    --repo-root <repo> --json /tmp/new.json")
        print("                # on the last green tree (e.g. origin/agents):")
        print("                git stash  # or use a worktree")
        print("                python3 ci/test/frontend-reachability-guard.py \\")
        print("                    --repo-root <repo> --json /tmp/old.json")
        print("                # diff the two counted lists:")
        print("                comm -23 <(jq -r '.findings[].name' /tmp/new.json | sort) \\")
        print("                         <(jq -r '.findings[].name' /tmp/old.json | sort)")
        print()
        print("              Write the result into the setter comment in ci/lint/nim.sh")
        print("              — see the existing per-symbol accounts for the format —")
        print("              in the same diff that raises CT_REACHABILITY_MAX.")
        print("              The prose guard then verifies that all three sentences")
        print("              (setter, step label, and this script's own header) agree.")
        print()
        print("         A ceiling raised without naming the new symbols undoes the")
        print("         ratchet: the ceiling becomes a number to edit, not a record")
        print("         of a decision.")
        exit_code = max(exit_code, 1)
    else:
        if under_ceiling:
            # REPORTED, NOT FAILED. See the block above. The slack branch is
            # deliberately NOT an `elif` in front of `--enforce` any more: when
            # it set the exit code, making it stop doing so would also have made
            # it swallow `--enforce`, which is the harder setting and must not be
            # weakened by the softer one being relaxed.
            slack = args.max - len(counted)
            print(f"RATCHET SLACK: {len(counted)} findings, ceiling is still {args.max}.")
            print(f"         Lower it to {len(counted)}, in this diff. A ceiling with {slack} "
                  "slot(s) under")
            print("         it is a budget: that many unreached exports can land without this")
            print("         lane noticing, and the ratchet only ratchets if it tightens.")
            print("         Three sentences name this threshold — the setter and step label in")
            print("         ci/lint/nim.sh and the header of ci/test/frontend-reachability.sh.")
            print("         All three must move together or the prose guard fails.")
            print("         THIS IS A REPORT AND NOT A FAILURE since 2026-09-12: failing on")
            print("         slack reddened CI for five hours over a tree that had improved.")
        if args.enforce and counted:
            print(f"ENFORCE: {len(counted)} exported symbols have no cross-module product reader.")
            exit_code = max(exit_code, 1)
        elif exit_code == 0 and not under_ceiling:
            print("Reported, not enforced. Pass --enforce once the backlog is cleared,")
            print("or --max <n> to ratchet it down.")

    return exit_code


if __name__ == "__main__":
    sys.exit(main())
