## test_cs_m8d_ct_install_registers_completion: `ct install` registers ct's
## shell completion for the user, real shells then complete `ct` with
## nothing loaded by hand, and `ct uninstall` takes it all out again.
##
## Each case gives the built `ct` a scratch home (`HOME`, `ZDOTDIR` and the
## XDG directories point into it) and a `PATH` holding only a link to it and
## links to the shells, and runs `ct install` with every other step skipped
## (`--path=false --desktop=false --bpf=false --agent-harbor=false`; their
## `--no-` forms are not accepted by `ct install` today), as the
## user would run it after copying the AppImage to `~/.local/bin/ct`.
## Checked:
##
## * the scripts are where clispec's per-user table puts them and hold
##   exactly what `ct completion <shell>` prints; the user's `~/.bashrc` and
##   `.zshrc` keep their own lines and gain one block each; a second
##   `ct install` changes nothing;
## * bash, zsh and fish, started on a pseudo-terminal as an interactive
##   shell starts (reading those startup files; `shell_pty.nim`), complete
##   `ct compl<Tab>` and `ct record --output-f<Tab>`;
## * `ct uninstall` gives back the startup files byte for byte, removes the
##   scripts, and fresh shells no longer complete (the control: the same
##   keystrokes in the same shells, so the completion came from what
##   `ct install` registered);
## * `--no-completion` writes nothing and reports the step skipped;
## * a file at a script path that is not ct's script is left as it is,
##   reported as a non-fatal `failed` event, and `ct install` still exits 0,
##   printing a warning on stderr (with `--json` too) that names the file, the
##   reason and how to load completion by hand; `ct uninstall` keeps it.
##
## The user's `~/.bashrc` sources bash-completion's loader when the machine
## has one, as a Debian user's does: where it is installed `ct install`
## writes no `~/.bashrc` block and relies on it (nim-cli-spec's
## `clispec/completion_register`).
##
## Not covered: `ct install --system` (it writes the machine's own
## locations, which a test must not touch; nim-cli-spec's tests drive the
## writer's system scope under a test root) and the Windows installer.
##
## A missing shell fails its case unless `CT_E2E_OPTIONAL_SHELLS` names it
## (then a loud SKIP), as in `cs_m8d_ct_completion_test.nim`. The binary is
## `$CODETRACER_E2E_CT_PATH`, else `$CODETRACER_BUILD_DIR/bin/ct`, else
## `src/build-debug-repro/bin/ct`. The test kills only the processes it
## started, by pid. Nothing is mocked.
##
## Lane: `cli-record` (`ci/lib/test-lane-files.sh` globs `src/tests/cli`).

when not (defined(linux) or defined(macosx)):
  {.error: "cs_m8d_ct_install_registers_completion_test: needs POSIX shells and a pseudo-terminal".}

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ./shell_pty

const
  ThisDir = currentSourcePath.parentDir
  RepoRoot = ThisDir.parentDir.parentDir.parentDir
  DeadlineSeconds = 60
  SkipOtherSteps = ["--path=false", "--desktop=false", "--bpf=false",
                    "--agent-harbor=false"]

type
  Run = tuple[output, errors: string, code: int]
  World = object
    dir, home, bin, path: string
    shells: seq[string]   ## the shells found, linked under `dir/shells`

proc ctBinary(): string =
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len == 0:
    result = getEnv("CODETRACER_BUILD_DIR",
      RepoRoot / "src" / "build-debug-repro") / "bin" / "ct"
  result = absolutePath(result)

proc newWorld(name: string): World =
  result.dir = createTempDir("cs_m8d_install_" & name & "_", "")
  result.home = result.dir / "home"
  result.bin = result.dir / "bin"
  for d in ["home", "bin", "shells", "tmp", "work", "cthome"]:
    createDir(result.dir / d)
  createSymlink(ctBinary(), result.bin / "ct")
  for shell in ["bash", "zsh", "fish"]:
    let exe = findShell(shell)
    if exe.len > 0:
      createSymlink(exe, result.dir / "shells" / shell)
      result.shells.add shell
  result.path = result.bin & ":" & result.dir / "shells"

proc env(w: World): seq[(string, string)] =
  ## The environment of `ct` and of the shells alike.
  writeFile(w.dir / "inputrc", "set bell-style none\n")
  result = @[("HOME", w.home), ("ZDOTDIR", w.home), ("PATH", w.path),
    ("CTM8D_PATH", w.path),
    ("XDG_DATA_HOME", w.home / ".local/share"),
    ("XDG_CONFIG_HOME", w.home / ".config"),
    ("XDG_DATA_DIRS", w.dir / "share"),
    ("TMPDIR", w.dir / "tmp"), ("CODETRACER_HOME", w.dir / "cthome"),
    ("TERM", "xterm-256color"), ("INPUTRC", w.dir / "inputrc"),
    ("PS1", "CTM8D> "), ("HISTFILE", w.dir / "history"),
    ("USER", "cs-m8d-test-user"),
    ("LANG", getEnv("LANG", "C.UTF-8"))]
  for v in ["CODETRACER_LD_LIBRARY_PATH", "LD_LIBRARY_PATH", "LOCALE_ARCHIVE"]:
    if existsEnv(v): result.add (v, getEnv(v))

