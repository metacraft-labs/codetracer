## codetracer_embed.nim — the CodeTracer Embed SDK facade.
##
## **This module is the SDK's entire public surface.** Everything a consumer
## may use is re-exported here; anything not re-exported here is private and
## may change without a version bump
## ([CodeTracer-Embed-SDK.md](../../../../codetracer-specs/Planned-Features/CodeTracer-Embed-SDK.md)
## §7: "Anything not exported from `index.js` / the Nim `codetracer_embed`
## module is private").
##
## A consumer writes:
##
## ```nim
## import codetracer_embed
##
## let backend = newMockBackendService(autoRespond = true).toBackendService()
## let session = newDebuggerSession(backend)
## session.launch(httpRangeTrace("https://cdn.example.com/t/ab/cd/abc.../"))
## echo session.position.file
## session.dispose()
## ```
##
## and never `import viewmodel/store/replay_data_store`. That rule is not a
## review convention: `ci/test/sdk-facade-boundary.sh` fails the build when a
## declared consumer reaches past this module, which is the enforcement
## [Client-SDK.md](../../../../codetracer-specs/BlockTracer/Client-SDK.md)
## §1.1 asks for and the mirror of BlockTracer's own
## `test_debugger_panes_use_only_sdk_facade`.
##
## ## What is here, and why (spec §3.1)
##
## | §3.1 row            | Exported                                                                 |
## | ------------------- | ------------------------------------------------------------------------ |
## | `ReplayDataStore`   | `store/replay_data_store`, `store/types`, `store/request_tracker`, `store/degraded_state` |
## | Panel ViewModels    | `CalltraceVM` `EventLogVM` `TimelineVM` `StateVM` `FlowVM` `EditorVM` `DebugControlsVM` `RequestPanelVM` |
## | Source access       | `SourceVM` (`viewmodels/source_vm`) and `SourceProvider` (`sdk/source_provider`) |
## | `BackendService`    | `backend/backend_service`, `backend/mock_backend`, `backend/dap_commands` |
## | Session lifecycle   | `DebuggerSession`, `SessionViewModel`, `AppViewModel`                     |
## | Seek coalescing     | `ScrubQueue` (`sdk/scrub_queue`)                                          |
## | `TraceSource`       | `sdk/trace_source`                                                        |
## | Clock               | `isonim/core/clock`, `isonim/testing/test_utils` (`withFakeTime`)         |
## | Types               | `store/types` — the trace, location, frame, value, event and span models  |
##
## The "Source access" row is not one of §3.1's original rows; it is CTUI-4's
## addition, and it is written into this table rather than left implicit
## because a consumer that cannot see it will reimplement it. Its argument is
## in `viewmodels/source_vm.nim`'s header: **no ViewModel owned the text of the
## file at the current debugger location**, because the desktop delegates that
## to Monaco. A front-end without Monaco — the terminal one, and any embedder
## rendering source itself — could not obtain it through this facade at all,
## and would have had to reach past it or invent a second answer to "what is
## the source at this stop?".
##
## Two rows of §3.1 have no Nim symbol and are therefore absent by
## construction rather than by omission:
##
##   * **Replay engine.** `db-backend` compiled to `wasm32` is a build
##     artifact (`src/db-backend/`), not a Nim module. It reaches a consumer
##     through the packaging described in §5, and through a `BackendService`
##     at runtime. There is nothing here to export.
##   * **Generated TypeScript declarations.** §6.4's generator is Mode J and
##     belongs to M3. The Nim types it will be generated *from* are
##     `store/types`, exported below.
##
## ## What is deliberately not here
##
## | Withheld                                       | Spec                                                                     |
## | ---------------------------------------------- | ------------------------------------------------------------------------ |
## | `viewmodel/views/*`, `app/isonim_app*`         | §3.2 row 1 — "any rendering, any CSS, any component"                     |
## | `backend/real_backend`                         | Electron/`jsffi` renderer bridge; §3.2 row 2                             |
## | `backend/stdio_backend`, `headless_session`    | spawn a local `replay-server` via `std/osproc`; a native harness, not an embeddable transport |
## | `collab/*`, `sync/*`, `agent_service`          | product surfaces of the desktop app, not the replay core                 |
## | The remaining 40+ ViewModels                   | §3.1 names seven panels; the rest are upstream's phase 5 (BlockTracer.milestones.org M2b) |
## | Any chain concept                              | §3.2 last row — transaction, block, chain id, generation. Resolving a chain's data to a trace is Client-SDK.md's layer, never this one |
##
## The last row is the one that will be under pressure, because BlockTracer is
## this SDK's first consumer and a chain concept added "just for BlockTracer"
## will always look local and reasonable. `ci/test/sdk-facade-boundary.sh`
## walks this module's transitive import graph and fails on one.
##
## ## Reactivity
##
## Mode N (§4.1) consumers read IsoNim signals directly — "signals cross no
## boundary". `isonim/core/[signals, computation, owner]` are re-exported so
## `store.debugger.val` and `createMemo` are in scope from this one import.
## IsoNim is a peer package, not an SDK internal: importing it directly is
## allowed and is not a boundary violation. The `Readable`/`subscribe` bridge
## of §6.1 is Mode J and belongs to M3.

