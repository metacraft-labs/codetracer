## NOT-A-TEST-LANE-FILE: a driver, not a lane suite. `ci/test/cs-m8d-packages-carry-completion-files.sh`
## compiles and runs it against the package root it has just built;
## alone, with no such root, it has nothing to test.
##
## `ct`, installed from its `.deb` or `.rpm` into a scratch root, completes
## in a fresh Bash, Zsh and Fish that read only the directories the
## distribution's shells read by default.
##
## The packages install `ct completion <shell>`'s scripts where a Debian or
## Fedora system's shells look without setup
## (`scripts/release/ct-build-packages.sh`):
##
##   * `/usr/share/bash-completion/completions/ct`, which bash-completion's
##     on-demand loader finds under each `XDG_DATA_DIRS` entry (default
##     `/usr/local/share:/usr/share`);
##   * `/usr/share/zsh/vendor-completions/_ct` (.deb) or
##     `/usr/share/zsh/site-functions/_ct` (.rpm), the directory the
##     distribution's zsh has on its default `fpath`;
##   * `/usr/share/fish/vendor_completions.d/ct.fish`, which fish searches
##     under each `XDG_DATA_DIRS` entry and its own data directory.
##
## The package is unpacked, not installed (`dpkg-deb -x`, `rpm2cpio`), into
## `$CT_PACKAGE_ROOT`, so `/usr/share` is `$CT_PACKAGE_ROOT/usr/share`. Each
## shell gets that directory where it would have the system's: bash and fish
## through `XDG_DATA_DIRS`, zsh as the `fpath` entry the distribution's zsh
## is built with (`$CT_PACKAGE_ZSH_DIR` under `usr/share/zsh`). Otherwise
## this is the start-up `e2e_cs_m8d_nix_installed_tool_completes.nim` runs:
## a fresh `HOME`, no startup files, the shells' generic completion start-up
## (bash-completion's loader; `compinit`; fish's `fish_complete_path` in its
## own default order), nothing that names `ct`.
##
## `ct` is `$CT_PACKAGE_BIN/ct`: the package's `/usr/bin/ct`, with the
## absolute `/usr/lib/codetracer` it execs rewritten to the scratch root's,
## so the program that answers `ct __complete` is the one the package
## installs. That relocation is the only difference from an installed
## package, and it does not touch completion. The same directory holds
## links to `readlink` and `dirname`, which the package's AppRun and bin/
## wrappers run and every host has; it is the shells' `PATH` with them.
##
## The checks: `ct rec<Tab>` → `ct record` and `ct compl<Tab>` →
## `ct completion` in each shell, and, as the control, the same `ct` with a
## root that has no `usr/share` completes neither, so what completes is the
## package's files, not anything the host or the test provides. A missing
## shell or bash-completion loader fails its case unless
## `CT_E2E_OPTIONAL_SHELLS` names it (then a loud SKIP). Nothing is mocked.
##
## Not a `*_test.nim`: it needs a built package;
## `ci/test/cs-m8d-packages-carry-completion-files.sh` builds or takes one,
## unpacks it and runs this.

when not (defined(linux) or defined(macosx)):
  {.error: "e2e_cs_m8d_package_root_completes: needs POSIX shells and a pseudo-terminal".}

import std/[os, strutils, tempfiles, unittest]
import ./shell_pty

let
  root = getEnv("CT_PACKAGE_ROOT")
  zshDir = getEnv("CT_PACKAGE_ZSH_DIR")
  bin = getEnv("CT_PACKAGE_BIN")
  label = getEnv("CT_PACKAGE_LABEL", "package")
doAssert root.len > 0 and dirExists(root / "usr" / "share"),
  "CT_PACKAGE_ROOT must name an unpacked package root holding usr/share"
doAssert zshDir in ["vendor-completions", "site-functions"],
  "CT_PACKAGE_ZSH_DIR must be vendor-completions or site-functions"
doAssert bin.len > 0 and fileExists(bin / "ct"),
  "CT_PACKAGE_BIN must name a directory holding the package's ct"

type World = object
  dir, home, path, share: string

proc newWorld(name, share: string): World =
  ## A scratch `HOME` and `work` directory, and `PATH` = the package's `ct`
  ## and a directory of links to the shells only. `share` stands for the
  ## system's `/usr/share`.
  result.dir = createTempDir("cs_m8d_pkg_" & name & "_", "")
  result.home = result.dir / "home"
  result.share = share
  for d in ["home", "tmp", "work", "cthome"]:
    createDir(result.dir / d)
  let shells = result.dir / "shells"
  createDir(shells)
  for sh in ["bash", "zsh", "fish"]:
    let exe = findShell(sh)
    if exe.len > 0:
      createSymlink(exe, shells / sh)
  result.path = bin & ":" & shells

