import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { type Check, type Exec, fail, ok, parseJson, type Result, warn } from "@bendit-flow/sdk";
import { isCompiled } from "@bendit-flow/sdk/internal";
import * as z from "zod";
import type { WorkflowAgent } from "./workflow/types.ts";

export const BENDIT_FLOW_REPO = "VedangP57/bendit";
// bendit-flow is one plugin of bendit's marketplace, so the two names differ.
const MARKETPLACE = "bendit";
const PLUGIN = "bendit-flow";

const ClaudePluginsSchema = z.array(
  z.object({
    id: z.string(),
    version: z.string(),
    enabled: z.boolean(),
    scope: z.string(),
    projectPath: z.string().optional(),
  }),
);

const CodexPluginsSchema = z.object({
  installed: z.array(
    z.object({
      name: z.string(),
      marketplaceName: z.string(),
      version: z.string(),
      enabled: z.boolean(),
    }),
  ),
});

const ClaudeMarketplacesSchema = z.array(
  z.object({ name: z.string(), repo: z.string().optional(), url: z.string().optional() }),
);

const CodexMarketplacesSchema = z.object({
  marketplaces: z.array(
    z.object({
      name: z.string(),
      marketplaceSource: z.object({ source: z.string() }).optional(),
    }),
  ),
});

const firstLine = (text: string): string => text.trim().split("\n")[0] ?? "";

// A project or local install counts only inside its own project.
export const enabledVersions = (
  agent: WorkflowAgent,
  listJson: string,
  root: string,
): readonly string[] => {
  const json: unknown = JSON.parse(listJson);
  if (agent === "codex") {
    return CodexPluginsSchema.parse(json)
      .installed.filter((p) => p.enabled && p.name === PLUGIN && p.marketplaceName === MARKETPLACE)
      .map((p) => p.version);
  }
  return ClaudePluginsSchema.parse(json)
    .filter((p) => p.enabled && p.id === "bendit-flow@bendit")
    .filter((p) => p.projectPath === undefined || p.projectPath === root)
    .map((p) => p.version);
};

const installFix = (agent: WorkflowAgent): string => `bendit-flow plugin install --agent ${agent}`;

export const pluginCheck = (
  agent: WorkflowAgent,
  binary: string,
  version: string,
  compiled = isCompiled,
): Check => ({
  name: `${agent}-plugin`,
  fix: [installFix(agent)],
  run: async ({ root, exec }) => {
    if (!compiled) return ok("dev: skills come from this checkout");
    const listed = await exec(binary, ["plugin", "list", "--json"], root);
    if (listed.code !== 0) return fail(`${agent} plugin list failed: ${firstLine(listed.stderr)}`);
    const versions = enabledVersions(agent, listed.stdout, root);
    if (versions.length === 0) return fail(`the bendit-flow plugin is not installed for ${agent}`);
    const other = versions.find((enabled) => enabled !== version);
    if (other === undefined) return ok(`bendit-flow ${version}`);
    return fail(`${agent} has bendit-flow ${other}; this binary is ${version}`, [
      installFix(agent),
      `bendit-flow update --agent ${agent}`,
    ]);
  },
});

const BenditPluginsSchema = z.array(
  z.looseObject({
    id: z.string(),
    version: z.string(),
    enabled: z.boolean(),
    installPath: z.string().optional(),
    projectPath: z.string().optional(),
  }),
);

const BENDIT_FIX = [
  "claude plugin marketplace add VedangP57/bendit",
  "claude plugin install bendit@bendit --scope project (in this repository), then run /bendit:doctor",
];

// The bendit install Claude turns on in this repository (a project install counts only here);
// null when the list cannot be read.
const findBendit = (listJson: string, root: string) => {
  const json = parseJson(listJson);
  const parsed = BenditPluginsSchema.safeParse(json.ok ? json.value : undefined);
  if (!parsed.success) return null;
  return parsed.data.find(
    (p) =>
      p.id === "bendit@bendit" &&
      p.enabled &&
      p.installPath !== undefined &&
      (p.projectPath === undefined || p.projectPath === root),
  );
};

// The oldest bendit bendit-flow can run with: its self-check prints a verdict per hook
// (selfcheck.py --json) from 0.6.0 on, and bendit and bendit-flow ship together from there.
const MIN_BENDIT = "0.6.0";
const UPDATE_BENDIT = "claude plugin update bendit@bendit";

