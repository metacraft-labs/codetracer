## The page and the Electron globals that `subwindow.nim` finds when it starts,
## for `subwindow_dom_test.nim`. Import it BEFORE `subwindow`: that module draws
## the dialog while it is being initialised.
##
## The stand-in is Electron's `ipcRenderer`: it keeps what the dialog sends, and
## hands the test the dialog's own handler.

{.used.}

proc preparePage() =
  {.emit: """
  globalThis.ctSubwindow = {sent: [], handlers: {}};
  globalThis.electron = {ipcRenderer: {
    send(channel, data) { globalThis.ctSubwindow.sent.push([channel, data]); },
    on(channel, handler) { globalThis.ctSubwindow.handlers[channel] = handler; },
  }};
  process.argv.push('--ct-install-offer=path,desktop,agent-harbor');
  const page = document.createElement('div');
  page.id = 'ROOT';
  document.body.appendChild(page);
  """.}

preparePage()
