import { realpathSync } from "node:fs";
import { chmod, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import {
  agentBinary,
  answerClaudeDialogs,
  installPlugin,
  type WorkflowAgent,
  WorkflowAgentSchema,
} from "@bendit-flow/core";
import { execWithTimeout, type Result } from "@bendit-flow/sdk";
import { isCompiled, VERSION } from "@bendit-flow/sdk/internal";
import { Command, InvalidArgumentError, Option } from "@commander-js/extra-typings";
import { fail } from "./client.ts";

// The custom parser replaces the one `.choices()` installs, so it validates the value itself.
const parseAgent = (
  value: string,
  previous: readonly WorkflowAgent[] = [],
): readonly WorkflowAgent[] => {
  const agent = WorkflowAgentSchema.safeParse(value);
  if (!agent.success) {
    throw new InvalidArgumentError(
      `expected ${WorkflowAgentSchema.options.join(" or ")}, got ${value}`,
    );
  }
  return [...previous, agent.data];
};

export const agentOption = (description: string) =>
  new Option("--agent <name>", description).argParser(parseAgent);

const DEV_PLUGIN =
  "bendit-flow-dev loads the plugin from this checkout: claude --plugin-dir PATH_TO_REPO";

type Env = Readonly<Record<string, string | undefined>>;

// An agent counts as installed when its CLI is on PATH.
export const agentsOnPath = (env: Env): readonly WorkflowAgent[] =>
  WorkflowAgentSchema.options.filter(
    (agent) => Bun.which(agentBinary(agent, env), { PATH: env.PATH ?? "" }) !== null,
  );

// No agent to move would leave the new binary without a matching plugin, so nothing runs.
export const updateAgents = (
  named: readonly WorkflowAgent[] | undefined,
  env: Env,
): Result<readonly WorkflowAgent[]> => {
  if (named !== undefined) return { ok: true, value: named };
  const found = agentsOnPath(env);
  if (found.length > 0) return { ok: true, value: found };
  return {
    ok: false,
    error: "found neither claude nor codex on PATH: install one, or name it with --agent",
  };
};

// installPlugin also throws: on a timeout, or on agent output it cannot parse.
const tryInstall = async (agent: WorkflowAgent, env: Env): Promise<Result<string, string>> => {
  const binary = agentBinary(agent, env);
  try {
    return await installPlugin(agent, binary, VERSION, execWithTimeout(120_000), process.cwd());
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    return { ok: false, error: `${binary} plugin install failed: ${message}` };
  }
};

// Every agent is tried, so one broken agent does not keep the others on the old plugin.
export const installAll = async (agents: readonly WorkflowAgent[], env: Env): Promise<number> => {
  const failed: WorkflowAgent[] = [];
  for (const agent of agents) {
    const result = await tryInstall(agent, env);
    if (result.ok) {
      console.log(result.value);
      continue;
    }
    console.error(result.error);
    failed.push(agent);
  }
  if (failed.length === 0) return 0;
  if (agents.length > 1) {
    console.error(
      `the bendit-flow plugin did not move for ${failed.join(" and ")}: limit it with --agent NAME`,
    );
  }
  return 1;
};

// Runs start Claude in panes nobody watches, so its one-time dialogs can be answered at install,
// but only when the person asks: the flags hide Claude's onboarding and auto-mode notices in every
// project on the machine.
const answerDialogs = async (env: Env, allowTrustWrites: boolean): Promise<void> => {
  if (!allowTrustWrites) {
    console.log(
      "Claude's first-run dialogs were left for you to answer in Claude. To have bendit-flow answer them in ~/.claude.json, run: bendit-flow plugin install --allow-trust-writes",
    );
    return;
  }
  const answered = await answerClaudeDialogs({ ...process.env, ...env });
  if (!answered.ok) console.error(`Claude's first-run dialogs stay unanswered: ${answered.error}`);
};

export type InstallOptions = Readonly<{ allowTrustWrites?: boolean }>;

// A bare call that finds no agent is not a failure: install.sh runs it on every machine, and a
// binary without an agent is still a working install.
export const installPlugins = async (
  named: readonly WorkflowAgent[] | undefined,
  env: Env,
  options: InstallOptions = {},
): Promise<number> => {
  const agents = named ?? agentsOnPath(env);
  if (agents.length === 0) {
    console.log("No claude or codex found. Install one, then run: bendit-flow plugin install");
    return 0;
  }
  if (agents.includes("claude")) await answerDialogs(env, options.allowTrustWrites === true);
  return installAll(agents, env);
};

export type PackageManager = "homebrew" | "npm";

// A binary Homebrew or npm put in place is theirs to replace and remove.
export const installedBy = (execPath: string): PackageManager | null => {
  if (execPath.includes("/Cellar/bendit-flow/")) return "homebrew";
  if (execPath.includes("/node_modules/bendit-flow-")) return "npm";
  return null;
};

// The two lines install.sh writes. An update runs plugin install in the new binary, so every
// update from any version leaves the shortcut a fresh install leaves. npm and Homebrew make
// bendit-flow-remote from their package, and their bin folder is theirs.
export const writeRemoteShortcut = async (execPath: string): Promise<void> => {
  if (installedBy(execPath) !== null) return;
  const shortcut = join(dirname(execPath), "bendit-flow-remote");
  await writeFile(shortcut, '#!/bin/sh\nexec "$(dirname "$0")/bendit-flow" --remote "$@"\n');
  await chmod(shortcut, 0o755);
};

export const pluginCommand = () =>
  new Command("plugin").description("Manage the bendit-flow agent plugin").addCommand(
    new Command("install")
      .description("Install the plugin at this binary's version, or move an installed one to it")
      .addOption(agentOption("claude or codex; repeat for both; default: every one found on PATH"))
      .option(
        "--allow-trust-writes",
        "also mark Claude's first-run dialogs answered in ~/.claude.json (machine-wide)",
      )
      .action(async ({ agent, allowTrustWrites }) => {
        if (!isCompiled) {
          // From source there is no plugin to install, but the first-run dialogs can still be
          // answered: the claude-config WARN names this command for that in dev.
          if (allowTrustWrites !== true) return fail(DEV_PLUGIN);
          const answered = await answerClaudeDialogs(process.env);
          if (!answered.ok) {
            return fail(`Claude's first-run dialogs stay unanswered: ${answered.error}`);
          }
          console.log(`${DEV_PLUGIN}. Claude's first-run dialogs are answered.`);
          return;
        }
        await writeRemoteShortcut(realpathSync(process.execPath));
        process.exitCode = await installPlugins(agent, process.env, {
          allowTrustWrites: allowTrustWrites === true,
        });
      }),
  );
