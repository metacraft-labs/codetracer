## notification_time_unit_test.nim
##
## A NOTICE THE RENDERER MAKES CARRIES ITS TIME IN UNIX SECONDS, like every
## other notice.
##
## ## The defect this pins
##
## `Notification.time` is Unix seconds everywhere it is produced: the engine
## stamps it with `wall_clock::unix_seconds` (`src/db-backend/src/wall_clock.rs`)
## and `newNotification` with `getTime().toUnix`. `event_helpers.makeNotification`
## — behind `infoMessage`, `warnMessage`, `errorMessage` and `successMessage`,
## i.e. every notice the renderer raises itself — stamped `Date.now()`, which
## is MILLISECONDS. The notification history (`ui/status.notificationTimeText`)
## reads seconds, so each of those notices showed a wrong clock time ("22:33:28"
## for a notice raised at 16:33), while the engine's notices beside it were
## right.
##
## ## What is asserted
##
## A notice from `makeNotification`, of every kind, carries a time within a
## few seconds of `getTime().toUnix` taken around it. A millisecond stamp is a
## thousand times larger and fails by a wide margin.

import std/[times, unittest]
import ../types
import ../event_helpers

const SlackSeconds = 5'i64
  ## Generous: the stamp and the reference are read microseconds apart.

suite "makeNotification stamps Unix seconds":
  for kind in [NotificationKind.NotificationInfo,
               NotificationKind.NotificationWarning,
               NotificationKind.NotificationError,
               NotificationKind.NotificationSuccess]:
    test "a " & $kind & " notice's time is now, in seconds":
      let before = getTime().toUnix
      let notification = makeNotification(kind, cstring"a notice")
      let after = getTime().toUnix
      check notification.time >= before - SlackSeconds
      check notification.time <= after + SlackSeconds
