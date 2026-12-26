## ui/tab_fit.nim
##
## A SQUEEZED PANE TAB BECOMES A "⋯" (Nikolay, 2026-12-26, D-122): "When a
## component's tab gets downsized to a point the text and icons get squashed,
## better transform that component to an icon button with 3 dots.  On hover
## display the hidden content in a tooltip."
##
## Before, a narrow group showed tabs that were only a pin and an ×, with no
## name, and GoldenLayout moved the tabs that did not fit at all into its
## overflow list, which this app hides and has no button to open: in a
## 1000px window FILES and CI were simply gone from their group.
##
## Now, for every tab strip:
##
## * a tab at the back that cannot show its name and its icons becomes a
##   24px "⋯" (`lm_tab--dots`), from the right.  Its name is its `title`, so
##   the shared tooltip (D-31) shows it; a click opens it (the icon lets the
##   click through, see golden_layout.styl); its pin and close stay in its
##   right-click menu;
## * a name is cut with "…" before that, down to FLOOR_LETTERS letters;
## * the FRONT tab goes last.  It first drops its own pin and × (`lm_tab--bare`,
##   same menu) and becomes a "⋯" only when even FLOOR_LETTERS letters of its
##   name cannot fit.  So it fills the room the "⋯" tabs leave, and the strip
##   still ends at the panel's edge, which the selected outline
##   (`layout.setupSelectedPanelOutline`) and the `:last-child` rules in
##   golden_layout.styl rely on (F4: a "⋯" in front of a 61px gap drew the
##   outline as a diagonal);
## * when every tab is a "⋯" they share the whole strip, for the same reason:
##   wider than 24px, or narrower, down to the 16px icon;
## * every tab stays in the strip: GoldenLayout's overflow fit is replaced
##   (`keepEveryTab`), and the native renderer calls `keepEveryTabIn`.
##
## Cost: a ResizeObserver and a MutationObserver per strip.  Nothing runs
## until a strip changes size or its tabs change, then one pass, measured on a
## canvas, so it reads no layout it has just written, and writes only what
## changed.  Measured on the showcase trace: 0 passes while idle; a window
## dragged from 2560 to 800px in 89 steps, 6 groups, 167 ms in all.

