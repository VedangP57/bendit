import { randomBytes } from "node:crypto";
import { readFile, rename, writeFile } from "node:fs/promises";
import { basename, join } from "node:path";
import type { ILogger, IStorage, ITerminalHost, JsonObject, Result } from "@bendit-flow/sdk";
import { resolvePolicies } from "@bendit-flow/sdk/internal";
import * as z from "zod";
import { isAgentAlive, readStateOrNull } from "./delivery.ts";
import {
  listRunSummaries,
  type RunSummary,
  resolveStartedBy,
  type UsersById,
  usersById,
} from "./overview.ts";
import { StartRunBodySchema } from "./protocol.ts";

// A run started with --after waits here, in HOME/queue.json, until the run it names completes;
// the server's queue loop then starts it under the id it was given here, so a chain A → B → C
// can name B before B starts. Only the server reads and writes the file. A run whose run ends
// any other way (failed, cancelled, removed, or never started) does not start, and keeps the
// reason until someone removes it with bendit-flow rm.
export const QUEUE_MS = 5_000;

const QueuedRunSchema = z.object({
  id: z.string(),
  // the id of the run this one waits on
  after: z.string(),
  // the start request as POST /runs takes it
  body: StartRunBodySchema,
  source: z.enum(["api", "slack", "trigger"]),
  user: z.string().optional(),
  createdAt: z.string(),
  // why it will never start; absent while it waits
  dropped: z.string().optional(),
});
export type QueuedRun = z.infer<typeof QueuedRunSchema>;

const queueFile = (home: string): string => join(home, "queue.json");

// By home, read from the file once; every change is written through.
const queues = new Map<string, QueuedRun[]>();
const locks = new Map<string, Promise<unknown>>();

const load = async (home: string): Promise<QueuedRun[]> => {
  const kept = queues.get(home);
  if (kept !== undefined) return kept;
  const text = await readFile(queueFile(home), "utf8").catch(() => "[]");
  const read = z.array(QueuedRunSchema).safeParse(JSON.parse(text));
  const entries = read.success ? read.data : [];
  queues.set(home, entries);
  return entries;
};

// The queued runs of a home, oldest first.
export const queuedRuns = (home: string): Promise<readonly QueuedRun[]> => load(home);

// One change at a time per home, written to a temp file and renamed over the queue.
export const updateQueue = <T>(
  home: string,
  change: (entries: readonly QueuedRun[]) => Readonly<{ entries: readonly QueuedRun[]; value: T }>,
): Promise<T> => {
  const next = (locks.get(home) ?? Promise.resolve()).then(async () => {
    const { entries, value } = change(await load(home));
    queues.set(home, [...entries]);
    const temp = `${queueFile(home)}.${process.pid}.tmp`;
    await writeFile(temp, `${JSON.stringify(entries, null, 2)}\n`, { mode: 0o600 });
    await rename(temp, queueFile(home));
    return value;
  });
  locks.set(
    home,
    next.catch(() => undefined),
  );
  return next;
};

export const newRunId = (): string => `r-${randomBytes(4).toString("hex")}`;

// HOME/started-as.json: the name each run was started with (--name), by run id, until init names
// it. A lane's next run is queued --after its first one's name right after that one starts, and
// from source every command restarts the server, so this is kept on disk, not in memory.
const namesFile = (home: string): string => join(home, "started-as.json");
const NamesSchema = z.record(z.string(), z.string());

export const startedNames = async (home: string): Promise<Readonly<Record<string, string>>> => {
  const text = await readFile(namesFile(home), "utf8").catch(() => "{}");
  const read = NamesSchema.safeParse(JSON.parse(text));
  return read.success ? read.data : {};
};

// KEEP says which ids still matter (runs not named yet); the others are dropped as this one is
// added.
export const rememberStartedName = async (
  home: string,
  id: string,
  name: string,
  keep: (id: string) => boolean,
): Promise<void> => {
  const kept = Object.entries(await startedNames(home)).filter(([known]) => keep(known));
  const temp = `${namesFile(home)}.${process.pid}.tmp`;
  await writeFile(temp, `${JSON.stringify(Object.fromEntries([...kept, [id, name]]))}\n`, {
    mode: 0o600,
  });
  await rename(temp, namesFile(home));
};

export const addQueued = (home: string, entry: QueuedRun): Promise<void> =>
  updateQueue(home, (entries) => ({ entries: [...entries, entry], value: undefined }));

// true when ID was a queued run, now removed.
export const removeQueued = (home: string, id: string): Promise<boolean> =>
  updateQueue(home, (entries) => ({
    entries: entries.filter((entry) => entry.id !== id),
    value: entries.some((entry) => entry.id === id),
  }));

const dropQueued = (home: string, id: string, reason: string): Promise<void> =>
  updateQueue(home, (entries) => ({
    entries: entries.map((entry) => (entry.id === id ? { ...entry, dropped: reason } : entry)),
    value: undefined,
  }));

export type Verdict =
  | Readonly<{ kind: "wait"; reason: string | null }>
  | Readonly<{ kind: "start" }>
  | Readonly<{ kind: "drop"; reason: string }>;

const wait = (reason: string | null = null): Verdict => ({ kind: "wait", reason });
const drop = (why: string): Verdict => ({
  kind: "drop",
  reason: `${why}, so this run did not start`,
});

type JudgeDeps = Readonly<{ storage: IStorage; host: ITerminalHost }>;

