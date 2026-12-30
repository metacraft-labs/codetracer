/**
 * Every way markup or code can enter this renderer's DOM, and what keeps each
 * one shut.
 *
 * CodeTracer's whole purpose is replaying UNTRUSTED programs, and its renderer
 * is an Electron renderer running with `nodeIntegration: true` — markup that
 * executes there is not a defaced page.  Eight sinks put strings that are not
 * markup into `innerHTML`; the first three are the ones a triage trail led to,
 * and the rest were found by pinning the population rather than by looking:
 *
 *  1. `renderer.nim`'s file-conflict dialog interpolated a workspace `path`
 *     into `overlay.innerHTML`.  `<`, `>`, `"` and `'` are all legal POSIX
 *     filename characters, and the path arriving on `CODETRACER::change-file`
 *     is either a watched source file (`index/config.nim:108`) or a string an
 *     ACP agent put in a `tool_call_update` (`ipc_subsystems/acp_ipc.nim:413`,
 *     forwarded with no filesystem check at all).
 *
 *  2. Both copies of `showContextMenu` — `renderer.nim` and
 *     `viewmodel/views/context_menu_bridge.nim` — assigned `option.name` and
 *     `option.hint` to `innerHTML`.  Most labels are literals.  Not all:
 *     `isonim_state_view.nim`'s "Switch process: <role>" carries a `role` or
 *     `recordingId` copied verbatim out of a shipped `session.toml`
 *     (`db-backend/src/session_manifest.rs`'s `unquote` is the only content
 *     check there is, and 1- and 2-trace manifests have no role whitelist),
 *     and `panel_transfer.nim:151` carries a window title.
 *
 *  3. `ui/build.nim` puts `ansi_up` output into `innerHTML` on purpose — the
 *     `<span>` colour runs are the point.  That is safe ONLY because
 *     `ansi_up` 6.0.6 initialises `_escape_html = true`.  (The terminal
 *     output pane was the second such sink until PLAT-52: its fragments now
 *     carry decoded SGR attributes and the view builds `<span style>`s with
 *     TEXT nodes, so a program's output never reaches `innerHTML` there.)
 *     Nothing pinned it.  `escape_html = false` is one line, and the library
 *     offers it.
 *
 *  4. `ui/layout.nim` wrote the GoldenLayout editor tab title with `innerHTML`
 *     and interpolated a panel label into an unquoted `id=`; `ui/auto_hide.nim`
 *     wrote the auto-hide overlay title the same way.  All three carry a
 *     native absolute path.  None of them was on the list this file was
 *     written for — arm S found them.
 *
 *  5. `ui/low_level_code.nim` wrote A LINE OF THE RECORDED PROGRAM'S OWN
 *     SOURCE into `innerHTML`, and `ui/shell.nim` wrote a summary built from
 *     a recorded command line, a binary path and a linker error message.
 *     `ui/auto_hide_overlay.nim` exported a caller-less proc whose whole body
 *     was `contentEl.innerHTML = html`.  Arm S3 found all three by counting.
 *
 *  6. `ShellFacade.openExternalUrl`'s "implementations must refuse anything
 *     but http/https/mailto" was a DOC COMMENT, honoured by one of the two
 *     implementations that can open anything.  Arm S5.
 *
 * The fixes are `textContent` at 1, 2 and 4, `createElement` + `setAttribute`
 * for the `id=`, and an explicit `escape_html = true` in `lib/ansi_html.nim`
 * at 3.  This file is what keeps them.
 *
 * Arm S2 covers the sinks that are fine BECAUSE their input cannot vary, and
 * asserts the thing that makes it so — an `int` field type, a literal frame
 * list, a closed set of call sites over four `const`s.  "It is a literal
 * today" is exactly the reasoning that missed 4.
 *
 * Arms S3-S5 are the bounded negative.  S3 pins the WHOLE `innerHTML`
 * population — every direct write triaged — so an additional write is a red
 * run. S2 separately closes the renderer API calls that also write markup.
 * S3 pins direct writes as a TABLE of files and a TRANSCRIPT
 * of the live writes, not as a count, so the red run names the
 * file that grew and quotes the line that did it: a budget whose failure
 * cannot say what it found is a budget the next reader bumps.  S4 sweeps the
 * other ways in (`outerHTML`,
 * `insertAdjacentHTML`, `document.write`, `srcdoc`, `<webview>`, `eval`,
 * `new Function`, string-bodied timers, karax's `verbatim`) and finds none,
 * with each pattern proved against a sample so an empty result cannot be an
 * empty pattern.  S5 pins the URL and code-execution reach that does exist.
 *
 * EVERY negative below has a positive twin through the same code path: for
 * each hostile value, the PRE-FIX sink is exercised on the same DOM and MUST
 * render the payload.  A harness that stopped observing anything would fail
 * those immediately, so "renders nothing" can never pass vacuously.
 *
 * Run (see `just test-frontend-js`):
 *   nim -d:chronicles_enabled=off -d:ctRenderer --out:PROBE js \
 *       src/frontend/tests/html_sinks_probe.nim
 *   node --no-warnings src/frontend/tests/htmlSinks.test.mjs PROBE
 */

import * as fs from 'node:fs';
import * as path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../../..');
const SELF = path.relative(REPO, fileURLToPath(import.meta.url));

// `just test-frontend-js` names a new, empty file here for each run, and this
// file writes it only at its very end (see the bottom). A marker that is
// missing or already written means it is not this run's, so the run stops.
if (process.env.CT_HTML_SINKS_DONE) {
  let early = -1;
  try { early = fs.statSync(process.env.CT_HTML_SINKS_DONE).size; } catch { /* missing */ }
  if (early !== 0) {
    console.error(`htmlSinks.test.mjs: the run marker ${process.env.CT_HTML_SINKS_DONE} must exist and be empty at the start`);
    process.exit(2);
  }
}
const probePath = process.argv[2];
if (!probePath || !fs.existsSync(probePath)) {
  console.error(
    `htmlSinks.test.mjs: needs the compiled html_sinks_probe.js as argv[2]; got ${probePath}`);
  process.exit(2);
}

// ---------------------------------------------------------------------------
// A real DOM.  jsdom, not karax's `-d:nodejs` emulation — the whole question
// is what an HTML parser does with these strings.
// ---------------------------------------------------------------------------

const { JSDOM } = require(path.join(REPO, 'node_modules/jsdom'));
const { AnsiUp } = require(path.join(REPO, 'node_modules/ansi_up/ansi_up.js'));

const dom = new JSDOM(
  '<!DOCTYPE html><html><body><div id="context-menu-container"></div></body></html>',
  { url: 'http://localhost' });
globalThis.window = dom.window;
globalThis.document = dom.window.document;
// Node 22 exposes `navigator` as a getter-only global, so a plain assignment
// throws before a single assertion runs.  Node 20 allows it — which is why
// this has to be written the awkward way rather than the way that worked
// locally.  (`monaco-env.mjs` carries the same dance.)
try { delete globalThis.navigator; } catch { /* not configurable: ignore */ }
Object.defineProperty(globalThis, 'navigator', {
  value: dom.window.navigator, writable: true, configurable: true,
});
// `frontend_imports.js` does `window.AnsiUp = ansi_up.AnsiUp` for the bundle;
// the probe's `new AnsiUp` resolves through the same global.
globalThis.AnsiUp = AnsiUp;

// `types.nim` dumps its api tables to the console at import time.  Silence
// that, and only that.
const realLog = console.log;
console.log = () => {};
require(probePath);
console.log = realLog;

// The DataTables the bundle ships (`frontend_imports.js` requires
// `datatables.net`), bound to this jsdom window: its CommonJS entry builds
// itself on the global `window` set above, through the same `jquery`.
const DataTable = require(path.join(REPO, 'node_modules/datatables.net'));
// DataTables reports a cell it cannot fill through `errMode`, by default a
// bare `alert()`, which Node does not have. Kept here instead, and asserted
// empty in arm D: the shipped columns fill every cell.
const dataTablesWarnings = [];
DataTable.ext.errMode = (settings, techNote, message) => { dataTablesWarnings.push(message); };

const doc = dom.window.document;
const menuContainer = doc.getElementById('context-menu-container');

// ---------------------------------------------------------------------------
// Test framework (same shape as the sibling `*.test.mjs` files)
// ---------------------------------------------------------------------------

let passed = 0;
let failed = 0;

function assert(condition, message) {
  if (condition) {
    passed++;
    console.log(`\x1b[32m  ok\x1b[0m ${message}`);
  } else {
    failed++;
    console.log(`\x1b[31m  FAIL\x1b[0m ${message}`);
  }
}

function assertEqual(actual, expected, message) {
  assert(
    actual === expected,
    `${message} \x1b[2m(expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)})\x1b[0m`);
}

function describe(name) {
  console.log(`\n\x1b[1m${name}\x1b[0m`);
}

/** Elements that can carry or become a payload once parsed. */
const PAYLOAD_SELECTOR = 'img,svg,script,iframe,form,math,style,template,noscript,object,embed,a';

function payloadElements(el) {
  return el.querySelectorAll(PAYLOAD_SELECTOR).length;
}

/**
 * Does anything under `el` carry a real `on*` ATTRIBUTE?
 *
 * Deliberately not a regex over `el.innerHTML`: the serialisation of an
 * escaped text node still reads `... onerror=alert(1)&gt;`, so a regex there
 * reports a handler over a DOM that has none, and every fixed site "fails".
 * Attribute names are the only thing that distinguishes markup from text.
 */
function hasEventHandlerAttr(el) {
  for (const node of el.querySelectorAll('*')) {
    for (const attr of node.attributes) {
      if (/^on/i.test(attr.name)) return true;
    }
  }
  return false;
}

/** Render `html` through the PRE-FIX sink, in this same document. */
function renderAsMarkup(html) {
  const scratch = doc.createElement('div');
  scratch.innerHTML = html;
  return scratch;
}

// ---------------------------------------------------------------------------
// The corpora.  Each entry names the origin that can carry it.
// ---------------------------------------------------------------------------

/** Site 1 — paths.  Origin: a watched source file, or an ACP `filepath`. */
const HOSTILE_PATHS = {
  'a workspace source file named with an img payload':
    '/home/u/proj/<img src=x onerror=alert(1)>/main.rs',
  'a directory named with an svg payload':
    '/tmp/<svg onload=alert(1)>/lib.rs',
  'an ACP tool_call_update filepath that is pure markup':
    '<script>alert(1)</script>',
  'a path component that is an iframe':
    '/home/u/<iframe src="javascript:alert(1)">/x.rs',
};
const HOSTILE_PATH_COUNT = 4;

