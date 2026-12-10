import
  std / [ async, jsffi, json, options, strutils, sequtils ],
  results,
  traces,
  tab_answers,
  electron_vars,
  ../[ types ],
  ../lib/[ jslib, electron_lib ],
  ../../common/[ paths ],
  # `parseArtifactKind` — the ONE way a kind enters from untrusted input. Read
  # from `ct upload`'s stdout, this is untrusted input like any other, and a
  # `getStr("recording")` default here would be the same fallback-not-validator
  # mistake `Artifact-Store.md` §8 defect 10 records. The module is pure and
  # compiles on the JavaScript backend, which is why it can be imported here.
  ../../ct/online_sharing/[ artifact ],
  # The download box's text, read as ONE link or key and turned into the
  # `ct download` argument vector. Pure; compiles on the JavaScript backend.
  ../../ct/online_sharing/[ download_input ]

when defined(ctIndex) or defined(ctTest) or defined(ctInCentralExtensionContext):


  proc runUploadWithStreaming(
      path: cstring,
      args: seq[cstring],
      onData: proc(data: string),
      onDone: proc(success: bool, result: string)
  ) =
    setupLdLibraryPath()

    let process = nodeStartProcess.spawn(path, args)
    process.stdout.setEncoding("utf8")

    var fullOutput = ""

    process.stdout.toJs.on("data", proc(data: cstring) =
      let str = $data
      fullOutput.add(str)
      onData(str)
    )

    process.stderr.toJs.on("data", proc(err: cstring) =
      echo "[stderr]: ", err
      fullOutput.add($err)
    )

    process.toJs.on("exit", proc(code: int, _: cstring) =
      onDone(code == 0, fullOutput)
    )

  proc runProcess*(path: cstring, args: seq[cstring]): Future[JsObject] {.async.} =
    let processStart = await startProcess(path, args)
    if not processStart.isOk:
      return processStart.error
    return await waitProcessResult(processStart.value)

proc onUploadTraceFile*(sender: JsObject, response: UploadTraceArg) =
  runUploadWithStreaming(
    codetracerExe.cstring,
    @[
      cstring"upload",
      cstring"--trace-folder=" & response.trace.outputFolder
    ],
    onData = proc(data: string) =
      let jsonLine = parseJson(data.split("\n")[^2].strip())
      if jsonLine.hasKey("progress"):
        # Every answer of an upload goes to the tab that started it
        # (`tab_answers`).
        mainWindow.webContents.send("CODETRACER::upload-trace-progress",
        answerFor(response.toJs, UploadProgress(
          id: response.trace.recordingId,
          progress: jsonLine["progress"].getInt(),
          msg: jsonLine["message"].getStr("")
        ).toJs)),
    onDone = proc(success: bool, result: string) =
      if success:
        # AS-2: `ct upload`'s machine-readable result is the LAST non-empty
        # line, and it is reachable now — `uploadTrace` used to end every path
        # in `quit(...)`, so this branch parsed whatever narration happened to
        # be last (`Artifact-Store.md` §8 defect 2).  Scanning back for the
        # last non-empty line rather than indexing `[^2]` is what keeps this
        # working whether or not the command's final `echo` ends in a newline.
        var lastLine = ""
        for line in result.splitLines():
          if line.strip().len > 0:
            lastLine = line.strip()
        var uploadData = UploadedTraceData()
        try:
          let parsed = parseJson(lastLine)
          # No default kind. An absent or unrecognised token leaves `kind`
          # empty, which reads as "the result did not say", rather than
          # labelling somebody's review dataset a recording.
          let declaredKind = parseArtifactKind($parsed{"kind"}.getStr(""))
          uploadData = UploadedTraceData(
            artifactId: $parsed{"artifactId"}.getStr(""),
            kind: if declaredKind.isSome:
                    kindSpec(declaredKind.get).wireToken
                  else: "",
            shareUrl: $parsed{"shareUrl"}.getStr("")
          )
        except CatchableError:
          # The command succeeded but said nothing machine-readable. Reported
          # as an empty result rather than crashing the IPC handler, which is
          # what an unguarded `parseJson` here used to do.
          discard
        mainWindow.webContents.send("CODETRACER::upload-trace-file-received", answerFor(response.toJs, js{
          "argId": cstring(response.trace.program & ":" & $response.trace.recordingId),
          "value": uploadData
        }))
      else:
        mainWindow.webContents.send("CODETRACER::uploaded-trace-file-received", answerFor(response.toJs, js{
          "argId": cstring(response.trace.program & ":" & $response.trace.recordingId),
          "value": UploadedTraceData(shareUrl: "Errored")
        }))
  )

