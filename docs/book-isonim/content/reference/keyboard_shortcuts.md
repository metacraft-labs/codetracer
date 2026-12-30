---
title: Keyboard Shortcuts
description: Default CUA keyboard shortcuts for time-travel stepping, single-letter Debug mode navigation, Omniscience Flow, panes, Edit Mode builds, and Vim/Emacs/Kakoune keymaps.
order: 8
kind: reference
persona: P2
---
# Keyboard Shortcuts

CodeTracer ships with four selectable base keymaps — **CUA** (default, aligned with VS Code bindings plus debugger chords), **Vim**, **Emacs**, and **Kakoune** — selectable in Preferences (`Ctrl+,`) or via `Ctrl+K Ctrl+S` (**Keyboard Shortcuts**).

The tables below list the default **CUA** bindings. On macOS, standard editor `Ctrl+` bindings map to `Cmd+` where applicable.

## Time-travel debugging

| Action | Function / Chord (Debug Mode) | Single-letter (Debug read-only) |
| --- | --- | --- |
| **Continue / Run** | `F5` or `F8` or `F2` | `c` |
| **Reverse continue** | `Shift+F8` | `r c` |
| **Step over** | `F10` | `n` |
| **Reverse step over** | `Shift+F10` | `p` |
| **Step over statement** | `Alt+F10` | — |
| **Reverse step over statement** | `Alt+Shift+F10` | — |
| **Step into** | `F11` | `s` |
| **Reverse step into** | `Shift+F11` | `b` |
| **Step out** | `F12` | `f` |
| **Reverse step out** | `Shift+F12` | `r f` |
| **Stop / Restart replay** | `Shift+F5` / `Ctrl+Shift+F5` | — |
| **Run to entry** | `Ctrl+Alt+E` | `g g` (start) / `Shift+G` (end) |
| **Seek to tick** | — | `t` |
| **Previous / Next call** | — | `[` / `]` |
| **Previous / Next mutation** | — | `{` / `}` |
| **Navigation history back / forward** | `Ctrl+Alt+B` / `Ctrl+Alt+F` | — |

## Breakpoints, Tracepoints, Origin & Flow

| Action | Shortcut |
| --- | --- |
| **Toggle breakpoint / inline breakpoint** | `F9` / `Shift+F9` |
| **Toggle tracepoint (Debug read-only)** | `Enter`, `Ctrl+Enter`, or `Alt+T` |
| **Jump to Value Origin (editor or Variables pane)** | `Ctrl+Shift+O` (or `o` in read-only Debug mode; `Shift+O` reverse origin) |
| **Smart jump / Run to cursor / Source call jump** | `Ctrl+F8` / `Ctrl+F10` / `Ctrl+F11` |
| **Flow mode: Inline / Multiline / Parallel** | `Alt+Shift+I` / `Alt+Shift+M` / `Alt+Shift+P` |
| **Loop level up / down** | `Ctrl+Shift+Q` / `Ctrl+Shift+A` |
| **Toggle hex / decimal (Variables pane)** | `x` |
| **Open memory dump (Variables pane)** | `m` |

## Mode switching, builds & views

| Action | Shortcut |
| --- | --- |
| **Toggle Edit Mode ↔ Debug Mode** | `Ctrl+F5` |
| **Re-record session** | `Ctrl+R` |
| **Open Build Task Picker (`:build:`)** | `Ctrl+Shift+B` |
| **Run tests** | `Alt+L` |
| **Next / Previous problem diagnostic** | `Ctrl+Alt+N` / `Ctrl+Alt+P` (or `F8` / `Shift+F8` in Edit Mode) |
| **Low-level code view** | `Alt+1` |
| **Generated C source / Disassembly** | `Ctrl+K G C` / `Ctrl+K G D` |
| **Nim compile-time trace (macro / static / const / eval)** | `Ctrl+K T M` / `Ctrl+K T S` / `Ctrl+K T C` / `Ctrl+K T E` |

## Panes, layout & search

| Action | Shortcut |
| --- | --- |
| **Focus pane by index (1–8)** | `Ctrl+1` … `Ctrl+8` |
| **Focus Editor / Call Trace / Event Log** | `Alt+V` / `Alt+C` / `Alt+E` |
| **Focus Problems / Build Output / File Tree (Edit)** | `Ctrl+Shift+M` / `Ctrl+K Ctrl+H` (Linux) or `Ctrl+Shift+U` (macOS/Windows) / `Ctrl+Shift+E` |
| **Toggle side panels / bottom panel / Shell pane** | `Ctrl+B` / `Ctrl+J` / `Ctrl+` + backtick |
| **Split right / Split down / Zoom pane / Equalise** | `Ctrl+\` / `Ctrl+K Ctrl+\` / `Ctrl+K Ctrl+M` / `Ctrl+K =` |
| **Command Palette / Find forward / Find backward (Debug read-only)** | `:` / `/` / `?` |
| **Preferences / Keyboard Shortcuts** | `Ctrl+,` / `Ctrl+K Ctrl+S` |
