import { randomBytes } from "node:crypto";
import { readFile, rename, writeFile } from "node:fs/promises";
import { basename, join } from "node:path";
import {
  type ILogger,
  type IStorage,
  type ITerminalHost,
  type JsonObject,
  noopLogger,
  type Result,
  type WorkflowRun,
} from "@bendit-flow/sdk";
import { resolvePolicies } from "@bendit-flow/sdk/internal";
import * as z from "zod";
import { isAgentAlive, readStateOrNull, STARTING_MS } from "./delivery.ts";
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

// Set by startQueue; tests and pages without a running queue log nowhere.
let queueLog: ILogger = noopLogger;

const parsedOrUndefined = (text: string): unknown => {
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
};

// A queue.json that does not read (not JSON, or not a list of queued runs) is never overwritten:
// it is moved aside to queue.json.bad-<ms> for a person to look at, and the queue starts empty, so
// the run list, the dashboard and rm keep working.
const load = async (home: string): Promise<QueuedRun[]> => {
  const kept = queues.get(home);
  if (kept !== undefined) return kept;
  const file = queueFile(home);
  const text = await readFile(file, "utf8").catch(() => null);
  const read = z.array(QueuedRunSchema).safeParse(text === null ? [] : parsedOrUndefined(text));
  if (!read.success) {
    const aside = `${file}.bad-${Date.now()}`;
    await rename(file, aside).catch(() => undefined);
    queueLog.warn({ file, aside }, "queue.json did not read; moved aside, the queue starts empty");
  }
  const entries = read.success ? read.data : [];
  queues.set(home, entries);
  return entries;
};

// One write to a home's queue files at a time, in this process.
const withHomeLock = <T>(home: string, work: () => Promise<T>): Promise<T> => {
  const next = (locks.get(home) ?? Promise.resolve()).then(work);
  locks.set(
    home,
    next.catch(() => undefined),
  );
  return next;
};

// Written whole to a temp file of its own, then renamed over FILE, so a reader sees the old or
// the new contents and two writers never share a temp file.
const writeWhole = async (file: string, text: string): Promise<void> => {
  const temp = `${file}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  await writeFile(temp, text, { mode: 0o600 });
  await rename(temp, file);
};

// The queued runs of a home, oldest first.
export const queuedRuns = (home: string): Promise<readonly QueuedRun[]> => load(home);

// One change at a time per home, written to a temp file and renamed over the queue.
export const updateQueue = <T>(
  home: string,
  change: (entries: readonly QueuedRun[]) => Readonly<{ entries: readonly QueuedRun[]; value: T }>,
): Promise<T> =>
  withHomeLock(home, async () => {
    const { entries, value } = change(await load(home));
    queues.set(home, [...entries]);
    await writeWhole(queueFile(home), `${JSON.stringify(entries, null, 2)}\n`);
    return value;
  });

export const newRunId = (): string => `r-${randomBytes(4).toString("hex")}`;

// HOME/started-as.json: the name each run was started with (--name), by run id, until init names
// it. A lane's next run is queued --after its first one's name right after that one starts, and
// from source every command restarts the server, so this is kept on disk, not in memory.
const namesFile = (home: string): string => join(home, "started-as.json");
const NamesSchema = z.record(z.string(), z.string());

export const startedNames = async (home: string): Promise<Readonly<Record<string, string>>> => {
  const text = await readFile(namesFile(home), "utf8").catch(() => "{}");
  const read = NamesSchema.safeParse(parsedOrUndefined(text));
  return read.success ? read.data : {};
};

// KEEP says which ids still matter (runs not named yet); the others are dropped as this one is
// added.
export const rememberStartedName = async (
  home: string,
  id: string,
  name: string,
  keep: (id: string) => boolean,
): Promise<void> =>
  withHomeLock(home, async () => {
    const kept = Object.entries(await startedNames(home)).filter(([known]) => keep(known));
    await writeWhole(
      namesFile(home),
      `${JSON.stringify(Object.fromEntries([...kept, [id, name]]))}\n`,
    );
  });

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

// How long a run it waits on may stay in doubt (no state, never started, not named) before a
// queued run gives up on it; after STARTING_MS for a run not named yet.
export const QUEUE_GRACE_MS = 30 * 60_000;
// A session must be seen gone this many passes in a row, over this long, before it counts as
// gone: one tmux call that times out under load is not an ended run.
const GONE_SIGHTINGS = 3;
const GONE_SPAN_MS = 60_000;

type Sighting = { kind: "gone" | "no-state"; first: number; count: number };
// By home and the run waited on; only the queue loop records them. A server restart forgets
// them, which only delays a drop.
const sightings = new Map<string, Sighting>();

// Where the queue loop is: TRACK records a sighting of KIND and returns it; the run list only
// reads.
const sight = (key: string, kind: Sighting["kind"], now: number, track: boolean): Sighting => {
  const before = sightings.get(key);
  const seen =
    before?.kind === kind
      ? { ...before, count: before.count + (track ? 1 : 0) }
      : { kind, first: now, count: track ? 1 : 0 };
  if (track) sightings.set(key, seen);
  return seen;
};

// What the run AFTER means for a run waiting on it, at NOW. Only a run that has certainly ended
// drops the queued run: failed, cancelled or removed, a session seen gone again and again, or a
// run that stayed in doubt past the grace period. Until then it waits, and says why when there
// is a reason. A named run whose session is gone may still be resumed, so it is waited on.
export const judge = async (
  after: string,
  entries: readonly QueuedRun[],
  deps: JudgeDeps & Readonly<{ home: string }>,
  now: number,
  track: boolean,
): Promise<Verdict> => {
  const key = `${deps.home}\0${after}`;
  const verdict = await judgeRun(after, entries, deps, now, (kind) => sight(key, kind, now, track));
  if (track && verdict.kind !== "wait") sightings.delete(key);
  return verdict;
};

const judgeRun = async (
  after: string,
  entries: readonly QueuedRun[],
  deps: JudgeDeps,
  now: number,
  seen: (kind: Sighting["kind"]) => Sighting,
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
  if (run.name === null) return judgeUnnamed(run, now, deps.host, seen);
  const state = await readStateOrNull(deps.storage, after);
  if (state === null) {
    const since = seen("no-state").first;
    if (now - since > QUEUE_GRACE_MS) return drop(`${after} has no state`);
    return wait(`waiting on ${after}, which has no state (its run folder may be gone)`);
  }
  if (state.status === "completed") return { kind: "start" };
  if (state.status === "failed") return drop(`${after} failed`);
  if (state.status === "cancelled") return drop(`${after} was cancelled`);
  if (await isAgentAlive(run, deps.host)) return wait();
  return wait(`${after}'s agent session is gone; resume it, or remove this run with rm`);
};

