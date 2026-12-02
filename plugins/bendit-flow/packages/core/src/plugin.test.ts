import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Exec, ExecResult } from "@bendit-flow/sdk";
import { evaluate, summarize, verdict } from "./doctor.ts";
import {
  benditCheck,
  benditCodexCheck,
  claudeTracksLatest,
  installPlugin,
  type LatestVersion,
  latestFlowVersion,
  MAIN_PLUGIN_URL,
  pluginCheck,
  uninstallPlugin,
} from "./plugin.ts";
import type { WorkflowAgent } from "./workflow/types.ts";

type Reply = Partial<ExecResult>;
type Replies = Readonly<Record<string, Reply | readonly Reply[]>>;

// Answers each command by its args, joined with spaces; anything unlisted exits 0 with no output.
// A list of replies answers the command's first call, second call and so on, then keeps the last.
const recordingExec = (replies: Replies): { readonly exec: Exec; readonly calls: string[] } => {
  const calls: string[] = [];
  const exec: Exec = (_command, args) => {
    const key = args.join(" ");
    const seen = calls.filter((call) => call === key).length;
    calls.push(key);
    const reply = replies[key];
    const answer = Array.isArray(reply) ? reply[Math.min(seen, reply.length - 1)] : reply;
    return Promise.resolve({ code: 0, stdout: "", stderr: "", ...(answer as Reply | undefined) });
  };
  return { exec, calls };
};

// bendit installs from the same marketplace, so removing it would uninstall the person's bendit.
const MARKETPLACE_REMOVE = "plugin marketplace remove bendit";
const removedMarketplace = (calls: readonly string[]): boolean =>
  calls.some((call) => call.startsWith("plugin marketplace remove"));

// The version on main, as latestFlowVersion would read it; records each read.
const reads: string[] = [];
const latestIs =
  (version: string): LatestVersion =>
  async () => {
    reads.push(version);
    return { ok: true, value: version };
  };