proc isJsString(value: JsObject): bool {.importjs: "(typeof # === 'string')".}

proc downloadFailureMessage*(outcome: ProcessOutcome): string =
  ## What the download box shows when `ct download` did not succeed: the
  ## reason `ct download` gave on its `error:` line (it writes its refusals
  ## there), else a general one. Exported for the main-process suites.
  for stream in [$outcome.stdout, $outcome.stderr]:
    for line in stream.splitLines():
      let trimmed = line.strip()
      if trimmed.startsWith("error:"):
        let reason = trimmed["error:".len .. ^1].strip()
        if reason.len > 0:
          return reason
  if outcome.spawnError.len > 0:
    return "CodeTracer could not start the download: " & $outcome.spawnError
  "The download did not succeed: the service could not be reached, or " &
    "the link or key is not valid."

proc onDownloadTraceFile*(sender: js, response: JsObject) {.async.} =
  ## The welcome screen's "Download URL or key" box.
  ##
  ## The request carries the box's text as ONE value, `downloadUrl`. It is
  ## checked again here (`download_input.downloadBoxSubmission`), because
  ## this handler also answers the socket clients of `ct host`, and it
  ## reaches `ct download` as the single argument `--url=<text>`
  ## (`download_input.downloadCommandArgs`): never split into several
  ## arguments, so nothing in it is read as an option. Which service the
  ## link belongs to is checked by `ct download`, against the configured one.
  # The download, and the recording it loads, answer the tab that asked.
  startLoadFor(response)
  let value = if response.isNil or response.isUndefined: jsUndefined
              else: response[cstring"downloadUrl"]
  let text = if isJsString(value): $value.to(cstring) else: ""
  let checked = downloadBoxSubmission(text)
  if not checked.ok:
    mainWindow.webContents.send "CODETRACER::failed-download",
      forLoadTab(js{errorMessage: cstring(checked.error)})
    return
  let outcome = await readProcessOutcome(
    codetracerExe.cstring,
    downloadCommandArgs(checked.input).mapIt(cstring(it)))

  if outcome.exitCode == 0 and outcome.spawnError.len == 0:
    # M-REC-3: ``ct download`` prints the UUIDv7 recording-id of the
    # imported trace on stdout (one line).  Take it verbatim.
    let recordingId = cstring(($outcome.stdout).strip())
    # The download itself succeeded; a replay that then does not start is
    # reported as a load failure, not as a successful download.
    if await prepareForLoadingTrace(recordingId, nodeProcess.pid.to(int)):
      await loadExistingRecord(recordingId)
      mainWindow.webContents.send "CODETRACER::successful-download",
        forLoadTab(js{})
  else:
    mainWindow.webContents.send "CODETRACER::failed-download",
      forLoadTab(js{errorMessage: cstring(downloadFailureMessage(outcome))})

proc onDeleteOnlineTraceFile*(sender: js, response: DeleteTraceArg) {.async.} =
  # M-REC-8: forward the UUIDv7 ``recording_id`` via ``--id=`` (the
  # consistent recording-id flag name across ``ct upload`` / ``ct
  # replay`` / ``ct trace-metadata`` per M-REC-6).  ``cmdDelete`` is
  # currently commented out in ``codetracerconf.nim``; this wiring is
  # kept in place so that re-enabling the subcommand only needs the
  # conf edit.
  let res = await readProcessOutput(
    codetracerExe.cstring,
    @[
      cstring"cmdDelete",
      cstring"--id=" & $response.recordingId,
      cstring"--control-id=" & response.controlId
    ]
  )

  mainWindow.webContents.send(
    "CODETRACER::delete-online-trace-file-received",
    answerFor(response.toJs, js{
      "argId": cstring($response.recordingId & ":" & response.controlId),
      "value": res.isOk
    })
  )

proc onSendBugReportAndLogs*(sender: js, response: BugReportArg) {.async.} =
  let process = await runProcess(
    codetracerExe.cstring,
    @[cstring"report-bug",
      cstring"--title=" & response.title,
      cstring"--description=" & response.description,
      cstring($callerProcessPid),
      cstring"--confirm-send=0"]
  )
