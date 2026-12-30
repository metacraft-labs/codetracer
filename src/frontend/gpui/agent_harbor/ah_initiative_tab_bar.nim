## gpui/agent_harbor/ah_initiative_tab_bar.nim — CTF-P1b. The GPUI view of
## CodeTracer's tab bar with Agent Harbor initiatives as tabs, over
## `InitiativeTabStripVM` (nim-agents-isonim-viewmodels).
##
## The web prototype is `viewmodel/views/isonim_agent_harbor_initiative_tabs_view.nim`.
## Left to right, as there: one tab per initiative (progress pie and name;
## the active one with the recording switcher's numbered buttons), a tab per
## open session of no initiative, the `+N` chip and "+"; then, at the bar's
## end, the sessions started elsewhere (a count badge and its label, the
## badge alone when compact) and Previous / Next with the inbox position and
## the auto-switch toggle. A stacked bar puts that group on a line of its
## own. The hovered initiative's progress popup drops from its tab; the
## overflow and elsewhere menus drop from the bar.
##
## Which tabs fit, which recordings show, what the popup and the menus hold,
## and every word on the bar are the viewmodel's; the recording buttons'
## state suffixes are the web switcher's (`agent_harbor_words.stateSuffix`).


import std/[math, options, strutils]

import ../../../common/pointer_shape
import isonim/core/[signals, computation]
import nim_agents_isonim_viewmodels/agent_harbor/initiative_tabs_vm
from nim_agents_isonim_viewmodels/agent_harbor/tab_layout import nil
from ../../viewmodel/views/agent_harbor_words import stateSuffix, HiddenSeverity,
  hiddenRecordings, hiddenBarTabs, chipTitle, popupPie

import ./ah_theme
import ./ah_pie
import ./ah_session_views
import ./ah_initiative_panels

export initiative_tabs_vm, ah_theme

const
  TabPadPx = 10
  TabInnerGapPx = 6
  TabTitlePx = BodyLargePx    ## the bar's 1rem, as the session strip's
  TabMinPx = 128              ## every initiative tab's `min-width: 8rem`
  TitleMinPx = 80             ## its title's `min-width: 5rem`
  CompactTitleMinPx = 40      ## 2.5rem on a compact bar
  CompactRecordingsMarginPx = 4 ## `.ah-bar-compact .ah-tab-recordings` margin-left
  InactiveTabMaxPx = 256      ## an inactive tab's `max-width: 16rem`
  InitiativeTabMaxPx = 384    ## the active one's (24rem): it holds its recordings
  RecordingButtonGapPx* = 2
  PopupWidthPx = 384          ## `.ah-initiative-popup`: 24rem, at most 80vw
  ElsewhereMenuPx = 608       ## `.ah-elsewhere-menu`: 38rem, at most 100vw - 1rem
  BarRowGapPx = 4             ## a stacked bar's row gap (`.ah-bar-stacked`,
                              ## `row-gap: 0.25rem`): what an empty second line
                              ## keeps. Between two tabs is `TabGapPx` (below).
  BarChipGapPx = 8            ## the bar's `+N` chip: 6px margin, "+" 2px more
  AddMarginPx = 2             ## "+" (`.ah-initiative-tab-bar .session-tab-add`):
                              ## margin-left 0.125rem, after a tab as after the chip
  InboxStepPx = 25
  InboxPositionPx = 72        ## `.ah-inbox-position` min-width: 4.5rem
  InboxPositionPadPx = 4      ## and its `padding: 0 0.25rem`, inside that minimum
  ControlsGapPx = 4           ## `.ah-bar-controls` gap: 0.25rem
  ElsewhereMarginPx = 4       ## `.ah-elsewhere` margin-right: 0.25rem

const EllipsisUnits = 672.0
  ## Space Grotesk Regular's advance for "…" (U+2026), in units of its
  ## 1000-unit em (`hmtx`, read from SpaceGrotesk-Regular.otf with fontTools
  ## on 2026-11-10). `design_font_metrics` holds printable ASCII and budgets
  ## any other rune as an M (864); a loading button's `2 …` is set from the
  ## face's own glyph. (The failed button's "✕" is not in the face: the
  ## browser sets a fallback glyph 10.07px wide at 12px, and the M's 10.37px
  ## stands for it.)

proc setPx(words: float): float =
  ## The box GPUI sets a run of text in: its width rounded UP to a whole pixel
  ## (gpui measures a text element as its shaped line's width, `.ceil()`ed:
  ## `gpui-pre` 0.3.5 `elements/text.rs`). A browser gives the same words their
  ## exact width, so each run of text in a GPUI row is up to a pixel wider
  ## than the web's (`tabSetOverhead`).
  ceil(words)

proc recordingButtonWords(rb: RecordingButton): float =
  ## Its number in tabular figures and its state suffix (`.ah-rec-button`).
  let label = $rb.number & stateSuffix(rb.state)
  result = textWidth(label, CaptionPx, tabular = true)
  if Ellipsis in label:
    result += float(CaptionPx) * EllipsisUnits / 1000.0 - textWidth("M", CaptionPx)

proc recordingButtonWidth(rb: RecordingButton): float =
  ## Its words 4px in on each side inside its 1px outline (the box is
  ## border-box sized, as the web's is), at least 18px.
  max(18.0, 8.0 + 2.0 + recordingButtonWords(rb))

proc titleMinPx(vm: InitiativeTabStripVM): int =
  ## The narrowest an initiative tab's title gets: `min-width: 5rem`, and
  ## `2.5rem` on a compact bar (`.ah-initiative-tab-bar .session-tab-label`,
  ## `.ah-bar-compact`). The 4.5rem this used to follow is a rule the
  ## stylesheet's indentation had nested where it matches nothing, so the
  ## browser never applied it.
  if vm.compact: CompactTitleMinPx else: TitleMinPx

proc recordingsMarginPx(vm: InitiativeTabStripVM): int =
  ## `.ah-bar-compact .ah-tab-recordings`: 0.25rem more before the recording
  ## buttons on a compact bar.
  if vm.compact: CompactRecordingsMarginPx else: 0

proc recordingsWidth(vm: InitiativeTabStripVM; buttons: RecordingButtons): float =
  ## The switcher after the name: the tab's 6px gap (and a compact bar's
  ## margin), the buttons 2px apart (`.ah-rec-switch`: a gap BETWEEN items,
  ## so one fewer than the buttons unless `+N` follows them), and `+N`.
  if buttons.buttons.len == 0: return 0.0
  result = float(TabInnerGapPx + recordingsMarginPx(vm))
  for rb in buttons.buttons: result += recordingButtonWidth(rb)
  result += float(RecordingButtonGapPx * (buttons.buttons.len - 1))
  # `.ah-rec-more`: 4px in on each side, no outline, 2px after the last button.
  if buttons.hidden > 0:
    result += float(RecordingButtonGapPx) + textWidth("+" & $buttons.hidden, CaptionPx) + 8.0
    # The mark and its 4px gap when what it hides failed or is missing.
    if hiddenRecordings(buttons.hiddenStates).severity != hsNone:
      result += float(MarkPx + 4)