const judgeUnnamed = async (
  run: WorkflowRun,
  now: number,
  host: ITerminalHost,
  seen: (kind: Sighting["kind"]) => Sighting,
): Promise<Verdict> => {
  const after = run.id;
  const age = now - Date.parse(run.createdAt);
  const givenUp = age > STARTING_MS + QUEUE_GRACE_MS;
  if (run.terminal === null) {
    if (givenUp) return drop(`${after} never started its agent session`);
    return age > STARTING_MS
      ? wait(`waiting on ${after}, which never started its agent session`)
      : wait();
  }
  if (!(await isAgentAlive(run, host))) {
    const gone = seen("gone");
    if (gone.count >= GONE_SIGHTINGS && now - gone.first >= GONE_SPAN_MS) {
      return drop(`${after}'s agent session ended before it started`);
    }
    return wait(`waiting on ${after}, whose agent session does not answer`);
  }
  if (givenUp) return drop(`${after} did not start its run`);
  return age > STARTING_MS
    ? wait(
        `waiting on ${after}, which has not started its run after 5 minutes (it may be stopped at a Claude dialog)`,
      )
    : wait();
};

export type StartQueued = (
  body: QueuedRun["body"],
  extra: Readonly<{ id: string; source: QueuedRun["source"]; user?: string }>,
) => Promise<Result<unknown, Readonly<{ message: string }>>>;

// One pass over the queue, oldest first: a run whose run completed starts, one whose run cannot
// complete any more is dropped with the reason. A start that fails drops the run with its error.
export const queueTick = async (
  deps: JudgeDeps & Readonly<{ home: string; log: ILogger; now?: () => Date }>,
  start: StartQueued,
): Promise<void> => {
  const now = (deps.now?.() ?? new Date()).getTime();
  for (const entry of await queuedRuns(deps.home)) {
    if (entry.dropped !== undefined) continue;
    const verdict = await judge(entry.after, await queuedRuns(deps.home), deps, now, true);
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
  deps: JudgeDeps & Readonly<{ home: string }>,
  users: UsersById,
): Promise<RunSummary> => {
  const cwd = (await deps.storage.projects.find(entry.body.project))?.path ?? "";
  const verdict =
    entry.dropped === undefined ? await judge(entry.after, entries, deps, Date.now(), false) : null;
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
    entries.map((entry) => queuedSummary(entry, entries, { storage, host, home }, users)),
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
  queueLog = log;
  running = true;
  tickThenWait(pass, log);
};

export const stopQueue = (): Promise<void> => {
  running = false;
  clearTimeout(timer);
  timer = undefined;
  return current;
};
