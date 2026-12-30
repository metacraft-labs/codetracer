#!/usr/bin/env node
/**
 * Panel spacing check (D-121, docs/UI-Design-Decisions.md "Panel spacing").
 *
 * THE RULES, measured on every panel of a running CodeTracer window:
 *   1. The first row starts 8px below the panel's top (the body's padding).
 *      Nothing in a panel adds space above its first row.
 *   2. A toolbar row (the first row, when it holds controls) is 24px: its
 *      controls are 24px and on one line.
 *   3. 8px from the toolbar to the content (or to the line under the bar).
 *   4. Text and controls start 8px from the left; a toolbar ends 8px from the
 *      right.  Filled rows run edge to edge with their content 8px in.
 *   5. Nothing is cut: no control, text, icon or bordered box is clipped at
 *      its top or bottom by a box that hides its overflow (a 24px control in
 *      a 23px row loses its top edge).  Rows scrolled partly out of a list
 *      are fine; a cut inside a row-sized box, or at the top of a list that
 *      is not scrolled, is not.  Sideways too: no button, field or switch
 *      runs past the right or left edge of a box that hides its overflow
 *      (a toolbar that does not wrap pushes its last controls under the
 *      panel's edge); a list that scrolls sideways with its bar shown is
 *      within reach, one with its bar hidden is not.  Checked at the panel's place in the layout and
 *      filled to the window.
 *   6. The row wraps, not the words (D-125): no text breaks into several
 *      lines while a neighbour still sits beside it on the same line, when
 *      the text alone would fit on one line of that row.  Whole pieces move
 *      to the next line first.  Checked as the panel is, and with each row
 *      of texts squeezed to 320, 240 and 180px (a pane dragged narrow).
 *   7. The scrollbar starts under the header, never beside it: a toolbar
 *      that scrolls away does not share its scrolling box with the content,
 *      and a header pinned at the top of a list (position: sticky) has the
 *      list's drawn bar start under it (ui/panel_scrollbars.nim).
 * A panel showing only its centred empty message is skipped (D-78 checks it).
 *
 * RUN IT after every change to a panel, against a window started with
 * `--remote-debugging-port=<port>` (open a recording with values first:
 * stop on a line, pin a value, so the rows exist):
 *
 *   node ci/test/panel-spacing.cjs --port 9382
 *
 * It opens each panel kind in turn, fills the window with it, measures it,
 * and puts the layout back (panels it opened are closed again).  Exit code 1
 * when any panel breaks a rule; the report names the panel, the rule and the
 * measured value.
 */
"use strict";

const path = require("path");

function loadChromium() {
  const roots = [process.cwd(), path.resolve(__dirname, "../..")];
  for (const name of ["playwright-core", "playwright", "@playwright/test"]) {
    for (const root of roots) {
      try { return require(require.resolve(name, { paths: [root] })).chromium; } catch (e) { /* next */ }
    }
  }
  throw new Error("panel-spacing: playwright is not installed (npm install in the repo root)");
}

