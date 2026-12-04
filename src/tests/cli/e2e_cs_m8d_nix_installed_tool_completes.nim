## `ct` installed through one of its Nix packages into a scratch profile
## completes in a fresh Bash, Zsh and Fish with no setup of its own.
##
## The package installs `ct`'s completion scripts under its `share/`: the
## `codetracer` package runs `ct completion <shell>` at build time
## (`installShellCompletion`, `nix/packages/default.nix`), the
## `codetracer-appimage` package copies the files the AppImage carries
## (`nix/packages/codetracer-appimage`). A Nix profile links them where the
## shells' standard search paths look:
##
##   * `share/bash-completion/completions/ct`, which bash-completion's
##     on-demand loader finds through `XDG_DATA_DIRS`;
##   * `share/zsh/site-functions/_ct`, on `fpath` for every profile in
##     `NIX_PROFILES` (what NixOS's `/etc/zshrc` and Home Manager do);
##   * `share/fish/vendor_completions.d/ct.fish`, which fish searches under
##     every `XDG_DATA_DIRS` entry.
##
## The profile is `$CT_NIX_PROFILE` (its `bin/ct` and `share/`), made by
## `ci/test/e2e-cs-m8d-nix-installed-tool-completes.sh` with `nix profile
## add`. This program:
##
##   * checks the three files are in the profile and that each is exactly
##     what the installed `ct completion <shell>` prints, and, when
##     `$CT_NIX_IMAGE_TREE` names an extracted AppImage, exactly the file the
##     image carries under its `usr/share/` (the AppImage's package copies
##     them and must not regenerate or alter them);
##   * starts each shell on a pseudo-terminal (`shell_pty.nim`) without the
##     user's or the host's startup files, with a fresh `HOME`, `PATH` the
##     profile's `bin` and the shells, and the two variables a Nix profile
##     sets (`XDG_DATA_DIRS=<profile>/share`, `NIX_PROFILES=<profile>`),
##     set again after start-up because a host file the options do not skip
##     may assign them (NixOS's `/etc/zshenv`). The other commands run
##     before typing are the shells' own generic
##     completion start-up, which a Nix-managed shell runs at every start
##     and which names no program: bash sources bash-completion's loader,
##     zsh puts each `NIX_PROFILES` entry's `share/zsh/site-functions` on
##     `fpath` and runs `compinit`, fish (whose `--no-config` skips the
##     start-up that builds its search path) sets `fish_complete_path` in
##     its own default order from `XDG_DATA_DIRS`. Nothing sources,
##     copies or registers a `ct` script;
##   * types `ct rec<Tab>` and `ct compl<Tab>` and reads the line back:
##     `ct record` (the common prefix of `record` and `record-test`, which
##     `ct __complete` returns) and `ct completion`;
##   * repeats the shells with a control profile, the same `bin/ct` and no
##     `share/`, which must not complete: what completes is the package's
##     `share/`, not anything the test or the host provides.
##
## A missing shell or bash-completion loader fails its case unless
## `CT_E2E_OPTIONAL_SHELLS` names it (then it is a loud SKIP), as in
## `cs_m8d_ct_completion_test.nim`. Nothing is mocked: the shells, the
## loader, the profile and the package's `ct` are the real ones. The program
## signals only the shells it started.
##
## Not a `*_test.nim`: it needs a Nix-built package, so the `cli-record`
## lane does not run it; `just test-nix-installed-ct-completes` does.

when not (defined(linux) or defined(macosx)):
  {.error: "e2e_cs_m8d_nix_installed_tool_completes: needs POSIX shells and a pseudo-terminal".}

import std/[os, osproc, strutils, tempfiles, unittest]
import ./shell_pty

let profile = getEnv("CT_NIX_PROFILE")
doAssert profile.len > 0 and dirExists(profile / "bin"),
  "CT_NIX_PROFILE must name a Nix profile holding a CodeTracer package " &
  "(ci/test/e2e-cs-m8d-nix-installed-tool-completes.sh makes one)"
# Which package the profile holds, for the suite names (`codetracer`,
# `appimage`).
let label = getEnv("CT_NIX_LABEL", "codetracer")
# The extracted AppImage the package wraps, or "" for a package that does
# not copy its files from an image.
let imageTree = getEnv("CT_NIX_IMAGE_TREE")
doAssert imageTree.len == 0 or dirExists(imageTree / "usr" / "share"),
  "CT_NIX_IMAGE_TREE names no extracted AppImage: " & imageTree

const CompletionFiles = [
  ("bash", "share/bash-completion/completions/ct"),
  ("zsh", "share/zsh/site-functions/_ct"),
  ("fish", "share/fish/vendor_completions.d/ct.fish")]

type World = object
  dir, home, path, profile: string

