## codetracer/docs/book-isonim -- Phase 2 IA, mainstream-first reachability,
## LiveDiff branding, link resolution, and honesty invariant test (C-target).

import std/[unittest, os, tables, sequtils, sets, strutils, algorithm]
import core/[content, routes, navigation_vm]
import ../src/docs_config
import ../src/book_ssr
import ./book_inventory

proc contentDir(): string =
  currentSourcePath().parentDir().parentDir() / "content"

proc normalizedProse(text: string): string =
  text.splitWhitespace().join(" ")

proc unqualifiedCertificateClaim(page: string; allowed: seq[string];
                                 where: string): string =
  var remaining = normalizedProse(page)
  for phrase in allowed:
    let flat = normalizedProse(phrase)
    doAssert flat in remaining,
      where & ": allow-listed phrase is no longer on the page: " & phrase
    remaining = remaining.replace(flat, "")
  let lowered = remaining.toLowerAscii
  let at = lowered.find("certif")
  if at < 0:
    return ""
  let start = max(0, at - 80)
  let finish = min(remaining.len - 1, at + 120)
  where & ": unqualified certificate claim near: ..." &
    remaining[start .. finish] & "..."

const
  RerunMarkers = ["again", "re-run", "rerun", "second run", "run twice"]
  Negations = ["no", "not", "never", "without", "nothing", "don't", "needn't"]

proc obsoleteWorkflowClaim(page: string; where: string): string =
  let flat = normalizedProse(page)
  var sentence = ""
  var sentences: seq[string]
  for i, c in flat:
    sentence.add c
    if c in {'.', '!', '?', ';'} and (i + 1 >= flat.len or flat[i + 1] == ' '):
      sentences.add sentence
      sentence = ""
  if sentence.len > 0: sentences.add sentence
  for s in sentences:
    let lowered = s.toLowerAscii
    if "test" notin lowered: continue
    let commitAt = lowered.find("commit")
    if commitAt < 0: continue
    var rerun = false
    for marker in RerunMarkers:
      if lowered.find(marker, commitAt) >= 0:
        rerun = true
    if not rerun: continue
    var negated = false
    for word in lowered.split({' ', ',', ';', ':', '(', ')', '*', '`', '"',
                               '-', '/', '[', ']', '.', '!', '?'}):
      if word in Negations:
        negated = true
    if not negated:
      return where & ": teaches the obsolete re-run-after-commit workflow: \"" &
        s.strip() & "\""
  ""

proc ctTestSection(cli: string): string =
  let start = cli.find("\n## ct test\n")
  doAssert start >= 0, "reference/ct_cli.md has no `## ct test` section"
  let finish = cli.find("\n## ", start + 1)
  result = if finish < 0: cli[start .. ^1] else: cli[start ..< finish]

