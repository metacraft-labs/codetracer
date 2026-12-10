// record-storybook-inputs.mjs -- write the input record of the StoryBook
// components bundle (`storybook/dist/components.js.inputs.json`) from what its
// compile reported. Run by `scripts/build-storybook-components.sh` after a
// successful compile and before it stamps the compile; the record's contents
// and how `requireFreshStorybookStatic` checks them are described at
// `INPUTS_RECORD` in `storybook-freshness.mjs`.
//
// Usage:
//   node tools/visual-review/record-storybook-inputs.mjs \
//     <repo-root> <project.nim> <compiler .deps file> <fixture inputs .json> <out> [<start stamp>]
//
// `<start stamp>` is a file whose mtime is when the compile STARTED; it is the
// cutoff of the record's `dirFiles` snapshot. Without it the cutoff is when the
// bundle beside `<out>` was last compiled (`componentsCompiledAt`), which is no
// earlier than the start.
//
// Exits non-zero, writing nothing, when an input cannot be read: a bundle with
// no record is refused, which is the safe outcome of a recording that failed.

import { readFileSync, statSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import {
  INPUTS_RECORD,
  collectStorybookInputs,
  componentsCompiledAt,
  writeStorybookInputs,
} from "./storybook-freshness.mjs";

const [repoRoot, projectFile, depsFile, fixtureFile, out, startStamp] = process.argv.slice(2);
if (!out) {
  console.error(
    "usage: record-storybook-inputs.mjs <repo-root> <project.nim> <deps-file> <fixture-inputs.json> <out> [<start-stamp>]",
  );
  process.exit(2);
}
try {
  const depsText = readFileSync(depsFile, "utf8");
  const fixture = JSON.parse(readFileSync(fixtureFile, "utf8"));
  // The record is written beside the bundle, `<bundle dir>/components.js.inputs.json`.
  const bundle = join(dirname(out), basename(INPUTS_RECORD, ".inputs.json"));
  const compiledAt = startStamp ? statSync(startStamp).mtimeMs : componentsCompiledAt(bundle);
  writeStorybookInputs(
    out,
    collectStorybookInputs({ repoRoot, projectFile, depsText, fixture, compiledAt, recordPath: out }),
  );
} catch (error) {
  console.error(`record-storybook-inputs: ${error.message}`);
  process.exit(1);
}
