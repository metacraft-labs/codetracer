## test_gdb_command_surface.nim — CTUI-10, Tier 1, STRUCTURAL.
##
## ## What this suite is for
##
## CTUI-10: *"table-driven over **every** command and alias in §4.3: each is
## accepted, dispatches the expected action, and the spelled-out form and its
## alias produce identical state. Also asserts an unknown command produces a
## visible error. The published table is the test oracle, so a command
## documented and not implemented fails here rather than in a user's terminal."*
##
## ## THE ORACLE IS THE PUBLISHED DOCUMENT, PARSED
##
## §4.3's fenced block is READ, at run time, out of
## `codetracer-specs/Front-Ends/CodeTracer-TUI.md` and compared field by field
## against `app/commands/interpreter.Spec43Commands`. Nothing about the command
## set is transcribed into this file — that is CTUI-9's rule
## (`test_keymap_no_conflicts.nim` does the same for §4.2) and it is the one the
## campaign has been bitten by most: a hand-written copy of §4.3 here would have
## been written from the same reading that produced the implementation, and the
## two would agree about a misreading.
##
## A MISSING SPEC CHECKOUT IS A FAILURE, NOT A SKIP. The exception below names
## the path and the sibling.
##
## ## THE THREE CONTRACTS, AND WHICH CASE ASSERTS EACH
##
##   * **One dispatch path** — "the command form IS the key form", a value
##     equality of the whole `DispatchResult`; AND "every ViewModel action proc
##     is called from exactly one file", a structural walk over every `.nim`
##     under `app/` with two mutation arms.
##   * **An unknown command reports it** — "nothing this prompt can be handed
##     is silent": `message.len > 0` for all 16 published commands, all 11
##     aliases and 19 kinds of garbage.
##   * **Every command and alias accepted, alias ≡ name** — "every published
##     command is accepted, and its alias is the same invocation".
##
## ## WHY THE ViewModels ARE NIL, AND WHY THAT IS NOT A MOCK
##
## `Dispatcher`'s ViewModel fields are `nil` here. That is not a stand-in for a
## ViewModel: it is the state the type documents ("a field left nil answers
## `drUnavailable`, by name"), and it is the state a TUI is really in before a
## session is attached. What this suite asserts is the SHAPE of the dispatch —
## which action a command becomes, that the two spellings become the same call,
## that every failure is reported — none of which is a claim about a debugger.
##
## The claim about a debugger is `tests/test_value_origin_jump.nim`'s, which
## runs `:goto`, `:next`, `:origin` and `:print` through this very
## `dispatchAction` against a real `replay-server` on `noir_space_ship` and
## asserts the engine moved. Splitting it that way is forced: `app/tests/` is
## walked by `tests/test_tui_facade_boundary.nim` and may not reach
## `headless_session`, which is what opens a trace.
##
## The `CommandServices` closures below are the HOST, not a mock — the same
## category as CTUI-8's `EventPages` seam. In this suite the host is the suite,
## and each closure records what it was asked so the assertion is about what
## the interpreter dispatched rather than about what a fake returned.
##
## ## THE TWO MUTATION ARMS, AND WHAT EACH ONE MEASURED
##
## A comparison that cannot be made to fail is indistinguishable from one that
## is not reading its inputs. Both arms were RUN, on 2026-09-06:
##
##   1. **The oracle.** `(alias: s)` was changed to `(alias: z)` on §4.3's
##      `:step` line in `codetracer-specs/Front-Ends/CodeTracer-TUI.md` — the
##      PUBLISHED DOCUMENT ALONE, with no code touched — and this suite went
##      red in two cases, naming the row and the field: `row 0 (step): alias
##      spec ``z`` impl ``s```, and `byAlias == byName` for `:z`. Restored with
##      `git checkout`; the oracle is read at run time, so no rebuild was
##      involved in either direction.
##   2. **The structural walk.** `proc ctui10MutationArm(vm: DebugControlsVM) =
##      vm.stepForward()` was appended to `app/tui_app.nim` and the walk
##      reported `stepForward: expected only commands/interpreter.nim, found
##      commands/interpreter.nim|tui_app.nim`. That is the second dispatch path
##      CTUI-10's first contract forbids, caught by name.
##
## The in-file `callSitesIn` arms below are the third and cheapest kind: they
## keep the COUNTER honest (a declaration is not a call, a comment is not a
## call, a longer identifier ending in the name is not a call) without needing
## a tree to mutate.
##
## ## Templates, not procs, for anything that calls `check`

import std/[algorithm, os, strutils, unittest]
import ../../../../common/assertion_tally

# The one module that knows where a published specification document is
# (`CT_SPECS_DIR`, or the workspace sibling, at the `spec/` layout).
import ../../../test_support/spec_documents

import ../commands/interpreter
import ../views/command_line

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 507

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

type
  SpecCommand = object
    ## One line of §4.3's fenced block, as the document writes it.
    name: string
    argument: string
    summary: string
    alias: string