proc initiativeTabContent(vm: InitiativeTabStripVM; tab: StripTab): float =
  ## Its content's width, unclamped and unrounded: what a browser takes as
  ## its flex base size (its max-content), and so what it shrinks in
  ## proportion to. Its words are measured KERNED (`textWidth`), as the
  ## browser and GPUI set them: the unkerned, rounded `textPx` made every
  ## tab one to three pixels wider than the web's, and a bar of four tabs
  ## put "+" 5px right of the web's.
  result = float(2 * TabPadPx + PieTabPx + TabInnerGapPx) + textWidth(tab.title, TabTitlePx)
  if tab.kind == stkInitiative:
    if tab.active: result += recordingsWidth(vm, vm.recordingButtonsOf(tab.id))
  elif tab.session.originShort.len > 0:
    result += float(TabInnerGapPx) + textWidth(tab.session.originShort, CaptionPx)

proc tabSetOverhead(vm: InitiativeTabStripVM; tab: StripTab): float =
  ## How much wider than the browser's GPUI sets a tab's runs of text: each
  ## run's whole-pixel box (`setPx`) less its exact width, over the title
  ## or the origin, and the active tab's recording buttons and `+N`.
  ## `drawBarTab` takes it out of the tab's right padding, so the tab keeps
  ## the web's width (and every place after it the web's place) while its
  ## title keeps the room GPUI sets its words in. Without it the title lost
  ## the difference and GPUI cut it ("Telemetry upload retri…": 188px for
  ## words that take 188.3) where
  ## the browser drew it whole.
  proc over(words: float): float = setPx(words) - words
  result = over(textWidth(tab.title, TabTitlePx))
  if tab.kind == stkInitiative:
    if tab.active:
      let buttons = vm.recordingButtonsOf(tab.id)
      for rb in buttons.buttons:
        # Its box, at least 18px: its words and 10px, set in GPUI.
        let words = recordingButtonWords(rb)
        result += max(18.0, 10.0 + setPx(words)) - max(18.0, 10.0 + words)
      if buttons.hidden > 0: result += over(textWidth("+" & $buttons.hidden, CaptionPx))
  elif tab.session.originShort.len > 0:
    result += over(textWidth(tab.session.originShort, CaptionPx))

proc pxOf(v: float): string =
  ## A length in CSS pixels, to a hundredth.
  formatFloat(v, ffDecimal, 2) & "px"

proc tabMinPx(vm: InitiativeTabStripVM; tab: StripTab): float =
  ## The least width a tab is held to: `min-width: 8rem`, except a stacked
  ## bar's active initiative tab, which gives way first (`.ah-bar-stacked
  ## .session-tab.ah-initiative-tab.active`: `min-width: 0`; an active
  ## session tab has no `ah-initiative-tab` class and keeps 8rem). With its
  ## `n/m` gone, a short active initiative tab's content can be narrower
  ## than 8rem, and the browser then lays it out at its content.
  if vm.stacked and tab.active and tab.kind == stkInitiative: 0.0
  else: float(TabMinPx)

proc initiativeTabWidth*(vm: InitiativeTabStripVM; tab: StripTab; barPx = 0): float =
  ## Its content, from 8rem to 16rem (the active one to 24rem; a stacked
  ## bar's active one from nothing, `tabMinPx`).
  let w = initiativeTabContent(vm, tab)
  # A stacked bar's active tab leaves its line room for the chip and "+"
  # (`max-width: calc(100% - 88px)`).
  let activeMax = if vm.stacked and barPx > 0: min(InitiativeTabMaxPx, barPx - 88)
                  else: InitiativeTabMaxPx
  let lo = tabMinPx(vm, tab)
  clamp(w, lo, if tab.active: max(lo, float(activeMax)) else: float(InactiveTabMaxPx))

proc barTabPlaces*(vm: InitiativeTabStripVM; tabs: seq[StripTab]; visible: seq[int];
                   widthPx: int; budgetPx: float): seq[tuple[x, w: int; lostPx: float]] =
  ## Where the bar draws each visible tab, in whole pixels from the bar's
  ## left edge, given `budgetPx` for the tabs and their gaps: the one place
  ## the drawn tabs, the progress popup and the `+N` menu all read.
  ##
  ## The row is resolved as the web bar's `flex: 0 1 auto` tabs are (CSS
  ## Flexbox §9.7, `fitExactWidths`), in fractions of a pixel: each tab's
  ## flex base size its content (`initiativeTabContent`), held between its
  ## `min-width` (`tabMinPx`: an explicit minimum, so the browser does not
  ## take the content's) and its `max-width` (`initiativeTabWidth`). Its
  ## edges are then snapped from the running total (`snapRow`), so the
  ## bar does not lose a tab's fraction per tab. `lostPx` is how much
  ## narrower than its exact width the snap draws a tab (under half a pixel
  ## either way; negative when it is drawn wider), which `drawBarTab` gives
  ## back to its title.
  var bases, lo, hi: seq[float]
  for i in visible:
    bases.add initiativeTabContent(vm, tabs[i])
    lo.add tabMinPx(vm, tabs[i])
    hi.add initiativeTabWidth(vm, tabs[i], widthPx - 8)
  let exact = fitExactWidths(bases, lo, hi, budgetPx, float(tab_layout.TabGapPx))
  for k, place in snapRow(exact, tab_layout.TabGapPx):
    result.add (x: place.x, w: place.w, lostPx: exact[k] - float(place.w))

const RingMarginPx* = 4
  ## A ringed button's margin either side: with the buttons' 2px gap its
  ## ring (3px out) stays 3px clear of its neighbours, its own 1px gap and
  ## 2px ring (the web's `.ah-rec-ringed` margin, 0.25rem; P2c study D81).

proc ringInk*(p: AhPalette): string =
  ## The ring's ink, the web's `by-mode(colors-brand-400, colors-brand-700)`:
  ## the ring is the only mark of its state, so it holds 3:1 (WCAG 2.2
  ## SC 1.4.11) against the active tab's fill it sits on as well as its halo.
  ## The action border (brand/500) does not: 2.5:1 on Dark's fill, 2.8:1 on
  ## Light's halo. The palette has neither step as a role; `actionRingInk`
  ## names them as the brand layer's indigo/400 and indigo/700.
  p.actionRingInk

