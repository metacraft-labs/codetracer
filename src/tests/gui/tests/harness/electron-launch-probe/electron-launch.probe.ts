/** One launch through the helper, of the stand-in that electron-launch-arguments.spec.ts wrote. */
import * as path from "node:path";
import { test } from "@playwright/test";
import { launchElectronApp } from "../../../lib/electron-launch";

const out = process.env.CT_ELECTRON_LAUNCH_PROBE_OUT;
if (!out) throw new Error("CT_ELECTRON_LAUNCH_PROBE_OUT is required");

test("launch of the stand-in", async () => {
  await launchElectronApp({
    executablePath: path.join(out, "ct"),
    cwd: out,
    args: ["edit", "a folder"],
    env: {
      PATH: process.env.PATH ?? "",
      RECORDED_ARGUMENTS: path.join(out, "arguments"),
    },
  });
});