/** The in-page measurement and the rules: evaluated in the page. */
function installMeasure() {

// In-page: measure a panel body (.lm_content) against the panel spacing rules.
globalThis.__ctMeasurePanel = function (c) {
  const vis = el => { const cs = getComputedStyle(el); if (cs.visibility === 'hidden' || cs.display === 'none' || +cs.opacity === 0) return false; const r = el.getBoundingClientRect(); return r.width > 1 && r.height > 1; };
  // A list row made clickable for the keyboard (`role=button` on a row of
  // several texts, as Point List's) is a row of content, not a toolbar control.
  const isRowButton = el => el.matches('[role=button]:not(button)') && [...el.children].filter(k => [...k.childNodes].some(n => n.nodeType === 3 && n.data.trim())).length >= 2;
  const isControl = el => el.matches('input, button, select, textarea, [role=button], [role=tab]') && !isRowButton(el);
  // A thin loading / progress line across the top (Call Trace while it
  // loads) is meant to run edge to edge: it is not the panel's first row.
  const thinBar = el => { const b = el.closest('[class*=loading], [class*=progress]'); return !!b && b.getBoundingClientRect().height <= 4; };
  const skip = el => el.closest('[class*=scrubber], .empty-overlay, .ct-selected-outline, [class*=-empty], [class*=-absence], .ct-empty-state') || thinBar(el);
  const hasPaint = el => {
    if (isControl(el)) return true;
    for (const n of el.childNodes) if (n.nodeType === 3 && n.data.trim()) return true;
    const cs = getComputedStyle(el);
    if ((cs.maskImage && cs.maskImage !== 'none') || (cs.webkitMaskImage && cs.webkitMaskImage !== 'none') || cs.backgroundImage !== 'none') return true;
    if (cs.borderTopStyle !== 'none' && parseFloat(cs.borderTopWidth) > 0 && cs.borderTopColor !== 'rgba(0, 0, 0, 0)') return true;
    // a small painted shape: a status dot, a chip
    const r = el.getBoundingClientRect();
    if (cs.backgroundColor !== 'rgba(0, 0, 0, 0)' && cs.backgroundColor !== 'transparent' && r.width < 64 && r.height < 32) return true;
    return false;
  };
  const cr = c.getBoundingClientRect();
  const root = c.firstElementChild;
  const items = [];
  for (const el of c.querySelectorAll('*')) {
    if (skip(el) || !vis(el) || !hasPaint(el)) continue;
    if (el.parentElement && el.parentElement.closest('input, button, select, textarea')) continue;
    const r = el.getBoundingClientRect();
    if (r.bottom <= cr.top + 1 || r.top >= cr.bottom || r.right <= cr.left || r.left >= cr.right) continue;
    items.push({ el, r });
  }
  const emptyMsg = c.querySelector('[class*=-empty], [class*=-absence], .empty-overlay, .ct-empty-state');
  if (!items.length) return { empty: true, emptyMsg: !!emptyMsg };
  const isText = el => { for (const n of el.childNodes) if (n.nodeType === 3 && n.data.trim()) return true; return false; };
  const d = el => el.tagName.toLowerCase() + (el.classList.length ? '.' + [...el.classList].slice(0, 2).join('.') : '');
  const f = x => x == null ? null : Math.round(x * 2) / 2;
  const firstTop = Math.min(...items.map(i => i.r.top));
  const band = items.filter(i => i.r.top < firstTop + 12);
  const solid = band.filter(i => isControl(i.el) || isText(i.el));
  // A message centred in an otherwise empty panel is not a row (D-78 covers it).
  if (firstTop - cr.top > 40) {
    const l = Math.min(...band.map(i => i.r.left)) - cr.left, r = cr.right - Math.max(...band.map(i => i.r.right));
    if (Math.abs(l - r) < 6 || firstTop - cr.top > cr.height * 0.6) return { empty: true, centred: true };
  }
  // Where the letters are, not the padded box that holds them.
  const textBox = el => { let L = 1e9, R = -1e9; for (const n of el.childNodes) if (n.nodeType === 3 && n.data.trim()) { const rg = document.createRange(); rg.selectNodeContents(n); const b = rg.getBoundingClientRect(); if (b.width) { L = Math.min(L, b.left); R = Math.max(R, b.right); } } return [L, R]; };
  // An icon is drawn centred in its box at its mask / background size: its
  // frame, not its box (a 24px chevron column holds a 16px picture).
  const iconFrame = i => { const cs = getComputedStyle(i.el); const sz = parseFloat((cs.webkitMaskSize && cs.webkitMaskSize !== 'auto' ? cs.webkitMaskSize : cs.backgroundSize) || ''); if (!sz || sz >= i.r.width) return null; const l = i.r.left + (i.r.width - sz) / 2; return [l, l + sz]; };
  const isIcon = i => !isControl(i.el) && !isText(i.el) && !!iconFrame(i);
  const edge = i => isText(i.el) && !isControl(i.el) ? textBox(i.el) : (isIcon(i) ? iconFrame(i) : [i.r.left, i.r.right]);
  // A control drawn by its box (an outlined header holding the real
  // <button>, as Event Log's "Messages"): measure the box the eye sees, not
  // the button inside its 0.5px outline.
  const outer = i => { const p = i.el.parentElement; if (!p || p === c) return i; const pr = p.getBoundingClientRect(), pcs = getComputedStyle(p); const outlined = parseFloat(pcs.borderTopWidth) > 0 && pcs.borderTopStyle !== 'none'; return outlined && pr.width - i.r.width <= 2 && pr.height - i.r.height <= 2 && pr.left <= i.r.left && pr.top <= i.r.top ? { el: p, r: pr } : i; };
  const controls = band.filter(i => isControl(i.el) && i.r.height >= 14).map(outer);
  const kind = controls.length ? 'toolbar' : 'content';
  // The first row's own box: the outermost ancestor of the first item that is one row tall.
  const first = band.sort((a, b) => a.r.top - b.r.top)[0];
  let row = first.el;
  for (let a = first.el.parentElement; a && a !== c; a = a.parentElement) {
    const ar = a.getBoundingClientRect();
    if (ar.height > Math.max(44, first.r.height + 20)) break;
    row = a;
  }
  const rr = row.getBoundingClientRect();
  const top = kind === 'toolbar' ? Math.min(...controls.map(i => i.r.top)) : rr.top;
  const inRowSolid = items.filter(i => row.contains(i.el));
  // A toolbar row ends at the lowest thing in it: a title with a line under
  // it (the Extensions title over the marketplace's address, part105) is
  // part of the row, not the content 8px below it.
  const bottom = kind === 'toolbar' ? Math.max(...controls.map(i => i.r.bottom), ...inRowSolid.map(i => i.r.bottom)) : rr.bottom;
  const below = items.filter(i => !row.contains(i.el) && i.r.top >= bottom - 0.5);
  let nextTop = below.length ? Math.min(...below.map(i => i.r.top)) : null;
  // A card (a filled box with rounded corners) under the row is content: the
  // content starts at the card's edge, not at the text 8px inside it (rule 3).
  for (const el of c.querySelectorAll('*')) {
    if (row.contains(el) || skip(el) || !vis(el)) continue;
    const cs = getComputedStyle(el), er = el.getBoundingClientRect();
    const band = er.width >= cr.width - 2 * 8 - 1;
    // A table's headings (a full-width strip with a line under it and no
    // fill, as the Event Log's and the Trace Log's, D-129) are content from
    // the strip's top, not from the small words centred in it.
    const ruled = cs.borderBottomStyle !== 'none' && parseFloat(cs.borderBottomWidth) > 0 && cs.borderBottomColor !== 'rgba(0, 0, 0, 0)';
    if (band && ruled && er.height >= 16 && er.height <= 40 && er.top >= bottom - 0.5) {
      if (nextTop == null || er.top < nextTop) nextTop = er.top;
      continue;
    }
    if (cs.backgroundColor === 'rgba(0, 0, 0, 0)' || cs.backgroundColor === 'transparent') continue;
    // A full-width filled band (a group header, as Find in Files' file
    // header) is content from its edge too, like a card.
    if (!(parseFloat(cs.borderTopLeftRadius) > 0 || band) || er.height < 16 || er.width < 64) continue;
    if (er.top >= bottom - 0.5 && (nextTop == null || er.top < nextTop)) nextTop = er.top;
  }
  // A toolbar row with its own line under it: the content starts at the line.
  for (let a = controls.length ? controls[0].el.parentElement : null; a && a !== c; a = a.parentElement) {
    const cs = getComputedStyle(a), ar = a.getBoundingClientRect();
    if (ar.height > 64) break;
    if (cs.borderBottomStyle !== 'none' && parseFloat(cs.borderBottomWidth) > 0 && cs.borderBottomColor !== 'rgba(0, 0, 0, 0)') { const lineTop = ar.bottom - parseFloat(cs.borderBottomWidth); if (lineTop >= bottom - 0.5) { nextTop = nextTop == null ? lineTop : Math.min(nextTop, lineTop); } break; }
  }
  return {
    kind,
    rowTop: f(top - cr.top),
    rowH: f(bottom - top),
    ctlTops: [...new Set(controls.map(i => f(i.r.top - cr.top)))],
    ctlHs: [...new Set(controls.map(i => f(i.r.height)))],
    left: inRowSolid.length ? f(Math.min(...inRowSolid.map(i => edge(i)[0])) - cr.left) : null,
    leftIcon: (() => { if (!inRowSolid.length) return null; const first = inRowSolid.slice().sort((a, b) => edge(a)[0] - edge(b)[0])[0]; return isIcon(first) ? iconFrame(first).map(x => f(x - cr.left)) : null; })(),
    right: inRowSolid.length ? f(cr.right - Math.max(...inRowSolid.map(i => edge(i)[1]))) : null,
    gapBelow: nextTop == null ? null : f(nextTop - bottom),
    // A breadcrumb trail (its controls inside a <nav>) grows from the left: it
    // must not pass the 8px line on the right, but need not reach it.
    trail: controls.length > 0 && controls.every(i => !!i.el.closest('nav')),
    next: below.length ? d(below.sort((a, b) => a.r.top - b.r.top)[0].el) : null,
    row: d(row), width: Math.round(cr.width)
  };
};
// In-page: painted things cut at their top or bottom by a box that clips.
globalThis.__ctFindCuts = function (c) {
  const out = [];
  const d = el => el.tagName.toLowerCase() + (el.classList.length ? '.' + [...el.classList].slice(0, 2).join('.') : '');
  const painted = el => {
    if (el.matches('input, button, select, textarea, [role=button]')) return true;
    for (const n of el.childNodes) if (n.nodeType === 3 && n.data.trim()) return true;
    const cs = getComputedStyle(el);
    if (cs.borderTopStyle !== 'none' && parseFloat(cs.borderTopWidth) > 0 && cs.borderTopColor !== 'rgba(0, 0, 0, 0)') return true;
    if (cs.webkitMaskImage && cs.webkitMaskImage !== 'none') return true;
    return false;
  };
  for (const el of c.querySelectorAll('*')) {
    const cs = getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden' || +cs.opacity === 0) continue;
    if (el.closest('.monaco-editor, .xterm, canvas, svg')) continue; // the editor and terminals clip by design
    let r = el.getBoundingClientRect();
    if (r.width < 2 || r.height < 2 || !painted(el)) continue;
    // Inline text reports the font's whole box (taller than its line); its
    // letters sit in the line, so measure the line.
    const lh = parseFloat(cs.lineHeight);
    if (cs.display === 'inline' && lh && r.height > lh) {
      const trim = (r.height - lh) / 2;
      r = { top: r.top + trim, bottom: r.bottom - trim };
    }
    for (let a = el.parentElement; a && a !== c.parentElement; a = a.parentElement) {
      const as = getComputedStyle(a);
      if (as.overflowY === 'visible') continue;
      const ar = a.getBoundingClientRect();
      // Exact borders: clientTop / clientHeight round a 0.5px hairline.
      const bt = parseFloat(as.borderTopWidth) || 0, bb = parseFloat(as.borderBottomWidth) || 0;
      const bar = Math.max(0, a.offsetHeight - a.clientHeight - Math.round(bt + bb)); // a sideways scrollbar
      const top = ar.top + bt, bottom = ar.bottom - bb - bar;
      if (r.bottom <= top + 0.5 || r.top >= bottom - 0.5) break; // scrolled out of view
      const scrolls = a.scrollHeight > a.clientHeight + 1;
      const cutT = top - r.top, cutB = r.bottom - bottom;
      const small = a.clientHeight <= 64;
      const bad = (small && !scrolls && (cutT > 0.4 || cutB > 0.4)) || (cutT > 0.4 && a.scrollTop === 0);
      if (bad) {
        out.push(`${d(el)}${el.textContent.trim() ? ' "' + el.textContent.trim().slice(0, 18) + '"' : ''} loses ${cutT > 0.4 ? cutT.toFixed(1) + 'px at its top' : cutB.toFixed(1) + 'px at its bottom'} to ${d(a)}`);
        break;
      }
    }
    // Sideways (part100): a control pushed past the right or left edge of a
    // box that hides its overflow and does not scroll sideways can't be
    // reached — the Sequence Diagram's toolbar never wrapped, so in a 225px
    // panel its Sync Scroll and Copy Mermaid ran under the panel's edge.
    // Sliders too (part103: the Terminal's Precision slider ran past the
    // dock's edge unseen).  Real controls only (not `role=button` list rows): a long text or a
    // Call Trace row cut with "…", or a list that scrolls
    // sideways (D-123) is fine.
    if (!el.matches('input, button, select, textarea, [role=switch], [role=slider]')) continue;
    const rr = el.getBoundingClientRect();
    for (let a = el.parentElement; a && a !== c.parentElement; a = a.parentElement) {
      const as = getComputedStyle(a);
      // A box that scrolls sideways with its bar shown (the panes draw one,
      // ui/panel_scrollbars.nim) keeps the control within reach: the
      // Variables rows below ~180px (D-120).  One that hides its bar
      // (`scrollbar-width: none`) does not: the Sequence Diagram's counters
      // scrolled out of sight that way until part103.
      if ((as.overflowX === 'auto' || as.overflowX === 'scroll') && as.scrollbarWidth !== 'none') break;
      if (as.overflowX !== 'hidden' && as.overflowX !== 'clip') continue;
      const ar = a.getBoundingClientRect();
      const left = ar.left + (parseFloat(as.borderLeftWidth) || 0);
      const right = ar.right - (parseFloat(as.borderRightWidth) || 0);
      const cutR = rr.right - right, cutL = left - rr.left;
      if (cutR > 0.5 || cutL > 0.5) {
        out.push(`${d(el)}${el.textContent.trim() ? ' "' + el.textContent.trim().slice(0, 18) + '"' : ''} loses ${cutR > 0.5 ? Math.min(cutR, rr.width).toFixed(1) + 'px at its right' : Math.min(cutL, rr.width).toFixed(1) + 'px at its left'} to ${d(a)}`);
        break;
      }
    }
  }
  return out;
};
// In-page: texts broken into words beside a neighbour (rule 6, D-125).
// A text counts when it has two or more lines, its row is a flex row, a
// neighbour (text, or anything wider than an icon) sits beside it on the
// same line, and the text on one line would fit in the row's width.
globalThis.__ctFindSqueezes = function (c) {
  const vis = el => { const cs = getComputedStyle(el); if (cs.visibility === 'hidden' || cs.display === 'none' || +cs.opacity === 0) return false; const r = el.getBoundingClientRect(); return r.width > 1 && r.height > 1; };
  const ownText = el => [...el.childNodes].filter(n => n.nodeType === 3 && n.data.trim());
  const lineCount = el => { const tops = new Set(); for (const n of ownText(el)) { const rg = document.createRange(); rg.selectNodeContents(n); for (const r of rg.getClientRects()) if (r.width > 1) tops.add(Math.round(r.top)); } return tops.size; };
  const oneLineWidth = el => { const old = el.style.whiteSpace; el.style.whiteSpace = 'nowrap'; const rg = document.createRange(); rg.selectNodeContents(el); const w = rg.getBoundingClientRect().width; el.style.whiteSpace = old; return w; };
  const isRow = el => { const cs = getComputedStyle(el); return /flex/.test(cs.display) && !cs.flexDirection.startsWith('column'); };
  const inner = el => { const cs = getComputedStyle(el); return el.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight); };
  const d = el => el.tagName.toLowerCase() + (el.classList.length ? '.' + [...el.classList].slice(0, 2).join('.') : '');
  const skip = el => el.closest('.monaco-editor, .xterm, svg, canvas');
  const found = new Map();
  const scan = (root, at) => {
    for (const el of root.querySelectorAll('*')) {
      const par = el.parentElement;
      if (!par || skip(el) || !ownText(el).length || !isRow(par) || !vis(el)) continue;
      const n = lineCount(el);
      if (n < 2) continue;
      const er = el.getBoundingClientRect();
      const sib = [...par.children].find(s => { if (s === el || !vis(s)) return false; const r = s.getBoundingClientRect(); return r.top < er.bottom - 2 && r.bottom > er.top + 2 && (r.left >= er.right - 1 || r.right <= er.left + 1) && (s.textContent.trim() || r.width > 20); });
      if (!sib || oneLineWidth(el) > inner(par) + 0.5) continue;
      const text = el.textContent.trim().replace(/\s+/g, ' ').slice(0, 40);
      const key = d(el) + '|' + text;
      if (!found.has(key)) found.set(key, `${d(el)} "${text}" breaks into ${n} lines beside ${d(sib)}${at}`);
    }
  };
  scan(c, '');
  const rows = [...c.querySelectorAll('*')].filter(el => !skip(el) && vis(el) && isRow(el) && [...el.children].filter(vis).length >= 2 && el.textContent.trim().length > 3);
  for (const row of rows) {
    const old = row.getAttribute('style');
    for (const w of [320, 240, 180]) {
      if (row.getBoundingClientRect().width <= w) continue;
      row.style.width = w + 'px'; row.style.maxWidth = w + 'px'; row.style.minWidth = '0';
      scan(row.parentElement || row, ` (row at ${w}px)`);
    }
    if (old == null) row.removeAttribute('style'); else row.setAttribute('style', old);
  }
  return [...found.values()];
};

