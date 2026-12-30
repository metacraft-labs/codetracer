## viewmodel/host/native_notices.nim — where a native front end reads the
## About dialog's license notices from.
##
## The model (`viewmodels/about_vm.nim`) parses the notices and lays them out;
## it takes them as a value (`aboutModel(frontEnd, notices)`), so it stays
## host-free (`ci/test/hostfree-build.sh`). Reading the file is the host's
## part, and it is here, beside the other native hosts
## (`native_shell_host.nim` asks `getAppDir` the same way).
##
## The JavaScript front ends (the desktop renderer, the web page) and the
## WebAssembly core have no install directory: they carry the file in their
## bundle, and `about_vm.loadNotices` returns that copy. On those backends this
## module adds nothing, so a front end compiled for either can import it and
## call `loadNotices()`.

import ../viewmodels/about_vm

export about_vm

when not (defined(js) or defined(emscripten)):
  import std/[os, strutils]

  proc noticesCandidates*(): seq[string] =
    ## Where a native front end looks for the notices file, in order: the
    ## installed share directory beside its `bin/`, then the checkout it was
    ## compiled from (a development build run from the tree).
    result.add getAppDir().parentDir / "share" / "codetracer" / NoticesFileName
    result.add CheckoutNoticesPath

  proc loadNotices*(): Notices =
    ## The notices the first candidate holds, or why none could be read.
    for path in noticesCandidates():
      if fileExists(path):
        try:
          return parseNotices(readFile(path))
        except IOError as e:
          return Notices(problem: "could not read " & path & ": " & e.msg)
    Notices(problem: "the license notices file was not found (looked in " &
            noticesCandidates().join(", ") & ")")
