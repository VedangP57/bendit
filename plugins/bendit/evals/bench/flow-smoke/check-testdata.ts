// Two offline checks of the smoke's inputs, against bendit-flow's own code.
// 1. Holds the smoke grader's recorded-shape inputs (testdata/state.json and testdata/events.json)
// to bendit-flow's own schemas, so the grader is tested against the shapes bendit-flow really
// prints: StateSchema for `bendit-flow orchestrate get`, and, for each event of
// `bendit-flow orchestrate events`, the same check buildEvent runs before a store appends it.
// 2. Compiles the workflow run.sh writes (grade_smoke.py cut-workflow of the shipped quick.yaml)
// with bendit-flow's own compiler and its shipped stages, so the smoke cannot start on a
// workflow bendit-flow would refuse. Reads files and runs python3 for the cut; starts nothing else.
//
//   cd plugins/bendit-flow && scripts/test-env.sh bun ../bendit/evals/bench/flow-smoke/check-testdata.ts
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { StateSchema } from "../../../../bendit-flow/packages/sdk/src/contracts.ts";
import { buildEvent } from "../../../../bendit-flow/packages/sdk/src/events.ts";

const flowRoot = join(import.meta.dir, "../../../../bendit-flow");
process.env.BENDIT_FLOW_SKILLS_DIR = join(flowRoot, "skills");
const { compileWorkflow } = await import(join(flowRoot, "packages/core/src/workflow/compile.ts"));

const here = import.meta.dir;
const filled = (name: string): unknown =>
  JSON.parse(
    readFileSync(join(here, "testdata", name), "utf8")
      .replaceAll("{{WORKTREE}}", "/x/repo/.worktrees/feat-slugify")
      .replaceAll("{{REPO}}", "/x/repo"),
  );

const problems: string[] = [];
const state = StateSchema.safeParse(filled("state.json"));
if (!state.success) problems.push(`state.json: ${state.error.message}`);

const events = filled("events.json");
if (!Array.isArray(events)) problems.push("events.json is not a list");
let checked = 0;
for (const event of Array.isArray(events) ? events : []) {
  const { schemaVersion: _v, seq, runId, ts: _ts, ...draft } = event;
  const built = buildEvent(runId, draft, seq);
  if (built.ok) checked += 1;
  else problems.push(`events.json seq ${seq}: ${built.error}`);
}

const cut = Bun.spawnSync([
  "python3",
  "-I",
  "-B",
  join(here, "grade_smoke.py"),
  "cut-workflow",
  join(flowRoot, "workflows/quick.yaml"),
]);
let compiled = "not compiled";
if (cut.exitCode !== 0) problems.push(`cut-workflow failed: ${cut.stderr.toString()}`);
else {
  const dir = mkdtempSync(join(tmpdir(), "flow-smoke-cut-"));
  try {
    writeFileSync(join(dir, "quick-no-pr.yaml"), cut.stdout);
    const plan = await compileWorkflow(join(dir, "quick-no-pr.yaml"), { cwd: dir });
    const ids = plan.nodes.map((node: { id: string }) => node.id).join(" ");
    compiled = `compiles; its nodes: ${ids}`;
    if (ids !== "ticket-fetcher create-workspace implement review-loop commit")
      problems.push(`the cut workflow compiles to other nodes: ${ids}`);
  } catch (error) {
    problems.push(
      `the cut workflow does not compile: ${error instanceof Error ? error.message : String(error)}`,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

for (const problem of problems) console.log(`MISMATCH ${problem}`);
console.log(
  `testdata: state ${state.success ? "matches StateSchema" : "does NOT match StateSchema"}; ${checked} of ${Array.isArray(events) ? events.length : 0} events pass buildEvent's checks; the cut quick workflow ${compiled}`,
);
process.exit(problems.length === 0 ? 0 : 1);
