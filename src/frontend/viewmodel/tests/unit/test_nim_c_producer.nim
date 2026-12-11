## test_nim_c_producer.nim — the Nim producer of the Generated Code Listing's
## `nim.c` target (`GUI/Debugging-Features/Generated-Code-Listing.md` §13.4).
##
## Two inputs, both real Nim output:
##   * an excerpt in the exact shape Nim 2.2's C backend writes with
##     `--lineDir:on` — the `FX_` table, then `#line` before each statement —
##     so the anchor arithmetic is asserted row by row;
##   * when CodeTracer's native Nim example recording is checked out beside
##     this repository (`codetracer-example-recordings/nim/flow_test`), the
##     generated C it bundles: every directive's run is anchored, the anchors
##     pass `generated_code_anchors.validate`, and the module's own C file is
##     the one chosen for its source. Without the checkout that case says so
##     and is skipped (the excerpt still runs);
##   * Edit mode's source, the compiler run now
##     (`native_nim_c_compiler`): a two-proc file compiled with the `nim` on
##     the PATH, its own C file chosen and anchored at its lines. Without a
##     `nim` that case says so and is skipped.
##
## No mocks: a producer is a pure function of the compiler's text, and the
## compile is the real compiler's.
import std/[strutils, tables, unittest]
when not defined(js):
  import std/[os, tempfiles]
  import ../../host/native_nim_c_compiler

import ../../viewmodels/generated_code_vm
import ../../viewmodels/generated_code_anchors
import ../../viewmodels/c_formatter
import ../../viewmodels/low_level_syntax
import ../../viewmodels/nim_c_producer
import ../../store/types
import ../../host/nim_c_compile_plan

const Excerpt = """#define FX_0 "/nix/store/x-nim/lib/system.nim"
#define FX_1 "/home/u/project/flow_test.nim"
#include "nimbase.h"
N_LIB_PRIVATE N_NIMCALL(void, compute)(NI n) {
#line 6 FX_1
	NI result = 0;
#line 7 FX_1
	for (NI i = 1; i <= n; ++i) {
#line 8 FX_1
		result += i * i;
	}
#line 444 FX_0
	nimln_(444);
}
"""

