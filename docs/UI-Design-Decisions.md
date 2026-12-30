# UI Design Decisions

The desktop interface's deliberate design decisions, owned by Nikolay Fenixov
(GitHub `fenix-ov`). A decision here wins over a default, a refactor's
convenience and, on matters of look and interaction, a planned-feature spec
written before it.

The team agreed this record after part 6's × on the strip tabs was removed by a
regression fix (`66bd1d60b`, PR #893). No test covered the ×, so every check that
could have noticed stayed silent. Nobody decided to remove it.

## Rules for people and agents

1. **Do not remove, undo or restyle a recorded decision as part of other work.**
   That includes refactors, regression fixes, test repairs and merges.
2. **If a decision blocks your task or looks like the cause of a bug, stop and
   ask Nikolay.** Say which decision and why, and leave it in place until they
   answer.
3. **Only Nikolay changes this file**, or someone acting on Nikolay's written
   approval linked in the PR.
4. **A failing guard means a decision went missing.** Restore the decision. Do
   not edit the guard to make the check pass.
5. **Keep the decision when you rebuild its code.** If a move or refactor changes
   the guarded text, the new code must do the same thing. Ask Nikolay to update
   the guard in the same PR.
6. **Merges can lose decisions without a conflict.** Git drops a block one side
   deleted and the other left unchanged. Run the check after every merge:
   `python3 ci/test/ui-design-decisions.py`.

Accessibility and contrast fixes are welcome. If one changes a recorded value,
keep the decision's intent and name the decision in the PR so Nikolay can update
this file.

## How the check works

Each `guard` block below lists `path :: text` pairs. The check fails if `text`
is missing from `path`. It proves the code is still there, not that it looks
right on screen, so review still matters.

Run it from the repository root. The workflow
`.github/workflows/ui-design-decisions.yml` runs it on every pull request, and
fails if someone other than Nikolay changes this file without the
`design-approved` label.

## Decisions

### D-01: Active strip tabs have a ×

The active tab on the sidebars and the status bar shows a ×. It hides the panel
and keeps the tab pinned. It looks and behaves like the × in the status bar's
tab-list menu. (2026-10-16, 2026-10-17)

```guard
src/frontend/styles/components/auto_hide.styl :: .auto-hide-strip-tab-hide
src/frontend/viewmodel/views/isonim_auto_hide_side_strip_view.nim :: if callbacks.showsHide(tab):
src/frontend/viewmodel/views/isonim_auto_hide_bottom_strip_view.nim :: if cb.showsHide(tab):
src/frontend/ui/auto_hide.nim :: onHide: proc(index: int) =
```

### D-02: The × only shows on panels opened by a click

A hover preview closes itself when the pointer leaves, so it gets no ×.
(2026-10-17)

```guard
src/frontend/viewmodel/views/isonim_auto_hide_side_strip_view.nim :: tab.active and tab.pinned
src/frontend/viewmodel/views/isonim_auto_hide_bottom_strip_view.nim :: tab.active and tab.pinned
src/frontend/ui/auto_hide.nim :: pinned: isPanelPinnedOpen(panel)
```

### D-03: The × sits 4px from the label

On a status-bar tab it also sits 4px from the tab's right end, not the usual 8px.
(2026-10-17)

```guard
src/frontend/styles/components/auto_hide.styl :: #auto-hide-bottom-strip .auto-hide-strip-tab:has(.auto-hide-strip-tab-hide)
src/frontend/styles/components/auto_hide.styl :: margin-left: 0.25rem
```

### D-04: A minimal sidebar uses the tab-list menu, not a row of icons

The menu already lists every pinned panel, so individual icons appear only when
the menu is not available. (2026-10-15, 2026-10-16)

```guard
src/frontend/viewmodel/views/isonim_auto_hide_collapsed_icons_view.nim :: if not callbacks.hasTabList:
```

### D-05: The location path is hidden from the status bar for now

A deliberate choice for the current iteration, made knowing that
`footer-visibility-css-guard.spec.ts` and `status-bar-footer-contract.spec.ts`
fail while the rule exists. Ask Nikolay before bringing it back. (2026-10-15)

```guard
src/frontend/styles/components/status_bar.styl :: #status #status-base .location-path
```

### D-06: Panel buttons share one look and a 100ms hover

Non-primary buttons in the panels of an open trace use the look and states of the
Requests panel's pickers. Hover is 100ms because the earlier timing read as lag.
(2026-10-20)

```guard
src/frontend/styles/components/button.styl :: control-button()
src/frontend/styles/components/button.styl :: control-button-active()
src/frontend/styles/components/button.styl :: BUTTON_TRANSITION_TIMING = 100ms ease
```

### D-07: Event Log columns are reordered by dragging

A drag handle on each row of the Columns menu replaced the move-left and
move-right arrows. Hidden columns can be placed too. The menu uses the shared
menu row, and the "Columns +" button uses the medium control size. From the
keyboard, the handle takes focus and Enter or Space moves its row one position
lower; a mouse click on it moves nothing. Inside the menu, Up and Down move
between rows and Left and Right between a row's check and handle. (2026-10-20,
2026-11-02)

```guard
src/frontend/viewmodel/views/isonim_event_log_view.nim :: EventLogColumnHandleClass
src/frontend/viewmodel/views/isonim_event_log_view.nim :: wireColumnDrag(vm, rowEl, item, dragged)
src/frontend/viewmodel/views/isonim_event_log_view.nim :: " ct-menu-item"
src/frontend/viewmodel/views/isonim_event_log_view.nim :: "ct-button-md-secondary "
src/frontend/viewmodel/viewmodels/event_log_vm.nim :: func placeColumn*
src/frontend/viewmodel/viewmodels/event_log_vm.nim :: func placeColumnLower*
src/frontend/viewmodel/views/isonim_event_log_view.nim :: `data-ct-operation` = EventLogColumnMoveDownOperation
src/frontend/ui/event_log.nim :: registerElementOperation(EventLogColumnMoveDownOperation
```

### D-08: Every checkbox is the design system's Checkbox

It is built once as `.ct-checkmark` and has no per-panel overrides or text
glyphs. Source: the design system's Checkbox page, Figma node 69:2282.
(2026-10-20)

```guard
src/frontend/styles/components/checkmark.styl :: .ct-checkmark
src/frontend/viewmodel/views/isonim_event_log_view.nim :: span(class = "ct-checkmark",
src/frontend/viewmodel/views/isonim_welcome_screen_view.nim :: span(class = "ct-checkmark", `aria-hidden` = "true")
```

### D-09: Strip tabs are matched to panels by key, not title

Two panels can share a title, such as two UNIFIED DIFFs, and the outline must
still reach the right tab. (2026-10-20)

```guard
src/frontend/viewmodel/views/isonim_auto_hide_side_strip_view.nim :: `data-ct-panel-key` = tab.key
src/frontend/viewmodel/views/isonim_auto_hide_bottom_strip_view.nim :: `data-ct-panel-key` = tab.key
src/frontend/ui/auto_hide.nim :: data-ct-docked-key
```

### D-10: Status-bar tabs are centred in the window

They sit in the middle of the bar, not after the left-hand readouts.
(2026-10-16)

```guard
src/frontend/styles/components/auto_hide.styl :: // CENTRED in the status bar
src/frontend/styles/components/auto_hide.styl :: position: absolute
```

### D-11: Panel content has an 8px inset

Toolbars, rows and values start on the same line as the tab title, in every
panel. (2026-09-14)

```guard
src/frontend/styles/components/button.styl :: PANEL_INSET = 0.5rem
```

### D-12: One 4px corner for the tab and its panel

Tabs, strip tabs, and docked and overlay panels share one corner size.
(2026-10-15; 6px → 4px on 2026-11-21, when every corner radius in the app
was made 2px smaller.)

```guard
src/frontend/styles/components/golden_layout.styl :: TAB_CORNER_RADIUS = 0.25rem
```

### D-13: The agent pills in the settings take the shared look

The Agents row in the Agent panel's settings: each agent is a pill like the
suggestion chips, 26px and fully round, with the shared button's border, fill and
subtle text, 12px, and a dot before the name. It is a label, so it has no hover.
"Add" is a real button, the shared md button with a plus. It was the grey Figma
`status-pill` (20px, 10px text), with "+ add" drawn as a second pill.
(2026-10-16, 2026-10-17; changed by Nikolay 2026-11-05)

```guard
src/frontend/styles/components/agent_activity.styl :: The Agents row in the shared look
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: button(class = "ct-button-md-secondary agent-settings-add-button",
```

### D-14: The welcome screens keep their own button look

The shared look in D-06 is for the panels of an open trace only. (2026-10-21)

```guard
src/frontend/styles/components/welcome_screen.styl :: // The welcome screens keep their own button look
```

### D-15: The selected panel outline is subtle and grey

It uses `colors-ui-border-primary`, `#565656` in the dark theme, and not the brand
colour. This is a deliberate exception to the 3:1 contrast floor: the outline
measures about 2:1 against the panel. Commit `4424bd111` had changed it to
`colors-ui-border-action` to meet that floor. Do not change it back to meet a
contrast target without asking Nikolay. (2026-08-21, reaffirmed 2026-11-02)

```guard
src/frontend/styles/components/golden_layout.styl :: SELECTED_PANEL_BORDER_COLOR = colors-ui-border-primary
```

### D-16: key-focus is the one keyboard selection style

A control selected from the keyboard shows `key-focus`: a 1.5px border inside its
edge, `#3B82F6` in the dark themes and `#2563EB` in the light ones, the same on
every control. It matches the main menu buttons. The width is deliberate: 2px is
only required at WCAG's AAA level, and an outer ring would crowd these dense panels. The current row of a menu shows it too,
in place of a filled row; the command palette follows D-28. Do not give a control its own focus ring, and do not
remove one. Text fields show it only when reached with Tab. (2026-11-02)

Buttons (`ct-button-*`) take a ring outside instead since 2026-12-21 (D-90).

```guard
src/frontend/styles/components/button.styl :: KEY_FOCUS_WIDTH = 0.09375rem
src/frontend/styles/components/button.styl :: by-mode(colors-blue-500, colors-blue-600)
src/frontend/styles/components/menu_item.styl :: &.ct-menu-item--active:not(.ct-menu-item--disabled)
src/frontend/styles/components/button.styl :: key-focus()
src/frontend/styles/components/shared_widgets.styl :: html:not([data-focus-mode="mouse"]) *:focus-visible:not(input)
```

### D-17: Enter and Space both press a focused button

A button or link selected from the keyboard answers both keys, in every panel. A
list's row, an open menu, the command palette and the editor keep their own Enter.
(2026-11-02)

```guard
src/frontend/ui/key_router.nim :: if name == "Enter" and not menuIsOpen() and not contextMenuIsOpen() and
```

### D-18: Dropdowns work from the keyboard, and one thing looks selected

A dropdown is one Tab stop. Opening moves to the chosen row, the arrow keys move
between rows, Enter or Space picks one, Escape closes and returns to the trigger,
and Tab or a click elsewhere closes it. At most one dropdown is open. The chosen option has a subtle grey fill, not `key-focus`,
because it marks a saved value rather than the keyboard's place. Only one element
shows `key-focus` at a time. (2026-11-02)

```guard
src/frontend/viewmodel/views/keyboard_focus.nim :: installKeyboardFocus(cstring DropdownListSelector
src/frontend/viewmodel/views/isonim_request_panel_view.nim :: "ct-menu-item ct-menu-item--chosen"
src/frontend/viewmodel/views/isonim_vcs_view.nim :: "ct-menu-item ct-menu-item--chosen"
src/frontend/styles/components/menu_item.styl :: &.ct-menu-item--chosen:not(.ct-menu-item--disabled)
src/frontend/ui/key_router.nim :: focusIsIn(cstring DropdownListSelector)
```

### D-19: The REQUESTS filter dropdowns have no "All" row

The Method and Status dropdowns list only real values. With no filter on, the
trigger still reads "Method: All" or "Status: All". Picking the chosen row again
turns its filter off, so a filter can always be cleared, even when it leaves no
rows to right-click for Clear Filters. The Status dropdown is as wide as its
longest row. It sits at the panel's right edge, so it grows left. (2026-11-02)

```guard
src/frontend/viewmodel/views/isonim_request_panel_view.nim :: if v.len == 0:
src/frontend/viewmodel/views/isonim_request_panel_view.nim :: pickerSelectHandler(onSelect, if isChosen: "" else: v)
src/frontend/styles/components/request_panel.styl :: .request-panel-filters > :last-child .ct-picker-dropdown
```

### D-20: A disabled button keeps its fill

Disabled changes only the text, the icon or the border, depending on the kind of
button. The fill stays as it is on an enabled button, at rest and on hover, and the
whole button is never faded with `opacity`. Applies to every kind of button,
including primary ones and the welcome screens' own look (D-14). (2026-11-02)

Primary buttons turn grey when disabled since 2026-12-21 (D-90).

```guard
src/frontend/styles/components/button.styl :: Disabled changes only the text, the icon or the border, never the fill
src/frontend/styles/components/button.styl :: `text/primary/disabled`, and the masked icon follows it (D-20)
src/frontend/styles/components/welcome_screen.styl :: &:hover:not(:disabled):not([aria-disabled="true"])
```

### D-21: Esc closes the open dropdown first, wherever the focus is

With a dropdown open, Esc closes that dropdown and does nothing else: it does not
clear a list's selection or hide the panel. Focus returns to the dropdown's button.
A select inside the agent settings closes before the panel does. Add every new
dropdown to `DROPDOWNS` in `views/keyboard_focus.nim`. (2026-11-02)

```guard
src/frontend/ui/key_router.nim :: closeOpenDropdown():
src/frontend/viewmodel/views/keyboard_focus.nim :: var DROPDOWNS = [
src/frontend/viewmodel/views/keyboard_focus.nim :: globalThis.__ctCloseOpenDropdown = closeOpenDropdown
```

### D-22: A focused strip tab's key-focus runs around its whole panel

When a strip tab has keyboard focus and its panel is open, in the footer or a side
strip, `key-focus` is one continuous line around the tab and the panel together. The
tab has no ring of its own, because the panel's edge and the curves that join the two
would cut it up. This holds even if another panel is the selected one; the grey
selection outline comes back when focus moves on. A tab whose panel is closed keeps
its own ring. (2026-11-02)

```guard
src/frontend/ui/layout.nim :: function showKeyFocusOnOutline(svg, tab)
src/frontend/styles/components/auto_hide.styl :: .ct-docked-outline.ct-outline--key-focus path
src/frontend/styles/components/shared_widgets.styl :: :not(.ct-key-focus-traced)
```

### D-23: A Columns menu row shows key-focus on the whole row

When a row's checkbox has keyboard focus, `key-focus` runs around the whole row, as
on every other dropdown's rows. The drag handle keeps its own small ring, because it
is a separate action reached with the Right arrow (D-07). Arrow keys count as
keyboard navigation, so a menu opened with the mouse shows `key-focus` as soon as an
arrow key moves in it. (2026-11-02)

```guard
src/frontend/styles/components/event_log.styl :: .eventLog-column-option:has(> .eventLog-column-check:focus-visible)
src/frontend/styles/components/shared_widgets.styl :: :not(.eventLog-column-check)
src/frontend/viewmodel/views/keyboard_focus.nim :: function moveFocus(ev, to)
```

### D-24: The Files tree's first arrow lines up with the panel title

The expand arrow of the Files panel's top level starts at the same left position as
the "FILES" title, 8px from the panel edge. Every deeper level moves with it, and the
hover strips still run from the panel's edge. (2026-11-02)

```guard
src/frontend/styles/components/filesystem.styl :: .filesystem.jstree-default > .jstree-container-ul > .jstree-node
```

### D-25: An active strip tab stays joined to its panel when focused

A click gives a strip tab focus, and the "no ring on a mouse click" rule clears
shadows on anything focused. The active tab's shadow is what fills the gap to its
panel, so each strip keeps it on a focused tab. Without it the strip shows through as
a dark bar. (2026-11-02)

The shadow is drawn in STRIP_TAB_FILL, the tab's own fill (the panel colour
unless something over the panel tints it, such as the Agent settings sheet's
veil, D-84), so a focused tab and its bridge always stay one colour.
(2026-12-18)

```guard
src/frontend/styles/components/auto_hide.styl :: box-shadow: 0em -0.48em 0em 0em STRIP_TAB_FILL !important
src/frontend/styles/components/auto_hide.styl :: box-shadow: 0.48em 0em 0em 0em STRIP_TAB_FILL !important
src/frontend/styles/components/auto_hide.styl :: box-shadow: -0.48em 0em 0em 0em STRIP_TAB_FILL !important
```

### D-26: Every dropdown row's text is 14px

All text in a dropdown row is 14px (`0.875rem`), in every menu and every theme: the
label, the sublabel and the shortcut. A new dropdown uses the shared row
(`ct-menu-item`), which sets this size itself, so a row must not take its size from
the menu or panel around it. The button that opens a dropdown keeps its own control
size. (2026-11-02)

```guard
src/frontend/styles/components/menu_item.styl :: font-size: 0.875rem
src/frontend/styles/components/menu_bar.styl :: font-size: 0.875rem
src/frontend/styles/components/event_log.styl :: font-size: 0.875rem
src/frontend/styles/components/text_editor.styl :: font-size: 0.875rem
src/frontend/styles/components/status_bar.styl :: font-size: 0.875rem
src/frontend/styles/components/session_tabs.styl :: font-size 0.875rem
src/frontend/styles/components/unified_diff.styl :: font-size 0.875rem
```

### D-27: Variable names use the syntax colour for identifiers

A variable's name in the State, Scratchpad and value-popup rows is
`colors/editor/syntax/plain` from the `mapped` collection: `#F3F3F3` in the dark theme
and `#1D1C1A` in the light one. Code and program data take their colours from
`colors/editor/syntax`. `colors/ui/text/primary/active` is for interface states, so it
is not used for code. (2026-11-02)

```guard
src/frontend/styles/components/state.styl :: color: colors-editor-syntax-plain
```

### D-28: The command palette's first row is marked, not focused

When the palette opens, the keyboard is in the search field, so the field shows
`key-focus`. The row Enter would run has the grey chosen fill. Once the arrow keys
move onto the rows, `key-focus` moves to the current row and the field's line goes
away. Typing puts it back in the field. A click on the field shows no line until a
key is pressed, as with every field. (2026-11-02)

```guard
src/frontend/viewmodel/views/isonim_command_palette_view.nim :: if keyNavigation: "ct-menu-item--active" else: "ct-menu-item--chosen"
src/frontend/styles/components/shared_widgets.styl :: .command-view:not(:has(.ct-menu-item--active)) .command-input-row:focus-within:not(.ct-palette-clicked)
```

### D-29: Dropdown rows have no line between them

No dropdown draws a line between its rows. The add-context menu, the status bar's
tab-list menu and the command palette's results used to, through
`dropdown-surface-row()`, while every other dropdown did not. (2026-11-02)

```guard
src/frontend/styles/components/shared_widgets.styl :: No line between rows, on any dropdown
```

### D-30: A dropdown row's hover is quieter than a list row's

A dropdown row's hover uses `colors-ui-surface-primary-default-hover`, `#262626`, in
the dark themes. The light theme uses the same token (its light value), for every
dropdown row, including the Navigate menu's search results and the tracepoint view
menu. From 2026-11-18 the light hover was pure white, `colors/base/white`; that did not
look well and was reverted (Nikolay, 2026-11-21). Lists and tables keep the stronger
`#333333`, which is also the chosen row's fill, so hover no longer looks like the
chosen row. A dropdown painted `#242424` or lighter stays on the list hover, because
this colour would not show on it. (2026-11-02)

```guard
src/frontend/styles/components/button.styl :: DROPDOWN_HOVER_BG = colors-ui-surface-primary-default-hover
src/frontend/styles/components/menu_item.styl :: background: DROPDOWN_HOVER_BG
```

### D-31: One tooltip, from the design system

Every tooltip looks like the Tooltip component in Figma, with no arrow. One line is `sm`:
6px corners (D-61; 2px until 2026-12-14), 12/16 text, padding 6px and 12px in the dark theme, 4px and 8px in the light
one. Wrapped text is `lg`: 320px wide, 6px corners, padding 6px and 8px. Both themes
have a 0.5px `colors/ui/border/primary` border inside the edge (D-61). The dark theme
is `colors/ui/surface/base/raised`. The light theme is `colors/ui/surface/on-color/secondary` with
`colors/ui/text/primary/body` text, because Figma's `text/on-color/body` is unreadable
on that fill in the light mode. Controls
state their tooltip as a `title`, and `views/tooltips.nim` shows it in place of the
operating system's. It appears after a 0.2s rest or when the keyboard reaches the
control, and Esc, a click or moving away hides it. Every icon-only control has a tooltip.
A tooltip that repeats the text on screen shows nothing, and text cut off with an
ellipsis shows its full value. The debug toolbar keeps its `.custom-tooltip` children,
which its tests read, painted the same way. The code editor shows its own hovers, but a
tracepoint's box inside it uses this tooltip, including its run button. (2026-11-02,
tracepoint box 2026-11-03)

A title's own line breaks stay. The stories show the same Tooltip, in StoryBook and in
IsoNim's preview, which showed the browser's own until then. The VCS commit card and
the welcome screen's recent-trace card open beside their row when the window has room
there, otherwise under it (over it near the bottom), always inside the window: in a
wide panel both opened off-screen. (2026-12-14)

```guard
src/frontend/viewmodel/views/tooltips.nim :: globalThis.__ctTooltips = true
src/frontend/ui_js.nim :: import viewmodel/views/tooltips
src/frontend/storybook_components.nim :: import viewmodel/views/tooltips
src/frontend/styles/components/tooltip.styl :: white-space: pre-line
src/frontend/styles/codetracer.styl :: @import "components/tooltip"
src/frontend/styles/components/tooltip.styl :: .ct-tooltip--lg
src/frontend/styles/components/button.styl :: background-color: by-mode(colors-ui-surface-base-raised, colors-ui-surface-on-color-secondary)
src/frontend/ui/layout.nim :: _pinBtn.title = 'Pin to the sidebar'
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: title = "Agent settings"
src/frontend/viewmodel/views/isonim_state_view.nim :: title = badgeAriaForRow(vm, item())
src/frontend/viewmodel/views/tooltips.nim :: OURS_INSIDE = '.trace'
src/frontend/ui/trace.nim :: runButton.setAttribute(cstring"title", cstring"Run tracepoints (Ctrl+Enter)")
```

### D-32: 6px between controls, from Figma, on whole pixels

Neighbouring controls are 6px apart: button and button, field and button, side by
side or stacked. The value is Figma's `space / gap/control` variable (Compact
density), which is the source of truth, so the code reads it from the generated
token as `CONTROL_GAP` in `button.styl` and never writes 6px by hand. Tabs are not
controls here: strip tabs stay 4px apart and sub-tabs keep their track. The status
bar's sidebar toggle and tab-list button still touch (2026-10-16) until Nikolay
decides otherwise. Every size lands on a whole pixel: a value that comes to a
fraction (0.24em = 3.84px, 11.6px, 14.5px) is rounded to the nearest whole pixel,
and the debug toolbar's half-pixel dividers sit in a 1px box. (2026-11-03)

```guard
src/frontend/styles/components/button.styl :: CONTROL_GAP = unit(gap-control / 16, 'rem')
src/frontend/styles/components/custom_components.styl :: gap: CONTROL_GAP
src/frontend/styles/components/shared_components.styl :: gap: CONTROL_GAP
src/frontend/styles/components/menu_bar.styl :: gap: CONTROL_GAP
src/frontend/styles/components/request_panel.styl :: gap: CONTROL_GAP
src/frontend/styles/components/shared_widgets.styl :: background: linear-gradient(to right, colors-ui-divider-primary 50%, transparent 50%)
src/frontend/styles/components/auto_hide.styl :: margin-right: 0.25rem
src/frontend/styles/components/agent_activity.styl :: margin-top: 0.875rem
```

### D-33: The session tabs' overflow button shows the Design System chevron

When the session tabs don't fit, the button that lists them all shows the chevron-down
from the Design System icons page (`icons-lg=chevron-down`), shown at 18px, not a typed "⌄"
character. It is painted through a mask in the button's text colour. The button looks
and behaves like the "+" beside it: a 26px square with the controls' 4px corners
(`CONTROL_RADIUS`, as the search field beside them; both were circles until
2026-12-17), no outline, filled with `colors/ui/surface/base/panel` at rest and
`colors/ui/surface/primary/tertiary` under the pointer, its mark at full strength in
#dddddd (dark) / #353430 (light). That is the Agent Activity panel's "Add context"
button (D-83): the "+" uses the same picture (`AGENT_ADD_CONTEXT_IMG`), and leaves
the caption bar's own button colours (D-47) for it (2026-12-19). Since D-106 the "+" is
drawn at the Agent button's 12px, not 16px, the button is 28px like the command
prompt beside it, and it takes the shared button hover. While its list is open,
the chevron turns to point up and the button keeps the hover fill. Inactive session tabs
are filled with that hover colour at 25% on screen. The session tabs, the overflow
button and the "+" are all 6px apart. (2026-11-03)

```guard
src/frontend/styles/components/session_tabs.styl :: mask-image url('../../public/resources/shared/build_chevron_down.svg')
src/frontend/styles/components/session_tabs.styl :: flex 0 0 CONTROL_HEIGHT_LG
src/frontend/styles/components/session_tabs.styl :: controls (CONTROL_GAP, D-32).  Was 0.25em (4px)
src/frontend/styles/components/session_tabs.styl :: #menu button.session-tab-add.session-tab-add
src/frontend/styles/components/session_tabs.styl :: background-image AGENT_ADD_CONTEXT_IMG !important
src/frontend/styles/components/session_tabs.styl :: background-color rgba(colors-ui-surface-primary-tertiary-hover, (0.25 / 0.7))
```

### D-34: An empty trace tab hides the debugger controls

A session tab with no trace loaded (a blank welcome tab, not an edit workspace) hides
the debugger's navigation buttons in the caption bar: there is nothing for them to
step through. They keep their space, so the command prompt and the tabs do not move
when switching between an empty tab and a trace. (2026-11-03)

```guard
src/frontend/ui/session_tabs.nim :: menu.setClass(cstring CaptionBarNoTraceClass, activeSessionIsEmpty(data))
src/frontend/styles/components/menu_bar.styl :: &.menu-shell--no-trace #isonim-debug-controls
```

### D-35: An open or pressed button shows no tooltip

A button that is open (its dropdown or menu is showing) shows no tooltip, however
long the pointer rests on it or comes back to it. A button that was just clicked
shows no tooltip either, until the pointer leaves it. This holds for every control
and every future one: the open dropdowns are the ones listed in `DROPDOWNS` in
`views/keyboard_focus.nim` (the list Esc closes), plus any button marked
`aria-expanded="true"`, so a new dropdown added there is covered too. (2026-11-05)

```guard
src/frontend/viewmodel/views/keyboard_focus.nim :: globalThis.__ctDropdowns = DROPDOWNS
src/frontend/viewmodel/views/tooltips.nim :: if (current.el === quiet || isOpen(current.el)) return;
src/frontend/viewmodel/views/tooltips.nim :: if (current && current.el.contains(ev.target)) quiet = current.el;
```

### D-36: The gap between panels shows a thin line only when it is used

Every gap between panels, side by side or one above the other, behaves the same.
It stays 4px, so it is easy to grab, and draws one 1px line inside it, 2px in from
the edge. At rest the line is hidden. While the pointer is on the gap, the line is
the quiet grey `colors/ui/border/primary`, the selected panel's outline (D-15).
While the gap is dragged, the line is the accent `colors/ui/border/action`. The
gap itself never changes colour. (2026-11-05)

```guard
src/frontend/styles/components/golden_layout.styl :: EVERY GAP BETWEEN PANELS IS ONE 1px LINE (D-36)
src/frontend/styles/components/golden_layout.styl :: .lm_splitter:hover .lm_drag_handle
src/frontend/styles/components/golden_layout.styl :: .lm_splitter.lm_dragging .lm_drag_handle
```

### D-37: The Agent panel uses the shared controls

The Agent Activity panel has no controls of its own look. Its model, branch and
settings menus are the shared dropdown (`dropdown-surface()` with `ct-menu-item`
rows): a 4px inset, 36px rows, no line between them, the quiet row hover and the
grey chosen row, and the arrow keys work in them. The settings selects open from a
26px shared button with the Design System chevron, and their chosen row also keeps
a tick: the shared one every dropdown draws, not one of their own (part71, 2026-12-24;
the panel's own tick had made the row show two). "Network access" is the shared switch. Its buttons are the md size (26px)
with 4px corners. The suggestion chips keep their pill shape but take the shared
button's colours, hover and height. Stop stays red, with a darker red on hover. Its
icons are Design System icons painted in the text colour. The prompt's indigo
outline shows only while a field in it is being typed in, never beside a
toolbar button's key-focus. (2026-11-05)

```guard
src/frontend/styles/components/agent_activity.styl :: agent-toolbar-menu()
src/frontend/styles/components/agent_activity.styl :: .agent-settings-select-trigger.agent-settings-select-trigger
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: "agent-settings-dropdown-item agent-settings-dropdown-item--active " &
src/frontend/styles/components/menu_item.styl :: &.ct-menu-item--chosen:not(.command-selected)::after
src/frontend/styles/components/agent_activity.styl :: &:has(textarea:focus),
src/frontend/styles/components/agent_activity.styl :: background-color: colors-red-800 !important
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: "agent-model-item ct-menu-item ct-menu-item--chosen"
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: button(class = "ct-button-md-secondary agent-settings-select-trigger",
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: button(class = "ct-button-md-secondary agent-idle-chip"
src/frontend/viewmodel/views/keyboard_focus.nim :: '.agent-model-wrapper, .agent-branch-wrapper, .agent-settings-select-wrapper'
```

### D-38: Every icon is a Design System icon in the text colour

An icon is a Design System icon (Figma icons page, node 1:12), painted through a
mask in the element's text or status colour: `mask-icon()` for an element of its
own, `button-icon()` for a button that also holds a tooltip or a label (both in
`button.styl`). One file serves both themes, so no icon can exist in one theme and
not the other. Icons named by `ct-images-*` variables that only the dark theme
defined left 22 icons blank in the light theme: Stop and Run tests on the debugger
bar, the Event Log "⋯", the scratchpad close, the Flow loop arrows, the copy-path
mark, and every notification's status icon and ×. They are now `icons-lg=stop`,
`nav-icons=rec-and-replay`, `icons-lg=tab-menu`, `icons-lg=close-sm`,
`icons-lg=chevron-left` / `chevron-right`, `icons-lg=copy` and `alert-icons`
(size=lg, in the `colors/ui/icon/{information,warning,error,success}/primary`
tokens). The check fails if a component uses a `ct-images-*` variable that either
theme file does not define. (2026-11-18) The Event Log's "⋯" is the Filter button's narrow face since 2026-12-14, an icon element of its own (`mask-icon()`, event_log.styl).
The Problems pane's severity icons (each row's, and the error and warning
counts in its header) are the same `alert-icons` at 14px since 2026-12-17, in
place of the typed ● ⚠ ⓘ (`.problems-icon`, problems.styl). The terminal and
GPUI panes keep the typed symbols, which are all they can draw. (Nikolay,
2026-12-17)

```guard
src/frontend/styles/components/button.styl :: button-icon(img, w = 1rem, h = null)
src/frontend/styles/components/button.styl :: button-icon(ICON_STOP, 1em)
src/frontend/styles/components/button.styl :: button-icon(ICON_REC_AND_REPLAY, 1.3125em, 1em)
src/frontend/styles/components/event_log.styl :: mask-icon(ICON_TAB_MENU, 1rem)
src/frontend/styles/components/button.styl :: button-icon(ICON_CLOSE_SM)
src/frontend/styles/components/button.styl :: button-icon(ICON_CHEVRON_LEFT)
src/frontend/styles/components/notifications.styl :: mask-icon(ICON_ALERT_INFO, 1.25rem)
src/frontend/styles/components/problems.styl :: mask-icon(ICON_ALERT_INFO, 0.875rem)
src/frontend/styles/components/notifications.styl :: mask: ICON_CLOSE_SM center / 1rem no-repeat
src/frontend/styles/components/status_bar.styl :: mask-image: ICON_COPY
ci/test/ui-design-decisions.py :: def undefined_theme_images(used, theme_sources):
```

### D-39: A placeholder is quieter than typed text, and so is the magnifier

A field's placeholder is `colors/ui/text/primary/label-subtle`, never the typed-text
colour, and the one placeholder rule is in `input.styl`. A vendor-prefixed block
in `shared_widgets.styl` used to repaint every placeholder in the typed-text grey
(#C8C8C8). The search magnifier is the Design System `icons-lg=search`, built from
the theme's own tokens: the placeholder colour at rest, the body colour while
hovered, focused or filled, the disabled colour when disabled. It used to be three
fixed-colour files the light theme borrowed from the dark one, so in light it
turned near-white on a near-white field. (2026-11-18)

```guard
src/frontend/styles/components/input.styl :: search-icon(colors-ui-text-primary-label-subtle)
src/frontend/styles/components/input.styl :: search-icon(colors-ui-text-primary-body)
src/frontend/styles/components/shared_widgets.styl :: No placeholder colour here.
```

### D-40: No white see-through fill in the light theme

A fill, line or hover written as white at low strength (`rgba(255, 255, 255, …)`)
is invisible on a light surface. Each one keeps its dark value through
`by-mode(dark, light)` and takes a token in the light theme. The switch's off
track and hover take `surface/primary/tertiary` / `tertiary-hover` (one step
darker than the panel) and the knob `surface/on-color/default` (near-white), so
an off switch is visible in light. (Changed with D-44: `surface/base/raised`
became the lightest surface, so the knob vanished on it. Since D-105 the dark
off knob is grey, `text/primary/label-subtle`, not white.) The video player's loupe keeps
white: it sits on the video, which is dark in both themes. (Its start-up spinner is now the
loading indicator, D-87.) (2026-11-18)

```guard
src/frontend/styles/components/toggle.styl :: --ct-toggle-track: by-mode(rgba(255, 255, 255, 0.12), colors-ui-surface-primary-tertiary)
src/frontend/styles/components/toggle.styl :: --ct-toggle-thumb-color: by-mode(colors-ui-text-primary-label-subtle, colors-ui-surface-on-color-default)
src/frontend/styles/components/status_bar.styl :: background-color: by-mode(rgba(255, 255, 255, 0.1), colors-ui-surface-primary-secondary-hover)
src/frontend/styles/components/unified_diff.styl :: background-color by-mode(rgba(255, 255, 255, 0.045), colors-ui-surface-base-card)
src/frontend/styles/components/problems.styl :: background: by-mode(rgba(255, 255, 255, 0.03), colors-ui-surface-base-card)
```

### D-41: Every button has a look; every menu closes on Escape

No button renders with the browser's default look: each carries a shared class
from `button.styl` (`ct-button-md-secondary` in panels, `ct-button-xs-secondary`
on a code line, `ct-button-image-*` for an icon) and every field one from
`input.styl`. That covered the Verification and Counterexample buttons, the
no-source "Jump back", the editor's test actions and the bug report's title.
The counterexample's "‹ ›" became Design System chevrons. Every menu is in
`keyboard_focus.nim`'s `DROPDOWNS`, so Escape closes it first (D-21): the
tracepoint options menu (its entry waited for a `.active` class nothing adds),
the diff's "show more lines" menu and the status bar's tab-list menu, which
returns the focus to its button. (2026-11-18)

```guard
src/frontend/viewmodel/views/keyboard_focus.nim :: '.hamburger-dropdown-container > .dropdown-list:not(.hidden)'
src/frontend/viewmodel/views/keyboard_focus.nim :: { open: '.ct-diff-expand-menu', close: function () {
src/frontend/viewmodel/views/keyboard_focus.nim :: { open: 'body > .auto-hide-tablist-menu', close: function () {
src/frontend/ui/auto_hide.nim :: proc publishClose(f: proc()) {.importjs: "globalThis.__ctCloseTabLists = #".}
src/frontend/ui/layout.nim :: open: '.hamburger-dropdown-container > .dropdown-list:not(.hidden)',
src/frontend/viewmodel/views/isonim_verification_view.nim :: button(class = "ct-button-md-secondary ct-verification-cancel",
src/frontend/viewmodel/views/isonim_counterexample_view.nim :: button(class = "ct-button-image-sm-secondary ct-counterexample-iteration-backward",
src/frontend/viewmodel/views/isonim_no_source_view.nim :: button(class = "ct-button-md-secondary jump-back-button",
src/frontend/viewmodel/views/isonim_editor_test_controls_view.nim :: button(class = "ct-button-xs-secondary ct-test-action " & $action.kind,
src/frontend/viewmodel/views/isonim_status_view.nim :: input(id = "bug-report-title", `type` = "text", class = "ct-input-form",
```

### D-42: No near-white picture in the light theme

The light theme used to point many icons at the dark theme's near-white files,
so they all but vanished on light surfaces. The Files panel's tree (expand arrows,
folder, plain file) and the State panel's expand arrows are now Design System icons
(`icons-lg=chevron-down` / `chevron-right`, `icons-lg=folder`, `type=content-file`)
painted in the row's text colour, in both themes. The remaining older pictures
(value history, welcome trace buttons, VCS copy and open-diff, Flow show and hide,
copy path, unpin, the window controls, the call trace's end-of-program
mark) are redrawn in the light theme only, by `light-icon()` (button.styl), as a
mask in an icon token on a layer over the element, so the dark theme's output is
unchanged. Swapping those pictures for Design System icons in both themes remains
open. The menu logo (`ct_logo_dark.svg`, `0 0 176 185` viewBox since the 2026-12-10 brand symbol) is a `contain`
mask (`center / contain no-repeat`, never `cover`, so both vertical arrow tips
stay uncropped) painted with `by-mode(colors-grey-50, colors-ui-icon-primary-default)`
— preserving the canonical `#F3F3F3` artwork luminance in dark mode and
`icon/primary/default` in light mode.
Kept on purpose: the Agent's Stop icon (white on its red fill, D-37).
The Flow show/hide icons are drawn at the editor's text size + 2px in the light theme too (`FLOW_TOGGLE_ICON_SIZE`, the size the dark theme gets inline from `ui/flow.nim`); `auto` drew them at the files' 24px, bigger than the 18px chip (Nikolay, 2026-12-11).
(2026-11-18; logo 2026-11-24; uncropped `contain` + `colors-grey-50` dark luminance approved by Zahary Karadjov, 2026-12-01)

