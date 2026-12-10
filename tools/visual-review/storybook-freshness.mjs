// Is `storybook/storybook-static` a picture of the tree that is on disk now?
//
// EXISTENCE IS NOT FRESHNESS. `tools/visual-review/capture-storybook.mjs` used
// to ask `existsSync(staticDir)` and print "Run without --no-build first" when
// it was not there — a message naming the exact condition the check could not
// detect. `storybook-static` is a build output deleted ONLY by a real
// `just storybook-build` (justfile), and `--no-build` is a documented
// invocation (`storybook/README.md`, `tools/visual-review/reference-coverage.md`),
// so the visual-review corpus could be — and silently was allowed to be —
// photographs of components from several commits ago, reviewed and rated as the
// current design with nothing in the report saying so.
//
// A SEPARATE MODULE, not a function inside the capture script, for one reason:
// the capture script resolves Playwright out of `storybook/node_modules` at
// import time, so nothing that imports it can run without a full storybook
// install. This guard is the part that must be verifiable on a stock runner
// against a synthetic tree, which is what `ci/test/stale-artefact-guards-test.sh`
// does with it.

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  existsSync,
  lstatSync,
  readFileSync,
  readdirSync,
  readlinkSync,
  realpathSync,
  renameSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, parse, relative, resolve, sep } from "node:path";

// firstNewerThan(paths, referenceMs) -> the first file found newer than the
// reference, or null. Early-exits, so a large tree costs one walk and stops at
// the first piece of evidence; the caller only ever names ONE offending file.
//
// Same shape and the same deliberate conservatism as `ctdr_require_not_stale`
// in `scripts/docs/deep-review-capture-lib.sh` and as the book-page check in
// `scripts/docs/capture-book-page-screenshot.mjs`: an mtime that merely LOOKS
// newer — a `git checkout` rewriting a file with identical bytes — is enough to
// refuse, because the remedy is a rebuild and the alternative is a published
// review of a product that no longer exists. (The input record of the
// components bundle keeps a digest of every input, so it compares content
// instead: see `INPUTS_RECORD`.)
//
// `isOutput(path, stat)`, when given, names files that are build outputs
// rather than sources, which are passed over.
export function firstNewerThan(paths, referenceMs, isOutput = () => false) {
  const walk = (target) => {
    let stat;
    try {
      stat = statSync(target);
    } catch {
      return null; // a source that is not there cannot be newer than anything
    }
    if (!stat.isDirectory()) {
      if (isOutput(target, stat)) return null;
      return stat.mtimeMs > referenceMs ? target : null;
    }
    for (const entry of readdirSync(target, { withFileTypes: true })) {
      const found = walk(join(target, entry.name));
      if (found) return found;
    }
    return null;
  };
  for (const path of paths) {
    const found = walk(path);
    if (found) return found;
  }
  return null;
}

// isCompiledNimProgram(path, stat) -> true for the program `nim c foo.nim`
// writes beside its source when no `-o` is given: an extensionless
// executable `foo` next to `foo.nim` (git-ignored, e.g.
// src/frontend/tests/agent_harbor_story_data_test). It is an output of a test
// compile, not a source of the components bundle; counted as a source, merely
// compiling a test made the next render check refuse a fresh build as stale.
export function isCompiledNimProgram(path, stat) {
  if (!stat.isFile()) return false;
  // Windows: `foo.exe` (there is no executable bit to read).
  if (/\.exe$/i.test(path)) return existsSync(path.replace(/\.exe$/i, ".nim"));
  const name = path.split(/[\\/]/).pop();
  return (stat.mode & 0o111) !== 0 && !name.includes(".") && existsSync(`${path}.nim`);
}

// The stamp `just build-storybook-components` (scripts/build-storybook-components.sh)
// sets to the START of every successful compile of
// `storybook/dist/components.js`. `nim js` leaves the bundle itself untouched
// when its bytes do not change, so the bundle's own mtime says when it last
// CHANGED and the stamp says when it was last COMPILED:
// the bundle is current with its Nim sources as of the later of the two, and
// the stamp is not a source of `storybook-static` (it is not the bundle).
export const COMPONENTS_STAMP = "components.js.compiled";

// componentsCompiledAt(bundle) -> when the bundle at `bundle` was last
// compiled: the later of its own mtime and its stamp's (0 when absent).
export function componentsCompiledAt(bundle) {
  const at = (path) => {
    try {
      return statSync(path).mtimeMs;
    } catch {
      return 0;
    }
  };
  return Math.max(at(bundle), at(join(dirname(bundle), COMPONENTS_STAMP)));
}

