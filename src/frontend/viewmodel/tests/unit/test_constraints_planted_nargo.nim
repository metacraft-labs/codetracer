## The constraints pane measures a project with the installed `nargo`, never with
## a file of that name in the project. No mocks: the product's native host,
## `/bin/sh` and two programs that leave a mark when they are started.

when defined(js):
  echo "SKIP: the native host is not in this build"
else:
  import std/[os, unittest]
  import isonim/core/owner
  import ../../host/native_constraints_host
  import ../../viewmodels/constraints_vm

  let
    scratch = getTempDir() / "ct-planted-nargo-" & $getCurrentProcessId()
    project = scratch / "project"
    installed = scratch / "installed"
    marks = scratch / "marks"

  proc plant(folder, mark: string) =
    createDir(folder)
    writeFile(folder / "nargo", "#!/bin/sh\necho x >>'" & marks / mark & "'\n")
    setFilePermissions(folder / "nargo", {fpUserRead, fpUserWrite, fpUserExec})

  proc measured(path: string): seq[string] =
    ## The marks after one measurement of the project with this PATH.
    removeDir(marks)
    createDir(marks)
    let before = getEnv("PATH")
    putEnv("PATH", path)
    createRoot proc(dispose: proc()) =
      let host = newNativeConstraintsHost(createConstraintsVM(),
                                          proc(): string = project)
      discard host.refresh()
      for _ in 0 ..< 500:
        if not host.running or host.poll(): break
        sleep(10)
      host.stop()
      dispose()
    putEnv("PATH", before)
    for _, file in walkDir(marks, relative = true): result.add file

  plant(project, "planted")
  plant(installed, "installed")
  writeFile(project / "Nargo.toml", "[package]\nname = \"p\"\ntype = \"bin\"\n")

  suite "constraints: which nargo":
    test "the installed one, with a relative and an empty entry before it":
      for entry in [".", "", "./"]:
        checkpoint "PATH=" & entry
        check measured(entry & ":" & installed) == @["installed"]

    test "none, when PATH has no absolute entry with one":
      check measured(".").len == 0
      # The control: the planted one does run when its folder is named in full.
      check measured(project) == @["planted"]

  removeDir(scratch)