const
  SpecSectionHeading = "### 4.3 GDB-Compatible Command Surface"
  SpecRelativePath = specDocumentRef("Front-Ends/CodeTracer-TUI.md")

  ExpectedSpecCommands = 17
    ## §4.3's command count, counted from the document on 2026-09-06 (16) and
    ## again on 2026-10-24, when `:watches <hide|show>` was added (17). Asserted
    ## so that a parser which stopped early — or a block that lost a line — is
    ## red here rather than quietly checking less.

  ExpectedAliases = 11
    ## How many of the seventeen §4.3 publishes an `(alias: …)` for. Counted
    ## from the document on 2026-09-06: the six without one are `tracepoint`,
    ## `goto`, `info threads`, `info registers`, `theme` and (2026-10-24)
    ## `watches`.

  # The ViewModel action procs that MOVE A DEBUGGER, and every file each may be
  # called from — `|`-joined, in the sorted order the walk reports. This is
  # CTUI-10's first contract as a table.
  #
  # The names are the procs' own, and the walk below counts CALL SITES — an
  # identifier immediately followed by `(`, outside a comment, on a line that
  # does not declare it. So `d.controls.stepForward()` and
  # `publishInspectionCursor(d.calltrace, i)` are both counted, which is what
  # makes the rule about calls rather than about spelling.
  #
  # FIFTEEN OF THE SIXTEEN ROWS NAME EXACTLY ONE FILE. The sixteenth is
  # `seekTo`, and the reason is a NAME COLLISION rather than a second dispatch
  # path: CTUI-8's `app/input/timeline_keys.nim` has a private
  # `proc seekTo(tick: uint64): TimelineKeyResult` — a result constructor for a
  # pure key handler, which reaches no ViewModel and cannot. Listing both files
  # here, rather than matching on a qualified spelling the source does not use,
  # keeps the rule mechanical and puts the exception where a reader sees it.
  SingleSiteProcs = [
    ("stepForward", "commands/interpreter.nim"),
    ("stepBackward", "commands/interpreter.nim"),
    ("stepIn", "commands/interpreter.nim"),
    ("stepOut", "commands/interpreter.nim"),
    ("continueExecution", "commands/interpreter.nim"),
    ("reverseContinue", "commands/interpreter.nim"),
    ("reverseStepIn", "commands/interpreter.nim"),
    ("reverseStepOut", "commands/interpreter.nim"),
    ("addWatch", "commands/interpreter.nim"),
    ("publishInspectionCursor", "commands/interpreter.nim"),
    ("seekTo", "commands/interpreter.nim|input/timeline_keys.nim"),
    # CTUI-8's ONE seek. `interpreter.seekWithin` reaches `TimelineVM.seek`
    # through `timeline_binding.seekTo` rather than directly, which is why this
    # row names a different file from the ten above.
    ("seek", "timeline_binding.nim"),
    ("onShowOrigin", "origin_binding.nim"),
    ("applyChainResponse", "origin_binding.nim"),
    ("onCancelLoad", "origin_binding.nim"),
  ]

  ExpectedAppModules = 142
    ## 2026-12-31: 149 → 142. The token classes and the desktop's Monaco
    ## tokenizers (`token_class`, `lexical`, `monarch`, `js_regex`,
    ## `json_tokens`, `asm_tokens`, `css_shader_tokens`) moved to
    ## `src/frontend/viewmodel/syntax/`: they name a class, never a colour.
    ## 2026-12-28: 137 → 149. Nine modules: `agent_harbor_hooks.nim` and
    ## `views/agent_session_view.nim`, `views/pie_glyph.nim`,
    ## `input/move_keys.nim`, `layout/drop_overlay_leaf.nim`,
    ## `syntax/css_shader_tokens.nim`, `syntax/condition_ast.nim`,
    ## `views/ci_panel_pane.nim`, `views/extensions_view.nim`; and three
    ## suites: `test_toml_line_tokenizer.nim`, `test_neighbour_differential.nim`,
    ## `test_flow_condition_tui_ast.nim`.
    ## 2026-12-02: 134 → 137. `views/wrap_rows.nim` (soft word wrap's rows),
    ## `syntax/asm_tokens.nim` (599f77f10) and
    ## `tests/test_config_formats_highlighting.nim` landed without re-counting.
    ## 2026-11-23: 135 → 134. `app/build_session.nim` moved to
    ## `src/frontend/headless_app/` (the native host modules the terminal and
    ## the GPUI window share), and `tests/test_contributed_pane_layout.nim`
    ## had landed without re-counting, so the constant reads 134 again.
    ## 2026-11-20: 133 → 134, `views/tooltip.nim` (the tooltip moved out of
    ## `views/shell.nim` into a module of its own).
    ## 2026-11-20: 132 → 133, `capability_note.nim` (`538fb3072`, a
    ## terminal's late answer on the status line; landed without re-counting).
    ## 2026-11-18: 131 → 132, `views/macro_expansion_pane.nim` (`ac499b2cead`,
    ## Toggle Macro Expansion's pane; landed without re-counting).
    ## 2026-11-12: 129 → 131, `tests/personas/personas.nim` (`39414d8cde1`, the
    ## captured terminal personas; landed without re-counting) and
    ## `views/focus_locator.nim` (`47a2d0393d2`, the screen-reader mode's
    ## focused element).
    ## 2026-11-09: 127 → 129, `theme/pointer_protocol.nim` (`d8e437ee5`, the
    ## pointer's shape on every front-end) and `views/visual_replay_panes.nim`
    ## (`919620c00`, Visual Replay on the terminal), landed without re-counting.
    ## 2026-11-05 (PLAT-61): 126 → 127, `views/shell_session_pane.nim`, the
    ## Shell pane's painter.
    ## 2026-11-04 (PLAT-62): 125 → 126, `views/constraints_pane.nim`, the
    ## terminal's Constraints pane.
    ## 2026-11-03 (PLAT-63): 124 → 125, `views/verification_pane.nim`, the
    ## Verification pane's painter.
    ## 2026-10-31: 123 → 124, `tests/test_layout_keyboard_focus.nim`, keyboard
    ## focus through layout input on the real runtime.
    ## 2026-10-29 (PLAT-60): 122 → 123, `views/low_level_code_pane.nim`, the
    ## Low Level Code pane's painter.
    ## 2026-10-28 (PLAT-58): 121 → 122, `views/requests_pane.nim`, the
    ## Requests pane's painter.
    ## 2026-10-27 (PLAT-55): 120 → 121, `views/problems_pane.nim`, the
    ## Problems pane's painter.
    ## 2026-10-24 (PLAT-53): 118 → 119, `views/test_results_pane.nim`.
    ## 2026-10-25 (PLAT-54): 119 → 120. `views/agent_activity_pane.nim`, the
    ## Agent Activity pane's painter.
    ## 2026-10-24 (PLAT-71): 112 → 118. `theme/terminal_profile.nim` (the
    ## profile's vocabulary and parsers), `theme/terminal_settings.nim` (the
    ## settings as ranks), `theme/terminal_report.nim` (the report and the
    ## glyph test card), `views/glyph_table.nim` (the one glyph table),
    ## `views/terminal_info.nim` (`:terminal-info`) and
    ## `tests/test_plat71_terminal_profile.nim`.
    ## 2026-10-24: 111 → 112, re-counting PLAT-70 Part I, which added
    ## `views/table_hscroll.nim` (a table pane's sideways view and bar)
    ## without re-counting.
    ## 2026-10-23 (PLAT-70 Part H): 109 → 111. `views/scrollbar_styles.nim`
    ## (every scrollbar glyph in one table, and the one bar painter) and
    ## `views/scrollbar_frame.nim` (what a frame's bars are drawn with, and
    ## where they were drawn).
    ## 2026-10-23: 107 → 109, re-counting `6ef051354` (HSF-E1, --pane-server),
    ## which added two files here without re-counting: `pane_protocol.nim`
    ## (the pane server's protocol as values; its transport is
    ## `host/pane_server.nim`, outside this walk) and its pure suite
    ## `tests/test_pane_protocol.nim`.
    ## 2026-10-15 (PLAT-57): 106 → 107. `views/search_results_pane.nim`, the
    ## Find in Files pane's painter and hit-test.
    ## 2026-10-12 (PLAT-68 Phase B review): 105 → 106. `tests/editor_ownership.nim`
    ## (which keys a buffer takes, asked of the router): the query moved out of
    ## `runtime.nim`, where nothing in the product called it any more.
    ## 2026-10-12 (PLAT-68 Phase B): 101 → 105. `input/operation_dispatch.nim`
    ## (the operation ↔ `KeyAction` table the router's answers are dispatched
    ## by), `input/key_check.nim` (`:keys check`), `clipboard_read.nim` (the
    ## OSC 52 paste conversation) and `tests/navigation_table.nim` (§4.2 read
    ## off the shipped navigation rows for the modal suites).
    ## 2026-10-08 (PLAT-51 part B): 100 → 101. `views/welcome_view.nim`, the
    ## Welcome Screen a new tab opens.
    ## 2026-10-06 (PLAT-51): 101 → 100. The Timeline pane is removed:
    ## `views/timeline_bar.nim` and its pure suite
    ## `tests/test_timeline_scrubber_quantization.nim` went (−2), and
    ## `views/scrubber_track.nim`, the list panes' scrollbar scrubber, came
    ## (+1).
    ## 2026-10-06 (PLAT-52): 100 → 101. `views/terminal_output_pane.nim`,
    ## the terminal's Terminal Output pane (the line view, the screen view and
    ## their scrubbers).
    ## 2026-10-04 (PLAT-50 review): 99 → 100. `views/scratchpad_pane.nim`,
    ## the terminal's Scratchpad pane (pinned values and their close buttons).
    ## 2026-10-03 (PLAT-50): 98 → 99. `views/context_menu.nim`, the
    ## terminal's right-click menus and the event-content overlay.
    ##
    ## RE-COUNTED ON 2026-09-30 (PLAT-48): 97 → 98. `views/top_bar.nim`, the
    ## terminal's top bar: the shared menu, the debugger controls, the
    ## omnibar field and the session tabs on row 0, and their drop-downs.
    ##
    ## RE-COUNTED ON 2026-09-29 (PLAT-47 part B): 91 → 97. The desktop's Monaco
    ## tokenizers (`syntax/lexical.nim`, `syntax/monarch.nim`,
    ## `syntax/js_regex.nim`, `syntax/json_tokens.nim`), the VCS pane
    ## (`views/vcs_pane.nim`) and the drop overlay (`views/frame_overlay.nim`).
    ##
    ## RE-COUNTED ON 2026-09-26 (PLAT-45): 86 → 88. `layout/cells.nim` (the
    ## terminal's cell vocabulary, split out of `profile.nim` so the fold can
    ## project) and `tests/plat45_old_profiles.nim` (the old three profile trees,
    ## kept as a comparison fixture).
    ##
    ## RE-COUNTED ON 2026-09-26: 82 → 86. PLAT-46 painted the terminal from the
    ## design system and added four `app/theme/` modules: `roles.nim` (every
    ## role and the token it paints with), `cell_style.nim` (the role-carrying
    ## `CellStyle`, moved out of `views/styled_row.nim`), `colour_math.nim`
    ## (OKLab, WCAG) and `palette.nim` (the derived rungs).
    ##
    ## Every `.nim` under `app/`, counted on 2026-09-06 and RE-COUNTED five
    ## times since: after CTUI-11, which added six (`theme/capabilities.nim`,
    ## `theme/degradation.nim`, `views/borders.nim`, `runtime.nim` and two
    ## suites under `tests/`); after CTUI-12, which added one —
    ## `tests/test_caps_file_shape.nim`; and on 2026-09-07, when the variables
    ## pane's presenter-provenance affordance added
    ## `tests/test_value_provenance_affordance.nim`; and on 2026-09-07 again,
    ## when PLAT-6's terminal layout binding added THREE —
    ## `layout/binding.nim`, `layout/tab_strip.nim` (which is `tabRow` moved
    ## out of `views/shell.nim` so the painter and the hit-test read one
    ## answer) and `tests/test_layout_binding.nim`; and on 2026-09-07 a fourth
    ## time that day, when PLAT-6's persistence added
    ## `layout/persistence.nim` — the file NAME, the meaning of an unreadable
    ## document and the decision about whether there is anything to write, all
    ## as values, with `host/layout_store.nim` (outside this walk, by the layer
    ## rule) doing the reading and writing; and on 2026-09-13, when PLAT-14's
    ## terminal image rendering added TWO — `theme/image_capability.nim` (the
    ## tier DECISION, pure, with `host/image_probe.nim` outside this walk by
    ## the same layer rule doing the terminal round trip it consumes) and
    ## `tests/test_image_capability.nim`, because this walk is over `app/`
    ## RECURSIVELY and `app/tests/` is inside it.
    ##
    ## RE-COUNTED ON 2026-09-14, when PLAT-15's terminal visual debugging added
    ## THREE — `views/frame_viewer.nim` (the pane: the frame at its tier, §5's
    ## magnifier overlay and §6.1's pixel-history list, as a pure function of a
    ## value), `frame_viewer_binding.nim` (the only module in the terminal's
    ## image path that names a `PaneDegradation`, on `source_binding.nim`'s own
    ## split) and `tests/test_frame_viewer_pane.nim`. The child app and the
    ## Tier-2 suite PLAT-15 also added live under `tests/apps/` and
    ## `tests/real_terminal/`, which are OUTSIDE this walk by the layer rule —
    ## they spawn a process and open a pty, which `app/` may not.
    ##
    ## The number is deliberately brittle, and every one of those bumps is the
    ## shape it is meant to have: a new file under `app/` reddens this case on
    ## the spot and is re-counted in the same change, rather than silently
    ## widening the set the "called from exactly one file" rows below are
    ## measured over.
    ##
    ## RE-COUNTED AGAIN ON 2026-09-07 for PLAT-6's follow-up, which added ONE:
    ## `tests/test_layout_command_routing.nim`, the suite for the opt-in that
    ## gives a running front-end a `LayoutBinding` and routes the `:` prompt's
    ## twelve layout verbs into it. `app/runtime.nim` and `app/cli.nim` grew
    ## that wiring and neither is new, so this number moved by exactly one.
    ##
    ## RE-COUNTED WHEN CTUI-13 WAS CUT, and it came back to exactly the number
    ## it had then. The withdrawn web bridge had added three here — `serve_protocol.
    ## nim` and two suites — and all three are gone; `--headless` survived the
    ## cut but lives under `host/`, and its stale-label rule moved into
    ## `tests/test_capability_resolution.nim` rather than into a new file. A
    ## removal is re-counted exactly as an addition is.
    ##
    ## RE-COUNTED ON 2026-09-23: 78 → 79. The one new file is
    ## `tests/test_edit_binding_vocabulary.nim`, added by PLAT-30 on 2026-09-19
    ## without re-counting here — so this case had been red on `dev` since,
    ## found by the PLAT-43/44 lane run rather than by that change. Nothing
    ## PLAT-42/43/44 added lives under `app/`.
    ##
    ## RE-COUNTED ON 2026-09-23 AGAIN: 79 → 80. `views/point_list.nim`, the
    ## terminal breakpoint list PLAT-40 added (commit `4e1db66f0`), without
    ## re-counting here — found by the next full `tui` lane run.
    ##
    ## RE-COUNTED ON 2026-09-23 A THIRD TIME: 80 → 82. PLAT-29 moved two
    ## producers behind the asynchronous boundary and each has its `app/`
    ## half — `file_io_producer.nim` (what a `:w`/`:e!` answer means for a
    ## buffer that moved) and `syntax/highlight_producer.nim` (the Edit pane's
    ## parse, requested and reconciled off the render path). Their threads are
    ## `host/`'s, so nothing else under `app/` moved.

  ExpectedStyleLiterals = 446
    ## 2026-12-29: 445 → 446, counted by the test's rule (the suite reads
    ## codetracer-pm; it was run on arch before landing) — the
    ## rendered-whitespace mark's `CellStyle` in `views/source_pane.nim`
    ## (`editor.renderWhitespace`).
    ## 2026-12-28: 404 → 445, measured, by file: the agent session view (5),
    ## the CI panel (6) and the extensions tab (6), all new files; the frame
    ## viewer (7), the top bar's inbox group (5), the visual replay panes (4),
    ## the source pane (4), the shell (3) and the test results' button (1).
    ## 2026-11-29: 403 → 404, measured — the Edit-mode toolbar buttons'
    ## `CellStyle` in `views/top_bar.nim`.
    ## 2026-11-24: 400 → 403, measured — the docked plugin panes' two
    ## (`a1589993144`) and the plugin source markers' one (`14cff691a07`),
    ## which landed without re-counting.
    ## 2026-11-18: 394 → 400, measured — the six in the new
    ## `views/macro_expansion_pane.nim` (`ac499b2cead`).
    ## 2026-11-09: 384 → 394, measured — nine in the new
    ## `views/visual_replay_panes.nim` (`919620c00`) and one,
    ## `BreakpointHintStyle`, in an existing file (`ffec0f79a`).
    ## 2026-11-05 (PLAT-61): 379 → 384, measured — the Shell pane's five
    ## (`views/shell_session_pane.nim`: its header and title, and the
    ## working, success and error tones of its gutter).
    ## 2026-11-04 (PLAT-62): measured 379 — the Constraints pane's eight
    ## (`views/constraints_pane.nim`) over a base that now counts 371.
    ## 2026-11-03 (PLAT-63): 363 → 375, measured — the Verification pane's
    ## twelve (`views/verification_pane.nim`: the status, command, controls,
    ## notes, headings, text and muted cells, the three kind tones, the offer
    ## and the counterexample's heading).
    ## 2026-10-30: 359 → 363, measured — the Edit pane's diagnostics, four
    ## (`views/edit_pane.nim`: the error, warning and info underlines and the
    ## margin's severity cell), added with the build tasks.
    ## 2026-10-29 (PLAT-60): 349 → 359, measured — the Low Level Code pane's
    ## ten (`views/low_level_code_pane.nim`: the sync toggle on and off, the
    ## muted, text, error and notice cells, the source line, the line number
    ## and the debugger's, and the execution pointer).
    ## 2026-10-28 (PLAT-58): 333 → 349, measured — the Requests pane's
    ## sixteen (`views/requests_pane.nim`: the field and its placeholder, the
    ## pickers, the header, the muted and text cells, the refusal, `Handler ›`,
    ## and the status and method tones).
    ## 2026-10-28: 323 → 333, measured — the native Build Output pane's ten
    ## more (`views/build_output.nim`: its compiler colours, verdicts and
    ## history).
    ## 2026-10-27 (PLAT-55): 312 → 323, measured — the Problems pane's eleven
    ## (`views/problems_pane.nim`).
    ## 2026-10-24 (PLAT-53): 285 → 293, measured — the Test Results pane's
    ## eight (`views/test_results_pane.nim`: the headline, the ▶ live and
    ## dimmed, the controls, a name, the muted cells, the error and success
    ## colours).
    ## 2026-10-25 (PLAT-54): 293 → 312 and 40 → 41. The Agent Activity pane
    ## (`views/agent_activity_pane.nim`, one new painting file): its ten named
    ## styles, the four span weights and the three state marks it maps the
    ## shared feed onto (17); and the VCS pane's review rows' `+N` / `-M`
    ## colours (2, in a file that already had literals).
    ## 2026-10-24 (PLAT-71): +8 — `views/terminal_info.nim`'s three (title,
    ## keys, live line) and `theme/terminal_report.nim`'s five (the card's
    ## colour swatch and its four attribute samples).
    ## 2026-10-23 (PLAT-70 Part H): 270 → 277, measured — the bar painter's
    ## three styles in `views/scrollbar_styles.nim` (the track, the thumb and
    ## the mark, each a ROLE carrying the fade), so the theme registry has no
    ## colour to supply; and the four the table panes' painters added with
    ## PLAT-70 Part B, which landed without moving this count.
    ## 2026-10-23: 267 → 270, measured, re-counting `6ef051354` (HSF-E1). The
    ## three are FIXTURES, not paint: `tests/test_pane_protocol.nim` builds
    ## one row of three spans (`srChromeMuted`, `srValueModified` and the
    ## default style) to assert that span offsets are UTF-8 bytes and that a
    ## span carries its semantic role. They are roles already, so there is no
    ## colour for the theme registry to supply.
    ## 2026-10-16 (PLAT-70 Part A): 266 → 267, measured. The `‹` / `›`
    ## overflow markers' style (`views/scrubber_track.OverflowMarkerStyle`,
    ## the muted chrome role).
    ## 2026-10-15 (PLAT-57): 256 → 266, measured. Find in Files' field,
    ## toggles, summary, file headers, line numbers, text and match
    ## (`views/search_results_pane.nim`, a new styled file).
    ## 2026-10-12 (PLAT-68 Phase B): 255 → 256, measured. The program menu's
    ## underlined access key (`views/top_bar.nim`, already a styled file).
    ## 2026-10-08 (PLAT-51 part B): 239 → 255, measured. The Welcome Screen's
    ## styles (`views/welcome_view.nim`), and the focused strip's in
    ## `views/shell.nim`.
    ## 2026-10-06 (PLAT-51): 244 → 239, measured. `views/timeline_bar.nim`'s
    ## literals went with the pane; `views/scrubber_track.nim` holds the
    ## scrubber styles moved out of `terminal_output_pane.nim`; the
    ## omnibox's field and results took the editor's roles (`top_bar.nim`);
    ## the `[MOD]` badge's style went from `tree_node.nim`, the value
    ## controls' came.
    ## 2026-10-06 (PLAT-52): +10 in ONE new painting file,
    ## `views/terminal_output_pane.nim` (a run's literal colours, the future
    ## muted, the header, the scrubbers' track, thumb and marks), so 32 → 33
    ## styled files.
    ## 2026-10-04 (PLAT-50 review): +3 in ONE new painting file,
    ## `views/scratchpad_pane.nim` (the empty note, a pinned value's name and
    ## its close button), so 31 → 32 styled files.
    ## 2026-10-03 (PLAT-50): +10 — the top bar's border lines (menu button and
    ## omnibox edges), its controls on the bar's ground, the dropdown frame,
    ## the divider in a strip row, and the context menu's and content
    ## overlay's entries (`views/context_menu.nim`).
    ## 2026-10-03 (PLAT-49 part B review): +2 — the call trace's current row
    ## on its own ground (`call_trace.CurrentRowFill`, and the toggle's two
    ## styles in `segmentStyle`).
    ## 2026-10-02 (PLAT-49 part B): +5 net — the call trace's two row styles
    ## became its semantic parts' four (`call_trace.segmentStyle`: callee and
    ## index, toggle, arguments, return), the event log's column header
    ## (`event_log.HeaderStyle`), and the session tab's agent glyph and close
    ## control (`top_bar`).
    ## 2026-10-01 (PLAT-49): -4 net — the in-pane title styles went with the
    ## titles (the shell's title row, the build and VCS panes' headings and
    ## rules, `vcs_pane.VcsRuleStyle`), and the variables row's category tag, the omnibar field's
    ## surface, the control tooltip and the editor strip's source statement
    ## came in.
    ## 2026-09-30 (PLAT-48): +20, all roles — seventeen in the new
    ## `views/top_bar.nim` (the menu titles and button, the controls, the
    ## omnibar field and its results, the session tabs, the menu's
    ## drop-downs) and three in `views/shell.nim` (the auto-hide strips'
    ## vertical labels and the revealed pane's focused top edge).
    ## 2026-09-29 (PLAT-47 part B): +21, all roles — the eight scopes the
    ## other Monaco tokenizers colour on their own (`source_pane.TokenStyles`),
    ## the VCS pane's styles (`views/vcs_pane.nim`, a new file) and the drop
    ## overlay's ghost label (`views/frame_overlay.nim`/`shell.nim`, a new
    ## file).
    ## 2026-09-28: +4, all roles — the three syntax classes the desktop's
    ## Monaco Python tokenizer colours on their own (`source_pane.TokenStyles`)
    ## and the call trace's not-yet-loaded row (`call_trace.CallTraceLoadingStyle`).
    ## RE-COUNTED ON 2026-09-26: 192 → 166 and 24 → 26, PLAT-46. Every literal
    ## is now a ROLE (`CellStyle(role: …)`), and the count moved for three
    ## reasons, none of them a colour: `degradation.nim` lost its four
    ## hand-written tint tables and `roleFor`, `cell_style.nim` and
    ## `palette.nim` are two new files that name the type, and the shell
    ## paints its title rows, tab strips and status indicators with roles of
    ## its own.
    ##
    ## PLAT-2 moved it by exactly ONE: `type_formatters.MediaStyle`, the colour
    ## a `pcMedia` value is painted in. The rest of that module's 514 lines went
    ## to `common/value_presentation/`, and none of them was a `CellStyle` — the
    ## style table is the part that is genuinely terminal and it stayed. A
    ## number that moved by one for a stated reason is what this constant is
    ## for; see the re-count notes above.
    ##
    ## RE-COUNTED ON 2026-09-14: PLAT-15 moved it by EIGHT, all of them in the
    ## one new painting module `views/frame_viewer.nim` — a title style, a
    ## muted style, a degraded style, a pass style, a fail style, a selected
    ## style, the magnifier cursor's `reverse`-only overlay and the
    ## `DefaultCellStyle` an unselected history row carries. The pane paints
    ## `#RRGGBB` for a RENDERED cell rather than a named colour, and
    ## `app/theme/degradation.projectStyle` is what puts those on the rung the
    ## terminal has — so the count above is the pane's own chrome and not its
    ## picture.
    ##
    ## RE-COUNTED ON 2026-09-14 AGAIN: PLAT-16 moved it by TWENTY-ONE across
    ## THREE new painting modules — `views/edit_pane.nim` (the title, the path,
    ## the dirty marker, the source statement, the rule, the line-number tint
    ## and the caret row), `views/file_tree.nim` (the title, the rule, the open
    ## and plain rows, the truncation note) and `views/build_output.nim` (the
    ## rule, the output, the truncation note and ONE PER VERDICT, which is
    ## `verdictStyle`'s no-two-the-same rule spelled as five literals).
    ##
    ## RE-COUNTED ON 2026-09-23: PLAT-42 moved it by exactly ONE —
    ## `views/source_pane.FlowNotTakenStyle`, the de-emphasised colour a line
    ## inside a branch arm the run declined is painted in. It lives in a file
    ## that already had literals, so `ExpectedStyledFiles` does not move.
    ##
    ## RE-COUNTED ON 2026-09-23 AGAIN: PLAT-40's `views/point_list.nim` adds
    ## TWO literals in ONE new painting file — `EmptyPointsStyle` (the muted
    ## "no breakpoints" line) and `DisabledPointStyle` (a disabled point's
    ## row) — so 196 → 198 and 24 → 25.
    ##
    ## RE-COUNTED ON 2026-09-24: 198 → 192 and 25 → 24, by DELETION. Six
    ## literals no module painted with — `command_line.SigilStyle` and
    ## `MessageStyle`, `command_palette.HelpStyle`, and `search.CountStyle`,
    ## `QueryStyle` and `WrapStyle` — were exported and reached by nothing (the
    ## reachability guard's bucket B). They were deleted to bring that ratchet
    ## back under its ceiling, and `views/search.nim` had no other literal, so
    ## it leaves the styled-file count. No painted colour changed.
  ExpectedStyledFiles = 53
    ## 2026-12-28: +3, `views/agent_session_view.nim`,
    ## `views/ci_panel_pane.nim` and `views/extensions_view.nim`.
    ## 2026-11-20: +1, `views/tooltip.nim`: `CellTooltipStyle` moved there
    ## from `views/shell.nim`, which keeps other literals, so the literal
    ## count does not move.
    ## 2026-11-18: +1, `views/macro_expansion_pane.nim`.
    ## 2026-11-09: +1, `views/visual_replay_panes.nim`.
    ## 2026-11-05 (PLAT-61): +1, `views/shell_session_pane.nim`.
    ## 2026-11-04 (PLAT-62): +1, `views/constraints_pane.nim`.
    ## 2026-11-03 (PLAT-63): +1, `views/verification_pane.nim`.
    ## 2026-10-29 (PLAT-60): +1, `views/low_level_code_pane.nim`.
    ## 2026-10-28 (PLAT-58): +1, `views/requests_pane.nim`.
    ## 2026-10-27 (PLAT-55): +1, `views/problems_pane.nim`.
    ## 2026-10-24 (PLAT-53): +1, `views/test_results_pane.nim`.
    ## 2026-10-25 (PLAT-54): +1, `views/agent_activity_pane.nim`.
    ## 2026-10-24 (PLAT-71): +2, `views/terminal_info.nim` and
    ## `theme/terminal_report.nim`.
    ## 2026-10-23 (PLAT-70 Part H): +1, `views/scrollbar_styles.nim`.
    ## 2026-10-23: +1, `tests/test_pane_protocol.nim` (see above).
    ## 2026-10-15 (PLAT-57): +1, `views/search_results_pane.nim`.
    ## 2026-10-08 (PLAT-51 part B): +1, `views/welcome_view.nim`.
    ## 2026-10-03 (PLAT-50): +1, `views/context_menu.nim`.
    ## 2026-09-30 (PLAT-48): +1, `views/top_bar.nim`.
    ## 2026-09-29 (PLAT-47 part B): +2, `views/vcs_pane.nim` and
    ## `views/frame_overlay.nim`.
    ## What `:theme`'s "nothing to switch" report MEANS, as two numbers.
    ##
    ## CTUI-10 counted 121 literals in 18 files and read them as "every colour
    ## this front-end paints is a `const CellStyle` literal, so there is nothing
    ## for a theme to switch". CTUI-11 MOVED BOTH NUMBERS AND HALF THE
    ## CONCLUSION, and the difference is worth stating rather than absorbing:
    ##
    ##   * The literals grew to 165 in 20 files because
    ##     `app/theme/degradation.nim` is itself written as `CellStyle`
    ##     literals — four rungs of a colour ladder — and
    ##     `app/tests/test_degraded_style_tables.nim` reads them back.
    ##   * The 18 view modules still paint their own literals and nothing under
    ##     `app/` names `isonim-tui`'s `ThemeRegistry`, so `:theme dark` still
    ##     has no registry to switch and still reports `drUnsupported`. That
    ##     assertion is unchanged and is the one this case is about.
    ##   * What DOES now switch is the TIER, not the theme:
    ##     `degradation.roleFor` maps a painted style to a semantic role and
    ##     `degradeRows` re-emits it at the terminal's colour depth. A theme
    ##     registry would be a second axis over that, and `:theme` remains the
    ##     command that has none.
    ##
    ## Both numbers are asserted so the report stops being true — and this
    ## suite says so — the day a theme registry arrives.
    ##
    ## 2026-09-26: every literal now names a design-system ROLE, and `:theme`
    ## switches the design-system MODE through a host seam
    ## (`TuiRuntime.themeService`) rather than through a registry.

  Garbage = [
    "", "   ", ":", "  :  ", ":teleport", ":nex", ":NEXT", ":n3xt",
    ":goto", ":goto twelve", ":frame -1", ":frame two", ":theme neon",
    ":info", ":info stack", ":origin", ":print", ":break", ":tracepoint",
  ]
    ## Everything a `:` prompt can be handed that is not a runnable command:
    ## empty, blank, a bare sigil, an unknown verb, a truncated verb, the right
    ## verb in the wrong case, a typo, six malformed arguments and four missing
    ## ones. Every one must be REPORTED.

