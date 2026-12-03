import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loadStartEnv, PluginPathError, summarize } from "@bendit-flow/core";
import type { IStorage, ITerminalHost, LaunchOptions, State, WorkflowRun } from "@bendit-flow/sdk";
import { createGit, noopLogger } from "@bendit-flow/sdk";
import { memorySessionStore, memoryStorage } from "@bendit-flow/sdk/internal";
import { Hono } from "hono";
import { createApi } from "./app.ts";
import { createBenditFlowClient } from "./client.ts";
import { EMPTY_BOX, fakeHost, fakePane, fakeProvider, seedRun, seedState } from "./fake-host.ts";
import { QUEUE_GRACE_MS } from "./queue.ts";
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
  // the queue loop's clock; the run list's reasons read the real one
  const clock = { ms: Date.now() };
  // set to make the agent launch throw, as a refused dev plugin path does
  const launchThrows: { current: Error | null } = { current: null };
  const deps = {
    providerFor: (agent: "claude" | "codex") =>
      fakeProvider(agent, async (options) => {
        if (launchThrows.current !== null) throw launchThrows.current;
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
    now: () => new Date(clock.ms),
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
  return { cwd, storage, deps, host, clock, client, launches, launchThrows, run, tick, statuses };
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

// Run ID as `bendit-flow run` registers it before init: no name, TERMINAL, created at CREATEDAT.
const putUnnamed = async (
  storage: IStorage,
  cwd: string,
  id: string,
  terminal: string | null,
  createdAt: number,
) => {
  await seedRun(storage, {
    id,
    project: "demo",
    workflow: "ok",
    workflowPath: join(cwd, "ok.yaml"),
    inputs: {},
    cwd,
    sessions: [],
    name: null,
    terminal,
    config: null,
    tiers: null,
    createdAt: new Date(createdAt).toISOString(),
  });
};

// A host whose every session answers has-session with the next of ANSWERS, then alive.
const answering = (answers: boolean[]): ITerminalHost => {
  const base = fakeHost(EMPTY_BOX).host;
  return {
    ...base,
    find: (name) => ({ ...base.find(name), isAlive: async () => answers.shift() ?? true }),
  };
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

describe("the queue when the run it waits on is in doubt", () => {
  const MIN = 60_000;

  test("one has-session that fails (a tmux timeout under load) does not drop the run or its lane", async () => {
    const { cwd, storage, host, launches, run, tick, statuses } = await setup();
    await putUnnamed(storage, cwd, "r-0000000a", "s-a", Date.now());
    const id = queuedId(await run("second", { after: "r-0000000a" }));
    host.current = answering([false]);

    await tick();
    await tick();
    expect(launches).toEqual([]);
    expect((await statuses())[id]?.status).toBe("queued");
  });

  test("an unnamed run whose session stays gone drops the queued run only once seen gone 3 times over at least 60 s", async () => {
    const { cwd, storage, host, clock, run, tick, statuses } = await setup();
    await putUnnamed(storage, cwd, "r-0000000a", "s-a", Date.now());
    const id = queuedId(await run("second", { after: "r-0000000a" }));
    host.current = fakeHost("", false).host;

    await tick();
    clock.ms += 30_000;
    await tick();
    clock.ms += 1_000;
    await tick();
    expect((await statuses())[id]).toEqual({
      status: "queued",
      queued: {
        after: "r-0000000a",
        reason: "waiting on r-0000000a, whose agent session does not answer",
      },
    });
    clock.ms += 30_000;
    await tick();
    expect((await statuses())[id]).toEqual({
      status: "not-started",
      queued: {
        after: "r-0000000a",
        reason: "r-0000000a's agent session ended before it started, so this run did not start",
      },
    });
  });

  test("a run with no state shows why, and after the grace period the queued run is not started", async () => {
    const { cwd, storage, clock, run, tick, statuses, launches } = await setup();
    // named, as init leaves it, but its state is gone
    await seedRun(storage, {
      id: "r-0000000a",
      project: "demo",
      workflow: "ok",
      workflowPath: join(cwd, "ok.yaml"),
      inputs: {},
      cwd,
      sessions: [],
      name: "first",
      terminal: "s-a",
      config: null,
      tiers: null,
      createdAt: new Date().toISOString(),
    });
    const id = queuedId(await run("second", { after: "r-0000000a" }));

    await tick();
    expect((await statuses())[id]?.queued?.reason).toBe(
      "waiting on r-0000000a, which has no state (its run folder may be gone)",
    );
    clock.ms += QUEUE_GRACE_MS - MIN;
    await tick();
    expect((await statuses())[id]?.status).toBe("queued");
    clock.ms += 2 * MIN;
    await tick();
    expect(launches).toEqual([]);
    expect((await statuses())[id]?.queued?.reason).toBe(
      "r-0000000a has no state, so this run did not start",
    );
  });

  test("an unnamed run that never got a terminal shows why, and the grace counts from when that is first seen, not from when it was created", async () => {
    const { cwd, storage, clock, run, tick, statuses } = await setup();
    await putUnnamed(storage, cwd, "r-0000000a", null, Date.now() - 120 * MIN);
    const id = queuedId(await run("second", { after: "r-0000000a" }));
    expect((await statuses())[id]?.queued?.reason).toBe(
      "waiting on r-0000000a, which never started its agent session",
    );

    await tick();
    clock.ms += QUEUE_GRACE_MS - MIN;
    await tick();
    expect((await statuses())[id]?.status).toBe("queued");
    clock.ms += 2 * MIN;
    await tick();
    expect((await statuses())[id]?.queued?.reason).toBe(
      "r-0000000a never started its agent session, so this run did not start",
    );
  });

  test("an unnamed run whose live session has not named its run (a Claude dialog waiting on a person) is waited on, saying why, however long it takes", async () => {
    const { cwd, storage, clock, run, tick, statuses } = await setup();
    await putUnnamed(storage, cwd, "r-0000000a", "s-a", Date.now() - 6 * MIN);
    const id = queuedId(await run("second", { after: "r-0000000a" }));

    await tick();
    clock.ms += 3 * 60 * MIN;
    await tick();
    expect((await statuses())[id]).toEqual({
      status: "queued",
      queued: {
        after: "r-0000000a",
        reason:
          "waiting on r-0000000a, which has not started its run after 5 minutes (it may be stopped at a Claude dialog)",
      },
    });
  });

  test("a live answer clears the gone count: gone, alive for 200 s, gone, gone still waits; it takes 3 gone passes in a row over 60 s again", async () => {
    const { cwd, storage, host, clock, run, tick, statuses } = await setup();
    await putUnnamed(storage, cwd, "r-0000000a", "s-a", Date.now());
    const id = queuedId(await run("second", { after: "r-0000000a" }));
    const dead = fakeHost("", false).host;
    const alive = fakeHost(EMPTY_BOX, true).host;
    const pass = async (seconds: number, at: ITerminalHost) => {
      clock.ms += seconds * 1000;
      host.current = at;
      await tick();
    };

    await pass(0, dead);
    for (let i = 0; i < 40; i++) await pass(5, alive);
    await pass(5, dead);
    await pass(5, dead);
    expect((await statuses())[id]?.status).toBe("queued");
    await pass(20, dead);
    expect((await statuses())[id]?.status).toBe("queued");
    await pass(41, dead);
    expect((await statuses())[id]?.status).toBe("not-started");
  });

  test("several runs waiting on one run count its gone passes once per pass, not once each", async () => {
    const { cwd, storage, host, clock, run, tick, statuses } = await setup();
    await putUnnamed(storage, cwd, "r-0000000a", "s-a", Date.now());
    const ids = [
      queuedId(await run("b", { after: "r-0000000a" })),
      queuedId(await run("c", { after: "r-0000000a" })),
      queuedId(await run("d", { after: "r-0000000a" })),
    ];
    host.current = fakeHost("", false).host;

    await tick();
    clock.ms += 61_000;
    await tick();
    const listed = await statuses();
    expect(ids.map((id) => listed[id]?.status)).toEqual(["queued", "queued", "queued"]);
    clock.ms += 1_000;
    await tick();
    const after = await statuses();
    expect(ids.map((id) => after[id]?.status)).toEqual([
      "not-started",
      "not-started",
      "not-started",
    ]);
  });

  test("a state that reads again clears the no-state count: the grace starts over when it is missing again", async () => {
    const { cwd, storage, clock, run, tick, statuses } = await setup();
    const named = {
      id: "r-0000000a",
      project: "demo",
      workflow: "ok",
      workflowPath: join(cwd, "ok.yaml"),
      inputs: {},
      cwd,
      sessions: [],
      name: "first",
      terminal: "s-a",
      config: null,
      tiers: null,
      createdAt: new Date().toISOString(),
    };
    await seedRun(storage, named);
    const id = queuedId(await run("second", { after: "r-0000000a" }));

    await tick();
    clock.ms += 10 * MIN;
    await putRun(storage, cwd, "r-0000000a", "first", "running");
    await tick();
    await storage.runs.removeRun("r-0000000a");
    await seedRun(storage, named);
    clock.ms += 25 * MIN;
    await tick();
    clock.ms += 25 * MIN;
    await tick();
    expect((await statuses())[id]?.status).toBe("queued");
    clock.ms += 6 * MIN;
    await tick();
    expect((await statuses())[id]?.status).toBe("not-started");
  });
});

describe("the queue's own files", () => {
  test("named runs started at the same moment all keep their start names, and none of them fails", async () => {
    const { client, cwd, deps } = await setup();
    const names = ["lane-a", "lane-b", "lane-c", "lane-d"];
    // ok only: the reply's full client type is too deep for tsc inside Promise.all
    const startOne = async (name: string): Promise<boolean> =>
      (
        await client.run({
          project: "demo",
          workflow: join(cwd, "ok.yaml"),
          inputs: { prompt: name },
          name,
        })
      ).ok;
    const started = await Promise.all(names.map(startOne));
    expect(started).toEqual([true, true, true, true]);
    const saved = JSON.parse(readFileSync(join(deps.home, "started-as.json"), "utf8"));
    expect(Object.values(saved).sort()).toEqual(names);
  });

  test.each([
    ["not JSON", "{not json"],
    ["the wrong shape", '[{"id": 1}]'],
  ])(
    "a queue.json that is %s is set aside, not overwritten, and the run list still answers",
    async (_label, text) => {
      const { cwd, storage, deps, run, statuses } = await setup();
      writeFileSync(join(deps.home, "queue.json"), text);
      await putRun(storage, cwd, "r-0000000a", "first", "running");

      expect(Object.keys(await statuses())).toEqual(["r-0000000a"]);
      const aside = readdirSync(deps.home).filter((file) => file.startsWith("queue.json.bad-"));
      expect(aside).toHaveLength(1);
      expect(readFileSync(join(deps.home, aside[0] ?? ""), "utf8")).toBe(text);

      const id = queuedId(await run("second", { after: "r-0000000a" }));
      expect(readFileSync(join(deps.home, "queue.json"), "utf8")).toContain(id);
    },
  );

  test("a queue.json that cannot be read (no read permission) is never overwritten: the run list answers and queuing is refused, saying why", async () => {
    const { cwd, storage, deps, run, statuses } = await setup();
    const file = join(deps.home, "queue.json");
    const original = "[]\n";
    writeFileSync(file, original);
    chmodSync(file, 0o000);
    try {
      await putRun(storage, cwd, "r-0000000a", "first", "running");
      expect(Object.keys(await statuses())).toEqual(["r-0000000a"]);
      const queued = await run("second", { after: "r-0000000a" });
      expect(queued.ok).toBe(false);
      expect(!queued.ok && queued.error.message).toContain("queue.json");
    } finally {
      chmodSync(file, 0o600);
    }
    expect(readFileSync(file, "utf8")).toBe(original);
  });

  test("a started-as.json that cannot be read is left as it is and never fails a start; one that is not JSON is set aside", async () => {
    const { client, cwd, deps } = await setup();
    const start = async (name: string): Promise<boolean> =>
      (await client.run({ project: "demo", workflow: join(cwd, "ok.yaml"), inputs: {}, name })).ok;
    const names = join(deps.home, "started-as.json");

    mkdirSync(names);
    expect(await start("lane-a")).toBe(true);
    expect(statSync(names).isDirectory()).toBe(true);

    rmSync(names, { recursive: true });
    writeFileSync(names, "{not json");
    expect(await start("lane-b")).toBe(true);
    const aside = readdirSync(deps.home).filter((file) => file.startsWith("started-as.json.bad-"));
    expect(aside).toHaveLength(1);
    expect(Object.values(JSON.parse(readFileSync(names, "utf8")))).toEqual(["lane-b"]);
  });

  test("a launch refused for its dev plugin path is a 400 with the message, and records no run", async () => {
    const { client, cwd, storage, launchThrows } = await setup();
    launchThrows.current = new PluginPathError(
      "the bendit-flow checkout path /a*b holds a character Claude reads as a pattern",
    );
    const started = await client.run({
      project: "demo",
      workflow: join(cwd, "ok.yaml"),
      inputs: {},
    });
    expect(started.ok).toBe(false);
    expect(!started.ok && started.error).toMatchObject({
      code: "bad-request",
      message: expect.stringContaining("holds a character Claude reads as a pattern"),
    });
    expect(await storage.runs.listRuns()).toEqual([]);
  });

  test("a run name shaped like a run id is refused, for a start and for a queued start", async () => {
    const { client, cwd, run, storage } = await setup();
    const started = await client.run({
      project: "demo",
      workflow: join(cwd, "ok.yaml"),
      inputs: {},
      name: "r-1a2b3c4d",
    });
    expect(started.ok).toBe(false);
    expect(!started.ok && started.error.message).toContain("run id");
    await putRun(storage, cwd, "r-0000000a", "first", "running");
    const queued = await run("x", { after: "r-0000000a", name: "r-2b3c4d5e" });
    expect(queued.ok).toBe(false);
  });
});
