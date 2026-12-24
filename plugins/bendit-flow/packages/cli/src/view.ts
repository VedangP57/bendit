import { benditFlowHome, pickRun } from "@bendit-flow/sdk";
import { withStorage } from "@bendit-flow/sdk/internal";
import { Command } from "@commander-js/extra-typings";
import { apiErrorText, benditFlowClient, ensureServer, fail, openForPerson } from "./client.ts";

export const viewCommand = () =>
  new Command("view")
    .description("Open a run's page, or the list of every run, in the browser")
    .argument(
      "[name]",
      "run name in this repo (default: $BENDIT_FLOW_RUN_ID, else the list of runs)",
    )
    .option("--run-id <id>", "view by run id instead of name")
    .option("--print", "print the page URL without opening it")
    .action(async (name, opts) => {
      const run = await withStorage(benditFlowHome(), (storage) =>
        pickRun({ storage, name, id: opts.runId, env: process.env, cwd: process.cwd() }),
      );
      if (!run.ok) return fail(run.error);
      await ensureServer();
      const client = benditFlowClient();
      const reply = await (run.value === undefined ? client.viewRuns() : client.view(run.value.id));
      if (!reply.ok) return fail(apiErrorText(reply.error));
      console.log(reply.value.view);
      openForPerson(reply.value.view, opts.print === true);
    });