# ---------------------------------------------------------------------------
# Reading §4.3 out of the specification
# ---------------------------------------------------------------------------

proc specPath(): string =
  ## Where the published block lives, resolved from THIS FILE rather than from
  ## the working directory, so the suite answers the same way however it is
  ## invoked. Same walk as `test_keymap_no_conflicts.specPath`.
  specDocumentPath("Front-Ends/CodeTracer-TUI.md")

proc parseAlias(comment: string): (string, string) =
  ## `(summary, alias)` from a §4.3 comment. `(alias: s)` is the document's own
  ## spelling and it is always last on the line.
  let open = comment.rfind("(alias:")
  if open < 0:
    return (comment.strip(), "")
  let close = comment.find(')', open)
  if close < 0:
    return (comment.strip(), "")
  let alias = comment[open + len("(alias:") ..< close].strip()
  (comment[0 ..< open].strip(), alias)

proc readSpecCommands(path: string): seq[SpecCommand] =
  ## Parse §4.3's fenced block.
  ##
  ## Raises rather than returning an empty sequence when the heading or the
  ## block is missing: an empty oracle would make every comparison below pass
  ## vacuously, which is the exact shape of failure this campaign's audit
  ## catalogues.
  if not fileExists(path):
    raise newException(IOError,
      "the §4.3 oracle is missing: " & path & " does not exist. This suite " &
      "reads the published GDB-compatible command surface out of the " &
      "codetracer-specs sibling checkout; clone it beside this repo (see " &
      "CLAUDE.md on the workspace layout) — there is nothing to configure " &
      "and nothing to skip.")
  let text = readFile(path)
  var inSection = false
  var inBlock = false
  result = @[]
  for line in text.splitLines():
    if not inSection:
      if line.strip() == SpecSectionHeading:
        inSection = true
      continue
    let trimmed = line.strip()
    if trimmed.startsWith("```"):
      if inBlock:
        break                                   # the block is over
      inBlock = true
      continue
    if trimmed.startsWith("### ") or trimmed.startsWith("## "):
      break
    if not inBlock or trimmed.len == 0 or trimmed[0] != ':':
      continue
    let hash = trimmed.find('#')
    if hash < 0:
      raise newException(IOError,
        "§4.3 line without a comment, which the block's shape does not " &
        "allow: " & trimmed)
    let left = trimmed[1 ..< hash].strip()
    let (summary, alias) = parseAlias(trimmed[hash + 1 .. ^1])
    var nameParts: seq[string] = @[]
    var argument = ""
    for token in left.splitWhitespace():
      if token.startsWith("<"):
        argument = token
      else:
        nameParts.add token
    result.add SpecCommand(name: nameParts.join(" "), argument: argument,
                           summary: summary, alias: alias)
  if result.len == 0:
    raise newException(IOError,
      "found " & SpecSectionHeading & " in " & path & " but parsed no " &
      "commands out of its fenced block. The oracle is empty, so every " &
      "comparison in this suite would pass without checking anything.")