// In-page: the scrollbar runs up beside a header (rule 7).  A header is the
// panel's toolbar row (its first control, 8px down) or a row pinned at the
// top of a scrolling box (position: sticky, top 0: Low Level Code's header,
// the Sequence Diagram's participants, the Tests panel's columns).
//  - A toolbar that scrolls away with the content (not pinned) breaks the
//    rule when it shares its scrolling box with content: the box's bar runs
//    from the panel's top, beside it.
//  - A pinned header is fine when the drawn bar starts under it: the list is
//    filled with a tall block and scrolled 1px so the bar shows, and its top
//    is measured against the header's bottom.
// Checked whether or not the list overflows now: it will once it fills.
globalThis.__ctFindScrollOverHeader = async function (c) {
  const out = [];
  const vis = el => { const cs = getComputedStyle(el); if (cs.visibility === 'hidden' || cs.display === 'none' || +cs.opacity === 0) return false; const r = el.getBoundingClientRect(); return r.width > 1 && r.height > 1; };
  const d = el => el.tagName.toLowerCase() + (el.classList.length ? '.' + [...el.classList].slice(0, 2).join('.') : '');
  const say = el => d(el) + (el.textContent.trim() ? ' "' + el.textContent.trim().replace(/\s+/g, ' ').slice(0, 18) + '"' : '');
  const scrolls = el => /(auto|scroll|overlay)/.test(getComputedStyle(el).overflowY);
  const pinned = el => { const cs = getComputedStyle(el); return cs.position === 'sticky' && parseFloat(cs.top) === 0; };
  const frame = () => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
  const cr = c.getBoundingClientRect();
  const headers = [];
  const ctl = [...c.querySelectorAll('input, button, select, textarea, [role=tab]')].filter(el => vis(el) && !el.closest('.monaco-editor, .xterm')).sort((x, y) => x.getBoundingClientRect().top - y.getBoundingClientRect().top)[0];
  if (ctl && ctl.getBoundingClientRect().top - cr.top <= 16) headers.push(ctl);
  for (const el of c.querySelectorAll('*')) if (!el.closest('.monaco-editor, .xterm') && vis(el) && pinned(el) && (el.textContent.trim() || el.children.length)) headers.push(el);
  const seen = new Set();
  for (const h of headers) {
    for (let a = h.parentElement; a && a !== c.parentElement; a = a.parentElement) {
      if (!scrolls(a)) continue;
      // a scrolling box no taller than the header row is the header's own (a
      // tab strip that scrolls sideways), not the panel's list
      if (a.getBoundingClientRect().bottom - h.getBoundingClientRect().bottom < 48) continue;
      if (seen.has(a)) break;
      seen.add(a);
      let top = h; while (top.parentElement !== a) top = top.parentElement;
      // Group headers pinned while their group scrolls past (Unified Diff's
      // file headers) are part of the list, not a header over it.
      const group = el => el.classList.length && a.querySelectorAll('.' + CSS.escape(el.classList[0])).length > 1;
      const pin = [h, top].find(pinned);
      if (pin) {
        if (group(pin)) break;
        // fill the list, scroll it, measure the bar the app draws
        const spacer = document.createElement('div');
        spacer.style.cssText = 'height:4000px;flex:none;width:1px';
        const was = a.scrollTop;
        a.appendChild(spacer); await frame();
        a.scrollTop = was + 1; await frame();
        const bar = (a.ctScrollMirrors || []).find(t => t.classList.contains('ct-panel-scrollbar') && t.classList.contains('vertical') && getComputedStyle(t).display !== 'none') ||
          (a.ctScrollMirrors || []).find(t => t.classList.contains('ct-list-scrubber') && getComputedStyle(t).display !== 'none');
        const barTop = bar ? bar.getBoundingClientRect().top : null, headBottom = pin.getBoundingClientRect().bottom;
        spacer.remove(); a.scrollTop = was; await frame();
        if (barTop != null && barTop < headBottom - 0.5) out.push(`the bar of ${d(a)} starts ${(headBottom - barTop).toFixed(1)}px above the bottom of its pinned header ${say(pin)}`);
        break;
      }
      // The header and the content share this box only when the box's child
      // that holds the header has a neighbour with content that is not a
      // list scrolling on its own (Build's output, Find in Files' results
      // scroll inside the panel: the outer box is only a fallback, never
      // scrolls, and draws no bar).
      const shares = [...a.children].some(k => k !== top && vis(k) && getComputedStyle(k).position !== 'absolute' && !scrolls(k) && (k.textContent.trim() || k.children.length));
      if (shares) out.push(`${say(h)} scrolls with the content inside ${d(a)}: its scrollbar runs up beside the header`);
      break;
    }
  }
  return out;
};