// ---------------------------------------------------------------------------
// THE INPUTS OF THE COMPONENTS BUNDLE THAT ARE NOT UNDER `src/frontend`.
//
// The bundle compiles in modules from the sibling checkouts `config.nims` puts
// on the search path (nim-agents, nim-agents-isonim-viewmodels, isonim, ...),
// files embedded with `staticRead` (codetracer's `test-programs/`, the
// Agent Harbor fixture set), and whatever the Nim configuration files say. A
// bundle built before any of them changed shows the old inputs, and comparing
// it with `src/frontend` alone passed it as fresh: a bundle built before a
// fixture refresh was photographed as the current design.
//
// So the recipe RECORDS what the compile read, and the guard compares the
// record with the tree. Nothing here guesses the list: the modules come from
// the compiler's own dependency file (`nim js --genScript:on` writes
// `<nimcache>/<project>.deps`), and the embedded fixture files from the
// compile itself (`storybook_components.nim` writes `AgentHarborFixtureInputs`
// out when `-d:storybookFixtureInputsOut` is set), because the compiler's list
// names modules, not `staticRead` targets.
//
// The record, `storybook/dist/components.js.inputs.json`:
//
//   checkout the checkout the record was written for, relative to the real
//            directory the record is in (`../..`). Every path below that the
//            build reaches through the checkout's own relative paths is
//            written relative to this checkout: one in the checkout
//            (`src/frontend/ui.nim`, `.` for the checkout itself), one in a
//            sibling in the WORKSPACE, the checkout's parent directory (a
//            git checkout there, or a directory there that does not exist:
//            `../isonim/src/isonim.nim`), and one directly in the workspace
//            (a `nim.cfg` there). Any other path is the host's (a
//            package under `~/.nimble/pkgs2` that every workspace shares, the
//            user's Nim configuration) and is absolute (`inputNamer`). The
//            guard resolves them against the checkout the record is in when it
//            runs, so a workspace copied to another path is compared with its
//            own files and not with the building tree's, and so is one copied
//            to another host that has the host's files at the same paths. A
//            host's file that is not there is refused, as any missing input.
//   files    every input file, with a digest of its content (`fileDigest`):
//            the modules (Nix store paths excepted: a store path is
//            immutable), the literal `staticRead`/`slurp` targets beside them,
//            the embedded fixture files, and the Nim configuration files that
//            exist among those the compile loads. A file newer than the
//            compile is refused unless its bytes are still the recorded ones:
//            an mtime is a reason to compare the content, not a change on its
//            own, so a build elsewhere that re-installs a shared package with
//            the same bytes, or a checkout of another branch and back, changes
//            no input. The digest is null for a file written after the compile
//            started, whose bytes need not be the ones the compile read, so
//            such a file is refused as soon as it is newer than the compile.
//   absent   paths whose ABSENCE decided what was compiled: configuration
//            files that do not exist, a literal `staticRead` target missing
//            beside its module, the private fixture manifest whose absence
//            chose the synthetic set. One that now exists is refused.
//   dirs     the checkout of every module that reads at compile time in a way
//            the scan below cannot resolve (a computed `staticRead` path, a
//            `gorgeEx`), walked for any file newer than the compile. Such a
//            read can name a git-ignored build output (isonim's
//            `build/tailwind-styles.json`), which no git state shows. This
//            over-approximates on purpose: a false refusal costs a rebuild,
//            a false acceptance a review of a design that no longer exists.
//   dirFiles for each `dirs` entry, the content digest (`entryDigest`) of
//            every file the walk sees there that was last written no later
//            than the compile started, keyed by its path relative to the
//            directory: what the compile could have read. It is what lets the
//            recipe chain tell a file it rewrote with the same bytes from one
//            whose bytes changed (see `RECIPE_OUTPUTS`), and what a walked
//            checkout that is no longer a git checkout is compared with (see
//            `repos`). The walk itself still refuses a newer file the recipe
//            chain did not record, even with the snapshot's bytes.
//   repos    every git checkout other than this one that holds a module, and
//            this one when it is in `dirs`: its HEAD, whether it had
//            uncommitted changes to tracked files, and, unless it is in
//            `dirs`, `tracked`: the content digest of every file git tracked
//            in it (`trackedContent`). A checkout that moved, or became dirty
//            or clean, is refused. This catches a sibling switched to another
//            commit whose changed files keep old mtimes, and an edit to a file
//            the compile read that the record cannot name (a `staticRead`
//            target the compiler found on its search path, a computed path
//            into another checkout). A checkout that is no longer a git
//            checkout (a copy made without `.git`) has no HEAD to compare, so
//            it is compared by content instead, whatever the mtimes: every
//            input in it must hold its recorded bytes, every file git tracked
//            in it must hold the bytes it had (and one that was missing must
//            still be missing), and, when it is in `dirs`, the walk must see
//            the files of its `dirFiles` snapshot and no others, with the same
//            bytes.
//   fixtures the Agent Harbor fixture set the compile embedded: its root and a
//            content digest of every file it embedded, taken over the paths as
//            the record writes them, so that a copy at another path has the
//            same digest. A refresh that keeps the files' mtimes (`cp -p`,
//            `rsync -a`, an archive) is refused.
//
// The record is written beside the bundle and the stamp, and like the stamp it
// is not a source of `storybook-static`: every recompile rewrites it.
export const INPUTS_RECORD = "components.js.inputs.json";
// Version 2 added `dirFiles`; version 3 names paths relative to the checkout
// (`checkout`) and keeps a digest of each input file and of each file git
// tracks in a recorded checkout. A record of an older version is refused as
// another format, so a bundle built by an older recipe is rebuilt once.
export const INPUTS_RECORD_VERSION = 3;

const REBUILD_REMEDY =
  "Rebuild with `just storybook-build` (or `just build-storybook-components` for the bundle alone), then run this again.";

// gitCheckoutOf(path) -> the nearest directory containing the file `path`
// that holds a `.git` entry (a directory, or the file a worktree or submodule has), or null.
// Lexical, so it does not depend on a `git` binary.
export function gitCheckoutOf(path) {
  let dir = dirname(resolve(path));
  for (;;) {
    if (existsSync(join(dir, ".git"))) return dir;
    const parent = dirname(dir);
    if (parent === dir) return null;
    dir = parent;
  }
}

const realOrSelf = (path) => {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
};

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);

// isWithin(dir, path) -> true when `path` is `dir` or lies under it,
// lexically.
function isWithin(dir, path) {
  const rel = relative(dir, path);
  return rel === "" || (!isAbsolute(rel) && rel !== ".." && !rel.startsWith(`..${sep}`));
}

// realAncestor(dir) -> the real path of `dir`, or, when it does not exist,
// the real path of its nearest ancestor that does with the rest appended.
function realAncestor(dir) {
  try {
    return realpathSync(dir);
  } catch {
    const parent = dirname(dir);
    return parent === dir ? dir : join(realAncestor(parent), basename(dir));
  }
}

// locate(path) -> `path` made absolute with the directories on its way
// resolved to their real paths and its last component as written: a symbolic
// link there stays the link, so that the check still reads through it and sees
// it re-pointed, while a checkout reached through a link (`~/codetracer ->
// ~/ws/codetracer`) gives the same names as its real path.
function locate(path) {
  const absolute = resolve(path);
  const parent = dirname(absolute);
  return parent === absolute ? absolute : join(realAncestor(parent), basename(absolute));
}

// inputNamer(repoRoot) -> name(path): how the input record writes `path`
// (see `checkout` at `INPUTS_RECORD`). What the build reaches through the
// checkout's own relative paths is written relative to the checkout: a path in
// the checkout, one directly in the workspace (the checkout's parent
// directory, where `nim` also looks for configuration), and one in a sibling
// (`../isonim`): a directory directly in the workspace that is a git checkout,
// or that does not exist, as a private checkout that is not cloned does not.
// Any other path belongs to the host (`~/.nimble`, `~/.config`, `/usr`, a
// compiler install) and is written as it was given: when the workspace is the
// home directory or `/`, the host's directories are in it, and they are the
// hidden ones and the ones that are not git checkouts. Paths are compared by
// their real directories
// (`locate`), as the checkout is, because the recipe passes the checkout by
// the path a shell reached it by, the compiler can list a module by either,
// and the check runs from the real path.
export function inputNamer(repoRoot) {
  const checkout = realOrSelf(repoRoot);
  const workspace = dirname(checkout);
  const siblings = new Map(); // directory directly in the workspace -> is a sibling
  const isSibling = (dir) => {
    if (!siblings.has(dir)) {
      siblings.set(dir, !basename(dir).startsWith(".") && (!existsSync(dir) || existsSync(join(dir, ".git"))));
    }
    return siblings.get(dir);
  };
  return (path) => {
    const located = locate(path);
    if (isWithin(checkout, located)) return relative(checkout, located) || ".";
    if (realOrSelf(located) === checkout) return "."; // a link to the checkout
    if (located !== workspace && isWithin(workspace, located)) {
      const top = join(workspace, relative(workspace, located).split(sep)[0]);
      if (top === located || isSibling(top)) return relative(checkout, located);
    }
    return resolve(path);
  };
}