proc recordingRing(r: GpuiRenderer; p: AhPalette): GpuiElement =
  ## The ring a correlation marker puts around a recording button, drawn
  ## over the button as the web's `.ah-rec-ringed` outline (P2c study D81,
  ## manager note 239): 2px in `ringInk`, 1px clear of the button's own
  ## outline, the tab's fill between; no halo in either theme. An absolute
  ## child is placed from the button's padding edge, inside its 1px border,
  ## so the ring's outer edge is 4px out from there: 3px out from the
  ## button's outer edge, its 2px ring, then 1px of the tab's fill.
  result = r.createElement("div")
  r.styles(result, [("position", "absolute"), ("left", "-4px"), ("top", "-4px"),
                    ("right", "-4px"), ("bottom", "-4px"), ("rounded", "7px"),
                    ("border-width", "2px"), ("border-color", ringInk(p))])
  r.tag(result, "recording-ring", "true")
  r.tag(result, "recording-ring-width", "2")

proc drawRecordingButton*(r: GpuiRenderer; p: AhPalette; vm: InitiativeTabStripVM;
                          initiativeId: string; rb: RecordingButton;
                          onSelect: proc(id: string) = nil): GpuiElement =
  ## A numbered button. A press selects the recording in `vm`'s initiative,
  ## or, given `onSelect` (a multi-process recording's process switcher,
  ## `ah_process_switcher`), reports its id there. A ringed one carries the
  ## ring (`recordingRing`).
  let id = rb.id
  result = r.box(pairs = [("height", "18px"), ("min-width", "18px"), ("items", "center"),
                          ("justify", "center"), ("padding-left", "4px"),
                          ("padding-right", "4px"), ("rounded", "4px"),
                          ("flex-shrink", "0"), ("cursor", cursorOf(hkControl))])
  r.tag(result, "recording", $rb.number)
  r.tag(result, "recording-state", $rb.state)
  r.tag(result, "recording-active", $rb.active)
  r.tag(result, "recording-label", $rb.number & stateSuffix(rb.state))
  r.tag(result, "tooltip", rb.tooltip)
  # Every recording button is outlined (`.ah-rec-button`, 1px in the
  # primary border role); loading dashes it, a failed one is outlined in
  # the error role (Light: its text colour), a missing one in the warning
  # icon role; the active one is filled with the action role
  # (`by-mode(surface-action-primary, border-action)`) in on-action text.
  var colour = p.textLabel
  var border = p.borderPrimary
  case rb.state
  of rsReady: discard
  of rsLoading:
    border = if p.mode == dmDark: p.textCaption else: p.textLabel
    r.setStyle(result, "border-style", "dashed")
  of rsFailed:
    colour = p.textError
    border = if p.mode == dmDark: p.borderError else: p.textError
  of rsMissing:
    colour = p.textWarning
    border = p.iconWarning
  if rb.active:
    let fill = if p.mode == dmDark: p.action else: p.borderAction
    r.setStyle(result, "background", fill)
    if rb.state != rsLoading: border = fill
    colour = p.onAction
  r.styles(result, [("border-width", "1px"), ("border-color", border)])
  r.appendChild(result, r.text($rb.number & stateSuffix(rb.state), CaptionPx, colour,
                               shrink = false, tabular = true))
  if rb.ringed:
    r.setStyle(result, "position", "relative")
    # Its ring 3px clear of its neighbours, as the web's `.ah-rec-ringed`.
    r.styles(result, [("margin-left", $RingMarginPx & "px"),
                      ("margin-right", $RingMarginPx & "px")])
    r.tag(result, "recording-ringed", "true")
    r.appendChild(result, r.recordingRing(p))
  let target = vm
  let select = onSelect
  r.addEventListener(result, "click", proc() =
    if select != nil: select(id)
    else: discard target.selectRecording(initiativeId, id))

proc drawRecordingsMore*(r: GpuiRenderer; p: AhPalette; buttons: RecordingButtons;
                         noun = "recording"; nouns = "recordings"): GpuiElement =
  ## The recordings that did not fit: a count in a recording button's
  ## outline (`.ah-rec-more`: the label role, outlined `by-mode(border-primary,
  ## text-primary-caption)` so it shows on the active tab's fill in Light
  ## too). The web draws that outline as an inset shadow, inside its 4px
  ## padding; a GPUI border takes room, so the padding is 3px and the box is
  ## the web's width. It takes the most severe state of what it hides: a
  ## failed recording gives it the failure mark and the error colour, a
  ## missing one the warning mark (`.ah-rec-more.ah-att-*`). When it hides
  ## the ringed recording it carries the ring.
  let h = hiddenRecordings(buttons.hiddenStates)
  let moreBorder = if p.mode == dmDark: p.borderPrimary else: p.textCaption
  result = r.box(pairs = [("height", "18px"), ("items", "center"),
                          ("gap", "4px"),
                          ("padding-left", "3px"), ("padding-right", "3px"),
                          ("rounded", "4px"), ("border-width", "1px"),
                          ("border-color", moreBorder), ("flex-shrink", "0")])
  case h.severity
  of hsFailed: r.appendChild(result, r.mark(p.markOf(saFailed)))
  of hsNeedsInput: r.appendChild(result, r.mark(p.markOf(saNeedsInput)))
  of hsNone: discard
  let ink = if h.severity == hsFailed: p.textError else: p.textLabel
  let words = r.text("+" & $buttons.hidden, CaptionPx, ink, shrink = false)
  r.tag(words, "ink", ink)
  r.appendChild(result, words)
  r.tag(result, "recordings-hidden", $buttons.hidden)
  r.tag(result, "recordings-hidden-severity", $h.severity)
  r.tag(result, "tooltip", chipTitle(h, noun, nouns))
  if buttons.hiddenRinged:
    r.setStyle(result, "position", "relative")
    # Its ring 3px clear of its neighbours, as the web's `.ah-rec-ringed`.
    r.styles(result, [("margin-left", $RingMarginPx & "px"),
                      ("margin-right", $RingMarginPx & "px")])
    r.tag(result, "recordings-hidden-ringed", "true")
    # The ringed control, as a ringed button is: the web's `.ah-rec-ringed`
    # is on `.ah-rec-more` too, so the layout record's `ps-ringed` region
    # (`agent-harbor-regions.json`) is the chip here. Without it the region
    # was "drawn only on web" for `process-switcher-many-ringed`.
    r.tag(result, "recording-ringed", "true")
    r.appendChild(result, r.recordingRing(p))

proc rightPadPx(vm: InitiativeTabStripVM; tab: StripTab; lostPx: float): int =
  ## A bar tab's right padding: its 10px less GPUI's whole-pixel text boxes'
  ## overhead (`tabSetOverhead`) and less what snapping its edges took off
  ## its exact width (`barTabPlaces`' `lostPx`), so the title keeps the room
  ## GPUI sets its words in. Rounded DOWN: gpui rounds a fractional padding
  ## to the nearest pixel itself, which could take the title's last fraction
  ## back (a title whole on the web was cut, `auto-switch` at laptop size).
  int(floor(max(0.0, float(TabPadPx) - tabSetOverhead(vm, tab) - max(0.0, lostPx)) + 1e-9))

