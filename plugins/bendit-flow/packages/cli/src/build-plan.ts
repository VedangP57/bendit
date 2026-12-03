import { writePlanPage } from "@bendit-flow/core";
import { benditFlowHome, requireRun } from "@bendit-flow/sdk";
import { withStorage } from "@bendit-flow/sdk/internal";
import { Command } from "@commander-js/extra-typings";
import { fail } from "./client.ts";

export const buildPlanCommand = () =>
  new Command("build-plan")
    .description("Build a run's artifacts/plan.html from its plan.md and phase files")
    .argument("[name]", "run name in this repo (default: $BENDIT_FLOW_RUN_ID)")
    .option("--run-id <id>", "build by run id instead of name")
    .action(async (name, opts) => {
      const run = await withStorage(benditFlowHome(), (storage) =>
        requireRun({ storage, name, id: opts.runId, env: process.env, cwd: process.cwd() }),
      );
      if (!run.ok) return fail(run.error);
      try {
        console.log(await writePlanPage(run.value));
      } catch (error) {
        fail(error instanceof Error ? error : new Error(String(error)));
      }
    });