/** Site 2 — menu labels.  Origin named per entry. */
const HOSTILE_LABELS = {
  'session.toml role, via "Switch process:" (isonim_state_view.nim:313)':
    'Switch process: <img src=x onerror=alert(1)>',
  'session.toml recording_id, the label fallback when role is empty':
    'Switch process: <svg onload=alert(1)>',
  'a window title, via "Send to:" (panel_transfer.nim:151)':
    'Send to: <iframe src="javascript:alert(1)">',
  'a trace value expression, via "Add ... to scratchpad" (editor.nim:1497)':
    'Add <img src=x onerror=alert(1)> to scratchpad',
};
const HOSTILE_LABEL_COUNT = 4;

/** Site 3 — program output.  Origin: the recorded program's own stdout. */
const HOSTILE_OUTPUT = {
  'program stdout that is an img payload':
    '<img src=x onerror=alert(1)>',
  'program stdout that tries to close ansi_up\'s own span first':
    '</span><img src=x onerror=alert(1)>',
  'ANSI-coloured output wrapping a script tag':
    '\x1b[31m<script>alert(1)</script>\x1b[0m',
  'program stdout with an inline handler':
    '<div onclick=alert(1)>click</div>',
};
const HOSTILE_OUTPUT_COUNT = 4;

/**
 * Site 10 — the results table under a log point.  Origin: a row's `content`
 * as the backend builds it from the recording (`name=value ` per logged
 * expression, `name=<error: msg> `, or `<error: msg>`): the names, the
 * values and the error text are all the trace's.  Each cell must read exactly
 * as written (Event-Log-Pane.md, "Every cell built from recorded data is
 * shown as text").  Plain bold and italic markup: what is checked is that
 * each cell shows its recorded text as text.
 */
const RECORDED_TRACE_CONTENT = {
  'a logged value carrying bold markup': 'a<b>c</b>',
  'an error row as the backend writes it': '<error: x>',
  'a name=value whose recorded string is italic markup': 'name="<i>v</i>" ',
  'a logged value that starts with a closing cell tag': '</td><b>x</b>',
  'a logged value that already looks escaped, which must not be decoded':
    'a &lt;b&gt; & "c" \'d\'',
};
const RECORDED_TRACE_CONTENT_COUNT = 5;

// ---------------------------------------------------------------------------

console.log('\x1b[1mRenderer HTML sinks — path, menu label, program output\x1b[0m');

describe('C. Controls — the DOM is real, the probe is the shipped code');

// If this fails every "renders no element" assertion below is free.
{
  const control = renderAsMarkup('<img src=x onerror=alert(1)>');
  assertEqual(payloadElements(control), 1,
    'jsdom parses markup assigned to innerHTML (the harness can see a payload)');
}

for (const name of ['__ctFileConflictOverlay', '__ctFileConflictMarkup',
                    '__ctShowContextMenu', '__ctAnsiToHtml', '__ctAnsiEscapeFlag',
                    '__ctTraceTableColumns', '__ctTraceTableTextRender']) {
  assertEqual(typeof globalThis[name], 'function',
    `the compiled probe published ${name}`);
}

assert(menuContainer !== null,
  'the document has the #context-menu-container the shipped menu renders into');

// The bundle claim for site 3: the instance the probe constructs is the class
// the shipped bundle puts on `window`.
{
  const frontendImports = fs.readFileSync(
    path.join(REPO, 'src/frontend/frontend_imports.js'), 'utf8');
  assert(/^import \* as ansi_up from 'ansi_up';$/m.test(frontendImports),
    "the shipped bundle's entry imports the ansi_up package tested here");
  assert(/^window\.AnsiUp = ansi_up\.AnsiUp;$/m.test(frontendImports),
    'and publishes it as the `AnsiUp` global both call sites construct');
  const indexHtml = fs.readFileSync(path.join(REPO, 'src/frontend/index.html'), 'utf8');
  assert(indexHtml.includes('public/dist/frontend_bundle.js'),
    'index.html loads that bundle');
}

// Canary on the pin.  The product now sets this explicitly, but if upstream
// ever flips the default this line is the one that says so.
assertEqual(new AnsiUp().escape_html, true,
  "ansi_up's own constructor default is still escape_html = true");

describe(`A. The file-conflict dialog — ${HOSTILE_PATH_COUNT} hostile paths`);

// The shipped markup constant, read back out of the product.
const dialogMarkup = globalThis.__ctFileConflictMarkup();
assert(!dialogMarkup.includes('{'),
  'the dialog markup is a constant — it interpolates nothing');
assert(dialogMarkup.includes('<span class="file-conflict-dialog-path"></span>'),
  'and it carries an empty placeholder element for the path');

let checkedPaths = 0;
for (const [name, value] of Object.entries(HOSTILE_PATHS)) {
  // The PRE-FIX sink: exactly what `renderer.nim` used to do — the same
  // markup with the path spliced in where the placeholder now sits.
  const before = renderAsMarkup(
    dialogMarkup.replace('<span class="file-conflict-dialog-path"></span>', value));
  // The shipped builder.
  const after = globalThis.__ctFileConflictOverlay(value);
  checkedPaths++;

  // The demonstration, and the positive twin of the two assertions after it.
  assert(payloadElements(before) > 0 || hasEventHandlerAttr(before),
    `${name}: the PRE-FIX interpolation DOES render it as markup`);

  assertEqual(payloadElements(after), 0,
    `${name}: the shipped dialog renders no element from it`);
  assert(!hasEventHandlerAttr(after),
    `${name}: the shipped dialog renders no event-handler attribute`);

  // "Renders nothing" would also be satisfied by a dialog that dropped the
  // path.  It must still SAY the path, as one text node.
  // Read through `?.`: a missing element has to REDDEN the two assertions
  // below, not throw past them.  A mutation arm that dies mid-suite reports a
  // state it never reached — see Verification-Harness-Traps §1.
  const pathEl = after.querySelector('.file-conflict-dialog-path');
  assert(pathEl !== null, `${name}: the dialog still has its path element`);
  assertEqual(pathEl?.textContent ?? null, value,
    `${name}: and shows the path verbatim, as text`);
  assertEqual(pathEl?.childNodes.length ?? -1, 1,
    `${name}: as exactly one node`);

  // The e2e locator in `file_conflicts.spec.ts` is `.file-conflict-dialog`
  // with text "changed on disk".  Keep it.
  const box = after.querySelector('.file-conflict-dialog');
  assert(box !== null && box.textContent.includes('changed on disk'),
    `${name}: the dialog the e2e locator looks for is still there`);
}
// Trap 4b: the corpus size is knowable, so assert the count.
assertEqual(checkedPaths, HOSTILE_PATH_COUNT,
  'every hostile path was rendered (no silent skip)');

describe(`B. The context menu — ${HOSTILE_LABEL_COUNT} hostile labels`);

const HOSTILE_HINT = '<img src=x onerror=alert(1)>';

let checkedLabels = 0;
for (const [name, value] of Object.entries(HOSTILE_LABELS)) {
  // PRE-FIX twin, same document: what `labelEl.innerHTML = option.name` did.
  const before = renderAsMarkup(value);
  assert(payloadElements(before) > 0,
    `${name}: the PRE-FIX innerHTML DOES render it as markup`);

  globalThis.__ctShowContextMenu(value, HOSTILE_HINT);
  checkedLabels++;

  const label = menuContainer.querySelector('.ct-menu-item-label');
  const hint = menuContainer.querySelector('.ct-menu-item-sublabel');

  assert(label !== null, `${name}: the shipped menu rendered a label element`);
  assertEqual(payloadElements(menuContainer), 0,
    `${name}: and the whole menu contains no element from the label`);
  assert(!hasEventHandlerAttr(menuContainer),
    `${name}: and no event-handler attribute`);
  assertEqual(label?.textContent ?? null, value,
    `${name}: the label reads verbatim, as text`);
  assertEqual(label?.childNodes.length ?? -1, 1,
    `${name}: as exactly one node`);
  assert(hint !== null && hint.textContent === HOSTILE_HINT,
    `${name}: the hint is text too`);
}
assertEqual(checkedLabels, HOSTILE_LABEL_COUNT,
  'every hostile label was rendered (no silent skip)');

describe(`C3. Program output through ansi_up — ${HOSTILE_OUTPUT_COUNT} hostile outputs`);

assertEqual(globalThis.__ctAnsiEscapeFlag(), true,
  'the product constructor leaves escape_html = true on the instance');

const unescaping = new AnsiUp();
unescaping.escape_html = false;

