## What a deployment tells the bundle about itself, on both backends.
##
## `UI-Bundle-And-Endpoints.md` §7, the PER-SESSION half. The per-build half
## already exists as `web_deployment.DeploymentDescriptor`, published at
## `/build-id.txt`, and is tested where it lives.
##
## What is worth testing here is not that the two groups round-trip but that
## the DEFAULTS are the safe ones, because every one of them decides something
## a user notices:
##
##   * an absent runtime declaration is `prkStatic`, so an unconfigured project
##     is served by the static bundle rather than allocating a container;
##   * a runtime kind this build does not know RAISES, because `prkStatic`
##     would silently deny a project its backend and `prkSession` would
##     allocate for one that never asked;
##   * a session runtime with an EMPTY image reference is refused, because an
##     empty reference reaches the substrate as "no preference" and is served
##     the base image — §3.1's *"a session started from the wrong environment
##     looks healthy everywhere except in the user's editor"*, one step earlier.
##
## Runs in `vm-unit` (C) and `vm-unit-js` (node). The malformed-input cases are
## why both: on JS, `parseJson` defers to V8, whose `SyntaxError` matches no Nim
## exception type, so a narrow `except CatchableError` would catch nothing and
## the throw would escape into the renderer.
##
## ## And what the per-build half tells a HOST about a snapshot address
##
## The last suite reads the per-build half's own output — the `_headers` and
## `_redirects` files the deployment hands its host — at a snapshot address
## and at the bundle beneath it. It is here because what a deployment says
## about itself includes how long a browser may keep each answer, and it reads
## the rendered files rather than `cacheClassFor`, because the files are what a
## host obeys.

import std/[json, strutils, unittest]
import ../../../../common/assertion_tally

import ../../platform/deployment_descriptor
from ../../platform/web_deployment import DeploymentDescriptor,
  deploymentContract, renderCacheConfig, renderRewriteConfig,
  entryDocumentHeader, immutableHeader, pointerHeader, entryDocumentAddress

const ExpectedAssertions = 41
var counted = 0
template ck(cond: untyped) =
  inc counted
  check cond

template raisesDescriptorError(body: untyped) =
  inc counted
  var raised = false
  try:
    body
  except DescriptorError:
    raised = true
  except CatchableError:
    raised = false
  check raised

proc sampleDescriptor(): SessionDescriptor =
  SessionDescriptor(
    session: SessionCoordinates(
      traceId: "01932f00-0000-7000-8000-000000000000",
      projectId: "vellum--atlas",
      runtime: ProjectRuntime(kind: prkSession, imageRef: "codetracer-host:42",
                              flavour: "s2")),
    connection: ConnectionParameters(
      frontendSocketPort: 5001, frontendSocketParameters: "?token=abc",
      backendSocketPort: 5002))

suite "the whole descriptor round-trips":
  test "both groups survive, with the runtime declaration":
    let got = decodeDescriptor($encodeDescriptor(sampleDescriptor()))
    ck got.session.traceId == "01932f00-0000-7000-8000-000000000000"
    ck got.session.projectId == "vellum--atlas"
    ck got.session.runtime.kind == prkSession
    ck got.session.runtime.imageRef == "codetracer-host:42"
    ck got.session.runtime.flavour == "s2"
    ck got.connection.frontendSocketPort == 5001
    ck got.connection.frontendSocketParameters == "?token=abc"
    ck got.connection.backendSocketPort == 5002