// inputResolver(recordPath, record) -> at(name): the file a path written in
// the record at `recordPath` names now. A relative one is resolved against the
// checkout the record is in (its `checkout`, relative to the real directory of
// the record, as it was written), an absolute one is taken as it is.
function inputResolver(recordPath, record) {
  const checkout = resolve(realOrSelf(dirname(resolve(recordPath))), record.checkout);
  return (name) => (isAbsolute(name) ? name : resolve(checkout, name));
}

// inputMtime(path) -> the later of the mtimes of `path` and, when it is a
// symbolic link, of its target: a link re-pointed at an older file is a
// changed input too. Throws when it is gone.
function inputMtime(path) {
  return Math.max(lstatSync(path).mtimeMs, statSync(path).mtimeMs);
}

// fileDigest(path) -> a sha256 of the bytes reading `path` gives, through a
// symbolic link as the compiler reads it, or null when it cannot be read.
export function fileDigest(path) {
  try {
    return `sha256:${createHash("sha256").update(readFileSync(path)).digest("hex")}`;
  } catch {
    return null;
  }
}

// gitIn(dir, ...args) -> what `git -C dir args` prints, asked of the checkout
// at `dir` and of no other: GIT_CEILING_DIRECTORIES stops git's search for a
// repository at `dir`, so a `.git` there that is not a valid one (an empty
// directory a copy left) makes git fail instead of answering for a checkout
// that encloses `dir`. GIT_OPTIONAL_LOCKS=0 keeps `git status` from
// refreshing the index, so asking never writes to a shared checkout. Throws
// when git fails.
// See https://git-scm.com/docs/git#Documentation/git.txt-GITCEILINGDIRECTORIES.
function gitIn(dir, ...args) {
  return execFileSync("git", ["-C", dir, ...args], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
    maxBuffer: 1024 * 1024 * 1024,
    env: { ...process.env, GIT_OPTIONAL_LOCKS: "0", GIT_CEILING_DIRECTORIES: dirname(realOrSelf(dir)) },
  });
}

// checkoutState(dir) -> { head, dirty } of the git checkout at `dir`, or null
// when it is not one any more. `dirty` counts changes to TRACKED files only:
// an untracked file is not compiled unless a module imports it, and then the
// importing module's own change is what is seen.
export function checkoutState(dir) {
  try {
    const head = gitIn(dir, "rev-parse", "HEAD").trim();
    const dirty = gitIn(dir, "status", "--porcelain", "--untracked-files=no").trim().length > 0;
    return { head, dirty };
  } catch {
    return null;
  }
}

// trackedContent(dir) -> { <path relative to dir>: digest or null } for every
// file git tracks in the checkout at `dir`: what `entryDigest` reads there
// now, or null for a tracked file that is not there or cannot be read. A
// submodule is left out: it is a checkout of its own. Throws when git fails.
// It is what a checkout that is no longer a git checkout is compared with
// (see `repos` at `INPUTS_RECORD`), so it holds the bytes, not git's object
// ids: a checkout with line-ending conversion or a smudge filter has other
// bytes than its objects.
// See https://git-scm.com/docs/git-ls-files#_output.
export function trackedContent(dir) {
  const out = new Map(); // a Map turned into an object, see `snapshotCheckout`
  for (const entry of gitIn(dir, "ls-files", "--stage", "-z").split("\0")) {
    const tab = entry.indexOf("\t");
    if (tab < 0) continue;
    const rel = entry.slice(tab + 1);
    // An unmerged path is listed once per stage; a gitlink (mode 160000) is a
    // submodule.
    if (entry.startsWith("160000 ") || out.has(rel)) continue;
    const path = join(dir, rel);
    let stat = null;
    try {
      stat = lstatSync(path);
    } catch {
      stat = null;
    }
    out.set(rel, stat === null ? null : entryDigest(path, stat));
  }
  return Object.fromEntries(out);
}

// fixtureDigest(names, at) -> a sha256 over each embedded file's path as the
// record writes it and the bytes of the file `at(name)` names, in order, or
// null when one of them cannot be read. Hashing the written path rather than
// the one it resolves to keeps the digest of a copy at another path the same.
export function fixtureDigest(names, at = (name) => name) {
  const hash = createHash("sha256");
  for (const name of names) {
    let bytes;
    try {
      bytes = readFileSync(at(name));
    } catch {
      return null;
    }
    hash.update(name).update("\0").update(bytes).update("\0");
  }
  return `sha256:${hash.digest("hex")}`;
}

// stripNimComment(line) -> the line without its `#` comment, keeping a `#`
// inside a double-quoted string. Enough for the scan below, which only needs
// to not mistake prose ("not a shell `test -f` through `gorgeEx`") for code.
function stripNimComment(line) {
  let inString = false;
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (c === '"' && line[i - 1] !== "\\") inString = !inString;
    else if (c === "#" && !inString) return line.slice(0, i);
  }
  return line;
}

// compileTimeReads(modulePath, text) -> { files, absent, unresolved }: what the
// module reads from the file system at compile time, as far as a scan of its
// text can tell. A literal `staticRead("x")` / `slurp("x")` is resolved
// against the module's directory, as the compiler first resolves it; found, it
// is a file, missing, it is absent (the compiler then searched the `--path`
// directories, which this does not follow). Any other mention of
// `staticRead` / `slurp` -- a computed argument, command syntax with a
// computed argument (`staticRead path`), method syntax (`path.staticRead`,
// `"x".slurp`), or the bare name passed as a value -- and any `gorge`,
// `gorgeEx` or `staticExec`, is `unresolved`: the caller then compares the
// module's whole checkout instead. Erring towards `unresolved` only widens
// what is compared; missing a read would accept a stale bundle.
// See https://nim-lang.org/docs/manual.html#procedures-command-invocation-syntax
// and https://nim-lang.org/docs/manual.html#procedures-method-call-syntax.
export function compileTimeReads(modulePath, text) {
  const files = [];
  const absent = [];
  let unresolved = false;
  const literal = /\b(?:staticRead|slurp)\s*\(?\s*"((?:[^"\\]|\\.)*)"\s*\)?/g;
  const anyRead = /\b(?:staticRead|slurp)\b/g;
  for (const raw of text.split(/\r?\n/)) {
    const line = stripNimComment(raw);
    if (/\b(?:gorge|gorgeEx|staticExec)\b/.test(line)) unresolved = true;
    // A literal read is one whose name is not the method of a dotted call:
    // `x.staticRead("y")` passes `x` as the first argument, not `"y"`.
    const isMethod = (index) => /\.\s*$/.test(line.slice(0, index));
    const literals = [...line.matchAll(literal)].filter((m) => !isMethod(m.index));
    const literalAt = new Set(literals.map((m) => m.index));
    // Every mention of the name that is not one of those literals.
    if ([...line.matchAll(anyRead)].some((m) => !literalAt.has(m.index))) unresolved = true;
    for (const m of literals) {
      // A literal that continues (`staticRead("dir/" & name)`) is computed.
      const after = line.slice(m.index + m[0].length).trimStart();
      if (!m[0].trimEnd().endsWith(")") && after.startsWith("&")) {
        unresolved = true;
        continue;
      }
      const target = isAbsolute(m[1]) ? m[1] : join(dirname(modulePath), m[1]);
      (existsSync(target) ? files : absent).push(target);
    }
  }
  return { files, absent, unresolved };
}

