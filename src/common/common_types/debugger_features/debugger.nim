# Raw string concatenation here because there is no path concatenation on the JS side
let
  CT_SOCKET_PATH* = langstring(codetracerTmpPath & "/ct_socket")
  CT_CLIENT_SOCKET_PATH* = langstring(codetracerTmpPath & "/ct_client_socket")
  CT_DAP_SOCKET_PATH_BASE* = langstring(codetracerTmpPath & "/ct_dap_socket")
  CT_IPC_FILE_PATH* = langstring(codetracerTmpPath & "/ct_ipc")
  CT_PLUGIN_SOCKET_PATH* = langstring(codetracerTmpPath & "/codetracer_plugin_socket")
  CT_PYTHON_LOG_PATH_BASE* = langstring(codetracerTmpPath & "/log")

type
  RestartProcessArg* = object
    breakpoints*: BreakpointSetup
    resetLastLocation*: bool

  BugReportArg* = object
    title*: langstring
    description*: langstring
    # "Send with the report" (Figma issue-report-panel). Logs on by default.
    attachLogs*: bool
    attachTrace*: bool
    attachScreenshot*: bool

  UploadTraceArg* = object
    trace*: Trace
    programName*: langstring

  UploadedTraceData* = object
    ## AS-2 (`codetracer-specs/Sharing/Artifact-Store.md` §8, defect 3): this
    ## used to carry `downloadKey`, `controlId` and `expireTime` — the
    ## pre-M-REC-8 sharing service's tokens, none of which the modern upload
    ## path assigns.  It now carries what `ct upload` can actually answer, and
    ## says the kind rather than leaving it to be inferred.
    artifactId*: langstring
    kind*: langstring
    shareUrl*: langstring
      ## The link to hand to somebody else, and the argument `ct download`
      ## takes.

  UploadProgress* = object
    # M-REC-2: UUIDv7 recording-id string (wire-format DAP/MCP rename
    # is M-REC-5; for now we only flip the type to match Trace.recordingId).
    id*: langstring
    progress*: int
    msg*: langstring

  DeleteTraceArg* = object
    # M-REC-8: UUIDv7 ``recording_id`` string.  Field renamed in
    # M-REC-8 to align the JS IPC payload with the sharing-server wire
    # format ("recordingId" alongside "controlId" / "downloadKey").
    # ``controlId`` is a server-issued access token for the uploaded
    # copy and keeps its original name and semantics.
    recordingId*: langstring
    controlId*: langstring

  SocketAddressInfo* = object
    host*: langstring
    port*: int
    parameters*: langstring

  LayoutMode* = enum ## Layout mode for component and project objects
    DebugMode,
    EditMode,
    QuickEditMode,
    InteractiveEditMode,
    CalltraceLayoutMode

  EditorView* = enum
    ViewSource,
    ViewTargetSource,
    ViewInstructions,
    ViewAst,
    ViewCfg,
    ViewMacroExpansion,
    ViewCalltrace,
    ViewNoSource,
    ViewLowLevelCode,
    ViewEventContent

  Project* = object
    date*: DateTime
    folders*: seq[langstring]
    name*: langstring
    lang*: Lang
    mode*: LayoutMode
    saveID*: int
    # M-REC-3: dormant field.  Pre-M-REC-2 this was an ``int`` named
    # ``traceID``; flipped to ``string`` and renamed for the
    # Recording-Identifier-Migration semantic cleanup.  Nothing in the
    # current codebase sets or reads it; the rename keeps the type
    # surface consistent with sibling structs (``Trace.recordingId`` /
    # ``StartOptions.recordingID``) so that any future wire-format
    # serialisation does not have to chase a stale name.
    recordingID*: langstring

  SaveFile* = object
    path*: langstring
    line*: int

  Save* = object
    project*: Project
    files*: seq[SaveFile]
    fileMap*: TableLike[langstring, int]
    id*: int
