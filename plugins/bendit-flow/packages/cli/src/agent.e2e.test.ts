import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdtempSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

const REPO_ROOT = join(import.meta.dir, "..", "..", "..");
const CLI = join(REPO_ROOT, "packages", "cli", "src", "index.ts");
const SDK_VERSION: unknown = JSON.parse(
  readFileSync(join(REPO_ROOT, "packages", "sdk", "package.json"), "utf8"),
).version;

const tempDir = (): string => realpathSync(mkdtempSync(join(tmpdir(), "bendit-flow-agent-")));

// Stands in for the agent: prints its first PATH entry, then one argument per line, and exits 3.
const printingAgent = (): string => {
  const file = join(tempDir(), "agent.sh");
  writeFileSync(file, '#!/bin/sh\necho "$PATH" | cut -d: -f1\nprintf \'%s\\n\' "$@"\nexit 3\n');
  chmodSync(file, 0o755);
  return file;
};

const openAgent = (agent: "claude" | "codex", args: readonly string[]) => {
  const home = tempDir();
  const binVar = agent === "claude" ? "BENDIT_FLOW_CLAUDE_BIN" : "BENDIT_FLOW_CODEX_BIN";
  const run = spawnSync("bun", ["--no-env-file", CLI, agent, ...args], {
    cwd: tempDir(),
    encoding: "utf8",
    env: { ...process.env, BENDIT_FLOW_HOME: home, [binVar]: printingAgent() },
  });
  const [firstPath = "", ...argv] = run.stdout.trimEnd().split("\n");
  return { home, code: run.status, firstPath, argv, stderr: run.stderr };
};

describe("bendit-flow claude|codex", () => {
  test("SC68: bendit-flow claude --resume abc --help opens Claude with a shim under BENDIT_FLOW_HOME/shims first on PATH, the repo as --plugin-dir with reads under it allowed (no --add-dir), the user's arguments, and its exit code", () => {
    const ran = openAgent("claude", ["--resume", "abc", "--help"]);
    expect(ran.code).toBe(3);
    expect(dirname(ran.firstPath)).toBe(join(ran.home, "shims"));
    expect(ran.argv).toEqual([
      "--settings",
      JSON.stringify({
        enabledPlugins: { "bendit-flow@bendit": false },
        permissions: { allow: [`Read(/${realpathSync(REPO_ROOT)}/**)`] },
      }),
      "--plugin-dir",
      realpathSync(REPO_ROOT),
      "--resume",
      "abc",
      "--help",
    ]);
    const version = spawnSync(join(ran.firstPath, "bendit-flow"), ["--version"], {
      encoding: "utf8",
    });
    expect(version.stdout.trim()).toBe(String(SDK_VERSION));
  });

  test('SC69: bendit-flow codex exec "hi" opens Codex with a shim first on PATH and exactly exec hi, no --plugin-dir', () => {
    const ran = openAgent("codex", ["exec", "hi"]);
    expect(ran.code).toBe(3);
    expect(dirname(ran.firstPath)).toBe(join(ran.home, "shims"));
    expect(ran.argv).toEqual(["exec", "hi"]);
  });
});

// The claude-config WARN's dev fix: `plugin install` from source installs nothing (the plugin is the
// checkout), but with --allow-trust-writes it answers Claude's first-run dialogs, as a release does.
describe("bendit-flow-dev plugin install", () => {
  const install = (args: readonly string[]) => {
    const config = tempDir();
    const run = spawnSync("bun", ["--no-env-file", CLI, "plugin", "install", ...args], {
      cwd: tempDir(),
      encoding: "utf8",
      env: {
        ...process.env,
        HOME: tempDir(),
        CLAUDE_CONFIG_DIR: config,
        BENDIT_FLOW_HOME: tempDir(),
      },
    });
    const file = join(config, ".claude.json");
    let written: Record<string, unknown> | undefined;
    try {
      written = JSON.parse(readFileSync(file, "utf8"));
    } catch {
      written = undefined;
    }
    return { code: run.status, out: run.stdout + run.stderr, written };
  };

  test("--allow-trust-writes answers Claude's first-run dialogs in CLAUDE_CONFIG_DIR and says the plugin is this checkout", () => {
    const ran = install(["--allow-trust-writes"]);
    expect(ran.code).toBe(0);
    expect(ran.written).toMatchObject({
      hasCompletedOnboarding: true,
      hasSeenAutoDefaultNotice: true,
      hasSeenAutoModeOutsideReadPrompt: true,
    });
    expect(ran.out).toContain("bendit-flow-dev loads the plugin from this checkout");
  });

  test("CONTROL: without the flag it still refuses and writes nothing", () => {
    const ran = install([]);
    expect(ran.code).toBe(1);
    expect(ran.written).toBeUndefined();
    expect(ran.out).toContain("bendit-flow-dev loads the plugin from this checkout");
  });
});
