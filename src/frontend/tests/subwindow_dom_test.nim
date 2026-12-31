## subwindow_dom_test.nim
##
## WHAT THE INSTALLATION DIALOG SAYS, before, during and after: the real
## `subwindow.nim`, drawn into jsdom's page. The test clicks its buttons and sends
## it the main process's messages; `subwindow_page.nim` stands in for Electron.
##
## Text only: jsdom has no layout, so how it looks isn't tested here.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).

import std/[jsffi, strutils, unittest]
import subwindow_page
import ../subwindow

const Command = "`ct install --agent-harbor --path=false --desktop=false " &
  "--bpf=false`"

proc textsOf(selector: cstring): JsObject {.importjs:
  "Array.from(document.querySelectorAll(#), (e) => e.textContent.trim())".}
proc count(list: JsObject): int {.importjs: "#.length".}
proc item(list: JsObject; i: int): cstring {.importjs: "#[#]".}
proc linesOf(selector: cstring): cstring {.importjs:
  "(document.querySelector(#).innerHTML.replace(/<br>/g, '|'))".}
proc click(selector: cstring) {.importjs: "document.querySelector(#).click()".}
proc sentCount(): int {.importjs: "(globalThis.ctSubwindow.sent.length)".}
proc lastSent(): cstring {.importjs:
  "(JSON.stringify(globalThis.ctSubwindow.sent[globalThis.ctSubwindow.sent.length - 1]))".}
proc tell(data: JsObject) {.importjs:
  "globalThis.ctSubwindow.handlers['CODETRACER::ct-install-status']({}, #)".}
proc markFailed() {.importjs: "(process.exitCode = 1)".}

var failedChecks = 0
template ck(condition: untyped) =
  if not (condition): inc failedChecks
  check condition

proc texts(selector: string): seq[string] =
  let found = textsOf(cstring(selector))
  for i in 0 ..< found.count: result.add $found.item(i)

proc step(name, status: string; message = "") =
  tell(js{"kind": cstring"step", "step": cstring(name),
          "status": cstring(status), "message": cstring(message)})

proc done(status: string) =
  tell(js{"kind": cstring"done", "status": cstring(status)})

suite "the installation dialog":
  test "it asks, with the boxes that the main process offers":
    ck $linesOf(".dialog-content") ==
      "CodeTracer is not installed.|Do you want to install it now?"
    let boxes = texts(".dialog-options:not(.dialog-ask-again) label")
    ck boxes.len == 3
    if boxes.len == 3:
      ck boxes[0].startsWith("Add CodeTracer to my start menu")
      ck boxes[1].startsWith("Add the ct command to my PATH")
      ck boxes[2].startsWith("Show how to install Agent Harbor")

  test "Install sends the boxes, and the headline stops asking":
    click(".install-btn")
    ck sentCount() == 1
    ck $lastSent() == "[\"CODETRACER::install-ct-frontend\",{\"path\":true," &
      "\"desktop\":true,\"bpf\":false,\"agent-harbor\":true}]"
    ck texts(".dialog-content") == @["Installing CodeTracer..."]
    ck texts(".dismiss-btn") == @["Close"]

  test "a result and the step's name are two words":
    step("path", "completed")
    step("desktop", "skipped", "Desktop file setup skipped")
    ck texts(".install-step") == @["OK PATH setup", "skipped Desktop file"]

  test "Agent Harbor's line has the whole command, a failed step its reason":
    step("agent-harbor", "skipped", "Run " & Command & " in a terminal.")
    step("desktop", "failed", "no folder")
    ck texts(".install-step") == @["OK PATH setup", "FAILED Desktop file no folder",
      "skipped Agent Harbor Run " & Command & " in a terminal."]

  test "the headline agrees with the result":
    for (status, headline, line) in [
        ("ok", "CodeTracer is installed.", "Installation complete."),
        ("nothing", "CodeTracer is not installed.", "Nothing was installed."),
        ("problem", "CodeTracer is not completely installed.",
         "Not everything was installed.")]:
      done(status)
      ck texts(".dialog-content") == @[headline]
      ck line in texts(".dialog-install-status > div")
      ck texts(".dismiss-btn") == @["Close"]

if failedChecks > 0: markFailed()
