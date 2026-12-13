# The UI design-decisions guard is red on `agents`: nine component stylesheets exceed their raw-colour baseline

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | DEFECT, Medium. AGENTS.md says to run the guard after every frontend change or merge. It now fails for every change, so it cannot tell a change that adds a raw colour from one that does not. |
| Observed in | codetracer `agents` @ `5d83489f2`: `python3 ci/test/ui-design-decisions.py` exits 1. The output is identical at `2a98a3580`, a branch that touches no stylesheet. |
| Area        | `src/frontend/styles/components/*.styl`, against `ci/test/raw-colour-baseline.json` (last recorded in `ea3babade`, 2026-12-04) |

## Expected

AGENTS.md, "Styling with the design system": never write a hex, `rgb()` or px
value in a component stylesheet. Colours come from the design-system tokens
(`colors-ui-*`, `colors-editor-*`, chosen with
`libs/codetracer-design-system/docs/foundations/color.md`).

The guard's raw-colour check holds each component stylesheet at or below its
count in `ci/test/raw-colour-baseline.json`. Its failure says: "Don't raise
the count".

## Observed

The guard's earlier checks pass: every decision present, no px, and every
theme icon defined. `main()` stops at its first failure, and the raw-colour
check is its last. That check fails:

`FAILED: a component stylesheet gained a raw colour value.`

The last column comes from `git blame` at `5d83489f2` of the lines the guard
prints. It lists the commits that wrote raw-colour lines and that
`ea3babade`, the baseline's last change, does not contain.

| stylesheet | raw colours | allowed | written after the baseline (blame) |
| ---------- | ----------- | ------- | ---------------------------------- |
| `agent_activity.styl` | 15 | 11 | `c56804465` ×4 |
| `agent_harbor.styl` | 11 | 10 | none |
| `flow.styl` | 14 | 10 | `fe6b3048e` ×4 |
| `low_level_editor.styl` | 12 | 1 | `b5e1b0f8d` ×11 |
| `omniscience.styl` | 4 | 0 | `fe6b3048e` ×4 |
| `session_tabs.styl` | 20 | 14 | `dfe4e69de` ×1 |
| `shared_widgets.styl` | 7 | 4 | `df1877515` ×3 |
| `status_bar.styl` | 11 | 8 | none |
| `tracepoint.styl` | 15 | 10 | `df1877515` ×2 |

Where blame finds fewer lines than the excess (`agent_harbor`, `session_tabs`,
`status_bar`, `tracepoint`), the rest predate the baseline's last change. At
`ea3babade` itself, counting with the guard's own `raw_colours()`, five of
these files already exceeded the counts it records: `agent_harbor` 11,
`flow` 16, `session_tabs` 19, `status_bar` 11, `tracepoint` 15. So the
baseline was below the tree when it was last recorded. When the guard first
went red on `agents` was not bisected.

The commits named:
- `c56804465` (2026-12-03) feat(frontend): ACP env launch overrides, live
  agent-to-debugger trace sync, …
- `fe6b3048e` (2026-12-12) Polish Flow condition highlights, value-change
  flash, …
- `b5e1b0f8d` (2026-12-03) fix(frontend): adaptive workspace test sub-tabs, …
- `dfe4e69de` (2026-11-28) feat(desktop): the inbox group and its popover in
  the caption bar
- `df1877515` (2026-12-03) fix(frontend): polish loop slider, event log,
  tracepoint gutter, …

## Not done here

This was found while checking the five TUI module suites updated for
`b95bb1e33`, `310a88492` and `db9296dc6`. That work changed no stylesheet.

The fix follows AGENTS.md:
- replace each raw value with the token for its role;
- where no token fits, use the nearest role and ask the design-system owner
  named there;
- lower `ci/test/raw-colour-baseline.json` only where the count went down.

Raising the baseline to turn the guard green is what the guard forbids.
