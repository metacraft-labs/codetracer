## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it. This module reaches `codetracer_embed` — the sanctioned facade
## — and never `viewmodel/*` directly and never `host/`.
##
## app/edit_binding.nim — PLAT-16. The editing session: buffers, the caret, the
## mode register, and what a mode switch preserves.
##
## ## THE SUBSTRATE IS THE MODEL, AND `TextAreaWidget` IS GONE FROM THIS PATH
##
## **PLAT-34 retired `EditBuffer` as the source of truth.** Until this
## milestone this module held an `isonim-tui` `TextAreaWidget` and delegated
## every mutation to it through a fourteen-arm `case` over `EditBehaviour`.
## That widget was a SECOND mutable text buffer beside
## `viewmodel/editor/editor_state.EditorState`, and while it existed:
##
##   * PLAT-31's Vim and Kakoune models were *reachable from no key the
##     shipped binary accepts* — the terminal resolved keys through a
##     fourteen-row table of its own directly, so the resolver had no caller;
##   * PLAT-32's history was not the history the terminal undid through —
##     `Ctrl+z` popped the WIDGET's delta stack;
##   * PLAT-33's collaborative rebase had nothing to rebase against, because
##     the bytes a user was typing were not in the model at all;
##   * and the operation name in that table was a JOIN between two
##     suites rather than a call: the ViewModel oracle ran the operation, this
##     module ran a widget method, and nothing executed the edge between them.
##
## `EditBuffer` now holds an `EditingDocument` — `codetracer_embed`'s
## `editing_core` — and every mutation is one of PLAT-30's 224 named
## operations, reached through PLAT-31's resolver. There is no second buffer
## and `test_editor_front_end_differential.nim`'s mutable-buffer scan is what
## says so, with a planted positive control rather than an absence grep.
##
## ## WHAT THE WIDGET WAS DOING THAT THE MODEL NOW DOES, NAMED
##
## PLAT-16's header claimed the substrate for *"grapheme-cluster columns, undo
## coalescing and the delta stack — exactly the parts a second implementation
## gets subtly wrong"*. That was the right reason in 2026-09 and each of the
## three has since been built, graded and published in the model:
##
##   * grapheme-cluster columns — PLAT-24's corpus and PLAT-27's
##     `wrap.lineMetrics`, which `editing_core.caretColumn` calls;
##   * undo coalescing — PLAT-32's `history.mayGroup`, one predicate with the
##     rule and every control calling it;
##   * the delta stack — PLAT-25's `ChangeSet`, with ten published laws.
##
## So this is not a reimplementation of the widget; it is the migration onto
## the layer the campaign built to replace it. The widget's own suites still
## cover the widget, in its own repository, for the front-ends that use it.
##
## ## WHICH SOURCE THIS BINDING READS, AND WHY IT IS NOT `SourceVM`
##
## The working tree, because `product_mode.sourceOriginFor(pmEdit)` says so.
## That answer is the CORE's and this module asks for it rather than deciding
## it — §2 of the same document: the question *"is not a terminal problem"*.
## `sourceStatementFor(pmEdit)` is likewise read, not spelled, so the sentence
## the pane prints and the sentence the Electron front-end prints are one
## string in one place.
##
## ## No mocks
##
## Nothing here constructs a backend, a session or a fake editor. The text is
## whatever `host/` read off the disk and the editor is the shipped model.

import std/[algorithm, strutils]

import codetracer_embed

import ./source_binding
import ./syntax/highlight_producer
import ./file_io_producer
import ./views/edit_pane

export edit_pane
export highlight_producer
export file_io_producer
export source_binding