const latestFails: LatestVersion = async () => ({
  ok: false,
  error: "could not read main: offline",
});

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
  test("SC129: Claude at 0.0.1 moves to 0.0.2 from the bendit marketplace it already has, which stays", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: [{ stdout: listOf("claude", ["0.0.1"]) }, { stdout: listOf("claude", ["0.0.2"]) }],
      [MARKETS]: { stdout: claudeMarket("VedangP57/bendit") },
    });

    const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p", latestIs("0.0.2"));

    expect(calls).toEqual([
      LIST,
      MARKETS,
      "plugin marketplace update bendit",
      "plugin update bendit-flow@bendit",
      LIST,
    ]);
    expect(calls).not.toContain(MARKETPLACE_REMOVE);
    expect(result.ok && result.value).toContain(
      "running sessions keep the old skills until /reload-plugins or a restart",
    );
  });

  test("Codex at 0.0.1 re-pins its own bendit marketplace (it holds only bendit-flow there) at v0.0.2, then adds the plugin", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: [{ stdout: listOf("codex", ["0.0.1"]) }, { stdout: listOf("codex", ["0.0.2"]) }],
      [MARKETS]: { stdout: codexMarket({ sourceType: "git", source: REPO_URL }) },
    });

    const result = await installPlugin("codex", "codex", "0.0.2", exec, "/p", latestFails);

    expect(result.ok).toBe(true);
    expect(calls).toEqual([
      LIST,
      MARKETS,
      MARKETPLACE_REMOVE,
      "plugin marketplace add VedangP57/bendit --ref v0.0.2",
      "plugin add bendit-flow --marketplace bendit",
      LIST,
    ]);
  });

  test("Claude with no plugin and no marketplace adds bendit's marketplace with no ref, as bendit's own install does", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: [{ stdout: listOf("claude", []) }, { stdout: listOf("claude", ["0.0.2"]) }],
      [MARKETS]: { stdout: "[]" },
    });

    const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p", latestIs("0.0.2"));

    expect(result.ok).toBe(true);
    expect(calls).toEqual([
      LIST,
      MARKETS,
      "plugin marketplace add VedangP57/bendit",
      "plugin install bendit-flow@bendit",
      LIST,
    ]);
  });

  test("SC130: Codex with no plugin and no marketplace adds one with --ref and installs through plugin add", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: [{ stdout: listOf("codex", []) }, { stdout: listOf("codex", ["0.0.2"]) }],
      [MARKETS]: { stdout: JSON.stringify({ marketplaces: [] }) },
    });

    const result = await installPlugin("codex", "codex", "0.0.2", exec, "/p", latestIs("0.0.2"));

    expect(result.ok).toBe(true);
    expect(calls).toEqual([
      LIST,
      MARKETS,
      "plugin marketplace add VedangP57/bendit --ref v0.0.2",
      "plugin add bendit-flow --marketplace bendit",
      LIST,
    ]);
  });

  test("Claude: when the marketplace still gives 0.0.1, fails naming both versions, and removes no marketplace", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: { stdout: listOf("claude", ["0.0.1"]) },
      [MARKETS]: { stdout: claudeMarket("VedangP57/bendit") },
    });

    const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p", latestIs("0.0.2"));

    expect(result.ok).toBe(false);
    expect(!result.ok && result.error).toContain("0.0.1");
    expect(!result.ok && result.error).toContain("0.0.2");
    expect(!result.ok && result.error).toContain("bendit installs from it too");
    expect(removedMarketplace(calls)).toBe(false);
  });

  test("Claude never removes the bendit marketplace, whatever the versions, main's version and the marketplace", async () => {
    let runs = 0;
    for (const market of [claudeMarket("VedangP57/bendit"), "[]", claudeMarket("someone/else")]) {
      for (const before of [[], ["0.0.1"], ["0.0.2"], ["0.0.1", "0.0.2"]]) {
        for (const after of [[], ["0.0.1"], ["0.0.2"]]) {
          for (const main of [latestIs("0.0.2"), latestIs("0.0.3"), latestFails]) {
            const { exec, calls } = recordingExec({
              [LIST]: [{ stdout: listOf("claude", before) }, { stdout: listOf("claude", after) }],
              [MARKETS]: { stdout: market },
            });
            await installPlugin("claude", "claude", "0.0.2", exec, "/p", main);
            const removed = recordingExec({
              [LIST]: { stdout: listOf("claude", before) },
              [MARKETS]: { stdout: market },
            });
            await uninstallPlugin("claude", "claude", removed.exec, "/p");
            expect([market, removedMarketplace([...calls, ...removed.calls])]).toEqual([
              market,
              false,
            ]);
            runs += 1;
          }
        }
      }
    }
    expect(runs).toBe(108);
  });

  test("Codex removes a bendit marketplace only when it is this repo's and the plugin must move, and never on uninstall", async () => {
    const cases = [
      [codexMarket({ sourceType: "git", source: REPO_URL }), ["0.0.1"], true],
      [codexMarket({ sourceType: "git", source: REPO_URL }), ["0.0.2"], false],
      [JSON.stringify({ marketplaces: [] }), [], false],
      [
        codexMarket({ sourceType: "git", source: "https://github.com/someone/else.git" }),
        ["0.0.1"],
        false,
      ],
      [codexMarket(undefined), [], false],
    ] as const;
    for (const [market, before, removes] of cases) {
      const { exec, calls } = recordingExec({
        [LIST]: [{ stdout: listOf("codex", before) }, { stdout: listOf("codex", ["0.0.2"]) }],
        [MARKETS]: { stdout: market },
      });
      await installPlugin("codex", "codex", "0.0.2", exec, "/p", latestFails);
      const removed = recordingExec({
        [LIST]: { stdout: listOf("codex", before) },
        [MARKETS]: { stdout: market },
      });
      await uninstallPlugin("codex", "codex", removed.exec, "/p");
      expect([
        market,
        before,
        removedMarketplace(calls),
        removedMarketplace(removed.calls),
      ]).toEqual([market, before, removes, false]);
    }
  });

  test("Claude refuses a version that is not main's, or main it cannot read, before it touches anything", async () => {
    for (const main of [latestIs("0.0.3"), latestFails]) {
      const { exec, calls } = recordingExec({
        [LIST]: { stdout: listOf("claude", ["0.0.1"]) },
        [MARKETS]: { stdout: claudeMarket("VedangP57/bendit") },
      });

      const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p", main);

      expect(result.ok).toBe(false);
      expect(calls).toEqual([LIST]);
      expect(!result.ok && /nothing was changed/i.test(result.error)).toBe(true);
    }
    const mismatch = await claudeTracksLatest("0.0.2", latestIs("0.0.3"));
    expect(!mismatch.ok && mismatch.error).toContain("bendit-flow 0.0.2");
    expect(!mismatch.ok && mismatch.error).toContain("latest release, 0.0.3");
    expect(!mismatch.ok && mismatch.error).toContain("BENDIT_FLOW_AGENTS=codex");
  });

  test("Codex never asks for main's version: its marketplace is pinned at the binary's tag", async () => {
    reads.length = 0;
    const { exec } = recordingExec({
      [LIST]: [{ stdout: listOf("codex", []) }, { stdout: listOf("codex", ["0.0.2"]) }],
      [MARKETS]: { stdout: JSON.stringify({ marketplaces: [] }) },
    });
    const result = await installPlugin("codex", "codex", "0.0.2", exec, "/p", latestIs("9.9.9"));
    expect(result.ok).toBe(true);
    expect(reads).toEqual([]);
  });

  test("refuses a Codex bendit marketplace that records no source and changes nothing", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: { stdout: listOf("codex", []) },
      [MARKETS]: { stdout: codexMarket(undefined) },
    });

    const result = await installPlugin("codex", "codex", "0.0.2", exec, "/p", latestIs("0.0.2"));

    expect(result.ok).toBe(false);
    expect(calls).toEqual([LIST, MARKETS]);
  });

  test("SC131: does nothing past the list when Claude already has only 0.0.2 on", async () => {
    const { exec, calls } = recordingExec({ [LIST]: { stdout: listOf("claude", ["0.0.2"]) } });

    const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p", latestIs("0.0.2"));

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

    const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p", latestIs("0.0.2"));

    expect(result.ok).toBe(false);
    expect(!result.ok && result.error).toContain("someone/else");
    expect(calls).toEqual([LIST, MARKETS]);
  });

  test("SC133: stops at a marketplace add that exits 1 with 'network down' and reports it", async () => {
    const { exec, calls } = recordingExec({
      [LIST]: { stdout: listOf("claude", []) },
      [MARKETS]: { stdout: "[]" },
      "plugin marketplace add VedangP57/bendit": {
        code: 1,
        stderr: "network down\nretry later",
      },
    });

    const result = await installPlugin("claude", "claude", "0.0.2", exec, "/p", latestIs("0.0.2"));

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
    "%s: removes bendit-flow@bendit and keeps the bendit marketplace, which bendit installs from",
    async (_label, agent, markets, remove) => {
      const { exec, calls } = recordingExec({
        [LIST]: { stdout: listOf(agent, ["0.0.1"]) },
        [MARKETS]: { stdout: markets },
      });

      const result = await uninstallPlugin(agent, agent, exec, "/p");

      expect(calls).toEqual([MARKETS, LIST, remove]);
      expect(calls).not.toContain(MARKETPLACE_REMOVE);
      expect(result).toEqual({
        ok: true,
        value: `removed the bendit-flow plugin from ${agent}; kept the bendit marketplace, which bendit installs from`,
      });
    },
  );

  test("with no plugin, changes nothing and says so, whether or not the marketplace is there", async () => {
    for (const market of ["[]", claudeMarket("VedangP57/bendit")]) {
      const { exec, calls } = recordingExec({
        [LIST]: { stdout: listOf("claude", []) },
        [MARKETS]: { stdout: market },
      });

      const result = await uninstallPlugin("claude", "claude", exec, "/p");

      expect(calls).toEqual([MARKETS, LIST]);
      expect(result).toEqual({ ok: true, value: "claude has no bendit-flow plugin" });
    }
  });

  test("removes bendit-flow only when the bendit marketplace is exactly VedangP57/bendit", async () => {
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
      expect([
        repo,
        result.ok,
        calls.includes("plugin uninstall bendit-flow@bendit"),
        removedMarketplace(calls),
      ]).toEqual([repo, removed, removed, false]);
    }
  });
});

