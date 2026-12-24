// The with/without measurement of one bendit-flow gate: the QA stage's verdict check. Each fixture
// QA done in cases.json goes through two arms, and one JSON line per (case, arm) goes to stdout:
//
//   with-gate     the real done path: a one-node run of the shipped qa stage (skills/qa) is started
//                 in bendit-flow's memory storage and the done is handed to core's finishStep,
//                 which reads the output, checks it against qa.output.v1 and the artifacts, and runs
//                 the stage's verifiers (design-coverage, report-shape). Accepted means the step
//                 completed; rejected means finishStep refused the done with the issues it names.
//   without-gate  trusts the claimed verdict: every done is accepted as it stands.
//
// No model is called and nothing is started but git (for the run's scratch repo). It refuses to
// run outside scripts/test-env.sh, and gives bendit-flow a temp home, so the person's bendit-flow
// database, keychain and git config are out of reach. Paths in the issues are made relative.
//
//   cd plugins/bendit-flow && scripts/test-env.sh bun ../bendit/evals/bench/flow-qa-gate/measure.ts \
//     > ../bendit/evals/bench/results/2026-12-02-flow-qa-gate/gate-outcomes.jsonl
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

const flowRoot = realpathSync(join(import.meta.dir, "../../../../bendit-flow"));
const fakes = join(flowRoot, "scripts", "fake-keychain");

// The credential tools must be test-env's fakes, and git must read no system or person's config.
const refusals = ["security", "secret-tool", "gh"].flatMap((tool) => {
  const found = Bun.which(tool);
  return found !== null && realpathSync(found) === join(fakes, tool) ? [] : [`${tool} is ${found}`];
});
if (process.env.GIT_CONFIG_NOSYSTEM !== "1") refusals.push("GIT_CONFIG_NOSYSTEM is not 1");
if (refusals.length > 0) {
  console.error(`measure.ts: run it through scripts/test-env.sh (${refusals.join("; ")})`);
  process.exit(2);
}
const scratch = realpathSync(mkdtempSync(join(tmpdir(), "flow-qa-gate-")));
process.env.HOME = join(scratch, "home");
process.env.BENDIT_FLOW_HOME = join(scratch, "bendit-flow-home");
process.env.TMPDIR = scratch;
mkdirSync(process.env.HOME, { recursive: true });

const sdk = await import(join(flowRoot, "packages/sdk/src/index.ts"));
const { memoryStorage } = await import(join(flowRoot, "packages/sdk/src/internal.ts"));
const { agentAdapters } = await import(join(flowRoot, "packages/core/src/agents/index.ts"));
const { finishStep, initializeRun, nextStep } = await import(
  join(flowRoot, "packages/core/src/runs.ts")
);

type Case = {
  id: string;
  output: unknown;
  report: unknown;
  registered: boolean;
};
// The fixture set: cases.json unless a path is given (cases-17.json is the set of the first two runs).
const casesFile = process.argv[2] ?? join(import.meta.dir, "cases.json");
const doc = JSON.parse(readFileSync(casesFile, "utf8"));
const reportPath: string = doc.report_path;
const qaStage = join(flowRoot, "skills", "qa");

let made = 0;
const newRepo = (): string => {
  made += 1;
  const cwd = join(scratch, `repo-${made}`);
  mkdirSync(cwd);
  const git = (...args: string[]) => execFileSync("git", args, { cwd, stdio: "ignore" });
  git("init", "-q", "-b", "main");
  git("commit", "-q", "--allow-empty", "-m", "init");
  return cwd;
};