// nimConfigCandidates(projectFile, repoRoot, env) -> every configuration file
// `nim` would load for `projectFile`, whether or not it exists: the user's
// `nim.cfg` / `config.nims`, the same two in every parent directory of the
// project's directory and in that directory itself, the project's own
// `.nimcfg`, `.nim.cfg` and `.nims`, and the files this checkout's
// `config.nims` reads for search paths (`reprobuild.paths`, `repro.paths`).
// See https://nim-lang.org/docs/nimc.html#compiler-usage-configuration-files.
export function nimConfigCandidates(projectFile, repoRoot, env = process.env) {
  const userDir = env.XDG_CONFIG_HOME || join(env.HOME || homedir(), ".config");
  const out = [join(userDir, "nim", "nim.cfg"), join(userDir, "nim", "config.nims")];
  const projectDir = dirname(resolve(projectFile));
  const chain = [];
  for (let dir = projectDir; ; dir = dirname(dir)) {
    chain.unshift(dir);
    if (dirname(dir) === dir) break;
  }
  for (const dir of chain) out.push(join(dir, "nim.cfg"), join(dir, "config.nims"));
  const stem = join(projectDir, parse(projectFile).name);
  out.push(`${stem}.nimcfg`, `${stem}.nim.cfg`, `${stem}.nims`);
  out.push(join(repoRoot, "reprobuild.paths"), join(repoRoot, "repro.paths"));
  return out;
}

const isNixStore = (path) => path.startsWith(`${sep}nix${sep}store${sep}`);

// Directories a `dirs` walk does not enter: installed packages, Nim's
// intermediates, and the StoryBook outputs (this bundle, its record and the
// corpus are written after the compile starts, every time). git's own `.git`
// is passed over whether it is a directory or a file (see `walkCheckout`).
const WALK_SKIPPED = new Set(["node_modules", ".nimcache", "storybook-static"]);

// isTestCompileOutput(path) -> true for what a test compile writes beside its
// source: the program `nim c foo.nim` writes as `foo` (see
// `isCompiledNimProgram`) or the `foo.js` that `nim js foo.nim` writes.
function isTestCompileOutput(path, stat) {
  if (path.endsWith(".js") && existsSync(path.replace(/\.js$/, ".nim"))) return true;
  return isCompiledNimProgram(path, stat);
}

// walkCheckout(dir, visit): calls `visit(path, lstat)` for every file the
// `dirs` walk compares under `dir`, and stops at the first call that returns
// a value other than undefined, which it returns. Symbolic links are passed
// with their own lstat and not followed, so a link into another tree (or a
// cycle) is not walked. `.git`, the directories in `WALK_SKIPPED`,
// `storybook/dist` and the outputs of test compiles beside their sources are
// passed over.
// It is the one definition of what the walk sees: the check, the compile-time
// snapshot (`snapshotCheckout`) and the recipe-output record
// (`collectRecipeOutputs`) all walk through it, so the three cannot disagree
// about which files exist.
export function walkCheckout(dir, visit) {
  const walk = (target) => {
    let entries;
    try {
      entries = readdirSync(target, { withFileTypes: true });
    } catch {
      return undefined;
    }
    for (const entry of entries) {
      // git's metadata, the directory or the file a worktree or a submodule
      // has instead, is never a compile input, and a copy made without `.git`
      // has none.
      if (entry.name === ".git") continue;
      const path = join(target, entry.name);
      if (entry.isDirectory()) {
        if (WALK_SKIPPED.has(entry.name) || path.endsWith(join("storybook", "dist"))) continue;
        const found = walk(path);
        if (found !== undefined) return found;
        continue;
      }
      let stat;
      try {
        stat = lstatSync(path);
      } catch {
        continue;
      }
      if (isTestCompileOutput(path, stat)) continue;
      const found = visit(path, stat);
      if (found !== undefined) return found;
    }
    return undefined;
  };
  return walk(dir);
}

// firstNewerInCheckout(dir, referenceMs, isExempt) -> the first file under
// `dir` newer than the reference, or null. `isExempt(path, stat)`, when given,
// names newer files that are not evidence of a change (the recorded recipe
// outputs, see `RECIPE_OUTPUTS`).
export function firstNewerInCheckout(dir, referenceMs, isExempt = () => false) {
  const found = walkCheckout(dir, (path, stat) =>
    stat.mtimeMs > referenceMs && !isExempt(path, stat) ? path : undefined,
  );
  return found ?? null;
}

// entryDigest(path, stat) -> what a file the walk sees holds, as a string, or
// null when it cannot be read: a sha256 of a regular file's bytes, or the
// target a symbolic link names (the walk compares links, it does not follow
// them).
export function entryDigest(path, stat) {
  try {
    if (stat.isSymbolicLink()) return `link:${readlinkSync(path)}`;
    if (!stat.isFile()) return null;
    return `sha256:${createHash("sha256").update(readFileSync(path)).digest("hex")}`;
  } catch {
    return null;
  }
}

// snapshotCheckout(dir, cutoffMs) -> { <path relative to dir>: digest } for
// every file the walk sees under `dir` whose mtime is not later than
// `cutoffMs`. Taken after the compile with the compile's start as the cutoff,
// so every file in it is one that was not written after the compile started:
// its bytes are the bytes the compile could have read. A file written while
// the compile ran is left out, and so can never be accepted later as
// unchanged.
export function snapshotCheckout(dir, cutoffMs) {
  // A Map turned into an object, so that a file named like an Object property
  // (`__proto__`) is a key like any other.
  const out = new Map();
  walkCheckout(dir, (path, stat) => {
    if (stat.mtimeMs > cutoffMs) return undefined;
    const digest = entryDigest(path, stat);
    if (digest !== null) out.set(relative(dir, path), digest);
    return undefined;
  });
  return Object.fromEntries(out);
}