suite "book nav matches the Phase 2 mainstream-first six-section IA":
  let dir = contentDir()
  let entries = loadContentEntries(dir)

  test "every page under content/ is loaded with unique routes":
    let files = contentPageFiles(dir)
    check files.len >= MinContentPages
    check entries.len == files.len
    var loaded: seq[string] = @[]
    for e in entries:
      loaded.add e.source.path.replace('\\', '/')
    check loaded.sorted() == files
    check entries.mapIt(it.routePath).toHashSet.len == entries.len

  test "content organizes cleanly into the six mainstream-first top-level sections":
    var topSections: HashSet[string]
    for e in entries:
      if e.section.len > 0:
        topSections.incl e.section.split('/')[0]
    check topSections == [
      "get_started", "core_debugging", "live_replay",
      "live_diff", "languages", "reference",
    ].toHashSet
    check "getting_started" notin topSections
    check "usage_guide" notin topSections
    check "misc" notin topSections
    check "building_and_packaging" notin topSections

  test "mainstream languages lead Depth-1 under Languages and Smart Contracts & ZK sit at Depth-2":
    var bySection = initTable[string, seq[string]]()
    for e in entries:
      bySection.mgetOrPut(e.section, @[]).add e.routePath
    check bySection["languages"][0 .. 6] == @[
      "/languages",
      "/languages/python",
      "/languages/javascript",
      "/languages/rust",
      "/languages/c_cpp",
      "/languages/go",
      "/languages/ruby",
    ]
    check bySection["languages/smart_contracts_and_zk"].len >= 15
    check "/languages/smart_contracts_and_zk/noir" in bySection["languages/smart_contracts_and_zk"]
    check "/languages/smart_contracts_and_zk/solidity" in bySection["languages/smart_contracts_and_zk"]

    # Smart Contracts & ZK renders collapsed by default on mainstream pages,
    # and expanded when viewing a Smart Contracts & ZK page.
    let (_, homeHtml) = renderRoute("/", "content")
    check homeHtml.contains(
      "<div class=\"docs-nav-section\" data-nav-key=\"languages/smart_contracts_and_zk\">" &
      "<button type=\"button\" class=\"docs-nav-section-title\" aria-expanded=\"false\">Smart Contracts &amp; ZK</button>")
    let (_, noirHtml) = renderRoute("/languages/smart_contracts_and_zk/noir", "content")
    check noirHtml.contains(
      "<div class=\"docs-nav-section docs-nav-section-expanded\" data-nav-key=\"languages/smart_contracts_and_zk\">" &
      "<button type=\"button\" class=\"docs-nav-section-title\" aria-expanded=\"true\">Smart Contracts &amp; ZK</button>")

  test "the sidebar renders the six sections in the configured order":
    let manifest = buildManifestFromContent(dir)
    let navPages = buildNavPages(manifest,
      proc(p: string): ContentEntry = loadContentEntry(dir, p))
    let sidebar = buildSidebar(navPages, "", bookDocsConfig().sectionOrder)
    let keys = sidebar.sections.mapIt(it.key).filterIt(it.len > 0)
    check keys == @[
      "get_started", "core_debugging", "live_replay",
      "live_diff", "languages", "reference",
    ]

  test "zero DeepReview mentions anywhere in docs/book-isonim/content outside reference/glossary.md":
    var offenders: seq[string] = @[]
    for path in walkDirRec(dir):
      if not path.endsWith(".md"): continue
      let rel = path.relativePath(dir).replace('\\', '/')
      if rel == "reference/glossary.md": continue
      let lowered = readFile(path).toLowerAscii
      if "deepreview" in lowered or "deep_review" in lowered or "deep review" in lowered:
        offenders.add rel
    if offenders.len > 0:
      echo "unexpected DeepReview mentions outside glossary: ", offenders
    check offenders.len == 0
    check readFile(dir / "reference" / "glossary.md").contains("DeepReview")

  test "every internal link and static image resolves to a real target":
    var routes = entries.mapIt(it.routePath).toHashSet
    for r in structuredReferenceRoutes():
      routes.incl r.canonicalPath
    let staticDir = dir.parentDir / "static"
    var dangling: seq[string] = @[]
    for path in walkDirRec(dir):
      if not path.endsWith(".md"): continue
      let body = readFile(path)
      var i = 0
      while true:
        let open = body.find("](/", i)
        if open < 0: break
        let close = body.find(')', open)
        if close < 0: break
        var target = body[open + 2 ..< close]
        let hash = target.find('#')
        if hash >= 0: target = target[0 ..< hash]
        target = target.strip()
        if target.len == 0:
          i = close + 1
          continue
        let ok =
          if target.startsWith("/assets/"):
            fileExists(staticDir / target["/assets/".len .. ^1])
          else:
            target in routes
        if not ok:
          dangling.add(path.relativePath(dir) & " -> " & target)
        i = close + 1
    if dangling.len > 0:
      echo "dangling internal links:"
      for d in dangling: echo "  ", d
    check dangling.len == 0

  test "live HTTP request tracking documents all six server-supported languages":
    let (status, liveReqHtml) = renderRoute("/live_replay/live_http_requests", "content")
    check status == 200
    for lang in ["id=\"python\"", "id=\"ruby\"", "id=\"php\"",
                 "id=\"elixir\"", "id=\"javascript\"", "id=\"native\""]:
      check liveReqHtml.contains(lang)

  test "LiveDiff is documented honestly, and only as far as it ships":
    let routes = entries.mapIt(it.routePath).toHashSet
    check "/live_diff" in routes

    var page = ""
    for path in walkDirRec(dir / "live_diff"):
      if path.endsWith(".md"):
        page.add readFile(path) & "\n"
    check page.len > 0

    check page.contains("ct review collect")
    check page.contains("ct review <PATH>")
    check page.contains("ct agent prompt >> AGENTS.md")
    check page.contains("ct agent end-of-turn")
    check page.contains("Materialised")
    check page.contains("nargo") or page.contains("Noir")
    check page.contains("Not yet available")
    check normalizedProse(page).contains(
      "a review dataset carries **no test certificates**")
    check unqualifiedCertificateClaim(page,
      allowed = @["a passing run of `ct test` issues a test certificate, but " &
                  "a review dataset carries **no test certificates**"],
      where = "live_diff/*.md") == ""
    check obsoleteWorkflowClaim(page, "live_diff/*.md") == ""

    check readFile(dir / "core_debugging" / "index.md").contains("(/live_diff)")
    let cli = readFile(dir / "reference" / "ct_cli.md")
    check cli.contains("## ct review collect")
    check cli.contains("## ct review inspect")
    check cli.contains("## ct agent evidence")
    check cli.contains("## ct agent end-of-turn")
    check cli.contains("## ct agent prompt")
    check cli.contains("manifest.dr")
    let section = ctTestSection(cli)
    check unqualifiedCertificateClaim(cli.replace(section, ""),
      allowed = @[
        "Run the tests; a passing run issues a test certificate",
        "Ask whether your test certificates cover a state",
        "A passing run's test certificate already covers that commit, so " &
          "the text tells the agent not to run the tests again after " &
          "committing."],
      where = "reference/ct_cli.md") == ""
    check obsoleteWorkflowClaim(cli, "reference/ct_cli.md") == ""
    check page.contains("cannot be inspected")
    check page.contains("unused import")

  test "the book documents ct test run as working from the installed product":
    let cli = readFile(dir / "reference" / "ct_cli.md")
    let section = normalizedProse(ctTestSection(cli))
    check section.contains("`ct test run` hands the run to `ct-test`, the " &
      "test runner every CodeTracer package installs beside `ct`")
    check section.contains("next to its own executable (after resolving " &
      "symlinks), then in the installation's `tools` directory, then on `PATH`")
    check section.contains("it refuses the run and lists the places it looked")
    for path in walkDirRec(dir):
      if not path.endsWith(".md"): continue
      let text = normalizedProse(readFile(path))
      for stale in ["not yet included in CodeTracer's release packages",
                    "`ct` refuses it and says so",
                    "standalone `ct-test` binary instead"]:
        check stale notin text

  test "the book points at the helper tool for certificates as files and with a push":
    let section = normalizedProse(ctTestSection(
      readFile(dir / "reference" / "ct_cli.md")))
    for phrase in ["`test-certificates find --worktree`",
                   "`test-certificates put <file>`",
                   "`test-certificates hook install`",
                   "`test-certificates hook pre-push`",
                   "`refs/notes/test-certificates/certificates`",
                   "https://github.com/metacraft-labs/test-certificates-tools",
                   "It never fails the push."]:
      checkpoint phrase
      check section.contains(phrase)

  test "the book does not document the removed --certificate flag":
    let cli = readFile(dir / "reference" / "ct_cli.md")
    let section = ctTestSection(cli)
    check section.contains("--no-certificate")
    check section.contains("local certificate store")
    check section.contains("ct test verify --staged")
    check section.contains(".codetracer/test.toml")
    check section.contains("--no-verify")
    for path in walkDirRec(dir):
      if not path.endsWith(".md"): continue
      let text = readFile(path).replace("--no-certificate", "")
      check "--certificate" notin text
