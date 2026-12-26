#!/usr/bin/env node
// Thin host entry for the local console on Windows/Kiri and macOS (Docker
// Desktop/OrbStack/Colima). See README.md in this directory, docs/kiri-local.md
// and docs/local-first.md for the environments it targets.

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
