/// <reference path="./vendor-sh.d.ts" />
import { realpathSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, matchesGlob, resolve } from "node:path";
import {
  benditFlowHome,
  type Event,
  type HookDeps,
  type PreToolUseHandler,
  readPolicies,
  type State,
  spawn,
  type ToolCall,
  type ToolUse,
  type ToolVerdict,
} from "@bendit-flow/sdk";
import { findRunningLeaf } from "@bendit-flow/sdk/internal";
import * as z from "zod";
import BASH_ANTIPATTERNS from "../../vendor/bash-antipatterns.sh" with { type: "text" };
import { orchestrateLine } from "../runs.ts";
import { isInsideDir } from "../workflow/done.ts";
import {
  findSessionRun,
  findSessionState,
  guardFailed,
  noAnswerBetweenNodesMessage,
  noAnswerMessage,
  noAnswerSubagentMessage,
  recordRunEvent,
  recordSessionEvent,
  requireSessionState,
} from "./common.ts";
import { braceExpand, GLOB, globReaches, inAHome, storeReference } from "./store-reference.ts";
import {
  expandPath,
  type PathBase,
  shellRemovedTargets,
  shellWriteTargets,
} from "./write-targets.ts";

const ALLOW: ToolVerdict = { kind: "allow" };
// SQLite's write-ahead log and shared-memory files are the database as much as bendit-flow.db is.
const DATABASE_FILES = [
  "bendit-flow.db",
  "bendit-flow.db-wal",
  "bendit-flow.db-shm",
  "sessions.db",
  "sessions.db-wal",
  "sessions.db-shm",
];
const BASH_ANTIPATTERNS_TIMEOUT_MS = 10_000;

const matchesPath = (target: string, path: string): boolean =>
  GLOB.test(target) ? matchesGlob(path, target) : target === path;

// The absolute path when PATH is one of the database's files, or a wildcard matching one.
export const databaseFileOf = (path: string, base: PathBase): string | undefined => {
  const abs = expandPath(path, base);
  if (abs === undefined) return undefined;
  const files = DATABASE_FILES.map((file) => join(base.benditFlowHome, file));
  return files.some((file) => matchesPath(abs, file)) ? abs : undefined;
};

// The bendit-flow home and every folder above it: deleting or moving one takes the database with it.
const foldersHolding = (benditFlowHome: string): readonly string[] =>
  dirname(benditFlowHome) === benditFlowHome
    ? [benditFlowHome]
    : [benditFlowHome, ...foldersHolding(dirname(benditFlowHome))];

const databaseRefusal = (path: string, what: string): string =>
  `${path} ${what} bendit-flow's database, so this call was refused. Change a run only through ` +
  "`bendit-flow orchestrate` (`next`, `exec`, `done`, `emit`, `link-session`). Reading it is refused too.";

type Refusal = Readonly<{ path: string; message: string }>;

const writeTargets = (call: ToolCall, base: PathBase): readonly string[] => {
  if (call.kind === "file-write") return [call.path];
  return call.kind === "shell" ? shellWriteTargets(call.command, base) : [];
};

const fileRefusal = (call: ToolCall, base: PathBase): Refusal | undefined => {
  const path = writeTargets(call, base)
    .map((target) => databaseFileOf(target, base))
    .find((found) => found !== undefined);
  if (path === undefined) return undefined;
  return { path, message: databaseRefusal(path, GLOB.test(path) ? "matches" : "is") };
};

const folderRefusal = (call: ToolCall, base: PathBase): Refusal | undefined => {
  if (call.kind !== "shell") return undefined;
  const folders = foldersHolding(resolve(base.benditFlowHome));
  const path = shellRemovedTargets(call.command, base, DATABASE_FILES).find((target) =>
    folders.some((folder) => matchesPath(target, folder)),
  );
  if (path === undefined) return undefined;
  const what = GLOB.test(path) ? "matches the folder that holds" : "holds";
  return { path, message: databaseRefusal(path, what) };
};

// Every bendit-flow home here: the configured one and the two defaults, each also through its links.
const flowHomes = (base: PathBase): readonly string[] => {
  const homes = [
    base.benditFlowHome,
    join(base.home, ".bendit-flow"),
    join(base.home, ".bendit-flow-dev"),
  ].map((home) => resolve(home));
  return [...new Set(homes.flatMap((home) => [home, realOf(home)]))];
};

