## Agent Harbor installation support for CodeTracer.
##
## CodeTracer depends on Agent Harbor for AI-powered debugging assistance.
## This module detects whether Agent Harbor is already installed and, if not,
## downloads and runs the official installer script from
## ``https://install.agent-harbor.com``.
##
## The installer is a self-contained shell script that handles its own
## privilege escalation (via ``sudo``), distribution detection, and package
## installation.
##
## The script is downloaded completely before any of it runs, and only the
## download is tried again. The installer gets this process's terminal: there it
## shows the user what it is about to do and asks. Without a terminal it goes on
## as if the answer were yes, so it is not started for ``ct install --json``,
## whose reader is a program (``agentHarborStep``). Every outcome is non-fatal:
## CodeTracer continues to work without Agent Harbor, and the user is informed at
## the end of the install process.

import ./[install_progress, tool_lookup]
import
  std/[os, osproc, streams, strformat, strutils, tempfiles],
  results

const
  AgentHarborInstallUrl* = "https://install.agent-harbor.com"
    ## The official installer: one script for ``sh``.

  AgentHarborCommand* = "ct install --agent-harbor --path=false " &
      "--desktop=false --bpf=false"
    ## Installs Agent Harbor and nothing else: every step of ``ct install`` is on
    ## unless it is switched off.

  MaxDownloadRetries = 3
    ## Number of download attempts before giving up.

# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------

proc isAgentHarborInstalled*(): bool =
  ## Returns true if the ``ah`` command is available on PATH.
  ## This is the primary Agent Harbor CLI binary installed by all
  ## package variants (full, cli-only, fs-only).
  findTool("ah").len > 0

# ---------------------------------------------------------------------------
# Installation
# ---------------------------------------------------------------------------

proc downloadInstaller(curl, script: string): string =
  ## Downloads the installer to the file ``script``. "" when all of it is there,
  ## else why not.
  removeFile(script)
  let process = startProcess(
    curl, args = ["-fsSL", "-o", script, AgentHarborInstallUrl],
    options = {poStdErrToStdOut})
  defer: process.close()
  let said = process.outputStream.readAll().strip
  let status = process.waitForExit()
  if status != 0:
    return if said.len > 0: said.splitLines[^1]
           else: fmt"curl ended with exit status {status}"
  if not fileExists(script) or not readFile(script).startsWith("#!"):
    return "what the server sent is not a script"

proc removeDownload(folder: string) =
  ## A folder that cannot be removed says nothing about the installation.
  try: removeDir(folder)
  except CatchableError: discard

proc installAgentHarbor*(): Result[void, string] =
  ## Downloads and runs the Agent Harbor installer script.
  ##
  ## The installer handles its own privilege escalation, distribution
  ## detection, signature checks and package installation. It is started once,
  ## without options, and asks its questions on the terminal.
  ##
  ## Returns ``ok()`` if Agent Harbor is there, already or now. The message of
  ## ``err`` says which it was: not downloaded, or not installed.

  if isAgentHarborInstalled():
    return ok()

  let curlPath = findTool("curl")
  if curlPath.len == 0:
    return err(
      "The Agent Harbor installer was not downloaded: curl is not installed.")

  try:
    let folder = createTempDir("ct-agent-harbor-", "")
    defer: removeDownload(folder)
    # Before anything is in it: what is started from it is this user's alone.
    setFilePermissions(folder, {fpUserRead, fpUserWrite, fpUserExec})
    let script = folder / "install.sh"

    var problem = ""
    for attempt in 1..MaxDownloadRetries:
      problem = downloadInstaller(curlPath, script)
      if problem.len == 0:
        break
      if attempt < MaxDownloadRetries:
        echo fmt"Download of the Agent Harbor installer: attempt {attempt} failed, retrying..."
    if problem.len > 0:
      return err(
        "The Agent Harbor installer was not downloaded from " &
        fmt"{AgentHarborInstallUrl}: {problem}")

    stdout.flushFile()
    let installer = startProcess(
      "/bin/sh", args = [script], options = {poParentStreams})
    defer: installer.close()
    let status = installer.waitForExit()
    if status != 0:
      # A user who answers no ends the installer with status 1, as most of its
      # errors do. So this must be true of both, and calls neither a failure.
      return err(
        "Agent Harbor was not installed: its installer ended with exit status " &
        fmt"{status}. What it wrote above says why.")
  except CatchableError as e:
    return err(fmt"Agent Harbor was not installed: {e.msg}")

  if not isAgentHarborInstalled():
    # On NixOS the installer changes nothing and prints a configuration.
    return err(
      "The Agent Harbor installer has ended, and `ah` is not on PATH yet. " &
      "What it wrote above says what is left to do.")
  ok()

proc agentHarborStep*(reporter: InstallReporter) =
  ## The Agent Harbor step of ``ct install``.
  if reporter.jsonMode and not isAgentHarborInstalled():
    # A program reads this. Nobody would see the installer's text or answer its
    # question.
    reporter.report(
      stepAgentHarbor, statusSkipped,
      "Agent Harbor was not installed: its installer asks questions. " &
      "Run `" & AgentHarborCommand & "` in a terminal.")
    return
  reporter.report(stepAgentHarbor, statusStarted, "Installing Agent Harbor")
  let outcome = installAgentHarbor()
  if outcome.isErr:
    reporter.report(stepAgentHarbor, statusFailed, outcome.error)
  else:
    reporter.report(stepAgentHarbor, statusCompleted, "Agent Harbor is installed")