proc drawBarTab(r: GpuiRenderer; p: AhPalette; vm: InitiativeTabStripVM;
                tab: StripTab; widthPx: int; lostPx = 0.0): GpuiElement =
  let key = if tab.kind == stkInitiative: initiativeKey(tab.id) else: sessionKey(tab.id)
  let id = tab.id
  # Exactly `widthPx`, which `barTabPlaces` resolved as the web bar's
  # `flex: 0 1 auto` does and snapped from the row's running total; GPUI's
  # own flex is not left to shrink it, because gpui rounds a fractional
  # basis or cap per tab before it lays the row out (`snapRow`).
  result = r.box(pairs = [("width", $widthPx & "px"), ("flex-shrink", "0"),
                          ("height", $StripTabPx & "px"), ("items", "center"),
                          ("gap", $TabInnerGapPx & "px"),
                          ("padding-left", $TabPadPx & "px"),
                          ("padding-right", $rightPadPx(vm, tab, lostPx) & "px"),
                          ("rounded", $ControlRadiusPx & "px"),
                          ("overflow", "hidden"), ("cursor", cursorOf(hkControl))])
  if tab.active: r.setStyle(result, "background", p.activeTab)
  r.tag(result, "tab", key)
  # The bar's own tabs, told from the session strip's (`session-tab`) by the
  # layout regions (`bar-*` in `agent-harbor-regions.json`).
  r.tag(result, "bar-tab", key)
  r.tag(result, "active", $tab.active)
  r.tag(result, "tooltip", tab.tooltip)
  let target = vm
  r.addEventListener(result, "click", proc() = discard target.activate(key))
  # The tab's progress pie, read from the viewmodel (`StripTab.pie`), on the
  # tab's own ground; an initiative's `n/m` is in its tooltip. The active
  # tab's pie is the layout check's `bar-active-tab-pie`.
  let pie = r.drawPie(p, tab.pie, p.pieGroundColour(tabPieGround(tab.active)), PieTabPx)
  r.tag(pie, "bar-tab-pie", $tab.active)
  if tab.kind == stkInitiative:
    r.tag(result, "state", $tab.state)
    r.appendChild(result, pie)
    # Hovering shows the progress popup, as `mouseenter` does on the web.
    r.addEventListener(result, "mouseenter", proc() = target.popupId.val = id)
    r.addEventListener(result, "mouseleave", proc() =
      if target.popupId.val == id: target.popupId.val = "")
  else:
    r.tag(result, "attention", $tab.session.attention)
    r.appendChild(result, pie)
  let title = r.text(tab.title, TabTitlePx,
                     if tab.active: p.activeTabText else: p.textCaption,
                     pairs = [("flex-grow", "1"), ("min-width", $titleMinPx(vm) & "px")])
  r.tag(title, "label", tab.title)
  # What its words take, set (`textWidth`): a title laid out narrower is
  # cut, which the story host reports (`text-px`, the layout check's
  # `elision`).
  r.tag(title, "text-px", pxOf(textWidth(tab.title, TabTitlePx)))
  # The bar's own tab titles, the active one `true` (the layout check's
  # `bar-active-tab-label`: a title cut in one host and whole in the other).
  r.tag(title, "bar-tab-label", $tab.active)
  r.appendChild(result, title)
  if tab.kind == stkInitiative:
    if tab.active:
      let buttons = vm.recordingButtonsOf(id)
      if buttons.buttons.len > 0:
        let switcher = r.box(pairs = [("gap", $RecordingButtonGapPx & "px"),
                                      ("items", "center"), ("flex-shrink", "0"),
                                      ("margin-left", $recordingsMarginPx(vm) & "px")])
        r.tag(switcher, "recordings", $buttons.buttons.len)
        for rb in buttons.buttons: r.appendChild(switcher, r.drawRecordingButton(p, vm, id, rb))
        if buttons.hidden > 0:
          # The recordings that did not fit (`drawRecordingsMore`).
          r.appendChild(switcher, r.drawRecordingsMore(p, buttons))
        r.appendChild(result, switcher)
  elif tab.session.originShort.len > 0:
    r.appendChild(result, r.text(tab.session.originShort, CaptionPx, p.textCaption, shrink = false))

proc drawPopup(r: GpuiRenderer; p: AhPalette; popup: InitiativePopup;
               pie: Option[ProgressPie]; widthPx: int; left, top: int): GpuiElement =
  ## The initiative's progress popup, dropped from its tab. Its header draws
  ## `pie`, the pie of that tab (`popupPie`: the popup carries none of its
  ## own), and its session lines draw theirs, every pie on the popup's own
  ## ground (`PopupPieGround`, the window's surface).
  result = r.box(column = true, pairs = [
    ("position", "absolute"), ("left", $left & "px"), ("top", $top & "px"),
    ("width", $widthPx & "px"), ("background", p.ground), ("gap", "6px"),
    ("padding-top", "10px"), ("padding-bottom", "10px"), ("padding-left", "12px"),
    ("padding-right", "12px"), ("border-width", "1px"), ("border-color", p.borderPrimary),
    ("rounded", $ControlRadiusPx & "px")])
  r.tag(result, "popup", popup.id)
  # `.ah-popup-head`: the title semibold at 14px and the state at 12px, on
  # the face's normal line heights (21px and 18px), the state in the label
  # role unless it names a status (`.ah-popup-state-*`).
  let head = r.box(pairs = [("gap", "8px"), ("items", "center"), ("height", "21px")])
  if pie.isSome:
    let headPie = r.drawPie(p, pie.get, p.pieGroundColour(PopupPieGround), PieLinePx)
    r.tag(headPie, "popup-pie", "true")
    r.appendChild(head, headPie)
  let title = r.text(popup.title, BodyPx, p.textBody, bold = true,
                     pairs = [("flex-grow", "1"), ("line-height", "21px")])
  r.tag(title, "title", popup.title)
  r.appendChild(head, title)
  # By the popup's one rule in every host, for the popup's ground
  # (`popupStateWordColour`): `needs input` in the session lines' ink below
  # it, `working` and `blocked` readable on that ground. The raw roles were
  # 3.30, 3.05 and 4.47:1 on Light's default surface.
  let stateColour = p.popupStateWordColour(popup.state, p.ground)
  let state = r.text(stateWord(popup.state), CaptionPx, stateColour,
                     shrink = false, pairs = [("line-height", "18px")])
  r.tag(state, "state", stateWord(popup.state))
  r.appendChild(head, state)
  r.appendChild(result, head)
  # `.ah-popup-headline`: caption text in the caption role, on an 18px line.
  let headline = r.text(popup.headline, CaptionPx, p.textCaption,
                        pairs = [("line-height", "18px")])
  r.tag(headline, "headline", popup.headline)
  r.appendChild(result, headline)
  # Inside the popup's 12px padding and 1px border.
  r.appendChild(result, r.drawMilestoneBar(p, popup.statusCounts, labelled = true,
                                           availPx = widthPx - 2 * 12 - 2))
  if popup.currentMilestone.len > 0:
    r.appendChild(result, r.drawCurrent(p, popup.currentMilestone))
  if popup.executiveSummary.len > 0:
    # `.ah-popup-summary`: caption text on 16px lines, kept to four lines
    # with "…" on the last (`-webkit-line-clamp: 4`, `clampedText`), inside
    # the popup's 12px padding and 1px border.
    let (summary, _) = r.clampedText(popup.executiveSummary, CaptionPx, CaptionLinePx,
                                     p.textBody, widthPx - 2 * 12 - 2, ProgressSummaryLines)
    r.tag(summary, "executive-summary", popup.executiveSummary)
    r.appendChild(result, summary)
  # `.ah-popup-sessions`: under a hairline, 6px down, the lines 1px apart.
  let sessions = r.box(column = true, pairs = [("padding-top", "6px"), ("gap", "1px")])
  r.styles(sessions, [("border-top-width", "1px"), ("border-color", p.borderSecondary)])
  # On the popup's own ground (`PopupPieGround`).
  for item in popup.sessions:
    r.appendChild(sessions, r.drawSessionLine(p, item, p.pieGroundColour(PopupPieGround)))
  r.appendChild(result, sessions)

