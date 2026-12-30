## Opens a page in the user's browser, for `ct login`. `std/browsers` hands bare
## names to a shell; here each program is looked up as every tool is.

when defined(windows):
  import std/browsers
else:
  import std/[os, osproc, strutils]
  import ../../common/tool_lookup

proc openInBrowser*(url: string) =
  ## Tries the system's opener, then the programs `$BROWSER` names. Raises
  ## `OSError` when none could be started.
  when defined(windows):
    openDefaultBrowser(url)
  else:
    # The system's opener hands the page over and ends; its answer is waited for.
    let opener = when defined(macosx): "/usr/bin/open" else: findTool("xdg-open")
    if opener.len > 0:
      try:
        let started = startProcess(opener, args = [url], options = {poParentStreams})
        let code = started.waitForExit()
        started.close()
        if code == 0: return
      except OSError: discard
    # `$BROWSER` names a browser, which runs until the user closes it: started,
    # and the sign-in goes on.
    for entry in getEnv("BROWSER").split(PathSep):
      let browser = configuredTool("BROWSER", entry)
      if browser.len == 0: continue
      try:
        discard startProcess(browser, args = [url], options = {poParentStreams, poDaemon})
        return
      except OSError: discard
    raise newException(OSError, "no browser could be started")
