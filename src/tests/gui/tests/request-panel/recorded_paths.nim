## recorded_paths.nim
##
## The source-path table of a recorded request-panel fixture, read one way
## for every suite that reads it.
##
## A container's source paths are its ``paths.dat`` records, in id order;
## ``meta.dat`` carries no path list (internal-files.md §"``meta.dat``
## carries no path list").  ``recordedPaths`` reads them with the declared
## reader from container bytes the caller has already read
## (``openNewTraceFromBytes``, then ``pathCount`` and ``path(id)``), with no
## override of the record layout the container declares.  Every id is read
## and every string is kept as the reader returns it.
##
## A table that does not read is returned as an error that says where the
## reader refused it (and, for a refused record, how many paths the table
## declares), for the caller to fail on by name.  It is never
## asserted here, because a caller that checks more than this table (the
## cross-language conformance aggregate above all) has to report it and go
## on; and it is never answered as an empty table, which a container with no
## sources would also give.
##
## Native-only, like its callers: the reader decompresses through a zstd FFI.

import results
import codetracer_trace_writer/new_trace_reader

type
  PathTableRefusal* = enum
    ## Where the declared reader refused a source-path table.
    prOpen = "when the container is opened"
      ## ``openNewTraceFromBytes`` refused the container.  A container that
      ## declares a record layout (``meta.dat`` bit 4, column-aware, or bit
      ## 14, line counts) has every path record decoded when it is opened,
      ## so a damaged record of such a container is refused here.
    prRecord = "at one path record"
      ## The container opened and ``path(id)`` refused one record.  This is
      ## where a damaged record of a container that stores bare paths is
      ## refused.

  PathTableError* = object
    ## Why a source-path table did not read.
    message*: string
      ## The reader's own words, after the id and the count of the record
      ## when ``refusal`` is ``prRecord``.
    case refusal*: PathTableRefusal
    of prOpen:
      discard
    of prRecord:
      declaredCount*: uint64
        ## How many paths the table declares (``pathCount``).  The reader
        ## still answers this when one of the records does not read, so a
        ## caller can go on with a check that needs the count but not that
        ## record.

proc `$`*(e: PathTableError): string =
  e.message

proc recordedPaths*(bytes: seq[byte]): Result[seq[string], PathTableError] =
  ## The source paths of the container image ``bytes``, in id order.
  let opened = openNewTraceFromBytes(bytes)
  if opened.isErr:
    return err(PathTableError(refusal: prOpen,
      message: "the declared reader does not open the container: " &
        opened.error))
  let reader = opened.get()
  let count = reader.pathCount()
  var paths: seq[string] = @[]
  for id in 0'u64 ..< count:
    let entry = reader.path(id)
    if entry.isErr:
      return err(PathTableError(refusal: prRecord, declaredCount: count,
        message: "path " & $id & " of " & $count & " does not read: " &
          entry.error))
    paths.add(entry.get())
  ok(paths)