let checkedOutput = 0;
for (const [name, value] of Object.entries(HOSTILE_OUTPUT)) {
  const shipped = renderAsMarkup(globalThis.__ctAnsiToHtml(value));
  // The mutation twin: the same library, the same value, one flag flipped.
  // This is what site 3 becomes if anyone writes that line.
  const unsafe = renderAsMarkup(unescaping.ansi_to_html(value));
  checkedOutput++;

  assert(payloadElements(unsafe) > 0 || hasEventHandlerAttr(unsafe),
    `${name}: with escape_html = false it DOES render as markup`);

  assertEqual(payloadElements(shipped), 0,
    `${name}: through the product's converter it renders no element`);
  assert(!hasEventHandlerAttr(shipped),
    `${name}: and no event-handler attribute`);
  assert(shipped.textContent.includes(value.replace(/\x1b\[[0-9;]*m/g, '')),
    `${name}: and the output is still shown, as text`);
}
assertEqual(checkedOutput, HOSTILE_OUTPUT_COUNT,
  'every hostile output was rendered (no silent skip)');

// The `<span>`s are the reason this sink is `innerHTML` at all.  If escaping
// ever cost us them, the fix would be wrong in the other direction.
{
  const coloured = renderAsMarkup(globalThis.__ctAnsiToHtml('\x1b[31mred\x1b[0m'));
  assertEqual(coloured.querySelectorAll('span').length, 1,
    'ANSI colour still produces the <span> this sink exists for');
  assertEqual(coloured.textContent, 'red',
    'carrying the text and nothing else');
}

describe(`D. The results table under a log point — ${RECORDED_TRACE_CONTENT_COUNT} recorded outputs`);

// The test is the shipped column definitions (`ui/trace_table_cells.nim`,
// which `ui/trace.nim` passes to DataTables) on a REAL DataTables over this
// jsdom document, and the cells it actually builds
// (https://datatables.net/reference/option/columns.render).  The twin of each
// draw is the same columns without their `render`, on the same row: the
// control, which renders differently.
assertEqual(typeof DataTable, 'function',
  'the datatables.net package the bundle requires loaded over this jsdom window');

const traceColumns = [...globalThis.__ctTraceTableColumns()];
assertEqual(traceColumns.map((c) => c.data).join(','), 'directLocationRRTicks,content',
  'the shipped trace table has its two columns, ticks and content');
assert(traceColumns.every((c) => c.render === globalThis.__ctTraceTableTextRender),
  'and every column renders through the escaping traceTableTextRender');
const bareTraceColumns = traceColumns.map(({ render, ...rest }) => { void render; return rest; });

/**
 * Draw `rows` through a real DataTables with `columns`; return each row's
 * `<td>`s.  The product table is `serverSide`, which changes only WHERE the
 * rows come from (its `ajax` callback hands DataTables the `ct/updated-table`
 * response's `data`), not how a cell is rendered.
 */
function drawTraceTable(rows, columns) {
  const table = doc.createElement('table');
  doc.body.appendChild(table);
  const api = new DataTable(table, {
    data: rows, columns, paging: false, searching: false, ordering: false,
    info: false, deferRender: true,
  });
  const cells = [...table.querySelectorAll('tbody tr')]
    .map((tr) => [...tr.querySelectorAll('td')]);
  // Detach rather than destroy: `destroy()` restores the ORIGINAL markup,
  // and the cells read above are the ones DataTables built.
  table.remove();
  void api;
  return cells;
}

function checkTraceCell(name, shippedCell, bareCell, expected) {
  // The positive twin: a column without the renderer, same DataTables, same
  // row, does NOT show the recorded text: the parser makes an element of it.
  assert(bareCell !== undefined
      && (bareCell.querySelectorAll('*').length > 0
          || bareCell.textContent !== expected),
    `${name}: control: a column without the renderer renders differently`);
  assertEqual(shippedCell?.querySelectorAll('*').length ?? -1, 0,
    `${name}: the shipped column renders no element from it`);
  assert(shippedCell !== undefined && !hasEventHandlerAttr(shippedCell),
    `${name}: and no event-handler attribute`);
  assertEqual(shippedCell?.textContent ?? null, expected,
    `${name}: and reads exactly as recorded`);
}

let checkedTraceContent = 0;
for (const [name, content] of Object.entries(RECORDED_TRACE_CONTENT)) {
  const row = { directLocationRRTicks: 1200, content };
  const [[, shipped]] = drawTraceTable([row], traceColumns);
  const [[, bare]] = drawTraceTable([row], bareTraceColumns);
  checkTraceCell(name, shipped, bare, content);
  checkedTraceContent++;
}
assertEqual(checkedTraceContent, RECORDED_TRACE_CONTENT_COUNT,
  'every recorded trace output was rendered (no silent skip)');

// The tick column escapes too: no column relies on its field's type.
{
  const row = { directLocationRRTicks: '<b>7</b>', content: 'x=1 ' };
  const [[shipped]] = drawTraceTable([row], traceColumns);
  const [[bare]] = drawTraceTable([row], bareTraceColumns);
  checkTraceCell('a tick field carrying markup', shipped, bare, '<b>7</b>');
}

// The escaping must not cost an ordinary row anything.
{
  const [[ticks, content]] = drawTraceTable(
    [{ directLocationRRTicks: 1200, content: 'x=1 y=2 ' }], traceColumns);
  assertEqual(ticks?.textContent ?? null, '1200',
    'an ordinary row still shows its ticks');
  assertEqual(content?.textContent ?? null, 'x=1 y=2 ',
    'and its logged values');
  const [[, missing]] = drawTraceTable([{ directLocationRRTicks: 1 }], traceColumns);
  assertEqual(missing?.textContent ?? null, '',
    'and a row with no content draws an empty cell');
}
assertEqual(dataTablesWarnings.join(' | '), '',
  'and DataTables raised no warning drawing any of these rows');

describe('S. Source scan — the sinks stay written this way');

const SCAN_EXTENSIONS = new Set(['.nim', '.js', '.mjs', '.ts']);

// BUILD OUTPUT IS NOT SOURCE. `src/build-*/` and any `dist/` are produced by
// `just build-once` and are git-ignored (`.gitignore` carries `build-*/` and
// `dist/`). They hold `frontend_bundle.js`, `ui.js` and the vendored chunks —
// the COMPILED form of the very sources scanned below — so every pattern this
// section asserts about is found a second time, in a generated file, and
// reported as though someone had written it that way.
//
// Without this the section passes only on a tree that has NEVER been built and
// fails on every tree that has, which is the sequence AGENTS.md and CI both
// prescribe. Same defect, same fix as `monacoMarkdownSanitizer.test.mjs`.
const isGeneratedDir = (name) =>
  name === 'node_modules' || name === 'dist' || name.startsWith('build-');

const scanned = [];
/** Generated directories skipped above, so the skip itself can be asserted. */
const skippedGenerated = [];
(function walk(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (entry.name.startsWith('.')) continue;
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      if (isGeneratedDir(entry.name)) { skippedGenerated.push(path.relative(REPO, full)); continue; }
      walk(full);
      continue;
    }
    if (isGeneratedDir(entry.name)) continue;
    if (!SCAN_EXTENSIONS.has(path.extname(entry.name))) continue;
    const rel = path.relative(REPO, full);
    if (rel === SELF) continue;  // this file quotes the patterns on purpose
    scanned.push(rel);
  }
})(path.join(REPO, 'src'));

// Trap 4: assert the scan reached the tree before asserting what is not in it.
console.log(`  \x1b[2mfiles scanned: ${scanned.length}\x1b[0m`);
assert(scanned.length >= 900,
  `the scan reached the source tree (${scanned.length} files)`);

// Trap 4b: the exclusion must not become a way to scan nothing, and must not
// silently stop excluding. Both directions are asserted; the second only when
// there IS build output, so this stays honest on a clean checkout too.
assert(!scanned.some((rel) => rel.split(path.sep).some(isGeneratedDir)),
  'no generated directory survived the scan filter');

// Stated as ONE unconditional assertion, not an `if` around one: this suite
// reconciles its total assertion count at the end, so an assertion that runs
// only on a built tree would make that total depend on whether anyone had run
// `just build-once` — reintroducing, in the counter, exactly the build-state
// dependence this fix removes from the scan.
const builtDirs = ['src/build-debug-repro', 'src/public/dist']
  .filter((rel) => fs.existsSync(path.join(REPO, rel)));
console.log(`  \x1b[2mbuild output present: ${builtDirs.length > 0 ? builtDirs.join(', ') : '(none)'}; generated dirs skipped: ${skippedGenerated.length}\x1b[0m`);
assert(builtDirs.length === 0 || skippedGenerated.length > 0,
  builtDirs.length === 0
    ? 'no build output in this tree, so there was nothing for the scan to skip'
    : `this tree HAS build output, so the scan must have skipped some (skipped ${skippedGenerated.length})`);

const sources = new Map(
  scanned.map((rel) => [rel, fs.readFileSync(path.join(REPO, rel), 'utf8')]));

function filesMatching(pattern) {
  return [...sources.entries()]
    .filter(([, text]) => pattern.test(text)).map(([rel]) => rel).sort().join(',');
}

/**
 * Every match of `pattern` across the scan, as `file:match` strings.
 *
 * `filesMatching` answers "which files mention this"; this answers "and what
 * exactly did they say".  It is what turns "the argument is a constant" from
 * an assumption into a closed set — see the chevron block below.
 */
function matchesAcross(pattern) {
  const out = [];
  for (const [rel, text] of sources) {
    for (const m of text.matchAll(pattern)) out.push(`${rel}:${m[0]}`);
  }
  return out.sort().join(' | ');
}

