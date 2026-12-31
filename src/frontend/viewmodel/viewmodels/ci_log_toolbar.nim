## viewmodels/ci_log_toolbar.nim — the CI log tab's toolbar as a value, for
## the front ends that draw it in their own editor chrome (the terminal's
## edit pane, the GPUI window's editor).
##
## The desktop draws the toolbar itself (`views/isonim_ci_log_tab_view`,
## `renderCiLogTab`): the Read-only badge, the Live badge while the log is
## still being written, then Follow output, Next error with the count of
## error lines, and Open trace when the log names a trace. This module says
## which of those a tab shows, under the desktop's conditions, and what each
## press calls — the `EditorVM` procedures the desktop's buttons call:
##
## | Item          | Shown when (desktop)                 | Press calls                  |
## | ------------- | ------------------------------------ | ---------------------------- |
## | Read-only     | always                               | —                            |
## | Live          | `tab.isLiveStreaming`                | —                            |
## | Follow output | always                               | `toggleVirtualAutoTail`      |
## | Next error    | `tab.errorLineIndices.len > 0`       | `jumpToNextVirtualError`     |
## | Open trace    | `tab.traceId` is set and not empty   | `openTraceFromVirtualFile`   |
##
## The error lines are the model's (`recomputeErrorIndices`, from each line's
## `isError`); nothing here classifies a line again.
##
## WORDS. The desktop's Follow output is a checkbox whose box says whether it
## is on (D-137). A terminal and a native window have no box to draw, so they
## say it in words, as they say "sync on" and "Auto-switch: on" (D-127,
## D-137): "Follow output: on" / "Follow output: off".
##
## Pure ViewModel code: no front end, no I/O.

import std/options

import isonim/core/signals

import ./editor_vm

type
  CiLogToolbarItemKind* = enum
    ctiReadOnly = "read-only"
    ctiLive = "live"
    ctiFollowOutput = "follow-output"
    ctiNextError = "next-error"
    ctiOpenTrace = "open-trace"

  CiLogToolbarItem* = object
    kind*: CiLogToolbarItemKind
    label*: string
      ## The words drawn, the desktop's ("Next error (2)"), the Follow output
      ## state said in words (see the header).
    pressable*: bool
      ## A control (Follow output, Next error, Open trace), not a badge.

const
  CiLogReadOnlyLabel* = "Read-only"
  CiLogLiveLabel* = "Live"
  CiLogFollowOutputLabel* = "Follow output"
  CiLogNextErrorLabel* = "Next error"
  CiLogOpenTraceLabel* = "Open trace"

proc followOutputLabel*(on: bool): string =
  ## Follow output, its state in words (D-127, D-137's native rule).
  CiLogFollowOutputLabel & (if on: ": on" else: ": off")

proc nextErrorLabel*(count: int): string =
  ## The desktop's Next error button, with the count of error lines.
  CiLogNextErrorLabel & " (" & $count & ")"

proc ciLogToolbarOf*(tab: VirtualFileTab): seq[CiLogToolbarItem] =
  ## The toolbar `tab` shows, in the desktop's order: its badges, then its
  ## controls (Follow output first, D-137's "check box first").
  result.add CiLogToolbarItem(kind: ctiReadOnly, label: CiLogReadOnlyLabel)
  if tab.isLiveStreaming:
    result.add CiLogToolbarItem(kind: ctiLive, label: CiLogLiveLabel)
  result.add CiLogToolbarItem(kind: ctiFollowOutput,
                              label: followOutputLabel(tab.autoTail),
                              pressable: true)
  let errors = tab.errorLineIndices.len
  if errors > 0:
    result.add CiLogToolbarItem(kind: ctiNextError,
                                label: nextErrorLabel(errors),
                                pressable: true)
  if tab.traceId.isSome and tab.traceId.get().len > 0:
    result.add CiLogToolbarItem(kind: ctiOpenTrace, label: CiLogOpenTraceLabel,
                                pressable: true)

proc virtualFileOf*(vm: EditorVM; uri: string): Option[VirtualFileTab] =
  ## The open virtual file `uri` of `vm`, or none.
  if vm.isNil:
    return none(VirtualFileTab)
  for t in vm.virtualFiles.val:
    if t.uri == uri:
      return some(t)
  none(VirtualFileTab)

proc ciLogToolbarFor*(vm: EditorVM; uri: string): seq[CiLogToolbarItem] =
  ## The toolbar of the open virtual file `uri`; empty when it is not open.
  let tab = vm.virtualFileOf(uri)
  if tab.isSome:
    result = ciLogToolbarOf(tab.get())

proc pressCiLogToolbarItem*(vm: EditorVM; uri: string;
                            kind: CiLogToolbarItemKind): int =
  ## A press on the toolbar's `kind` control of `uri`: the call the desktop's
  ## button makes. The file is made the active one first, as the desktop's
  ## tab is while it is shown (`ui/ci_log_tabs.ciLogTabActivated`). Answers
  ## the 1-based line the view goes to — `EditorVM.cursorLine` after the
  ## call — or 0 when it does not move: Follow output turned off, no error
  ## line, Open trace, a badge, a file not open.
  if vm.virtualFileOf(uri).isNone:
    return 0
  vm.activateVirtualFile(uri)
  case kind
  of ctiFollowOutput:
    vm.toggleVirtualAutoTail(uri)
    let tab = vm.virtualFileOf(uri).get()
    if tab.autoTail and tab.lines.len > 0: vm.cursorLine.val else: 0
  of ctiNextError:
    vm.jumpToNextVirtualError(uri)
  of ctiOpenTrace:
    discard vm.openTraceFromVirtualFile(uri)
    0
  of ctiReadOnly, ctiLive:
    0

proc followedLine*(vm: EditorVM; uri: string): int =
  ## Where Follow output puts the view of `uri` after its lines were opened
  ## or re-filled: its last line while Follow output is on and it has lines
  ## (`openVirtualFile`, `replaceVirtualLogContent`: the cursor goes to the
  ## last line), else 0. A refill that says the log is final turns Follow
  ## output off first (`replaceVirtualLogContent`), so it moves nothing.
  let tab = vm.virtualFileOf(uri)
  if tab.isNone or not tab.get().autoTail or tab.get().lines.len == 0:
    return 0
  tab.get().lines[^1].lineNumber