// major.minor.patch of a version (a pre-release suffix ignored), or undefined when unreadable.
const versionParts = (version: string): readonly [number, number, number] | undefined => {
  const m = /^(\d+)\.(\d+)\.(\d+)/.exec(version);
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : undefined;
};

// Is VERSION older than MIN? An unreadable version is not called older: the self-check decides.
const olderThan = (version: string, min: string): boolean => {
  const a = versionParts(version);
  const b = versionParts(min);
  if (a === undefined || b === undefined) return false;
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return (a[i] ?? 0) < (b[i] ?? 0);
  return false;
};

// bendit's self-check as JSON (selfcheck.py --json): a verdict, and one row per hook with its
// tier (a required guard, or optional advice) and result. READY: every hook answered; DEGRADED:
// only optional advice hooks did not; BLOCKED: a guard is off or could not be checked.
const SelfcheckSchema = z.looseObject({
  verdict: z.enum(["READY", "DEGRADED", "BLOCKED"]),
  why: z.string(),
  hooks: z.array(
    z.looseObject({
      hook: z.string(),
      tier: z.string(),
      result: z.string(),
      error: z.string(),
      fix: z.string(),
    }),
  ),
});
type Selfcheck = z.infer<typeof SelfcheckSchema>;

const readSelfcheck = (stdout: string): Selfcheck | undefined => {
  try {
    const parsed = SelfcheckSchema.safeParse(JSON.parse(stdout));
    return parsed.success ? parsed.data : undefined;
  } catch {
    return undefined;
  }
};

const failingRows = (check: Selfcheck, tier: string): string =>
  check.hooks
    .filter((row) => row.tier === tier && row.result !== "ok")
    .map((row) => `${row.hook} (${row.result}): ${row.error}; fix: ${row.fix}`)
    .join("; ");

const SettingsSchema = z.looseObject({
  disableAllHooks: z.boolean().optional(),
  enabledPlugins: z.record(z.string(), z.unknown()).optional(),
});
type Layer = Readonly<{ where: string; settings: z.infer<typeof SettingsSchema> }>;

// A settings file Claude reads; a missing or unreadable one adds nothing, as for Claude.
const readLayer = async (where: string): Promise<Layer> => {
  const text = await readFile(where, "utf8").catch(() => "");
  const json = parseJson(text);
  return { where, settings: SettingsSchema.safeParse(json.ok ? json.value : {}).data ?? {} };
};

const MANAGED_SETTINGS =
  process.platform === "darwin"
    ? "/Library/Application Support/ClaudeCode/managed-settings.json"
    : "/etc/claude-code/managed-settings.json";

// The settings a session a run launches in ROOT starts with, lowest precedence first: user,
// project, local, the launch's own --settings, managed.
const launchLayers = async (
  root: string,
  env: Readonly<Record<string, string | undefined>>,
  launch: unknown,
): Promise<readonly Layer[]> => {
  const userDir = env.CLAUDE_CONFIG_DIR || join(env.HOME || homedir(), ".claude");
  const files = await Promise.all(
    [
      join(userDir, "settings.json"),
      join(root, ".claude", "settings.json"),
      join(root, ".claude", "settings.local.json"),
    ].map(readLayer),
  );
  const flag = { where: "the run's --settings", settings: SettingsSchema.parse(launch) };
  return [...files, flag, await readLayer(MANAGED_SETTINGS)];
};

// Why bendit's hooks would not run in a launched session with these settings, or undefined.
export const launchProblem = (layers: readonly Layer[]): string | undefined => {
  const hooksOff = layers.findLast((layer) => layer.settings.disableAllHooks !== undefined);
  if (hooksOff?.settings.disableAllHooks === true) {
    return `${hooksOff.where} sets disableAllHooks, so a launched session runs no hook at all`;
  }
  const enabled = layers.findLast(
    (layer) => layer.settings.enabledPlugins?.["bendit@bendit"] !== undefined,
  );
  if (enabled?.settings.enabledPlugins?.["bendit@bendit"] !== true) {
    const where = enabled?.where ?? "no settings";
    return `${where} leaves bendit@bendit out of enabledPlugins, so a launched session loads no bendit hook`;
  }
  return undefined;
};

