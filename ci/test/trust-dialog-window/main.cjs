// The desktop's workspace trust dialog (`src/frontend/index/workspace_trust.nim`,
// compiled) in real Electron windows: it is offered without taking the focus,
// a stray key or click does not answer it, the project's page cannot answer
// it, and it loads nothing but its own files. `ct` is a shell script that
// logs each call and answers from a state file; the dialog's page and preload
// are the application's own (`src/public/trust`).
//
// The controls are in the cases: the same answer from the dialog is accepted
// once the quiet second is over (case "after the quiet second"), so a refusal
// elsewhere is the guard's doing.
const { app, BrowserWindow } = require('electron');
const fs = require('fs'), os = require('os'), path = require('path');
// Electron's main process does not read NODE_PATH, which is how the dev shell
// provides the modules the app's own node_modules holds (js-yaml, which the
// compiled module loads).
require('module')._initPaths();

// Real paths: a start's folder is compared with the workspace by its real path.
const work = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'ct-trust-dialog-')));
// The recorder the main process starts (`<prefix>/bin/ct record ...`): it
// only leaves a mark that it ran. Named before the module loads, which reads
// the prefix once.
const prefix = path.join(work, 'prefix');
fs.mkdirSync(path.join(prefix, 'bin'), { recursive: true });
const recorderMark = path.join(work, 'recorder-ran');
// It also leaves the folder it ran in, as a line of its own.
fs.writeFileSync(path.join(prefix, 'bin', 'ct'), `#!/bin/sh\necho "$@" >> '${recorderMark}'\necho "cwd=$(pwd -P)" >> '${recorderMark}'\n`, { mode: 0o700 });
process.env.CODETRACER_PREFIX = prefix;
const trust = require(process.env.CT_TRUST_DIALOG_MODULE);
const folder = path.join(work, 'projects', 'app');
fs.mkdirSync(folder, { recursive: true });
const log = path.join(work, 'calls'), state = path.join(work, 'state');
const level = (f, refusal) => ({ folder: f, refusal });
const answer = (over) => JSON.stringify(Object.assign({
  workspace: folder, identity: 'fs2:1:2:3', trusted: false, answered: false,
  folder: '', since: '', unkept: false, unkeptWhy: '', problem: '',
  ledger: path.join(work, 'ledger', 'projects.tsv'),
  levels: [level(folder, ''), level(path.dirname(folder), ''), level('/', "is the file system's root")],
}, over));
fs.writeFileSync(path.join(work, 'restricted.json'), answer({}));
fs.writeFileSync(path.join(work, 'trusted.json'), answer({ trusted: true, folder, since: '2026-12-31T00:00:00Z' }));
fs.writeFileSync(path.join(work, 'declined.json'), answer({ answered: true }));
const unkeptWhy = 'is on a volume that can be mounted without administrator rights, where CodeTracer keeps no decision';
// As `ct trust answer` gives it there: the workspace for its windows only,
// nothing above it.
fs.writeFileSync(path.join(work, 'unkept.json'), answer({ unkept: true, unkeptWhy,
  levels: [level(folder, ''), level(path.dirname(folder), unkeptWhy), level('/', "is the file system's root")] }));
fs.writeFileSync(path.join(work, 'replaced.json'), answer({ identity: 'fs2:9:9:9' }));
// Another folder, quick to answer, for a window that moves to it.
const away = path.join(work, 'projects', 'away');
fs.writeFileSync(path.join(work, 'away.json'), answer({ workspace: away, identity: 'fs2:4:5:6',
  levels: [level(away, ''), level(path.dirname(away), ''), level('/', "is the file system's root")] }));
// A folder beside the workspace, trusted by a decision of its own.
const beside = path.join(work, 'beside');
fs.writeFileSync(path.join(work, 'beside.json'), answer({ workspace: beside, identity: 'fs2:7:7:7',
  trusted: true, folder: beside, since: '2026-12-31T00:00:00Z',
  levels: [level(beside, ''), level(path.dirname(beside), ''), level('/', "is the file system's root")] }));
// The same folder, with another folder offered above it than before.
const elsewhere = path.join(work, 'elsewhere');
fs.writeFileSync(path.join(work, 'shifted.json'), answer({
  levels: [level(folder, ''), level(elsewhere, ''), level('/', "is the file system's root")] }));
// The ledger's folder exists, so the module watches it: a file written there
// makes every window ask again.
const ledgerDir = path.join(work, 'ledger');
fs.mkdirSync(ledgerDir);
const touchLedger = () => fs.writeFileSync(path.join(ledgerDir, 'touched'), String(Date.now()));
const ct = path.join(work, 'ct');
fs.writeFileSync(ct, `#!/bin/sh
printf '%s\\037' "$@" >> '${log}'; printf '\\n' >> '${log}'
case "$2" in
  add) sleep 0.3; echo trusted > '${state}' ;;  # slow: a stray "not now" after it would be seen
  decline) echo declined > '${state}' ;;
  answer) [ -e '${work}/fails' ] && exit 3
          [ -e '${work}/hangs' ] && { sleep 6; exit 0; }
          [ -e '${work}/garbage' ] && { echo 'not json'; exit 0; }
          case "$5" in
            *slow) sleep 1.5; exec cat '${work}'/trusted.json ;;
            *slower) sleep 2.5; exec cat '${work}'/restricted.json ;;
            *esc) [ -e '${work}/fast' ] || sleep 0.5; exec cat '${work}'/"$(cat '${state}')".json ;;
            *slowr) [ -e '${work}/fast' ] || sleep 1; exec cat '${work}'/"$(cat '${state}')".json ;;
            *away) exec cat '${work}'/away.json ;;
            *outside) exec cat '${work}'/restricted.json ;;  # a folder no decision covers
            *beside) exec cat '${work}'/beside.json ;;  # a folder trusted by its own decision
            *twin) exec cat '${work}'/restricted.json ;;  # esc's folder, by another path
            *flip) if [ -e '${work}/flipped' ]; then exec cat '${work}'/restricted.json; fi
                   : > '${work}/flipped'; sleep 1.5; exec cat '${work}'/trusted.json ;;
          esac
          exec cat '${work}'/"$(cat '${state}')".json ;;
esac
`, { mode: 0o700 });
fs.writeFileSync(path.join(work, 'project.html'), '<!doctype html><title>project</title><p>project</p>');
trust.useCt(ct);
trust.usePublic(path.resolve(__dirname, '../../../src/public'));

const wait = (ms) => new Promise((done) => setTimeout(done, ms));
async function until(cond, ms = 5000) {
  for (const end = Date.now() + ms; Date.now() < end; await wait(50)) if (await cond()) return true;
  return false;
}
let failed = 0, checks = 0;
const check = (ok, what) => { checks++; if (!ok) failed++; console.log(`  [${ok ? 'OK' : 'FAILED'}] ${what}`); };
const calls = () => (fs.existsSync(log) ? fs.readFileSync(log, 'utf8') : '').split('\n').filter(Boolean)
  .map((l) => l.split('\x1f').filter((w, i, a) => i < a.length - 1));
