import { readClaudeDialog } from "@bendit-flow/core";
import type { ILogger, IStorage, ITerminalHost } from "@bendit-flow/sdk";
import { isCompiled, isRunLive } from "@bendit-flow/sdk/internal";
import { readStateOrNull } from "./delivery.ts";

// A session stopped at one of Claude's dialogs (folder trust, a new directory, a read outside the
// working directories, a tool's permission prompt) waits on a person, and no run event says so: a
// session at the trust screen has not even named its run. The server reads each live run's pane
// and, once one has sat at a dialog for DIALOG_MS, lists the run under "Needs you" with the
// dialog's first line. It only reads the pane; a person answers the dialog.
export const DIALOG_MS = 30_000;
export const WATCH_MS = 5_000;

export type WaitingDialog = Readonly<{ line: string; attach: string }>;

type Seen = { line: string; since: number };
const seen = new Map<string, Seen>();

export type DialogWatchDeps = Readonly<{
  storage: IStorage;
  host: ITerminalHost;
  now: () => number;
}>;

// The dialog a run's pane shows now, or null: a run that has ended, has no terminal yet, or whose
// session is gone shows none.
const paneDialog = async (
  deps: DialogWatchDeps,
  run: Readonly<{ id: string; name: string | null; terminal: string | null }>,
): Promise<string | null> => {
  if (run.terminal === null) return null;
  if (run.name !== null) {
    const state = await readStateOrNull(deps.storage, run.id);
    if (state !== null && !isRunLive(state.status)) return null;
  }
  const pane = deps.host.find(run.terminal);
  if (!(await pane.isAlive())) return null;
  const screen = await pane.capture();
  return screen.ok ? readClaudeDialog(screen.value) : null;
};

// One look at every run's pane. A run keeps the time its dialog was first seen while any dialog
// stays on screen, and forgets it as soon as none does.
export const watchDialogs = async (deps: DialogWatchDeps): Promise<void> => {
  const atDialog = new Set<string>();
  for (const run of await deps.storage.runs.listRuns()) {
    const line = await paneDialog(deps, run);
    if (line === null) continue;
    atDialog.add(run.id);
    const before = seen.get(run.id);
    seen.set(run.id, { line, since: before?.since ?? deps.now() });
  }
  for (const id of seen.keys()) if (!atDialog.has(id)) seen.delete(id);
};

// The dialog a run has waited at for DIALOG_MS or longer, with the command that attaches to it.
export const waitingDialog = (runId: string, now: number = Date.now()): WaitingDialog | null => {
  const found = seen.get(runId);
  if (found === undefined || now - found.since < DIALOG_MS) return null;
  const program = isCompiled ? "bendit-flow" : "bendit-flow-dev";
  return { line: found.line, attach: `${program} attach --run-id ${runId}` };
};

// For tests: each starts with nothing seen.
export const forgetDialogs = (): void => seen.clear();

let timer: Timer | undefined;
let watching = false;
let current: Promise<void> = Promise.resolve();

// The next look is scheduled only after this one ends, as session-sync does.
const watchThenWait = (deps: DialogWatchDeps, log: ILogger): void => {
  current = watchDialogs(deps)
    .catch((error: unknown) => log.error({ err: error }, "dialog watch failed"))
    .then(() => {
      if (watching) timer = setTimeout(watchThenWait, WATCH_MS, deps, log);
    });
};

export const startDialogWatch = (deps: DialogWatchDeps, log: ILogger): void => {
  watching = true;
  watchThenWait(deps, log);
};

export const stopDialogWatch = (): Promise<void> => {
  watching = false;
  clearTimeout(timer);
  timer = undefined;
  return current;
};
