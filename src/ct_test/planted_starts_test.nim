## Which programs `ct test` starts inside a project somebody else prepared. Real
## files and processes, no mocks: every planted program leaves a mark.
##
## `ct test` runs the project's own tests, which is what it is for. The tools it
## runs them with, and `git` for a certificate, are the installed ones.

import std/[options, os, unittest]
import certificate_content_id, certificate_content_id_native, certificate_signature
import contracts, process_exec
import frameworks/[js_common, native_m11_common, ruby_common, smart_contract_common,
  smart_contract_harnesses]
import recorder_location

let
  scratch = getTempDir() / "ct-test-planted-" & $getCurrentProcessId()
  project = scratch / "project"
  installed = scratch / "installed"
  marks = scratch / "marks"

proc plant(folder, name, mark: string) =
  createDir(folder)
  writeFile(folder / name, "#!/bin/sh\necho x >>'" & marks / mark & "'\n")
  setFilePermissions(folder / name, {fpUserRead, fpUserWrite, fpUserExec})

for name in ["cargo", "git", "crystal", "ssh-keygen", "nix"]:
  plant(project, name, "planted")
  plant(installed, name, "installed")
createDir(scratch / "nothing")
let nothing = scratch / "nothing"
let before = getEnv("PATH")

template started(path: string; body: untyped): seq[string] =
  ## The marks that `body` left with this PATH, in the project's folder.
  removeDir(marks)
  createDir(marks)
  putEnv("PATH", path)
  putEnv("CODETRACER_CT_TEST_DISABLE_NIX_FALLBACK", "1")
  body
  putEnv("PATH", before)
  var found: seq[string]
  for _, file in walkDir(marks, relative = true): found.add file
  found

template planted(run: untyped) =
  ## `run` starts a tool by its name: never the project's, whatever PATH says,
  ## and the installed one when an absolute entry has it. A template, so that
  ## each `check` belongs to the test it stands in: in a proc a failed one is
  ## printed and the test still counts as passed.
  for path in [nothing, ".", "./", "", ":" & nothing, nothing & ":",
               nothing & "::" & nothing, "../project"]:
    checkpoint "PATH=" & path
    check started(path, run).len == 0
    check started(path & ":" & installed, run) == @["installed"]
  # The control: the project's one does run when PATH names its folder in full.
  check started(project, run) == @["planted"]

template toolsOf(body: untyped) =
  ## For a command that says a missing tool by an exception.
  try: body
  except OSError: discard

suite "ct test starts the installed tools":
  test "a tool of a test framework":
    planted((discard execCaptured(["cargo", "test"], cwd = project)))

  test "a tool behind env":
    planted((discard execCaptured(["/usr/bin/env", "A=b", "cargo"], cwd = project)))

  test "a tool in a command that a shell parses":
    planted((toolsOf do: discard execCapturedShell(
      "true && " & toolWord("cargo") & " test", cwd = project)))

  test "a framework's run":
    planted((discard runCommand("crystal-spec",
      TestScope(kind: tskFile, projectRoot: project, file: "a_spec.cr"),
      @["crystal", "spec"], @[])))

  test "a missing tool in a shell's command is an error, not a bare name":
    putEnv("PATH", ".")
    expect OSError: discard toolWord("cargo")
    check nixToolWord("cargo") == "cargo"  # only for inside `nix shell`
    putEnv("PATH", before)

  test "ssh-keygen, for the signature of a certificate":
    planted((discard verifyDetachedSignature("payload", "ssh-ed25519 AAAA", "AAAA")))

  test "nix, for a test whose tool is missing":
    # `lean` is nowhere, so its test is recorded inside `nix shell`. The recorder
    # here starts what it is given, as the real one does.
    plant(scratch / "recorder", "ct-mcr", "recorder")
    writeFile(scratch / "recorder" / "ct-mcr",
      "#!/bin/sh\nwhile [ $# -gt 0 ] && [ \"$1\" != -- ]; do shift; done\nshift\nexec \"$@\"\n")
    putEnv("CODETRACER_CT_MCR_CMD", scratch / "recorder" / "ct-mcr")
    putEnv("CT_LICENSE_DEV_NO_FFI", "1")  # else `env` stands in front, which PATH lacks here
    template record() =
      delEnv("CODETRACER_CT_TEST_DISABLE_NIX_FALLBACK")
      discard recordCommand("lean-fallback", TestScope(kind: tskFile,
        projectRoot: project, file: project / "a.lean", selector: "a"),
        @["lean", "--run", "a.lean"], @["lean4"], "a.lean")
    planted(record())
    delEnv("CODETRACER_CT_MCR_CMD")
    delEnv("CT_LICENSE_DEV_NO_FFI")

  test "git, for the content of a certificate":
    let host = nativeContentIdHost()
    planted((discard host.git(GitCall(argv: @["git", "status"], cwd: project))))

  test "the PATH that the child gets is the one that is searched":
    check started(nothing, (discard execCaptured(["cargo"], cwd = project,
      env = ["PATH=" & installed]))) == @["installed"]
    check started(installed, (discard execCaptured(["cargo"], cwd = project,
      env = ["PATH=."]))).len == 0

  test "a tool that is not there answers as a shell does":
    var run: CapturedRun
    discard started(nothing, (run = execCaptured(["cargo"], cwd = project)))
    check run.exitCode == 127
    check run.output == "cargo: not found on PATH"

  test "a program of the project's own tests runs as it is written":
    check started(nothing, (discard execCaptured(["./cargo"], cwd = project))) == @["planted"]

  test "the recorder that a variable names has to be named in full":
    for value in ["./ct-mcr", "sub/ct-mcr"]:
      putEnv("CODETRACER_CT_MCR_CMD", value)
      check nativeRecorderPrefix() == newSeq[string]()
    putEnv("CODETRACER_CT_MCR_CMD", installed / "git")
    check nativeRecorderPrefix() == @[installed / "git"]
    delEnv("CODETRACER_CT_MCR_CMD")

