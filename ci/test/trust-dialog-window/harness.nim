## The desktop's workspace trust (`src/frontend/index/workspace_trust.nim`,
## compiled with `-d:ctIndex -d:ctWorkspaceTrust`) as a node module, for
## `main.cjs`, which drives it in real Electron windows.
import std/[asyncjs, jsffi]
import ../../../src/frontend/index/workspace_trust

var module {.importc.}: JsObject
module.exports.useCt = proc(path: cstring) = trustCt = $path
module.exports.usePublic = proc(dir: cstring) = trustPublicDir = $dir
module.exports.offer = proc(window: JsObject; folder: cstring): Future[void] =
  offerWorkspaceTrust(window, $folder)
module.exports.state = proc(window: JsObject): cstring =
  cstring($windowTrust(window).state)
module.exports.levels = proc(window: JsObject): cstring =
  ## The folders the newest answer offers, one per line.
  var text = ""
  for level in windowTrust(window).levels: text.add level.folder & "\n"
  cstring(text)
module.exports.answerChannel = cstring(AnswerChannel)
module.exports.questionChannel = cstring(QuestionChannel)
