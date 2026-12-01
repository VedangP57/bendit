import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Exec, ExecResult } from "@bendit-flow/sdk";
import { evaluate, summarize, verdict } from "./doctor.ts";
import {
  benditCheck,
  benditCodexCheck,
  installPlugin,
  pluginCheck,
  uninstallPlugin,
} from "./plugin.ts";
import type { WorkflowAgent } from "./workflow/types.ts";

type Replies = Readonly<Record<string, Partial<ExecResult>>>;

// Answers each command by its args, joined with spaces; anything unlisted exits 0 with no output.
const recordingExec = (replies: Replies): { readonly exec: Exec; readonly calls: string[] } => {
  const calls: string[] = [];
  const exec: Exec = (_command, args) => {
    const key = args.join(" ");
    calls.push(key);
    return Promise.resolve({ code: 0, stdout: "", stderr: "", ...replies[key] });
  };
  return { exec, calls };
};

const LIST = "plugin list --json";
const MARKETS = "plugin marketplace list --json";

const claudeEntry = (version: string, extra: Record<string, unknown> = {}) => ({
  id: "bendit-flow@bendit",
  version,
  scope: "user",
  enabled: true,
  ...extra,
});

const codexEntry = (version: string, extra: Record<string, unknown> = {}) => ({
  name: "bendit-flow",
  marketplaceName: "bendit",
  version,
  enabled: true,
  ...extra,
});

const listOf = (agent: WorkflowAgent, versions: readonly string[], disabled = false): string =>
  JSON.stringify(
    agent === "claude"
      ? versions.map((version) => claudeEntry(version, { enabled: !disabled }))
      : { installed: versions.map((version) => codexEntry(version, { enabled: !disabled })) },
  );

const AGENTS = ["claude", "codex"] as const;

describe("pluginCheck", () => {
  test("SC124: fails when the agent has no bendit-flow plugin turned on, and names the install command", async () => {
    for (const agent of AGENTS) {
      for (const stdout of [listOf(agent, []), listOf(agent, ["0.0.2"], true)]) {
        const { exec } = recordingExec({ [LIST]: { stdout } });
        const outcome = await pluginCheck(agent, "bin", "0.0.2", true).run({ root: "/p", exec });
        expect(outcome.status).toBe("fail");
        expect(pluginCheck(agent, "bin", "0.0.2", true).fix).toEqual([
          `bendit-flow plugin install --agent ${agent}`,
        ]);
      }
    }
  });

  test("SC125: fails on 0.0.1 turned on under a 0.0.2 binary, naming both and both fixes", async () => {
    for (const agent of AGENTS) {
      const { exec } = recordingExec({ [LIST]: { stdout: listOf(agent, ["0.0.1"]) } });
      const outcome = await pluginCheck(agent, "bin", "0.0.2", true).run({ root: "/p", exec });
      expect(outcome.status).toBe("fail");
      expect(outcome.detail).toContain("0.0.1");
      expect(outcome.detail).toContain("0.0.2");
      expect(outcome.fix).toEqual([
        `bendit-flow plugin install --agent ${agent}`,
        `bendit-flow update --agent ${agent}`,
      ]);
    }
  });

  test("SC126: passes on a matching user install and ignores a 0.0.1 install scoped to another project", async () => {
    const stdout = JSON.stringify([
      claudeEntry("0.0.2"),
      claudeEntry("0.0.1", { scope: "project", projectPath: "/other" }),
    ]);
    const { exec } = recordingExec({ [LIST]: { stdout } });
    const outcome = await pluginCheck("claude", "bin", "0.0.2", true).run({ root: "/p", exec });
    expect(outcome.status).toBe("ok");
  });

  test("SC127: passes in dev without asking the agent", async () => {
    const { exec, calls } = recordingExec({});
    const outcome = await pluginCheck("claude", "bin", "0.0.2", false).run({ root: "/p", exec });
    expect(outcome.status).toBe("ok");
    expect(calls).toEqual([]);
  });
});

const claudeMarket = (repo: string) => JSON.stringify([{ name: "bendit", source: "github", repo }]);

