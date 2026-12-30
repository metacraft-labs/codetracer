## test_support/ct_ci_declared_flags.nim
##
## The subcommands and flags `ct ci` declares, for a stand-in `ct` that has to
## refuse what the real one refuses (`test_native_ci_host`,
## `ci_bridge_main_process_test`).
##
## They are read from `ct`'s own command-line description
## (`src/ct/cli/ct_cli_description.nim`), and everything here is computed at
## compile time, so a description this module cannot read stops the compile;
## no list is kept here. The real parser
## is held to the same command lines by
## `src/tests/cli/ct_ci_bridge_argv_test.nim`; this module exists because that
## parser does not compile on the JS backend, where the desktop's test runs.

import std/strutils

const
  CtCliDescription = staticRead("../../ct/cli/ct_cli_description.nim")

type
  DeclaredSubcommand* = object
    name*: string      ## "" for `ct ci` itself
    flags*: seq[string]
      ## With their dashes: `--output`.

proc quotedAfter(line, marker: string): string =
  ## The text between `marker` and the next `"`, or "".
  let at = line.find(marker)
  if at < 0:
    return ""
  let start = at + marker.len
  let stop = line.find('"', start)
  if stop < 0: "" else: line[start ..< stop]

proc readDeclared(): seq[DeclaredSubcommand] {.compileTime.} =
  # A copy: `splitLines` is an inline iterator, and a constant given to it is
  # put into its loop, to be evaluated again for every character.
  let description = CtCliDescription
  result = @[DeclaredSubcommand()]
  var inside = false
  for line in description.splitLines():
    if line.startsWith("  subcmd \""):
      inside = line.startsWith("  subcmd \"ci\"")
    elif inside and line.startsWith("    subcmd \""):
      result.add DeclaredSubcommand(name: quotedAfter(line, "subcmd \""))
    elif inside:
      let declaration = line.strip()
      if declaration.startsWith("flag ") or declaration.startsWith("boolFlag "):
        let name = quotedAfter(declaration, "cli = \"")
        doAssert name.len > 0, "a ct ci flag without a cli name: " & declaration
        result[^1].flags.add "--" & name
  doAssert result.len > 10 and "--json" in result[0].flags,
    "ct_cli_description.nim is no longer laid out as this module reads it"

const Declared = readDeclared()

proc shellCheckText(): string {.compileTime.} =
  result = "check_ct_ci() {\n" &
    "  sub=\"\"\n  known=\" " & Declared[0].flags.join(" ") & " \"\n" &
    "  for word in \"$@\"; do\n" &
    "    case \"$word\" in\n" &
    "      -*) case \"$known\" in\n" &
    "            *\" ${word%%=*} \"*) ;;\n" &
    "            *) echo \"Unrecognized option\" >&2; exit 1 ;;\n" &
    "          esac ;;\n" &
    "      *) if [ -z \"$sub\" ]; then\n" &
    "           sub=\"$word\"\n" &
    "           case \"$word\" in\n"
  for s in Declared:
    if s.name.len > 0:
      result.add "             " & s.name & ") known=\" " & s.flags.join(" ") &
        " \" ;;\n"
  result.add "             *) echo \"Unknown subcommand\" >&2; exit 1 ;;\n" &
    "           esac\n" &
    "         fi ;;\n" &
    "    esac\n" &
    "  done\n" &
    "}\n"

const ShellCheck = shellCheckText()

proc declaredCtCi*(): seq[DeclaredSubcommand] =
  ## `ct ci` first, then each of its subcommands.
  Declared

proc shellCtCiCheck*(): string =
  ## A shell function for a stand-in `ct`: `check_ct_ci "$@"`, given the words
  ## after `ci`, sets `sub` to the subcommand and ends the script as `ct` does
  ## (exit 1, nothing on stdout) on a subcommand or a flag that is not declared.
  ShellCheck
