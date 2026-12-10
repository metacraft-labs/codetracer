## The welcome screen's "Download URL or key" box: what it accepts, and what
## it hands to `ct download`.
##
## The box's text is treated as ONE value. It is either a share link
## (`https://<host>/<organization>/<artifact id>[/download]`) or a key
## (`<organization>/<artifact id>`), and it reaches `ct download` as the single
## argument `--url=<text>` — never split on spaces into several arguments, so
## nothing pasted after a link can be read as an option. Anything else is
## refused, with a message the box shows, before any process is started.
##
## `downloadBoxSubmission` is the check the renderer runs when the Download
## button is pressed AND the check the main process runs again on what it
## receives over IPC; `downloadCommandArgs` is the one place the `ct download`
## argument vector is built. Which service the link belongs to is checked by
## `ct download` itself, against the configured service
## (`src/ct/online_sharing/download_input_test.nim`).
##
## Headless on both Nim backends: `just test-vm-native` and `just test-vm-js`
## reach it by globbing `src/tests/gui/tests/**/*_test.nim`. The JS run is the
## one that matters most — the renderer and the main process are JavaScript.

import std/[strutils, unittest]

import ../../../../ct/online_sharing/download_input

const
  ArtifactId = "0194a000-1111-7abc-8def-000000000001"
  Link = "https://ide.codetracer.com/acme/" & ArtifactId & "/download"
  Key = "acme/" & ArtifactId

proc refused(text: string): string =
  ## The message the box shows for `text`, or "" when it is accepted.
  let checked = downloadBoxSubmission(text)
  if checked.ok: "" else: checked.error

suite "download box: the text is one link or key":
  test "a share link is accepted as one value (control)":
    let checked = downloadBoxSubmission(Link)
    check checked.ok
    check checked.input.kind == dikShareLink
    check checked.input.text == Link
    check checked.input.orgSlug == "acme"
    check checked.input.artifactId == ArtifactId
    check downloadCommandArgs(checked.input) == @["download", "--url=" & Link]

  test "a key is accepted as one value (control)":
    let checked = downloadBoxSubmission(Key)
    check checked.ok
    check checked.input.kind == dikKey
    check downloadCommandArgs(checked.input) == @["download", "--url=" & Key]

  test "surrounding whitespace from a paste is trimmed":
    let checked = downloadBoxSubmission("  " & Link & "\n")
    check checked.ok
    check checked.input.text == Link

  test "a link followed by an option is refused, and no argument vector is built":
    let pasted = Link & " --base-url=https://x.example.test"
    let checked = downloadBoxSubmission(pasted)
    check not checked.ok
    check checked.error.len > 0
    check checked.input.text.len == 0

  test "a key followed by more words is refused":
    check refused(Key & " --token=t").len > 0
    check refused(Key & "\t--tmp-env-file=/tmp/x").len > 0
    check refused(Key & "\n" & Link).len > 0

  test "text that is an option is refused":
    check refused("--base-url=https://x.example.test").len > 0
    check refused("-h").len > 0

  test "only https links are accepted":
    check refused("http://ide.codetracer.com/acme/" & ArtifactId & "/download").len > 0
    check refused("file:///etc/passwd").len > 0
    check refused("javascript:alert(1)").len > 0

  test "a link with a user name, a query or a fragment is refused":
    check refused("https://u@ide.codetracer.com/acme/" & ArtifactId).len > 0
    check refused(Link & "?base-url=https://x.example.test").len > 0
    check refused(Link & "#x").len > 0

  test "a host name with percent-encoding or a backslash is refused":
    check refused("https://ide.codetracer.com%2e/acme/" & ArtifactId).len > 0
    check refused("https://ide.codetracer.com\\@x.example.test/acme/" & ArtifactId).len > 0

  test "a link whose path is not organization/artifact id is refused":
    check refused("https://ide.codetracer.com/acme").len > 0
    check refused("https://ide.codetracer.com/acme/not-an-id/download").len > 0
    check refused(Link & "/more").len > 0
    check refused("https://ide.codetracer.com/acme/" & ArtifactId & "/upload").len > 0

  test "a key that is not organization/artifact id is refused":
    check refused("acme").len > 0
    check refused("acme/" & ArtifactId & "/x").len > 0
    check refused("ac me/" & ArtifactId).len > 0
    check refused("acme/" & ArtifactId[0 ..< 35] & "g").len > 0
    check refused("acme/" & ArtifactId.replace("-", "")).len > 0
    check refused("-acme/" & ArtifactId).len > 0

  test "empty, overlong and control-character text is refused":
    check refused("").len > 0
    check refused("   ").len > 0
    check refused(Link & repeat("a", 4096)).len > 0
    check refused("acme/" & ArtifactId & "\0").len > 0

  test "a collaboration invite is refused with a message":
    check refused("https://ide.codetracer.com/collab/join/abc123").len > 0

  test "every refusal says what the box accepts":
    for text in ["", Link & " --base-url=https://x", "--token=t", "nonsense"]:
      check "share link" in refused(text)
