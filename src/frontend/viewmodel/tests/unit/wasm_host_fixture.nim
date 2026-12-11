## wasm_host_fixture.nim — the real `ct-plugin-host` and real WebAssembly
## plugin packages, for the suites that drive them through the `Supervisor`.
##
## * The host is the binary `src/plugin-host/build.sh` builds
##   (`just build-plugin-host`), found at `CT_PLUGIN_HOST_BIN` or
##   `build/bin/ct-plugin-host`. Its absence FAILS by name, with the recipe:
##   a suite about the WASM host that skipped without one would be green
##   about nothing.
## * Each module is built from its Nim source by
##   `src/plugin_sdk/build-wasm-plugin.sh` — the toolchain a plugin author
##   uses — into a cache keyed by the CONTENT of its sources (a mutation
##   harness restores a subject with its old modification time).
## * A package is installed the way `ct install` lays a component out:
##   `<root>/<name>@<version>/{plugin.json, plugin.wasm}`.

import std/[hashes, json, monotimes, os, osproc, posix, sequtils, strtabs, strutils]

import plugin_host/protocol

const
  RepoRoot* = currentSourcePath.parentDir.parentDir.parentDir.parentDir.parentDir.parentDir
  WasmPluginsDir* = RepoRoot / "src" / "frontend" / "viewmodel" / "tests" /
                    "unit" / "wasm_plugins"
  SdkDir* = RepoRoot / "src" / "plugin_sdk"
  HostRecipe* = "just build-plugin-host"

proc wasmScratchRoot*(): string =
  result = getEnv("CT_PLUGIN_TEST_SCRATCH", getTempDir() / "ct-plugin-process-tests") /
           "wasm-host"
  createDir(result)

proc pluginHostBin*(): string =
  ## The `ct-plugin-host` under test.
  result = getEnv("CT_PLUGIN_HOST_BIN", RepoRoot / "build" / "bin" / "ct-plugin-host")
  doAssert fileExists(result), "the WASM plugin host is not built: " & result &
    " does not exist. Build it with `" & HostRecipe & "` (or set " &
    "CT_PLUGIN_HOST_BIN)"

proc sourceKey(files: seq[string]; extra: string): string =
  var h: Hash = hash(extra)
  for f in files:
    if fileExists(f):
      h = h !& hash(f) !& hash(readFile(f))
  $(!$h)

proc sdkSources*(): seq[string] =
  @[SdkDir / "codetracer_plugin_sdk.nim", SdkDir / "wasm_io.nim",
    SdkDir / "build-wasm-plugin.sh",
    RepoRoot / "src/frontend/viewmodel/plugin_host/protocol.nim",
    RepoRoot / "src/frontend/viewmodel/plugin_host/plugin_io.nim",
    RepoRoot / "src/frontend/viewmodel/sync/mirror_session.nim",
    RepoRoot / "src/frontend/viewmodel/sync/synced_signals.nim"]

proc buildWasmModule*(source, name: string; flags: seq[string] = @[];
                      extraSources: seq[string] = @[]): string =
  ## `source` built to `<scratch>/modules/<name>.wasm`, rebuilt when a source
  ## changed.
  let outDir = wasmScratchRoot() / "modules"
  createDir(outDir)
  result = outDir / (name & ".wasm")
  let stamp = result & ".sources"
  let key = sourceKey(@[source] & extraSources & sdkSources(), flags.join(" "))
  if fileExists(result) and fileExists(stamp) and readFile(stamp) == key:
    return
  let cmd = quoteShellCommand(@["bash", SdkDir / "build-wasm-plugin.sh",
                                source, result] & flags)
  let (output, code) = execCmdEx(cmd, workingDir = RepoRoot)
  doAssert code == 0, "building " & name & ".wasm failed:\n" & output
  writeFile(stamp, key)

proc testModule*(package: string): string =
  ## One of `wasm_plugins/wasm_test_plugins.nim`'s packages.
  buildWasmModule(WasmPluginsDir / "wasm_test_plugins.nim", package,
                  @["-d:ctWasmTestPackage=" & package])

