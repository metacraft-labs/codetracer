## workspace_trust_words.nim — what the trust dialog, the prompts and the mark
## say (Workspace-Trust.md §2.2, §2.3, §2.5, §2.7).
##
## One place for the words, so the desktop's dialog, the terminal's and GPUI's
## prompts, `ct host`'s line and every status bar say the same thing. Plain
## constants and functions over strings: compiled by the C backend (`ct`, the
## terminal, GPUI) and by the JavaScript backend (the desktop's main process).

import std/strutils

type
  TrustChoice* = enum
    ## The answers the dialog offers, in the order §2.2 gives them. The
    ## organisation level joins with piece 7.
    tcThisFolder = "this-folder"
    tcFolderAbove = "folder-above"
    tcNotNow = "not-now"

const
  DialogTitle* = "Trust this folder?"
  WhatTrustMeans* = "Programs this project chooses can run on your computer."
    ## The one sentence §2.2 requires.
  AlsoLater* = "This also holds for everything that comes there later."
    ## Added for the folder above (§2.2, level 2).
  RestrictedMeans* = "Until then the workspace is restricted: you can read, " &
    "edit and replay, but nothing the project names is run."
  ThisFolderLabel* = "Trust this folder"
  FolderAboveLabel* = "Trust the folder above"
  NotNowLabel* = "Not now"
  UnkeptNote* = "This folder is on a disk that can be changed without " &
    "administrator rights, so the decision is not kept: trust lasts while " &
    "this workspace is open, and the next opening asks again."
  UnkeptSandboxNote* = "CodeTracer runs in a sandbox here and cannot tell " &
    "which disk this folder is on, so the decision is not kept: trust lasts " &
    "while this workspace is open, and the next opening asks again."

  RunOnceLabel* = "Run this once"
  RunOnceDetail* = "Or run only this command, now, without trusting the " &
    "folder. The next start asks again."
    ## Beside "Run this once" (§2.3), above the exact command, its folder and
    ## its environment changes.
  AlsoStarts* = "Also starts: "

  MarkTrusted* = "Trusted"
  MarkRestricted* = "Restricted"
  MarkUnread* = "Restricted: trust could not be read"
    ## When the answer could not be had (§2.7: nothing that cannot be read
    ## counts as trust).

func choiceLabel*(c: TrustChoice): string =
  case c
  of tcThisFolder: ThisFolderLabel
  of tcFolderAbove: FolderAboveLabel
  of tcNotNow: NotNowLabel

func dialogMessage*(folder: string): string =
  ## The dialog's first line: the folder, by its full path.
  "Do you trust the authors of the files in " & folder & "?"

func dialogDetail*(unkept: bool; unkeptWhy = ""): string =
  ## The dialog's body. `unkeptWhy` is the store's reason when `unkept`.
  result = WhatTrustMeans & " " & RestrictedMeans
  if unkept:
    result.add "\n\n" & (if unkeptWhy.contains("sandbox"): UnkeptSandboxNote
                         else: UnkeptNote)

func aboveDetail*(folder: string): string =
  ## Said beside the folder-above choice.
  "Trusts " & folder & " and everything in it. " & AlsoLater

func trustCommandLine*(folder: string): string =
  ## The line `ct host`, the mark and every command that does not ask name
  ## (§2.3): the user types it on the machine that holds the folder. A path
  ## that a shell would split or expand is quoted.
  const Plain = {'a'..'z', 'A'..'Z', '0'..'9', '/', '.', '_', '-', '+', ',',
                 ':', '@', '%'}
  var quoted = folder
  if folder.len == 0 or not folder.allCharsInSet(Plain):
    quoted = "'" & folder.replace("'", "'\\''") & "'"
  "ct trust add " & quoted

func notStartedLine*(what, reason, detail, lift: string): string =
  ## What a pane says for a start that did not happen (§2.3): what, why, and
  ## the `ct trust` line that would lift it.
  result = "Not run: " & what & ". " & reason
  if detail.len > 0: result.add " (" & detail & ")"
  result.add "."
  if lift.len > 0: result.add " To trust the folder: " & lift

func markSince*(folder, at: string): string =
  ## What selecting the mark names (§2.5): "Trusted: folder ~/work, since
  ## 2026-12-31". `at` is the ledger's ISO time; its date is shown.
  "Trusted: folder " & folder &
    (if at.len >= 10: ", since " & at[0 .. 9] else: "")
