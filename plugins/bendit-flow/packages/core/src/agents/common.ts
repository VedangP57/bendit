import { setTimeout as sleep } from "node:timers/promises";
import {
  type AgentResult,
  type ILogger,
  type ITerminal,
  NonEmptyStringSchema,
  parseJson,
  type Result,
  type TerminalSpec,
  type ToolCall,
} from "@bendit-flow/sdk";
import * as z from "zod";

// An agent's TUI never returns while it is waiting for Enter to submit; the spike found 150ms reliable.
const SUBMIT_DELAY_MS = 150;

export const shellQuote = (arg: string): string => `'${arg.replaceAll("'", `'\\''`)}'`;

// A safety hook's command that refuses the call however it fails. The agent lets a call through
// when a hook exits with anything but 2 (a crash, a missing binary, a bad flag), so any other
// failing exit becomes 2 with a plain reason; the hook's own exit 2 and its stderr pass on as is.
// It also runs the guard under an alarm a little short of the hook's 30 s timeout (final security
// review, I2): a guard Claude Code stops at its timeout lets the call through, and a synchronous
// check cannot be cut short from inside. perl's alarm ends it with SIGALRM (exit 142), which
// refuses like any crash; with no perl the guard runs as before, capped by its size limits.
export const GUARD_ALARM_SECONDS = 25;
export const refuseOnCrash = (command: string, handler: string): string => {
  const reason = `bendit-flow: the ${handler} guard could not run (exit $s), so this call was refused.`;
  const timed =
    `if command -v perl >/dev/null 2>&1; then perl -e 'alarm shift; exec @ARGV or exit 127' ` +
    `${GUARD_ALARM_SECONDS} /bin/sh -c ${shellQuote(command)}; else ${command}; fi`;
  return `{ ${timed}; } || { s=$?; [ "$s" -eq 2 ] || echo "${reason}" >&2; exit 2; }`;
};

// A Result's value, or its error thrown: for a path that handles every failure in one catch.
export const unwrap = <T>(result: Result<T, unknown>): T => {
  if (result.ok) return result.value;
  throw result.error instanceof Error ? result.error : new Error(String(result.error));
};

export const typeLine = async (
  terminal: ITerminal,
  text: string,
  wait: (ms: number) => Promise<unknown> = sleep,
): Promise<Result<void>> => {
  const typed = await terminal.sendText(text);
  if (!typed.ok) return typed;
  await wait(SUBMIT_DELAY_MS);
  return terminal.sendKeys(["Enter"]);
};

// stdout/stderr can hold the agent's answer text, code, or secrets from the repo, so error
// messages carry only their size and a small prefix, never the full text.
export const summarize = (text: string): string =>
  `(${Buffer.byteLength(text)} bytes): ${text.length > 200 ? `${text.slice(0, 200)}…` : text}`;

export const parseJsonAnswer = <T>(
  agent: string,
  answer: string,
  outputFormat: z.ZodType<T>,
  sessionId: string,
): AgentResult<T> => {
  const json = parseJson(answer);
  if (!json.ok)
    return { ok: false, error: new Error(`${agent} result is not valid JSON`), sessionId };
  const parsed = outputFormat.safeParse(json.value);
  return parsed.success
    ? { ok: true, output: parsed.data, sessionId }
    : {
        ok: false,
        error: new Error(`${agent} result failed schema: ${parsed.error.message}`),
        sessionId,
      };
};

export const promptTerminal = async (
  terminal: ITerminal,
  text: string,
  log: ILogger,
): Promise<Result<void>> => {
  if (!(await terminal.isAlive())) {
    log.error({}, "prompt not sent: the session is not running");
    return { ok: false, error: "the agent's terminal is not running" };
  }
  const submitted = await typeLine(terminal, text);
  if (!submitted.ok) log.error({ err: submitted.error }, "prompt not sent");
  else log.info({ chars: text.length }, "prompt sent");
  return submitted;
};

export const stopTerminal = async (
  agent: string,
  terminal: ITerminal,
  log: ILogger,
): Promise<Result<void>> => {
  const result = await terminal.kill();
  if (result.ok) log.info({}, `${agent} session stopped`);
  else log.error({ err: result.error }, `${agent} session not stopped`);
  return result;
};

export const respawnAgent = async (
  agent: string,
  terminal: ITerminal,
  spec: Omit<TerminalSpec, "name">,
  log: ILogger,
): Promise<Result<void>> => {
  const respawned = await terminal.respawn(spec);
  if (respawned.ok) log.info({}, `${agent} relaunched in its pane`);
  else log.error({ err: respawned.error }, `${agent} not relaunched`);
  return respawned;
};

export const OTHER_TOOL: ToolCall = { kind: "other" };

export const QuestionInputSchema = z.looseObject({
  questions: z
    .array(
      z.looseObject({
        question: NonEmptyStringSchema,
        header: z.string().optional(),
        options: z.array(z.looseObject({ label: z.string() })).default([]),
      }),
    )
    .min(1),
});

export const parseQuestionCall = (toolInput: Readonly<Record<string, unknown>>): ToolCall => {
  const parsed = QuestionInputSchema.safeParse(toolInput);
  if (!parsed.success) return OTHER_TOOL;
  const questions = parsed.data.questions.map(({ question, header, options }) => ({
    question,
    ...(header === undefined ? {} : { header }),
    options: options.map((option) => option.label),
  }));
  return { kind: "question", questions };
};