type
  EditBuffer* = ref object
    ## One open file.
    path*: string
      ## The working-tree path, as the host resolved it.
    doc*: EditingDocument
      ## **THE BUFFER, AND IT IS THE MODEL.** `codetracer_embed.editing_core`'s
      ## `EditingDocument` — one `EditorState`, the keymap model it resolves
      ## keys through, and the wrap settings this medium reads its display
      ## geometry at.
      ##
      ## Public for the reason the widget was public: `app/tests/` asserts
      ## against the real editor's state rather than against a summary this
      ## module computed. What changed is that the real editor is now the one
      ## the ViewModel suites grade.
    loadedText*: string
      ## What is on disk, as far as this session knows — the bytes that were
      ## read, and then the bytes that were last WRITTEN (`markSaved`).
      ## `isDirty` is a comparison against this rather than a flag set by a
      ## mutator, so an edit-then-undo leaves the buffer CLEAN — a flag would
      ## leave it dirty forever and the `[+]` marker would stop meaning
      ## anything.
    readOnly*: bool
      ## True for read-only virtual files such as `ct-ci://` CI log tabs:
      ## the document carries the read-only filter (`setReadOnly`) and no
      ## write is made of it (`runtime.writeBuffers`).
    recordedText*: string
      ## What was on disk when this session FIRST opened the file, and never
      ## updated afterwards. The baseline a recording made before this session
      ## would have seen.
      ##
      ## ## WHY THIS IS A SECOND FIELD AND NOT `loadedText` READ TWICE
      ##
      ## PLAT-16's landing pass, and it is `Verification-Harness-Traps.md` §5a
      ## in the field: `isDirty` was being asked TWO questions — *"is there
      ## something unsaved"* (the `[+]` marker) and *"has this file outrun the
      ## recording"* (`refreshEditedPaths`) — and `markSaved` answers the first
      ## one `false`, which silently answered the second one `false` too.
      ## Measured before the split:
      ##
      ## ```
      ## A (edit, toggle):      "This recording predates your edits to 1 file…"
      ## B (edit, :w, toggle):  detail = 'switched to DEBUG mode'
      ##                        editedPaths: @[]   verdict: fresh
      ## ```
      ##
      ## Saving made the staleness notice go away, and saving is what makes a
      ## recording MORE stale, not less: after `:w` the bytes the recording was
      ## made from are gone from the disk as well as from the buffer. §5a's
      ## rule is that the fix is to split the value rather than to surface it —
      ## so the two questions now read two fields, and `outrunsRecording` is
      ## the one function both the notice and its arms go through.
    viewportTop*: int
      ## 1-based first line the pane shows. Held here and not on the MODEL
      ## because the pane's height is the shell's business and a viewport is
      ## per renderer — the same reason PLAT-27 keeps `WrapSettings` out of
      ## `EditorState`. Two front-ends looking at one document scroll
      ## independently and must.
      ##
      ## **FOLD STATE MOVED THE OTHER WAY AND IS NOT A FIELD HERE.** It was
      ## `EditBuffer.folded` until PLAT-34 and it is `EditorState.folded` now,
      ## reached through the `folded` accessors below. A fold is a property of
      ## the DOCUMENT rather than of a viewport: the collaboration stream and
      ## the GPUI front-end have the same claim on it this pane has, and a
      ## per-front-end copy is a second value for them to disagree about. The
      ## carried-and-not-yet-produced note PLAT-16 attached to it still holds
      ## — no gesture in this front-end closes a fold today, and
      ## `test_mode_transition_oracle.nim` sets one directly.
    hview*: HorizontalView
      ## PLAT-70 (Horizontal-Overflow.md §4): how far right this pane's view
      ## of the buffer is scrolled — per renderer, for `viewportTop`'s
      ## reason. Moved by the caret (`editing_core.followView`), the wheel
      ## and the bar.
    follow*: CaretFollow
      ## The caret the view last followed (§4.5: only the caret moves the
      ## view).
    serial*: int
      ## Which opening of the file this buffer is, within its session — see
      ## `HighlightRequest.bufferSerial`.
    fileReport*: StalenessReport
      ## PLAT-29. Every file read and write answer this buffer reconciled.
    highlights*: BufferHighlights
      ## PLAT-29. This buffer's syntax spans as the asynchronous producer left
      ## them, and the staleness report of every parse that arrived.

  EditSession* = ref object
    nextSerial*: int
      ## The serial the next opened buffer gets.
    ## Everything Edit mode holds across a mode switch.
    ##
    ## ONE OBJECT, LIVING ACROSS THE TRANSITION, which is Mode-Transitions.md
    ## §6's requirement met by construction rather than by a save/restore pair:
    ## *"the natural implementation is one that works once. The pattern that
    ## produces it is a single 'saved layout' slot filled on the way out and
    ## consumed on the way back."* There is no slot here. The session is not
    ## touched by the switch at all, so the *n*th transition behaves as the
    ## first for the same reason the first does.
    buffers*: seq[EditBuffer]
    active*: int
      ## Index into `buffers`, or -1 for none.
    points*: seq[SourcePoint]
      ## Breakpoints and tracepoints. §5: *"They belong to the project, not to
      ## the session."* Held at session level rather than per buffer for
      ## exactly that reason.
    editedPaths*: seq[string]
      ## Paths whose text this session actually CHANGED, in the order they were
      ## first changed. Feeds `product_mode.assessTrace`, and it is what makes
      ## the stale-trace notice a statement about the user's edits rather than
      ## about a file's mtime.
    staleNoticeShown*: bool
      ## §2.1: the user is told *"once"*. This is the once.
    model*: BaseKeymap
      ## PLAT-43. The keymap model every buffer of this session resolves keys
      ## through — the one `:keymap <name>` selected, or the stored preference
      ## the host loaded. A SESSION field and not only a per-document one, so a
      ## file opened after the choice is opened under it.
    delivery*: KeyDelivery
      ## PLAT-68. How keys reach this terminal — the protocol the driver
      ## negotiated at start-up — handed to every buffer the session opens.
    imported*: ImportedKeymap
      ## PLAT-36. The Vim configuration `:source` imported, or nil. Held at
      ## session level for the same reason as `model`: a file opened after the
      ## `:source` is opened under it. `selectModel` clears it — a `:keymap
      ## vim` after a `:source` is a request for the SHIPPED Vim keymap.
    furnished*: bool
      ## Whether `runtime.ensureEditWorkspace` has already walked the project
      ## for this session.
      ##
      ## A FLAG AND NOT `buffers.len > 0`, because a project with no files in
      ## it is a real state and the two must not be confused: on that project
      ## `buffers` stays empty for ever, and a `buffers.len > 0` guard would
      ## re-walk the filesystem on every single `Ctrl+F5`. It also keeps the
      ## §6 property the register has by construction — the *n*th transition
      ## behaves as the first — from being bought back with a filesystem walk.
    editorSettings*: EditorSettings
      ## The editor settings (`viewmodels/editor_settings`) every buffer of
      ## this session is configured from (`configureDocument`): its tab size
      ## and indentation (detected or configured), its word separators and
      ## its undo grouping window. Set by the runtime; a file opened after a
      ## change is opened under it, and `reconfigure` re-applies it to the
      ## buffers already open.
    shown*: seq[string]
      ## The paths of the buffers made active, oldest first, each once (a path
      ## shown again moves to the end) — what *File › Switch File* reads, the
      ## desktop's editor tab history (`switchTabHistory`). Paths, not
      ## indices, so closing a buffer cannot make an entry name another file.
    closed*: seq[string]
      ## The paths of the buffers closed, oldest first — what *File › Reopen
      ## File* reopens, the desktop's `closedTabs` (`reopenLastTab`).
    virtualPaths*: seq[string]
      ## The read-only virtual documents opened (`openVirtualReadOnly`), each
      ## once, kept after their buffer closes: *Reopen File* passes over
      ## them (`reopenCandidate`).
    overwrite*: bool
      ## The Insert key's overwrite mode: a typed character replaces the one
      ## under the caret instead of being inserted before it, and the caret
      ## is a block rather than a bar (`overwriteSpan`). One flag for the
      ## session, as an editor window has one: it survives a file switch.

const
  NoBuffer* = -1
  HighlightWindowSlack* = 64
    ## Rows of spans handed to the pane beyond the buffer's own viewport
    ## height — the pane can be taller than the height the buffer was opened
    ## with, and a row with no spans draws plain.

