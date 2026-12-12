## support/tui_build_inputs.nim — the TUI build's inputs and outputs, read
## from the outside the way `scripts/build-tui-grammars.sh` reads them.
##
## Shared by the two suites that inspect that build:
##
##   * `tests/test_tui_build_prerequisites.nim`, the prerequisites gate of the
##     `tui`, `tui-native` and `tui-real-terminal` lanes: what a TUI suite needs
##     in order to compile and link;
##   * `tests/test_tui_build_contract.nim`, an ordinary `tui` suite: the rest of
##     what CTUI-0 and CTUI-2 assert about the build.
##
## STANDARD LIBRARY ONLY, and it must stay so. The gate imports this module,
## and the gate's import closure must link none of the prerequisites it checks
## (its header says why), so an import added here that reached `isonim_tui`, the
## syntax highlighter or isonim's Yoga bindings would take away the one file
## that still links when they are missing.
##
## Test support (the suites' readers); pure, no assertions.

import std/[os, osproc, strutils]

const PrereqRecipe* = "just tui-prereqs"
  ## The recipe that provides the grammar archive, the generated parsers, the
  ## tree-sitter runtime record and isonim's Yoga submodule. Every check of
  ## either suite that fails on a missing build product names it.

proc repoRoot*(): string =
  ## The checkout this module's source lives in.
  var dir = currentSourcePath().parentDir
  while true:
    if dirExists(dir / "src" / "db-backend") and fileExists(dir / "justfile"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "could not locate the codetracer checkout from " & currentSourcePath())

proc grammarArchive*(root: string): string =
  ## The grammar archive this repository's TUI links: the one
  ## `scripts/build-tui-grammars.sh` writes and the lanes and `just build-tui`
  ## name with `-d:isonimTuiGrammarArchive=`.
  root / "build" / "grammars" / "libcodetracer_tui_grammars.a"

proc declaredGrammars*(root: string): seq[string] =
  ## Every `libs/tree-sitter-*` submodule `.gitmodules` declares.
  ##
  ## Read from `.gitmodules` for the same reason `scripts/build-tui-grammars.sh`
  ## reads it: the script, `just tui-prereqs` and these suites must be talking
  ## about one list, or a grammar can be added to two of the three and the
  ## disagreement presents as a smaller archive rather than as an error.
  result = @[]
  let modules = root / ".gitmodules"
  if not fileExists(modules):
    return
  for rawLine in readFile(modules).splitLines():
    let line = rawLine.strip()
    if not line.startsWith("path"):
      continue
    let eq = line.find('=')
    if eq < 0:
      continue
    let path = line[eq + 1 .. ^1].strip()
    if path.startsWith("libs/tree-sitter-"):
      result.add(path)

proc git*(dir: string; args: varargs[string]): tuple[code: int, text: string] =
  ## `git -C dir <args…>`, as (exit status, stdout+stderr).
  ##
  ## Every caller checks the status: a git that did not run answers "" to every
  ## question, and "" satisfies each emptiness assertion for free.
  var cmd = "git -C " & quoteShell(dir)
  for a in args:
    cmd.add(" " & quoteShell(a))
  let (text, code) = execCmdEx(cmd)
  (code, text)

proc archiveHead(path: string): string =
  ## The first 256 KB of an `ar` archive, as text.
  ##
  ## `ar` writes member names as plain ASCII, either in the header or in the
  ## long-name table that precedes the members, so the names are readable
  ## without shelling out to `ar t` — which would make these checks depend on a
  ## binutils on PATH to report that a build product is incomplete.
  result = newString(256 * 1024)
  let f = open(path, fmRead)
  let n = f.readChars(toOpenArray(result, 0, result.len - 1))
  f.close()
  result.setLen(n)

proc countGrammarMembers*(archivePath: string; grammars: seq[string]):
    tuple[found: int, missing: seq[string]] =
  ## How many of `grammars` contributed a `ct_ts_<lang>_parser.o` to this
  ## archive.
  ##
  ## The `ct_ts_` prefix is this repo's, chosen by
  ## `scripts/build-tui-grammars.sh` so that members of OUR archive can never be
  ## confused with members of isonim-tui's (`ts_nim_parser.o`,
  ## `ts_aiken_parser.o`). That makes this count an identity check as well as a
  ## completeness one: an isonim-tui archive substituted for ours scores zero,
  ## not two.
  result = (0, @[])
  let head = archiveHead(archivePath)
  for g in grammars:
    let lang = g[len("libs/tree-sitter-") .. ^1]
    let member = "ct_ts_" & lang & "_parser.o"
    if head.contains(member):
      inc result.found
    else:
      result.missing.add(member)