proc installWasmPackage*(root, name: string; manifest: JsonNode;
                         module: string; version = "1.0.0"): string =
  ## A component directory for one WASM package; returns it.
  result = root / (name & "@" & version)
  removeDir(result)
  createDir(result)
  copyFile(module, result / "plugin.wasm")
  writeFile(result / "plugin.json", manifest.pretty)

proc wasmPlugin*(id: string; commands: openArray[string] = [];
                 statusItems: openArray[string] = [];
                 capabilities: openArray[string] = [];
                 readPaths: openArray[string] = []): JsonNode =
  ## One plugin entry of a WASM package's `plugin.json`.
  var cmds = newJArray()
  for c in commands: cmds.add %*{"id": c, "title": c}
  var items = newJArray()
  for s in statusItems: items.add %*{"id": s, "title": s, "views": ["Text"]}
  result = %*{"id": id, "version": "1.0.0",
              "requires": {"core": ">=1.0.0 <2.0.0"},
              "capabilities": capabilities,
              "activation": [{"event": "trace-opened"}],
              "contributes": {"command": cmds, "statusItem": items}}
  if readPaths.len > 0:
    result["paths"] = %*{"read": readPaths}

proc wasmPackage*(name: string; plugins: seq[JsonNode]): JsonNode =
  %*{"package": name, "host": {"kind": "wasm", "module": "plugin.wasm"},
     "plugins": plugins}

proc processAlive*(pid: int): bool =
  pid > 0 and execCmdEx("kill -0 " & $pid).exitCode == 0

# ---------------------------------------------------------------------------
# The host on its own: modules written in the text format, the protocol
# spoken directly
# ---------------------------------------------------------------------------
#
# The cases about the BOUNDARY a module meets — each import's answer, the
# bounds of its memory, what it may send — need a guest that does one exact
# thing, which a plugin built with the SDK does not offer. So those guests
# are written in WebAssembly's text format (`guestWat`) and assembled into an
# ordinary binary module by Binaryen's `wasm-as`, which ships with the
# Emscripten toolchain the SDK's modules are built with (`assembleWat`): the
# host loads a `plugin.wasm` like any other. And they are driven
# without the `Supervisor`, over the host's own channel (stdin and stdout when
# `CODETRACER_PLUGIN_CHANNEL` is unset), so what a case asserts is exactly
# what the host wrote: its `hello`, each plugin's messages as it forwarded
# them, and the `fault` and `activation-failed` messages it wrote itself.
#
# Every guest speaks the same small script. Its first frame is the host's
# `hello`, answered with the guest's own; its second is the `activate`,
# answered with `activated`, after which `onActivate` runs; every later frame
# is sent back as it came, so a case sees what the host delivered. `$report`
# sends `{"type":"probe","plugin":<id>,"value":<n>}`, which the host forwards
# like any message naming its own plugin.

# A guest's one page: 64 to 1023 is free for a case's own stores (iovecs,
# out-parameters); `$report` writes its digits below 1280 and its message
# from 2048; the guest's `hello`, `activated` and probe prefix sit at 4096,
# 6144 and 7168; a case's `data` from `GuestData` on; and the default
# `ct_plugin_alloc` puts every frame at `GuestFrames`.
const
  GuestPage* = 65536
    ## A guest's memory: one page, its last byte at `GuestPage - 1`.
  GuestData* = 8192
    ## The lowest address `GuestSpec.data` may use (up to the end of the
    ## page, clear of the frames at `GuestFrames`).
  GuestFrames* = 16384
    ## Where the default `ct_plugin_alloc` puts every frame.
  helloAt = 4096
  activatedAt = 6144
  probeAt = 7168
  digitsEnd = 1280
  outAt = 2048