globalThis.__ctPanelRules = function (m) {
  // The absolute rules (D-121).  Returns the broken ones.
  const bad = [];
  if (m.empty) return [...(m.cuts || []).map((x) => `cut: ${x}`), ...(m.scrollOver || []).map((x) => `scrollbar over the header (rule 7): ${x}`)];
  const near = (a, b) => Math.abs(a - b) <= 0.5;
  if (!near(m.rowTop, 8)) bad.push(`first row ${m.rowTop}px below the top (rule: 8)`);
  if (m.kind === 'toolbar') {
    for (const h of m.ctlHs) if (!near(h, 24)) { bad.push(`toolbar controls ${m.ctlHs.join('/')}px tall (rule: 24)`); break; }
    if (m.ctlTops.length > 1) bad.push(`toolbar controls not on one line (tops ${m.ctlTops.join('/')})`);
    if (m.gapBelow != null && !near(m.gapBelow, 8)) bad.push(`${m.gapBelow}px from the toolbar to the content (rule: 8)`);
    if ((m.trail ? m.right < 7.5 : !near(m.right, 8)) && m.width >= 300) bad.push(`toolbar ends ${m.right}px from the right (rule: 8)`);
  }
  // An icon first: the 8px line falls inside its drawn frame (D-24).
  const iconOk = m.leftIcon && m.leftIcon[0] <= 8.5 && m.leftIcon[1] >= 7.5;
  for (const cut of m.cuts || []) bad.push(`cut: ${cut}`);
  for (const sq of m.squeezes || []) bad.push(`squeezed (rule 6, D-125): ${sq}`);
  for (const sc of m.scrollOver || []) bad.push(`scrollbar over the header (rule 7): ${sc}`);
  if (!iconOk && m.left != null && m.width >= 200 && m.left < m.width / 2 && !near(m.left, 8) && !(m.kind === 'content' && m.left > 8 && m.left <= 32)) bad.push(`first row's text starts ${m.left}px from the left (rule: 8)`);
  return bad;
};

}

