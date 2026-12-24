import { agentBinary, claudeArgs, type WorkflowAgent } from "@bendit-flow/core";
import { benditFlowHome, spawnInteractive } from "@bendit-flow/sdk";
import { devPluginDir, prependPath, selfArgv, writeShim } from "@bendit-flow/sdk/internal";
import { Command } from "@commander-js/extra-typings";

const pluginArgs = (agent: WorkflowAgent): readonly string[] => {
  const dir = devPluginDir();
  return agent === "claude" && dir !== undefined ? claudeArgs({ pluginDir: dir }) : [];
};

// Opens the agent with this program as its `bendit-flow`.
export const agentCommand = (agent: WorkflowAgent) =>
  new Command(agent)
    .description(`Open ${agent} with this bendit-flow as the session's bendit-flow command`)
    .argument("[args...]", `arguments passed to ${agent} unchanged`)
    .allowUnknownOption()
    .passThroughOptions()
    .helpOption(false)
    .action(async (args) => {
      const shimDir = writeShim(selfArgv(), benditFlowHome());
      const binary = agentBinary(agent, process.env);
      process.exitCode = await spawnInteractive(binary, [...pluginArgs(agent), ...args], {
        cwd: process.cwd(),
        env: { PATH: prependPath(shimDir, process.env.PATH) },
      });
    });