// collectStorybookInputs({...}) -> the record described above.
//   repoRoot     this checkout
//   projectFile  the compiled module (`src/frontend/storybook_components.nim`)
//   depsText     the compiler's dependency file: one absolute path per line
//   fixture      what the compile wrote for `-d:storybookFixtureInputsOut`
//                ({ root, inputs, absent }), or null for a compile that
//                embeds no fixture set
//   compiledAt   when the compile STARTED (ms since the epoch): the cutoff of
//                the `dirFiles` snapshot and of the `files` digests
//   recordPath   where the record is to be written, which its `checkout` is
//                relative to
export function collectStorybookInputs({
  repoRoot,
  projectFile,
  depsText,
  fixture,
  compiledAt,
  recordPath,
  env = process.env,
}) {
  if (!Number.isFinite(compiledAt)) throw new Error("collectStorybookInputs: compiledAt is not a time");
  if (typeof recordPath !== "string" || recordPath.length === 0) {
    throw new Error("collectStorybookInputs: recordPath does not name the record");
  }
  const name = inputNamer(repoRoot);
  // [path as the record writes it, path] for each of `paths`, in the record's
  // order.
  const named = (paths) =>
    [...paths].map((path) => [name(path), path]).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  const files = new Set();
  const absent = new Set();
  const checkouts = new Map(); // real path -> lexical path
  const dirs = new Map(); // real path -> lexical path
  const self = realOrSelf(gitCheckoutOf(join(repoRoot, "x")) ?? repoRoot);
  const modules = depsText
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0 && !isNixStore(line));
  for (const module of modules) {
    files.add(module);
    let text = "";
    try {
      text = readFileSync(module, "utf8");
    } catch {
      text = ""; // a listed module that is gone is refused by the check
    }
    const reads = compileTimeReads(module, text);
    for (const f of reads.files) if (!isNixStore(f)) files.add(f);
    for (const a of reads.absent) absent.add(a);
    const checkout = gitCheckoutOf(module);
    if (reads.unresolved) {
      const dir = checkout ?? dirname(module);
      dirs.set(realOrSelf(dir), dir);
    }
    if (checkout === null) continue;
    const real = realOrSelf(checkout);
    if (real !== self || reads.unresolved) checkouts.set(real, checkout);
  }
  for (const candidate of nimConfigCandidates(projectFile, repoRoot, env)) {
    (existsSync(candidate) ? files : absent).add(candidate);
  }
  let fixtures = null;
  if (fixture !== null && fixture !== undefined) {
    for (const f of fixture.inputs) files.add(f);
    for (const a of fixture.absent) absent.add(a);
    const inputs = fixture.inputs.map(name);
    const fileOf = new Map(inputs.map((written, i) => [written, fixture.inputs[i]]));
    fixtures = {
      root: name(fixture.root),
      inputs,
      digest: fixtureDigest(inputs, (written) => fileOf.get(written)),
    };
  }
  // A checkout walked whole is compared by its walk (`dirFiles`) when it is no
  // longer a git checkout, any other by the files git tracks in it.
  const repos = named(checkouts.values()).map(([written, path]) => {
    const state = checkoutState(path);
    if (state === null) throw new Error(`cannot read the git state of ${path}, which the bundle compiled from`);
    let tracked = null;
    if (!dirs.has(realOrSelf(path))) {
      try {
        tracked = trackedContent(path);
      } catch {
        throw new Error(`cannot list the files git tracks in ${path}, which the bundle compiled from`);
      }
    }
    return { path: written, ...state, tracked };
  });
  for (const f of files) absent.delete(f);
  // Each input with the digest of its bytes. Only a file not written since the
  // compile started can hold the bytes the compile read, so only such a file
  // gets one. Maps turned into objects, so that any path is a key like any
  // other (see `snapshotCheckout`).
  const digests = new Map();
  for (const [written, file] of named(files)) {
    if (digests.has(written)) continue; // one file, listed by two spellings
    let digest = null;
    try {
      if (inputMtime(file) <= compiledAt) digest = fileDigest(file);
    } catch {
      digest = null; // a listed input that is gone is refused by the check
    }
    digests.set(written, digest);
  }
  const dirFiles = new Map();
  for (const [written, dir] of named(dirs.values())) {
    if (!dirFiles.has(written)) dirFiles.set(written, snapshotCheckout(dir, compiledAt));
  }
  return {
    version: INPUTS_RECORD_VERSION,
    // Real paths on both sides: the record's directory may be given through
    // the process's working directory, which is a real path, and the checkout
    // by the path a shell reached it by.
    checkout: relative(realOrSelf(dirname(resolve(recordPath))), realOrSelf(repoRoot)) || ".",
    files: Object.fromEntries(digests),
    absent: [...new Set([...absent].map(name))].filter((written) => !digests.has(written)).sort(),
    dirs: [...dirFiles.keys()],
    dirFiles: Object.fromEntries(dirFiles),
    repos,
    fixtures,
  };
}

// writeStorybookInputs(path, record): written whole or not at all, so a
// recording that fails leaves no half record for the guard to trust. The
// recipe-output record is written the same way.
export function writeStorybookInputs(path, record) {
  const tmp = `${path}.tmp-${process.pid}`;
  writeFileSync(tmp, `${JSON.stringify(record, null, 2)}\n`);
  renameSync(tmp, path);
}