# ---------------------------------------------------------------------------
# The structural walk over `app/`
# ---------------------------------------------------------------------------

proc stripComment(line: string): string =
  ## Everything before the first `#`.
  ##
  ## Naive with respect to `#` inside a string literal, and that is safe in ONE
  ## direction only: it can drop code, never invent it, so a call site hidden
  ## after a `#RRGGBB` literal would be UNDERCOUNTED. The mutation arm below is
  ## what keeps that honest — it plants a call and requires the count to move.
  let hash = line.find('#')
  if hash < 0: line else: line[0 ..< hash]

proc callSitesIn*(text: string; name: string): int =
  ## How many times `name(` is CALLED in `text`.
  ##
  ## A call is `name` immediately followed by `(`, with a non-identifier
  ## character before it, on a line that is not the declaration. Comments are
  ## stripped first.
  result = 0
  for rawLine in text.splitLines():
    let line = stripComment(rawLine)
    let trimmed = line.strip()
    if trimmed.startsWith("proc ") or trimmed.startsWith("func ") or
       trimmed.startsWith("template ") or trimmed.startsWith("method "):
      continue
    var at = 0
    while true:
      let found = line.find(name & "(", at)
      if found < 0:
        break
      at = found + name.len
      if found > 0:
        let before = line[found - 1]
        if before in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}:
          continue
      inc result