# ---------------------------------------------------------------------------
# Reactivity contract (§4.1)
# ---------------------------------------------------------------------------
import isonim/core/[signals, computation, owner]
export signals, computation, owner

import isonim/viewmodel
export viewmodel

# ---------------------------------------------------------------------------
# Clock (§3.1) — IsoNim already ships exactly what the row asks for: a real
# clock, a TestClock, and `withFakeTime` for deterministic consumer tests.
# Re-exported rather than reimplemented.
# ---------------------------------------------------------------------------
import isonim/core/clock
export clock

import isonim/testing/test_utils
export test_utils

# ---------------------------------------------------------------------------
# BackendService (§3.1) — the injectable transport, the mock every consumer
# test drives, and `WorkerBackendService`, the DAP-over-`postMessage` driver
# for the WASM replay worker.
#
# `worker_backend` owns the protocol only; the `Worker` itself is injected as
# a pair of procs. That keeps `std/jsffi` and the §5.1 `assetBase` decision
# outside this graph — a consumer that already has a worker, and a consumer
# that wants the SDK to construct one, use the same driver.
# ---------------------------------------------------------------------------
import backend/backend_service
export backend_service

import backend/mock_backend
export mock_backend

import backend/worker_backend
export worker_backend

import backend/dap_commands
export dap_commands

# ---------------------------------------------------------------------------
# ReplayDataStore and the trace data models (§3.1, rows 1 and 8)
# ---------------------------------------------------------------------------
import input/editor_pointer
export editor_pointer

import viewmodels/editor_gutter_lanes
export editor_gutter_lanes

import store/types
export types

import store/request_tracker
export request_tracker

# The degraded-state catalogue (BlockTracer/Page-Descriptions.md §14) — the
# six rows a debugger over a trace can be in, as enums, plus the per-pane
# sensitivity sets and the one function that resolves them. Exported by name
# rather than relied upon through `replay_data_store`'s re-export, because a
# consumer's view renders these values directly and §7 makes only what is
# named here public.
import store/degraded_state
export degraded_state

import store/replay_data_store
export replay_data_store

# ---------------------------------------------------------------------------
# Panel ViewModels (§3.1, row 2)
#
# The seven the spec names, plus `TimelineVM` — see the note beside its
# import below on why it is here and what it costs (nothing). `RequestPanelVM`
# is the spans ViewModel:
# it is the VM over `ReplayDataStore.requestSpans`, which is what the spec's
# `SpansVM` refers to. The name difference is recorded rather than papered
# over — see the module note in `viewmodels/request_panel_vm.nim`.
# ---------------------------------------------------------------------------
import viewmodels/calltrace_vm
export calltrace_vm

import viewmodels/async_click_motion
export async_click_motion

import viewmodels/event_log_vm
export event_log_vm