proc shellEnv(w: World): seq[(string, string)] =
  writeFile(w.dir / "inputrc", "set bell-style none\n")
  @[("HOME", w.home), ("PATH", w.path), ("CTM8D_PATH", w.path),
    ("XDG_DATA_DIRS", w.share), ("CTM8D_XDG_DATA_DIRS", w.share),
    ("CTM8D_ZSH_FPATH", w.share / "zsh" / zshDir),
    ("XDG_DATA_HOME", w.home / ".local/share"),
    ("XDG_CONFIG_HOME", w.home / ".config"),
    ("TMPDIR", w.dir / "tmp"), ("CODETRACER_HOME", w.dir / "cthome"),
    ("TERM", "xterm-256color"), ("INPUTRC", w.dir / "inputrc"),
    ("PS1", "CTM8D> "), ("HISTFILE", w.dir / "history"),
    ("LANG", getEnv("LANG", "C.UTF-8"))] &
    (if existsEnv("LOCALE_ARCHIVE"): @[("LOCALE_ARCHIVE",
      getEnv("LOCALE_ARCHIVE"))] else: @[])

proc startup(shell: string): string =
  ## The shell's generic completion start-up, after `PATH` and
  ## `XDG_DATA_DIRS` are set again to the test's (a host startup file the
  ## options do not skip, such as NixOS's /etc/zshenv, may assign them).
  const restore = "export PATH=\"$CTM8D_PATH\" " &
    "XDG_DATA_DIRS=\"$CTM8D_XDG_DATA_DIRS\"; "
  case shell
  of "bash":
    restore & "source " & quoteShell(bashLoader())
  of "zsh":
    restore & "fpath=($CTM8D_ZSH_FPATH $fpath); " &
      "autoload -U compinit && compinit -u -D"
  else:
    "set -gx PATH (string split : $CTM8D_PATH); " &
      "set -gx XDG_DATA_DIRS $CTM8D_XDG_DATA_DIRS; set -g fish_complete_path " &
      "$__fish_config_dir/completions " &
      "(string split : -- $XDG_DATA_DIRS)/fish/vendor_completions.d " &
      "$__fish_data_dir/completions"

proc startShell(w: World; shell: string): ShellSession =
  let args =
    case shell
    of "bash": @["--norc", "--noprofile", "-i"]
    of "zsh": @["-f", "-i"]
    else: @["--no-config", "-i"]
  result = spawnShell(w.dir / "shells" / shell, args, w.shellEnv, w.dir / "work")
  result.settle(1500, 20_000)

proc missing(w: World; shell: string): string =
  if not symlinkExists(w.dir / "shells" / shell): shell
  elif shell == "bash" and bashLoader().len == 0: "bash-completion"
  else: ""

template withShell(w: World; shell: string; body: untyped) =
  let lacks = w.missing(shell)
  if lacks.len == 0:
    var s {.inject.} = w.startShell(shell)
    try:
      check s.ready(startup(shell))
      body
    finally:
      checkpoint s.output.replace("\e", "<ESC>")
      s.stop()
  elif optional(lacks):
    echo "SKIP-LOUD: " & lacks & " is not available and " &
      "CT_E2E_OPTIONAL_SHELLS names it; the " & shell & " case did not run"
    skip()
  else:
    checkpoint lacks & " is not available (CT_E2E_OPTIONAL_SHELLS does " &
      "not name it, so its case fails rather than being skipped)"
    fail()

suite "fresh shells complete ct from the " & label & "'s files":
  for shell in ["bash", "zsh", "fish"]:
    test label & ", " & shell & ": ct rec<Tab> and ct compl<Tab>":
      let w = newWorld(shell, root / "usr" / "share")
      withShell(w, shell):
        check s.completedLine("ct rec") == "ct record"
        check s.completedLine("ct compl") == "ct completion"

  for shell in ["bash", "zsh", "fish"]:
    test label & ", " & shell & ": a root without usr/share does not complete (control)":
      let empty = createTempDir("cs_m8d_pkg_control_share_", "")
      let w = newWorld(shell & "_control", empty)
      withShell(w, shell):
        check s.completedLine("ct compl") == "ct compl"