/** The panels of the layout, by `Content` (common_types/.../frontend.nim). */
const LAYOUT_PANELS = {
  Variables: 4, CallTrace: 6, EventLog: 8, Files: 9, PointList: 16, Scratchpad: 17,
  LowLevelCode: 18, TraceLog: 22, TerminalOutput: 24, Shell: 25, StepList: 33,
  AgentActivity: 35, VCS: 41, UnifiedDiff: 46, Verification: 47, TestResults: 48,
  Constraints: 49, CellHistory: 50, SequenceDiagram: 51, CI: 52, CiLog: 53,
  Extensions: 54, ValueOrigin: 56, Repl: 10,
};

/** The panels of the bottom strip, by their strip tab's label. */
const STRIP_PANELS = ["BUILD", "PROBLEMS", "FIND IN FILES", "REQUESTS"];

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function auditLayoutPanel(page, name, kind) {
  const wasOpen = await page.evaluate((k) => {
    const o = window.data && window.data.ui.componentMapping[k];
    return !!(o && Object.keys(o).length);
  }, kind);
  if (!wasOpen) {
    const opened = await page.evaluate((k) => {
      const open = Object.keys(window).find((n) => /^openLayoutTab__/.test(n));
      if (!open) return "no openLayoutTab in the page";
      try { window[open](window.data, k, -1, false, "", 0, ""); return null; } catch (e) { return String(e).slice(0, 80); }
    }, kind);
    if (opened) return { name, skipped: opened };
    await sleep(1500);
  }
  const prep = await page.evaluate((k) => {
    const o = window.data.ui.componentMapping[k];
    const ids = o ? Object.keys(o) : [];
    if (!ids.length) return "did not open in this recording";
    const li = o[ids[0]].layoutItem;
    if (!li) return "not in the layout (docked)";
    try { li._parent.setActiveComponentItem(li, false); } catch (e) { /* already active */ }
    return null;
  }, kind);
  if (prep) return { name, skipped: prep };
  await sleep(600);
  // Rule 5 at the panel's own place in the layout, before filling the window.
  const placeCuts = await page.evaluate((k) => {
    const el = Object.values(window.data.ui.componentMapping[k])[0].layoutItem._element;
    const c = el.classList.contains("lm_content") ? el : (el.querySelector(".lm_content") || el.closest(".lm_content") || el);
    return { cuts: globalThis.__ctFindCuts(c).map((x) => x + " (in its place)"), squeezes: globalThis.__ctFindSqueezes(c).map((x) => x + " (in its place)") };
  }, kind);
  const full = await page.evaluate((k) => {
    const li = Object.values(window.data.ui.componentMapping[k])[0].layoutItem;
    try { if (!li._parent.isMaximised) li._parent.toggleMaximise(); } catch (e) { return "cannot fill the window"; }
    return null;
  }, kind);
  if (full) return { name, skipped: full };
  await sleep(900);
  const r = await page.evaluate(async ([k, placeCuts]) => {
    const li = Object.values(window.data.ui.componentMapping[k])[0].layoutItem;
    const el = li._element;
    const c = el.classList.contains("lm_content") ? el : (el.querySelector(".lm_content") || el.closest(".lm_content") || el);
    const m = globalThis.__ctMeasurePanel(c);
    m.cuts = [...new Set([...placeCuts.cuts, ...globalThis.__ctFindCuts(c)])];
    m.squeezes = [...new Set([...placeCuts.squeezes, ...globalThis.__ctFindSqueezes(c)])];
    m.scrollOver = await globalThis.__ctFindScrollOverHeader(c);
    return { m, broken: globalThis.__ctPanelRules(m) };
  }, [kind, placeCuts]);
  await page.evaluate(([k, wasOpen]) => {
    const li = Object.values(window.data.ui.componentMapping[k])[0].layoutItem;
    try { if (li._parent.isMaximised) li._parent.toggleMaximise(); } catch (e) { /* not maximised */ }
    if (!wasOpen) { try { li.close ? li.close() : li.remove(); } catch (e) { /* leave it */ } }
  }, [kind, wasOpen]);
  await sleep(300);
  return Object.assign({ name }, r);
}

