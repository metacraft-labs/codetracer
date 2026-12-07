## headless_app/layout_arrange_mode.nim — the arrange mode's policy, for every
## front end (Layout-Gestures §5.3).
##
## The arrange mode is a pushed keymap layer (`ArrangeTable`) entered by one
## chord per base and then driven by single keys; its `r` sub-mode
## (`ArrangeResizeTable`) is a second layer above it, in which a direction
## grows the focused region, `Shift`+direction shrinks it, `Enter` keeps the
## session and `Escape` reverts it. The mode ends on `Enter`, `Escape`, a
## click, or any key its layers do not bind — that key is then resolved as
## if the mode had not been open (Base-Keymaps §5.4).
##
## This module decides WHAT a mode event means; a front end performs it: it
## pushes and pops the layers on its router, and applies the layout effects
## to its layout's history (the core's `mark`, `squashSince`, `revertTo`).
## The resize session is one undo entry: its steps are applied live, then
## squashed on `Enter` or reverted on `Escape` — or squashed when the mode
## ends any other way, since what the user saw applied stays applied.
##
## A value; pure; no clock.

type
  ArrangeState* = enum
    asClosed = "closed"
    asArranging = "arranging"
    asResizing = "resizing"
      ## The `r` sub-mode, above `asArranging`.

  ArrangeEvent* = enum
    aeEnter = "enter"
      ## `layout.arrange-mode`.
    aeResize = "resize"
      ## `layout.arrange-resize` (`r`).
    aeKeep = "keep"
      ## `layout.arrange-resize-keep` (`Enter` in the sub-mode).
    aeCancel = "cancel"
      ## `layout.arrange-resize-cancel` (`Escape` in the sub-mode).
    aeLeave = "leave"
      ## `layout.arrange-leave` (`Enter` / `Escape` in the mode), a click.
    aeUnboundKey = "unbound-key"
      ## A key neither layer binds: the mode ends and the key is resolved
      ## normally.

  ArrangeEffect* = enum
    efPushArrange = "push-arrange"
    efPopArrange = "pop-arrange"
    efPushResize = "push-resize"
    efPopResize = "pop-resize"
    efSquashSession = "squash-session"
      ## `squashSince(sessionMark)`: the session is one undo entry.
    efRevertSession = "revert-session"
      ## `revertTo(sessionMark)`: the session never happened.

  ArrangeStep* = object
    effects*: seq[ArrangeEffect]
      ## What the front end must do, in order.
    sessionMark*: int
      ## The history's `mark` the resize session began at, for
      ## `efSquashSession` / `efRevertSession`; -1 otherwise.

  ArrangeMode* = object
    state*: ArrangeState
    resizeMark*: int
      ## The history's `mark` when the resize session began; -1 outside one.

const
  ArrangeTable* = "layout-arrange"
    ## The arrange mode's layer.
  ArrangeResizeTable* = "layout-arrange-resize"
    ## Its `r` sub-mode's layer.

func initArrangeMode*(): ArrangeMode =
  ArrangeMode(state: asClosed, resizeMark: -1)

func isOpen*(m: ArrangeMode): bool = m.state != asClosed

func step*(m: var ArrangeMode; ev: ArrangeEvent;
           historyMark: int): ArrangeStep =
  ## Apply `ev` to the mode, given the layout history's current `mark`;
  ## answer what the front end must do. An event that means nothing in the
  ## current state answers nothing and changes nothing.
  result = ArrangeStep(effects: @[], sessionMark: -1)
  case m.state
  of asClosed:
    if ev == aeEnter:
      m.state = asArranging
      result.effects = @[efPushArrange]
  of asArranging:
    case ev
    of aeResize:
      m.state = asResizing
      m.resizeMark = historyMark
      result.effects = @[efPushResize]
    of aeLeave, aeUnboundKey, aeKeep, aeCancel:
      m.state = asClosed
      result.effects = @[efPopArrange]
    of aeEnter:
      discard
  of asResizing:
    result.sessionMark = m.resizeMark
    case ev
    of aeKeep:
      m.state = asArranging
      result.effects = @[efSquashSession, efPopResize]
    of aeCancel:
      m.state = asArranging
      result.effects = @[efRevertSession, efPopResize]
    of aeLeave, aeUnboundKey:
      # What the user saw applied stays applied, as one entry.
      m.state = asClosed
      result.effects = @[efSquashSession, efPopResize, efPopArrange]
    of aeEnter, aeResize:
      result.sessionMark = -1
      return
    m.resizeMark = -1

func operationEvent*(operation: string): tuple[known: bool, ev: ArrangeEvent] =
  ## The mode event an operation is, for the operations that are one.
  case operation
  of "layout.arrange-mode": (true, aeEnter)
  of "layout.arrange-resize": (true, aeResize)
  of "layout.arrange-resize-keep": (true, aeKeep)
  of "layout.arrange-resize-cancel": (true, aeCancel)
  of "layout.arrange-leave": (true, aeLeave)
  else: (false, aeLeave)
