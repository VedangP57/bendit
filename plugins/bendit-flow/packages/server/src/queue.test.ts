import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loadStartEnv, summarize } from "@bendit-flow/core";
import type { IStorage, ITerminalHost, LaunchOptions, State, WorkflowRun } from "@bendit-flow/sdk";
import { createGit, noopLogger } from "@bendit-flow/sdk";
import { memorySessionStore, memoryStorage } from "@bendit-flow/sdk/internal";
import { Hono } from "hono";
import { createApi } from "./app.ts";
import { createBenditFlowClient } from "./client.ts";
import { EMPTY_BOX, fakeHost, fakePane, fakeProvider, seedRun, seedState } from "./fake-host.ts";
import { runQueue } from "./run.ts";
import type { CheckCheckout } from "./server.ts";

// A git checkout holding ok.yaml, registered as project demo, and an API over it whose agent
// launches are recorded, never run. host: every run's tmux session is alive unless a test says not.
const setup = async (alive = true) => {
  const cwd = realpathSync(mkdtempSync(join(tmpdir(), "bendit-flow-queue-")));
  execFileSync("git", ["init", "-q"], { cwd });
  writeFileSync(
    join(cwd, "ok.yaml"),
    JSON.stringify({
      name: "ok",
      inputs: { prompt: { type: "string", required: false } },
      nodes: [{ id: "a", type: "exec", runtime: "sh", script: "true", input: null }],
    }),
  );
  const storage = memoryStorage();
  const added = await storage.projects.add("demo", {
    path: cwd,
    addedBy: { channel: "api" },
    addedAt: "2026-01-01T00:00:00.000Z",
  });
  if (!added.ok) throw new Error(added.error);
  const launches: LaunchOptions[] = [];
  const checkCheckout: CheckCheckout = async ({ cwd: at, config, plan }) => ({
    env: await loadStartEnv(config ?? null, at, plan ?? { env: {}, agent: "claude" }),
    report: summarize([]),
  });
  const host: { current: ITerminalHost } = { current: fakeHost(EMPTY_BOX, alive).host };
  const deps = {
    providerFor: (agent: "claude" | "codex") =>
      fakeProvider(agent, async (options) => {
        launches.push(options);
        return {
          ok: true,
          value: { terminalName: `s${launches.length}`, terminal: fakePane("s") },
        };
      }),
    get host() {
      return host.current;
    },
    log: noopLogger,
    home: mkdtempSync(join(tmpdir(), "bendit-flow-queue-home-")),
    storage,
    sessions: memorySessionStore(),
    publicOrigin: "http://localhost:1",
    pid: 1,
    version: "0.0.0-test",
    startedAt: 0,
    stopping: new AbortController().signal,
    git: createGit(),
    checkCheckout,
    now: () => new Date(),
  };
  const api = new Hono().route("/api", createApi(deps));
  const client = createBenditFlowClient({
    url: "http://bendit-flow.internal",
    send: async (input, init) => api.request(input, init),
  });
  const run = (prompt: string, extra: Readonly<{ after: string; name?: string }>) =>
    client.queue({ project: "demo", workflow: join(cwd, "ok.yaml"), inputs: { prompt }, ...extra });
  const tick = () => runQueue(deps);
  const statuses = async () => {
    const listed = await client.runs({ all: "true" });
    if (!listed.ok) throw new Error(JSON.stringify(listed.error));
    return Object.fromEntries(
      listed.value.runs.map((r) => [r.id, { status: r.status, queued: r.queued }]),
    );
  };
  return { cwd, storage, deps, host, client, launches, run, tick, statuses };
};

// Run ID in project demo at CWD, named NAME, whose state says STATUS; its session is s-ID.
const putRun = async (
  storage: IStorage,
  cwd: string,
  id: string,
  name: string,
  status: State["status"],
) => {
  await storage.runs.removeRun(id);
  const run: WorkflowRun = {
    id,
    project: "demo",
    workflow: "ok",
    workflowPath: join(cwd, "ok.yaml"),
    inputs: {},
    cwd,
    sessions: [],
    name,
    terminal: `s-${id}`,
    config: null,
    tiers: null,
    createdAt: new Date().toISOString(),
  };
  const state = {
    ...seedState(join(cwd, ".bendit-flow", name), {}),
    runId: id,
    runName: name,
    status,
  };
  await seedRun(storage, run, state);
};

const queuedId = (
  reply: Readonly<
    { ok: true; value: Readonly<{ run: Readonly<{ id: string }> }> } | { ok: false; error: unknown }
  >,
) => {
  if (!reply.ok) throw new Error(JSON.stringify(reply.error));
  return reply.value.run.id;
};

