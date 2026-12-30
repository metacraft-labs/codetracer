## The desktop's page rules as a node module, for `main.cjs`.
import std/jsffi
import ../../../src/frontend/index/page_policy

var module {.importc.}: JsObject
module.exports.install = proc(session: JsObject; folder: cstring) = installPagePolicy(session, $folder)
module.exports.allow = proc(port: int; alive: proc(): bool) = allowLoopbackPort(port, alive)