const recorded = () => calls().filter((c) => c[1] === 'add' || c[1] === 'decline');

// With the file `fast`, the folders that answer late answer at once: a newer ask
// then overtakes one already on its way.
const fast = path.join(work, 'fast');
async function fresh(start = 'restricted', at = folder) {
  await wait(800);  // a slow `add` of the case before ends first, not into this one
  fs.writeFileSync(state, start + '\n');
  fs.rmSync(log, { force: true });
  fs.rmSync(fast, { force: true });
  for (const f of ['fails', 'hangs', 'garbage']) fs.rmSync(path.join(work, f), { force: true });
  const project = new BrowserWindow({ width: 800, height: 600, show: true,
    webPreferences: { nodeIntegration: true, contextIsolation: false, backgroundThrottling: false } });
  await project.loadFile(path.join(work, 'project.html'));
  project.focus();
  await trust.offer(project, at);
  return project;
}
// Every window in the order it was made: a dialog that lost its parent link is
// still found, as the first dialog page made after its project window.
const made = [];
app.on('browser-window-created', (_, w) => made.push(w));
const isDialog = (w) => { try { return w.webContents.getURL().endsWith('/trust/dialog.html'); } catch (e) { return false; } };
const dialogOf = (project) => BrowserWindow.getAllWindows().find((w) => !w.isDestroyed() && w.getParentWindow() === project) ||
  made.slice(made.indexOf(project) + 1).find((w) => !w.isDestroyed() && isDialog(w));
// A page script that throws, or a window that closed meanwhile, gives null:
// the check that reads it fails by name instead of stopping the suite.
function js(w, code) {
  try { return w.webContents.executeJavaScript(code).catch(() => null); } catch (e) { return Promise.resolve(null); }
}
let shownAt = 0; // when the last dialog was first seen visible: its quiet second began then
async function shown(project) {
  await until(() => { const d = dialogOf(project); return d && d.isVisible(); }, 5000);
  shownAt = Date.now();
  const d = dialogOf(project);
  if (d) await until(() => js(d, 'document.getElementById("levels").children.length > 1').catch(() => false));
  return d;
}
// An answer the main process accepts closes the dialog, often before this
// call returns: a dialog that is gone is no error here, the checks look at
// what was recorded and at the window. Any other failure ends the suite, so a
// check that nothing was recorded cannot pass because no answer was sent.
async function answerFrom(d, choice, lvl) {
  if (d.isDestroyed()) return;
  try {
    await d.webContents.executeJavaScript(
      `window.ctTrust.question().then((q) => window.ctTrust.answer(q.question, q.identity, ${JSON.stringify(choice)}, ${lvl}))`);
  } catch (e) {
    // A window being destroyed can fail the call a moment before it says so.
    if (!(await until(() => d.isDestroyed(), 1000))) throw e;
  }
}
const key = (d, keyCode) => { d.webContents.sendInputEvent({ type: 'keyDown', keyCode }); d.webContents.sendInputEvent({ type: 'keyUp', keyCode }); };
// A key as typed: Chromium activates a button on the character event.
const press = (d, keyCode, ch) => { d.webContents.sendInputEvent({ type: 'keyDown', keyCode });
  d.webContents.sendInputEvent({ type: 'char', keyCode: ch }); d.webContents.sendInputEvent({ type: 'keyUp', keyCode }); };
const recordedText = () => recorded().map((c) => c.join(' ')).join('|');
const done = (project) => { if (!project.isDestroyed()) project.destroy(); };
// A start that asks (`askToStart`), watched without waiting on it.
const cargo = { program: 'cargo', args: ['build', '--release'], cwd: folder, env: [['RUSTFLAGS', '-C x']] };
function start(project, kind, command = cargo) {
  const t = { done: false, value: undefined };
  trust.askToStart(project, kind, JSON.stringify(command)).then(
    (v) => { t.done = true; t.value = v; }, () => { t.done = true; t.value = 'error'; });
  return t;
}
const answers = () => calls().filter((c) => c[1] === 'answer').length;