describe("benditCheck", () => {
  const NO_USER = { CLAUDE_CONFIG_DIR: mkdtempSync(join(tmpdir(), "bendit-user-")) };
  const LAUNCH = { enabledPlugins: { "bendit@bendit": true } };
  const INSTALL = "/cache/bendit/bendit/0.6.0";
  const SELFCHECK = `${INSTALL}/scripts/selfcheck.py --json`;
  // A fake of bendit's `selfcheck.py --json`: the verdict and its rows.
  const hookRow = (hook: string, tier: string, result: string, error = "", fix = "") => ({
    hook,
    event: "PreToolUse Bash",
    tier,
    result,
    error,
    fix,
  });
  const selfcheckJson = (verdict: string, why: string, rows: unknown[]) =>
    JSON.stringify({ verdict, why, kit: INSTALL, total: rows.length, hooks: rows });
  const READY = {
    code: 0,
    stdout: selfcheckJson("READY", "every hook answered its probe", [
      hookRow("block-dangerous-bash.py", "required", "ok"),
      hookRow("warn-suppressed-stderr.py", "optional", "ok"),
    ]),
  };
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
          stdout: selfcheckJson("BLOCKED", "1 guard is OFF or unchecked", [
            hookRow(
              "block-dangerous-bash.py",
              "required",
              "OFF",
              "python3 missing",
              "install python3",
            ),
          ]),
        },
      },
    ],
    [
      "the self-check prints no verdict (an older bendit, or a crash)",
      {
        [LIST]: { stdout: JSON.stringify([bendit()]) },
        [SELFCHECK]: { code: 0, stdout: "selfcheck: all 12 hooks answered their probe\n" },
      },
    ],
    [
      "the self-check says READY but exits non-zero",
      { [LIST]: { stdout: JSON.stringify([bendit()]) }, [SELFCHECK]: { ...READY, code: 1 } },
    ],
  ])("FAIL, so the doctor is BLOCKED, when %s", async (_label, replies) => {
    const { row, report } = await rowFor(replies);

    expect(row).toMatchObject({ name: "bendit", status: "fail", optional: false });
    expect(verdict(report)).toBe("BLOCKED bendit");
    expect(row.fix.join(" ")).toContain("bendit@bendit");
  });

  // The owner's local test: bendit 0.5.x has no selfcheck --json, and the row said only "its
  // self-check gave no verdict". It now says plainly that bendit is too old and how to update it.
  test.each<[string, string]>([
    ["0.5.4", "an older minor"],
    ["0.1.9", "a far older one"],
  ])(
    "FAIL naming the update when bendit %s is older than bendit-flow needs (%s)",
    async (found) => {
      const { row, report, calls } = await rowFor({
        [LIST]: { stdout: JSON.stringify([bendit({ version: found })]) },
        [SELFCHECK]: { code: 0, stdout: "selfcheck: all 12 hooks answered their probe\n" },
      });

      expect(row).toMatchObject({ name: "bendit", status: "fail" });
      expect(verdict(report)).toBe("BLOCKED bendit");
      expect(row.detail).toBe(
        `bendit ${found} is older than bendit-flow needs (0.6.0 or newer); update bendit: claude plugin update bendit@bendit`,
      );
      expect(calls.join("\n")).not.toContain("selfcheck.py");
    },
  );

  test.each<[string]>([["0.6.0"], ["0.6.1"], ["0.10.0"], ["1.0.0"]])(
    "CONTROL: bendit %s is new enough, and its READY self-check passes",
    async (found) => {
      const { row } = await rowFor({
        [LIST]: { stdout: JSON.stringify([bendit({ version: found })]) },
        [SELFCHECK]: READY,
      });

      expect(row).toMatchObject({ name: "bendit", status: "ok" });
      expect(row.detail).not.toContain("older than");
    },
  );

  test("CONTROL: a new-enough bendit whose self-check prints no verdict still fails as before", async () => {
    const { row } = await rowFor({
      [LIST]: { stdout: JSON.stringify([bendit()]) },
      [SELFCHECK]: { code: 0, stdout: "selfcheck: all 12 hooks answered their probe\n" },
    });

    expect(row.status).toBe("fail");
    expect(row.detail).toContain("its self-check gave no verdict");
    expect(row.detail).not.toContain("older than");
  });

  test("a failing self-check names the hook that is off", async () => {
    const { row } = await rowFor({
      [LIST]: { stdout: JSON.stringify([bendit()]) },
      [SELFCHECK]: {
        code: 1,
        stdout: selfcheckJson("BLOCKED", "1 guard is OFF or unchecked", [
          hookRow("block-ls-parsing.py", "required", "OFF", "cannot open", "reinstall"),
          hookRow("warn-suppressed-stderr.py", "optional", "ok"),
        ]),
      },
    });

    expect(row.detail).toContain("block-ls-parsing.py (OFF): cannot open; fix: reinstall");
    expect(row.detail).not.toContain("warn-suppressed-stderr.py");
  });

  test("WARN, so the doctor is DEGRADED, when only an optional advice hook of bendit is off", async () => {
    const { row, report } = await rowFor({
      [LIST]: { stdout: JSON.stringify([bendit()]) },
      [SELFCHECK]: {
        code: 3,
        stdout: selfcheckJson(
          "DEGRADED",
          "every guard answered; 1 optional hook did not (WARN above)",
          [
            hookRow("block-dangerous-bash.py", "required", "ok"),
            hookRow(
              "warn-suppressed-stderr.py",
              "optional",
              "WARN",
              "exit 1, no output",
              "reinstall",
            ),
          ],
        ),
      },
    });

    expect(row).toMatchObject({ name: "bendit", status: "warn" });
    expect(row.detail).toContain("warn-suppressed-stderr.py (WARN)");
    expect(row.detail).not.toContain("a hook is off");
    expect(verdict(report)).toBe("DEGRADED bendit");
  });

  test("OK when bendit is on for this project and every one of its hooks answers its self-check", async () => {
    for (const entry of [bendit(), bendit({ scope: "user", projectPath: undefined })]) {
      const { row, calls, report } = await rowFor({
        [LIST]: { stdout: JSON.stringify([entry]) },
        [SELFCHECK]: READY,
      });

      expect(row.status).toBe("ok");
      expect(row.detail).toContain("READY");
      expect(row.detail).toContain("up to 3 refusals a turn");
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
      [SELFCHECK]: READY,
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

describe("latestFlowVersion", () => {
  test("reads the version from main's bendit-flow plugin.json, at the public raw URL by default", async () => {
    expect(MAIN_PLUGIN_URL).toBe(
      "https://raw.githubusercontent.com/VedangP57/bendit/main/plugins/bendit-flow/.claude-plugin/plugin.json",
    );
    const server = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch: (request) => {
        const path = new URL(request.url).pathname;
        if (path === "/ok") return Response.json({ name: "bendit-flow", version: "1.2.3" });
        if (path === "/bare") return Response.json({ name: "bendit-flow" });
        if (path === "/text") return new Response("not json");
        return new Response("", { status: 404 });
      },
    });
    try {
      const at = (path: string) =>
        latestFlowVersion({ BENDIT_FLOW_MAIN_URL: `${server.url}${path.slice(1)}` })();
      expect(await at("/ok")).toEqual({ ok: true, value: "1.2.3" });
      for (const [path, says] of [
        ["/gone", "HTTP 404"],
        ["/bare", "names no version"],
        ["/text", "could not read"],
      ] as const) {
        const result = await at(path);
        expect([path, result.ok, !result.ok && result.error.includes(says)]).toEqual([
          path,
          false,
          true,
        ]);
      }
    } finally {
      server.stop();
    }
    const refused = await latestFlowVersion({
      BENDIT_FLOW_MAIN_URL: "http://127.0.0.1:9/plugin.json",
    })();
    expect(refused.ok).toBe(false);
  });
});
