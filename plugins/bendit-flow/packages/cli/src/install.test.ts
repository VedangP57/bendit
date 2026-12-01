import { afterAll, afterEach, describe, expect, spyOn, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { latestFlowVersion } from "@bendit-flow/core";
import { VERSION } from "@bendit-flow/sdk/internal";
import {
  assetName,
  checksumFor,
  managedUpdate,
  pickRelease,
  removeInstall,
  runUpdate,
  updateBenditFlow,
} from "./install.ts";
import {
  installAll,
  installedBy,
  installPlugins,
  updateAgents,
  writeRemoteShortcut,
} from "./plugin.ts";

const dirs: string[] = [];
const temp = (prefix: string): string => {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  dirs.push(dir);
  return dir;
};
afterAll(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

const release = (tag: string, assets: readonly string[], extra: Record<string, boolean> = {}) => ({
  tag_name: tag,
  draft: false,
  prerelease: false,
  assets: assets.map((name) => ({ name, url: `https://api.example/assets/${name}` })),
  ...extra,
});

const ALL = [
  "bendit-flow-darwin-arm64",
  "bendit-flow-darwin-x64",
  "bendit-flow-linux-x64",
  "bendit-flow-linux-arm64",
  "checksums.txt",
];

describe("release lookup", () => {
  test("SC134: picks the newest non-draft release carrying the asset, pre-releases only when asked", () => {
    const releases = [
      release("v0.0.4", ALL, { draft: true }),
      release("v0.0.3-rc.1", ALL, { prerelease: true }),
      release(
        "v0.0.2",
        ALL.filter((name) => name !== "bendit-flow-linux-arm64"),
      ),
      release("v0.0.1", ALL),
    ];
    expect(pickRelease(releases, "bendit-flow-darwin-arm64", false)).toBe("v0.0.2");
    expect(pickRelease(releases, "bendit-flow-linux-arm64", false)).toBe("v0.0.1");
    expect(pickRelease(releases, "bendit-flow-darwin-arm64", true)).toBe("v0.0.3-rc.1");
    expect(pickRelease(releases, "bendit-flow-sunos-sparc", true)).toBeNull();
  });

  test("skips a newer release that ships only bendit, or a build with no checksums.txt to check it by", () => {
    const releases = [
      release("v0.7.1", []),
      release("v0.7.0", ["bendit-flow-darwin-arm64"]),
      release("v0.6.1", ["checksums.txt"]),
      release("v0.6.0", ALL),
    ];
    expect(pickRelease(releases, "bendit-flow-darwin-arm64", false)).toBe("v0.6.0");
    expect(pickRelease(releases.slice(0, 3), "bendit-flow-darwin-arm64", true)).toBeNull();
  });

  test("SC135: finds bendit-flow-linux-x64's hash by whole name, not bendit-flow-linux-x64-baseline's", () => {
    const text = "aaa  bendit-flow-linux-x64-baseline\nbbb  bendit-flow-linux-x64\n";
    expect(checksumFor(text, "bendit-flow-linux-x64")).toBe("bbb");
    expect(checksumFor(text, "bendit-flow-darwin-arm64")).toBeNull();
  });

  test("SC136: names the four builds and throws for win32-x64", () => {
    const pairs = [
      ["darwin", "arm64"],
      ["darwin", "x64"],
      ["linux", "arm64"],
      ["linux", "x64"],
    ] as const;
    expect(pairs.map(([os, cpu]) => assetName(os, cpu))).toEqual([
      "bendit-flow-darwin-arm64",
      "bendit-flow-darwin-x64",
      "bendit-flow-linux-arm64",
      "bendit-flow-linux-x64",
    ]);
    expect(() => assetName("win32", "x64")).toThrow("no bendit-flow build for win32-x64");
  });
});

const ASSET = assetName(process.platform, process.arch);

// A stand-in bendit-flow: logs "VERSION ARGS" and exits with `code`.
const fakeBenditFlow = (version: string, log: string, code = 0): string =>
  `#!/bin/sh\necho "${version} $*" >> "${log}"\nexit ${code}\n`;

const sha256 = (text: string): string => createHash("sha256").update(text).digest("hex");

const servers: { stop: () => void }[] = [];
afterEach(() => {
  for (const server of servers.splice(0)) server.stop();
});

type Published = Readonly<{ tag: string; script: string; checksum?: string; main?: string }>;

// A public repo's API, as GitHub's: the release list, and each asset redirecting to storage. A
// request carrying any credential is recorded, and main's bendit-flow plugin.json says MAIN (the
// tag's version unless given).
const serveReleases = (published: Published) => {
  const stored: Record<string, string> = {
    [`/storage/${ASSET}`]: published.script,
    "/storage/checksums.txt": `${published.checksum ?? sha256(published.script)}  ${ASSET}\n`,
  };
  const credentials: string[] = [];
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: (request) => {
      const { origin, pathname: path } = new URL(request.url);
      const auth = request.headers.get("authorization");
      if (auth !== null) credentials.push(auth);
      if (path === "/main/plugin.json") {
        return Response.json({
          name: "bendit-flow",
          version: published.main ?? published.tag.slice(1),
        });
      }
      if (path.startsWith("/storage/")) {
        const body = stored[path];
        return body === undefined ? new Response("", { status: 404 }) : new Response(body);
      }
      if (path === "/releases") {
        const assets = [ASSET, "checksums.txt"].map((name) => ({
          name,
          url: `${origin}/assets/${name}`,
        }));
        return Response.json([{ ...release(published.tag, []), assets }]);
      }
      const name = path.replace("/assets/", "");
      if (request.headers.get("accept") !== "application/octet-stream") {
        return Response.json({ name });
      }
      return Response.redirect(`${origin}/storage/${name}`, 302);
    },
  });
  servers.push(server);
  const latest = latestFlowVersion({ BENDIT_FLOW_MAIN_URL: `${server.url}main/plugin.json` });
  return { target: { releasesUrl: `${server.url}releases`, latest }, credentials };
};