proc newEditBuffer*(path, text: string;
                    viewportHeight = 20;
                    model = bkCua;
                    delivery = TerminalLegacyDelivery): EditBuffer =
  ## A buffer over `text`, named `path`, with the caret at the top.
  ##
  ## SOFT WRAP IS OFF, and it is off in `editing_core.terminalWrapSettings`
  ## rather than here, so the terminal's wrap configuration is one value with
  ## one reader instead of a flag passed at a construction site. The reason is
  ## unchanged from PLAT-16: this pane sits in a column beside a file tree and
  ## a wrapped line would make the gutter's line numbers stop lining up with
  ## the rows they number, which is the one thing a debugger's source column
  ## may not do.
  ##
  ## `model` IS A PARAMETER AND ITS DEFAULT IS THE PRODUCT'S — CUA, the
  ## default base (Base-Keymaps-And-Layer-Stack.md §3.1). `delivery` is the
  ## key protocol the driver negotiated, which a legacy-fallback row's `when`
  ## reads.
  EditBuffer(path: path,
             doc: initEditingDocument(path, text, model,
                                      viewportRows = max(1, viewportHeight),
                                      delivery = delivery),
             loadedText: text, recordedText: text, viewportTop: 1)

proc text*(buf: EditBuffer): string =
  if buf.isNil: "" else: buf.doc.text

proc isDirty*(buf: EditBuffer): bool =
  ## Whether the buffer differs from the bytes that were loaded. See
  ## `loadedText` on why this is a comparison and not a flag.
  not buf.isNil and buf.doc.text != buf.loadedText

proc outrunsRecording*(buf: EditBuffer): bool =
  ## Whether this session has moved the file away from the bytes it opened.
  ##
  ## THE STALENESS QUESTION, AND IT IS NOT `isDirty`. See `recordedText` for
  ## what the two were costing when they were one predicate. A file outruns the
  ## recording when EITHER end has moved off the baseline:
  ##
  ## | what happened | buffer | disk | outruns |
  ## | --- | --- | --- | --- |
  ## | opened, untouched | = | = | no |
  ## | edited | ≠ | = | **yes** |
  ## | edited, `:w` | ≠ | ≠ | **yes** — the fix; `isDirty` said no |
  ## | edited, undone | = | = | no — the case `refreshEditedPaths` exists for |
  ## | edited, `:w`, undone | = | ≠ | **yes** — the disk still holds the edit |
  ## | edited, `:w`, undone, `:w` | = | = | no — the file is back |
  ##
  ## The last two rows are why this is a disjunction rather than one
  ## comparison, and they are the arms that make the negative half falsifiable
  ## (§7a): row five would be green under a predicate that only looked at the
  ## buffer, and row six would be red under one that only looked at the disk.
  if buf.isNil:
    return false
  buf.doc.text != buf.recordedText or buf.loadedText != buf.recordedText

proc markSaved*(buf: EditBuffer; savedText: string) =
  ## `savedText` is now on disk. `host/` does the writing; this records it.
  ##
  ## THE BYTES THAT WERE WRITTEN, NOT THE BUFFER'S TEXT (PLAT-29). A write runs
  ## on the host's file worker and its acknowledgement arrives later; the
  ## buffer may have moved while it ran, and what was typed since is on no
  ## disk. So the caller passes the bytes the acknowledgement is about
  ## (`file_io_producer.FileAnswer.savedText`) and a buffer typed into during a
  ## save stays dirty.
  ##
  ## `recordedText` IS DELIBERATELY NOT TOUCHED. Writing a file does not make a
  ## recording newer, so a save must not be able to clear a staleness notice —
  ## which is exactly what it did before `recordedText` existed.
  if not buf.isNil:
    buf.loadedText = savedText

proc caretLine*(buf: EditBuffer): int =
  ## 1-BASED. The conversion from the model's 0-based line is
  ## `editing_core.caretLine`'s, in one place, for every front-end — this
  ## module used to do it here for one.
  if buf.isNil: 0 else: buf.doc.caretLine

proc caretColumn*(buf: EditBuffer): int =
  ## 0-based GRAPHEME-CLUSTER column. See `editing_core.caretColumn` for why
  ## the cluster and the CELL are two published numbers rather than one.
  if buf.isNil: 0 else: buf.doc.caretColumn

proc lineCount*(buf: EditBuffer): int =
  if buf.isNil: 0 else: buf.doc.lineCount

proc selectedCells*(buf: EditBuffer): SelectionCells =
  ## PLAT-68: the document's selection as the source pane paints it
  ## (`editing_core.selectionCells`, the derivation GPUI paints too).
  if buf.isNil: @[] else: buf.doc.selectionCells

proc lines*(buf: EditBuffer): seq[string] =
  if buf.isNil: @[] else: buf.doc.lines

proc moveCaretTo*(buf: EditBuffer; line, column: int) =
  ## Place the caret at a 0-based (line, cluster column).
  ##
  ## The replacement for `buf.widget.moveCursorTo(Caret(...))`, which every
  ## caller of this module used to reach past the binding for. It is the
  ## model's `editing_core.moveCaretTo`, so a caret placed by a mouse click, by
  ## a build-error jump and by a test arranging a starting position all go
  ## through `selection.caretSelection` and all satisfy `FUZZ-3`.
  if buf.isNil:
    return
  buf.doc.moveCaretTo(line, column)

proc overwriteSpan*(buf: EditBuffer): bool =
  ## OVERWRITE MODE'S ONE STEP: select the character under the caret, so the
  ## character about to be typed replaces it (`insert-text` replaces a
  ## selection) — one edit, so one undo step, as in any editor's overtype.
  ##
  ## Nothing is selected — the character is then inserted — at the end of a
  ## line (overtype never joins lines), with a selection already made (it is
  ## what the character replaces), with several cursors, or on a read-only
  ## document. Answers whether a character was selected.
  if buf.isNil or buf.doc.isReadOnly or buf.doc.hasSelection or
     buf.doc.secondaryCarets.len > 0:
    return false
  let line = buf.caretLine - 1
  let column = buf.caretColumn
  let here = buf.doc.offsetAt(line, column)
  let next = buf.doc.offsetAt(line, column + 1)
  if next <= here:
    return false
  buf.doc.selectSpan(here, next)
  true

