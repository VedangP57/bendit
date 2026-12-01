#!/usr/bin/env -S bun --env-file=/dev/null
// Test double for the claude binary: records its own launch, then echoes every line it reads
// back to $FAKE_AGENT_OUT as JSON, so a test can assert on what a real terminal sent it. Like
// Claude, it shows an input box, which bendit-flow waits for before it types.
// --env-file=/dev/null: Bun would load the repo's .env itself, hiding what the bendit-flow passed.
import { appendFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { VERSION } from "@bendit-flow/sdk/internal";

// The doctor asks for the installed plugins: bendit-flow matching the binary, and bendit, from this
// repository's own copy, which the doctor's bendit row self-checks.
if (process.argv[2] === "plugin") {
  const bendit = join(import.meta.dir, "..", "..", "..", "..", "..", "..", "bendit");
  console.log(
    JSON.stringify([
      { id: "bendit-flow@bendit", version: VERSION, scope: "user", enabled: true },
      { id: "bendit@bendit", version: "dev", scope: "user", enabled: true, installPath: bendit },
    ]),
  );
  process.exit(0);
}

const out = process.env.FAKE_AGENT_OUT;
if (!out) throw new Error("FAKE_AGENT_OUT is not set");

const record = (data: unknown): void => {
  appendFileSync(out, `${JSON.stringify(data)}\n`);
};

record({
  argv: process.argv.slice(2),
  runId: process.env.BENDIT_FLOW_RUN_ID ?? null,
  cwd: process.cwd(),
  env: process.env,
});

const RULE = "─".repeat(40);
const drawInputBox = (): void => {
  process.stdout.write(`${RULE}\n❯ \n${RULE}\n`);
};

drawInputBox();
createInterface({ input: process.stdin }).on("line", (line) => {
  record({ line });
  drawInputBox();
});