suite "the runtime declaration, which decides whether a container is allocated":
  test "ABSENT is static — the default that keeps the anonymous path":
    # `ci/test/noir-studio-signed-out.sh` depends on this and so does every
    # project nobody has configured, which is all of them today.
    let got = decodeDescriptor("""{"session": {"traceId": "t"}}""")
    ck got.session.runtime.kind == prkStatic
    ck got.session.runtime.imageRef == ""

  test "a descriptor with no session at all is static too":
    let got = decodeDescriptor("{}")
    ck got.session.runtime.kind == prkStatic
    ck got.session.traceId == ""

  test "prkStatic is the ZERO value, so a record nobody filled in is static":
    # Asserted because it is a property of the DECLARATION ORDER and an
    # innocent-looking reorder would take it away. Nim zero-initialises, and a
    # default meaning "allocate" would turn every unconfigured project into a
    # container.
    var blank: ProjectRuntime
    ck blank.kind == prkStatic
    ck ord(prkStatic) == 0

  test "an explicit static declaration carries no image or flavour":
    # A static project holding an image reference is a statement nothing acts
    # on, and the next reader would reasonably wonder which field decided.
    let text = $encodeDescriptor(SessionDescriptor(
      session: SessionCoordinates(runtime: ProjectRuntime(
        kind: prkStatic, imageRef: "left-over:1", flavour: "s2"))))
    ck not text.contains("left-over")
    ck decodeDescriptor(text).session.runtime.imageRef == ""

  test "a SESSION runtime with no image reference is REFUSED":
    # The assertion this module exists for. An empty reference reaches the
    # substrate as "no preference" and is served its own base image — the wrong
    # environment, presented as a working one.
    raisesDescriptorError:
      discard decodeDescriptor(
        """{"session": {"runtime": {"kind": "prkSession"}}}""")
    raisesDescriptorError:
      discard decodeDescriptor(
        """{"session": {"runtime": {"kind": "prkSession", "imageRef": ""}}}""")

  test "and one WITH a reference is accepted, flavour or not":
    # The flavour may legitimately be absent — the substrate has a default for
    # it and `admit` gates what a principal may ask for. The image has no such
    # fallback that is not a wrong answer.
    let got = decodeDescriptor(
      """{"session": {"runtime": {"kind": "prkSession", "imageRef": "i:1"}}}""")
    ck got.session.runtime.kind == prkSession
    ck got.session.runtime.imageRef == "i:1"
    ck got.session.runtime.flavour == ""

  test "a runtime kind this build does not know RAISES":
    # Deliberately unlike the ABSENT case above. "This deployment said nothing"
    # is static by design; "this deployment said something I cannot read" is a
    # deployment and a bundle that disagree, and guessing either way is wrong.
    raisesDescriptorError:
      discard decodeDescriptor(
        """{"session": {"runtime": {"kind": "prkQuantum"}}}""")
    raisesDescriptorError:
      discard decodeDescriptor("""{"session": {"runtime": {"kind": ""}}}""")

suite "malformed input raises on BOTH backends":
  test "text that is not JSON":
    raisesDescriptorError: discard decodeDescriptor("{not json")
    raisesDescriptorError: discard decodeDescriptor("")
    raisesDescriptorError: discard decodeDescriptor("undefined")

  test "JSON that is not an object":
    raisesDescriptorError: discard decodeDescriptor("[1,2,3]")
    raisesDescriptorError: discard decodeDescriptor("42")

  test "a session group that is not an object is not a session group":
    # `optStr` tolerates a missing field; it must not tolerate a `session` that
    # is a string or a number, because then `runtime` is unreadable and the
    # descriptor would silently read as static.
    let fromString = decodeDescriptor("""{"session": "nonsense"}""")
    ck fromString.session.runtime.kind == prkStatic
    ck fromString.session.traceId == ""

# ---------------------------------------------------------------------------
# The rendered host files, at a snapshot address
#
# A snapshot link is `/s/<id>`, and what it serves is the APPLICATION SHELL —
# the same entry document every other address of the product serves, which
# changes with every deploy. The snapshot's own bytes are a separate file
# beneath it, `/s/<id>/bundle`, named by their digest and therefore safe to
# cache forever. When the table keyed `immutable` on the whole `/s/*` prefix,
# the shell at every snapshot address was served
# `public, max-age=31536000, immutable`, and a browser that had once opened a
# snapshot link kept that shell for a year, through every deploy.
# ---------------------------------------------------------------------------

proc globMatches(pattern, path: string): bool =
  ## A host's `_headers` / `_redirects` pattern: `*` matches any run of
  ## characters, `/` included; every other character matches itself.
  if pattern.len == 0: return path.len == 0
  if pattern[0] == '*':
    for split in 0 .. path.len:
      if globMatches(pattern[1 .. ^1], path[split .. ^1]): return true
    return false
  path.len > 0 and path[0] == pattern[0] and
    globMatches(pattern[1 .. ^1], path[1 .. ^1])

proc splatOf(pattern, path: string): string =
  ## What the pattern's one `*` matched in `path`, for a target's `:splat`.
  ## Only called for a pattern `globMatches` accepted.
  let star = pattern.find('*')
  if star < 0: return ""
  let tail = pattern.len - star - 1
  path[star ..< path.len - tail]