const installed = (log: string) => {
  const execPath = join(temp("bendit-flow-update-"), "bendit-flow");
  writeFileSync(execPath, fakeBenditFlow("0.0.1", log));
  chmodSync(execPath, 0o755);
  return execPath;
};

const logLines = (log: string): readonly string[] =>
  existsSync(log) ? readFileSync(log, "utf8").trim().split("\n") : [];

describe("runUpdate", () => {
  test("SC146: swaps in v0.0.2 and returns the exit code of its plugin install, with the binary ready even when that install fails", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const script = fakeBenditFlow("0.0.2", log, 3);
    const { target, credentials } = serveReleases({ tag: "v0.0.2", script });

    const { code, binaryReady } = await runUpdate(
      { ...target, execPath, version: "0.0.1" },
      ["claude"],
      false,
    );

    expect(readFileSync(execPath, "utf8")).toBe(script);
    expect(credentials).toEqual([]);
    expect(existsSync(`${execPath}.new`)).toBe(false);
    expect(logLines(log)).toEqual(["0.0.2 plugin install --agent claude"]);
    expect(code).toBe(3);
    expect(binaryReady).toBe(true);
  });

  test("SC148: the swap writes no shortcut itself; the new binary's plugin install does that", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const { target } = serveReleases({ tag: "v0.0.2", script: fakeBenditFlow("0.0.2", log) });

    await runUpdate({ ...target, execPath, version: "0.0.1" }, ["claude"], false);

    expect(existsSync(join(dirname(execPath), "bendit-flow-remote"))).toBe(false);
    expect(logLines(log)).toEqual(["0.0.2 plugin install --agent claude"]);
  });

  test("SC147: keeps the 0.0.1 binary and runs no plugin install when the checksum is wrong", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const before = readFileSync(execPath, "utf8");
    const { target } = serveReleases({
      tag: "v0.0.2",
      script: fakeBenditFlow("0.0.2", log),
      checksum: "0".repeat(64),
    });
    const errors = spyOn(console, "error").mockImplementation(() => undefined);

    const { code, binaryReady } = await runUpdate(
      { ...target, execPath, version: "0.0.1" },
      ["claude"],
      false,
    );

    const printed = errors.mock.calls.flat();
    errors.mockRestore();
    expect(readFileSync(execPath, "utf8")).toBe(before);
    expect(existsSync(`${execPath}.new`)).toBe(false);
    expect(printed).toContain(
      `checksum mismatch for ${ASSET}; the installed bendit-flow is unchanged`,
    );
    expect(code).toBe(1);
    expect(binaryReady).toBe(false);
    expect(logLines(log)).toEqual([]);
  });

  test("SC148: on the newest release keeps the binary and still runs its plugin install", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const before = readFileSync(execPath, "utf8");
    const { target } = serveReleases({ tag: "v0.0.1", script: before });
    const lines = spyOn(console, "log").mockImplementation(() => undefined);

    const { code, binaryReady } = await runUpdate(
      { ...target, execPath, version: "0.0.1" },
      ["claude"],
      false,
    );

    const printed = lines.mock.calls.flat();
    lines.mockRestore();
    expect(code).toBe(0);
    expect(binaryReady).toBe(true);
    expect(readFileSync(execPath, "utf8")).toBe(before);
    expect(printed).toContain("bendit-flow 0.0.1 is up to date: the newest release is v0.0.1");
    expect(logLines(log)).toEqual(["0.0.1 plugin install --agent claude"]);
  });

  test("on a pre-release newer than the newest stable release keeps the binary", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const before = readFileSync(execPath, "utf8");
    const { target } = serveReleases({
      tag: "v0.0.1",
      script: fakeBenditFlow("0.0.1-old", log),
      main: "0.0.2-rc.1",
    });
    const lines = spyOn(console, "log").mockImplementation(() => undefined);

    const { code, binaryReady } = await runUpdate(
      { ...target, execPath, version: "0.0.2-rc.1" },
      ["claude"],
      false,
    );

    const printed = lines.mock.calls.flat();
    lines.mockRestore();
    expect(code).toBe(0);
    expect(binaryReady).toBe(true);
    expect(readFileSync(execPath, "utf8")).toBe(before);
    expect(printed).toContain("bendit-flow 0.0.2-rc.1 is up to date: the newest release is v0.0.1");
  });

  test("a 404 from the release list names it and leaves the binary, with no word of gh or a login", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const before = readFileSync(execPath, "utf8");
    const { target } = serveReleases({ tag: "v0.0.2", script: fakeBenditFlow("0.0.2", log) });
    const errors = spyOn(console, "error").mockImplementation(() => undefined);

    const { code, binaryReady } = await runUpdate(
      {
        ...target,
        releasesUrl: target.releasesUrl.replace("releases", "storage/no-such-list"),
        execPath,
        version: "0.0.1",
      },
      ["claude"],
      false,
    );

    const printed = errors.mock.calls.flat().join("\n");
    errors.mockRestore();
    expect(code).toBe(1);
    expect(binaryReady).toBe(false);
    expect(printed).toContain("HTTP 404");
    expect(printed).toContain("the installed bendit-flow is unchanged");
    expect(printed).not.toMatch(/\bgh\b|login|private/);
    expect(readFileSync(execPath, "utf8")).toBe(before);
    expect(logLines(log)).toEqual([]);
  });

  test("refuses up front, swapping nothing and installing no plugin, when Claude would get another version from main", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const before = readFileSync(execPath, "utf8");
    const errors = spyOn(console, "error").mockImplementation(() => undefined);

    const behind = serveReleases({
      tag: "v0.0.2",
      script: fakeBenditFlow("0.0.2", log),
      main: "0.0.3",
    });
    const mismatch = await runUpdate(
      { ...behind.target, execPath, version: "0.0.1" },
      undefined,
      false,
    );
    const offline = await runUpdate(
      {
        ...behind.target,
        latest: latestFlowVersion({ BENDIT_FLOW_MAIN_URL: "http://127.0.0.1:9/plugin.json" }),
        execPath,
        version: "0.0.1",
      },
      ["claude"],
      false,
    );

    const printed = errors.mock.calls.flat().join("\n");
    errors.mockRestore();
    expect([mismatch.code, mismatch.binaryReady, offline.code, offline.binaryReady]).toEqual([
      1,
      false,
      1,
      false,
    ]);
    expect(printed).toContain("bendit-flow 0.0.2 cannot be installed for Claude");
    expect(printed).toContain("latest release, 0.0.3");
    expect(printed).toMatch(/nothing was changed/i);
    expect(readFileSync(execPath, "utf8")).toBe(before);
    expect(existsSync(`${execPath}.new`)).toBe(false);
    expect(logLines(log)).toEqual([]);
  });

  test("a Codex-only update does not ask main, so main's version does not hold it back", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const { target } = serveReleases({
      tag: "v0.0.2",
      script: fakeBenditFlow("0.0.2", log),
      main: "0.0.3",
    });
    const lines = spyOn(console, "log").mockImplementation(() => undefined);

    const { code } = await runUpdate({ ...target, execPath, version: "0.0.1" }, ["codex"], false);

    lines.mockRestore();
    expect(code).toBe(0);
    expect(logLines(log)).toEqual(["0.0.2 plugin install --agent codex"]);
  });

  test("never runs gh: a logging gh first on PATH is not called by any update", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const ghDir = temp("bendit-flow-gh-");
    const ghLog = join(ghDir, "gh.log");
    writeFileSync(join(ghDir, "gh"), `#!/bin/sh\necho "gh $*" >> "${ghLog}"\necho t0k\n`);
    chmodSync(join(ghDir, "gh"), 0o755);
    const saved = { ...process.env };
    process.env.PATH = `${ghDir}:${process.env.PATH ?? ""}`;
    process.env.BENDIT_FLOW_GH_BIN = join(ghDir, "gh");
    const lines = spyOn(console, "log").mockImplementation(() => undefined);
    const errors = spyOn(console, "error").mockImplementation(() => undefined);
    try {
      const { target, credentials } = serveReleases({
        tag: "v0.0.2",
        script: fakeBenditFlow("0.0.2", log),
      });
      await updateBenditFlow(
        {
          agent: ["claude"],
          preRelease: false,
          env: { PATH: process.env.PATH, GH_TOKEN: "t0k", GITHUB_TOKEN: "t0k" },
          target: { ...target, execPath: installed(log), version: "0.0.1" },
        },
        true,
      );
      expect(existsSync(ghLog)).toBe(false);
      expect(credentials).toEqual([]);
      expect(logLines(log)).toEqual(["0.0.2 plugin install --agent claude"]);
    } finally {
      process.env = saved;
      lines.mockRestore();
      errors.mockRestore();
    }
  });

  test("SC643: hands the named agents to the new binary's plugin install, and no --agent when none was named", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const { target } = serveReleases({ tag: "v0.0.2", script: fakeBenditFlow("0.0.2", log) });
    const lines = spyOn(console, "log").mockImplementation(() => undefined);

    const named = await runUpdate(
      { ...target, execPath, version: "0.0.1" },
      ["claude", "codex"],
      false,
    );
    const bare = await runUpdate({ ...target, execPath, version: "0.0.1" }, undefined, false);

    lines.mockRestore();
    expect(named.code).toBe(0);
    expect(bare.code).toBe(0);
    expect(logLines(log)).toEqual([
      "0.0.2 plugin install --agent claude --agent codex",
      "0.0.2 plugin install",
    ]);
  });
});