proc appRoot(): string =
  currentSourcePath().parentDir().parentDir()

proc appModules(): seq[string] =
  ## Every `.nim` under `app/`, repo-relative to `app/`, sorted.
  result = @[]
  for path in walkDirRec(appRoot(), relative = true):
    if path.endsWith(".nim"):
      result.add path.replace('\\', '/')
  result.sort()

# ---------------------------------------------------------------------------
# The dispatcher this suite drives
# ---------------------------------------------------------------------------

type
  ServiceLog = ref object
    ## What the host was asked to do. A `ref` so the closures below share one,
    ## which is what makes "the interpreter reached the seam" observable.
    breakpoints: seq[string]
    tracepoints: seq[TracepointRequest]
    themes: seq[string]
    quits: int

proc newServiceLog(): ServiceLog =
  ServiceLog(breakpoints: @[], tracepoints: @[], themes: @[], quits: 0)

proc wiredServices(log: ServiceLog): CommandServices =
  ## The host, wired. See this file's header on why these are not mocks.
  CommandServices(
    setBreakpoint: proc(path: string; line: int): bool =
      log.breakpoints.add path & ":" & $line
      true,
    runTracepoint: proc(request: TracepointRequest): int =
      log.tracepoints.add request
      3,
    threads: nil,
    registers: nil,
    setTheme: proc(name: string): bool =
      log.themes.add name
      true,
    quit: proc() =
      inc log.quits)

