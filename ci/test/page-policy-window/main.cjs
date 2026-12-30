// The desktop's page rules (`src/frontend/index/page_policy.nim`, compiled) in
// real Electron windows made as the app makes its own: where a window can go,
// and which requests reach a server. Each case runs without the rules too and
// must then go through, so a refusal is the rules' doing.
const { app, BrowserWindow, session } = require('electron');
const fs = require('fs'), http = require('http'), os = require('os'), path = require('path');
const rules = require(process.env.CT_PAGE_POLICY_MODULE);

const folder = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'ct-page-policy-')), 'app');
fs.mkdirSync(folder);
for (const page of ['index', 'subwindow', 'other']) {
  fs.writeFileSync(path.join(folder, `${page}.html`), `<!doctype html><title>${page}</title><p>${page}</p>`);
}
const wait = (ms) => new Promise((done) => setTimeout(done, ms));
const serve = (answer) => new Promise((ready) => {
  const server = http.createServer((q, r) => { server.seen.push(q.url); answer(q, r); });
  server.seen = [];
  server.on('upgrade', (q, socket) => { server.seen.push(q.url); socket.on('error', () => {}); socket.destroy(); });
  server.listen(0, '127.0.0.1', () => { server.address_ = `http://127.0.0.1:${server.address().port}`; ready(server); });
});
const foreignPage = (q, r) => {
  const script = q.url === '/s.js';
  r.setHeader('content-type', script ? 'text/javascript' : 'text/html');
  r.end(script ? 'document.title = "RAN " + typeof require' : '<title>foreign</title><script src="/s.js"></script>');
};
let failed = 0;
const check = (ok, what) => { if (!ok) failed++; console.log(`  [${ok ? 'OK' : 'FAILED'}] ${what}`); };

async function windowOf(name, ruled) {
  const ses = session.fromPartition(name);
  if (ruled) rules.install(ses, folder);
  const w = new BrowserWindow({ width: 600, height: 400, webPreferences: { nodeIntegration: true, contextIsolation: false, backgroundThrottling: false, session: ses } });
  await w.loadURL(`file://${folder}/index.html`);
  return w;
}
const titleOf = (w) => Promise.race([w.webContents.executeJavaScript('document.title + " " + location.protocol').catch(() => 'gone'), wait(1500).then(() => 'gone')]);

async function goes(name, ruled, script) {
  const w = await windowOf(`${name} ${ruled}`, ruled);
  await w.webContents.executeJavaScript(script).catch(() => {});
  await wait(700);
  const title = await titleOf(w);
  w.destroy();
  return title;
}

const KINDS = ['script', 'style', 'image', 'font', 'media', 'object', 'fetch', 'post', 'xhr', 'beacon', 'worker', 'socket'];
const askEverything = (base) => `(async () => { const b = ${JSON.stringify(base)}, put = (t, p) => document.body.append(Object.assign(document.createElement(t), p));
  put('script', { src: b + '/script' }); put('link', { rel: 'stylesheet', href: b + '/style' }); new Image().src = b + '/image';
  new FontFace('f', 'url(' + b + '/font)').load().catch(() => {}); put('video', { src: b + '/media', preload: 'auto' }); put('object', { data: b + '/object', type: 'text/html' });
  fetch(b + '/fetch').catch(() => {}); fetch(b + '/post', { method: 'POST', body: 'x' }).catch(() => {});
  const x = new XMLHttpRequest(); x.onerror = () => {}; x.open('GET', b + '/xhr'); x.send(); navigator.sendBeacon(b + '/beacon', 'x');
  new Worker(URL.createObjectURL(new Blob(["fetch('" + b + "/worker').catch(() => {})"]))); new WebSocket(b.replace('http', 'ws') + '/socket').onerror = () => {};
  await new Promise((r) => setTimeout(r, 1200)); })()`;
// Only the request rule: the policy is left out, or it would refuse first.
async function asks(name, ruled, base) {
  const ses = session.fromPartition(name);
  if (ruled) rules.install({ webRequest: { onBeforeRequest: (f) => ses.webRequest.onBeforeRequest(f), onHeadersReceived() {} } }, folder);
  const w = new BrowserWindow({ show: false, webPreferences: { nodeIntegration: true, contextIsolation: false, backgroundThrottling: false, session: ses } });
  await w.loadURL(`file://${folder}/index.html`);
  await w.webContents.executeJavaScript(askEverything(base));
  w.destroy();
}
const kindsIn = (server) => KINDS.filter((k) => server.seen.some((u) => u.startsWith(`/${k}`)));