// A directory holding an executable stub for each of `names`.
const binDir = (names: readonly string[]): string => {
  const dir = temp("bendit-flow-path-");
  for (const name of names) {
    writeFileSync(join(dir, name), "#!/bin/sh\nexit 0\n");
    chmodSync(join(dir, name), 0o755);
  }
  return dir;
};

describe("updateAgents", () => {
  test.each([
    ["only claude", () => ({ PATH: binDir(["claude"]) }), ["claude"]],
    ["only codex", () => ({ PATH: binDir(["codex"]) }), ["codex"]],
    ["both", () => ({ PATH: binDir(["claude", "codex"]) }), ["claude", "codex"]],
    [
      "nothing, with BENDIT_FLOW_CLAUDE_BIN naming an executable",
      () => ({
        PATH: binDir([]),
        BENDIT_FLOW_CLAUDE_BIN: join(binDir(["my-claude"]), "my-claude"),
      }),
      ["claude"],
    ],
  ] as const)(
    "SC640: without --agent, PATH holding %s targets those agents",
    (_label, env, expected) => {
      expect(updateAgents(undefined, env())).toEqual({ ok: true, value: expected });
    },
  );

  test("SC641: with --agent, targets exactly the named agents whatever is on PATH", () => {
    expect(updateAgents(["codex"], { PATH: binDir(["claude"]) })).toEqual({
      ok: true,
      value: ["codex"],
    });
  });

  test("SC642: with no agent on PATH and no --agent, refuses and names --agent", () => {
    const result = updateAgents(undefined, { PATH: binDir([]) });
    expect(result.ok).toBe(false);
    expect(result.ok ? "" : result.error).toContain("--agent");
  });
});

