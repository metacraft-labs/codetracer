// The trust dialog's two calls into the main process: read the question,
// give an answer. Sandboxed, with context isolation: the page sees only these.
'use strict';
const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('ctTrust', Object.freeze({
  question: () => ipcRenderer.invoke('ct-trust-dialog:question'),
  answer: (question, identity, choice, level) =>
    ipcRenderer.send('ct-trust-dialog:answer', {
      question: Number(question), identity: String(identity),
      choice: String(choice), level: Number(level),
    }),
}));