// bendit-flow requires bendit: its guards must be live in every session a run launches. The row
// checks that Claude has bendit installed and on for this repository; that the settings a launched
// session starts with (user, project, local, the run's own --settings LAUNCH, managed) leave hooks on
// and bendit@bendit enabled; and that every bendit hook still starts: bendit's own self-check fires
// each one's probe. (selfcheck.py --session answers only for the window it runs in, not a session
// yet to launch.)
export const benditCheck = (
  binary: string,
  env: Readonly<Record<string, string | undefined>>,
  launch: unknown,
): Check => ({
  name: "bendit",
  fix: BENDIT_FIX,
  run: async ({ root, exec }) => {
    const listed = await exec(binary, ["plugin", "list", "--json"], root);
    if (listed.code !== 0) return fail(`claude plugin list failed: ${firstLine(listed.stderr)}`);
    const found = findBendit(listed.stdout, root);
    if (found === null)
      return fail("claude plugin list printed no list, so bendit cannot be found");
    if (found === undefined) {
      return fail(
        "bendit is not installed and on for this repository, so runs would have no guards",
      );
    }
    if (olderThan(found.version, MIN_BENDIT)) {
      return fail(
        `bendit ${found.version} is older than bendit-flow needs (${MIN_BENDIT} or newer); ` +
          `update bendit: ${UPDATE_BENDIT}`,
      );
    }
    const problem = launchProblem(await launchLayers(root, env, launch));
    if (problem !== undefined) return fail(problem);
    const selfcheck = `${found.installPath}/scripts/selfcheck.py`;
    const checked = await exec("python3", [selfcheck, "--json"], root);
    const result = readSelfcheck(checked.stdout);
    // No verdict to read is never a pass: an older bendit, a crash, a broken install.
    if (result === undefined) {
      return fail(
        `bendit ${found.version}: its self-check gave no verdict (exit ${checked.code}): ` +
          firstLine(checked.stdout || checked.stderr),
      );
    }
    if (result.verdict === "BLOCKED" || (result.verdict === "READY" && checked.code !== 0)) {
      return fail(
        `bendit ${found.version}: BLOCKED, ${result.why}: ` +
          (failingRows(result, "required") || firstLine(checked.stdout)),
      );
    }
    if (result.verdict === "DEGRADED") {
      return warn(
        `bendit ${found.version}: DEGRADED, every guard answered but an optional advice hook ` +
          `did not: ${failingRows(result, "optional")}`,
      );
    }
    return ok(
      `bendit ${found.version}: on for this repository and in launched sessions, every hook ` +
        "answered its self-check (READY). Its Stop gate and bendit-flow's share stop_hook_active: " +
        "after bendit-flow sends the agent back, bendit's gate still refuses the next stop when " +
        "code changed since its own last refusal, up to 3 refusals a turn; after that, or with " +
        "nothing new, it lets the turn end and tells the person",
    );
  },
});

// bendit's guards are Claude Code hooks; Codex cannot load them.
export const benditCodexCheck: Check = {
  name: "bendit",
  fix: ["run the workflow on Claude (agent: claude) to have bendit's guards"],
  run: async () =>
    warn("Codex sessions run without bendit's guards: bendit's hooks load only in Claude Code"),
};

// undefined: no marketplace named bendit; null: one exists but records no source.
const marketplaceSource = (agent: WorkflowAgent, listJson: string): string | null | undefined => {
  const json: unknown = JSON.parse(listJson);
  if (agent === "codex") {
    const found = CodexMarketplacesSchema.parse(json).marketplaces.find(
      (m) => m.name === MARKETPLACE,
    );
    return found === undefined ? undefined : (found.marketplaceSource?.source ?? null);
  }
  const found = ClaudeMarketplacesSchema.parse(json).find((m) => m.name === MARKETPLACE);
  return found === undefined ? undefined : (found.repo ?? found.url ?? null);
};

// bendit's marketplace serves bendit, bendit-web and bendit-flow. On Claude it is shared with the
// person's bendit, so bendit-flow adds it when it is missing, refreshes it when it is there, and
// never removes it: removing it would take bendit with it. Claude adds it with no ref, as bendit's
// own install does, so a Claude install always gets the version on main, the latest release
// (claudeTracksLatest refuses any other version before anything changes). On Codex the marketplace
// holds only bendit-flow (the repo's .agents/plugins/marketplace.json), so it is pinned at the
// binary's tag, and moving to another tag removes and re-adds it.
const addMarketplace = (agent: WorkflowAgent, tag: string): readonly string[] =>
  agent === "claude"
    ? ["plugin", "marketplace", "add", BENDIT_FLOW_REPO]
    : ["plugin", "marketplace", "add", BENDIT_FLOW_REPO, "--ref", tag];