describe("updateBenditFlow", () => {
  test("without --agent and with only claude on PATH, the new binary's plugin install gets no --agent and picks the agents itself", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const { target } = serveReleases({ tag: "v0.0.2", script: fakeBenditFlow("0.0.2", log) });
    const lines = spyOn(console, "log").mockImplementation(() => undefined);

    const { code, binaryReady } = await updateBenditFlow(
      {
        agent: undefined,
        preRelease: false,
        env: { PATH: binDir(["claude"]) },
        target: { ...target, execPath, version: "0.0.1" },
      },
      true,
    );

    lines.mockRestore();
    expect(code).toBe(0);
    expect(binaryReady).toBe(true);
    expect(logLines(log)).toEqual(["0.0.2 plugin install"]);
  });

  test("a Homebrew install with neither gh on PATH nor a token runs brew upgrade, then the upgraded binary's plugin install", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const prefix = temp("bendit-flow-brew-");
    const execPath = join(prefix, "Cellar/bendit-flow/0.0.1/bin/bendit-flow");
    const upgraded = join(prefix, "opt/bendit-flow/bin/bendit-flow");
    for (const [path, script] of [
      [execPath, fakeBenditFlow("0.0.1", log)],
      [upgraded, fakeBenditFlow("0.0.2", log)],
      [join(prefix, "bin/brew"), `#!/bin/sh\necho "brew $*" >> "${log}"\n`],
    ] as const) {
      mkdirSync(join(path, ".."), { recursive: true });
      writeFileSync(path, script);
      chmodSync(path, 0o755);
    }
    const saved = { ...process.env };
    process.env.PATH = join(prefix, "bin");

    // Nothing listens on port 1, so a release download would fail instead of reaching brew.
    const { code, binaryReady } = await updateBenditFlow(
      {
        agent: undefined,
        preRelease: false,
        env: { PATH: binDir(["claude"]) },
        target: {
          releasesUrl: "http://127.0.0.1:1/releases",
          execPath,
          version: "0.0.1",
          latest: async () => ({ ok: false, error: "unread" }),
        },
      },
      true,
    ).finally(() => {
      process.env = saved;
    });

    expect(code).toBe(0);
    expect(binaryReady).toBe(true);
    expect(logLines(log)).toEqual(["brew upgrade bendit-flow", "0.0.2 plugin install"]);
  });

  test("without --agent and with an empty PATH, exits 1 naming --agent and downloads nothing", async () => {
    const log = join(temp("bendit-flow-log-"), "log");
    const execPath = installed(log);
    const before = readFileSync(execPath, "utf8");
    const errors = spyOn(console, "error").mockImplementation(() => undefined);

    // Nothing listens on port 1, so any fetch would throw instead of returning.
    const { code, binaryReady } = await updateBenditFlow(
      {
        agent: undefined,
        preRelease: false,
        env: { PATH: binDir([]) },
        target: {
          releasesUrl: "http://127.0.0.1:1/releases",
          execPath,
          version: "0.0.1",
          latest: async () => ({ ok: false, error: "unread" }),
        },
      },
      true,
    );

    const printed = errors.mock.calls.flat().join("\n");
    errors.mockRestore();
    expect(code).toBe(1);
    expect(binaryReady).toBe(false);
    expect(printed).toContain("--agent");
    expect(readFileSync(execPath, "utf8")).toBe(before);
    expect(logLines(log)).toEqual([]);
  });
});

