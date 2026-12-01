import { existsSync, realpathSync } from "node:fs";
import { chmod, readFile, rename, rm, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, relative } from "node:path";
import { createInterface } from "node:readline/promises";
import {
  agentBinary,
  BENDIT_FLOW_REPO,
  uninstallPlugin,
  type WorkflowAgent,
} from "@bendit-flow/core";
import {
  benditFlowHome,
  execWithTimeout,
  type Result,
  spawnInteractive,
  toolPath,
} from "@bendit-flow/sdk";
import { isCompiled, VERSION } from "@bendit-flow/sdk/internal";
import { Command } from "@commander-js/extra-typings";
import * as z from "zod";
import { fail, runningServer, stopServer, updateWarning } from "./client.ts";
import {
  agentOption,
  agentsOnPath,
  installedBy,
  type PackageManager,
  updateAgents,
} from "./plugin.ts";

const PLATFORMS: Readonly<Record<string, string>> = { darwin: "darwin", linux: "linux" };
const ARCHES: Readonly<Record<string, string>> = { arm64: "arm64", x64: "x64" };

export const assetName = (platform: string, arch: string): string => {
  const os = PLATFORMS[platform];
  const cpu = ARCHES[arch];
  if (os === undefined || cpu === undefined) {
    throw new Error(`no bendit-flow build for ${platform}-${arch}`);
  }
  return `bendit-flow-${os}-${cpu}`;
};

const ReleasesSchema = z.array(
  z.object({
    tag_name: z.string(),
    draft: z.boolean(),
    prerelease: z.boolean(),
    assets: z.array(z.object({ name: z.string(), url: z.string() })),
  }),
);
type Releases = z.infer<typeof ReleasesSchema>;

// GitHub lists releases newest first, so the first match is the newest. bendit and bendit-flow
// share one release tag, and a release that ships only bendit carries no bendit-flow build, so a
// release counts only when it has both this machine's build and the checksums.txt that vouches for it.
export const pickRelease = (
  releasesJson: unknown,
  asset: string,
  preRelease: boolean,
): string | null =>
  ReleasesSchema.parse(releasesJson).find(
    (r) =>
      !r.draft &&
      (preRelease || !r.prerelease) &&
      r.assets.some((a) => a.name === asset) &&
      r.assets.some((a) => a.name === "checksums.txt"),
  )?.tag_name ?? null;

// checksums.txt is `shasum -a 256` output: "HASH  NAME" per line.
export const checksumFor = (checksums: string, asset: string): string | null =>
  checksums
    .split("\n")
    .map((line) => line.trim().split(/\s+/))
    .find(([, name]) => name === asset)?.[0] ?? null;

const DEV_UPDATE = "bendit-flow-dev is this checkout: run git pull";

export type ManagedUpdate = Readonly<{ upgrade: readonly [string, ...string[]]; binary: string }>;

// binary is the path that holds the upgraded bendit-flow. Homebrew removes the old version's Cellar
// folder, so its opt link is the path that follows the upgrade; npm replaces the file in place.
export const managedUpdate = (
  manager: PackageManager,
  execPath: string,
  preRelease: boolean,
): Result<ManagedUpdate> => {
  if (manager === "npm") {
    const tag = preRelease ? "next" : "latest";
    const upgrade = ["npm", "install", "-g", `bendit-flow@${tag}`] as const;
    return { ok: true, value: { upgrade, binary: execPath } };
  }
  if (preRelease) {
    return {
      ok: false,
      error:
        "Homebrew ships stable releases only: drop --pre-release, or install bendit-flow with npm",
    };
  }
  const prefix = execPath.slice(0, execPath.indexOf("/Cellar/bendit-flow/"));
  return {
    ok: true,
    value: {
      upgrade: ["brew", "upgrade", "bendit-flow"],
      binary: `${prefix}/opt/bendit-flow/bin/bendit-flow`,
    },
  };
};

const MANAGED_UNINSTALL: Readonly<Record<PackageManager, string>> = {
  homebrew: "brew uninstall bendit-flow",
  npm: "npm rm -g bendit-flow",
};

// Homebrew links bin/bendit-flow to its Cellar, so the real path is the one that names the manager.
const realExecPath = (): string => realpathSync(process.execPath);
const DEV_UNINSTALL = "bendit-flow-dev is this checkout: there is nothing to uninstall";