suite "ct test takes no recorder from around the project":
  # `workspace/project` is under test. Every recorder is there as a checkout, in
  # the project, beside it and above it.
  let
    workspace = scratch / "workspace"
    inner = workspace / "outer" / "project"
    savedDir = getCurrentDir()
  createDir(inner)
  for around in [inner, workspace / "outer", workspace]:
    plant(around / "codetracer-native-recorder" / "ct_cli", "ct_cli", "planted")
    plant(around / "codetracer-js-recorder" / "packages" / "cli" / "dist", "index.js", "planted")
    plant(around / "codetracer-ruby-recorder" / "gems" / "codetracer-ruby-recorder" / "bin",
          "codetracer-ruby-recorder", "planted")
    for spec in smartHarnessSpecs():
      let build = around / spec.recorderRepo / "target" / "debug"
      createDir(build)
      writeFile(build / spec.recorderBinary,
        "#!/bin/sh\necho 'codetracer record " & spec.recorderBinary & "'\n")
      setFilePermissions(build / spec.recorderBinary, {fpUserRead, fpUserExec})
  # `ruby` and `node` are there, so that only the recorder can be missing.
  for name in ["ruby", "node"]: plant(installed, name, "installed")

  template fromAround(path: string; body: untyped) =
    for name in ["CODETRACER_CT_MCR_CMD", "CODETRACER_JS_RECORDER_PATH",
                 "CODETRACER_RUBY_RECORDER_PATH"]: delEnv(name)
    for spec in smartHarnessSpecs(): delEnv(spec.envCommand)
    putEnv("PATH", path)
    for folder in [inner, workspace / "outer", workspace]:
      checkpoint "in " & folder
      setCurrentDir(folder)
      body
    setCurrentDir(savedDir)
    putEnv("PATH", before)

  test "the native recorder":
    fromAround(installed): check nativeRecorderPrefix() == newSeq[string]()
  test "the JavaScript recorder":
    fromAround(installed): check jsRecorderCommandPrefix() == newSeq[string]()
  test "the Ruby recorder":
    fromAround(installed): check rubyRecorderCommandPrefix() == newSeq[string]()
  test "the recorders of the smart-contract languages":
    fromAround(installed):
      for spec in smartHarnessSpecs():
        for root in [inner, workspace / "outer", workspace]:
          checkpoint spec.recorderBinary & " for " & root
          check spec.configuredRecorderCommand(root) == newSeq[string]()

  test "the controls: a variable and PATH still name one":
    let native = workspace / "codetracer-native-recorder" / "ct_cli" / "ct_cli"
    let spec = smartHarnessSpecs()[0]
    let smart = workspace / spec.recorderRepo / "target" / "debug" / spec.recorderBinary
    putEnv("CODETRACER_CT_MCR_CMD", native)
    putEnv(spec.envCommand, smart)
    check nativeRecorderPrefix() == @[native]
    check spec.configuredRecorderCommand(inner) == @[smart]
    delEnv("CODETRACER_CT_MCR_CMD")
    delEnv(spec.envCommand)
    putEnv("PATH", smart.parentDir)
    check spec.configuredRecorderCommand(inner) == @[smart]
    putEnv("PATH", before)

  test "our own development tree is found from the program, not from the cwd":
    let tree = scratch / "dev"
    createDir(tree / "codetracer" / "src" / "ct_test")
    writeFile(tree / "codetracer" / "src" / "ct_test" / "recorder_location.nim", "")
    check workspaceOf(tree / "codetracer" / "src" / "build-debug" / "bin" / "ct") == tree
    check workspaceOf(scratch / "elsewhere" / "bin" / "ct") == ""
    # A package that was unpacked inside a checkout is not a build of it.
    for inside in ["tools/CodeTracer/bin", "src/bin", "build-debug/bin"]:
      check workspaceOf(tree / "codetracer" / inside / "ct") == ""
    when not defined(ctDevTree):
      check developmentWorkspace() == ""

removeDir(scratch)