// The path with its symlinks resolved as far as they exist: a link to the home is the home.
const realOf = (path: string): string => {
  try {
    return realpathSync(path);
  } catch {
    const parent = dirname(path);
    return parent === path ? path : join(realOf(parent), path.slice(parent.length + 1));
  }
};

// The home a file tool's path reaches, or the path itself when it cannot be resolved (fail closed).
// A search rooted above a home walks it too. Braces are expanded (Claude's Glob expands them), and
// a path is in a home by filesystem identity or lowercased path: macOS volumes ignore letter case.
const homeReached = (path: string, base: PathBase, search: boolean): string | undefined => {
  if (path === "") return "(no path)";
  const spellings = braceExpand(path);
  const homes = flowHomes(base);
  for (const spelling of spellings) {
    const abs = expandPath(spelling, base);
    if (abs === undefined) return path;
    const forms = GLOB.test(abs) ? [abs] : [abs, realOf(abs)];
    const hit = homes.find((home) =>
      forms.some((form) =>
        GLOB.test(form)
          ? globReaches(form, home)
          : inAHome(form, [home]) ||
            (search && isInsideDir(form.toLowerCase(), home.toLowerCase())),
      ),
    );
    if (hit !== undefined) return hit;
  }
  return undefined;
};

const HOME_MESSAGE =
  "is bendit-flow's home, or reaches into it: it holds every run's record, users' GitHub tokens and " +
  "their key, and the person's opt-ins, so no agent reads or writes it. Use the bendit-flow CLI " +
  "instead: `bendit-flow ls` and `bendit-flow orchestrate events` to read a run, `bendit-flow " +
  "orchestrate` (`next`, `exec`, `done`, `emit`) to change one; a change to the opt-ins is the " +
  "person's to make.";

// A Write, Edit, Read, Grep or Glob of anything in the home, not only the database: token.key and
// .env (the opt-ins) are there too.
const homeRefusal = (call: ToolCall, base: PathBase): Refusal | undefined => {
  const checks =
    call.kind === "file-write"
      ? [{ path: call.path, search: false }]
      : call.kind === "file-read"
        ? call.paths.map((path) => ({ path, search: call.search }))
        : [];
  const hit = checks.find(({ path, search }) => homeReached(path, base, search) !== undefined);
  return hit === undefined ? undefined : { path: hit.path, message: `${hit.path} ${HOME_MESSAGE}` };
};

// A shell command that names the database, the bendit-flow home, the token key or its keychain item.
const programRefusal = (call: ToolCall, base: PathBase): Refusal | undefined => {
  if (call.kind !== "shell") return undefined;
  const program = storeReference(call.command, base);
  if (program === undefined) return undefined;
  return {
    path: join(base.benditFlowHome, "bendit-flow.db"),
    message:
      `${program} here reaches bendit-flow's database, its home folder or its token key, so this call ` +
      "was refused: they hold every run's record and users' GitHub tokens. Use the bendit-flow CLI " +
      "instead: `bendit-flow orchestrate` (`next`, `exec`, `done`, `emit`, `link-session`) to change a " +
      "run, `bendit-flow ls` and `bendit-flow orchestrate events` to read one.",
  };
};

// Refuses a call that writes, moves or deletes bendit-flow's database.
export const recordGuard: PreToolUseHandler = {
  name: "record-guard",
  run: async (use, deps) => {
    const base = { cwd: use.cwd, home: homedir(), benditFlowHome: benditFlowHome(deps.env) };
    const refusal =
      fileRefusal(use.call, base) ??
      homeRefusal(use.call, base) ??
      folderRefusal(use.call, base) ??
      programRefusal(use.call, base);
    return refusal === undefined ? ALLOW : { kind: "deny", ...refusal };
  },
};

// The main agent's Bash call or file edit on a blocked run shows it working again, so it closes
// the blocker. A sub-agent shares the session id but may run while the main agent waits on the
// person. Always allows: a failed record must not refuse the call.
export const recordResumed: PreToolUseHandler = {
  name: "record-resumed",
  // advisory: it records the agent working again and never refuses (ADVISORY_HOOKS)
  advisory: true,
  run: async (use, deps) => {
    if (use.subagent) return ALLOW;
    try {
      const found = await findSessionState(use, deps);
      if (found === undefined) return ALLOW;
      const { run, state } = found;
      if (state.status !== "blocked" || state.blocker === undefined) return ALLOW;
      const { reason } = state.blocker;
      const payload = { agent: use.agent, sessionId: use.sessionId, reason, tool: use.toolName };
      // Another call may have closed the blocker since the read above.
      await recordRunEvent(
        run,
        { type: "agent.resumed", payload },
        deps,
        (latest) => latest?.status === "blocked" && latest.blocker?.reason === reason,
      );
    } catch (error) {
      deps.log.warn({ err: error }, "agent.resumed not recorded");
    }
    return ALLOW;
  },
};