const ghAuthToken = (): string | null => {
  const result = Bun.spawnSync([toolPath("gh"), "auth", "token"], {
    stdout: "pipe",
    stderr: "ignore",
  });
  return result.success ? result.stdout.toString() : null;
};

// The repo is private, so every API call needs a token from someone who can see it.
export const githubToken = (
  env: Readonly<Record<string, string | undefined>>,
  gh: () => string | null = ghAuthToken,
): string | null => {
  const token = env.GH_TOKEN || env.GITHUB_TOKEN || gh()?.trim();
  return token ? token : null;
};

const authorization = (token: string | null): Record<string, string> =>
  token === null ? {} : { Authorization: `Bearer ${token}` };

// An asset's API URL redirects to storage that rejects a second credential, so the token goes
// only to the API and the redirect is followed without it.
const download = async (url: string, token: string | null): Promise<Uint8Array> => {
  const headers = { ...authorization(token), Accept: "application/octet-stream" };
  const first = await fetch(url, { headers, redirect: "manual" });
  const location = first.headers.get("location");
  const response =
    first.status >= 300 && first.status < 400 && location ? await fetch(location) : first;
  if (!response.ok) throw new Error(`${url}: HTTP ${response.status}`);
  return new Uint8Array(await response.arrayBuffer());
};

const sha256 = (bytes: Uint8Array): string =>
  new Bun.CryptoHasher("sha256").update(bytes).digest("hex");

export type UpdateTarget = Readonly<{
  execPath: string;
  releasesUrl: string;
  token: string | null;
  version: string;
}>;

type ReleaseSource = Omit<UpdateTarget, "token">;

const RELEASES_URL = `https://api.github.com/repos/${BENDIT_FLOW_REPO}/releases?per_page=30`;

const NO_ACCESS = `bendit-flow is private: run gh auth login with an account that can see ${BENDIT_FLOW_REPO}, or set GH_TOKEN`;

const assetUrl = (releases: Releases, tag: string, name: string): string => {
  const url = releases.find((r) => r.tag_name === tag)?.assets.find((a) => a.name === name)?.url;
  if (url === undefined) throw new Error(`release ${tag} has no ${name}`);
  return url;
};

// Returns the problem, or null once the new binary is in place. Nothing is written on a mismatch.
const replaceBinary = async (
  target: UpdateTarget,
  releases: Releases,
  tag: string,
  asset: string,
): Promise<string | null> => {
  const [binary, checksums] = await Promise.all([
    download(assetUrl(releases, tag, asset), target.token),
    download(assetUrl(releases, tag, "checksums.txt"), target.token).then((bytes) =>
      new TextDecoder().decode(bytes),
    ),
  ]);
  if (checksumFor(checksums, asset) !== sha256(binary)) {
    return `checksum mismatch for ${asset}; the installed bendit-flow is unchanged`;
  }
  // Renaming over the running file is safe on macOS and Linux: the process keeps its open copy.
  const next = `${target.execPath}.new`;
  await writeFile(next, binary);
  await chmod(next, 0o755);
  await rename(next, target.execPath);
  return null;
};

// binaryReady: the newest release is in place at execPath, whatever the plugin install did.
export type UpdateOutcome = Readonly<{ code: number; binaryReady: boolean }>;

const failed = (message: string): UpdateOutcome => {
  console.error(message);
  return { code: 1, binaryReady: false };
};

// Only the agents the user named go along: the new binary picks the rest, since it alone knows
// every agent its release supports.
const installPluginWith = (
  binary: string,
  named: readonly WorkflowAgent[] | undefined,
): Promise<number> =>
  spawnInteractive(
    binary,
    ["plugin", "install", ...(named ?? []).flatMap((agent) => ["--agent", agent])],
    { cwd: process.cwd() },
  );