proc autoLabel(vm: InitiativeTabStripVM): string =
  (if vm.compact: "Auto: " else: "Auto-switch: ") & (if vm.autoSwitch.val: "on" else: "off")

proc inboxPositionText(vm: InitiativeTabStripVM): string =
  if vm.inboxPosition.len == 0: "inbox empty" else: vm.inboxPosition

proc wordsPx(text: string; sizePx: int; tabular = false; exact = false): float =
  ## A run of words' width: to the nearest pixel (`textPx`), or `exact`, as
  ## the browser sets it (`textWidth`: kerned and unrounded).
  if exact: textWidth(text, sizePx, tabular = tabular)
  else: float(textPx(text, sizePx, tabular = tabular))

proc inboxSlotWidth(vm: InitiativeTabStripVM; exact = false): float =
  ## The position's slot as the browser sizes `.ah-inbox-position` (a
  ## border box): at least 4.5rem, padding included, and wider when its
  ## words and their 0.25rem padding on either side need more (measured:
  ## 72px for `4 waiting`, 81px for `inbox empty`).
  max(float(InboxPositionPx),
      wordsPx(inboxPositionText(vm), CaptionPx, tabular = true, exact) +
        float(2 * InboxPositionPadPx))

proc inboxWidth(vm: InitiativeTabStripVM; exact = false): float =
  ## How wide `drawInbox` draws (no margins: `.ah-bar-controls .ah-inbox`
  ## zeroes them): the two steps, the position's slot (`inboxSlotWidth`), the
  ## toggle 4px further off (6px in, no border, and when on the action mark
  ## 6px before its words), all 2px apart. `exact`: as the browser sizes it,
  ## in fractions of a pixel (`wordsPx`); else in whole pixels.
  result = float(2 * InboxStepPx + 2 * 2 + 4 + 12) + wordsPx(autoLabel(vm), CaptionPx, exact = exact)
  if vm.autoSwitch.val: result += float(MarkPx + 6)
  if not vm.compact: result += 2.0 + inboxSlotWidth(vm, exact)

proc elsewhereWidth(vm: InitiativeTabStripVM; exact = false): float =
  ## How wide `drawElsewhere` draws, its 4px right margin included: 6px in,
  ## its count badge, and (unless compact) its label 6px after it. `exact`
  ## as `inboxWidth`'s.
  # The count badge, at least 18px. GPUI draws its count at 11px 4px in
  # (`drawElsewhere`); the browser sets it at the caption size 5px in
  # (`.ah-elsewhere-count`: `padding: 0 0.3125rem`, semibold tabular
  # figures), which is what the browser's row is laid out from: a two-digit
  # count is 3px wider there. (Measured in the web layout record: `26` is
  # 24.89px, 10px and two of the regular face's 7.44px tabular figures.)
  let badge = if exact: 10.0 + wordsPx($vm.elsewhereCount, CaptionPx, tabular = true, exact)
              else: 8.0 + wordsPx($vm.elsewhereCount, CaptionPx - 1, tabular = true)
  result = float(ElsewhereMarginPx + 12) + max(18.0, badge)
  if not vm.compact: result += 6.0 + wordsPx(vm.elsewhereLabel, CaptionPx, exact = exact)

proc inboxStep(r: GpuiRenderer; p: AhPalette; arrow: string; onClick: proc();
               disabled = false): GpuiElement =
  ## Previous or Next (`.ah-inbox-step`): a 16px arrow, 6px in, 24px high,
  ## 25px wide as the browser sets it (the arrow's advance in the
  ## interface face; GPUI may set the glyph from a fallback face).
  # A disabled step is not pressable, so it takes no pointer cursor: the
  # browser's pointer stamp gives `.ah-inbox-empty .ah-inbox-step` no hit
  # kind, the default arrow.
  let cursor = cursorOf(if disabled: hkNone else: hkControl)
  result = r.box(pairs = [("height", $ControlPx & "px"), ("items", "center"),
                          ("width", $InboxStepPx & "px"),
                          ("justify", "center"), ("padding-left", "6px"),
                          ("padding-right", "6px"), ("flex-shrink", "0"),
                          ("rounded", $ControlRadiusPx & "px"), ("cursor", cursor)])
  # With nothing waiting the step has nowhere to go: the disabled role at
  # full opacity, as the browser draws it; the label role otherwise.
  let ink = inboxStepInk(p, disabled)
  r.appendChild(result, r.text(arrow, BodyLargePx, ink, shrink = false))
  r.tag(result, "ink", ink)
  r.tag(result, "button", arrow)
  r.tag(result, "step", if disabled: "disabled" else: "enabled")
  r.tag(result, "cursor", cursor)
  r.addEventListener(result, "click", onClick)