async function auditStripPanel(page, label) {
  const tab = page.locator(".auto-hide-strip-tab-label", { hasText: new RegExp("^" + label + "$") }).first();
  if (!(await tab.count())) return { name: label, skipped: "no strip tab" };
  const wasOpen = await page.evaluate((label) => {
    const t = [...document.querySelectorAll(".auto-hide-strip-tab-label")].find((x) => x.textContent.trim() === label);
    return !!(t && t.closest(".auto-hide-strip-tab").matches(".active, .open, .docked-open, [aria-selected=true]")) && !!document.querySelector(".auto-hide-docked.docked-open");
  }, label);
  if (!wasOpen) { await tab.click(); await sleep(1500); }
  const r = await page.evaluate(async () => {
    const d = document.querySelector(".auto-hide-docked.docked-open");
    if (!d) return null;
    const handle = d.querySelector(".auto-hide-docked-resize-handle");
    const hh = handle ? handle.getBoundingClientRect().height : 0;
    const inner = [...d.children].find((k) => k !== handle);
    const m = globalThis.__ctMeasurePanel(inner);
    m.cuts = globalThis.__ctFindCuts(inner);
    m.squeezes = globalThis.__ctFindSqueezes(inner);
    m.scrollOver = await globalThis.__ctFindScrollOverHeader(inner);
    if (!m.empty) m.rowTop -= hh; // measured from the panel's visible top, under the drag edge
    return { m, broken: globalThis.__ctPanelRules(m) };
  });
  if (!wasOpen) { await tab.click(); await sleep(600); }
  return r ? Object.assign({ name: label }, r) : { name: label, skipped: "did not open" };
}