describe("installAll", () => {
  test("with claude's plugin install failing, still tries codex, prints both failures and the --agent hint, and returns 1", async () => {
    const dir = temp("bendit-flow-agents-");
    const log = join(dir, "log");
    for (const name of ["claude", "codex"]) {
      writeFileSync(
        join(dir, name),
        `#!/bin/sh\necho "${name} $*" >> "${log}"\necho broken >&2\nexit 1\n`,
      );
      chmodSync(join(dir, name), 0o755);
    }
    const env = {
      BENDIT_FLOW_CLAUDE_BIN: join(dir, "claude"),
      BENDIT_FLOW_CODEX_BIN: join(dir, "codex"),
    };
    const errors = spyOn(console, "error").mockImplementation(() => undefined);

    const code = await installAll(["claude", "codex"], env);

    const printed = errors.mock.calls.flat().join("\n");
    errors.mockRestore();
    expect(code).toBe(1);
    expect(logLines(log)).toEqual(["claude plugin list --json", "codex plugin list --json"]);
    expect(printed).toContain(`${env.BENDIT_FLOW_CLAUDE_BIN} plugin list --json failed: broken`);
    expect(printed).toContain(`${env.BENDIT_FLOW_CODEX_BIN} plugin list --json failed: broken`);
    expect(printed).toContain("limit it with --agent NAME");
  });

  test("with claude printing a plugin list it cannot parse, still installs for codex and returns 1", async () => {
    const dir = temp("bendit-flow-agents-");
    const log = join(dir, "log");
    writeFileSync(join(dir, "claude"), `#!/bin/sh\necho "claude $*" >> "${log}"\necho not-json\n`);
    writeFileSync(
      join(dir, "codex"),
      [
        "#!/bin/sh",
        `echo "codex $*" >> "${log}"`,
        `[ "$*" = "plugin list --json" ] && echo '{"installed":[]}'`,
        `[ "$*" = "plugin marketplace list --json" ] && echo '{"marketplaces":[]}'`,
        "exit 0",
      ].join("\n"),
    );
    for (const name of ["claude", "codex"]) chmodSync(join(dir, name), 0o755);
    const env = {
      BENDIT_FLOW_CLAUDE_BIN: join(dir, "claude"),
      BENDIT_FLOW_CODEX_BIN: join(dir, "codex"),
    };
    const errors = spyOn(console, "error").mockImplementation(() => undefined);
    const logs = spyOn(console, "log").mockImplementation(() => undefined);

    try {
      const code = await installAll(["claude", "codex"], env);

      expect(code).toBe(1);
      expect(logLines(log)).toContain("codex plugin add bendit-flow --marketplace bendit");
    } finally {
      errors.mockRestore();
      logs.mockRestore();
    }
  });
});

// A codex stub whose plugin list and marketplace list answers parse, logging every call. Once
// `plugin add` has run, its list shows bendit-flow at this binary's VERSION, as Codex's would.
const codexStub = (log: string): string =>
  [
    "#!/bin/sh",
    `echo "codex $*" >> "${log}"`,
    `added='{"installed":[{"name":"bendit-flow","marketplaceName":"bendit","version":"${VERSION}","enabled":true}]}'`,
    `[ "$*" = "plugin list --json" ] && { if [ -f "${log}.added" ]; then echo "$added"; else echo '{"installed":[]}'; fi; }`,
    `[ "$*" = "plugin marketplace list --json" ] && echo '{"marketplaces":[]}'`,
    `[ "$1 $2" = "plugin add" ] && : > "${log}.added"`,
    "exit 0",
  ].join("\n");