```guard
src/frontend/styles/components/filesystem.styl :: .filesystem.jstree-default
src/frontend/styles/components/filesystem.styl :: -webkit-mask: ICON_FOLDER center / 1rem no-repeat
src/frontend/styles/components/state.styl :: -webkit-mask: ICON_CHEVRON_RIGHT center / 1rem no-repeat
src/frontend/styles/components/button.styl :: light-icon(img, size = contain, color = colors-ui-icon-primary-default)
src/frontend/styles/components/history.styl :: light-icon(HISTORY_VALUE_VIEW_TOGGLE_IMAGE, 0.625rem 0.625rem)
src/frontend/styles/components/welcome_screen.styl :: light-icon(WELCOME_SCREEN_COPY_BUTTON, 1em 1em, colors-ui-icon-primary-subtle)
src/frontend/styles/components/vcs.styl :: light-icon(url("../../public/resources/shared/vc-open-diff.svg"))
src/frontend/styles/components/flow.styl :: light-icon(FLOW_HIDE_ICON, FLOW_TOGGLE_ICON_SIZE)
src/frontend/styles/components/menu_bar.styl :: background-color: by-mode(colors-grey-50, colors-ui-icon-primary-default)
src/frontend/styles/components/menu_bar.styl :: -webkit-mask: url('../../public/resources/menu/ct_logo_dark.svg') center / contain no-repeat
```

### D-43: In the light theme, every text field is `surface/input/default`