// Returns the exit code. The plugin install runs in target.execPath after the swap: the new binary
// knows its own version, which this process does not.
export const runUpdate = async (
  target: UpdateTarget,
  named: readonly WorkflowAgent[] | undefined,
  preRelease: boolean,
): Promise<UpdateOutcome> => {
  const asset = assetName(process.platform, process.arch);
  const listed = await fetch(target.releasesUrl, {
    headers: { ...authorization(target.token), Accept: "application/vnd.github+json" },
  });
  if (!listed.ok) {
    const hint = listed.status === 404 || listed.status === 401 ? `\n${NO_ACCESS}` : "";
    return failed(`could not list releases: HTTP ${listed.status}${hint}`);
  }
  const releases = ReleasesSchema.parse(await listed.json());
  const tag = pickRelease(releases, asset, preRelease);
  if (tag === null) return failed(`no release has ${asset}`);
  // Not newer is not the same tag: a pre-release is ahead of the newest stable release.
  if (Bun.semver.order(tag.slice(1), target.version) <= 0) {
    console.log(`bendit-flow ${target.version} is up to date: the newest release is ${tag}`);
  } else {
    const problem = await replaceBinary(target, releases, tag, asset);
    if (problem !== null) return failed(problem);
    console.log(`bendit-flow ${target.version} replaced by ${tag}`);
  }
  const code = await installPluginWith(target.execPath, named);
  return { code, binaryReady: true };
};

// Runs Homebrew or npm, then the plugin install in the upgraded binary.
const runManagedUpdate = async (
  update: ManagedUpdate,
  named: readonly WorkflowAgent[] | undefined,
): Promise<UpdateOutcome> => {
  const [command, ...args] = update.upgrade;
  const upgraded = await spawnInteractive(command, args, { cwd: process.cwd() });
  if (upgraded !== 0) return failed(`${update.upgrade.join(" ")} exited with ${upgraded}`);
  return { code: await installPluginWith(update.binary, named), binaryReady: true };
};

// Only the release download needs the token, so a Homebrew or npm update works without gh.
const update = async (
  named: readonly WorkflowAgent[] | undefined,
  preRelease: boolean,
  source: ReleaseSource,
  env: Readonly<Record<string, string | undefined>>,
): Promise<UpdateOutcome> => {
  const execPath = realpathSync(source.execPath);
  const manager = installedBy(execPath);
  if (manager === null) return runUpdate({ ...source, token: githubToken(env) }, named, preRelease);
  const managed = managedUpdate(manager, execPath, preRelease);
  return managed.ok ? runManagedUpdate(managed.value, named) : failed(managed.error);
};

export type UpdateRequest = Readonly<{
  agent: readonly WorkflowAgent[] | undefined;
  preRelease: boolean;
  env: Readonly<Record<string, string | undefined>>;
  // The release this binary updates from; built from this process when absent.
  target?: ReleaseSource;
}>;

// The update command without the restart warning, which the action prints once the binary is ready.
export const updateBenditFlow = async (
  { agent, preRelease, env, target }: UpdateRequest,
  compiled: boolean = isCompiled,
): Promise<UpdateOutcome> => {
  if (!compiled) return failed(DEV_UPDATE);
  // Checked before the download, so no binary moves when there is no plugin to move with it.
  const agents = updateAgents(agent, env);
  if (!agents.ok) return failed(agents.error);
  const from = target ?? {
    releasesUrl: RELEASES_URL,
    execPath: process.execPath,
    version: VERSION,
  };
  return update(agent, preRelease, from, env);
};

export const updateCommand = () =>
  new Command("update")
    .description(
      "Install the newest bendit-flow release (through Homebrew or npm if they installed it), move the plugin to it, and warn when a running server needs a restart",
    )
    .option("--pre-release", "take the newest release of any kind, not only stable")
    .addOption(agentOption("claude or codex; repeat for both; default: every one found on PATH"))
    .action(async ({ agent, preRelease }) => {
      const { code, binaryReady } = await updateBenditFlow({
        agent,
        preRelease: preRelease === true,
        env: process.env,
      });
      process.exitCode = code;
      if (!binaryReady) return;
      // The server keeps running the binary it started from. Whatever started it restarts it:
      // a restart from here would take a server away from systemd or the terminal that runs it.
      const running = await runningServer();
      if (running !== null) console.error(updateWarning(running.pid));
    });

// Must match the line install.sh appends to the shell's rc file.
const PATH_LINE =
  'case ":$PATH:" in *":$HOME/.bendit-flow/bin:"*) ;; *) export PATH="$HOME/.bendit-flow/bin:$PATH" ;; esac';

const RC_FILES = [".zshrc", ".bashrc", ".profile"] as const;

