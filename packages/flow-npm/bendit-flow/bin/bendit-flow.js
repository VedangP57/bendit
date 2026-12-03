#!/usr/bin/env node
// npm's bin for bendit-flow: runs the binary from this platform's package.
const { spawnSync } = require("node:child_process");

const pkg = `bendit-flow-${process.platform}-${process.arch}`;

let binary;
try {
  binary = require.resolve(`${pkg}/bin/bendit-flow`);
} catch {
  console.error(
    `bendit-flow: ${pkg} is not installed. bendit-flow runs on macOS and Linux, arm64 and x64; ` +
      "reinstall without --no-optional: npm i -g bendit-flow",
  );
  process.exit(1);
}

const result = spawnSync(binary, process.argv.slice(2), { stdio: "inherit" });
if (result.error) throw result.error;
// A binary killed by a signal dies the same way here, so the shell sees the same exit.
if (result.signal) process.kill(process.pid, result.signal);
process.exit(result.status ?? 1);
