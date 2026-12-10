## The editor's per-view decisions — word separators, the options a Vim
## configuration sets, fold ranges and bracket matching — are made ONCE, in
## the ViewModel or the editing core, and every front end reads that one
## answer.
##
##     nim c -r --path:src/frontend/viewmodel \
##       src/frontend/viewmodel/tests/unit/test_editor_settings_agreement.nim
##
## WHAT FAILED BEFORE THIS SUITE
## -----------------------------
## * The desktop never read the `word-separators` layout setting: its editor
##   settings were the defaults (`ui/word_wrap.desktopEditorSettings`), the
##   shared editor's facade answered a constant for `getOption(wordSeparators)`
##   and ignored the option in `updateOptions`, and the desktop's palette did
##   not offer the setting. `:set word-separators` (or the remembered layout
##   setting) moved Ctrl+Right in the terminal and did nothing on the desktop.
## * The terminal and GPUI held the resolved settings but put them on a
##   document only when the pointer pressed it, so a key ran at whatever the
##   document had been opened with until the first click.
## * The terminal stored a `:set word-separators` value by assigning the field
##   itself, a second spelling of `EditorSettings.withLayoutSettings`.
## * `:source ~/.vimrc` kept the mappings and dropped every `set` option the
##   import parses, reporting all of them as ignored, including the ones the
##   editor has a setting for (`scrolloff`, `shiftwidth`, `expandtab`).
##
## HOW IT IS CHECKED
## -----------------
## The front ends' own modules do not compile here (the desktop's are
## JavaScript-only, the terminal's and GPUI's link their renderers), so each
## arm has two halves, as `test_editor_front_end_differential.nim` does:
##
##   1. a VALUE half that drives the shared ViewModel and core entry points the
##      front ends call, under each front end's own key delivery;
##   2. a PROVENANCE half — source scans over the front ends' code (comments
##      stripped) — that asserts each front end reaches exactly those entry
##      points, at the moment a key or an option needs them.
##
## A value half alone would be two reads of one function, true by
## construction; the scans are what make it say something about the wiring.
## Every absence scan has a positive control, so an empty or broken predicate
## cannot pass it.
##
## Every assertion goes through `counted`, and the tally is compared with
## `ExpectedAssertions` after the last test (`whenEveryTestRan`), so a case
## that returned early is a failure rather than a smaller green.

import std/strutils
import ../../../../common/assertion_tally
import unittest

import ../../editing_core
import ../../editor/[brackets, folding, word_classifier]
import ../../keymap/editing_keymap
import ../../viewmodels/[editor_settings, layout_settings]
import ../../../view_vocabulary/editor_dom_frame

var countedAssertions = 0

