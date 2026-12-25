## File transfer via presigned S3 URLs.
##
## Replaces the C# ``MonolithFileTransferClient``. Handles PUT upload
## (with ETag extraction) and GET download to disk.
##
## A presigned URL comes from the service, so both directions check it first
## (``bounded_http.downloadUrlProblem``: https, or http only to a loopback
## host) and follow no redirect, which would lead to a URL nobody checked.

import std/[httpclient, net, os, strutils, tempfiles]
import ../utilities/bounded_http

proc putBytes*(url: string, fileData: string): string =
  ## Uploads ``fileData`` to the presigned ``url`` via HTTP PUT.
  ## Returns the ETag header value from the response (needed for upload
  ## confirmation). Raises on HTTP error or missing ETag.
  ##
  ## AS-3 replaced the previous path-taking ``putFile`` with this.  A protected
  ## part's bytes are the *sealed* bytes, which exist only in memory: writing
  ## them to a temporary file so that a path-taking PUT could read them back
  ## would put ciphertext — and, for the moment it takes to write it, a file
  ## whose deletion has to be got right — somewhere neither the caller nor the
  ## reader asked for.  ``artifact_store.partBytesToSend`` reads the file, so a
  ## second procedure that also read files would have been a caller-less
  ## alternative spelling of the same request.
  ##
  ## The C# implementation uses ``StreamContent`` with explicit Content-Length.
  ## We hold the body in memory; see ``Artifact-Store.md`` §8 defect 7 for why
  ## streaming is still open and why the bound is one *part*.
  let problem = downloadUrlProblem(url)
  if problem.len > 0:
    raise newException(IOError, "Refusing to upload: " &
      problem.replace("download URL", "upload URL") & ".")
  let fileSize = fileData.len

  let client = newHttpClient(
    maxRedirects = 0,
    sslContext = newContext(verifyMode = CVerifyPeer))
  defer: client.close()

  client.headers = newHttpHeaders({
    "Content-Type": "application/octet-stream",
    "Content-Length": $fileSize,
  })

  let response = client.request(url, httpMethod = HttpPut, body = fileData)
  let code = response.code.int
  if code < 200 or code >= 300:
    raise newException(IOError,
      "Upload failed with status " & response.status)

  # Extract ETag from response headers. The C# code tries both the typed
  # ETag property and raw header lookup.
  result = response.headers.getOrDefault("ETag")
  if result.len == 0:
    result = response.headers.getOrDefault("etag")
  # Strip surrounding quotes if present (S3 returns quoted ETags).
  result = result.strip(chars = {'"'})
  if result.len == 0:
    raise newException(IOError,
      "Upload succeeded but no ETag was returned in response headers.")

proc downloadToFile*(url: string, filePath: string,
                     maxBytes = DefaultMaxDownloadBytes) =
  ## Downloads the file at presigned ``url`` and saves it to ``filePath``,
  ## replacing a file already there. Creates parent directories if needed.
  ##
  ## The body is streamed (``bounded_http.streamDownload``) into a new
  ## temporary file beside ``filePath``, created exclusively, and moved into
  ## place only once it is complete. A body larger than ``maxBytes``, a
  ## redirect, a URL that fails the check or a non-2xx answer raises
  ## ``IOError``; network and TLS errors propagate as they are. On any
  ## failure the temporary file is removed and ``filePath`` is left as it
  ## was.
  let dir = parentDir(filePath)
  if dir.len > 0 and not dirExists(dir):
    createDir(dir)
  let (tmp, tmpPath) = createTempFile("." & extractFilename(filePath) & ".",
                                      ".part",
                                      dir = (if dir.len > 0: dir else: getCurrentDir()))
  var isOpen = true
  var done = false
  try:
    discard streamDownload(url, maxBytes, proc (chunk: string) =
      tmp.write(chunk))
    tmp.close()
    isOpen = false
    moveFile(tmpPath, filePath)
    done = true
  except DownloadRefused as e:
    raise newException(IOError, e.msg)
  finally:
    if isOpen:
      tmp.close()
    if not done:
      try: removeFile(tmpPath) except OSError: discard