// Hands a shell command to a guard script in Claude's Bash payload shape. Exit 2 is its refusal and
// exit 0 its allow; anything else (a missing jq, a crash, the time limit) refuses the call too, since
// a guard that could not look has not allowed anything.
export const checkShell = async (
  script: string,
  { cwd, call }: ToolUse,
  timeoutMs: number,
): Promise<ToolVerdict> => {
  if (call.kind !== "shell") return ALLOW;
  const input = JSON.stringify({ tool_name: "Bash", tool_input: { command: call.command } });
  const { code, stopped, stderr } = await spawn("bash", ["-c", script], { cwd, input, timeoutMs });
  if (code === 0 && stopped === null) return ALLOW;
  if (code === 2 && stopped === null) {
    return { kind: "deny", message: stderr.trim() || "Refused by bash-antipatterns.sh" };
  }
  const why = stopped === null ? `exit ${code}: ${stderr.trim().slice(0, 300)}` : stopped;
  return guardFailed("bash-antipatterns", why);
};

// Any agent's shell command, through the vendored bash-antipatterns script.
export const bashAntipatterns: PreToolUseHandler = {
  name: "bash-antipatterns",
  run: (use) => checkShell(BASH_ANTIPATTERNS, use, BASH_ANTIPATTERNS_TIMEOUT_MS),
};

// Records the questions an agent puts to the person, so the notifier can post them.
export const questionNotice: PreToolUseHandler = {
  name: "question-notice",
  // advisory: it records the question for the notifier; question-guard decides (ADVISORY_HOOKS)
  advisory: true,
  run: async ({ agent, sessionId, toolUseId, call }, deps) => {
    // a question whose input could not be read has nothing to post
    if (call.kind !== "question" || call.questions.length === 0) return ALLOW;
    // question-guard refuses it, so it is never asked and must not mark the run as waiting
    const found = await findSessionState({ agent, sessionId }, deps);
    if (found !== undefined && !readPolicies(found.state.policies).interaction) return ALLOW;
    const payload = {
      agent,
      sessionId,
      ...(toolUseId === undefined ? {} : { toolUseId }),
      questions: call.questions.map(({ header, ...question }) =>
        header === undefined ? question : { ...question, header },
      ),
    };
    await recordSessionEvent({ agent, sessionId }, { type: "agent.question.asked", payload }, deps);
    return ALLOW;
  },
};

const LEARN_OFFER_ASKED = "learn-offer-asked";
const OfferEndedEvent = z.object({
  type: z.literal("policy.applied"),
  payload: z.object({ effect: z.enum([LEARN_OFFER_ASKED, "learn-offer-closed"]) }),
});

// The offer hook's latest learning.offered stays open until its question is asked or the next
// stop closes it.
export const isLearnOfferOpen = (events: readonly Event[]): boolean =>
  events.findLast(
    (event) => event.type === "learning.offered" || OfferEndedEvent.safeParse(event).success,
  )?.type === "learning.offered";

// Once the PR exists a person is reviewing, so with interaction off the one question asked while
// the learn offer is open is the offer, and it may be asked.
export const isLearnOfferQuestion = (state: State, events: readonly Event[]): boolean =>
  state.nodeRuns.pr?.status === "completed" && isLearnOfferOpen(events);

// With interaction off no one will answer, so the question is refused before it is shown and the
// agent is told what to do instead; the learn offer after the PR is the one exception. Outside a
// bendit-flow run it allows, as before.
export const questionGuard: PreToolUseHandler = {
  name: "question-guard",
  run: async (use, deps) => {
    if (use.call.kind !== "question") return ALLOW;
    const found = await requireSessionState(use, deps);
    if (found === undefined || readPolicies(found.state.policies).interaction) return ALLOW;
    const events = await deps.storage.runs.readEvents(found.run.id);
    if (!use.subagent && isLearnOfferQuestion(found.state, events)) {
      const payload = { policy: "interaction", effect: LEARN_OFFER_ASKED };
      await recordRunEvent(found.run, { type: "policy.applied", payload }, deps);
      return ALLOW;
    }
    // done finishes only an agent node; a loop waiting between its children is not one. The
    // running leaf is the session's, so a subagent's question names none.
    const leaf = use.subagent ? undefined : findRunningLeaf(found.state.nodeRuns);
    const node = leaf?.run.nodeType === "agent" ? leaf : undefined;
    const payload = {
      policy: "interaction",
      effect: "question-refused",
      ...(node === undefined ? {} : { nodeId: node.path.slice(node.path.lastIndexOf(".") + 1) }),
    };
    await recordRunEvent(found.run, { type: "policy.applied", payload }, deps);
    if (use.subagent) return { kind: "deny", message: noAnswerSubagentMessage };
    if (node === undefined) {
      const next = orchestrateLine({ verb: "next", run: found.run });
      return { kind: "deny", message: noAnswerBetweenNodesMessage(next) };
    }
    const done = orchestrateLine({ verb: "done", run: found.run, nodeRunId: node.run.nodeRunId });
    return { kind: "deny", message: noAnswerMessage(done) };
  },
};