export type InstallPaths = Readonly<{
  execPath: string | null;
  installDir: string;
  rcFiles: readonly string[];
}>;

const isInside = (path: string, dir: string): boolean => !relative(dir, path).startsWith("..");

// install.sh writes a blank line before the PATH line, so both go.
const withoutPathLine = (text: string): string =>
  text
    .replace(`\n${PATH_LINE}\n`, "")
    .split("\n")
    .filter((line) => line !== PATH_LINE)
    .join("\n");

const removePathLine = async (rc: string): Promise<boolean> => {
  const text = await readFile(rc, "utf8").catch(() => null);
  if (text === null || !text.includes(PATH_LINE)) return false;
  await writeFile(rc, withoutPathLine(text));
  return true;
};

// Returns what it removed, one line each. A null execPath keeps the binary. The bendit-flow-remote
// install.sh writes beside the binary goes with it.
export const removeInstall = async ({
  execPath,
  installDir,
  rcFiles,
}: InstallPaths): Promise<readonly string[]> => {
  const outside = execPath === null || isInside(execPath, installDir) ? [] : [execPath];
  const shortcut = outside
    .map((path) => join(dirname(path), "bendit-flow-remote"))
    .filter((path) => existsSync(path));
  const binary = [...outside, ...shortcut];
  for (const path of [...binary, installDir]) await rm(path, { recursive: true, force: true });
  const cleaned: string[] = [];
  for (const rc of rcFiles) if (await removePathLine(rc)) cleaned.push(rc);
  return [
    ...[...binary, installDir].map((path) => `removed ${path}`),
    ...cleaned.map((rc) => `removed the bendit-flow PATH line from ${rc}`),
  ];
};

// Without a terminal to answer, the plugin stays.
const askYes = async (question: string): Promise<boolean> => {
  if (process.stdin.isTTY !== true) return false;
  const prompt = createInterface({ input: process.stdin, output: process.stdout });
  const answer = await prompt.question(question).finally(() => prompt.close());
  return /^y(es)?$/i.test(answer.trim());
};

// An agent that is not installed has no plugin to remove.
const removePlugins = async (): Promise<boolean> => {
  for (const agent of agentsOnPath(process.env)) {
    const binary = agentBinary(agent, process.env);
    const result = await uninstallPlugin(agent, binary, execWithTimeout(120_000), process.cwd());
    if (!result.ok) {
      fail(result.error);
      return false;
    }
    console.log(result.value);
  }
  return true;
};

const uninstall = async (plugin: boolean | undefined): Promise<void> => {
  const home = benditFlowHome();
  const running = await runningServer(home);
  if (running !== null) {
    await stopServer(running.pid);
    console.log(
      `stopped the bendit-flow server (pid ${running.pid}); its tmux sessions keep running`,
    );
  }
  const withPlugin =
    plugin ?? (await askYes("Also remove the bendit-flow plugin from claude and codex? [y/N] "));
  // Stops before the binary goes, so a failed plugin removal can be run again.
  if (withPlugin && !(await removePlugins())) return;
  const rcFiles = RC_FILES.map((name) => join(homedir(), name));
  // Always install.sh's folder, never BENDIT_FLOW_HOME: that can point anywhere, even at $HOME.
  const installDir = join(homedir(), ".bendit-flow");
  const manager = installedBy(realExecPath());
  const execPath = manager === null ? process.execPath : null;
  for (const line of await removeInstall({ execPath, installDir, rcFiles })) console.log(line);
  if (!withPlugin) console.log("kept the bendit-flow plugin");
  if (manager !== null)
    console.log(`bendit-flow came from ${manager}: run ${MANAGED_UNINSTALL[manager]}`);
};

export const uninstallCommand = () =>
  new Command("uninstall")
    .description(
      "Remove bendit-flow from this machine; asks whether to remove the agent plugin too",
    )
    .option("--plugin", "also remove the bendit-flow plugin from claude and codex, without asking")
    .option("--no-plugin", "keep the bendit-flow plugin, without asking")
    .action(async ({ plugin }) => {
      if (!isCompiled) return fail(DEV_UNINSTALL);
      await uninstall(plugin).catch((error: unknown) =>
        fail(error instanceof Error ? error : String(error)),
      );
    });