import viewmodels/sequence_diagram_vm
export sequence_diagram_vm

# The Timeline panel's ViewModel (CTUI-8).
#
# Exported for the same reason `origin_chain_vm` was, and it adds NOTHING to
# the facade's import graph: `timeline_vm` imports `isonim/core/*`,
# `isonim/viewmodel`, `backend/backend_service` and `store/*`, every one of
# which is already inside the graph `ci/test/sdk-facade-boundary.sh` walks. It
# was unreachable from an embedder only because this file did not name it, and
# §7 makes anything not exported here private.
#
# `TimelineVM.seek` is the ONE seek path a front-end has: it sends
# `ct/timeline-seek`, which `dap_server.rs` routes into `Handler::goto_ticks`.
# A consumer given `EventLogVM` and not this one can select an event and cannot
# go to it.
import viewmodels/timeline_vm
export timeline_vm

import viewmodels/state_vm
export state_vm

# PLAT-51: which values the step that produced the stop changed — the one
# model the desktop's, the terminal's and GPUI's changed-value styling read.
import viewmodels/value_changes
export value_changes

import viewmodels/flow_vm
export flow_vm

import viewmodels/flow_condition_highlight
export flow_condition_highlight

# Omniscience's renderer-neutral layout: where each inline value goes, which
# expression heads which column, how deep a line is nested, which steps belong
# to which pass of a loop, and whether a label reads `[x=10]`, `[→230]` or
# `[x: 10→20]`.
#
# It is exported beside `FlowVM` because without it `FlowVM` is not a usable
# Omniscience surface — it carries the loop selection and the loaded window, but
# every *placement* decision the spec's "Value Positioning" section names lived
# in `ui/flow.nim`, which §3.2 excludes from this package twice over (Monaco,
# and "any rendering"). A consumer given only `FlowVM` would have to
# reimplement, or copy, the arithmetic that decides which label belongs beside
# which expression.
#
# It is IN this package rather than one layer up because it is a computation
# over trace data and source text and contains no pixel, no unit, no CSS class
# and no DOM node — which is also what lets `ci/test/sdk-facade-boundary.sh`
# keep it here.
import viewmodels/flow_layout
export flow_layout

# Value Origin Tracking's ViewModel (Value-Origin-Tracking.milestones.org M4).
#
# The capability — `ct/originChain`, the chain model, the breadcrumb stack, the
# pinned chains, the batched placeholder fill — has been built, tested and
# shipped on the desktop since the campaign closed
# (Value-Origin-Campaign-Closeout.md, 2026-06-18). It was simply not reachable
# from an embedder, because this facade did not name it: §7 makes anything not
# exported here private.
#
# Exporting it adds NOTHING to the facade's import graph, and not as an
# estimate: `session_vm` already imports `origin_chain_vm`, and `state_vm` and
# `scratchpad_vm` already import `origin_chain_types`, so both modules have been
# inside the graph `ci/test/sdk-facade-boundary.sh` walks all along —
# unreachable only because this file did not name them. The measured count is
# 49 modules with and without these four lines.
#
# In particular it introduces no chain concept, and that is
# checkable by reading `origin_chain_types.nim` rather than by taking this
# comment's word: `OriginChain` is `queryVariable`, `queryStepId`, a `seq` of
# `OriginHop` and a `Terminator`; a hop carries a source expression, an
# `OriginLocation` of `path`/`line`/`rrTicks`, and operand snapshots. There is
# no block, no transaction, no address and no chain id anywhere in the type —
# an origin CHAIN is a chain of causes, which value came from which earlier
# value. `ci/test/sdk-facade-boundary.sh` is the enforcement.
import viewmodels/origin_chain_types
export origin_chain_types

import viewmodels/origin_chain_vm
export origin_chain_vm

# PLAT-70 Part E: `o` / `O` as a value, shared by the terminal and GPUI.
import viewmodels/origin_walk
export origin_walk

import viewmodels/editor_vm
export editor_vm
import viewmodels/extensions_page_vm
export extensions_page_vm

