#!/usr/bin/env node
// Thin Windows host entry for the Kiri local console. See README.md in this
// directory and docs/kiri-local.md for the environment it targets.

import os from "node:os";
import { runCli } from "./lib/cli.mjs";

try {
  const code = await runCli(process.argv.slice(2), {
    env: process.env,
    homedir: os.homedir(),
  });
  process.exitCode = code;
} catch (error) {
  // runCli handles expected errors; this is the last line of defence for a bug.
  process.stderr.write(`limes-launcher: ${error?.stack ?? error}\n`);
  process.exitCode = 2;
}
