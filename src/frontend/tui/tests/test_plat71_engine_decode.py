#!/usr/bin/env python3
"""Self-test: the PLAT-71 mutation engine reads a child's output whatever
bytes it holds.

`plat71_mutation_engine.py` decides an arm's verdict, and the `because` it
records, from what the graded suite prints. The suites it grades check
Unicode corpora — glyph tables, real terminal emulators, a screen reader —
and a check that fails prints the input it failed on, ill-formed UTF-8
included. Decoded strictly, that output raised `UnicodeDecodeError` inside
the engine: the run ended in a traceback on exactly the arm that was working,
the arms after it were never applied, and the rows already printed read like
a whole table. `run-plat33-collab-mutations.py` records the same failure and
the same repair at its own `run_suite`.

Each case runs the engine's own code against stubs that print ill-formed
UTF-8, in a scratch tree that stands in for the repository: the real-emulator
lane script, the `nim` every other suite runs under, the build command and
the lane-flag table are all stubs. Nothing is compiled and the checkout is
not written.

    python3 src/frontend/tui/tests/test_plat71_engine_decode.py
"""

import contextlib
import io
import json
import os
import shlex
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

# Importing the engine must not write `__pycache__` into the checkout.
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import plat71_mutation_engine as engine  # noqa: E402

# Two bytes that occur nowhere in well-formed UTF-8 ...
ILL_FORMED = b"\xff\xfe"
# ... and what a lenient decode makes of them: one U+FFFD for each.
REPLACED = "��"

# Routed to the real-emulator lane: `run_suite` runs
# `bash ci/test/tui-real-emulators.sh` from the repository root.
EMULATOR_SUITE = "src/frontend/tui/tests/real_emulators/test_stub.nim"
# Compiled and run by `nim`. Outside src/frontend/tui/, so `suite_flags`
# answers without running the lane table and the suite is the only child.
NIM_SUITE = "src/frontend/viewmodel/tests/unit/test_stub.nim"

# (case, suite, the stream it prints on, what it prints, its exit status,
#  the verdict and causes `run_suite` must answer)
RUN_SUITE_CASES = [
    # The arm the engine died on: a killing case prints its input.
    ("a failed check on the real-emulator lane", EMULATOR_SUITE, 1,
     b"Check failed: " + ILL_FORMED + b"\n", 1, "RED", [REPLACED]),
    ("a failed check printed on stderr", NIM_SUITE, 2,
     b"Check failed: " + ILL_FORMED + b"\n", 1, "RED", [REPLACED]),
    ("a failed case with no check line", NIM_SUITE, 1,
     b"  [FAILED] glyph " + ILL_FORMED + b"\n", 1, "RED",
     ["[FAILED] glyph " + REPLACED]),
    # A surviving arm whose passing case echoes the corpus.
    ("a passing case that echoes the corpus", NIM_SUITE, 1,
     b"[OK] glyph " + ILL_FORMED + b"\n", 0, "GREEN", []),
    ("a compile error that quotes the source", NIM_SUITE, 2,
     b"stub.nim(3, 7) Error: expression '" + ILL_FORMED
     + b"' has no type\n", 1, "DID-NOT-COMPILE", []),
    # Well-formed output grades exactly as it did under `text=True`: a CRLF
    # line end does not reach the cause, so committed `because` lines hold.
    ("well-formed output with CRLF line ends", NIM_SUITE, 1,
     b"Check failed: a == b; status: 1 [Ok]\r\n", 1, "RED",
     ["a == b [Ok]"]),
]