// checkStorybookInputs(components, componentsAt) — throws unless every input
// the record beside `components` names is as it was when the bundle compiled.
export function checkStorybookInputs(components, componentsAt) {
  const recordPath = join(dirname(components), INPUTS_RECORD);
  const refuse = (what) => {
    throw new Error(`Stale storybook components: ${components} ${what}\n${REBUILD_REMEDY}`);
  };
  let record;
  let recordAt;
  try {
    recordAt = statSync(recordPath).mtimeMs;
    record = JSON.parse(readFileSync(recordPath, "utf8"));
  } catch {
    throw new Error(
      `Unrecorded storybook components: ${components} has no readable record of the inputs it was compiled from (${recordPath}).\n` +
        "Without it a change to a sibling checkout or to the fixture set cannot be seen.\n" +
        REBUILD_REMEDY,
    );
  }
  if (!isInputRecord(record)) {
    refuse(`has an input record of another format (${recordPath}, version ${record?.version}).`);
  }
  // The recipe writes the record after the compile and then stamps the compile
  // with its START, so a record older than the compile was not written by it.
  if (recordAt < componentsAt) {
    refuse(`was compiled after its input record was written (${recordPath}): the record describes an older compile.`);
  }
  // Where each path the record writes is now: in the checkout the record is
  // in, which need not be the one that built it.
  const at = inputResolver(recordPath, record);
  for (const repo of record.repos) {
    const dir = at(repo.path);
    // No `.git` there, or one git does not take for a repository (it is asked
    // of this directory only, see `gitIn`): no HEAD to compare.
    const now = existsSync(join(dir, ".git")) ? checkoutState(dir) : null;
    if (now === null) {
      requireUnchangedContent(record, repo, dir, at, refuse);
      continue;
    }
    if (now.head !== repo.head) {
      refuse(`was compiled from ${dir} at ${repo.head.slice(0, 12)}, which is now at ${now.head.slice(0, 12)}.`);
    }
    if (now.dirty !== repo.dirty) {
      refuse(
        repo.dirty
          ? `was compiled from ${dir} with uncommitted changes, which it no longer has.`
          : `was compiled from ${dir} with no uncommitted changes, and it now has some.`,
      );
    }
  }
  if (record.fixtures) {
    const digest = fixtureDigest(record.fixtures.inputs, at);
    if (digest !== record.fixtures.digest) {
      refuse(
        `embeds the Agent Harbor fixture set at ${at(record.fixtures.root)}, which has changed since it was compiled.`,
      );
    }
  }
  for (const [name, digest] of Object.entries(record.files)) {
    const file = at(name);
    let mtimeMs;
    try {
      mtimeMs = inputMtime(file);
    } catch {
      refuse(`was compiled from ${file}, which is gone.`);
    }
    // A newer mtime is a reason to compare the content, not a change on its
    // own: an unrelated build that rewrites a shared package with the same
    // bytes changes no input. See `files` at `INPUTS_RECORD`.
    if (mtimeMs <= componentsAt) continue;
    if (digest === null) {
      refuse(`is older than its input ${file}, which was written after the compile started.`);
    }
    if (fileDigest(file) !== digest) refuse(`is older than its input ${file}, whose content has changed since.`);
  }
  const isRecipeOutput = recipeOutputsOf(components, componentsAt, refuse, at);
  for (const name of record.dirs) {
    const dir = at(name);
    const newer = firstNewerInCheckout(dir, componentsAt, isRecipeOutput);
    if (newer) {
      refuse(
        `is older than ${newer}, in ${dir}, which the compile read from at compile time in a way the record cannot list file by file.`,
      );
    }
  }
  for (const name of record.absent) {
    const path = at(name);
    if (existsSync(path)) refuse(`was compiled while ${path} did not exist, and it now does.`);
  }
}

// isInputRecord(record) -> true for an input record of the current format and
// shape (`INPUTS_RECORD`).
function isInputRecord(record) {
  const isPathList = (value) => Array.isArray(value) && value.every((item) => typeof item === "string");
  const isDigestMap = (value) =>
    isObject(value) && Object.values(value).every((digest) => digest === null || typeof digest === "string");
  return (
    isObject(record) &&
    record.version === INPUTS_RECORD_VERSION &&
    typeof record.checkout === "string" &&
    isDigestMap(record.files) &&
    isPathList(record.absent) &&
    isPathList(record.dirs) &&
    isObject(record.dirFiles) &&
    Array.isArray(record.repos) &&
    record.repos.every(
      (repo) =>
        isObject(repo) &&
        typeof repo.path === "string" &&
        typeof repo.head === "string" &&
        typeof repo.dirty === "boolean" &&
        (repo.tracked === null || isDigestMap(repo.tracked)),
    ) &&
    (record.fixtures === null ||
      (isObject(record.fixtures) && typeof record.fixtures.root === "string" && isPathList(record.fixtures.inputs)))
  );
}

// requireUnchangedContent(record, repo, dir, at, refuse): the comparison for
// the recorded checkout `repo` (now at `dir`) when it is no longer a git
// checkout, as in a copy made without `.git`: there is no HEAD or dirty flag
// to compare, so its content is compared instead, whatever the mtimes. Every
// input the record lists in it must hold its recorded bytes. Every file git
// tracked in it (`tracked`) must hold the bytes it had, and one that was not
// there must still not be: that is what the HEAD and the dirty flag vouched
// for, including the files the compile read that the record cannot name.
// And when it is walked whole (`dirs`), every file the walk sees in it must
// be one its `dirFiles` snapshot holds, with the same bytes, and every file
// the snapshot holds must still be there. Refuses through `refuse` otherwise.
function requireUnchangedContent(record, repo, dir, at, refuse) {
  const lost = `was compiled from the checkout ${dir}, which is no longer a git checkout, and`;
  for (const [input, digest] of Object.entries(record.files)) {
    const file = at(input);
    if (!isWithin(dir, file)) continue;
    if (!existsSync(file)) refuse(`${lost} its input ${file} is gone.`);
    if (digest === null) refuse(`${lost} its input ${file} was written after the compile started.`);
    if (fileDigest(file) !== digest) refuse(`${lost} its input ${file} has changed since it compiled.`);
  }
  for (const [rel, digest] of Object.entries(repo.tracked ?? {})) {
    const path = join(dir, rel);
    let stat = null;
    try {
      stat = lstatSync(path);
    } catch {
      stat = null;
    }
    if ((stat === null ? null : entryDigest(path, stat)) === digest) continue;
    if (digest === null) refuse(`${lost} ${path}, a tracked file that was missing when it compiled, now exists.`);
    if (stat === null) refuse(`${lost} its tracked file ${path} is gone.`);
    refuse(`${lost} its tracked file ${path} has changed since it compiled.`);
  }
  const name = repo.path;
  if (!record.dirs.includes(name)) return;
  const snapshot = new Map(Object.entries(isObject(record.dirFiles[name]) ? record.dirFiles[name] : {}));
  const seen = new Set();
  const differs = walkCheckout(dir, (path, stat) => {
    const rel = relative(dir, path);
    seen.add(rel);
    const digest = entryDigest(path, stat);
    // Neither readable now nor recorded then (a socket, a FIFO): not content.
    if (!snapshot.has(rel)) return digest === null ? undefined : `${path} is not a file the compile could have read.`;
    return snapshot.get(rel) === digest ? undefined : `${path}, which the compile could have read, has changed since.`;
  });
  if (differs !== undefined) refuse(`${lost} ${differs}`);
  for (const rel of snapshot.keys()) {
    if (!seen.has(rel)) refuse(`${lost} ${join(dir, rel)}, which the compile could have read, is gone.`);
  }
}

