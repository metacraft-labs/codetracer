## index/config_defaults.nim — a user's configuration file laid over the
## shipped one, so a key the user did not write takes its shipped default.
##
## The user's `.config.yaml` is loaded with js-yaml, which knows no schema and
## supplies no defaults. A file that sets only what its author cares about —
## `editor: { wordWrap: on }`, exactly what Editor-Word-Wrap.md §4.1 tells a
## user to write — used to reach the renderer with no `flow`, no `bindings`,
## no `showMinimap`, and the Monaco editor path read those fields without a
## guard: the window stayed blank and no editor ever opened (codetracer-pm
## issue 2026-12-01, "word-wrap-persists-when-configured never opens its file
## on the Monaco lane"). The shared editor path happened to survive, which is
## why only the Monaco lane saw it.
##
## The rule is the usual one for layered settings: an OBJECT is merged key by
## key, recursively; any other value the user wrote (a scalar, an array, an
## explicit `null`) replaces the shipped one whole. One top-level object is
## also taken whole: `bindings`, a table of shortcuts that `initShortcutMap`
## checks for conflicts. Merged, a user's `bindings` that moved an action to
## a key the shipped table gives another action would gain a conflict the
## user never wrote; a user who writes the block writes all of it, as before.
## Pure: it reads no file.

import std/jsffi

proc isPlainObject(v: JsObject): bool {.importjs:
  "((v) => v !== null && typeof v === 'object' && !Array.isArray(v))(#)".}
proc keysOf(v: JsObject): seq[cstring] {.importjs: "Object.keys(#)".}
proc hasOwn(v: JsObject; key: cstring): bool {.importjs:
  "Object.prototype.hasOwnProperty.call(#, #)".}
proc newObject(): JsObject {.importjs: "({})".}

const TakenWhole* = [cstring"bindings"]
  ## Top-level keys whose user value replaces the shipped one whole.

proc withShippedDefaults*(user, shipped: JsObject;
                          takenWhole: openArray[cstring] = TakenWhole): JsObject =
  ## `user` laid over `shipped`. Neither argument is modified. A `user` that
  ## is not an object (an empty file loads as `undefined`) is the shipped
  ## configuration; a `shipped` that is not one leaves `user` as it is.
  if not isPlainObject(shipped):
    return user
  if not isPlainObject(user):
    return withShippedDefaults(newObject(), shipped, takenWhole)
  result = newObject()
  for key in keysOf(shipped):
    result[key] = shipped[key]
  for key in keysOf(user):
    let mine = user[key]
    if key notin takenWhole and hasOwn(shipped, key) and
       isPlainObject(mine) and isPlainObject(shipped[key]):
      result[key] = withShippedDefaults(mine, shipped[key], [])
    else:
      result[key] = mine
