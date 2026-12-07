import std/os

# The docking-layout package's suites compile with the package root and this
# directory on the path and NOTHING of CodeTracer's: run them with
# `--skipParentCfg` (the repository's own config.nims adds CodeTracer's roots),
# as `ci/lib/test-lane-files.sh`'s `docking-layout` lane does.
switch("path", currentSourcePath().parentDir().parentDir() & "/src")
switch("path", currentSourcePath().parentDir())