proc folded*(buf: EditBuffer): seq[int] =
  ## Folded logical lines. Held on the MODEL (`EditorState.folded`) rather
  ## than on this object, because a fold is editor state that the collaboration
  ## stream and the GPUI front-end have the same claim on as this pane does.
  if buf.isNil: @[] else: buf.doc.folded

proc `folded=`*(buf: EditBuffer; lines: seq[int]) =
  if not buf.isNil:
    buf.doc.folded = lines

proc followCaret*(buf: EditBuffer; rows: int; margin = 0) =
  ## Scroll the pane so the caret is visible, and no further: `margin` lines
  ## from the window's edges (`EditorSettings.scrollMargin`).
  ##
  ## The pane's own scroll rather than the widget's: see `viewportTop`. A
  ## MINIMAL scroll — the caret entering from the bottom moves the window by
  ## one line, not to the middle — because a jump on every keystroke near an
  ## edge is what makes a terminal editor feel broken.
  ##
  ## The rule is `editing_core.followedViewportTop`, shared with GPUI.
  if buf.isNil:
    return
  buf.viewportTop = followedViewportTop(buf.viewportTop, buf.caretLine, rows,
                                       margin)

# ---------------------------------------------------------------------------
# Keys
# ---------------------------------------------------------------------------

type
  EditKeyOutcome* = enum
    ## What one key did to the buffer.
    ##
    ## THREE ANSWERS AND NOT A `bool`, because "the buffer changed", "the caret
    ## moved" and "this key is not the editor's" are three different things to
    ## a caller: the first marks the file dirty, the second only repaints, and
    ## the third must be handed back to the keymap. A `bool` would have merged
    ## the first two and a caller would have recorded an edit for every arrow
    ## key — which is exactly the input `assessTrace` must not get, because it
    ## would declare a recording stale because somebody scrolled.
    ekIgnored = "ignored"
    ekMoved = "moved"
    ekChanged = "changed"

  EditKeyResult* = object
    ## What one key did, and the named operations it ran — which is how the
    ## runtime learns that a key ASKED for something only the host can do (a
    ## `save`), the way GPUI's edit arm reads it (`edit_arm.applyCanonicalKey`).
    outcome*: EditKeyOutcome
    operations*: seq[string]

proc editingScope*(buf: EditBuffer): EditingScope =
  ## **THE FIVE DIMENSIONS §4.3 NAMES, AS THIS FRONT-END SETS THEM.**
  ##
  ## `pmEdit` and `epEditor` because this function is only reached when the
  ## router has resolved the key in the editor's layer — Edit product mode,
  ## NORMAL input mode, the editor pane focused, a buffer open. Those
  ## four conditions are already-modelled state and the scope is where they
  ## become the resolver's argument rather than a comment at a call site.
  ##
  ## `textEntry = true` IS THE TERMINAL'S EDIT MODE, and it is not a
  ## shortcut. §4.3's text-entry dimension means *"a printable key stands for
  ## itself"*, which is exactly what Edit mode is: `CodeTracer-TUI-Edit-Mode.md`
  ## §1.2 refuses to collapse the product mode into the pane mode, and the
  ## pane's NORMAL/COMMAND/SEARCH are navigation modes over PANES. A
  ## document opened under the Vim or Kakoune model opens in `emNormal` and
  ## `editing_core.initEditingDocument` is what decides that.
  ##
  ## **`textEntry` FOLLOWS THE DOCUMENT'S MODE, and until PLAT-43 it was
  ## `true` unconditionally.** That was right while the product default was
  ## the only model a key could reach — it opens and stays in `emInsert` — and
  ## it made the other two unusable the moment a selector reached them: under
  ## Vim in normal mode `d` `w` typed `dw` into the buffer instead of deleting
  ## a word, because the resolver's text-entry shadow answers a printable key
  ## with itself before the trie is consulted. Measured on the first run of
  ## `test_plat43_keymap_selector.nim`: Vim's `u` inserted a `u`, and all 38 of
  ## PLAT-31's divergent tasks produced identical documents under Vim and
  ## Kakoune. A printable key stands for itself exactly when the document is
  ## in insert mode, whichever model put it there.
  ##
  ## The rule itself is `editing_core.editScopeOf`, shared with GPUI.
  editScopeOf(buf.doc)

proc applyEditKey*(buf: EditBuffer; key: string; nowMs: int64): EditKeyResult =
  ## One canonical key name (`key_names.keyName`'s vocabulary) applied to the
  ## buffer, **through PLAT-31's resolver and PLAT-30's vocabulary**.
  ##
  ## ## PLAT-34 RETIRED THE `case` OVER BEHAVIOURS THAT USED TO BE HERE
  ##
  ## PLAT-30 retired a `case` over KEY NAMES and replaced it with a lookup in
  ## `TuiEditBindings` plus a fourteen-arm `case` over `EditBehaviour` against
  ## an `isonim-tui` `TextAreaWidget`. That left the operation column of the
  ## table a JOIN rather than a call — the ViewModel oracle ran the named
  ## operation, this module ran a widget method, and `DIFF-1` is the axis
  ## PLAT-34 added because nothing executed the edge between them.
  ##
  ## What replaces it is ONE CALL: the session's base keymap's resolver walks
  ## its trie, and the operation that comes out is applied to the model. The
  ## table decides which key does what; there is no second implementation of
  ## what doing it MEANS.
  ##
  ## ## `character` IS GONE FROM THE SIGNATURE, AND THAT IS A REPAIR
  ##
  ## It used to be a second parameter the caller computed with
  ## `keyCharacter(name)` and handed back. Every call site therefore had the
  ## chance to hand back the wrong one — which is CTUI-10's measured defect
  ## (`keyName(" ")` is `"Space"`, and inserting the KEY types five letters
  ## into a user's file) sitting one argument away at every caller forever.
  ## `resolve` asks `key_names.keyCharacter` itself, under the text-entry
  ## dimension, so the answer is derived once from the key rather than passed
  ## alongside it. `Space` still inserts a space and never the word, and the
  ## case that asserts it is unchanged.
  ##
  ## ## `nowMs` IS REQUIRED
  ##
  ## PLAT-32's undo grouping reads elapsed time and PLAT-31 never supplied a
  ## clock, so every keystroke reached the model at time zero and grouping
  ## could not break. The runtime already threads `nowMs` through
  ## `handleToken`; this is the parameter that carries it the last step.
  if buf.isNil:
    return EditKeyResult(outcome: ekIgnored, operations: @[])
  let applied = buf.doc.applyKey(buf.editingScope, key, nowMs)
  let outcome = case applied.outcome
                of eoIgnored: ekIgnored
                of eoMoved: ekMoved
                of eoChanged: ekChanged
  EditKeyResult(outcome: outcome, operations: applied.operations)