function report(results) {
  const lines = [];
  let broken = 0;
  for (const r of results) {
    if (r.skipped) { lines.push(`  -    ${r.name}: not checked (${r.skipped})`); continue; }
    if (r.m.empty && !(r.broken && r.broken.length)) { lines.push(`  -    ${r.name}: only its empty message`); continue; }
    const m = r.m;
    if (m.empty) { broken++; lines.push(`  FAIL ${r.name}: only its empty message`); for (const x of r.broken) lines.push(`         - ${x}`); continue; }
    const facts = `first row ${m.rowTop}px down, ${m.kind === "toolbar" ? "controls " + m.ctlHs.join("/") + "px, " : ""}` +
      // A row whose items all sit at the right end (a lone right-aligned
      // button) is measured from the right edge, as its rule is.
      `${m.left < m.width / 2 || m.right == null ? m.left + "px in" : m.right + "px in from the right"}, ` +
      `${m.gapBelow == null ? "" : m.gapBelow + "px to the content"}`;
    if (r.broken.length) {
      broken++;
      lines.push(`  FAIL ${r.name}: ${facts}`);
      for (const b of r.broken) lines.push(`         - ${b}`);
    } else {
      lines.push(`  ok   ${r.name}: ${facts}`);
    }
  }
  return { text: lines.join("\n"), broken };
}

