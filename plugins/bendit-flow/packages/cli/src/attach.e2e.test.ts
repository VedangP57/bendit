import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { type State, StateSchema, type WorkflowRun } from "@bendit-flow/sdk";
import { seedRuns } from "./test-runs.ts";

const CLI = join(import.meta.dir, "index.ts");

const makeRepo = (): string => {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), "bendit-flow-attach-repo-")));
  execFileSync("git", ["init", "-q", "-b", "main"], { cwd: dir });
  return dir;
};

const runFolder = (cwd: string, name: string): void => {
  mkdirSync(join(cwd, ".bendit-flow", name), { recursive: true });
};

// A valid state for the run named fix-login, at the given status.
const stateFor = (cwd: string, status: "running" | "completed"): State => {
  const runDir = join(cwd, ".bendit-flow", "fix-login");
  return StateSchema.parse({
    schemaVersion: 1,
    lastEventSeq: 0,
    runId: "r-1a2b3c4d",
    runName: "fix-login",
    runDir,
    version: "1",
    workflow: { name: "ok", path: "artifacts/ok.yaml" },
    input: {},
    scope: null,
    startedAt: "2026-01-01T00:00:00.000Z",
    completedAt: null,
    status,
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
};

const TMUX = ["-L", "attach-test"];

// The run's terminal, alive on the test's own tmux socket.
const startSession = (name: string): void => {
  execFileSync("tmux", [...TMUX, "new-session", "-d", "-s", name]);
};

const run = (id: string, name: string, cwd: string, terminal: string | null): WorkflowRun => ({
  id,
  project: "repo",
  workflow: "ok",
  workflowPath: join(cwd, "ok.yaml"),
  inputs: {},
  cwd,
  sessions: [],
  name,
  terminal,
  config: null,
  tiers: null,
  createdAt: new Date().toISOString(),
});

const attach = (cwd: string, home: string, ...args: string[]) => {
  const result = spawnSync("bun", [CLI, "attach", "--print", ...args], {
    cwd,
    encoding: "utf8",
    env: { ...process.env, BENDIT_FLOW_HOME: home, BENDIT_FLOW_TMUX_SOCKET: "attach-test" },
  });
  return { code: result.status ?? 1, stdout: result.stdout.trim(), stderr: result.stderr.trim() };
};

describe("bendit-flow attach", () => {
  afterEach(() => {
    spawnSync("tmux", [...TMUX, "kill-server"]);
  });

  test("SC7: finds a run by name, and refuses unknown names and runs without a terminal", async () => {
    const cwd = makeRepo();
    const home = mkdtempSync(join(tmpdir(), "bendit-flow-attach-home-"));
    writeFileSync(join(home, ".keep"), "");
    await seedRuns(home, [
      run("r-1a2b3c4d", "fix-login", cwd, "claude-fix-login-3c4d"),
      run("r-5e6f7a8b", "pending", cwd, null),
    ]);
    runFolder(cwd, "fix-login");
    runFolder(cwd, "pending");
    startSession("claude-fix-login-3c4d");

    const found = attach(cwd, home, "fix-login");
    expect(found.code).toBe(0);
    expect(found.stdout).toEndWith("attach-session -t =claude-fix-login-3c4d:");

    const unknown = attach(cwd, home, "nope");
    expect(unknown.code).toBe(1);
    expect(unknown.stderr).toContain("nope");

    const noTerminal = attach(cwd, home, "pending");
    expect(noTerminal.code).toBe(1);
    expect(noTerminal.stderr).toContain("no terminal yet");
  }, 40_000);

  test("takes a run id through --run-id or as the argument, hints --run-id for an unknown name, and refuses a name and --run-id that disagree", async () => {
    const cwd = makeRepo();
    const home = mkdtempSync(join(tmpdir(), "bendit-flow-attach-home-"));
    await seedRuns(home, [run("r-1a2b3c4d", "fix-login", cwd, "claude-fix-login-3c4d")]);
    runFolder(cwd, "fix-login");
    startSession("claude-fix-login-3c4d");

    const byId = attach(cwd, home, "--run-id", "r-1a2b3c4d");
    expect(byId.code).toBe(0);
    expect(byId.stdout).toEndWith("attach-session -t =claude-fix-login-3c4d:");

    const idAsName = attach(cwd, home, "r-1a2b3c4d");
    expect(idAsName.code).toBe(0);
    expect(idAsName.stdout).toEndWith("attach-session -t =claude-fix-login-3c4d:");

    const unknownName = attach(cwd, home, "nope");
    expect(unknownName.code).toBe(1);
    expect(unknownName.stderr).toContain('no run named "nope"');
    expect(unknownName.stderr).toContain("--run-id");

    const unknownId = attach(cwd, home, "--run-id", "r-00000000");
    expect(unknownId.code).toBe(1);
    expect(unknownId.stderr).toContain("r-00000000");

    expect(attach(cwd, home).code).toBe(1);
    const mismatched = attach(cwd, home, "other-run", "--run-id", "r-1a2b3c4d");
    expect(mismatched.code).toBe(1);
    expect(mismatched.stderr).toContain("name different runs");
  }, 40_000);

  test.each([
    ["completed", "Run fix-login completed. Resume it with: bendit-flow resume fix-login"],
    [
      "running",
      "Run fix-login has no running session. Resume it with: bendit-flow resume fix-login",
    ],
  ] as const)(
    "SC815: attaching to a %s run whose tmux session is gone exits 1 saying %s",
    async (status, message) => {
      const cwd = makeRepo();
      const home = mkdtempSync(join(tmpdir(), "bendit-flow-attach-home-"));
      runFolder(cwd, "fix-login");
      await seedRuns(home, [run("r-1a2b3c4d", "fix-login", cwd, "claude-fix-login-3c4d")], {
        "r-1a2b3c4d": stateFor(cwd, status),
      });

      const gone = attach(cwd, home, "fix-login");

      expect(gone.code).toBe(1);
      expect(gone.stderr).toContain(message);
    },
    40_000,
  );
});

// The owner ran `bendit-flow-dev attach --run-id` in a real terminal and it returned. A terminal
// is a tmux pane here, on a socket of the test's own: the CLI runs in it, and the run's session,
// on the test's run socket, must show it as an attached client.
describe("bendit-flow attach in a terminal", () => {
  const outer = ["-L", `attach-outer-${process.pid}`];
  afterEach(() => {
    spawnSync("tmux", [...outer, "kill-server"]);
    spawnSync("tmux", [...TMUX, "kill-server"]);
  });

  const clientsOf = (session: string): string =>
    spawnSync("tmux", [...TMUX, "list-clients", "-t", `=${session}`], { encoding: "utf8" }).stdout;

  test("attach --run-id attaches the terminal to the run's session, and attach without a terminal says it needs one", async () => {
    const cwd = makeRepo();
    const home = mkdtempSync(join(tmpdir(), "bendit-flow-attach-home-"));
    await seedRuns(home, [run("r-1a2b3c4d", "fix-login", cwd, "claude-fix-login-3c4d")]);
    runFolder(cwd, "fix-login");
    startSession("claude-fix-login-3c4d");

    const command = ["env", `BENDIT_FLOW_HOME=${home}`, "BENDIT_FLOW_TMUX_SOCKET=attach-test"];
    execFileSync("tmux", [
      ...outer,
      "new-session",
      "-d",
      "-x",
      "100",
      "-y",
      "30",
      "-c",
      cwd,
      "--",
      ...command,
      process.execPath,
      CLI,
      "attach",
      "--run-id",
      "r-1a2b3c4d",
    ]);
    let clients = "";
    for (let tries = 0; tries < 100 && clients === ""; tries += 1) {
      await Bun.sleep(100);
      clients = clientsOf("claude-fix-login-3c4d");
    }
    expect(clients).toContain("claude-fix-login-3c4d");

    // No terminal (a script, a pipe): a plain refusal that says why, not tmux's own error.
    const piped = spawnSync("bun", [CLI, "attach", "--run-id", "r-1a2b3c4d"], {
      cwd,
      encoding: "utf8",
      env: { ...process.env, BENDIT_FLOW_HOME: home, BENDIT_FLOW_TMUX_SOCKET: "attach-test" },
    });
    expect(piped.status).toBe(1);
    expect(piped.stderr).toContain("attach needs a terminal");
    expect(piped.stderr).toContain("--print");
  }, 40_000);
});
