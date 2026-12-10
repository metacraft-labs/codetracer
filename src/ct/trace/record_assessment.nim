## record_assessment.nim
##
## The assessment `ct record` dispatches on — built LOCALLY, from what the tree
## already knows about a target, until the protocol producer lands (LRS-2P).
##
## `ct record`'s algorithm is *"assess what the target file or directory is
## and decide what sort of recording to create"*, and the assessment does not
## return a language (`src/common/target_assessment.nim`).  Before LRS-2B the
## decision was a function of one `Lang` value, which is why a `.nims` and a
## `.nim` — same language, different ISA, toolchain AND recording approach —
## reached the same `recorderToolFor(LangNim)` arm and `requireRecorder`
## demanded `ct-mcr` for a script the compiler's own VM records.
##
## `assessRecordingTarget` below derives a `TargetAssessment` from three
## things the tree has today: the detected `Lang` summary (`detectTarget`),
## the target path, and the project markers in a directory.  It is honest
## about what it is:
##
## * It is NOT a protocol producer.  Nothing emits it on a wire; its
##   `producer` says so, and its `schema` is the v1 constant only because the
##   type carries one.  LRS-2P replaces the `Lang`-derived parts with the
##   recognizer's own assessment.
## * The KIND decides where it can (`.nims` → `nimscript`, `Cargo.toml` +
##   `wasm32` → `wasm-cargo-project`, `.wasm` → `wasm-module`, every project
##   marker present → every project kind, per Q10), and the `Lang` value's own
##   axes answer where it cannot.  Since LRS-5's second deletion round **no
##   `Lang` value names a non-default ISA or a non-default APPROACH** — the
##   wasm pair was the last one that did, and the `.wasm` kind above replaced
##   the one thing it was still deciding.  The fallback arm is kept because it
##   is the rule, not because anything reaches it.
## * Two facts that would dispatch differently are a REFUSAL, never a pick
##   (rule K2): kinds that describe targets of two families, two project
##   manifests implying two toolchains, or two kinds implying two ISAs, land
##   in `diagnostics` and the caller refuses — unless the user already
##   resolved it with an explicit `--lang`, which `detectTarget` already
##   treats as an instruction that is not second-guessed (its Q8 rule).
##   Then the facts are still recorded, the user's answer is used, and the
##   diagnostic says so without refusing.

import std/[os, strutils]
import ../../common/[lang, target_assessment]
import ../utilities/language_detection
import ./recorder_dispatch

export target_assessment

const
  LocalAssessmentProducer* = "ct record (local assessment, not a protocol producer)"
    ## What `TargetAssessment.producer` says for an assessment built here.
    ## Deliberately unlike a `<component>/<version>` so that a diagnostic
    ## quoting it cannot be mistaken for a PATH-discovered component.

  RefusalMarker = "nothing may pick one silently"
    ## Every refusal-grade diagnostic carries this phrase; `isAmbiguous` keys
    ## on it so the protocol type needs no extra field for local state.

proc assessKind(program: string, language: SourceLanguage): TargetKind =
  ## The kind: family from the target's shape, specific kinds from the
  ## markers and the extension.  ALL project markers present are emitted
  ## (Q10).  The two Nim kinds are emitted only when the target IS Nim — a
  ## `.nims` handed to `--lang py` is, by the user's instruction, a Python
  ## target, and `nimscript` would then override the ISA of a language it
  ## does not belong to.
  if dirExists(program):
    # LRS-2P: ONE folder-assessment algorithm, in
    # `language_detection.assessFolderKind`.  This proc used to list the
    # directory and apply the marker table itself, so the tree carried two
    # implementations of "what is this directory" -- one answering a kind here
    # and one answering a `Lang` in `detectFolderLang` -- and a marker added
    # to either could disagree with the other.  Now the detector answers the
    # kind and this reads it.
    return assessFolderKind(program)
  let ext = program.splitFile.ext.toLowerAscii
  if fileExists(program) or language != slUnknown:
    if language == slNim and ext == ".nims":
      TargetKind(specific: @[KindNimScript], family: tfSingleFile)
    elif language == slNim and ext == ".nim":
      TargetKind(specific: @[KindNimSource], family: tfSingleFile)
    elif ext == ".wasm":
      # LRS-5 (c): the extension is an ARTEFACT fact -- the same class of fact
      # as the `.cargo/config.toml` `wasm32` marker above -- so it names a
      # KIND and `targetIsaForAssessment` derives `tiWasm` from it.  This arm
      # used to emit no specific kind at all, and the ISA then came from
      # `axesOfLang(LangRustWasm)`: the route for a prebuilt module rode on a
      # `Lang` member, which is why the member could not be deleted first.
      TargetKind(specific: @[KindWasmModule], family: tfPrebuiltArtefact)
    else:
      TargetKind(specific: @[], family: tfSingleFile)
  else:
    TargetKind(specific: @[], family: tfUnknown)

