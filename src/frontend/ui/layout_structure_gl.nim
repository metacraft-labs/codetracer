## ui/layout_structure_gl.nim — the STRUCTURAL tiling gestures on the
## desktop's GoldenLayout path (Layout-Gestures §7.1, the re-parenting route
## R of P2): move, move to an edge, swap, split out, toggle axis, tabbed ⇄
## split, rotate and reverse.
##
## The docking core decides, GoldenLayout shows:
##
##   1. the live GoldenLayout tree is read as a core `Layout` whose panes are
##      opaque ids, one per live `ComponentItem` (`gl/c<n>`), so no pane
##      vocabulary is involved and every component the window holds takes
##      part, the editors' included;
##   2. `gestureFor` answers the operation over it, and the core applies the
##      command (a refused command is a note, never applied);
##   3. the live tree is re-arranged to the result by RE-PARENTING the
##      existing `ComponentItem`s, as GoldenLayout's own tab drop does
##      (`removeChild(item, true)` then `addChild`): the new rows, columns
##      and stacks are built first, under the root, so no container empties
##      before its replacement holds something, and the old ones go away as
##      their last component leaves. No component is destroyed or re-created,
##      so no pane re-mounts (a whole `loadLayout` would re-mount every one);
##   4. the tree read back is compared with the core's prediction, and a
##      mismatch is logged with GoldenLayout's state kept, so GoldenLayout is
##      never fought (§7.1 P2).
##
## The route is the audit's FRAGILE class: it depends on GoldenLayout
## 2.6.0's re-parenting behaviour, which the desktop pins, and each command
## has a Playwright check (`layout-gestures-desktop.spec.ts`).
##
## JS backend only.

import std/[jsconsole, jsffi]

import ../headless_app/desktop_structure

when not defined(js):
  {.error: "ui/layout_structure_gl is the desktop's (JS backend)".}