proc runCt(w: World; args: openArray[string]): Run =
  ## Runs the built `ct args` under `timeout`, in the scratch `work`
  ## directory, with the world's environment; stdout and stderr apart.
  var e = newStringTable(modeCaseSensitive)
  for (k, v) in w.env:
    e[k] = v
  let timeoutExe = findExe("timeout", followSymlinks = false)
  doAssert timeoutExe.len > 0, "no `timeout` on PATH"
  let errFile = w.dir / "tmp" / "stderr.txt"
  let p = startProcess("/bin/sh", workingDir = w.dir / "work",
    args = @["-c", "exec \"$@\" 2>" & quoteShell(errFile), "sh", timeoutExe,
             "-k", "5", $DeadlineSeconds, ctBinary()] & @args,
    env = e, options = {})
  p.inputStream.close()
  let o = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  (o, readFile(errFile), code)

proc script(w: World; shell: string): string =
  let r = w.runCt(["completion", shell])
  doAssert r.code == 0, r.errors
  r.output

proc scriptPath(w: World; shell: string): string =
  ## clispec's per-user location of ct's script for `shell`.
  case shell
  of "bash": w.home / ".local/share/bash-completion/completions/ct"
  of "zsh": w.home / ".local/share/zsh/site-functions/_ct"
  else: w.home / ".config/fish/completions/ct.fish"

proc completionEvents(output: string): seq[JsonNode] =
  ## The `completion` step's events among `--json` output.
  for line in output.splitLines():
    if line.startsWith("{"):
      let ev = parseJson(line)
      if ev{"step"}.getStr == "completion":
        result.add ev

proc writeUserStartupFiles(w: World): tuple[bashrc, zshrc: string] =
  ## The user's own `~/.bashrc` (sourcing bash-completion's loader where the
  ## machine has one) and `.zshrc` (running compinit), before any install.
  let loader = bashLoader()
  result.bashrc = "# the user's own bashrc\n" &
    (if loader.len > 0: "source " & quoteShell(loader) & "\n" else: "")
  result.zshrc = "# the user's own zshrc\nautoload -U compinit && compinit -u -D\n"
  writeFile(w.home / ".bashrc", result.bashrc)
  writeFile(w.home / ".zshrc", result.zshrc)

proc startShell(w: World; shell: string): ShellSession =
  ## The shell as an interactive shell starts, reading the user's startup
  ## files in the scratch home (bash: `~/.bashrc`; zsh: `$ZDOTDIR/.zshrc`;
  ## fish: `$XDG_CONFIG_HOME/fish`).
  let args =
    case shell
    of "bash": @["--noprofile", "-i"]
    else: @["-i"]
  result = spawnShell(w.dir / "shells" / shell, args, w.env, w.dir / "work")
  result.settle(1500, 20_000)

proc resetPath(shell: string): string =
  ## System startup files may assign PATH (NixOS's /etc/zshenv does): set it
  ## again, to the linked ct and the shells only.
  if shell == "fish": "set -gx PATH (string split : $CTM8D_PATH)"
  else: "export PATH=\"$CTM8D_PATH\""

template eachShell(w: World; body: untyped) =
  for shell {.inject.} in ["bash", "zsh", "fish"]:
    if shell in w.shells:
      var s {.inject.} = w.startShell(shell)
      try:
        body
      finally:
        checkpoint shell & " transcript: " & s.output.replace("\e", "<ESC>")
        s.stop()
    elif optional(shell):
      echo "SKIP-LOUD: " & shell & " is not on PATH and " &
        "CT_E2E_OPTIONAL_SHELLS names it; its leg did not run"
    else:
      checkpoint shell & " is not on PATH (CT_E2E_OPTIONAL_SHELLS does " &
        "not name it, so this fails rather than skips)"
      fail()

