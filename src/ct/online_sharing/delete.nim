import ../utilities/ct_output
import std/[ os, strformat, uri ]
import ../utilities/[ types, bounded_http ]
import ../../common/[ config, trace_index ]

proc requestRemoteDelete*(url: string) {.raises: [ValueError, Exception].} =
  ## Sends the delete request `url` names and returns once the service answers
  ## 2xx. The request carries its credential in `url`, so it follows no
  ## redirect: a 3xx, like any other status, is a failed delete
  ## (`ValueError`). At most `MaxSmallAnswerBytes` of the answer are read.
  let reply = boundedRequest(url, MaxSmallAnswerBytes)
  if reply.code < 200 or reply.code >= 300:
    raise newException(ValueError, "the delete was refused: HTTP " & $reply.code)

proc deleteRemoteFile*(id: string, controlId: string, config: Config) {.raises: [ValueError, Exception].} =
  ## M-REC-2 / M-REC-8: ``id`` is the UUIDv7 ``recording_id`` of the
  ## locally stored copy of the trace whose remote-share columns we are
  ## clearing.  ``controlId`` is the server-issued access token used to
  ## authenticate the remote delete; the two ids live in distinct
  ## namespaces (see parent spec §6.7).  The column names in
  ## ``updateField`` track the post-M-REC-2 schema (``remote_share_*``
  ## snake_case) per parent spec §5.
  let test = false
  try:
    requestRemoteDelete(fmt"{parseUri(config.traceSharing.baseUrl) / config.traceSharing.deleteApi}?ControlId={controlId}")

    updateField(id, "remote_share_download_key", "", test)
    updateField(id, "remote_share_control_id", "", test)
    updateField(id, "remote_share_expire_time", -1, test)
  except CatchableError as e:
    raise newException(ValueError, "error: Can't delete trace")

proc deleteTraceCommand*(id: string, controlId: string) =
  let config = loadConfig(folder=getCurrentDir(), inTest=false)

  if not config.traceSharing.enabled:
    outputLine TRACE_SHARING_DISABLED_ERROR_MESSAGE
    quit(1)

  try:
    deleteRemoteFile(id, controlId, config)
  except CatchableError as e:
    outputLine e.msg
    quit(1)

  quit(0)
