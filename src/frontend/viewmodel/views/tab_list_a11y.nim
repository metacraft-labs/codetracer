## tab_list_a11y.nim — how a tab switcher tells a screen reader what it is
## (docs/UI-Design-Decisions.md, D-134).
##
## Every segmented tab switcher (`segmented-tabs()`, shared_widgets.styl) is
## the ARIA "tabs" pattern
## (https://www.w3.org/WAI/ARIA/apg/patterns/tabs/):
##
##   * the track is `role="tablist"` with an `aria-label` that names the choice
##     ("Terminal view", "Search mode"…), because the tabs alone don't say what
##     they switch;
##   * each tab is `role="tab"` with `aria-selected` "true" on the chosen one and
##     "false" on the others. A tab is never also `aria-pressed`: that is a
##     toggle button's state, and the two together contradict each other.
##
## The keyboard side (one Tab stop on the selected tab; Left, Right, Home and
## End move between tabs and choose) is `keyboard_focus.nim`, which handles
## every `[role="tablist"]` on the document. So a tab list made here needs no
## key handling of its own, and none should be added.
##
## The tab stops (`tabindex`) are not set here: `keyboard_focus` settles them
## when Tab is pressed, as for every other composite (Focus rules 6 and 7).

const
  TabListRole* = "tablist"
  TabRole* = "tab"

func ariaSelected*(selected: bool): string =
  ## The `aria-selected` value of a tab.
  if selected: "true" else: "false"

proc markTabList*[R, N](r: R; list: N; label: string) =
  ## Makes `list` a tab list named `label` for screen readers.
  mixin setAttribute
  r.setAttribute(list, "role", TabListRole)
  r.setAttribute(list, "aria-label", label)

proc markTab*[R, N](r: R; tab: N; selected: bool) =
  ## Makes `tab` a tab, chosen or not. Call it again whenever the choice
  ## changes, or the screen reader keeps the old one.
  mixin setAttribute
  r.setAttribute(tab, "role", TabRole)
  r.setAttribute(tab, "aria-selected", ariaSelected(selected))