Every text field (panel and search fields, the welcome forms, the command prompt,
the Event Log "Rows" field, the Search panel's field, the Agent prompt box and its whole tray) takes the field token the
Figma light screens use, `colors/ui/surface/input/default` (#F7F6F4 since D-44), at rest and
while in use: the same colour as the frame around the panels. The dark theme keeps
each field's own fill. One helper, `field-fill()` in `input.styl`, so a new field
takes the same rule. (Nikolay, 2026-11-18)

```guard
src/frontend/styles/components/input.styl :: by-mode(dark, colors-ui-surface-input-default)
src/frontend/styles/components/input.styl :: background: field-fill(colors-ui-surface-input-secondary)
src/frontend/styles/components/command-palette.styl :: background: field-fill(colors-ui-surface-primary-default)
src/frontend/styles/components/event_log.styl :: background: field-fill(colors-ui-surface-input-secondary)
src/frontend/styles/components/search.styl :: background: field-fill(colors-ui-surface-input-secondary)
src/frontend/styles/components/agent_activity.styl :: background: by-mode(colors-ui-surface-base-canvas, colors-ui-surface-input-default)
src/frontend/styles/components/agent_activity.styl :: // D-43: the whole prompt tray reads as one field in light
```

### D-44: The light theme is built from contrast, not from a flipped scale

The light theme's colours come from Figma's Light mode, on its own neutral ramp
`colors/neutral/stone` (half the warmth of `clay`, same lightness per step). Each
light token was picked to match the contrast its dark twin has on its surface,
not by mirroring the dark step. So: the canvas (`surface/base/canvas`, stone/150)
is darker than the panels on it (`surface/base/panel`, stone/100; see D-46); cards,
menus and popovers are the lightest (`raised`); text levels stay visibly apart
(body 13:1, label 11, body-subtle 7.5, caption 6, label-subtle 4.8, caption-subtle
4, disabled 3); hover on text and icons adds contrast; status colours sit at
700-800; the primary action is `brand/600` with near-white text (5.8:1); the
tooltip is an inverse dark chip; the code editor's ground follows the panel. The
light palette (`default_white_theme.styl`) names these tokens, never a hex, so a
change in Figma reaches the app by regenerating the tokens. Because `raised` is
now the lightest surface, a segmented control's track is `surface/primary/tertiary`
in light (its selected tab stays `card`; since D-105 the brand tint; since D-132 the track has no fill at all), and hover panels and menus use a soft
ink shadow instead of the dark theme's heavy black one. Dark is unchanged.
(Nikolay, 2026-11-18; both orders compared in the app, darker canvas kept,
Nikolay, 2026-11-19)
Since D-80 (2026-12-17) Dark uses `brand/600` for the primary action too, so the
generated light file no longer repeats it: Light takes it from `mapped.styl`.

```guard
src/frontend/styles/generated/mapped-light.styl :: colors-ui-surface-base-canvas = colors-neutral-stone-150
src/frontend/styles/generated/mapped-light.styl :: colors-ui-surface-base-panel = colors-neutral-stone-100
src/frontend/styles/generated/mapped.styl :: colors-ui-surface-action-primary = colors-brand-600
src/frontend/styles/generated/mapped-light.styl :: colors-editor-surface-primary = colors-neutral-stone-50
src/frontend/styles/default_white_theme.styl :: BACKGROUND_COLOR=colors-ui-surface-primary-default
src/frontend/styles/components/button.styl :: color: by-mode(colors-ui-text-primary-body, colors-ui-text-on-color-body)
src/frontend/styles/components/auto_hide.styl :: OVERLAY_ELEVATION_SHADOW = by-mode(OVERLAY_ELEVATION_SHADOW_DARK, OVERLAY_ELEVATION_SHADOW_LIGHT)
src/frontend/styles/components/button.styl :: color: by-mode(colors-ui-text-primary-body, colors-ui-text-on-action-primary-hover)
```

### D-45: An icon on a primary button is `icon/on-action/primary`

Icons on the action fill (a primary button) use their own token,
`icon/on-action/primary`: light in both modes, the same value as the label
(`text/on-action/primary`). Not `icon/primary/default`, which is dark in Light
and put near-black marks on the indigo, and not `icon/primary/on-color`, which
is dark in Dark. In the code a primary button sets `--ct-icon-color` to the
token and `mask-icon()` paints with it; a disabled primary hands the icon back
to the dimmed label colour (D-20). An icon on a primary button is always a mask
(`button-icon()` / `mask-icon()`), never a picture with a colour baked in: the
Agent panel's Send arrow was one. Figma's ❖ Button primary variants use the
same token. (Nikolay, 2026-11-19)

```guard
src/frontend/styles/generated/mapped.styl :: colors-ui-icon-on-action-primary = colors-neutral-cold-50
src/frontend/styles/generated/mapped-light.styl :: colors-ui-icon-on-action-primary = colors-neutral-stone-50
src/frontend/styles/components/button.styl :: background: var(--ct-icon-color, var(--ct-ui-icon, currentColor))
src/frontend/styles/components/button.styl :: --ct-icon-color: colors-ui-icon-on-action-primary
src/frontend/styles/components/agent_activity.styl :: button-icon(COMMAND_PALETTE_START_MSG_IMG, 1em)
```

### D-46: The frame around the panels is `surface/base/canvas`

In the light theme the frame (the page behind the panels, the top bar, the gaps
between panels you drag to resize, and the status bar) is
`colors/ui/surface/base/canvas` (stone/150, #E4E2DF), and the panels on it are
`surface/base/panel` (stone/100, #EFEEEC): a darker frame with lighter panels,
as Figma's light screens draw it (their outer frame is bound to `canvas`). Every
frame part names the canvas token, so the frame changes with one token in
Figma and its parts cannot drift apart. Text fields stay `surface/input/default`
(D-43). The dark theme keeps its own frame colour. (Nikolay, 2026-11-19, after
comparing both orders in the app)

```guard
src/frontend/styles/generated/mapped-light.styl :: colors-ui-surface-base-canvas = colors-neutral-stone-150
src/frontend/styles/generated/mapped-light.styl :: colors-ui-surface-base-panel = colors-neutral-stone-100
src/frontend/styles/components/shared_widgets.styl :: background-color: by-mode(colors-ui-surface-primary-default, colors-ui-surface-base-canvas) !important  // D-46
src/frontend/styles/components/menu_bar.styl :: background-color: by-mode(colors-ui-surface-primary-default, colors-ui-surface-base-canvas)
src/frontend/styles/components/golden_layout.styl :: background: by-mode(colors-ui-surface-primary-default, colors-ui-surface-base-canvas) !important
src/frontend/styles/components/status_bar.styl :: background-color: by-mode(colors-ui-surface-primary-default, colors-ui-surface-base-canvas)
```

### D-47: The caption bar's buttons take the frame's colours

The buttons in the caption bar (back / forward, the step and continue controls,
run tests, stop) sit on the frame (D-46), so: at rest
their fill is `surface/base/canvas`, the frame itself; on hover, and while open
or switched on, it is `surface/base/panel`; switched on also carries the
`border/action` outline in Figma; disabled stays on the canvas with the icon in
`icon/primary/disabled` (D-20). Figma's ❖ Button / `main-menu-buttons`
(type=primary) holds the same states. The logo (Linux and Windows, where it is
shown) takes the same hover and open fill: it opens the application menu, so it
answers the pointer like the buttons beside it. The + for a new session tab
is the exception: it looks like the Agent Activity panel's "Add context" button
(D-33). (Nikolay, 2026-11-19; logo hover 2026-12-11; + 2026-12-19)

```guard
src/frontend/styles/components/menu_bar.styl :: #menu button[class*="ct-button-image-"]:not(:where(#menu-root *))
src/frontend/styles/components/menu_bar.styl :: background-color: colors-ui-surface-base-canvas !important
src/frontend/styles/components/menu_bar.styl :: background-color: colors-ui-surface-base-panel !important
```

### D-48: Switching the theme never shows an unstyled frame

View → theme loads the new theme's stylesheet beside the current one and
removes the old one only after the new one has loaded. Repointing the one
`#theme` link dropped the old styles at once, so for a split second the app
showed system serif text, blank buttons and the caption bar's icons at their
natural, huge size. (Nikolay, 2026-11-20)

```guard
src/frontend/renderer.nim :: next.id = 'theme-pending';
src/frontend/renderer.nim :: link.parentNode.insertBefore(next, link);
src/frontend/renderer.nim :: function warmUp(sheet)
src/frontend/renderer.nim :: transition: none !important;
```

### D-49: Switching Edit ↔ Debug never shows an in-between top bar

A mode switch rebuilds the caption bar (its contents differ per mode). The
rebuilt bar must come up complete in the same frame: the session tabs are
filled immediately, never on a timer, or the bar paints for one frame with
no tabs and the centred search field jumps. (Nikolay, 2026-11-20)

```guard
src/frontend/ui/menu.nim :: requestSessionTabsRenderNow()
```

### D-50: Report a problem is the Figma `issue-report-panel`

Help → Report a Problem opens a 480px card on the canvas surface, centred left
to right and sitting 16px above the status bar (Figma `Ytr6Ux4bYZYRUBpgNsSVml`
node 5792:12413). Four states: editing, sending (fields locked, "Sending…" in
the disabled text colour on the secondary surface),
failed (the text is kept, an inline error, "Try again") and sent (a
confirmation with the reference and a copy button). App logs are attached by
default with a View link; the trace and a screenshot are opt-in. The Title is
the 34px form field (Nikolay, 2026-12-04; D-41's guard names it). Esc, ×,
Cancel and Done close it; Cmd/Ctrl + Enter sends. Closing an unsent report
keeps its text. The panel always leaves "Sending…": the main process answers
every send with `bug-report-result`. (Nikolay, 2026-12-04)

```guard
src/frontend/viewmodel/views/isonim_status_view.nim :: rpEditing   ## the form; empty or partly filled
src/frontend/viewmodel/views/isonim_status_view.nim :: text "Send with the report"
src/frontend/viewmodel/views/keyboard_focus.nim :: { open: '[id="bug-report-container"]', close: function () {
src/frontend/index/online_sharing.nim :: mainWindow.webContents.send "CODETRACER::bug-report-result", js{
src/frontend/styles/components/status_bar.styl :: width: 30rem
```

### D-51: Every dropdown keeps its rows 4px inside its frame

Every dropdown and menu pads its surface by `DROPDOWN_INSET` (4px, `0.25rem`) on
all four sides, so a row's hover or chosen fill never touches the frame and the
space beside a row equals the space above and below it. Rows are square, the
first and last too. The value is one constant in `shared_widgets.styl`: a menu
sets `padding: DROPDOWN_INSET`, never its own number and never an `em` value.
Before this the add-context menu and the diff's "show more lines" menu padded
only the top and bottom, the Requests pickers came to 3px, and the command
palette results, the status bar's tab list, the editor's right-click menu, the
application menu with its submenus and the Agent Harbor menus had no inset, their
end rows rounded into the corners. The right-click menu's hint line is a footer,
not a row: it runs through the inset to the menu's sides. (Nikolay, 2026-12-10)

```guard
src/frontend/styles/components/shared_widgets.styl :: DROPDOWN_INSET = 0.25rem
src/frontend/styles/components/shared_widgets.styl :: padding: DROPDOWN_INSET
src/frontend/styles/components/agent_activity.styl :: padding: DROPDOWN_INSET
src/frontend/styles/components/vcs.styl :: padding: DROPDOWN_INSET
src/frontend/styles/components/event_log.styl :: padding: DROPDOWN_INSET
src/frontend/styles/components/auto_hide.styl :: padding: DROPDOWN_INSET
src/frontend/styles/components/command-palette.styl :: padding: DROPDOWN_INSET
src/frontend/styles/components/session_tabs.styl :: padding DROPDOWN_INSET
src/frontend/styles/components/text_editor.styl :: padding: DROPDOWN_INSET
src/frontend/styles/components/unified_diff.styl :: padding DROPDOWN_INSET
src/frontend/styles/components/menu_bar.styl :: padding: DROPDOWN_INSET
src/frontend/styles/components/agent_harbor_composer.styl :: padding: DROPDOWN_INSET
src/frontend/styles/components/agent_harbor_changes.styl :: padding: DROPDOWN_INSET
```

### D-52: A dropdown grows to fit its longest row

A dropdown whose rows hold names (a branch, a model, a file) is as wide as its
longest row, so a name is read whole instead of being cut to "(HEAD detached
a…". Three limits hold it: it is never narrower than the button that opens it
or than 160px (`10rem`), never wider than 384px (`DROPDOWN_FIT_MAX_WIDTH`,
`24rem`), and never wider than the room left in its toolbar, so it cannot run
out of the panel. Past a limit the row's label ends in "…", as before. The
menu still opens at its button, 6px away. While the user types in a menu's
search field the menu keeps the width it opened with: it does not jump as rows
are filtered out. The rule is one mixin, `dropdown-fit-content()` in
`shared_widgets.styl`; a menu calls it and sets no width of its own. A branch
name stays as git writes it, lower case included: "agents" is not capitalised.

The Agent panel's model and branch menus follow this today. Still as wide as
their button or panel, and to be moved over: the Requests "Method" filter, the
Agent settings selects and the VCS branch picker. (Nikolay, 2026-12-10)

```guard
src/frontend/styles/components/shared_widgets.styl :: DROPDOWN_FIT_MAX_WIDTH = 24rem
src/frontend/styles/components/shared_widgets.styl :: dropdown-fit-content()
src/frontend/styles/components/agent_activity.styl :: dropdown-fit-content()
src/frontend/styles/components/agent_activity.styl :: min-width: unquote("max(10rem, anchor-size(width))")
src/frontend/styles/components/agent_activity.styl :: position-anchor: --agent-model-trigger
src/frontend/styles/components/agent_activity.styl :: position-anchor: --agent-branch-trigger
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: menu.style.width = menu.getBoundingClientRect().width + 'px';
```

### D-53: A missing brand font falls to Geist, never to a serif

When Space Grotesk cannot be shown, interface text falls to Geist, then the
system's own interface font, then Arial, then any sans-serif. When Space Mono
cannot be shown, code text falls to Geist Mono, then the system's monospace,
then Menlo, Consolas, DejaVu Sans Mono, then any monospace. Before this most
rules named the brand font alone, so a font that failed to load left the text
in the browser's serif (Times). The two lists are written once, in
`components/font_stacks.styl`, as `FONT_UI` and `FONT_CODE`: a stylesheet
writes `font-family: FONT_UI` or `font-family: FONT_CODE`, never the font's
name. Geist is not shipped with the app; it is used where the machine has it.
The code editor's own font setting (`CodeFontFamily`) is not on the list yet.
Since D-81 the first entry of `FONT_CODE` is the code face the user picked
(`FONT_CODE_FACE`, Space Mono unless another is chosen); the fallbacks after
it are unchanged.

The brand fonts must also be inside every package. The Linux package carried
no font file and its stylesheets pointed at a developer's folder, so the whole
interface was drawn in a serif there. The package now copies the font files
the stylesheets name into `frontend/styles/design-system-fonts/` and fails to
build if one is missing. One shared script does this for every package
(`scripts/package-design-system-fonts.py`: the nix packages, the AppImage, the
macOS and Windows apps). (Nikolay, 2026-12-10)

```guard
src/frontend/styles/components/font_stacks.styl :: FONT_UI_FALLBACK = "Geist", system-ui, Arial, sans-serif
src/frontend/styles/components/font_stacks.styl :: FONT_UI = "SpaceGrotesk", FONT_UI_FALLBACK
src/frontend/styles/components/font_stacks.styl :: FONT_CODE_FALLBACK = "Geist Mono", ui-monospace, Menlo, Consolas, "DejaVu Sans Mono", monospace
src/frontend/styles/components/font_stacks.styl :: FONT_CODE = FONT_CODE_FACE, FONT_CODE_FALLBACK
src/frontend/styles/components/menu_item.styl :: font-family: FONT_UI
src/frontend/ui/flow.nim :: FlowUiFontFamily = "SpaceGrotesk, Geist, system-ui, Arial, sans-serif"
nix/packages/default.nix :: python3 scripts/package-design-system-fonts.py src/frontend/styles
nix/packages/default.nix :: cp -r src/frontend/styles/design-system-fonts $out/styles/
```

### D-54: A close button inside a panel is the bare ×, with no outline

Every × inside a panel's content (removing a Scratchpad value or a pinned
chain, closing the report panel or a tracepoint's results) is one button: the
16px close icon in the icon colour, no outline, no fill until hover, in a 24px
button. Icon buttons otherwise carry a fine outline; close buttons in panels
are the one exception. A new one gets the `ct-panel-close` class beside its
size class (`ct-button-image-sm-secondary`). The × on a panel's tab is tab
chrome and keeps its own look; the Value origin panel's × is on its tab, so it
is the tab's × (D-58), not this one. (Nikolay, 2026-12-11; Value origin moved
to D-58 on 2026-12-13)

```guard
src/frontend/styles/components/button.styl :: panel-close-button()
src/frontend/styles/components/button.styl :: :not(:where(.ct-panel-close))
src/frontend/viewmodel/views/isonim_scratchpad_view.nim :: ct-panel-close ct-mr-2 scratchpad-value-close
src/frontend/viewmodel/views/isonim_scratchpad_view.nim :: ct-panel-close ct-mr-2 scratchpad-chain-close
src/frontend/viewmodel/views/isonim_status_view.nim :: ct-panel-close ct-report-close
src/frontend/ui/trace.nim :: ct-panel-close modal-close-button
```

### D-55: Every icon button inside the code editor looks and hovers alike

Icon buttons that sit in the code editor — the Flow chip's "Show the full
value" eye and "Find where this value came from" badge, and the find bar's
buttons (Match Case, Whole Word, Regular Expression, Find in Selection,
previous, next, close) — all behave like the origin badge:

- **Rest:** no outline and no fill (the code or the chip is their surface);
  the icon in `icon/primary/subtle`.
- **Hover and keyboard focus:** a `surface/primary/default-hover` fill with
  `CONTROL_RADIUS` (4px) corners, the icon in `icon/primary/default`; keyboard
  focus adds `key-focus`.
- **On** (a toggle that is pressed or open): the hover look, plus the active
  line inside the edge: a hairline in dark, 1px of brand/600 in light (D-66).

They all take this from one mixin, `editor-icon-button()` in `button.styl`, so
they can't drift apart. A new icon button in the editor calls it too; each
button keeps its own size and gaps. Word buttons in the editor ("Replace",
"All") are not icon buttons and are not covered. (Nikolay, 2026-12-11)

One exception: the Flow chip's eye takes no fill on hover or keyboard focus,
in either theme; only its icon brightens, and keyboard focus keeps its ring.
(Nikolay, 2026-12-14)

```guard
src/frontend/styles/components/flow.styl :: // No fill on hover, in either theme
src/frontend/styles/components/button.styl :: editor-icon-button(mark = null)
src/frontend/styles/components/button.styl :: editor-icon-button('.ct-origin-badge-icon')
src/frontend/styles/components/flow.styl :: editor-icon-button('&::before')
src/frontend/styles/components/text_editor.styl :: .ct-shared-editor .ct-find-part button
```

### D-56: A branch mark covers the condition's text, not the whole row

In the editor, the green ("this branch ran") and red ("this branch did not
run") marks sit behind the text of the condition's row only: from its first
character to its last. They do not stretch to the editor's right edge and do
not cover the indent. The colour then points at the test itself. The marks
keep their colours (`FLOW_CONDITION_TAKEN`, `FLOW_CONDITION_NOT_TAKEN`) in both
themes. Lines that did not run are shown dimmed; that rule is the flow
feature's own and is unchanged. (Nikolay, 2026-12-13)

The mark has the shape of a value chip, the dark box under a value on the same
row (`.ct-omni-value`): the same height (the row less 4px, so 2px clear above
and below), the same rounded corners, and the same room at the sides before the
first character and after the last. It was a square block the full height of
the row, cut off right at the text. The height and corners are worked out from
the chip's own, so the two stay alike at any editor text size. (Nikolay,
2026-12-14)

The room at the sides is 4px for both, at any editor text size: the chip's was
half its text size (7px at the usual 16px editor text) until Nikolay asked for
4px on the chip, and the mark follows it so the two stay alike.
(Nikolay, 2026-12-14)

```guard
src/frontend/view_vocabulary/editor_replay_classes.nim :: are NOT whole-line
src/frontend/ui/shared_editor.nim :: textWide = BranchMarkClasses
src/frontend/viewmodel/tests/unit/test_editor_replay_classes.nim :: check not isWholeLineStyle("flow-not-taken", classSet = true)
src/frontend/viewmodel/tests/unit/test_editor_replay_classes.nim :: check not isWholeLineStyle("flow-taken", classSet = true)
src/frontend/styles/components/flow.styl :: FLOW_CHIP_TEXT = "(1em - 0.125rem)"
src/frontend/styles/components/flow.styl :: height: calc(100% - 0.25rem) !important
src/frontend/styles/components/flow.styl :: border-radius: unquote("calc(max(0rem, %s * 0.25 - 0.125rem))" % unquote(FLOW_CHIP_TEXT))
src/frontend/styles/components/omniscience.styl :: border-radius: calc(max(0rem, 0.25em - 0.125rem))
src/frontend/styles/components/omniscience.styl :: padding: 0.25em 0.25rem
src/frontend/styles/components/flow.styl :: FLOW_CHIP_SIDE = 0.25rem
src/frontend/styles/components/flow.styl :: padding: 0 FLOW_CHIP_SIDE
src/frontend/ui/flow.nim :: self.lineHeight = option.lineHeight - 4
src/frontend/ui/flow.nim :: self.fontSize = option.fontSize - 2
```

### D-57: An arrow that opens or folds something is a chevron, never a triangle

Every arrow on a menu, a dropdown, an expanding menu or a fold-out row is the
Design System chevron (`icons-lg=chevron-right` / `chevron-down`,
`chevron-left` where it points back): right while folded, down while open. A
filled triangle is never used for these: not the browser's own fold-out marker,
not a typed "▶", "▼", "▸" or "▾", not a triangle drawn from borders. The
chevron is painted as a mask in the row's text colour, so it follows the theme
and the hover. One shared rule in `shared_widgets.styl` gives it to every
native fold-out (`<details>` / `<summary>`), so a new one needs no rule of its
own; the Value origin panel's "operand snapshots" row was the first. It is
written as `details > summary` because Bootstrap loads later and resets a bare
`summary`. The Agent Harbor dropdowns show the chevron-down too: their view
still writes a "▾" for the terminal, and the stylesheet paints the chevron over
it. A triangle that means "play" or "run" is a different sign and is not
covered.

All chevrons have one line thickness, the Design System's: a 1px line with
round joins and no end caps (Figma `icons-lg=chevron-*`). The left and right
files had been thickened to 1.5px with round caps on 2026-12-03, so a folded
arrow looked bolder than an open one; they are back to 1px. Do not set
`stroke-width` on a chevron file. (Nikolay, 2026-12-13)

```guard
src/frontend/styles/components/shared_widgets.styl :: details > summary::-webkit-details-marker
src/frontend/styles/components/shared_widgets.styl :: -webkit-mask: ICON_CHEVRON_RIGHT center / 1rem no-repeat
src/frontend/styles/components/shared_widgets.styl :: details[open] > summary::before
src/frontend/styles/components/agent_harbor_changes.styl :: -webkit-mask: ICON_CHEVRON_DOWN center / 1rem no-repeat
src/public/resources/shared/chevron_right.svg :: <path d="M6 12L10 8L6 4" stroke="#DDDDDD" stroke-linejoin="round"/>
src/public/resources/shared/chevron_left.svg :: <path d="M10 4L6 8L10 12" stroke="#DDDDDD" stroke-linejoin="round"/>
src/public/resources/shared/build_chevron_down.svg :: d="M4 6L8 10L12 6" stroke="#DDDDDD" stroke-linejoin="round"/>
```

### D-58: A panel outside the layout is drawn as a pane

Two panels were not layout panes: Value origin, fixed to the window's right
edge, and Processes, which stands before the layout on the left. (Since D-119
Value origin is a layout pane on the desktop, so GoldenLayout draws its frame,
tab and ×; the drawn look below is kept for the VS Code extension's panel,
which has no layout. Processes still stands outside it.) The layout
makes room for them. They still look like panes, in every part, and take each
value from the panes' own rules (`golden_layout.styl`, "A panel outside the
layout") instead of holding a copy:

- **Frame.** 4px of the frame colour between the panel and the pane beside it,
  and between the panel and the window's edge, as between any two panes.
- **Tab.** The title sits on a tab: 4px below the top, 24px tall, the panel's
  colour, 4px top corners, joined to the body with no line under it.
- **Title.** The tab title of a pane: 14px, regular, capitals, label colour
  (`pane-tab-title()`).
- **Close.** Value origin can be closed, so its tab carries the tab's × (10px,
  the tab icon colour, brighter under the pointer), 8px from the tab's end. Not
  the `ct-panel-close` of D-54, which is for a × inside a panel's content.
  Processes cannot be closed and has none.
- **Body.** The panel's colour, 4px bottom corners, first row 8px below the
  tab's join (`PANEL_INSET`, D-11). The body scrolls; the tab stays.
- **Text.** Code and program data are 16px on a 24px line, as the rows of
  Variables, Calltrace and the Event Log, and a row's name is 16px as in the
  Files tree. Notes beside them are 14px: in Value origin the confidence and
  "operand snapshots", in Processes the file and the thread count. Value
  origin's process chips are 14px in a 24px frame, and its text buttons carry
  the 12px button label. A pinned chain in the Scratchpad follows: 16px, its
  hops 14px.

Each had a look of its own: a flat title bar (Value origin's with a rule under
it and a heavier title), a line down one side, square corners, no frame, and
text one or two sizes smaller than in the pane beside it. So they read as a
different kind of thing. Any panel added outside the layout is drawn the same
way. (Nikolay, 2026-12-13 for Value origin, 2026-12-14 for Processes)

```guard
src/frontend/styles/components/golden_layout.styl :: PANE_FRAME = 0.25rem
src/frontend/styles/components/golden_layout.styl :: PANE_FRAME_COLOR = by-mode(colors-ui-surface-primary-default, colors-ui-surface-base-canvas)
src/frontend/styles/components/golden_layout.styl :: pane-tab-title()
src/frontend/styles/components/golden_layout.styl :: tab-icon(LAYOUT_TAB_CLOSE_ICON_PATH, 0.625rem 0.625rem)
src/frontend/styles/components/origin_chain_panel.styl :: padding: 0 PANE_FRAME 0 0
src/frontend/styles/components/origin_chain_panel.styl :: background-color: PANE_FRAME_COLOR
src/frontend/styles/components/origin_chain_panel.styl :: margin-top: LAYOUT_TAB_TOP
src/frontend/styles/components/origin_chain_panel.styl :: border-radius: TAB_CORNER_RADIUS TAB_CORNER_RADIUS 0 0
src/frontend/styles/components/origin_chain_panel.styl :: pane-tab-title()
src/frontend/styles/components/origin_chain_panel.styl :: tab-icon(LAYOUT_TAB_CLOSE_ICON_PATH, 0.625rem 0.625rem)
src/frontend/styles/components/origin_chain_panel.styl :: border-radius: 0 0 TAB_CORNER_RADIUS TAB_CORNER_RADIUS
src/frontend/styles/components/origin_chain_panel.styl :: padding: PANEL_INSET
src/frontend/ui/isonim_origin_chain.nim :: close.setAttribute(cstring"class", cstring"ct-origin-panel-close")
src/frontend/styles/components/process_tree.styl :: padding-left: PANE_FRAME
src/frontend/styles/components/process_tree.styl :: background-color: PANE_FRAME_COLOR
src/frontend/styles/components/process_tree.styl :: top: LAYOUT_TAB_TOP
src/frontend/styles/components/process_tree.styl :: border-radius: TAB_CORNER_RADIUS TAB_CORNER_RADIUS 0 0
src/frontend/styles/components/process_tree.styl :: pane-tab-title()
src/frontend/styles/components/process_tree.styl :: border-radius: 0 0 TAB_CORNER_RADIUS TAB_CORNER_RADIUS
src/frontend/styles/components/process_tree.styl :: margin-top: PANEL_INSET
```

### D-59: Value chips never overlap, and the code editor scrolls sideways with a scrollbar

**Chips.** The value chips after a line of code share the room left before the
editor's right edge: long values and then names shorten with "…". A chip never
gets narrower than its floor: its buttons, a short value (8 characters or
fewer) whole, and about three characters and "…" of a name or a long value.
When the floors of a line's chips add up to more than the room, the row keeps
that width and runs past the edge, to be reached by scrolling sideways; the
room grows as the editor scrolls. Before the floor, a line with many chips
squeezed each one below what its buttons need, and the buttons and values
drew on top of the next chip (eight chips on one line).

**Scrollbar.** The code editor shows a horizontal scrollbar under the text
while a line, or the chips drawn after it, reach past the right edge. It looks
and behaves like the vertical one: a thin rounded thumb, fuller on hover and
while dragged; drag the thumb, or press the track to jump there. It sits in
the room the editor already kept below the last line for it. Before, nothing
was drawn there, so only a sideways wheel or Shift + wheel could scroll, and
nothing showed that a line went on. (Nikolay, 2026-12-14)

**Scrollbar sizes.** The code editor keeps a 12px strip on the right for the
vertical scrollbar and a 14px strip along the bottom for the horizontal one;
the thumb inside each is 8px, as in the panels, flush with the edge. The diff
views use the same sizes. Before, the strips were 10px and 12px, and 10px at
the bottom of the diff views. (Nikolay, 2026-12-18)

**Near the edge, the thumb doubles.** When the pointer comes within 32px of
the editor's right or bottom edge, the thumb on that edge grows from 8px to
16px, from the edge inwards over the text, and is drawn at 40% opacity in its
hover colour, as if the pointer were on it, over 0.15s (at once with reduced
motion); it shrinks back as the pointer moves away, and stays 16px while it
is dragged. It is a transform, so it costs no layout, and the width drawn is
the width that can be grabbed. (Nikolay, 2026-12-18)

**Bright under the pointer and while held.** Every scrollbar's thumb (the
browser's bar, the drawn bars of the code editor, every pane and the list
scrubbers, and Monaco's) is much brighter while the pointer is on it and
while it is pressed or dragged: `SCROLLBAR_THUMB_BRIGHT` (shared_widgets.styl),
grey 300 #919191 on dark and stone 550 #959189 on light, where the thumb rests
at #333333 / stone 250, and drawn solid (a held thumb was drawn at 40%). The
pointer only near the edge shows that colour at 40%; lit while the wheel
scrolls keeps the quieter hover colour. The tracepoint trace table keeps its
own, already brighter, colour (#C8C8C8). (Nikolay, 2026-12-21)

**Rows run on under the bar.** A row's background (the current line, the
stop's row, every whole-row mark) continues under the vertical bar to the
pane's edge, through its transparent strip (`ct-vbar-rows`, drawn with the
rows). The text and the Flow values still stop at the bar. (Nikolay,
2026-12-18)

**Every pane's scrollbar is the editor's.** Every area that scrolls inside a
pane (a docked pane or a drawer) has the same bar: the 12px and 14px strips,
the 8px thumb that doubles near the edge, drag or press to jump
(`ui/panel_scrollbars.nim`). It is drawn over the area's edge, so a selected
row runs on under it, as in the editor; the area's own browser bar is
hidden. The diff views, the whole-commit Unified Diff included, are panes
like the rest. The list panes' scrubbers (Event Log, Call Trace, Terminal
Output) keep their tracks and marks and take the same strip and thumb.
Menus, dropdowns, popovers, text fields and areas under 48px keep the
browser's bar. Areas are found by one observer per pane that looks only at
what was added; it measured about 0.1% of the work while stepping.
(Nikolay, 2026-12-18)

**Sideways bars too.** A list whose vertical bar is a scrubber (the Call
Trace) still gets the editor's horizontal bar when its rows are wider than
the pane; it stops short of the scrubber's track. An area is checked again
when its classes, its inline `overflow` or its size change, so a view that
turns sideways scrolling on later (the Call Trace's fit, the Variables, the
Terminal Output's Screen view) gets the bar with it, and a view that renders
its class list anew no longer lets the browser's bar show beside the drawn
one. Before, the Call Trace and the Terminal Output's Screen view showed the
browser's 8px bar. The whole-commit Unified Diff's files hide only their
VERTICAL bar (the document scrolls them up and down), so each file whose
lines are longer than the pane has its own horizontal bar under its last
line; hiding the vertical bar used to hide that one too, and a long line
could be reached only by a sideways swipe. That bar stays on screen while
any of its file is: a file that runs past the bottom of the pane has its bar
drawn at the pane's bottom edge (never above the file's own top), and it
goes back under the file's last line once that line is in view. It is moved
by a transform, at most once a frame (about 0.02ms a frame while
scrolling). (Nikolay, 2026-12-21)

**Row backgrounds.** A background that covers a whole row (the stop's grey
row, the current line) reaches the editor's right edge at every sideways
scroll. It was as wide as the view and slid left with the text, leaving the
right end of the row bare. (Nikolay, 2026-12-14)

```guard
src/frontend/ui/shared_editor.nim :: ed.overlays.setStyle("width", cstring($max(max(1, ed.width - ed.contentLeftPx) +
src/frontend/ui/flow_chip_fit.nim :: if (chip.style.minWidth !== min) chip.style.minWidth = min;
src/frontend/ui/flow_chip_fit.nim :: var width = Math.max(job.need, Math.floor(job.room), 0) + 'px';
src/frontend/ui/shared_editor.nim :: hbar.setClass("invisible scrollbar horizontal")
src/frontend/ui/shared_editor.nim :: hbar.addListener("mousedown", proc(ev: JsObject) =  # ir1-gate: gesture (horizontal scrollbar scrub)
src/frontend/ui/shared_editor.nim :: .ct-shared-editor .scrollbar.horizontal .slider {
```

### D-60: Event Log send / receive arrows are Design System icons

A marker row in the Event Log starts with the way the value crossed the
process boundary. Sent shows `type=arrows-bend-up-right1, theme=dark`;
received shows `type=arrows-bend-down-left2, theme=dark`, both from the
extended-icon-set. They are painted as a mask in the caption colour, in the
same 16px slot, so the tags still line up. The typed "↑" / "↓" they replace
read as scroll or sort arrows. An unknown direction keeps its "?".
(Nikolay, 2026-12-14)

```guard
src/frontend/styles/components/button.styl :: ICON_SEND = embedurl('../../../public/resources/shared/arrows_bend_up_right1.svg')
src/frontend/styles/components/button.styl :: ICON_RECEIVE = embedurl('../../../public/resources/shared/arrows_bend_down_left2.svg')
src/frontend/styles/components/event_log.styl :: mask-icon(ICON_SEND)
src/frontend/styles/components/event_log.styl :: mask-icon(ICON_RECEIVE)
```

### D-61: Every raised box and every menu has a 0.5px border and 6px corners

A raised box that pops up when the pointer rests on something has a 0.5px
`colors/ui/border/primary` border just inside its edge and 6px corners, in both
themes, so it reads as lifted off the panel under it: the Tooltip (D-31), the
debug toolbar's tooltips, the full text of a cut table cell, the VCS commit
tooltip, the welcome screen's recent-trace tooltip, the Call Trace's code hover
and value hover, the editor's "Values" popup (its "Values:" header now sits
inside the box, so the border wraps both) and the subwindow's tooltip. Any new
box of this kind takes `hover-raised-border()` (button.styl). It is drawn inside
the edge, so no box grows.

Every dropdown menu has the same frame: 0.5px `border/primary` and 6px corners
(`DROPDOWN_RADIUS`, was 4px). Menus on `dropdown-surface()` already had the
border; the editor's right-click menu (`.context-menu`), the tracepoint's menu
and the Event Log's filter menu (1px `border/tertiary` before) draw their own
surface and now take the same border and `DROPDOWN_RADIUS`. Figma's Tooltip component should take the same border
and corners. (Nikolay, 2026-12-14; first set as `border/secondary` with each box's
own corners, changed the same day to `border/primary` and 6px for all.)

```guard
src/frontend/styles/components/button.styl :: RAISED_BORDER_WIDTH = 0.03125rem
src/frontend/styles/components/button.styl :: outline: RAISED_BORDER_WIDTH solid colors-ui-border-primary
src/frontend/styles/components/button.styl :: RAISED_RADIUS = 0.375rem
src/frontend/styles/components/flow.styl :: hover-raised-border()
src/frontend/styles/components/calltrace.styl :: hover-raised-border()
src/frontend/styles/components/shared_widgets.styl :: DROPDOWN_RADIUS = 0.375rem
src/frontend/styles/components/text_editor.styl :: border: 0.03125rem solid colors-ui-border-primary
src/frontend/styles/components/tracepoint.styl :: border: 0.03125rem solid colors-ui-border-primary
src/frontend/styles/components/event_log.styl :: border: 0.03125rem solid colors-ui-border-primary
src/frontend/styles/components/table_overflow.styl :: hover-raised-border()
src/frontend/styles/components/vcs.styl :: hover-raised-border()
src/frontend/styles/components/welcome_screen.styl :: hover-raised-border()
src/frontend/styles/components/shared_widgets.styl :: hover-raised-border()
src/frontend/styles/subwindow.styl :: outline: 0.03125rem solid colors-ui-border-primary
```

### D-62: The code editor's scrollbars look like every panel's

The code editor draws its own scrollbars, so the app-wide scrollbar rule never
reached it: its handle was a 4px rounded pill in the text colour at 20%
opacity, 3px in from the edge, growing to 6px on hover. It now matches the
panels: 8px (`PANEL_SCROLLBAR_SIZE`), square, flush with the edge, solid
`colors/ui/surface/primary/tertiary`, stepping to `tertiary-hover` under the
pointer and while dragged; vertical and horizontal alike, in both themes. The
bar keeps the room the editor reserves for it; only the handle inside changes.
Because the handle is now solid, the overview marks in the vertical bar
(current line, cursor, breakpoints, search hits) are drawn above it. The
"show on hover" setting still hides it until the pointer is over the editor.
(Nikolay, 2026-12-14.)

```guard
src/frontend/styles/components/text_editor.styl :: width: PANEL_SCROLLBAR_SIZE
src/frontend/styles/components/text_editor.styl :: height: PANEL_SCROLLBAR_SIZE
src/frontend/styles/components/text_editor.styl :: background: colors-ui-surface-primary-tertiary-hover
src/frontend/styles/components/shared_widgets.styl :: PANEL_SCROLLBAR_SIZE = 0.5rem
```

### D-63: Every drop-down opens inside the window

No drop-down, menu or pop-up list may run past the edge of the app's window.
The Event Log's Filter list, hung from a button near the window's right edge,
ran off it. One rule covers every menu: when a menu with the shared menu look
(`dropdown-surface()`) opens, it is measured and, if it crosses an edge, moved
back inside, 8px from the window's edge. A menu that runs off the bottom opens
above the control that opened it when it fits there; otherwise it moves up just
enough, and one taller than the window scrolls. The menu's own placement is not
rewritten, only shifted, and nothing runs between openings. A menu without the
shared look asks for the same check itself (the Filter list does). New
drop-downs: use `dropdown-surface()`, and they follow the rule with no further
work. (Nikolay, 2026-12-14.)

```guard
src/frontend/ui/keep_in_window.nim :: if (ev.animationName === REVEAL && ev.target instanceof Element) place(ev.target);
src/frontend/viewmodel/views/event_log_filter_dropdown_setup.nim :: keepInWindow(container)
src/frontend/ui_js.nim :: installKeepInWindow()
src/frontend/styles/components/shared_widgets.styl :: animation: ct-dropdown-reveal 120ms ease-out
```

### D-64: Every panel row has the same hover, quieter than the selected row

Every row of a list, table or tree in a panel takes one hover, `LIST_HOVER_BG`,
across the whole row with square corners, and nothing else changes. It is the
panel's own fill taken part of the way to `surface/primary/secondary-hover`: 60 %
in dark (#2F2F2F on the #282828 panel) and 40 % in light (#E6E4E1 on #EFEEEC).
Both come out at about 1.10:1 against the panel, so the hover is as strong in
light as in dark. Before, rows used the full `secondary-hover` (#333333 / #D9D6D1,
1.17 and 1.25:1: stronger in light than in dark, and in light stronger than the
Call Trace's selected row), while the Event Log and its Messages rows used it at
30 % (1.04:1 in dark, almost invisible). A selected row keeps its stronger fill
(`secondary-hover` or `editor/surface/select`), so hover never looks like
selection; rows that shared one rule for both (Points, Search, Trace Log, Pixel
History, Frame Viewer) were split. Menus and drop-downs keep their own hover
(D-30). Agent Harbor rows are not covered: their colours are shared with the
terminal and native front ends (`agent_harbor_palette.nim`). Variables and
Scratchpad rows have no hover at all, on purpose: the row itself does nothing
when clicked, only the buttons in it do. (Nikolay, 2026-12-14.) The Event Log's
Messages rows joined them the same day, when the Messages list was made to look
like a Variables value box: no row hover, only the boundary button in a row has
one. (Nikolay, 2026-12-14.)

```guard
src/frontend/styles/components/widget_constants.styl :: LIST_HOVER_BG = mix-ink(colors-ui-surface-base-panel, colors-ui-surface-primary-secondary-hover, by-mode(60, 40))
src/frontend/styles/components/event_log_messages.styl :: // NO ROW HOVER (Nikolay, 2026-12-14): the list is a Variables value box,
src/frontend/styles/components/point_list.styl :: background: LIST_HOVER_BG
```

### D-65: Hovering an icon button adds contrast: darker in light, lighter in dark

An icon button under the pointer moves AWAY from its background, never toward it.
In light the icon gets darker; in dark it gets lighter. Tab icons (pin and ×), the
side strip's buttons and the Value origin panel's × share `TAB_ICON_COLOR_HOVER`,
which is now the design system's `icon/primary/subtle-hover`: stone/900 #353432
in light, #C8C8C8 in dark (unchanged). Before, it was a fixed #C8C8C8 in both
themes, so in light the pin and × faded from #6A6864 to a pale grey when hovered.
The window buttons and the status bar's copy-path icon faded to 50 % on hover,
which also made them paler in light. In light they now take
`icon/primary/default-hover`; dark keeps the fade for now. Do not dim an icon on
hover in the light theme. (Nikolay, 2026-12-14.)

```guard
src/frontend/styles/components/shared_widgets.styl :: TAB_ICON_COLOR_HOVER = colors-ui-icon-primary-subtle-hover
src/frontend/styles/components/menu_bar.styl :: background-color: colors-ui-icon-primary-default-hover
src/frontend/styles/components/status_bar.styl :: background-color: colors-ui-icon-primary-default-hover
```

### D-66: Every button that is on or open has the same active line

> Since D-103 (2026-12-22) a button that is on, or a dropdown button that is
> open, shows the brand tint instead, and since D-110 (2026-12-23) so do chips,
> fold-out headers and the in-code icon toggles. The line itself is gone;
> `BUTTON_ACTIVE_COLOR` stays for the "Running…" test button's border.

A button that is switched on, open (its menu or box showing) or pressed shows
it with one line, the same in every panel: the Event Log toolbar's look.

- **Light:** 1px of `brand/600` (indigo-600, #4f46e5). Buttons with a 0.5px
  border get a second 0.5px drawn just inside it, so nothing in the button moves
  when it turns on. Buttons whose border is already 1px (the VCS branch button,
  the editor's "Running…" test button) only change colour. Icon buttons in the
  code editor have no border, so the whole 1px is drawn inside the edge (D-55).
- **Dark:** the 0.5px border in `border/action` (brand/500, #6366f1), as before.

Before, most buttons used the 0.5px `border/action` line in light too, which
reads faint on the light ground; only the Event Log's three toolbar buttons had
the 1px brand/600 line. The colour is `BUTTON_ACTIVE_COLOR` and the line is
`button-active-line()`, both in `button.styl`; every button's active state calls
them, and a new button does too. The Event Log Messages panel's send / receive
filter chips are not covered: on and off show through the arrow, never the
outline. Text fields' focus border, tab underlines and drag lines are not
buttons and are not covered either. (Nikolay, 2026-12-14.) Since D-105 a text
field's active border is the on button's outline colour, without the fill.

```guard
src/frontend/styles/components/button.styl :: BUTTON_ACTIVE_COLOR = by-mode(colors-ui-border-action, colors-brand-600)
src/frontend/styles/components/editor_test_action.styl :: border-color: BUTTON_ACTIVE_COLOR
```

### D-67: The Messages list has one direction filter, at the left

The Event Log's Messages list starts with one icon button, before the "Last:"
line, not two sent / received toggles at the right. Its icon says what the
list shows: both (`type=arrows-reload1, theme=dark`), sent only
(`type=arrows-bend-up-right1`) or received only (`type=arrows-bend-down-left2`),
all from the extended-icon-set. A click moves to the next state: both, sent,
received, both. Every state is "on", so the icon is always full colour. The
icon sits over the rows' arrows and the "Last:" text starts where the rows'
tags do. The counts are in the tooltip. (Nikolay, 2026-12-14)

```guard
src/frontend/styles/components/button.styl :: ICON_SEND_AND_RECEIVE = embedurl('../../../public/resources/shared/arrows_reload1.svg')
src/frontend/styles/components/event_log_messages.styl :: mask-icon(ICON_SEND_AND_RECEIVE)
src/frontend/viewmodel/views/isonim_event_log_messages_view.nim :: onclick = proc() = shown.val = nextShown(shown.val)
```

### D-68: The value-origin button has one icon, from the design system

The button that opens where a value came from (the Variables rows, the Flow
chips, the history entries) shows ONE icon everywhere: the design system's
`setting-menu-parallel-hamburger-square` (extended-icon-set), `ICON_ORIGIN` in
`button.styl`. The kind of origin (typed in the code, computed, passed in,
already there when the recording started…) is not shown on the button; it is
written out in the chain the button opens. (Nikolay, 2026-12-11.)

Before, the icon was the kind: seven hand-drawn symbols (sigma, quote marks, a
door, a globe, a clock with a rewind arrow, a question mark, an hourglass),
none from the design system (D-38). The button looked different from row to
row, and the commonest, the clock with a rewind arrow, looked like the value
history button right beside it. Those rules came back unseen when part 11 was
rewritten before its merge, so the check now also fails if any stylesheet
paints a file from `resources/origin-icons/` again. The `ct-origin-icon-*`
classes stay on the button: the tests and the native front end read them.
(Nikolay, 2026-12-14.)

```guard
src/frontend/styles/components/button.styl :: ICON_ORIGIN = embedurl('../../../public/resources/shared/setting_menu_parallel_hamburger_square.svg')
src/frontend/styles/components/button.styl :: mask-image: ICON_ORIGIN
ci/test/ui-design-decisions.py :: ORIGIN_KIND_ICON = re.compile(r"origin-icons/")
```

### D-69: The step buttons draw code lines, and the line they land on turns yellow

Step in, step out and their two reverses each show two short code lines and a
bent arrow between them. The indented line is inside the called function. The
arrow goes DOWN for a forward step (code runs down the page) and UP for a
reverse one; it heads RIGHT, into the indented line, to step in and LEFT, to
the outer line, to step out. At rest the whole icon is in the button's
colour. While the button is hovered or pressed (or has key focus, hover's
keyboard twin) the line the step lands on turns
`colors/ui/icon/highlight/primary` (Dark yellow/400 #FACC15, Light yellow/700
#A16207: the same yellow as the editor's current-row arrow,
`editor-theme-execution-pointer`). A disabled button never shows it.
(Nikolay, 2026-12-16; artwork from his `CodeTracer/Icons/main-nav-icons`;
the colour was first #FFB957 / orange/700, then matched to the arrow the
same day.)

Next, reverse next, continue and reverse continue do the same with the part
that shows where they stop: next's line and continue's dot turn yellow on
hover, press and key focus (Nikolay, 2026-12-16). Lines take the yellow as a
stroke, the dot as a fill.

Before, each icon was a box with an arrow wrapped round it: a hollow box meant
"in", a filled one "out", and each reverse icon was its forward icon turned
upside down. So step in and reverse step out had the same arrow, and so did
step out and reverse step in; at 16px only the box's fill told them apart.

The orange is painted by the stylesheet, not written into the icon: the
markup stays `currentColor`, so a renderer with no stylesheet and no hover
(the terminal, GPUI) draws the resting icon.

```guard
src/frontend/viewmodel/views/debug_control_marks.nim :: StepViewBox = "0 0 15 17"
src/frontend/viewmodel/views/debug_control_marks.nim :: highlighted(StepInTargetPath)
src/frontend/styles/components/button.styl :: stroke: colors-ui-icon-highlight-primary
src/frontend/viewmodel/views/debug_control_marks.nim :: highlighted(NextRulePath)
src/frontend/viewmodel/views/debug_control_marks.nim :: highlightedFill(ContinueDotPath)
src/frontend/styles/components/button.styl :: fill: colors-ui-icon-highlight-primary
```

### D-70: Click areas follow the dense code-editor sizes

Every click target is at least 24 x 24 px. In dense rows and toolbars 20 px is
the floor, and a target smaller than that is allowed only when the whole row it
sits in is the target. Icons keep their Design System artwork (16px; the
chevron inside it is drawn 4 x 8, D-38). Status symbols (error, warning, info)
are drawn about 10 px, and a status dot that is not clicked is at least 6 px.
The Problems list's are the Design System's alert icons in a 14px box (about
12px of drawing, D-38, 2026-12-17), the size the notifications' counts use.
(Nikolay, 2026-12-16, from WCAG 2.2 SC 2.5.8, Apple's macOS minimum of 20 px
and the sizes VS Code and JetBrains use.)

Where a small icon must keep its look, its click area grows without moving
anything: either the element's box grows and a negative margin gives the space
back (the icon is a centred mask of fixed size), or an invisible `::after`
covers the larger area. This applies to:

- the editor scrollbar's marks: drawn 2 x 3, clicked across the ruler's whole
  14px width and 11px tall (the area is clipped to the ruler, so it never
  covers code);
- the Variables expand arrow: 20 x 22 (was 15 x 8);
- the Calltrace expand box: 20 x 25 (was 14 x 25);
- a panel tab's x and pin, and a strip tab's x: 20 x 20 (were 10, 14 and 16);
- the VCS commit arrow: 20 x 24 (was 16 x 16).

Visible changes: the editor margin's error / warning / info symbol is drawn
the size of the Problems list's (~10px, was ~6px) and centred in its lane;
the Calltrace dot of a call with no calls is 6px (was 4px); the Terminal's
Alt Screen / Lines buttons are 20px tall (were 16px); the diff's Expand
buttons are 20px tall (were 19px).

Left as they are: the Flow "show the full value" button (18px, held by the code
line height), the diff's 5px drag edges (the band under them is clickable), and
markers that are never clicked on their own (VCS graph dots, scrollbar marks,
the terminal clock dot).

```guard
src/frontend/ui/shared_editor.nim :: .ct-shared-editor .scrollbar.vertical .ct-overview-tick::after {
src/frontend/styles/components/state.styl :: // D-70: the arrow is drawn 8px but clicked 20x22
src/frontend/styles/components/calltrace.styl :: // D-70: clicked 20px wide, drawn 14px
src/frontend/styles/components/golden_layout.styl :: // D-70: the × is drawn 10px and clicked 20x20.
src/frontend/styles/components/golden_layout.styl :: // D-70: drawn 14px, clicked 20x20
src/frontend/styles/components/auto_hide.styl :: // D-70: drawn 16px, clicked 20x20.
src/frontend/styles/components/vcs.styl :: // D-70: drawn as the 16px chevron, clicked 20x24
src/frontend/styles/components/problems.styl :: width: calc(var(--ct-gutter-pointer-lane, 0.75em) / 1.125)
src/frontend/styles/components/problems.styl :: font-size: 0.8125rem
src/frontend/styles/components/terminal.styl :: (D-70: 20px, the dense floor)
src/frontend/styles/components/unified_diff.styl :: // D-70: 20px tall, the dense floor (was 19px).
```

### D-71: The BUILD pane says the result first, folds what passed, opens what broke

The BUILD pane is drawn from the Figma "BUILD redesign" page (CodeTracer Design
System, 5914:2 for a failed build, 5918:69 while building), chosen by Nikolay
on 2026-12-16 from a study of GitHub Actions, Buildkite, Xcode, Vercel,
JetBrains, Turborepo and Warp.

- **Verdict bar, first line.** A status icon, the result in words ("Build
  failed", "Building…", "Build succeeded", "Build cancelled"), then the counts
  in a caption: errors (error colour), warnings (warning colour), the time and
  the exit code ("3 errors · 21 warnings · 1.1 s · exit code 1"). On the right,
  labelled buttons, not icons: the task picker (the `Ctrl+Shift+B` list), then
  **Jump to first error** (only when the build failed and names an error),
  **Rerun** and **Clear** — every one the Event Log toolbar's Filter and
  Columns button (`ct-button-md-secondary`, 26px, 14px words; Nikolay,
  2026-12-16), Jump included: no action fill. Their corners are the control
  corner (4px), 6px apart (the control gap), the task picker's chevron 6px
  from its name and 8px from its edge; the bar and the step rows keep the
  panel inset, 8px, at both sides. While a build runs, **Stop** is
  the only action, and a 2px line under the bar shows how far it is. History
  stays, as a button, once there is an earlier build. Its list ("Latest
  build", then the earlier builds) opens under the bar with no lines above or
  below it, on the VCS working tree's darker fill (halfway from the panel to
  the canvas).
- **The pane is where a build's result is read, so nothing covers it.** A
  failed build reveals the Build pane only: the first error is highlighted in
  Problems (so `next error` starts there) but Problems is not revealed over
  it — an auto-hide edge shows one pane at a time, and Problems on top hid
  the failed step. A build that succeeds leaves the pane on screen with its
  verdict instead of putting it away two seconds later; it goes when the user
  clicks outside it. (`ui/build.nim` `onBuildCode`; the build before a
  recording still closes when the debugger opens, or its overlay would block
  the editor.)
- **Steps come from the log.** A line `[n/m] Title (detail)` or a CI group
  marker (`::group::Title`, `##[group]Title`) starts a step. Each step is one
  32px row: chevron (D-57), status icon, name, its detail in the code font,
  its time on the right. Lines before the first step are the "Start" step. A
  build that prints no step header is drawn as one log, as before.
- **Fold what passed, open what broke.** Failed steps open by themselves (and
  the first one is scrolled into view, once); the step a running build is in
  is open and streams; every other step is folded until clicked. Steps
  announced by `[n/m]` and not reached are dimmed ("waiting", or "skipped"
  once the build has ended).
- **Warnings in one row.** All warnings are also gathered into one folded row
  at the end ("21 warnings · across 5 files"). The step logs stay complete.
- **Log lines.** Each line has its number in a gutter (CSS, so a copied line
  is the compiler's text alone). An error or warning with a location is drawn
  as its icon, the location as an underlined link to the editor, and the
  message without its "error:" word; the line as written is its tooltip.
  Error rows (and a failed step's row) take a faint red: `alert/error-subtle`
  mixed into the panel at 20% (dark) / 10% (light; at 22% the row's grey
  words fell under 4.5:1) (`mix-ink`, as D-64), as
  the design system has no lighter error tint.
- **Type.** Interface words in Space Grotesk at 300 (the dark theme's limit;
  the buttons keep the shared button's type, as in the Event Log),
  the log, details and times in Space Mono. The auto-scroll toggle is gone: a
  running build follows its output by itself.

```guard
src/frontend/viewmodel/viewmodels/build_output_model.nim :: proc stepHeaderOf*(text: string)
src/frontend/viewmodel/viewmodels/build_output_model.nim :: proc stepOpensByItself*(st: BuildStep): bool =
src/frontend/viewmodel/viewmodels/build_output_model.nim :: st.state in {bssFailed, bssRunning, bssStopped}
src/frontend/viewmodel/viewmodels/build_output_model.nim :: BuildJumpToFirstErrorLabel* = "Jump to first error"
src/frontend/viewmodel/views/isonim_build_view.nim :: let jumpBtn = actionButton(r, "build-jump-btn ct-button-md-secondary",
src/frontend/viewmodel/views/isonim_build_view.nim :: proc foldRowOf[R](r: R; vm: BuildVM; key, iconClass, title, detail,
src/frontend/viewmodel/views/isonim_build_view.nim :: r.setAttribute(result, "data-line", $(index + 1))
src/frontend/styles/components/status_bar.styl :: // D-71: the BUILD pane — "say the result first, fold what passed, open
src/frontend/styles/components/status_bar.styl :: .build-step--failed > .build-step-row
src/frontend/styles/components/status_bar.styl :: content: attr(data-line)
```

### D-72: The Frame Viewer uses the shared pieces

The visual replay Frame Viewer had not been polished. It now takes the shared
pieces, so it looks like the other panels in both themes:

- **Type.** Interface text is Space Grotesk at 300 in dark and 400 in light. Program
  data stays in Space Mono: the player's address, as in the Requests panel, and a
  draw call's GL name and pipeline. "No pixel selected" and a call's place
  ("#0 · GEID 120") are interface text, and "Draw calls" is in sentence case.
- **Fills.** The toolbar, scrubber and side panel sit on the panel's fill, split by
  `border/secondary` lines. Before, they used `surface/primary/tertiary`, the
  selected-row grey, so a selected draw call hardly showed. The frame sits on the
  window frame's colour, `surface/base/canvas` (D-46), and no hex colour is left.
- **Controls.** Previous and next frame are Design System chevron buttons (D-38,
  D-57) in the shared button look, 24px square (D-70). They were typed `<` and `>`.
- **Connection.** The state is the Design System badge, subtle (D-73): green when
  connected and amber otherwise, in sentence case. Before, it was small uppercase
  text on a hand-mixed fill.
- **Scrubber.** It uses the review loop slider's look: a 3px track, the played part
  in `editor/action/primary` and a small rounded handle. It is never filled like a
  text field (D-43 does not apply to it).
- **Draw calls.** No lines between rows. The shared row hover (D-64) and the
  stronger selected fill are a row's only states.

The player's address stays plain text, not a text field, because it cannot be
edited. When it is cut off, its tooltip shows the whole address. (Nikolay,
2026-12-16.)

```guard
src/frontend/styles/components/frame_viewer.styl :: font-weight: by-mode(300, 400)
src/frontend/styles/components/frame_viewer.styl :: button-icon(ICON_CHEVRON_LEFT)
src/frontend/styles/components/frame_viewer.styl :: button-icon(ICON_CHEVRON_RIGHT)
src/frontend/styles/components/frame_viewer.styl :: ds-badge-type('success')
src/frontend/styles/components/frame_viewer.styl :: background: colors-ui-surface-base-canvas
src/frontend/styles/components/frame_viewer.styl :: background: transparent !important
src/frontend/styles/components/code_font.styl :: .frame-viewer-player-url
```

### D-73: The Video Player uses the shared pieces; one badge for every panel

The visual replay Video Player had not been polished. Its look was ~760 lines of
CSS with fixed dark colours, injected by the view at run time. Its light-theme
overrides only switched on under a test hook, so in the real light theme its bars
stayed dark. All of it now lives in `video_player.styl` on the `mapped` tokens, so
both themes draw it in their own colours:

- **Type.** Interface text is Space Grotesk at 300 in dark and 400 in light, in
  sentence case ("History", "Live", "Fine", "Precision"), never under 10px.
  Frame numbers and sizes are interface text with tabular figures. Program data
  stays in Space Mono: the loupe's coordinates and RGBA, the selected pixel.
- **Buttons.** Every button has the shared look (D-41) and is a 24px target
  (D-70). Icons are Design System masks: play / pause, jump to start / end,
  rewind / fast forward, the step chevrons (they were typed "d‹", "f›"), the
  pixel picker, the Inspect and Pan tools, fit and zoom out / in. A tool or zoom
  that is on shows the shared active line (D-66). The draw-call and frame
  steppers carry the words "Draw call" and "Frame".
- **Zoom.** One zoom level sits between − and +. It is a button: a click sets
  100%, and it shows the active line while at 100%. There was a separate
  "100%" button, which showed the same number twice. It is always a
  percentage: in Fit it shows the scale the fit gives ("46%"), never the
  word "Fit", which is the button's. (Nikolay, 2026-12-16.)
- **Pixel picker loupe.** The magnified pixels fill the circle: 15×15 at 8×
  (11×11 left a black band inside the ring). Coordinates and colour sit in
  one raised box centred under the circle. The loupe sits above-right of the
  pointer and moves left, down or up to stay inside the panel, never over the
  pointer (as D-63 does for menus). Its canvas was drawn at the browser's
  default 300x150 and squeezed into the circle, so the picture came out
  narrow, tall and off-centre. (Nikolay, 2026-12-16.)
- **Badges.** The mode (History / Live) and the speed ("Paused", "▶ 2×") are the
  Design System badge, subtle: Live is green and playing is blue. The mode
  badge shows only while a live program is attached; a finished recording is
  all history, and there the badge read as a button that did nothing.
  (Nikolay, 2026-12-16.)
- **Sliders.** The three timeline sliders use the shared slider: a 3px
  `border/primary` rail, the played part in `editor/action/primary` and a
  10x16 handle, as the Frame Viewer's does.
- **Fills.** The bars sit on the panel's fill, split by `border/secondary` lines.
  The video sits on `surface/base/canvas` (D-46), as the Frame Viewer's picture
  does. "Starting player…" and the error are raised boxes (D-61). The error has
  the error outline and the Design System alert icon. The loupe's ring stays
  white (D-40).
- **Motion.** The buffering dot fades in and out instead of pulsing a shadow.
  It and the start-up spinner stand still under reduced motion.
- **Tabs.** Visual replay stacks no longer hide the pin and × of tabs at the
  back. They rest at 40 % like every other panel's.

**One badge.** The Design System badge (Figma "♦️ Badge", set 4137:55, emphasis
subtle) is now one shared style, `ds-badge()` with `ds-badge-type()` in
`shared_widgets.styl`. It is 20px high, with 4px corners, 2px 6px inside, a 1px
outline in the type's border colour on `surface/primary/tertiary`, and a 6px dot
and 10px label in the type's text colour. The Frame Viewer's connection badge
uses it too: it had pill corners and no fill. A new badge takes `ds-badge()`.
(Nikolay, 2026-12-16.)

```guard
src/frontend/styles/components/shared_widgets.styl :: ds-badge(dot = '&::before')
src/frontend/styles/components/shared_widgets.styl :: background: colors-ui-surface-primary-tertiary
src/frontend/styles/components/shared_widgets.styl :: SLIDER_FILL_COLOR = colors-editor-action-primary
src/frontend/styles/components/video_player.styl :: ds-badge('.ct-vp-mode-dot')
src/frontend/styles/components/video_player.styl :: vp-icon-button(ICON_PLAY)
src/frontend/styles/components/video_player.styl :: vp-icon-button(ICON_PICKER)
src/frontend/viewmodel/views/isonim_video_player_view.nim :: "ct-vp-spatial-btn ct-vp-spatial-100 ct-vp-spatial-readout is-active"
src/frontend/styles/components/video_player.styl :: font-weight: by-mode(300, 400)
src/frontend/styles/components/video_player.styl :: background: colors-ui-surface-base-canvas
src/frontend/styles/components/video_player.styl :: animation: none
src/frontend/viewmodel/views/isonim_video_player_view.nim :: if (loupe.width !== canvasSize) loupe.width = canvasSize;
src/frontend/viewmodel/views/isonim_video_player_view.nim :: top = cy - LoupeCursorGap - LoupeBoxHeight
src/frontend/viewmodel/views/isonim_video_player_view.nim :: display = modeBadgeDisplay(vm),
src/frontend/styles/components/frame_viewer.styl :: ds-badge()
```

### D-74: The Shader Debugger reads as the editor

The visual replay Shader Debugger had not been polished. Its look was ~330 lines
of CSS with fixed dark colours (Dracula hex for the code, an indigo current
line), injected by the view at run time, so the light theme kept a dark pane.
All of it now lives in `shader_debug.styl` on the `mapped` tokens:

- **Bars.** The title bar and the step bar sit on the panel's fill, 40px high,
  8px from the sides, split by `border/secondary` lines, as the Video Player's
  (D-73). Interface text is Space Grotesk at 300 in dark and 400 in light; the
  pixel and step numbers have tabular figures. The stage ("fragment / main")
  is program data, in Space Mono.
- **Buttons.** First, Back, Step and Last are 24px icon buttons in the shared
  look (D-41, D-70) with the Video Player's icons: to start, the chevrons, to
  end. Each has a tooltip ("First step", "Step back", "Step forward", "Last
  step"); the word stays in the button for screen readers. They were text
  buttons.
- **Source.** It reads as the editor: 24px lines, the editor's resting line
  numbers (`line-number-type()` at LINE_NUMBER_OPACITY) and its syntax
  tokens. The current step is the editor's execution line: the
  `execution-line` band, the yellow arrow and a full-strength number, as the
  Variables panel's code line draws it. A long line is never cut short; the
  source scrolls sideways.
- **Inspector.** Instruction, Variables and Registers are one section look,
  16px apart, with sentence-case titles (they were 8.5–9px capitals). Rows
  take the Variables panel's colours: the name in `syntax/plain`, the type in
  `body-subtle`, the value in `syntax/number`, never under 12px.

```guard
src/frontend/styles/components/shader_debug.styl :: font-weight: by-mode(300, 400)
src/frontend/styles/components/shader_debug.styl :: sd-icon-button(ICON_TO_START)
src/frontend/styles/components/shader_debug.styl :: background-color: editor-theme-execution-line
src/frontend/styles/components/shader_debug.styl :: editor-execution-pointer()
src/frontend/styles/components/shader_debug.styl :: color: colors-editor-syntax-keyword
```

### D-75: Pixel History sits beside the Shader Debugger

The visual replay Pixel History now matches its neighbours, the Shader
Debugger (D-74) and the Video Player (D-73). Its words are unchanged; the
terminal and native panes print the same ones.

- **Title bar.** The Shader Debugger's: 40px on the panel's fill, 8px from the
  sides, a `border/secondary` line. The title is in the label colour at the
  body weight (it was bold on `surface/primary/tertiary`, the selected-row
  grey); the pixel is interface text in `body-subtle` with tabular figures.
- **Result.** A draw call's result is the Design System badge, subtle (D-73):
  green "Passed", red "Failed: …". It was plain text.
- **Colours.** Pre, Shader and Post wrap onto more lines when the pane is
  narrow; a value is never cut short (the shader colour lost its alpha).
  The words are interface text, the RGBA is Space Mono. Swatches are 12px
  with 2px corners and a `border/primary` outline, so a colour close to the
  panel's still shows.
- **Tests.** Depth, Stencil, Blend and Cull are spaced 12px apart, and a
  failed test is in the error colour. They ran together in one string.
- **Rows.** The shared hover (D-64) and the selected fill, split by
  `border/secondary` lines, 8px inside, square (the app-wide button corners
  are undone). The fixed 84px minimum height is gone.

```guard
src/frontend/styles/components/pixel_history.styl :: font-weight: by-mode(300, 400)
src/frontend/styles/components/pixel_history.styl :: ds-badge-type('success')
src/frontend/styles/components/pixel_history.styl :: ds-badge-type('error')
src/frontend/styles/components/pixel_history.styl :: flex-wrap: wrap
src/frontend/viewmodel/views/isonim_pixel_history_view.nim :: "pixel-history-test failed"
```

### D-76: The Terminal Output's timeline uses the Video Player's pieces

The Terminal Output's timeline (the two rows under the terminal) had not been
polished. It was drawn by CSS the view put in at run time, in fixed dark
colours, so the light theme kept a dark timeline, and in the light theme the
line view's dark text sat on a dark background. It now takes the pieces of the
Video Player's timeline (D-73), so the two read as one family:

- **Rows and buttons.** Two 32px rows. Buttons are 24px with the shared look
  (`dock-button`, now shared by both panels), and the active line (D-66) shows
  when a tool is on (Raw, the cell picker).
- **Icons.** Design System icons replace the hand-drawn ones: the same picker
  and zoom-area icons as the Video Player, chevrons for one-write steps, and
  `layout1` / `text-formatting-left-align` / `arrows-data-transfer-horizontal`
  for the Alt Screen, Lines and Raw buttons.
- **Live / Replay.** Sentence case ("Live", "Replay", was "LIVE", "REPLAY").
  The clock and write count use tabular figures, in Space Grotesk. The button
  stays one width, so the slider next to it never changes length. It turns
  green while live, and its dot pulses its opacity only; the dot stands still
  under reduced motion.
- **Views.** Alt Screen | Lines is the shared segmented control, with 20px
  tabs (D-70).
- **Sliders.** All three use the shared slider (rail, fill, handle), as the
  Video Player's do. Hot-reload marks use the warning colour; the live edge
  uses the success colour.
- **Type.** Interface text is 12px Space Grotesk at the body weight (it was
  9.5–11px, partly mono).
- **Panel.** The line view sits on the editor's paper colour: unchanged in
  dark, light in the light theme. The full-screen terminal view keeps its own
  terminal colours in both themes. (D-77 later put the whole pane, line view
  included, on the panel fill.)

The raw byte pills shown inside the whole-recording slider when Raw is on are
still drawn by the view's own CSS.

```guard
src/frontend/styles/components/shared_widgets.styl :: dock-button()
src/frontend/styles/components/terminal.styl :: dock-icon-button(ICON_PICKER)
src/frontend/styles/components/terminal.styl :: segmented-tabs()
src/frontend/styles/components/terminal.styl :: animation: none
src/frontend/viewmodel/views/isonim_terminal_output_view.nim :: if isLive: "Live" else: "Replay"
```

### D-77: The Terminal Output is one surface, and its timeline says what it means

D-76 polished the Terminal Output's timeline. The rest of the pane still had
~200 lines of CSS with fixed dark colours, injected by the view at run time
(the full-screen view on #161616, the raw byte pills with indigo glows), and the
Raw view's toolbar wrote its colours inline. All of it now lives in
`terminal.styl` on the `mapped` tokens:

- **One surface.** The output, the full-screen view and the timeline dock all
  sit on the panel's fill, split only by the dock's line, as the Event Log
  beside it. The output was on the editor's darker paper above a grey dock.
  The output text is Space Mono at the editor's 14px on 24px lines, 8px from
  the edge. Output not yet printed at the current point is the body colour at
  60 % (dark) / 70 % (light), coloured words included; before, dark painted
  it white at 50 %. 50 % dark and 60 % light fell under the 4.5:1 floor
  (4.47:1, 3.95:1); 60 % / 70 % give 5.8:1 / 5.3:1, as the empty-panel
  messages (D-78).
- **Screen | Lines.** The views are words in the shared segmented control, and
  both are always shown. Screen is greyed, with a tooltip, when the recording
  never switched to the full screen. Before, the Screen tab was hidden, which
  left a lone pressed lines icon that read as a toggle doing nothing.
- **Live / Replay.** The button is as wide as its words ("● Replay 00:02.0
  3/4"); it was 188px whatever it held. "Live" and "Replay" share one width,
  and the count keeps the width of its longest form, so the slider beside it
  does not move.
- **The fine row.** The window's first and last write show only when they
  differ; with one write or none they read "0 … 0". The window's width is in
  words, "3 writes" (was "3w"). A recording with no writes (its output came
  as plain text, as a Ruby program's) has nothing to move through: the
  whole-recording slider gives way to a note, "No terminal timeline in this
  recording. The output follows the program as you step.", and the second
  row rests greyed, every part alike (no coloured fill on the Precision
  slider, no green live-edge dot). Before, the sliders sat at 00:00.0
  looking ready while the output followed the debugger.
- **Raw.** The byte pills take the editor's syntax colours by kind (CSI keyword,
  SGR number, OSC function, control string, Kitty type, Sixel parameter,
  invalid error), outlined and faintly filled, so both themes draw them
  legibly. The write on screen has the slider's colour around it, no glow. The
  Raw view's All / stdout / stderr is the shared segmented control and Hex /
  ASCII a shared button with the active line. Screen marks take the status
  tokens: clear warning, entering the full screen information, leaving it
  success.

Not changed: a program's own terminal colours are one fixed palette shared by
every front-end and the BUILD pane (`AnsiPalette16`), drawn for a dark ground.
On the light theme, bright yellow and cyan are faint (fixed for the light
theme by D-79).

```guard
src/frontend/styles/components/terminal.styl :: background: colors-ui-surface-base-panel
src/frontend/styles/components/terminal.styl :: > pre.terminal-lines
src/frontend/styles/components/terminal.styl :: raw-kind(colors-editor-syntax-keyword)
src/frontend/styles/components/terminal.styl :: &[data-kind="alt-enter"]
src/frontend/viewmodel/views/isonim_terminal_output_view.nim :: r.appendChild(screenButton, r.createTextNode("Screen"))
src/frontend/viewmodel/views/isonim_terminal_output_view.nim :: $span & (if span == 1: " write" else: " writes")
src/frontend/viewmodel/views/isonim_terminal_output_view.nim :: el(r, "span", "ct-term-empty-note")
```

### D-78: Every empty panel's message looks the same, centred in the panel

When a panel has nothing to show, its message is the UI font, 14px, upright,
at the body weight (300 dark, 400 light, as typography.md sets for running
interface text), in the body text colour at 60% opacity in the dark theme
and 70% in the light one (at 60% the light theme's message came to 3.95:1
against the panel, under WCAG AA's 4.5:1; 70% is 5.3:1, near the dark
theme's 5.8:1), centred across and down the panel,
with the empty-state side gap. There is one rule for it, in
`empty_states.styl`; a panel adds its message's class there and does not set
its own font, size, style or colour. Where a panel's stylesheet styles the
message under its own class (which would outrank the shared rule), the shared
file repeats that selector so the shared look still wins.
(Nikolay, 2026-12-17.)

Three panels had their own look and now take the shared one:

- REPL: "not supported for this trace" and "disabled" were italic, full size
  and full strength. The "disabled" message keeps its line breaks, because it
  is numbered steps. Both were also reworded (Nikolay, 2026-12-17): "The Repl
  Component is not supported for Db based traces 'Ruby'" is now "The REPL
  isn't available for Ruby traces." ("for this trace." with no language
  name), and "The Repl Component is disabled with the current configuration.
  *If you want to enable it please:" is now "The REPL is turned off in the
  current configuration. To turn it on:", with the same two steps.
- Test Results: "No tests found in this project." sat at the top left, small.
- Constraints: the line saying why there are no counts sat at the top left,
  small.

Ten of them inherited weight 400 in the dark theme too, so they read heavier
than Shader Debug's and Pixel History's, which already used the body weight
(Nikolay, 2026-12-17).

And four had drifted in size or colour: Trace Log's "No trace results" was
13px; Pixel History, Shader Debug and Video Player used a greyer text colour,
and the Agent Workspace a label colour, which the 60% made darker than every
other panel's message.

A panel with a title, search or header row keeps it at the top; the message
centres in the rest of the panel.

Five messages sat at the top of their panel instead of in the middle, and are
centred now (Nikolay, 2026-12-17): Shader Debug and Pixel History (the message
was in a slot only as tall as its text), Breakpoints and BUILD (the empty list
or output area took the spare height, and the message's `display` is written
inline, so it is centred with `align-content`), and Disassembly (its slot did
not grow). BUILD's "No build has run." was also 13px in the label colour.

Requests showed only its column headings while it had no row. It now says
"No requests recorded." or, when the filters hide every request, "No request
matches the filters." (the words are the ViewModel's, `RequestsEmptyText` /
`RequestsNoMatchText`).

Left as they are: lines inside a list next to real rows (VCS "no files", the
Request panel's "No data available for this tab."), the "Loading calls…"
placeholder in Call Trace, and the No Source "Whoops!" page.

Checking the light theme for other text under AA's 4.5:1 found three, now
fixed in the light theme only (Nikolay, 2026-12-17):

- Panel tabs at the back of their group were in the disabled grey, 3.08:1;
  they take the label-subtle tier, 4.80:1. A back tab is clickable, so it
  is not disabled text.
- The status bar's text was label-subtle, 4.30:1; it takes the caption tier,
  5.41:1.
- The Problems panel's error and warning counts were at 80% strength, 3.31:1
  and 3.39:1; they are full strength now, and the error count is one red
  darker (error-800), 5.19:1 and 4.56:1.
- Call Trace's argument values (green) and return values (blue) were 4.33:1
  and 4.46:1; each is one shade darker now (green-800, blue-700), 6.15:1 and
  5.78:1.
- Terminal Output: a coloured word not printed yet at the current point was
  its terminal colour dimmed, 2.55:1 (yellow) and 2.65:1 (green). It now
  shows in the dimmed body colour, as the rest of the not-printed output
  (5.3:1, D-77), and takes its colour once printed.

The dark theme's not-printed Terminal output failed the same way, and takes
the same fix (Nikolay, 2026-12-17): the body text dims to 60 % (was 50 %,
4.47:1; now about 5.8:1), and coloured words (green 2.4:1, yellow 2.88:1)
show in that dimmed body colour until printed.

The Instructions (low-level code) panel's quiet text failed it too, in both
themes (Nikolay, 2026-12-29, part123): the `<no instructions>` placeholder,
generated-C bookkeeping calls and a disassembly line's trailing note were
their syntax colour at 52 % opacity (placeholder 1.8:1 dark / 2.1:1 light,
keywords and numbers 2.7:1, the best 4.7:1). Quiet text now takes the
caption grey at full strength (7.1:1 dark, 6.0:1 light), as the
`<no step id>` placeholder beside it and the TUI and GPUI panes already did.

```guard
src/frontend/styles/components/low_level_code.styl :: .ll-tok.ll-tok-muted
src/frontend/styles/components/low_level_code.styl :: color: colors-ui-text-primary-caption
```

**Standing rule, now checked (Nikolay, 2026-12-19).** Every panel's empty
message sits in the middle of the panel: centred across, and centred down the
space the panel's header rows (toolbar, search, column headings) leave above
any footer. It also takes the shared look above. This holds for every panel,
including new ones and panels that are rebuilt. A panel's message goes in
`empty_states.styl` and nowhere else, and is checked with the panel open and
empty.

It was a written rule only, and six panels still showed their message at the
top (found 2026-12-19 from a screenshot of the Event Log):

- Event Log: rebuilt on its own scroller (HSF-D6), it pinned the message 2em
  from the top, and the DataTables centring above no longer reached it. The
  message now covers the list under the column headings and centres in it.
- Agent Workspace: the message's slot was only as tall as the text.
- Verification: the pane and the counterexample were only as tall as their
  text, so the note and "No counterexample is open." sat under "not run".
- Cell History: never in the shared rule (12px, a raw grey); its empty list
  took the spare height.
- Sequence Diagram: the message is drawn inside the diagram's scrolling area,
  in a slot one row tall, under the participant header (and was 12px in the
  label colour).
- Extensions: never in the shared rule; both columns (the list, and the
  detail of the chosen extension) now centre their own message.

CI had the same gap ("No CI runs match the current filter.", and a CI log
tab's "Virtual log closed.") and takes the rule too.

Two checks keep it:

- `ci/test/ui-design-decisions.py` (source, seconds): every empty-message
  class a panel's view gives an element (`*-empty`, `*-empty-overlay`,
  `*-empty-state`, `*-absence`, `*-no-repo-message`, `empty-overlay`) is named
  in `empty_states.styl`, or is in `EMPTY_MESSAGE_EXEMPT` with its reason:
  Agent Harbor's own views, the command palette's drop-down, lines inside a
  dialog's or pop-over's list, Test Results' note under its headline, and the
  Chronology view, which no panel mounts.
- `src/tests/gui/tests/empty-states/empty-state-centring-guard.spec.ts`
  (browser, with the built stylesheet, both themes, in
  `just test-css-contrast-guards`): lays out each fixed panel's empty markup,
  as its view emits it, and measures that the message's text is within 6px of
  the centre of its space. It also puts each panel's old layout back and
  checks that it is reported.

To check a panel by hand, open it on a trace where it has nothing to show (the
all-variables test trace has no events, so the Event Log, after a search that
matches nothing, is empty).

**One message, not two (Nikolay, 2026-12-27, part89).** An empty panel says
its one thing once, in the middle. No headline, title bar or "nothing
selected" line sits at the top left above the centred message, whether it
says the same thing ("no tests found" over "No tests found in this
project.") or something else ("No cell selected" over "Click a terminal
cell"). Controls in the header row stay where they are (Test Results' ▶,
CI's refresh); only the words go. The line comes back as soon as the panel
has something to show. Found and changed:

- Test Results: the headline's last arm, "no tests found", is not drawn; the
  centred "No tests found in this project." shows only in that case, so it no
  longer sits under "running…" or "run failed, no tests ran". The words stay
  in the ViewModel (`NoTestsHeadline`) for the terminal and GPUI panes, as
  Test-Results-Pane §2 lists them.
- Constraints: "unavailable" and "no circuit" are not drawn while there is no
  function to list. "no circuit" had no centred line at all; it now says "No
  circuit to measure." in the middle.
- CI: "No CI runs" is not drawn over the empty list, and the list's message
  no longer blames the filter when there is no run at all ("No CI runs
  yet."; "No CI runs match the current filter." only when runs exist). Signed
  out, "Sign in required (mcl auth login)" is not drawn above the sign-in
  card, which says it with the command.
- Cell History: the header bar ("No cell selected" and its line) is not drawn
  until a cell is picked.
- Pixel History and Shader Debugger: the title bar ("Pixel History · No pixel
  selected", "Shader Debugger · No shader context") is not drawn while the
  centred hint shows.
- Frame Viewer's side panel: "No pixel selected" is not drawn above "No draw
  calls".
- Value origin, a refused question: the refusal ("No value origin: that cell
  write is no longer listed") was a line at the top left under the
  breadcrumbs; it is the pane's message now, centred under them, with the
  shared look.

`ci/test/panel-spacing.cjs` now treats a `*-absence` class as an empty
message too (the class list above already did), and the centring guard
checks the Value origin refusal.

```guard
src/frontend/styles/components/empty_states.styl :: .agent-workspace-container > div:has(> .agent-workspace-empty)
src/frontend/viewmodel/views/isonim_test_results_view.nim :: let noTests = rows.len == 0 and vm.headline.val == NoTestsHeadline
src/frontend/viewmodel/views/isonim_constraints_view.nim :: if not empty:
src/frontend/viewmodel/views/isonim_ci_panel_view.nim :: let words = if saidBelow: "" else: vm.headline.val
src/frontend/viewmodel/views/isonim_cell_history_view.nim :: r.setStyle(header, "display", displayIf(vm.selectedCell.val.isSome))
src/frontend/viewmodel/views/isonim_pixel_history_view.nim :: tdiv(class = "pixel-history-header", display = displayIf(not showsEmptyHint(vm))):
src/frontend/viewmodel/views/isonim_shader_debug_view.nim :: tdiv(class = "shader-debug-header", display = displayIf(not showsEmptyHint(vm))):
src/frontend/viewmodel/views/isonim_frame_viewer_view.nim :: display = displayIf(vm.selectedPixel.val.isSome)):
src/frontend/styles/components/empty_states.styl :: #ct-origin-chain-side-panel section > .ct-origin-refusal
src/frontend/styles/components/empty_states.styl :: .ct-verification-pane:has(.ct-counterexample-closed)
src/frontend/styles/components/empty_states.styl :: .isonim-cell-history.cell-history-component > .cell-history-empty
src/frontend/styles/components/empty_states.styl :: .ct-seq-viewport > .ct-seq-spacer:has(.ct-seq-empty)
src/frontend/styles/components/empty_states.styl :: .ct-extensions-page .ct-ext-body .ct-ext-empty
src/frontend/styles/components/empty_states.styl :: .ci-panel > .ci-empty-state:not(.hidden),
src/frontend/styles/components/event_log.styl :: top: 1.75rem
ci/test/ui-design-decisions.py :: def unstyled_empty_messages(
justfile :: tests/empty-states/empty-state-centring-guard.spec.ts
src/frontend/styles/components/empty_states.styl :: .repl-msg-wrapper,
src/frontend/styles/components/empty_states.styl :: .test-results-empty:not(.hidden),
src/frontend/styles/components/repl.styl :: empty_states.styl (D-78).
src/frontend/styles/components/empty_states.styl :: .traceLog .trace-log-empty,
src/frontend/styles/components/empty_states.styl :: .pixel-history-component .pixel-history-empty,
src/frontend/styles/components/empty_states.styl :: .shader-debug-component > div:has(> .shader-debug-empty),
src/frontend/styles/components/empty_states.styl :: .point-list-component > .point-list-empty,
src/frontend/styles/components/empty_states.styl :: .build-panel > .build-empty
src/frontend/viewmodel/views/isonim_request_panel_view.nim :: tdiv(ref = emptyNode, class = "request-panel-empty hidden"):
src/frontend/styles/components/empty_states.styl :: font-weight: by-mode(300, 400)
src/frontend/styles/components/empty_states.styl :: opacity: by-mode(0.6, 0.7)
src/frontend/styles/components/golden_layout.styl :: color: by-mode(colors-ui-text-primary-disabled, colors-ui-text-primary-label-subtle) !important
src/frontend/styles/components/status_bar.styl :: color: by-mode(colors-ui-text-primary-label-subtle, colors-ui-text-primary-caption)
src/frontend/styles/components/problems.styl :: color: by-mode(#f85149, colors-error-800)
src/frontend/styles/default_white_theme.styl :: CALLTRACE_ARGS_COLOR = colors-green-800
src/frontend/styles/default_white_theme.styl :: CALLTRACE_RETURN_COLOR = colors-blue-700
src/frontend/styles/components/terminal.styl :: .future [class*="ansi-fg-"]
src/frontend/styles/components/terminal.styl :: opacity: by-mode(0.6, 0.7)
```

### D-80: Dialogs: 16px corners; the plugin dialog is a design-system dialog, in plain words

The plugins' dialog (the recovery chord's box, a plugin's grant screen, the
plugin log, the plugins' status) is one `<dialog class="plugin-dialog">`. It
had no stylesheet, so it drew the browser's own dialog: a white box with a
thick black border in both themes, the browser's grey buttons (against D-41),
and the terminal's text. Now (Nikolay, 2026-12-17):

- **Look.** `plugin_dialog.styl`, after the app's other dialog
  (`file_conflict_dialog.styl`): panel surface, `border/secondary`, 4px
  corners, 20px padding, 35rem wide, a dimmed backdrop (black at 42%).
  Title 16px (weight 300 dark, 500 light), text 14px at the body weight. The
  design system has no dialog component yet; this is the one to copy.
- **Buttons.** The shared `ct-button-md-*`, right-aligned at the foot, at least
  24px below the content, 6px apart. The dialog's main action is primary
  (Allow on a grant screen), every other secondary; with no main action,
  Close is primary. The primary button takes the focus on opening, so Enter
  never runs a destructive action by accident. Except Keyboard shortcuts
  (D-138, Nikolay 2026-12-29: "there are 2 close buttons, why?"): a
  reference to read with nothing to confirm, it has no foot; its × and
  Escape close it.
- **Recovery words.** On the desktop the recovery dialog writes its own text:
  title "Keyboard taken back from a plugin" (or "from plugins"), a sentence
  saying what happened and what to do, one row per plugin with
  "Disable for this session" and "Disable", the note "Pressing Esc three times
  in a row always takes the keyboard back.", then "Disable all plugins for this
  session" and Close. The terminal keeps its text with the `:plugins` verbs to
  type (`plugin_processes.nim`); the desktop's buttons are those verbs, so its
  text does not repeat them.
- **Nothing to recover, no dialog.** When three Escapes find no plugin holding
  the keyboard, no dialog opens; the status bar says "No plugin was holding
  the keyboard." for a few seconds.
- **Closing tells the supervisor.** However the recovery dialog closes (a
  button or Escape), the supervisor is told, so the next three Escapes open it
  again. Closing it with Escape used to leave it marked open, and the next
  chord then opened nothing.
- **One-line answers stay.** `control`'s one-line answers ("disabled
  ct-lens.jump for this session") are kept by the window for a few seconds.
  They were written into the session's state, which the main process replaced
  at once, so they never showed.

- **Every dialog window has 16px corners** (Nikolay, 2026-12-17): the plugin
  dialog, "File changed on disk", the breakpoint condition, Live edit (HCR),
  Report a problem, Keyboard shortcuts and About. One value, `DIALOG_RADIUS`
  in `button.styl` (the design system has no 16px radius token; its scale
  goes 14, 18); About, still styled inline in Nim, writes 16px (Keyboard
  shortcuts has its stylesheet since D-138). Not dialog
  windows, so not changed: the editor's Find box, the Agent Harbor composer
  sheet (a dropdown surface) and the small separate windows.
- **A dialog window's × is the panel tab's ×** (Nikolay, 2026-12-17): the
  bare icon in the tab icon colour (`icon/primary/subtle`), and on hover or
  keyboard focus the icon gains contrast (`icon/primary/subtle-hover`, as
  D-65), with no fill. Report a problem's × had the panel × hover fill
  (D-54), which in light is the very colour of its background, so it showed
  no hover. Class `ct-dialog-close` beside `ct-panel-close`. The × inside a
  panel's content keeps D-54.
- **A primary button keeps its light label under keyboard focus.** The
  generic `button:focus-visible` rule gave every focused button the body ink,
  which in light is dark: a focused primary button ("Close", focused when the
  dialog opens) read 2.44:1 on brand/600, under AA's 4.5:1. Its own focus rule
  keeps the on-action ink, 5.82:1, as its hover rule already did.
- **The primary fill is brand/600 in both themes** (Nikolay, 2026-12-17).
  Dark used brand/500 (#6366f1), on which the near-white label read 4.03:1,
  under AA's 4.5:1; on brand/600 (#4f46e5) it reads 5.67:1, and hover
  (brand/700) 7.12:1. The change is in the design system's
  `surface/action/primary` token (Figma and `mapped.json`), so everything that
  uses the primary fill in Dark moves with it: primary buttons, switch tracks,
  the selected session tab, the selected VCS commit, the Requests panel and
  Agent Harbor's primary items. Light already used brand/600.

Not changed yet: the grant screen's, the log's and the status's own words and
their upper-case titles ("GRANT ct-lens.jump?"), which come from the host.

```guard
src/frontend/styles/codetracer.styl :: @import "components/plugin_dialog"
src/frontend/styles/components/plugin_dialog.styl :: background: colors-ui-surface-base-panel
src/frontend/styles/components/plugin_dialog.styl :: background: alpha(colors-base-black, 0.42)
src/frontend/styles/components/plugin_dialog.styl :: margin-top: 1.5rem
src/frontend/ui/plugin_panes.nim :: if primary: "ct-button-md-primary" else: "ct-button-md-secondary")
src/frontend/ui/plugin_panes.nim :: if primary: b.setAttr("autofocus", "")
src/frontend/ui/plugin_panes.nim :: sayOnStatusLine("No plugin was holding the keyboard.")
src/frontend/ui/plugin_panes.nim :: if $d.dialogKind == RecoveryDialogKind: send("close-recovery"))
src/frontend/ui/plugin_panes.nim :: "Pressing Esc three times in a row always takes the keyboard back."
src/frontend/styles/components/button.styl :: DIALOG_RADIUS = 1rem
src/frontend/styles/components/button.styl :: .ct-panel-close.ct-dialog-close
src/frontend/styles/components/button.styl :: --ct-icon-color: colors-ui-icon-primary-subtle-hover
src/frontend/viewmodel/views/isonim_status_view.nim :: ct-panel-close ct-report-close ct-dialog-close
src/frontend/styles/components/plugin_dialog.styl :: border-radius: DIALOG_RADIUS
src/frontend/styles/components/file_conflict_dialog.styl :: border-radius DIALOG_RADIUS
src/frontend/styles/components/text_editor.styl :: border-radius: DIALOG_RADIUS
src/frontend/styles/components/hcr_live_edit_panel.styl :: border-radius DIALOG_RADIUS
src/frontend/styles/components/status_bar.styl :: border-radius: DIALOG_RADIUS
src/frontend/styles/components/shortcut_dialog.styl :: border-radius: DIALOG_RADIUS
src/frontend/ui/about_dialog.nim :: border-radius: 16px;
src/frontend/styles/components/button.styl :: color: by-mode(colors-ui-text-primary-body, colors-ui-text-on-action-primary)
src/frontend/styles/generated/mapped.styl :: colors-ui-surface-action-primary = colors-brand-600
```

### D-81: The user picks the code font from View > Fonts

View > Fonts offers eight faces for code and program data: Space Mono (the
default, and the brand's code face), then Fira Code, Silka Mono, Commit Mono,
Cascadia Code, Victor Mono, SF Mono and Recursive Mono, in the order Nikolay
asked for them (2026-12-17). The face in use carries the tick. The choice
holds for the whole window (every editor, the diffs, the Call Trace,
Variables, Event Log, Terminal Output and every other code surface) and is
remembered for the next start.

Only the code face changes. Interface text stays Space Grotesk, and the font
rule is unchanged: code and program data take the code face, everything else
the interface face.

- One list, `viewmodel/viewmodels/code_font_setting.nim`, names the choices;
  the menu, the actions (`aCodeFont0`..`aCodeFont7`) and their operations
  (`view.code-font-0`..`7`, also in the command palette) come from it.
- Stylesheets follow one custom property: `FONT_CODE` starts with
  `var(--ct-code-font, "SpaceMono")` (`font_stacks.styl`), and
  `ui/code_font.nim` sets that property on the root element. A rule names the
  code face as `FONT_CODE` or `FONT_CODE_FACE`, never "SpaceMono" itself, or
  it will not follow the choice. Every stack ends in Space Mono, so a face the
  machine cannot show draws as the default.
- Editors measure the face they are given, so they are told once the new face
  has loaded: the panes' editors and every other live shared editor (the
  Unified Diff's included).
- Fira Code, Commit Mono, Cascadia Code, Victor Mono and Recursive Mono (its
  "Rec Mono Linear" code cut) ship in `src/public/resources/fonts/<name>/`
  under the SIL Open Font License, with each licence beside them. They load
  only when picked. SF Mono is Apple's: on a Mac the app uses the copy inside
  Terminal.app; elsewhere it falls back to Space Mono. Silka Mono is a
  commercial font: it shows only where it is installed.

```guard
src/frontend/viewmodel/viewmodels/product_menu.nim :: sep(codeFontFolder()),
src/frontend/viewmodel/viewmodels/code_font_setting.nim :: CodeFontMenuLabel* = "Fonts"
src/frontend/styles/components/font_stacks.styl :: FONT_CODE_FACE = var(--ct-code-font, "SpaceMono")
src/frontend/styles/components/font_stacks.styl :: FONT_CODE = FONT_CODE_FACE, FONT_CODE_FALLBACK
src/frontend/ui/code_font.nim :: document.documentElement.style.setProperty('--ct-code-font', s);
src/frontend/utils.nim :: cstring(currentCodeFontEditorFamily())
src/frontend/ui_js.nim :: ed.setFont(ed.fontSize, face)
```

### D-79: A program's terminal colours read on the light theme

A recorded program's coloured output (Terminal Output, Shell, BUILD) is drawn in
the desktop's sixteen terminal colours, `AnsiPalette16`: one fixed palette made
for a dark background, written inline on each run and shared with the terminal
and GPUI front-ends, whose tests pin its values. On the light theme's pale
panel, yellow (1.8:1), cyan (2.1:1), bright yellow (1.1:1) and white (1.2:1)
all but vanished, and coloured backgrounds were full-strength blocks that hid
the text on them.

- **The dark themes do not change.** Their stylesheets compile byte for byte
  as before, and the inline colours, the shared palette and every recorded
  answer stay as they are.
- **The light theme has its own sixteen.** Each run in one of the sixteen
  named colours also carries `ansi-fg-N` / `ansi-bg-N` (`ansiClassOf`), and
  `ansi_palette.styl` repaints those classes in the light theme only. The
  colours are the editor's light code colours (Alucard), already tuned for a
  light background: red = error, green = function, yellow = string, blue =
  number (Alucard's purple, as Dracula's terminal blue), magenta = keyword,
  cyan = type, black = the primary code colour, white = the darker code grey,
  bright black = comment. The bright eight repeat the normal eight. Every text
  colour is 5:1 or better on the light panel.
- **Backgrounds are tints.** A coloured background is its colour at 16 %, so
  text of any colour on it stays readable. Reverse video becomes dark text on
  a light grey band.
- **256-colour and 24-bit colours** are the program's exact choice and are left
  as written.

Found, not changed: in the dark themes, ANSI black (0,0,0) and blue (0,0,187)
are hard to read on the dark panel.

```guard
src/frontend/styles/codetracer.styl :: @import "components/ansi_palette"
src/frontend/styles/components/ansi_palette.styl :: if COLOR_MODE is defined and COLOR_MODE == "Light"
src/frontend/styles/components/ansi_palette.styl :: color: c !important
src/frontend/styles/components/ansi_palette.styl :: background-color: alpha(c, 0.16) !important
src/frontend/viewmodel/views/isonim_build_view.nim :: let ansi = ansiClassOf(run.style)
src/frontend/viewmodel/views/isonim_shell_view.nim :: let ansi = ansiClassOf(style)
src/frontend/viewmodel/views/isonim_terminal_output_view.nim :: let ansi = ansiClassOf(style)
```

### D-82: The Point List shows a point's kind as its gutter mark, and its text never touches the edge

A row of the Point List starts with the same mark the editor's gutter draws
for that point, in place of the words BREAKPOINT and TRACEPOINT: red dot =
breakpoint, hollow red ring = conditional breakpoint, dashed grey ring =
disabled breakpoint, indigo diamond = tracepoint (Figma "Gutter",
`gutter/debug-mark`, resting; the dark and light colours of
`lib/gutter_icons.debugGlyphSvg`), 16px. The word stays as the mark's
accessible name and tooltip ("Disabled breakpoint").

The panel has no "POINTS" header: its tab already names it. The rows share
one set of columns: mark, label, location. The mark sits 6px from the
panel's left edge and text stops 6px from its right edge. The label
column is as wide as its longest label, up to 16em; the location takes the
rest. Text longer than its column ends in "…" and shows in full as the cell's
tooltip; a location is cut at its start ("…/kitchen-sink/main.rb:66"), so the
file and line stay in view. When the panel is narrower than the columns'
minimum (6em label, 8em location), the list scrolls sideways and still ends
6px from the edge. (Nikolay, 2026-12-17)

```guard
src/frontend/viewmodel/views/isonim_point_list_view.nim :: "point-list-kind point-list-kind-" & mark
src/frontend/styles/components/point_list.styl :: grid-template-columns: 0.375rem 1rem 0.5rem minmax(6em, max-content) 0.5rem minmax(8em, 1fr) 0.375rem
src/frontend/styles/components/point_list.styl :: grid-template-columns: subgrid
src/frontend/styles/components/point_list.styl :: background-image: by-mode(POINT_MARK_TRACEPOINT_DARK, POINT_MARK_TRACEPOINT_LIGHT)
```

### D-83: The Agent Activity feed: calm states, one 6px corner, quiet buttons

Nikolay's redesign of the Agent Activity panel (Figma
`Ytr6Ux4bYZYRUBpgNsSVml`, page "Agent Activity", board "Agent Activity ·
Process screens", 2026-12-18):

- **States without outlines.** A tool call's status pill has no outline; its dot
  and its 10px label carry the state. "Changes accepted" / "Changes discarded"
  are coloured text on the tertiary pill, no outline. A debugger call and the
  current call look like every other row: one 1px `border/secondary` edge, no
  indigo line.
- **One 6px corner** for the user's message, the prompt tray, the permission
  prompt, code blocks, tables and the changes bar; 8px for the password prompt.
  The `ct test` and review cards are square, and their verdict line is 1px.
- **Quieter surfaces.** The user's message and the suggestion chips sit on
  `surface/primary/tertiary`. A tool call's open drawer is `surface/base/panel`
  with its input and output on `surface/base/card`. Every line of a table is
  `border/secondary`.
- **Smaller secondary text:** "Thought for …" and "Agent is working" 12px; a
  test run's summary, a test's duration and a review's file count 14px.
- **Quiet buttons, in this panel only.** The buttons in the feed (Unified diff,
  Accept Changes, Discard, Open recording, Open review, Show evidence) are the
  shared md button with the panel's fill and no outline. Accept Changes is not
  the indigo primary any more: it has the darkest neutral fill. Every other
  panel keeps the shared look of D-37 (Nikolay chose "Agent panel only").
- **The prompt box's toolbar** (+ add context, branch, model, settings) is the
  same: the panel's fill, no outline. Hover lightens it to
  `surface/primary/tertiary`, because the shared hover is the prompt box's own
  fill and the button would sink into it. Send and Stop keep their own fills.
- **Attachments.** The remove × on a pasted image and on a file chip is the
  Design System's circled × (`extended-icon-set` delete-circle), 20px, in
  `icon/primary/subtle`; the file chip is a pill.
- **The user's mark** beside "… min. ago" is the Design System's circled
  person (`extended-icon-set` user-circle), 16px, in `text/primary/label`: one
  icon for both themes instead of a picture per theme.

```guard
src/frontend/styles/components/agent_activity.styl :: AGENT_CARD_RADIUS = 0.375rem
src/frontend/styles/components/agent_activity.styl :: mask-icon(ICON_DELETE_CIRCLE, 1.25rem)
src/frontend/styles/components/agent_activity.styl :: mask-icon(ICON_USER_CIRCLE, 1rem)
src/frontend/styles/components/agent_activity.styl :: .agent-diff-actions > button[class*="ct-button-md-"]
src/frontend/styles/components/agent_activity.styl :: .agent-idle-chip.agent-idle-chip
src/frontend/styles/components/agent_activity.styl :: .agent-buttons-container .agent-button.agent-button
src/frontend/styles/components/agent_activity.styl :: border-left: 0.0625em solid colors-ui-border-information
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: button(class = "ct-button-md-secondary agent-diff-accept-btn",
```


### D-84: The agent settings open as a raised sheet from the bottom

The Agent panel's settings (the toolbar's settings button) no longer replace
the whole panel. They rise from the bottom edge as a sheet, and the panel
behind them is dimmed slightly (Nikolay, 2026-12-18):

- **The sheet** is anchored to the bottom, as wide as the panel, and as tall as
  its content, up to the panel's height less 48px, so a strip of the dimmed
  feed stays visible above it. Top corners 8px, bottom square. It is on
  `surface/base/panel` and casts the slide-in panels' raised shadow (D-44),
  upwards.
- **The veil** behind it is black at 32% in dark, ink (`#1D1C1A`) at 16% in light.
  It covers the panel's whole body, edge to edge: it is drawn on the panel's
  frame (`.lm_content` when docked, the slide-in pane's content area when
  pinned), not inside the panel, whose top margins (8px docked, 16px pinned)
  otherwise stayed light and, with the side tab, drew a light hook around the
  darkened area.
- **The panel's tab takes the veil too** (Nikolay, 2026-12-18: "make the tab
  behave as the other part of the panel, react uniformly"). Pinned to an edge,
  the panel and its strip tab are one shape, so the tab dims exactly as the
  panel does: its fill and the bridge and curves joining it to the panel
  (`#282828` → `#1B1B1B` in dark, `#EFEEEC` → `#CDCCCA` in light), its label
  and its ×, all on the veil's 0.2s in and out. The colours are worked out
  from the veil's own value, so the two cannot drift. Left, right and bottom
  edges, slid in or docked. A docked panel's title bar is a row of tabs in
  the layout, not the panel's own shape, and is left as it is. (This replaces
  the first version's rule that the tab stays light to name the panel; the
  light tab on a dimmed panel broke the shape in two.)
- **Motion:** the sheet slides up and the veil fades in together, 0.2s, ease-out;
  closing plays it backwards, 0.2s, ease-in, and the sheet is removed after.
  Only `transform` and `opacity` move; with reduced motion it opens and closes
  at once.
- **Closing:** Done, or a click anywhere outside the sheet (the darkened panel
  or elsewhere in the window). Choosing from one of the sheet's own dropdowns
  does not close it.

```guard
src/frontend/styles/components/agent_activity.styl :: animation: agent-sheet-rise AGENT_SHEET_SLIDE both
src/frontend/styles/components/agent_activity.styl :: AGENT_SHEET_VEIL = by-mode(rgba(0, 0, 0, 0.32), rgba(29, 28, 26, 0.16))
src/frontend/styles/components/agent_activity.styl :: max-height: calc(100% - 3rem)
src/frontend/styles/components/agent_activity.styl :: #auto-hide-overlay-content:has(.agent-settings-host:not(:empty))
src/frontend/styles/components/agent_activity.styl :: .lm_content:has(.agent-settings-host:not(:empty))
src/frontend/styles/components/agent_activity.styl :: animation: agent-sheet-fall AGENT_SHEET_SLIDE_OUT both
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: onCleanup(setupClickOutsideHandler(panelRef,
src/frontend/styles/components/agent_activity.styl :: --ct-strip-tab-fill: sheet-veiled(colors-ui-surface-base-panel)
src/frontend/styles/components/auto_hide.styl :: STRIP_TAB_FILL = unquote("var(--ct-strip-tab-fill, %s)" % colors-ui-surface-base-panel)
```


### D-85: A pinned panel's text has the same colour as a docked one

Pinned panels (the left, right and bottom side panels, the slide-in pane and
the bottom drawers) are drawn outside `#ROOT`, the docked layout's container,
which is where the panels' text colour, `text/primary/body`, is set. Text that
does not set its own colour fell through to the page's `body` colour,
Bootstrap's near-black `#212529`, so it all but vanished on the dark panel as
soon as a panel was pinned: the user's messages in Agent Activity, for one
(Nikolay, 2026-12-18). Every pinned-panel container now gets the same text
colour as `#ROOT`, in both themes.

```guard
src/frontend/styles/components/auto_hide.styl :: // D-85: every place a pinned panel is drawn gets the text colour the docked
src/frontend/styles/components/auto_hide.styl :: #auto-hide-standalone-host
```


### D-86: One icon colour: #C8C8C8 at rest, #F3F3F3 under the pointer (dark theme)

In the dark theme every plain icon — in a button, a tab, a row, a menu, the
caption bar, the panels — is `icon/primary/default` (#C8C8C8, `grey/150`) at
rest and `icon/primary/default-hover` (#F3F3F3, `grey/50`) while the control
it sits in is under the pointer. `icon/primary/subtle` is the same #C8C8C8
(hover #F3F3F3), so there is no dimmer resting icon. An icon at rest is at
full strength: no opacity below 1 on it in the dark theme (the panel tabs'
40% close and pin icons, the VCS copy at 60%, unpin at 70% and the like now
rest at #C8C8C8). A disabled control keeps its disabled look (D-20).
(Nikolay, 2026-12-19)

How it is built. One custom property, `--ct-ui-icon`, set on `:root` in the
dark theme and switched to the hover colour by any hovered control
(`ICON_CONTROLS` in `button.styl`: buttons, `role` button / menu item / option
/ tab / tree item / switch, links, `summary`); a disabled one hands the icon
back its own colour. Every icon reads it: `mask-icon()` and `button-icon()`,
hand-written masks, `currentColor` SVGs inside a control, the caption bar's
marks. A picture with its grey baked in is redrawn by `dark-icon()` — the dark
twin of `light-icon()` (D-42) — as a mask in the icon colour. A clickable
`div` or `span` takes `icon-hover()`. The light theme sets none of it, so its
icons are unchanged.

Not covered, on purpose: status icons (error, warning, success, information —
they set `--ct-icon-color: currentColor` beside their colour), the logo,
icons on a primary button (on-action, D-45), the icon in a selected tab (brand,
like its name: D-103, D-126), the editor gutter's execution
and problem marks, the current call's yellow box in the call trace, a copied
tick, the welcome screen's large Record / Play options (they turn blue on
hover), and loading animations. The call trace's +/− boxes are two colours,
so they stay pictures: their line is #C8C8C8 in the file, with an #F3F3F3
twin for the pointer.

```guard
src/frontend/styles/components/button.styl :: --ct-ui-icon: colors-ui-icon-primary-default
src/frontend/styles/components/button.styl :: --ct-ui-icon: colors-ui-icon-primary-default-hover
src/frontend/styles/components/button.styl :: background: var(--ct-icon-color, var(--ct-ui-icon, currentColor))
src/frontend/styles/components/button.styl :: dark-icon(img, size = contain, layer = '&::before')
src/frontend/styles/generated/mapped.styl :: colors-ui-icon-primary-default = colors-neutral-cold-150
src/public/resources/calltrace/collapse-call-calltrace-dark.svg :: stroke="#C8C8C8"
```


### D-87: One loading indicator everywhere: the pulsing robot

Everything in the app that says "busy, wait" with a moving mark uses one
loading indicator: the design system's robot head (`icons-lg=agent`, the
icon the agent model picker shows, `src/public/resources/agent/agent_model.svg`),
pulsing. It fades to 45 % and shrinks to 85 % and back, one breath every
1.2s. It is painted in the icon colour (`icon/primary/default`) through the
icon as a mask, so it follows the theme like every other icon.

- **Where.** The shell's running command (16px, 20px on hover), the welcome
  screen's loading veil (32px) and a recording in progress (18px), the
  agent's "thinking" / "working" mark and its "starting a new agent" button,
  Agent Harbor's busy `Launch` (12px), a session sub-tab whose trace is
  loading (12px), the video player's "Starting player…" box (24px), and the
  gutter's running test (the play icon's size). New markup uses
  `span.ct-loading` (16px; `ct-loading-sm` 12px, `ct-loading-lg` 24px); a
  stylesheet calls the `ct-loading(size)` mixin (`styles/loading_indicator.styl`).
- **How it moves.** Only `opacity` and `scale` change, which the graphics
  chip animates without redrawing the icon. Under "reduce motion" it stands
  still at full strength.
- **Retired.** The "step and beat" disc tried first the same day, the dotted
  ring (`loading_sign_dots_*`), the bouncing dots (`agent_loading_animation*`),
  the bars (`rerecord_animation*`) and the coloured spinning rings.
- **Not covered.** Placeholders that keep a place while content loads (the
  Find in Files shimmer rows, the Call Trace hairline sweep, a busy panel
  tab's breathing title, the video's buffering dot, the Build shimmer) are
  not loaders. Neither is the terminal UI (TUI) or the native GPUI front end:
  they cannot draw it. (Nikolay, 2026-12-20)

```guard
src/frontend/styles/codetracer.styl :: @import "loading_indicator"
src/frontend/styles/editor_pane.styl :: @import "loading_indicator"
src/frontend/styles/loading_indicator.styl :: CT_LOADING_ROBOT = url("../../public/resources/agent/agent_model.svg")
src/frontend/styles/loading_indicator.styl :: background: colors-ui-icon-primary-default
src/frontend/styles/loading_indicator.styl :: mask: CT_LOADING_ROBOT center / contain no-repeat
src/frontend/styles/loading_indicator.styl :: animation: ct-loading-pulse CT_LOADING_PULSE ease-in-out infinite
src/frontend/styles/components/shell.styl :: ct-loading(1rem, false)
src/frontend/styles/components/welcome_screen.styl :: ct-loading(2em)
src/frontend/styles/components/welcome_screen.styl :: ct-loading(1.125em, false)
src/frontend/styles/components/agent_activity.styl :: ct-loading(1em, true, false)
src/frontend/styles/components/agent_harbor_control_center.styl :: ct-loading(0.75rem)
src/frontend/styles/components/session_tabs.styl :: ct-loading(0.75rem)
src/frontend/styles/components/video_player.styl :: ct-loading(1.5rem)
src/frontend/styles/components/text_editor.styl :: ct-loading(1em, false)
```

## Focus rules

Agreed by Nikolay on 2026-11-02, from
[WebAIM](https://webaim.org/techniques/keyboard/), the
[W3C ARIA Authoring Practices](https://www.w3.org/WAI/ARIA/apg/practices/keyboard-interface/)
and [Subux](https://subux.pro/guides/article/focus-states). They apply to all new UI
work.

**How it looks**

1. **Always visible.** Everything the keyboard can land on shows `key-focus`. Never
   remove it without a replacement. The code editor's own cursor and focus line are
   the one exception.
2. **One style.** `key-focus` is defined once, as an outline, because shadows
   disappear in Windows high-contrast mode.
3. **Keyboard only.** It appears when navigating by keyboard, not after a click.
4. **One at a time.** Only one element shows it.
5. **Each state looks different.** Focus is where the keyboard is. It must look
   different from hover and from selection, which is a saved choice that stays after
   focus leaves.

**How it moves**

6. **Tab moves between components; arrow keys move inside them.** A list, menu, set
   of tabs or dropdown is one Tab stop. Add new ones to `views/keyboard_focus.nim`.
   A set of tabs needs no entry: any `role="tablist"` is handled there (D-134).
7. **Entering a component.** Focus lands on the selected item, or the first.
8. **Order follows the layout.** Left to right, top to bottom, one section at a time.
   Never use a positive `tabindex`.
9. **Only controls take focus.** Text, cells that do nothing and containers do not.
   A pane is focused by a click or from code (`tabindex="-1"`), and a closed panel
   is hidden from Tab.
10. **Focus is never lost.** When something closes, focus returns to what opened it.
    When an item is deleted, it moves to the next item.
11. **No traps.** Esc closes menus and dialogs. A non-modal one closes when focus
    leaves it.

**Which keys do what**

12. **Standard keys.** Buttons: Enter or Space. Links: Enter. Checkboxes: Space. Tabs
    and lists: arrow keys.
13. **Shortcuts are extras.** Everything must also be reachable with Tab or arrows.
14. **Real controls first.** Use native buttons and links where possible. Custom ones
    must behave the same way.

### D-88: Every drop-down is the design system's, never the browser's select box

A browser select box (`<select>`) draws only its closed box in the app's look;
its open list is drawn by the operating system, in the system font, with the
system's blue highlight and tick (seen in the Sequence Diagram's preset picker,
macOS). So no panel or screen uses one. Every pick-one-of-a-list control is the
design system's Dropdown, `renderAgentHarborDropdown`
(`views/agent_harbor_dropdown_view.nim`): a button showing the chosen value and
the Design System chevron (D-57), and, while open, a menu of `.ct-menu-item`
rows on the shared menu frame (D-61), the chosen row marked `--chosen` (D-18).

- **Look:** every trigger takes `select-trigger()` (button.styl): the panel
  button look (`control-button()`), the active line while open (D-66), the
  chevron in `icon/primary/subtle`; size is the caller's. The Welcome screen's
  backend picker is dressed as the form fields beside it (`.ct-input-form`).
- **Behaviour:** it opens on the chosen row; Up, Down, Home and End move;
  Enter or Space picks; Escape closes it and returns to the button; a press
  outside or focus leaving closes it (`keyboard_focus`, where `.ah-dropdown`
  is registered).
- **Converted:** the Sequence Diagram's preset picker, the VCS review's trace
  context, the Welcome screen's recording backend and the Video Player's live
  frame rate. The check fails on a new `<select>` in `src/frontend/ui` or
  `src/frontend/viewmodel/views`. (Nikolay, 2026-12-21.)

```guard
src/frontend/styles/components/button.styl :: select-trigger()
src/frontend/styles/components/sequence_diagram.styl :: select-trigger()
src/frontend/styles/components/vcs.styl :: select-trigger()
src/frontend/styles/components/video_player.styl :: select-trigger()
src/frontend/viewmodel/views/keyboard_focus.nim :: { open: '.ah-dropdown-menu', box: '.ah-dropdown', trigger: '.ah-dropdown-trigger' }
src/frontend/viewmodel/views/agent_harbor_dropdown_view.nim :: ct-menu-item--chosen
src/frontend/viewmodel/views/agent_harbor_dropdown_view.nim :: # ir1-gate: outside press
src/frontend/viewmodel/views/isonim_sequence_diagram_view.nim :: renderAgentHarborDropdown
src/frontend/viewmodel/views/isonim_vcs_view.nim :: renderAgentHarborDropdown
src/frontend/viewmodel/views/isonim_welcome_screen_view.nim :: renderAgentHarborDropdown
src/frontend/viewmodel/views/isonim_video_player_view.nim :: renderAgentHarborDropdown
```

### D-89: No line above the status bar

The status bar has no border, outline or inset shadow on its top edge. Its own
background and the gap above it already set it apart from the panels, as at
every other edge of the layout. A 1px inset hairline (`divider-subtle`) drawn
there read as a stray border, so it was removed. (Nikolay, 2026-12-21.)

```guard
src/frontend/styles/components/status_bar.styl :: box-shadow: none
```

### D-90: Four button heights; a button is a box, a pill is a capsule

Buttons and labels were easy to confuse: the smallest button (20px, 4px
corners, thin outline) and the design-system badge (20px, 4px corners, thin
outline) were the same box, and there were about 22 different button heights
between the app and the Figma library (audit: Figma "CodeTracer Design System",
page "Buttons & Pills"). Two rules now keep them apart (Nikolay, 2026-12-21).

- **Four button heights, 4px apart, chosen by where the button sits — not by
  the nearest number:** 20px in rows and inline (`xs`), 24px in panels and their
  toolbars (`sm`; `md` is kept as a name only and is the same 24px — it was
  26px), 28px in the caption bar and menu bar (`lg`), 32px on the welcome
  screens (`xl`, was 34px). Text fields use the same scale (`INPUT_HEIGHT_*`),
  so a field beside a button still matches it. The one-off heights (13, 16, 18,
  19, 21, 22, 25, 30px …) were moved onto the scale; the caption bar's
  edit-mode toolbar is 28px like the rest of the bar.
- **The pill (`ds-badge()`, shared_widgets.styl) says something and is never
  clicked:** 18px — shorter than the smallest button — fully round, no outline,
  the neutral `surface/primary/tertiary` fill; its type (neutral, info,
  success, warning, error) colours only the dot and the 10px label. The
  Sequence Diagram's `seq-tag()` is the same pill.
- **The Figma `button` component is the source of truth for every size**
  (Nikolay, 2026-12-21): 32px = 14px sides, 8px icon gap, 14px type; 28px =
  12px sides, 8px gap, 14px type; 24px = 8px sides, 6px gap, 12px type; 20px =
  6px sides, 6px gap, 12px type; 4px corners on every text and icon button.
  Written in rem (`button-size()`, button.styl), so a button no longer grows or
  shrinks with the type size of the panel it sits in. A primary button that is
  on, open or pressed keeps the hover's darker fill. A panel that sets its own
  type size on its toolbar (the Event Log, the build header: 14px) keeps it.
- **A button's keyboard focus is a ring outside it** (Nikolay, 2026-12-21,
  from the Figma `button` and `icon-button` "focused" state): 2px of
  `border/focus` 2px outside the button, with a gap between (`button-focus-ring()`,
  button.styl). Only design-system buttons (`ct-button-*`); every other control
  keeps D-16's line inside its edge.
- **A disabled primary button turns grey** (Nikolay, 2026-12-21, from Figma):
  `surface/primary/disabled` behind `text/primary/disabled`, with the 0.5px
  `border/disabled` outline of the other disabled buttons (the grey is the
  panel's own colour, so without it the box vanished). This replaces
  D-20's "keep the fill" for primary buttons; other buttons still change only
  their text and border.
- **A control that only looked like a badge is a button:** the Video Player's
  live mode and a Sequence milestone take `ds-badge-button()` — the 20px box,
  4px corners and the shared button look — keeping their dot.
- **Every other label is round too:** the panels' own tags and counts (Agent
  Harbor's change chips, origin and activity badges, the tests chip; the agent
  workspace's coverage and flow tags; Chronology's process pill and badges; the
  Network request method; Find in Files counts; CI trace tags; the Value
  origin's process name on a hop; the status bar's mode label) take fully
  round corners (`999rem`). Their size and colour stay as they were. A chip you
  can click keeps the 4px box — the Event Log's process marker, the
  Chronology and CI filter chips, the composer and breadcrumb chips, the
  Sequence labels and notes, the terminal's raw toggle.

```guard
src/frontend/styles/components/button.styl :: CONTROL_HEIGHT_XL = 2rem
src/frontend/styles/components/button.styl :: CONTROL_HEIGHT_MD = 1.5rem
src/frontend/styles/components/shared_widgets.styl :: BADGE_HEIGHT = 1.125rem
src/frontend/styles/components/shared_widgets.styl :: ds-badge-button()
src/frontend/styles/components/video_player.styl :: ds-badge-button()
src/frontend/styles/components/sequence_diagram.styl :: ds-badge-button()
src/frontend/styles/components/custom_components.styl :: height: CONTROL_HEIGHT_LG
src/frontend/styles/components/chronology.styl :: border-radius: 999rem // D-90
src/frontend/styles/components/button.styl :: button-size(CONTROL_HEIGHT_SM, 0.5rem, 0.375rem, 0.75rem, 1rem)
src/frontend/styles/components/button.styl :: button-size(CONTROL_HEIGHT_XS, 0.375rem, 0.375rem, 0.75rem, 1rem)
src/frontend/styles/components/button.styl :: outline-offset: BUTTON_FOCUS_GAP !important
src/frontend/styles/components/button.styl :: html:not([data-focus-mode="mouse"]) [class*="ct-button-"]:focus-visible:not(:disabled)
src/frontend/styles/components/shared_widgets.styl :: :not(.eventLog-column-check):not([class*="ct-button-"])
src/frontend/styles/components/button.styl :: background-color: colors-ui-surface-primary-disabled !important
src/frontend/styles/components/button.styl :: border: BUTTON_BORDER_WIDTH solid colors-ui-border-disabled !important
```

### D-91: A back tab's pin and × are the colour of its name

On a panel tab at the back of its group, the pin and the × are painted in the
same colour as the tab's name: #727272 in the dark theme
(`text/primary/disabled`), `text/primary/label-subtle` in the light theme.
When the pointer is over the tab, the name brightens to the label colour and
the icons with it; an icon under the pointer brightens to the icon hover
colour. The active tab is unchanged: name and icons in the label / icon colour
(#C8C8C8 in dark). This replaces D-86's #C8C8C8 at rest for these two icons
only, and the light theme's 40% opacity on them. (Nikolay, 2026-12-21)

How it is built. `TAB_TITLE_IDLE_COLOR` in `golden_layout.styl` is the back
tab's name colour (the same tokens `.lm_title` uses, D-78), painted on the pin
and × of `.lm_tab:not(.lm_active)`.

```guard
src/frontend/styles/components/golden_layout.styl :: TAB_TITLE_IDLE_COLOR = by-mode(colors-ui-text-primary-disabled, colors-ui-text-primary-label-subtle)
src/frontend/styles/components/golden_layout.styl :: background-color: TAB_TITLE_IDLE_COLOR
```

### D-92: The Verification pane reads like BUILD, and says its state once

The Verification pane runs a tool and gives a verdict, so it takes the BUILD
pane's look (D-71): a verdict bar with a status icon, the result in words, the
command in Space Mono and labelled buttons on the right (Run / Stop as
secondary buttons, and "Step through the counterexample"); finding rows with
an icon by tone, the detail hidden when it repeats the message and the
location on its own line; the counterexample as one head line (what failed,
where, a completeness badge, the step buttons) above its notes, values and
steps. Its styles live in `verification.styl`.

One text says what state the pane is in (Nikolay, 2026-12-21). Before a run
that is a single centred sentence in the D-78 empty-state look: "No
verification yet" when a Run is offered beside it, otherwise "No verification
yet — Verno checks Noir projects that declare a Verno task". A closed
counterexample (its prover note and "No counterexample is open.") would be a
second answer, so the pane hides it; the counterexample shows only while one
is open. The top bar appears only when there is a Run button.

```guard
src/frontend/styles/codetracer.styl :: @import "components/verification"
src/frontend/viewmodel/viewmodels/verification_vm.nim :: "No verification yet — Verno checks Noir projects that declare a Verno task"
src/frontend/styles/components/empty_states.styl :: .ct-verification-pane > .ct-counterexample-host:has(> .ct-counterexample > .ct-counterexample-closed)
```

### D-93: Icons on icon buttons are as big as icons on text buttons

In the Agent Activity prompt toolbar, the "+" and settings icon buttons stretched
their pictures to 16px. Those two files have no empty margin, while the branch
and agent icons on the text buttons beside them are drawn inside a 16px frame,
so the "+" and settings shapes looked larger (and the settings lines thicker).
They are now drawn at the size their files were made, "+" 12px and settings
13px, in both themes, so all four shapes read the same size. (Nikolay,
2026-12-21)

```guard
src/frontend/styles/components/agent_activity.styl :: AGENT_ADD_CONTEXT_ICON_SIZE = 0.75rem 0.75rem
src/frontend/styles/components/agent_activity.styl :: AGENT_SETTINGS_ICON_SIZE = 0.8125rem 0.8125rem
```

### D-94: The Agent prompt toolbar is 28px, like the menu bar

The toolbar under the Agent Activity prompt (the "+", branch, agent and
settings buttons and the round send / stop button) uses the large 28px button,
the size of the caption bar and menu bar, not the panels' 24px (Nikolay,
2026-12-21). D-90 had brought it from 26px down to 24px with the rest of the
panel toolbars; the prompt is where the user works with the agent, so it keeps
the larger size. It follows the Figma `button` component's 28px spec (8px
between icon and text, 14px text, 4px corners), with one change on the branch
and agent buttons: 12px on the left and 8px on the right (Nikolay, 2026-12-21).
The chevron's 16px frame holds an 8px shape, so with 12px the right side read
about 16px against about 14px on the left; with 8px both read about 14px; the icon buttons are
28px squares and send / stop a 28px circle. Icons stay at their D-93 sizes.

A narrow panel still turns the branch and agent buttons into icon squares when
their names would show fewer than about eight characters: at 14px text that is
a 134px button floor and a 24rem (384px) toolbar.

```guard
src/frontend/styles/components/agent_activity.styl :: AGENT_TOOLBAR_CONTROL_SIZE = CONTROL_HEIGHT_LG
src/frontend/styles/components/agent_activity.styl :: AGENT_TOOLBAR_BUTTON_TEXT = 0.875rem
src/frontend/styles/components/agent_activity.styl :: @container agent-toolbar (max-width: 24rem)
src/frontend/styles/components/agent_activity.styl :: AGENT_TOOLBAR_BUTTON_SIDE_END = 0.5rem
```

### D-95: The Agent Activity scrollbar sits on the panel's edge

Every pane's scrollbar is drawn on the right edge of the area that scrolls
(D-59). In Agent Activity that area, the message feed, sat inside the panel's
0.5em padding, so its bar stood about 7px in from the panel's right edge and
started 7px below its top, unlike every other pane. The feed now reaches to the
panel's right and top edges and keeps the 0.5em as its own inner padding, so
the bar is flush with the edge while the messages stay where they were.
(Nikolay, 2026-12-21)

```guard
src/frontend/styles/components/agent_activity.styl :: .agent-ha-container > &
```

### D-96: CI, CI log, No source and Step List in the shared look; dark text at 300

Four panels that still had their own look take the shared one (Nikolay,
2026-12-21, audit round part 51):

- **CI and CI log.** Status marks are Design System icons with the status in
  words as their name (no typed glyphs, D-38); rows fold with the chevron
  (D-57); the row actions are labelled `xs` buttons (Open log, Open trace,
  Cancel, Retry — not × and ⟳); trace tags and Read-only are the round pill
  (`ds-badge()`, D-90). **A warning is not an error:** a log line that says
  "warning" (also `[warn]`, "deprecated") gets a quieter look — its line
  number in `text/warning/primary` — instead of the error red, even on stderr;
  an error word on the same line still makes it an error, and "Next error"
  counts errors only.
- **No source** uses the shared empty message (D-78) and the medium button.
- **Step List** puts the step's file:line and its function in columns of their
  own (`subgrid`), so a long function name never cuts the location.
- **Type sizes in these panels:** code and program data 14px Space Mono;
  secondary data (durations, branch and commit, file:line, values) 12px Space
  Mono; captions 12px Space Grotesk.
- **No weight above 300 in the dark theme** (the standing rule, applied):
  every `ct-button-*` at every size (`button-size()`), the shared segmented
  tabs, the whole status bar (its mode pill and disconnected badge too) and the
  Share pop-up. The light theme keeps its 400 (500 for the mode pill and the
  pop-up title, 600 for the disconnected badge).
- **Welcome screens:** the big start buttons' words are 16px (`body-lg`); the
  window can shrink to 360px wide — the card keeps a 24px edge, the buttons
  wrap, the recent lists stack below 768px (`WELCOME_STACK_BELOW`) and the
  title drops to 28px below 480px. A short window scrolls from the top.

```guard
src/frontend/viewmodel/viewmodels/virtual_file_model.nim :: proc detectWarningLine*(plainText: string): bool =
src/frontend/viewmodel/views/isonim_ci_log_tab_view.nim :: lineCls.add(" ci-log-line--warning")
src/frontend/styles/components/ci_panel.styl :: .ci-log-line--warning .ci-log-lineno[data-line]::before
src/frontend/styles/codetracer.styl :: @import "components/no_source"
src/frontend/styles/codetracer.styl :: @import "components/step_list"
src/frontend/styles/components/step_list.styl :: grid-template-columns: subgrid
src/frontend/styles/components/button.styl :: // The body weight at every size: 300 dark, 400 light (D-96). Set with the
src/frontend/styles/components/status_bar.styl :: font-weight: by-mode(300, 500)
src/frontend/styles/components/welcome_screen.styl :: WELCOME_STACK_BELOW = 48rem
src/frontend/styles/components/welcome_screen.styl :: font-size: unit(type-ui-size-body-lg / 16, 'rem')
```

### D-97: A variable's history button is always shown, beside its origin button

In the Variables pane each row shows its value, then the value-history button,
then the value-origin button, 6px apart. Both buttons are always visible. The
order matches the two boxes they open under the row: history above, origin
below (Nikolay, 2026-12-11). A long value is cut short with `…` before the
buttons, so they never cover it.

For a while the history button was pinned to the row's right edge and appeared
only when the row was hovered (d04ddba3a). That hid an action until hover
(buttons are never hover-only), and in a wide pane it put the button far from
its value and from the origin button. (Nikolay, 2026-12-22)

```guard
src/frontend/styles/components/state.styl :: margin-left: CONTROL_GAP !important
src/frontend/viewmodel/views/isonim_state_view.nim :: button#value-history.value-history-button (always shown; D-97)
```

### D-98: The process picker's language is the library pill

The Call Trace process picker labelled each process's language (JS, WASM,
Nim …) with a pill of its own: 10px Space Mono at weight 600, a tinted fill
and an outline in a colour per language, and no fixed height. It is now the
design system's pill, the Figma `badge` with its dot off (`ds-badge(false)`,
neutral): 18px, fully round, no outline, the grey `surface/primary/tertiary`
fill, the 10px UI label. It names the language and says no state, so it
takes the neutral type and no colour (D-90: a pill's colour says a state).
(Nikolay, 2026-12-22)

```guard
src/frontend/styles/components/calltrace.styl :: ds-badge(false)
```

### D-99: The BUILD tab's hot-reload marker is the BUILD pane's status icon

While a hot-reload (HCR) build runs, finishes or fails, the BUILD tab says so.
It used to say it with its own look, injected from `ui/build.nim`: an amber
fill with a pulsing glow and a light band sweeping across it forever while
compiling, a green fill and glow once reloaded, a red one on failure, all in
raw colours outside the design system. The looping glow and sweep also kept
the graphics chip busy for as long as a build ran, and the sweep took the
`::after` that draws the bottom tab's corner curves.

Now the tab shows the BUILD pane's own status icon (D-71), 12px, 6px before
the name: **info** while compiling, **success** once reloaded, **error** when
it failed, each in its status icon token, so the light theme re-colours it.
While compiling, the info icon breathes the app's loading breath (the robot's
`ct-loading-pulse`: to 45 % and 85 % and back, 1.2 s; only opacity and scale,
so the graphics chip runs it without repainting; still under reduced motion).
Nothing else on the tab changes: no fill, no glow, no sweep. The icon sits
before the name, so the tab grows by the icon and its gap (18px) while a
marker shows and the centred strip shifts 9px; Nikolay chose this over a
fixed-size corner dot. The tooltip says it in words ("Hot reload: compiling
main.rb…", "Hot reload: run_depot reloaded (generation 3)", "Hot reload
failed: main.rb"). The look lives in `styles/components/build_hcr_marker.styl`;
`ui/build.nim` only sets `data-reprobuild-state` and the tooltip on each BUILD
tab. Its status-file check starts only when `REPRO_HCR_STATUS_FILE` is set,
skips hidden windows, and reads the file only when it has changed.
(Nikolay, 2026-12-22)

```guard
src/frontend/styles/codetracer.styl :: @import "components/build_hcr_marker"
src/frontend/styles/components/build_hcr_marker.styl :: mask-icon(ICON_ALERT_INFO, HCR_MARKER_SIZE)
src/frontend/styles/components/build_hcr_marker.styl :: animation: ct-loading-pulse CT_LOADING_PULSE ease-in-out infinite
src/frontend/styles/components/build_hcr_marker.styl :: mask-icon(ICON_ALERT_SUCCESS, HCR_MARKER_SIZE)
src/frontend/styles/components/build_hcr_marker.styl :: mask-icon(ICON_ALERT_ERROR_SM, HCR_MARKER_SIZE)
```

### D-100: No old loading screens left behind

D-87 made the pulsing robot the app's one loading indicator. Two older
loaders were still in the stylesheets, though nothing in the app drew them:

- `components/loading.styl`, a full-screen "loading tips" page (purple
  `#b8f` ground, blue `#00f` 72px title, tip videos) whose screen was removed
  long ago. Deleted, with its `LOADING_COLOR_BG` / `LOADING_TEXT_COLOR_FG`
  colours in every theme file.
- `loader.styl`, a third-party "Newton's cradle" of bouncing balls (Load
  Awesome). Its rules and animations are deleted. The file stays, empty
  except for a note: it is built on its own on every platform, linked first
  by `index.html`, and is the probe file of the hot-reload test.

A new loader is never added to `loader.styl` or as a new stylesheet: it uses
`ct-loading` (D-87). The compiled app styles lose only these dead rules; no
screen changes. (Nikolay, 2026-12-22)

```guard
src/frontend/styles/loader.styl :: loader.styl holds no loader (D-100)
src/frontend/styles/README.md :: Empty on purpose (D-100)
```

### D-101: Low Level Code in the shared look

The Low Level Code panel (the assembly / IR listing, `main (asm)`) had never
had a design review. Its rows touched the panel's left edge (6px in, 10px on
the right); the code was 16px beside a 13.6px italic "unmapped" faded to 40 %
and a 13px header; the Sync toggle was an 11px weight-500 indigo chip; the
panel drew the browser's own scrollbar under the shared drawn one, so two bars
showed at the bottom; and each row ended in the full path of its source file,
so a listing of one-word rows was 1343px wide in a 522px panel and always
scrolled sideways.

Now it follows the Step List (D-96), its closest sibling:

- **Spacing.** Rows are 24px, their content 8px in from both edges
  (`PANEL_INSET`); the header is the panel's toolbar row (D-121: its 24px
  controls 8px below the panel's top, 8px above the line under it), 8px in,
  and stays in view while the listing scrolls under it, down and sideways.
- **Type.** The code is 14px Space Mono; the address or step id, a source
  line's number, `file:line` and the run count are 12px Space Mono in the
  caption colour; the header's words are 12px Space Grotesk at 300 in the dark
  theme. Colour, not opacity or italics, makes a word quieter.
- **Pill.** The mapping word (`exact`, `coarse`, `merged`,
  `compiler-generated`, `unmapped`) is the round pill (`ds-badge()`, D-90),
  neutral, with no dot.
- **Sync toggle.** Since D-137 it is the shared checkbox with its word
  "Sync", box first (`.ct-check-button`); D-127 made it a switch, not a
  button. (Before: a 24px button, 20px until
  D-121, whose words said "sync on" / "sync off", in the shared active
  outline while on.) It sits at the right end of
  the panel's own header row, for a disassembly and for Generated C alike, not
  in the tab beside the pin: the tab keeps only title, pin and ×, like every
  other tab (Nikolay, 2026-12-22). Generated C keeps the header row above its
  editor for it.
- **Rows.** The shared row hover (D-64); the debugger's line takes the chosen
  fill. The line after the address column and under the header is
  `divider/primary`. A refused mapping's notice is in the warning text colour,
  not bold.
- **Ground.** The panel sits on the shared panel grey
  (`colors-ui-surface-base-panel`), like the editor and the terminals. It
  had the darker `colors-editor-surface-primary`, which no other panel shows.
- **Current-line arrow.** The debugger's row is marked with the editor's own
  arrow icon at the editor's size (7×10px, like the State panel's), level with
  the 8px inset, not a typed "▸".
- **Sideways scroll.** A row's source shows the file's name and line
  (`main.rb:115`); the full `path:line` is its tooltip. Columns hold no fixed
  widths (the address column reserved 120px, empty operands 140px); the shared
  grid sizes each to its widest entry. The listing scrolls sideways only when
  its instructions really are wider than the panel, with the shared drawn bar
  (D-59) only. (Nikolay, 2026-12-22)

The look lives in `styles/components/low_level_code.styl` (moved out of
`low_level_editor.styl`).

```guard
src/frontend/styles/codetracer.styl :: @import "components/low_level_code"
src/frontend/styles/components/low_level_code.styl :: padding: 0 PANEL_INSET
src/frontend/styles/components/low_level_code.styl :: LL_CODE = unit(type-editor-size-body-md / 16, 'rem')
src/frontend/styles/components/low_level_code.styl :: ds-badge(false)
src/frontend/styles/components/low_level_code.styl :: shared checkbox with its words (`.ct-check-button`, checkmark.styl)
src/frontend/styles/components/low_level_code.styl :: editor-execution-pointer()
src/frontend/styles/components/low_level_code.styl :: background-color: colors-ui-surface-base-panel
src/frontend/viewmodel/views/isonim_low_level_code_view.nim :: button(class = syncToggleClass(vm.syncSettings.val.enabled),
src/frontend/viewmodel/views/isonim_low_level_code_view.nim :: text crossRefLabel(row.crossRef)
```

### D-102: An extension's page opens with its icon above its name

On the Extensions page, the selected extension's header stacked the name, the
details line, the summary and the buttons beside its 48px icon, so they started
64px in from the tabs and README below. Now the icon sits on its own line above
the name, 12px apart, and everything in the header starts at the pane's left
edge (Nikolay, 2026-12-22).

The header's buttons — Install, Update, Enable / Disable, Uninstall — are the
28px `lg` button (14px text), one step up from the 24px panel button of D-90:
they are the page's main action. Other buttons on the page (Refresh, a
version's Install) stay 24px.

```guard
src/frontend/styles/components/extensions_page.styl :: D-102
src/frontend/viewmodel/views/isonim_extensions_page_view.nim :: "ct-button-lg-primary"
```

### D-103: Every button that is on shows the brand tint

A text button or an outlined icon button that is on — pressed, switched on, or
open with its menu showing — shows the brand tint: a see-through brand fill, a
brand outline, and its words and icon in brand colour. It was the look of the
Sync Scroll buttons alone, typed in raw indigo; it is now every button's, from
the brand scale, through one shared style (`control-button-on-tint()`, which
`control-button-active()` now draws, in `button.styl`):

- dark: `brand-500` fill at 18 %, `brand-400` outline at 65 %, `brand-200`
  text and icon
- light: `brand-600` fill at 12 %, `brand-600` outline at 50 %, `brand-800`
  text and icon

Under the pointer an on button keeps the tint and its fill grows a little
stronger (26 % dark, 18 % light), so it still answers the hover.

Hover on a button that is off (`control-button-hover()`) LIGHTENS in the dark
theme: white at 8 % over whatever is behind the button (the status bar's hover
step), not the solid `surface/primary/default` (#1b1b1b), which read as a dark
hole on the #333 toolbars. #333 becomes #434343; the #282828 panel becomes
#393939. A panel's close × (D-54) takes the same hover. The light theme's
hover is unchanged. (Nikolay, 2026-12-22: "make all buttons hover lighter, not
darker".)

This replaces D-66's active line for buttons, dropdown buttons included: the
Requests panel's Method / Status pickers (`.ct-picker-trigger`, where the
button look was first taken from) and every design-system dropdown
(`select-trigger()`) take the tint while their list is open. The line alone
(`control-active-line()`) stayed for controls that were not counted as
buttons — the Sequence Diagram's chips, the Event Log's Messages fold-out
header, the value-origin button in code — until D-110 gave them the tint too.
Also unchanged: primary buttons, tabs, segmented switches (they took the tint
in D-105), the caption bar
(D-47), and the Agent recorder's Record button. The in-code icon buttons
(D-55) took it in D-110.

(Since D-127 the Sync Scroll buttons, Follow Playhead and the other controls
that only turn one setting on and off are not buttons; since D-137 they are
checkboxes with their words, box first.)
Buttons that drew their own "on" look now use the shared one: the Sync Scroll
buttons (Event Log, Chronology, Sequence Diagram — Chronology's also takes the
shared button look at rest and on hover, as its Event Log twin), the Agent
composer's toggles, the async-flow toggles and Flow's raw-value toggle. A new
button that can be on uses `control-button-active()`, never typed colour
values. (Nikolay, 2026-12-22)

```guard
src/frontend/styles/components/button.styl :: control-button-on-tint(important)
src/frontend/styles/components/event_log.styl :: control-button-active(true)
src/frontend/styles/components/chronology.styl :: control-button-active()
src/frontend/styles/components/agent_harbor_composer.styl :: control-button-active()
src/frontend/styles/components/button.styl :: CONTROL_HOVER_FILL = by-mode(alpha(colors-base-white, 0.08)
```

### D-104: Buttons that drew their own hover use the shared one

Thirteen buttons answered the pointer with a hover of their own — a lighter
grey, a darker grey, a raised ground, or (the diff's "Expand lines") indigo.
They now use one of the two shared hovers:

- **Panel buttons: the shared button hover** (`control-button-hover()`,
  D-103: white at 8 % over the ground in the dark theme,
  `surface/primary/default-hover` in the light): Agent Activity's prompt
  toolbar buttons and its diff Accept button, the Agent initiatives' "+N more",
  the Agent tests' Run and Record icons, Chronology's row arrow, Find in
  Files' Aa / ab / .* toggles, Test Results' open control,
  and the Flow value popover's Copy and ×.
- **Buttons in the code: the editor icon button's hover** (`editor-control-hover()`,
  D-55: the `surface/primary/default-hover` fill and the full text colour),
  a solid step that reads the same on every editor line: a Flow loop's arrows, Fit, zoom − / + and its value, and the
  diff's "Expand lines".

Only the hover changed, except on two buttons whose own fill at rest hid the
new hover (Nikolay chose to drop the fill, 2026-12-22): Agent Activity's
"Accept changes" loses its darkest-neutral fill and looks like Discard and
the other buttons of its row; the diff's "Expand lines" loses its own white film and
takes the panels' button look (`control-button()`) in both themes, as it
already had in the light one. Every other button keeps its look at rest. Not
moved: two
text-only fold-out toggles (Agent Activity's tool calls, the Agent tests'
legend), which have no box; VCS's Discard, which already has the in-code
hover; the session tabs' inbox, part of the caption bar (D-47); and the Agent
recorder's Record. Two rules no screen drew were deleted: `.fif-icon-btn`
and the tracepoint's `.run-trace-button` (a tracepoint's Run is
`#trace-run-button`, already the design system's tertiary icon button).

Three of these buttons also took the design system's shape (Nikolay,
2026-12-22): Chronology's row arrow is the xs icon button (20px, 4px
corners) with the design system's chevron — right when folded, down when open
(D-57) — in place of a typed ▸ / ▾; Find in Files' clear × is the xs icon
button with the design system's circled × (D-108); its Aa / ab / .* toggles
are 20px tall with 4px corners and, when on, show the brand tint (D-103).
A new button takes one of these two hovers, never its own colours.
(Nikolay, 2026-12-22)

**Amended 2026-12-27 (part91):** Test Results' open control (● ▷ / ⟳ ▷ / ▷)
and its refresh control no longer take the hover fill. They sit on a row
that already lights up under the pointer, and the controls brighten with it,
so the grey box behind them was a second hover on the same spot. Its record
dot (●, "records first") is grey at rest like the play mark, and turns the
brand accent (`text/primary/active`: brand 500 dark, brand 600 light) while
the pointer is on the control: that is the control's hover now. A disabled
control's dot stays grey. The Agent tests' Record icon's dot does the same and
keeps its hover fill. (Nikolay, 2026-12-27)

```guard
src/frontend/styles/components/button.styl :: editor-control-hover(important = false)
src/frontend/styles/components/unified_diff.styl :: editor-control-hover()
src/frontend/styles/components/chronology.styl :: The shared button hover (D-104).
src/frontend/styles/components/chronology.styl :: mask-icon(ICON_CHEVRON_RIGHT)
src/frontend/styles/components/search_results.styl :: .fif-option.fif-option-on
src/frontend/styles/components/ns9_panes.styl :: .test-results-open-btn[data-ct-open-mode="record-and-open"]:not(.disabled):hover::before
src/frontend/styles/components/agent_harbor_tests.styl :: .ah-tests-icon-record:hover:not(:disabled)::before
```

### D-105: Switches, selected tabs and active fields follow the brand tint

A switch (`.ct-toggle`, `toggle.styl`) that is on now looks like a button that
is on (D-103) instead of the solid `surface/action/primary` indigo: its track
takes the same see-through brand fill and brand outline, and its thumb takes
the on button's text colour. The outline is drawn inside the track, so the
switch keeps its size and the thumb its place.

- dark: `brand-500` fill at 18 %, `brand-400` outline at 65 %, `brand-200`
  thumb
- light: `brand-600` fill at 12 %, `brand-600` outline at 50 %, `brand-800`
  thumb

Under the pointer the fill grows to 26 % / 18 %, as an on button's does. A
switch that is off keeps its grey track (D-40), its knob in the dark theme turns
from white to the subtle grey `text/primary/label-subtle` (#919191) so it no
longer looks active (light keeps its near-white knob, which a grey track
needs), and it gains the grey outline of a
button that is off, drawn the same way: `border/primary` (#565656 dark,
#a8a49c light). `border/secondary` was not used: in the light theme it is the
off track's own colour, and in the dark all but. Every switch in the app is this one
component — the Event Log filter's on/off, Agent settings' "Network access"
and the Agent tests' platform switches — so all of them change together.
A new switch uses `.ct-toggle`, never colours of its own. (Nikolay, 2026-12-22)

The selected tab of every segmented tab set (`segmented-tab()`,
`shared_widgets.styl`) takes the same tint (`segmented-tab-on()`): brand fill,
a 1px brand outline drawn inside the 20px tab, brand text — instead of the
raised `surface/base/card`. That covers Flow's Call / Line / Function, Search's
modes, the CI panel's status filter, the Terminal's Screen / Lines and its raw
All / stdout / stderr, the Extensions tabs and categories, and the Event Log
filter's Trace events / Recorded events. Flow's editor switcher
(`.ct-flow-switcher-btn`) drops its own blue for it too, and its words take
the tabs' weight, 300 dark / 400 light (they were 500, 600 when selected).

In the light theme every tab track's outline is `border/primary` (#a8a49c,
SEGMENTED_TRACK_BORDER), the grey of a button that is off. The shared control
outline, `border/secondary`, is #cfccc7 there, the track's own colour, so the
track had no visible edge. Dark keeps `border/secondary`.

A text field that is active — it has the caret, or holds text — shows the on
button's outline (`FIELD_ACTIVE_BORDER` = `ON_TINT_LINE`, `widget_constants.styl`:
`brand-400` at 65 % dark, `brand-600` at 50 % light) instead of the solid
`border/action` indigo. Only the outline: no tint fill, and the text keeps its
colour. That covers every `input` (the shared rule), the command prompt, Flow's
invocation field and loop-number fields, the editor's loop-number fields, the
bug-report box in the status bar, the Agent control centre's field, and the
Agent prompt's whole-box line while one of its fields has the caret (it was
solid `brand/600`). The blue keyboard-focus ring (`border/focus`, D-16) on
buttons and rows is not a field's active state and is unchanged. A field that
draws its own active border uses `FIELD_ACTIVE_BORDER`. (Nikolay, 2026-12-22)

Under the pointer a field's border is subtler: `border/primary` (#565656 dark,
#a8a49c light; `FIELD_HOVER_BORDER`, `widget_constants.styl`), one step above its resting
`border/secondary`, instead of the brighter `border/primary-hover` (#818181
dark, #959189 light). That covers the three shared field sizes, the command
prompt, the Event Log's Rows field, the Sequence Diagram's search, the
bug-report box and the Agent Changes text field. Buttons, pills, dropdowns
and checkboxes keep their hovers. (Nikolay, 2026-12-22)

Every tab sits 2px inside its track, on all four sides and between tabs
(SEGMENTED_INSET): 1px outline + 2px + 20px tab + 2px + 1px = a 26px track
(SEGMENTED_TRACK_HEIGHT). The Event Log filter draws its track itself and had
followed CONTROL_HEIGHT_MD, which became 24px in D-90 and left its tabs only
1px from the top and bottom; it now uses SEGMENTED_TRACK_HEIGHT.
(Nikolay, 2026-12-22)

```guard
src/frontend/styles/components/toggle.styl :: --ct-toggle-track-on: ON_TINT_FILL
src/frontend/styles/components/toggle.styl :: --ct-toggle-thumb-on: ON_TINT_TEXT
src/frontend/styles/components/toggle.styl :: --ct-toggle-line: BUTTON_BORDER_COLOR
src/frontend/styles/components/shared_widgets.styl :: segmented-tab-on()
src/frontend/styles/components/event_log.styl :: height: SEGMENTED_TRACK_HEIGHT
src/frontend/styles/components/flow.styl :: segmented-tab-on()
src/frontend/styles/components/widget_constants.styl :: FIELD_ACTIVE_BORDER = ON_TINT_LINE
src/frontend/styles/components/widget_constants.styl :: FIELD_HOVER_BORDER = colors-ui-border-primary
src/frontend/styles/components/input.styl :: border-color: FIELD_ACTIVE_BORDER !important
src/frontend/styles/components/command-palette.styl :: border-color: FIELD_ACTIVE_BORDER
src/frontend/styles/components/agent_activity.styl :: outline: SELECTED_PANEL_BORDER solid FIELD_ACTIVE_BORDER
src/frontend/styles/components/widget_constants.styl :: SEGMENTED_TRACK_BORDER = by-mode(CONTROL_BORDER_COLOR, colors-ui-border-primary)
src/frontend/styles/components/toggle.styl :: box-shadow: inset 0 0 0 0.0625rem var(--ct-toggle-line-on)
```

### D-106: The new-tab "+" is the Agent prompt's "+"

The "+" beside the command prompt in the caption bar, which opens a new trace
tab, already copied the Agent Activity prompt's "Add context" button (fill,
corners, picture). Two things had drifted since, and it now copies them too:

- its "+" is drawn at the 12px the file was made, through the Agent panel's
  own `AGENT_ADD_CONTEXT_ICON_SIZE` (D-93), not stretched to 16px, so the two
  can't drift apart again;
- under the pointer it takes the shared button hover (`control-button-hover()`,
  D-103), as the Agent "+" does, in place of the lighter tertiary grey.

It is a 28px square (`CONTROL_HEIGHT_LG`), the height of the command prompt
(⌘P) box beside it, so the two stand level; it was 24px. The "+" itself stays
12px, and its corners are the box's 4px: the tab bar that holds it, which
clips what overflows it, is 28px too (1px past the caption bar's row at top and
bottom, as the command prompt is), so it no longer shaves the "+" flat. The
tab-overflow button beside it, which copies the "+", takes the same size and
hover.
(Nikolay, 2026-12-22)

```guard
src/frontend/styles/components/session_tabs.styl :: background-size AGENT_ADD_CONTEXT_ICON_SIZE !important
src/frontend/styles/components/session_tabs.styl :: background-color CONTROL_HOVER_FILL !important
src/frontend/styles/components/session_tabs.styl :: width CONTROL_HEIGHT_LG !important
src/frontend/styles/components/session_tabs.styl :: margin-top -0.0625rem
```

### D-107: The View menu ticks the panels that are open

The View menu's panel rows (Filesystem to Agent Activity) carry a tick while
their panel is open, as View > Fonts and View > Theme tick the choice in force
(D-81). "Open" means:

- a panel in a tab group is open while it is there, also behind another tab;
- a panel on an edge strip (the right sidebar's Notifications, anything pinned
  to an edge) is open only while it is expanded by a click, docked or pinned
  open. A strip tab alone is how one opens it, and a hover preview goes away
  by itself, so neither ticks the row.

A click on a row does what it did: it opens the panel, or brings it forward
when it is already open; Notifications opens and closes. The ticks follow
every open, close, pin, unpin, expand and collapse (`ct:layoutUpdated` and the
auto-hide state's change hook, coalesced to one refresh per task, about
0.05 ms). The native macOS menu is re-sent only when a tick changed; the
in-page menu on Linux and Windows asks the same check each time it draws.
Desktop only, like Theme: the shared tree (`product_menu`) keeps plain items,
because the terminal and GPUI front ends do not tick panels. The rows and the
panel each opens are `PanelMenuRows` in `ui/panel_menu.nim`.

The same round fixes the macOS menu dropping `&` from labels ("Breakpoints
Tracepoints"): Electron reads a single `&` as a mnemonic marker, so the native
menu writes it as `&&`. (Nikolay, 2026-12-22)

```guard
src/frontend/ui/panel_menu.nim :: proc markPanelsChecked*(node: MenuNode; data: Data): bool =
src/frontend/ui/panel_menu.nim :: if panel.content == content and isPanelPinnedOpen(panel):
src/frontend/ui/menu.nim :: elif isPanelAction(node): isPanelChecked(data, node)
src/frontend/ui/layout.nim :: requestPanelTicks()
src/frontend/ui_js.nim :: discard markPanelsChecked(result, data)
src/frontend/index/menu.nim :: cstring(($name).replace("&", "&&"))
```

### D-108: An icon button inside another control is a grey icon, lighter on hover

An icon button that sits inside another control — the remove ⊗ on an Agent
Activity context chip or pasted image, the clear button inside the Chronology,
Event Log and Find in Files search fields — is only its icon: no outline, no
fill. The icon is grey at rest and lighter under the pointer
(`inset-icon-color()`, button.styl): in the dark theme `text/primary/label-subtle`
(#919191) → `icon/primary/default-hover` (#f3f3f3); in the light theme
`icon/primary/subtle` → `icon/primary/subtle-hover`. Every one draws the
Design System's circled × (`ICON_DELETE_CIRCLE`), 20px on a chip, 16px in a
20px box in a field. The search clears were a raised, outlined circle around a
typed "×" (Chronology, Event Log) and a plain × with a hover fill (Find in
Files). A new remove or clear button inside a control takes
`inset-icon-color()`. (Nikolay, 2026-12-22)

```guard
src/frontend/styles/components/button.styl :: INSET_ICON_COLOR = by-mode(colors-ui-text-primary-label-subtle, colors-ui-icon-primary-subtle)
src/frontend/styles/components/agent_activity.styl :: inset-icon-color()
src/frontend/styles/components/chronology.styl :: button-icon(ICON_DELETE_CIRCLE)
src/frontend/styles/components/event_log.styl :: inset-icon-color()
src/frontend/styles/components/search_results.styl :: button-icon(ICON_DELETE_CIRCLE)
```

### D-109: The Unified Diff's right-click menu is the code editor's menu

The Flow display modes (Default / Inline / Timeline, Before / After, label
position, Set as Default) sit in the right-click menu of two places, and each
drew its own menu. The code editor uses the app's menu (`#context-menu-container`,
14px text, 36px rows, as wide as its rows); the Unified Diff drew a smaller
copy (`.ct-omni-context-menu`: 12px text, 31px rows, 232–304px wide, lighter
background with a large shadow, a "This editor only · Esc or click outside to
close" note at the bottom). Its shortcut names were the short ones
("Ctrl+Click"); the editor's were long ("<Middle click on line>,
CTRL+<click on line>").

One menu now, taking from each what Nikolay chose:

- **Look: the app menu's.** The diff menu's rows, section headers and dividers
  carry the shared classes (`ct-menu-item`, `ct-menu-item-label`,
  `ct-menu-item-sublabel`, `ct-menu-section-header`, `ct-menu-separator`), so
  the same rules draw both: 14px text, 36px rows, the dropdown hover. Its frame
  is the shared menu surface (`dropdown-surface()`): the menu background, the
  hairline edge, no shadow, the 4px inset. It is as wide as its longest row.
- **No note at the bottom.**
- **No grey band under a section name.** The rows paint their own colour
  (`colors-ui-surface-base-raised`); the section names (OMNISCIENCE · THIS
  EDITOR, VALUES) and the space around each divider had none, so the menu's
  background showed through them as a grey band. They take the rows' colour
  now; a divider is one painted box (its 1px line, 4px in from the rows'
  sides, with 4px of row colour above and below).
- **Shortcut names: the short ones, everywhere the menu is printed** — the
  desktop editor (`ui/editor.nim`), the diff (`ui/flow_display_modes_editor.nim`)
  and the menu model the terminal and other front ends share
  (`headless_app/pane_clicks.nim`):

  | Row | Was | Now |
  |---|---|---|
  | Jump to line | `<Middle click on line>, CTRL+<click on line>` | `Ctrl+Click` |
  | Run to Cursor | `CTRL+F10` | `Ctrl+F10` |
  | Jump to call (and forward / backward) | `CTRL+ALT+<click function name>` | `Ctrl+Alt+Click` |
  | Add breakpoint | `<click left of the line number>` | `Click gutter` |
  | Delete breakpoint | `<click on the red dot>` | `Click dot` |
  | Add tracepoint | `Enter<on line>` | `Enter` |
  | Copy (diff only) | `Ctrl+C` | none, as in the editor |

- **The Flow part is unchanged** in both: OMNISCIENCE · THIS EDITOR, VALUES,
  Align labels in column / After code, Set as Default.

Each place keeps its own list of actions. (Nikolay, 2026-12-22)

```guard
src/frontend/ui/flow_display_modes_editor.nim :: "ct-omni-ctx-item ct-menu-item is-editor-action"
src/frontend/ui/flow_display_modes_editor.nim :: "ct-omni-ctx-hint ct-menu-item-sublabel"
src/frontend/styles/components/flow.styl :: ONE MENU (D-109)
src/frontend/ui/editor.nim :: hint: "Click gutter",
src/frontend/headless_app/pane_clicks.nim :: hint = "Ctrl+Click"),
src/frontend/styles/components/flow.styl :: background-image: linear-gradient(colors-ui-border-secondary, colors-ui-border-secondary)
```

### D-110: Fold-outs, filter chips and in-code toggles that are on take the brand tint

The Event Log's **Messages** header, open, now looks like every other button
that is on (D-103): the see-through brand fill, the brand outline, and its
word, chevron and count in brand colour. It had kept D-66's brand outline
alone, the last look from before D-103 in that toolbar, beside Filter and
Columns that already had the tint (Nikolay, 2026-12-23: "doesn't adopt the
new buttons style").

A sweep of every on / open / selected state in the stylesheets found the
other controls that still drew an older "on". They take the same tint
(`control-button-active()`, button.styl):

- the Sequence Diagram's severity counter chips and its filter chips, when
  their filter is on (the error and warning chips keep their own red and
  amber on top, as before)
- the Chronology's filter chips (it was the raised card fill and a grey line)
- the value-origin button in code, while its chain is open
- the in-code icon toggles (`editor-icon-button()`, D-55): the code editor's
  Find toggles (Aa, ab, .*) and Flow's value buttons. They have no border, so
  the 1px brand line is drawn inside the edge, as on a selected segmented tab
- the dropdown buttons that drew their own open look: the Call Trace's process
  picker, the VCS panel's branch button and the new-recording form's recorder
  dropdown
- Variables' "Hide watches from other processes" toggle (it was the card fill;
  since D-127 not a button; since D-137 a checkbox with its words)
- the Agent prompt's "+" while its menu is open (it was the hover fill)

`control-active-line()` and `button-active-line()` are removed: nothing uses
them now. `BUTTON_ACTIVE_COLOR` stays only where a line is not an "on" state:
the "Running…" test button (busy), the video picker's frame and the Sequence
Diagram's participant underline.

Left as they are, because they are a different kind of control, each to
decide separately: list and tree rows that are selected (a row highlight, not
a button), the session and panel tabs, the Request panel's underlined detail
tabs, the numbered trace sub-tab pills (solid brand fill), the status bar's
collaboration menu, the side strips' tab-list button and the Sequence
Diagram's participant filter (an underline under a column head). A new
control that can be on, open or pressed uses `control-button-active()`, never
a colour of its own. (Nikolay, 2026-12-23)

```guard
src/frontend/styles/components/event_log_messages.styl :: control-button-active()
src/frontend/styles/components/sequence_diagram.styl :: control-button-active()
src/frontend/styles/components/chronology.styl :: .ct-chron-chip--active
src/frontend/styles/components/button.styl :: box-shadow: inset 0 0 0 CONTROL_BORDER_WIDTH ON_TINT_LINE !important
src/frontend/styles/components/calltrace.styl :: control-button-active()
src/frontend/styles/components/vcs.styl :: control-button-active()
src/frontend/styles/components/state.styl :: "Hide watches from other processes": D-137
src/frontend/styles/components/welcome_screen.styl :: control-button-active()
src/frontend/styles/components/agent_harbor_composer.styl :: control-button-active()
```

### D-112: The ⌘P box finds what you typed and says what it found

The ⌘P box (command palette) had small faults that made it look broken
(review, 2026-12-23). Fixed together, keeping its current look:

- **Files show the name, then the folder.** A file row was the whole path
  from the disk's root. It is now the file name, with the folder inside the
  project after it in the dim sublabel (the project's name for a file at its
  top). Typing matches the path inside the project only, without typos, so
  "main" no longer brings up a dozen near-misses.
- **The letters that matched are in the brand colour**
  (`colors-ui-text-primary-active`), in file, command and symbol rows.
- **Typed text is not drawn twice.** The grey hint after the typed text
  (Tab completes it) used to repaint the typed letters too, so they looked
  bold. The hint now shows only when it starts with exactly what was typed;
  Tab completes with the proper capitals (":vi" + Tab gives ":View: ").
- **":" on its own lists every command**, in menu order. A menu folder
  (CodeTracer, File, View…) has a chevron at its right; Enter or a click opens
  its items in the box instead of closing it. macOS system menu items
  (Select All, Hide Others…) are not listed: they do nothing here.
- **Message rows are not results.** "Type the text to find in all files",
  "This recording has no symbol index yet" and the build-task warning are drawn
  in the subtle colour, are never chosen, are skipped by ↑ ↓, and do nothing on
  Enter or a click.
- **":grep" says what Enter will do**: one row, "Search all files for “X”",
  with "Find in Files" after it. Enter shows the matches in Find in Files.
- **Nothing found says what found nothing**: "No files match “x”", "No
  commands match “x”", "No symbols match “x”". The message sits in the shared
  dropdown frame (`dropdown-surface()`), at the gap every dropdown keeps below
  its field, one row high, with no shadow or extra border.
- **The list has room for whole rows** (36px each, plus the 4px inset), so a
  short list has no stray scrollbar. (8 rows here; D-113 makes it ten rows
  plus two section headings.)
- **A menu's "›" is drawn in the icon colour** (D-86): #C8C8C8 in the dark
  theme, the row's text colour in the light one. It was a fixed #DDDDDD
  drawing that all but vanished on the light theme's rows. One rule in the
  shared menu row, so every menu with a "›" changes with the palette.

The bigger redesign (a start screen with recent files and the list of modes,
section headers, key hints) is D-113. (Nikolay, 2026-12-23)

```guard
src/frontend/viewmodel/views/isonim_command_palette_view.nim :: parts.add "command-note"
src/frontend/viewmodel/views/isonim_command_palette_view.nim :: span(class = "command-result-match"):
src/frontend/viewmodel/views/isonim_command_palette_view.nim :: span(class = "ct-menu-item-trailing"):
src/frontend/styles/components/command-palette.styl :: .command-input-placeholder-typed
src/frontend/ui_js.nim :: if not node.role.isNil and node.role.len > 0:
src/frontend/ui/command.nim :: Search all files for \u201C{pattern}\u201D
src/frontend/viewmodel/viewmodels/fuzzy_marks.nim :: proc matchPositions*(target, query: string): seq[int] =
src/frontend/styles/components/menu_item.styl :: stroke='black' stroke-linejoin='round'/%3E%3C/svg%3E")
```

### D-113: The ⌘P box opens on a start screen, with headed sections

The redesign of the ⌘P box (command palette), on top of D-112's fixes, as the
review proposed it and Nikolay chose (2026-12-23/24: recent files and the
modes on the start screen; the list as wide as the box; the detail on the
same line as the name; section headings; no key hints — first on the start
screen only, then removed, 2026-12-24).
The box, its size and its place stay as they are (D-106), and every row is
still the design system's menu row (36px, 14px, the 4px inset).

- **The start screen.** The box lists something the moment it opens; it was
  empty until a key was typed. First "Recent files": up to three files opened
  in this window, newest first (or, before any, the files open in the
  editor). Then "Search for": Commands `:`, Symbols `:sym`, Text in all files
  `:grep`, Build tasks `:build:`, Ask the agent `/ai`. Choosing a mode types
  its prefix into the field, so the prefixes teach themselves. The recent
  files last while the window is open; a restart starts the list afresh.
- **Every row: name, dim detail, and its right side. No icon.** The rows
  had a design-system icon on the left for a day; Nikolay had them removed
  (2026-12-24: "remove the icons on the left"). A message row shows its kind
  by its colour (D-112). The detail is right after the name, dim: a file's folder, the menu
  a command is in, a build task's command (in the code font), a symbol's kind
  and place. At the right: a command's shortcut (as every menu prints it,
  D-109), a pill (D-90) with a mode's prefix or a build task's "default", or
  a folder's chevron.
- **Section headings**, quiet and in sentence case: Recent files, Search for,
  Files, Commands (or the folder's name inside `:View: `), Symbols, Build
  tasks. While searching, a heading also counts its rows.
- **A search is never a dead end.** Nothing found says what found nothing,
  then offers the other searches for the same text: "Search commands for “x”"
  (types `:x`) and "Search the text for “x”" (runs `:grep x`). A recording
  with no symbol index says so and offers "Search
  the text for “x” instead".
- **The list is as tall as ten rows and two headings**, so the start screen
  never scrolls. The arrow keys keep the chosen row in view measuring the rows
  themselves, since headings make them uneven. While it scrolls, its scrollbar
  fills the whole strip beside the rows (the 4px inset and the 6px bar), not
  6px of it; D-114 made that the rule for every menu.
- **A click on a mode or a menu folder leaves the keyboard in the field**, so
  typing goes on and Esc still closes the box.

Not done here (engineering): remembering recent files across restarts,
ranking recently used commands first, and a "Searching…" state for slow
modes. The placeholder text is the omnibar's shared one (PLAT-49) and stays.

```guard
src/frontend/ui/command.nim :: proc startScreenResults(self: CommandPaletteComponent): seq[CommandPanelResult] =
src/frontend/ui/command.nim :: proc noMatchResults(value: string): seq[CommandPanelResult] =
src/frontend/ui/command.nim :: focusPaletteField(self.inputField.toJs)
src/frontend/renderer.nim :: firePaletteInput(data.ui.commandPalette.inputField.toJs)
src/frontend/utils.nim :: var recentSourcePaths*: seq[cstring]
src/frontend/ui_js.nim :: menu: (if parent.isNil or depth < 2: cstring"" else: parent.name),
src/frontend/viewmodel/views/isonim_command_palette_view.nim :: proc renderSectionHeader[R, N](r: R; title: string; count: int;
src/frontend/styles/components/command-palette.styl :: COMMAND_RESULTS_ROWS = 10
src/frontend/styles/components/command-palette.styl :: .command-result-tag
```

### D-114: Every menu has 6px corners, and its scrollbar fills its strip

Nikolay, 2026-12-24, after D-113: "6px corners and full scrollbar on all
dropdowns".

- **Corners.** Every menu box has DROPDOWN_RADIUS, 6px (D-61). The command
  palette's list still had 4px: `widget_constants.styl` kept the old
  `DROPDOWN_RADIUS = 0.25rem`, and a sheet that imports it after
  `shared_widgets.styl` takes that value. It is 6px now. The "show more lines"
  menu in Unified Diff (2px) and the two old Tracepoint menus (8px) set their
  own corners; they use DROPDOWN_RADIUS now.
- **Scrollbar.** Beside a menu's rows is a 10px strip: the 4px inset
  (DROPDOWN_INSET) and the 6px bar. The bar alone looked thinner than its own
  track, with an empty 4px gap next to the rows. While a menu scrolls, its
  right inset goes and its bar is the strip's full 10px (DROPDOWN_LANE_WIDTH).
  A menu that does not scroll keeps 4px on every side.
- **One rule, no script.** `dropdown-scroll-lane()` in `shared_widgets.styl`:
  a scroll-driven animation (`ct-dropdown-lane`) on the menu's own scroll
  timeline sets the right padding to 0, and a scroll timeline is only active
  while its box has something to scroll. `dropdown-surface-chrome()` and
  `dropdown-surface()` call it, so every menu built on them has it; the Call
  Trace process picker, which paints its own surface, calls it directly. The
  command palette's own script for this (D-113) is gone. `dropdown-surface()`
  declares the reveal and the lane in one `animation` list; with reduced
  motion the reveal goes and the lane stays.
- **Cost.** One small style pass per frame while a menu is being scrolled, no
  layout: 59 passes, 16ms in all, over 60 scroll steps on the palette.
  Needs Chromium 115+; every build ships Electron 40 or newer.

Not changed: the Agent Harbor inbox popover (a panel in a popover, 4px from
the control radius token) and the collaborators list inside the status-bar
popover (an inner list with no inset beside its bar).

```guard
src/frontend/styles/components/widget_constants.styl :: DROPDOWN_RADIUS = 0.375rem
src/frontend/styles/components/shared_widgets.styl :: DROPDOWN_LANE_WIDTH = DROPDOWN_INSET + DROPDOWN_SCROLLBAR_SIZE
src/frontend/styles/components/shared_widgets.styl :: animation: ct-dropdown-reveal 120ms ease-out, ct-dropdown-lane linear both
src/frontend/styles/components/shared_widgets.styl :: dropdown-scroll-lane(true)
src/frontend/styles/components/calltrace.styl :: dropdown-scroll-lane()
src/frontend/styles/components/unified_diff.styl :: border-radius DROPDOWN_RADIUS
```

### D-115: A Scratchpad row looks like Variables and says where and when it was taken

Nikolay, 2026-12-25, after the Scratchpad review of 2026-12-24 ("Proceed with
the proposed redesign of the Scratchpad").

- **The row is a Variables row.** Chevron column (20px, on every row, empty
  when there is nothing to open), the name in the identifier colour with no
  colon (D-27), the value in the value colour, cut with "…", and the × at the
  line's right end (D-54). Code and program data are 16px on a 24px line
  (D-58). The type left the row: it is in the tooltip, "name = value (Type)",
  in the code face (`ct-tooltip--code`, Space Mono 400). A list, tuple or
  object opens in place, its children 16px in per level.
- **Where and when.** Under each value, a 14px grey note (D-58's size for
  notes beside code): `main.rb:109 · tick 998`, the file and line it was
  pinned at and the recording's tick, as the Event Log numbers moments. A
  pinned value is a snapshot, and the panel now says of what. Only a sender
  that knows the moment gives one: the code's menu and Ctrl+click (the stop),
  a flow value (its step), a local added by name (the stop). A Call Trace
  argument, a Trace Log row or a Value History entry was read elsewhere and
  comes with no moment, so it gets no note rather than the stop's.
- **Readings in time order.** Pinning the same name again adds a reading to
  its row (as before), but readings are sorted by tick, not by the order they
  were pinned: `1002, 1004, 1005`, with the note `main.rb:128 · 3 readings`.
  The row opens into one line per reading: its loop pass ("pass 2", numbered
  as the flow's loop counter numbers passes) or its place ("#2"), its value,
  and its tick at the right end. Double-clicking a reading goes back to that
  moment. Rows keep no hover (D-64): the menu below offers the same.
- **Right-click menu.** The shared menu (D-30, D-114): Copy value, Copy name
  and value, Go to where it was taken (hint: the place; "Go to the last
  reading" on a row with several; greyed with a reason when the moment is not
  known), then Remove ("Remove this reading" on a reading) and Remove all.
- **Panel bar.** While anything is pinned, a 24px bar at the top: the count
  ("10 values") and the spec's "Clear" text button
  (`ct-button-text-md-tertiary`, 24px since D-121; it was the 20px xs).
- **Words.** The empty panel is the spec's sentence, verbatim: "Right-click
  on values in the Call Trace, Flow, or State panes to add them here for
  comparison." Comparing two chains reads "Comparing a and b" and a chain's
  last hop "ends at X", not "↔" and "[terminator] X". Comparison text is 14px
  (was 12px).

All of it follows Zahary's spec, codetracer-specs
`GUI/Core-Panes/Scratchpad-Pane.md`: one row per expression with its name,
value and ×, a "Clear" button, several readings as a comma-separated list
"to compare how a value changes over time" (so in time order), the empty
text, and complex values that open in place ("Proposed Enhancements").

Values stay in the value colour (orange in dark), as in Variables: there, blue
marks only a value that changed on the last step, which a snapshot cannot
have. The dead `#scratchpad` rules and the old history toggle went from
`scratchpad.styl`.

Not changed: lists that the backend sends with only their first four items, and
"Add value to scratchpad" missing from Variables' right-click menu (the spec
lists it as a way to add a value; an issue, not part of this change).

```guard
src/frontend/viewmodel/views/isonim_scratchpad_view.nim :: "Right-click on values in the Call Trace, Flow, or State panes to add " &
src/frontend/viewmodel/views/isonim_scratchpad_view.nim :: tdiv(class = "scratchpad-value-note"):
src/frontend/viewmodel/views/isonim_scratchpad_view.nim :: `data-ct-tooltip-code` = "1"):
src/frontend/viewmodel/views/isonim_scratchpad_view.nim :: tdiv(ref = barContainer, class = "scratchpad-bar hidden"):
src/frontend/viewmodel/viewmodels/scratchpad_vm.nim :: merged.readings.sort(readingOrder)
src/frontend/viewmodel/input/dom_pointer.nim :: ("scratchpad", "[data-scratchpad-entry]", "value"),
src/frontend/styles/components/scratchpad.styl :: SP_CHEVRON = VALUE_CHEVRON_COLUMN
src/frontend/styles/components/tooltip.styl :: .ct-tooltip--code
```

### D-116: Variables and Scratchpad rows start at the same place

Nikolay, 2026-12-25, comparing the two panels side by side: "a lack of
consistency".

- **One inset.** Scratchpad's rows and its bar ("10 values", "Clear") start
  8px from the panel edge, the panel inset every panel has (D-11), and the ×
  ends 8px from the right edge, where Variables ends its rows. They used to
  add 8px of their own on each side, left over from when pinned values were
  cards, so Scratchpad started 16px in and Variables 8px. A pinned chain's
  card keeps its own 8px padding, so its × sits 8px inside the card.
- **One chevron column.** Both panels keep a 20px column for the chevron on
  every row (the D-70 floor for a click target), empty when there is nothing
  to open, so every name starts 28px from the panel edge. Variables used to
  give the chevron 15px, and only on rows that open, so a plain value's name
  started where its neighbour's chevron did and names zigzagged between 8px
  and 23px. The column is one value, `VALUE_CHEVRON_COLUMN`, that both sheets
  read. Only Variables changed; Flow, Call Trace and the value pop-up keep
  their own rows.

```guard
src/frontend/styles/components/widget_constants.styl :: VALUE_CHEVRON_COLUMN = 1.25rem
src/frontend/styles/components/state.styl :: padding-left: VALUE_CHEVRON_COLUMN
src/frontend/styles/components/state.styl :: margin-left: (0 - VALUE_CHEVRON_COLUMN)
```

### D-117: The Call Trace follows its spec: chevrons, `name: value`, the spec's menu

Nikolay, 2026-12-25, after the Call Trace review (part77): "go with your
suggestions and follow Zahary's spec". The spec is codetracer-specs
`GUI/Core-Panes/Call-Trace-Pane.md`; its wording is used as written.

- **Rows.** A row is 24px tall and each level of calls is 20px further in
  (the spec's sizes; it used to be 8px). The row reads
  `name #N(arg: value, …) → result`: a colon and a space after each argument
  name, and an arrow before the result. The text is built once
  (`callRowSegments`), so the desktop, the terminal and the GPUI app read the
  same row. The call number (#N) and `self` stay.
- **No false `…`.** A row whose text fits shows no `…`. The check that
  decides used to count the row's characters in the interface font, which
  is wider than the code font the row is drawn in, so rows that fit got a
  `…` once they came near the edge. The row's box now has the code font,
  so the check measures what is drawn.
- **Colours.** Argument names, brackets and the arrow are the label grey.
  Argument values and the result are the orange Variables uses for values
  (`colors-ui-text-warning-primary`). This replaces the green arguments and
  blue results the row had (`CALLTRACE_ARGS_COLOR`,
  `CALLTRACE_RETURN_COLOR`). Those constants stay defined for D-78's guard
  but the row no longer reads them.
- **Chevrons.** The ⊟ / ⊞ boxes are the design system's chevrons (D-57):
  pointing right when the call is folded, down when it is open, in the icon
  grey. The chevron's line is 1px. It sits in a 14px square with a 1px
  outline and 2px corners, in the same colour as the chevron (Nikolay,
  2026-12-25), so a call that has calls reads as a button. The call the
  debugger is in has a yellow chevron and square. The tree's guide lines are
  1px too (were 0.5px), in the border grey, drawn on whole screen pixels.
  The square is filled with the panel's background (the row's hover or
  selected fill on those rows), so the guide line does not show through it. The click target is still
  20px wide (D-70). This replaces the two-colour box pictures for the rows.
  D-86's picture files stay.
- **Selection.** The selected row is no longer bold. In the light theme it
  takes the list's selected fill, so it no longer looks like a hovered row.
  There are no alternating row colours.
- **Menu.** A right-click on a row offers the spec's six entries, in its
  order and wording: Jump to Definition, Jump to Call Site, Expand All
  Children, Collapse, Add Arguments to Scratchpad, Copy Function Name. An
  entry that doesn't apply to the call is left out: a top-level call has no
  call site, a call that made no calls has nothing to expand, a call with no
  arguments has nothing to add. Collapse on a call whose children are already
  hidden stays in the menu but greyed, saying "Its calls are already hidden".
  - Jump to Definition opens the function's file at its line and doesn't move
    the debugger.
  - Jump to Call Site goes to the line in the caller that made the call: to
    the call, then one step out backwards.
  - The model is `callRowMenuOf`; the desktop and the WebAssembly panes both
    read it. A right-click on an argument keeps its own menu (Add value to
    scratchpad).
- **Search.** As the spec says, "matching entries are highlighted while
  non-matching entries are dimmed". A row matches when its name, an argument
  value or its result contains the text. Its name gets the editor's
  find-match fill, and every other row fades to 40 %: its text, its dot and
  the chevron's line and outline (part 81). The chevron square's fill stays
  solid, so the guide line stays hidden on a faded row too. The line under
  the field counts the matches ("9 matching calls"). The engine only searches
  names, so when it finds none but a shown row has the text in a value, the
  line says so ("No call names match “Ashford” · 12 calls here have it in a
  value"). Otherwise it says "No calls match “…”".
- **Click and keys.** One click on a row selects it and goes to that call.
  Once a click or Tab puts the focus in the pane, the arrow keys work:
  - ↑ ↓ move the selection.
  - → opens a folded call, then moves to its first child.
  - ← folds an open call, then moves to its caller.
- **Tooltip.** The row's tooltip ends with the file's last two path parts
  and the line ("Module#shipping_for — lib/pricing.rb:17"), not the full
  path.
- **Spacing.** The pane's top inset is 8px, like every panel (D-11). It used
  to add its own padding on top of that.

```guard
src/frontend/viewmodel/viewmodels/calltrace_vm.nim :: CallRowIndentPx* = 20
src/frontend/viewmodel/viewmodels/calltrace_vm.nim :: result.add CallSegment(kind: csPunct, text: ": ", arg: i + 1)
src/frontend/viewmodel/viewmodels/calltrace_vm.nim :: result.add CallSegment(kind: csReturnArrow, text: " → ")
src/frontend/viewmodel/viewmodels/calltrace_vm.nim :: cmJumpToDefinition = "Jump to Definition"
src/frontend/viewmodel/viewmodels/calltrace_vm.nim :: cmJumpToCallSite = "Jump to Call Site"
src/frontend/viewmodel/viewmodels/calltrace_vm.nim :: cmExpandAllChildren = "Expand All Children"
src/frontend/viewmodel/viewmodels/calltrace_vm.nim :: cmCollapse = "Collapse"
src/frontend/viewmodel/viewmodels/calltrace_vm.nim :: cmAddArgumentsToScratchpad = "Add Arguments to Scratchpad"
src/frontend/viewmodel/viewmodels/calltrace_vm.nim :: cmCopyFunctionName = "Copy Function Name"
src/frontend/styles/components/calltrace.styl :: mask: ICON_CHEVRON_RIGHT center / 1rem no-repeat
src/frontend/styles/components/calltrace.styl :: mask-image: ICON_CHEVRON_DOWN
src/frontend/styles/components/calltrace.styl :: color: colors-ui-icon-highlight-primary
src/frontend/styles/components/calltrace.styl :: border: 0.0625rem solid currentColor
src/frontend/styles/components/calltrace.styl :: shape-rendering: crispEdges
src/frontend/styles/components/calltrace.styl :: background-color: colors-ui-surface-base-panel
src/frontend/viewmodel/views/isonim_calltrace_view.nim :: r.setAttribute(line, "stroke-width", "1")
src/frontend/styles/components/calltrace.styl :: .calltrace-row.search-dim
src/frontend/styles/components/calltrace.styl :: .call-child-box > :not(.toggle-call),
src/frontend/styles/components/calltrace.styl :: border-color: unquote("color-mix(in srgb, currentColor 40%, transparent)")
src/frontend/styles/components/calltrace.styl :: background-color: colors-editor-surface-find-match
src/frontend/styles/components/calltrace.styl :: background: by-mode(colors-editor-surface-select, colors-ui-surface-primary-secondary-hover) !important
src/frontend/viewmodel/viewmodels/calltrace_navigation.nim :: if here.get.hasChildren and here.get.isExpanded:
```

### D-118: A value pinned from the code opens, and a narrow Scratchpad cuts names too

Nikolay, 2026-12-25, after checking part76 on Linux, where the Scratchpad is
narrow.

- **Pinned from the code, it opens.** "Add value to scratchpad" in the code's
  right-click menu pins the value as Variables holds it: its type and its
  parts, so a list, hash or object opens in the Scratchpad as it does in
  Variables. It used to pin the text only, so such a value had no chevron.
  It is the VS Code host's "Add to scratchpad" rule (a local or a watch of
  that name, as the State pane shows it).
- **Narrow panel: the value gives way first, then the name.** The rule of the
  value chips in the code (D-59): the value shortens with "…" first, down to
  its floor, then the name shortens with "…", down to its own. A floor is
  the whole text when it is short (a value of 8 characters or fewer, a name
  of 4 or fewer), else about three characters and "…". The value never
  disappears. Before, the name kept its whole width, so a long name pushed
  the value out of a narrow panel and was itself clipped with no "…"
  ("initial_shie", no value). The view sets the floors per row
  (`--sp-name-floor`, `--sp-value-floor`); the full name and value stay in
  the row's tooltip.

Variables follows the same rule since D-120.

```guard
src/frontend/ui/editor_points.nim :: entry.children = v.children
src/frontend/viewmodel/views/isonim_scratchpad_view.nim :: style = cutFloor("--sp-name-floor", row.expression, NameWholeUpTo)):
src/frontend/viewmodel/views/isonim_scratchpad_view.nim :: style = cutFloor("--sp-value-floor", cell, ValueWholeUpTo)):
src/frontend/styles/components/scratchpad.styl :: min-width: calc(var(--sp-value-floor, 0ch) + 0.625em)
```

### D-119: Value origin is a pane of the layout

Nikolay, 2026-12-25: he did not like how the Value origin panel pushed the
other panes. It was fixed to the window's right edge, and while it was open
the whole layout narrowed by its width (384px, or 40% of a small window), so
every pane from Files to the Event Log was squeezed. It was kept out of the
layout only to spare a saved-layout migration, which a new pane kind does not
need.

Value origin is now a pane of the layout (`Content.ValueOrigin`), with the
same logic and behaviour as every other pane:

- **Where it opens.** The first time, as a pane of its own right after the
  stack that holds Variables: beside Variables, not as a tab over it, so the
  variables stay in view while a hop is followed (a press on a hop moves the
  replay there, and Variables shows the values at that step). It takes its
  room from the panes of that row only, as GoldenLayout sizes any pane added
  to a row; the rest of the window keeps its widths.
- **Once open, an ordinary pane.** Its tab, title and × are GoldenLayout's.
  It can be dragged to another place, docked into another stack, resized and
  pinned like any pane. While it is open, a new "Show value origin" fills it
  where it is and brings it to the front of its stack; it does not open a
  second one.
- **Closing.** Its tab's × closes it, and so does Esc inside it (spec §13.0,
  "Esc dismisses the chain"). Either one dismisses the chain, so the next
  "Show value origin" opens the pane again.
- **Kept with the layout.** Like any pane, it is saved with the layout. A
  pane restored with nothing asked yet shows the shared empty message (D-78),
  centred: "Select a value to see its origin."

Its contents keep D-58's text sizes. The VS Code extension's panel has no
layout and keeps its drawn tab and × (D-58).

```guard
src/common/common_types/codetracer_features/frontend.nim :: ValueOrigin = 56
src/frontend/utils.nim :: elif content == Content.ValueOrigin:
src/frontend/ui/state.nim :: setPanelRenderer(Content.ValueOrigin,
src/frontend/ui/state.nim :: renderPanelDom(pane, vm, originSidePanelState, withTitle = false)
src/frontend/ui/state.nim :: method unregister*(self: ValueOriginComponent) =
src/frontend/styles/components/origin_chain_panel.styl :: body > #ct-origin-chain-side-panel
src/frontend/styles/components/empty_states.styl :: #ct-origin-chain-side-panel .ct-origin-side-empty
```

### D-120: A narrow Variables pane cuts names too

Nikolay, 2026-12-25: the Scratchpad rule (D-118) for Variables as well.

- **Narrow pane: the value gives way first, then the name**, each with "…",
  down to its floor: the whole text when short (a name of 4 characters or
  fewer with its ":", a value of 8 or fewer), else about three characters and
  "…". The value never disappears, and the history and origin buttons stay
  right after it, inside the pane. One rule for both panes
  (`views/value_cut.nim`).
- **What it replaces.** The name was never cut: on a narrow pane the whole
  list widened to the longest name plus 8 characters of the value and the
  pane scrolled sideways, with the buttons past its edge. The pane still
  scrolls sideways, but only when even the cut rows do not fit (below about
  180px with the showcase's names): the web fit pass (`table_fit_dom.fitState`)
  counts each row's name and value at their floors. This changes the floor
  of Horizontal-Overflow.md §5.5.3 ("the whole `name:`, none of it cut") for
  the web Variables pane only; the desktop (GPUI) and terminal front ends,
  which share `table_fit_plan`, keep the whole name.
- **The whole name is on hover**: the name's tooltip is now the name, then
  its type.
- **A cut floor is 4.2 characters**, not 4: a box exactly 4 characters wide
  held only two and the "…" ("@[…"), in Scratchpad too. A whole floor is
  exact, so at full width nothing moves.

```guard
src/frontend/viewmodel/views/isonim_state_view.nim :: cutFloor("--st-name-floor", item.name & ":", NameWholeUpTo + 1)
src/frontend/viewmodel/views/isonim_state_view.nim :: style = nameFloor(item())):
src/frontend/styles/components/table_overflow.styl :: min-width: "calc(%s + var(--st-name-floor, 0ch))" % VALUE_CHEVRON_COLUMN
src/frontend/viewmodel/views/table_fit_dom.nim :: valueFloorCells: floorCells(text, ValueWholeUpTo))
```

### D-121: Every panel keeps the same spacing, and a check measures it

Nikolay, 2026-12-25: the Scratchpad's "Clear" bar sat lower than the Call
Trace's search field beside it, after many rounds of fixing paddings one
panel at a time. He asked for absolute rules, and an end to the checks and
fixes. A measurement of every panel found ten that broke the same simple
rules, each in its own way:

| Panel | What was wrong |
|---|---|
| Scratchpad | first row 18px down (its own 8px on top of the body's), Clear 20px, 10px to the first value |
| Event Log | 4px from the toolbar to the table |
| Low Level Code | 13.5px down, a 20px Sync button |
| Terminal Output | 12px down |
| Shell | text 6px from the left edge, 0px on the right |
| Sequence Diagram | 15.5px down (a 40px bar with its controls centred) |
| CI | 16px down (a 40px bar) |
| Extensions | 16px down |
| Problems | 0px down: a coloured band flush with the panel's top |
| Requests | 6–12px from the filters to the line under them |

**The rules.** They hold for every panel: docked in the layout, in a
sidebar or status-bar strip, previewed on hover. Their only exceptions are
the code editor and the welcome screens.

1. **Top: 8px.** A panel's first row (its toolbar, or its first line of
   content when it has no toolbar) starts 8px below the panel's top. The
   panel body gives that 8px (`.lm_content`, `PANEL_INSET`, D-11); nothing in
   the panel adds space above its first row. In a strip panel the 8px counts
   from under the 4px resize handle.
2. **Toolbar: one 24px row.** The first row of controls (search field,
   buttons, sub-tabs, a count) is 24px tall (`CONTROL_HEIGHT_MD`). Its
   controls are 24px, on one line, 6px apart (`CONTROL_GAP`). A 20px
   control does not belong in a toolbar.
3. **Under the toolbar: 8px.** 8px from the toolbar to the panel's content,
   or to the line under the toolbar when it has one.
4. **Sides: 8px.** Text, controls and icons start 8px from the left edge and
   end 8px from the right (`PANEL_INSET`). Rows that fill with a colour on
   hover or selection may run edge to edge; their contents keep the 8px.
   Rows nested in a tree step in from there.
5. **No band at the top.** A header does not get a fill of its own to run
   flush with the panel's top. A line under the toolbar is enough.
6. **Nothing is cut.** No control, text, icon or bordered box loses part of
   itself to a box that hides its overflow. A toolbar row's height is a
   minimum, never a fixed size: a line under the row is part of its box, and
   a fixed 32px left the Sequence Diagram's 24px controls 23px, so the
   panel cut off their top edge (Nikolay, 2026-12-26). Rows scrolled partly
   out of a list are not cuts.
7. **The scrollbar starts under the header** (Nikolay, 2026-12-27: Low Level
   Code's bar ran up beside its "sync on" header). A panel's header never
   has a scrollbar beside it. A toolbar does not scroll away with the
   content: the panel's box does not scroll, its list does (CI's run list
   and sign-in card scroll under its Refresh row). A header pinned at the
   top of a list (`position: sticky`, the list's first child: Low Level
   Code's header, the Sequence Diagram's participants, the Tests panel's
   columns) has the list's bar start under it: `ui/panel_scrollbars.nim`
   (`pinnedHeadPx`) starts the drawn bar at the header's bottom edge.
   Group headers pinned while their group scrolls past (Unified Diff's file
   headers) are part of the list, not a header over it.

New toolbars take the shared row `.ct-panel-toolbar`
(`shared_components.styl`) and get these rules for free. Older toolbars keep
their own classes but now land on the same numbers.

**The check.** `ci/test/panel-spacing.cjs` opens each panel in a running
CodeTracer, measures where its first row, its controls and its content
actually land on screen, and fails on any panel that breaks a rule (with a
0.5px allowance for rounding). It looks for cuts (rule 6) twice: with the
panel at its place in the layout, and filled to the window. Run it after every change to a panel:
`node ci/test/panel-spacing.cjs --port <remote-debugging port>`. With the
old styles loaded it fails the ten panels above; with the new ones it passes
every panel the recording can show. Two shapes it reads as the rules mean
(part86, 2026-12-26, from Value origin): a card under the toolbar (a filled
box with rounded corners) is where the content starts, not the text 8px
inside it; and a breadcrumb trail (its controls inside a `<nav>`) grows from
the left, so it must not pass the 8px line on the right but need not reach it.
For rule 7 it fills each list that holds a pinned header with a tall block,
scrolls it 1px so the bar shows, and measures the drawn bar's top against
the header's bottom; a toolbar that shares its scrolling box with content
fails outright.

```guard
src/frontend/styles/components/shared_components.styl :: .ct-panel-toolbar
src/frontend/styles/components/shared_components.styl :: margin: 0 0 PANEL_INSET
src/frontend/viewmodel/views/isonim_event_log_view.nim :: "ct-flex ct-panel-toolbar "
src/frontend/styles/components/scratchpad.styl :: padding: 0 PANEL_INSET PANEL_INSET
src/frontend/viewmodel/views/isonim_scratchpad_view.nim :: ct-button-text-md-tertiary
src/frontend/styles/components/low_level_code.styl :: The panel's toolbar row (D-121)
src/frontend/styles/components/problems.styl :: The panel's toolbar row (D-121)
src/frontend/styles/components/sequence_diagram.styl :: The panel's toolbar row (D-121)
src/frontend/styles/components/sequence_diagram.styl :: A minimum, never a fixed height
src/frontend/styles/components/ci_panel.styl :: The panel's toolbar row (D-121)
src/frontend/styles/components/terminal.styl :: No top padding (D-121)
src/frontend/styles/components/shell.styl :: D-121: the status line and the rows start 8px from both sides
src/frontend/styles/components/extensions_page.styl :: D-121: no top padding
src/frontend/styles/components/request_panel.styl :: 8px under the controls to the line (D-121
ci/test/panel-spacing.cjs :: __ctPanelRules
ci/test/panel-spacing.cjs :: __ctFindCuts
ci/test/panel-spacing.cjs :: __ctFindScrollOverHeader
src/frontend/ui/panel_scrollbars.nim :: proc pinnedHeadPx
src/frontend/styles/components/ci_panel.styl :: The panel itself does not scroll
```

### D-122: A squeezed pane tab becomes a "⋯"

Nikolay, 2026-12-26: in a narrow group the tabs were cluttered, two of them
only a pin and an × with no name. His idea: when a tab gets too narrow for
its text and icons, turn it into an icon button with three dots, and show
what it hides in a tooltip.

- **A tab at the back becomes a "⋯"** when it cannot show its name and its
  icons: a 24px square with the design system's `tab-menu` icon, in the
  colour of a name at the back, brighter on hover. The tabs give way from
  the right. Its name is its tooltip (D-31), a click opens it, and its pin
  and close stay in its right-click menu.
- **Names are cut first**, with "…", down to three letters.
- **The front tab goes last.** It drops its pin and × first (same menu) and
  keeps its name; it becomes a "⋯" only when even three letters cannot fit.
  It fills the room the "⋯" tabs leave.
- **The strip always ends at the panel's edge.** When every tab is a "⋯"
  they share the strip: wider than 24px, or narrower, down to the 16px
  icon. A "⋯" in front of an empty gap drew the selected outline as a
  diagonal (the outline and the `:last-child` rules take the last tab to be
  flush with the panel).
- **No tab leaves its strip.** GoldenLayout moved the tabs that did not fit
  into its overflow list, which the app hides and cannot open: CI vanished
  from its group in a 1400px window, FILES and CI in a 1000px one. Its fit
  is replaced, and the native renderer, which copied it, uses the same one.
- **Cost:** a ResizeObserver and a MutationObserver per strip. Nothing runs
  while nothing changes; names are measured on a canvas. One limit stays: a
  group of three tabs narrower than about 56px still runs a little past its
  edge, each "⋯" being no narrower than its icon.

The fit is `ui/tab_fit.nim`, the look is in `golden_layout.styl`.

```guard
src/frontend/ui/tab_fit.nim :: steps.push([i, 'bare'], [i, 'dots']);
src/frontend/ui/tab_fit.nim :: if (dotsN === info.length) {
src/frontend/ui/tab_fit.nim :: proto.updateTabSizes = function () {
src/frontend/ui/layout.nim :: keepEveryTab(header)
src/frontend/ui/native_dock.nim :: keepEveryTabIn(tabsEl.toJs, tabs.toJs)
src/frontend/ui_js.nim :: installTabFit()
src/frontend/styles/components/golden_layout.styl :: flex: 0 0 var(--ct-tab-dots-width, CONTROL_HEIGHT_MD) !important
src/frontend/styles/components/golden_layout.styl :: Clicks go through to the tab
```

### D-123: The Call Trace cuts its rows AND scrolls sideways

Nikolay, 2026-12-26: "Why doesn't Call Trace have a horizontal scroll?" Under
Horizontal-Overflow §5.5.5 (OQ-H5) a row too long for the pane was cut with
"…", and the list scrolled sideways only when even a call's indent and name
did not fit, which in a normal pane never happens. His answer: keep the cut
rows, but scrolling is useful too; make the two work together. This amends
OQ-H5 on the desktop.

- **At rest nothing changes.** A row too long for the pane is cut with "…" at
  the pane's right edge, the call names stay in view, and the whole text is
  on hover, under the row on a click on the "…", and copied (§5.3).
- **A cut row makes the list scroll sideways.** Whenever a row on screen is
  cut, the list gets the horizontal scrollbar, and the wheel, Shift + wheel
  and a touchpad's sideways swipe move it. When nothing is cut there is no
  bar and the list sits at its left edge.
- **The cut follows the edge.** As the list scrolls right, each row shows
  the rest of its text, and its "…" stays at the pane's right edge until the
  row's end comes into view. Then the "…", the hover and the click on it go,
  as on any row that fits. So the "…" always means there is more.
- **The scroll reaches 320 characters** (`CallRevealMaxCells`), about three
  panes of a wide window. One huge argument (a 1735-character array in the
  showcase trace) made the scroll 17,000px wide and its thumb a sliver for
  every other row. A row longer than that still ends in "…" at the far right,
  and its whole text is one hover or one click away.
- **The far right leaves room for the "…"** (`CallRevealSlackCells`, 4
  characters) past the widest row. Without it the widest rows kept their
  "…" there: the marker itself made the row too long (part 87, found on
  Linux).
- **Same row, same look.** A row's cut depends only on the pane's width and
  where the list is scrolled to, never on which other rows are on screen,
  which was OQ-H5's reason for rejecting a scroll to the whole rows.
- **Cost:** a scroll that does not move the list sideways costs one read.
  A sideways one writes the width of the call boxes on screen once a frame
  (about 1.7ms a frame on this Mac, on top of the browser's own scrolling),
  and the "…" marks are re-read once the list rests, in both builds of
  the panes: the in-process one and the wasm-panes one the packaged app
  runs (`web_core_decorations.nim`; part 87, found on Linux). Up/down scrolling is
  unchanged, and there is no new graphics effect.

The desktop only. The terminal, GPUI and the native renderer keep OQ-H5 as
written. The spec's §5.5.5 is Zahary's and is to be amended there.
The plan is `views/table_fit_plan.nim` (`scrolls`, `revealPx`,
`edgeMaxWidthPx`), the drawing `views/table_fit_dom.nim`.

```guard
src/frontend/viewmodel/views/table_fit_plan.nim :: CallRevealMaxCells* = 320
src/frontend/viewmodel/views/table_fit_plan.nim :: CallRevealSlackCells* = 4
src/frontend/viewmodel/views/table_fit_plan.nim :: result.scrolls = result.fit.needPref > viewport and reveal > viewport
src/frontend/viewmodel/views/table_fit_dom.nim :: const mw = (edge + x) + 'px';
src/frontend/viewmodel/views/table_fit_dom.nim :: settleTimer = setTimeoutJs(settle, 120)))
src/frontend/viewmodel/views/isonim_calltrace_view.nim :: onRevealed = proc() = refreshTablePane(callPane))
src/frontend/web_core/web_core_decorations.nim :: onRevealed = proc() = refreshTablePane(callPane))
```

### D-124: The lines a value came through are marked in the code

Nikolay, 2026-12-26: the Value origin chain's hop marks in the code editor
had a place in the code (`ct-origin-hop-gutter`, `ct-origin-hop-line`) but no
look, so nothing showed; and when they did get a look they had to go when the
pane closed (#1030, spec §8.1). Spec §3.4 asks for "a subtle gutter glyph" on
each line a hop of the shown chain sits on.

- **The mark.** On each hop line, while the Value origin pane shows its
  chain: the line's NUMBER in the editor's accent
  (`colors-editor-action-primary`: indigo 400 dark, 600 light), and a faint
  tint of that accent across the whole row, gutter included (12 % dark, 9 %
  light: the strength of the Low Level Code panel's linked rows).
- **No lane of its own.** The gutter's lanes each have one owner
  (`text_editor.styl`, "THE GUTTER IS A ROW OF LANES"), and a glyph would have
  needed a new one, paid for in every file. The number and the row are
  already there: breakpoints, the ▶ arrow, the change bar and the fold
  chevron do not move.
- **On the current line** the tint is see-through, so the execution strip
  still shows beneath it and the ▶ stays; the number turns the accent.
- **Only while the pane shows the chain.** Closing it (its tab's × or Esc)
  takes the marks away in every open editor; showing a chain brings them
  back (`origin_chain_runtime.setOriginHopMarksVisible`).

```guard
src/frontend/styles/components/text_editor.styl :: ORIGIN_HOP_TINT = alpha(colors-editor-action-primary, by-mode(0.12, 0.09))
src/frontend/styles/components/text_editor.styl :: .monaco-editor .margin .margin-view-overlays .ct-origin-hop-margin > .line-numbers
src/frontend/ui/editor.nim :: marginClass: cstring"ct-origin-hop-margin",
src/frontend/ui/editor.nim :: if not originHopMarksVisible():
src/frontend/ui/state.nim :: setOriginHopMarksVisible(vm.sidePanelShown()), 0)
```

### D-125: A row wraps, not its words

Nikolay, 2026-12-27: the Verification pane's result read "Not / proved /
— 1s", one word per line, with the command's path beside it on the middle
line. The result was allowed to shrink and wrap while its neighbour kept its
place, so the browser squeezed the words instead of moving the path. He asked
for one rule for every text that does not have the width for one line: stay
on one line when it fits; otherwise go to 2, 3, 4 rows that stay readable.

- **One line while it fits.** A row of texts (a result and its detail, a
  summary and a legend, a location and a number) stays on one line while
  every piece fits.
- **Then whole pieces move.** When they do not fit, the later pieces move to
  the next line whole: the path under the result, the legend under the
  summary, the confidence under the location. A piece that moves lines up
  with the first text, not under the icon.
- **Words break last.** A text breaks into lines only when it alone is wider
  than the row. It never breaks beside a neighbour that could have moved.
  Labels on a fixed-height control (a button, a count) never break at all.
- **Program data on its own line is cut, not broken.** A command or path that
  has its own line is cut with "…" at the edge; its tooltip has the whole
  text (as D-118 / D-120 do for names).
- **The icon stays on the first line.** A status icon sits level with the
  first line of its text (top-aligned), not in the middle of a 3-line block.
- **How, in CSS.** The row is a wrapping flex row; each text piece's basis is
  its own width (`flex: 0 1 auto` or `1 1 auto`, `max-width: 100%`), never a
  `0` basis with `min-width: 0` next to a piece that will not shrink. A piece
  that may share the line only when enough of it shows gets a minimum (the
  Verification command: 10rem).
- **Where it applies today.** Verification result bar; Sequence Diagram
  footer (summary + legend; the legend's items also wrap, so nothing runs
  past the pane's edge); Value origin hop card (location + confidence);
  Problems bar (counts + filter buttons); VCS toolbar ("Unified Diff" and
  Refresh: Refresh takes a line of its own, at the left, in a narrow column;
  a button's label is cut with "…", never broken, part97); the Event Log
  toolbar (part119: in a pane too narrow for Find event's 6rem beside Sync
  Scroll, Filter and Columns, those move to a second line and the toolbar
  grows; before, the field's words ran over Sync Scroll).
- **Checked automatically.** `ci/test/panel-spacing.cjs` rule 6 opens every
  panel and fails when a text that would fit on one line of its row breaks
  into lines beside a neighbour, as the panel is and with each row squeezed
  to 320, 240 and 180px.

```guard
src/frontend/styles/components/verification.styl :: flex: 1 1 16rem
src/frontend/styles/components/verification.styl :: min-width: unquote("min(10rem, 100%)")
src/frontend/styles/components/sequence_diagram.styl :: .ct-seq-footer-summary
src/frontend/styles/components/origin_chain_panel.styl :: flex: 1 1 auto !important
src/frontend/styles/components/problems.styl :: D-125: the bar wraps, not the words.
src/frontend/styles/components/vcs.styl :: D-125, the row wraps, not its words
src/frontend/styles/components/event_log.styl :: D-125: the row wraps, not its pieces.
ci/test/panel-spacing.cjs :: globalThis.__ctFindSqueezes = function (c) {
```

### D-126: An Extensions category tab leads with its icon

Nikolay, 2026-12-27: the Extensions Marketplace's category tabs (All,
Installed, Updates, Visualizers, Languages, Debuggers, Tools, Themes) were
words only, hard to tell apart at a glance, and wrapped onto a second row in
a narrow tab. He asked for an option with icons and chose it.

- **An icon first.** Each category tab starts with its design-system icon
  from the extended icon set, 20px, in the tab's text colour: All
  `dashboard-layout-square`, Installed `validation-check-circle`, Updates
  `arrows-up-circle1`, Visualizers `content-chart`, Languages
  `text-formatting-translate`, Debuggers the bug icon (`ICON_BUG`), Tools
  `setting-wrench`, Themes `edit-color-palette`. A category the marketplace
  adds later shows the All icon until it gets its own.
- **The name is the tooltip.** Every tab has its name as its `title` (with
  the count, "Installed (3)") and as its `aria-label`.
- **The count is its own text.** Installed and Updates show how many after
  the name, as a quiet number (subtle text, tabular figures), not "(3)" glued
  to the name.
- **One row; narrow shows the icons.** The row never wraps. When the page is
  too narrow for every icon and name (under 48rem), the names drop and each
  tab is a 20px square with its icon; the tooltip names it.
- **The tooltip stays on the tab.** Moving the pointer from a control onto
  its own icon or label no longer closes the shared tooltip
  (`views/tooltips.nim`).
- **The selected tab's icon is brand too.** The selected tab's icon takes its
  name's colour, as a button that is on does (D-103): brand-200 in the dark
  theme, where D-86's one grey had left it #C8C8C8 beside a brand-200 name,
  and brand-800 in light, as before. It is set in `segmented-tab-on()`, so
  every selected tab with an icon does the same, and it stays brand under
  the pointer, like the name. (Nikolay, 2026-12-27, part101.)
- **Tab switchers are 26px.** Every tab switcher is `SEGMENTED_TRACK_HEIGHT`
  (20px tabs, a 2px inset, a 1px outline). Chronology's track was 24px and
  left its tabs 1px from the outline; Flow's tabs were 22px with 11.5px text,
  now 20px with 12px text.

```guard
src/frontend/viewmodel/views/isonim_extensions_page_view.nim :: "ct-ext-cat-icon ct-ext-cat-icon-" & cat.toLowerAscii())
src/frontend/viewmodel/views/isonim_extensions_page_view.nim :: r.setAttribute(btn, "aria-label", label)
src/frontend/styles/components/extensions_page.styl :: @container ct-ext-header (max-width: 48rem)
src/frontend/styles/components/extensions_page.styl :: ext-cat-icon(ICON_BUG)
src/frontend/styles/components/button.styl :: ICON_EXT_ALL = embedurl('../../../public/resources/shared/dashboard_layout_square.svg')
src/frontend/viewmodel/views/tooltips.nim :: if (current && current.how === 'pointer' && current.el.contains(ev.target)) return;
src/frontend/styles/components/chronology.styl :: height: SEGMENTED_TRACK_HEIGHT
src/frontend/styles/components/shared_widgets.styl :: --ct-icon-color: ON_TINT_TEXT
```

### D-127: A control that turns one setting on and off is a switch

> **Amended by D-137 (2026-12-28):** such a control is now a checkbox with
> its words, box first, not a switch. The rest below still holds (one
> control, words that never change, no box of its own, where it applies).

Nikolay, 2026-12-27, of the Low Level Code header's "sync on" button: "make
this component a switcher, not a button." A button that only turns a setting
on and off told its state two ways at once, neither clearly: its words
changed ("sync on" / "sync off", "Auto-switch: on") or it took the brand tint
of a button that is on (D-103). A switch says it with one thing everyone
reads the same way.

- **A switch with its words.** Such a control is the shared switch
  (`.ct-toggle`, `toggle.styl`, D-105) with its words before it, the whole
  row one click target and one keyboard stop: `.ct-switch-button`
  (`toggle.styl`), a `<button role="switch" aria-checked>`.
- **The words name the setting and never change.** "Sync", "Sync Scroll",
  "Follow Playhead", "Follow output", "Hide watches from other processes",
  "Auto-switch" (narrow: "Auto"). The switch alone says whether it is on.
- **No box of its own.** No outline, fill or brand tint: the switch is the
  state. 24px tall (the toolbar row, D-121), 6px between the words and the
  switch, the small switch (32 × 18px) fixed in rem so it is the same in a
  14px toolbar and a 12px one. The words take their toolbar's size, 300 in
  the dark theme. Under the pointer the words brighten and the track takes
  its hover step; keyboard focus is the shared focus line.
- **Where it applies today.** Low Level Code "Sync"; "Sync Scroll" in the
  Event Log, Chronology and Sequence Diagram; Sequence Diagram "Follow
  Playhead"; the CI log's "Follow output"; Variables' "Hide watches from
  other processes"; the Agent inbox's "Auto-switch" (panel and pop-over);
  the Terminal scrubber's "Raw bytes" (was an icon and "Raw").
- **Still buttons.** A control that picks one of two or more views or
  filters (Problems' filters, the Sequence Diagram and Chronology chips, Find
  in Files' Aa / ab / .*, Flow's Raw / Formatted, the Terminal's Hex /
  ASCII, VCS's Unified Diff), one that opens a menu, and a tool you hold on
  (the Terminal's cell picker) keep the button with the brand tint when on
  (D-103).
- **The terminal and native front ends** keep their words ("sync on",
  "Auto-switch: on"): a terminal has no switch to draw. The web test
  binding reads the switch's state and says it in those words, so the
  shared scenarios read the same on every front end.

```guard
src/frontend/styles/components/toggle.styl :: D-137 (amends D-127)
```

### D-128: A message says what happened in plain words, and what to do

Nikolay, 2026-12-27, of the Extensions page's "Marketplace unreachable at
https://marketplace.codetracer.com": "does this message need to be so
long?" Half of it was a web address the title row already shows beside
"Extensions Marketplace", and "unreachable" is a word from a network log.

- **Plain words, short.** A message says what happened as a person would
  say it, in one short line: "Can't reach the marketplace." It says what to
  do when the user can do something and the page does not already show it
  ("Install from the terminal: ct extensions install acme.lens"). When the
  action is a button right beside the message (Refresh), the message does
  not repeat it.
- **Technical words go to the log.** Web addresses, HTTP statuses, raw
  error text, checksums, file paths and ids the page already shows are not
  in the message. The page writes them to the log (`[extensions] …`, the
  developer console in the browser and desktop app, stderr in the native
  one), where someone fixing the problem looks. A file being installed is
  named by its file name, not its path.
- **One wording everywhere.** The Extensions page's messages are one list
  in `extensions_page_vm.nim` (`Msg…`), and `plainExtensionsError` turns
  the extensions client's terminal-style errors into them, so the desktop,
  native and browser front ends say the same thing. Anything it does not
  know still says what failed ("Couldn't install it. The log has the
  details."), never the raw text. The `ct extensions` command keeps its
  technical wording: it is read in a terminal.
- **The message and Refresh are one group.** They sit at the right of the
  title row and wrap to a line of their own together, so Refresh never
  stands alone under a message that fitted beside the title (D-125).
- **An empty list says why.** It said "No extensions match your filter."
  for every empty list, even under All with nothing typed, so the category
  tabs looked broken when the marketplace was simply not answering
  (Nikolay, 2026-12-28). Now, most specific first: a search with no match
  ("No extensions match your search."), Installed with nothing installed,
  the marketplace not answering ("Nothing to show until the marketplace
  answers. Try Refresh."), Updates with none ("Everything is up to date."),
  then an empty marketplace or category (`emptyListMessage`).
- **Tooltips too.** The Terminal's view tabs said "Alt Screen view" and
  "Lines stream view"; now "The full screen the program drew", "This
  recording never used the full screen" (Screen greyed) and "The output,
  line by line" (Nikolay, 2026-12-28).

```guard
src/frontend/viewmodel/viewmodels/extensions_page_vm.nim :: MsgMarketplaceUnreachable* = "Can't reach the marketplace."
src/frontend/viewmodel/viewmodels/extensions_page_vm.nim :: proc emptyListMessage*(query, category: string; marketplaceFailed: bool): string =
src/frontend/viewmodel/views/isonim_extensions_page_view.nim :: r.createTextNode(emptyListMessage(vm))
src/frontend/viewmodel/views/isonim_terminal_output_view.nim :: TermLinesTip* = "The output, line by line"
src/frontend/viewmodel/viewmodels/extensions_page_vm.nim :: proc plainExtensionsError*(raw: string; action: ExtensionsErrorAction;
src/frontend/ui/extensions_page.nim :: return ExtensionsSearchReply(ok: false, error: MsgMarketplaceUnreachable)
src/frontend/host/extensions_port_native.nim :: plainExtensionsError(raw, action, integrityFailure)
src/frontend/viewmodel/views/isonim_extensions_page_view.nim :: r.setAttribute(titleActions, "class", "ct-ext-title-actions")
src/frontend/styles/components/extensions_page.styl :: .ct-ext-title-actions
```

### D-129: The Trace Log and the Event Log are one kind of table

Nikolay, 2026-12-28: "trace log and event log should have similar design
no?" Both list moments of the recording (a tick, a place, some text), a
click on a row goes there, and the Event Log even shows the Trace Log's
stops as its `trace:` rows. They looked like two products: the Trace Log
had white mixed-case headings named "rr-ticks", 13px rows with a line under
each, a tick bar the same length on every row, no toolbar and no footer.

- **One table, each log's own columns.** The Trace Log is drawn as the Event
  Log is, and keeps the columns that make it worth having: Tick, Location,
  Function, Locals (the Event Log's are Tick, #, Location, Output).
- **The same headings.** Small upper-case Space Grotesk in the label grey, on
  a 28px strip with no fill and a 1px line under it, 8px under the toolbar.
  The time column is "Tick" in both.
- **The same rows.** 26px: the 16px code text on a 24px line (the size the
  Event Log, Call Trace, Variables and the editor use), then the tick's 2px
  bar on the row's bottom edge. No line between rows; the list hover; the
  row you went to in the editor's selection colour, as the Event Log's
  current event.
- **The same tick bar.** A grey bar of the whole recording, filled up to the
  stop, measured against the recording's end as the Event Log measures it.
  The Trace Log's rows had measured against a 100 000-tick placeholder, so
  every bar looked the same.
- **The same toolbar and footer.** The shared panel toolbar row (D-121) with
  the Event Log's Find field (here "Find result": the rows whose place,
  function or locals contain the text, with the "1 / 5" count and the clear
  ×), and the Rows footer ("Rows 1 to 5 of 5", the first field scrolls to a
  row). The Trace Log has no Filter (it has no kinds) and no Columns button
  (four columns, all needed).
- **The same empty message,** centred over the list under the headings
  (D-78). A search that hides every row says "Nothing matches the search."
- **Written once.** The headings and the footer are Stylus mixins in
  `event_log.styl` (`log-table-heading`, `log-table-heading-label`,
  `log-table-footer`) that both tables use; the Find field's rules name both
  panels. The Trace Log's rules moved from `tracepoint.styl` to
  `event_log.styl`, beside the table they copy.
- **Narrow panes.** Location and Function give way first, down to 48px each,
  so Locals keeps at least 96px; a heading that does not fit ends in "…".
  Narrower than those floors, every column shrinks (D-131).

`ci/test/panel-spacing.cjs` now treats a full-width strip with a line under
it and no fill (a table's headings) as the start of the content, as it
already treated a filled band; before, the Event Log passed only because a
column grip happened to start at the strip's top.

```guard
src/frontend/styles/components/event_log.styl :: log-table-heading-label()
src/frontend/styles/components/event_log.styl :: log-table-footer()
src/frontend/viewmodel/views/isonim_trace_log_view.nim :: const TraceLogColumnTitles* = ["Tick", "Location", "Function", "Locals"]
src/frontend/viewmodel/views/isonim_trace_log_view.nim :: tdiv(class = "ct-flex ct-panel-toolbar traceLog-toolbar"):
src/frontend/viewmodel/viewmodels/trace_log_vm.nim :: proc tickPercent*(vm: TraceLogVM; entry: TraceLogEntry): float =
```

### D-130: A fill must show

Nikolay, 2026-12-28, on the CI panel's "Sign in to CodeTracer CI" card:
the box behind `mcl auth login` was "slightly, almost invisible darker"; find
every such fill and make it "a bit darker so it's not in the spectrum where
it's there but not visible enough". The box was `surface/input/default`
(#242424) on the card's `surface/base/card` (#262626): 2 steps of 255. The
dark greys `base/panel` #282828, `base/card` #262626 and `input/default`
#242424 sit 2 steps apart, so a fill-only box made from one of them on
another cannot be seen.

The rule: a box that has no border and must still show as a box (a command
to type, a list well, a header band) takes `recessed-fill(on)`
(`defaults.styl`). It sits halfway (`RECESSED_STEP`, 50 %) from the surface
under it to `surface/base/canvas`, in both themes: #222222 on a dark panel,
#212121 on a dark card, #EAE8E6 on a light panel, #ECEAE8 on a light card.
That is the step the VCS working list and the BUILD history already took
(the full canvas read too dark there), now one helper. The box also gets a
very faint 1px line, drawn inside it so nothing moves (Nikolay, same day:
"add lighter very subtle border"): `recessed-edge(on)`, halfway from
`border/secondary` back to the surface under it — #313131 on a dark panel,
a little lighter than the box; #DFDDDA on a light panel, a little darker,
as a lighter line would not show there. Use the `recessed-box(on)` mixin,
which sets both. A band that runs the panel's whole width (a table's header
row, a group's header, a list well) keeps the fill but has no line at all,
around it or under it (Nikolay, same day: "leave the fill remove the
border"): `recessed-band(on)`. So the Requests table header is now the
darker band with no line under it, and the Problems and Unified Diff file
headers keep their own fills and lose the line under them. A box with a border
(cards, fields, the Trace Log counter, the process picker, the code
editor's find box) shows by its line and keeps its fill.

Changed: the CI sign-in command, the Call Trace search results, the
Agent Harbor Tests bands and file group headers; the VCS working list and
the BUILD history list now name the helper (same colour, no line); the
Requests header band. The Event Log / Trace Log headings keep D-129 (no fill,
a line under them). The Chronology view's header has the same faint band but
nothing in the app opens that view, so it is left.

```guard
src/frontend/styles/defaults.styl :: recessed-fill(on = colors-ui-surface-base-panel)
src/frontend/styles/defaults.styl :: RECESSED_STEP = 50
src/frontend/styles/defaults.styl :: mix-ink(colors-ui-border-secondary, on, 50)
src/frontend/styles/defaults.styl :: box-shadow: inset 0 0 0 0.0625rem recessed-edge(on)
src/frontend/styles/components/ci_panel.styl :: recessed-box(colors-ui-surface-base-card)
src/frontend/styles/components/calltrace.styl :: recessed-box()  // D-130
src/frontend/styles/components/agent_harbor_tests.styl :: recessed-band()  // D-130
src/frontend/styles/components/request_panel.styl :: recessed-band()
src/frontend/styles/defaults.styl :: recessed-band(on = colors-ui-surface-base-panel)
src/frontend/styles/components/vcs.styl :: recessed-band()
src/frontend/styles/components/status_bar.styl :: recessed-band()  // D-130
```

### D-131: The Trace Log's bars and columns work on every platform

Amends D-129. Part 108; found when part 106 was checked on Linux.

- **The bars know where the recording ends on Linux too.** On Linux the
  Event Log is drawn by the WebAssembly engine (`-d:ctWasmPanes`), so the
  page's own store never loaded an event row and never learned where the
  recording ends: every Trace Log bar was measured against the 100 000-tick
  placeholder and stayed empty, for good. Now the engine sends the end to the
  page whenever it learns more (`recordingEnd`), and the page raises its
  store's end with it (`ReplayDataStore.raiseRecordingEnd`, the same step the
  Event Log's rows take). As on the Mac, the bars fill once the Event Log has
  loaded.
- **The table fits a side strip.** A side strip's pane is about 219px; the
  columns' floors (80 + 48 + 48 + 96px) were wider than that, so Locals ran
  past the pane's edge. Each floor is now also a share of the width (tick
  30%, place 18%, function 18%, locals 34%), whichever is smaller, so the
  four columns always fit and each ends in "…". From about 270px of table up,
  nothing changes.

```guard
src/frontend/styles/components/event_log.styl :: TRACE_LOG_COLUMNS = unquote("minmax(min(5rem, 30%), 5rem) minmax(min(3rem, 18%), 10rem) minmax(min(3rem, 18%), 11.25rem) minmax(min(6rem, 34%), 1fr)")
src/frontend/viewmodel/store/replay_data_store.nim :: proc raiseRecordingEnd*(store: ReplayDataStore; ticks: uint64) =
src/frontend/web_core/web_core.nim :: hostActionRaw(cstring($(%*{"recordingEnd": BiggestInt(ending)})))
src/frontend/ui/panel_host.nim :: replay_data_store.raiseRecordingEnd(session.store, uint64(ending))
```

### D-132: A tab switcher's track has no fill

Nikolay, 2026-12-28, of the Terminal's Screen | Lines: "this element still
has a darker fill … adapt it to the new more subtle style." The Extensions
page had tried tabs with no track fill since 2026-12-27 (a trial on its two
tab sets only); every other tab switcher still sat in a dark, recessed track
(D-44: `surface/base/raised` in dark, `surface/primary/tertiary` in light),
which read as a heavy slab beside the outlined buttons around it.

- **Outline only.** The track keeps its 1px outline (SEGMENTED_TRACK_BORDER,
  D-105), its 5px corners and its 2px inset, 26px tall; it has no fill, so it
  sits on the panel's own colour. The selected tab's brand tint (D-105) is
  the only filled thing in it.
- **Every tab switcher.** It is set once in `segmented-tabs()`
  (shared_widgets.styl): the Terminal's Screen | Lines and its Raw view's
  All / stdout / stderr, Search, Flow's Call / Line / Function, CI, and the
  Extensions categories and detail tabs (their trial overrides are gone).
  The three tracks drawn by hand follow it: the Event Log filter menu, Flow's
  switcher and Chronology's High-level | All (which also takes the shared
  outline colour).
- **The selected tab keeps its line after a click.** A tab clicked keeps
  the focus, and the app-wide "no focus ring on a mouse click" rule took
  every box-shadow away, so the selected tab lost its brand line (its
  outline is an inset box-shadow) until focus moved on. The line is now
  `!important`, as on a button that is on (D-110); the Tab key's blue ring
  still replaces it (`key-focus()`).
- **One hover.** An unselected tab under the pointer brightens its words
  and icon with no fill (the app-wide button hover); the selected tab does
  not change. Flow's switcher added a grey fill of its own, which matched
  the old track and would now show as a box; it is gone (Nikolay,
  2026-12-28).
- **Amends D-44 and D-105**, which gave the track its recessed fill.

```guard
src/frontend/styles/components/shared_widgets.styl :: D-132: no fill
src/frontend/styles/components/shared_widgets.styl :: box-shadow: inset 0 0 0 CONTROL_BORDER_WIDTH ON_TINT_LINE !important
src/frontend/styles/components/event_log.styl :: No fill, as `segmented-tabs()` (shared_widgets.styl, D-132).
src/frontend/styles/components/flow.styl :: D-132: no fill, as every tab track
src/frontend/styles/components/chronology.styl :: border: CONTROL_BORDER_WIDTH solid SEGMENTED_TRACK_BORDER
```

### D-133: An extension's icon is a soft tint of its colour, not a solid block

Part 111 (Nikolay, 2026-12-28: "make the avatars closer to our style,
opacity, border, smoother look").

- **The colour stays, softened.** The marketplace sends each extension its
  own colour, and it is the extension's identity, so the Extensions page
  keeps it. But a solid block of it (FG orange, RP rust, GB blue…) was the
  loudest thing on the page. The monogram now takes the design system's
  soft look, the same strengths as the brand tint of a control that is on
  (`ON_TINT_*`, D-103/D-105), worked out from the extension's colour:
  - fill: the colour at 18% (dark theme) / 12% (light)
  - a 1px line: the colour at 50% / 40%
  - initials: the colour mixed toward white (45% colour, dark theme) or
    toward black (70% colour, light theme), so they read on the tint
- **Softer corners.** 6px on the 32px list icon (was 4px), 8px on the 48px
  icon in the detail header (was 6px).
- **How.** The view sets the colour as `--ct-ext-color` on the monogram, not
  as its background; the stylesheet mixes it (`color-mix`). With no colour,
  the brand indigo is used.
- **Not the people avatar.** The design system's Avatar (round, grey, for a
  user or an agent) stays for people; an extension is a thing, so its icon
  keeps the rounded square and its colour.

```guard
src/frontend/styles/components/extensions_page.styl :: EXT_MONOGRAM_FILL = by-mode(ext-tint(18%), ext-tint(12%))
src/frontend/styles/components/extensions_page.styl :: EXT_MONOGRAM_LINE = by-mode(ext-tint(50%), ext-tint(40%))
src/frontend/viewmodel/views/isonim_extensions_page_view.nim :: r.setAttribute(icon, "style", "--ct-ext-color:" &
```

### D-134: Every tab switcher tells a screen reader what it is

Part 112 (Nikolay, 2026-12-28: "fix the tabs for screen readers").

A segmented tab switcher (`segmented-tabs()`, D-44/D-105/D-132) is the ARIA
tabs pattern (https://www.w3.org/WAI/ARIA/apg/patterns/tabs/). Before, a
screen reader heard only a row of loose buttons, with no word for which one
was chosen, and the arrow keys did nothing (Focus rule 12 was never applied
to them).

- **What it says.** The track is a tab list with a name ("Terminal view",
  "Extension categories", "Search mode"…); each tab is a tab, and the chosen
  one is "selected". A tab is never also "pressed" (`aria-pressed`, a toggle's
  state): the CI run-status filters, the Terminal's All / stdout / stderr and
  the editor's Flow switcher said "pressed" and now say "selected".
- **How it moves (Focus rules 6, 7, 12).** The set is one Tab stop, on the
  selected tab. Left and Right move to the next tab and choose it, Home and
  End go to the first and last; a disabled tab (Terminal Screen, when the
  recording never used the full screen) is skipped.
- **Where.** One helper marks them, `views/tab_list_a11y.nim`
  (`markTabList`, `markTab`, `ariaSelected`); `views/keyboard_focus.nim`
  handles the keys for every `[role="tablist"]` in the app, so a new tab
  switcher only needs the markup. Applied to the Extensions categories and
  detail tabs, Terminal view and output filters, Flow mode, Search mode, CI
  run status, Chronology importance, the Event Log filter menu, the Agent
  Activity Changes tabs and the editor's Flow display mode and values.
- **Looks unchanged.** Only words for screen readers and keys; nothing on
  screen moves or changes colour.
- **The Event Log Filter menu** (part 116, issue #1075). It opened when
  `Filter` got the focus and closed when `Filter` lost it, so the keyboard
  could never get inside, and its switch was hidden from screen readers. Now
  it is a dropdown like the others: a click, Enter, Space or ↓ opens it on
  the chosen tab (Tabbing past `Filter` no longer opens it); ← → move between
  the tabs, Tab goes on to the switch and the boxes, ↑ ↓ move between the
  boxes; Tab from the last stop goes on to what follows `Filter`; Escape or
  focus leaving closes it. Its tabs are a tab list of their own (the switch
  is beside it, not in it), and the real boxes and switch carry the state
  that is drawn. The desktop now runs the shared
  `event_log_filter_dropdown_setup.nim`, which the VS Code panel already
  used; its own copy is gone.

```guard
src/frontend/viewmodel/views/tab_list_a11y.nim :: r.setAttribute(list, "role", TabListRole)
src/frontend/viewmodel/views/tab_list_a11y.nim :: r.setAttribute(tab, "aria-selected", ariaSelected(selected))
src/frontend/viewmodel/views/keyboard_focus.nim :: { box: '[role="tablist"]', item: '[role="tab"]:not([disabled]):not([aria-disabled="true"])',
src/frontend/viewmodel/views/isonim_extensions_page_view.nim :: markTabList(r, catBar, "Extension categories")
src/frontend/viewmodel/views/isonim_extensions_page_view.nim :: markTabList(r, tabBar, "Extension details")
src/frontend/viewmodel/views/isonim_terminal_output_view.nim :: markTabList(r, viewSeg, "Terminal view")
src/frontend/viewmodel/views/isonim_terminal_output_view.nim :: markTabList(r, rawFilters, "Output shown")
src/frontend/viewmodel/views/isonim_ci_panel_view.nim :: role = "tab", `aria-selected` = ariaSelected(chosen),
src/frontend/viewmodel/views/isonim_flow_view.nim :: `aria-selected` = ariaSelected(vm.flowMode.val == fmCall),
src/frontend/viewmodel/views/isonim_search_view.nim :: `aria-selected` = ariaSelected(vm.mode.val == smCommand),
src/frontend/viewmodel/views/isonim_chronology_view.nim :: `aria-selected` = ariaSelected(imp == ifHighLevel),
src/frontend/viewmodel/views/isonim_event_log_filter_dropdown_view.nim :: `aria-selected` = ariaSelected(tab.isSelected),
src/frontend/viewmodel/views/isonim_agent_harbor_changes_view.nim :: role = "tab", `aria-selected` = ariaSelected(tab.active),
src/frontend/ui/flow_display_modes_editor.nim :: entry.el.setAttribute(cstring"aria-selected", cstring(ariaSelected(on)))
src/frontend/viewmodel/views/event_log_filter_dropdown_setup.nim :: if ev.key == "ArrowDown" or (ev.key == "Tab" and not ev.shiftKey and open):
src/frontend/viewmodel/views/event_log_filter_dropdown_setup.nim :: focusChosenTab(menuContainer())
src/frontend/viewmodel/views/isonim_event_log_filter_dropdown_view.nim :: tdiv(ref = tabsHost, class = "ct-filter-tabs", role = "tablist",
src/frontend/viewmodel/views/isonim_event_log_filter_dropdown_view.nim :: `aria-label` = FilterSwitchLabel)
src/frontend/viewmodel/views/isonim_event_log_filter_dropdown_view.nim :: syncFilterInputStates(container)
src/frontend/ui/event_log.nim :: from ../viewmodel/views/event_log_filter_dropdown_setup import setupFilterDropdown
```

### D-135: A filter tab that would show nothing is off; All is a word while there is room

Part 113 (Nikolay, 2026-12-28: "make the icon filters that won't give any
result disabled" and "make the first icon button a text button All if there
is space, and icon only when the panel is squeezed").

- **Off when empty.** A category tab on the Extensions page that would show
  an empty list is off: the disabled grey for its name and icon
  (`text/primary/disabled`, D-20: never the fill, never `opacity`), no hover
  change, a plain arrow pointer, and a click does nothing. Its tooltip says
  why in D-128's plain words: "Installed: No extensions installed yet.",
  "Updates: Everything is up to date.", "Tools: No extensions in this
  category yet." or, while the marketplace does not answer, "Can't load
  extensions right now."
- **How it knows.** The marketplace is asked for one category at a time, so
  the page keeps its last answer for All with no search (`wholeCatalog`) and
  checks each tab against it (`categoryHasResults`). Installed and Updates
  go by what is installed now. The search does not turn tabs off: a search
  is the server's, and a tab must not flicker while typing.
- **Always on:** All (where the page starts, and where the empty list says
  why), and the tab that is picked, even once it has become empty.
- **`aria-disabled`, not `disabled`.** A disabled button takes no pointer
  (`button:disabled`, button.styl), so it could not show its tooltip.
- **All is a word.** The All tab shows "All", not the grid of four squares,
  wherever there is room: beside the other tabs' icons and names on a wide
  page, and beside their icons alone on a narrower one. Only when the header
  is narrower than the icon row with the word in it (11.5rem, 185px) does
  All turn back into its icon, a 20px square like the others.

```guard
src/frontend/viewmodel/viewmodels/extensions_page_vm.nim :: proc categoryHasResults*(category: string; wholeCatalog: seq[ExtensionCardItem];
src/frontend/viewmodel/views/isonim_extensions_page_view.nim :: r.setAttribute(btn, "aria-disabled", "true")
src/frontend/styles/components/extensions_page.styl :: .ct-ext-categories > button[aria-disabled="true"]
src/frontend/styles/components/extensions_page.styl :: @container ct-ext-header (max-width: 11.5rem)
```

### D-136: The selected extension also has a 1px line down its left side

Part 114 (Nikolay, 2026-12-28: "add 1px vertical line on the left side of the
selected for additional marker").

- **What.** The selected row in the Extensions list keeps its selected fill
  (`surface/primary/secondary-hover`, D-64) and also gets a 1px line down
  its left side, so the pick reads at a glance, not only by a slightly
  lighter grey.
- **Colour.** The brand line that a selected tab or an on-button carries
  (`ON_TINT_LINE`, D-103/D-132): light indigo at 65% in the dark theme,
  indigo at 50% in the light theme. Hover does not change it.
- **One pixel in from the edge.** The panel you are working in draws its 1px
  frame (`.ct-selected-outline`) on top of the panel's outermost pixel, so a
  line on that pixel was hidden. The line sits on the next pixel, just inside
  the frame. When another panel is active (no frame), the edge pixel shows
  the row's fill and the line is still one pixel in.
- **How.** Two inset shadows on the row: the top one paints the edge pixel in
  the row's fill, the one under it the line. No layout change, nothing
  moves, nothing to animate.

```guard
src/frontend/styles/components/extensions_page.styl :: EXT_ROW_SELECTED_MARK = inset CONTROL_BORDER_WIDTH 0 0 EXT_ROW_SELECTED_BG, inset (CONTROL_BORDER_WIDTH * 2) 0 0 ON_TINT_LINE
src/frontend/styles/components/extensions_page.styl :: box-shadow: EXT_ROW_SELECTED_MARK
```

### D-137: One setting on or off is a checkbox, box first; a switch only between two states

Part 118. Nikolay, 2026-12-28, of the Sequence Diagram's "Follow Playhead"
and "Sync Scroll" switches: "Make these check boxes instead of switchers.
Place the check box first from the left then the description. For all such
cases use check box. Switcher use when there is 2 states that the user can
switch to. If its one state - check box." Amends D-127, which had made
these controls switches.

- **One setting on or off is a checkbox.** The box first, then its words;
  the whole row is one click target and one keyboard stop:
  `.ct-check-button` (`checkmark.styl`), a
  `<button role="checkbox" aria-checked>` holding the design system's
  Checkbox box (`.ct-checkmark`, 16px, `data-state="checked|unchecked"`)
  and `.ct-check-button-label`.
- **A switch only between two named states.** The switch (`.ct-toggle`,
  D-105) stays in the design system for a control that flips between two
  states the user picks between. A single setting is not that.
- **The box's hover and "on" are the buttons'.** (Nikolay, 2026-12-28:
  "make the check box hover and active states same as the buttons".) Under
  the pointer the box takes the buttons' hover fill (`CONTROL_HOVER_FILL`:
  white at 8 % in the dark theme, `surface/primary/default-hover` in the
  light), its border a step lighter. Ticked (or the indeterminate bar), it
  takes the brand tint of a button that is on (D-103, `ON_TINT_*`): brand
  fill, brand line, the mark in the on button's text colour; under the
  pointer the fill grows stronger, as an on button's does. This is the
  shared Checkbox (`checkmark.styl`), so every checkbox in the app has it,
  menus included. Disabled and error still win. The box at rest is
  unchanged (the Checkbox page's fill and 1px border).
- **In a toolbar the checkbox comes first.** A checkbox stands before the
  toolbar's buttons (after its find field, if it has one): the Event Log's
  Sync Scroll before Filter and Columns, Chronology's Sync Scroll before its
  controls, the CI log's Follow output before its search steps, Next error
  and Open trace, as the Sequence Diagram's Follow Playhead and Sync Scroll
  before Copy Mermaid (Nikolay, 2026-12-28: "arrange check box first").
- **A "copied" tick is the same tick.** After a copy, every copy button's
  icon is the Checkbox's tick on its brand-tint fill, as a ticked checkbox,
  with no line of its own (the button around it frames it; two lines read
  as a double border): `copied-tick()` in `checkmark.styl`. The Sequence
  Diagram's Copy Mermaid (icon-only in a narrow toolbar; it was the VCS
  panel's green tick and sat beside Follow Playhead and Sync Scroll), the
  VCS commit tooltip's copy (was the green ticked box) and the Agent
  Activity message copy (was a plain grey tick). Nikolay, 2026-12-28: "make
  the check for the copy icon button same as the others", "remove the inner
  border", "make the VCS and Agent copy ticks indigo too".
- **Kept from D-127.** The words name the setting and never change; the box
  alone says whether it is on. No box, fill or outline of the row's own.
  24px tall (D-121), 6px between box and words, the words at their
  toolbar's size and 300 in the dark theme. Under the pointer the words
  brighten and the box takes its hover step; keyboard focus is the shared
  focus line.
- **Where it applies today.** Low Level Code "Sync"; "Sync Scroll" in the
  Event Log, Chronology and Sequence Diagram; Sequence Diagram "Follow
  Playhead"; the CI log's "Follow output"; Variables' "Hide watches from
  other processes"; the Agent inbox's "Auto-switch" (panel and pop-over);
  the Terminal scrubber's "Raw bytes"; Agent Activity settings' "Network
  access" (was its words, then a switch at the row's right end); each
  platform in Agent Harbor Tests (the box before the platform's name).
- **Not yet.** The Event Log Filter menu's "On / Off" switch becomes a
  checkbox once part 116, which rewrites that menu, is merged.
- **The terminal and native front ends** keep their words ("sync on",
  "Auto-switch: on"), as under D-127. The web test binding reads the box's
  state and says it in those words.

```guard
src/frontend/styles/components/checkmark.styl :: D-137: a checkbox with its words, in a toolbar or a row
src/frontend/styles/components/checkmark.styl :: --ct-checkmark-bg: ON_TINT_FILL_HOVER
src/frontend/styles/components/checkmark.styl :: --ct-checkmark-bg: CONTROL_HOVER_FILL
src/frontend/styles/components/checkmark.styl :: copied-tick()
src/frontend/styles/components/sequence_diagram.styl :: copied-tick()
src/frontend/styles/components/vcs.styl :: copied-tick()
src/frontend/styles/components/agent_activity.styl :: copied-tick()
src/frontend/viewmodel/views/isonim_low_level_code_view.nim :: "low-level-code-sync ct-check-button "
src/frontend/viewmodel/views/isonim_event_log_view.nim :: "ct-check-button eventLog-sync-scroll-btn"
src/frontend/viewmodel/views/isonim_chronology_view.nim :: "ct-check-button ct-chron-sync-scroll-btn"
src/frontend/viewmodel/views/isonim_sequence_diagram_view.nim :: "ct-check-button ct-seq-follow-btn"
src/frontend/viewmodel/views/isonim_sequence_diagram_view.nim :: "ct-check-button ct-seq-sync-scroll-btn"
src/frontend/viewmodel/views/isonim_ci_log_tab_view.nim :: "ct-check-button ci-autotail-btn"
src/frontend/viewmodel/views/isonim_state_view.nim :: "ct-check-button hide-other-process-watches"
src/frontend/viewmodel/views/isonim_agent_harbor_inbox_view.nim :: "ct-check-button ah-auto-switch"
src/frontend/viewmodel/views/isonim_terminal_output_view.nim :: "ct-check-button terminal-raw-overlay-btn"
src/frontend/viewmodel/views/isonim_agent_activity_view.nim :: "ct-check-button agent-settings-toggle"
src/frontend/viewmodel/views/isonim_agent_harbor_tests_view.nim :: "ct-checkmark ah-tests-platform-box"
```

### D-138: The Keyboard shortcuts dialog is a design-system dialog you can search

Part 120. Nikolay, 2026-12-29: "redesign the keyboard shortcuts dialog",
after the 2026-12-28 check of areas never reviewed found it had no
stylesheet at all: the browser's own headings, a white "Close" button, each
preset's name and sentence run together ("CodeTracerWhat CodeTracer has
always bound…"), and the binding list as raw text ("move-char-left",
"base:editor", the full focus path as a heading). The spec
(`GUI/Keyboard-Shortcuts-System.md`, "Shortcut discovery") asks for "a
searchable shortcuts reference panel … all available shortcuts, their
current bindings, and which ones are active in the current context".

- **The app's dialog (D-80).** Panel surface, `border/secondary`, 16px
  corners (`DIALOG_RADIUS`), 24px padding, a dimmed backdrop (black at
  42 %), 44rem wide and a set height (52rem, less on a short window), so the
  search field stays put while the lists shrink as you type. The title
  (20px, heading-lg, 300 dark / 500 light) and the dialog × (D-80) on one
  row, then the search field, a line saying where "here" is ("Shortcuts
  that work here: Editor · main.rb"), then the lists, which scroll.
  `shortcut_dialog.styl`; the inline style the dialog was opened with is
  gone.
- **One close button.** The × in the title row; Escape closes too. No Close
  at the foot (Nikolay, 2026-12-29: "there are 2 close buttons, why?"): the
  dialog is a reference with nothing to confirm, so D-80's "with no main
  action, Close is primary" does not apply to it.
  The × is the design system's full-size close icon (`close-lg`: a 12px ×
  in its 16px frame, where panels use the 8px `close-sm`), and on hover the
  24px button fills a shade lighter in dark, a shade darker in light: every
  button's hover fill, `CONTROL_HOVER_FILL` (D-103) (Nikolay, 2026-12-29:
  "make the close icon 16x16px and make a hover on the button fill"). Other
  dialogs' × keep D-80's fill-less hover.
- **16px to read** (Nikolay, 2026-12-29: "if it's 14 make it 16"). Names,
  the search field and the preset tabs at 16px; group titles (14px
  capitals, on their box's line), notes, the preset's sentence and "where"
  words at 14px; rows 32px; key caps 24px tall
  with the code font at 14px.
- **Search first.** The panels' search field (magnifier, D-39) under the
  title, focused on opening. Typing narrows both lists to the rows whose
  name or keys hold the text; a group or section left empty hides with its
  heading; nothing left says "No shortcuts match “…”." While searching, the
  preset switcher and the notes step aside. The field's clear × is the
  design system's close icon in the icon grey. Escape closes the dialog
  (`dismissals`).
- **The stepping keys choice comes first, on its own.** First in the
  lists: the four presets (CodeTracer, VS Code, Browser-safe, None) as one
  tab-switcher track (D-132, the selected preset in the brand tint, D-105),
  centred, the chosen preset's sentence centred under them. No box and no
  visible label (Nikolay, 2026-12-29: "remove the border of this section,
  center the tabs, remove the title"): the sentence and the Stepping box
  under it say what the tabs choose; a screen reader still hears the tabs
  named "Stepping keys". Under the box the nine
  moves are a list group like the others, headed "Stepping", with the
  platform notes at its foot. A "Stepping" heading used to sit above the
  tabs and read as their title, and with None it headed nothing (Nikolay,
  2026-12-29: "What is this 'Stepping' title?"). With None there is no
  list and one sentence, the preset's own ("No stepping shortcuts are
  bound. The toolbar buttons and letter keys still work."); it
  used to be said twice. The Stepping list holds the chosen preset's keys
  only: a one-key binding (`n`, `r c`) belongs to no preset and is listed
  under Letter keys (with None and the code focused it showed `c`, `n`, `s`
  under "No stepping shortcuts are bound").
- **Then every shortcut here, in groups** (Nikolay, 2026-12-29: "organize
  them in some logic, use other IDEs for ideas"). Every binding live where
  the focus was (the spec's shortcut reference), sorted the way VS Code's
  and JetBrains' keyboard references sort theirs: Debugging, Letter keys,
  Values in code, General, Navigation, Search, Editing, Cursor and
  selection, Multiple cursors, Folding, Tabs, Panes and layout, View, Build
  and test, Lists, Other (`ShortcutCategories`, `shortcutCategory`). Each
  group is a box of its own: the shared control outline, 12px corners, 48px
  between boxes ("add more space between the categories"). Its title, in 14px capitals, sits centred on the box's top
  line, which breaks around it, with where it works in quiet words beside
  it ("in the editor", "yours · in the editor") (Nikolay, 2026-12-29: "each group …
  surrounded by border 12px corner radius and the title on the border").
  The layers keep the spec's order (your rows first, §5.1), each
  once; inside a layer the groups follow that list. "Letter keys" holds the
  one-key bindings (`n`, `g g`, `Shift+G`, `/`), which work only while you
  aren't typing (CUA-Keymap.md §4): listed apart, as editors list their
  Vim-style keys apart. A debugger row the Stepping list already shows is
  not drawn twice.
- **Choosing a preset keeps the dialog open.** The choice is marked at once
  and the dialog redraws with the new keys when `keybindings.json` reloads
  (`refreshShortcutsDialog`, from `onKeymapChanged`). It used to close.
- **One left and one right edge for every section** (Nikolay, 2026-12-29:
  "align all sections"). The title, the search field, the scope line, the
  presets (centred on the same middle) and every group box share the
  dialog's 24px padding on both sides. The scrollbar sits 1px inside the
  dialog's border ("move the scrollbar on the right 1px from the edge"),
  outside the boxes, and its room is kept when the list is too short to
  scroll, so nothing shifts sideways as you search.
- **A row lights up under the pointer** (Nikolay, 2026-12-29: "add hover
  effect on the rows"): the panels' row hover, `LIST_HOVER_BG` (D-64), square
  corners, running 8px past the text either side and stopping short of the
  box's line, so the eye can follow a name across to its keys. It is the one
  exception to D-64's "a row that does nothing when clicked has no hover":
  these rows do nothing when clicked, and are read across a wide gap.
- **A row is a name and its keys.** The name at the left, the keys at the
  right as key caps: one recessed box per key (D-130), a quiet "+" between
  keys. The "+" and the
  space between two-step chords stay real text, so a row still reads
  `Shift+F8` whole. An operation with no reading name of its own is said in
  words (`move-char-left` → "Move char left", "Re-record"). A key another row replaces
  is struck through, with "shadowed by your row N" (the spec's word, §5.6).
- **"with Fn", in words, not a warning sign.** On a Mac every F-key is a
  media key first, so its row says "with Fn" in quiet caption text just
  before the key caps — in the Stepping list and in the full list. Under the
  Stepping list one plain line says how to do without it ("To press F-keys
  without Fn, turn on “Use F1, F2, etc. keys as standard function keys” in
  System Settings › Keyboard."). The warning sign is gone: on a Mac it sat
  on every stepping row, read as "broken", and said nothing until the line
  under the list was found (Nikolay, 2026-12-29: "replace it with 'with
  Fn'").
- **The desktop app says nothing about a browser.** Nothing above the
  desktop app takes F5, F11 or F12, so there it never warns "taken by the
  browser" or "replaces reload", and the presets' sentences leave the
  browser out ("What CodeTracer has always bound: the function keys.").
  The browser build keeps those hints, as the same quiet words.
- **What did not load is a warning box** at the top of the lists (the
  `keybindings.json` load report, PLAT-68), in the warning text and line.
- **Keys keep this machine's names.** The stepping keys as before
  (`describeChord`: Cmd / Option on a Mac). The reference keeps the router's
  `Ctrl` on a Mac too, because there it IS the Control key (checked
  2026-12-29: Ctrl+P opens Go to File, Cmd+P does not); only `Alt` reads
  "Option", the same key.
- **No browser tooltips.** The names, presets and hints carry no `title`;
  what a tooltip said is on the page (the preset's sentence, the notes).

```guard
src/frontend/styles/codetracer.styl :: @import "components/shortcut_dialog"
src/frontend/styles/components/shortcut_dialog.styl :: The Keyboard shortcuts dialog (D-138)
src/frontend/styles/components/shortcut_dialog.styl :: border-radius: DIALOG_RADIUS
src/frontend/styles/components/shortcut_dialog.styl :: segmented-tabs()
src/frontend/styles/components/shortcut_dialog.styl :: recessed-box()
src/frontend/styles/components/shortcut_dialog.styl :: -webkit-mask: ICON_CLOSE_SM center / 1rem no-repeat
src/frontend/ui/shortcut_dialog.nim :: proc chordCaps*(chord, cls: string): DialogNode =
src/frontend/ui/shortcut_dialog.nim :: proc hazardNote*(h: ChordHazard): string =
src/frontend/ui/shortcut_dialog.nim :: "ct-input-panel ct-input-search-image kb-search"
src/frontend/styles/components/shortcut_dialog.styl :: KB_GROUP_GAP = 3rem
src/frontend/styles/components/shortcut_dialog.styl :: background: LIST_HOVER_BG
src/frontend/styles/components/shortcut_dialog.styl :: justify-content: center
src/frontend/styles/components/shortcut_dialog.styl :: font-size: 1rem
src/frontend/ui/shortcut_dialog.nim :: const ShortcutCategories* = [
src/frontend/ui/shortcut_dialog.nim :: proc referenceCategory*(operation, keyText: string): string =
src/frontend/ui/shortcut_dialog.nim :: ("role", "radiogroup"), ("aria-label", "Stepping keys")])
src/frontend/ui/shortcut_dialog.nim :: ("data-kb-close", "true")
src/frontend/ui/shortcut_dialog.nim :: of chMacFunctionRow: "with Fn"
src/frontend/ui/shortcut_dialog.nim :: proc dialogHazard*(chord: string; mac, desktop: bool): ChordHazard =
src/frontend/ui/shortcuts.nim :: desktop = inElectron)
src/frontend/styles/components/shortcut_dialog.styl :: .kb-key-hint
src/frontend/styles/components/shortcut_dialog.styl :: KB_GROUP_RADIUS = 0.75rem
src/frontend/styles/components/shortcut_dialog.styl :: padding-right: KB_PAD - KB_SCROLLBAR_INSET - PANEL_SCROLLBAR_SIZE
src/frontend/styles/components/shortcut_dialog.styl :: scrollbar-gutter: stable
src/frontend/styles/components/shortcut_dialog.styl :: mask-icon(ICON_CLOSE_LG, 1rem)
src/frontend/styles/components/button.styl :: ICON_CLOSE_LG = embedurl('../../../public/resources/shared/close_lg.svg') // icons-lg=close-lg
src/frontend/styles/components/shortcut_dialog.styl :: background: colors-ui-surface-base-panel
src/frontend/ui/shortcuts.nim :: proc filterShortcuts(host: Element; query: string) =
src/frontend/ui/shortcuts.nim :: proc refreshShortcutsDialog*() =
src/frontend/ui/shortcuts.nim :: registerDismissal(proc(): bool =
src/frontend/ui_js.nim :: refreshShortcutsDialog()
```

### D-139: A pill on a row that changes colour steps darker

Part 121. Nikolay, 2026-12-29, on the Low Level Code listing: "The hover is
too close to the pill, so the contrast is bad on hover with the pill. On some
other panels there is a solution for that. The pill gets darker on hover,
confirm and establish solution for this kind of contrast issues."

Measured in the app (dark): the panel is #282828, the pill (D-90,
`surface/primary/tertiary`) #333333, a row under the pointer (D-64,
`LIST_HOVER_BG`) #2F2F2F and the chosen row (`surface/primary/secondary-hover`)
#333333. So on a hovered row the "unmapped" pill was 4 shades off its row,
and on a chosen row it was the same grey and vanished. Confirmed: the
Command Palette already darkened its pill there (to the list's own ground),
while the Call Trace process picker did the opposite (it went lighter, to
`surface/primary/tertiary-hover`). Two answers to one problem; this is the one.

- **The rule.** A pill on a row that changes colour (under the pointer,
  chosen, the debugger's line, a cross-reference) steps DARKER there, in both
  themes, so it keeps its edge. At rest it keeps D-90's grey.
- **The colour.** Dark: the recessed fill (D-130, `recessed-fill()`), #222222,
  13 shades under a hovered row and 17 under a chosen one. Light: the pill
  grey's hover shade, `surface/primary/tertiary-hover` (#C5C2BC), 35 and 20
  under the rows; the recessed fill would be the row's own grey there. No new
  colour: both come from the `mapped` tokens.
- **One helper.** `ds-badge-on-row()` in `shared_widgets.styl` (the fill alone:
  `ds-badge-on-row-fill()`). A panel lists its rows' changed states and calls
  it on the pill inside:

      .my-row:hover, .my-row.selected
        .my-pill
          ds-badge-on-row()

- **Where (10 places).** Low Level Code (the mapping word: hover, chosen,
  cross-referenced, the debugger's line), Step List (call/return word: hover,
  current step), Cell History (kind and image pills), Pixel History (pass
  pill), Extensions list (Installed / Update / Disabled), CI rows (trace
  pill), Sequence Diagram (a participant's language), Agent Harbor tests
  (chips on a hovered or chosen test), and the two that had their own answer:
  Command Palette (was the list's ground) and Call Trace process picker (was
  lighter).
- **Checked, not changed.** Pills whose fill is not the row grey keep their
  look: Chronology and Event Log (raised/card fills, already darker than the
  row), Origin Chain and Requests (information tint), Agent Harbor inbox chips
  (`surface/primary/secondary`, already darker than the inbox row), the
  gutter card badge (a card, not a row), Verification chips (not in rows).
  Agent Activity's tool-call row changes its outline, not its fill.
- **A new pill on a row** calls `ds-badge-on-row()` for every state where the
  row's fill changes.

```guard
src/frontend/styles/components/shared_widgets.styl :: by-mode(recessed-fill(), colors-ui-surface-primary-tertiary-hover)
src/frontend/styles/components/shared_widgets.styl :: background: ds-badge-on-row-fill()
src/frontend/styles/components/low_level_code.styl :: .low-level-code .low-level-code-instruction.execution-pointer
src/frontend/styles/components/step_list.styl :: .active-step-line .step-line-kind
src/frontend/styles/components/cell_history.styl :: ds-badge-on-row()
src/frontend/styles/components/pixel_history.styl :: ds-badge-on-row()
src/frontend/styles/components/extensions_page.styl :: .ct-ext-card.selected .ct-ext-badge
src/frontend/styles/components/ci_panel.styl :: .ci-row.selected .ci-trace-pill
src/frontend/styles/components/sequence_diagram.styl :: .ct-seq-participant:hover .ct-seq-lang-pill
src/frontend/styles/components/agent_harbor_tests.styl :: .ah-tests-line.selected .ah-tests-chip
src/frontend/styles/components/command-palette.styl :: ds-badge-on-row()
src/frontend/styles/components/calltrace.styl :: ds-badge-on-row()
```

### D-140: An unticked checkbox has no dark fill

Part 122. Nikolay, 2026-12-29, on the Sync checkbox: "the check fill is too
dark find a lighter color from our design system". The shared checkbox's
empty box was filled with `surface/primary/default`, the Figma Checkbox
page's value. In the dark theme that token is the canvas colour (#1B1B1B),
the darkest background in the app, so on a panel (#282828) the box read as
a hole cut into it.

- **Dark theme: the panel's shade.** The unticked box fills with
  `surface/primary/secondary` (#282828), the panel's own colour, so only its
  1px outline (`border/primary`) shows. Chosen from three design-system
  fills shown side by side: `surface/input/default` (#242424, the text
  fields') was still dark; `surface/primary/tertiary` (#333333) raised the
  box and left the hover only a small step above it. Same direction as
  D-132: a control's track or box carries no dark fill of its own.
- **Light theme unchanged.** The box keeps `surface/primary/default`, the
  near-white it already had.
- **Everything else unchanged.** Hover (the buttons' hover fill, D-137),
  ticked (the brand tint, D-103), disabled and error keep their looks.
- **Every checkbox.** The fill is set once, on the shared `.ct-checkmark`
  (`checkmark.styl`); no checkbox draws its own box, so the change reaches
  every one (toolbars, menus, dialogs, Agent Harbor). In a menu, on the
  darker raised surface (#161616), the box shows a shade lighter than the
  menu.
- **Figma.** On the ❖ Checkbox page (node 69:2282, set 598:2395) the box's
  resting fill — the 18 variants of status default and error that used
  `surface/primary/default` — is bound to `surface/field/panel`: #282828 in
  Dark, #F7F6F4 in Light, the same pair the code draws with `by-mode()`.
  Hover and disabled keep their bindings. The ticked and half-ticked boxes
  now carry D-137's brand tint there too (Nikolay, 2026-12-29: "update the
  Figma ticked checkbox to the brand tint"): at rest, under the pointer and
  focused they are bound to D-103's variables, `surface/on-tint/default`
  (`surface/on-tint/hover` under the pointer), `border/on-tint` and
  `text/on-tint` for the mark, the code's `ON_TINT_*`; the focused box keeps
  its focus outline. Error and disabled are unchanged, as in the code.

```guard
src/frontend/styles/components/checkmark.styl :: CHECK_REST_FILL = by-mode(colors-ui-surface-primary-secondary, colors-ui-surface-primary-default)
```

### D-141: Pill text is 12px; a pill in capitals is 10px

Part 121. Nikolay, 2026-12-29, after asking the size of Low Level Code's
"unmapped" pill (10px): "make the pill text 12px everywhere". Amends D-90,
which set the pill label at 10px (`label/sm`); 12px is the interface's
smallest text everywhere else (D-117), and 10px read too small beside 14px
code.

- **The shared pill** (`ds-badge()`, `shared_widgets.styl`) writes its word at
  12px, `label/md` (was `label/sm`, 10px). Weight unchanged (300 dark, 400
  light). The capsule stays 18px tall, so the word now has 3px above and below.
  That covers about 25 pills: Low Level Code, Step List, Cell History, Pixel
  History, Extensions, CI, Command Palette, Call Trace process picker, Frame
  Viewer, Video Player, Verification, Sequence Diagram.
- **A pill in CAPITALS stays 10px** (Nikolay, 2026-12-29: "Make the pill with
  UPPERCASE text 10px"): capitals fill the line, so at 12px they shout next
  to the sentence-case pills. Three pills set `text-transform: uppercase`:
  Chronology's event badge, Requests' method badge (GET, POST) and Find in
  Files' field badge. They write 0.625rem (10px); Requests' was 0.9167em
  (11px). No other pill's word is written in capitals ("Live", "Read-only").
- **Hand-written pills** that set their own 10–11px now write 0.75rem (12px):
  the Chronology / Event Log search counts, Chronology process pill and its
  "before/after" badge, the Sequence Diagram tag, the editor's gutter card
  badge, Agent Activity's tool-call status and Agent Workspace's coverage and
  flow badges.
  Those that size to their text grow by about 2px. Pills that were already
  12px (Agent Harbor chips, Agent Activity's decision badge, Value origin's
  cross-process badge) are unchanged.
- **Find in Files' badge** keeps its 4.75rem width (its capitals stay 10px)
  and takes the pill's 18px height (was 16px).
- **Buttons that look like pills** (`ds-badge-button()`) were already 12px.
- **Figma:** the library `badge` (4137:55) matches: all 10 variants use the
  `label/label-md` text style (12px, line height 16), still 18px tall. Figma
  has no capitals badge, so the 10px capitals rule lives in code only.

```guard
src/frontend/styles/components/shared_widgets.styl :: font-size: unit(type-ui-size-label-md / 16, 'rem')
src/frontend/styles/components/chronology.styl :: font-size: 0.625rem // D-141: a pill in CAPITALS is 10px
src/frontend/styles/components/request_panel.styl :: font-size: 0.625rem // D-141: a pill in CAPITALS is 10px
src/frontend/styles/components/search_results.styl :: font-size: 0.625rem // D-141: a pill in CAPITALS is 10px
src/frontend/styles/components/search_results.styl :: height: 1.125rem // the pill height (D-90)
src/frontend/styles/components/text_editor.styl :: font-size: 0.75rem // D-141: pill text is 12px
src/frontend/styles/components/sequence_diagram.styl :: font-size: 0.75rem // D-141: pill text is 12px
src/frontend/styles/components/event_log.styl :: font-size: 0.75rem // D-141: pill text is 12px
```

### D-142: A code comment is readable: the editor's comment colour everywhere

Part 125. Nikolay, 2026-12-29, after part123 found that the design system's
comment colour, Dracula's blue-grey `#6272a4`, reads 3.1:1 on the dark panel
(2.8:1 on a hovered row, 2.2:1 on the current line), under WCAG AA's 4.5:1.
He chose, from three side by side, the editor's own comment green over a
lighter blue-grey: it is already the app's colour (no new hex), and the main
code editor, the terminal pane and GPUI already paint comments with it, so the
desktop's panels were the odd ones out.

- **Comments in the dark theme** are the editor theme's comment colour,
  `#94bb8a` (doc comments `#8fbd84`): 6.8:1 on the panel, 6.2:1 hovered,
  4.8:1 on the current line. In the Instructions panel (disassembly, generated
  C and circuit opcodes, `low_level_code.styl`) and in Shader Debug
  (`shader_debug.styl`). The colour comes from the Monaco theme file, as the
  terminal pane's does: `scripts/tokens-to-styl.sh` now also writes its
  `comment` and `comment.doc` rules into `editor-theme.styl`
  (`editor-theme-rule-comment`, `-comment-doc`), so an edit of the editor
  theme moves the panels with it.
- **The light theme keeps its comment colour** (Alucard `#6c664b`, 5.3:1 on
  the panel); its stylesheet compiles byte-identically.
- **The terminal's two dim colours** (a recorded program's output in Terminal
  Output, Shell and BUILD, dark theme): black was the tertiary code grey
  `#727272` and bright black the comment blue-grey, both 3.1:1. They are now
  the design system's grey-300 `#919191` (4.7:1) and grey-250 `#a2a2a2`
  (5.8:1), a step below white (`#c8c8c8`), so dim output still reads as dim.
  Their background tints follow. Reverse-video text (black on the white
  tint) goes from 2.1:1 to 3.2:1, still under 4.5:1 because its ground is a
  faint grey tint; the PLAT-52 desktop answer records the new black. The
  terminal and GPUI front-ends draw a program's output from their own shared
  palette (`AnsiPalette16`) and are not changed here.
- **Not changed:** the design system's `colors/editor/syntax/comment` token
  itself (other products may use Dracula as published); the main editor's
  light comment red `#a53746`, which is 5.9:1 on the editor but 4.48:1 on its
  current-line fill.

```guard
scripts/tokens-to-styl.sh :: STYL_RULE_SCOPES = ("comment", "comment.doc")
src/frontend/styles/generated/editor-theme.styl :: editor-theme-rule-comment = #94bb8a
src/frontend/styles/components/low_level_code.styl :: color: by-mode(editor-theme-rule-comment, colors-editor-syntax-comment)
src/frontend/styles/components/low_level_code.styl :: color: by-mode(editor-theme-rule-comment-doc, colors-editor-syntax-comment)
src/frontend/styles/components/shader_debug.styl :: color: by-mode(editor-theme-rule-comment, colors-editor-syntax-comment)
src/frontend/styles/components/ansi_palette.styl :: ANSI_DARK = colors-neutral-cold-300 colors-editor-syntax-error
src/frontend/styles/components/ansi_palette.styl :: colors-editor-syntax-secondary colors-neutral-cold-250 colors-editor-syntax-error
```

### D-143: A disabled checkbox keeps its box

Part 126. Nikolay, 2026-12-29, after D-140: a disabled, empty checkbox was
invisible in the dark theme. Its box dropped its outline and took a flat
`surface/primary/disabled` fill, which there is the panel's own grey
(#282828), so only the words showed. The checkbox with its words (D-137,
`.ct-check-button`) did something else again: the whole control faded to
45 %, so a ticked one still showed a faint brand tint.

- **The box stays, its outline steps down.** A disabled checkbox keeps its
  resting fill (D-140: `surface/primary/secondary` in Dark,
  `surface/primary/default` in Light) and draws its 1px outline in
  `border/secondary` (#3A3A3A in Dark, #CFCCC7 in Light), quieter than an
  enabled box's `border/primary` (#565656 / #A8A49C). Chosen from three
  looks shown side by side: `border/disabled` (#333333) all but vanished in
  Dark; a filled `surface/primary/tertiary` square read as a control that is
  on, against D-140's empty box.
- **The mark is grey, never the brand tint.** A ticked or half-ticked
  disabled box shows its tick or bar in `icon/primary/disabled`, so it never
  reads as switched on.
- **Never faded.** As D-20 keeps a disabled button's fill and greys only its
  words, icon or border, the checkbox with its words is no longer faded with
  `opacity`: its words take `text/primary/disabled` and its box the look
  above. Disabled by `disabled` or `aria-disabled="true"`, on the button or
  on a box that is a checkbox itself.
- **Every checkbox.** Set once in `checkmark.styl`: the real input
  (`:disabled`), the field (`data-disabled`), the menu row
  (`.ct-menu-item--disabled`), the checkbox with its words and the box
  itself.
- **Figma.** On the ❖ Checkbox page (set 598:2395) the nine
  `status=disabled` variants fill with `surface/field/panel` and carry a 1px
  inside stroke in `border/secondary`; their marks keep
  `icon/primary/disabled`.

```guard
src/frontend/styles/components/checkmark.styl :: --ct-checkmark-border: colors-ui-border-secondary !important
src/frontend/styles/components/checkmark.styl :: --ct-checkmark-bg: CHECK_REST_FILL !important
src/frontend/styles/components/checkmark.styl :: .ct-check-button:disabled .ct-checkmark
src/frontend/styles/components/checkmark.styl :: color: colors-ui-text-primary-disabled
```

## Standing rules

These apply to all new UI work. A source check cannot judge them, so they have
no guard. Reviewers and agents apply them by hand.

- **Typography:** Space Mono is only for code and program data. All other text,
  including titles, buttons, labels, messages and panel UI, is Space Grotesk.
  Write them as `FONT_CODE` and `FONT_UI`, which carry the stand-in fonts
  (D-53).
- **Dark theme weight:** no font weight above 300. Space Mono stays at 400
  because it has no Light cut. Older declarations still break this rule and are
  being cleaned up.
- **Units:** write styles in `rem` or `em` (root 16px) and land on whole pixels.
  This one is checked: `ci/test/ui-design-decisions.py` fails on a px value in
  any stylesheet under `src/frontend/styles`. Comments may still say px.
- **Icons:** take them from the design system's icons page, Figma
  `Ytr6Ux4bYZYRUBpgNsSVml` node 1:12.
- **Panels:** build them as Golden Layout stacks with the standard header and
  search-field toolbar, reusing the shared field, icon button and sub-tab.
- **Cards:** keep at least 24px between content and its button. Do not rely on
  `margin-top: auto` alone.
- **Spacing:** keep paddings consistent, and fix sibling panels and screens
  together.
- **Panel spacing:** 8px top, a 24px toolbar row with 24px controls 6px
  apart, 8px under it, 8px sides, nothing cut (D-121). After any change to a panel, run
  `node ci/test/panel-spacing.cjs --port <port>`; it must pass.
- **Messages:** plain words, one short line: what happened and, when the
  user can act, what to do. No web addresses, raw error text, checksums or
  paths in a message; those go to the log (D-128).
- **Tooltips:** give every new icon-only control a `title`, saying what it does.
  `views/tooltips.nim` shows it in the design system's Tooltip.
- **Arrows:** a menu, dropdown or fold-out shows a Design System chevron, never
  a filled triangle or a typed "▶" / "▾" (D-57).
- **Drop-downs:** every menu opens inside the app's window, never past its edge.
  Give a new one the shared `dropdown-surface()` look and it does (D-63).
- **Fills:** a box with no border takes `recessed-box()`: a fill halfway from the
  surface under it to the canvas and a very faint 1px line inside it; a
  full-width band takes `recessed-band()`, the fill with no line; never a grey 2–4 steps off its surface,
  which is there but can't be seen (D-130).
- **On/off settings:** a control that turns one setting on and off is the
  shared checkbox with its words, box first (`.ct-check-button`), never a
  switch and never a button whose words or tint change (D-137, amends
  D-127). A switch only for a control that flips between two named states.
- **Select boxes:** never a browser `<select>`; use the design system's
  Dropdown (`renderAgentHarborDropdown`) with `select-trigger()`. Checked (D-88).

## Open questions

Not protected until Nikolay and the team settle them.

- **State panel tabs.** The Locals / Globals / Watches tabs and the one-row
  toolbar are in `dev` today, restored by PR #893. `Variable-State-Pane.md`
  ("Decisions (2026-10-24)") and the tests in `isonim_views_test.nim` still expect
  one list with no tabs, so those tests fail on `dev`.
