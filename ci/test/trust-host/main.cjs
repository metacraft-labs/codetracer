// The places that start a project's program, as `ct host` compiles them, run
// under node: nobody is asked, a start runs only when a decision covers both
// the open workspace and the folder it runs in, and a refusal names the
// `ct trust add` line for the first folder none covers. `ct` is a shell
// script that answers from a list of trusted folders and logs each call.
//
// Every place has its control: the same start with both folders trusted
// runs, so a suite that refused everything would fail. The control names its
// folder through a link that `ct` points at a folder nobody trusts while it
// answers: the start must run where the link led when it was judged.
const fs = require('fs'), os = require('os'), path = require('path');

const work = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'ct-trust-host-')));
// The recorder the host starts (`<prefix>/bin/ct record ...`): it only leaves
// a mark. Named before the module loads, which reads the prefix once.
const prefix = path.join(work, 'prefix');
fs.mkdirSync(path.join(prefix, 'bin'), { recursive: true });
const recorderMark = path.join(work, 'recorder-ran');
fs.writeFileSync(path.join(prefix, 'bin', 'ct'), `#!/bin/sh\necho "$@" >> '${recorderMark}'\npwd -P >> '${recorderMark}'\n`, { mode: 0o700 });
process.env.CODETRACER_PREFIX = prefix;
const host = require(process.env.CT_TRUST_HOST_MODULE);

const trustedList = path.join(work, 'trusted'), calls = path.join(work, 'calls');
const unreadable = path.join(work, 'unreadable');
const swap = path.join(work, 'swap');  // while it is there, each answer re-points the link
const vanish = path.join(work, 'vanish');  // names a folder each answer moves aside
const W = path.join(work, 'projects', 'app');        // the open workspace
const other = path.join(work, 'projects', 'other');  // a folder beside it, never trusted here
const link = path.join(work, 'link-to-app');         // leads to the workspace when judged
fs.writeFileSync(path.join(work, 'ct-trust'), `#!/bin/sh
printf '%s\\n' "$*" >> '${calls}'
[ -e '${unreadable}' ] && exit 3
[ -e '${swap}' ] && ln -sfn '${other}' '${link}'
[ -e '${vanish}' ] && d="$(cat '${vanish}')" && [ -d "$d" ] && mv "$d" "$d.moved"
f="$5"
if grep -qxF -- "$f" '${trustedList}' 2>/dev/null; then t=true; at="$f"; since=2026-12-31T00:00:00Z
else t=false; at=; since=; fi
id="$(printf %s "$f" | cksum | cut -d' ' -f1)"
printf '{"workspace":"%s","identity":"fs2:%s","folder":"%s","since":"%s","answered":false,"unkept":false,"unkeptWhy":"","problem":"","ledger":"%s","trusted":%s,"levels":[{"folder":"%s","refusal":""}]}\\n' "$f" "$id" "$at" "$since" '${path.join(work, 'ledger')}' "$t" "$f"
`, { mode: 0o700 });
host.useCt(path.join(work, 'ct-trust'));

for (const f of [W, other]) fs.mkdirSync(f, { recursive: true });
fs.symlinkSync(W, link);
const trust = (...folders) => fs.writeFileSync(trustedList, folders.map((f) => f + '\n').join(''));

const wait = (ms) => new Promise((done) => setTimeout(done, ms));
async function until(cond, ms = 5000) {
  for (const end = Date.now() + ms; Date.now() < end; await wait(50)) if (await cond()) return true;
  return false;
}
let failed = 0, checks = 0;
const check = (ok, what) => { checks++; if (!ok) failed++; console.log(`  [${ok ? 'OK' : 'FAILED'}] ${what}`); };
// The host's messages, kept.
let sent = [];
host.useMainWindow({ webContents: { send: (channel, payload) => { sent.push([channel, payload]); } } });
const said = (channel) => sent.filter(([c]) => c === channel).map(([, p]) => p);
const script = (name, body) => {
  const file = path.join(work, name);
  fs.writeFileSync(file, `#!/bin/sh\n${body}\n`, { mode: 0o700 });
  return file;
};
const gone = (f) => fs.rmSync(f, { force: true, recursive: true });
// A program under the same name in the workspace and in the folder the link
// is re-pointed at: it writes which one it is, where it runs, and the name it
// was started under.
function twin(name, mark) {
  for (const f of [W, other]) {
    fs.writeFileSync(path.join(f, name), `#!/bin/sh\necho ${f === W ? 'app' : 'other'} > '${mark}'\npwd -P >> '${mark}'\nbasename "$0" >> '${mark}'\n`, { mode: 0o700 });
  }
  return path.join(link, name);
}
const both = (f) => (fs.existsSync(f) ? fs.readFileSync(f, 'utf8').split('\n') : []);
const lineFor = (folder) => `ct trust add ${folder}`;
function fresh(...trusted) {
  sent = []; trust(...trusted); gone(unreadable); gone(swap); gone(vanish);
  fs.unlinkSync(link); fs.symlinkSync(W, link);
  host.useFolder(W);
}
// The control: W trusted, the start named through the link, which `ct`
// re-points at `other` while it answers.
function swapping() { fresh(W); fs.writeFileSync(swap, ''); }
const firstLine = (f) => (fs.existsSync(f) ? fs.readFileSync(f, 'utf8').split('\n')[0] : '');

