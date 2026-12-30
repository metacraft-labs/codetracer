#!/usr/bin/env bash
# THE `-d:ctWeb` PARTITION IS AN INVENTORY, AND IT MUST NOT GROW — WD1c §7.5.
#
# ## Why this gate exists
#
# `UI-Bundle-And-Endpoints.md` §7.5 wants one bundle across all three
# deployments, which means `-d:ctWeb` stops being a compile-time partition. It
# also says that item is "most likely to be deferred, because the two arms
# currently compile against different modules rather than merely behaving
# differently", and on 2026-10-01 the owner decided to defer it with the
# measurement attached rather than reverse three `{.error.}` refusals and the
# web bundle gate.
#
# A deferral with no gate is how an inventory becomes a habit. The thing that
# must not happen is a FOURTEENTH-plus branch appearing because `when
# defined(ctWeb)` was the quickest way past a problem — each one makes the
# convergence larger, and nothing would report it.
#
# So this is not a style check. It is the deferral's own boundary: the set is
# allowed to shrink freely and may only grow by editing this file, which puts
# the decision in a diff somebody reads.
#
# ## Why it counts BRANCHES and not mentions
#
# Three places in `ui_js.nim` name `defined(ctWeb)` inside a comment, explaining
# the partition. A grep for the string alone would count those, so the count
# would move whenever somebody reworded a comment — a gate that fires on prose
# teaches people to stop reading it. Only `when` and `elif` lines count.
#
# ## What the per-file expectation buys over a total
#
# A total alone passes when one site is removed from `platform_host.nim` and
# another is added to `ui/`. The direction matters: a new branch under `ui/`
# means a PANEL can tell which deployment it is in, which is the property
# `test_the_panels_cannot_tell_which_deployment_they_are_in` is about and the one
# this campaign is least willing to lose.
set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# The inventory as measured at codetracer 29b37c032, less the one site
# converted on 2026-10-01. Shrinking is free; growing
# means editing this table, deliberately.
#
#   frontend/ui_js.nim                        8  the renderer entry: the
#                                                socket.io arm (§7.5's own
#                                                example) and four siblings;
#                                                +2 RECORDED 2026-10-30 (landed
#                                                2026-10-22, `055662a6458`
#                                                "edit-mode topbar", unrecorded
#                                                until this sweep found the gate
#                                                red): the import of
#                                                `ui/desktop_edit_toolbar` and
#                                                its one installation, the
#                                                shape of `layout.nim`'s pair.
#                                                The web studio composes its own
#                                                toolbar in `ui/web_noir_build`;
#                                                converting these two is the
#                                                same §7.5 trade as the rest.
#                                                8: +1 RECORDED 2026-10-31
#                                                (landed `15f72e9ec36`, "a build
#                                                runner, build tasks…"): Run's
#                                                runner — the desktop's
#                                                `index/build_runner` over IPC,
#                                                the web's `data.update(build)`.
#                                                9: +1 RECORDED 2026-12-01
#                                                (landed `f1788c93b`, "a second
#                                                window shows its session…"):
#                                                registering `panel_transfer`'s
#                                                init-session and window-list
#                                                handlers, which only a second
#                                                window can send.
#   frontend/platform_host.nim                2  the host-module switch and the
#                                                bootstrap that matches it
#   frontend/ui/layout.nim                    6  the `panel_transfer` import and
#                                                its call sites: the panel
#                                                attach handler, and +1 RECORDED
#                                                2026-12-01 (landed `b36dc812f`,
#                                                "reach a second window again…"):
#                                                a pane tab's Send to Window
#                                                menu entries. Both call into
#                                                `panel_transfer`, whose
#                                                {.error.} is §7.5's trade.
#                                                6: +3 RECORDED 2026-12-29
#                                                (landed `c71b86614` and
#                                                `1690d9ae2`): the same menu
#                                                entries and attach handler on
#                                                the native layout renderer, and
#                                                `windowHasTab`, which both
#                                                renderers' handlers ask. The
#                                                same trade: all three exist for
#                                                `panel_transfer`.
#   frontend/ui/session_tabs.nim              0  NOT RECORDED: `b36dc812f` and
#                                                `234a6bcc6` added three branches
#                                                for a session tab's Open in New
#                                                Window; converted 2026-12-01 to
#                                                `can(capMultiWindow)`, since
#                                                that menu only sends an IPC and
#                                                needs no web-excluded module.
#   frontend/ui/shortcuts.nim                 0  CONVERTED 2026-10-01: the ctrl+b
#                                                re-record binding asks
#                                                `can(capProcessArbitraryPrograms)`
#                                                instead. The only one of the
#                                                four under `ui/` that converts
#                                                for free; the other three need
#                                                `panel_transfer`'s {.error.}
#                                                lifted, which is the trade
#                                                §7.5's deferral is about.
#   frontend/ui/panel_transfer.nim            1  {.error.}: capMultiWindow is
#                                                absent on the web, so a facade
#                                                arm could only ever refuse
#   frontend/ui/agentic_worktree_test_hooks.nim 1 {.error.}: a desktop TEST
#                                                bridge, not product surface
#   frontend/subwindow.nim                    1  {.error.}: a second window
#   frontend/lib/electron_lib.nim             1  {.error.}: Electron itself
#   frontend/viewmodel/plugin_host/process_link.nim
#                                             1  {.error.}: starting a process.
#                                                RECORDED 2026-12-01: the module
#                                                never was in a web build (the
#                                                renderer imports only the
#                                                plugin protocol; this arm runs
#                                                in the Electron main process),
#                                                and the refusal is what lets
#                                                renderer-host-reach-budget.sh
#                                                count its three Node requires
#                                                as `webexcluded`. A refusal,
#                                                not a fork: nothing compiles
#                                                differently on either side.
#   frontend/vscode.nim                       1  {.error.}: the VS Code
#   frontend/entries/vscode_host.nim          1  extension's Node side, and the
#   frontend/headless_app/generate_default_layout.nim
#                                             1  build step that writes the
#                                                default layouts. RECORDED
#                                                2026-12-01, the same kind as
#                                                process_link: refusals that let
#                                                renderer-host-reach-budget.sh
#                                                count their Node requires as
#                                                `webexcluded`; none of them was
#                                                ever in a web build.
#   frontend/ui/git_cli.nim                   1  RECORDED 2026-12-30: the import
#                                                of `common/git_own_directory_node`
#                                                (landed `857b0c8e3`, "git: compare
#                                                the files of a folder with
#                                                settings of CodeTracer's own")
#                                                and its web arm, which makes no
#                                                directory. Its 14 node
#                                                `require(`s were in the web
#                                                bundle (renderer-browser-build.sh's
#                                                budget). A capability query would
#                                                not take them out of the bundle,
#                                                and `capProcessArbitraryPrograms`
#                                                already stops every git on the
#                                                web, so nothing reads the folder.
#   common/git_own_directory_node.nim         1  {.error.}: the same module,
#                                                refusing a web build by name.
#   frontend/viewmodel/benchmarks/editor_core_bench.nim
#                                             1  {.error.}: the editing core's
#                                                benchmark, a native and node
#                                                program. RECORDED 2026-12-30, the
#                                                same kind as process_link: the
#                                                refusal lets
#                                                renderer-host-reach-budget.sh
#                                                count its `fs` report write
#                                                (caf31720e) and its --isolate
#                                                `child_process` run (1ef0c3bfc)
#                                                as `webexcluded`. It never was in
#                                                a web build.
expected="frontend/lib/electron_lib.nim 1
common/git_own_directory_node.nim 1
frontend/ui/git_cli.nim 1
frontend/platform_host.nim 2
frontend/subwindow.nim 1
frontend/ui/agentic_worktree_test_hooks.nim 1
frontend/entries/vscode_host.nim 1
frontend/headless_app/generate_default_layout.nim 1
frontend/ui/layout.nim 6
frontend/ui/panel_transfer.nim 1
frontend/ui_js.nim 9
frontend/viewmodel/plugin_host/process_link.nim 1
frontend/viewmodel/benchmarks/editor_core_bench.nim 1
frontend/vscode.nim 1"