// What the run AFTER means for a run waiting on it. A run whose session is gone may still be
// resumed, so a run waiting on it keeps waiting and says why.
export const judge = async (
  after: string,
  entries: readonly QueuedRun[],
  deps: JudgeDeps,
): Promise<Verdict> => {
  const queued = entries.find((entry) => entry.id === after);
  if (queued !== undefined) {
    if (queued.dropped === undefined) return wait();
    return drop(
      `${after} did not start (${queued.dropped.replace(/, so this run did not start$/, "")})`,
    );
  }
  const run = await deps.storage.runs.findRun(after);
  if (run === undefined) return drop(`${after} was removed`);
  if (run.name === null) {
    if (run.terminal !== null && !(await isAgentAlive(run, deps.host))) {
      return drop(`${after}'s agent session ended before it started`);
    }
    return wait();
  }
  const state = await readStateOrNull(deps.storage, after);
  if (state === null) return wait();
  if (state.status === "completed") return { kind: "start" };
  if (state.status === "failed") return drop(`${after} failed`);
  if (state.status === "cancelled") return drop(`${after} was cancelled`);
  if (await isAgentAlive(run, deps.host)) return wait();
  return wait(`${after}'s agent session is gone; resume it, or remove this run with rm`);
};

export type StartQueued = (
  body: QueuedRun["body"],
  extra: Readonly<{ id: string; source: QueuedRun["source"]; user?: string }>,
) => Promise<Result<unknown, Readonly<{ message: string }>>>;

// One pass over the queue, oldest first: a run whose run completed starts, one whose run cannot
// complete any more is dropped with the reason. A start that fails drops the run with its error.
export const queueTick = async (
  deps: JudgeDeps & Readonly<{ home: string; log: ILogger }>,
  start: StartQueued,
): Promise<void> => {
  for (const entry of await queuedRuns(deps.home)) {
    if (entry.dropped !== undefined) continue;
    const verdict = await judge(entry.after, await queuedRuns(deps.home), deps);
    const log = deps.log.child({ runId: entry.id, after: entry.after });
    if (verdict.kind === "drop") {
      log.info({ reason: verdict.reason }, "queued run dropped");
      await dropQueued(deps.home, entry.id, verdict.reason);
      continue;
    }
    if (verdict.kind === "wait") continue;
    // Out of the queue first, so a slow start is never begun twice.
    await removeQueued(deps.home, entry.id);
    const started = await start(entry.body, {
      id: entry.id,
      source: entry.source,
      ...(entry.user === undefined ? {} : { user: entry.user }),
    });
    if (started.ok) {
      log.info({}, "queued run started");
      continue;
    }
    log.info({ err: started.error.message }, "queued run did not start");
    await addQueued(deps.home, {
      ...entry,
      dropped: `${entry.after} completed, but this run could not start: ${started.error.message}`,
    });
  }
};

const promptOf = (inputs: JsonObject): string | null => {
  const text = inputs.prompt ?? inputs.task;
  return typeof text === "string" ? text : null;
};

// A queued run as the run list shows it: status queued while it waits, not-started once dropped.
const queuedSummary = async (
  entry: QueuedRun,
  entries: readonly QueuedRun[],
  deps: JudgeDeps,
  users: UsersById,
): Promise<RunSummary> => {
  const cwd = (await deps.storage.projects.find(entry.body.project))?.path ?? "";
  const verdict = entry.dropped === undefined ? await judge(entry.after, entries, deps) : null;
  const reason = entry.dropped ?? (verdict?.kind === "wait" ? verdict.reason : null);
  return {
    id: entry.id,
    name: entry.body.name ?? null,
    workflow: basename(entry.body.workflow).replace(/\.ya?ml$/, ""),
    folder: basename(cwd),
    cwd,
    prompt: promptOf(entry.body.inputs),
    status: entry.dropped === undefined ? "queued" : "not-started",
    steps: { done: 0, total: null },
    current: null,
    agent: null,
    tier: null,
    model: null,
    blocker: null,
    startedAt: entry.createdAt,
    completedAt: null,
    pr: null,
    policies: resolvePolicies({}),
    startedBy: resolveStartedBy(
      { source: entry.source, ...(entry.user === undefined ? {} : { user: entry.user }) },
      users,
    ),
    dialog: null,
    queued: { after: entry.after, reason },
  };
};

// Every run, queued ones too, newest first. With no home (a page served without one), only the
// stored runs.
export const listAllRuns = async (
  storage: IStorage,
  host: ITerminalHost,
  home: string | undefined,
): Promise<readonly RunSummary[]> => {
  const stored = await listRunSummaries(storage, host);
  if (home === undefined) return stored;
  const entries = await queuedRuns(home);
  if (entries.length === 0) return stored;
  const users = await usersById(storage);
  const queued = await Promise.all(
    entries.map((entry) => queuedSummary(entry, entries, { storage, host }, users)),
  );
  return [...queued, ...stored].sort((a, b) => b.startedAt.localeCompare(a.startedAt));
};

let timer: Timer | undefined;
let running = false;
let current: Promise<void> = Promise.resolve();

// The next pass is scheduled only after this one ends, as session-sync does.
const tickThenWait = (pass: () => Promise<void>, log: ILogger): void => {
  current = pass()
    .catch((error: unknown) => log.error({ err: error }, "queue pass failed"))
    .then(() => {
      if (running) timer = setTimeout(tickThenWait, QUEUE_MS, pass, log);
    });
};

export const startQueue = (pass: () => Promise<void>, log: ILogger): void => {
  running = true;
  tickThenWait(pass, log);
};

export const stopQueue = (): Promise<void> => {
  running = false;
  clearTimeout(timer);
  timer = undefined;
  return current;
};