proc newWorld(name, profile: string): World =
  ## A scratch `HOME` and `work` directory, and `PATH` = the profile's `bin`
  ## and a directory of links to the shells only.
  result.dir = createTempDir("cs_m8d_nix_" & name & "_", "")
  result.home = result.dir / "home"
  result.profile = profile
  for d in ["home", "tmp", "work", "cthome"]:
    createDir(result.dir / d)
  let shells = result.dir / "shells"
  createDir(shells)
  for sh in ["bash", "zsh", "fish"]:
    let exe = findShell(sh)
    if exe.len > 0:
      createSymlink(exe, shells / sh)
  result.path = profile / "bin" & ":" & shells

proc controlProfile(): string =
  ## A profile with the package's `bin/ct` and no `share/`.
  result = createTempDir("cs_m8d_nix_control_profile_", "")
  createDir(result / "bin")
  createSymlink(expandFilename(profile / "bin" / "ct"), result / "bin" / "ct")

proc shellEnv(w: World): seq[(string, string)] =
  writeFile(w.dir / "inputrc", "set bell-style none\n")
  @[("HOME", w.home), ("PATH", w.path), ("CTM8D_PATH", w.path),
    ("XDG_DATA_DIRS", w.profile / "share"), ("NIX_PROFILES", w.profile),
    ("CTM8D_XDG_DATA_DIRS", w.profile / "share"),
    ("CTM8D_NIX_PROFILES", w.profile),
    ("XDG_DATA_HOME", w.home / ".local/share"),
    ("XDG_CONFIG_HOME", w.home / ".config"),
    ("TMPDIR", w.dir / "tmp"), ("CODETRACER_HOME", w.dir / "cthome"),
    ("TERM", "xterm-256color"), ("INPUTRC", w.dir / "inputrc"),
    ("PS1", "CTM8D> "), ("HISTFILE", w.dir / "history"),
    ("LANG", getEnv("LANG", "C.UTF-8"))] &
    (if existsEnv("LOCALE_ARCHIVE"): @[("LOCALE_ARCHIVE",
      getEnv("LOCALE_ARCHIVE"))] else: @[])

proc startup(shell: string): string =
  ## The shell's generic completion start-up (see the module comment),
  ## after `PATH`, `XDG_DATA_DIRS` and `NIX_PROFILES` are set again to the
  ## test's: startup files the options do not skip may assign them
  ## (NixOS's /etc/zshenv, which `zsh -f` still reads, sets all three to
  ## the host's profiles).
  const restore = "export PATH=\"$CTM8D_PATH\" " &
    "XDG_DATA_DIRS=\"$CTM8D_XDG_DATA_DIRS\" " &
    "NIX_PROFILES=\"$CTM8D_NIX_PROFILES\"; "
  case shell
  of "bash":
    restore & "source " & quoteShell(bashLoader())
  of "zsh":
    restore & "for p in ${(z)NIX_PROFILES}; do " &
      "fpath=($p/share/zsh/site-functions $fpath); done; " &
      "autoload -U compinit && compinit -u -D"
  else:
    "set -gx PATH (string split : $CTM8D_PATH); " &
      "set -gx XDG_DATA_DIRS $CTM8D_XDG_DATA_DIRS; " &
      "set -gx NIX_PROFILES $CTM8D_NIX_PROFILES; set -g fish_complete_path " &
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
  ## What `shell`'s case lacks here ("" when nothing): the shell, or for
  ## bash, bash-completion's loader.
  if not symlinkExists(w.dir / "shells" / shell): shell
  elif shell == "bash" and bashLoader().len == 0: "bash-completion"
  else: ""

template withShell(w: World; shell: string; body: untyped) =
  ## Runs `body` with `s` a fresh `shell` after its completion start-up. A
  ## missing shell or loader fails the case, unless `CT_E2E_OPTIONAL_SHELLS`
  ## names it.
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

suite label & ": the Nix package installs ct's completion under share/":
  for (shell, rel) in CompletionFiles:
    test shell & ": " & rel & " is what `ct completion " & shell & "` prints":
      let file = profile / rel
      check fileExists(file)
      # stdout only: stderr is not part of the script.
      let (printed, code) = execCmdEx(quoteShell(profile / "bin" / "ct") &
        " completion " & shell, options = {})
      check code == 0
      check "__complete" in printed
      if fileExists(file):
        check readFile(file) == printed

  if imageTree.len > 0:
    for (shell, rel) in CompletionFiles:
      test shell & ": " & rel & " is the AppImage's usr/" & rel:
        let file = profile / rel
        let carried = imageTree / "usr" / rel
        check fileExists(carried)
        check fileExists(file)
        if fileExists(carried) and fileExists(file):
          check readFile(file) == readFile(carried)

suite label & ": fresh shells complete ct from the profile with no setup of ct's":
  for shell in ["bash", "zsh", "fish"]:
    test shell & ": ct rec<Tab> and ct compl<Tab>":
      let w = newWorld(shell, profile)
      withShell(w, shell):
        check s.completedLine("ct rec") == "ct record"
        check s.completedLine("ct compl") == "ct completion"

  for shell in ["bash", "zsh", "fish"]:
    test shell & ": a profile without share/ does not complete (control)":
      let w = newWorld(shell & "_control", controlProfile())
      withShell(w, shell):
        check s.completedLine("ct compl") == "ct compl"