template counted(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 85
  ## Written from a run. Every loop below has a fixed trip count, so the
  ## number does not depend on whether the code under test is right.

# ===========================================================================
# The scanned front-end sources
# ===========================================================================

const
  DesktopSettingsSource = staticRead("../../../ui/word_wrap.nim")
  DesktopEditorSource = staticRead("../../../ui/shared_editor.nim")
  DesktopFacadeSource = staticRead("../../../ui/shared_editor_facade.nim")
  DesktopPaletteSource = staticRead("../../../ui_js.nim")
  TerminalRuntimeSource = staticRead("../../../tui/app/runtime.nim")
  GpuiMainSource = staticRead("../../../gpui/main.nim")
  GpuiLeavesSource = staticRead("../../../gpui/app/leaves.nim")
  DomFrameSource = staticRead("../../../view_vocabulary/editor_dom_frame.nim")

proc codeOnly(src: string): string =
  ## `src` with its comments stripped, so prose that names a call can neither
  ## satisfy nor violate a scan over code. (The same rule the other suites in
  ## this directory use; copied rather than shared, as they copy it.)
  for line in src.splitLines:
    let stripped = line.strip()
    if stripped.startsWith("#"):
      continue
    let hash = line.find('#')
    if hash >= 0 and line.count('"') mod 2 == 0:
      result.add line[0 ..< hash]
    else:
      result.add line
    result.add '\n'

proc bodyOf(src, opening: string): string =
  ## The routine whose signature starts with `opening`, up to the next
  ## top-level declaration; "" when there is none.
  let at = src.find(opening)
  if at < 0: return ""
  var i = src.find('\n', at)
  if i < 0: return ""
  while i < src.len:
    let nl = src.find('\n', i + 1)
    let stop = if nl < 0: src.len else: nl
    let line = src[i + 1 ..< stop]
    if line.len > 0 and line[0] notin {' ', '\t'} and not line.startsWith("#"):
      return src[at ..< i]
    if nl < 0: break
    i = nl
  src[at .. ^1]

proc segment(src, opening, closing: string): string =
  ## The text from `opening` to the next `closing` after it (exclusive);
  ## "" when `opening` is missing. For a block nested inside a routine,
  ## which `bodyOf` cannot cut out.
  let at = src.find(opening)
  if at < 0: return ""
  let stop = src.find(closing, at + opening.len)
  if stop < 0: src[at .. ^1] else: src[at ..< stop]

proc appliedBefore(body, settings, call: string): bool =
  ## Whether `body` puts the editor settings on the document (`settings`,
  ## an `applyTo` spelling) before it hands the document `call`, and does
  ## both. The order matters: settings applied after the key are the
  ## previous key's.
  let a = body.find(settings)
  let b = body.find(call)
  a >= 0 and b >= 0 and a < b

const OwnSeparatorAssignment = ".wordSeparators ="
  ## How a front end spells a resolution of its own: assigning the settings'
  ## field directly instead of asking `editor_settings` for the value.

proc ownSeparatorAssignments(src: string): int =
  ## How many times the CODE of `src` assigns word separators itself. The one
  ## predicate: the rule and its positive control below both call it.
  codeOnly(src).count(OwnSeparatorAssignment)

const OwnSeparatorAssignmentControl = """
  of lsWordSeparators:
    rt.app.editorSettings.wordSeparators = value
"""
  ## The terminal's own spelling before this suite, verbatim: the scan must
  ## find it, or an absence over the front ends below proves nothing.

# ===========================================================================
# The deliveries each front end resolves keys under
# ===========================================================================

const
  TerminalDelivery = TerminalLegacyDelivery
  GpuiDelivery = KeyDelivery(frontEnd: feGpui, platform: hostPlatform(),
                             keyProtocol: kpNative)
  DesktopDelivery = KeyDelivery(frontEnd: feDesktop, platform: hostPlatform(),
                                keyProtocol: kpNative)
  Deliveries = [TerminalDelivery, GpuiDelivery, DesktopDelivery]

const
  WordLine = "foo-bar baz"
    ## `-` ends a word under the usual separators and not under the second
    ## value the layout setting offers, so Ctrl+Right from the start lands at
    ## 3 under one and at 7 under the other.
  HyphenWordSeparators = UsualWordSeparators.replace("-", "")

proc ctrlRightLanding(delivery: KeyDelivery; settings: EditorSettings): int =
  ## Where Ctrl+Right moves the caret from the start of `WordLine`, in a
  ## document resolving keys under `delivery`, with `settings` put on it the
  ## way a front end does (`applyTo`).
  var d = initEditingDocument("words.txt", WordLine & "\n",
                              delivery = delivery)
  settings.applyTo(d.state)
  discard d.applyKey(editScopeOf(d), "Ctrl+Right", 1_000)
  d.caretColumn

suite "word separators: one resolution, every front end":

  test "the layout setting's value moves Ctrl+Right identically under every delivery":
    # The remembered layout text, as each front end stores it.
    let layout = storedLayoutSettings(
      "word-separators=" & HyphenWordSeparators & "\n")
    counted layout.wordSeparators == HyphenWordSeparators
    let settings = defaultEditorSettings().withLayoutSettings(layout)
    let expected = wordClassifier(HyphenWordSeparators).wordEndRight(WordLine, 0)
    let usual = wordClassifier(UsualWordSeparators).wordEndRight(WordLine, 0)
    counted expected != usual
    for delivery in Deliveries:
      checkpoint($delivery.frontEnd)
      counted ctrlRightLanding(delivery, settings) == expected
      counted ctrlRightLanding(delivery, defaultEditorSettings()) == usual

  test "the desktop offers the setting the native front ends offer":
    # The desktop palette lists `desktopSettingChoices`; a setting missing
    # from it cannot be changed on the desktop at all.
    var labels: seq[string] = @[]
    for choice in desktopSettingChoices():
      labels.add choice.label
    checkpoint($labels)
    counted settingCommandLabel(lsWordSeparators, HyphenWordSeparators) in labels
    counted settingCommandLabel(lsWordSeparators, UsualWordSeparators) in labels

  test "the desktop's editor settings read the layout setting":
    let body = bodyOf(codeOnly(DesktopSettingsSource),
                      "proc desktopEditorSettings*(")
    counted body.len > 0
    counted "withLayoutSettings(" in body
    counted "desktopLayoutSettings()" in body

  test "a desktop setting change reaches the open editors":
    # The palette entry sets the value and pushes the resolved settings to
    # every open editor, Monaco or the shared editor.
    let choice = bodyOf(codeOnly(DesktopPaletteSource),
                        "proc layoutSettingChoice(")
    counted choice.len > 0
    counted "applyEditorSettingsToAll(" in choice
    let push = bodyOf(codeOnly(DesktopSettingsSource),
                      "proc applyEditorSettingsToAll*(")
    counted push.len > 0
    counted "desktopEditorSettings(" in push
    counted "wordSeparators" in push

  test "the shared editor answers and applies the option it was given":
    let facade = codeOnly(DesktopFacadeSource)
    let answer = segment(bodyOf(facade, "proc optionValue("),
                         "of \"wordSeparators\"", "\n")
    counted answer.len > 0
    counted "DefaultWordSeparators" notin answer
    counted "settings.wordSeparators" in answer
    let update = segment(facade, "f[\"updateOptions\"]", "f[\"getOption\"]")
    counted update.len > 0
    counted "o[\"wordSeparators\"]" in update
    counted "withWordSeparators(" in update
    counted "setEditorSettings(" in update
    let created = bodyOf(codeOnly(DesktopEditorSource),
                         "proc newSharedEditor*(")
    counted "withWordSeparators(" in created
    counted "setEditorSettings(" in created

  test "the terminal puts the settings on the document before every operation":
    let runtime = codeOnly(TerminalRuntimeSource)
    let operation = bodyOf(runtime, "proc runEditorOperation(")
    counted operation.len > 0
    counted appliedBefore(operation, "editorSettings.applyTo(buf.doc.state)",
                          "applyResolvedIn(")
    # `:set word-separators` goes through the ViewModel's resolution.
    let setting = bodyOf(runtime, "proc applyLayoutSetting*(")
    counted setting.len > 0
    counted "withLayoutSettings(" in setting

  test "GPUI puts the settings on the document before every key and operation":
    let gpui = codeOnly(GpuiMainSource)
    let key = bodyOf(gpui, "proc editKey(")
    counted key.len > 0
    counted appliedBefore(key, "gEditorSettings().applyTo(openArm.doc.state)",
                          "openArm.applyGpuiKey(")
    let operation = bodyOf(gpui, "proc runDebugEditorOperation(")
    counted operation.len > 0
    counted appliedBefore(operation,
                          "gEditorSettings().applyTo(gDebugDocs[path].state)",
                          "gDebugDocs[path].applyResolved(")

  test "no front end assigns word separators itself":
    counted ownSeparatorAssignments(OwnSeparatorAssignmentControl) == 1
    for (name, src) in [("ui/word_wrap.nim", DesktopSettingsSource),
                        ("ui/shared_editor.nim", DesktopEditorSource),
                        ("ui/shared_editor_facade.nim", DesktopFacadeSource),
                        ("ui_js.nim", DesktopPaletteSource),
                        ("tui/app/runtime.nim", TerminalRuntimeSource),
                        ("gpui/main.nim", GpuiMainSource)]:
      checkpoint(name)
      counted ownSeparatorAssignments(src) == 0

# ===========================================================================
# The options a Vim configuration sets
# ===========================================================================

const Vimrc = """
set scrolloff=5
set shiftwidth=2
set expandtab
set number
nnoremap gQ 0
"""
  ## Three options the editor has a setting for (the scroll margin and the
  ## indent unit), one it has none for (the line-number gutter), and a
  ## mapping, so the keymap half is still exercised.

suite "a sourced Vim configuration's options":

  test "the options with an editor setting are applied, the rest reported":
    let sourced = sourceVimConfig("~/.vimrc", Vimrc)
    counted sourced.translated == 1
    # Only the option with no setting is reported as ignored, by line.
    counted sourced.ignoredOptions.len == 1
    var lines: seq[int] = @[]
    for entry in sourced.ignoredOptions:
      lines.add entry.line
    counted lines == @[4]
    let summary = sourcedSummary(sourced)
    checkpoint(summary)
    counted "3 option setting(s) applied" in summary
    counted "1 option setting(s) ignored" in summary

  test "the terminal's :source applies them to its editor settings":
    let source = segment(bodyOf(codeOnly(TerminalRuntimeSource),
                                "proc runCommandLine("),
                         "sourceVimConfig(", "sourcedSummary(")
    counted source.len > 0
    counted "withVimOptions(sourced.options)" in source

# ===========================================================================
# Fold ranges and bracket matching: core functions every view reads
# ===========================================================================

const FoldLines = [
  "proc outer() =",
  "  if ready:",
  "    run()",
  "",
  "  else:",
  "    wait()",
  "done()",
  "\tfor x in xs:",
  "\t\tuse(x)"]
  ## Nested scopes, a blank line inside one, a dedent, and tab indentation.

proc joinedFoldText(): string =
  for i, l in FoldLines:
    if i > 0: result.add '\n'
    result.add l

suite "folds and brackets are the core's":

  test "the desktop's line index and the core fold the same lines":
    # Two different sources of indents feeding one rule: the desktop frame's
    # lazy line index, and the core's whole-document measure.
    let text = joinedFoldText()
    let ix = buildLineIndex(text, DocumentVersion(0))
    let scopes = indentScopesOf(FoldLines)
    for line in 0 ..< FoldLines.len:
      checkpoint("line " & $line)
      counted isFoldable(ix, text, line) == scopes.opensScope(line)
      counted foldEnd(ix, text, line) == scopes.scopeEnd(line)
    # And the `fold-all` operation folds exactly those.
    var d = initEditingDocument("folds.nim", text)
    discard d.applyNamed("fold-all", OpArgs(), 1_000)
    counted d.folded == scopes.foldableLines
    counted d.folded.len > 0

  test "the desktop's bracket match is the core's":
    let frame = bodyOf(codeOnly(DomFrameSource), "proc matchingBracket*(")
    counted frame.len > 0
    counted "bracketPairAt(" in frame
    let text = "f(a[1], {b: (c)})"
    for offset in [0, 1, 3, 5, 8, 12, 14, 15, 16, 17]:
      let frameAnswer = matchingBracket(text, offset)
      let core = bracketPairAt(text, offset)
      counted frameAnswer == (core.found, core.a, core.b)

  test "GPUI's folds, guides and sticky scopes read the core's rule":
    let leaves = codeOnly(GpuiLeavesSource)
    counted ".opensScope(" in bodyOf(leaves, "func foldableRows*(")
    counted "guideLevels(indentScopesOf(" in bodyOf(leaves, "func indentGuides*(")
    let sticky = bodyOf(leaves, "func stickyScopeLines*(")
    counted "scopes.scopeEnd(" in sticky
    counted "scopes.enclosingScopes(" in sticky

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  checkpoint("counted assertions: " & $countedAssertions)
  check countedAssertions == ExpectedAssertions
