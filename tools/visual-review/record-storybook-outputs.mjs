// record-storybook-outputs.mjs -- write the recipe-output record of the
// StoryBook components bundle (`storybook/dist/components.js.outputs.json`):
// the files in the checkouts the bundle's freshness check walks that the
// recipe chain rewrote after the compile with the bytes the compile read. Run
// by `scripts/build-storybook-recipe-outputs.sh` (`just storybook-styles`,
// `just storybook-public`, `just storybook-recipe-outputs`) after a successful
// build, because it runs `build-once.sh`, which regenerates isonim's Tailwind
// files, and can run after `just build-storybook-components` (on its own). The record
// and how `requireFreshStorybookStatic` uses it are described at
// `RECIPE_OUTPUTS` in `storybook-freshness.mjs`.
//
// Usage:
//   node tools/visual-review/record-storybook-outputs.mjs <repo-root>
//
// With no bundle, or no input record of the current format, there is nothing
// to vouch for: it says so and exits 0, writing nothing (the check refuses
// such a bundle on its own). A newer file whose bytes differ from the ones the
// compile read is named on stderr and left out, so the check refuses it.
// Exits non-zero when the record cannot be written.

import { rmSync } from "node:fs";
import { join } from "node:path";
import { RECIPE_OUTPUTS, collectRecipeOutputs, writeStorybookInputs } from "./storybook-freshness.mjs";

const [repoRoot] = process.argv.slice(2);
if (!repoRoot) {
  console.error("usage: record-storybook-outputs.mjs <repo-root>");
  process.exit(2);
}
const dist = join(repoRoot, "storybook", "dist");
const out = join(dist, RECIPE_OUTPUTS);
try {
  const collected = collectRecipeOutputs(join(dist, "components.js"));
  if (collected === null) {
    // A record left from an older bundle vouches for nothing now; remove it
    // so that it cannot be mistaken for one that does.
    rmSync(out, { force: true });
    console.log("record-storybook-outputs: no components bundle with an input record; nothing recorded.");
    process.exit(0);
  }
  writeStorybookInputs(out, collected.record);
  for (const path of collected.changed) {
    console.error(
      `record-storybook-outputs: ${path} changed after the components compile and is not the file it read; ` +
        "the freshness check will refuse the bundle until `just build-storybook-components` runs again.",
    );
  }
} catch (error) {
  console.error(`record-storybook-outputs: ${error.message}`);
  process.exit(1);
}
