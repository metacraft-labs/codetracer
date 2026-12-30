## Keep each line's value chips inside the editor.
##
## The chips after a line of code (`.flow-parallel`, one row per line) are
## Monaco content widgets placed where the code ends.  On a long line, or in a
## narrow editor, the row ran past the editor's right edge and was cut off
## there, taking the end of each chip with it: the origin button, which sits
## last in its chip, could not be seen or pressed (Nikolay, 2026-12-13).
##
## Each row is now given the room left between its start and the editor's
## visible right edge (`max-width`, plus the `ct-chips-fit` class).  Inside
## that room long values and then names shorten with "…", short values
## (`ct-chip-value-short`, 8 characters or fewer) and the buttons keep their
## size (flow.styl), so every chip's origin button stays on screen.
##
## A chip never gets narrower than its floor (D-59): its buttons and a short
## value whole, and about three characters and "…" of a name or a long value.
## Before the floor, a line with many chips squeezed every chip below what
## its fixed parts need, and those parts spilled over the next chip (eight
## chips on one line drew on top of each other, Nikolay, 2026-12-14).  When
## the floors add up to more than the room, the row keeps that width and runs
## past the edge instead; the editor scrolls sideways to it (its horizontal
## scrollbar, shared_editor.nim), and the room grows as it does.
##
## Cost: run at most once per frame, and only when the editor scrolls, changes
## size, or its widget layer gains or loses rows.  Rows outside the editor's
## height are skipped, and a chip's floor is measured once per text.  Each run
## reads every position first and then writes every width, so the browser
## lays out once.

when defined(js):
  import std/jsffi

  proc installChipFit*(monacoEditor: JsObject) =
    ## Watch `monacoEditor` and fit its chip rows. Safe to call again: an
    ## editor is only watched once.
    {.emit: """
    (function (ed) {
      if (!ed || ed.__ctChipFit) return;
      ed.__ctChipFit = true;
      // Between a row's end and the editor's edge: the same 4px the chips
      // keep between each other.
      var EDGE_GAP = 4;
      // Values this long or shorter keep their full width.
      var SHORT_VALUE = 8;
      // The least of a name or a long value a chip still shows, in ems:
      // about three characters and "…" of the code font.
      var MIN_TEXT_EM = 2.4;
      var queued = false;
      // chip -> { text, floor }: a chip's floor only changes with its text.
      var floors = new WeakMap();
      function px(v) { return parseFloat(v) || 0; }
      function isShort(box) {
        return (box.textContent || '').length <= SHORT_VALUE;
      }
      function shrinks(kid) {
        if (kid.classList.contains('ct-omni-name')) return true;
        return kid.classList.contains('flow-parallel-value-box') && !isShort(kid);
      }
      // A box's margins and its width, or for a part that shortens, the
      // least of it that shows.  Reads only.
      function outerWidth(el, inner) {
        var cs = getComputedStyle(el);
        if (cs.display === 'none') return 0;
        return px(cs.marginLeft) + px(cs.marginRight) + inner(el, cs);
      }
      function chipFloor(chip) {
        var text = chip.textContent || '';
        var hit = floors.get(chip);
        if (hit && hit.text === text) return hit.floor;
        var cs = getComputedStyle(chip);
        var minText = px(cs.fontSize) * MIN_TEXT_EM;
        var w = px(cs.paddingLeft) + px(cs.paddingRight) +
                px(cs.borderLeftWidth) + px(cs.borderRightWidth);
        var shown = 0;
        for (var i = 0; i < chip.children.length; i++) {
          var kid = chip.children[i];
          var kw = outerWidth(kid, function (el) {
            return shrinks(el) ? Math.min(el.scrollWidth, minText)
                               : el.getBoundingClientRect().width;
          });
          if (kw > 0) shown++;
          w += kw;
        }
        w += px(cs.columnGap) * Math.max(0, shown - 1);
        var floor = Math.ceil(w);
        floors.set(chip, { text: text, floor: floor });
        return floor;
      }
      // The row's width with every chip at its floor.
      function rowNeed(row, chipFloors) {
        var cs = getComputedStyle(row);
        var w = px(cs.paddingLeft) + px(cs.paddingRight) +
                px(cs.borderLeftWidth) + px(cs.borderRightWidth);
        var shown = 0;
        for (var i = 0; i < row.children.length; i++) {
          var kid = row.children[i];
          var kw = outerWidth(kid, function (el) {
            return chipFloors.has(el) ? chipFloors.get(el)
                                      : el.getBoundingClientRect().width;
          });
          if (kw > 0) shown++;
          w += kw;
        }
        return Math.ceil(w + px(cs.columnGap) * Math.max(0, shown - 1));
      }
      function fit() {
        queued = false;
        var root = ed.getDomNode && ed.getDomNode();
        if (!root) return;
        var guard = root.querySelector('.overflow-guard');
        if (!guard) return;
        var info = ed.getLayoutInfo ? ed.getLayoutInfo() : null;
        var scrollbar = info ? (info.verticalScrollbarWidth || 0) : 0;
        var g = guard.getBoundingClientRect();
        var right = g.right - scrollbar - EDGE_GAP;
        var all = root.querySelectorAll('.flow-content-widget .flow-parallel');
        // Read: each row on screen, its room and its chips' floors.
        var jobs = [];
        for (var i = 0; i < all.length; i++) {
          var r = all[i].getBoundingClientRect();
          if (r.bottom < g.top || r.top > g.bottom) continue;
          var chips = all[i].querySelectorAll(':scope > .ct-omni-value');
          var chipFloors = new Map();
          for (var c = 0; c < chips.length; c++) {
            chipFloors.set(chips[c], chipFloor(chips[c]));
          }
          jobs.push({ row: all[i], room: right - r.left, chipFloors: chipFloors,
                      need: rowNeed(all[i], chipFloors) });
        }
        // Write.
        for (var j = 0; j < jobs.length; j++) {
          var job = jobs[j], row = job.row;
          var width = Math.max(job.need, Math.floor(job.room), 0) + 'px';
          if (row.style.maxWidth !== width) row.style.maxWidth = width;
          if (!row.classList.contains('ct-chips-fit')) {
            row.classList.add('ct-chips-fit');
          }
          job.chipFloors.forEach(function (floor, chip) {
            var min = floor + 'px';
            if (chip.style.minWidth !== min) chip.style.minWidth = min;
          });
          // A short value is never shortened ("6…" for 620 says nothing);
          // the long ones take the squeeze.  Text only: no layout read.
          var boxes = row.querySelectorAll('.flow-parallel-value-box');
          for (var k = 0; k < boxes.length; k++) {
            var short = isShort(boxes[k]);
            if (boxes[k].classList.contains('ct-chip-value-short') !== short) {
              boxes[k].classList.toggle('ct-chip-value-short', short);
            }
          }
        }
      }
      function schedule() {
        if (queued) return;
        queued = true;
        requestAnimationFrame(fit);
      }
      ed.onDidScrollChange(schedule);
      // A new layout can mean a new font size: measure the floors again.
      ed.onDidLayoutChange(function () { floors = new WeakMap(); schedule(); });
      // Rows are added and replaced as the flow loads and the stop moves.
      // Only the widget layer is watched (rows in, rows out), not the
      // style writes above.
      var root = ed.getDomNode && ed.getDomNode();
      var layer = root && (root.querySelector('.contentWidgets') || root);
      if (layer && window.MutationObserver) {
        new MutationObserver(schedule).observe(layer, { childList: true, subtree: true });
      }
      schedule();
    })(`monacoEditor`);
    """.}
