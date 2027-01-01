// The trust dialog's page. Text only (textContent, never HTML). No button has
// the focus when it opens, so Return and Space do nothing until the user moves
// to one; the buttons look unavailable for a second after the window is shown,
// gets the focus or a key is pressed. The main process keeps the same second
// itself and refuses an answer inside it: this is only what the user sees.
'use strict';

const QUIET_MS = 1000;
let quietUntil = Date.now() + QUIET_MS;
let question = null;

function rearm() {
  quietUntil = Math.max(quietUntil, Date.now() + QUIET_MS);
  for (const b of document.querySelectorAll('button')) b.setAttribute('aria-disabled', 'true');
  setTimeout(() => {
    if (Date.now() >= quietUntil) {
      for (const b of document.querySelectorAll('button')) b.setAttribute('aria-disabled', 'false');
    }
  }, QUIET_MS + 20);
}

function chosenLevel() {
  const picked = document.querySelector('input[name="level"]:checked');
  return picked ? Number(picked.value) : -1;
}

function answer(choice, level) {
  if (question === null || Date.now() < quietUntil) { rearm(); return; }
  window.ctTrust.answer(question.question, question.identity, choice, level);
}

function show(q) {
  question = q;
  document.title = q.title;
  document.getElementById('message').textContent = q.message;
  document.getElementById('whole').textContent = q.whole;
  document.getElementById('detail').textContent = q.detail;
  document.getElementById('trust').textContent = q.trust;
  document.getElementById('notNow').textContent = q.notNow;
  const box = document.getElementById('levels');
  for (const level of q.levels) {
    const label = document.createElement('label');
    const input = document.createElement('input');
    input.type = 'radio';
    input.name = 'level';
    input.value = String(level.level);
    input.disabled = level.refusal.length > 0;
    input.checked = level.level === 0 && !input.disabled;
    label.appendChild(input);
    label.appendChild(document.createTextNode(' ' + level.label + ': ' + level.short));
    label.title = level.whole;
    if (input.disabled) {
      label.className = 'refused';
      const why = document.createElement('span');
      why.className = 'reason';
      why.textContent = 'Not offered: ' + level.refusal;
      label.appendChild(why);
    } else if (level.detail) {
      const more = document.createElement('span');
      more.className = 'reason';
      more.textContent = level.detail;
      label.appendChild(more);
    }
    box.appendChild(label);
  }
  if (chosenLevel() < 0) document.getElementById('trust').hidden = true;
  if (q.runOnce) {
    document.getElementById('runOnceDetail').textContent = q.runOnce.detail;
    document.getElementById('runOnceCommand').textContent = q.runOnce.command;
    document.getElementById('runOnceFolder').textContent = q.runOnce.folder;
    const env = document.getElementById('runOnceEnv');
    for (const line of q.runOnce.env.concat(q.runOnce.also)) {
      const item = document.createElement('li');
      item.textContent = line;
      env.appendChild(item);
    }
    const button = document.getElementById('runOnceButton');
    button.textContent = q.runOnce.label;
    button.hidden = false;
    document.getElementById('runOnce').hidden = false;
  }
  rearm();
}

document.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') { window.close(); return; }
  // A key in the quiet second starts it again; the key that answers, after it,
  // does not.
  if (Date.now() < quietUntil) rearm();
}, true);
window.addEventListener('focus', rearm);
document.addEventListener('visibilitychange', rearm);

document.getElementById('trust').addEventListener('click', () => {
  const level = chosenLevel();
  if (level >= 0) answer(level === 0 ? 'this-folder' : 'folder-above', level);
});
document.getElementById('notNow').addEventListener('click', () => answer('not-now', 0));
document.getElementById('runOnceButton').addEventListener('click', () => answer('run-once', 0));

window.ctTrust.question().then((q) => { if (q) show(q); else window.close(); },
                              () => window.close());