type
  GuestSpec* = object
    ## One plugin's module. Its package holds that one plugin.
    id*: string
    package*: string
    helloPackage*: string
      ## The package its `hello` names; "" for `package`.
    imports*: seq[string]
      ## Names `guestImport` knows, beyond `ct.send` (`$send`), which every
      ## guest imports.
    data*: seq[(int, string)]
      ## Bytes at absolute addresses from `GuestData` up.
    onActivate*: string
      ## Instructions run once `activated` is sent.
    alloc*: string
      ## Instructions leaving the frame buffer's address for a frame of
      ## `$len` bytes; "" for `GuestFrames`.
    idle*: string
      ## The body of `ct_plugin_idle`, leaving an i32; "" exports none.
    wantsIdle*: bool
      ## What `ct_plugin_frame` answers once activated.
    noInit*: bool
      ## Export no `ct_plugin_init`.

proc guestImport(name: string): string =
  ## The declaration of one import a guest may name (the host's own table,
  ## `ct_plugin_host.nim`'s `ImportTable`, in the text format).
  const wasi = "(import \"wasi_snapshot_preview1\" \""
  case name
  of "io": "(import \"ct\" \"io\" (func $io (param i32 i32) (result i32)))"
  of "now_ms": "(import \"ct\" \"now_ms\" (func $now_ms (result i64)))"
  of "proc_exit": wasi & "proc_exit\" (func $proc_exit (param i32)))"
  of "fd_write": wasi & "fd_write\" (func $fd_write (param i32 i32 i32 i32) (result i32)))"
  of "fd_close": wasi & "fd_close\" (func $fd_close (param i32) (result i32)))"
  of "fd_seek": wasi & "fd_seek\" (func $fd_seek (param i32 i64 i32 i32) (result i32)))"
  of "fd_fdstat_get": wasi & "fd_fdstat_get\" (func $fd_fdstat_get (param i32 i32) (result i32)))"
  of "clock_time_get": wasi & "clock_time_get\" (func $clock_time_get (param i32 i64 i32) (result i32)))"
  of "random_get": wasi & "random_get\" (func $random_get (param i32 i32) (result i32)))"
  of "environ_sizes_get": wasi & "environ_sizes_get\" (func $environ_sizes_get (param i32 i32) (result i32)))"
  of "environ_get": wasi & "environ_get\" (func $environ_get (param i32 i32) (result i32)))"
  of "args_sizes_get": wasi & "args_sizes_get\" (func $args_sizes_get (param i32 i32) (result i32)))"
  of "args_get": wasi & "args_get\" (func $args_get (param i32 i32) (result i32)))"
  of "sched_yield": wasi & "sched_yield\" (func $sched_yield (result i32)))"
  else: raiseAssert "no such guest import: " & name

proc watString(s: string): string =
  ## `s` as a text-format string literal, every byte escaped.
  result = "\""
  for c in s:
    result.add '\\'
    result.add toHex(ord(c), 2).toLowerAscii
  result.add '"'

proc probeJson*(id: string; value: int64): string =
  ## The message `$report` sends.
  "{\"type\":\"probe\",\"plugin\":\"" & id & "\",\"value\":" & $value & "}"