app.whenReady().then(async () => {
  const listed = await serve(foreignPage);
  rules.allow(listed.address().port, () => listed.listening);
  const places = [
    ['a listed local server', `location.href = '${listed.address_}/'`, 'RAN function http:'],
    ['another page of the app', 'location.href = "other.html"', 'other file:'],
  ];
  for (const [what, script, unruled] of places) {
    const [without, ruled] = await Promise.all([goes(what, false, script), goes(what, true, script)]);
    check(without === unruled, `without the rules a window goes to ${what} (${without})`);
    check(!ruled.includes(unruled.split(' ')[0]), `with them it does not (${ruled})`);
  }
  check(listed.seen.length === 2, `and the server saw the first window alone (${listed.seen.length} requests)`);
  const [second, again, row] = await Promise.all([
    goes('second page', true, 'location.href = "subwindow.html"'), goes('reload', true, 'location.reload()'),
    goes('srcdoc', true, `(() => { const f = document.createElement('iframe'); f.srcdoc = '<p>row</p>'; f.onload = () => { document.title = 'shows ' + f.contentDocument.body.innerText; }; document.body.append(f); })()`)]);
  check(second === 'subwindow file:', 'the second page opens');
  check(again === 'index file:', 'the window reloads');
  check(row === 'shows row file:', 'a srcdoc frame shows its text');

  // A plain press on a `javascript:` link: the policy's work, no request asks.
  for (const ruled of [false, true]) {
    const w = await windowOf(`javascript ${ruled}`, ruled);
    const at = await w.webContents.executeJavaScript(`(() => { document.body.innerHTML = '<a style="font-size:40px" href="javascript:void(document.title=&quot;RAN &quot;+typeof require)">press</a>';
      const r = document.querySelector('a').getBoundingClientRect(); return { x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2) }; })()`);
    await w.webContents.executeJavaScript('window.pressed = 0; document.addEventListener("click", () => { window.pressed++; }, true)');
    for (const type of ['mouseDown', 'mouseUp']) w.webContents.sendInputEvent({ type, x: at.x, y: at.y, button: 'left', clickCount: 1 });
    await wait(500);
    const pressed = await w.webContents.executeJavaScript('window.pressed');
    const byHand = await titleOf(w);
    await w.webContents.executeJavaScript('document.querySelector("a").click()');
    await wait(300);
    const byScript = await titleOf(w);
    w.destroy();
    check(pressed === 1, `the press reached the link (${pressed})`);
    if (ruled) check(byHand === 'index file:' && byScript === 'index file:', `with the rules a javascript: link does nothing, pressed or clicked by script (${byHand}, ${byScript})`);
    else check(byHand === 'RAN function file:', `without the rules a press on a javascript: link runs it (${byHand})`);
  }

  // The developer tools share the window's session and still open.
  const tools = await windowOf('tools', true);
  const shown = new Promise((done) => tools.webContents.once('devtools-opened', () => done(true)));
  tools.webContents.openDevTools({ mode: 'detach' });
  await Promise.race([shown, wait(5000)]);
  await wait(1500);
  const front = tools.webContents.devToolsWebContents;
  const drawn = front ? await Promise.race([front.executeJavaScript('location.protocol + " " + document.querySelectorAll("*").length'), wait(3000).then(() => 'no answer')]) : 'none';
  check(/^devtools: \d\d+$/.test(drawn), `the developer tools open and draw (${drawn})`);
  tools.destroy();
  const strayed = await goes('devtools', true, 'location.href = "devtools://devtools/bundled/devtools_app.html"');
  check(!strayed.includes('devtools:'), `a window does not go to a devtools: address (${strayed})`);

  for (const ruled of [false, true]) {
    const unlisted = await serve((q, r) => r.end());
    const source = await serve((q, r) => { r.statusCode = q.method === 'POST' ? 307 : 302; r.setHeader('location', unlisted.address_ + q.url); r.setHeader('access-control-allow-origin', '*'); r.end(); });
    rules.allow(source.address().port, () => source.listening);
    await asks(`redirect ${ruled}`, ruled, source.address_);
    check(kindsIn(source).length === KINDS.length, `${ruled ? 'with' : 'without'} the rules the listed server gets every kind of request (${kindsIn(source).length})`);
    // A browser follows no redirect for a WebSocket.
    const got = kindsIn(unlisted);
    check(ruled ? got.length === 0 : got.length === KINDS.length - 1, `and its redirects reach an unlisted port ${ruled ? 'never' : 'each time'} (${got.length})`);
  }
  fs.rmSync(path.dirname(folder), { recursive: true });
  console.log(failed ? `RED ${failed}` : 'GREEN');
  app.exit(failed ? 1 : 0);
}).catch((e) => { console.log('ERROR', e); app.exit(3); });
app.on('window-all-closed', () => {});
