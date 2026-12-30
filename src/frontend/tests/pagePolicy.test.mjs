// The desktop pages' policy, as text: the two pages carry what
// `index/page_policy.nim` sends as a header, it stays strict, and neither page
// has an inline script or handler (which the policy would silently not run).
import * as fs from 'node:fs';
import * as path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const read = (p) => fs.readFileSync(path.join(REPO, p), 'utf8');
let failed = 0;
const check = (ok, what) => { if (!ok) failed++; console.log(`  ${ok ? 'ok  ' : 'FAIL'} ${what}`); };

const inlineIn = (html) => {
  const bare = html.replace(/<!--[\s\S]*?-->/g, '');
  return [
    ...[...bare.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)]
      .filter((m) => !/\bsrc\s*=/.test(m[1]) || m[2].trim() !== '').map((m) => m[0]),
    ...[...bare.matchAll(/<[a-z][^>]*\son[a-z]+\s*=/gi)].map((m) => m[0]),
  ];
};
check(inlineIn('<script>x()</script>').length === 1, 'the scan sees an inline script');
check(inlineIn('<img onerror="x()">').length === 1, 'the scan sees an inline handler');
check(inlineIn('<script src="a.js"></script>').length === 0, 'and lets a script file be');

const source = /const PagePolicy\* =\n((?:\s+"[^"\n]*"(?: &)?\n)+)/.exec(read('src/frontend/index/page_policy.nim'));
check(source !== null, 'page_policy.nim states the policy as string literals');
const policy = [...(source?.[1] ?? '').matchAll(/"([^"\n]*)"/g)].map((m) => m[1]).join('');
// Word for word, so that no directive can be added beside these either: a
// `script-src-elem` would bring inline scripts back past a strict `script-src`.
check(policy === [
  "default-src 'self'",
  "script-src 'self'",
  "style-src 'self' 'unsafe-inline'",
  "img-src 'self' data:",
  "connect-src 'self' http://127.0.0.1:* ws://127.0.0.1:* https://marketplace.codetracer.com",
  "object-src 'none'",
  "frame-src 'none'",
  "base-uri 'none'",
  "form-action 'none'",
].join('; '), 'the policy is exactly the decided one');

for (const page of ['src/frontend/index.html', 'src/frontend/subwindow.html']) {
  const html = read(page);
  const metas = [...html.matchAll(/<meta http-equiv="Content-Security-Policy" content="([^"]*)">/g)];
  check(metas.length === 1 && metas[0][1] === policy, `${page} carries the same policy`);
  check(metas.length === 1 && metas[0].index < html.indexOf('<script'), `${page} states it before any script`);
  check(inlineIn(html).length === 0, `${page} has no inline script or handler`);
}
process.exit(failed ? 1 : 0);