proc guestWat*(g: GuestSpec): string =
  ## The module `g` describes, in the text format.
  let hello = $processHello(if g.helloPackage.len > 0: g.helloPackage else: g.package,
                            @[(g.id, "1.0.0")])
  let activated = $(%*{"type": "activated", "plugin": g.id})
  let prefix = "{\"type\":\"probe\",\"plugin\":\"" & g.id & "\",\"value\":"
  var imports = ""
  for name in g.imports:
    imports.add "  " & guestImport(name) & "\n"
  var data = ""
  for (at, bytes) in g.data:
    doAssert at >= GuestData and at + bytes.len <= GuestPage
    data.add "  (data (i32.const " & $at & ") " & watString(bytes) & ")\n"
  let wants = if g.wantsIdle: "1" else: "0"
  let alloc = if g.alloc.len > 0: g.alloc else: "(i32.const " & $GuestFrames & ")"
  result = "(module\n" &
    "  (import \"ct\" \"send\" (func $send (param i32 i32)))\n" & imports &
    "  (memory (export \"memory\") 1)\n" &
    "  (global $frames (mut i32) (i32.const 0))\n" &
    "  (global $count (mut i32) (i32.const 0))\n" &
    "  (data (i32.const " & $helloAt & ") " & watString(hello) & ")\n" &
    "  (data (i32.const " & $activatedAt & ") " & watString(activated) & ")\n" &
    "  (data (i32.const " & $probeAt & ") " & watString(prefix) & ")\n" & data &
    """
  (func $report (param $v i64)
    (local $q i32) (local $t i32)
    (memory.copy (i32.const OUT) (i32.const PROBE) (i32.const PREFIXLEN))
    (local.set $q (i32.const OUTPREFIX))
    (if (i64.lt_s (local.get $v) (i64.const 0))
      (then
        (i32.store8 (local.get $q) (i32.const 45))
        (local.set $q (i32.add (local.get $q) (i32.const 1)))
        (local.set $v (i64.sub (i64.const 0) (local.get $v)))))
    (local.set $t (i32.const DIGITSEND))
    (loop $digit
      (local.set $t (i32.sub (local.get $t) (i32.const 1)))
      (i32.store8 (local.get $t)
        (i32.add (i32.const 48) (i32.wrap_i64 (i64.rem_u (local.get $v) (i64.const 10)))))
      (local.set $v (i64.div_u (local.get $v) (i64.const 10)))
      (br_if $digit (i64.ne (local.get $v) (i64.const 0))))
    (memory.copy (local.get $q) (local.get $t) (i32.sub (i32.const DIGITSEND) (local.get $t)))
    (local.set $q (i32.add (local.get $q) (i32.sub (i32.const DIGITSEND) (local.get $t))))
    (i32.store8 (local.get $q) (i32.const 125))
    (call $send (i32.const OUT) (i32.sub (i32.add (local.get $q) (i32.const 1)) (i32.const OUT))))
  (func $report32 (param $v i32) (call $report (i64.extend_i32_s (local.get $v))))
""".multiReplace(("OUTPREFIX", $(outAt + prefix.len)), ("OUT", $outAt),
                 ("PROBE", $probeAt), ("PREFIXLEN", $prefix.len),
                 ("DIGITSEND", $digitsEnd)) &
    (if g.noInit: "" else: "  (func (export \"ct_plugin_init\"))\n") &
    "  (func (export \"ct_plugin_alloc\") (param $len i32) (result i32)\n    " &
    alloc & ")\n" &
    "  (func (export \"ct_plugin_frame\") (param $p i32) (param $n i32) (result i32)\n" &
    "    (global.set $frames (i32.add (global.get $frames) (i32.const 1)))\n" &
    "    (if (i32.eq (global.get $frames) (i32.const 1))\n" &
    "      (then\n" &
    "        (call $send (i32.const " & $helloAt & ") (i32.const " & $hello.len & "))\n" &
    "        (return (i32.const 0))))\n" &
    "    (if (i32.eq (global.get $frames) (i32.const 2))\n" &
    "      (then\n" &
    "        (call $send (i32.const " & $activatedAt & ") (i32.const " & $activated.len & "))\n" &
    "        " & g.onActivate & "\n" &
    "        (return (i32.const " & wants & "))))\n" &
    "    (call $send (local.get $p) (local.get $n))\n" &
    "    (i32.const " & wants & "))\n" &
    (if g.idle.len > 0:
       "  (func (export \"ct_plugin_idle\") (result i32)\n    " & g.idle & ")\n"
     else: "") &
    ")\n"

proc wasmAssembler(): string =
  ## Binaryen's `wasm-as`: on PATH, or in the Binaryen that Emscripten's own
  ## configuration names (`em-config BINARYEN_ROOT`; emcc runs its tools).
  result = findExe("wasm-as")
  if result.len > 0: return
  let emConfig = findExe("em-config")
  if emConfig.len > 0:
    let (output, code) = execCmdEx(quoteShellCommand([emConfig, "BINARYEN_ROOT"]))
    # The path is its last line (Emscripten may log to stderr before it).
    let lines = output.strip.splitLines
    if code == 0 and lines.len > 0:
      let candidate = lines[^1].strip / "bin" / "wasm-as"
      if fileExists(candidate): return candidate
  doAssert false, "no WebAssembly assembler: neither `wasm-as` nor " &
    "`em-config` (Emscripten) is on PATH. Both come with the codetracer dev " &
    "shell's Emscripten toolchain, which the WASM plugin suites need anyway"

