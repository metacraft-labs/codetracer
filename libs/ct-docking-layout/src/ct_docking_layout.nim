## ct_docking_layout — the package's public API, as one import.
##
## A docking layout is a tree of rows, columns and tabbed stacks whose leaves
## are panes named by opaque ids the caller mints (`PaneId`), plus the panes
## auto-hidden to its edges. The package answers, as pure functions of
## values: what a command does to a layout (or why it is refused), what a
## drag or a divider drag would do, how a GoldenLayout-style pointer hit-test
## resolves, how extents divide, when an auto-hide preview opens and closes,
## how several windows share panes, and how a layout is saved and read back.
##
## It reads no configuration and names no product's panes. A product passes
## its pane vocabulary (`PaneVocabulary`), its default sizes and its timing
## as parameters, and keeps its catalogue, default arrangements and saved-
## layout migrations in its own code.
##
## The modules can be imported one by one (`ct_docking_layout/layout_model`
## and so on); this facade imports and re-exports all of them.

import ct_docking_layout/[layout_model, layout_interaction, golden_layout_hit,
                          extent_distribution, auto_hide_hover, window_set,
                          arrangement_relation, layout_gestures,
                          nested_tiling_wire]

export layout_model, layout_interaction, golden_layout_hit,
       extent_distribution, auto_hide_hover, window_set, arrangement_relation,
       layout_gestures, nested_tiling_wire