const REPO_URL = "https://github.com/VedangP57/bendit.git";

// The shape `codex plugin marketplace list --json` prints in Codex 0.159.3.
const codexMarket = (marketplaceSource: Readonly<Record<string, string>> | undefined): string =>
  JSON.stringify({
    marketplaces: [
      { name: "bendit", root: "/home/user/.codex/marketplaces/bendit", marketplaceSource },
    ],
  });

describe("installPlugin", () => {
  test.each([
    [
      "SC129: Claude",
      "claude",
      claudeMarket("VedangP57/bendit"),
      ["plugin marketplace add VedangP57/bendit#v0.0.2", "plugin install bendit-flow@bendit"],
    ],
    [
      "Codex",
      "codex",
      codexMarket({ sourceType: "git", source: REPO_URL }),
      [
        "plugin marketplace add VedangP57/bendit --ref v0.0.2",
        "plugin add bendit-flow --marketplace bendit",
      ],
    ],
  ] as const)(
    "%s at 0.0.1 gets this repo's bendit marketplace replaced by one at v0.0.2",
    async (_label, agent, markets, installs) => {
      const { exec, calls } = recordingExec({
        [LIST]: { stdout: listOf(agent, ["0.0.1"]) },
        [MARKETS]: { stdout: markets },
      });

      const result = await installPlugin(agent, agent, "0.0.2", exec, "/p");

      expect(calls).toEqual([LIST, MARKETS, "plugin marketplace remove bendit", ...installs]);
      expect(result.ok && result.value).toContain(
        "running sessions keep the old skills until /reload-plugins or a restart",
      );
    },
  );

  test("SC130: Codex with no plugin and no marketplace adds one with --ref and installs through plugin add", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: { stdout: listOf("codex", []) },
      [MARKETS]: { stdout: JSON.stringify({ marketplaces: [] }) },
    });

    const result = await installPlugin("codex", "codex", "0.0.2", exec, "/p");

    expect(result.ok).toBe(true);
    expect(calls).toEqual([
      LIST,
      MARKETS,
      "plugin marketplace add VedangP57/bendit --ref v0.0.2",
      "plugin add bendit-flow --marketplace bendit",
    ]);
  });

  test("refuses a Codex bendit marketplace that records no source and changes nothing", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: { stdout: listOf("codex", []) },
      [MARKETS]: { stdout: codexMarket(undefined) },
    });

    const result = await installPlugin("codex", "codex", "0.0.2", exec, "/p");

    expect(result.ok).toBe(false);
    expect(calls).toEqual([LIST, MARKETS]);
  });

  test("SC131: does nothing past the list when Claude already has only 0.0.2 on", async () => {
    const { exec, calls } = recordingExec({ [LIST]: { stdout: listOf("claude", ["0.0.2"]) } });

    const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p");

    expect(calls).toEqual([LIST]);
    expect(result).toEqual({
      ok: true,
      value: "bendit-flow 0.0.2 is already installed for claude",
    });
  });

  test("SC132: refuses a bendit marketplace pointing at someone/else and changes nothing", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: { stdout: listOf("claude", []) },
      [MARKETS]: { stdout: claudeMarket("someone/else") },
    });

    const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p");

    expect(result.ok).toBe(false);
    expect(!result.ok && result.error).toContain("someone/else");
    expect(calls).toEqual([LIST, MARKETS]);
  });

  test("SC133: stops at a marketplace add that exits 1 with 'network down' and reports it", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: { stdout: listOf("claude", []) },
      [MARKETS]: { stdout: "[]" },
      "plugin marketplace add VedangP57/bendit#v0.0.2": {
        code: 1,
        stderr: "network down\nretry later",
      },
    });

    const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p");

    expect(result.ok).toBe(false);
    expect(!result.ok && result.error).toContain("plugin marketplace add");
    expect(!result.ok && result.error).toContain("network down");
    expect(calls).not.toContain("plugin install bendit-flow@bendit");
  });
});

