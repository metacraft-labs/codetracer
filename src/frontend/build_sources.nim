## The list of sources a Nim build leaves beside its program
## (`<program>.ct-build-sources.json`).

import std/jsffi
import platform_host

proc parsedList(text: cstring): seq[cstring] {.importjs: """(function (text) {
  const list = JSON.parse(text);
  if (!Array.isArray(list)) throw new Error('it is not a list');
  return list;
})(#)""".}

proc listedBuildSources*(path: string): seq[cstring] =
  ## The sources the list at `path` names. Raises when the file cannot be read
  ## or does not hold a list, so a broken list is never taken for an empty one.
  parsedList(cstring(ctOrRaise(ctAwaitSync(ctPlatform().fs.readText(path)))))
