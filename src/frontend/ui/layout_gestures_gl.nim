## ui/layout_gestures_gl.nim — the tiling gestures on the desktop's
## GoldenLayout path (Layout-Gestures §7.1 and the input-ownership audit of
## §7.1a): the CLEAN routes, applied through GoldenLayout's public API.
##
## GoldenLayout has no `keydown` listener, so every keyboard gesture is the
## desktop key router's (`ui/key_router`); this module performs what an
## operation means on the live GoldenLayout tree:
##
##   * `layout.zoom` — the focused stack's `toggleMaximise()`, GoldenLayout's
##     own *Maximise container*, so the control, the tab menu and the chord
##     produce one state; `layout.zoom-window` also hides the auto-hide strips
##     (§6.3: the window zoom has no dock strips);
##   * `layout.next-tab` / `layout.previous-tab` — `setActiveComponentItem`;
##   * `layout.equalize` / `layout.equalize-all` — the children's `size` and
##     the container's `updateSize`, GoldenLayout's own sizing mechanism;
##   * `layout.grow-*` / `layout.shrink-*` — the divider on that side of the
##     focused stack, moved by the resize step, both neighbours kept above a
##     floor; with `edge`, at the outer edge the opposite divider moves;
##   * a double-click on a splitter equalizes its row or column, one level;
##   * zoom follows focus: while a stack is maximised, focusing another stack
##     maximises that one instead (§6.4 rule 2);
##   * the arrange mode's resize session: the sizes at its start are kept so
##     `Escape` puts them all back (`resizeSessionBegin` / `…Revert`).
##
## The structural gestures (move, swap, split out, axis, tabbed, rotate) need
## re-parenting live items (the audit's fragile routes) and are not here yet;
## `glGesture` answers that they are not available on this path.
##
## JS backend only.

import std/jsffi

when not defined(js):
  {.error: "ui/layout_gestures_gl is the desktop's (JS backend)".}

{.emit: """
function ctGlFocusedStack(gl) {
  if (!gl) return null;
  var c = gl.focusedComponentItem;
  if (c && c.parent && c.parent.type === 'stack') return c.parent;
  var h = document.querySelector('.lm_header.lm_focused');
  if (!h) return null;
  var found = null;
  (function walk(it) {
    if (!it || found) return;
    if (it.type === 'stack' && it.header && it.header.element === h) { found = it; return; }
    (it.contentItems || []).forEach(walk);
  })(gl.rootItem);
  return found;
}

function ctGlContainerOf(item) {
  // The row or column the item is laid out in: the nearest one with more
  // than one child (a one-child container has nothing to share).
  var p = item ? item.parent : null;
  while (p && !((p.type === 'row' || p.type === 'column') &&
                (p.contentItems || []).length >= 2)) p = p.parent;
  return p;
}

function ctGlEqualize(container, recursive) {
  if (!container) return false;
  var kids = container.contentItems || [];
  var changed = false;
  if (kids.length >= 2) {
    var share = 100 / kids.length;
    kids.forEach(function (k) {
      if (Math.abs((Number(k.size) || 0) - share) > 1e-6) { k.size = share; changed = true; }
    });
  }
  if (recursive) {
    kids.forEach(function (k) {
      if (k.type === 'row' || k.type === 'column') changed = ctGlEqualize(k, true) || changed;
    });
  }
  if (changed && typeof container.updateSize === 'function') container.updateSize(false);
  return changed;
}

function ctGlStep(stack, dir, grow, step) {
  var axis = (dir === 'left' || dir === 'right') ? 'row' : 'column';
  var child = stack, p = stack.parent;
  while (p) {
    if (p.type === axis) {
      var kids = p.contentItems, i = kids.indexOf(child);
      var j = (dir === 'left' || dir === 'up') ? i - 1 : i + 1;
      if (j >= 0 && j < kids.length) {
        var total = 0;
        kids.forEach(function (k) { total += Number(k.size) || 0; });
        var a = Number(kids[i].size) || 0, b = Number(kids[j].size) || 0;
        var floor = total * 0.05;
        var d = step / 100 * total * (grow ? 1 : -1);
        var na = Math.max(floor, Math.min(a + b - floor, a + d));
        if (Math.abs(na - a) < 1e-9) return 'the divider cannot move further';
        kids[j].size = b - (na - a);
        kids[i].size = na;
        p.updateSize(false);
        return '';
      }
    }
    child = p; p = p.parent;
  }
  return null;
}

var ctGlSession = null;

function ctGlSizes(gl) {
  var out = [];
  (function walk(it) {
    if (!it) return;
    out.push([it, it.size]);
    (it.contentItems || []).forEach(walk);
  })(gl ? gl.rootItem : null);
  return out;
}

function ctGlInstallSplitterDoubleClick(getLayout) {
  // Layout-Gestures §5.5: a double-click on a divider equalizes its
  // container, one level. GoldenLayout has no `dblclick` listener; its
  // splitter is inserted right after the child it follows, so the container
  // is the row or column one of whose children's element precedes it.
  document.addEventListener('dblclick', function (ev) {
    var sp = ev.target && ev.target.closest ? ev.target.closest('.lm_splitter') : null;
    if (!sp) return;
    var gl = getLayout();
    if (!gl) return;
    var prev = sp.previousElementSibling, found = null;
    (function walk(it) {
      if (!it || found) return;
      (it.contentItems || []).forEach(function (k) { if (k.element === prev) found = it; });
      (it.contentItems || []).forEach(walk);
    })(gl.rootItem);
    if (found && (found.type === 'row' || found.type === 'column')) {
      ctGlEqualize(found, false);
      ev.preventDefault();
    }
  }, true);
}

function ctGlInstallZoomFollowsFocus(getLayout) {
  // Layout-Gestures §6.4 rule 2: focusing another pane while zoomed zooms
  // that pane's region instead. GoldenLayout marks the focused stack's header
  // `lm_focused`; when that moves to a stack other than the maximised one,
  // the maximise moves with it (the window zoom's class stays as it was).
  var busy = false;
  var obs = new MutationObserver(function () {
    if (busy) return;
    var gl = getLayout();
    if (!gl) return;
    var max = null;
    (function walk(it) {
      if (!it || max) return;
      if (it.type === 'stack' && it.isMaximised) { max = it; return; }
      (it.contentItems || []).forEach(walk);
    })(gl.rootItem);
    if (!max) return;
    var focused = ctGlFocusedStack(gl);
    if (!focused || focused === max) return;
    busy = true;
    try { max.minimise(); focused.maximise(); } finally { busy = false; }
  });
  obs.observe(document.body, { subtree: true, attributes: true,
                               attributeFilter: ['class'] });
}

function ctGlGesture(gl, op, step) {
  var s = ctGlFocusedStack(gl);
  if (!s) return 'nothing is focused';
  var opposite = { left: 'right', right: 'left', up: 'down', down: 'up' };
  switch (op) {
    case 'layout.zoom':
      document.body.classList.remove('ct-zoom-window');
      s.toggleMaximise();
      return '';
    case 'layout.zoom-window':
      if (s.isMaximised && document.body.classList.contains('ct-zoom-window')) {
        s.minimise();
        document.body.classList.remove('ct-zoom-window');
      } else {
        if (!s.isMaximised) s.maximise();
        document.body.classList.add('ct-zoom-window');
      }
      return '';
    case 'layout.next-tab':
    case 'layout.previous-tab': {
      var k = s.contentItems || [];
      if (k.length < 2) return 'this is the only tab here';
      var i = k.indexOf(s.getActiveComponentItem());
      var n = k[(i + (op === 'layout.next-tab' ? 1 : k.length - 1)) % k.length];
      s.setActiveComponentItem(n, true);
      return '';
    }
    case 'layout.equalize':
      return ctGlEqualize(ctGlContainerOf(s), false) ? '' : 'the sizes here are already equal';
    case 'layout.equalize-all':
      return ctGlEqualize(gl.rootItem, true) ? '' : 'the sizes are already equal';
  }
  var m = /^layout\.(grow|shrink)-(left|right|up|down)(\(edge\))?$/.exec(op);
  if (m) {
    var r = ctGlStep(s, m[2], m[1] === 'grow', step);
    if (r === null && m[3]) r = ctGlStep(s, opposite[m[2]], m[1] === 'grow', step);
    return r === null ? 'there is no divider on that side' : r;
  }
  return 'unavailable';
}
""".}