describe("installPlugins", () => {
  test("without --agent and with only codex on PATH, installs for codex alone", async () => {
    const dir = binDir([]);
    const log = join(dir, "log");
    writeFileSync(join(dir, "codex"), codexStub(log));
    chmodSync(join(dir, "codex"), 0o755);
    const saved = process.env.PATH;
    process.env.PATH = dir;
    const logs = spyOn(console, "log").mockImplementation(() => undefined);

    try {
      const code = await installPlugins(undefined, { PATH: dir });

      expect(code).toBe(0);
      expect(logLines(log)).toContain("codex plugin add bendit-flow --marketplace bendit");
      expect(logLines(log).every((line) => line.startsWith("codex "))).toBe(true);
    } finally {
      process.env.PATH = saved;
      logs.mockRestore();
    }
  });

  test("without --agent, BENDIT_FLOW_CODEX_BIN naming a binary outside PATH is installed for", async () => {
    const dir = binDir([]);
    const log = join(dir, "log");
    writeFileSync(join(dir, "my-codex"), codexStub(log));
    chmodSync(join(dir, "my-codex"), 0o755);
    const logs = spyOn(console, "log").mockImplementation(() => undefined);

    try {
      const code = await installPlugins(undefined, {
        PATH: binDir([]),
        BENDIT_FLOW_CODEX_BIN: join(dir, "my-codex"),
      });

      expect(code).toBe(0);
      expect(logLines(log)).toContain("codex plugin add bendit-flow --marketplace bendit");
    } finally {
      logs.mockRestore();
    }
  });

  test("without --agent and with no agent found, exits 0 with a hint and runs nothing", async () => {
    const logs = spyOn(console, "log").mockImplementation(() => undefined);
    const errors = spyOn(console, "error").mockImplementation(() => undefined);

    try {
      const code = await installPlugins(undefined, { PATH: binDir([]) });

      expect(code).toBe(0);
      expect(errors).not.toHaveBeenCalled();
      expect(logs.mock.calls.flat().join("\n")).toContain("bendit-flow plugin install");
    } finally {
      logs.mockRestore();
      errors.mockRestore();
    }
  });
});

const MACHINE_FLAGS = {
  hasCompletedOnboarding: true,
  hasSeenAutoDefaultNotice: true,
  hasSeenAutoModeOutsideReadPrompt: true,
};

// A claude stub that logs every call and exits with the given code.
const claudeStub = (dir: string, log: string, code: number): string => {
  const path = join(dir, "claude");
  writeFileSync(path, `#!/bin/sh\necho "claude $*" >> "${log}"\nexit ${code}\n`);
  chmodSync(path, 0o755);
  return path;
};

describe("installPlugins and Claude's first-run dialogs", () => {
  test("without --allow-trust-writes, installing for claude leaves Claude's config unwritten and says how to opt in", async () => {
    const dir = temp("bendit-flow-agents-");
    const log = join(dir, "log");
    const home = temp("bendit-flow-claude-home-");
    const errors = spyOn(console, "error").mockImplementation(() => undefined);
    const logs = spyOn(console, "log").mockImplementation(() => undefined);

    try {
      await installPlugins(["claude"], {
        BENDIT_FLOW_CLAUDE_BIN: claudeStub(dir, log, 1),
        CLAUDE_CONFIG_DIR: home,
      });

      expect(existsSync(join(home, ".claude.json"))).toBe(false);
      expect(logs.mock.calls.flat().join("\n")).toContain("--allow-trust-writes");
      expect(logLines(log)).toContain("claude plugin list --json");
    } finally {
      errors.mockRestore();
      logs.mockRestore();
    }
  });

  test("SC713: with --allow-trust-writes, installing for claude writes the three machine-wide flags even when the plugin install fails, and still returns 1", async () => {
    const dir = temp("bendit-flow-agents-");
    const home = temp("bendit-flow-claude-home-");
    const errors = spyOn(console, "error").mockImplementation(() => undefined);

    try {
      const code = await installPlugins(
        ["claude"],
        {
          BENDIT_FLOW_CLAUDE_BIN: claudeStub(dir, join(dir, "log"), 1),
          CLAUDE_CONFIG_DIR: home,
        },
        { allowTrustWrites: true },
      );

      expect(code).toBe(1);
      expect(JSON.parse(readFileSync(join(home, ".claude.json"), "utf8"))).toEqual(MACHINE_FLAGS);
    } finally {
      errors.mockRestore();
    }
  });

  test("SC714: a codex-only install leaves Claude's config alone and returns 0", async () => {
    const dir = binDir([]);
    const home = temp("bendit-flow-claude-home-");
    writeFileSync(join(dir, "codex"), codexStub(join(dir, "log")));
    chmodSync(join(dir, "codex"), 0o755);
    const saved = process.env.PATH;
    process.env.PATH = dir;
    const logs = spyOn(console, "log").mockImplementation(() => undefined);

    try {
      const code = await installPlugins(undefined, { PATH: dir, CLAUDE_CONFIG_DIR: home });

      expect(code).toBe(0);
      expect(existsSync(join(home, ".claude.json"))).toBe(false);
    } finally {
      process.env.PATH = saved;
      logs.mockRestore();
    }
  });

  test("SC715: a Claude config reading [1] stays [1], the printed error names its path, and the plugin install still runs", async () => {
    const dir = temp("bendit-flow-agents-");
    const log = join(dir, "log");
    const home = temp("bendit-flow-claude-home-");
    const file = join(home, ".claude.json");
    writeFileSync(file, "[1]");
    const errors = spyOn(console, "error").mockImplementation(() => undefined);

    try {
      await installPlugins(
        ["claude"],
        { BENDIT_FLOW_CLAUDE_BIN: claudeStub(dir, log, 1), CLAUDE_CONFIG_DIR: home },
        { allowTrustWrites: true },
      );

      expect(readFileSync(file, "utf8")).toBe("[1]");
      expect(errors.mock.calls.flat().join("\n")).toContain(file);
      expect(logLines(log)).toContain("claude plugin list --json");
    } finally {
      errors.mockRestore();
    }
  });
});