async function main() {
  { // build: refused in a restricted workspace, runs when it is trusted
    const ran = path.join(work, 'build-ran');
    fresh(); gone(ran);
    host.build(`pwd -P > '${ran}'`, W);
    await until(() => said('CODETRACER::build-code').length > 0);
    const code = said('CODETRACER::build-code')[0];
    const text = said('CODETRACER::build-stderr').map((p) => p.data).join('');
    check(!!code && code.code === 126 && !fs.existsSync(ran) && text.includes(lineFor(W)),
      'a build in a restricted workspace runs nothing and names its ct trust add line');
    // A question that fails refuses, saying how and about which folder.
    fresh(W); gone(ran); host.breakQuestion(true);
    host.build(`pwd -P > '${ran}'`, W);
    await until(() => said('CODETRACER::build-code').length > 0);
    host.breakQuestion(false);
    const broke = said('CODETRACER::build-stderr').map((p) => p.data).join('');
    check(broke.includes('the question broke') && broke.includes(`, about ${W}`) && !fs.existsSync(ran),
      'a build whose question fails runs nothing and says how, and about which folder');
    // ...and, naming no folder of its own, about the one it would run in.
    fresh(W); gone(ran); host.breakQuestion(true);
    host.build(`pwd -P > '${ran}'`, '');
    await until(() => said('CODETRACER::build-code').length > 0);
    host.breakQuestion(false);
    const brokeHere = said('CODETRACER::build-stderr').map((p) => p.data).join('');
    check(brokeHere.includes('the question broke') && brokeHere.includes(`, about ${process.cwd()}`) && !fs.existsSync(ran),
      'a build naming no folder whose question fails names the folder it would have run in');
    swapping(); gone(ran);
    host.build(`pwd -P > '${ran}'`, link);
    check(await until(() => firstLine(ran) !== '') && firstLine(ran) === W,
      'a build in a trusted workspace runs, in the folder judged');
    // A folder named through a link and `..`: judged, and run in, where the
    // system takes it (`hop` leads to a/b, so hop/.. is a), not where the
    // text would (W).
    fs.mkdirSync(path.join(W, 'a', 'b'), { recursive: true });
    fs.symlinkSync('a/b', path.join(W, 'hop'));
    fresh(W, path.join(W, 'a')); gone(ran);
    host.build(`pwd -P > '${ran}'`, `${W}${path.sep}hop${path.sep}..`);
    check(await until(() => firstLine(ran) !== '') && firstLine(ran) === path.join(W, 'a'),
      'a build in a folder named through a link and .. runs where the system takes that folder');
  }

  { // verification
    const ran = path.join(work, 'verification-ran');
    const argv = ['/bin/sh', '-c', `pwd -P > '${ran}'`];
    // Named relative to the folder it runs in, through a link of its own, as
    // a compiler wrapper is: taken in that folder, under the name given.
    const viaLink = [twin('fake-verify', ran)];
    for (const f of [W, other]) fs.symlinkSync('fake-verify', path.join(f, 'verify-as'));
    const relative = ['./verify-as'];
    const tools = path.join(W, 'tools');
    fs.mkdirSync(path.join(tools, 'bin'), { recursive: true });
    fs.symlinkSync('tools/bin', path.join(W, 'up'));
    fs.writeFileSync(path.join(tools, 'named'), `#!/bin/sh\necho tools > '${ran}'\npwd -P >> '${ran}'\n`, { mode: 0o700 });
    fs.writeFileSync(path.join(W, 'named'), `#!/bin/sh\necho beside > '${ran}'\npwd -P >> '${ran}'\n`, { mode: 0o700 });
    fresh(); gone(ran);
    host.verify(argv, W);
    await until(() => said('CODETRACER::verification-failed-to-start').length > 0);
    const why = said('CODETRACER::verification-failed-to-start').map((p) => String(p.reason)).join('');
    check(why.includes(lineFor(W)) && !fs.existsSync(ran),
      'a verification in a restricted workspace runs nothing and names its ct trust add line');
    swapping(); gone(ran);
    host.verify(viaLink, link);
    check(await until(() => both(ran).length > 3) && both(ran)[0] === 'app' && both(ran)[1] === W,
      'a verification in a trusted workspace runs the program judged, in the folder judged');
    swapping(); gone(ran);
    host.verify(relative, link);
    check(await until(() => both(ran).length > 3) && both(ran)[0] === 'app' && both(ran)[1] === W &&
      both(ran)[2] === 'verify-as',
      'a verification named relative to its folder, through a link of its own, runs there, under the name it was given');
    swapping(); gone(ran);
    host.verify(['./up/../named'], link);
    check(await until(() => both(ran).length > 2) && both(ran)[0] === 'tools' && both(ran)[1] === W,
      'a verification named through a link and `..` runs the program the system finds there');
  }

  { // the Nim-to-C listing
    const ran = path.join(work, 'listing-ran');
    const nim = script('fake-nim', `pwd -P > '${ran}'; echo "$@" >> '${ran}'`);
    const source = path.join(W, 'listed.nim');
    fs.writeFileSync(source, 'echo 1\n');
    const cache = path.join(work, 'listing-cache');
    fresh(); gone(ran);
    const message = await host.listing(nim, source, cache);
    check(String(message).includes(lineFor(W)) && !fs.existsSync(ran),
      'the Nim-to-C listing in a restricted workspace compiles nothing and names its ct trust add line');
    swapping(); gone(ran);
    await host.listing(nim, path.join(link, 'listed.nim'), cache);
    const listed = fs.existsSync(ran) ? fs.readFileSync(ran, 'utf8').split('\n') : [];
    check(listed[0] === W && (listed[1] || '').includes(source) && !(listed[1] || '').includes(link),
      'the Nim-to-C listing in a trusted workspace compiles the file in the folder judged');
  }

  { // an apply-edit command, and the queue after a refusal
    const ran = path.join(work, 'edit-ran');
    const command = script('fake-apply-edit', `pwd -P >> '${ran}'`);
    const commandViaLink = twin('fake-apply-edit', ran);
    const report = path.join(work, 'edit-report.json');
    fresh(); gone(ran);
    host.applyEdit(command, report, []);
    await until(() => said('CODETRACER::hcr-apply-edit-result').length > 0);
    const why = said('CODETRACER::hcr-apply-edit-result').map((p) => JSON.stringify(p)).join('');
    check(why.includes(lineFor(W)) && !fs.existsSync(ran),
      'an apply-edit command in a restricted workspace runs nothing and names its ct trust add line');
    swapping(); gone(ran); host.useFolder(link);
    host.applyEdit(commandViaLink, report, []);
    check(await until(() => both(ran).length > 2) && both(ran)[0] === 'app' && both(ran)[1] === W,
      'the next apply-edit, in a trusted workspace, runs the command judged, in the folder judged');
  }

  { // a launch under hot code reload
    // The program and its coordinator lie in the workspace and, under the
    // same names, in the folder the link is re-pointed at: each says which
    // one it is, and where it runs.
    const ranCoordinator = path.join(work, 'coordinator-ran'), ranTarget = path.join(work, 'target-ran');
    for (const f of [W, other]) {
      const which = f === W ? 'app' : 'other';
      // On Linux the program starts once the coordinator's socket exists:
      // the stand-in makes the file the launch waits for, then idles.
      fs.writeFileSync(path.join(f, 'fake-coordinator'), `#!/bin/sh\necho ${which} > '${ranCoordinator}'\npwd -P >> '${ranCoordinator}'
while [ $# -gt 0 ]; do [ "$1" = --socket ] && : > "$2"; shift; done\nsleep 3\n`, { mode: 0o700 });
      fs.writeFileSync(path.join(f, 'fake-target'), `#!/bin/sh\necho ${which} > '${ranTarget}'\nsleep 2\n`, { mode: 0o700 });
    }
    const coordinator = path.join(link, 'fake-coordinator'), program = path.join(link, 'fake-target');
    const lines = (f) => (fs.existsSync(f) ? fs.readFileSync(f, 'utf8').split('\n') : []);
    const session = path.join(work, 'hcr-session');
    fs.mkdirSync(session, { recursive: true });
    const kept = path.join(session, 'kept');
    fs.writeFileSync(kept, 'a file of the project\'s\n');
    fs.mkdirSync(path.join(W, '.vscode'), { recursive: true });
    fs.writeFileSync(path.join(W, '.vscode', 'launch.json'), JSON.stringify({ version: '0.2.0',
      configurations: [{ name: 'live', type: 'cppdbg', request: 'launch', program, cwd: link,
        hcr: { coordinator, targetSymbol: 'step', sessionDir: session } }] }));
    fresh(); gone(ranCoordinator); gone(ranTarget);
    await host.launchUnderHcr('live');
    const refused = said('CODETRACER::hcr-session-status').find((p) => String(p.status) === 'hcr-launch-restricted');
    check(!!refused && String(refused.message).includes(lineFor(W)) && fs.existsSync(kept) &&
      !fs.existsSync(ranCoordinator) && !fs.existsSync(ranTarget),
      'a launch under hot code reload in a restricted workspace starts nothing, leaves its session folder and names its ct trust add line');
    // The stand-in's file at the launch's own socket path goes with the case,
    // and again at the end, should the stand-in make it late.
    const socketFile = `/tmp/ct-hcr-${process.pid}.sock`;
    process.on('exit', () => gone(socketFile));
    swapping(); gone(ranCoordinator); gone(ranTarget);
    host.launchUnderHcr('live');
    await until(() => lines(ranCoordinator).length > 2 && lines(ranTarget).length > 1, 6000);
    check(lines(ranTarget)[0] === 'app' && lines(ranCoordinator)[0] === 'app' && lines(ranCoordinator)[1] === W,
      'a launch under hot code reload in a trusted workspace starts the program and coordinator judged, in the folder judged');
    gone(socketFile);
    await wait(1000);
  }

  { // a language server
    fresh();
    const no = await host.languageServerMayStart('/bin/true', W);
    check(!no.may, 'a language server in a restricted workspace does not start');
    swapping();
    const yes = await host.languageServerMayStart('/bin/true', link);
    check(yes.may && yes.cwd === W,
      'a language server in a trusted workspace starts, in the folder judged: where the link led, not the link');
  }

  { // a recording (`run-program`: ct record <root>)
    fresh(); gone(recorderMark);
    await host.runProgram(undefined, { workspaceRoot: W });
    const settled = said('CODETRACER::program-run-settled')[0];
    check(!!settled && String(settled.errorMessage).includes(lineFor(W)) && !fs.existsSync(recorderMark),
      'a recording in a restricted workspace starts nothing and names its ct trust add line');
    swapping(); gone(recorderMark);
    await host.runProgram(undefined, { workspaceRoot: link });
    const rec = fs.existsSync(recorderMark) ? fs.readFileSync(recorderMark, 'utf8').split('\n') : [];
    check(rec[0] === `record ${W}` && rec[1] === W,
      'a recording in a trusted workspace starts ct record on the folder judged, in it');
  }

  { // a test recording and the build before a recording: they name a file
    // and no folder, and are judged by the file's folder
    const recLines = () => (fs.existsSync(recorderMark) ? fs.readFileSync(recorderMark, 'utf8').split('\n') : []);
    fs.writeFileSync(path.join(W, 'case_test.py'), 'def test_it(): pass\n');
    fs.writeFileSync(path.join(other, 'case_test.py'), 'def test_it(): pass\n');
    fresh(); gone(recorderMark);
    await host.runTest(undefined, { testName: 'test_it', path: path.join(W, 'case_test.py'), line: 1, column: 1 });
    const settledTest = said('CODETRACER::test-run-settled').map((p) => JSON.stringify(p)).join('');
    check(settledTest.includes(lineFor(W)) && !fs.existsSync(recorderMark),
      'a test recording in a restricted workspace starts nothing and names its ct trust add line');
    fresh(W); gone(recorderMark);
    await host.runTest(undefined, { testName: 'test_it', path: path.join(other, 'case_test.py'), line: 1, column: 1 });
    const settledOther = said('CODETRACER::test-run-settled').map((p) => JSON.stringify(p)).join('');
    check(settledOther.includes(lineFor(other)) && !fs.existsSync(recorderMark),
      'a test recording of a file outside the trusted workspace, in a folder not trusted, starts nothing and names that folder');
    swapping(); gone(recorderMark);
    await host.runTest(undefined, { testName: 'test_it', path: path.join(link, 'case_test.py'), line: 1, column: 1 });
    check((recLines()[0] || '').startsWith(`record-test test_it ${path.join(W, 'case_test.py')} `),
      'a test recording in a trusted workspace records the test file in the folder judged');
    check(recLines()[1] === W, 'a test recording runs in the folder judged, where its tools look for their settings');
    // The folder judged is moved away while `ct` answers: the start says so,
    // naming the folder, not that `ct` could not be started.
    const vanishing = path.join(W, 'vanishing');
    fs.mkdirSync(vanishing, { recursive: true });
    fs.writeFileSync(path.join(vanishing, 'case_test.py'), 'def test_it(): pass\n');
    fresh(W, vanishing); gone(recorderMark); fs.writeFileSync(vanish, vanishing);
    await host.runTest(undefined, { testName: 'test_it', path: path.join(vanishing, 'case_test.py'), line: 1, column: 1 });
    const settledGone = said('CODETRACER::test-run-settled').map((p) => JSON.stringify(p)).join('');
    check(settledGone.includes('is gone') && settledGone.includes(vanishing) && !fs.existsSync(recorderMark),
      'a test recording whose folder is gone by the time it starts says so, naming the folder');
    gone(vanish);
    fs.writeFileSync(path.join(W, 'prog.c'), 'int main(void) { return 0; }\n');
    fs.writeFileSync(path.join(other, 'prog.c'), 'int main(void) { return 0; }\n');
    fresh(); gone(recorderMark); host.forgetRecordProcess();
    await host.newRecord(undefined, { filename: path.join(W, 'prog.c'), args: [], options: {}, projectOnly: false, recordBackend: '' });
    const failedRecord = said('CODETRACER::failed-record').map((p) => JSON.stringify(p)).join('');
    check(failedRecord.includes(lineFor(W)) && !recLines().some((l) => l.startsWith('build ')),
      'a build before a recording in a restricted workspace runs nothing and names its ct trust add line');
    fresh(W); gone(recorderMark); host.forgetRecordProcess();
    await host.newRecord(undefined, { filename: path.join(other, 'prog.c'), args: [], options: {}, projectOnly: false, recordBackend: '' });
    const failedOther = said('CODETRACER::failed-record').map((p) => JSON.stringify(p)).join('');
    check(failedOther.includes(lineFor(other)) && !recLines().some((l) => l.startsWith('build ')),
      'a build of a file outside the trusted workspace, in a folder not trusted, runs nothing and names that folder');
    swapping(); gone(recorderMark); host.forgetRecordProcess();
    await host.newRecord(undefined, { filename: path.join(link, 'prog.c'), args: [], options: {}, projectOnly: false, recordBackend: '' });
    check(recLines().includes(`build ${path.join(W, 'prog.c')}`),
      'a build before a recording in a trusted workspace builds the file in the folder judged');
    check(recLines()[recLines().indexOf(`build ${path.join(W, 'prog.c')}`) + 1] === W,
      'a build before a recording runs in the folder judged, where its tools look for their settings');
    // The folder judged is moved away while `ct` answers: the build says so.
    const vanishingBuild = path.join(W, 'vanishing-build');
    fs.mkdirSync(vanishingBuild, { recursive: true });
    fs.writeFileSync(path.join(vanishingBuild, 'prog.c'), 'int main(void) { return 0; }\n');
    fresh(W, vanishingBuild); gone(recorderMark); host.forgetRecordProcess(); fs.writeFileSync(vanish, vanishingBuild);
    await host.newRecord(undefined, { filename: path.join(vanishingBuild, 'prog.c'), args: [], options: {}, projectOnly: false, recordBackend: '' });
    const failedGone = said('CODETRACER::failed-record').map((p) => JSON.stringify(p)).join('');
    check(failedGone.includes('is gone') && failedGone.includes(vanishingBuild) && !recLines().some((l) => l.startsWith('build ')),
      'a build whose folder is gone by the time it starts says so, naming the folder');
    gone(vanish); host.forgetRecordProcess();
    // A program named relative to the folder the recording runs in: taken
    // in that folder, not in this process's.
    // (A script, which needs no build: the build step looks for a relative
    // program from this process's folder.)
    for (const f of [W, other]) fs.writeFileSync(path.join(f, 'fake_rec.py'), 'print(1)\n');
    swapping(); gone(recorderMark); host.forgetRecordProcess();
    // What follows the recording, loading its trace, finds none: the stand-in
    // records nothing. Only what it was started on is looked at.
    await host.newRecord(undefined, { filename: './fake_rec.py', args: [], options: { cwd: link }, projectOnly: false, recordBackend: '' })
      .catch(() => {});
    check(recLines().some((l) => l.startsWith('record') && l.split(' ').includes(path.join(W, 'fake_rec.py'))),
      'a recording of a program named relative to its folder records the program judged, in that folder');
    host.forgetRecordProcess();
  }

  { // a live session
    const program = path.join(work, 'fake-target');
    fresh();
    await host.startLive(program, W);
    const failed = said('CODETRACER::trace-load-error').map((p) => String(p.error)).join('');
    check(failed.includes(lineFor(W)), 'a live session in a restricted workspace starts nothing and names its ct trust add line');
    swapping();
    const live = JSON.parse(await host.startLive(twin('fake-live', path.join(work, 'live-ran')), link));
    check(live.workdir === W && live.program === path.join(W, 'fake-live'),
      'a live session in a trusted workspace is left with the folder and the program judged');
  }

  { // which folders are judged
    fresh(W);
    let a = await host.askToStart('build command', '/bin/true', other);
    check(a.grant === 'sgRefused' && a.line.includes('the folder it would run in is restricted') &&
      a.line.includes(lineFor(other)),
      'the workspace trusted, the folder it runs in not: refused, naming that folder');
    fresh(other);
    a = await host.askToStart('build command', '/bin/true', other);
    check(a.grant === 'sgRefused' && a.line.includes('the workspace is restricted') &&
      a.line.includes(lineFor(W)),
      'the folder it runs in trusted, the workspace not: refused, naming the workspace');
    fresh(W, other);
    a = await host.askToStart('build command', '/bin/true', other);
    check(a.grant === 'sgTrusted' && a.folder === other, 'both trusted: it may start, in that folder');
    fresh(W, other); host.useFolder(null);
    a = await host.askToStart('build command', '/bin/true', path.join(work, 'no-such-folder'));
    check(a.grant === 'sgRefused' && a.line.includes('no workspace is open'),
      'no workspace open, and the folder it would run in is none: refused');
    fresh(W); fs.writeFileSync(unreadable, '');
    a = await host.askToStart('build command', '/bin/true', W);
    check(a.grant === 'sgRefused' && a.line.includes('could not be read') && a.line.includes(W) &&
      !a.line.includes('ct trust add'),
      'trust that cannot be read: refused, saying why and about which folder, with nothing to type');
    // A link to the trusted workspace is judged by where it leads, and that
    // folder is the answer: the start runs there, not wherever the link
    // leads by then.
    fresh(W);
    a = await host.askToStart('build command', '/bin/true', link);
    check(a.grant === 'sgTrusted' && a.folder === W, 'a folder named through a link: judged and answered where it led');
  }

  const asked = (fs.existsSync(calls) ? fs.readFileSync(calls, 'utf8') : '').split('\n').filter(Boolean);
  check(asked.length > 0 && asked.every((l) => l.startsWith('trust answer --json -- ')),
    'ct was only asked, never told to record a decision');

  console.log(`CHECKS: ${checks}`);
  if (failed > 0 || checks !== 39) process.exitCode = 1;
  fs.rmSync(work, { recursive: true, force: true });
}
// Nothing may hold the job: the whole suite takes a few seconds.
setTimeout(() => { console.log('  [FAILED] the suite did not end within 120 s'); process.exit(1); }, 120000).unref();
main().then(() => process.exit(process.exitCode || 0),
  (e) => { console.log(`  [FAILED] ${e && (e.stack || e.message) || e}`); process.exit(1); });