// ---------------------------------------------------------------------------
// FILES THE STORYBOOK RECIPES REWRITE AFTER THE COMPILE, WITH THE SAME BYTES.
//
// `just storybook-styles` runs `scripts/build-once.sh`, which regenerates
// isonim's Tailwind files (`scripts/build-tailwind.sh` -> isonim's
// `tools/tailwind-extract.mjs`, which rewrites `build/_input.generated.css`,
// `build/tailwind.css` and `build/tailwind-styles.json` on every run). isonim
// is a `dirs` checkout, so a styles run after the components compile made the
// walk find those files newer than the compile. `just storybook-build` ran
// the two in that order, so the bundle it had just built was refused, and
// every render check after it stopped as stale. The recipe now runs the styles
// and the public resources (both through `build-once.sh`) first, because the
// compile reads the map they write (see the justfile); a run of either after
// the compile, `just storybook-styles` or `just storybook-public` on its own,
// is what this record covers. Both recipes run the recorder.
//
// Passing over isonim's `build/` would not be truthful: the compile READS
// `build/tailwind-styles.json` (isonim's `dsl/tailwind.nim`), so a rewrite
// that changes it does make the bundle stale. What makes the recipe's rewrite
// harmless is that its bytes are the bytes the compile read. So the chain
// RECORDS it: after `just storybook-styles` and `just storybook-public`,
// `tools/visual-review/record-storybook-outputs.mjs` lists every file in a
// `dirs` checkout that is newer than the compile and whose content digest is
// the one the compile-time snapshot (`dirFiles` in the input record) holds
// for it, with its mtime, size and digest, in
// `storybook/dist/components.js.outputs.json`:
//
//   version      RECIPE_OUTPUTS_VERSION
//   compiledAt   `componentsCompiledAt` of the bundle the outputs follow
//   outputs      [{ path, mtimeMs, size, digest }], each `path` written as
//                the input record writes the `dirs` entry it is in (relative
//                to its `checkout`, see there), so that a copy of the tree reads it
//                as its own file; an absolute one is taken as it is
//
// The walk then passes over a newer file only while its mtime, size and
// digest are still the recorded ones. A file whose bytes differ from the
// snapshot, or that the snapshot does not hold (it did not exist when the
// compile started, or was written while it ran), is not recorded and is
// refused, as is a recorded file that anything rewrites afterwards, even with
// the same bytes. A record of another compile (its `compiledAt` differs) is
// not used, and one that cannot be read is refused.
//
// Like the input record it sits beside the bundle and is not a source of the
// corpus.
export const RECIPE_OUTPUTS = "components.js.outputs.json";
export const RECIPE_OUTPUTS_VERSION = 1;

// collectRecipeOutputs(components) -> { record, changed } for the bundle at
// `components`, or null when it has no bundle or no readable input record of
// the current format (there is then nothing to vouch for, and the check
// refuses it on its own). `record` is the recipe-output record above;
// `changed` the newer files left out of it because their bytes are not the
// ones the compile read.
export function collectRecipeOutputs(components) {
  if (!existsSync(components)) return null;
  const inputsPath = join(dirname(components), INPUTS_RECORD);
  let inputs;
  try {
    inputs = JSON.parse(readFileSync(inputsPath, "utf8"));
  } catch {
    return null;
  }
  if (!isInputRecord(inputs)) return null;
  const at = inputResolver(inputsPath, inputs);
  const compiledAt = componentsCompiledAt(components);
  const outputs = [];
  const changed = [];
  for (const name of inputs.dirs) {
    const dir = at(name);
    const snapshot = isObject(inputs.dirFiles[name]) ? inputs.dirFiles[name] : {};
    walkCheckout(dir, (path, stat) => {
      if (stat.mtimeMs <= compiledAt) return undefined;
      const digest = entryDigest(path, stat);
      const rel = relative(dir, path);
      if (digest !== null && Object.hasOwn(snapshot, rel) && snapshot[rel] === digest) {
        outputs.push({ path: join(name, rel), mtimeMs: stat.mtimeMs, size: stat.size, digest });
      } else {
        changed.push(path);
      }
      return undefined;
    });
  }
  outputs.sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
  return { record: { version: RECIPE_OUTPUTS_VERSION, compiledAt, outputs }, changed: changed.sort() };
}

// recipeOutputsOf(components, componentsAt, refuse, at) -> isExempt(path, stat)
// for the `dirs` walk: true only for a file the recipe-output record beside
// `components` lists with its current mtime and size and whose digest is
// still the recorded one. `at` resolves the paths the record writes, as it
// resolves the input record's. No record, or one of another compile, exempts
// nothing; an unreadable one is refused through `refuse`.
function recipeOutputsOf(components, componentsAt, refuse, at) {
  const path = join(dirname(components), RECIPE_OUTPUTS);
  if (!existsSync(path)) return () => false;
  let record;
  try {
    record = JSON.parse(readFileSync(path, "utf8"));
  } catch {
    refuse(`has a recipe-output record that cannot be read (${path}).`);
  }
  if (record?.version !== RECIPE_OUTPUTS_VERSION || !Array.isArray(record.outputs)) {
    refuse(`has a recipe-output record of another format (${path}, version ${record?.version}).`);
  }
  if (record.compiledAt !== componentsAt) return () => false;
  const byPath = new Map(
    record.outputs.filter((output) => typeof output?.path === "string").map((output) => [at(output.path), output]),
  );
  return (file, stat) => {
    const output = byPath.get(file);
    if (output === undefined || output.mtimeMs !== stat.mtimeMs || output.size !== stat.size) return false;
    return entryDigest(file, stat) === output.digest;
  };
}

// The stamp `just storybook-styles` (scripts/build-storybook-recipe-outputs.sh) sets to
// the START of every successful compile of the stylesheets StoryBook draws,
// `src/build-debug-repro/frontend/styles/*.css`. It sits beside the
// `frontend` directory, not in it, so `storybook build` does not copy it into
// the corpus and it is no source of `storybook-static`. It does for the
// stylesheets what `COMPONENTS_STAMP` does for the bundle: the stylus edges are
// cached, so a build after an edit that leaves the CSS byte-identical (or a
// checkout that only rewrites a `.styl`'s mtime) need not rewrite a `.css`.
export const STYLES_STAMP = "frontend-styles.compiled";

