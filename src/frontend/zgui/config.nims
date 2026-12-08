# The zgui front-end (codetracer-zgui) and its suites render through
# isonim-zgui, the IsoNim renderer on zgui's retained document. It is reached
# like the other renderer siblings: the workspace checkout, then
# ISONIM_ZGUI_SRC, which overrides it (Nim searches later `--path` entries
# first). Only this tree imports it, so the path is added here rather than in
# the repository's config.nims.
import std/[os, strutils]

let zguiWorkspaceRoot = currentSourcePath().parentDir() / ".." / ".." / ".." / ".."
if dirExists(zguiWorkspaceRoot / "isonim-zgui" / "src"):
  switch("path", zguiWorkspaceRoot / "isonim-zgui" / "src")
if getEnv("ISONIM_ZGUI_SRC").len > 0 and dirExists(getEnv("ISONIM_ZGUI_SRC")):
  switch("path", getEnv("ISONIM_ZGUI_SRC"))

# EVERY TEST PROGRAM GETS A PRIVATE `CODETRACER_HOME`: this file is evaluated
# after the repository's, so the root no longer adds the isolation import for
# programs under it. It has to be the LAST statement of the last config file
# Nim evaluates (see `src/frontend/test_support/force_import_isolation.nims`),
# so a program under a deeper config (`tests/config.nims`, which imports the
# module itself) is left to that one, as the root config leaves this tree.
include "../test_support/force_import_isolation.nims"
if not ctDeeperConfigNims(currentSourcePath().parentDir):
  ctForceImportStateIsolation(currentSourcePath().parentDir.parentDir.parentDir.parentDir)