describe("uninstallPlugin", () => {
  test.each([
    ["Claude", "claude", claudeMarket("VedangP57/bendit"), "plugin uninstall bendit-flow@bendit"],
    [
      "Codex",
      "codex",
      codexMarket({ sourceType: "git", source: REPO_URL }),
      "plugin remove bendit-flow@bendit",
    ],
  ] as const)(
    "%s: removes bendit-flow@bendit, then this repo's bendit marketplace",
    async (_label, agent, markets, remove) => {
      const { exec, calls } = recordingExec({
        [LIST]: { stdout: listOf(agent, ["0.0.1"]) },
        [MARKETS]: { stdout: markets },
      });

      const result = await uninstallPlugin(agent, agent, exec, "/p");

      expect(calls).toEqual([MARKETS, LIST, remove, "plugin marketplace remove bendit"]);
      expect(result).toEqual({ ok: true, value: `removed the bendit-flow plugin from ${agent}` });
    },
  );

  test("with no plugin and no marketplace, changes nothing and says so", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: { stdout: listOf("claude", []) },
      [MARKETS]: { stdout: "[]" },
    });

    const result = await uninstallPlugin("claude", "claude", exec, "/p");

    expect(calls).toEqual([MARKETS, LIST]);
    expect(result).toEqual({ ok: true, value: "claude has no bendit-flow plugin" });
  });

  test("removes only a marketplace whose source is exactly VedangP57/bendit", async () => {
    const ours = [
      "VedangP57/bendit",
      "VedangP57/bendit#v0.0.2",
      "vedangp57/Bendit",
      REPO_URL,
      "https://github.com/VedangP57/bendit",
      "git@github.com:VedangP57/bendit.git",
    ];
    const others = [
      "VedangP57/bendit-fork",
      "someone/VedangP57/bendit",
      "https://github.com/VedangP57/bendit-fork.git",
      "https://evil.example/VedangP57/bendit.git",
    ];
    for (const [repo, removed] of [
      ...ours.map((r) => [r, true] as const),
      ...others.map((r) => [r, false] as const),
    ]) {
      const { exec, calls } = recordingExec({
        [LIST]: { stdout: listOf("claude", ["0.0.1"]) },
        [MARKETS]: { stdout: claudeMarket(repo) },
      });
      const result = await uninstallPlugin("claude", "claude", exec, "/p");
      expect([repo, result.ok, calls.includes("plugin marketplace remove bendit")]).toEqual([
        repo,
        removed,
        removed,
      ]);
    }
  });
});