import viewmodels/debug_controls_vm
export debug_controls_vm

import viewmodels/request_panel_vm
export request_panel_vm

# PLAT-62: the Constraints pane's ViewModel — its rows, their links to source,
# the selection and the row menu — which the terminal and GPUI front-ends draw
# (and the native row menu reads, `headless_app/constraint_menu`). Adds
# `common/noir_constraints` and the pure Noir declaration scan
# (`ct_test/frameworks/noir_test_syntax`, `std/*` and `ct_test/contracts`
# only) to the facade's graph.
import viewmodels/constraints_vm
export constraints_vm

# PLAT-52: the Terminal Output pane — its ViewModel and the pure model under
# it (the line view's styled fragments, the screen emulator with its snapshots
# and the built-in scrubber's marks; `terminal_output_vm` re-exports
# `terminal_output_model`), and the list panes' scrollbar SCRUBBER model
# (Scrollbar-Scrubbers.md §3). The terminal and GPUI front-ends draw both, so
# both must be behind this one door. Adds nothing to the facade's import graph
# beyond the three modules: they import `std/*`, `isonim/core/*`,
# `isonim/viewmodel`, `backend_service` and `store/*`, all already here.
import viewmodels/terminal_output_vm
export terminal_output_vm

import viewmodels/cell_history_vm
export cell_history_vm

# PLAT-61: the Shell pane's model (CodeTracer-Shell.md §7) — its rows, its
# actions' words and glyphs, its keys. The terminal and GPUI front-ends draw
# from it, so it is behind this one door. Adds nothing to the import graph:
# `session_vm` already imports it, and it imports only `std/*`,
# `isonim/core/*`, `isonim/viewmodel`, `store/*` and `terminal_output_model`.
import viewmodels/shell_vm
export shell_vm

import viewmodels/scrollbar_scrubber
export scrollbar_scrubber

# PLAT-70: a text pane's horizontal view and its overflow-only bar — the
# scrubber model on the column axis (Horizontal-Overflow.md §4). Pure; imports
# only `scrollbar_scrubber`.
import viewmodels/horizontal_scroll
export horizontal_scroll

# PLAT-70 Part B: the table panes' cut cells, their full text on hover and
# under the row, and the columns' widths (Horizontal-Overflow.md §5). Pure;
# imports only `std/*` and the presenter's vocabulary, already here.
import viewmodels/table_overflow
export table_overflow

# PLAT-70 Part I: the table panes' column widths and whether a table pane
# scrolls sideways — CSS's automatic table layout over each column's minimum
# and preferred widths (Horizontal-Overflow.md §5.5). Pure; imports only
# `horizontal_scroll`.
import viewmodels/table_fit
export table_fit

# PLAT-55: the Problems pane's row — its four parts as the desktop's flex row
# lays them out (`errors_vm.problemsFit`), which the terminal's pane fits.
from viewmodels/errors_vm import problemsFit, ProblemColumnNames
export problemsFit, ProblemColumnNames

# PLAT-60: the Low Level Code pane — the listing's rows, its cross-reference
# with the source, its header's words and its row menu, which the terminal's
# and GPUI's panes draw as the desktop's view does. Imports `std/*`,
# `isonim/*`, `backend_service`, `store/*`, `generated_code_anchors` (pure),
# `source_vm` (here already) and `sdk/source_provider` (here already).
import viewmodels/low_level_code_vm
export low_level_code_vm

# PLAT-63: the Verification pane — a Verno run's findings by kind, the
# counterexample a failed obligation opens, the pane's cursor, a press and
# its row menu, which the terminal's and GPUI's panes draw as the desktop's
# view does. Pure: `std/*`, `isonim/*`, `ct_test/contracts`,
# `ui/flow_loop_math` and the verification modules; no process, no file.
import viewmodels/verification_vm
export verification_vm
import viewmodels/verification_report
export verification_report
import viewmodels/verification_payload
export verification_payload
import viewmodels/counterexample_session_vm
export counterexample_session_vm

