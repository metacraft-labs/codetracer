## What the desktop may run from the loaded recording. A recording the record
## command registered on this machine (`Trace.ownRecording`) is the user's own
## program; any other recording's program, arguments, folders and project files
## are its author's, so nothing of it is run.

const ReRecordNotOwnMessage* =
  "This recording was not made by ct record on this machine, so it is not " &
  "re-recorded: its program and arguments are the recording's. Record the " &
  "program yourself to make a new recording."

func reRecordRefusal*(ownRecording: bool): string =
  ## Why the loaded recording is not re-recorded, or "" when it may be:
  ## re-recording runs its program, arguments and working folder.
  if ownRecording: "" else: ReRecordNotOwnMessage

const RunTestNotOwnMessage* =
  "This recording was not made by ct record on this machine, so no test is " &
  "run from it: the test file it names is the recording's. Open your own " &
  "project to run its tests."

func runTestRefusal*(recordingLoaded, ownRecording: bool): string =
  ## Why no test is run while this recording is loaded, or "" when one may
  ## be: a test run records the test file the loaded recording's location
  ## names. Without a loaded recording (Edit mode) the user chose the file.
  if not recordingLoaded or ownRecording: "" else: RunTestNotOwnMessage

const EditFolderNotOwnMessage* =
  "This recording was not made by ct record on this machine, so its folder " &
  "is not opened for editing: the folder is one the recording names. Open " &
  "your own project to edit it."

func editFolderRefusal*(ownRecording: bool): string =
  ## Why the folder the loaded recording's location names is not opened as a
  ## project when its session ends, or "" when it may be: a project folder
  ## gets version control, builds and test runs.
  if ownRecording: "" else: EditFolderNotOwnMessage

func folderChecksMayRun*(ownRecording: bool): bool =
  ## Whether the checks a window runs by itself on the folder the loaded
  ## recording's location names (the status bar's certificate label, which
  ## runs git there) may run: only for an own recording.
  ownRecording

func inferredBuildCommand*(ownRecording: bool; recorded, userDefault: string): string =
  ## The one build a project with no `.codetracer/build.yaml` offers: the
  ## compile command the loaded recording carries, only when it is own; else
  ## the user's configured `defaultBuild`; "" for none, which the build pane
  ## answers with how to add `.codetracer/build.yaml`. A recorded command of
  ## blanks only counts as none.
  if ownRecording:
    for c in recorded:
      if c notin {' ', '\t', '\r', '\n'}:
        return recorded
  userDefault

func readsBesideProgram*(ownRecording: bool): bool =
  ## Whether the desktop looks beside the program the loaded recording names
  ## (`<program>.nim`, `<program>.ct-build-sources.json` and the sources it
  ## lists) for its Nim source: only for an own recording.
  ownRecording

func watchesOpenedFile*(fromRecording, readsNamedFiles: bool): bool =
  ## Whether a file a page opened is watched for changes: with no recording
  ## open, or for a recording whose named files are read (an own one).
  not fromRecording or readsNamedFiles

func languageServersMayStart*(ownMarks: openArray[bool]): bool =
  ## Whether the window's language servers run, from the own mark of each
  ## recording loaded in the window, one per tab that holds one. A server
  ## loads the project of the folders it is given (build scripts, macros,
  ## project settings), and one client serves the documents of every tab:
  ## so none runs while any tab holds a recording that is not own. With no
  ## recording loaded (Edit mode) the user chose the folder.
  for own in ownMarks:
    if not own:
      return false
  true