describe("benditCheck", () => {
  const NO_USER = { CLAUDE_CONFIG_DIR: mkdtempSync(join(tmpdir(), "bendit-user-")) };
  const LAUNCH = { enabledPlugins: { "bendit@bendit": true } };
  const INSTALL = "/cache/bendit/bendit/0.6.0";
  const SELFCHECK = `${INSTALL}/scripts/selfcheck.py`;
  const bendit = (extra: Record<string, unknown> = {}) => ({
    id: "bendit@bendit",
    version: "0.6.0",
    scope: "project",
    enabled: true,
    installPath: INSTALL,
    projectPath: "/p",
    ...extra,
  });
  const rowFor = async (replies: Replies) => {
    const { exec, calls } = recordingExec(replies);
    const row = await evaluate(benditCheck("claude-bin", NO_USER, LAUNCH), { root: "/p", exec });
    return { row, calls, report: summarize([row]) };
  };

  test.each<[string, Replies]>([
    ["bendit is not installed", { [LIST]: { stdout: JSON.stringify([claudeEntry("0.0.2")]) } }],
    [
      "bendit is installed but off",
      { [LIST]: { stdout: JSON.stringify([bendit({ enabled: false })]) } },
    ],
    [
      "bendit is on only for another project",
      { [LIST]: { stdout: JSON.stringify([bendit({ projectPath: "/elsewhere" })]) } },
    ],
    ["claude cannot list its plugins", { [LIST]: { code: 1, stderr: "boom" } }],
    ["the plugin list is not JSON", { [LIST]: { stdout: "nope" } }],
    [
      "a bendit hook cannot start",
      {
        [LIST]: { stdout: JSON.stringify([bendit()]) },
        [SELFCHECK]: {
          code: 1,
          stdout: "block-dangerous-bash.py | PreToolUse Bash | OFF: python3 missing\n",
        },
      },
    ],
  ])("FAIL, so the doctor is BLOCKED, when %s", async (_label, replies) => {
    const { row, report } = await rowFor(replies);

    expect(row).toMatchObject({ name: "bendit", status: "fail", optional: false });
    expect(verdict(report)).toBe("BLOCKED bendit");
    expect(row.fix.join(" ")).toContain("bendit@bendit");
  });

  test("a failing self-check names the hook that is off", async () => {
    const { row } = await rowFor({
      [LIST]: { stdout: JSON.stringify([bendit()]) },
      [SELFCHECK]: {
        code: 1,
        stdout: "hook | event | result\nblock-ls-parsing.py | PreToolUse Bash | OFF: cannot open\n",
      },
    });

    expect(row.detail).toContain("block-ls-parsing.py");
  });

  test("OK when bendit is on for this project and every one of its hooks answers its self-check", async () => {
    for (const entry of [bendit(), bendit({ scope: "user", projectPath: undefined })]) {
      const { row, calls, report } = await rowFor({
        [LIST]: { stdout: JSON.stringify([entry]) },
        [SELFCHECK]: { code: 0, stdout: "selfcheck: all 12 hooks answered their probe\n" },
      });

      expect(row.status).toBe("ok");
      expect(row.detail).toContain("bendit 0.6.0");
      expect(calls).toEqual([LIST, SELFCHECK]);
      expect(verdict(report)).toBe("READY");
    }
  });

  // A repository whose launched session would see SETTINGS as the given layer.
  const withSettings = async (where: "project" | "local" | "user", settings: unknown) => {
    const root = mkdtempSync(join(tmpdir(), "bendit-root-"));
    const user = mkdtempSync(join(tmpdir(), "bendit-user-"));
    const dir = where === "user" ? user : join(root, ".claude");
    mkdirSync(dir, { recursive: true });
    const file = where === "local" ? "settings.local.json" : "settings.json";
    writeFileSync(join(dir, file), JSON.stringify(settings));
    const { exec } = recordingExec({
      [LIST]: { stdout: JSON.stringify([bendit({ projectPath: root })]) },
      [SELFCHECK]: { code: 0, stdout: "selfcheck: all 12 hooks answered their probe\n" },
    });
    return { root, user, exec };
  };

  test.each(["project", "local", "user"] as const)(
    "FAIL when the %s settings turn every hook off with disableAllHooks, since the launched session would run no guard",
    async (where) => {
      const { root, user, exec } = await withSettings(where, { disableAllHooks: true });

      const row = await evaluate(benditCheck("claude-bin", { CLAUDE_CONFIG_DIR: user }, LAUNCH), {
        root,
        exec,
      });

      expect(row.status).toBe("fail");
      expect(row.detail).toContain("disableAllHooks");
    },
  );

  test("the launch's own --settings win over a project that turns bendit off, and FAIL when they do not turn it on", async () => {
    const { root, user, exec } = await withSettings("local", {
      enabledPlugins: { "bendit@bendit": false },
    });
    const env = { CLAUDE_CONFIG_DIR: user };

    const on = await evaluate(benditCheck("claude-bin", env, LAUNCH), { root, exec });
    const off = await evaluate(benditCheck("claude-bin", env, {}), { root, exec });

    expect(on.status).toBe("ok");
    expect(off.status).toBe("fail");
    expect(off.detail).toContain("enabledPlugins");
  });

  test("Codex sessions run without bendit's guards, which the codex row says as a WARN", async () => {
    const { exec } = recordingExec({});
    const row = await evaluate(benditCodexCheck, { root: "/p", exec });

    expect(row).toMatchObject({ name: "bendit", status: "warn" });
    expect(row.detail).toContain("Codex");
    expect(verdict(summarize([row]))).toBe("DEGRADED bendit");
  });
});