func withFamilies(kinds: openArray[string]): seq[string] =
  ## Each kind followed by the family it describes, for the family-clash
  ## diagnostic: `noir-project (project-directory)`.
  for specific in kinds:
    var family: TargetFamily
    result.add(
      if familyForSpecificKind(specific, family):
        specific & " (" & token(family) & ")"
      else: specific)

func assessmentForKind*(kind: TargetKind, program: string, lang: Lang,
                        languageWasExplicit = false,
                        isaOverride: TargetIsa = tiUnknown): TargetAssessment =
  ## The decision half of `assessRecordingTarget`: the assessment for a kind
  ## set already built, with `program`, `lang`, `languageWasExplicit` and
  ## `isaOverride` meaning what they mean there.
  ##
  ## Pure, and apart from the half that reads the filesystem (`assessKind`),
  ## so that the tests can drive it with kind sets `assessKind` never builds,
  ## such as kinds of two families.  Such a set reaches `ct record` only from
  ## a recognizer, and is judged there by the wire verdict (`understand`),
  ## never by this path; driving it through this path anyway, over every pair
  ## of kinds this build understands, is how the tests hold the two paths to
  ## one rule (`kindsDispatchAlike`).
  let axes = axesOfLang(lang)
  result = TargetAssessment(
    schema: TargetAssessmentSchema,
    producer: LocalAssessmentProducer,
    target: program,
    kind: kind)

  # The three clash tests of `kindsDispatchAlike`, the rule the wire verdict
  # (`understand`) applies to a kind set that arrives from a producer: so
  # `clashes` is exactly `not kindsDispatchAlike(kind.specific, kind.family)`,
  # and the two paths refuse the same sets.  Each is computed on its own
  # because each names its kinds in a diagnostic of its own.
  let familyClash = familyAmbiguity(kind)
  let isaClash = targetIsaAmbiguity(kind)
  let toolchainClash = toolchainAmbiguity(kind)
  let clashes = familyClash.len > 0 or isaClash.len > 0 or
                toolchainClash.len > 0
  let refuse = clashes and not languageWasExplicit

  if refuse:
    # Nothing downstream may read a decision out of a refusal.
    result.targetIsa = tiUnknown
    result.toolchain = tcUnknown
    result.recordingApproach = raUnknown
  else:
    # A family clash withholds both derivations: the toolchain and the ISA
    # it would yield come from descriptions of two different targets.
    result.toolchain =
      if toolchainClash.len == 0 and familyClash.len == 0: toolchainForKind(kind)
      else: tcUnknown
    let fromKind =
      if isaClash.len == 0 and familyClash.len == 0:
        targetIsaForAssessment(kind, axes.language)
      else: tiUnknown
    result.targetIsa =
      if isaOverride != tiUnknown: isaOverride
      elif fromKind != tiUnknown and
           fromKind != fallbackTargetIsaForLanguage(axes.language): fromKind
      else: axes.targetIsa
    if axes.approach != defaultRecordingApproach(axes.targetIsa):
      # The `Lang` value names a non-default approach.  Since LRS-4 deleted
      # `LangPython` / `LangRuby` (`raRr` on an interpreted ISA whose default
      # is the instrumented runtime) no `Lang` value does, and
      # `target_axes_test.nim` pins that; the branch is kept because it is
      # the rule -- a value that DID name one would be the fact the user
      # stated with `--lang`, kept for the dispatch table to judge -- and a
      # rule with no current instance is not a dead rule.
      result.recordingApproach = axes.approach
    else:
      result.recordingApproach = defaultRecordingApproach(result.targetIsa)

  # The diagnostics come after the decision, so that a note on a clash that
  # `--lang` resolved reports what was decided rather than predicting it.
  if familyClash.len > 0:
    # Unreachable from `assessKind` today, which builds a directory's kinds
    # from its manifests only and gives a file at most one kind; the test is
    # here so that the local path cannot drift from the shared rule.
    #
    # Under `--lang` no kind decides anything (see above), so the ISA is the
    # one `--lang` gave: the ISA it named (`isaOverride`, as for `--lang
    # polkavm`, which leaves the language to detection), else its language's.
    # The note names that ISA instead of naming the language.
    let resolution =
      if refuse: RefusalMarker & "."
      elif result.targetIsa == tiUnknown:
        "`--lang` resolved it, so no kind decides anything: the target ISA " &
          "and the toolchain are left undetermined."
      else:
        "`--lang` resolved it, so no kind decides anything: the target ISA " &
          "is " & token(result.targetIsa) & ", from `--lang`, and the " &
          "toolchain is left undetermined."
    result.diagnostics.add(
      "target-assessment: the target is described by kinds of more than one " &
      "family — " & familyClash.withFamilies.join(" and ") &
      " — and no target is both; " & resolution)
  if isaClash.len > 0:
    result.diagnostics.add(
      "target-assessment: the target is more than one kind that decides the " &
      "target ISA — " & isaClash.join(" and ") & " — and " &
      (if refuse: RefusalMarker & "."
       else: "`--lang` resolved it as " & displayName(axes.language) & "."))
  if toolchainClash.len > 0:
    result.diagnostics.add(
      "target-assessment: the directory carries more than one project " &
      "manifest that names a toolchain — " & toolchainClash.join(" and ") &
      " — and " &
      (if refuse: RefusalMarker & ". Name the intended project explicitly " &
                  "(`--lang`), or record from inside the one you mean."
       else: "`--lang` resolved it as " & displayName(axes.language) &
             "; the toolchain is left undetermined."))

  if axes.language != slUnknown:
    result.languages.add(AssessedLanguage(language: axes.language, fileCount: 0))