# ---------------------------------------------------------------------------
# The session
# ---------------------------------------------------------------------------

proc newEditSession*(model = bkCua;
                     delivery = TerminalLegacyDelivery): EditSession =
  EditSession(buffers: @[], active: NoBuffer, points: @[], editedPaths: @[],
              staleNoticeShown: false, furnished: false, model: model,
              delivery: delivery,
              editorSettings: defaultEditorSettings())

proc selectModel*(s: EditSession; model: BaseKeymap) =
  ## PLAT-43. Make `model` this session's keymap: every OPEN buffer is re-keyed
  ## through `editing_core.switchModel` (text and history kept) and every
  ## buffer opened later opens under it.
  if s.isNil:
    return
  s.model = model
  s.imported = nil
  for buf in s.buffers:
    buf.doc.switchModel(model)

proc adoptDelivery*(s: EditSession; delivery: KeyDelivery) =
  ## PLAT-68: the terminal re-negotiated its key protocol (a late reply to
  ## the start-up round). Every open buffer, and every one opened later,
  ## resolves under the new delivery — a legacy fallback row stops applying
  ## the moment the Kitty protocol is on.
  if s.isNil:
    return
  s.delivery = delivery
  for buf in s.buffers:
    buf.doc.delivery = delivery

proc installImported*(s: EditSession; imported: ImportedKeymap) =
  ## PLAT-36. Put every OPEN buffer, and every buffer opened later, under an
  ## imported Vim configuration — text and history kept, as `selectModel`
  ## keeps them. The session's model becomes `bkVim`, the model the import is
  ## layered on.
  if s.isNil:
    return
  s.model = bkVim
  s.imported = imported
  for buf in s.buffers:
    buf.doc.installImported(imported)

proc applyResolvedIn*(s: EditSession; buf: EditBuffer;
                      res: EditingResolution; nowMs: int64): KeyApplication =
  ## A resolution the ROUTER computed, applied to `buf`'s document
  ## (`editing_core.applyResolved`), with the session's points on its file
  ## CARRIED THROUGH the edit (PLAT-28 §8.2). A breakpoint belongs to the
  ## code on its line, so a line opened above it moves it down, and a
  ## deleted line takes it away — it does not become a breakpoint on
  ## whatever line took its place.
  ##
  ## The points are the SESSION's (§5: they belong to the project), so they
  ## are lent to the buffer's model for exactly one resolution as
  ## `EditorState.trackedLines` — aligned by index, so the answer says which
  ## point went where — and taken back. The mapping is the model's
  ## `mapLinesThrough`, the same rule its own `breakpoints` move by.
  var owned: seq[int] = @[]
  if not s.isNil:
    for i, p in s.points:
      if p.path == buf.path: owned.add i
  buf.doc.state.trackedLines = @[]
  for i in owned:
    buf.doc.state.trackedLines.add s.points[i].line - 1
  result = buf.doc.applyResolved(res, nowMs)
  let moved = buf.doc.state.trackedLines
  buf.doc.state.trackedLines = @[]
  if owned.len == 0 or moved.len != owned.len:
    return
  var kept: seq[SourcePoint] = @[]
  var gone: seq[int] = @[]
  for k, i in owned:
    if moved[k] < 0: gone.add i
    else: s.points[i].line = moved[k] + 1
  for i, p in s.points:
    if i notin gone: kept.add p
  s.points = kept

proc togglePointAt*(s: EditSession; path: string; line: int;
                    kind = sptBreakpoint): bool =
  ## Add a point of `kind` on `path:line`, or remove the one already there.
  ## Returns whether one is there afterwards. The edit-mode half of §4.2's
  ## `F9` / `Space` and §4.3's `:break`: CodeTracer-TUI-Edit-Mode.md §3 —
  ## *"setting a breakpoint while editing is a normal thing to do"* — and with
  ## no engine in an edit session, the point is the SESSION's until a
  ## recording is debugged.
  if s.isNil or path.len == 0 or line <= 0:
    return false
  for i, p in s.points:
    if p.path == path and p.line == line and p.kind == kind:
      s.points.delete(i)
      return false
  s.points.add SourcePoint(path: path, line: line, kind: kind, enabled: true)
  true

proc setPointEnabled*(s: EditSession; path: string; line: int; enabled: bool): bool =
  ## Gesture 8 in Edit mode: the line breakpoint on `path:line` armed or
  ## disarmed; false when the line has none.
  if s.isNil:
    return false
  for p in s.points.mitems:
    if p.path == path and p.line == line and p.kind == sptBreakpoint:
      p.enabled = enabled
      return true

proc toggleInlinePointAt*(s: EditSession; path: string; line, column: int): bool =
  ## `toggle-inline-breakpoint` in Edit mode, where no engine answers yet. The
  ## next session sends the point with its column.
  if s.isNil or path.len == 0 or line <= 0 or column < 2:
    return false
  for i, p in s.points:
    if p.path == path and p.line == line and p.kind == sptBreakpoint:
      s.points.delete(i)
      if p.column == column:
        return false
      break
  s.points.add SourcePoint(path: path, line: line, column: column,
                           kind: sptBreakpoint, enabled: true)
  true