proc glGesture*(layout: auto; operation: cstring; stepPercent: int): cstring
  {.importjs: "ctGlGesture(#, #, #)".}
  ## What `operation` did: "" when it applied, a note saying why not, or
  ## `"unavailable"` for an operation this path does not perform.

proc installSplitterDoubleClick*(getLayout: proc(): JsObject)
  {.importjs: "ctGlInstallSplitterDoubleClick(#)".}
  ## A double-click on a GoldenLayout splitter equalizes its row or column
  ## (Layout-Gestures §5.5), one capture listener on the document.

proc installZoomFollowsFocus*(getLayout: proc(): JsObject)
  {.importjs: "ctGlInstallZoomFollowsFocus(#)".}
  ## While a stack is maximised, focus moving to another stack moves the
  ## maximise with it (Layout-Gestures §6.4 rule 2).

proc resizeSessionBegin*(layout: auto)
  {.importjs: "(ctGlSession = ctGlSizes(#))".}
  ## Remember every item's size: the resize session's starting point.

proc resizeSessionRevert*()
  {.importjs: "(function(){ if (!ctGlSession) return; var rows = []; ctGlSession.forEach(function(e){ e[0].size = e[1]; if (e[0].type === 'row' || e[0].type === 'column') rows.push(e[0]); }); rows.forEach(function(r){ if (typeof r.updateSize === 'function') r.updateSize(false); }); ctGlSession = null; })()".}
  ## `Escape` in the resize sub-mode: every size back to the session's start.

proc resizeSessionKeep*() {.importjs: "(ctGlSession = null)".}
  ## `Enter`: the session's sizes stay.

var wincmdRoute*: proc(line: string): string
  ## The Vim base's `:wincmd {key}` on the palette's command line
  ## (Layout-Gestures §5.4): set by `ui/key_router`, which owns the dispatch,
  ## and run by `ui/command`, which cannot import it. Answers "" when the
  ## line ran, else why not.
