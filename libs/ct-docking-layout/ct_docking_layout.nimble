# ct_docking_layout — a docking-layout model: a tree of rows, columns and
# tabbed stacks of panes named by opaque ids, panes auto-hidden to the edges,
# the commands that edit it (with refusals and undo), drag-and-drop and
# divider interaction, and a versioned JSON codec. Pure values and total
# functions: no rendering, no I/O, no clock, no configuration — a product
# passes its own pane vocabulary, defaults and timing as parameters.
version       = "0.1.0"
author        = "Metacraft Labs"
description   = "A docking-layout model with opaque pane ids: commands, interaction and a versioned codec, free of any product's pane catalogue."
license       = "AGPL-3.0"  # the repository's licence; a different one is not this package's to choose
srcDir        = "src"
skipDirs      = @["tests"]

# The standard library only. An admitted third-party dependency is an API
# change of this package and is listed here.
requires "nim >= 2.0.0"