# CTFEAT-M3 (`Test-Results-Pane.md` TR-AREQ1..3): the Test Results pane's
# smart single-button freshness model and right-click context menu descriptor
# with live router-resolved shortcuts, shared by Desktop/Web, GPUI, and TUI.
from viewmodels/test_results_vm import
  TestResultsVM, TestResultsRow, TestFreshness, TestStalenessVerdict,
  TestRowMenuAction, TestRowMenuItem, TestShortcutResolver,
  rowContextMenu, rowContextMenuFor, runRowMenuAction,
  operationOf, testRowMenuActionOfOperation, testResultsScopePath, labelOf
export
  TestResultsVM, TestResultsRow, TestFreshness, TestStalenessVerdict,
  TestRowMenuAction, TestRowMenuItem, TestShortcutResolver,
  rowContextMenu, rowContextMenuFor, runRowMenuAction,
  operationOf, testRowMenuActionOfOperation, testResultsScopePath, labelOf

# PLAT-70 Part C: the editor's find session — highlight as you type, the
# walk, accept and cancel, the seeds and the word-under-the-caret launchers
# (Find-And-Incremental-Search.md §3, §4). Imports only `editing_core` (here
# already) and `std/*`.
import viewmodels/find_vm
export find_vm
# Its operations as the native front-ends run them (`runFind`, the field's
# keys, the per-frame bounded scan `findScanFrame`), shared by GPUI, zgui and
# the terminal. Imports `find_vm` and the keymap router's types (here already).
import viewmodels/find_dispatch
export find_dispatch

# ---------------------------------------------------------------------------
# Visual replay (PLAT-15)
#
# `CodeTracer-TUI-Graphics.md` §1: "the hard part is already done elsewhere …
# `frame_viewer_vm.nim`, `pixel_history_vm.nim` and `visual_replay_client.nim`
# already exist in the ViewModel layer. **The terminal needs a view, not an
# engine.**" A view in `src/frontend/tui/app/` may reach exactly one door, and
# these three were not behind it — so PLAT-15's binding could not have been
# written without either widening the facade or breaking the layer rule.
#
# EXPORTING THEM ADDS NOTHING TO THE FACADE'S IMPORT GRAPH, and that is
# measured rather than assumed: all three import only `std/*`,
# `isonim/core/*`, `isonim/viewmodel` and `store/replay_data_store`, every one
# of which the facade already carries. `ci/test/sdk-facade-boundary.sh`'s
# inward check is what holds that claim — none of the three reaches a
# renderer, a layout engine, a DOM, a chain concept or `std/osproc`.
#
# `visual_replay_client` is exported BESIDE the two ViewModels rather than
# left private, for `flow_layout`'s reason: without
# `VisualReplayPixelHistoryEntry` and `VisualReplayDrawCall` in scope, a
# consumer holding a `PixelHistoryVM` cannot read one entry out of it, and a
# ViewModel whose value type is private is not a usable export.
import viewmodels/visual_replay_client
export visual_replay_client

import viewmodels/frame_viewer_vm
export frame_viewer_vm

import viewmodels/pixel_history_vm
export pixel_history_vm

# PLAT-59: the Visual Replay panes as one model — the transport and its two
# scrubbers (`video_player_vm`), the shader debugger, and the four joined over
# one player (`visual_replay_panes_vm`) — which the terminal's and GPUI's
# Video Player, Pixel History and Shader Debug panes draw. Like the three
# above, they import only `std/*`, `isonim/*` and `store/replay_data_store`.
import viewmodels/video_player_vm
export video_player_vm

import viewmodels/shader_debug_vm
export shader_debug_vm

import viewmodels/visual_replay_panes_vm
export visual_replay_panes_vm