when defined(js):
  import std/jsffi

  proc installTabFit*() =
    ## Install the fit once for the window.  Strips are watched as the layout
    ## hands them over (`keepEveryTab`, `keepEveryTabIn`).
    {.emit: """
    (function () {
      if (typeof window === 'undefined' || typeof document === 'undefined') return;
      if (window.__ctTabFit) return;

      var FLOOR_LETTERS = 3;   // a name is cut down to this many letters + "…"
      var DOT_W = 24;          // the "⋯" tab: square, as tall as a tab
      var DOT_MIN = 16;        // never narrower than its own icon
      var canvas = document.createElement('canvas').getContext('2d');
      var widthCache = new Map();
      var watched = new WeakSet();
      var dirty = new Set();
      var frame = 0;

      function textWidth(el, text) {
        var cs = getComputedStyle(el);
        var font = cs.fontWeight + ' ' + cs.fontSize + ' ' + cs.fontFamily;
        if (cs.textTransform === 'uppercase') text = text.toUpperCase();
        var key = font + '|' + cs.letterSpacing + '|' + text;
        var w = widthCache.get(key);
        if (w === undefined) {
          canvas.font = font;
          canvas.letterSpacing = cs.letterSpacing === 'normal' ? '0px' : cs.letterSpacing;
          w = Math.ceil(canvas.measureText(text).width);
          widthCache.set(key, w);
        }
        return w;
      }

      function px(v) { return parseFloat(v) || 0; }

      // An element's width in the tab row, margins included; read from CSS,
      // so it is right while the element is hidden.
      function boxOf(el) {
        if (!el) return 0;
        var cs = getComputedStyle(el);
        return px(cs.width) + px(cs.marginLeft) + px(cs.marginRight);
      }

      // The tab's padding, the gap before its icons and the icons' width.
      // Every tab has the same, so they are read from one tab this fit has
      // not changed (a "⋯" has no padding, a bare tab no gap) and kept for
      // the passes where every tab on screen is changed.
      var metrics = null;
      function metricsFrom(tabs) {
        var plain = tabs.find(function (t) {
          return !t.classList.contains('lm_tab--dots') &&
                 !t.classList.contains('lm_tab--bare');
        });
        if (plain) {
          var cs = getComputedStyle(plain);
          var pad = px(cs.paddingLeft) + px(cs.paddingRight);
          var title = plain.querySelector('.lm_title');
          metrics = {
            pad: pad,
            // `min-width` counts the padding only on a border-box tab.
            minLess: cs.boxSizing === 'border-box' ? 0 : pad,
            titleMargin: title ? px(getComputedStyle(title).marginRight) : 0,
            icons: boxOf(plain.querySelector('.lm_pin_tab')) +
                   boxOf(plain.querySelector('.lm_close_tab'))
          };
        }
        return metrics || { pad: 16, minLess: 16, titleMargin: 8, icons: 29 };
      }

      function fit(strip) {
        if (!strip.isConnected) return;
        var tabs = [].filter.call(strip.children, function (c) {
          return c.classList.contains('lm_tab');
        });
        if (tabs.length === 0) return;
        var W = strip.clientWidth;
        if (W <= 0) return;
        var gap = px(getComputedStyle(strip).columnGap);
        var m = metricsFrom(tabs);

        var info = tabs.map(function (t) {
          var title = t.querySelector('.lm_title');
          var text = title ? title.textContent : '';
          var full = title ? textWidth(title, text) : 0;
          var floor = text.length > FLOOR_LETTERS
            ? Math.min(full, textWidth(title, text.slice(0, FLOOR_LETTERS) + '…'))
            : full;
          return {
            tab: t, active: t.classList.contains('lm_active'),
            full: full, floor: floor,
            hasIcons: !!t.querySelector('.lm_pin_tab, .lm_close_tab'),
            state: 'full'
          };
        });

        function want(i, useFloor) {
          if (i.state === 'dots') return DOT_W;
          var name = useFloor ? i.floor : i.full;
          if (i.state === 'bare' || !i.hasIcons) return m.pad + name;
          return m.pad + name + m.titleMargin + m.icons;
        }
        function total(useFloor) {
          var sum = gap * (info.length - 1);
          info.forEach(function (i) { sum += want(i, useFloor); });
          return sum;
        }

        // While even FLOOR_LETTERS letters of every name cannot fit, one tab
        // at a time gives way: the tabs at the back from the right, then the
        // front tab, which first drops its icons.
        var steps = [];
        info.filter(function (i) { return !i.active; }).reverse()
          .forEach(function (i) { steps.push([i, 'dots']); });
        info.filter(function (i) { return i.active; })
          .forEach(function (i) { steps.push([i, 'bare'], [i, 'dots']); });
        for (var k = 0; k < steps.length && total(true) > W; k++) {
          steps[k][0].state = steps[k][1];
        }

        // When every tab is a "⋯", nothing else stretches to the strip's end,
        // so they share the whole strip.  Next to a named tab a "⋯" keeps its
        // 24px, and shares what there is only when even that cannot fit.
        var dotW = DOT_W;
        var dotsN = info.filter(function (i) { return i.state === 'dots'; }).length;
        if (dotsN === info.length) {
          dotW = Math.max(DOT_MIN, (W - gap * (info.length - 1)) / dotsN);
        } else if (dotsN && total(true) > W) {
          dotW = Math.max(DOT_MIN, Math.floor((W - (total(true) - dotsN * DOT_W)) / dotsN));
        }
        var dotBasis = dotW === DOT_W ? '' : (Math.round(dotW * 100) / 100) + 'px';

        var roomy = total(false) <= W;   // every whole name fits
        var fits = total(true) <= W;     // FLOOR_LETTERS of each fit
        info.forEach(function (i) {
          var t = i.tab;
          var bare = i.state === 'bare', dots = i.state === 'dots';
          if (t.classList.contains('lm_tab--bare') !== bare) t.classList.toggle('lm_tab--bare', bare);
          if (t.classList.contains('lm_tab--dots') !== dots) t.classList.toggle('lm_tab--dots', dots);
          var basis = dots ? dotBasis : '';
          if (t.style.getPropertyValue('--ct-tab-dots-width') !== basis) {
            if (basis) t.style.setProperty('--ct-tab-dots-width', basis);
            else t.style.removeProperty('--ct-tab-dots-width');
          }
          // No tab narrower than its whole name while all names fit, nor than
          // FLOOR_LETTERS letters while those fit; nothing when even that
          // cannot fit.
          var min = dots || !fits ? '' : Math.ceil(want(i, !roomy) - m.minLess) + 'px';
          if (t.style.minWidth !== min) t.style.minWidth = min;
          if (!t.querySelector(':scope > .lm_tab_more')) {
            var more = document.createElement('span');
            more.className = 'lm_tab_more';
            more.setAttribute('aria-hidden', 'true');
            t.insertBefore(more, t.firstChild);
          }
        });
      }

      function run() {
        frame = 0;
        var strips = Array.from(dirty);
        dirty.clear();
        strips.forEach(fit);
      }
      function schedule(strip) {
        dirty.add(strip);
        if (!frame) frame = requestAnimationFrame(run);
      }

      // A resize is fitted at once, in the same frame (a ResizeObserver runs
      // after layout and before paint), so a squeezed strip never shows.
      var resize = new ResizeObserver(function (entries) {
        entries.forEach(function (e) { dirty.delete(e.target); fit(e.target); });
      });
      // Tabs added, removed, renamed or brought to the front: next frame.
      var changes = new MutationObserver(function (records) {
        records.forEach(function (r) {
          var node = r.target.nodeType === 1 ? r.target : r.target.parentElement;
          var strip = node && node.closest('.lm_tabs');
          if (strip) schedule(strip);
        });
      });

      function watch(strip) {
        if (!strip || watched.has(strip)) return;
        watched.add(strip);
        resize.observe(strip);
        changes.observe(strip, {
          childList: true, subtree: true, characterData: true,
          attributes: true, attributeFilter: ['class']
        });
      }

      // Every tab back in its strip, in order, without GoldenLayout's overlap
      // styling, then fitted at once.
      function keepEveryTabIn(strip, tabs) {
        if (!strip) return;
        for (var i = 0; i < tabs.length; i++) {
          var el = tabs[i];
          el.style.zIndex = 'auto';
          el.style.marginLeft = '';
          if (strip.children[i] !== el) strip.insertBefore(el, strip.children[i] || null);
        }
        watch(strip);
        dirty.delete(strip);
        fit(strip);
      }

      // GoldenLayout's own fit (`TabsContainer.updateTabSizes`) moves every
      // tab that does not fit into the hidden overflow list.  Replaced on the
      // class, once: every group, now and later, shares it.
      function keepEveryTab(header) {
        var container = header && header._tabsContainer;
        if (!container) return;
        var proto = Object.getPrototypeOf(container);
        if (!proto.__ctKeepsEveryTab) {
          proto.__ctKeepsEveryTab = true;
          proto.updateTabSizes = function () {
            keepEveryTabIn(this._element, this._tabs.map(function (t) { return t.element; }));
            // GoldenLayout brings a chosen tab to the front when it sits past
            // this index, which only made sense with the overflow list.
            this._lastVisibleTabIndex = this._tabs.length - 1;
            if (this._dropdownActive) {
              this._dropdownActive = false;
              this._dropdownActiveChangedEvent();
            }
          };
        }
        header.updateTabSizes();
      }

      // A web font that arrives late changes every name's width.
      function refitAll() {
        widthCache.clear();
        metrics = null;
        document.querySelectorAll('.lm_tabs').forEach(schedule);
      }
      if (document.fonts) document.fonts.addEventListener('loadingdone', refitAll);

      window.__ctTabFit = {
        keepEveryTab: keepEveryTab,
        keepEveryTabIn: keepEveryTabIn
      };
    })();
    """.}

  proc keepEveryTab*(header: JsObject) =
    ## A GoldenLayout stack's header: its tabs stay in the strip and are
    ## fitted (see above).
    {.emit: """
    if (window.__ctTabFit && `header`) window.__ctTabFit.keepEveryTab(`header`);
    """.}

  proc keepEveryTabIn*(strip: JsObject; tabs: JsObject) =
    ## The native renderer's strip and its tabs, in order.
    {.emit: """
    if (window.__ctTabFit) window.__ctTabFit.keepEveryTabIn(`strip`, `tabs`);
    """.}

else:
  proc installTabFit*() = discard
