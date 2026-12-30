## headless_app/agent_harbor_session_parts.nim -- the two parts of an
## opened Agent Harbor session's tab, its activity and its changes, and the operations that switch between them, shared by the
## terminal and the GPUI window so the two say and do the same
## (Agent-Harbor-Front-End.md, "A session's changes in its tab").
##
## Under its facts a session's tab shows one part at a time. The switch line
## names both, the part shown marked. The part shown takes the keys: the
## activity in the `sessionActivity` scope, the Changes panel in the
## `changes` scope, and in each the same key (`c`, `overlay_rows`) shows the
## other part. A press on a part's name carries the operation that shows it.

type
  SessionPart* = enum
    spActivity = "Activity"
    spChanges = "Changes"

const
  ShowChangesOperation* = "session-activity.show-changes"
    ## The activity is shown: show the session's changes instead.
  ShowActivityOperation* = "changes.show-activity"
    ## The changes are shown: show the session's activity instead.
  NotFromChangesYetText* = "Not available from a session's changes yet"
    ## A press in the panel that asks its host for something no host does
    ## yet (open a file in the editor, the Tests panel, a recording).

proc showOperation*(part: SessionPart): string =
  ## The operation that shows `part`.
  case part
  of spActivity: ShowActivityOperation
  of spChanges: ShowChangesOperation