suite "the Nim producer reads the generated C's line directives":

  test "the FX table and the directives":
    let lines = Excerpt.splitLines()
    let files = fileTable(lines)
    check files["FX_0"] == "/nix/store/x-nim/lib/system.nim"
    check files["FX_1"] == "/home/u/project/flow_test.nim"
    let ds = lineDirectives(lines)
    check ds.len == 4
    check ds[0].row == 4 and ds[0].line == 6 and
          ds[0].path == "/home/u/project/flow_test.nim"
    check ds[3].path == "/nix/store/x-nim/lib/system.nim" and ds[3].line == 444

  test "rows are the file's lines; each directive's run is one coarse anchor":
    let l = nimCListing(Excerpt, "/home/u/project/flow_test.nim")
    check l.targetId == NimCTargetId
    check l.producer == NimCProducer
    check l.formattedC
    check l.rows.len == 14
    check l.rows[5].text == "  NI result = 0;"
    check l.rows[9].text == "    result += i * i;"
    let raw = nimCListing(Excerpt, "/home/u/project/flow_test.nim", autoFormat = false)
    check not raw.formattedC
    check raw.rows[5].text == "\tNI result = 0;"
    check l.rows.len == 14 and l.rows[13].index == 13
    check l.anchors.len == 4
    # `#line 6` opens rows 4..5; `#line 7` rows 6..7; `#line 8` rows 8..10;
    # `#line 444` rows 11..13, the file's end.
    check (l.anchors[0].generatedFirst, l.anchors[0].generatedLast) == (4, 5)
    check (l.anchors[1].generatedFirst, l.anchors[1].generatedLast) == (6, 7)
    check (l.anchors[2].generatedFirst, l.anchors[2].generatedLast) == (8, 10)
    check (l.anchors[3].generatedFirst, l.anchors[3].generatedLast) == (11, 13)
    check l.anchors[2].sources == @[SourceRegion(
      path: "/home/u/project/flow_test.nim", startLine: 8, endLine: 8)]
    for a in l.anchors:
      check a.fidelity == mfCoarse
    # The rows before the first directive are a gap, not an anchor.
    check l.anchors[0].generatedFirst == 4
    # What `LowLevelCodeVM.showGeneratedListing` installs must validate.
    check validate(l.anchors, l.support).len == 0

  test "a Source Map v3 anchors a C file with no directives":
    # The codetracer compiler's form (`--sourcemap:on`): line 0 unmapped,
    # lines 1 and 2 from /a.nim:2 (`AACA` moves the original line by +1,
    # `AAAA` keeps it), line 3 unmapped, line 4 from /a.nim:3.
    let map = """{"version": 3, "file": "@ma.nim.c", "sources": ["/a.nim"],
                  "names": [], "mappings": ";AACA;AAAA;;AACA"}"""
    check mapRowsOf(map) == @[newSeq[MappedPosition](),
                              @[(path: "/a.nim", line: 2)],
                              @[(path: "/a.nim", line: 2)],
                              newSeq[MappedPosition](),
                              @[(path: "/a.nim", line: 3)]]
    let c = "#include \"nimbase.h\"\nint a;\nint b;\n\nint c;\n"
    let l = nimCListing(c, "/a.nim", map)
    check l.anchors.len == 2
    check (l.anchors[0].generatedFirst, l.anchors[0].generatedLast) == (1, 2)
    check l.anchors[0].sources[0].startLine == 2
    check (l.anchors[1].generatedFirst, l.anchors[1].generatedLast) == (4, 4)
    check validate(l.anchors, l.support).len == 0
    check directiveCount(c, "/a.nim", map) == 2
    # Directives win over a map; a map that is not v3 is no map.
    check nimCListing(Excerpt, "/home/u/project/flow_test.nim", map).anchors.len == 4
    check mapRowsOf("""{"version": 2, "mappings": "AACA"}""").len == 0
    check mapRowsOf("not json").len == 0
    check nimCFileFor("/a.nim", [(path: "x.nim.c", text: c, map: ""),
                                 (path: "a.nim.c", text: c, map: map)]) == "a.nim.c"
    check mapPathOf("/c/@ma.nim.c") == "/c/@ma.nim.c.map"

  test "a C line names every Nim line its segments name; its own call's first":
    # The fork piles zero-width segments at one column as it emits a node:
    # this line's run lines 1, 60, 61, 62 in that order (`AAAA`, then `AA2DA`
    # +59, then `AACA` +1 twice), and its text names line 60 — the
    # statement the row's C is for (codetracer's `nim_sudoku_solver`, whose
    # `nimln_(60);{` carries 90 such segments, the first naming line 1).
    let map = """{"version": 3, "sources": ["/s.nim"], "names": [],
                  "mappings": "AAAA,AA2DA,AACA,AACA"}"""
    check mapRowsOf(map) == @[@[(path: "/s.nim", line: 1), (path: "/s.nim", line: 60),
                                (path: "/s.nim", line: 61), (path: "/s.nim", line: 62)]]
    let l = nimCListing("\tnimln_(60);{\n", "/s.nim", map)
    check l.anchors.len == 1
    # The call's line first, alone (the row's cross-reference); the rest
    # merged by file.
    check l.anchors[0].sources == @[
      SourceRegion(path: "/s.nim", startLine: 60, endLine: 60),
      SourceRegion(path: "/s.nim", startLine: 1, endLine: 1),
      SourceRegion(path: "/s.nim", startLine: 61, endLine: 62)]
    check validate(l.anchors, l.support).len == 0
    # Without a call on the line, the first named position leads.
    let plain = nimCListing("\t{\n", "/s.nim", map)
    check plain.anchors[0].sources[0] ==
      SourceRegion(path: "/s.nim", startLine: 1, endLine: 1)

  test "the module's own C file is the one whose directives name it most":
    let own = Excerpt
    let other = "#define FX_0 \"/home/u/project/flow_test.nim\"\n" &
                "#line 3 FX_0\nx();\n"
    check nimCFileFor("/home/u/project/flow_test.nim",
                      [(path: "a.nim.c", text: other),
                       (path: "b.nim.c", text: own)]) == "b.nim.c"
    check nimCFileFor("/nowhere.nim", [(path: "b.nim.c", text: own)]) == ""
    check isGeneratedNimC("/c/@mflow_test.nim.c")
    check not isGeneratedNimC("/c/flow_test.nim")

  test "formatGeneratedC splits multi-statement Nim C lines, keeps for-headers and macros intact, and preserves tokens":
    proc nonWs(s: string): string =
      for ch in s:
        if ch notin {' ', '\t', '\r', '\n'}: result.add ch
    let rawC =
      "#define nimfr_(proc, file) \\\n" &
      "\tTFrame FR_; \\\n" &
      "\tFR_.procname = proc;\n" &
      "N_LIB_PRIVATE N_NIMCALL(void, demo)(NI n) {\n" &
      "\tNI i_1;\n" &
      "\t\tnimlf_(2, \"/s.nim\");i_1 = ((NI) 0);\n" &
      "\tfor (NI k = 0; k < n; ++k) {\n" &
      "\t\tnimln_(4);if (k > 1) { goto LA3_; }\n" &
      "\t}\n" &
      "\tLA3_: ;\n" &
      "\tpopFrame();\n" &
      "}\n"
    let fmt = formatGeneratedC(rawC)
    # Every non-whitespace token is preserved byte-for-byte in exact order.
    var joined = ""
    for r in fmt.rows: joined.add r.text & "\n"
    check nonWs(joined) == nonWs(rawC)
    # Multi-line `#define ... \` stays intact (rows 0..2).
    check fmt.rows[0].text == "#define nimfr_(proc, file) \\"
    check fmt.rows[1].text == "  TFrame FR_; \\"
    check fmt.rows[2].text == "  FR_.procname = proc;"
    # Raw line 6 (1-based) `\t\tnimlf_(2, "/s.nim");i_1 = ((NI) 0);` splits into
    # two formatted rows, with `primaryFormattedRow` selecting the assignment.
    let rowsOf6 = fmt.rawToFormatted[6]
    check rowsOf6.len == 2
    check fmt.rows[rowsOf6[0]].text == "  nimlf_(2, \"/s.nim\");"
    check fmt.rows[rowsOf6[0]].span.isBookkeeping
    check fmt.rows[rowsOf6[1]].text == "  i_1 = ((NI) 0);"
    check not fmt.rows[rowsOf6[1]].span.isBookkeeping
    check fmt.primaryFormattedRow(6) == rowsOf6[1]
    check fmt.rawLine1OfFormattedRow(rowsOf6[1]) == 6
    # Negative control: `for (NI k = 0; k < n; ++k) {` semicolons inside `(...)`
    # NEVER split the header across rows!
    let rowsOf7 = fmt.rawToFormatted[7]
    check rowsOf7.len == 1
    check fmt.rows[rowsOf7[0]].text == "  for (NI k = 0; k < n; ++k) {"
    # Label `LA3_: ;` outdents cleanly by one level relative to body statements.
    let rowsOf10 = fmt.rawToFormatted[10]
    check fmt.rows[rowsOf10[0]].text == "LA3_: ;"

  test "column-level Source Map v3 VLQ segments compose onto split formatted C rows and validate":
    # Raw line 0: `nimln_(10);x = y + 1;`
    # Segment 1 at col 0 (`AAAA` -> source 0, line 1, col 0; wait: +9 lines = `AASA` -> line 10):
    # Segment 2 at col 11 (`WACA` -> genCol +11, source +0, origLine +1 -> line 11, origCol +0):
    # VLQ check: 11 -> (11 << 1) = 22 -> base64[22] = 'W'; 0 -> 'A'; +1 -> (1 << 1) = 2 -> 'C'; 0 -> 'A'.
    let c = "N_LIB_PRIVATE void f(void) {\n\tnimln_(10);x = y + 1;\n}\n"
    # Raw line 0 unmapped; raw line 1: col 1 (`CASA` -> genCol=1, src=0, line=0+9+1=10, col=0),
    # then col 12 (`WACA` -> genCol=1+11=12, src=0, line=10+1=11, col=0).
    let map = """{"version": 3, "sources": ["/p.nim"], "names": [],
                  "mappings": ";CASA,WACA;"}"""
    let groups = mapColumnGroupsOf(map)
    check groups.len == 3
    check groups[1].len == 2
    check groups[1][0].col == 1 and groups[1][0].positions == @[(path: "/p.nim", line: 10)]
    check groups[1][1].col == 12 and groups[1][1].positions == @[(path: "/p.nim", line: 11)]
    let l = nimCListing(c, "/p.nim", map, autoFormat = true)
    # Raw line 1 split into formatted rows 1 (`  nimln_(10);`) and 2 (`  x = y + 1;`).
    check l.rows.len == 4
    check l.rows[1].text == "  nimln_(10);"
    check l.rows[2].text == "  x = y + 1;"
    check l.anchors.len == 2
    check l.anchors[0].generatedFirst == 1 and l.anchors[0].generatedLast == 1
    check l.anchors[0].sources == @[SourceRegion(path: "/p.nim", startLine: 10, endLine: 10)]
    check l.anchors[1].generatedFirst == 2 and l.anchors[1].generatedLast == 2
    check l.anchors[1].sources == @[SourceRegion(path: "/p.nim", startLine: 11, endLine: 11)]
    check validate(l.anchors, l.support).len == 0
    # Bidirectional StopLocation.cLine (raw 1-based line 2 -> primary row 2) and
    # DWARF assembly instruction linkage (`highLevelPath` ending in `@mp.nim.c`, `highLevelLine = 2`).
    check l.formattedRowForRawLine(2) == 2
    check l.rawLineOfFormattedRow(1) == 2
    check l.rawLineOfFormattedRow(2) == 2
    let asmHighLevel = @[
      (path: "/cache/@mp.nim.c", line: 1),
      (path: "/cache/@mp.nim.c", line: 2),
      (path: "/cache/@mp.nim.c", line: 3)]
    check formattedRowForAsmInstruction("/cache/@mp.nim.c", 2, l, "/cache/@mp.nim.c") == 2
    check asmInstructionIndicesForFormattedRow(asmHighLevel, l, 2, "/cache/@mp.nim.c") == @[1]
    check asmInstructionIndicesForFormattedRow(asmHighLevel, l, 1, "/cache/@mp.nim.c") == @[1]

  test "demangleNimCIdentifiers strips Nim C mangling cleanly while preserving C reserved symbols, literals, comments, and preprocessor lines":
    # 1. Module/uniqueness suffixes (Nim 2.x `_u<n>` and older `_<n>`) and hooks.
    check demangleNimCIdentifier("fib__fib_u12") == "fib"
    check demangleNimCIdentifier("add__system_u4821") == "add"
    check demangleNimCIdentifier("evalError__OOZOOZtmpZeval_u44") == "evalError"
    check demangleNimCIdentifier("foo__bar_123") == "foo"
    check demangleNimCIdentifier("eqdestroy___system_u2597") == "eqdestroy"
    check demangleNimCIdentifier("eqsink___main_u42") == "eqsink"
    check demangleNimCIdentifier("eqcopy___pureZjson_u259") == "eqcopy"
    check demangleNimCIdentifier("eqwasMoved___pureZasyncdispatch_u236") == "eqwasMoved"
    check demangleNimCIdentifier("eqdup___system_u2873") == "eqdup"
    check demangleNimCIdentifier("newSeq__main_u12") == "newSeq"
    check demangleNimCIdentifier("setLen__pureZasyncdispatch_u263") == "setLen"
    check demangleNimCIdentifier("dollar___pureZjson_u4989") == "dollar"
    check demangleNimCIdentifier("_ZN10framecodec11decodeDeltaE5uInt83int") == "decodeDelta"
    check demangleNimCIdentifier("_ZN4sets6rawGetE7HashSetI6stringE6string3varI3intE") == "rawGet"
    check demangleNimCIdentifier("_ZN6system7eqcopy_E3varI6stringE6string") == "eqcopy"
    check demangleNimCIdentifier("_ZN6hashes4hashE6string") == "hash"

    # 2. Mangled Nim operators -> clean valid C-like identifiers.
    check demangleNimCIdentifier("X5BX5D___mod_u1") == "index"
    check demangleNimCIdentifier("X5BX5Deq___mod_u2") == "indexAssign"
    check demangleNimCIdentifier("X7BX7D___pureZjson_u4") == "braceIndex"
    check demangleNimCIdentifier("plus___mod_u3") == "plus"
    check demangleNimCIdentifier("minus___mod_u4") == "minus"
    check demangleNimCIdentifier("star___mod_u5") == "star"
    check demangleNimCIdentifier("slash___mod_u6") == "slash"
    check demangleNimCIdentifier("eqeq___mod_u7") == "eq"
    check demangleNimCIdentifier("lt___mod_u8") == "lt"
    check demangleNimCIdentifier("le___mod_u9") == "le"
    check demangleNimCIdentifier("colonanonymous___mod_u10") == "anonymous"

    # 3. Nim 2.x parameter suffixes and compiler temporaries.
    check demangleNimCIdentifier("result_p0") == "result"
    check demangleNimCIdentifier("n_p0") == "n"
    check demangleNimCIdentifier("x_p1") == "x"
    check demangleNimCIdentifier("colontmpD_") == "tmp"
    check demangleNimCIdentifier("colontmpD__2") == "tmp2"
    check demangleNimCIdentifier("colontmp_") == "tmp"
    check demangleNimCIdentifier("colontmp__3") == "tmp3"
    check demangleNimCIdentifier("foo_1") == "foo_1"

    # 4. Nim generated struct/enum/container types.
    check demangleNimCIdentifier("tyObject_NodecolonObjectType___aB3cD4eF") == "Node"
    check demangleNimCIdentifier("tyObject_Person__9a8b7c") == "Person"
    check demangleNimCIdentifier("tyEnum_JsonNodeKind__XGYk744dKGkCEc3JWVe4Zw") == "JsonNodeKind"
    check demangleNimCIdentifier("tySequence__qDKcQVrkFRXWvKPPo2afSw") == "seq"
    check demangleNimCIdentifier("tySequence__qDKcQVrkFRXWvKPPo2afSw_Content") == "seq_Content"
    check demangleNimCIdentifier("tyTuple__2ivPUTmCGg4tXCXl6H71mQ") == "tuple"
    check demangleNimCIdentifier("tyRef__aB3cD4eF") == "ref"
    check demangleNimCIdentifier("tyProc__206TQj11tCTmy3bGxp5Sbw") == "proc"
    check demangleNimCIdentifier("tySet_tyEnum_Kind__aB3cD4eF") == "set_Kind"

    # 5. Negative controls: C/POSIX reserved identifiers, Nim runtime macros/types,
    #    constant tables, and bookkeeping macros are NEVER altered.
    for keep in ["__LINE__", "__FILE__", "__attribute__", "__builtin_expect",
                 "_kind_1", "NIM_BOOL", "NIM_NIL", "NIM_UNLIKELY", "NIM_LIKELY",
                 "NI", "NF", "NU64", "NimStringV2", "N_LIB_PRIVATE", "N_NIMCALL",
                 "nimAddInt", "TM__9a8b7c_2", "NTIv2__9a8b7c_", "nimln_",
                 "nimlf_", "nimfr_", "popFrame", "foo__bar"]:
      check demangleNimCIdentifier(keep) == keep

    # 6. Line-level safety: strings, char literals, comments, hex floats, and
    #    preprocessor directives are untouched.
    check demangleNimCIdentifiers("#include \"tyObject_Foo__aB3cD4eF.h\"") ==
      "#include \"tyObject_Foo__aB3cD4eF.h\""
    check demangleNimCIdentifiers("#line 12 \"fib__fib_u12.nim\"") ==
      "#line 12 \"fib__fib_u12.nim\""
    check demangleNimCIdentifiers("#define FOO(x_p0) fib__fib_u12(x_p0)") ==
      "#define FOO(x_p0) fib__fib_u12(x_p0)"
    check demangleNimCIdentifiers(
      "nimfr_(\"fib__fib_u12\", \"tyObject_Node__aB3cD4eF.nim\"); // keep x_p0") ==
      "nimfr_(\"fib__fib_u12\", \"tyObject_Node__aB3cD4eF.nim\"); // keep x_p0"
    check demangleNimCIdentifiers(
      "x_p0 = fib__fib_u12(n_p0) /* keep eqdestroy___system_u1 */ + 0x1p0;") ==
      "x = fib(n) /* keep eqdestroy___system_u1 */ + 0x1p0;"
    check demangleNimCIdentifiers("char q = '\\''; n_p0 = 1;") ==
      "char q = '\\''; n = 1;"

  test "formatGeneratedC and nimCListing demangle display text without altering provenance, bookkeeping, .c.map anchors, or StopLocation.cLine":
    let rawC =
      "#include \"nimbase.h\"\n" &
      "/* multi-line comment with\n" &
      "   tyObject_Person__9a8b7c and fib__fib_u12 */\n" &
      "N_LIB_PRIVATE N_NIMCALL(tyObject_NodecolonObjectType___aB3cD4eF*, fib__fib_u12)(NI n_p0, tySequence__qDKcQVrkFRXWvKPPo2afSw* s_p1) {\n" &
      "\tNimStringV2 colontmpD_; tyObject_Person__9a8b7c p_1;\n" &
      "\tnimln_(10);colontmpD_ = dollar___pureZjson_u4989(X5BX5D___mod_u1(s_p1, n_p0));\n" &
      "\tif (NIM_UNLIKELY(__builtin_expect(eqeq___mod_u7(n_p0, ((NI) 0)), 0))) { eqdestroy___system_u2597(colontmpD_); }\n" &
      "\tpopFrame();\n" &
      "}\n"
    # Raw line 6 (0-based 5): col 1 (`CASA` -> line 10) for `nimln_(10);`,
    # col 12 (`WACA` -> line 11) for `colontmpD_ = ...;`.
    let map = """{"version": 3, "sources": ["/fib.nim"], "names": [],
                  "mappings": ";;;;;CASA,WACA;;;"}"""

    let fmtDemangled = formatGeneratedC(rawC, demangleNim = true)
    let fmtRaw = formatGeneratedC(rawC, demangleNim = false)

    # Exact provenance invariance: row count, formattedToRaw, rawToFormatted, and
    # isBookkeeping are byte-for-byte identical regardless of `demangleNim`.
    check fmtDemangled.rows.len == fmtRaw.rows.len
    check fmtDemangled.formattedToRaw == fmtRaw.formattedToRaw
    check fmtDemangled.rawToFormatted == fmtRaw.rawToFormatted

    # Multi-line block comment continuation stayed untouched.
    check "tyObject_Person__9a8b7c and fib__fib_u12" in fmtDemangled.rows[2].text
    # Signature demangled cleanly while preserving Nim runtime macros/types.
    check fmtDemangled.rows[3].text ==
      "N_LIB_PRIVATE N_NIMCALL(Node*, fib)(NI n, seq* s) {"
    check fmtRaw.rows[3].text ==
      "N_LIB_PRIVATE N_NIMCALL(tyObject_NodecolonObjectType___aB3cD4eF*, fib__fib_u12)(NI n_p0, tySequence__qDKcQVrkFRXWvKPPo2afSw* s_p1) {"
    # Split line 6: bookkeeping row untouched, executable row demangled.
    let rows6 = fmtDemangled.rawToFormatted[6]
    check rows6.len == 2
    check fmtDemangled.rows[rows6[0]].text == "  nimln_(10);"
    check fmtDemangled.rows[rows6[0]].span.isBookkeeping
    check fmtDemangled.rows[rows6[1]].text == "  tmp = dollar(index(s, n));"
    check not fmtDemangled.rows[rows6[1]].span.isBookkeeping
    check fmtDemangled.primaryFormattedRow(6) == rows6[1]
    # Reserved `__builtin_expect` and `NIM_UNLIKELY` preserved on line 7.
    let rows7 = fmtDemangled.rawToFormatted[7]
    check "NIM_UNLIKELY(__builtin_expect(eq(n, ((NI) 0)), 0))" in fmtDemangled.rows[rows7[0]].text
    check "eqdestroy(tmp);" in fmtDemangled.rows[rows7[1]].text

    # Full `nimCListing` mapping, anchors, StopLocation.cLine, and DWARF asm
    # linkage are completely invariant to `demangleNim`.
    let lDem = nimCListing(rawC, "/fib.nim", map, autoFormat = true, demangleNim = true)
    let lRaw = nimCListing(rawC, "/fib.nim", map, autoFormat = true, demangleNim = false)
    check lDem.anchors == lRaw.anchors
    check lDem.rawLineByRow == lRaw.rawLineByRow
    check lDem.bookkeepingByRow == lRaw.bookkeepingByRow
    check validate(lDem.anchors, lDem.support).len == 0
    check lDem.formattedRowForRawLine(6) == rows6[1]
    check lRaw.formattedRowForRawLine(6) == rows6[1]
    check lDem.rawLineOfFormattedRow(rows6[1]) == 6
    let asmEntries = @[
      (path: "/cache/@mfib.nim.c", line: 4),
      (path: "/cache/@mfib.nim.c", line: 6),
      (path: "/cache/@mfib.nim.c", line: 7)]
    check formattedRowForAsmInstruction("/cache/@mfib.nim.c", 6, lDem, "/cache/@mfib.nim.c") ==
      formattedRowForAsmInstruction("/cache/@mfib.nim.c", 6, lRaw, "/cache/@mfib.nim.c")
    check asmInstructionIndicesForFormattedRow(asmEntries, lDem, rows6[1], "/cache/@mfib.nim.c") == @[1]

    # Demangled C rows tokenize cleanly and losslessly under C syntax highlighting.
    var lexCtx = ""
    for r in lDem.rows:
      let spans = tokenizeGeneratedCLine(r.text, lexCtx)
      var rebuilt = ""
      for sp in spans: rebuilt.add sp.text
      check rebuilt == r.text

  when not defined(js):
   test "the example recording's bundled generated C":
     # tests/unit → viewmodel → frontend → src → codetracer → its siblings.
     let files = currentSourcePath().parentDir / ".." / ".." / ".." / ".." /
       ".." / ".." / "codetracer-example-recordings" / "nim" / "flow_test" /
       "files"
     if not dirExists(files):
       echo "  MISSING-PREREQ SKIP: ", files
       skip()
     else:
       var candidates: seq[tuple[path, text: string]] = @[]
       for f in walkDirRec(files):
         if isGeneratedNimC(f):
           candidates.add (path: f, text: readFile(f))
       check candidates.len >= 2
       # The program's own source, as its C names it.
       var source = ""
       for c in candidates:
         for d in lineDirectives(c.text.splitLines()):
           if d.path.endsWith("flow_test.nim") and not d.path.contains("/lib/"):
             source = d.path
             break
         if source.len > 0: break
       checkpoint("the program's source: " & source)
       check source.len > 0
       let chosen = nimCFileFor(source, candidates)
       checkpoint("its C: " & chosen)
       check chosen.len > 0
       # The module's own C file is the one compiled from it — `@m<name>.nim.c`
       # (the recording's folder names are encoded, so only the suffix is
       # stable).
       check chosen.endsWith(".nim.c")
       for c in candidates:
         if c.path == chosen:
           let l = nimCListing(c.text, source)
           check l.anchors.len > 0
           check l.anchors.len == lineDirectives(c.text.splitLines()).len
           check validate(l.anchors, l.support).len == 0
           check directiveCount(c.text, source) > 0

  when not defined(js):
   test "Edit mode: the C the compiler writes now":
     if not nimCCompilerAvailable():
       echo "  MISSING-PREREQ SKIP: no nim on the PATH"
       skip()
     else:
       let dir = getTempDir() / "ct-nim-c-compile-test"
       createDir(dir)
       let state = dir / "state"
       putEnv("CODETRACER_TUI_LAYOUT_DIR", state)   # nativeStateRoot
       let source = dir / "squares.nim"
       writeFile(source, "proc square(x: int): int =\n" &
                         "  result = x * x\n" &
                         "\n" &
                         "echo square(7)\n")
       let c = newNimCCompile()
       check c.startNimCCompile(source)
       check c.waitNimCCompile()
       checkpoint("compile: " & $c.phase & " " & c.message)
       # A stock compiler anchors by directives, CodeTracer's by the map
       # beside each file: whichever this `nim` wrote.
       var candidates: seq[tuple[path, text, map: string]] = @[]
       for f in c.cFiles:
         let m = mapPathOf(f)
         candidates.add (path: f, text: readFile(f),
                         map: (if fileExists(m): readFile(m) else: ""))
       let chosen = nimCFileFor(source, candidates)
       checkpoint("its C: " & chosen)
       check chosen.len > 0
       for cand in candidates:
         if cand.path == chosen:
           let l = nimCListing(cand.text, source, cand.map)
           # Line 2's statement, `result = x * x`, has a run of its own.
           var found = false
           for a in l.anchors:
             if a.sources.len > 0 and a.sources[0].path == source and
                a.sources[0].startLine == 2:
               found = true
           check found
           check validate(l.anchors, l.support).len == 0
       # A statement whose C is one line carrying many positions (a literal
       # over three lines): the statement's line finds it, and it leads.
       let literal = dir / "literal.nim"
       writeFile(literal, "proc main() =\n" &
                          "  var b: array[2, array[2, int]] = [[1, 2],\n" &
                          "                                    [3, 4]]\n" &
                          "  echo b[1][0]\n" &
                          "main()\n")
       let lc = newNimCCompile()
       check lc.startNimCCompile(literal)
       check lc.waitNimCCompile()
       var lits: seq[tuple[path, text, map: string]] = @[]
       for f in lc.cFiles:
         let m = mapPathOf(f)
         lits.add (path: f, text: readFile(f),
                   map: (if fileExists(m): readFile(m) else: ""))
       let litC = nimCFileFor(literal, lits)
       check litC.len > 0
       for cand in lits:
         if cand.path == litC:
           let ll = nimCListing(cand.text, literal, cand.map)
           var covers2 = false
           for a in ll.anchors:
             for r in a.sources:
               if r.path == literal and r.startLine <= 2 and 2 <= r.endLine:
                 covers2 = true
           check covers2
           if cand.map.len > 0:
             # The fork's form: the row whose call names line 2 leads with it.
             for a in ll.anchors:
               if "nimln_(2)" in ll.rows[a.generatedFirst].text or
                  "nimlf_(2," in ll.rows[a.generatedFirst].text:
                 check a.sources[0] == SourceRegion(path: literal,
                                                    startLine: 2, endLine: 2)
           check validate(ll.anchors, ll.support).len == 0
       # A file that does not compile is refused with the compiler's error.
       let broken = dir / "broken.nim"
       writeFile(broken, "let x: int = \"text\"\n")
       let b = newNimCCompile()
       check b.startNimCCompile(broken)
       check not b.waitNimCCompile()
       check "Error:" in b.message
       removeDir(dir)

  when not defined(js):
   test "Edit mode: one compile at a time, and the next file's compile hands back only its C":
     # `startNimCCompile`'s doc comment: false, with `message` saying why,
     # when one is already running; the compile in flight goes on and settles
     # with its own file's C. The terminal and GPUI keep ONE compile and start
     # it again for every file, and `cFiles` is "the generated C files the
     # compile left in the nimcache": the nimcache is the compiled file's own
     # (`cacheOf`), so the next file's compile never hands back this one's C.
     if not nimCCompilerAvailable():
       echo "  MISSING-PREREQ SKIP: no nim on the PATH"
       skip()
     else:
       let dir = createTempDir("ct-nim-c-compile-next-", "")
       let hadState = existsEnv("CODETRACER_TUI_LAYOUT_DIR")
       let savedState = getEnv("CODETRACER_TUI_LAYOUT_DIR")
       putEnv("CODETRACER_TUI_LAYOUT_DIR", dir / "state")   # nativeStateRoot
       let first = dir / "first.nim"
       let second = dir / "second.nim"
       writeFile(first, "proc square(x: int): int =\n  result = x * x\n\n" &
                        "echo square(7)\n")
       writeFile(second, "proc cube(x: int): int =\n  result = x * x * x\n\n" &
                         "echo cube(3)\n")
       let c = newNimCCompile()
       check c.startNimCCompile(first)
       check not c.startNimCCompile(second)
       check c.message.len > 0
       check c.running and c.source == absolutePath(first)
       check c.waitNimCCompile()
       checkpoint("first compile: " & $c.phase & " " & c.message)
       check c.cFiles.len > 0
       for f in c.cFiles:
         check f.startsWith(cacheOf(absolutePath(first)) & DirSep)
       check c.startNimCCompile(second)
       check c.waitNimCCompile()
       checkpoint("second compile: " & $c.phase & " " & c.message)
       check c.cFiles.len > 0 and c.source == absolutePath(second)
       for f in c.cFiles:
         check f.startsWith(cacheOf(absolutePath(second)) & DirSep)
       if hadState: putEnv("CODETRACER_TUI_LAYOUT_DIR", savedState)
       else: delEnv("CODETRACER_TUI_LAYOUT_DIR")
       removeDir(dir)