const installSteps = (
  agent: WorkflowAgent,
  tag: string,
  marketplacePresent: boolean,
  pluginListed: boolean,
): readonly (readonly string[])[] => {
  if (agent === "codex") {
    const add = ["plugin", "add", PLUGIN, "--marketplace", MARKETPLACE];
    const repin = [["plugin", "marketplace", "remove", MARKETPLACE], addMarketplace(agent, tag)];
    return marketplacePresent ? [...repin, add] : [addMarketplace(agent, tag), add];
  }
  const install = pluginListed
    ? ["plugin", "update", "bendit-flow@bendit"]
    : ["plugin", "install", "bendit-flow@bendit"];
  return marketplacePresent
    ? [["plugin", "marketplace", "update", MARKETPLACE], install]
    : [addMarketplace(agent, tag), install];
};

// The version Claude would install: bendit-flow's plugin.json on main, read from the public repo.
export const MAIN_PLUGIN_URL = `https://raw.githubusercontent.com/${BENDIT_FLOW_REPO}/main/plugins/bendit-flow/.claude-plugin/plugin.json`;

export type LatestVersion = () => Promise<Result<string, string>>;

const MainPluginSchema = z.looseObject({ version: z.string() });

// BENDIT_FLOW_MAIN_URL points it elsewhere (tests point it at a local server). Any failure is an
// error, never a guess: the caller refuses on it.
export const latestFlowVersion =
  (env: Readonly<Record<string, string | undefined>> = process.env): LatestVersion =>
  async () => {
    const url = env.BENDIT_FLOW_MAIN_URL || MAIN_PLUGIN_URL;
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(15_000) });
      if (!response.ok)
        return { ok: false, error: `could not read ${url}: HTTP ${response.status}` };
      const parsed = MainPluginSchema.safeParse(await response.json());
      if (!parsed.success) return { ok: false, error: `${url} names no version` };
      return { ok: true, value: parsed.data.version };
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      return { ok: false, error: `could not read ${url}: ${message}` };
    }
  };

// Refuses, before anything changes, a version a Claude install could not match: Claude installs
// bendit-flow from bendit's unpinned marketplace, which always gives the latest release.
export const claudeTracksLatest = async (
  version: string,
  latest: LatestVersion,
): Promise<Result<string, string>> => {
  const main = await latest();
  if (!main.ok) {
    return {
      ok: false,
      error: `${main.error}. bendit-flow checks which version Claude would install before it changes anything, so nothing was changed`,
    };
  }
  if (main.value === version) return main;
  return {
    ok: false,
    error:
      `bendit-flow ${version} cannot be installed for Claude: Claude installs bendit-flow from bendit's marketplace, which tracks the latest release, ${main.value}. ` +
      "Nothing was changed. Install the latest (unset BENDIT_FLOW_VERSION, or run bendit-flow update), or limit it to Codex (BENDIT_FLOW_AGENTS=codex, or --agent codex)",
  };
};

const isListed = (agent: WorkflowAgent, listJson: string): boolean => {
  const json: unknown = JSON.parse(listJson);
  if (agent === "codex") {
    return CodexPluginsSchema.parse(json).installed.some(
      (p) => p.name === PLUGIN && p.marketplaceName === MARKETPLACE,
    );
  }
  return ClaudePluginsSchema.parse(json).some((p) => p.id === "bendit-flow@bendit");
};

const wrongVersion = (agent: WorkflowAgent, found: readonly string[], version: string): string =>
  `the bendit marketplace gave ${agent} bendit-flow ${found.length > 0 ? found.join(", ") : "nothing"}, not this binary's ${version}. ` +
  (agent === "claude"
    ? "bendit-flow never removes that marketplace, because bendit installs from it too: if it is pinned to another tag, move it yourself with claude plugin marketplace."
    : "Run bendit-flow plugin install --agent codex again.");

