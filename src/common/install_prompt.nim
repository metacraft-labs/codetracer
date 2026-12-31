## What the desktop's first-run installation prompt offers, what it starts for
## the boxes that are ticked, and how it reads the end of the privileged part.
##
## Text and booleans only, so that the main process
## (``frontend/index/install.nim``), the dialog (``frontend/subwindow.nim``) and
## the C tests share it.

import std/strutils

type
  InstallBoxes* = object
    ## One flag for each box: which are offered, or which are ticked.
    path*, desktop*, bpf*, agentHarbor*: bool

const
  OfferArgument* = "--ct-install-offer="
    ## The dialog's process gets the boxes to show as this argument.
  AdministratorProgram* = "pkexec"
  StatusCancelled* = "cancelled"
    ## Beside the statuses of ``ct install --json`` (``InstallStatus``): the user
    ## closed the password dialog.

func promptResult*(allWell, anyCompleted: bool): string =
  ## What the dialog is told at the end. "nothing": no step went wrong, and none
  ## installed anything either, as when no box was ticked.
  if not allWell: "problem"
  elif anyCompleted: "ok"
  else: "nothing"

func promptHeadline*(status: string): seq[string] =
  ## The dialog's headline: "" before the installation, "installing" during it,
  ## then what ``promptResult`` gave.
  case status
  of "": @["CodeTracer is not installed.", "Do you want to install it now?"]
  of "installing": @["Installing CodeTracer..."]
  of "ok": @["CodeTracer is installed."]
  of "nothing": @["CodeTracer is not installed."]
  else: @["CodeTracer is not completely installed."]

func offeredBoxes*(linux, hasBpfPrograms, fromAppImage, ctOnPath: bool): InstallBoxes =
  ## ``hasBpfPrograms``: this build contains them; without them setting up BPF
  ## monitoring has nothing to set up. ``ctOnPath``: another `ct` than this
  ## one's own folder has is found by name already. On Linux that is so after
  ## installing a distribution package, and a link of ours could hide it. An
  ## AppImage is asked about all the same: its link names the AppImage.
  InstallBoxes(
    path: fromAppImage or not linux or not ctOnPath,
    desktop: linux,
    bpf: linux and hasBpfPrograms,
    agentHarbor: linux)

func both*(ticked, offered: InstallBoxes): InstallBoxes =
  InstallBoxes(
    path: ticked.path and offered.path,
    desktop: ticked.desktop and offered.desktop,
    bpf: ticked.bpf and offered.bpf,
    agentHarbor: ticked.agentHarbor and offered.agentHarbor)

func stepNames*(boxes: InstallBoxes): seq[string] =
  ## As ``ct install --json`` names its steps (``InstallStep``).
  if boxes.path: result.add "path"
  if boxes.desktop: result.add "desktop"
  if boxes.bpf: result.add "bpf"
  if boxes.agentHarbor: result.add "agent-harbor"

func boxesNamed*(names: string): InstallBoxes =
  ## The boxes of a comma-separated list of ``stepNames``.
  let listed = names.split(',')
  InstallBoxes(
    path: "path" in listed,
    desktop: "desktop" in listed,
    bpf: "bpf" in listed,
    agentHarbor: "agent-harbor" in listed)

func installArguments(boxes: InstallBoxes): seq[string] =
  # Every step by name: `ct install` runs each one that isn't switched off. And
  # as `=false`: it refuses the `--no-` forms.
  @["install", "--path=" & $boxes.path, "--desktop=" & $boxes.desktop,
    "--bpf=" & $boxes.bpf, "--agent-harbor=" & $boxes.agentHarbor, "--json"]

func userArguments*(ticked: InstallBoxes): seq[string] =
  ## What ``ct`` is started with as the user: every step but BPF, which needs
  ## the administrator.
  var boxes = ticked
  boxes.bpf = false
  boxes.installArguments

func administratorArguments*(): seq[string] =
  InstallBoxes(bpf: true).installArguments

func administratorProblem*(exitCode: int; spawnError: string):
    tuple[status, message: string] =
  ## What became of the privileged part when it ended without a word of its own.
  ## pkexec(1): 126 when the user dismissed the password dialog, 127 when the
  ## authorization was refused or it could not go on.
  if spawnError.len > 0:
    ("failed", AdministratorProgram & " could not be started: " & spawnError)
  elif exitCode == 126:
    (StatusCancelled, "the administrator password was not given")
  elif exitCode == 127:
    ("failed", "the administrator's permission was refused, or the program " &
      "could not be started")
  elif exitCode == 0:
    ("failed", "it ended without a result")
  else:
    ("failed", "it ended with exit status " & $exitCode)

proc findOnPath*(name, searchPath, exceptIn: string;
                 exists: proc(path: string): bool): string =
  ## The file ``name`` in the absolute folders of ``searchPath``, or "".
  ## ``exceptIn``: a folder that doesn't count.
  for folder in searchPath.split(':'):
    if folder.startsWith("/") and folder.strip(leading = false, chars = {'/'}) !=
        exceptIn.strip(leading = false, chars = {'/'}):
      let candidate = folder & "/" & name
      if exists(candidate): return candidate