const INSTALL_SH = join(import.meta.dir, "..", "..", "..", "install.sh");

describe("removeInstall", () => {
  test("deletes the bendit-flow home with its binary and the PATH line install.sh added, keeping the rest of the rc file", async () => {
    const root = temp("bendit-flow-uninstall-");
    const home = join(root, ".bendit-flow");
    mkdirSync(join(home, "bin"), { recursive: true });
    const execPath = join(home, "bin", "bendit-flow");
    writeFileSync(execPath, "binary");
    writeFileSync(join(home, "bendit-flow.db"), "");
    const pathLine = /^\s*line='(.*)'$/m.exec(readFileSync(INSTALL_SH, "utf8"))?.[1];
    const rc = join(root, ".zshrc");
    writeFileSync(rc, `alias ll='ls -l'\n\n${pathLine}\nexport EDITOR=vim\n`);
    const missing = join(root, ".bashrc");

    const done = await removeInstall({ execPath, installDir: home, rcFiles: [rc, missing] });

    expect(pathLine).toContain(".bendit-flow/bin");
    expect(existsSync(home)).toBe(false);
    expect(readFileSync(rc, "utf8")).toBe("alias ll='ls -l'\nexport EDITOR=vim\n");
    expect(existsSync(missing)).toBe(false);
    expect(done).toEqual([`removed ${home}`, `removed the bendit-flow PATH line from ${rc}`]);
  });

  test.each([
    ["inside the bendit-flow home", (root: string) => join(root, ".bendit-flow", "bin"), false],
    ["in a folder outside the bendit-flow home", (root: string) => join(root, "bin"), true],
  ] as const)(
    "SC4017: with bendit-flow and bendit-flow-remote %s, both are gone along with the bendit-flow home",
    async (_layout, binDir, listed) => {
      const root = temp("bendit-flow-uninstall-");
      const home = join(root, ".bendit-flow");
      mkdirSync(home);
      mkdirSync(binDir(root), { recursive: true });
      const execPath = join(binDir(root), "bendit-flow");
      const shortcut = join(binDir(root), "bendit-flow-remote");
      writeFileSync(execPath, "binary");
      writeFileSync(shortcut, "shortcut");

      const done = await removeInstall({ execPath, installDir: home, rcFiles: [] });

      expect(existsSync(execPath)).toBe(false);
      expect(existsSync(shortcut)).toBe(false);
      expect(existsSync(home)).toBe(false);
      expect(done).toEqual([
        ...(listed ? [`removed ${execPath}`, `removed ${shortcut}`] : []),
        `removed ${home}`,
      ]);
    },
  );
});

describe("writeRemoteShortcut", () => {
  test("SC149: writes the installer's two-line bendit-flow-remote beside a curl-installed binary, mode 755, and nothing beside an npm or Homebrew one", async () => {
    const dir = temp("bendit-flow-shortcut-");
    const curl = join(dir, "bendit-flow");
    writeFileSync(curl, "");

    await writeRemoteShortcut(curl);

    expect(readFileSync(join(dir, "bendit-flow-remote"), "utf8")).toBe(
      '#!/bin/sh\nexec "$(dirname "$0")/bendit-flow" --remote "$@"\n',
    );
    expect(statSync(join(dir, "bendit-flow-remote")).mode & 0o777).toBe(0o755);

    const npm = join(temp("bendit-flow-npm-"), "node_modules", "bendit-flow-linux-x64", "bin");
    mkdirSync(npm, { recursive: true });
    await writeRemoteShortcut(join(npm, "bendit-flow"));
    expect(existsSync(join(npm, "bendit-flow-remote"))).toBe(false);
  });
});