proc assembleWat*(wat, outPath: string) =
  ## `wat` (the text format) as the binary module `outPath`. `-all`: the
  ## guests use bulk memory (`memory.copy`), which the host's engine runs.
  let source = outPath.changeFileExt("wat")
  writeFile(source, wat)
  let (output, code) = execCmdEx(quoteShellCommand(
    [wasmAssembler(), "-all", source, "-o", outPath]))
  doAssert code == 0, "assembling " & source & " failed:\n" & output

proc installGuest*(root: string; g: GuestSpec; capabilities: openArray[string] = [];
                   readPaths: openArray[string] = []): string =
  ## `g` as an installed package of its own; returns its directory.
  let module = root / (g.package & ".wasm")
  assembleWat(guestWat(g), module)
  installWasmPackage(root, g.package, wasmPackage(g.package, @[
    wasmPlugin(g.id, capabilities = capabilities, readPaths = readPaths)]), module)

type
  HostSession* = ref object
    ## One `ct-plugin-host` process, spoken to over its stdin and stdout.
    process: Process
    inFd, outFd, errFd: cint
    reader: FrameReader
    messages*: seq[JsonNode]
      ## Every message the host wrote, in order.
    stderrText*: string
      ## Everything it wrote to stderr (the plugin log).
    taken: seq[bool]
    ended: bool
      ## Its stdout and stderr have both reached end of file.

proc nowMs(): int64 = getMonoTime().ticks div 1_000_000

proc openHost*(packages: openArray[string]; args: openArray[string] = []): HostSession =
  ## Starts the host with `packages`, on stdin and stdout.
  var argv: seq[string]
  for p in packages: argv.add @["--package", p]
  argv.add @args
  var env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if k != ChannelEnv: env[k] = v
  let p = startProcess(pluginHostBin(), args = argv, env = env, options = {})
  HostSession(process: p, inFd: p.inputHandle.cint, outFd: p.outputHandle.cint,
              errFd: p.errorHandle.cint)

proc send*(h: HostSession; msg: JsonNode) =
  let frame = encodeMessage(msg)
  var off = 0
  while off < frame.len:
    let n = posix.write(h.inFd, frame[off].unsafeAddr, frame.len - off)
    if n > 0: off += n
    elif n < 0 and errno == EINTR: continue
    else: break

proc pump*(h: HostSession; ms: int) =
  ## Reads what the host writes, for up to `ms` milliseconds.
  let until = nowMs() + ms
  if h.ended: return
  # A descriptor already at end of file is -1, which poll ignores.
  var fds = [TPollfd(fd: h.outFd, events: POLLIN), TPollfd(fd: h.errFd, events: POLLIN)]
  while true:
    let left = until - nowMs()
    if fds[0].fd < 0 and fds[1].fd < 0:
      h.ended = true
      return
    if left <= 0: return
    if posix.poll(fds[0].addr, Tnfds(2), cint(min(left, 1_000_000))) <= 0: return
    for i in 0 .. 1:
      if fds[i].fd < 0 or (fds[i].revents and (POLLIN or POLLHUP or POLLERR)) == 0:
        continue
      var buf: array[65536, char]
      let got = posix.read(fds[i].fd, buf[0].addr, buf.len)
      if got <= 0:
        if i == 0: h.outFd = -1 else: h.errFd = -1
        fds[i].fd = -1
        continue
      var s = newString(got)
      copyMem(s[0].addr, buf[0].addr, got)
      if i == 1:
        h.stderrText.add s
        continue
      h.reader.feed(s)
      var frame: string
      while h.reader.next(frame) == fsFrame:
        h.messages.add parseJson(frame)
        h.taken.add false

