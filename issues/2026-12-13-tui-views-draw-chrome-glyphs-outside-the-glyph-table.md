# Three TUI views draw chrome glyphs outside the glyph table (PLAT-71 TA-6 is red on `agents`)

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | DEFECT, Medium. These glyphs bypass the table's profile tiers: `basic`'s WGL4 set and the ambiguous-wide rule, and the ASCII tier wherever a view adds no fallback of its own. Also, while TA-6 is red, the suite cannot show a new chrome glyph slipping in. |
| Observed in | codetracer `agents` @ `5d83489f2`, and identical at `8f57c6260` (a branch that touches no view). Run with `bash ci/lib/run-nim-test-lane.sh tui --file src/frontend/tui/tests/test_plat71_glyph_table.nim`. All 16 lines were written by `5df3aabaf` (2026-12-12, according to `git blame` at `5d83489f2`). `063857c` does not contain that commit. |
| Area        | `src/frontend/tui/app/views/frame_viewer.nim`, `src/frontend/tui/app/views/top_bar.nim`, `src/frontend/tui/app/views/visual_replay_panes.nim`, against `src/frontend/tui/app/views/glyph_table.nim` |

## Expected

CodeTracer-TUI-Terminal-Adaptation §6 says one table owns the chrome glyphs:
`glyph_table.nim` (with `scrollbar_styles.nim` and `borders.nim`). Every
view paints chrome through a role, so each profile tier can map it.

`test_plat71_glyph_table.nim`'s TA-6 enforces this rule at the source. It
scans every module under `tui/app/views/` outside the table for the table's
chrome code points, and a planted `"▏"` proves the scan finds one.

## Observed

TA-6 fails with `found.len was 16`. The case's checkpoint reports 73 chrome
code points owned by the table and 52 view modules scanned. The 16
violations:

| module | lines | glyphs |
| ------ | ----- | ------ |
| `frame_viewer.nim` | 819, 825 | `▶`, `×` (`transportUnicodeGlyph`: the play and cancel-picker faces) |
| `frame_viewer.nim` | 926, 927, 933 | `━`, `─`, `┃` (the precision track) |
| `frame_viewer.nim` | 958, 990, 1013, 1061 | `◆`, `◆`, `●`, `●` (the marks `paintRefinedTrack` draws) |
| `frame_viewer.nim` | 984, 992 | `‹`, `›` (the precision step cells) |
| `top_bar.nim` | 405, 409, 413 | `‹`, `›`, `↺` (the `unicode:` faces of the Back, Fwd and Reset buttons) |
| `visual_replay_panes.nim` | 279, 581 | `─` (a rule), `▶` (the current row's mark) |

Several of these keep a mapping of their own beside the table:
- an inline `if ascii:` fallback;
- `top_bar.nim`'s `nerd:` / `unicode:` / `text:` faces;
- `frame_viewer.nim`'s Unicode transport faces.

The table's tiers (`basic`'s WGL4 set, the ambiguous-wide rule) never see
these glyphs.

The same suite has two more failures here, plus its assertion count. They
come from cases that need a recorded trace (the `calc` fixture), which this
container cannot make because `ct` is not built. They fail identically at
`5d83489f2`, and they are not part of this issue.

## Not done here

This was found while checking the five TUI module suites updated for
`b95bb1e33`, `310a88492` and `db9296dc6`. That work changed no view.

The fix belongs to the owner of `5df3aabaf`'s views. The likely shape: give
each glyph a role in `glyph_table.nim` with its tier faces, and paint
through it.
