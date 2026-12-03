import { benditFlowHome, findRoot, type IStorage, type Result } from "@bendit-flow/sdk";
import { belongsTo, withStorage } from "@bendit-flow/sdk/internal";
import { Command } from "@commander-js/extra-typings";
import {
  apiErrorText,
  benditFlowClient,
  ensureServer,
  fail,
  isRunId,
  withIdHint,
} from "./client.ts";

// RUN is a run id, else the name of a run in this checkout. Neither lookup needs the run's
// folder, so a run whose folder was deleted by hand is still found.
export const findRunToRemove = async (
  storage: IStorage,
  run: string,
  cwd: string,
): Promise<Result<string>> => {
  if ((await storage.runs.findRun(run)) !== undefined) return { ok: true, value: run };
  const root = await findRoot(cwd);
  if (!root.ok) return { ok: false, error: `no run with id ${run}, and ${root.error}` };
  const named = await storage.runs.findRunsByName(run);
  const owned = await Promise.all(named.map((candidate) => belongsTo(candidate, root.value)));
  const found = named.find((_candidate, index) => owned[index]);
  if (found === undefined) {
    return { ok: false, error: `no run named "${run}" in ${root.value}, and no run with that id` };
  }
  return { ok: true, value: found.id };
};

export const rmCommand = () =>
  new Command("rm")
    .description(
      "Delete a finished run: its record, its .bendit-flow folder and any session left open",
    )
    .argument("[run]", "run name in this repo, or a run id")
    .option("--run-id <id>", "remove by run id instead of name")
    .action(async (run, opts) => {
      // An id goes to the server as it is, which knows every run, queued ones too.
      const given = opts.runId ?? (isRunId(run) ? run : undefined);
      if (given === undefined && run === undefined)
        return fail("no run: pass a run name or --run-id");
      const id =
        given !== undefined
          ? { ok: true as const, value: given }
          : await withStorage(benditFlowHome(), (storage) =>
              findRunToRemove(storage, run as string, process.cwd()),
            );
      if (!id.ok) return fail(withIdHint(id.error));
      await ensureServer();
      const removed = await benditFlowClient().removeRun(id.value);
      if (!removed.ok) return fail(apiErrorText(removed.error));
      console.log(`removed ${removed.value.removed}`);
    });