describe("a run started --after another", () => {
  test("is recorded as queued and launches nothing; it starts, under its own id, only once the run it waits on completes", async () => {
    const { cwd, storage, launches, run, tick, statuses } = await setup();
    await putRun(storage, cwd, "r-0000000a", "first", "running");

    const reply = await run("second", { after: "r-0000000a" });
    const id = queuedId(reply);
    expect(id).toMatch(/^r-[0-9a-f]{8}$/);
    expect(launches).toEqual([]);
    expect((await statuses())[id]).toEqual({
      status: "queued",
      queued: { after: "r-0000000a", reason: null },
    });

    await tick();
    expect(launches).toEqual([]);

    await putRun(storage, cwd, "r-0000000a", "first", "completed");
    await tick();
    expect(launches).toHaveLength(1);
    expect(String(launches[0]?.prompt)).toContain('"prompt":"second"');
    expect((await statuses())[id]).toEqual({ status: "starting", queued: null });

    await tick();
    expect(launches).toHaveLength(1);
  });

  test.each([
    ["failed", "r-0000000a failed"],
    ["cancelled", "r-0000000a was cancelled"],
  ] as const)("does not start when the run it waits on %s, and says why", async (status, why) => {
    const { cwd, storage, launches, run, tick, statuses } = await setup();
    await putRun(storage, cwd, "r-0000000a", "first", "running");
    const id = queuedId(await run("second", { after: "r-0000000a" }));

    await putRun(storage, cwd, "r-0000000a", "first", status);
    await tick();
    await tick();
    expect(launches).toEqual([]);
    expect((await statuses())[id]).toEqual({
      status: "not-started",
      queued: { after: "r-0000000a", reason: `${why}, so this run did not start` },
    });
  });

  test("waits, saying so, while the run it waits on has lost its session; it starts if that run is resumed and completes", async () => {
    const { cwd, storage, host, launches, run, tick, statuses } = await setup();
    await putRun(storage, cwd, "r-0000000a", "first", "running");
    const id = queuedId(await run("second", { after: "r-0000000a" }));

    host.current = fakeHost("", false).host;
    await tick();
    expect(launches).toEqual([]);
    expect((await statuses())[id]?.queued?.reason).toBe(
      "r-0000000a's agent session is gone; resume it, or remove this run with rm",
    );

    host.current = fakeHost(EMPTY_BOX, true).host;
    await putRun(storage, cwd, "r-0000000a", "first", "completed");
    await tick();
    expect(launches).toHaveLength(1);
  });

  test("several runs may wait on one, and a chain A → B → C starts one link at a time; a failed link stops the rest of its chain", async () => {
    const { cwd, storage, launches, run, tick, statuses } = await setup();
    await putRun(storage, cwd, "r-0000000a", "first", "running");
    const b = queuedId(await run("b", { after: "r-0000000a" }));
    const c = queuedId(await run("c", { after: b }));
    const d = queuedId(await run("d", { after: "r-0000000a" }));

    await putRun(storage, cwd, "r-0000000a", "first", "completed");
    await tick();
    expect(launches.map((l) => String(l.prompt).match(/"prompt":"(\w)"/)?.[1])).toEqual(["b", "d"]);
    expect((await statuses())[c]?.status).toBe("queued");

    await putRun(storage, cwd, b, "b-run", "completed");
    await tick();
    expect(launches).toHaveLength(3);

    // A second chain whose first link fails: neither later link starts.
    await putRun(storage, cwd, "r-0000000f", "other", "running");
    const x = queuedId(await run("x", { after: "r-0000000f" }));
    const y = queuedId(await run("y", { after: x }));
    await putRun(storage, cwd, "r-0000000f", "other", "failed");
    await tick();
    await tick();
    expect(launches).toHaveLength(3);
    const listed = await statuses();
    expect(listed[x]?.status).toBe("not-started");
    expect(listed[y]).toEqual({
      status: "not-started",
      queued: {
        after: x,
        reason: `${x} did not start (r-0000000f failed), so this run did not start`,
      },
    });
    expect(listed[d]?.status).toBe("starting");
  });

  test("--after takes a run's name, or a queued run's name, in the project; an unknown one is refused and nothing is queued", async () => {
    const { cwd, storage, run, statuses } = await setup();
    await putRun(storage, cwd, "r-0000000a", "first", "running");
    const byName = queuedId(await run("second", { after: "first", name: "second" }));
    expect((await statuses())[byName]?.queued?.after).toBe("r-0000000a");
    const third = queuedId(await run("third", { after: "second" }));
    expect((await statuses())[third]?.queued?.after).toBe(byName);

    const unknown = await run("x", { after: "nope" });
    expect(unknown.ok).toBe(false);
    expect(!unknown.ok && unknown.error.message).toContain('no run named "nope"');
    expect(Object.keys(await statuses())).toHaveLength(3);
  });

  test("--after takes the name a run was started with, before its session has named it", async () => {
    const { client, cwd, deps, run, statuses } = await setup();
    const lead = await client.run({
      project: "demo",
      workflow: join(cwd, "ok.yaml"),
      inputs: { prompt: "lead" },
      name: "lead",
    });
    if (!lead.ok) throw new Error(JSON.stringify(lead.error));
    // on disk, since a dev CLI restarts the server before the next command
    expect(JSON.parse(readFileSync(join(deps.home, "started-as.json"), "utf8"))).toEqual({
      [lead.value.run.id]: "lead",
    });
    const next = queuedId(await run("next", { after: "lead" }));
    expect((await statuses())[next]?.queued?.after).toBe(lead.value.run.id);
  });

  test("bendit-flow rm removes a queued run, which then never starts; the queue survives in the home", async () => {
    const { cwd, storage, deps, client, launches, run, tick, statuses } = await setup();
    await putRun(storage, cwd, "r-0000000a", "first", "running");
    const kept = queuedId(await run("kept", { after: "r-0000000a" }));
    const dropped = queuedId(await run("dropped", { after: "r-0000000a" }));
    const saved = join(deps.home, "queue.json");
    expect(existsSync(saved)).toBe(true);
    expect(readFileSync(saved, "utf8")).toContain(kept);

    const removed = await client.removeRun(dropped);
    expect(removed.ok && removed.value).toEqual({ removed: dropped });
    expect(Object.keys(await statuses())).not.toContain(dropped);

    await putRun(storage, cwd, "r-0000000a", "first", "completed");
    await tick();
    expect(launches).toHaveLength(1);
    expect(String(launches[0]?.prompt)).toContain('"prompt":"kept"');
  });
});