proc drawInbox(r: GpuiRenderer; p: AhPalette; vm: InitiativeTabStripVM): GpuiElement =
  ## Previous / Next over the waiting sessions, and auto-switch; compact, no
  ## position and `Auto: on|off`. `.ah-inbox`: its parts 2px apart, no
  ## margins inside the bar's controls; the position at least 4.5rem,
  ## centred, so the steps do not move as it changes; the toggle without an
  ## outline, with the action mark while on.
  let target = vm
  let position = vm.inboxPosition
  let compact = vm.compact
  let auto = vm.autoSwitch.val
  result = r.box(pairs = [("gap", "2px"), ("items", "center"), ("flex-shrink", "0")])
  r.tag(result, "inbox", if position.len == 0: "inbox empty" else: position)
  r.appendChild(result, r.inboxStep(p, "\xE2\x86\x90", proc() = discard target.stepInbox(-1),
                                   disabled = position.len == 0))
  if not compact:
    # A minimum, not a width: the slot grows with its words and their
    # padding past the 4.5rem (`inboxSlotWidth`).
    let slot = r.box(pairs = [("min-width", $InboxPositionPx & "px"),
                              ("padding-left", $InboxPositionPadPx & "px"),
                              ("padding-right", $InboxPositionPadPx & "px"),
                              ("justify", "center"), ("items", "center"),
                              ("flex-shrink", "0")])
    r.tag(slot, "inbox-slot", "true")
    # `.ah-inbox-position` in the label role (the stylesheet's later rule),
    # in tabular figures.
    let pos = r.text(if position.len == 0: "inbox empty" else: position, CaptionPx,
                     p.textLabel, shrink = false, tabular = true)
    r.tag(pos, "inbox-position", if position.len == 0: "inbox empty" else: position)
    r.appendChild(slot, pos)
    r.appendChild(result, slot)
  r.appendChild(result, r.inboxStep(p, "\xE2\x86\x92", proc() = discard target.stepInbox(1),
                                   disabled = position.len == 0))
  let toggle = r.box(pairs = [("height", $ControlPx & "px"), ("items", "center"),
                              ("gap", "6px"), ("padding-left", "6px"),
                              ("padding-right", "6px"), ("margin-left", "4px"),
                              ("flex-shrink", "0"), ("rounded", $ControlRadiusPx & "px"),
                              ("cursor", cursorOf(hkControl))])
  # No outline in the bar, on or off (`.ah-initiative-tab-bar .ah-inbox-auto`:
  # `border-width: 0`, and while on `box-shadow: none`): "on" is told by the
  # action mark and the body colour.
  # The "on" dot is in the action BORDER role in both modes
  # (`.ah-inbox-auto-on::before`: `colors-ui-border-action`); the action
  # surface is Light's pale selection fill, on which the dot vanishes.
  if auto: r.appendChild(toggle, r.mark(MarkStyle(colour: p.borderAction)))
  r.appendChild(toggle, r.text(autoLabel(vm), CaptionPx,
                               if auto: p.textBody else: p.textLabel, shrink = false))
  r.tag(toggle, "button", autoLabel(vm))
  r.tag(toggle, "auto-switch", $auto)
  r.addEventListener(toggle, "click", proc() = target.autoSwitch.val = not target.autoSwitch.val)
  r.appendChild(result, toggle)

const
  ElsewhereInitiativePx = 144 ## the menu's initiative column: `minmax(0, 9rem)`
  ElsewhereStatusPx = 88      ## its state column: 5.5rem
  ElsewhereOriginPx = 28      ## its origin column: 1.75rem
  ElsewhereColumnGapPx = 10   ## `column-gap: 0.625rem`
  ElsewhereStackedPx = 49     ## a stacked row: two lines, 4px above and below

proc drawElsewhereItem(r: GpuiRenderer; p: AhPalette; entry: ElsewhereSession;
                       stacked: bool; onClick: proc()): GpuiElement =
  ## One row of the sessions-started-elsewhere menu, laid out as the web lays
  ## it out (`.ah-elsewhere-menu .ah-tab-overflow-item`, a grid): the pie,
  ## the title, then the initiative, the state and the front-end of origin
  ## in columns of their own, so every row's initiative and state start at
  ## one x. The initiative is in the label role (a session of no initiative
  ## says so in the caption role); the state and the origin are in the
  ## caption role -- the menu does not colour the state, the pie carries it
  ## (on the menu's ground, `menuItemPieGround`: no item here is active).
  ## On a stacked bar each row takes two lines: the title and its origin,
  ## then the initiative and the state under the title, both right ends
  ## aligned.
  let noInitiative = entry.initiativeTitle.len == 0
  let initiative = r.text(if noInitiative: "no initiative" else: entry.initiativeTitle,
                          CaptionPx, if noInitiative: p.textCaption else: p.textLabel)
  let status = r.text(entry.item.statusLabel, CaptionPx, p.textCaption, shrink = false)
  let title = r.text(entry.item.title, MenuItemTextPx, p.textBody,
                     pairs = [("flex-grow", "1"), ("flex-basis", "0px"), ("min-width", "0px")])
  let pie = r.drawPie(p, entry.item.pie, p.pieGroundColour(menuItemPieGround(false)),
                      PieTabPx)
  var origin: GpuiElement = nil
  if entry.item.originShort.len > 0:
    origin = r.text(entry.item.originShort, CaptionPx, p.textCaption, shrink = false)
  result = r.box(pairs = [("padding-left", $MenuItemPadPx & "px"),
                          ("padding-right", $MenuItemPadPx & "px"),
                          ("flex-shrink", "0"), ("cursor", cursorOf(hkControl))])
  r.tag(result, "menu-item", entry.item.id)
  if not stacked:
    r.styles(result, [("height", $MenuItemPx & "px"), ("items", "center"),
                      ("gap", $ElsewhereColumnGapPx & "px")])
    r.appendChild(result, pie)
    r.appendChild(result, title)
    r.styles(initiative, [("width", $ElsewhereInitiativePx & "px"),
                          ("min-width", $ElsewhereInitiativePx & "px"), ("flex-shrink", "0")])
    r.appendChild(result, initiative)
    r.styles(status, [("width", $ElsewhereStatusPx & "px"),
                      ("min-width", $ElsewhereStatusPx & "px")])
    r.appendChild(result, status)
    # The origin column ends at the row's right edge (`justify-self: end`).
    let originCell = r.box(pairs = [("width", $ElsewhereOriginPx & "px"),
                                    ("min-width", $ElsewhereOriginPx & "px"),
                                    ("flex-shrink", "0"), ("justify", "end")])
    if origin != nil: r.appendChild(originCell, origin)
    r.appendChild(result, originCell)
  else:
    # Two grid lines, 2px apart, between 4px insets; the pie sits on the
    # title's line, the initiative under the title, and the third column
    # (as wide as its widest cell) holds the origin over the state, both at
    # its right end.
    r.styles(result, [("height", $ElsewhereStackedPx & "px"), ("flex-direction", "column"),
                      ("justify", "center"), ("gap", "2px")])
    # The third column (`auto`) is as wide as the wider of its two cells.
    let thirdPx = max(textPx(entry.item.originShort, CaptionPx),
                      textPx(entry.item.statusLabel, CaptionPx))
    proc third(cell: GpuiElement): GpuiElement =
      result = r.box(pairs = [("width", $thirdPx & "px"), ("min-width", $thirdPx & "px"),
                              ("flex-shrink", "0"), ("justify", "end")])
      if cell != nil: r.appendChild(result, cell)
    let first = r.box(pairs = [("items", "center"), ("gap", $ElsewhereColumnGapPx & "px")])
    r.appendChild(first, pie)
    r.appendChild(first, title)
    r.appendChild(first, third(origin))
    let second = r.box(pairs = [("items", "center"), ("gap", $ElsewhereColumnGapPx & "px"),
                                ("padding-left", $(PieTabPx + ElsewhereColumnGapPx) & "px")])
    r.styles(initiative, [("flex-grow", "1"), ("flex-basis", "0px"), ("min-width", "0px")])
    r.appendChild(second, initiative)
    r.appendChild(second, third(status))
    r.appendChild(result, first)
    r.appendChild(result, second)
  if onClick != nil: r.addEventListener(result, "click", onClick)