const FRONTEND = path.join(REPO, 'src/frontend');
const isComment = (line) => /^\s*(#|\/\/)/.test(line);
const isClear = (rhs) => rhs.trim() === 'cstring""' || rhs.trim() === '""';

/**
 * The shipped front end, with whole-line comments removed.
 *
 * Two scoping decisions, both learned the hard way in this file:
 *
 *  * **Comments are stripped**, because trap 4d is not a one-off.  Scanning
 *    the raw text for `verbatim(` matched five doc comments that mention
 *    karax's `verbatim`, and `setOverlayContent` matched the comment recording
 *    its own deletion.  A scan asserting a property of code must read code.
 *  * **`src/frontend`, excluding `/tests/`**, because the claim being made is
 *    about the renderer that ships.  Test harnesses legitimately use
 *    `new Function` (the startup benchmark compiles generated source on
 *    purpose) and `$eval` (Playwright), and `src/public/third_party` carries
 *    vendored `window.open` and `setAttribute("href", …)` that CodeTracer
 *    does not author.
 */
const shipped = new Map();
for (const [rel, text] of sources) {
  if (!path.join(REPO, rel).startsWith(FRONTEND)) continue;
  if (rel.includes('/tests/')) continue;
  shipped.set(rel, text.split('\n').filter((l) => !isComment(l)).join('\n'));
}

function shippedMatching(pattern) {
  return [...shipped.entries()]
    .filter(([, text]) => pattern.test(text)).map(([rel]) => rel).sort().join(',');
}

function shippedMatchesAcross(pattern) {
  const out = [];
  for (const [rel, text] of shipped) {
    for (const m of text.matchAll(pattern)) out.push(`${rel}:${m[0]}`);
  }
  return out.sort().join(' | ');
}

/** Every match of `pattern` in one shipped file. */
function matchesInFile(rel, pattern) {
  return [...(shipped.get(rel) ?? '').matchAll(pattern)].map((m) => m[0]).sort().join(' | ');
}

// Trap 4 for the narrower scan too: it has its own population, so assert it
// reached one before asserting what is not in it.
console.log(`  \x1b[2mshipped front-end files scanned: ${shipped.size}\x1b[0m`);
assert(shipped.size >= 250,
  `the shipped-front-end scan reached the tree (${shipped.size} files)`);


// --- site 2: BOTH copies of the menu renderer -------------------------------
//
// The behavioural arm above drives the `context_menu_bridge` copy.  The
// `renderer.nim` copy is byte-for-byte the same loop in a module that cannot
// be imported (it is the Electron entry point), so the scan is what covers it
// — and the positive control is that the scan finds both.
assertEqual(filesMatching(/proc showContextMenu\*\(options: seq\[ContextMenuItem\]/),
  'src/frontend/renderer.nim,src/frontend/viewmodel/views/context_menu_bridge.nim',
  'the scan finds both copies of showContextMenu');
assertEqual(filesMatching(/textContent = option\.(name|hint)/),
  'src/frontend/renderer.nim,src/frontend/viewmodel/views/context_menu_bridge.nim',
  'and both write the label and the hint with textContent');
assertEqual(filesMatching(/innerHTML = option\./), '',
  'no copy assigns a menu option to innerHTML');

// --- site 1: the dialog -----------------------------------------------------
assertEqual(filesMatching(/const FileConflictDialogMarkup\* = /),
  'src/frontend/ui/file_conflict_dialog.nim',
  'the scan finds the module that owns the dialog markup');
assert(/buildFileConflictOverlay\(path\)/.test(sources.get('src/frontend/renderer.nim')),
  'and renderer.nim builds the overlay through it');
assertEqual(filesMatching(/innerHTML = cstring\((&|fmt)"/), '',
  'no source interpolates a formatted string into innerHTML');

// --- site 1b: the Scene-1 live-edit panel -----------------------------------
//
// Same shape as the dialog above and on the list for a stronger reason than
// symmetry. The two variable things this panel shows are the apply-edit
// command's `status`/`message` and the edit the user typed, and the message is
// assembled from an agent refusal that quotes RELOCATION SYMBOL NAMES and
// THREAD NAMES out of a process CodeTracer did not build. None of that is
// markup.
assertEqual(filesMatching(/const HcrLiveEditPanelMarkup\* = /),
  'src/frontend/ui/hcr_live_edit_panel.nim',
  'the scan finds the module that owns the live-edit panel markup');
assertEqual(shippedMatching(/statusEl\.innerHTML|detailEl\.innerHTML/), '',
  'the panel never writes the provider status or message as markup');
assert(/statusEl\.textContent = status/.test(
  sources.get('src/frontend/ui/hcr_live_edit_panel.nim')),
  'and writes the provider status as text');

// --- the two sites the scan above FOUND, in `ui/layout.nim` -----------------
//
// Neither was on the list this file was written for.  The GoldenLayout tab
// title carries a native absolute path (its own comment says so) and the
// component host interpolated a panel label into an unquoted `id=`.
//
// Three places set that title: the layout when it builds the tab, the editor
// on the first edit after a save, and the saved-file handler.  All three call
// one writer, `setEditorTabTitle` in `ui/editor_tab_title`, which writes text.
assertEqual(filesMatching(/titleElement\.textContent = /),
  'src/frontend/ui/editor_tab_title.nim',
  'the one writer of the editor tab title, which carries a path, is the only file that sets it');
assertEqual(filesMatching(/titleElement\.innerHTML/), '',
  'and it is never written as markup');
// Read from the shipped code with comments stripped, so a call that is only a
// comment does not count.
assertEqual(shippedMatching(/setEditorTabTitle\(/),
  'src/frontend/ui/editor.nim,src/frontend/ui/layout.nim,src/frontend/ui_js.nim',
  'every place that sets the title of an editor tab\'s GoldenLayout element calls setEditorTabTitle');

// --- the editor tab title, driven: every hostile path through the writer ---
assertEqual(typeof globalThis.__ctSetEditorTabTitle, 'function',
  'the compiled probe published __ctSetEditorTabTitle');

let checkedTabTitles = 0;
for (const [name, value] of Object.entries(HOSTILE_PATHS)) {
  const parts = value.split(/[\\/]/);
  const shown = parts.length >= 2 ? `${parts[parts.length - 2]}/${parts[parts.length - 1]}` : value;
  // CONTROL: the same title written as markup renders the payload, so a clean
  // result below is the writer's doing and not a harmless input.
  const control = renderAsMarkup(`${shown} *`);
  const after = doc.createElement('span');
  globalThis.__ctSetEditorTabTitle(after, value, true);
  checkedTabTitles++;

  assert(payloadElements(control) > 0 || hasEventHandlerAttr(control),
    `${name}: CONTROL: the same title written as markup renders it`);
  assertEqual(payloadElements(after), 0,
    `${name}: the shipped tab title renders no element`);
  assert(!hasEventHandlerAttr(after),
    `${name}: and carries no event-handler attribute`);
  assertEqual(after.textContent, `${shown} *`,
    `${name}: the title is the path's last two parts and the edit mark, as text`);
}
assertEqual(checkedTabTitles, HOSTILE_PATH_COUNT,
  'every hostile path went through the tab title writer');

// A Windows path: the title after an edit or a save is the same last two parts
// the layout shows, not the whole path.  The control is a split on '/' only,
// which leaves such a path whole.
{
  const winPath = 'D:\\repo\\src\\main.nr';
  const edited = doc.createElement('span');
  globalThis.__ctSetEditorTabTitle(edited, winPath, true);
  assertEqual(edited.textContent, 'src/main.nr *',
    'a Windows path after an edit: its last two parts and the edit mark');
  const saved = doc.createElement('span');
  globalThis.__ctSetEditorTabTitle(saved, winPath, false);
  assertEqual(saved.textContent, 'src/main.nr',
    'a Windows path after a save: its last two parts, no mark');
  assert(winPath.split('/').length === 1,
    'CONTROL: a split on / alone leaves the Windows path whole');
}
// Anchored on the PARAMETER LIST, not on the `*`. This read
// `/proc mountComponentContainer\*/` until the proc stopped being exported
// (it has no caller outside its own module, and the `*` was costing a
// `frontend-reachability` finding), at which point an assertion about an
// HTML sink would have failed over a visibility marker it does not care
// about.
assertEqual(filesMatching(/proc mountComponentContainer\(/),
  'src/frontend/ui/layout.nim',
  'the component host is mounted through createElement + setAttribute');

// --- site 3: ansi_up --------------------------------------------------------
assertEqual(filesMatching(/importcpp: "new AnsiUp"/),
  'src/frontend/lib/ansi_html.nim',
  'the scan finds the single `new AnsiUp` in the product');
// Anchored to `result.` and to the start of the line, because the loose form
// `/escape_html = true/` matched the module's own DOC COMMENT: deleting the
// assignment left the prose behind and this assertion stayed green.  A scan
// that can be satisfied by a sentence about the code is not reading the code.
assertEqual(filesMatching(/^ +result\.escape_html = true$/m),
  'src/frontend/lib/ansi_html.nim',
  'and that constructor sets escape_html = true explicitly');
assertEqual(filesMatching(/escape_html\s*=\s*false/), '',
  'no source turns escape_html off');

// --- the desktop Event Log: its cells are text nodes -----------------------
//
// The Event Log's rows used to be DataTables cells, which insert a column's
// render result as HTML; the pane is now the generic IsoNim view, which draws
// every recorded string with the DSL's `text` (a text node). Pinned so a cell
// that went back to markup is a red run.
{
  const viewNim = shipped.get('src/frontend/viewmodel/views/isonim_event_log_view.nim') ?? '';
  assert(viewNim.length > 0 && !/innerHTML|insertAdjacentHTML|verbatim/.test(viewNim),
    'the Event Log view writes no markup: its cells are text nodes');
}

// --- site 10: DataTables tables, and every column's renderer ----------------
//
// Arm D drives the shipped columns.  This keeps them wired: every DataTables
// table in the shipped front end is in a closed set (today one, the results
// table under a log point), it takes its columns from `traceTableColumns`,
// and every column there renders through `traceTableTextRender`.  A new
// table, or a column without the text renderer, is a red run here.
{
  const dataTablesCall = /\.DataTable\(|\.dataTable\(|new DataTable\(/;
  assert(dataTablesCall.test('element.DataTable(js{columns: columns})'),
    'the DataTables construction pattern matches a known instance');
  assertEqual(shippedMatching(dataTablesCall), 'src/frontend/ui/trace.nim',
    'the only DataTables table in the shipped front end is the results table under a log point');
  const traceNim = shipped.get('src/frontend/ui/trace.nim') ?? '';
  assert(/let columns = traceTableColumns\(\)/.test(traceNim)
      && /^\s+columns: columns,$/m.test(traceNim),
    'and it takes its columns from traceTableColumns');
  const cellsNim = shipped.get('src/frontend/ui/trace_table_cells.nim') ?? '';
  const dataFields = [...cellsNim.matchAll(/data: cstring"(\w+)",\n\s+render: traceTableTextRender,/g)]
    .map((m) => m[1]);
  assertEqual(dataFields.join(','), 'directLocationRRTicks,content',
    'and each of its columns renders through traceTableTextRender');
  assertEqual((cellsNim.match(/^\s+data:/gm) ?? []).length, dataFields.length,
    'and it has no column without that renderer');
}

describe('S2. The other innerHTML sinks — each one\'s input, and what fixes it');

// Everything below was read and set aside once already, on the assumption that
// its input could not vary.  `ui/layout.nim` is why that assumption is not
// worth much on its own: the tab title was assigned with `innerHTML` under
// exactly the same reasoning, and it carries an absolute path.  So each of
// these now records WHAT MAKES THE INPUT FIXED, as an assertion.

// --- ui/auto_hide.nim: the overlay title.  NOT a literal. -------------------
//
// `pinPanel` builds `AutoHidePanel.title` from
// `contentItem.tab.titleElement.textContent`, falling back to
// `componentState.label`.  For a pinned EDITOR tab both of those are derived
// from a native absolute path (`layout.nim`'s tab-title block, and
// `pinnedDocumentPath`'s own docs).  Only the four standalone panels — BUILD,
// PROBLEMS, FIND IN FILES, REQUESTS — are literals.
//
// Coverage here is scan-only: `ui/auto_hide.nim` imports
// `isonim/web/web_renderer`, and requiring an isonim checkout to run
// `just test-frontend-js` would cost more than it buys.  This is the same
// treatment `renderer.nim`'s menu copy gets, and M3 is the evidence that a
// scan with a positive control does catch that regression.
assertEqual(filesMatching(/getElementById\(cstring"auto-hide-overlay-title"\)/),
  'src/frontend/ui/auto_hide.nim',
  'the scan finds the auto-hide overlay title element');
assertEqual(filesMatching(/titleEl\.textContent = panel\.title/),
  'src/frontend/ui/auto_hide.nim',
  'and the title is written as text');
assertEqual(filesMatching(/titleEl\.innerHTML/), '',
  'and never as markup');
// The origin claim itself, so that "it is only a literal" cannot be
// re-asserted later without this line moving.
assert(/let text = tab\.titleElement\.textContent/.test(
  sources.get('src/frontend/ui/auto_hide.nim')),
  'pinPanel still takes that title from the GoldenLayout tab, which carries a path');

// --- ui/low_level_code.nim: A LINE OF THE RECORDED PROGRAM'S SOURCE --------
//
// Found by pinning the population, not by following a trail.  `sourceCode` is
// `tabInfo.sourceLines[highLevelLine-1]` — the program's own bytes.  For an
// HTML, JSX, Vue, PHP or template file it is markup by construction, and for
// anything else a string literal will do.  Scan-only coverage: the module
// reaches `ui_imports` and, through it, isonim.
//
// f2c1d12f9 removed `ui/low_level_code.nim`: the pane is now
// `viewmodel/views/isonim_low_level_code_view.nim`, which sets the source line
// with `textContent`, and `tests/low_level_code_markup_dom_test.nim` (the
// `renderer-dom` lane) renders a line of markup through it into jsdom and
// asserts it reads as text.  This arm used to pin the deleted component's
// `textDom.textContent` line; it now pins that the component is gone and that
// its replacement is covered.
assert(!sources.has('src/frontend/ui/low_level_code.nim')
    && fs.existsSync(path.join(REPO, 'src/frontend/tests/low_level_code_markup_dom_test.nim')),
  "the low-level component that wrote the program's source line is gone, and its replacement has a DOM test");
assertEqual(shippedMatching(/textDom\.innerHTML/), '',
  'and never as markup');

// --- ui/shell.nim: a command line, a binary path, a linker error -----------
//
// `eventSummary` interpolates `event.program`, `event.binary`, `event.command`,
// `event.errorMessage` and a `recordingId`.  A recorded build controls all of
// them.  Scan-only, same reason.
assertEqual(shippedMatching(/eventSummary\.textContent = cstring\(event\.eventSummary\(\)\)/),
  'src/frontend/ui/shell.nim',
  'the shell event summary is written as text');
assertEqual(shippedMatching(/eventSummary\.innerHTML/), '',
  'and never as markup');

// --- ui/datatable.nim: two integers.  Enforced by the TYPE. ----------------
assertEqual(matchesAcross(/innerHTML = cstring\(\$\(self\.[A-Za-z]+\)\)/g),
  'src/frontend/ui/datatable.nim:innerHTML = cstring($(self.endRow)) | '
  + 'src/frontend/ui/datatable.nim:innerHTML = cstring($(self.rowsCount))',
  'datatable writes exactly two innerHTML values, both `$` of a field');
assert(/rowsCount\*: int\n\s+startRow\*: int\n\s+endRow\*: int/.test(
  sources.get('src/frontend/types.nim')),
  'and those fields are declared `int`, so `$` cannot produce a `<`');

// --- ui/editor.nim: a three-frame literal animation, and the label under it -
{
  const editorNim = sources.get('src/frontend/ui/editor.nim');
  assert(/let frames = \["Running\.  ", "Running\.\. ", "Running\.\.\."\]/.test(editorNim),
    'the load animation still reads from a literal three-frame list');
  assertEqual(matchesAcross(/el\.innerHTML = [A-Za-z]+\[i\]/g),
    'src/frontend/ui/editor.nim:el.innerHTML = frames[i]',
    'and that list is the only thing it assigns');

  // The forty-ninth write, named here rather than absorbed into a bumped
  // budget.  `restoreTestButton` puts the Run-test control back the way it
  // was, and `8df2b765` wrote its label with `innerHTML`.  Every value that
  // reaches it TODAY is a literal — `""`, `"Run test (timed out)"`, and the
  // defaulted `settleEditorTestRun()` — so the sink was not exploitable when
  // it landed.  It was still wrong: `note` is a sentence, the button's resting
  // label is built with `createTextNode`, and `settleEditorTestRun` is
  // EXPORTED with a defaulted parameter, so the population is decided by
  // whoever calls it next.  A host that wanted to say why a run was refused —
  // a compiler diagnostic, a recorded program's own stderr — would have been
  // writing markup.  So the sink was removed rather than budgeted for, and
  // this line is what keeps it removed.
  assertEqual(matchesAcross(/el\.(innerHTML|textContent) = if note\.len > 0/g),
    'src/frontend/ui/editor.nim:el.textContent = if note.len > 0',
    "the Run-test button's label is restored as text, not as markup");
}

// --- renderer HTML APIs: constant SVGs, and CLOSED call sets ----------------
//
// The Request panel and Agent Activity now call the renderer's setInnerHtml
// instead of owning raw assignments. Removing their old S3 entries alone
// would lose those sinks. Close ALL API calls here, including bare calls and
// receivers other than r, and trace the variable icon argument to its callers.
assertEqual(shippedMatching(/proc (setInnerHtml|setPickerChevron)(\[R, N\])?\(r: (WebRenderer|R);/),
  'src/frontend/viewmodel/views/isonim_vcs_view.nim',
  'the VCS view owns the only local HTML helper');
const htmlApiCall = /\b(?:\w+\.)?(?:setInnerHtml|setPickerChevron)\s*\([^)]*\)/g;
for (const sample of ['other.setInnerHtml(host, untrusted)',
                      'setInnerHtml(r, host, untrusted)',
                      'r.setPickerChevron(host, untrusted)']) {
  assertEqual(sample.match(htmlApiCall)?.[0], sample,
    `the HTML API scan sees ${sample}`);
}
assertEqual(shippedMatchesAcross(htmlApiCall),
  'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:r.setInnerHtml(createIconRef, BranchCreateIcon) | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:r.setInnerHtml(iconRef, icon) | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:r.setInnerHtml(searchIconRef, BranchSearchIcon) | '
  + 'src/frontend/viewmodel/views/isonim_agent_harbor_gaze_mark_view.nim:setInnerHtml(isonim_dom.Node(glyph) | '
  + 'src/frontend/viewmodel/views/isonim_agent_harbor_gaze_mark_view.nim:setInnerHtml(node: isonim_dom.Node; html: cstring) | '
  + 'src/frontend/viewmodel/views/isonim_calltrace_view.nim:r.setInnerHtml(guideHost, guideSvg(lines, pitch, a) | '
  + 'src/frontend/viewmodel/views/isonim_request_panel_view.nim:r.setInnerHtml(chevronHost, chevronSvg) | '
  + 'src/frontend/viewmodel/views/isonim_vcs_view.nim:r.setInnerHtml(chevronHost, chevronSvg)',
  'every renderer HTML API call is a triaged chevron, agent icon, gaze glyph or call-trace guide');
// TRIAGED 2026-12-07 (bb58c47f2, 8092c03b8). The gaze mark's glyph is one of
// two constant SVGs, chosen by a bool; the call trace's guide layer is an
// <svg> whose only interpolations are numbers it computes from row depths.
assertEqual(shippedMatchesAcross(/setInnerHtml\(isonim_dom\.Node\(glyph\),\s*cstring\([^\n]*\)\)/g),
  'src/frontend/viewmodel/views/isonim_agent_harbor_gaze_mark_view.nim:setInnerHtml(isonim_dom.Node(glyph),\n'
  + '                     cstring(if vm.struck: GazeEyeStruckSvg else: GazeEyeSvg))',
  'the gaze glyph selects only its two constants');
{
  const words = shipped.get('src/frontend/viewmodel/views/agent_harbor_gaze_words.nim') ?? '';
  for (const name of ['GazeEyeSvg', 'GazeEyeStruckSvg']) {
    const m = new RegExp(`\\b${name}\\* = ([\\s\\S]*?<\\/svg>""")`).exec(words);
    const rest = m ? m[1].replace(/"""[^\n]*?"""/g, '').replace(/[\s&]/g, '') : 'missing';
    assertEqual(rest, '', `${name} is a concatenation of string literals only, an <svg> constant`);
  }
  const calltrace = shipped.get('src/frontend/viewmodel/views/isonim_calltrace_view.nim') ?? '';
  const body = /proc guideSvg\([\s\S]*?result\.add "<\/svg>"/.exec(calltrace)?.[0] ?? '';
  assertEqual([...new Set(body.match(/\$[\w.]+/g) ?? [])].sort().join(','),
    '$height,$seg.x1,$seg.x2,$seg.y1,$seg.y2,$width',
    'guideSvg interpolates only its computed numbers (two floats and four segment coordinates)');
}
assertEqual(shippedMatchesAcross(/\brenderAddContextMenuItem\(\s*[^,\n]+,\s*[^,\n]+,/g),
  'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:renderAddContextMenuItem(r, AgentAddContextEditorIcon, | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:renderAddContextMenuItem(r, AgentAddContextFolderIcon, | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:renderAddContextMenuItem(r, AgentAddContextTraceIcon, | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:renderAddContextMenuItem(r, AgentAddContextUploadIcon,',
  'the add-context icon argument comes only from four named constants');
assertEqual(shippedMatchesAcross(/^const (AgentAddContext\w+Icon|Branch\w+Icon)(?= = """<svg (?:(?!""")[^\n])*<\/svg>"""$)/gm),
  'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:const AgentAddContextEditorIcon | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:const AgentAddContextFolderIcon | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:const AgentAddContextTraceIcon | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:const AgentAddContextUploadIcon | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:const BranchCreateIcon | '
  + 'src/frontend/viewmodel/views/isonim_agent_activity_view.nim:const BranchSearchIcon',
  'all six agent icons are literal SVG constants without interpolation');
assertEqual(shippedMatchesAcross(/let chevronSvg = if isOpen: chevronUpSvg else: chevronDownSvg(?=\n|$)/g),
  'src/frontend/viewmodel/views/isonim_request_panel_view.nim:let chevronSvg = if isOpen: chevronUpSvg else: chevronDownSvg | '
  + 'src/frontend/viewmodel/views/isonim_vcs_view.nim:let chevronSvg = if isOpen: chevronUpSvg else: chevronDownSvg',
  'both chevron arguments select only their two constants');
// The generic helper's raw `importjs` write takes any string, so the closed
// call set above only holds while the helper is its one caller.
assertEqual(matchesAcross(/\bsetInnerHtmlJS\(/g),
  'src/frontend/viewmodel/views/isonim_vcs_view.nim:setInnerHtmlJS( | '
  + 'src/frontend/viewmodel/views/isonim_vcs_view.nim:setInnerHtmlJS(',
  'and it is named only by its declaration and that one call');
assertEqual(shippedMatchesAcross(/^const chevron(Up|Down)Svg(?=\*?\s*=\s*"""<svg (?:(?!""")[^\n])*<\/svg>"""$)/gm),
  'src/frontend/viewmodel/views/isonim_request_panel_view.nim:const chevronDownSvg | '
  + 'src/frontend/viewmodel/views/isonim_request_panel_view.nim:const chevronUpSvg | '
  + 'src/frontend/viewmodel/views/isonim_vcs_view.nim:const chevronDownSvg | '
  + 'src/frontend/viewmodel/views/isonim_vcs_view.nim:const chevronUpSvg',
  'and chevronSvg is one of four compile-time `const`s, so it cannot vary');

// The Build view's old ansi_up HTML sink disappeared too: styled runs are
// now drawn with text nodes. Keep that safer boundary explicit rather than
// merely dropping its obsolete row from S3.
{
  const buildView = shipped.get('src/frontend/viewmodel/views/isonim_build_view.nim') ?? '';
  assert(buildView.length > 0 && !/innerHTML|setInnerHtml|insertAdjacentHTML|verbatim/.test(buildView)
      && /r\.createTextNode\(run\.text\)/.test(buildView),
    'the Build view renders styled output runs as text nodes');
}

describe('S3. The whole innerHTML population, pinned');

// Six sites were fixed by looking at the ones a trail led to.  That is not the
// same as knowing how many there are.  This enumerates every `innerHTML` write
// in the shipped front end and pins the LIST, so a seventh is a red run rather
// than an unnoticed addition.
//
// Comment lines are excluded deliberately: `ui/trace.nim` carries two
// commented-out writes, and counting those would mean un-commenting one moved
// nothing.

// A TABLE AND A TRANSCRIPT, NOT TWO NUMBERS.  This arm used to assert
// `total === 48`, and the first time it moved it said "expected 48, got 49" —
// which tells the reader that a forty-ninth write exists and nothing whatever
// about where it is or what it writes.  Re-deriving that by hand is work, and
// the cheap way out of work is to bump the number, which turns the budget into
// a rubber stamp and makes the next genuinely new sink invisible.  So both
// halves below assert a VALUE that names its members: when one moves, the
// failure prints the file that grew and the line of source that did it, and
// triage starts from a diff instead of a hunt.
//
// The totals printed below are derived from this table.

/** Every shipped front-end file that writes innerHTML: `[file, clears, live]`. */
const INNER_HTML_BY_FILE = [
  ['src/frontend/renderer.nim', 1, 0],
  // 2026-12-07: 7 → 21 clears; the stories mount more panes, each cleared
  // first. A clear cannot carry a payload (`isClear`). 2026-12-24: → 27.
  ['src/frontend/storybook_components.nim', 27, 0],
  ['src/frontend/subwindow.nim', 1, 0],
  ['src/frontend/ui/auto_hide_overlay.nim', 1, 0],
  ['src/frontend/ui/auto_hide.nim', 3, 0],
  // TRIAGED 2026-12-07 (435ad6f5b): the dialog's markup is a constant.
  ['src/frontend/ui/breakpoint_condition_dialog.nim', 0, 1],
  ['src/frontend/ui/datatable.nim', 0, 2],
  ['src/frontend/ui/editor.nim', 0, 1],
  ['src/frontend/ui/file_conflict_dialog.nim', 0, 1],
  ['src/frontend/ui/flow.nim', 1, 0],
  // TRIAGED 2026-12-24: both writes empty an element (one is in JavaScript).
  ['src/frontend/ui/flow_display_modes_editor.nim', 1, 1],
  // TRIAGED 2026-12-24: a storybook helper; see the block after the transcript.
  ['src/frontend/ui/gutter_exploration_stories.nim', 0, 1],
  ['src/frontend/ui/hcr_live_edit_panel.nim', 0, 1],
  ['src/frontend/ui/layout.nim', 4, 0],
  // TRIAGED 2026-12-24: two constant icons, and the expand bar's buttons
  // (icon constants and line counts). Pinned after the transcript.
  ['src/frontend/ui/review_omniscience_overlay.nim', 0, 2],
  // TRIAGED 2026-12-07 (fb808972e): `setHtml`, whose callers write the find
  // widget's literal markup and, since 2026-12, the gutter's built-in icons.
  // The line-number label it also took (a `lineNumbers` function's result:
  // any string) now goes in as text.
  ['src/frontend/ui/shared_editor.nim', 0, 1],
  // HSF-X2 removed the VS Code extension's components, and with them
  // `ui/calltrace_extension.nim`'s, `ui/event_log.nim`'s and
  // `ui/request_panel.nim`'s clears and one each of `ui/flow.nim`'s and
  // `ui/trace.nim`'s.
  ['src/frontend/ui/trace.nim', 5, 3],
  ['src/frontend/ui/welcome_screen.nim', 2, 0],
  // TRIAGED 2026-12-24: the live-session button and popover. Every value that
  // is not a constant or a count goes through `escapeHtml`; pinned below.
  ['src/frontend/viewmodel/collab/transport/ws_client.nim', 0, 4],
  ['src/frontend/viewmodel/views/context_menu_bridge.nim', 1, 0],
  // TRIAGED 2026-12-07 (bb58c47f2): the gaze glyph's helper; see the
  // renderer-call block for its one, constant argument.
  ['src/frontend/viewmodel/views/isonim_agent_harbor_gaze_mark_view.nim', 0, 1],
  // TRIAGED 2026-09-30, and the fact that it needed triaging is the finding.
  // Both writes reached the shipped renderer while this table did not list
  // them, so neither had ever been looked at — which is the single thing the
  // table exists to prevent.
  //
  // The static icon writes moved to the renderer API in 667305775;
  // S2 now pins those calls and all six literal SVG inputs separately.
  // The remaining `setupInputHighlightJs` `importjs` writes `hl.innerHTML = b(…)`,
  //     and `b` escapes `&`, `<` and `>` before emitting anything. The only
  //     markup it produces is `<span class="agent-inline-code">`, and its
  //     input is the user's own textarea.
  //     RE-TRIAGED 2026-10-21: the function now also returns `s`, so the
  //     view can repaint after it writes the prompt itself (it no longer
  //     dispatches a synthetic `input` event to get that). The write and its
  //     escaping are unchanged, and `s` still reads only `ta.value`; a value
  //     the view writes reached it before as well, through that event.
  //
  // Three entries left this table in the same change — `ui/scratchpad.nim`,
  // `ui/state.nim`, `ui/terminal_output.nim` and one of `ui/calltrace.nim`'s
  // two — because those writes no longer exist. A table that is stale in both
  // directions is worse than one that is merely behind: it fails for a reason
  // that has nothing to do with the write someone just added.
  ['src/frontend/viewmodel/views/isonim_agent_activity_view.nim', 0, 1],
  ['src/frontend/viewmodel/views/isonim_vcs_view.nim', 0, 1],
];

/**
 * The source text of every NON-CLEARING write, verbatim.
 *
 * The clears are counted but not transcribed: `x.innerHTML = cstring""` cannot
 * carry a payload, and `isClear` is what says so.  These are the actual sinks,
 * and each one is triaged by name in arm S or S2 above, or in the comment
 * beside its row in the table.
 * (There were fourteen: `ui/auto_hide.nim`'s floating unpin button wrote a
 * literal `&#x2715;`.  Its icon is now drawn by CSS, so the write is gone.)
 */
const INNER_HTML_LIVE_WRITES = [
  'src/frontend/viewmodel/collab/transport/ws_client.nim: dom.btnWrap.innerHTML =',
  'src/frontend/viewmodel/collab/transport/ws_client.nim: dom.pop.innerHTML = "";',
  'src/frontend/viewmodel/collab/transport/ws_client.nim: dom.pop.innerHTML =',
  'src/frontend/viewmodel/collab/transport/ws_client.nim: dom.pop.innerHTML =',
  'src/frontend/ui/breakpoint_condition_dialog.nim: overlay.innerHTML = cstring(BreakpointConditionDialogMarkup)',
  'src/frontend/ui/datatable.nim: endRowField.innerHTML = cstring($(self.endRow))',
  'src/frontend/ui/datatable.nim: rowsCountField.innerHTML = cstring($(self.rowsCount))',
  'src/frontend/ui/editor.nim: el.innerHTML = frames[i]',
  'src/frontend/ui/file_conflict_dialog.nim: overlay.innerHTML = cstring(FileConflictDialogMarkup)',
  "src/frontend/ui/flow_display_modes_editor.nim: proc fdmClearElement(el: dom.Node) {.importjs: \"(function(el){ if (el) el.innerHTML = ''; })(#)\".}",
  'src/frontend/ui/gutter_exploration_stories.nim: proc gSetHtml(el: dom.Element; html: cstring) {.importjs: "(#.innerHTML = #)".}',
  'src/frontend/ui/hcr_live_edit_panel.nim: overlay.innerHTML = cstring(HcrLiveEditPanelMarkup)',
  'src/frontend/ui/review_omniscience_overlay.nim: b.innerHTML = html;',
  'src/frontend/ui/review_omniscience_overlay.nim: proc roSetInnerHtml(el: dom.Element; html: cstring) {.importjs: "#.innerHTML = #".}',
  'src/frontend/ui/shared_editor.nim: proc setHtml(e: JsObject; v: cstring) {.importjs: "(#.innerHTML = #)".}',
  'src/frontend/ui/trace.nim: self.kindSwitchButton.innerHTML =',
  'src/frontend/ui/trace.nim: self.resultsOverlayDom.children[0].innerHTML = "Loading..."',
  'src/frontend/ui/trace.nim: self.resultsOverlayDom.children[0].innerHTML = NO_RESULTS_MESSAGE',
  "src/frontend/viewmodel/views/isonim_agent_activity_view.nim: {.importjs: \"\"\"(function(ta,hl){function e(s){return s.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');}function b(v){var h='',i=0;while(i<v.length){if(v[i]==='`'){if(i+2<v.length&&v[i+1]==='`'&&v[i+2]==='`'){h+=e('```');i+=3;}else{var j=v.indexOf('`',i+1);if(j===i+1){h+=e('``');i+=2;}else if(j>0){h+='<span class=\"agent-inline-code\">`'+e(v.slice(i+1,j))+'`</span>';i=j+1;}else{h+=e(v[i]);i++;}}}else{var n=v.indexOf('`',i);if(n<0)n=v.length;h+=e(v.slice(i,n));i=n;}}return h+'\\n';}function s(){hl.innerHTML=b(ta.value);hl.scrollTop=ta.scrollTop;}ta.addEventListener('input',s);ta.addEventListener('scroll',function(){hl.scrollTop=ta.scrollTop;});s();return s;})(#,#)\"\"\".}",
  'src/frontend/viewmodel/views/isonim_agent_harbor_gaze_mark_view.nim: proc setInnerHtml(node: isonim_dom.Node; html: cstring) {.importjs: "#.innerHTML = #".}',
  'src/frontend/viewmodel/views/isonim_vcs_view.nim: {.importjs: "#.innerHTML = #".}',
];

const foundByFile = new Map();
const foundLive = [];
for (const [rel, text] of sources) {
  if (!path.join(REPO, rel).startsWith(FRONTEND)) continue;
  if (rel.includes('/tests/')) continue;
  for (const line of text.split('\n')) {
    if (isComment(line)) continue;
    const m = /\.innerHTML\s*=(.*)$/.exec(line);
    if (!m) continue;
    const tally = foundByFile.get(rel) ?? { clears: 0, live: 0 };
    if (isClear(m[1])) {
      tally.clears++;
    } else {
      tally.live++;
      foundLive.push(`${rel}: ${line.trim()}`);
    }
    foundByFile.set(rel, tally);
  }
}

const asTable = (rows) => rows
  .map(([rel, clears, live]) => `${rel} ${clears} clear + ${live} live`)
  .sort().join('\n');

const innerHtmlTotal = INNER_HTML_BY_FILE.reduce((n, [, c, l]) => n + c + l, 0);
console.log(`  \x1b[2minnerHTML writes pinned: ${innerHtmlTotal} `
  + `(${INNER_HTML_LIVE_WRITES.length} non-clearing) across `
  + `${INNER_HTML_BY_FILE.length} files\x1b[0m`);

assertEqual(
  asTable([...foundByFile.entries()].map(([rel, t]) => [rel, t.clears, t.live])),
  asTable(INNER_HTML_BY_FILE),
  `the innerHTML population is these ${innerHtmlTotal} writes in these `
  + `${INNER_HTML_BY_FILE.length} files`);
assertEqual(
  foundLive.sort().join('\n'),
  [...INNER_HTML_LIVE_WRITES].sort().join('\n'),
  `and the ${INNER_HTML_LIVE_WRITES.length} non-clearing ones are written exactly this way`);

// The remaining writes that arm S/S2 do not already name are accounted
// for rather than merely counted.
{
  const traceNim = sources.get('src/frontend/ui/trace.nim');
  assert(/RUN_TRACE_MESSAGE: cstring = "[^"<>]*"/.test(traceNim)
      && /NO_RESULTS_MESSAGE: cstring = "[^"<>]*"/.test(traceNim),
    'trace.nim\'s two overlay messages are markup-free string constants');
  assert(/innerHTML =\s*\n?\s*\(\$self\.chart\.viewKind\)\[4\.\.\^1\]/.test(traceNim),
    'and its third write is an enum name, which the type keeps markup-free');
  // Kept as an assertion (not deleted) so the suite's assertion count holds,
  // and so the ✕ cannot quietly come back: that glyph also means "close" on
  // the overlay header, and the icon is now `.overlay-floating-pin::before`.
  assert(!/pinBtn\.innerHTML/.test(
    sources.get('src/frontend/ui/auto_hide.nim')),
    'auto_hide\'s floating unpin button writes no markup — CSS draws its icon');
  // The storybook's Event Log is the generic view now; the table markup it
  // used to build (and escape) is gone with DataTables.
  assert(!/denseHost\.innerHTML/.test(sources.get('src/frontend/storybook_components.nim')),
    'the storybook builds no Event Log table markup');
  // The 2026-12-07 rows: a constant dialog, and one helper with one literal caller.
  const dialog = sources.get('src/frontend/ui/breakpoint_condition_dialog.nim') ?? '';
  const markup = /const BreakpointConditionDialogMarkup\* = """([\s\S]*?)"""/.exec(dialog);
  assert(markup !== null && !/[&$]|\{\w+\}/.test(markup[1]),
    'the breakpoint-condition dialog writes one literal, uninterpolated markup constant');
  const SHARED = 'src/frontend/ui/shared_editor.nim:';
  assertEqual(shippedMatchesAcross(/\.setHtml\([^\n]*/g), [
    `${SHARED}.setHtml(cstring("""<div class="ct-find-part" style="display:flex;align-items:center;gap:2px">`,
    `${SHARED}.setHtml(cstring(diagnosticIconSvg(diagKind, ed.darkTheme, 13)))`,
    `${SHARED}.setHtml(cstring(svg))`,
    `${SHARED}.setHtml(cstring(svg))`,
    `${SHARED}.setHtml(cstring(vcsDeletedTriangleSvg(ed.darkTheme)))`,
  ].join(' | '),
    "shared_editor's setHtml writes the find widget's literal markup and gutter icons");
  assertEqual(matchesInFile('src/frontend/ui/shared_editor.nim',
    /let svg = \w+\([^\n]*\n(?:(?! *let svg)[^\n]*\n){1,4}? *\w+\.setHtml\(cstring\(svg\)\)/g)
      .replace(/Svg\([\s\S]*?\.setHtml/g, 'Svg(…).setHtml'),
    'let svg = debugGlyphSvg(…).setHtml(cstring(svg)) | let svg = debugGlyphSvg(…).setHtml(cstring(svg))',
    'and `svg` there is always a built-in gutter glyph');
  // The icon builders take an enum, bools and an int: no text can reach them.
  assertEqual(matchesInFile('src/frontend/lib/gutter_icons.nim',
    /func (debugGlyphSvg|diagnosticIconSvg|vcsDeletedTriangleSvg)\*\([^)]*\): string/g)
      .replace(/\s+/g, ' '),
    'func debugGlyphSvg*(kind: DebugGlyphKind; execActive: bool; dark: bool; nested = true; sizePx = 16): string | '
    + 'func diagnosticIconSvg*(kind: GutterDiagnosticKind; dark: bool; sizePx = 13): string | '
    + 'func vcsDeletedTriangleSvg*(dark: bool): string',
    'the gutter icon builders take no text');

  // The 2026-12-24 rows.
  assertEqual(shippedMatching(/import[^\n]*gutter_exploration_stories|^ +(\.\/)?(ui\/)?gutter_exploration_stories/m),
    'src/frontend/storybook_components.nim',
    'the gutter stories, with their gSetHtml, are in the storybook only');
  const review = 'src/frontend/ui/review_omniscience_overlay.nim';
  assertEqual(matchesInFile(review, /roSetInnerHtml\((?!el:)\w+, cstring(?="""<svg (?:(?!""")[^\n])*<\/svg>"""\)$)/gm),
    'roSetInnerHtml(nextBtn, cstring | roSetInnerHtml(prevBtn, cstring',
    'the review overlay sets two literal <svg> constants');
  assertEqual(matchesInFile(review, /\broSetInnerHtml\(/g).split(' | ').length, 3,
    'and names that helper only there and at its declaration');
  assertEqual(matchesInFile(review, /mkBtn\(\s*'[\w-]+',\s*[^\n]*/g).replace(/\s+/g, ' '), [
    "mkBtn( 'is-dir-down', svgDown + '<span>+' + step + '</span>',",
    "mkBtn( 'is-dir-down', svgDown + '<span>+' + step + '</span>',",
    "mkBtn( 'is-dir-up', svgUp + '<span>+' + step + '</span>',",
    "mkBtn( 'is-dir-up', svgUp + '<span>+' + step + '</span>',",
    "mkBtn( 'is-expand-all', allIcon + '<span>' + allText + '</span>',",
  ].join(' | '),
    'the expand bar writes its icons and line counts');
  assertEqual(matchesInFile(review, /var (step|allText|allIcon) = [^\n]*/g), [
    'var allIcon = (downOk && !upOk) ? svgDown : ((!downOk && upOk) ? svgUp : svgAll);',
    "var allText = 'Expand ' + hiddenCount + (hiddenCount === 1 ? ' line' : ' lines');",
    'var step = Math.min(STEP, hiddenCount);',
  ].join(' | '),
    'which are computed from the number of hidden lines');

  // The live-session client: outside `escapeHtml(...)`, its markup uses only
  // these names, each a constant, a count or a flag.
  const client = sources.get('src/frontend/viewmodel/collab/transport/ws_client.nim') ?? '';
  const replaced = [...client.matchAll(/\.replace\(\/([&<>"])\/g, "(&\w+;)"\)/g)].map((m) => m[1] + m[2]);
  assertEqual(replaced.join(' '), '&&amp; <&lt; >&gt; "&quot;',
    "the live-session client's escapeHtml covers the four characters its markup needs");
  const markupNames = new Set();
  const markupBlocks = [...client.matchAll(
    /(?:\.innerHTML =\n|return (?='<div class="ct-menu-item ct-collab-peer-row"))[\s\S]*?;\n/g)].map((m) => m[0]);
  for (const block of markupBlocks) {
    const bare = block.replace(/'[^'\n]*'/g, "''").replace(/"[^"\n]*"/g, '""')
      .replace(/^\.innerHTML|^return /, '').replace(/escapeHtml\((?:[^()]|\([^()]*\))*\)/g, '');
    for (const name of bare.match(/[A-Za-z_$][\w$.]*/g) ?? []) markupNames.add(name);
  }
  assertEqual(markupBlocks.length, 4, 'the scan reads its three markup writes and the peer row');
  assertEqual([...markupNames].sort().join(','),
    'ICON_COPY_SVG,ICON_LEAVE_SVG,ICON_PEERS_SVG,ICON_START_SVG,dotClass,isMe,peerCount,peersHtml,'
    + 'state.copiedLabel,state.errorMsg,state.following,state.popoverOpen,triggerClasses.join,triggerTextHtml',
    'and everything else in them is escaped');
}

// The sink deleted rather than fixed: an exported proc whose whole body was
// `contentEl.innerHTML = html`, with no callers.
assertEqual(shippedMatching(/setOverlayContent/), '',
  'the caller-less setOverlayContent markup sink is gone, name and all');

describe('S4. The other ways markup or code enters a DOM — a counted negative');

// Trap 4a: a lone "must not contain" has nothing to fail.  Each row below
// asserts BOTH that the pattern can see a real instance (against a sample
// string) and that the tree contains none.  A pattern broken by an escaping
// slip fails the first half instead of passing the second for free.
const FORBIDDEN = [
  ['outerHTML assignment', /\.outerHTML\s*=/, 'el.outerHTML = x'],
  ['insertAdjacentHTML', /insertAdjacentHTML/, "el.insertAdjacentHTML('beforeend', x)"],
  ['document.write', /document\s*\.\s*write(ln)?\s*\(/, 'document.write(x)'],
  ['an Electron <webview>', /<webview|createElement\((cstring)?"webview"/, '<webview src="x">'],
  ['eval', /(^|[^\w.])eval\s*\(/, 'eval(userInput)'],
  ['new Function', /new Function\s*\(/, 'new Function(src)'],
  ['a string-bodied timer', /set(Timeout|Interval)\s*\(\s*["'`]/, 'setTimeout("alert(1)", 0)'],
  ["karax's verbatim", /\bverbatim\s*\(/, 'verbatim(html)'],
];
// TRIAGED 2026-12-28 (47a1aa1aa): the main process's guard names two of these
// to refuse or judge them, and creates neither: the message it logs when it
// refuses a webview, and the address a frame has whose text the page wrote.
// Exactly those words are left out below; anything else there is still found.
const GUARD = 'src/frontend/index/navigation_guard.nim';
for (const words of ['"index: refused to attach a <webview>"', 'cstring"about:srcdoc"']) {
  const text = shipped.get(GUARD) ?? '';
  assertEqual(text.split(words).length - 1, 1, `the guard says ${words} once`);
  shipped.set(GUARD, text.replace(words, '""'));
}

let forbiddenChecked = 0;
for (const [name, pattern, sample, allowed = ''] of FORBIDDEN) {
  assert(pattern.test(sample), `the ${name} pattern matches a known instance`);
  assertEqual(shippedMatching(pattern), allowed,
    `the shipped front end never uses ${name}${allowed && ' outside one triaged file'}`);
  forbiddenChecked++;
}
assertEqual(forbiddenChecked, FORBIDDEN.length,
  `every one of the ${FORBIDDEN.length} forbidden sinks was scanned`);

// TRIAGED 2026-12-07 (4d1889eb6): one iframe srcdoc, the Agent Harbor results
// box, which shows an agent's HTML result. It is closed by construction: the
// frame's `sandbox` is set before its `srcdoc` and grants nothing, neither
// `allow-scripts` nor `allow-same-origin` (so no script of it can reach the
// renderer), and the document carries `default-src 'none'`. Any other srcdoc,
// or this one losing either guard, is red.
assert(/srcdoc/.test('frame.srcdoc = x'), 'the iframe srcdoc pattern matches a known instance');
assertEqual(shippedMatching(/srcdoc/),
  'src/frontend/viewmodel/views/isonim_agent_harbor_results_view.nim',
  'the only iframe srcdoc is the Agent Harbor results box');
{
  const box = shipped.get('src/frontend/viewmodel/views/isonim_agent_harbor_results_view.nim') ?? '';
  const sandboxAt = box.indexOf("f.setAttribute('sandbox', '');");
  const srcdocAt = box.indexOf("f.setAttribute('srcdoc',");
  assert(sandboxAt >= 0 && srcdocAt > sandboxAt,
    'and its frame is sandboxed, with nothing granted, before the srcdoc is set');
  assert(!/allow-(same-origin|scripts)/.test(box) && /default-src 'none'/.test(box),
    "and it never grants allow-scripts or allow-same-origin, and its document's policy is default-src 'none'");
}

// The URL-bearing sinks that DO exist, pinned to their exact population.
assertEqual(shippedMatchesAcross(/setAttribute\((cstring)?"(href|src|srcdoc|action|formaction)"[^)]*\)/g),
  'src/frontend/browsersync_serv.nim:setAttribute("src", scriptTagSrc) | '
  + 'src/frontend/subwindow.nim:setAttribute(cstring"src", cstring"./public/resources/shared/codetracer_welcome_logo.svg")',
  'exactly two URL attributes are ever set');
// One is a literal asset path.  The other re-creates a <script> during
// browser-sync hot reload with the `src` READ BACK OFF a script tag already in
// the page — it introduces no new value — and the build (`repro.nim`) has no
// action for `browsersync_serv.js`, so it is not even built.
assert(/scriptTagSrc = existingScript\.getAttribute\("src"\)/.test(
  shipped.get('src/frontend/browsersync_serv.nim')),
  "and browser-sync's copies a src off an existing tag rather than minting one");
assert(!/browsersync_serv/.test(
  fs.readFileSync(path.join(REPO, 'repro.nim'), 'utf8')),
  'and that dev-only module has no build rule at all');
assertEqual(shippedMatchesAcross(/executeJavaScript\("[^"]*"\)/g),
  'src/frontend/index/window.nim:executeJavaScript("document.body.style.backgroundColor = \'black\';") | '
  + 'src/frontend/index/window.nim:executeJavaScript("document.body.style.backgroundColor = \'transparent\';")',
  'both executeJavaScript calls take a string literal');
assertEqual(shippedMatchesAcross(/let url = "file:\/\/" & \$?codetracerExeDir & "[^"]*"/g),
  'src/frontend/index/install.nim:let url = "file://" & $codetracerExeDir & "/subwindow.html" | '
  + 'src/frontend/index/window.nim:let url = "file://" & $codetracerExeDir & "/index.html"',
  'both loadURL targets are the install directory, not a caller-supplied URL');
assertEqual(shippedMatchesAcross(/win\.loadURL\(cstring\(url\)\)/g),
  'src/frontend/index/install.nim:win.loadURL(cstring(url)) | '
  + 'src/frontend/index/window.nim:win.loadURL(cstring(url))',
  'and those are the only two loadURL calls');

describe('S5. openExternalUrl — the contract was prose, and one arm did not read it');

// `ShellFacade.openExternalUrl`'s doc comment says implementations must refuse
// anything but http/https/mailto.  `desktop_electron` checked; `web_browser`
// handed the string to `window.open`.  Trap 4d at the level of a contract: a
// rule stated in a comment has a population of one enforcement site.
assertEqual(shippedMatching(/proc allowedExternalUrlScheme\*/),
  'src/frontend/viewmodel/platform/shell.nim',
  'the allow-list is one predicate, in the facade that declares the rule');
assertEqual(shippedMatchesAcross(/if not allowedExternalUrlScheme\(url\):/g),
  'src/frontend/viewmodel/host/browser_tab.nim:if not allowedExternalUrlScheme(url): | '
  + 'src/frontend/viewmodel/host/desktop_electron.nim:if not allowedExternalUrlScheme(url): | '
  + 'src/frontend/viewmodel/platform/browser_facades.nim:if not allowedExternalUrlScheme(url):',
  'and all THREE constructions that can reach an opener call it');
// Three and not two, and the third is the one that matters: the tab facade's
// bridge is PLUGGABLE, so a guard living only in the tab bridge is a
// guard one bridge implementation happens to have.  The fake bridge in
// `test_platform_web.nim` proved it by accepting `javascript:` straight
// through the real one.
// The third site MOVED, from `platform/web_platform.nim` to
// `platform/browser_facades.nim`, when the clipboard / download / shell
// builders were lifted so the CONTAINER deployment could share them
// (UI-Bundle-And-Endpoints.md §6.6).  That is the whole reason the guard had
// to travel with the builder: a container wires a third bridge of its own,
// and a check left behind in `web_platform` would have covered neither it nor
// the facade that hands the URL on.
// The tab bridge itself MOVED too, from `host/web_browser.nim` to
// `host/browser_tab.nim` (8008eeb74, WD1b: the sixteen tab-owned operations
// belong to the page in both deployments, so the container's page builds the
// same bridge), and its guard and its `window.open` went with it.
// The population itself: every place the field is given a body.  Three of the
// five hand the request somewhere else; the two that act on it are above.
assertEqual(shippedMatching(/openExternalUrl\*?\s*[:=]\s*proc/),
  'src/frontend/viewmodel/host/browser_tab.nim,'
  + 'src/frontend/viewmodel/host/container_platform.nim,'
  + 'src/frontend/viewmodel/host/desktop_electron.nim,'
  + 'src/frontend/viewmodel/platform/browser_facades.nim,'
  + 'src/frontend/viewmodel/platform/shell.nim',
  'and the set of files that implement the field has not grown');
assertEqual(shippedMatchesAcross(/window\.open\([^)]*\)/g),
  "src/frontend/ui/plugin_panes.nim:window.open(#, '_blank', 'noopener') | "
  + 'src/frontend/ui/shell.nim:window.open(address, cstring"_blank", cstring"noopener") | '
  + "src/frontend/viewmodel/host/browser_tab.nim:window.open(u, '_blank', 'noopener,noreferrer')",
  'there are exactly three window.open in the front end, one behind that check');
// A plugin pane's link: only http, https and mailto addresses are drawn as
// links there, and the main process asks before anything opens.
// The terminal's is a link in its output. xterm hands it web addresses
// only, and only the desktop installs it, where the main process asks the user
// before anything opens (`index/navigation_guard`).
assertEqual(shippedMatchesAcross(/[^\n]*\n[^\n]*openTerminalLink\}[^\n]*/g),
  'src/frontend/ui/shell.nim:  if inElectron:\n    options.linkHandler = js{activate: openTerminalLink}',
  'and the terminal\'s is the desktop\'s link, which its window asks about');

// The reason all of this is code execution rather than a defaced panel.  If
// the renderer is ever hardened, this goes red and the assessment gets reread
// — which is the point of asserting it rather than asserting nothing.
assertEqual(shippedMatchesAcross(/"nodeIntegration": true/g),
  'src/frontend/index/install.nim:"nodeIntegration": true | '
  + 'src/frontend/index/window.nim:"nodeIntegration": true',
  'both BrowserWindows still run with nodeIntegration — the severity premise');

// ---------------------------------------------------------------------------

// 158 -> 160 on 2026-09-05, for the two guards added to the source scan above:
// "no generated directory survived the scan filter" and, when the tree has
// build output, "the scan must have skipped some". The number goes UP because
// the suite gained two contracts; it is raised here, in the same diff, rather
// than the reconciliation being relaxed — this check caught the edit, which is
// exactly what it is for.
// 160 -> 163 on 2026-09-16, for the three assertions triaging the Scene-1
// live-edit panel (`ui/hcr_live_edit_panel.nim`), which adds the tree's
// fourteenth live `innerHTML` write. Raised in the same diff that adds them
// and that adds the panel to `INNER_HTML_BY_FILE` / `INNER_HTML_LIVE_WRITES`,
// rather than the reconciliation being relaxed — this check is what forced the
// new sink to be triaged by name instead of appearing unnoticed.
// 163 -> 208 on 2026-10-22, for arm D (the desktop Event Log's DataTables
// cells: 4 newly published probe entry points, the DataTables control, 4
// assertions for each of 6 hostile outputs and 2 hostile locations, the two
// corpus counts and the three plain-row checks) and its three column-wiring
// assertions in arm S.  Raised in the same diff that adds them.
// 208 -> 209 on 2026-10-22, for the assertion that the VCS view's raw
// `setInnerHtmlJS` write (the generic chevron helper's, since 09239daa3) is
// named only by its declaration and the helper's one call, so the chevron's
// closed call set still covers the sink.  Raised in the same diff.
// 209 -> 165 on 2026-10-22: the desktop Event Log is no longer a DataTables
// table, so arm D and its probe entry points (41) and the column-wiring scan
// (3) went with it; the scan that its view writes no markup came in (+1).
// 165 -> 172 on 2026-10-28: three API-scan controls, the icon caller and
// literal pins, the chevron selection pin, and the Build text-node boundary.
// 180 -> 191 on 2026-12-24: ten pins for the writes triaged that day (gutter
// icons, storybook helper, review overlay, live-session client) and one for
// the constant that `new Function` runs.
// 191 -> 230: arm D for the results table under a log point (the DataTables
// control, the two column checks, 4 assertions for each of 5 recorded
// outputs and for the tick column, the corpus count, three plain-row checks
// and the no-warning check), its two probe entry points, and five
// column-wiring assertions in arm S.  Raised in the same diff that adds them.
// 230 -> 252 on 2026-12-27: the editor tab title set through its one writer (the two pins
// that replace the three-writer pin, +1), driven with each hostile path (four
// assertions each, the probe entry point and the path count, +18) and with a
// Windows path (+3, one of them a control).
// 252 -> 251 on 2026-12-28: the pin on the live-session client's `new Function`
// went with the call; S4 now finds none anywhere.
// 251 -> 254 on 2026-12-28: the guard's two sayings and the terminal's link.
const EXPECTED_ASSERTIONS = 254;
const total = passed + failed;
console.log(`\n\x1b[1m${total} assertions, ${failed} failed\x1b[0m`);
// Trap 4b again, at the top level: a silent skip anywhere above moves this.
if (total !== EXPECTED_ASSERTIONS) {
  console.log(`\x1b[31m  FAIL\x1b[0m the suite ran ${total} assertions, not ${EXPECTED_ASSERTIONS} — something was skipped or added without updating the count`);
  process.exit(1);
}
// THIS FILE RAN TO ITS END, its assertion count compared above.  `just
// test-frontend-js` passes a new, empty file per run to write here, and its exit
// trap fails the recipe, naming this suite, while the file is still empty: an
// earlier suite that stopped the recipe, or a stop part-way through this one,
// cannot hide the result of this one.
if (process.env.CT_HTML_SINKS_DONE) {
  fs.writeFileSync(process.env.CT_HTML_SINKS_DONE, `${total} ${failed}\n`);
}
if (failed > 0) process.exit(1);
