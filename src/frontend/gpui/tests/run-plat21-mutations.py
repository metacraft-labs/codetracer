#!/usr/bin/env python3
"""PLAT-21 mutation harness — the GPUI vocabulary binding, the pane views, the
shared fact reader and the filed-gap register.

WHAT THIS IS
------------
Each arm applies ONE textual mutation to ONE source file, runs the suite that
grades it, and requires a NAMED case to go red for the arm's OWN reason. Every
arm is reverted and the revert is verified by digest.

THE DISCIPLINE, AND WHERE EACH RULE COMES FROM
----------------------------------------------
`codetracer-specs/Testing/Verification-Harness-Traps.md`, and the machinery is
`run-plat20-mutations.py`'s, deliberately: a second implementation of a harness
is §14's defect one level up, so this file differs from that one in its ARMS,
its subjects and its per-suite environment and nowhere else.

* **Five verdicts, not two** (§1a). `KILLED`, `SURVIVED`, `DID-NOT-COMPILE`,
  `MIS-ATTRIBUTED`, `NO-VERDICT-FOR-KILLER`.
* **`because` is DERIVED, never typed** (§17, §17a, §17b).
* **Two arms may not derive the same `because`** (§17a's closing rule).
* **The needle scan GATES the re-record** (§16).
* **`flock` before any digest** (§14d's corollary).
* **A named behaviour-preserving CONTROL per arm** (§4a, §14).
* **`TOUCHED` names every file an arm's verdict depends on** (§16b, §16c) — the
  seven subjects AND the three suites the arms are graded against.

ONE THING THIS HARNESS NEEDS THAT PLAT-20'S DID NOT
---------------------------------------------------
`test_cross_renderer_panes.nim` opens a REAL recording through a real
`replay-server` child process, and on this host that child cannot load
`libmcr_emulator.so` unless `LD_LIBRARY_PATH` names the directory the Rust
build put it in. PLAT-20 recorded the same fact as its residue 8 and
demonstrated it rather than asserting it. `suite_env` below resolves the
directory by GLOB rather than by a hard-coded hash, and REFUSES to grade that
suite when it cannot find one — a harness that silently graded a suite whose
every case fails for an environmental reason would score every arm `KILLED`
for free, which is the most expensive false green on the page.

USAGE
-----
    run-plat21-mutations.py --needle-scan
    run-plat21-mutations.py --record-control-hashes   # refuses if the scan fails
    run-plat21-mutations.py --derive                  # re-derive every `because`
    run-plat21-mutations.py                           # the graded run
    run-plat21-mutations.py --only G3,U1
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

REPO = Path(__file__).resolve().parents[4]
HARNESS_DIR = Path(__file__).resolve().parent

# --- subjects ---------------------------------------------------------------
GB = "src/frontend/view_vocabulary/gpui_binding.nim"
FR = "src/frontend/view_vocabulary/fact_reader.nim"
PV = "src/frontend/view_vocabulary/pane_views.nim"
GAPS = "src/common/view_vocabulary/gpui_gaps.nim"
MAP = "src/common/view_vocabulary/mappings.nim"
SURF = "src/common/value_presentation/surfaces.nim"
TB = "src/frontend/view_vocabulary/terminal_binding.nim"
KPS = "src/frontend/view_vocabulary/keyboard_pane_scripts.nim"
APG = "src/frontend/tests/apg_keyboard_oracle.nim"
VOC = "src/common/view_vocabulary/vocabulary.nim"

# --- the suites the arms are graded against (§16c) ---------------------------
SUITE_GPUI = "src/frontend/gpui/tests/test_gpui_vocabulary_binding.nim"
SUITE_CROSS = "src/frontend/tui/tests/test_cross_renderer_panes.nim"
SUITE_VOCAB = "src/common/view_vocabulary_test.nim"
SUITE_CHROME = "src/frontend/tests/keyboard_panes_chromium_test.nim"
FIXTURE = "src/frontend/tests/fixtures/keyboard_panes_calc.json"

TOUCHED = [GB, FR, PV, GAPS, MAP, SURF, TB, VOC,
           KPS, APG, FIXTURE,
           SUITE_GPUI, SUITE_CROSS, SUITE_VOCAB, SUITE_CHROME]

CONTROL_HASHES = HARNESS_DIR / "plat21-mutation-control.sha256"
BECAUSE_FILE = HARNESS_DIR / "plat21-mutation-because.json"
LOCK_FILE = REPO / "build" / "plat21-mutations.lock"
NIMCACHE = REPO / "build" / "plat21mut"

GRAMMAR_ARCHIVE = REPO / "build" / "grammars" / "libcodetracer_tui_grammars.a"
TUI_LINK_FLAGS = REPO / "build" / "grammars" / "tui-link-flags.txt"


def tui_flags() -> list[str]:
    """The `tui` lane's own flags, READ rather than restated.

    `ci/lib/test-lane-files.sh` builds them from the same two files; copying
    the strings here would be §14's second copy of a predicate, so the archive
    path and the link flags come from the artefacts the lane reads.
    """
    flags = ["--path:src/frontend/viewmodel",
             f"-d:isonimTuiGrammarArchive={GRAMMAR_ARCHIVE}"]
    if TUI_LINK_FLAGS.is_file():
        for piece in TUI_LINK_FLAGS.read_text().split():
            flags.append(f"--passL:{piece}")
    return flags


SUITE_CMD = {
    SUITE_GPUI: ["--path:src/frontend/viewmodel"],
    SUITE_VOCAB: ["--path:src/frontend/viewmodel"],
    SUITE_CROSS: None,   # resolved at run time by `tui_flags()`
    SUITE_CHROME: ["-d:chronicles_enabled=off", "-d:ctRenderer"],
}


def emulator_dir() -> str | None:
    """Where `replay-server` finds `libmcr_emulator.so`, by GLOB.

    The directory name carries cargo's own metadata hash, so a literal path
    would be a measurement of one build. Returns None when nothing matches,
    and the caller REFUSES rather than grading a suite that cannot start.
    """
    for base in ("debug", "release"):
        root = REPO / "src" / "db-backend" / "target" / base / "build"
        if not root.is_dir():
            continue
        for d in sorted(root.glob("replay-server-*/out")):
            if (d / "libmcr_emulator.so").is_file():
                return str(d)
    return None


def suite_env(suite: str) -> dict:
    env = dict(SUITE_ENV.get(suite, os.environ))
    if suite == SUITE_CROSS:
        d = emulator_dir()
        if d:
            prev = env.get("LD_LIBRARY_PATH", "")
            env["LD_LIBRARY_PATH"] = d + (":" + prev if prev else "")
    return env


@dataclass
class Arm:
    name: str
    path: str
    find: str
    replace: str
    suite: str
    kills: str
    control_find: str
    control_replace: str
    note: str
    because: str = ""


ARMS = [
    # ------------------------------------------------------------------
    # The GPUI binding: tags, escapes, attributes, key transport.
    # ------------------------------------------------------------------
    Arm("G1", GB,
        '  of pkTabs: "nav"\n  of pkCollapsible: "details"',
        '  of pkTabs: "div"\n  of pkCollapsible: "details"',
        SUITE_GPUI,
        "the GPUI tags are NOT the web binding's tags",
        "func gpuiTagFor*(k: ViewKind): string =",
        "func gpuiTagFor*(k: ViewKind): string = ## ctl",
        "The third column emits the SECOND column's tag. If every tag agreed "
        "with the web binding's, this front-end would be the web front-end "
        "pointed at a different backend and the cross-renderer suite would be "
        "comparing one function with itself (§14). Note what does NOT catch "
        "it: `gpuiMapping(pkTabs).target` is `nav -> div, button -> div`, so "
        "the mapping-table case is satisfied by the substring `div`."),

    Arm("G2", GB,
        '          if r.setImageRgba(el, pixels, decoded.width, decoded.height): ""',
        '          if true: ""',
        SUITE_GPUI,
        "the picture is drawn as pixels, at the picture's own size",
        "  for f in nodeFacts(v):",
        "  for f in nodeFacts(v):  # ctl",
        "RE-AIMED 2026-11-21: the escape it used to silence (PLAT21-VG4, "
        "`Image` had no payload) is retired, because the entry carries a "
        "`picture` now. The arm is the retirement's own claim: the picture is "
        "decoded and its pixels never reach the shim, so the `img` element "
        "draws its alt text exactly as it did while the gap was filed — and "
        "nothing reports an error, because the decode succeeded. Only the "
        "shim's own `data-gpui-image` attribute, written on the Rust side when "
        "it accepts pixels, can tell."),

    Arm("G3", GB,
        "    b.renderer.setAttribute(el, factAttributeName(f.field), f.value)",
        "    b.renderer.setAttribute(el, f.field, f.value)",
        SUITE_GPUI,
        "the `disabled` attribute ROUND-TRIPS — PLAT21-VG2, retired",
        "  for f in nodeFacts(v):",
        "  for f in nodeFacts(v):  ## ctl",
        "THE DEFECT ITSELF, re-planted. Writing the plain field names hands "
        "`disabled` to a renderer that rewrites it to `enabled` and folds its "
        "value to the literal `false`. This is the arm that makes "
        "`gpui_gaps.PLAT21-VG2` a measurement rather than a sentence."),

    Arm("G4", GB,
        "  for k in Key:\n    if k != kChar and k != kNone and k != kTab and k != kBackTab and\n       gpuiKeystroke(k).name == ks.name:\n      return press(k)",
        "  for k in Key:\n    if k != kChar and k != kNone and k != kTab and k != kBackTab:\n      return press(k)",
        SUITE_GPUI,
        "motion skips an unavailable option, on this medium too",
        "func keyFromGpuiEvent*(ev: GpuiEvent): KeyPress =",
        "func keyFromGpuiEvent*(ev: GpuiEvent): KeyPress = ## ctl",
        "The event name stops being READ. Every dispatched key becomes the "
        "first member of `Key` that is not `kChar`/`kNone`, so the round trip "
        "through Rust arrives at the wrong `KeyPress`. Without this arm the "
        "name in the event would be decoration."),

    Arm("G5", GB,
        "  b.renderer.addEventListener(el, KeyDownEventName, b.keyHandler(v.id))",
        "  b.renderer.addEventListener(el, \"vockey:enter\", b.keyHandler(v.id))",
        SUITE_GPUI,
        "the render plan reports each entry's contract as event_names",
        "  let contract = keyContract(v.kind)",
        "  let contract = keyContract(v.kind)  # ctl",
        "EVERY LISTENER UNDER THE WRONG NAME. The plan's `event_names` then "
        "reports a name the shim never dispatches a key to — which is the "
        "one thing this tier can say about the keyboard contract from the "
        "RUST side. RE-AIMED 2026-09-23: since PLAT-38 a node has ONE `keydown` "
        "listener and the key rides in the payload, so the old needle (one "
        "listener per contract key, all under one name) had no subject; the "
        "claim it graded — the plan reports the listener the binding "
        "registered — is graded at the registration now."),

    Arm("G6", GB,
        "  discard fireEvent(b.nodes[id], KeyDownEventName, gpuiPayloadFor(k, ch))",
        "  for n in walk(b.model):\n    if n.id == id:\n      b.lastOutcome = applyKey(n, press(k))\n      break",
        SUITE_GPUI,
        "a handled key CROSSED the FFI boundary, and an unclaimed one did not",
        "  b.lastOutcome = ignored()",
        "  b.lastOutcome = ignored()  # ctl",
        "THE DISPATCH STOPS GOING THROUGH THE SHIM. The binding calls "
        "`applyKey` directly instead of `gpui_dispatch_event`.\n\n"
        "**IT SURVIVED ON ITS FIRST RUN, AND THE ARM WAS RIGHT AND THE CASE "
        "WAS WRONG.** It was aimed at 'a key in the contract acts, and a key "
        "outside it does nothing' — which is TRUE of a binding that never "
        "dispatches at all, because `behaviour.applyKey` declines an "
        "unclaimed key by itself. The case meant to prove the transport was "
        "proving something the vocabulary already guarantees "
        "(Verification-Harness-Traps §7a). `GpuiBinding.dispatchCount` is "
        "incremented inside the handler Rust calls back into, and is the one "
        "number only the real path can move; the arm is re-aimed at the case "
        "that reads it."),

    # ------------------------------------------------------------------
    # The shared fact reader. §14's remedy needs its own evidence.
    # ------------------------------------------------------------------
    Arm("G7", FR,
        "              acc.add fact(id, f.field,\n                           r.getAttribute(el, factAttributeName(f.field)))",
        "              acc.add fact(id, f.field,\n                           r.getAttribute(el, f.field))",
        SUITE_GPUI,
        "motion skips an unavailable option, on this medium too",
        "  proc visit(r: R; el: N; acc: var seq[StateFact]) =",
        "  proc visit(r: R; el: N; acc: var seq[StateFact]) =  # ctl",
        "The reader stops using the shared attribute spelling, so every fact "
        "reads back empty while the ids still resolve. A projection that "
        "answers \"\" to everything is §4a's emptied subject: the SET is the "
        "same size and the variety inside it is gone."),

    Arm("G8", FR,
        "      var child = r.firstChild(el)\n      while not child.isNil:\n        visit(r, child, acc)\n        child = r.nextSibling(child)",
        "      var child = r.firstChild(el)\n      while false:\n        visit(r, child, acc)\n        child = r.nextSibling(child)",
        SUITE_GPUI,
        "all sixteen entries render, and the shim builds a valid render plan",
        "proc readAttributeFacts*[R, N](r: R; root: N): seq[StateFact] =",
        "proc readAttributeFacts*[R, N](r: R; root: N): seq[StateFact] = ## ctl",
        "The reader stops descending. One fact comes back instead of "
        "twenty-nine, which is why the first case asserts the COUNT and the "
        "id list rather than 'some facts came back' (§4b)."),

    # ------------------------------------------------------------------
    # The pane views: PLAT-2's pipeline, the option grammar, the escape.
    # ------------------------------------------------------------------
    Arm("G9", PV,
        "    if v.presented.isNil: v.value\n    else: presentText(v.presented, budget)",
        "    v.value",
        SUITE_CROSS,
        "one recorded value renders to the SAME BYTES on all three media",
        "proc variableRow(v: store_types.Variable; path: string;",
        "proc variableRow(v: store_types.Variable; path: string;  ## ctl",
        "**THE PLAT-2 ARM.** The pane stops asking the presenter and uses the "
        "rendering somebody else already made at somebody else's budget — "
        "which is the 'each surface truncating' defect PLAT-2 removed, "
        "arriving in a pane written after it. Note that the three media still "
        "AGREE with each other under this mutation: what catches it is the "
        "assertion that the label is the PRESENTER's answer at this budget."),

    Arm("G10", PV,
        "      disabled: p.line == 0)",
        "      disabled: false)",
        SUITE_CROSS,
        "List: motion skips the tracepoint that could not be located",
        "  let points = vm.points.val",
        "  let points = vm.points.val  # ctl",
        "An unlocatable point becomes choosable. `point_list_vm`'s own comment "
        "says a pane 'must not offer it as a jump target'; the vocabulary's "
        "word for that is `ViewOption.disabled`, and losing it makes GPUI, the "
        "web AND the terminal all agree on the wrong motion."),

    Arm("G11", PV,
        '  result.root = nativeEscape("source", medium, "editor")',
        '  result.root = viewText("source", "editor for " & medium)',
        SUITE_CROSS,
        "the vocabulary panes are expressible and the two native panes are not",
        "proc sourcePaneView*(medium: string): PaneView =",
        "proc sourcePaneView*(medium: string): PaneView =  ## ctl",
        "The source pane stops declaring itself native and becomes a portable "
        "`Text`. That is the lowest-common-denominator drift PLAT-3's risk "
        "note is written against — a milestone claiming the vocabulary covers "
        "an editor — and it is invisible to every assertion about the four "
        "panes that ARE expressible."),

    # ------------------------------------------------------------------
    # The register and the corrected mapping.
    # ------------------------------------------------------------------
    Arm("G12", GAPS,
        '      entries: @[pkImage],\n      subject: gsVocabulary,',
        '      entries: @[],\n      subject: gsVocabulary,',
        SUITE_VOCAB,
        "the retired gaps are a register too, and the shrink is an identity",
        "  RetiredGpuiGaps*: seq[RetiredGpuiGap] = @[",
        "  RetiredGpuiGaps*: seq[RetiredGpuiGap] = @[  ## ctl",
        "A GAP THAT NAMES NO ENTRY. The gate counts ENTRIES, so a register row "
        "with an empty `entries` list satisfies 'each is a named, filed "
        "defect' for free — §4's empty set, inside the instrument that "
        "answers the milestone's verification gate. RE-AIMED 2026-11-21: the "
        "row moved to `RetiredGpuiGaps` when `Image` gained its picture, and "
        "a retired row that forgot its entries is the same loss one register "
        "over — the shrink identity could no longer say what was retired."),

    Arm("G15", MAP,
        '    "a", "code", "pre", "img", "svg"]',
        '    "small", "code", "pre", "img", "svg"]',
        SUITE_GPUI,
        "the pass-through tags are exactly the ones the plan gives a kind of their own",
        "func gpuiPassesThrough*(tag: string): bool = tag in GpuiPassThroughTags",
        "func gpuiPassesThrough*(tag: string): bool = tag in GpuiPassThroughTags  # ctl",
        "THE TWO WRONG ENTRIES PLAT-21 RECORDED AS ITS RESIDUE 1, put back: "
        "`small` listed (the plan classifies it `Div`) and `a` missing (the "
        "plan classifies it `TextContainer`). The count stays sixteen, so a "
        "length assertion cannot see it; only reading every tag's kind off "
        "the plan the Rust side builds can."),

    Arm("G16", GB,
        "        r.setAttribute(el, PictureErrorAttribute, drawn)",
        "        discard drawn",
        SUITE_GPUI,
        "the picture is drawn as pixels, at the picture's own size",
        "    if v.picture.len > 0:",
        "    if v.picture.len > 0:  # ctl",
        "A PICTURE THAT DOES NOT DECODE IS DRAWN AS ITS ALT TEXT IN SILENCE. "
        "The element looks exactly like one with no picture, and the only "
        "thing that says the value carried bytes nobody could draw is gone."),

    Arm("G17", VOC,
        "  v.picture.len == 0 or v.picture.startsWith(PngSignature)",
        "  true",
        SUITE_VOCAB,
        "an Image's picture is PNG bytes, and anything else is refused",
        "func pictureIsPng*(v: ViewNode): bool =",
        "func pictureIsPng*(v: ViewNode): bool =  # ctl",
        "THE PICTURE'S FORMAT STOPS BEING CHECKED. A JPEG's bytes under the "
        "PNG field are then portable, and the first medium to find out is a "
        "renderer's decoder, on the user's screen."),

    Arm("G18", GB,
        "  b.escapes.add GpuiEscape(gapId: gapId, entry: v.kind, nodeId: v.id,\n"
        "                           detail: detail)",
        "  discard (gapId, v, detail)",
        SUITE_GPUI,
        "every entry needing an escape is a filed gap, and every filed gap is taken",
        "proc escapeGapIds*(b: GpuiBinding): seq[string] =",
        "proc escapeGapIds*(b: GpuiBinding): seq[string] =  # ctl",
        "THE CENSUS GOES DEAD. With every gap retired the census answers "
        "EMPTY, which is also what a binding that never records anything "
        "answers — so the gate case plants an escape through the one door and "
        "requires it counted. This arm closes the door, and an escape taken "
        "in future would then be invisible to the gate it exists for."),

    Arm("G13", MAP,
        '  of pkTable: m(msPartial, "table / tr / td — none is in tagMap, and each " &',
        '  of pkTable: m(msAbsent, "table / tr / td — none is in tagMap, and each " &',
        SUITE_VOCAB,
        "GPUI is absent on NO entry, and every row is accounted for",
        "func gpuiMapping*(k: ViewKind): Mapping =",
        "func gpuiMapping*(k: ViewKind): Mapping = ## ctl",
        "PLAT-3's status restored. The measurement PLAT-21 took says a tag "
        "outside `tagMap` classifies as `Div` exactly as `button` does, so "
        "`Table` is `msPartial`; this arm puts the old, falsified status back "
        "and requires the suite to notice."),

    Arm("G14", SURF,
        '    cells: 0,          ## SEE THE NOTE BELOW — a GPU surface has no cells',
        '    cells: 40,         ## SEE THE NOTE BELOW — a GPU surface has no cells',
        SUITE_GPUI,
        "gpui-panel is a declared surface, and it is not a borrowed one",
        "  GpuiPanelBudget* = Budget(",
        "  GpuiPanelBudget* = Budget(  ## ctl",
        "The GPUI surface invents a cell count. A GPU surface's line capacity "
        "is a pixel width divided by a font metric it resolves at paint time, "
        "so a constant here truncates every value against a number with no "
        "provenance."),

    # ------------------------------------------------------------------
    # UNDECLARED ARMS — planted against this milestone's own evidence rather
    # than derived from the deliverable list. PLAT-20's U3 is why: on six
    # milestones an undeclared arm was the only thing that found the real
    # defect.
    # ------------------------------------------------------------------
    Arm("U1", GB,
        "  let first = nthChild(b.nodes[id], 0)\n  if first.isNil: return \"\"\n  textContent(first)",
        "  if b.nodes[id].isNil: return \"\"\n  textContent(b.nodes[id])",
        SUITE_CROSS,
        "…and on a row that HAS children rendered under it",
        "proc ownTextOf*(b: GpuiBinding; id: string): string =",
        "proc ownTextOf*(b: GpuiBinding; id: string): string =  ## ctl",
        "UNDECLARED, AND IT SURVIVED ON ITS FIRST RUN — the prediction in this "
        "note was right. `textContent` on an element CONCATENATES its "
        "descendants, so a `Tree` row with children rendered under it answers "
        "its own label followed by all of theirs. The purity case compared "
        "twelve variable rows and every one of them was a LEAF, so the two "
        "readings were the same string: §4a's emptied subject, with the count "
        "never moving and the VARIETY inside the set missing.\n\n"
        "The repair is in the SUITE, not in the reader. A new case expands a "
        "variable that really has children — through `StateVM.expandedPaths`, "
        "the signal both other front-ends read — and compares that row, with a "
        "§4 floor asserting such a variable exists in the recording at all."),

    Arm("U2", FR,
        "        let kindName = r.getAttribute(el, ViewKindAttribute)",
        '        let kindName = r.getAttribute(el, "data-kind")',
        SUITE_CROSS,
        "the state pane renders the same state on all three media",
        "      let id = r.getAttribute(el, ViewIdAttribute)",
        "      let id = r.getAttribute(el, ViewIdAttribute)  # ctl",
        "UNDECLARED, and it is §14's cost measured rather than argued. The "
        "READER is shared by two of the three arms, so this breaks the web "
        "column and the GPUI column IDENTICALLY — a pairwise comparison of "
        "those two would stay green. The terminal arm reads isonim-tui's "
        "widget objects and cannot move, which is the whole reason the "
        "comparison is three-way. Note the mutation is on the READER's use of "
        "the constant and not on the constant: changing the constant moves the "
        "WRITER too and is invisible, which is the trap this arm is shaped "
        "around."),

    Arm("U3", PV,
        "  let selected = vm.selectedPath.val\n  var cursor = 0",
        "  let selected = \"\"\n  var cursor = 0",
        SUITE_CROSS,
        "the state pane's cursor comes from StateVM.selectedPath",
        "  let visible = visibleRows(tree)",
        "  let visible = visibleRows(tree)  # ctl",
        "UNDECLARED, AND IT SURVIVED ON ITS FIRST RUN — the prediction in this "
        "note was right. The state pane stops deriving its cursor from "
        "`StateVM.selectedPath` — the signal the terminal's "
        "`variables_binding.publishSelection` writes and the desktop's state "
        "view reads — and takes 0 always. Every case in the suite started from "
        "a session whose `selectedPath` IS empty, so all of them stayed green: "
        "§7a exactly, a deliberate derivation argued in a doc comment with "
        "nothing that could tell it from its opposite.\n\n"
        "The repair is in the SUITE. A new case publishes the THIRD "
        "variable's path into the signal and requires the cursor to be row 3 "
        "on all three media — the third rather than the first, so a cursor "
        "answering 0 or 1 for any reason is still wrong."),
    # ------------------------------------------------------------------
    # The browser's two oracles: the fixture the C suite exports, the web
    # binding in Chromium, and the W3C reference widgets.
    # ------------------------------------------------------------------
    Arm("K1", KPS,
        "    for o in v.options: opts.add %(o.disabled)",
        "    for o in v.options: opts.add %false",
        SUITE_CROSS,
        "the panes and the terminal's answers equal the committed fixture",
        "proc encodeView*(v: ViewNode): JsonNode =",
        "proc encodeView*(v: ViewNode): JsonNode =  # ctl",
        "THE EXPORT LOSES AN OPTION'S AVAILABILITY. The browser would then "
        "render a tracepoint list with every point choosable and — because "
        "the terminal's answers travel in the same file — compare it with "
        "answers taken over a list that skipped one. The committed fixture is "
        "what stands between the two, so the C case must see the export "
        "differ from it."),

    Arm("K2", KPS,
        '    step("calltrace", kDown), step("calltrace", kEnd),',
        '    step("calltrace", kDown), step("calltrace", kUp),',
        SUITE_CROSS,
        "the panes and the terminal's answers equal the committed fixture",
        "  PaneScript(pane: \"calltrace\", steps: @[",
        "  PaneScript(pane: \"calltrace\", steps: @[  # ctl",
        "THE SCRIPT CHANGES UNDER A FIXTURE RECORDED WITH THE OLD ONE. The "
        "browser suite reads the scripts from the same module, so it would "
        "press the new keys against the old answers; the C case is the one "
        "that notices the answers no longer belong to the keys."),

    Arm("K3", KPS,
        "                                  disabled: d.getBool)",
        "                                  disabled: false)",
        SUITE_CHROME,
        "the pointList pane in Chromium answers every key as the terminal's widgets did",
        "proc decodeView*(j: JsonNode): ViewNode =",
        "proc decodeView*(j: JsonNode): ViewNode =  # ctl",
        "THE BROWSER'S VIEW LOSES THE DISABLED POINT. The web binding then "
        "lands on the point the terminal skipped, which is the comparison the "
        "browser arm exists to make — against isonim-tui's answers, not "
        "against the vocabulary's."),

    Arm("K4", APG,
        "    discard lb.widget.focusItem(el)",
        "    discard el",
        SUITE_CHROME,
        "the reference widgets agree on every key but the pinned findings",
        "proc syncListbox*(lb: ApgListbox; index: int) =",
        "proc syncListbox*(lb: ApgListbox; index: int) =  # ctl",
        "THE REFERENCE LISTBOX IS NOT PUT IN THE TERMINAL'S STATE before a "
        "key, so every transition after the first starts from wherever the "
        "last one left it — the per-key judgement becomes a whole-script one "
        "and a divergence on one key leaks into the next."),

    Arm("K5", APG,
        '              if expanded($getAttr(dom, "data-node")): "true" else: "false")',
        '              "false")',
        SUITE_CHROME,
        "the reference widgets agree on every key but the pinned findings",
        "proc syncTree*(t: ApgTree; expanded: proc(id: string): bool; cursor: int) =",
        "proc syncTree*(t: ApgTree; expanded: proc(id: string): bool; cursor: int) =  # ctl",
        "THE REFERENCE TREE IS NEVER OPENED to the terminal's expansion, so "
        "Left on an open `__builtins__` is judged on a closed one, where the "
        "W3C tree moves to the parent instead of closing it."),

    Arm("K6", SUITE_CHROME,
        '                       "terminal_binding", "sendKey"]',
        '                       ]',
        SUITE_CHROME,
        "the fixture and the independence scan",
        "  OracleText = staticRead(\"apg_keyboard_oracle.nim\")",
        "  OracleText = staticRead(\"apg_keyboard_oracle.nim\")  # ctl",
        "THE INDEPENDENCE SCAN LOSES HALF ITS LIST (§30a). A glue that "
        "reached for the binding's `sendKey` would agree with the vocabulary "
        "for the vocabulary's reasons, and the scan would no longer say so; "
        "the cardinality assertion is what sees the list shrink."),

    Arm("K7", SUITE_CHROME,
        "    await ctPress(selectorFor(st.target), playwrightKey(st.key))",
        '    await ctPress("", playwrightKey(st.key))',
        SUITE_CHROME,
        "the state pane in Chromium answers every key as the terminal's widgets did",
        "proc caseWebArm(entry: JsonNode) {.async.} =",
        "proc caseWebArm(entry: JsonNode) {.async.} =  # ctl",
        "THE BROWSER'S KEY IS NOT AIMED AT THE PANE. It goes to whatever holds "
        "focus — the page body — and the pane does not move. The case is "
        "meant to see a pane that did not answer a key the terminal answered, "
        "which is the browser input pipeline's half of the claim."),
]


# ---------------------------------------------------------------------------
# plumbing — PLAT-20's, unchanged except for the per-suite environment
# ---------------------------------------------------------------------------

def digest(rel: str) -> str:
    return hashlib.sha256((REPO / rel).read_bytes()).hexdigest()


def take_lock():
    LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
    LOCK_FILE.touch(exist_ok=True)
    fh = open(LOCK_FILE, "r+")
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("REFUSED: another run holds the lock. Nothing was mutated.")
        sys.exit(3)
    return fh


def needle_scan() -> list[str]:
    """Every arm whose needles are unaimed, or whose shape cannot be applied.

    TWO checks, and the second was added on 2026-09-16 after arm U3 scored
    CONTROL-HARNESS-FAILURE.

    1. **EXACTLY ONCE, not at least once** (§16). An arm whose needle occurs
       twice has two targets and hits neither.

    2. **A NEEDLE MUST END AT A LINE END.** Every control in this harness (and
       several arms in every harness in this repository) works by APPENDING a
       comment marker — `# ctl` — to the matched text. If the needle is a
       PREFIX of a longer line, appending a comment marker comments out the
       REST OF THAT LINE, and the "behaviour-preserving" control stops being
       behaviour-preserving. U3's control matched

           let tabs = viewTabs("state.tabs", stateTabOptions(),

       of a line that continues `selected = ord(tab))`, so the control produced
       an unterminated call, the suite did not compile, the killer case had no
       verdict, and the harness reported CONTROL-HARNESS-FAILURE — a line that
       reads like a flake and is a real defect in the instrument.

       The scan can see this statically, which is why it is here and not in a
       reviewer's head: if the matched text is not followed by a newline (or by
       whitespace then a newline), the arm is refused. Audited across all
       seventeen arms when it was written: **exactly one** was in that shape.
    """
    bad = []
    for arm in ARMS:
        text = (REPO / arm.path).read_text()
        for label, needle in (("find", arm.find),
                              ("control_find", arm.control_find)):
            n = text.count(needle)
            if n != 1:
                bad.append(f"{arm.name}: `{label}` occurs {n} times in "
                           f"{arm.path}, expected exactly 1")
                continue
            end = text.index(needle) + len(needle)
            nl = text.find("\n", end)
            rest = text[end:nl if nl >= 0 else len(text)]
            if rest.strip():
                bad.append(
                    f"{arm.name}: `{label}` is a PREFIX of a longer line in "
                    f"{arm.path} — the rest is {rest.strip()!r}. Appending a "
                    f"comment marker would comment it out, so the edit is not "
                    f"the edit the arm describes.")
    return bad


def report_needle_scan() -> int:
    bad = needle_scan()
    if bad:
        print("NEEDLE SCAN FAILED — these arms are unaimed and cannot be "
              "killed:")
        for b in bad:
            print("  " + b)
        return 1
    print(f"needle scan: {len(ARMS)} arm(s), every `find` and `control_find` "
          f"occurs exactly once")
    return 0


def check_control_hashes() -> bool:
    if not CONTROL_HASHES.exists():
        print("NO CONTROL DIGESTS — run --record-control-hashes first.")
        return False
    # **PARSE THE FILE FIRST, THEN COMPARE OVER THE UNION.** Walking the
    # recorded file's lines alone made this check one-sided: a path in
    # `TOUCHED` that had never been recorded was simply never visited, so a
    # newly added subject — or a newly added suite, which is the half of
    # `TOUCHED` that grows most often — passed the gate silently until somebody
    # happened to re-record. `write_control_hashes` writes exactly `TOUCHED`,
    # so the union of "what is recorded" and "what this harness compares" is
    # the set over which BOTH directions of a disagreement are visible: a
    # subject with no digest, and a digest for something that is no longer a
    # subject. Either one means the file and the harness have drifted apart,
    # and neither may pass.
    recorded = {}
    for line in CONTROL_HASHES.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        want, rel = line.split(None, 1)
        recorded[rel.strip()] = want
    subjects = set(TOUCHED)
    ok = True
    for rel in sorted(set(recorded) | subjects):
        if rel not in recorded:
            print(f"CONTROL DIGEST ABSENT: {rel} is compared by this harness "
                  f"but has no recorded digest — run --needle-scan, review, "
                  f"then --record-control-hashes (§16)")
            ok = False
            continue
        if rel not in subjects:
            print(f"CONTROL DIGEST STALE: {rel} is recorded but not compared "
                  f"by this harness — re-run --record-control-hashes (§16)")
            ok = False
            continue
        want = recorded[rel]
        have = digest(rel)
        if have != want:
            print("CONTROL DIGEST MOVED — the tree is not at the control "
                  "bytes; nothing was mutated.")
            print(f"  {rel}\n      recorded {want[:8]}…   on disk {have[:8]}…")
            ok = False
    return ok


CONTROL_HEADER = """\
# Control digests for run-plat21-mutations.py.
#
# The bytes every arm restores to, and the bytes every arm's verdict was taken
# against. BOTH HALVES OF `TOUCHED` are here — the seven mutation subjects AND
# the three suites the arms are graded by — which is
# Verification-Harness-Traps §16c's gap paid rather than inherited.
#
# Recorded AFTER running the pre-commit hooks over every file (§16e): a
# formatter that rewrites a file invalidates any digest recorded over it, so
# reading the files proves nothing and running the hooks is the evidence.
#
# Refreshed with --record-control-hashes, which the needle scan GATES (§16).
"""


def write_control_hashes():
    lines = [f"{digest(rel)}  {rel}" for rel in TOUCHED]
    CONTROL_HASHES.write_text(CONTROL_HEADER + "\n".join(lines) + "\n")
    print(f"recorded {len(lines)} control digest(s) to "
          f"{CONTROL_HASHES.relative_to(REPO)}")


def run_suite(suite: str) -> tuple[int, str]:
    """One run of `suite`, its output kept in the run log."""
    rc, out = _run_suite(suite)
    keep_run_output(suite, out, f"rc {rc}")
    return rc, out


def _run_suite(suite: str) -> tuple[int, str]:
    NIMCACHE.mkdir(parents=True, exist_ok=True)
    stem = Path(suite).stem
    flags = SUITE_CMD[suite]
    if flags is None:
        flags = tui_flags()
    if suite == SUITE_CHROME:
        # The `renderer-chromium` lane's own two steps: `nim js` for the
        # browser target (no `-d:nodejs`), then the page runner, which
        # delivers the suite's keys through Chromium's input pipeline.
        out_js = f"{NIMCACHE}/{stem}.js"
        c = subprocess.run(["nim", "js", "--hints:off", "--warnings:off",
                            f"--nimcache:{NIMCACHE}/{stem}", f"-o:{out_js}"]
                           + flags + [suite], cwd=REPO, capture_output=True,
                           text=True, timeout=3600)
        if c.returncode != 0:
            return c.returncode, c.stdout + c.stderr
        p = subprocess.run(["node", "src/frontend/tests/chromium-run.mjs",
                            out_js], cwd=REPO, capture_output=True,
                           text=True, timeout=3600)
        return p.returncode, p.stdout + p.stderr
    cmd = ["nim", "c", "-r", "--hints:off", "--warnings:off",
           f"--nimcache:{NIMCACHE}/{stem}",
           f"-o:{NIMCACHE}/{stem}.out"] + flags + [suite]
    p = subprocess.run(cmd, cwd=REPO, capture_output=True, text=True,
                       timeout=3600, env=suite_env(suite))
    return p.returncode, p.stdout + p.stderr


def artifact_digest(suite: str):
    """The digest of what `_run_suite` built for `suite` (the binary, or the
    page script for the Chromium suite), or `None` when nothing was built."""
    stem = Path(suite).stem
    built = NIMCACHE / (f"{stem}.js" if suite == SUITE_CHROME else f"{stem}.out")
    return hashlib.sha256(built.read_bytes()).hexdigest() if built.is_file() else None


def failure_lines_for(out: str, case: str) -> list[str]:
    block: list[str] = []
    for line in out.splitlines():
        s = line.strip()
        if s.startswith("[OK]") or s.startswith("[FAILED]"):
            name = s.split("] ", 1)[-1]
            if name == case:
                return block
            block = []
            continue
        block.append(s)
    return []


def verdict_for(out: str, case: str) -> str | None:
    for line in out.splitlines():
        s = line.strip()
        if s.startswith("[OK] ") and s[5:] == case:
            return "OK"
        if s.startswith("[FAILED] ") and s[9:] == case:
            return "FAILED"
    return None


def apply_patch(rel: str, find: str, replace: str):
    path = REPO / rel
    text = path.read_text()
    assert text.count(find) == 1, f"needle not unique in {rel}"
    path.write_text(text.replace(find, replace, 1))


def restore(rel: str, original: str):
    (REPO / rel).write_text(original)


def load_because() -> dict:
    if BECAUSE_FILE.exists():
        return json.loads(BECAUSE_FILE.read_text())
    return {}


def derive(selected: list[Arm]) -> int:
    derived = {}
    for arm in selected:
        run_log_tag(arm.name)
        original = (REPO / arm.path).read_text()
        try:
            apply_patch(arm.path, arm.find, arm.replace)
            rc, out = run_suite(arm.suite)
        finally:
            restore(arm.path, original)
        lines = failure_lines_for(out, arm.kills)
        checks = [l[l.index("Check failed:"):] for l in lines
                  if "Check failed:" in l]
        if not checks:
            print(f"{arm.name}: NO `Check failed:` line for '{arm.kills}' — "
                  f"cannot derive a `because`.")
            print("   verdict was:", verdict_for(out, arm.kills))
            continue
        text = re.sub(r"\s+", " ", checks[0]).strip()
        derived[arm.name] = text
        print(f"{arm.name}: because = {text}")
    seen: dict[str, str] = {}
    clash = False
    for name, text in derived.items():
        if text in seen:
            print(f"REFUSED: {name} and {seen[text]} derived the same "
                  f"`because`; an arm must not be attributable to a case it "
                  f"did not break.")
            clash = True
        seen[text] = name
    if clash:
        return 2
    existing = load_because()
    existing.update(derived)
    BECAUSE_FILE.write_text(json.dumps(existing, indent=2, sort_keys=True)
                            + "\n")
    print(f"wrote {len(derived)} derived `because` string(s) to "
          f"{BECAUSE_FILE.relative_to(REPO)}")
    return 0


def grade(selected: list[Arm]) -> int:
    because = load_because()
    missing = [a.name for a in selected if a.name not in because]
    if missing:
        print(f"REFUSED: no derived `because` for {', '.join(missing)}. "
              f"Run --derive first; a typed one is a second copy of the code "
              f"(§17a).")
        return 2

    results = []
    for arm in selected:
        run_log_tag(arm.name)
        original = (REPO / arm.path).read_text()
        before = hashlib.sha256(original.encode()).hexdigest()

        try:
            apply_patch(arm.path, arm.find, arm.replace)
            rc, out = run_suite(arm.suite)
            mutant_digest = artifact_digest(arm.suite)
        finally:
            restore(arm.path, original)
        after = hashlib.sha256((REPO / arm.path).read_bytes()).hexdigest()
        if after != before:
            results.append((arm, "HARNESS-FAILURE",
                            "the revert did not restore the bytes"))
            continue

        if "Error: " in out and "[OK]" not in out and "[FAILED]" not in out:
            results.append((arm, classify_unfinished_run(out), ""))
            continue

        v = verdict_for(out, arm.kills)
        if v is None:
            results.append((arm, "NO-VERDICT-FOR-KILLER",
                            "the run told you nothing"))
            continue
        if v == "OK":
            # **A SURVIVOR IS FIRST CHECKED TO HAVE BEEN BUILT.** Eight arms of
            # this harness once SURVIVED and were all KILLED, unchanged, on the
            # next run: their killing cases are specific and fail on the mutant.
            # A suite that ran a binary the mutant never reached reads exactly
            # like a weak test, so the unmutated tree is built again and
            # compared: the same bytes mean the grade measured nothing.
            run_suite(arm.suite)
            if mutant_digest is not None and artifact_digest(arm.suite) == mutant_digest:
                results.append((arm, "MUTANT-NOT-BUILT",
                                "the suite ran the unmutated build"))
                continue
            results.append((arm, "SURVIVED", ""))
            continue

        raw = failure_lines_for(out, arm.kills)
        lines = " ".join(l[l.index("Check failed:"):] if "Check failed:" in l
                         else l for l in raw)
        lines = re.sub(r"\s+", " ", lines)
        if because[arm.name] not in lines:
            results.append((arm, "MIS-ATTRIBUTED",
                            f"expected: {because[arm.name]}"))
            continue

        try:
            apply_patch(arm.path, arm.control_find, arm.control_replace)
            crc, cout = run_suite(arm.suite)
        finally:
            restore(arm.path, original)
        cafter = hashlib.sha256((REPO / arm.path).read_bytes()).hexdigest()
        if cafter != before:
            results.append((arm, "HARNESS-FAILURE",
                            "the control revert did not restore the bytes"))
            continue
        if verdict_for(cout, arm.kills) != "OK":
            results.append((arm, "CONTROL-HARNESS-FAILURE",
                            "the behaviour-preserving control reddened the "
                            "killer case"))
            continue

        results.append((arm, "KILLED", ""))

    print()
    print("| arm | subject | verdict | note |")
    print("|-----|---------|---------|------|")
    for arm, verdict, note in results:
        print(f"| {arm.name} | {Path(arm.path).name} | **{verdict}** | "
              f"{note} |")
    killed = sum(1 for _, v, _ in results if v == "KILLED")
    print()
    print(f"{killed} of {len(results)} KILLED")
    return 0 if killed == len(results) else 1


sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "ci" / "lib"))
from harness_guard import refuse_undeclared_arms  # noqa: E402
from harness_guard import keep_run_output, run_log_start, run_log_tag  # noqa: E402
from harness_guard import classify_unfinished_run  # noqa: E402
from harness_guard import shim_suite_envs  # noqa: E402

# The suites that load isonim-gpui's shim IN THE TEST PROCESS, by the lane
# that owns each. They run with that lane's run library path
# (`test_lane_run_library_path`), and a shim that is not built is a refusal,
# not a run that could not start (`ci/lib/harness_guard.py`).
SHIM_SUITES = {SUITE_GPUI: "gpui-shell", SUITE_CROSS: "tui"}
SUITE_ENV = {}


def prepare_suite_env():
    envs, why = shim_suite_envs(SHIM_SUITES, root=REPO)
    if envs is None:
        print(f"REFUSING TO RUN: {why}")
        return False
    SUITE_ENV.update(envs)
    return True


def main() -> int:
    # AN UNDECLARED ARM ID, OR AN EMPTY `--only=`, IS REFUSED before anything
    # is touched (`ci/lib/harness_guard.py`).
    refused = refuse_undeclared_arms(sys.argv[1:], globals())
    if refused:
        return refused
    ap = argparse.ArgumentParser()
    ap.add_argument("--needle-scan", action="store_true")
    ap.add_argument("--record-control-hashes", action="store_true")
    ap.add_argument("--derive", action="store_true")
    ap.add_argument("--only", default="")
    args = ap.parse_args()

    fh = take_lock()

    if args.needle_scan:
        return report_needle_scan()

    if args.record_control_hashes:
        rc = report_needle_scan()
        if rc:
            return rc
        write_control_hashes()
        return 0

    rc = report_needle_scan()
    if rc:
        return rc
    if not check_control_hashes():
        return 3
    if not prepare_suite_env():
        return 2
    run_log_start("plat21", REPO)

    # REFUSE rather than grade a suite that cannot start. See the header: an
    # environment in which every case of `test_cross_renderer_panes.nim` fails
    # would score every arm graded against it KILLED for free.
    selected = ARMS
    if args.only:
        want = {s.strip() for s in args.only.split(",")}
        selected = [a for a in ARMS if a.name in want]
        if not selected:
            print(f"no arm matches {args.only}")
            return 2
    if any(a.suite == SUITE_CROSS for a in selected) and not emulator_dir():
        print("REFUSED: libmcr_emulator.so was not found under "
              "src/db-backend/target/*/build/replay-server-*/out, so "
              "replay-server cannot start and every case of the "
              "cross-renderer suite would fail for an environmental reason. "
              "Build the backend (`cd src/db-backend && cargo build`) or run "
              "with --only over the arms that do not need it.")
        return 4

    if args.derive:
        return derive(selected)
    return grade(selected)


if __name__ == "__main__":
    sys.exit(main())