# ---------------------------------------------------------------------------
# Source access (CTUI-4)
#
# `SourceVM` is a windowed, revision-identified view of the active file, and
# `SourceProvider` is the seam that fills it — the CTFS-materialized payload and
# the DAP `source` request behind one interface, selected by what the open trace
# supports.
#
# THEY ARE EXPORTED TOGETHER AND NEITHER IS USEFUL ALONE, which is why this is
# one row of §3.1's table rather than two. `SourceVM` deliberately performs no
# I/O: it computes which lines of which revision it needs and refuses to invent
# text for the rest. A consumer given only `SourceVM` would have to write the
# acquisition itself, which for a local trace means opening files — and a
# consumer that opens files is outside the facade, which is the boundary
# `ci/test/sdk-facade-boundary.sh` exists to hold.
#
# The import graph grows by two modules of this package plus
# `src/ct/trace/{ctfs_sources,source_paths}`, and that last edge is deliberate:
# the CTFS payload layout has a WRITER in this repository, and the read side
# calls `safePayloadPath` rather than mirroring it. A second spelling of that
# mapping would drift silently, and its symptom would be "this trace has no
# sources" for every path. Neither module reaches a renderer, a DOM, a layout
# engine or `std/osproc`; the filesystem half is behind `when not defined(js)`
# so this facade still compiles on the JS backend.
import viewmodels/source_vm
export source_vm

import sdk/source_provider
export source_provider

# PLAT-16. WHICH SOURCE A PRODUCT MODE SHOWS — Debug the recording's, Edit the
# working tree — plus the stale-trace verdict and the sentence a user is told
# when a recording has been outrun by their own edits.
#
# It is in this facade because CodeTracer-TUI-Edit-Mode.md §2 says the question
# is the CORE's and not a terminal's: "the answer belongs in the core and
# applies to every front-end equally". A consumer that had to reimplement it
# would be a front-end with its own opinion about provenance, which is the one
# thing CTUI-4's whole provenance contract exists to prevent.
import viewmodels/product_mode
export product_mode

# PLAT-16. `BuildVM`'s four verdict states — `bsIdle`, `bsRunning`,
# `bsSucceeded`, `bsFailed` — which are Edit-Mode-Toolbar §9.2's states as the
# core already spells them.
#
# Exported so the terminal front-end's `:build` / `:run` pane reaches the SAME
# enum the Electron Build panel is driven by rather than declaring a second
# one. CodeTracer-TUI-Edit-Mode.md §5 is explicit that the verdict states "are
# not repeated here", and a front-end that repeated them in its own enum would
# be repeating them.
import viewmodels/build_vm
export build_vm

# The build tasks, the task picker and the `:build` grammar; when a build
# reveals and dismisses its pane; a build's diagnostics in the editor
# (Build-Output-Pane.md §3.6, §3.8, §3.9, §3.11, §3.12). Pure Nim over `std/*`
# and the ViewModels above: one decision every front-end applies.
import viewmodels/[build_tasks, build_auto_reveal, editor_diagnostics]
export build_tasks, build_auto_reveal, editor_diagnostics

# ---------------------------------------------------------------------------
# Session lifecycle (§3.1, row 4; §6)
# ---------------------------------------------------------------------------
import session_vm
export session_vm

import app/app_vm
export app_vm

import sdk/debugger_session
export debugger_session

# ---------------------------------------------------------------------------
# TraceSource (§3.1, row 5)
# ---------------------------------------------------------------------------
import sdk/trace_source
export trace_source

# The scrubber's seek coalescer (Shared-DOM-Front-Ends D8): at most one seek
# outstanding, a newer target superseding the waiting one. Pure data, so a host
# drives it from its own pointer events and transport.
import sdk/scrub_queue
export scrub_queue

# ---------------------------------------------------------------------------
# The plugin surface (PLAT-7, Extensibility-Model.md §2.1, §4.2, §5)
#
# §2.1: "`codetracer_embed.nim` is the sanctioned surface ... **Extensions are
# declared consumers.**" A plugin therefore reaches the ViewModels and their
# action procs through this module, exactly as the terminal front-end does —
# and it needs one thing more that no other consumer needs: the activation
# scope its subscriptions are owned by, and the budget its synchronous effects
# are measured against.
#
# THIS IS THE DELIBERATE WIDENING §2.1 ASKS FOR, and it is the narrow one.
# `plugin_host/plugin_api` grants access to NO CodeTracer state: it is the
# `PluginContext`, `pluginEffect`, `pluginMemo`, `observe`, `checkBudget` and
# the manifest types, over `isonim/core` and `common/plugin_model`. Every
# datum a plugin can read still arrives through a ViewModel above.
#
# `plugin_host/host` — the registry, the resolver and `activate`/`deactivate`
# — is deliberately NOT here. A plugin does not load plugins; the application
# does, and giving a plugin the host would hand it every other plugin's
# activation scope.
import plugin_host/plugin_api
export plugin_api