async function main() {
  const i = process.argv.indexOf("--port");
  const port = i > 0 ? process.argv[i + 1] : process.env.CT_CDP_PORT;
  if (!port) { console.error("usage: node ci/test/panel-spacing.cjs --port <remote-debugging-port>"); process.exit(2); }
  const browser = await loadChromium().connectOverCDP(`http://localhost:${port}`);
  const page = browser.contexts()[0].pages().find((p) => /index\.html/.test(p.url()));
  if (!page) { console.error("panel-spacing: no CodeTracer window on port " + port); process.exit(2); }
  await page.evaluate(installMeasure);
  const results = [];
  for (const [name, kind] of Object.entries(LAYOUT_PANELS)) results.push(await auditLayoutPanel(page, name, kind));
  for (const label of STRIP_PANELS) results.push(await auditStripPanel(page, label));
  const { text, broken } = report(results);
  console.log("Panel spacing (D-121):\n" + text);
  console.log(broken ? `\n${broken} panel(s) break the panel spacing rules.` : "\nEvery panel checked keeps the panel spacing rules.");
  await browser.close();
  process.exit(broken ? 1 : 0);
}

if (require.main === module) main().catch((e) => { console.error(e); process.exit(2); });

module.exports = { installMeasure, LAYOUT_PANELS, STRIP_PANELS };