{.emit: """
var ctGlStructComps = [];

function ctGlDescribe(gl, again) {
  // The live tree, as plain data: rows, columns and stacks with their sizes,
  // a stack's active index, and each component as its index in
  // `ctGlStructComps`. The focused component's index, or -1. `again` keeps
  // the indices of the last description, so a tree read after a change names
  // each component as the one before it did.
  if (!again) ctGlStructComps = [];
  var focused = -1;
  var fc = gl ? gl.focusedComponentItem : null;
  if (!fc) {
    var h = document.querySelector('.lm_header.lm_focused');
    if (h) {
      (function find(it) {
        if (!it || fc) return;
        if (it.type === 'stack' && it.header && it.header.element === h) {
          fc = it.getActiveComponentItem ? it.getActiveComponentItem() : null;
          return;
        }
        (it.contentItems || []).forEach(find);
      })(gl ? gl.rootItem : null);
    }
  }
  function walk(it) {
    if (it.type === 'component') {
      var k = ctGlStructComps.indexOf(it);
      if (k < 0) { k = ctGlStructComps.length; ctGlStructComps.push(it); }
      if (it === fc) focused = k;
      return { t: 'pane', k: k };
    }
    var out = { t: it.type, w: Number(it.size) || 0, c: [] };
    (it.contentItems || []).forEach(function (c) { out.c.push(walk(c)); });
    if (it.type === 'stack') {
      var a = it.getActiveComponentItem ? it.getActiveComponentItem() : null;
      out.a = Math.max(0, (it.contentItems || []).indexOf(a));
    }
    return out;
  }
  var root = gl ? gl.rootItem : null;
  if (!root) return '';
  var tree = walk(root);
  // The zoom: GoldenLayout's maximised stack (its active component), and
  // the window zoom's class on the page.
  var maxKey = -1;
  var mx = gl.maximisedStack;
  if (mx && mx.getActiveComponentItem) {
    maxKey = ctGlStructComps.indexOf(mx.getActiveComponentItem());
  }
  return JSON.stringify({ tree: tree, focused: focused, maxKey: maxKey,
    zoomWindow: document.body.classList.contains('ct-zoom-window') });
}

function ctGlMorph(gl, targetText) {
  // Re-arrange the live tree to `target` by re-parenting the components the
  // last `ctGlDescribe` listed. '' when done, else why not.
  var T = JSON.parse(targetText);
  var comps = ctGlStructComps;
  var R = gl ? gl.rootItem : null;
  if (!R || (R.type !== 'row' && R.type !== 'column')) return 'unavailable';
  // A structural change leaves the zoom (GoldenLayout's own `addItem` does
  // the same, `checkMinimiseMaximisedStack`).
  var mx = gl.maximisedStack;
  if (mx && typeof mx.toggleMaximise === 'function') mx.toggleMaximise();
  function sizes(parent, nodes, items) {
    var total = 0;
    nodes.forEach(function (n) { total += n.w > 0 ? n.w : 0; });
    items.forEach(function (it, i) {
      it.size = total > 0 ? (nodes[i].w > 0 ? nodes[i].w : 0) / total * 100
                          : 100 / items.length;
      it.sizeUnit = '%';
    });
  }
  function build(node, parent) {
    if (node.t === 'stack' || node.t === 'pane') {
      var S = parent.newItem({ type: 'stack', content: [] });
      var keys = node.t === 'pane' ? [node.k] : node.c.map(function (c) { return c.k; });
      keys.forEach(function (k) {
        var comp = comps[k];
        if (comp.parent) comp.parent.removeChild(comp, true);
        S.addChild(comp);
      });
      var active = comps[keys[Math.max(0, Math.min(node.a || 0, keys.length - 1))]];
      if (active) S.setActiveComponentItem(active, false);
      return S;
    }
    var C = parent.newItem({ type: node.t, content: [] });
    var made = node.c.map(function (c) { return build(c, C); });
    sizes(C, node.c, made);
    return C;
  }
  var made;
  if (T.t === R.type) {
    // The new children go after the old ones, which leave as they empty.
    made = T.c.map(function (c) { return build(c, R); });
    sizes(R, T.c, made);
  } else {
    var C = build(T, R);
    C.size = 100;
    made = [C];
  }
  if (typeof R.updateSize === 'function') R.updateSize(false);
  return '';
}

function ctGlFocusComponent(k) {
  var comp = ctGlStructComps[k];
  if (!comp || !comp.parent) return;
  comp.parent.setActiveComponentItem(comp, true);
}
""".}

proc glDescribe*(layout: JsObject; again: bool): cstring {.importjs: "ctGlDescribe(#, #)".}
  ## The live tree, described (`headless_app/desktop_structure` reads it).
proc glMorph*(layout: JsObject; target: cstring): cstring {.importjs: "ctGlMorph(#, #)".}
  ## Re-parent the live components to `target`.
proc glFocusComponent*(k: int) {.importjs: "ctGlFocusComponent(#)".}
  ## Give component `k` of the last description the focus.

proc glStructuralGesture*(layout: JsObject; operation: string): string =
  ## Perform `operation` on the live GoldenLayout: "" when it applied, a note
  ## saying why not otherwise, or "unavailable" when this route cannot.
  let plan = structuralPlan($glDescribe(layout, false), operation)
  case plan.kind
  of spUnavailable: return "unavailable"
  of spNote: return plan.note
  of spNothing: return ""
  of spMorph: discard
  let why = $glMorph(layout, cstring(plan.target))
  if why.len > 0:
    return why
  glFocusComponent(plan.focused)
  # §7.1 P2: the prediction, checked against what GoldenLayout now holds.
  let after = describedShape($glDescribe(layout, true))
  if after != plan.shape:
    console.warn cstring("layout: " & operation & " left GoldenLayout at " &
                         after & ", the core predicted " & plan.shape)
  ""
