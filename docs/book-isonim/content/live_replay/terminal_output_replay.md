---
title: Terminal Output Replay
description: Debug CLI and full-screen TUI applications using Line and Screen views, the 2-row 3-scrubber precision timeline, the Raw ANSI byte-event track, and Per-Cell Write History.
order: 3
kind: how-to
persona: P2
---
# Terminal Output Replay

Inspect recorded terminal output character by character, scrub full-screen TUI redraws with the 2-row 3-scrubber deck, examine raw ANSI escape sequences, and trace any cell on screen back to the source line that wrote it.

## Line view vs. Screen view

The **Terminal Output** pane offers two complementary views (remembered per recording):

- **Line view:** Windowed chronological view of `stdout` and `stderr` lines with decoded SGR colour attributes and past / active / future shading relative to the current tick. Clicking any line seeks the debugger to that write.
- **Screen view:** Full terminal-emulator frame buffer reconstructed from every PTY write in the recording, offered automatically whenever the output contains terminal screen-control sequences (cursor moves, alternate screen, clears, or TUI frameworks).

When attached to a live recorded process, the scrubber snaps cleanly between **LIVE** follow mode and **Replay** history mode as soon as you drag backward, and snaps back to live when scrubbed to the right edge.

## The 2-row 3-scrubber precision timeline

Full-screen terminal applications often emit thousands of writes in a few seconds. To navigate both macro sessions and single escape-sequence writes without fighting thumb precision, the Terminal Output pane provides a unified **2-row 3-scrubber deck**:

1. **Row 1 — Coarse scrubber:** Spans the entire recording from write `0` to the final write (plus any live [HCR reload markers](/live_replay/hot_code_reloading)). Dragging across it updates the screen in real time while coalescing in-flight seeks so fast drags stay responsive.
2. **Row 2 (left) — Fine scrubber:** Zooms into a bounded window anchored around your current Coarse position so you can step through individual frame redraws or keystrokes smoothly.
3. **Row 2 (right) — Precision slider:** Tightens or widens the Fine scrubber's span, down to individual consecutive PTY writes.

![Terminal Output Replay showing the 2-row 3-scrubber deck with Coarse, Fine, and Precision controls](/assets/img/terminal_replay/terminal-scrubber-overview.png)

## Raw ANSI byte-event track

Toggle **Raw** mode in the Terminal Output toolbar to inspect the underlying byte stream beneath the rendered screen:

- Control characters and ANSI/CSI/OSC escape sequences render as readable **escape-sequence pills** alongside printable text rather than disappearing silently into the emulator.
- Scrubbing the Fine or Precision slider highlights the exact write chunk responsible for a broken cursor move, leaked SGR colour state, or missing alternate-screen reset.

![Terminal Output Raw ANSI byte-event track showing escape-sequence pills alongside rendered output](/assets/img/terminal_replay/terminal-raw-ansi-track.png)

## Cell Picker and Per-Cell Write History

When a single character, border, or colour attribute is wrong in a TUI layout:

1. Enable **Cell Picker** in the Terminal Output pane and click the misrendered cell `(row, col)` on the emulated screen.
2. Open the **Cell History** pane to view every write that modified that cell over the recording's lifetime, showing the character, foreground/background attributes, and write index.
3. Select any Cell History entry to jump the Source Editor directly to the line of code and tick that emitted that write — even when output was buffered before flushing.

![Terminal Cell Picker and Cell History pane tracing a rendered cell back to its source write](/assets/img/terminal_replay/terminal-cell-history.png)

## Dynamic PTY resize replay

Terminal Output Replay records terminal dimension changes (`SIGWINCH` / PTY geometry updates) alongside byte writes, so scrubbing across a window resize reproduces the exact column wrapping and layout reflow your application saw at that moment.

## Replaying terminal apps inside `codetracer-tui`

The same Terminal Output scrubber and Cell History workflow also runs inside the Terminal UI (`ct replay --ui=tui`). See [Setting up your terminal](/core_debugging/terminal_setup) to enable Kitty/Sixel graphics and mouse reporting over SSH or `tmux`.