proc headerRows(rendered: string): seq[tuple[pattern, cacheControl: string]] =
  ## The rendered `_headers`, row by row: an unindented pattern line, then
  ## its indented `Cache-Control:` line.
  const field = "Cache-Control:"
  var pattern = ""
  for line in rendered.splitLines():
    if line.len == 0 or line.startsWith("#"): continue
    if not line.startsWith(" "):
      pattern = line.strip()
    elif line.strip().startsWith(field):
      result.add (pattern, line.strip()[field.len .. ^1].strip())

proc firstMatch(rows: seq[tuple[pattern, cacheControl: string]];
                path: string): string =
  ## The header a host that applies the FIRST matching row gives `path`,
  ## which is what the generated file says of itself.
  for row in rows:
    if globMatches(row.pattern, path): return row.cacheControl
  ""

proc everyMatchWithoutCatchAll(rows: seq[tuple[pattern, cacheControl: string]];
                               path: string): seq[string] =
  ## The headers Cloudflare Pages gives `path`: it applies EVERY matching row,
  ## and the deploy drops the `/*` catch-all before upload for that reason
  ## (`.github/workflows/deploy-web-codetracer.yml`).
  for row in rows:
    if row.pattern != "/*" and globMatches(row.pattern, path):
      result.add row.cacheControl

proc rewriteRows(rendered: string): seq[tuple[pattern, target, status: string]] =
  ## The rendered `_redirects`: `<pattern>  <target>  <status>` per line.
  for line in rendered.splitLines():
    let fields = line.splitWhitespace()
    if fields.len == 3 and not fields[0].startsWith("#"):
      result.add (fields[0], fields[1], fields[2])

proc rewriteFor(rows: seq[tuple[pattern, target, status: string]];
                path: string): tuple[target, status: string] =
  ## Where the FIRST matching row sends `path`, with its `:splat` filled in,
  ## and that row's status — or ("", "") when no row matches and the host
  ## serves the file at `path` as it is. Cloudflare Pages applies a matching
  ## row even where a file exists, so the first match is the whole answer.
  for row in rows:
    if globMatches(row.pattern, path):
      return (row.target.replace(":splat", splatOf(row.pattern, path)),
              row.status)
  ("", "")

suite "a snapshot's page revalidates; only the bundle beneath it is immutable":
  let contract = deploymentContract("https://ide.example.test",
                                    DeploymentDescriptor())
  let headers = headerRows(renderCacheConfig(contract))
  let rewrites = rewriteRows(renderRewriteConfig(contract))

  test "a host that applies the first matching row":
    # NON-VACUITY: a table the parser read nothing from would leave every
    # lookup below at "", and the inequalities would hold for that reason.
    ck headers.len > 0
    ck firstMatch(headers, "/s/abc") == entryDocumentHeader
    ck firstMatch(headers, "/s/abc/bundle") == immutableHeader
    # CONTROL: the project pointer keeps its short TTL. Its row is the other
    # pattern with a file beneath an address, and it must not move.
    ck firstMatch(headers, "/p/x/current.json") == pointerHeader

  test "Cloudflare Pages, which applies every matching row":
    # The page matches no row once the catch-all is gone, so Pages serves it
    # under its own default for HTML, which revalidates. What it must never
    # do is pick up a row that says `immutable`.
    ck "immutable" notin everyMatchWithoutCatchAll(headers, "/s/abc").join(", ")
    # Exactly ONE row at the bundle, and at the pointer: a second matching
    # row would be concatenated into the same header, two `max-age`s in one.
    ck everyMatchWithoutCatchAll(headers, "/s/abc/bundle") == @[immutableHeader]
    ck everyMatchWithoutCatchAll(headers, "/p/x/current.json") == @[pointerHeader]

  test "the page reaches the application; the bundle is served as itself":
    ck rewrites.len > 0
    ck rewriteFor(rewrites, "/s/abc") == (entryDocumentAddress, "200")
    # The bundle is a FILE. Answering it with the entry document would hand
    # the application its own shell where it asked for the snapshot's bytes.
    # Either no row matches, or the row that does serves the same path.
    ck rewriteFor(rewrites, "/s/abc/bundle") in
       [("", ""), ("/s/abc/bundle", "200")]
    # CONTROL: a project's page is rewritten exactly as before.
    ck rewriteFor(rewrites, "/p/x") == (entryDocumentAddress, "200")

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $counted
  check counted == ExpectedAssertions