proc drawElsewhere(r: GpuiRenderer; p: AhPalette; vm: InitiativeTabStripVM): GpuiElement =
  ## The count badge of the sessions started elsewhere, and its label.
  let target = vm
  result = r.box(pairs = [("gap", "6px"), ("items", "center"), ("height", $ControlPx & "px"),
                          ("padding-left", "6px"), ("padding-right", "6px"),
                          ("rounded", $ControlRadiusPx & "px"), ("cursor", cursorOf(hkControl)),
                          ("flex-shrink", "0"), ("margin-right", $ElsewhereMarginPx & "px")])
  # The tertiary surface while its menu is open (`.ah-elsewhere-open`).
  if vm.elsewhereOpen.val: r.setStyle(result, "background", p.tertiary)
  r.tag(result, "elsewhere", $vm.elsewhereCount)
  r.tag(result, "tooltip", vm.elsewhereTooltip)
  let badge = r.box(pairs = [("min-width", "18px"), ("height", "18px"), ("rounded", "9px"),
                             ("items", "center"), ("justify", "center"),
                             ("background", p.tertiary), ("padding-left", "4px"),
                             ("padding-right", "4px")])
  # `.ah-elsewhere-count`: tabular figures.
  r.appendChild(badge, r.text($vm.elsewhereCount, CaptionPx - 1, p.textBody, bold = true,
                              shrink = false, tabular = true))
  r.appendChild(result, badge)
  if not vm.compact:
    let label = r.text(vm.elsewhereLabel, CaptionPx, p.textLabel, shrink = false)
    r.tag(label, "elsewhere-label", vm.elsewhereLabel)
    r.appendChild(result, label)
  r.addEventListener(result, "click",
                     proc() = target.elsewhereOpen.val = not target.elsewhereOpen.val)