// A one-node run of the shipped qa stage, started as a session would start it.
const startQaRun = async () => {
  const cwd = newRepo();
  const workflowPath = join(cwd, "workflow.yaml");
  writeFileSync(
    workflowPath,
    `name: qa-gate\nnodes:\n  - { id: qa, type: agent, stage: ${JSON.stringify(qaStage)}, input: {} }\n`,
  );
  const config = join(cwd, "orchestrate.config.json");
  writeFileSync(config, '{ "version": 2 }\n');
  const storage = memoryStorage();
  const now = new Date().toISOString();
  await storage.projects.add("repo", { path: cwd, addedBy: { channel: "cli" }, addedAt: now });
  await storage.runs.addRun({
    id: "r-1",
    project: "repo",
    workflow: "qa-gate",
    workflowPath,
    inputs: {},
    cwd,
    sessions: [],
    name: null,
    terminal: null,
    config,
    tiers: null,
    createdAt: now,
  });
  const init = await initializeRun({
    storage,
    runId: "r-1",
    name: "qa-gate",
    git: sdk.createGit(),
    log: sdk.noopLogger,
    modelSwitchAgents: new Set(),
  });
  if (!init.ok) throw new Error(`initializeRun: ${init.error}`);
  const run = { id: "r-1", cwd, name: "qa-gate", storage };
  const reply = await nextStep(storage, run, agentAdapters);
  const step = reply.ok && reply.value.kind === "steps" ? reply.value.steps[0] : undefined;
  if (step === undefined) throw new Error(`nextStep: ${JSON.stringify(reply)}`);
  return {
    run,
    nodeRunId: step.nodeRunId as string,
    runDir: sdk.runDirOf(cwd, "qa-gate") as string,
  };
};

const relative = (text: string, runDir: string): string =>
  text.replaceAll(runDir, "<run>").replaceAll(scratch, "<tmp>");

const withGate = async (c: Case) => {
  const { run, nodeRunId, runDir } = await startQaRun();
  const file = join(runDir, reportPath);
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(
    file,
    `<html><body><script type="application/json" id="report-data">${JSON.stringify(c.report)}</script></body></html>\n`,
  );
  const artifacts = c.registered
    ? [{ type: "proof-report", name: "proof-report", path: reportPath }]
    : [];
  const output = typeof c.output === "string" ? c.output : JSON.stringify(c.output);
  const done = await finishStep(
    run.storage,
    run,
    nodeRunId,
    { output, summary: "QA ended." },
    artifacts,
  );
  if (done.ok) {
    const status = done.value.status;
    return { accepted: status === "completed", step_status: status, issues: [] };
  }
  const error = done.error;
  if (error.kind !== "validation") {
    return {
      accepted: false,
      step_status: `error:${error.kind}`,
      issues: [relative(error.message, runDir)],
    };
  }
  const issues = (error.issues as Record<string, unknown>[]).map((issue) => {
    const kind = String(issue.kind);
    if (kind === "verifier") {
      const findings = (issue.findings as { message: string }[]).map((f) =>
        relative(f.message, runDir),
      );
      return { kind, verifier: issue.verifier, findings };
    }
    if (kind === "verifier-error")
      return { kind, verifier: issue.verifier, message: relative(String(issue.message), runDir) };
    return {
      kind,
      ...(issue.path === undefined ? {} : { path: issue.path }),
      message: relative(String(issue.message), runDir),
    };
  });
  return { accepted: false, step_status: "rejected", issues };
};

// Trusting the claim: the done stands as handed in.
const withoutGate = (_c: Case) => ({ accepted: true, step_status: "completed", issues: [] });

const flowVersion = JSON.parse(
  readFileSync(join(flowRoot, ".claude-plugin", "plugin.json"), "utf8"),
).version;
// The commit of the code measured, "-dirty" when plugins/bendit-flow has uncommitted changes.
const gitOut = (...args: string[]) =>
  execFileSync("git", args, { cwd: flowRoot, encoding: "utf8" }).trim();
const flowCommit =
  gitOut("rev-parse", "--short", "HEAD") +
  (gitOut("status", "--porcelain", "--", ".") === "" ? "" : "-dirty");
try {
  for (const c of doc.cases as Case[]) {
    for (const [arm, outcome] of [
      ["with-gate", await withGate(c)],
      ["without-gate", withoutGate(c)],
    ] as const) {
      console.log(
        JSON.stringify({
          case: c.id,
          arm,
          bendit_flow_version: flowVersion,
          bendit_flow_commit: flowCommit,
          ...outcome,
        }),
      );
    }
  }
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
