## The spelling in which two paths of source files are compared.
##
## On macOS `/var` and `/tmp` are links into `/private`, so one file can reach
## the window under both names: the debugger's stop has the one the recorder
## resolved, an editor tab the other. The window can't ask the file system: it
## also runs in a browser, and a recording can come from another computer. So
## this is a rule over the text. A tab's name shortens only `/private/var`; the
## comparison also takes `/private/tmp` and `/tmp` as one.
##
## Its limit: a stop doesn't say which system it was recorded on, so two
## different files `/var/x` and `/private/var/x` of a Linux recording count as
## one, and so do `/tmp/x` and `/private/tmp/x`.

import std/strutils

func canonicalSourcePath*(path: string): string =
  ## `path` in the spelling of an editor's source tab: `/var/…` for
  ## `/private/var/…`, everything else as it is.
  if path.startsWith("/private/var/"): path["/private".len .. ^1]
  else: path

func sameSourceFile*(a, b: string): bool =
  ## Whether `a` and `b` are the same source file, each by its full path. (A
  ## recording's relative path is `low_level_code_vm.sameSourcePath`'s case.)
  func spelled(path: string): string =
    if path.startsWith("/private/tmp/"): path["/private".len .. ^1]
    else: canonicalSourcePath(path)
  a.len > 0 and spelled(a) == spelled(b)
