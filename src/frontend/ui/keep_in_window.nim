## ui/keep_in_window.nim
##
## EVERY DROP-DOWN STAYS INSIDE THE WINDOW (Nikolay, 2026-12-14, D-63):
## "This should be a rule for every dropdown, display it inside the program
## visual frame."  The Event Log's Filter list hung from a button near the
## window's right edge and ran off it.
##
## One rule for all of them, not a fix per menu.  The menus place themselves
## in many ways (CSS inside their panel, measured from a button, at the
## pointer), but they share one look, `dropdown-surface()`
## (styles/components/shared_widgets.styl), and with it one opening reveal,
## the `ct-dropdown-reveal` animation.  Its `animationstart` is the moment a
## menu appears, for every one of them, so a single listener on the document
## catches each opening:
##
## * the menu is measured once and, if it crosses the window's edge, moved
##   back inside with the `translate` property: the menu's own position
##   (`left`, `right`, `top`) is never rewritten, and `translate` adds to the
##   reveal's `transform` instead of replacing it;
## * it keeps WINDOW_MARGIN (8px, PANEL_INSET) from the window's edge;
## * a menu that runs off the bottom opens ABOVE the control that opened it
##   (the focused element) when it fits there, so it never covers that
##   control; otherwise it moves up just enough, and one taller than the
##   window scrolls;
## * a menu that moves while it stays open (the right-click menu, re-opened
##   at another point) is checked again when its position changes: a
##   MutationObserver on that one element's `style` and `class`, attached the
##   first time it opens.
##
## Nothing runs between openings: no timers, no work on scroll or on each
## animation frame.  A menu without the shared reveal (the Event Log's Filter
## list) calls `keepInWindow` itself after it places itself.

when defined(js):
  proc keepInWindow*(el: auto) {.importjs: "(window.__ctKeepInWindow && window.__ctKeepInWindow(#))".}
    ## Move `el`, a shown drop-down, inside the window (see above).

  proc installKeepInWindow*() {.importjs: """(function(){
    if (typeof document === "undefined" || typeof window === "undefined") return;
    if (window.__ctKeepInWindowInstalled) return;
    window.__ctKeepInWindowInstalled = true;
    const WINDOW_MARGIN = 8;     // px: PANEL_INSET
    const TRIGGER_GAP = 6;       // px: DROPDOWN_TRIGGER_GAP
    const REVEAL = 'ct-dropdown-reveal';
    const placed = new WeakMap(); // menu -> {observer, signature}

    function signatureOf(el) {
      const s = el.style;
      return [s.left, s.top, s.right, s.bottom, s.display, el.className].join('|');
    }

    function place(el) {
      if (!el || !el.isConnected) return;
      // Measure from the menu's own place, without an earlier correction.
      el.style.translate = '';
      if (el.dataset.ctInWindowCapped) {
        el.style.maxHeight = '';
        el.style.overflowY = '';
        delete el.dataset.ctInWindowCapped;
      }
      const box = el.getBoundingClientRect();
      if (box.width === 0 && box.height === 0) return;
      // Where the menu SETTLES: at `animationstart` the reveal still holds it
      // 4px up (`transform: translateY(-0.25rem)`); take that out.
      let ty = 0;
      try { ty = new DOMMatrixReadOnly(getComputedStyle(el).transform).m42 || 0; } catch (e) {}
      const r = { left: box.left, right: box.right, width: box.width,
                  height: box.height, top: box.top - ty, bottom: box.bottom - ty };
      const W = window.innerWidth, H = window.innerHeight, M = WINDOW_MARGIN;
      let dx = 0, dy = 0;
      if (r.right > W - M) dx = (W - M) - r.right;
      if (r.left + dx < M) dx = M - r.left;
      if (r.bottom > H - M) {
        // The control that opened it: the focused element, but only when it
        // sits right above the menu (its bottom within 2 gaps of the menu's
        // top) and overlaps it side to side.  Anything else that holds the
        // focus (the editor, a field elsewhere) did not open this menu: the
        // right-click menu opens at the pointer, not under the focus.
        const t = document.activeElement;
        const box2 = (t && t !== document.body && !el.contains(t))
          ? t.getBoundingClientRect() : null;
        const a = (box2 && r.top - box2.bottom >= -1 &&
                   r.top - box2.bottom <= 2 * TRIGGER_GAP &&
                   box2.right > r.left && box2.left < r.right) ? box2 : null;
        if (a && a.top - TRIGGER_GAP - r.height >= M) {
          // Above the control that opened it.
          dy = (a.top - TRIGGER_GAP) - r.bottom;
        } else {
          dy = (H - M) - r.bottom;
          if (r.top + dy < M) {
            dy = M - r.top;
            el.style.maxHeight = (H - 2 * M) + 'px';
            el.style.overflowY = 'auto';
            el.dataset.ctInWindowCapped = '1';
          }
        }
      } else if (r.top < M) {
        dy = M - r.top;
      }
      if (dx || dy) el.style.translate = Math.round(dx) + 'px ' + Math.round(dy) + 'px';
      watch(el);
    }

    function watch(el) {
      let entry = placed.get(el);
      if (!entry) {
        entry = { signature: '' };
        entry.observer = new MutationObserver(function() {
          const now = signatureOf(el);
          if (now === entry.signature) return;   // only our own translate
          entry.signature = now;
          if (getComputedStyle(el).display !== 'none') place(el);
        });
        entry.observer.observe(el, { attributes: true, attributeFilter: ['style', 'class'] });
        placed.set(el, entry);
      }
      entry.signature = signatureOf(el);
    }

    window.__ctKeepInWindow = place;
    document.addEventListener('animationstart', function(ev) {
      if (ev.animationName === REVEAL && ev.target instanceof Element) place(ev.target);
    }, true);
  })()""".}
    ## Install the rule once for the window: every `dropdown-surface()` menu,
    ## each time it opens.

  # At load, so the welcome screen's menus follow it too; `ui_js` calls it
  # again when the layout starts (it runs once).
  installKeepInWindow()
else:
  proc keepInWindow*(el: auto) = discard
  proc installKeepInWindow*() = discard