proc drawInitiativeTabBar*(r: GpuiRenderer; host: GpuiElement;
                           vm: InitiativeTabStripVM; p: AhPalette; widthPx: int;
                           inboxToolbar = true) =
  ## The initiative tab bar into `host`. `inboxToolbar` draws its own
  ## Previous / Next and auto-switch controls at its right end; a window
  ## whose sessions bar carries the inbox group passes false, so the window
  ## has one Previous / Next pair, the group's.
  r.clearChildren(host)
  let inboxShown = inboxToolbar and vm.state.val in {asReady, asError}
  r.styles(host, [("position", "relative"),
                  ("background", p.pieGroundColour(GpuiStripPieGround)),
                  ("width", $widthPx & "px"), ("display", "flex"),
                  ("flex-direction", "column"), ("padding-top", $StripTopPx & "px")])
  r.tag(host, "surface", "agent-harbor-initiative-tabs")
  # The caption bar the bar stands for (the web's `.ah-tab-caption`): its
  # height is a layout region checked in pixels.
  r.tag(host, "caption", "initiative-tabs")
  let ready = vm.state.val == asReady
  r.tag(host, "state", if ready and vm.tabs.len == 0: "empty" else: stateName(vm.state.val))
  r.tag(host, "compact", $vm.compact)
  r.tag(host, "stacked", $vm.stacked)
  # The tabs start at the bar's left edge, as `.session-tab-bar` does; the
  # bar ends 8px short of the window.
  # Between two tabs, and after the last before the chip or "+", the
  # session tab's own margin (`.session-tab` `margin-right: CONTROL_GAP`,
  # 6px): the gap the shared tab fit counts (`tab_layout.TabGapPx`).
  let line = r.box(pairs = [("height", $StripLinePx & "px"), ("items", "center"),
                            ("gap", $tab_layout.TabGapPx & "px"), ("padding-right", "8px")])
  let controls = r.box(pairs = [("gap", $ControlsGapPx & "px"), ("items", "center"),
                                ("flex-shrink", "0")])
  r.tag(controls, "controls", "bar controls")
  var x = 0
  var popupLeft = -1
  var elsewhereRight = -1
  var chipRight = -1
  let tabs = vm.tabs
  var overflow: seq[int]
  case vm.state.val
  of asIdle, asLoading:
    let n = r.stripNotice(p, "Loading initiatives" & Ellipsis, "loading", TabTitlePx)
    if vm.stacked: r.setStyle(n, "max-width", $(widthPx - 8 - 40) & "px")
    r.appendChild(line, n)
  of asError:
    let message = "Initiatives unavailable: " & vm.error.val
    let n = r.stripNotice(p, message, "error", TabTitlePx)
    # Stacked, the notice gives way first, keeping "+" on its line
    # (`max-width: calc(100% - 2.5rem)`).
    if vm.stacked: r.setStyle(n, "max-width", $(widthPx - 8 - 40) & "px")
    let target = vm
    r.appendChild(n, r.stripRetry(p, proc() = target.load()))
    r.appendChild(line, n)
  of asReady:
    if tabs.len == 0:
      let n = r.stripNotice(p, "No initiative is running.", "empty", TabTitlePx)
      if vm.stacked: r.setStyle(n, "max-width", $(widthPx - 8 - 40) & "px")
      r.appendChild(line, n)
    let layout = vm.singleLine
    overflow = layout.overflow
    # The bar's controls at its end never shrink (`.ah-bar-controls`), so
    # the tabs get what they leave.
    # What the rest of the line takes, as drawn here: "+", the chip with its
    # 12px, and -- unless the bar is stacked -- the controls group (the
    # elsewhere control and the inbox), 4px apart.
    # "+" with its margin and the gap before it; after a chip, the chip and
    # the gap before it, and the chip's distance to "+" (`BarChipGapPx`,
    # which already holds "+"'s own margin).
    #
    # Counted as the BROWSER sizes them, in fractions of a pixel (`exact`),
    # not as GPUI draws them: on a full bar the tabs end where these begin,
    # so a control GPUI draws a pixel wider (its words' boxes rounded up)
    # would otherwise move every tab's share, and the bar's end, off the
    # web's. The chip is counted with its mark only when what it hides waits
    # or failed (`hidden`): counted as always marked it was 12px wider than
    # drawn, and the tabs shrank that much more than the web's.
    let hidden = hiddenBarTabs(tabs, overflow)
    var controlsPx = float(26 + AddMarginPx + tab_layout.TabGapPx)
    if overflow.len > 0:
      controlsPx += overflowChipExactWidth(hidden) + float(BarChipGapPx - AddMarginPx)
    if not vm.stacked:
      if inboxShown: controlsPx += inboxWidth(vm, exact = true)
      if vm.elsewhereCount > 0:
        controlsPx += float(ControlsGapPx) + elsewhereWidth(vm, exact = true)
    # The tabs shrink to leave the controls their room (`flex: 0 1 auto`).
    # Each is drawn where `barTabPlaces` puts it, and the popup and the
    # overflow menu hang from those same places, so neither can disagree
    # with the tab it drops from.
    let places = barTabPlaces(vm, tabs, layout.visible, widthPx,
                              float(widthPx - 8) - controlsPx)
    for k, i in layout.visible:
      if tabs[i].kind == stkInitiative and vm.popupId.val == tabs[i].id:
        popupLeft = places[k].x
      r.appendChild(line, r.drawBarTab(p, vm, tabs[i], places[k].w, places[k].lostPx))
      x = places[k].x + places[k].w + tab_layout.TabGapPx
    if overflow.len > 0:
      let target = vm
      # 8px from "+"; filled only while its menu is open.
      let chip = r.drawOverflowChip(p, hidden, proc() =
        target.overflowOpen.val = not target.overflowOpen.val, open = vm.overflowOpen.val)
      # The chip's margin and the gap, with "+"'s own margin after them.
      r.setStyle(chip, "margin-right", $(BarChipGapPx - tab_layout.TabGapPx - AddMarginPx) & "px")
      r.tag(chip, "bar-overflow", $overflow.len)
      r.appendChild(line, chip)
      chipRight = x + overflowChipWidth(hidden)
    if vm.elsewhereCount > 0:
      r.appendChild(controls, r.drawElsewhere(p, vm))
      # Where the elsewhere control's anchor ends (the chip and its 4px
      # margin, the controls' gap before the inbox): its menu hangs
      # right-aligned under it (`right: 0`), unless the bar is stacked.
      elsewhereRight = widthPx - 8 -
        (if inboxShown: int(inboxWidth(vm)) + ControlsGapPx else: 0)
  # "+" right after the last tab, `AddMarginPx` beyond the bar's gap: drawn
  # without it, "+" sat 2px left of the web's after a tab (the chip's margin
  # had absorbed it after a `+N` chip, so only a bar with no overflow showed it).
  let add = r.box(pairs = [("width", "26px"), ("height", "26px"), ("rounded", "13px"),
                           ("items", "center"), ("justify", "center"),
                           ("margin-left", $AddMarginPx & "px"),
                           ("background", p.tertiary), ("flex-shrink", "0")])
  r.tag(add, "add", "+")
  r.tag(add, "bar-add", "+")
  r.appendChild(add, r.plusIcon(p))
  r.appendChild(line, add)
  if inboxShown: r.appendChild(controls, r.drawInbox(p, vm))
  if vm.stacked:
    r.appendChild(host, line)
    # Stacked, the controls take the second line's width (`.ah-bar-stacked
    # .ah-bar-controls`), their parts from its start. While loading the
    # group holds nothing (no inbox, nothing started elsewhere), and the
    # web's empty `.ah-bar-controls` is 0px high after the bar's 4px row
    # gap: the line is that gap alone, not 30px of empty bar.
    let empty = vm.state.val in {asIdle, asLoading}
    let second = r.box(pairs = [("height", $(if empty: BarRowGapPx else: StripLinePx) & "px"),
                                ("items", "center"), ("padding-right", "8px")])
    # And the caption keeps 6px under the bar (`.ah-tab-caption`'s
    # `padding-bottom: 0.375rem`); a 30px line already holds its tab or
    # its controls 2px clear of its foot, so 4px more.
    r.setStyle(host, "padding-bottom", $(6 - (StripLinePx - StripTabPx) div 2) & "px")
    r.setStyle(controls, "flex-grow", "1")
    r.appendChild(second, controls)
    r.appendChild(host, second)
  else:
    # The controls at the bar's end (`margin-left: auto`): right after "+"
    # when the tabs fill the bar.
    r.appendChild(line, r.box(pairs = [("flex-grow", "1")]))
    r.setStyle(controls, "margin-left", "-" & $(2 * tab_layout.TabGapPx) & "px")
    r.appendChild(line, controls)
    r.appendChild(host, line)
  # A menu or the popup hangs 6px below the line it drops from.
  let tabBottom = StripTopPx + (StripLinePx + StripTabPx) div 2
  let below = (if vm.stacked: 2 else: 1) * StripLinePx + StripTopPx + MenuGapPx - 2
  if ready and popupLeft >= 0:
    let popupW = min(PopupWidthPx, widthPx * 4 div 5)
    let left = min(popupLeft, max(0, widthPx - popupW))
    r.appendChild(host, drawPopup(r, p, vm.popupOf(vm.popupId.val),
                                  popupPie(tabs, vm.popupId.val), popupW, left,
                                  tabBottom + MenuGapPx))
  if ready and overflow.len > 0 and vm.overflowOpen.val:
    var widest = 0
    for i in overflow:
      widest = max(widest, menuItemWidth(tabs[i].title, @[]))
    let menuW = clamp(widest, MenuMinPx, max(MenuMinPx, widthPx - 12))
    # Hung from the `+N` chip, as the session strip's.
    let menu = r.drawMenu(p, tabBottom + MenuGapPx,
                          hangMenuLeft(chipRight, menuW, widthPx), menuW, "overflow")
    r.tag(menu, "bar-menu", "overflow")
    for i in overflow:
      let tab = tabs[i]
      let key = if tab.kind == stkInitiative: initiativeKey(tab.id) else: sessionKey(tab.id)
      let target = vm
      # The item's pie says its state and share; an initiative's `n/m` is in
      # its tooltip (`StripTab.tooltip`), as on the bar's tabs.
      let item = r.drawMenuItem(p, tab.pie, tab.title, key, tab.active,
                                onClick = proc() = discard target.activate(key))
      r.tag(item, "tooltip", tab.tooltip)
      r.appendChild(menu, item)
    r.appendChild(host, menu)
  if ready and vm.elsewhereCount > 0 and vm.elsewhereOpen.val:
    let elsewhereW = if vm.stacked: widthPx - 16 else: min(ElsewhereMenuPx, widthPx - 16)
    let left = if vm.stacked: 0 else: max(0, elsewhereRight - elsewhereW)
    let menu = r.drawMenu(p, below, left, elsewhereW, "elsewhere")
    for entry in vm.elsewhere:
      let id = entry.item.id
      let target = vm
      r.appendChild(menu, r.drawElsewhereItem(p, entry, vm.stacked,
                                              proc() = discard target.openSession(id)))
    r.appendChild(host, menu)

proc mountInitiativeTabBar*(r: GpuiRenderer; host: GpuiElement;
                            vm: InitiativeTabStripVM; p: AhPalette; widthPx: int;
                            inboxToolbar = true) =
  ## Tells the viewmodel how wide the bar is, as the web mount does, and
  ## redraws whenever it moves. `inboxToolbar` as `drawInitiativeTabBar`'s.
  if widthPx > 0 and vm.stripWidth.val != widthPx: vm.stripWidth.val = widthPx
  createRenderEffect proc() =
    drawInitiativeTabBar(r, host, vm, p, widthPx, inboxToolbar)