proc assessRecordingTarget*(program: string, lang: Lang,
                            languageWasExplicit = false,
                            isaOverride: TargetIsa = tiUnknown): TargetAssessment =
  ## Assess `program`, whose `Lang` summary `detectTarget` already produced.
  ## `languageWasExplicit` is true when that summary came from `--lang`.
  ##
  ## `isaOverride` is a target ISA the USER stated, through a `--lang`
  ## spelling that names one (`targetIsaSpelling`: `polkavm`, `solana`,
  ## `wasm`, and the four deprecated wasm aliases).  It wins over the kind and
  ## over the language fallback, because it is an instruction rather than an
  ## observation — the same standing `--lang` itself has under Q8.  It is how
  ## LRS-5's second deletion round kept `ct record --lang polkavm` and `--lang
  ## solana` working after deleting the two members that used to carry those
  ## ISAs: for those two targets there is no marker and no extension to
  ## observe, so the user's word is the only fact there is.
  ##
  ## The ISA is decided in this order, each step only when the previous one
  ## said nothing: the kind (`targetIsaForAssessment`), then the `Lang`
  ## value's own ISA (`axesOfLang`, which since LRS-5's second deletion round
  ## is the per-language fallback for EVERY member — `LangRustWasm` was the
  ## last one that answered anything else).  The approach follows the ISA
  ## (`defaultRecordingApproach`) unless the `Lang` value exists to name a
  ## non-default one — the retired rr pair — in which case that is what the
  ## user asked for and what the dispatch table must answer about.
  assessmentForKind(assessKind(program, axesOfLang(lang).language), program,
                    lang, languageWasExplicit, isaOverride)

func isAmbiguous*(assessment: TargetAssessment): bool =
  ## Did the assessment find two facts it may not choose between, with no
  ## `--lang` to resolve them?  A caller that sees `true` refuses, printing
  ## `diagnostics`, and records nothing.
  for line in assessment.diagnostics:
    if RefusalMarker in line:
      return true
  false

proc recorderSelectorFor*(assessment: TargetAssessment,
                          lang: Lang): RecorderSelector =
  ## The dispatch key for this assessment and the target's primary language.
  selectorOf(assessment, sourceLanguageOf(lang))

proc assessedSelector*(program: string, lang: Lang,
                       languageWasExplicit = false,
                       isaOverride: TargetIsa = tiUnknown): RecorderSelector =
  ## One-call convenience for callers that only need the dispatch key.
  ## Ambiguity is NOT swallowed: a refused assessment yields a selector with
  ## `raUnknown`, which no table arm supports, so the caller still fails —
  ## but a caller that wants the diagnostic must use `assessRecordingTarget`
  ## and check `isAmbiguous` itself.
  recorderSelectorFor(
    assessRecordingTarget(program, lang, languageWasExplicit, isaOverride),
    lang)