proc instanceOver(h: HostSession; plugin: string;
                  cond: proc(m: JsonNode): bool): JsonNode =
  ## The message that ended `plugin`'s instance (an `activation-failed`, or a
  ## `fault` other than a protocol one, which leaves it running), unless
  ## `cond` wants that very message; nil while it may still send.
  for m in h.messages:
    if m{"plugin"}.getStr("") != plugin: continue
    let t = m{"type"}.getStr("")
    if (t == "activation-failed" or
        (t == "fault" and m{"kind"}.getStr("") != "protocol")) and not cond(m):
      return m

proc waitFor*(h: HostSession; what: string; cond: proc(m: JsonNode): bool;
              ceilingMs = 60_000; plugin = ""): JsonNode =
  ## The first message not yet taken that satisfies `cond`, waiting for it.
  ## nil (with every message and the plugin log on stderr) when none came
  ## within the ceiling, when the host exited, or, given the `plugin` the
  ## message would come from, once that plugin's instance is over: its
  ## messages precede the host's word that it ended, so none can follow.
  let start = nowMs()
  while true:
    for i, m in h.messages:
      if not h.taken[i] and cond(m):
        h.taken[i] = true
        return m
    let over = if plugin.len > 0: h.instanceOver(plugin, cond) else: nil
    if not over.isNil or h.ended or nowMs() - start > ceilingMs:
      let why = if not over.isNil: "the instance of " & plugin & " is over (" & $over & ") "
                elif h.ended: "the host exited "
                else: "timed out "
      stderr.writeLine why & "waiting for " & what & "\nmessages:\n" &
        h.messages.mapIt($it).join("\n") & "\nstderr:\n" & h.stderrText
      return nil
    h.pump(20)

proc messagesFor*(h: HostSession; plugin, kind: string): seq[JsonNode] =
  ## Every message so far of type `kind` naming `plugin`.
  for m in h.messages:
    if m{"type"}.getStr("") == kind and m{"plugin"}.getStr("") == plugin:
      result.add m

proc probes*(h: HostSession; plugin: string): seq[int64] =
  for m in h.messagesFor(plugin, "probe"):
    result.add m{"value"}.getBiggestInt

proc hello*(h: HostSession): JsonNode =
  h.send(hostHello("1.0.0", "tui", "linux"))
  h.waitFor("the host's hello", proc(m: JsonNode): bool =
    m{"type"}.getStr("") == "hello")

proc activate*(h: HostSession; plugin: string; grants: openArray[string] = []) =
  h.send(%*{"type": "activate", "plugin": plugin, "grants": @grants,
            "declared": @grants, "settings": newJObject()})

proc activated*(h: HostSession; plugin: string): bool =
  ## Whether `plugin`'s activation ended in `activated`, rather than a
  ## `fault` or an `activation-failed` (which it waits for as well, so a
  ## refused activation fails at once instead of at the ceiling).
  let m = h.waitFor(plugin & "'s activation", proc(m: JsonNode): bool =
    m{"plugin"}.getStr("") == plugin and
      m{"type"}.getStr("") in ["activated", "activation-failed", "fault"])
  if not m.isNil and m{"type"}.getStr != "activated":
    stderr.writeLine plugin & " was not activated: " & $m
  not m.isNil and m{"type"}.getStr == "activated"

proc close*(h: HostSession): int =
  ## Asks the host to shut down and waits for it; its exit code. A guest that
  ## echoes its frames echoes the `shutdown` too, which names no plugin, so
  ## the host answers it with a `protocol` fault: a case counts its faults
  ## before it closes.
  h.send(%*{"type": "shutdown"})
  let start = nowMs()
  while h.process.running and nowMs() - start < 20_000:
    if h.ended: os.sleep(5) else: h.pump(20)
  if h.process.running:
    h.process.kill()
  result = h.process.waitForExit()
  # What it wrote before it exited is still in the pipes.
  let drained = nowMs()
  while not h.ended and nowMs() - drained < 5_000:
    h.pump(20)
  h.process.close()