proc bareDispatcher(): Dispatcher =
  ## No ViewModels, no services. Every action must REPORT.
  Dispatcher()

proc sampleContext(): CommandContext =
  ## A position and a recording extent, as a value. Nothing here is fetched;
  ## the numbers are the caller's, which is what `CommandContext` is for.
  CommandContext(
    file: "/tmp/ctui10/shield.nr", line: 6, tick: 283, frameCount: 2,
    targets: initTimelineTargets(callBoundaries = @[9'u64, 18, 100, 262],
                                 mutations = @[],
                                 minTick = 0'u64, maxTick = 1314'u64),
    selectedVariable: "remaining_shield",
    functions: @[FunctionSite(name: "iterate_asteroids",
                              path: "/tmp/ctui10/shield.nr", line: 1)])

proc sampleArgumentFor(spec: CommandSpec): string =
  ## A VALID argument for a command §4.3 gives a placeholder, chosen so the
  ## parse succeeds. Derived from the placeholder rather than from the kind, so
  ## a command that grows an argument does not silently get an empty one.
  case spec.argument
  of "": ""
  of "<line|func>": "12"
  of "<expr>": "remaining_shield"
  of "<number>": "1"
  of "<tick>": "220"
  of "<var>": "remaining_shield"
  of "<dark|light>": "dark"
  else: "UNRECOGNISED-PLACEHOLDER-" & spec.argument

# ---------------------------------------------------------------------------

let published = readSpecCommands(specPath())

suite "CTUI-10: §4.3's command surface is the published one":

  test "§4.3 is read out of the published specification, not out of this file":
    checkpoint("oracle: " & specPath())
    ck fileExists(specPath())
    checkpoint("parsed commands: " & $published.len)
    ck published.len == ExpectedSpecCommands
    # Every parsed row carries a name and a summary. A parser that dropped the
    # comment would make the summary comparison below compare empty strings.
    var wellFormed = 0
    var aliased = 0
    for row in published:
      if row.name.len > 0 and row.summary.len > 0:
        inc wellFormed
      if row.alias.len > 0:
        inc aliased
    ck wellFormed == ExpectedSpecCommands
    checkpoint("commands with a published alias: " & $aliased)
    ck aliased == ExpectedAliases

  test "the implementation's table IS §4.3, row by row":
    ck Spec43Commands.len == published.len
    ck Spec43Commands.len == ExpectedSpecCommands
    var compared = 0
    var wrong: seq[string] = @[]
    for i, row in published:
      inc compared
      let spec = Spec43Commands[i]
      if spec.name != row.name:
        wrong.add "row " & $i & ": name spec `" & row.name & "` impl `" &
          spec.name & "`"
      if spec.alias != row.alias:
        wrong.add "row " & $i & " (" & row.name & "): alias spec `" &
          row.alias & "` impl `" & spec.alias & "`"
      if spec.argument != row.argument:
        wrong.add "row " & $i & " (" & row.name & "): argument spec `" &
          row.argument & "` impl `" & spec.argument & "`"
      if spec.summary != row.summary:
        wrong.add "row " & $i & " (" & row.name & "): summary spec `" &
          row.summary & "` impl `" & spec.summary & "`"
      let wantNeed = if row.argument.len > 0: anRequired else: anNone
      if spec.need != wantNeed:
        wrong.add "row " & $i & " (" & row.name & "): need " & $spec.need &
          " but §4.3 shows " & (if row.argument.len > 0: "an argument"
                                else: "none")
    if wrong.len > 0:
      for w in wrong:
        checkpoint(w)
    ck wrong.len == 0
    # THE SWEEP'S OWN SIZE, against its parameter rather than against a number
    # from a run.
    checkpoint("rows compared: " & $compared)
    ck compared == ExpectedSpecCommands
    ck compared == published.len
    # …and the enum covers the table exactly, in both directions, so a
    # seventeenth `CommandKind` with no §4.3 row is red here.
    var kinds: seq[string] = @[]
    for kind in CommandKind:
      kinds.add $kind
    var names: seq[string] = @[]
    for row in published:
      names.add row.name
    ck kinds.len == published.len
    ck kinds == names

  test "every published command is accepted; its alias is the same call":
    var accepted = 0
    var aliasPairs = 0
    for row in published:
      inc accepted
      let (found, kind, wasAlias) = lookupCommand(row.name)
      checkpoint("`" & row.name & "` -> " & $found & " " & $kind)
      ck found
      ck not wasAlias
      let spec = commandSpec(kind)
      let argument = sampleArgumentFor(spec)
      let line = ":" & row.name & (if argument.len > 0: " " & argument else: "")
      let byName = parseCommand(line)
      checkpoint(line & " -> " & $byName.status & " " & $byName.kind &
                 " arg `" & byName.argument & "` " & byName.message)
      ck byName.status == csOk
      ck byName.kind == kind
      ck byName.message.len == 0
      if row.alias.len == 0:
        continue
      inc aliasPairs
      let (aliasFound, aliasKind, aliasWas) = lookupCommand(row.alias)
      ck aliasFound
      ck aliasWas
      ck aliasKind == kind
      let aliasLine = ":" & row.alias &
        (if argument.len > 0: " " & argument else: "")
      let byAlias = parseCommand(aliasLine)
      checkpoint(aliasLine & " must equal " & line)
      # IDENTICAL STATE, as one value comparison rather than field by field —
      # see `CommandInvocation`'s own comment on why the typed spelling is not
      # in the value.
      ck byAlias == byName
    ck accepted == ExpectedSpecCommands
    ck aliasPairs == ExpectedAliases

  test "the command form IS the key form — one dispatch, not two":
    let d = bareDispatcher()
    let ctx = sampleContext()
    var bound = 0
    var unbound: seq[CommandKind] = @[]
    for row in published:
      let (_, kind, _) = lookupCommand(row.name)
      let spec = commandSpec(kind)
      let argument = sampleArgumentFor(spec)
      let (isBound, action) = keyActionFor(kind)
      if not isBound:
        unbound.add kind
        continue
      inc bound
      let viaCommand = runCommand(d, ctx,
        ":" & row.name & (if argument.len > 0: " " & argument else: ""))
      let viaKey = dispatchAction(d, ctx, action, argument)
      checkpoint(":" & row.name & " -> " & $viaCommand.dispatch.status & " " &
                 $viaCommand.dispatch.action & " | key " & $action & " -> " &
                 $viaKey.status & " " & $viaKey.action)
      # THE WHOLE RESULT, including its human-readable detail: a command that
      # reached a different arm would differ in the detail even where the
      # status and action matched.
      ck viaCommand.dispatch == viaKey
      ck viaCommand.dispatch.action == action
    checkpoint("§4.2-bound commands: " & $bound)
    ck bound == ExpectedSpecCommands - CommandOnlyKinds.len
    # …and the six §4.3-only commands are EXACTLY the ones `CommandOnlyKinds`
    # names, in both directions.
    unbound.sort(proc(a, b: CommandKind): int = cmp($a, $b))
    var declared = CommandOnlyKinds
    declared.sort(proc(a, b: CommandKind): int = cmp($a, $b))
    checkpoint("commands §4.2 binds no key to: " & $unbound)
    ck unbound == declared
    ck unbound.len == 7
    for kind in CommandOnlyKinds:
      let (isBound, action) = keyActionFor(kind)
      ck not isBound
      ck action == kaNone

  test "every ViewModel action proc is called from exactly one file":
    # THE STRUCTURAL HALF OF CONTRACT 1. A second dispatch path is, by
    # definition, a second file that calls one of these.
    let modules = appModules()
    checkpoint("modules under app/: " & $modules.len)
    # THE SIZE, not "more than none" — trap 4b: an existential control is
    # satisfied by one member of a set whose size is knowable, and this one is
    # (counted 2026-09-06). A walk that found one file would satisfy every
    # "called from exactly one file" row below for free.
    ck modules.len == ExpectedAppModules
    var sources: seq[(string, string)] = @[]
    for rel in modules:
      sources.add (rel, readFile(appRoot() / rel))
    ck sources.len == modules.len

    var procsChecked = 0
    var violations: seq[string] = @[]
    for entry in SingleSiteProcs:
      inc procsChecked
      var callers: seq[string] = @[]
      var total = 0
      for pair in sources:
        let n = callSitesIn(pair[1], entry[0])
        if n > 0:
          callers.add pair[0]
          total += n
      checkpoint(entry[0] & "( called from " & callers.join(", ") & " — " &
                 $total & " site(s)")
      if callers.join("|") != entry[1]:
        violations.add entry[0] & ": expected only " & entry[1] & ", found " &
          (if callers.len == 0: "NOTHING" else: callers.join("|"))
      # …and it is called at least once, so "exactly one file" is not
      # satisfied by a proc nobody calls.
      ck total > 0
    if violations.len > 0:
      for v in violations:
        checkpoint(v)
    ck violations.len == 0
    ck procsChecked == SingleSiteProcs.len
    ck procsChecked == 15

    # THE MUTATION ARM. A counter that cannot be made to move is
    # indistinguishable from one that is not reading the files.
    # The name is CONCATENATED rather than written whole, so this file does not
    # itself become a second call site of the very proc the walk above pins to
    # one. That is not cosmetic: written literally, the arm made the walk report
    # `tests/test_gdb_command_surface.nim` as a violation of its own rule.
    let planted = "proc somewhereElse(vm: DebugControlsVM) =\n" &
      "  vm.step" & "Forward()\n" &
      "  vm.step" & "Forward()\n"
    checkpoint("planted two calls: " & $callSitesIn(planted, "stepForward"))
    ck callSitesIn(planted, "stepForward") == 2
    # …and the DECLARATION is not a call, which is what stops the rule from
    # reporting every proc as its own second dispatch path.
    ck callSitesIn("proc step" & "Forward*(vm: DebugControlsVM) =\n  discard\n",
                   "stepForward") == 0
    # …nor is a mention inside a comment.
    ck callSitesIn("  # see vm.step" & "Forward() for the real one\n",
                   "stepForward") == 0
    # …nor is a longer identifier that merely ends with the name.
    ck callSitesIn("  vm.reallyStep" & "Forward()\n", "stepForward") == 0

  test "the six §4.3-only commands reach their seam, or report its absence":
    let ctx = sampleContext()
    let log = newServiceLog()
    var wired = bareDispatcher()
    wired.services = wiredServices(log)

    # `:tracepoint` COMPOSES CTUI-8's request and hands it to the sweep.
    let tp = runCommand(wired, ctx, ":tracepoint remaining_shield")
    checkpoint(":tracepoint -> " & $tp.dispatch.status & " " & tp.message)
    ck tp.dispatch.status == drDone
    ck tp.hasTracepoint
    ck tp.tracepoint.path == ctx.file
    ck tp.tracepoint.line == ctx.line
    ck tp.tracepoint.expression == "remaining_shield"
    ck log.tracepoints.len == 1
    ck log.tracepoints[0] == tp.tracepoint
    ck tp.message.contains("3 hit(s)")

    # `:theme` VALIDATES against §4.3's own `<dark|light>` before it dispatches.
    for name in ThemeNames:
      let themed = runCommand(wired, ctx, ":theme " & name)
      ck themed.dispatch.status == drDone
      ck themed.message == "theme " & name
    ck log.themes == @["dark", "light"]
    let badTheme = runCommand(wired, ctx, ":theme neon")
    ck badTheme.invocation.status == csBadArgument
    ck badTheme.message.contains("neon")
    ck log.themes.len == 2                       # the bad one did NOT dispatch

    # `:quit` is §4.2's `q`, so it goes through `dispatchAction`.
    let quit = runCommand(wired, ctx, ":quit")
    ck quit.dispatch.status == drDone
    ck quit.dispatch.action == kaQuit
    ck log.quits == 1
    ck runCommand(wired, ctx, ":q").dispatch == quit.dispatch
    ck log.quits == 2

    # `:break` resolves a NUMBER against the cursor's file and a NAME against
    # the recording's own functions.
    let byLine = runCommand(wired, ctx, ":break 12")
    ck byLine.dispatch.status == drDone
    ck log.breakpoints[^1] == ctx.file & ":12"
    let byName = runCommand(wired, ctx, ":break iterate_asteroids")
    ck byName.dispatch.status == drDone
    ck log.breakpoints[^1] == ctx.functions[0].path & ":" &
      $ctx.functions[0].line
    let byNothing = runCommand(wired, ctx, ":break no_such_function")
    ck byNothing.dispatch.status == drRejected
    ck byNothing.message.contains("no_such_function")
    ck log.breakpoints.len == 2                  # the refusal sent nothing

    # A HOST WITH NO MODE SWITCH, AND THE ONE §4.3 PUBLISH NOTHING IN THIS
    # WORKSPACE IMPLEMENTS. Accepted, dispatched, and REPORTED as unsupported
    # — never silent, and never a green pass over a stub. See
    # `interpreter.nim`'s header table. (The shipped host DOES install a
    # `:theme` switch — `TuiRuntime.themeService`, read back off a real
    # terminal by `tests/real_terminal/test_plat46_design_tokens.nim`.)
    let noTheme = runCommand(bareDispatcher(), ctx, ":theme dark")
    checkpoint(":theme with no host -> " & noTheme.message)
    ck noTheme.invocation.status == csOk
    ck noTheme.dispatch.status == drUnsupported
    ck noTheme.message == NoThemeSurfaceNote
    # …AND THE CLAIM IN THAT MESSAGE IS MEASURED, not asserted in prose. Every
    # style this front-end paints is a `const CellStyle` literal and nothing
    # under `app/` names `isonim-tui`'s `ThemeRegistry`.
    #
    # CTUI-14 UPDATE, and it is the reason this comment is not simply deleted:
    # `-t/--theme` IS BUILT and these two numbers did not move, which is the
    # interesting part. The palettes did not come from rewriting 121 literals
    # or from adopting a registry; they came from
    # `app/theme/degradation.tintsFor`, because `degradeRows` was already
    # re-styling every span of a composited screen by SEMANTIC ROLE at the
    # resolved tier — that pass is the theme hook, and a theme is a different
    # tint table behind it.
    #
    # So what `:theme` lacked was not a palette. It was a way to change
    # the capabilities on a LIVE session and repaint, which is a host act.
    # 2026-09-26: that seam exists (`TuiRuntime.themeService` →
    # `host/terminal_probe.switchTheme`), because the terminal is now painted
    # from design-system ROLES resolved per mode; a bare dispatcher still has
    # no host and still reads `unsupported`. The counts below stay as the
    # measurement of the literal surface; `ThemeRegistry` stays unused.
    var styleLiterals = 0
    var filesWithStyles = 0
    var themeReferences = 0
    for rel in appModules():
      let text = readFile(appRoot() / rel)
      let n = callSitesIn(text, "CellStyle")
      if n > 0:
        inc filesWithStyles
        styleLiterals += n
      themeReferences += callSitesIn(text, "ThemeRegistry")
    checkpoint($styleLiterals & " CellStyle literal(s) in " &
               $filesWithStyles & " file(s); " & $themeReferences &
               " ThemeRegistry reference(s)")
    ck styleLiterals == ExpectedStyleLiterals
    ck filesWithStyles == ExpectedStyledFiles
    ck themeReferences == 0
    let noRegs = runCommand(bareDispatcher(), ctx, ":info registers")
    checkpoint(":info registers -> " & noRegs.message)
    ck noRegs.invocation.status == csOk
    ck noRegs.invocation.kind == cmdInfoRegisters
    ck noRegs.dispatch.status == drUnsupported
    ck noRegs.message == NoRegisterSurfaceNote
    # §4.2's `m` — CTUI-7 measured that the engine has no `readMemory` arm —
    # is the third of the same shape, and it comes through the KEY path.
    let noMemory = dispatchAction(bareDispatcher(), ctx, kaViewMemoryDump)
    ck noMemory.status == drUnsupported
    ck noMemory.detail == NoMemorySurfaceNote

    # `:info threads` and `:print` and `:frame` with nothing wired: reported,
    # each naming what is missing.
    for line in [":info threads", ":print remaining_shield", ":frame 1"]:
      let out2 = runCommand(bareDispatcher(), ctx, line)
      checkpoint(line & " with nothing wired -> " & $out2.dispatch.status &
                 " " & out2.message)
      ck out2.invocation.status == csOk
      ck out2.dispatch.status == drUnavailable
      ck out2.message.len > 0

  test "an argument §4.3 requires is required, and its absence names it":
    let d = bareDispatcher()
    let ctx = sampleContext()
    var required = 0
    for row in published:
      if row.argument.len == 0:
        continue
      inc required
      let bare = parseCommand(":" & row.name)
      checkpoint(":" & row.name & " (no argument) -> " & $bare.status & " " &
                 bare.message)
      ck bare.status == csMissingArgument
      ck bare.message.contains(row.argument)
      ck bare.message.contains(row.name)
      # …and running it reports rather than dispatching.
      let out2 = runCommand(d, ctx, ":" & row.name)
      ck out2.dispatch.status == drRejected
      ck out2.message == bare.message
    checkpoint("commands with a required argument: " & $required)
    ck required == 8   # `:watches <hide|show>` (2026-10-24) is the eighth
    # THE POSITIVE TWIN: the ten with no placeholder accept a bare line.
    var bareOk = 0
    for row in published:
      if row.argument.len > 0:
        continue
      inc bareOk
      ck parseCommand(":" & row.name).status == csOk
    ck bareOk == ExpectedSpecCommands - required

  test "nothing this prompt can be handed is silent":
    # CONTRACT 2, over three populations: the published commands, their
    # aliases, and everything that is not a command at all.
    let d = bareDispatcher()
    let ctx = sampleContext()
    var examined = 0
    for row in published:
      let (_, kind, _) = lookupCommand(row.name)
      let argument = sampleArgumentFor(commandSpec(kind))
      for spelling in [row.name, row.alias]:
        if spelling.len == 0:
          continue
        inc examined
        let out2 = runCommand(d, ctx,
          ":" & spelling & (if argument.len > 0: " " & argument else: ""))
        if out2.message.len == 0:
          checkpoint("SILENT: :" & spelling)
        ck out2.message.len > 0
        ck describeOutcome(out2).len > 0
    ck examined == ExpectedSpecCommands + ExpectedAliases

    var garbageExamined = 0
    for line in Garbage:
      inc garbageExamined
      let out2 = runCommand(d, ctx, line)
      checkpoint("`" & line & "` -> " & $out2.invocation.status & ": " &
                 out2.message)
      ck out2.invocation.status != csOk
      ck out2.message.len > 0
      ck out2.dispatch.status == drRejected
      ck describeOutcome(out2).startsWith($out2.invocation.status)
    ck garbageExamined == Garbage.len
    ck garbageExamined == 19

    # An unknown VERB names the word the user typed, which is what makes the
    # report actionable rather than merely present.
    let unknown = parseCommand(":teleport 4")
    ck unknown.status == csUnknown
    ck unknown.message.contains("teleport")
    # …and a command spelled in the wrong case is UNKNOWN rather than accepted
    # — see `interpreter.nim`'s header on why there is no case folding and no
    # prefix matching.
    ck parseCommand(":NEXT").status == csUnknown
    ck parseCommand(":nex").status == csUnknown

  test "the `:` prompt keeps a history and completes from a value":
    var prompt = initCommandLineModel(pkCommand)
    ck prompt.open(pkCommand) == claOpened
    ck prompt.open
    ck prompt.buffer == ""
    for ch in ":next":
      discard prompt.insert($ch)
    ck prompt.buffer == ":next"
    ck prompt.cursorColumn() == 1 + prompt.buffer.len
    let (action, line) = prompt.submit()
    ck action == claSubmitted
    ck line == ":next"
    ck not prompt.open
    ck prompt.history == @[":next"]

    # A repeat MOVES the entry rather than growing the history.
    discard prompt.open(pkCommand)
    for ch in ":goto 220":
      discard prompt.insert($ch)
    discard prompt.submit()
    discard prompt.open(pkCommand)
    for ch in ":next":
      discard prompt.insert($ch)
    discard prompt.submit()
    ck prompt.history == @[":goto 220", ":next"]
    ck prompt.history.len == 2

    # …and a blank line is not history.
    discard prompt.open(pkCommand)
    discard prompt.insert("  ")
    discard prompt.submit()
    ck prompt.history.len == 2

    # BROWSING STASHES THE PARTIAL LINE, and `Down` past the newest restores it.
    discard prompt.open(pkCommand)
    for ch in ":br":
      discard prompt.insert($ch)
    ck prompt.historyPrev() == claHistoryMoved
    ck prompt.buffer == ":next"
    ck prompt.historyPrev() == claHistoryMoved
    ck prompt.buffer == ":goto 220"
    ck prompt.historyPrev() == claNoHistory
    ck prompt.buffer == ":goto 220"
    ck prompt.historyNext() == claHistoryMoved
    ck prompt.buffer == ":next"
    ck prompt.historyNext() == claHistoryMoved
    ck prompt.buffer == ":br"
    ck prompt.historyNext() == claNoHistory

    # COMPLETION TAKES CANDIDATES AS A VALUE — `commandNames()` is passed in,
    # never imported by the view. `re` matches the three `reverse-*` spellings
    # and cycles through them in sorted order.
    let names = commandNames()
    ck names.len == ExpectedSpecCommands + ExpectedAliases
    discard prompt.open(pkCommand)
    for ch in "reverse-":
      discard prompt.insert($ch)
    ck prompt.complete(names) == claCompleted
    ck prompt.completions == @["reverse-continue", "reverse-next",
                               "reverse-step"]
    ck prompt.buffer == "reverse-continue"
    ck prompt.complete(names) == claCompleted
    ck prompt.buffer == "reverse-next"
    ck prompt.complete(names) == claCompleted
    ck prompt.buffer == "reverse-step"
    ck prompt.complete(names) == claCompleted
    ck prompt.buffer == "reverse-continue"       # cycles
    ck prompt.completionHint().len > 0

    # An exact prefix with ONE candidate completes and does not cycle.
    discard prompt.open(pkCommand)
    for ch in "tra":
      discard prompt.insert($ch)
    ck prompt.complete(names) == claCompleted
    ck prompt.buffer == "tracepoint"
    ck prompt.completions == @["tracepoint"]
    ck prompt.completionHint() == ""

    # NO CANDIDATE IS REPORTED. `claNoCompletion` and a message, not silence.
    discard prompt.open(pkCommand)
    for ch in "zz":
      discard prompt.insert($ch)
    ck prompt.complete(names) == claNoCompletion
    ck prompt.message == NoCompletionText
    ck prompt.buffer == "zz"

    # The ARGUMENT completes from a different value through the same call.
    discard prompt.open(pkCommand)
    for ch in "break iter":
      discard prompt.insert($ch)
    ck prompt.complete(@["iterate_asteroids", "calculate_damage"]) ==
      claCompleted
    ck prompt.buffer == "break iterate_asteroids"

    # `Esc` drops the buffer and keeps the history; `Backspace` on an empty
    # buffer does NOT close the prompt.
    discard prompt.open(pkCommand)
    discard prompt.insert("x")
    ck prompt.cancel() == claCancelled
    ck not prompt.open
    ck prompt.history.len == 2
    discard prompt.open(pkCommand)
    ck prompt.backspace() == claEdited
    ck prompt.open
    ck prompt.buffer == ""

    # `applyKey` accepts BOTH spellings a token reaches a prompt in: the raw
    # byte the snapshot runtime frames and the canonical name `keymap.keyName`
    # produces.
    discard prompt.open(pkCommand)
    ck prompt.applyKey("n") == claEdited
    ck prompt.applyKey("\x7f") == claEdited
    ck prompt.buffer == ""
    ck prompt.applyKey("q") == claEdited
    ck prompt.applyKey("Backspace") == claEdited
    ck prompt.buffer == ""
    ck prompt.applyKey("\t", names) == claCompleted
    ck prompt.applyKey("\x1b") == claCancelled
    ck not prompt.open
    # A CLOSED prompt declines every key rather than swallowing it — which is
    # what keeps `Ctrl+c` reaching the quit binding.
    ck prompt.applyKey("n") == claUnhandled
    ck prompt.applyKey("\r") == claUnhandled

    # The three sigils are §4.2's three prompt keys, and the value IS the sigil.
    ck $pkCommand == ":"
    ck $pkSearchForward == "/"
    ck $pkSearchBackward == "?"
    var search = initCommandLineModel(pkSearchForward)
    discard search.open(pkSearchForward)
    for ch in "shield":
      discard search.insert($ch)
    ck search.promptText(40) == "/shield" & repeatGlyph(" ", 33)
    ck search.cursorColumn() == 7

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