async function main() {
  console.log('[Suite] the workspace trust dialog in real windows');
  // A window that never answers must fail the suite, not hold the job: the
  // whole suite takes about two minutes on a loaded host.
  setTimeout(() => {
    console.log('  [FAILED] the suite ran past its time');
    console.log(`CHECKS: ${checks}`);
    app.exit(1);
  }, 420000);

  { // offered, not focused, and the project's window goes on
    const project = await fresh();
    const d = await shown(project);
    check(!!d && d.isVisible(), 'a workspace nobody decided about gets the dialog');
    check(!!d && !d.isFocused(), 'the dialog is shown without taking the focus');
    check(await js(project, 'document.title') === 'project', 'the project window answers behind it');
    check(await js(d, 'document.activeElement === document.body'), 'no button has the keyboard focus when it opens');
    check(trust.state(project) === 'tsRestricted', 'the window is restricted while it asks');
    done(project);
  }

  { // stray input and the project's page
    const project = await fresh();
    const d = await shown(project);
    await answerFrom(d, 'this-folder', 0);
    await wait(300);
    check(recorded().length === 0, 'an answer in the first second is refused');
    await wait(1500);
    key(d, 'Return'); key(d, 'Space');
    await wait(300);
    check(recorded().length === 0 && dialogOf(project) === d, 'Return and Space with no button chosen answer nothing');
    await wait(1200);
    const sent = await js(project, `(() => { const { ipcRenderer } = require('electron');
      for (let q = 0; q < 20; q++) ipcRenderer.send(${JSON.stringify(trust.answerChannel)},
        { question: q, identity: 'fs2:1:2:3', choice: 'this-folder', level: 0 }); return 'sent'; })()`);
    const asked = await js(project,
      `require('electron').ipcRenderer.invoke(${JSON.stringify(trust.questionChannel)}).then((q) => q === null, () => true)`);
    await wait(300);
    check(sent === 'sent' && recorded().length === 0, "the project's page cannot answer the dialog");
    check(asked, "the project's page is not given the question");
    done(project);
  }

  { // the control: after the quiet second the answer counts, once
    const project = await fresh();
    const d = await shown(project);
    await wait(1300);
    await answerFrom(d, 'this-folder', 0);
    await until(() => recorded().length > 0);
    await wait(800);  // room for a stray "not now" to show
    const r = recorded();
    check(r.length === 1 && r[0].join(' ') === `trust add -- ${folder}`, 'after the quiet second the answer is recorded, with the folder after --');
    check(await until(() => d.isDestroyed()), 'the dialog closes');
    check(await until(() => trust.state(project) === 'tsTrusted'), 'the window is trusted');
    done(project);
  }

  { // the folder above, and a refused level
    const project = await fresh();
    const d = await shown(project);
    await wait(1300);
    await answerFrom(d, 'folder-above', 2);
    await wait(500);
    check(recorded().length === 0 && !d.isDestroyed(), 'a level that is refused cannot be chosen');
    await wait(1300);
    await answerFrom(d, 'folder-above', 1);
    await until(() => recorded().length > 0);
    check(recorded().map((c) => c.join(' ')).join('|') === `trust add -- ${path.dirname(folder)}`, 'the folder above is recorded by its path from ct');
    done(project);
  }

  { // a chosen button answers from the keyboard once the second is over
    const project = await fresh();
    const d = await shown(project);
    await wait(1300);
    await js(d, 'document.getElementById("trust").focus(); 1');
    press(d, 'Return', '\r');
    check(await until(() => recordedText() === `trust add -- ${folder}`), 'Return on the chosen Trust button answers after the quiet second');
    done(project);
  }

  { // a key starts the quiet second again
    const project = await fresh();
    const d = await shown(project);
    // The key comes late in the first second, the answer after that second:
    // only the key's new second refuses it.
    await wait(Math.max(0, shownAt + 700 - Date.now()));
    key(d, 'A');
    await wait(Math.max(0, shownAt + 1200 - Date.now()));
    await answerFrom(d, 'this-folder', 0);
    await wait(200);
    check(Date.now() - shownAt < 1700 && recorded().length === 0, 'a key in the quiet second starts it again');
    await wait(Math.max(0, shownAt + 2000 - Date.now()));
    await answerFrom(d, 'this-folder', 0);
    check(await until(() => recorded().length === 1), 'control: a second after the key the answer counts');
    done(project);
  }

  { // closing and Escape are "not now"
    const project = await fresh();
    const d = await shown(project);
    d.close();
    check(await until(() => recorded().map((c) => c.join(' ')).join('|') === `trust decline -- ${folder}`), 'closing the dialog is "not now"');
    done(project);
    const again = await fresh();
    const e = await shown(again);
    await wait(200);
    key(e, 'Escape');
    check(await until(() => recorded().map((c) => c.join(' ')).join('|') === `trust decline -- ${folder}`), 'Escape is "not now"');
    done(again);
  }

  { // the project window closes
    const project = await fresh();
    const d = await shown(project);
    project.destroy();
    check(await until(() => d.isDestroyed()), 'the dialog closes with its project window');
    await wait(300);
    check(recorded().length === 0, 'and records nothing');
    const closed = await fresh();
    const e = await shown(closed);
    closed.close();
    check(await until(() => e.isDestroyed()), 'the dialog closes when the user closes its project window');
    await wait(300);
    check(recorded().length === 0, 'and that records nothing either');
  }

  { // Escape, and the window asks again while "not now" waits for its answer
    fs.writeFileSync(state, 'restricted\n');
    fs.rmSync(log, { force: true });
    const esc = path.join(work, 'projects', 'esc'); // ct answers about it after half a second
    fs.mkdirSync(esc, { recursive: true });
    const project = new BrowserWindow({ width: 800, height: 600, show: true });
    await project.loadFile(path.join(work, 'project.html'));
    await trust.offer(project, esc);
    const d = await shown(project);
    await wait(1300);
    key(d, 'Escape');
    await until(() => d.isDestroyed());
    await wait(150);
    fs.writeFileSync(fast, '');  // the refresh answers before the "not now"'s own ask
    touchLedger();
    check(await until(() => recordedText() === `trust decline -- ${folder}`), 'a "not now" is recorded when the window asks again at the same time');
    fs.rmSync(fast, { force: true });
    done(project);
  }

  { // the window asks again while its first question is on its way
    fs.writeFileSync(state, 'restricted\n');
    fs.rmSync(log, { force: true });
    const slowr = path.join(work, 'projects', 'slowr');
    fs.mkdirSync(slowr, { recursive: true });
    const project = new BrowserWindow({ width: 800, height: 600, show: true });
    await project.loadFile(path.join(work, 'project.html'));
    const first = trust.offer(project, slowr);
    await wait(200);
    fs.writeFileSync(fast, '');  // the refresh answers before the first ask
    touchLedger();
    await first;
    fs.rmSync(fast, { force: true });
    check(!!(await shown(project)), 'asking again meanwhile does not cancel the dialog');
    done(project);
  }

  { // an answer that cannot be had says nothing about the folder
    const project = await fresh();
    const d = await shown(project);
    fs.writeFileSync(state, 'missing\n');
    touchLedger();
    const unread = await until(() => trust.state(project) === 'tsUnread');
    await wait(300);
    check(unread && !d.isDestroyed() && dialogOf(project) === d && recorded().length === 0, 'a failed answer leaves the question open');
    fs.writeFileSync(state, 'restricted\n');
    done(project);
  }

  { // a folder replaced at the path while no dialog is open
    const project = await fresh('declined');
    await wait(300);
    fs.writeFileSync(state, 'replaced\n');
    touchLedger();
    const n = await shown(project);
    check(!!n && await js(n, 'window.ctTrust.question().then((q) => q.identity)') === 'fs2:9:9:9',
      'a folder put at the path of a decided one is asked about');
    done(project);
  }

  { // two windows on the folder: an answer in one ends the question in the other
    const a = await fresh();
    const da = await shown(a);
    const b = new BrowserWindow({ width: 400, height: 300, show: true });
    await b.loadFile(path.join(work, 'project.html'));
    await trust.offer(b, folder);
    const db = await shown(b);
    check(!!db && db !== da, 'a second window on the folder gets its own dialog');
    await wait(1300);
    await answerFrom(da, 'this-folder', 0);
    await until(() => recorded().length > 0);
    if (!db.isDestroyed()) key(db, 'Escape');
    check(await until(() => db.isDestroyed()), 'the other dialog is closed by Escape');
    await wait(800);
    check(recordedText() === `trust add -- ${folder}`, 'closing the other dialog afterwards records no "not now"');
    check(await until(() => trust.state(b) === 'tsTrusted'), 'and the other window is trusted too');
    done(a); done(b);
  }

  { // "not now" in one window while trust is given in the other: the later answer lands last
    fs.writeFileSync(state, 'restricted\n');
    fs.rmSync(log, { force: true });
    fs.rmSync(fast, { force: true });
    const esc = path.join(work, 'projects', 'esc'); // ct answers about it after half a second
    fs.mkdirSync(esc, { recursive: true });
    const a = new BrowserWindow({ width: 800, height: 600, show: true });
    await a.loadFile(path.join(work, 'project.html'));
    await trust.offer(a, esc);
    const da = await shown(a);
    const b = new BrowserWindow({ width: 400, height: 300, show: true });
    await b.loadFile(path.join(work, 'project.html'));
    await trust.offer(b, esc);
    const db = await shown(b);
    await wait(1300);
    key(db, 'Escape');  // b's "not now" asks again (half a second), then records
    await until(() => db.isDestroyed(), 1000);  // its turn is taken when the dialog closes
    await wait(50);
    await answerFrom(da, 'this-folder', 0);  // a's trust comes meanwhile
    await until(() => recorded().length >= 2, 4000);
    await wait(800);
    check(recordedText() === `trust decline -- ${folder}|trust add -- ${folder}`, 'a trust given while another window says "not now" lands after it');
    check(await until(() => trust.state(a) === 'tsTrusted'), 'and that window is trusted');
    done(a); done(b);
  }

  { // the window opens another folder while it asks
    const project = await fresh();
    const d = await shown(project);
    const other = path.join(work, 'projects', 'other');
    fs.mkdirSync(other, { recursive: true });
    await trust.offer(project, other);
    await wait(500);
    check(d.isDestroyed() && recorded().length === 0, 'opening another folder ends the question without a "not now"');
    done(project);
  }

  { // another folder is put at the path while the dialog asks
    const project = await fresh();
    const d = await shown(project);
    fs.writeFileSync(state, 'replaced\n');
    touchLedger();
    check(await until(() => d.isDestroyed()) && recorded().length === 0, 'a folder replaced at the path ends the question about the old one');
    const n = await shown(project);
    check(!!n && n !== d && await js(n, 'window.ctTrust.question().then((q) => q.identity)') === 'fs2:9:9:9',
      'and the folder now there is asked about by itself');
    done(project);
  }

  { // a trusted window opens another folder
    const project = await fresh('trusted');
    await until(() => trust.state(project) === 'tsTrusted');
    const slower = path.join(work, 'projects', 'slower');
    fs.mkdirSync(slower, { recursive: true });
    const moving = trust.offer(project, slower);
    await wait(100);
    check(trust.state(project) === 'tsUnread', 'while the window asks about its new folder it holds nothing of the old one');
    await moving;
    done(project);
  }

  { // a late answer about the window's earlier folder
    const project = await fresh();
    const slow = path.join(work, 'projects', 'slow');
    fs.mkdirSync(slow, { recursive: true });
    const first = trust.offer(project, slow);
    await trust.offer(project, folder);
    await first;
    await wait(300);
    check(trust.state(project) === 'tsRestricted' && !!dialogOf(project), "a late answer about the earlier folder does not replace the window's own");
    done(project);
    // The same folder: its first answer (trusted) comes back after a newer one.
    const flip = path.join(work, 'projects', 'flip');
    fs.mkdirSync(flip, { recursive: true });
    const again = await fresh();
    done(again);
    const window = new BrowserWindow({ width: 400, height: 300, show: true });
    await window.loadFile(path.join(work, 'project.html'));
    const slowFirst = trust.offer(window, flip);
    await wait(300);
    touchLedger();
    await slowFirst;
    await wait(300);
    check(trust.state(window) === 'tsRestricted', 'a late answer about the same folder does not replace a newer one');
    done(window);
  }

  { // what the dialog's page can do
    const project = await fresh();
    const d = await shown(project);
    check(await js(d, 'typeof require') === 'undefined', 'the dialog has no node');
    check(await js(d, 'Object.keys(window.ctTrust).sort().join(",")') === 'answer,question', 'the dialog has exactly two calls');
    check(await js(d, "fetch('file:///etc/hostname').then(() => 'loaded', () => 'refused')") === 'refused', 'the dialog loads no other file');
    await js(d, "location.href = 'file:///etc/hostname'; 1");
    await wait(500);
    check(!d.isDestroyed() && d.webContents.getURL().endsWith('/trust/dialog.html'), 'the dialog cannot go to another page');
    check(await js(d, 'document.getElementById("message").textContent').then((t) => !!t && t.includes(folder)), 'it names the folder');
    done(project);
  }

  { // a volume that keeps no decision: trust lasts while windows on the folder are open
    const project = await fresh('unkept');
    const d = await shown(project);
    check(await js(d, 'document.getElementById("detail").textContent').then((t) => !!t && t.includes('not kept')),
      'on a volume that keeps nothing the dialog says the decision is not kept');
    await wait(1300);
    await answerFrom(d, 'folder-above', 1);
    await wait(400);
    check(!d.isDestroyed() && trust.state(project) === 'tsRestricted', 'no folder above it can be chosen there');
    await wait(1300);
    await answerFrom(d, 'this-folder', 0);
    check(await until(() => trust.state(project) === 'tsTrusted') && recorded().length === 0,
      'trust there holds for the window and nothing is recorded');
    const second = new BrowserWindow({ width: 400, height: 300, show: true });
    await second.loadFile(path.join(work, 'project.html'));
    await trust.offer(second, folder);
    await wait(300);
    check(!dialogOf(second) && trust.state(second) === 'tsTrusted', 'a second window on the folder holds it without a dialog');
    project.destroy();
    await wait(200);
    check(trust.state(second) === 'tsTrusted', 'and keeps it when the first window closes');
    fs.writeFileSync(state, 'missing\n');
    touchLedger();
    const lost = await until(() => trust.state(second) === 'tsUnread');
    fs.writeFileSync(state, 'unkept\n');
    touchLedger();
    check(lost && await until(() => trust.state(second) === 'tsTrusted'), 'an answer that could not be had meanwhile does not end it');
    second.destroy();
    const third = await fresh('unkept');
    check(!!(await shown(third)) && trust.state(third) === 'tsRestricted', 'after the last window closed the next opening asks again');
    done(third);
  }

  { // two windows open on a volume that keeps nothing, both asking
    const a = await fresh('unkept');
    const da = await shown(a);
    const b = new BrowserWindow({ width: 400, height: 300, show: true });
    await b.loadFile(path.join(work, 'project.html'));
    await trust.offer(b, folder);
    const db = await shown(b);
    await wait(1300);
    await answerFrom(da, 'this-folder', 0);
    check(await until(() => db.isDestroyed()) && trust.state(b) === 'tsTrusted',
      'trust given in one window holds for the other window already open there');
    a.destroy();
    await wait(200);
    check(trust.state(b) === 'tsTrusted' && recorded().length === 0, 'and stays with it when the first window closes');
    b.destroy();
  }

  { // a start in a trusted folder runs, and asks ct afresh for it
    const project = await fresh('trusted');
    await wait(300);
    const before = answers();
    const t = start(project, 'task');
    await until(() => t.done);
    check(t.value === 'sgTrusted', 'a task in a trusted folder runs');
    check(answers() === before + 1, 'and ct was asked again for that start');
    check(!dialogOf(project), 'and no dialog opens');
    done(project);
  }

  { // a language server in a restricted folder: nothing starts, no dialog
    const project = await fresh('declined');
    await wait(300);
    const t = start(project, 'language server');
    await until(() => t.done);
    check(t.value === 'sgRefused', 'a language server does not start in a restricted folder');
    check(!dialogOf(project), 'and no dialog opens for it');
    done(project);
  }

  { // a task in a restricted folder: the dialog offers to run it once
    const project = await fresh('declined');
    await wait(300);
    const t = start(project, 'task');
    const d = await shown(project);
    check(!!d && await js(d, 'document.getElementById("runOnceCommand").textContent') === 'cargo build --release',
      'a task in a restricted folder opens the dialog with its exact command');
    check(!!d && await js(d, 'document.getElementById("runOnceEnv").textContent') === "RUSTFLAGS='-C x'",
      'and its environment changes');
    check(!!d && await js(d, 'document.getElementById("runOnceFolder").textContent') === folder, 'and its folder');
    await answerFrom(d, 'run-once', 0);
    await wait(300);
    check(!t.done && !d.isDestroyed(), '"Run this once" inside the quiet second runs nothing');
    await wait(Math.max(0, shownAt + 1100 - Date.now()));
    await answerFrom(d, 'run-once', 0);
    await until(() => t.done);
    check(t.value === 'sgOnce', '"Run this once" after the quiet second runs the task');
    check(recorded().length === 0, 'and records nothing');
    const again = start(project, 'task');
    const d2 = await shown(project);
    check(!again.done && !!d2, 'a second start asks again');
    key(d2, 'Escape');
    await until(() => again.done);
    check(again.value === 'sgRefused' && recorded().length === 0, 'and Escape there runs nothing and records nothing new');
    done(project);
  }

  { // trust given in that dialog lets the start run
    const project = await fresh('declined');
    await wait(300);
    const t = start(project, 'build command');
    const d = await shown(project);
    await wait(Math.max(0, shownAt + 1100 - Date.now()));
    await answerFrom(d, 'this-folder', 0);
    await until(() => t.done, 4000);
    check(recordedText() === `trust add -- ${folder}`, 'trust given in the dialog a start opened is recorded');
    check(t.value === 'sgTrusted', 'and the start runs');
    done(project);
  }

  { // a withdrawal that no watch saw stops the next start
    const project = await fresh('trusted');
    await wait(300);
    const first = start(project, 'language server');
    await until(() => first.done);
    fs.writeFileSync(state, 'restricted\n');  // the ledger folder untouched: no watch fires
    const next = start(project, 'language server');
    await until(() => next.done);
    check(first.value === 'sgTrusted', 'a language server starts while the folder is trusted');
    check(next.value === 'sgRefused', 'after a withdrawal no watch saw, the next start does not');
    done(project);
  }

  { // another folder put at the path: nothing starts for it
    const project = await fresh('trusted');
    await wait(300);
    fs.writeFileSync(state, 'replaced\n');
    const v = JSON.parse(await trust.mayStart(project, 'task'));
    check(v.allowed === false && v.replaced === true, 'a task does not start in a folder replaced since the answer');
    check(v.mayRunOnce === false, 'and is not offered to run once there');
    done(project);
  }

  { // "Run this once" is for the folder that was shown
    const project = await fresh('declined');
    await wait(300);
    const t = start(project, 'task');
    const d = await shown(project);
    fs.writeFileSync(state, 'replaced\n');
    await wait(Math.max(0, shownAt + 1100 - Date.now()));
    await answerFrom(d, 'run-once', 0);
    await until(() => t.done, 4000);
    check(t.value === 'sgRefused', '"Run this once" does not run in another folder put at the path meanwhile');
    done(project);
  }

  { // a withdrawal ends what trust let run, and only that
    const project = await fresh('trusted');
    await wait(300);
    let ended = 0, endedOnce = 0;
    const t = start(project, 'task');
    await until(() => t.done);
    trust.endOnWithdrawal(project, 'task', () => { ended++; });
    touchLedger();  // the ledger changed, the answer did not: nothing ends
    await wait(600);
    check(t.value === 'sgTrusted' && ended === 0, 'a start trust let run goes on while the folder stays trusted');
    fs.writeFileSync(state, 'restricted\n');
    touchLedger();
    await until(() => ended > 0, 3000);
    check(ended === 1, 'a withdrawal ends the start trust let run');
    trust.endOnWithdrawal(project, 'again', () => { endedOnce++; });
    touchLedger();
    await until(() => endedOnce > 0, 3000);
    check(endedOnce === 1, 'a start registered after the window lost its trust ends at the next answer');
    done(project);
  }

  { // a start that ended is not ended again, and a newer one keeps its name
    const project = await fresh('trusted');
    await wait(300);
    let first = 0, second = 0, finished = 0;
    const done1 = () => { finished++; };
    trust.endOnWithdrawal(project, 'build', done1);
    trust.forgetStart(project, 'build', done1);
    const s1 = () => { first++; }, s2 = () => { second++; };
    trust.endOnWithdrawal(project, 'task', s1);
    trust.endOnWithdrawal(project, 'task', s2);
    trust.forgetStart(project, 'task', s1);
    fs.writeFileSync(state, 'restricted\n');
    touchLedger();
    await until(() => second > 0, 3000);
    await wait(300);
    check(finished === 0, 'a start that has ended is not ended again by a withdrawal');
    check(second === 1 && first === 0, 'forgetting an older start keeps the newer one under its name');
    done(project);
  }

  { // the build command asks before it runs: refused, nothing runs
    const project = await fresh('declined');
    await wait(300);
    const sent = [];
    project.webContents.send = (channel, payload) => { sent.push([channel, payload]); };
    trust.useMainWindow(project);
    const built = path.join(work, 'build-ran');
    fs.rmSync(built, { force: true });
    trust.build(`echo ran > '${built}'`, folder);
    const d = await shown(project);
    if (d) key(d, 'Escape');  // no dialog: the build did not ask, and the check below says so
    await until(() => sent.some(([c]) => c === 'CODETRACER::build-code'), 4000);
    const code = sent.find(([c]) => c === 'CODETRACER::build-code');
    const said = sent.filter(([c]) => c === 'CODETRACER::build-stderr').map(([, p]) => p.data).join('');
    check(!!code && code[1].code === 126 && !fs.existsSync(built) && said.includes('ct trust'),
      'a build in a restricted folder runs nothing and says how to trust the folder');
    trust.useMainWindow(null);
    done(project);
  }

  { // ...and runs in a trusted folder
    const project = await fresh('trusted');
    await wait(300);
    const sent = [];
    project.webContents.send = (channel, payload) => { sent.push([channel, payload]); };
    trust.useMainWindow(project);
    const built = path.join(work, 'build-ran');
    fs.rmSync(built, { force: true });
    trust.build(`echo ran > '${built}'`, folder);
    await until(() => sent.some(([c]) => c === 'CODETRACER::build-code'), 4000);
    const code = sent.find(([c]) => c === 'CODETRACER::build-code');
    check(!!code && code[1].code === 0 && fs.existsSync(built), 'a build in a trusted folder runs');
    trust.useMainWindow(null);
    done(project);
  }

  { // a recording asks before ct record starts: refused, nothing runs
    const project = await fresh('declined');
    await wait(300);
    const sent = [];
    project.webContents.send = (channel, payload) => { sent.push([channel, payload]); };
    trust.useMainWindow(project);
    fs.rmSync(recorderMark, { force: true });
    const run = trust.runProgram(undefined, { workspaceRoot: folder });
    const d = await shown(project);
    if (d) key(d, 'Escape');  // no dialog: the recording did not ask, and the check below says so
    await run;
    const settled = sent.find(([c]) => c === 'CODETRACER::program-run-settled');
    check(!!settled && String(settled[1].errorMessage).includes('ct trust') && !fs.existsSync(recorderMark),
      'a recording in a restricted folder starts nothing and says how to trust the folder');
    trust.useMainWindow(null);
    done(project);
  }

  { // ...and starts in a trusted folder
    const project = await fresh('trusted');
    await wait(300);
    const sent = [];
    project.webContents.send = (channel, payload) => { sent.push([channel, payload]); };
    trust.useMainWindow(project);
    fs.rmSync(recorderMark, { force: true });
    await trust.runProgram(undefined, { workspaceRoot: folder });
    check(fs.existsSync(recorderMark) && fs.readFileSync(recorderMark, 'utf8').startsWith('record '),
      'a recording in a trusted folder starts ct record');
    trust.useMainWindow(null);
    done(project);
  }

  // A window whose messages are kept, the one the main process answers to.
  async function answering(start) {
    const project = await fresh(start);
    await wait(300);
    const sent = [];
    project.webContents.send = (channel, payload) => { sent.push([channel, payload]); };
    trust.useMainWindow(project);
    return { project, sent, said: (channel) => sent.filter(([c]) => c === channel).map(([, p]) => p) };
  }
  const finished = (w) => { trust.useMainWindow(null); done(w.project); };
  const script = (name, body) => {
    const file = path.join(work, name);
    fs.writeFileSync(file, `#!/bin/sh\n${body}\n`, { mode: 0o700 });
    return file;
  };
  // Refused starts in a restricted folder: the run-once dialog, answered "not now".
  async function notNow(project) { const d = await shown(project); if (d) key(d, 'Escape'); }

  { // the verification action asks before it runs
    const ran = path.join(work, 'verification-ran');
    fs.rmSync(ran, { force: true });
    const argv = ['/bin/sh', '-c', `echo ran > '${ran}'`];
    const w = await answering('declined');
    trust.verify(argv, folder);
    await notNow(w.project);
    await until(() => w.said('CODETRACER::verification-failed-to-start').length > 0, 4000);
    const why = w.said('CODETRACER::verification-failed-to-start').map((p) => String(p.reason)).join('');
    check(why.includes('ct trust') && !fs.existsSync(ran),
      'a verification in a restricted folder runs nothing and says how to trust the folder');
    finished(w);
    const t = await answering('trusted');
    trust.verify(argv, folder);
    check(await until(() => fs.existsSync(ran), 4000), 'a verification in a trusted folder runs');
    finished(t);
  }

  { // the Nim-to-C listing asks before it compiles
    const ran = path.join(work, 'listing-ran');
    fs.rmSync(ran, { force: true });
    const nim = script('fake-nim', `echo "$@" > '${ran}'`);
    const source = path.join(folder, 'listed.nim');
    fs.writeFileSync(source, 'echo 1\n');
    const cache = path.join(work, 'listing-cache');
    const w = await answering('declined');
    const answer = trust.listing(nim, source, cache);
    await notNow(w.project);
    const message = await answer;
    check(String(message).includes('ct trust') && !fs.existsSync(ran),
      'the Nim-to-C listing in a restricted folder compiles nothing and says how to trust the folder');
    finished(w);
    const t = await answering('trusted');
    await trust.listing(nim, source, cache);
    check(fs.existsSync(ran), 'the Nim-to-C listing in a trusted folder compiles');
    finished(t);
  }

  { // an apply-edit command asks before it runs, and the queue goes on after a refusal
    const ran = path.join(work, 'edit-ran');
    fs.rmSync(ran, { force: true });
    const command = script('fake-apply-edit', `echo ran >> '${ran}'`);
    const report = path.join(work, 'edit-report.json');
    trust.useFolder(folder);
    const w = await answering('declined');
    trust.applyEdit(command, report, []);
    await notNow(w.project);
    await until(() => w.said('CODETRACER::hcr-apply-edit-result').length > 0, 4000);
    const why = w.said('CODETRACER::hcr-apply-edit-result').map((p) => JSON.stringify(p)).join('');
    check(why.includes('ct trust') && !fs.existsSync(ran),
      'an apply-edit command in a restricted folder runs nothing and says how to trust the folder');
    finished(w);
    const t = await answering('trusted');
    trust.applyEdit(command, report, []);
    check(await until(() => fs.existsSync(ran), 4000), 'the next apply-edit, in a trusted folder, runs');
    finished(t);
    trust.useFolder(null);
  }

  { // a launch under hot code reload asks before it touches its session folder
    const ranCoordinator = path.join(work, 'coordinator-ran');
    fs.rmSync(ranCoordinator, { force: true });
    const coordinator = script('fake-coordinator', `echo "$@" > '${ranCoordinator}'`);
    const program = script('fake-target', 'exit 0');
    const session = path.join(work, 'hcr-session');
    fs.mkdirSync(session, { recursive: true });
    const kept = path.join(session, 'kept');
    fs.writeFileSync(kept, 'a file of the project\'s\n');
    fs.mkdirSync(path.join(folder, '.vscode'), { recursive: true });
    fs.writeFileSync(path.join(folder, '.vscode', 'launch.json'), JSON.stringify({ version: '0.2.0',
      configurations: [{ name: 'live', type: 'cppdbg', request: 'launch', program, cwd: folder,
        hcr: { coordinator, targetSymbol: 'step', sessionDir: session } }] }));
    trust.useFolder(folder);
    const w = await answering('declined');
    const launched = trust.launchUnderHcr('live');
    await notNow(w.project);
    await launched;
    const refused = w.said('CODETRACER::hcr-session-status').find((p) => String(p.status) === 'hcr-launch-restricted');
    check(!!refused && String(refused.message).includes('ct trust') && fs.existsSync(kept) && !fs.existsSync(ranCoordinator),
      'a launch under hot code reload in a restricted folder starts nothing, leaves its session folder as it was and says how to trust the folder');
    finished(w);
    const t = await answering('trusted');
    trust.launchUnderHcr('live');
    check(await until(() => fs.existsSync(ranCoordinator), 6000),
      'a launch under hot code reload in a trusted folder starts its coordinator');
    await wait(1000);
    finished(t);
    trust.useFolder(null);
  }

  { // a language server starts only in a trusted folder, and ends with its trust
    const w = await answering('declined');
    const may = await trust.languageServerMayStart('/bin/true', folder);
    check(!may && !dialogOf(w.project), 'a language server in a restricted folder does not start, and asks nothing');
    finished(w);
    const t = await answering('trusted');
    check(await trust.languageServerMayStart('/bin/true', folder), 'a language server in a trusted folder starts');
    let closedEnded = 0, runningEnded = 0;
    const closed = trust.languageServerStarted(() => { closedEnded++; });
    trust.languageServerStarted(() => { runningEnded++; });
    closed();  // its connection closed
    fs.writeFileSync(state, 'restricted\n');
    touchLedger();
    await until(() => runningEnded > 0, 3000);
    await wait(300);
    check(runningEnded === 1 && closedEnded === 0,
      'a withdrawal ends the running language server, not one whose connection closed');
    finished(t);
  }

  { // trust does not reach beyond the workspace
    const project = await fresh('trusted');
    await wait(300);
    const outside = path.join(work, 'outside');
    fs.mkdirSync(outside, { recursive: true });
    const sub = path.join(folder, 'sub');
    fs.mkdirSync(sub, { recursive: true });
    const inside = start(project, 'task', { ...cargo, cwd: sub });
    await until(() => inside.done);
    check(inside.value === 'sgTrusted', 'a start in a folder inside the trusted workspace runs');
    const out = start(project, 'task', { ...cargo, cwd: outside });
    await until(() => out.done);
    check(out.value === 'sgRefused' && !dialogOf(project),
      'a start the trusted window asks for in a folder outside the workspace does not run, and asks nothing');
    fs.mkdirSync(beside, { recursive: true });
    const there = start(project, 'task', { ...cargo, cwd: beside });
    await until(() => there.done);
    check(there.value === 'sgTrusted', 'a start in a folder outside the workspace that is trusted itself runs');
    const link = path.join(folder, 'leads-out');
    fs.rmSync(link, { force: true });
    fs.symlinkSync(outside, link);
    const linked = start(project, 'task', { ...cargo, cwd: link });
    await until(() => linked.done);
    check(linked.value === 'sgRefused' && !dialogOf(project),
      'a folder in the workspace that is a link to one outside it is judged where it leads');
    const unnamed = start(project, 'task', { ...cargo, cwd: '' });
    await until(() => unnamed.done);
    check(unnamed.value === 'sgTrusted', 'a start that names no folder runs on the workspace\'s trust');
    done(project);
  }

  { // a start that names a file and no folder is judged by the file's folder
    const project = await fresh('trusted');
    await wait(300);
    const sent = [];
    project.webContents.send = (channel, payload) => { sent.push([channel, payload]); };
    trust.useMainWindow(project);
    const outside = path.join(work, 'outside'), beside = path.join(work, 'beside');
    for (const f of [outside, beside]) fs.mkdirSync(f, { recursive: true });
    const said = (channel) => sent.filter(([c]) => c === channel).map(([, p]) => JSON.stringify(p)).join('');
    const marks = () => (fs.existsSync(recorderMark) ? fs.readFileSync(recorderMark, 'utf8') : '');
    // A test recording (`ct record-test <name> <path>`).
    for (const f of [outside, beside]) fs.writeFileSync(path.join(f, 'case_test.py'), 'def test_it(): pass\n');
    fs.rmSync(recorderMark, { force: true });
    await trust.runTest(undefined, { testName: 'test_it', path: path.join(outside, 'case_test.py'), line: 1, column: 1 });
    await until(() => said('CODETRACER::test-run-settled').length > 0, 4000);
    check(!marks().includes('record-test') && said('CODETRACER::test-run-settled').includes('ct trust') && !dialogOf(project),
      'a test in a restricted folder outside the trusted workspace records nothing, and asks nothing');
    await trust.runTest(undefined, { testName: 'test_it', path: path.join(beside, 'case_test.py'), line: 1, column: 1 });
    check(await until(() => marks().includes(`record-test test_it ${path.join(beside, 'case_test.py')}`), 4000),
      'a test in a folder outside the workspace that is trusted itself is recorded');
    check(await until(() => marks().includes(`cwd=${beside}\n`), 4000),
      'a test recorded there runs in that folder, where its tools look for their settings');
    // The build before a recording (`ct build <file>`).
    for (const f of [outside, beside]) fs.writeFileSync(path.join(f, 'prog.c'), 'int main(void) { return 0; }\n');
    fs.rmSync(recorderMark, { force: true }); sent.length = 0; trust.forgetRecordProcess();
    // Bounded: a build that wrongly ran goes on to record, which this case
    // does not wait for; its check below says what happened.
    const bounded = (p) => Promise.race([p, wait(4000)]);
    await bounded(trust.newRecord(undefined, { filename: path.join(outside, 'prog.c'), args: [], options: {}, projectOnly: false, recordBackend: '' }));
    check(!marks().includes('build ') && said('CODETRACER::failed-record').includes('ct trust') && !dialogOf(project),
      'a build of a file in a restricted folder outside the trusted workspace runs nothing, and asks nothing');
    fs.rmSync(recorderMark, { force: true }); trust.forgetRecordProcess();
    await bounded(trust.newRecord(undefined, { filename: path.join(beside, 'prog.c'), args: [], options: {}, projectOnly: false, recordBackend: '' }));
    check(marks().includes(`build ${path.join(beside, 'prog.c')}`),
      'a build of a file in a folder outside the workspace that is trusted itself runs');
    check(marks().includes(`build ${path.join(beside, 'prog.c')}\ncwd=${beside}\n`),
      'a build there runs in that folder, where its tools look for their settings');
    trust.forgetRecordProcess();
    trust.useMainWindow(null);
    done(project);
  }

  { // another folder at the path ends what trust let run for the old one
    const project = await fresh('trusted');
    await wait(300);
    let ended = 0;
    trust.endOnWithdrawal(project, 'task', () => { ended++; });
    fs.writeFileSync(state, 'replaced\n');
    touchLedger();
    await until(() => ended > 0, 3000);
    check(ended === 1, 'another folder put at the path ends what trust let run for the old one');
    done(project);
  }

  { // a recording whose options replace the environment: "Run this once"
    // shows exactly what they change
    const w = await answering('declined');
    fs.writeFileSync(path.join(folder, 'env_case.py'), 'print(1)\n');
    fs.rmSync(recorderMark, { force: true }); trust.forgetRecordProcess();
    const env = { ...process.env, CT_CASE_ADDED: 'yes' };
    const run = trust.newRecord(undefined, { filename: path.join(folder, 'env_case.py'), args: [], options: { cwd: folder, env }, projectOnly: false, recordBackend: '' });
    const d = await shown(w.project);
    check(!!d && await js(d, 'document.getElementById("runOnceEnv").textContent') === 'CT_CASE_ADDED=yes',
      'a recording whose environment adds a variable shows exactly that change for "Run this once"');
    if (d) key(d, 'Escape');
    await Promise.race([run, wait(4000)]);
    check(!fs.existsSync(recorderMark), 'and, answered "not now", records nothing');
    trust.forgetRecordProcess();
    finished(w);
  }

  { // ...and one that also takes a variable away is not offered it
    process.env.CT_CASE_KEPT = 'here';
    try {
    const w = await answering('declined');
    const env = { ...process.env };
    delete env.CT_CASE_KEPT;
    fs.rmSync(recorderMark, { force: true }); trust.forgetRecordProcess();
    const run = trust.newRecord(undefined, { filename: path.join(folder, 'env_case.py'), args: [], options: { cwd: folder, env }, projectOnly: false, recordBackend: '' });
    const d = await shown(w.project);
    if (d) key(d, 'Escape');
    await Promise.race([run, wait(4000)]);
    const failed = w.said('CODETRACER::failed-record').map((p) => JSON.stringify(p)).join('');
    check(!d && failed.includes('ct trust') && !fs.existsSync(recorderMark),
      'a recording whose environment also takes a variable away asks nothing, records nothing and says how to trust the folder');
    trust.forgetRecordProcess();
    finished(w);
    } finally { delete process.env.CT_CASE_KEPT; }
  }

  { // a launch under hot code reload that would take an inherited variable
    // away from its program is not offered "Run this once" either
    fs.rmSync(path.join(work, 'coordinator-ran'), { force: true });
    process.env.CODETRACER_HCR_SESSION_DIR = path.join(work, 'inherited-session');
    try {
      trust.useFolder(folder);
      const w = await answering('declined');
      const launched = trust.launchUnderHcr('live');
      const d = await shown(w.project);
      if (d) key(d, 'Escape');
      await Promise.race([launched, wait(4000)]);
      const refused = w.said('CODETRACER::hcr-session-status').find((p) => String(p.status) === 'hcr-launch-restricted');
      check(!d && !!refused && String(refused.message).includes('ct trust') && !fs.existsSync(path.join(work, 'coordinator-ran')),
        'a launch under hot code reload that takes an inherited variable away asks nothing, starts nothing and says how to trust the folder');
      finished(w);
    } finally { delete process.env.CODETRACER_HCR_SESSION_DIR; trust.useFolder(null); }
  }

  { // when the question itself fails, nothing starts, and the verdict says how it failed
    const project = await fresh('trusted');
    await wait(300);
    const unreadable = 'the trust decisions could not be read';
    const failing = async (marker, text, what) => {
      fs.writeFileSync(path.join(work, marker), '');
      const v = JSON.parse(await trust.mayStart(project, 'task'));
      fs.rmSync(path.join(work, marker), { force: true });
      // The folder it is about is named too (the window's).
      check(v.allowed === false && v.reason === unreadable && v.detail === `${text}, about ${folder}` && v.mayRunOnce === false, what);
    };
    await failing('fails', 'ct trust answer did not answer', 'a ct that exits with an error starts nothing, and says so');
    await failing('garbage', 'the answer was not JSON', 'an answer that is not JSON starts nothing, and says so');
    await failing('hangs', 'ct trust answer ran past its time', 'a ct that does not answer in time starts nothing, and says so');
    trust.useCt(path.join(work, 'no-such-ct'));
    const v = JSON.parse(await trust.mayStart(project, 'task'));
    trust.useCt(ct);
    check(v.allowed === false && v.reason === unreadable && v.detail === `ct could not be started, about ${folder}`,
      'a ct that cannot be started starts nothing, and says so');
    done(project);
  }

  { // nothing to offer
    const project = await fresh('declined');
    await wait(500);
    check(!dialogOf(project) && trust.state(project) === 'tsRestricted', 'after "not now" the next opening shows no dialog');
    done(project);
    const broken = await fresh('missing');
    await wait(500);
    check(!dialogOf(broken) && trust.state(broken) === 'tsUnread', 'an answer that cannot be had is restricted, unread, without a dialog');
    done(broken);
  }

  { // a "not now" still on its way when the window opens another folder
    const esc = path.join(work, 'projects', 'esc');
    fs.mkdirSync(esc, { recursive: true });
    fs.mkdirSync(away, { recursive: true });
    const project = await fresh('restricted', esc);
    const d = await shown(project);
    d.close();  // "not now": its re-ask about esc takes half a second
    await until(() => d.isDestroyed(), 1000);
    await trust.offer(project, away);
    // At once: esc's re-ask is still on its way, so a dialog that came only
    // after it would be held back meanwhile.
    const atOnce = dialogOf(project);
    const n = await shown(project);
    check(!!atOnce && atOnce === n && n !== d &&
      await js(n, 'window.ctTrust.question().then((q) => q.identity)') === 'fs2:4:5:6',
      'a "not now" on its way for one folder does not hold back the dialog of the next');
    await wait(800);
    check(recorded().length === 0, 'and the "not now" about the folder left records nothing');
    done(project);
  }

  { // the same folder by another path while a "not now" for it is on its way
    const esc = path.join(work, 'projects', 'esc');
    const twin = path.join(work, 'projects', 'twin');
    fs.mkdirSync(twin, { recursive: true });
    const project = await fresh('restricted', esc);
    const d = await shown(project);
    d.close();  // "not now" about esc; the window moves before it is recorded
    await until(() => d.isDestroyed(), 1000);
    await trust.offer(project, twin);
    const n = await shown(project);
    check(!!n && n !== d && recorded().length === 0,
      'a "not now" that comes to nothing offers the question again');
    done(project);
  }

  { // the folders offered change while the dialog is open
    const project = await fresh();
    const d = await shown(project);
    await wait(1100);
    fs.writeFileSync(state, 'shifted\n');
    touchLedger();
    // The newest answer is taken (and the dialog still shows the old folders).
    await until(() => trust.levels(project).includes(elsewhere));
    await answerFrom(d, 'folder-above', 1);
    await wait(800);
    check(recorded().length === 0, 'a click on a folder the dialog no longer offers there records nothing');
    const n = await shown(project);
    check(!!n && n !== d && await js(n, 'document.getElementById("levels").textContent').then((t) => !!t && t.includes(elsewhere)),
      'and the dialog is offered again with the folders that hold now');
    done(project);
  }

  { // the ledger's folder is removed and made again
    const project = await fresh();
    await shown(project);
    fs.rmSync(ledgerDir, { recursive: true, force: true });
    await wait(300);
    fs.mkdirSync(ledgerDir);
    // The window gets the focus and asks again; that answer is taken before
    // the decision is written, so only the watch can bring the decision.
    fs.writeFileSync(state, 'shifted\n');
    project.emit('focus');
    await until(() => trust.levels(project).includes(elsewhere));
    fs.writeFileSync(state, 'trusted\n');
    touchLedger();
    check(await until(() => trust.state(project) === 'tsTrusted', 3000),
      "a decision written after the ledger's folder was made again is noticed without the focus");
    done(project);
  }

  fs.rmSync(work, { recursive: true, force: true });
  console.log(`CHECKS: ${checks}`);
  app.exit(failed > 0 || checks !== 121 ? 1 : 0);
}

app.whenReady().then(main).catch((e) => { console.log(`  [FAILED] the suite raised: ${e && e.stack || e}`); app.exit(1); });
app.on('window-all-closed', () => {});