// stylesheetsCompiledAt(stylesDir, stamp) -> { at, oldest }: when the compiled
// stylesheets in `stylesDir` were last compiled, as one set, and the oldest of
// them. `at` is the later of the stamp's mtime and the OLDEST stylesheet's
// mtime: every one of them is current as of then, and one older stylesheet is
// enough to draw a story with CSS from before an edit. `oldest` is null when
// there are no stylesheets.
export function stylesheetsCompiledAt(stylesDir, stamp) {
  let oldest = null;
  let entries = [];
  try {
    entries = readdirSync(stylesDir, { withFileTypes: true });
  } catch {
    entries = [];
  }
  for (const entry of entries) {
    if (!entry.isFile() || !entry.name.endsWith(".css")) continue;
    const path = join(stylesDir, entry.name);
    const mtimeMs = statSync(path).mtimeMs;
    if (oldest === null || mtimeMs < oldest.mtimeMs) oldest = { path, mtimeMs };
  }
  let stampAt = 0;
  try {
    stampAt = statSync(stamp).mtimeMs;
  } catch {
    stampAt = 0;
  }
  return { at: Math.max(stampAt, oldest === null ? 0 : oldest.mtimeMs), oldest };
}

// requireFreshStorybookStatic(repoRoot) — throws unless the storybook corpus is
// current with respect to everything it is made of.
//
// WHAT THE STATIC TREE IS MADE OF is not guessed here: `storybook/.storybook/
// main.ts` declares `staticDirs`, and `storybook build` COPIES each of them into
// `storybook-static/`. So the frontend build tree is physically inside this
// corpus, and a stale `storybook-static` is a photograph of an old renderer as
// much as of an old story file. The list below mirrors that `staticDirs` array
// plus the story/config sources webpack compiles; if `main.ts` grows another
// entry, add it here too.
export function requireFreshStorybookStatic(repoRoot) {
  const storybookDir = join(repoRoot, "storybook");
  const staticDir = join(storybookDir, "storybook-static");
  const built = join(staticDir, "index.html");

  if (!existsSync(built)) {
    throw new Error(
      `Missing ${built}. Run without --no-build first, or: just storybook-build`,
    );
  }
  const builtAt = statSync(built).mtimeMs;

  // `main.ts` uses the same build tree, exactly as here.
  const buildDir = "build-debug-repro";

  const sources = [
    join(storybookDir, ".storybook"),
    join(storybookDir, "stories"),
    join(storybookDir, "scripts"),
    join(storybookDir, "package.json"),
    join(storybookDir, "package-lock.json"),
    join(storybookDir, "dist"),
    join(repoRoot, "src/frontend/index.html"),
    // The stylesheet sources. `just storybook-build` compiles them into the
    // build tree below before it builds (`just storybook-recipe-outputs`), so a corpus
    // older than a `.styl` file shows CSS from before that edit. The
    // components rule further down does not catch it: a `.styl` edit leaves
    // `components.js` byte-identical, so `just build-storybook-components`
    // moves only its stamp, and both rules then passed a corpus whose CSS
    // predated the edit.
    join(repoRoot, "src/frontend/styles"),
    join(repoRoot, `src/${buildDir}/frontend`),
    join(repoRoot, `src/${buildDir}/public`),
  ];

  // Neither the compile stamp nor the input record is a source of the corpus:
  // every recompile rewrites both, even one that leaves the bundle unchanged.
  // Nor is the recipe-output record, which every `just storybook-styles` and
  // `just storybook-public` rewrites.
  const isStamp = (path) => [COMPONENTS_STAMP, INPUTS_RECORD, RECIPE_OUTPUTS].includes(basename(path));
  const newer = firstNewerThan(sources, builtAt, isStamp);
  if (newer) {
    throw new Error(
      `Stale storybook corpus: ${built} is older than its source ${newer}.\n` +
        "These screenshots would be reviewed as the current design while showing an older one.\n" +
        "Rebuild with `just storybook-build` (i.e. run this without --no-build), then run this again.",
    );
  }

  // THE COMPILED STYLESHEETS AGAINST THEIR SOURCES. The rule above compares
  // the corpus with the `.styl` files and with the build tree it copies, and
  // neither catches a corpus built AFTER a stylesheet edit from a build tree
  // whose CSS was compiled BEFORE it: `npm run build-storybook` (or any
  // `storybook build` without `just storybook-styles`) copies whatever CSS the
  // last `just build-once` left, and the copy is newer than both. Measured
  // 2026-11-25 on codetracer bc0793acb4: a corpus built at 13:09 from `.styl`
  // files checked out at 13:06 carried CSS compiled on 2026-11-22, before the
  // ring became an `outline` and before the busy spinner existed; this guard
  // passed it, and the render check then refused three stories over play
  // assertions (`outlineStyle` 'none', spinner width 0) that were right about
  // the stylesheet and wrong about why. So the stylesheets are refused here,
  // before any story is drawn, naming the cause.
  const stylesDir = join(repoRoot, `src/${buildDir}/frontend/styles`);
  const stylSources = join(repoRoot, "src/frontend/styles");
  if (existsSync(stylSources)) {
    const { at: stylesAt, oldest } = stylesheetsCompiledAt(stylesDir, join(repoRoot, `src/${buildDir}`, STYLES_STAMP));
    if (oldest === null) {
      throw new Error(
        `Missing compiled stylesheets: ${stylesDir} has no .css, so the corpus draws no stylesheet.\n` +
          "Rebuild with `just storybook-build`, which compiles them (`just storybook-styles`), then run this again.",
      );
    }
    const newerStyl = firstNewerThan([stylSources], stylesAt);
    if (newerStyl) {
      throw new Error(
        `Stale storybook stylesheets: ${oldest.path} was compiled before its source ${newerStyl}.\n` +
          "The corpus would draw the CSS from before that edit.\n" +
          "Rebuild with `just storybook-build`, which compiles them (`just storybook-styles`), then run this again.",
      );
    }
  }

  // The components bundle is the other end of the same chain: `storybook-build`
  // depends on `build-storybook-components`, so `--no-build` skips BOTH, and a
  // `dist/components.js` compiled from Nim sources that have since changed is
  // stale even when the static tree faithfully copied it. When it was compiled is
  // `componentsCompiledAt`: `scripts/build-storybook-components.sh` stamps the start
  // of each successful compile beside the bundle. Nim leaves an output whose bytes did
  // not change with its old mtime, so without the stamp a bundle the recipe has just
  // built would be refused.
  const components = join(storybookDir, "dist", "components.js");
  if (existsSync(components)) {
    const componentsAt = componentsCompiledAt(components);
    const newerNim = firstNewerThan([join(repoRoot, "src/frontend")], componentsAt, isCompiledNimProgram);
    if (newerNim) {
      throw new Error(
        `Stale storybook components: ${components} is older than its source ${newerNim}.\n` +
          REBUILD_REMEDY,
      );
    }
    // And everything else it was compiled from: the sibling checkouts, the
    // embedded fixture set, the Nim configuration (see `INPUTS_RECORD`).
    checkStorybookInputs(components, componentsAt);
  }
}