suite "Edit mode's scratch nimcache is named after the file it compiles":
  test "the name is the file's stem and the path's hash, on either separator":
    # `cacheNameOf`: one folder per file, named so a person can tell which
    # (`<stem>-<hash of the path>`). A name that kept the directory would nest
    # the cache under the state root along the source's path, and put a
    # Windows drive's `:` inside a path.
    for (source, stem) in [("/home/u/project/main.nim", "main"),
                           ("C:\\work\\project\\main.nim", "main"),
                           ("relative/dir/squares.nim", "squares"),
                           ("/srv/a.b/tool.test.nim", "tool.test")]:
      let name = cacheNameOf(source)
      checkpoint(source & " -> " & name)
      check name.startsWith(stem & "-")
      let digits = name.substr(stem.len + 1)
      check digits.len == 8
      check allCharsInSet(digits, HexDigits)
      check '/' notin name and '\\' notin name

  test "two files of one name keep two caches, and one file keeps its own":
    # One scratch nimcache PER FILE: two projects' `main.nim` sharing one
    # would list one project's generated C in the other's listing. And
    # "reused by the next compile of the same file": the name depends on the
    # path alone.
    let one = cacheNameOf("/home/u/one/main.nim")
    let two = cacheNameOf("/home/u/two/main.nim")
    check one.startsWith("main-")
    check two.startsWith("main-")
    check one != two
    check cacheNameOf("/home/u/one/main.nim") == one
