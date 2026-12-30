## tooltips.nim — the one tooltip of the desktop's panels
## (docs/UI-Design-Decisions.md, D-28).
##
## A control states its tooltip as a plain `title`. This module shows that text in
## the design system's Tooltip (`.ct-tooltip`, tooltip.styl) instead of the
## operating system's, after a short rest on the control or when the keyboard
## reaches it:
##
##   * a `title` is taken off its element and its ancestors only while that element
##     is the tooltip's source, because the system's tooltip cannot be turned off any
##     other way; it is back as soon as the pointer or focus leaves;
##   * a `title` that repeats the text on screen shows nothing, unless that text is
##     cut off;
##   * text cut off with an ellipsis shows its full value, with no `title` needed;
##   * an open control (its dropdown showing) and a pressed one, until the pointer
##     leaves it, show nothing (D-35);
##   * a `.custom-tooltip` child keeps its own hover rule (the debug toolbar's tests
##     read it there); only the keyboard reads its text from here.
##
## THE LISTENERS ARE ON THE DOCUMENT, ONCE, because views rebuild their elements.
## Nothing runs until the pointer crosses into another element or focus moves, and
## no element is measured until the tooltip is about to show.

when defined(js):
  proc installTooltips() {.importjs: """
    (function () {
      if (typeof document === 'undefined' || globalThis.__ctTooltips) return;
      globalThis.__ctTooltips = true;
      var DELAY = 200, GAP = 8, EDGE = 8, CUT_DEPTH = 3;
      // The editor shows its own hovers; truncated or rich-tooltip table cells
      // show `.ct-table-tooltip` via `table_overflow_dom`, whereas non-cut
      // cells with a `title` (such as Variables pane type tooltips) use the
      // shared `.ct-tooltip` (D-31). A tracepoint's box and value-origin
      // button inside the editor also use `.ct-tooltip`.
      var OWN_TOOLTIPS = '.monaco-editor, [data-ct-cut], [data-ct-rich-tooltip="1"]',
          OURS_INSIDE = '.trace',
          OURS_INSIDE_TOO = '.ct-origin-badge';
      var BUILT_IN = [['.jstree-ocl', 'Show or hide the folder']];
      var box = null, current = null, timer = 0;
      // A pressed control stays quiet until the pointer leaves it (D-35).
      var quiet = null;

      function isOwn(el) {
        return !!el.closest(OWN_TOOLTIPS) && !el.closest(OURS_INSIDE) &&
          !el.closest(OURS_INSIDE_TOO);
      }
      function words(s) { return (s || '').replace(/\s+/g, ' ').trim(); }
      function isCut(el) {
        return el.scrollWidth > el.clientWidth &&
          getComputedStyle(el).textOverflow === 'ellipsis';
      }
      // An open control shows no tooltip (D-35): its menu is on screen. The
      // dropdowns are keyboard_focus.nim's list, the one Escape closes.
      function onScreen(el) { return !!el && el.getClientRects().length > 0; }
      function isOpen(el) {
        if (el.matches('[aria-expanded="true"]') &&
            el.matches('button, [role="button"], [role="combobox"]')) return true;
        var list = globalThis.__ctDropdowns || [];
        for (var i = 0; i < list.length; i++) {
          var d = list[i];
          if (el.matches(d.open)) return true;
          if (d.prev) {
            if (el.nextElementSibling && el.nextElementSibling.matches(d.open) &&
                onScreen(el.nextElementSibling)) return true;
            continue;
          }
          if (!d.box) continue;
          var owner = el.closest(d.box);
          if (!owner || !(el.closest(d.trigger) || (d.focus && el.closest(d.focus)))) continue;
          if (owner.matches(d.open) || onScreen(owner.querySelector(d.open))) return true;
        }
        return false;
      }
      function restore() {
        if (!current) return;
        current.saved.forEach(function (one) {
          if (!one.el.hasAttribute('title')) one.el.setAttribute('title', one.title);
        });
        if (current.named) current.el.removeAttribute('aria-label');
      }
      function hide() {
        clearTimeout(timer);
        if (box) box.classList.remove('ct-tooltip--shown');
        if (current) current.el.removeAttribute('aria-describedby');
      }
      function leave() { hide(); restore(); current = null; }
      function place() {
        if (!current || !current.text || !current.el.isConnected) return;
        if (current.el === quiet || isOpen(current.el)) return;
        if (!box) {
          box = document.createElement('div');
          box.className = 'ct-tooltip';
          box.id = 'ct-tooltip';
          box.setAttribute('role', 'tooltip');
          document.body.appendChild(box);
        }
        box.textContent = current.text;
        // Code or a program's value (a Scratchpad row) is shown in the code
        // face (D-115): its source says so with `data-ct-tooltip-code`.  The
        // element whose text this is, not an ancestor: a button inside the
        // row (its chevron, its ×) keeps the interface face for its own label.
        box.classList.toggle('ct-tooltip--code',
          current.el.hasAttribute('data-ct-tooltip-code'));
        // Measured from the corner: at its last place, near an edge, it would wrap.
        box.style.left = '0';
        box.style.top = '0';
        box.classList.remove('ct-tooltip--lg');
        box.classList.add('ct-tooltip--shown');
        box.classList.toggle('ct-tooltip--lg',
          box.offsetHeight > 2 * parseFloat(getComputedStyle(box).lineHeight));
        var r = current.el.getBoundingClientRect();
        var w = box.offsetWidth, h = box.offsetHeight;
        var above = r.bottom + GAP + h > innerHeight - EDGE && r.top - GAP - h >= EDGE;
        var left = Math.max(EDGE, Math.min(r.left + r.width / 2 - w / 2, innerWidth - w - EDGE));
        box.style.left = left + 'px';
        box.style.top = (above ? r.top - GAP - h : r.bottom + GAP) + 'px';
        current.el.setAttribute('aria-describedby', 'ct-tooltip');
      }
      function enter(found, how) {
        leave();
        var el = found.el, title = el.getAttribute('title'), named = false, saved = [];
        if (title !== null && !el.hasAttribute('aria-label') && !words(el.innerText)) {
          el.setAttribute('aria-label', title);
          named = true;
        }
        // Up to the root: with its own `title` gone, the system's tooltip would
        // fall back to the nearest ancestor's.
        for (var up = el; up; up = up.parentElement) {
          if (up.hasAttribute('title')) {
            saved.push({ el: up, title: up.getAttribute('title') });
            up.removeAttribute('title');
          }
        }
        current = { el: el, text: found.text, saved: saved, named: named, how: how };
        if (found.text) timer = setTimeout(place, DELAY);
      }
      function fromTitle(el, target) {
        var title = el.getAttribute('title');
        var repeats = words(title) === words(el.innerText);
        return { el: el, text: repeats && !isCut(el) && !isCut(target) ? '' : title };
      }
      function builtIn(el) {
        for (var i = 0; i < BUILT_IN.length; i++) {
          if (el.matches(BUILT_IN[i][0])) return { el: el, text: BUILT_IN[i][1] };
        }
        return null;
      }
      function sourceOf(target) {
        if (!target || !target.closest || isOwn(target)) return null;
        var titled = target.closest('[title]');
        if (titled) return fromTitle(titled, target);
        var el = target;
        for (var i = 0; el && i < CUT_DEPTH; i++, el = el.parentElement) {
          if (el.querySelector(':scope > .custom-tooltip')) return null;
          var known = builtIn(el);
          if (known) return known;
          if (isCut(el)) return { el: el, text: words(el.textContent) };
        }
        return null;
      }
      function focusSource(el) {
        var own = el.querySelector(':scope > .custom-tooltip');
        if (own) return { el: el, text: words(own.textContent) };
        if (el.hasAttribute('title')) return fromTitle(el, el);
        var known = builtIn(el);
        if (known) return known;
        return isCut(el) ? { el: el, text: words(el.textContent) } : null;
      }

      document.addEventListener('pointerover', function (ev) {
        if (quiet && !quiet.contains(ev.target)) quiet = null;
        // Still inside the control that has the tooltip (its edge to its icon
        // or label): keep it.  Its `title` is off while it is the source, so
        // looking again from the child found nothing and closed the tooltip
        // before it showed (Extensions category tabs, 2026-12-27).
        if (current && current.how === 'pointer' && current.el.contains(ev.target)) return;
        var found = sourceOf(ev.target);
        if (found && current && current.el === found.el) return;
        if (found) enter(found, 'pointer');
        else if (current) leave();
      }, { capture: true, passive: true });
      document.addEventListener('pointerout', function (ev) {
        if (ev.relatedTarget) return;
        quiet = null;
        if (current && current.how === 'pointer') leave();
      }, { capture: true, passive: true });
      document.addEventListener('focusin', function (ev) {
        var el = ev.target;
        if (!el.matches || !el.matches(':focus-visible')) return;
        if (document.documentElement.getAttribute('data-focus-mode') === 'mouse') return;
        if (isOwn(el)) return;
        var found = focusSource(el);
        if (found) enter(found, 'focus');
        else if (current) leave();
      });
      document.addEventListener('focusout', function () {
        if (current && current.how === 'focus') leave();
      });
      window.addEventListener('keydown', function (ev) { // ir1-gate: not a key: any key but Tab hides it
        if (ev.key !== 'Tab') hide();
      }, true);
      document.addEventListener('pointerdown', function (ev) {  // ir1-gate: outside press (hides a shown tooltip; a press on its own element quiets it)
        if (current && current.el.contains(ev.target)) quiet = current.el;
        hide();
      }, { capture: true, passive: true });
      document.addEventListener('scroll', function (ev) {
        if (current && ev.target.contains && ev.target.contains(current.el)) hide();
      }, { capture: true, passive: true });
      window.addEventListener('blur', hide);
    })()""".}

  installTooltips()