// The handlers an agent can register, by the name `orchestrate hook pre-tool-use --handler` takes.
export const preToolUseHandlers: Readonly<Record<string, PreToolUseHandler>> = Object.fromEntries(
  [recordGuard, recordResumed, bashAntipatterns, questionNotice, questionGuard].map((handler) => [
    handler.name,
    handler,
  ]),
);

const calledEvent = (use: ToolUse, handler: string, verdict: ToolVerdict) => ({
  type: "hooks.pre-tool-use.called",
  payload: {
    agent: use.agent,
    sessionId: use.sessionId,
    tool: use.toolName,
    handler,
    decision: verdict.kind,
    ...(verdict.kind === "deny" ? { message: verdict.message } : {}),
    ...(verdict.kind === "deny" && verdict.path !== undefined ? { path: verdict.path } : {}),
  },
});

const logCall = async (
  use: ToolUse,
  handler: string,
  verdict: ToolVerdict,
  deps: HookDeps,
): Promise<void> => {
  const run = await findSessionRun(use, deps).catch((error: unknown) => {
    deps.log.warn({ err: error }, "pre-tool-use call not recorded");
    return undefined;
  });
  if (run !== undefined) await recordRunEvent(run, calledEvent(use, handler, verdict), deps);
};

// A safety handler that fails refuses the call; an advisory one lets it through. A refused call
// does not trap the session: the agent can still end its turn.
// SIZE AND SEGMENT CAPS (final security review, I2). Each `cd` multiplies the folders a later
// word is judged from, so `cd d && ` 4500 times took a guard 60 s, past its 30 s hook timeout,
// and a hook that times out lets the call through. A shell command past these is refused before
// it is read; the hook command's alarm (refuseOnCrash) is the net past them.
export const MAX_COMMAND_CHARS = 200_000;
export const MAX_CD = 1000;

export const tooBigToCheck = (use: ToolUse): string | undefined => {
  if (use.call?.kind !== "shell") return undefined;
  const { command } = use.call;
  if (typeof command !== "string") return undefined; // a shape the guard itself refuses
  if (command.length > MAX_COMMAND_CHARS)
    return `the command is ${command.length} characters long, past the ${MAX_COMMAND_CHARS} the guard reads`;
  const cds = command.match(/(?:^|[;&|(\s])(?:cd|pushd|popd)(?=[\s;&|)]|$)/g)?.length ?? 0;
  if (cds > MAX_CD)
    return `the command changes directory ${cds} times, past the ${MAX_CD} the guard follows`;
  return undefined;
};

export const runPreToolUse = async (
  use: ToolUse,
  handler: PreToolUseHandler,
  deps: HookDeps,
): Promise<ToolVerdict> => {
  const tooBig = tooBigToCheck(use);
  if (tooBig !== undefined && handler.advisory !== true) {
    const refused: ToolVerdict = {
      kind: "deny",
      message: `bendit-flow's ${handler.name} guard could not check this call: ${tooBig}. Split it into shorter commands.`,
    };
    await logCall(use, handler.name, refused, deps);
    return refused;
  }
  if (tooBig !== undefined) return ALLOW;
  const verdict = await handler.run(use, deps).catch((error: unknown): ToolVerdict => {
    if (handler.advisory === true) {
      deps.log.error({ err: error }, `pre-tool-use allowed: ${handler.name} failed`);
      return ALLOW;
    }
    deps.log.error({ err: error }, `pre-tool-use refused: ${handler.name} failed`);
    return guardFailed(handler.name, error);
  });
  if (verdict.kind === "allow") return verdict;
  await logCall(use, handler.name, verdict, deps);
  return verdict;
};
