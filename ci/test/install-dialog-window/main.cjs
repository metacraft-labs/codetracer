// The installation dialog (`src/frontend/index/install.nim` and
// `src/frontend/subwindow.nim`, compiled) in real Electron windows: which window
// it belongs to, that there is one at most, that it can be opened again, and that
// each of its screens fits into its window.
// The main windows are bare pages that send the message a notice's "Install"
// button sends.
const { app, BrowserWindow, ipcMain } = require('electron');
const fs = require('fs'), path = require('path');
let failed = 0;
// Nothing here may wait for ever, whatever doesn't answer.
setTimeout(() => { console.log('ERROR it took more than three minutes'); app.exit(4); }, 180000);
const check = (ok, what) => { if (!ok) failed++; console.log(`  [${ok ? 'OK' : 'FAILED'}] ${what}`); };
const wait = (ms) => new Promise((done) => setTimeout(done, ms));
async function until(what, holds) {
  for (let i = 0; i < 100; i++) { if (await holds()) return true; await wait(100); }
  console.log(`  waited 10 s in vain: ${what}`);
  return false;
}
// What Electron or the main process throws is printed, and never passes.
for (const kind of ['uncaughtException', 'unhandledRejection']) {
  process.on(kind, (error) => { failed++; console.log(`  [FAILED] ${kind}: ${error && error.stack || error}`); });
}
const install = require(process.env.CT_INSTALL_MODULE);
const pictures = process.env.CT_INSTALL_DIALOG_PICTURES;
ipcMain.on('CODETRACER::install-ct', (event) => install.installAsked(event));
ipcMain.on('CODETRACER::dismiss-ct-frontend', (event, dontAskAgain) => install.dismissed(event, dontAskAgain));

const mains = new Set();
const dialogs = () => BrowserWindow.getAllWindows().filter((w) => !mains.has(w));
const drawn = (dialog) => dialog.webContents.executeJavaScript("document.querySelectorAll('.dialog-box').length").catch(() => 0);
async function mainWindow() {
  const w = new BrowserWindow({ width: 900, height: 700, webPreferences: { nodeIntegration: true, contextIsolation: false } });
  mains.add(w);
  install.register(w, w.id, w.webContents.id);
  await w.loadFile(path.join(process.env.CODETRACER_PREFIX, 'main.html'));
  return w;
}
const press = (w) => w.webContents.executeJavaScript("require('electron').ipcRenderer.send('CODETRACER::install-ct', {})");
const dismiss = (dialog) => dialog.webContents.executeJavaScript("document.querySelector('.dismiss-btn').click()").catch(() => {});
async function opened(what) {
  const there = await until(what, async () => dialogs().length > 0 && await drawn(dialogs()[0]) === 1);
  check(there, `${what}: the dialog opens and draws its page`);
  return dialogs()[0];
}
async function gone(what) {
  check(await until(what, () => dialogs().length === 0), `${what}: the dialog is gone`);
}
async function picture(dialog, name) {
  if (!pictures) return;
  await wait(500);
  try {
    fs.writeFileSync(path.join(pictures, `${name}.png`), (await dialog.webContents.capturePage()).toPNG());
    console.log(`  picture ${name}.png`);
  } catch (error) { console.log(`  no picture ${name}: ${error}`); }
}
// The dialog's own page, told what the main process tells it.
const tell = (dialog, data) => dialog.webContents.send('CODETRACER::ct-install-status', data);
// Runs in the page. Hidden tooltips have a place and a size as well.
const measured = `(() => {
  const page = document.documentElement, width = page.clientWidth, height = page.clientHeight;
  const inside = (e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.left >= 0 && r.top >= 0 && r.right <= width + 0.5 && r.bottom <= height + 0.5; };
  const buttons = document.querySelectorAll('button'), steps = document.querySelector('.dialog-install-status');
  return { width, height, wide: page.scrollWidth, high: page.scrollHeight,
    button: buttons.length > 0 && inside(buttons[buttons.length - 1]),
    tooltips: document.querySelectorAll('.custom-tooltip').length,
    tooltipsOutside: [...document.querySelectorAll('.custom-tooltip')].filter((e) => !inside(e)).length,
    stepsScroll: steps !== null && steps.scrollHeight > steps.clientHeight };
})()`;
async function fits(dialog, screen, text, { long = false, tooltips = 0 } = {}) {
  check(await until(screen, () => dialog.webContents.executeJavaScript(`document.body.innerText.includes(${JSON.stringify(text)})`)), `${screen}: it is drawn`);
  const m = await dialog.webContents.executeJavaScript(measured);
  const size = `${m.wide}x${m.high} in ${m.width}x${m.height}`;
  check(m.wide <= m.width && m.high <= m.height, `${screen}: the page fits the window (${size})`);
  check(m.button, `${screen}: the last button lies wholly inside the window`);
  if (long) check(m.stepsScroll, `${screen}: the list of the steps scrolls`);
  else check(!m.stepsScroll, `${screen}: nothing inside the page scrolls`);
  check(m.tooltips === tooltips, `${screen}: ${tooltips} tooltip(s) are on the page (${m.tooltips})`);
  if (m.tooltipsOutside) check(false, `${screen}: ${m.tooltipsOutside} tooltip(s) reach out of the window`);
}