proc activeBuffer*(s: EditSession): EditBuffer =
  if s.isNil or s.active < 0 or s.active >= s.buffers.len: nil
  else: s.buffers[s.active]

proc indexOfPath*(s: EditSession; path: string): int =
  result = NoBuffer
  if s.isNil:
    return
  for i, b in s.buffers:
    if b.path == path:
      return i

proc activateBuffer*(s: EditSession; index: int) =
  ## Make buffer `index` the active one, and remember it was shown (`shown`).
  ## Out of range does nothing.
  if s.isNil or index < 0 or index >= s.buffers.len:
    return
  s.active = index
  let path = s.buffers[index].path
  let at = s.shown.find(path)
  if at >= 0:
    s.shown.delete(at)
  s.shown.add path

# ---------------------------------------------------------------------------
# codetracer#841: the File menu's five file items, over the open buffers.
#
# The desktop's *Close Current File*, *Reopen File*, *Next File*, *Previous
# File* and *Switch File* act on its editor's tabs (`closeActiveTab`,
# `reopenLastTab`, `switchTab(±1)`, `switchTabHistory`). The terminal's open
# documents are this session's buffers, so the same five act on them. Each
# operation here is pure over the session; the runtime decides when they apply
# (Edit mode) and reads the file a reopen needs.
# ---------------------------------------------------------------------------

proc stepBuffer*(s: EditSession; delta: int): bool =
  ## *Next File* (`1`) / *Previous File* (`-1`): the neighbouring buffer,
  ## wrapping, as the desktop's `switchTab` wraps. False when there is no
  ## other buffer to step to.
  if s.isNil or s.buffers.len < 2:
    return false
  let start = max(0, s.active)
  s.activateBuffer(((start + delta) mod s.buffers.len + s.buffers.len) mod
                   s.buffers.len)
  true

proc previouslyShownBuffer*(s: EditSession): int =
  ## *Switch File*'s target: the most recently shown buffer other than the
  ## active one that is still open, or `NoBuffer`. Choosing it makes it the
  ## most recent, so a second *Switch File* goes back — the quick toggle
  ## between the two files last worked on.
  if s.isNil:
    return NoBuffer
  let current = if s.activeBuffer().isNil: "" else: s.activeBuffer().path
  for i in countdown(s.shown.high, 0):
    if s.shown[i] != current:
      let at = s.indexOfPath(s.shown[i])
      if at >= 0:
        return at
  NoBuffer

proc closeActiveBuffer*(s: EditSession): string =
  ## *Close Current File*: remove the active buffer and remember its path for
  ## *Reopen File*; the buffer that took its place becomes active. Answers
  ## the closed path, or "" when no buffer is open. The caller refuses a
  ## buffer with unsaved changes first — closing one would discard them.
  let buf = s.activeBuffer()
  if buf.isNil:
    return ""
  let at = s.active
  result = buf.path
  # The core keeps the last documents' derivations for a switch back; a
  # closed buffer's would stay alive until others pushed it out.
  buf.doc.releaseDocument()
  s.buffers.delete(at)
  let gone = s.shown.find(result)
  if gone >= 0:
    s.shown.delete(gone)
  let wasClosed = s.closed.find(result)
  if wasClosed >= 0:
    s.closed.delete(wasClosed)
  s.closed.add result
  if s.buffers.len == 0:
    s.active = NoBuffer
  else:
    s.activateBuffer(min(at, s.buffers.high))

proc reopenCandidate*(s: EditSession): string =
  ## *Reopen File*'s target: the most recently closed path that is not open
  ## again, or "". A read-only virtual document (a CI log, `virtualPaths`)
  ## is never one: it has no file to read, and the desktop's Reopen
  ## (`renderer.reopenLastTab`) reopens closed editor tabs only, never a CI
  ## log tab. It is reopened from the CI pane.
  if s.isNil:
    return ""
  for i in countdown(s.closed.high, 0):
    if s.indexOfPath(s.closed[i]) < 0 and s.closed[i] notin s.virtualPaths:
      return s.closed[i]
  ""

proc reconfigure*(s: EditSession) =
  ## `editorSettings` changed: every open buffer takes it again (a new tab
  ## size re-measures each document).
  if s.isNil: return
  for b in s.buffers:
    s.editorSettings.configureDocument(b.doc)

proc openFile*(s: EditSession; path, text: string; viewportHeight = 20): int =
  ## Open `path`, or activate it if it is already open.
  ##
  ## AN ALREADY-OPEN FILE IS NOT RELOADED. Mode-Transitions.md §5: *"Reopening
  ## the file is not the same as never having closed it"*, and a re-open that
  ## replaced the text would silently discard an unsaved buffer — the one thing
  ## §5 calls data loss by name.
  if s.isNil:
    return NoBuffer
  let existing = s.indexOfPath(path)
  if existing >= 0:
    s.activateBuffer(existing)
    return existing
  s.buffers.add newEditBuffer(path, text, viewportHeight, s.model, s.delivery)
  s.editorSettings.configureDocument(s.buffers[^1].doc)
  inc s.nextSerial
  s.buffers[^1].serial = s.nextSerial
  if not s.imported.isNil:
    s.buffers[^1].doc.installImported(s.imported)
  s.activateBuffer(s.buffers.high)
  s.active

proc replaceVirtualText(s: EditSession; buf: EditBuffer; text: string) =
  ## `buf`'s document replaced by one over `text`, as `openFile` makes one:
  ## configured, under the imported keymap if any, and read-only. The old
  ## document's derivations are released, so the core's memo of derived
  ## documents does not fill with superseded logs. The caret and selection
  ## stay where they were, clamped to the new text; the viewport is the
  ## buffer's and is kept.
  let sel = buf.doc.state.selection.mainRange
  let rows = buf.doc.viewportRows
  buf.doc.releaseDocument()
  buf.doc = initEditingDocument(buf.path, text, s.model,
                                viewportRows = rows, delivery = s.delivery)
  s.editorSettings.configureDocument(buf.doc)
  if not s.imported.isNil:
    buf.doc.installImported(s.imported)
  buf.doc.setReadOnly(true)
  buf.doc.selectSpan(sel.anchor, sel.head)
  buf.loadedText = text
  buf.recordedText = text
  buf.readOnly = true

