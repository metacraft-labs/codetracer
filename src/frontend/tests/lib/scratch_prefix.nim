## An install folder of the suite's own, for one that runs the `ct host` server
## in-process (`setupServer`) and needs files where the server looks for them.
##
## The server serves files from below `CODETRACER_PREFIX`
## (`common/paths.codetracerExeDir`), which `common/paths` reads once, when it
## is loaded. So this module sets it when IT is loaded: import it before
## anything that imports `common/paths`. The folder is a fresh `mkdtemp` one,
## and goes when the process exits; a build tree is not touched.

proc makeScratchPrefix(): cstring {.importjs: """(function () {
  var fs = require('fs'), os = require('os'), path = require('path');
  var dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'ct-prefix-')));
  process.env.CODETRACER_PREFIX = dir;
  process.on('exit', function () {
    try { fs.rmSync(dir, { recursive: true, force: true }); } catch (e) {}
  });
  return dir;
})()""".}

proc writeBelow(folder, name, content: cstring) {.importjs: """(function (folder, name, content) {
  var fs = require('fs'), path = require('path'), file = path.join(folder, name);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content);
})(#, #, #)""".}

let scratchPrefix* = $makeScratchPrefix()

proc placeInPrefix*(name, content: string) =
  ## Writes the file `name`, a path below the prefix.
  writeBelow(scratchPrefix.cstring, name.cstring, content.cstring)
