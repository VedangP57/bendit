import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import { join } from "node:path";
import { toolPath } from "./process.ts";

// What scripts/test-env.sh and scripts/test-preload.ts promise every test and every process a test
// starts: the person's keychain, GitHub login and git credentials are out of reach.
const FAKES = realpathSync(join(import.meta.dir, "..", "..", "..", "scripts", "fake-keychain"));
const TMP = process.env.TMPDIR ?? "";
const FAKE_BIN = join(TMP, "fake-bin");
const TOOLS = ["security", "secret-tool", "gh"] as const;
const ENV_OF = {
  security: "BENDIT_FLOW_SECURITY_BIN",
  "secret-tool": "BENDIT_FLOW_SECRET_TOOL_BIN",
  gh: "BENDIT_FLOW_GH_BIN",
} as const;

describe("the test run's isolation", () => {
  test("a bare security, secret-tool or gh is a fake, in bun and in every child", () => {
    for (const tool of TOOLS) {
      // Bun.which with no PATH given reads the PATH bun started with (test-env.sh's fakes), which
      // is what Bun.spawn resolves a bare command with.
      expect(realpathSync(Bun.which(tool) ?? "")).toBe(join(FAKES, tool));
      // A child reads the PATH the preload set: its fake-bin first.
      const child = spawnSync("sh", ["-c", `command -v ${tool}`], { encoding: "utf8" });
      expect(child.stdout.trim()).toBe(join(FAKE_BIN, tool));
    }
  });

  test("the credential tools' env paths name the fakes, and toolPath follows them", () => {
    for (const tool of TOOLS) {
      expect(process.env[ENV_OF[tool]]).toBe(join(FAKE_BIN, tool));
      expect(toolPath(tool)).toBe(join(FAKE_BIN, tool));
    }
    expect(toolPath("git")).toBe("git");
  });

  test("gh answers auth from a fixture and its call lands in $FAKE_LOG", () => {
    const status = spawnSync(toolPath("gh"), ["auth", "status"], { encoding: "utf8" });
    expect([status.status, status.stdout]).toEqual([0, expect.stringContaining("fake gh")]);
    expect(readFileSync(process.env.FAKE_LOG ?? "", "utf8")).toContain("gh auth status");
  });

  test("HOME and git's config are the run's own: no credential helper, no prompt, no token", () => {
    expect(process.env.HOME).toBe(join(TMP, "home"));
    expect(process.env.GIT_CONFIG_GLOBAL).toBe(join(TMP, "gitconfig"));
    expect(process.env.GIT_CONFIG_NOSYSTEM).toBe("1");
    expect(process.env.GIT_TERMINAL_PROMPT).toBe("0");
    const helper = spawnSync("git", ["config", "--get-all", "credential.helper"], {
      encoding: "utf8",
      cwd: TMP,
    });
    expect(helper.stdout).toBe("");
    const origins = spawnSync("git", ["config", "--list", "--show-origin"], {
      encoding: "utf8",
      cwd: TMP,
    }).stdout;
    for (const line of origins.split("\n").filter((l) => l !== "")) {
      expect(line).toStartWith(`file:${process.env.GIT_CONFIG_GLOBAL}`);
    }
    expect(process.env.GH_TOKEN).toBeUndefined();
    expect(process.env.GITHUB_TOKEN).toBeUndefined();
  });
});