suite "test_cs_m8d_ct_install_registers_completion":
  test "ct install registers, the shells complete, ct uninstall removes it":
    let w = newWorld("roundtrip")
    let before = w.writeUserStartupFiles()
    let first = w.runCt(@["install"] & @SkipOtherSteps)
    checkpoint "ct install:\n" & first.output & first.errors
    check first.code == 0
    # Nothing refused, so no warning (the control for the refusal case).
    check "warning:" notin first.errors
    for shell in w.shells:
      checkpoint shell
      check readFile(w.scriptPath(shell)) == w.script(shell)
      check ("ct install: registered " & shell & " completion at " &
        w.scriptPath(shell)) in first.output
    let zshrc = readFile(w.home / ".zshrc")
    check zshrc.startsWith(before.zshrc & "# >>> clispec-completion:ct >>>\n")
    check zshrc.count("clispec-completion:ct") == 2
    check readFile(w.home / ".bashrc").startsWith(before.bashrc)

    # A second install changes nothing.
    let again = w.runCt(@["install", "--json"] & @SkipOtherSteps)
    check again.code == 0
    check readFile(w.home / ".zshrc") == zshrc
    let events = completionEvents(again.output)
    check events.len == 2
    if events.len == 2:
      check events[1]["status"].getStr == "completed"
    check "registered" notin again.errors

    w.eachShell:
      check s.ready(resetPath(shell))
      for (typed, expected) in [("ct compl", "ct completion"),
          ("ct record --output-f", "ct record --output-folder")]:
        let got = s.completedLine(typed)
        checkpoint shell & ": " & typed & "<Tab> -> " & got
        check got == expected

    let removed = w.runCt(["uninstall"])
    checkpoint "ct uninstall:\n" & removed.output & removed.errors
    check removed.code == 0
    check readFile(w.home / ".bashrc") == before.bashrc
    check readFile(w.home / ".zshrc") == before.zshrc
    for shell in ["bash", "zsh", "fish"]:
      check not fileExists(w.scriptPath(shell))
    let twice = w.runCt(["uninstall"])
    check twice.code == 0
    check "ct uninstall: removed" notin twice.output
    check "No shell completion was registered for this user" in twice.output

    # The control: the same keystrokes, nothing registered any more.
    w.eachShell:
      check s.ready(resetPath(shell))
      let got = s.completedLine("ct compl")
      checkpoint shell & " after ct uninstall: ct compl<Tab> -> " & got
      check got == "ct compl"
    removeDir(w.dir)

  test "--no-completion writes nothing":
    let w = newWorld("opt_out")
    let before = w.writeUserStartupFiles()
    let r = w.runCt(@["install", "--no-completion", "--json"] &
      @SkipOtherSteps)
    check r.code == 0
    let events = completionEvents(r.output)
    check events.len == 1
    if events.len == 1:
      check events[0]["status"].getStr == "skipped"
    check readFile(w.home / ".bashrc") == before.bashrc
    check readFile(w.home / ".zshrc") == before.zshrc
    for shell in ["bash", "zsh", "fish"]:
      check not fileExists(w.scriptPath(shell))
    removeDir(w.dir)

  test "another program's file is kept, and ct install still succeeds":
    let w = newWorld("foreign")
    if "fish" notin w.shells:
      if optional("fish"):
        echo "SKIP-LOUD: fish is not on PATH; the foreign-file case did not run"
        skip()
      else:
        fail()
    else:
      let foreign = w.scriptPath("fish")
      createDir(parentDir(foreign))
      writeFile(foreign, "complete -c ct -a mine\n")
      let r = w.runCt(@["install", "--json"] & @SkipOtherSteps)
      checkpoint r.output & r.errors
      check r.code == 0
      check readFile(foreign) == "complete -c ct -a mine\n"
      let events = completionEvents(r.output)
      check events.len == 2
      if events.len == 2:
        check events[1]["status"].getStr == "failed"
        check events[1]["fatal"].getBool == false
        check foreign in events[1]["message"].getStr
      # The warning: on stderr with `--json` too, naming the file and the
      # reason, and saying how to load fish's completion by hand.
      proc checkWarning(errors: string) =
        var warning = ""
        for line in errors.splitLines:
          if line.startsWith("warning: ct install: REFUSED fish completion"):
            warning = line
        checkpoint errors
        check warning.len > 0
        check foreign in warning
        check "add `ct completion fish | source` to " &
          "~/.config/fish/config.fish" in errors
        # Never the script written to the file ct install keeps.
        check "> ~/.config/fish/completions/ct.fish" notin errors
        check "run `ct install` again" in errors
      checkWarning(r.errors)
      # The same in text mode, where it replaces the plain refusal line.
      let text = w.runCt(@["install"] & @SkipOtherSteps)
      check text.code == 0
      checkWarning(text.errors)
      check readFile(foreign) == "complete -c ct -a mine\n"
      let removed = w.runCt(["uninstall"])
      check removed.code == 0
      check readFile(foreign) == "complete -c ct -a mine\n"
      removeDir(w.dir)