# ---------------------------------------------------------------------------
# THE EDITING CORE (PLAT-34)
#
# `editing_core` is the pairing of PLAT-30's operation vocabulary, PLAT-31's
# keymap layer and PLAT-32's history into the ONE mutable text buffer the
# product has. It is here for the same reason `source_vm` is, one milestone
# on: a front-end that cannot see it reimplements it.
#
# Before PLAT-34 the terminal held an `isonim-tui` `TextAreaWidget` and drove
# it from a private `case` over `EditBehaviour`; the GPUI front-end held a
# string it had read off the disk. Those were two buffers, neither of them the
# model, and PLAT-22's deliverable — *"the two existing editors are not wired
# to the same ViewModels as each other"* — could not be satisfied while they
# existed. Exporting the core is what makes "the same editing core" a thing a
# consumer CAN reach rather than a thing a milestone claims.
#
# WHAT IT COSTS THIS FACADE'S GRAPH: nothing `ci/test/sdk-facade-boundary.sh`
# forbids. `viewmodel/editor/` is `ci/test/editor-import-closure.sh`'s own
# subject — no async, no I/O, no process, no socket, no clock, asserted over
# the transitive closure by the shared extractor — and `viewmodel/keymap/`
# adds three tables and a trie over it. There is no renderer, no DOM, no
# Monaco and no `osproc` anywhere in either.
import editing_core
export editing_core

# THE KEYMAP ROUTER (PLAT-68): the base keymaps, the user's
# `keybindings.json`, the layer stack and the one resolver every front-end
# routes keys through (Base-Keymaps-And-Layer-Stack.md §6). Here for the
# reason the editing core is: a front-end that cannot see it would
# reimplement it. Pure — the file's text arrives from the host.
import keymap/keymap_router
import keymap/keymap_importers
import keymap/client_actions
import keymap/navigation_keymap
import input/operation_table
export keymap_router, keymap_importers, client_actions, navigation_keymap,
  operation_table

# PLAT-8's I/O primitives are DELIBERATELY NOT HERE, and the reason is the
# whole of §8's argument.
#
# `plugin_host/plugin_io.nim` spawns processes and opens sockets. This facade
# may not reach either: `ci/test/sdk-facade-boundary.sh` forbids `std/osproc`
# in the facade's graph, because CodeTracer-Embed-SDK.md §8 has an EMBEDDER
# create a worker rather than a child process, and an embeddable library that
# can `execve` is a different product. Putting the plugin SDK here was tried
# and that check reddened immediately, which is the check working.
#
# The two audiences are already separated (see above), and this is the same
# split one step further: an SDK consumer gets this facade and cannot spawn
# anything; a PLUGIN gets `codetracer_plugin.nim`, which is this facade minus
# the ten reactive primitives PLUS the capability-gated I/O. §8.1.2's grants
# are what stand between a plugin and a process, and an embedder has no
# manifest and therefore no grants at all.

