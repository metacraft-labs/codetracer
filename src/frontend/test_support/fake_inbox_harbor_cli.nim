## test_support/fake_inbox_harbor_cli.nim -- `fake_inbox_harbor` as a
## process, for the desktop app's inbox suite
## (`src/tests/gui/tests/session-chrome/agent-harbor-inbox.spec.ts`), which
## launches the app against it.
##
## Why a fake: no Agent Harbor build serves the inbox stream or the cursor
## routes yet (`ah` 0.6.17 answers both 404), so nothing real can answer a
## step; the module says what it serves. The suite moves to a real
## `ah server` when one serves the routes (CTF-M7 slice 5).
##
## The protocol is nim-agent-harbor's real-server launcher's
## (`testing/real_server_cli`), so the suite's fixture reads both alike:
## `URL <base url>` and `KEY <key>` on stdout once the server listens (the
## fake checks no key, so the key is a placeholder), then nothing until
## stdin closes, when the server stops and the process exits 0.

import ./fake_inbox_harbor

proc main() =
  let fake = startFake()
  stdout.writeLine "URL " & fake.baseUrl
  stdout.writeLine "KEY fake-inbox-harbor"
  stdout.flushFile()
  try:
    while true: discard stdin.readLine()
  except EOFError, IOError:
    discard
  fake.stop()

when isMainModule:
  main()