actual="$(
	grep -rn 'defined(ctWeb)' src/ |
		grep -v '/tests/' |
		grep -E ':[[:space:]]*(when|elif)' |
		sed 's|^src/||' |
		awk -F: '{print $1}' |
		sort | uniq -c |
		awk '{print $2, $1}' |
		LC_ALL=C sort
)"
expected_sorted="$(printf '%s\n' "${expected}" | LC_ALL=C sort)"

if [ "${actual}" = "${expected_sorted}" ]; then
	total="$(printf '%s\n' "${actual}" | awk '{s += $2} END {print s}')"
	echo "ok: the ctWeb partition is ${total} branches across $(printf '%s\n' "${actual}" | wc -l) files, as recorded"
	exit 0
fi

echo "the -d:ctWeb partition has changed." >&2
echo >&2
diff <(printf '%s\n' "${expected_sorted}") <(printf '%s\n' "${actual}") >&2 || true
echo >&2
echo "If a branch was REMOVED, that is convergence: delete its row above and say so." >&2
echo "If one was ADDED, it is a new compile-time fork between the web deployment" >&2
echo "and the other two, and §7.5 wants fewer of those rather than more. A panel" >&2
echo "that can tell which deployment it is in is the property" >&2
echo "test_the_panels_cannot_tell_which_deployment_they_are_in exists for; prefer" >&2
echo "a capability query (ctPlatform().can(...)) over a define." >&2
exit 1
