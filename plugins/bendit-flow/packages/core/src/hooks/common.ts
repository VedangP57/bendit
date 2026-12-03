import {
  type AgentType,
  type Event,
  type HookDeps,
  type HookReply,
  type JsonValue,
  parseJson,
  type Result,
  type RunRef,
  type SessionRef,
  type State,
  type StopHandler,
  type ToolVerdict,
} from "@bendit-flow/sdk";
import { appendRunEventIf } from "@bendit-flow/sdk/internal";
import * as z from "zod";

// The initialized run that BENDIT_FLOW_RUN_ID names, whichever session is asking. A session that
// starts before init has no named run yet.
export const findEnvRun = async (
  deps: HookDeps,
): Promise<Readonly<{ ref: RunRef; sessions: readonly SessionRef[] }> | undefined> => {
  const runId = deps.env.BENDIT_FLOW_RUN_ID;
  if (!runId) return undefined;
  const run = await deps.storage.runs.findRun(runId);
  if (run === undefined || run.name === null) return undefined;
  return { ref: { id: run.id, cwd: run.cwd, name: run.name }, sessions: run.sessions };
};

// The run this agent session belongs to, or undefined when it is not a bendit-flow run session.
export const findSessionRun = async (
  input: Readonly<{ agent: AgentType; sessionId: string }>,
  deps: HookDeps,
): Promise<RunRef | undefined> => {
  const run = await findEnvRun(deps);
  const linked = run?.sessions.some(
    (session) => session.agent === input.agent && session.sessionId === input.sessionId,
  );
  return linked ? run?.ref : undefined;
};

// The run this agent session belongs to and its state; undefined outside a bendit-flow run.
export const findSessionState = async (
  input: Readonly<{ agent: AgentType; sessionId: string }>,
  deps: HookDeps,
): Promise<Readonly<{ run: RunRef; state: State }> | undefined> => {
  const run = await findSessionRun(input, deps);
  if (run === undefined) return undefined;
  const state = await deps.storage.runs.readState(run.id);
  return state === null ? undefined : { run, state };
};

// For a safety hook: the run this session belongs to and its state, or undefined when the session
// names no run (BENDIT_FLOW_RUN_ID unset) or its run is not initialized yet. A session that names a
// run it cannot be tied to throws, so the hook refuses: the run missing from bendit-flow.db, the
// session not linked to it (link-session failed or never ran), or no saved state.
export const requireSessionState = async (
  input: Readonly<{ agent: AgentType; sessionId: string }>,
  deps: HookDeps,
): Promise<Readonly<{ run: RunRef; state: State }> | undefined> => {
  const runId = deps.env.BENDIT_FLOW_RUN_ID;
  if (!runId) return undefined;
  const run = await deps.storage.runs.findRun(runId);
  if (run === undefined) {
    throw new Error(`BENDIT_FLOW_RUN_ID names run ${runId}, which bendit-flow.db does not have`);
  }
  const linked = run.sessions.some(
    (session) => session.agent === input.agent && session.sessionId === input.sessionId,
  );
  if (!linked) {
    throw new Error(
      `${input.agent} session ${input.sessionId} is not linked to run ${runId}: its ` +
        "session-start link (link-session) failed or never ran",
    );
  }
  if (run.name === null) return undefined;
  const state = await deps.storage.runs.readState(run.id);
  if (state === null) throw new Error(`run ${run.name} has no saved state`);
  return { run: { id: run.id, cwd: run.cwd, name: run.name }, state };
};

// What an agent is told when it tries to reach a person in a run with interaction off.
export const noAnswerMessage = (done: string): string =>
  "No one will answer in this run. If a sensible default exists, use it and record it as an " +
  `assumption. If it's a blocker, fail the run with \`${done} --error -\` and list the question.`;

// The same, to a subagent: the session finishes its node from its final result.
export const noAnswerSubagentMessage =
  "No one will answer in this run. If a sensible default exists, use it and record it as an " +
  "assumption. If it's a blocker, stop and end with a `BENDIT-FLOW-ERROR` line followed by the question " +
  "and why it blocks you.";

// The same, when no agent node is open for done to fail.
export const noAnswerBetweenNodesMessage = (next: string): string =>
  "No one will answer in this run. Use a sensible default, record it as an assumption, and go " +
  `on with \`${next}\`.`;

type HookEvent = Readonly<{ type: string; payload: JsonValue }>;

// Stores an event from the agent's hooks, if `allowed` passes on the state under the run's lock.
// Never throws: a hook only observes, so a failed record is logged and returns undefined rather
// than breaking the agent's session.
export const recordRunEvent = async (
  run: RunRef,
  event: HookEvent,
  deps: HookDeps,
  allowed: (state: State | null) => boolean = () => true,
): Promise<Event | undefined> => {
  try {
    const stored = await appendRunEventIf(
      deps.storage,
      run,
      { ...event, source: "hooks" },
      allowed,
    );
    if (stored.ok) return stored.value.event;
    if (stored.error === "condition-failed") return undefined;
    deps.log.warn({ error: stored.error }, `${event.type} not recorded`);
  } catch (error) {
    deps.log.warn({ err: error }, `${event.type} not recorded`);
  }
  return undefined;
};

// Stores an event from the agent's hooks in the run the session belongs to. Undefined when the
// session is no run's, or when the event could not be stored, which is logged.
export const recordSessionEvent = async (
  session: Readonly<{ agent: AgentType; sessionId: string }>,
  event: HookEvent,
  deps: HookDeps,
): Promise<Readonly<{ run: RunRef; event: Event }> | undefined> => {
  const run = await findSessionRun(session, deps);
  if (run === undefined) return undefined;
  const stored = await recordRunEvent(run, event, deps);
  return stored === undefined ? undefined : { run, event: stored };
};