describe("installedBy", () => {
  test("names Homebrew or npm when one of them put the binary in place, else nothing", () => {
    expect(installedBy("/opt/homebrew/Cellar/bendit-flow/1.2.3/bin/bendit-flow")).toBe("homebrew");
    expect(installedBy("/home/linuxbrew/.linuxbrew/Cellar/bendit-flow/1.2.3/bin/bendit-flow")).toBe(
      "homebrew",
    );
    expect(
      installedBy("/usr/local/lib/node_modules/bendit-flow-darwin-arm64/bin/bendit-flow"),
    ).toBe("npm");
    expect(installedBy("/Users/me/.bendit-flow/bin/bendit-flow")).toBeNull();
  });
});

describe("managedUpdate", () => {
  const brewed = "/opt/homebrew/Cellar/bendit-flow/1.2.3/bin/bendit-flow";
  const npmBinary = "/usr/local/lib/node_modules/bendit-flow-darwin-arm64/bin/bendit-flow";

  test.each([
    [
      "Homebrew upgrades its formula and runs the binary its opt link points at",
      "homebrew",
      brewed,
      false,
      {
        ok: true,
        value: {
          upgrade: ["brew", "upgrade", "bendit-flow"],
          binary: "/opt/homebrew/opt/bendit-flow/bin/bendit-flow",
        },
      },
    ],
    [
      "npm installs latest into the same path",
      "npm",
      npmBinary,
      false,
      {
        ok: true,
        value: {
          upgrade: ["npm", "install", "-g", "bendit-flow@latest"],
          binary: npmBinary,
        },
      },
    ],
    [
      "npm installs next for a pre-release into the same path",
      "npm",
      npmBinary,
      true,
      {
        ok: true,
        value: { upgrade: ["npm", "install", "-g", "bendit-flow@next"], binary: npmBinary },
      },
    ],
    [
      "Homebrew refuses a pre-release, since it ships stable releases only",
      "homebrew",
      brewed,
      true,
      { ok: false, error: expect.stringContaining("stable releases only") },
    ],
  ] as const)("%s", (_label, manager, binary, prerelease, expected) => {
    expect(managedUpdate(manager, binary, prerelease)).toEqual(expected);
  });
});

const CLI = join(import.meta.dir, "index.ts");

// The CLI from source, with a fake claude first on PATH that logs every call.
const fromSource = (args: readonly string[]) => {
  const bin = temp("bendit-flow-fake-bin-");
  const log = join(bin, "claude.log");
  writeFileSync(join(bin, "claude"), `#!/bin/sh\necho "$*" >> "${log}"\n`);
  chmodSync(join(bin, "claude"), 0o755);
  const { BENDIT_FLOW_CLAUDE_BIN: _claude, BENDIT_FLOW_CODEX_BIN: _codex, ...env } = process.env;
  const result = spawnSync("bun", ["--no-env-file", CLI, ...args], {
    encoding: "utf8",
    env: {
      ...env,
      PATH: `${bin}:${process.env.PATH}`,
      BENDIT_FLOW_HOME: temp("bendit-flow-home-"),
    },
  });
  return { code: result.status, output: result.stdout + result.stderr, calls: logLines(log) };
};

describe("the plugin, update and uninstall commands from source", () => {
  test("SC137: bendit-flow-dev refuses plugin install, update and uninstall, points at the checkout and runs no claude", () => {
    const install = fromSource(["plugin", "install", "--agent", "claude"]);
    expect(install.code).toBe(1);
    expect(install.output).toContain("claude --plugin-dir");
    expect(install.calls).toEqual([]);

    const update = fromSource(["update", "--agent", "claude"]);
    expect(update.code).toBe(1);
    expect(update.output).toContain("git pull");
    expect(update.calls).toEqual([]);

    const uninstall = fromSource(["uninstall", "--plugin"]);
    expect(uninstall.code).toBe(1);
    expect(uninstall.output).toContain("nothing to uninstall");
    expect(uninstall.calls).toEqual([]);
  }, 30_000);

  test("SC150: --agent foo is refused by plugin install and by update, before any agent runs", () => {
    for (const command of [["plugin", "install"], ["update"]]) {
      const result = fromSource([...command, "--agent", "foo"]);
      expect(result.code).not.toBe(0);
      expect(result.output).toContain("expected claude or codex, got foo");
      expect(result.calls).toEqual([]);
    }
  }, 30_000);

  test("SC644: update and plugin install both accept a bare call", () => {
    const update = fromSource(["update"]);
    expect(update.code).toBe(1);
    expect(update.output).toContain("git pull");
    expect(update.calls).toEqual([]);

    const install = fromSource(["plugin", "install"]);
    expect(install.code).toBe(1);
    expect(install.output).toContain("claude --plugin-dir");
    expect(install.calls).toEqual([]);
  }, 30_000);
});
