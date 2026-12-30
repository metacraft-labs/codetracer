## The start of a command the user wrote, such as the program to run under
## ``ct ci exec``. It is not a tool of CodeTracer's: one with a folder in it is
## the user's own choice and stays as it is written, relative to the folder it
## is started in. A bare name is looked up as a tool is.

import std/[os, osproc]
import ./tool_lookup

const CommandStartOptions*: set[ProcessOption] =
  when defined(macosx): {poUsePath} else: {}
  ## For a ``commandToStart`` and nothing else. On macOS a script without a
  ## ``#!`` line is only started this way. It searches for nothing: the command
  ## has a folder in it.

proc commandToStart*(command: string): string =
  if DirSep in command or AltSep in command: command
  else: resolvedTool(command, batchFiles = true)