export const parseStdin = <T>(stdin: string, schema: z.ZodType<T>): Result<T> => {
  const json = parseJson(stdin);
  if (!json.ok) return { ok: false, error: `hook input: ${json.error}` };
  const parsed = schema.safeParse(json.value);
  return parsed.success
    ? { ok: true, value: parsed.data }
    : { ok: false, error: z.prettifyError(parsed.error) };
};

// The agent ends the turn on empty output, and keeps going with `reason` on a block (Claude and Codex agree).
export const stopReply = (reply: HookReply): string =>
  reply.kind === "allow" ? "" : `${JSON.stringify({ decision: "block", reason: reply.message })}\n`;

type NoReplyHook<AgentInput, HandlerInput> = Readonly<{
  stdin: string;
  deps: HookDeps;
  // the hook's name in log lines
  event: string;
  schema: z.ZodType<AgentInput>;
  toHandlerInput: (parsed: AgentInput) => HandlerInput;
  handler: Readonly<{ name: string; run: (input: HandlerInput, deps: HookDeps) => Promise<void> }>;
}>;

// For hooks that send the agent no reply (SessionStart, StopFailure). Bad input or a failing handler
// is only logged: a hook that throws could break the session.
export const runNoReplyHook = async <AgentInput, HandlerInput>(
  hook: NoReplyHook<AgentInput, HandlerInput>,
): Promise<string> => {
  const { deps, event, handler } = hook;
  const parsed = parseStdin(hook.stdin, hook.schema);
  if (!parsed.ok) {
    deps.log.warn({ error: parsed.error }, `${event} ignored: hook input not understood`);
    return "";
  }
  await handler.run(hook.toHandlerInput(parsed.value), deps).catch((error: unknown) => {
    deps.log.error({ err: error }, `${event}: ${handler.name} failed`);
  });
  return "";
};

// The hooks that only observe or nudge, as `event:handler`. Each is marked `advisory: true` where it
// is defined, and an error in one lets the agent go on. Every other hook is a safety hook: an error
// in it refuses the tool call, or the end of a run session's turn. docs/guide/06-concepts.md lists both.
export const ADVISORY_HOOKS = [
  "pre-tool-use:record-resumed",
  "pre-tool-use:question-notice",
  "stop:offer-learn",
  "session-start:link-session",
  "post-tool-use:answer-notice",
  "stop-failure:resume-after-limit",
  "stop-failure:record-agent-error",
] as const;

const errorText = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

type Named = Readonly<{ name: string; advisory?: true }>;

// What a safety PreToolUse handler answers when it could not decide: no.
export const guardFailed = (handler: string, error: unknown): ToolVerdict => ({
  kind: "deny",
  message:
    `bendit-flow's ${handler} guard failed (${errorText(error)}), so this call was refused. ` +
    "Try it again; if it keeps failing, stop and tell the user to run `bendit-flow doctor`.",
});

// A PreToolUse input the adapter cannot read: a safety handler refuses it, an advisory one lets it by.
export const unreadToolUse = (handler: Named, error: string, deps: HookDeps): string => {
  if (handler.advisory === true) {
    deps.log.warn({ error }, `pre-tool-use allowed: ${handler.name} could not read its input`);
    return "";
  }
  deps.log.error({ error }, `pre-tool-use refused: ${handler.name} could not read its input`);
  return preToolUseReply(guardFailed(handler.name, `hook input not understood: ${error}`));
};

const ALLOW_STOP: HookReply = { kind: "allow" };

// A Stop handler that failed. Outside a run, or for an advisory handler, the turn ends. A run
// session's turn is refused, since work may still be owed; once a stop hook has sent the agent back
// this turn, a second refusal could trap the session, so the turn ends and the error is logged.
export const stopFailed = (
  handler: Named,
  stopHookActive: boolean,
  deps: HookDeps,
  error: unknown,
): HookReply => {
  if (handler.advisory === true || !deps.env.BENDIT_FLOW_RUN_ID) {
    deps.log.error({ err: error }, `stop allowed: ${handler.name} failed`);
    return ALLOW_STOP;
  }
  if (stopHookActive) {
    deps.log.error({ err: error }, `stop allowed after one refusal: ${handler.name} failed again`);
    return ALLOW_STOP;
  }
  deps.log.error({ err: error }, `stop refused: ${handler.name} failed`);
  return {
    kind: "continue",
    message:
      `bendit-flow's ${handler.name} check failed (${errorText(error)}), so it cannot tell whether ` +
      "this run still owes work, and the turn was not ended. Run `bendit-flow orchestrate next` for " +
      "the run and do what it prints; if that fails too, tell the user, then stop.",
  };
};

// Whether a Stop input the adapter could not read says a stop hook already sent the agent back.
export const readStopHookActive = (stdin: string): boolean => {
  const json = parseJson(stdin);
  return z.looseObject({ stop_hook_active: z.literal(true) }).safeParse(json.ok ? json.value : null)
    .success;
};

// A Stop input the adapter cannot read is a failure of the handler it was meant for.
export const unreadStop = (
  handler: StopHandler,
  stdin: string,
  error: string,
  deps: HookDeps,
): string =>
  stopReply(
    stopFailed(handler, readStopHookActive(stdin), deps, `hook input not understood: ${error}`),
  );

// The agent runs its own permission prompt on empty output, so a call is never answered "allow".
export const preToolUseReply = (verdict: ToolVerdict): string =>
  verdict.kind === "allow"
    ? ""
    : `${JSON.stringify({
        hookSpecificOutput: {
          hookEventName: "PreToolUse",
          permissionDecision: "deny",
          permissionDecisionReason: verdict.message,
        },
      })}\n`;
