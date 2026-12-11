## test_web_platform_contract.nim
##
## Two promises of the web instantiation that `test_platform_web.nim` checks
## only through the text verbs and through a scope that already holds a key:
##
##   - `fs.writeBytes` stores bytes in the active project exactly as
##     `fs.writeText` stores text, and refuses an absolute path the same way
##     instead of writing it somewhere inside the store;
##   - `settings.keys` of a scope nothing has been saved in yet is an empty
##     list, not a failure, while saved keys are listed and filtered by prefix.
##
## The platform is the shipped `newWebPlatform` over an in-memory volume; only
## the browser tab is a stand-in, and none of its operations is exercised.
##
## Runs in `vm-unit` (C) and `vm-unit-js` (JS via node).
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_web_platform_contract.nim

import std/[algorithm, unittest]

import ../../platform/store_volume
import ../../platform/memory_volume
import ../../platform/web_platform

const t0: int64 = 1_700_000_000_000

proc quietTab(): BrowserTabBridge =
  ## The tab is not this suite's subject: every operation is the blandest one
  ## the record accepts.
  BrowserTabBridge(
    writeClipboardText: proc(text: string): auto = resolvedOk(),
    writeClipboardHtml: proc(html, plainText: string): auto = resolvedOk(),
    offerDownload: proc(suggestedName: string; content: seq[byte];
                        mimeType: string): auto = resolvedOk(),
    pickFiles: proc(options: OpenDialogOptions): auto =
      resolvedUnsupported[seq[string]]("importing files"),
    pickDirectory: proc(options: OpenDialogOptions): auto =
      resolvedUnsupported[string]("importing a folder"),
    suggestSaveName: proc(options: SaveDialogOptions): auto =
      resolvedOk(options.suggestedName),
    openExternalUrl: proc(url: string): auto = resolvedOk(),
    setFullscreen: proc(fullscreen: bool): auto = resolvedOk(),
    windowState: proc(): auto =
      resolvedOk(WindowState(maximized: false, minimized: false,
                             fullscreen: false, focused: true)),
    onWindowStateChanged: proc(handler: proc(state: WindowState)) = discard)

proc bootWebPlatform(memory: MemoryVolume): WebPlatform =
  ## A durable store with one active project, ready for editing — the state a
  ## tab is in once the user has been told what will happen to their work.
  var volume = memory.asVolume
  volume.durable = true
  let bridge = BrowserBridge(
    volume: volume,
    persistenceGranted: true,
    persistenceAnswered: true,
    ownerId: "tab-under-test",
    nowMs: proc(): int64 = t0,
    tab: quietTab(),
    shareLinkOrigin: "",
    wasm: noWasmModules())
  let opened = awaitSync(openWebStore(bridge))
  doAssert opened.ok, "the in-memory store did not open: " & $opened.error
  opened.value.acknowledgeDurability()
  result = newWebPlatform(bridge, opened.value)
  doAssert awaitSync(result.store.createProject("p1", "demo", t0)).ok
  doAssert awaitSync(result.activateProject("p1")).ok

suite "the web filesystem facade writes bytes into the active project":
  test "bytes written are read back unchanged":
    let web = bootWebPlatform(newMemoryVolume())
    # Every byte value a text round trip could mangle: NUL, high bit, newline.
    let bytes = @[0x00'u8, 0xFF, 0x7F, 0x0A, 0x80]
    check awaitSync(web.platform.fs.writeBytes("build/out.bin", bytes)).ok
    let back = awaitSync(web.platform.fs.readBytes("build/out.bin"))
    check back.ok
    check back.value == bytes

  test "an absolute path is refused and nothing is written":
    # The same refusal `writeText` gives: the web build has no filesystem
    # outside the project store, and must not quietly write one inside it.
    let memory = newMemoryVolume()
    let web = bootWebPlatform(memory)
    let before = memory.fileNames()
    let refused = awaitSync(web.platform.fs.writeBytes("/tmp/out.bin", @[1'u8]))
    check not refused.ok
    check refused.error.kind == pkInvalidArgument
    check memory.fileNames() == before

suite "web settings keys":
  test "a scope nothing has been saved in lists no keys, and that is not a failure":
    let web = bootWebPlatform(newMemoryVolume())
    let listed = awaitSync(web.platform.settings.keys(ssUser, ""))
    check listed.ok
    check listed.value.len == 0

  test "saved keys are listed, and a prefix narrows them":
    let web = bootWebPlatform(newMemoryVolume())
    check awaitSync(web.platform.settings.set(ssUser, "editor-font", "mono")).ok
    check awaitSync(web.platform.settings.set(ssUser, "theme", "dark")).ok
    let all = awaitSync(web.platform.settings.keys(ssUser, ""))
    check all.ok
    check sorted(all.value) == @["editor-font", "theme"]
    let editor = awaitSync(web.platform.settings.keys(ssUser, "editor"))
    check editor.ok
    check editor.value == @["editor-font"]
    # Scopes do not share keys.
    let workspace = awaitSync(web.platform.settings.keys(ssWorkspace, ""))
    check workspace.ok
    check workspace.value.len == 0