// owner/repo, a GitHub HTTPS or SSH URL, with an optional .git and #ref. Anything else, such as a
// fork or another host, is not this repo.
const GITHUB_SOURCE =
  /^(?:https:\/\/github\.com\/|git@github\.com:)?([\w.-]+\/[\w.-]+?)(?:\.git)?\/?(?:#.*)?$/;

const isBenditFlowRepo = (source: string): boolean =>
  GITHUB_SOURCE.exec(source)?.[1]?.toLowerCase() === BENDIT_FLOW_REPO.toLowerCase();

type Run = (args: readonly string[]) => Promise<Result<string, string>>;

const runner =
  (binary: string, exec: Exec, cwd: string): Run =>
  async (args) => {
    const result = await exec(binary, args, cwd);
    return result.code === 0
      ? { ok: true, value: result.stdout }
      : { ok: false, error: `${binary} ${args.join(" ")} failed: ${firstLine(result.stderr)}` };
  };

// Returns whether this repo's marketplace is present. A source that cannot be identified may be
// another team's marketplace, so it is an error and nothing is installed from it.
const ownMarketplace = async (agent: WorkflowAgent, run: Run): Promise<Result<boolean, string>> => {
  const markets = await run(["plugin", "marketplace", "list", "--json"]);
  if (!markets.ok) return markets;
  const source = marketplaceSource(agent, markets.value);
  if (source === undefined) return { ok: true, value: false };
  if (source === null || !isBenditFlowRepo(source)) {
    return { ok: false, error: `a marketplace named bendit points at ${source}; remove it first` };
  }
  return { ok: true, value: true };
};

// Adds or refreshes bendit's marketplace, installs or updates bendit-flow from it, then checks the
// agent now has this binary's version on. Claude's marketplace is never removed (see addMarketplace).
export const installPlugin = async (
  agent: WorkflowAgent,
  binary: string,
  version: string,
  exec: Exec,
  cwd: string,
  latest: LatestVersion = latestFlowVersion(),
): Promise<Result<string, string>> => {
  const run = runner(binary, exec, cwd);
  const listed = await run(["plugin", "list", "--json"]);
  if (!listed.ok) return listed;
  const versions = enabledVersions(agent, listed.value, cwd);
  if (versions.length > 0 && versions.every((v) => v === version)) {
    return { ok: true, value: `bendit-flow ${version} is already installed for ${agent}` };
  }
  if (agent === "claude") {
    const tracked = await claudeTracksLatest(version, latest);
    if (!tracked.ok) return tracked;
  }
  const own = await ownMarketplace(agent, run);
  if (!own.ok) return own;
  for (const args of installSteps(agent, `v${version}`, own.value, isListed(agent, listed.value))) {
    const step = await run(args);
    if (!step.ok) return step;
  }
  const after = await run(["plugin", "list", "--json"]);
  if (!after.ok) return after;
  const now = enabledVersions(agent, after.value, cwd);
  if (now.length === 0 || now.some((v) => v !== version)) {
    return { ok: false, error: wrongVersion(agent, now, version) };
  }
  return {
    ok: true,
    value: `installed bendit-flow ${version} for ${agent}; running sessions keep the old skills until /reload-plugins or a restart`,
  };
};

const isInstalled = (agent: WorkflowAgent, listJson: string): boolean => {
  const json: unknown = JSON.parse(listJson);
  if (agent === "codex") {
    return CodexPluginsSchema.parse(json).installed.some(
      (p) => p.name === PLUGIN && p.marketplaceName === MARKETPLACE,
    );
  }
  return ClaudePluginsSchema.parse(json).some(
    (p) => p.id === "bendit-flow@bendit" && p.scope === "user",
  );
};

const removeCommand = (agent: WorkflowAgent): readonly string[] =>
  agent === "claude"
    ? ["plugin", "uninstall", "bendit-flow@bendit"]
    : ["plugin", "remove", "bendit-flow@bendit"];

// The marketplace is checked first, so a bendit-flow plugin from someone else's marketplace stays.
// Only the bendit-flow plugin goes: bendit's marketplace stays, since bendit installs from it too.
export const uninstallPlugin = async (
  agent: WorkflowAgent,
  binary: string,
  exec: Exec,
  cwd: string,
): Promise<Result<string, string>> => {
  const run = runner(binary, exec, cwd);
  const own = await ownMarketplace(agent, run);
  if (!own.ok) return own;
  const listed = await run(["plugin", "list", "--json"]);
  if (!listed.ok) return listed;
  const installed = isInstalled(agent, listed.value);
  if (!installed) return { ok: true, value: `${agent} has no bendit-flow plugin` };
  const removed = await run(removeCommand(agent));
  if (!removed.ok) return removed;
  return {
    ok: true,
    value: `removed the bendit-flow plugin from ${agent}; kept the bendit marketplace, which bendit installs from`,
  };
};
