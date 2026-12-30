## Where `ct test` may take a recorder from, after the variable that names one
## and PATH: the folder `ct` itself is installed in, and, for a `ct` that was
## built in its own development tree, the checkouts beside that tree.
##
## Never from the project, a folder above it or one beside it: a project does
## not say which recorder records it.

import std/[os, strutils]
import ../common/tool_lookup

proc recorderBesideCt*(name: string): string =
  ## The recorder `name` in the folder of this program, or "".
  findTool(getAppDir() / addFileExt(name, ExeExt))

proc workspaceOf*(program: string): string =
  ## The folder that holds the CodeTracer checkout `program` was built in,
  ## `<workspace>/codetracer/src/build-*/bin/ct`, or "" when it lies elsewhere,
  ## in a folder of the checkout too: only a build has this place.
  let
    bin = program.parentDir
    build = bin.parentDir
    source = build.parentDir
  if bin.lastPathPart == "bin" and build.lastPathPart.startsWith("build-") and
      source.lastPathPart == "src" and
      fileExists(source / "ct_test" / "recorder_location.nim"):
    source.parentDir.parentDir
  else: ""

proc developmentWorkspace*(): string =
  ## Found from this program and not from the current folder. "" in every build
  ## that is not one of a development tree.
  when defined(ctDevTree): workspaceOf(getAppFilename()) else: ""

proc developmentRecorder*(paths: varargs[string]): string =
  ## The first of `paths`, relative to `developmentWorkspace`, that is there.
  let workspace = developmentWorkspace()
  if workspace.len == 0: return ""
  for path in paths:
    if fileExists(workspace / path): return workspace / path
  ""