class EngineReadsIllFormedOutput(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="plat71-engine-decode-")
        self.addCleanup(scratch.cleanup)
        self.scratch = Path(scratch.name)
        self.repo = self.scratch / "codetracer"   # what `engine.REPO` names
        self.bin = self.scratch / "bin"           # where the stub `nim` is
        self.repo.mkdir()
        self.bin.mkdir()
        self.payloads = 0
        for patcher in (
                mock.patch.object(engine, "REPO", self.repo),
                mock.patch.dict(os.environ, {
                    "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
                    "CT_NIM_CACHE_ROOT": str(self.scratch / "nimcache"),
                    "CODETRACER_HOME": str(self.scratch / "home"),
                })):
            patcher.start()
            self.addCleanup(patcher.stop)

    def harness(self, subjects=(), suites=(), arms=()):
        return engine.Harness("plat71-decode-selftest", self.scratch,
                              list(subjects), list(suites), list(arms), [])

    def emit(self, payload, stream=1):
        """A bash command that writes `payload` to file descriptor `stream`
        byte for byte: it is copied from a file, so no shell or printf escape
        stands between the test and the bytes the engine reads."""
        self.payloads += 1
        data = self.scratch / f"payload-{self.payloads}"
        data.write_bytes(payload)
        return f"cat {shlex.quote(str(data))} >&{stream}"

    @staticmethod
    def script(path, body):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/usr/bin/env bash\n" + body)
        path.chmod(0o755)

    def suite_program(self, suite, body):
        """Make `body` the program `run_suite` runs for `suite`."""
        if "/real_emulators/" in suite:
            self.script(self.repo / "ci/test/tui-real-emulators.sh", body)
        else:
            self.script(self.bin / "nim", body)

    def test_run_suite_grades_output_that_is_not_utf8(self):
        harness = self.harness()
        for case, suite, stream, printed, rc, verdict, causes \
                in RUN_SUITE_CASES:
            with self.subTest(case):
                self.suite_program(
                    suite, f"{self.emit(printed, stream)}\nexit {rc}\n")
                self.assertEqual(harness.run_suite(suite, None),
                                 (verdict, causes))

    def test_a_failed_build_that_prints_ill_formed_bytes_is_reported(self):
        failed = self.emit(b"Error: " + ILL_FORMED + b"\n", 2)
        printed = io.StringIO()
        with mock.patch.dict(os.environ,
                             {"PLAT71_BUILD_TUI": f"{failed}; exit 1"}), \
                contextlib.redirect_stdout(printed):
            built = self.harness().build_binary()
        self.assertFalse(built)
        self.assertIn("Error: " + REPLACED, printed.getvalue())

    def test_a_lane_table_that_prints_ill_formed_bytes_is_read(self):
        flags = self.emit(b"-d:corpus=" + ILL_FORMED + b" --path:src\n")
        self.script(self.repo / "ci/lib/test-lane-files.sh",
                    f"test_lane_extra_flags() {{\n\t{flags}\n}}\n")
        self.assertEqual(engine.lane_flags("tui"),
                         ["-d:corpus=" + REPLACED, "--path:src"])

    def test_a_run_whose_killing_arms_print_ill_formed_bytes_completes(self):
        """Every arm is graded and the summary line is printed, and the
        `because` derived from a replaced cause is the one the next run
        requires — the replacement is the same on every run."""
        subject = "subject.txt"
        committed = "alive\nwell\n"
        (self.repo / subject).write_text(committed)
        (self.repo / NIM_SUITE).parent.mkdir(parents=True)
        (self.repo / NIM_SUITE).write_text("# graded by the stub `nim`\n")
        # Green on the subject as committed; on a planted defect, the failed
        # check prints its ill-formed input.
        failed = self.emit(b"Check failed: " + ILL_FORMED + b"\n")
        passed = self.emit(b"[OK] case\n")
        self.suite_program(NIM_SUITE,
                           f"if grep -q defect {subject}; then\n"
                           f"\t{failed}\n\texit 1\nfi\n{passed}\n")
        arms = [
            ("M1", [(subject, "alive", "defect")], [(NIM_SUITE, None)],
             "the first line is the defect"),
            ("M2", [(subject, "well", "defect")], [(NIM_SUITE, None)],
             "the second line is the defect"),
        ]
        harness = self.harness([subject], [NIM_SUITE], arms)
        # `main` changes into the repository root it grades.
        self.addCleanup(os.chdir, os.getcwd())
        printed = io.StringIO()
        # The argument guard is a separate contract
        # (`ci/test/harness-argument-refusal.sh`), and it reads the real
        # checkout and installs signal handlers: this run grades the scratch
        # tree alone.
        with contextlib.redirect_stdout(printed), \
                mock.patch.object(engine, "refuse_undeclared_arms",
                                  lambda argv, namespace: 0):
            self.assertEqual(harness.record_controls(), 0)
            derived = harness.main(["--derive"], {"ARMS": arms})
            required = harness.main([], {"ARMS": arms})
        out = printed.getvalue()
        self.assertEqual((derived, required), (0, 0), out)
        self.assertEqual(out.count("RESULT: 0 arm(s) not as required: -"), 2,
                         out)
        for arm_id, *_ in arms:
            self.assertRegex(out, rf"(?m)^  {arm_id} +KILLED ")
        self.assertEqual(json.loads(harness.because_path.read_text()),
                         {"M1": REPLACED, "M2": REPLACED})
        self.assertEqual((self.repo / subject).read_text(), committed)


if __name__ == "__main__":
    unittest.main(verbosity=2)