# PLAT-48: THE TOP BAR'S LOGICAL STATE, for every front-end. The Menu
# ViewModel (its tree is `product_menu`'s, the desktop's menu), the Omnibar
# ViewModel and the index it searches (`omnibar_sources`, over the session's
# own `FilesystemVM` and store), and the debugger controls' renderings
# (`transport_icons`). The terminal and the GPUI window are SDK consumers and
# reach them here; the desktop's renderer imports them directly. All five are
# plain Nim over `std/*` and the ViewModels this facade already exports —
# `filesystem_vm` is `session_vm`'s own import, exported so its type is
# nameable — so the facade's graph gains no renderer, no I/O and no process.
#
# M76 (codetracer#843): `point_menu_ops` too — the Debug menu's Stop and its
# breakpoint / tracepoint items as one action table, which both native menus
# read to enable an item and to run it. Pure Nim over `std/*`.
import viewmodels/[menu_vm, product_menu, omnibar_vm, omnibar_sources,
                   transport_icons, filesystem_vm, point_menu_ops]
export menu_vm, product_menu, omnibar_vm, omnibar_sources, transport_icons,
       filesystem_vm, point_menu_ops

# PLAT-51 part B: the native front-ends' Welcome Screen of a new tab
# (`native_welcome`, over the desktop's `WelcomeScreenVM` and a store that
# answers nothing) and the layout settings both native products read from
# their command lines and the omnibox (`layout_settings`, also re-exported by
# `omnibar_sources`). Plain Nim over the ViewModels above: no renderer, no I/O.
import viewmodels/[native_welcome, layout_settings, editor_settings]
export native_welcome, layout_settings, editor_settings

# PLAT-54: the Agent Activity pane's words and rows (`agent_activity_feed`,
# re-exporting `agent_activity_text`) — the one projection of the desktop's
# `AgentActivityVM` both native panes draw, so a view under
# `src/frontend/tui/app/` paints the same rows through this door. The
# ViewModel itself stays withheld: the feed exports its own row and action
# types only. Plain Nim over `std/*`, `isonim/core/*` and `store/*` (the
# ViewModel and the evidence / test-run projections it reads): no renderer,
# no I/O, no process — the agent connection is the native host's.
import viewmodels/agent_activity_feed
export agent_activity_feed

# Nim's compile-time tracing from the editor: the offer at the caret, the
# request each route sends, its progress and failure, and where the
# recording opens — the shared half of every front-end's four
# `editor.trace-*` operations (the native process half is
# `host/native_nim_tracer`, outside the facade with the other hosts).
import viewmodels/nim_tracing_vm
export nim_tracing_vm

# Soft word wrap (codetracer-pm GUI/Editor-Word-Wrap.md): the configuration's
# `editor:` block, the per-file toggle, the remembered document's text and the
# rows a wrapped line is drawn on — one value every front end reads (the
# native file is `host/word_wrap_preference`, outside the facade with the
# other hosts).
import viewmodels/word_wrap_setting
export word_wrap_setting

# The About CodeTracer dialog (About-Dialog.md): the version, the build and the
# license notices, which every front end draws from this one model.
import viewmodels/about_vm
export about_vm

# Unified Syntax Highlighting Core (Architecture/Unified-Syntax-Highlighting.md):
# the single headless-exercisable syntax highlighting ViewModel, 4-layer
# precedence model (`hlLexical < hlTreeSitter < hlInjection < hlSemantic`),
# LSP semantic token decoder/cache (`pkSemanticTokens`), nested injection
# scanner, and TUI / GPUI / ZGUI / WebUI projections. Pure Nim (zero C FFI,
# zero I/O, compiles under C, JS, and WASM); native targets attach the
# incremental Tree-sitter engine (`syntax/ts_incremental.newTreeSitterBackend`).
import syntax/syntax_highlight_vm
export syntax_highlight_vm except normalizeLanguageId

# CodeTracer CI panel and read-only virtual-file log tabs (CTFEAT-M4, CIP-AREQ2..4):
# front-end-agnostic headless ViewModels over `std/*` and `isonim/core/*`,
# re-exported through the SDK facade so GPUI, TUI, and embedders consume one model.
import viewmodels/[virtual_file_model, ci_panel_vm]
export virtual_file_model, ci_panel_vm
const
  CodeTracerEmbedFacadeModule* = "codetracer_embed"
    ## The one module name a consumer may import from this SDK. The import
    ## lint reads it from here rather than hardcoding a string, so renaming
    ## the facade cannot silently disarm the guard.
