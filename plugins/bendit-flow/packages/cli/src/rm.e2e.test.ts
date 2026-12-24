import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { StateSchema, type WorkflowRun } from "@bendit-flow/sdk";
import { seedRuns } from "./test-runs.ts";

const CLI = join(import.meta.dir, "index.ts");

const cleanups: Array<() => void> = [];
afterEach(() => {
  for (const cleanup of cleanups.splice(0)) cleanup();
});

// Project demo at a temp git repo with finished run fix-login, whose terminal names a session
// on a tmux socket nobody started, as a run left after its session ended.
const setup = async () => {
  const cwd = realpathSync(mkdtempSync(join(tmpdir(), "bendit-flow-rm-repo-")));
  execFileSync("git", ["init", "-q", "-b", "main"], { cwd });
  const home = mkdtempSync(join(tmpdir(), "bendit-flow-rm-home-"));
  const runDir = join(cwd, ".bendit-flow", "fix-login");
  mkdirSync(runDir, { recursive: true });
  const run: WorkflowRun = {
    id: "r-1a2b3c4d",
    project: "demo",
    workflow: "ok",
    workflowPath: join(cwd, "ok.yaml"),
    inputs: {},
    cwd,
    sessions: [],
    name: "fix-login",
    terminal: "claude-fix-login-3c4d",
    config: null,
    tiers: null,
    createdAt: "2026-01-01T00:00:00.000Z",
  };
  const state = StateSchema.parse({
    schemaVersion: 1,
    lastEventSeq: 0,
    runId: run.id,
    runName: "fix-login",
    runDir,
    version: "1",
    workflow: { name: "ok", path: "artifacts/ok.yaml" },
    input: {},
    scope: null,
    startedAt: "2026-01-01T00:00:00.000Z",
    completedAt: "2026-01-01T00:10:00.000Z",
    status: "completed",
    workspace: {
      type: "mono",
      path: cwd,
      repositories: { r: { path: cwd, git: { branch: "b", baseBranch: "main", startSha: "s" } } },
    },
    nodeRuns: {},
    activeSessions: [],
    tiers: null,
    eventHandlers: {},
    subscribers: {},
  });
  await seedRuns(home, [run], { [run.id]: state });
  const { BENDIT_FLOW_RUN_ID: _session, ...parentEnv } = process.env;
  const env = {
    ...parentEnv,
    BENDIT_FLOW_HOME: home,
    BENDIT_FLOW_TMUX_SOCKET: `bendit-flow-rm-${randomUUID()}`,
  };
  const rm = (...args: string[]) => {
    const target = args.length === 0 ? ["fix-login"] : args;
    const result = spawnSync("bun", [CLI, "rm", ...target], { cwd, encoding: "utf8", env });
    return { code: result.status ?? 1, stdout: result.stdout, stderr: result.stderr };
  };
  cleanups.push(() => {
    spawnSync("bun", [CLI, "server", "stop"], { cwd, env });
    rmSync(home, { recursive: true, force: true });
  });
  return { rm, runDir };
};

describe("bendit-flow rm", () => {
  test('SC620: bendit-flow rm fix-login deletes the finished run through the server and its .bendit-flow folder, and a second bendit-flow rm finds no run named "fix-login"', async () => {
    const { rm, runDir } = await setup();

    const first = rm();
    expect(first.stderr).toBe("");
    expect(first.code).toBe(0);
    expect(first.stdout).toBe("removed r-1a2b3c4d\n");
    expect(existsSync(runDir)).toBe(false);

    const second = rm();
    expect(second.code).toBe(1);
    expect(second.stderr).toContain('no run named "fix-login"');
    expect(second.stderr).toContain("--run-id");
  }, 40_000);

  test("bendit-flow rm takes a run id as its argument or through --run-id, from any folder's view", async () => {
    const { rm, runDir } = await setup();

    const unknown = rm("r-00000000");
    expect(unknown.code).toBe(1);
    expect(unknown.stderr).toContain("no run with id r-00000000");

    const byId = rm("r-1a2b3c4d");
    expect(byId.stderr).toBe("");
    expect(byId.stdout).toBe("removed r-1a2b3c4d\n");
    expect(existsSync(runDir)).toBe(false);

    expect(rm("--run-id", "r-1a2b3c4d").stderr).toContain("no run with id r-1a2b3c4d");
  }, 40_000);
});