proc openVirtualReadOnly*(s: EditSession; uri, text: string;
                          viewportHeight = 20): int =
  ## Open or update a read-only virtual file (e.g. `ct-ci://run/<id>/log`) in
  ## the TUI main editor pane, and activate it. Never marked dirty and never
  ## written to disk.
  ##
  ## READ-ONLY IS THE DOCUMENT'S FILTER AND THE BUFFER'S FLAG: the filter
  ## refuses edits (`applyKey` reads the document's filters), and the flag
  ## keeps `editor.toggle-read-only` from taking the filter off, and keeps
  ## writes and reloads away from a path that is no file.
  if s.isNil:
    return NoBuffer
  if uri notin s.virtualPaths:
    s.virtualPaths.add uri
  let existing = s.indexOfPath(uri)
  if existing >= 0:
    if s.buffers[existing].loadedText != text or
       not s.buffers[existing].doc.isReadOnly:
      s.replaceVirtualText(s.buffers[existing], text)
    s.activateBuffer(existing)
    return existing
  let idx = s.openFile(uri, text, viewportHeight)
  if idx >= 0 and idx < s.buffers.len:
    s.buffers[idx].doc.setReadOnly(true)
    s.buffers[idx].readOnly = true
  idx

proc refreshVirtualReadOnly*(s: EditSession; uri, text: string): bool =
  ## Re-fill an already-open read-only virtual file with `text` WITHOUT
  ## activating it: the CI log's lines arrive after its tab was opened, as
  ## the desktop's tab is re-filled (`CiPanelVM.refreshOpenLogTabs`). False
  ## when `uri` is not open as a read-only buffer (nothing is opened that the
  ## reader did not ask for) or its text is already `text`.
  if s.isNil:
    return false
  let at = s.indexOfPath(uri)
  if at < 0 or not s.buffers[at].readOnly or s.buffers[at].loadedText == text:
    return false
  s.replaceVirtualText(s.buffers[at], text)
  true

proc recordEdit*(s: EditSession; path: string) =
  ## Note that `path`'s text changed. Idempotent, and ORDER-PRESERVING so the
  ## notice names files in the order the user touched them.
  if s.isNil or path.len == 0:
    return
  if path notin s.editedPaths:
    s.editedPaths.add path

proc refreshEditedPaths*(s: EditSession) =
  ## Re-derive `editedPaths` from the buffers' actual contents.
  ##
  ## THE UNDO CASE IS WHY THIS EXISTS. `recordEdit` is called when a keystroke
  ## changes a buffer, but `Ctrl+z` back to the opened bytes leaves the file
  ## identical to the recording's — and a staleness notice for a file the user
  ## restored is a notice about nothing.
  ##
  ## **IT READS `outrunsRecording`, NOT `isDirty`**, and the difference is the
  ## whole of PLAT-16's F2. `isDirty` means *"differs from disk"*; this needs
  ## *"differs from what the recording saw"*, and reading the first as the
  ## second made `:w` SILENCE the notice — §5a's dangerous event read as the
  ## benign one. The `[+]` marker keeps `isDirty`, because the marker really is
  ## about unsaved work; the two predicates now disagree on purpose, in exactly
  ## the saved-but-edited case, and `test_edit_mode_source.nim` asserts the
  ## NOTICE rather than this list.
  if s.isNil:
    return
  var kept: seq[string] = @[]
  for path in s.editedPaths:
    let idx = s.indexOfPath(path)
    if idx >= 0 and s.buffers[idx].outrunsRecording:
      kept.add path
  s.editedPaths = kept

proc noticeForSwitchToDebug*(s: EditSession; hasTrace: bool): string =
  ## The stale-trace sentence, or "" — and **at most once per session**.
  ##
  ## §2.1 consequence 3: *"must be told, once, plainly."* The once is
  ## `staleNoticeShown`, and it is here rather than in the core because "have I
  ## already said this" is a property of a running session and
  ## `viewmodels/product_mode.nim` is a pure function of its arguments.
  ##
  ## The flag is set only when something was actually said, so a switch made
  ## before any edit does not consume the one notice the user gets.
  if s.isNil:
    return ""
  s.refreshEditedPaths()
  let switch = switchProductMode(pmEdit, pmDebug, hasTrace, s.editedPaths)
  if switch.notice.len == 0 or s.staleNoticeShown:
    return ""
  s.staleNoticeShown = true
  switch.notice

# ---------------------------------------------------------------------------
# §5 — the preservation witness
# ---------------------------------------------------------------------------