app.whenReady().then(async () => {
  console.log(`Electron ${process.versions.electron}`);
  // At the start there is no other window.
  install.openAtStart();
  let dialog = await opened('at the start');
  check(dialog.getParentWindow() === null && !dialog.isModal(), 'at the start: it has no parent and is not modal');
  // Linux with every box: the start menu, PATH, BPF and Agent Harbor.
  await fits(dialog, 'the start screen', 'Do you want to install it now?', { tooltips: 4 });
  await picture(dialog, '1-start');
  await dismiss(dialog);
  await gone('at the start, Dismiss');

  const first = await mainWindow(), second = await mainWindow();
  await press(first);
  dialog = await opened('asked from a window');
  check(dialog.getParentWindow() === first, 'asked from a window: the dialog belongs to it');
  check(dialog.isModal(), 'asked from a window: the dialog is modal');
  const id = dialog.id;
  await press(first);
  await press(second);
  await wait(1500);
  check(dialogs().length === 1 && dialogs()[0].id === id, `asked again while it is open: there is one dialog (${dialogs().length})`);
  // Nobody listens to what Install sends: the page alone goes on.
  const say = (step, status, message = '') => tell(dialog, { kind: 'step', step, status, message });
  const denied = 'Failed to write the start menu entry: Permission denied Additional info: /home/user/.local/share/applications/codetracer.desktop';
  await dialog.webContents.executeJavaScript("document.querySelector('.install-btn').click()");
  await fits(dialog, 'while it installs', 'Installing CodeTracer...');
  await picture(dialog, '2-installing');
  say('path', 'completed'); say('desktop', 'completed'); say('bpf', 'completed');
  say('agent-harbor', 'skipped', 'Agent Harbor was not installed: its installer asks questions. Run `ct install --agent-harbor --path=false --desktop=false --bpf=false` in a terminal.');
  tell(dialog, { kind: 'done', status: 'ok' });
  await fits(dialog, 'installed', 'Installation complete.');
  await picture(dialog, '3-installed');
  say('desktop', 'failed', denied);
  tell(dialog, { kind: 'done', status: 'problem' });
  await fits(dialog, 'a step failed', 'Not everything was installed.');
  await picture(dialog, '4-failed');
  // Many lines, and a path that is longer than a line.
  say('desktop', 'failed', `${`${denied} `.repeat(20)}${'/a-long-name'.repeat(30)}/the-end`);
  await fits(dialog, 'a very long failure message', '/the-end', { long: true });
  await picture(dialog, '5-long-message');
  for (const each of dialogs()) each.close();
  await gone('closed by the window manager');

  await press(second);
  dialog = await opened('asked again after that, from the second window');
  check(dialog.getParentWindow() === second, 'asked from the second window: the dialog belongs to that one');
  await dismiss(dialog);
  await gone('Dismiss');
  await press(first);
  dialog = await opened('asked again after Dismiss');
  check(dialogs().length === 1, 'asked again after Dismiss: there is one dialog');
  await dismiss(dialog);
  await gone('Dismiss, once more');
  // The rule for a Wayland session, read when the dialog is made; this display
  // is still X11.
  process.env.WAYLAND_DISPLAY = 'wayland-0';
  await press(first);
  dialog = await opened('in a Wayland session');
  check(dialog.getParentWindow() === first && !dialog.isModal(), 'in a Wayland session: the dialog belongs to the window and does not block it');
  for (const each of [...dialogs(), first, second]) each.destroy();
  console.log(failed ? `RED ${failed}` : 'GREEN');
  app.exit(failed ? 1 : 0);
}).catch((error) => { console.log('ERROR', error); app.exit(3); });
app.on('window-all-closed', () => {});
