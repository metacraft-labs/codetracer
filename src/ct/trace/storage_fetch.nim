## Reading one object from trace storage into a file.
##
## `ct host` reads the objects a shared manifest names (a CTFS file, its
## shards, its support files) from the storage server at the storage base
## URL, with the storage token. An object may also name an absolute URL of
## its own.
##
## * The token goes only to the storage base URL's own origin (scheme, host
##   and port), as a header of that one request; an object on any other
##   origin is fetched without it.
## * The object is streamed to its file, never held in memory as a whole,
##   and limited in size.
## * The storage server's answer must be 200. A redirect from it is followed
##   once, without the token, and only to a URL `downloadUrlProblem` accepts
##   (`https://`, or `http://` to a loopback host); no further redirect is
##   followed. One deadline covers the read and its redirect.
## * On any failure the file is removed, and the `ValueError` names the
##   object, in words `ct host` classifies as a storage failure ("storage read
##   failed", "storage protocol error").
## * `ct host` fetches each object it imports into a new private folder
##   (`fetchIntoPrivateFolder`), which is removed when the fetch fails and once
##   the import returns or raises (`importFromPrivateFolder`).

import std/[httpclient, monotimes, os, strformat, strutils, times, uri]
import ../utilities/bounded_http

const PrivateFolderPrefix = "ct-host-storage-"

type StorageReadFailed* = object of ValueError
  ## The storage server's answer was not the object: a status other than 200,
  ## a redirect without a `Location`, or a deadline passed at a redirect.

proc urlOrigin*(url: string): string =
  ## `scheme://host:port`, lower-cased, with the scheme's default port made
  ## explicit; empty for a URL that is not http or https.
  let u = parseUri(url)
  let scheme = u.scheme.toLowerAscii()
  if scheme notin ["http", "https"] or u.hostname.len == 0:
    return ""
  let port =
    if u.port.len > 0: u.port
    elif scheme == "https": "443"
    else: "80"
  scheme & "://" & u.hostname.toLowerAscii() & ":" & port

proc storageHeaders*(url, baseUrl, token: string): HttpHeaders =
  ## The headers of a request for `url`: the storage token only when there is
  ## one and `url` is on `baseUrl`'s origin.
  result = newHttpHeaders()
  let origin = urlOrigin(url)
  if token.len > 0 and origin.len > 0 and origin == urlOrigin(baseUrl):
    result["Authorization"] = "Bearer " & token

proc fetchStorageUrlTo*(url, path, label, baseUrl, token: string,
                        maxBytes = DefaultMaxDownloadBytes,
                        deadlineMs = DefaultDownloadDeadlineMs) =
  ## Writes the object at `url` to `path`, by the rules in the module header,
  ## at most `maxBytes` long and within `deadlineMs`, a redirect included.
  ## Raises `ValueError`.
  let started = getMonoTime()
  var output = open(path, fmWrite)
  let sink = proc (chunk: string) = output.write(chunk)
  try:
    try:
      let reply = boundedRequest(url, maxBytes,
        headers = storageHeaders(url, baseUrl, token),
        deadlineMs = deadlineMs, sink = sink)
      if reply.code >= 300 and reply.code < 400:
        let location: string = reply.headers.getOrDefault("Location")
        if location.len == 0:
          raise newException(StorageReadFailed,
            fmt"{label} storage read failed: HTTP {reply.code} with no Location from {url}")
        let target = $combine(parseUri(url), parseUri(location))
        let left = deadlineMs - int((getMonoTime() - started).inMilliseconds)
        if left < 1:
          raise newException(StorageReadFailed,
            fmt"{label} storage read failed: the deadline of {deadlineMs} ms passed at a redirect from {url}")
        discard streamDownload(target, maxBytes, sink, deadlineMs = left)
      elif reply.code != 200:
        raise newException(StorageReadFailed,
          fmt"{label} storage read failed: HTTP {reply.code} from {url}")
    finally:
      output.close()
  except StorageReadFailed as e:
    try: removeFile(path) except CatchableError: discard
    raise e
  except CatchableError as e:
    try: removeFile(path) except CatchableError: discard
    raise newException(ValueError, fmt"{label} storage protocol error: {e.msg}")

proc fetchIntoPrivateFolder*(fetch: proc (dir: string): string,
                             parent = getTempDir()): string =
  ## Makes a new private folder in `parent` (`newPrivateTempDir`), runs
  ## `fetch` with it and returns what `fetch` returns: the path of the fetched
  ## file, directly in that folder. When `fetch` raises, the folder and
  ## everything in it are removed before the exception goes on.
  let dir = newPrivateTempDir(PrivateFolderPrefix, parent)
  removingOnRaise(dir):
    result = fetch(dir)

proc importFromPrivateFolder*(path: string,
                              importer: proc (path: string): string): string =
  ## Runs `importer` on `path`, a file directly in a private folder of its
  ## own (`fetchIntoPrivateFolder`), and returns what it returns. The folder
  ## is removed once `importer` returns or raises: an import keeps a copy of
  ## what it needs. A `path` in any other folder is refused (`ValueError`)
  ## before `importer` runs, so no folder of the user's is ever removed.
  if not path.parentDir.extractFilename.startsWith(PrivateFolderPrefix):
    raise newException(ValueError,
      "not a file in a private storage folder: " & path)
  try:
    result = importer(path)
  finally:
    try: removeDir(path.parentDir) except CatchableError: discard