proc preservedValue*(s: EditSession; concern: PreservedConcern): string =
  ## A canonical rendering of everything `concern` covers, for comparison
  ## across a transition.
  ##
  ## ## WHY A STRING RATHER THAN SIX TYPED ACCESSORS
  ##
  ## Because the OTHER end of the comparison is a document. The suite parses
  ## `Mode-Transitions.md` §5 at run time, slugs each row, and walks the
  ## resulting set — so it needs to ask this session about a concern it
  ## discovered rather than about one it named, and that is a lookup by enum
  ## value. A typed accessor per concern could not be reached from a loop over
  ## parsed slugs without a second table mapping one to the other, which is the
  ## transcription the run-time oracle exists to avoid.
  ##
  ## Every rendering is TOTAL over what the concern covers — every buffer, not
  ## the active one. §5: *"Editor state is captured … for every file, not only
  ## the active one. … the failure is invisible for the active file if that
  ## file happens to be re-opened at the top."*
  if s.isNil:
    return ""
  case concern
  of pcOpenTabs:
    var parts: seq[string] = @[]
    for b in s.buffers:
      parts.add b.path
    "active=" & $s.active & " [" & parts.join("|") & "]"
  of pcUnsavedBuffers:
    var parts: seq[string] = @[]
    for b in s.buffers:
      parts.add b.path & "=" & (if b.isDirty: "dirty:" else: "clean:") & b.text
    parts.join("\x1f")
  of pcCaretAndSelection:
    # **READ OFF THE MODEL'S SELECTION, WHICH IS MORE THAN THE WIDGET COULD
    # SAY.** The widget carried one caret and one anchor; `EditorSelection`
    # carries N ranges with a primary index, so a multi-cursor edit survives a
    # mode switch or it does not, and this witness is what can tell. Rendered
    # as `anchor-head` per range, primary first in the count, because §5's
    # comparison is a string equality and a shape that dropped the extra
    # ranges would call two different selections preserved.
    var parts: seq[string] = @[]
    for b in s.buffers:
      let sel = b.doc.state.selection
      var ranges: seq[string] = @[]
      for i in 0 ..< sel.rangeCount:
        ranges.add $sel[i].anchor & "-" & $sel[i].head
      parts.add b.path & "@" & $sel.primaryIndex & ":" & ranges.join(",")
    parts.join("|")
  of pcScrollPosition:
    var parts: seq[string] = @[]
    for b in s.buffers:
      parts.add b.path & "@" & $b.viewportTop
    parts.join("|")
  of pcFoldState:
    var parts: seq[string] = @[]
    for b in s.buffers:
      var folds = b.folded
      folds.sort()
      parts.add b.path & "@" & folds.join(",")
    parts.join("|")
  of pcBreakpoints:
    var parts: seq[string] = @[]
    for p in s.points:
      parts.add p.path & ":" & $p.line & ":" & $p.kind & ":" & $p.enabled
    parts.sort()
    parts.join("|")

proc preservationWitness*(s: EditSession): seq[(string, string)] =
  ## Every concern and its value, in declaration order. What a test snapshots
  ## before a transition and compares after.
  result = @[]
  for c in PreservedConcern:
    result.add ($c, preservedValue(s, c))

# ---------------------------------------------------------------------------
# The pane model
# ---------------------------------------------------------------------------

proc marksForFile*(points: openArray[SourcePoint];
                   path: string): seq[(int, GutterMark)] =
  ## The gutter marks on `path`.
  ##
  ## `source_binding.marksForFile`'s answer — one mark per line, by the
  ## shared ranking `editor_rows.markFor`. It is a second call site of one
  ## rule rather than a second rule: this overload
  ## exists only because `source_binding`'s is not visible through this
  ## module's re-exports under the same name without ambiguity, and it
  ## delegates.
  source_binding.marksForFile(points, path)

proc windowOf(text: string; first, count: int): (seq[string], int) =
  ## Lines `first ..< first + count` (1-based) of `text`, and how many lines
  ## it has, in ONE pass that allocates only the lines it returns — the
  ## `'\n'` convention `text_store` counts by, so a trailing newline is a
  ## final empty line.
  var lines: seq[string] = @[]
  var line = 1
  var start = 0
  for i, ch in text:
    if ch == '\n':
      if line >= first and line < first + count:
        lines.add text[start ..< i]
      inc line
      start = i + 1
  if line >= first and line < first + count:
    lines.add text[start .. ^1]
  (lines, line)

proc editPaneModelFor*(s: EditSession; buf: EditBuffer): EditPaneModel =
  ## The pane's model for the CURRENT frame.
  ##
  ## `sourceStatement` comes from the CORE — `sourceStatementFor(pmEdit)` —
  ## and is not spelled here. §2's Requirement is that the pane states which
  ## mode's source it shows always, and "always" is only checkable if there is
  ## one sentence rather than one per front-end.
  if buf.isNil:
    return initEditPaneModel(sourceStatement = sourceStatementFor(pmEdit))
  # THE WINDOW, NOT THE FILE — see `EditPaneModel.lines` for the 65 ms this
  # used to cost a 24,000-line buffer on every frame.
  let rows = buf.doc.viewportRows + HighlightWindowSlack
  let (window, total) = windowOf(buf.text, max(1, buf.viewportTop), rows)
  result = initEditPaneModel(
    path = buf.path,
    sourceStatement = sourceStatementFor(pmEdit),
    lines = window,
    viewportTop = buf.viewportTop,
    caretLine = buf.caretLine,
    caretColumn = buf.caretColumn,
    selectionActive = buf.doc.hasSelection,
    dirty = buf.isDirty,
    marks = (if s.isNil: @[] else: marksForFile(s.points, buf.path)),
    language = "")
  result.linesFrom = max(1, buf.viewportTop)
  result.totalLines = total
  # PLAT-29: the spans come from the producer's last answer, never from a
  # parse here. A screen and a margin of them, so a pane taller than the
  # buffer's own viewport still has spans for every row it draws.
  result.spans = buf.highlights.spansForWindow(buf.doc, buf.viewportTop, rows)
  result.spansFrom = buf.viewportTop
  result.spansProvided = true
  result.hview = buf.hview
  result.caretViewColumn = buf.doc.caretViewColumn
  # The document's column policy: the tab stops the pane draws the text at,
  # which are the columns `caretViewColumn` and the selection cells use.
  result.wrapPolicy = buf.doc.settings.policy
  # The editor's display options (`editor_display`), from the session's
  # settings: line numbers, rendered whitespace, the matching brackets and
  # the occurrences of the word at the caret.
  let es = if s.isNil: defaultEditorSettings() else: s.editorSettings
  result.lineNumbers = es.lineNumbers
  result.renderWhitespace = es.renderWhitespace
  result.bracketCells = buf.doc.bracketCellsOf(es.matchBrackets)
  result.occurrences = buf.doc.occurrenceCellsOf(es.occurrencesHighlight,
                                                 max(1, buf.viewportTop), rows)
  # The caret's shape, as vim draws it: a block while typing would replace
  # (overwrite mode) or while keys are commands (a modal keymap's normal
  # mode), a bar while typing inserts.
  result.caretBlock = (not s.isNil and s.overwrite) or
                      not buf.editingScope.textEntry
