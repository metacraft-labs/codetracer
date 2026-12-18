#!/usr/bin/env node
// known-refusals.mjs — which of a capture run's refusals are already known.
//
// capture-storybook.mjs takes an image only of a story the render check's
// judge passes; a story the judge fails is REFUSED and the run exits 1. A
// re-take of a committed record (ci/test/ctf-p1b-web-capture.sh) therefore
// stops at the first refused story, even when that story is broken for a
// reason that has nothing to do with the change being recorded, and the
// record for every story after it is never re-taken.
//
// A known-refusals list names such stories. Each line is
//
//     <capture id> :: <text>
//
// and says: this capture is refused today, and every failure the judge
// reports for it contains <text>. `#` starts a comment; blank lines are
// ignored. A listed refusal is still a refusal: no image is written and the
// verdict file still says "refused". It only stops failing the run.
//
// The decision is deliberately narrow, so that the list cannot hide a new
// breakage:
//   - a refusal of a capture that is not listed fails the run, as before;
//   - a refusal of a listed capture with a failure whose text does not
//     contain the listed text fails the run (the story broke again, for a
//     new reason);
//   - a listed capture that this run attempted and the judge PASSED fails the
//     run too: the entry is stale and must be removed, or the list would
//     go on excusing a story that later breaks for a different reason;
//   - a listed capture this run did not attempt (another size or view) is
//     not judged here.
//
// `--self-test` is the decision's positive control: each case above, and the
// list parser's refusals, checked against the expected outcome.

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

/** Parses a known-refusals list; answers Map(captureId -> text). Throws on a
 *  malformed line or a capture listed twice, naming `source` and the line. */
export function parseKnownRefusals(text, source = "known refusals") {
  const known = new Map();
  text.split("\n").forEach((raw, i) => {
    const line = raw.replace(/#.*$/, "").trim();
    if (line.length === 0) return;
    const at = line.indexOf(" :: ");
    const id = at > 0 ? line.slice(0, at).trim() : "";
    const needle = at > 0 ? line.slice(at + 4).trim() : "";
    if (!id || !needle || /\s/.test(id)) {
      throw new Error(`${source}:${i + 1}: expected "<capture id> :: <failure text>", got "${raw.trim()}"`);
    }
    if (known.has(id)) throw new Error(`${source}:${i + 1}: ${id} is listed twice`);
    known.set(id, needle);
  });
  return known;
}

/** Loads and parses the list at `path`. */
export function loadKnownRefusals(path) {
  return parseKnownRefusals(readFileSync(path, "utf8"), path);
}

/** Classifies one run's refusals against `known`.
 *  `refused`: [{captureId, failures: [{category, message}]}];
 *  `attempted`: every capture id the run judged.
 *  Answers {known, unexpected: [{captureId, why}], stale, exitCode}. */
export function classifyRefusals({ refused, attempted, known }) {
  const out = { known: [], unexpected: [], stale: [] };
  const refusedIds = new Set();
  for (const r of refused) {
    refusedIds.add(r.captureId);
    const needle = known.get(r.captureId);
    if (needle === undefined) {
      out.unexpected.push({ captureId: r.captureId, why: "not listed as a known refusal" });
      continue;
    }
    const other = r.failures.find((f) => !`${f.message ?? ""}`.includes(needle));
    if (other) {
      out.unexpected.push({
        captureId: r.captureId,
        why: `listed for "${needle}", but the judge also reports ${other.category}: ${other.message}`,
      });
      continue;
    }
    out.known.push(r.captureId);
  }
  for (const id of attempted) {
    if (known.has(id) && !refusedIds.has(id)) out.stale.push(id);
  }
  out.exitCode = out.unexpected.length > 0 || out.stale.length > 0 ? 1 : 0;
  return out;
}

function selfTest() {
  const list = parseKnownRefusals([
    "# a comment",
    "",
    "story-a-laptop-light :: is none of the pie's grounds   # trailing comment",
    "story-b-laptop-light :: is none of the pie's grounds",
  ].join("\n"), "self-test list");
  const pie = (id) => ({ captureId: id, failures: [{ category: "error", message: `${id}: the warning pie on its fill: is none of the pie's grounds` }] });
  const cases = [
    ["a listed refusal does not fail the run",
      { refused: [pie("story-a-laptop-light")], attempted: ["story-a-laptop-light", "story-c-laptop-light"] },
      { exitCode: 0, known: ["story-a-laptop-light"], unexpected: [], stale: [] }],
    ["an unlisted refusal still fails the run",
      { refused: [pie("story-c-laptop-light")], attempted: ["story-c-laptop-light"] },
      { exitCode: 1, known: [], unexpected: ["story-c-laptop-light"], stale: [] }],
    ["a listed capture refused for another reason fails the run",
      { refused: [{ captureId: "story-a-laptop-light", failures: [{ category: "blank", message: "nothing drawn" }] }],
        attempted: ["story-a-laptop-light"] },
      { exitCode: 1, known: [], unexpected: ["story-a-laptop-light"], stale: [] }],
    ["a listed capture the judge passed is stale and fails the run",
      { refused: [], attempted: ["story-b-laptop-light"] },
      { exitCode: 1, known: [], unexpected: [], stale: ["story-b-laptop-light"] }],
    ["a listed capture the run did not attempt is not judged",
      { refused: [], attempted: ["story-c-laptop-dark"] },
      { exitCode: 0, known: [], unexpected: [], stale: [] }],
  ];
  let ok = true;
  for (const [name, input, want] of cases) {
    const got = classifyRefusals({ ...input, known: list });
    const same = got.exitCode === want.exitCode &&
      JSON.stringify(got.known) === JSON.stringify(want.known) &&
      JSON.stringify(got.unexpected.map((u) => u.captureId)) === JSON.stringify(want.unexpected) &&
      JSON.stringify(got.stale) === JSON.stringify(want.stale);
    console.log(`${same ? "ok  " : "FAIL"} ${name}`);
    ok &&= same;
  }
  for (const [name, text] of [
    ["a line with no ' :: ' is refused", "story-a-laptop-light is none of the pie's grounds"],
    ["a line with no failure text is refused", "story-a-laptop-light :: "],
    ["a capture listed twice is refused", "story-a :: x\nstory-a :: y"],
  ]) {
    let threw = false;
    try { parseKnownRefusals(text, "self-test"); } catch { threw = true; }
    console.log(`${threw ? "ok  " : "FAIL"} ${name}`);
    ok &&= threw;
  }
  console.log(ok ? "self-test passed" : "self-test FAILED");
  return ok ? 0 : 1;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  if (process.argv.includes("--self-test")) process.exit(selfTest());
  const path = process.argv[2];
  if (!path) {
    console.error("usage: known-refusals.mjs <list> | --self-test");
    process.exit(2);
  }
  const known = loadKnownRefusals(path);
  console.log(`${path}: ${known.size} known refusal(s)`);
}
