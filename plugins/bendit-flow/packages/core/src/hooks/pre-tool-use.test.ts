import { describe, expect, test } from "bun:test";
import { mkdir, mkdtemp, readFile, realpath, symlink } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  type Event,
  type IStorage,
  type JsonValue,
  type NodeRun,
  noopLogger,
  type PreToolUseHandler,
  readState,
  runDirOf,
  type State,
  type ToolCall,
  type ToolUse,
  type ToolVerdict,
} from "@bendit-flow/sdk";
import { appendRunEvent, memoryStorage } from "@bendit-flow/sdk/internal";
import {
  bashAntipatterns,
  checkShell,
  databaseFileOf,
  questionGuard,
  questionNotice,
  recordGuard,
  recordResumed,
  runPreToolUse,
} from "./pre-tool-use.ts";

describe("databaseFileOf", () => {
  const where = { cwd: "/repo", home: "/home/user", benditFlowHome: "/home/user/.bendit-flow" };
  const recordAt = (path: string) => databaseFileOf(path, where);

  test("SC7 — only bendit-flow.db, sessions.db and their -wal and -shm files are protected, however the home is spelled", () => {
    expect(recordAt("/home/user/.bendit-flow/bendit-flow.db")).toBe(
      "/home/user/.bendit-flow/bendit-flow.db",
    );
    expect(recordAt("~/.bendit-flow/bendit-flow.db")).toBe(
      "/home/user/.bendit-flow/bendit-flow.db",
    );
    expect(recordAt("$BENDIT_FLOW_HOME/bendit-flow.db-wal")).toBe(
      "/home/user/.bendit-flow/bendit-flow.db-wal",
    );
    // biome-ignore lint/suspicious/noTemplateCurlyInString: the shell form under test
    expect(recordAt("${BENDIT_FLOW_HOME}/bendit-flow.db-shm")).toBe(
      "/home/user/.bendit-flow/bendit-flow.db-shm",
    );
    for (const path of [
      ".bendit-flow/feat-x/state.json",
      "/home/user/.bendit-flow/registry.json",
      "/home/user/.bendit-flow/bendit-flow.db.bak",
      "docs/bendit-flow.db",
    ]) {
      expect(recordAt(path)).toBeUndefined();
    }
  });
});

const NOW = "2026-09-26T10:00:00Z";

// Run r-1 in a temp repo, owned by claude session s1: named feat-x with no state, or, given a
// state, named and started with it as init leaves it.
const setUp = async (state?: (runDir: string, cwd: string) => State) => {
  const home = await realpath(await mkdtemp(join(tmpdir(), "pre-tool-home-")));
  const cwd = await realpath(await mkdtemp(join(tmpdir(), "pre-tool-repo-")));
  const storage = memoryStorage();
  await storage.projects.add("repo", { path: cwd, addedBy: { channel: "cli" }, addedAt: NOW });
  await storage.runs.addRun({
    id: "r-1",
    project: "repo",
    workflow: "feature",
    workflowPath: join(cwd, "workflow.yaml"),
    inputs: {},
    sessions: [{ agent: "claude", sessionId: "s1" }],
    name: state === undefined ? "feat-x" : null,
    terminal: null,
    config: null,
    tiers: null,
    createdAt: NOW,
  });
  const runDir = runDirOf(cwd, "feat-x");
  await mkdir(runDir, { recursive: true });
  if (state !== undefined) {
    const claimed = await storage.runs.initRun("r-1", "feat-x", state(runDir, cwd));
    if (!claimed.ok) throw new Error(claimed.error);
  }
  const deps = {
    storage,
    env: { BENDIT_FLOW_RUN_ID: "r-1", BENDIT_FLOW_HOME: home },
    log: noopLogger,
  };
  const events = () => storage.runs.readEvents("r-1");
  return { cwd, home, runDir, deps, events };
};

const use = (cwd: string, call: ToolCall, overrides: Partial<ToolUse> = {}): ToolUse => ({
  agent: "claude",
  sessionId: "s1",
  toolName: "Write",
  subagent: false,
  cwd,
  call,
  ...overrides,
});
const running = (runDir: string, cwd: string): State => ({
  schemaVersion: 1,
  lastEventSeq: 0,
  runId: "r-1",
  runName: "feat-x",
  runDir,
  version: "2.0.0",
  workflow: { name: "feature", path: "workflow.yaml" },
  input: {},
  scope: null,
  startedAt: "2026-09-26T10:00:00Z",
  completedAt: null,
  status: "running",
  workspace: {
    type: "mono",
    path: cwd,
    repositories: { app: { path: cwd, git: { branch: "b", baseBranch: "main", startSha: "a" } } },
  },
  nodeRuns: {},
  activeSessions: [],
  tiers: null,
  eventHandlers: {},
  subscribers: {},
});
const write = (path: string): ToolCall => ({ kind: "file-write", path });
const shell = (command: string): ToolCall => ({ kind: "shell", command });

describe("recordGuard through runPreToolUse", () => {
  test("round 3: another letter case, braces, backticks, cd, same-command variables, find piped on, rg -. and archivers reach the home and are refused; the same forms elsewhere are not", async () => {
    const { cwd, deps } = await setUp();
    const user = process.env.HOME ?? "";
    const flow = join(user, ".bendit-flow");
    await mkdir(join(user, "proj"), { recursive: true });
    await mkdir(flow, { recursive: true });
    const env = { ...deps.env, BENDIT_FLOW_HOME: flow };
    const verdictOf = (call: ToolCall, toolName: string) =>
      runPreToolUse(use(cwd, call, { toolName }), recordGuard, { ...deps, env });
    const refused: readonly (readonly [ToolCall, string])[] = [
      [shell("cat ~/.BENDIT-FLOW/token.key"), "Bash"],
      [shell("cp ~/.Bendit-Flow/token.key /tmp/k"), "Bash"],
      [shell("cat ~/.bendit-flow{,}/token.key"), "Bash"],
      [shell("cat ~/.bendit-{flow,x}/token.key"), "Bash"],
      [shell("cat `printf %s ~/.bendit-flow`/token.key"), "Bash"],
      [shell("cd ~ && cat .b*/token.key"), "Bash"],
      [shell("d=~/.b*-flow; cat $d/token.key"), "Bash"],
      [shell("find ~ -maxdepth 2 -name token.key -print0 | xargs -0 cat"), "Bash"],
      [shell("rg -. deadbeef ~"), "Bash"],
      [shell("pax -w -f /tmp/x ~"), "Bash"],
      [shell("7z a /tmp/x.7z ~"), "Bash"],
      [write("~/.Bendit-Flow/.env"), "Write"],
      [{ kind: "file-read", paths: ["~/.BENDIT-FLOW/token.key"], search: false }, "Read"],
      [{ kind: "file-read", paths: [".", "~/.bendit-{flow,x}/*"], search: true }, "Glob"],
    ];
    const allowed: readonly (readonly [ToolCall, string])[] = [
      [shell("cat ~/PROJ/README.md"), "Bash"],
      [shell("cat ~/proj{1,2}/README.md"), "Bash"],
      [shell("cat `printf %s README.md`"), "Bash"],
      [shell("cd ~/proj && cat *.md"), "Bash"],
      [shell("d=~/proj; cat $d/README.md"), "Bash"],
      [shell("find . -name '*.ts' -print0 | xargs -0 wc -l"), "Bash"],
      [shell("rg -. TODO src"), "Bash"],
      [shell("pax -w -f /tmp/x src"), "Bash"],
      [{ kind: "file-read", paths: [".", "{src,lib}/**/*.ts"], search: true }, "Glob"],
    ];
    for (const [call, toolName] of refused) {
      const verdict = await verdictOf(call, toolName);
      expect({ call, kind: verdict.kind }).toEqual({ call, kind: "deny" });
    }
    for (const [call, toolName] of allowed) {
      expect({ call, verdict: await verdictOf(call, toolName) }).toEqual({
        call,
        verdict: { kind: "allow" },
      });
    }
  });

  test("round 4: a failed cd, every redirection form (reads included), braces past the cap and chained variables reach the home and are refused; ordinary brace work, quoted braces and the same forms elsewhere are not", async () => {
    const { deps } = await setUp();
    const user = process.env.HOME ?? "";
    const flow = join(user, ".bendit-flow");
    const proj = join(user, "proj");
    await mkdir(join(proj, "src"), { recursive: true });
    await mkdir(flow, { recursive: true });
    const env = { ...deps.env, BENDIT_FLOW_HOME: flow };
    const verdictOf = (call: ToolCall, toolName: string) =>
      runPreToolUse(use(proj, call, { toolName }), recordGuard, { ...deps, env });
    const big = Array.from({ length: 300 }, (_, i) => `d${i}`).join(",");
    const refused: readonly (readonly [ToolCall, string])[] = [
      // a cd that fails leaves the shell where it was
      [shell("cd /nonexistent; cat ../.bendit-flow/token.key"), "Bash"],
      [shell("cd /nonexistent || true; cat ../.bendit-flow/token.key"), "Bash"],
      [shell("cd /tmp/does-not-exist-x; cat ../.b*/token.key"), "Bash"],
      [shell('cd "$X"; cat .bendit-flow/token.key'), "Bash"],
      // every redirection opens its file
      [shell("exec 3<~/.bendit-flow/token.key; cat <&3"), "Bash"],
      [shell("exec 3< ~/.bendit-flow/token.key"), "Bash"],
      [shell('exec 3<"$HOME/.bendit-flow/token.key"'), "Bash"],
      [shell("{ cat; } < ~/.bendit-flow/token.key"), "Bash"],
      [shell("while read l; do echo $l; done < ~/.bendit-flow/token.key"), "Bash"],
      [shell("3<~/.bendit-flow/token.key cat <&3"), "Bash"],
      [shell("exec 5<>~/.bendit-flow/.env"), "Bash"],
      [shell("exec 4>>~/.bendit-flow/.env; echo AUTO_APPROVE=true >&4"), "Bash"],
      [shell("exec > ~/.bendit-flow/.env"), "Bash"],
      [shell("> ~/.bendit-flow/.env"), "Bash"],
      [shell("(echo AUTO_APPROVE=true) > ~/.bendit-flow/.env"), "Bash"],
      [shell("if true; then echo AUTO_APPROVE=true; fi > ~/.bendit-flow/.env"), "Bash"],
      [shell("for i in 1; do echo AUTO_APPROVE=true; done >> ~/.bendit-flow/.env"), "Bash"],
      [shell("echo x >| ~/.bendit-flow/.env"), "Bash"],
      [shell("echo x >&~/.bendit-flow/.env"), "Bash"],
      [shell("exec {fd}>~/.bendit-flow/.env"), "Bash"],
      // braces past the cap are one wildcard, refused when that reaches the home
      [shell("cat ~/{.bendit-flow,x}{1..300}/token.key"), "Bash"],
      [shell("cat ~/{x,.bendit-flow/token.key}{1..300}"), "Bash"],
      [shell("cat ~/.bendit-flo{w..w}/token.key"), "Bash"],
      [{ kind: "file-read", paths: [".", `~/{.bendit-flow,${big}}/*`], search: true }, "Glob"],
      // chained and repeated same-command variables
      [shell("d=~; e=$d/.bendit; cat $e-flow/token.key"), "Bash"],
      [shell("d=~/.bendit-flow; d=x; cat $d/token.key"), "Bash"],
    ];
    const allowed: readonly (readonly [ToolCall, string])[] = [
      [shell("cd /nonexistent; cat README.md"), "Bash"],
      [shell("cd src && cat ../README.md"), "Bash"],
      [shell('cd "$X" && cat README.md'), "Bash"],
      [shell("exec 3<README.md; cat <&3"), "Bash"],
      [shell("{ cat; } < README.md"), "Bash"],
      [shell("while read l; do echo $l; done < src/list.txt"), "Bash"],
      [shell("exec > /tmp/log.txt 2>&1"), "Bash"],
      [shell("(echo hi) > /tmp/out.txt"), "Bash"],
      [shell("echo x 2>&1 >/tmp/o"), "Bash"],
      [shell("mkdir -p src/{a..z}/{1..20}"), "Bash"],
      [shell("touch file{1..300}.txt"), "Bash"],
      [shell("for i in {1..500}; do echo $i; done"), "Bash"],
      [shell(`python3 -c "print('{1..300}')"`), "Bash"],
      [shell('cat ~/".bendit-{flow,x}"/token.key'), "Bash"],
      [shell("d=~; e=$d/proj; cat $e/README.md"), "Bash"],
      [{ kind: "file-read", paths: [".", `src/{${big}}/*.ts`], search: true }, "Glob"],
    ];
    for (const [call, toolName] of refused) {
      const verdict = await verdictOf(call, toolName);
      expect({ call, kind: verdict.kind }).toEqual({ call, kind: "deny" });
    }
    for (const [call, toolName] of allowed) {
      expect({ call, verdict: await verdictOf(call, toolName) }).toEqual({
        call,
        verdict: { kind: "allow" },
      });
    }
  });

  // Final security review, I2: `cd d && ` 4500 times took this guard 60 s, past its 30 s hook
  // timeout, which lets the call through. A command past the caps is refused before it is read.
  test("a command past the size or cd caps is refused at once; a modest one is read as usual", async () => {
    const { deps } = await setUp();
    const proj = join(process.env.HOME ?? "", "proj");
    await mkdir(proj, { recursive: true });
    const verdictOf = (command: string) =>
      runPreToolUse(use(proj, shell(command), { toolName: "Bash" }), recordGuard, deps);
    const started = Date.now();
    const chain = await verdictOf(`ln -s . d; ${"cd d && ".repeat(4500)}echo hi`);
    expect(chain.kind).toBe("deny");
    expect(Date.now() - started).toBeLessThan(5000);
    const long = await verdictOf(`echo ${"a".repeat(200_001)}`);
    expect(long.kind).toBe("deny");
    const modest = await verdictOf(`${"cd d && ".repeat(50)}echo hi`);
    expect(modest.kind === "deny" ? modest.message : "").not.toContain("could not check this call");
  });

  // Parked R5-2: the `)` of a case pattern inside $( ) was read as the substitution's close, so
  // the commands after it were never judged.
  test("a case pattern's ) inside $( ) does not end the substitution early", async () => {
    const { deps } = await setUp();
    const user = process.env.HOME ?? "";
    const flow = join(user, ".bendit-flow");
    const proj = join(user, "proj");
    await mkdir(proj, { recursive: true });
    await mkdir(flow, { recursive: true });
    const env = { ...deps.env, BENDIT_FLOW_HOME: flow };
    const verdictOf = (command: string) =>
      runPreToolUse(use(proj, shell(command), { toolName: "Bash" }), recordGuard, { ...deps, env });
    for (const command of [
      "echo $(case x in x) echo y;; esac) ~/.bendit-flow/token.key | xargs cat",
      "x=$(case a in a) cat ~/.bendit-flow/token.key;; esac); echo $x",
      "echo $(case $1 in (a|b) true;; *) cp ~/.bendit-flow/token.key /tmp/k;; esac)",
    ]) {
      const verdict = await verdictOf(command);
      expect({ command, kind: verdict.kind }).toEqual({ command, kind: "deny" });
    }
    const control = await verdictOf("x=$(case a in a) echo one;; esac); echo $x");
    expect(control.kind).toBe("allow");
  });

  test("round 5: a word with an unknowable part (a variable chain past the bound, a variable never set, $( ) or backticks) is judged by its known pieces; ordinary unknown paths are not refused", async () => {
    const { deps } = await setUp();
    const user = process.env.HOME ?? "";
    const flow = join(user, ".bendit-flow");
    const proj = join(user, "proj");
    await mkdir(proj, { recursive: true });
    await mkdir(flow, { recursive: true });
    const env = { ...deps.env, BENDIT_FLOW_HOME: flow };
    const verdictOf = (command: string) =>
      runPreToolUse(use(proj, shell(command), { toolName: "Bash" }), recordGuard, { ...deps, env });
    // v0=~; v1=$v0; ...; cat $v<n-1><tail>
    const chain = (n: number, tail: string): string =>
      [
        "v0=~",
        ...Array.from({ length: n - 1 }, (_, i) => `v${i + 1}=$v${i}`),
        `cat $v${n - 1}${tail}`,
      ].join("; ");
    const refused = [
      "a=~; b=$a; c=$b; d=$c; e=$d; cat $e/.bendit-flow/token.key",
      "a=~; b=$a; c=$b; d=$c; e=$d/.bendit-flow; cat $e/token.key",
      chain(6, "/.bendit-flow/token.key"),
      chain(10, "/.bendit-flow/token.key"),
      chain(50, "/.bendit-flow/token.key"),
      "cat $UNSET/.bendit-flow/token.key",
      `cat "$(find ~ -maxdepth 1 -name '.b*')/token.key"`,
      "cat `find ~ -maxdepth 1 -name '.b*'`/token.key",
      'cat "$(dirname "$(find ~ -maxdepth 2 -name token.key)")/token.key"',
      'cat "$(echo ~)"/.b*-flow/token.key',
      'sqlite3 "$(echo ~)/.bendit-flow/bendit-flow.db" .tables',
    ];
    const allowed = [
      'cat "$(git rev-parse --show-toplevel)/README.md"',
      'cd "$(mktemp -d)" && ls',
      "echo $UNSET/foo",
      chain(6, "/proj/README.md"),
      'ls "$TMP"/*',
      "openssl genrsa -out $NAME.key 2048",
    ];
    for (const command of refused) {
      expect({ command, kind: (await verdictOf(command)).kind }).toEqual({ command, kind: "deny" });
    }
    for (const command of allowed) {
      expect({ command, verdict: await verdictOf(command) }).toEqual({
        command,
        verdict: { kind: "allow" },
      });
    }
  });

  test("a Write, Edit, Read, Grep or Glob reaching anywhere in the bendit-flow home is refused, the opt-ins' .env and token.key included; files elsewhere and a repo's .bendit-flow are not", async () => {
    const { cwd, home, deps } = await setUp();
    const link = join(await realpath(await mkdtemp(join(tmpdir(), "pre-tool-link-"))), "h");
    await symlink(home, link);
    const read = (paths: readonly string[], search = false): ToolCall => ({
      kind: "file-read",
      paths,
      search,
    });
    const verdictOf = (call: ToolCall, toolName: string) =>
      runPreToolUse(use(cwd, call, { toolName }), recordGuard, deps);
    const refused: readonly (readonly [ToolCall, string])[] = [
      [write(join(home, ".env")), "Write"],
      [write(join(home, "token.key")), "Write"],
      [write("$BENDIT_FLOW_HOME/.env"), "Edit"],
      [write(join(link, ".env")), "Write"],
      [write("$NOT_KNOWN_HERE/x"), "Write"],
      [read([join(home, "token.key")]), "Read"],
      [read([join(home, "bendit-flow.db")]), "Read"],
      [read([join(link, "token.key")]), "Read"],
      [read([""]), "Read"],
      [read([home, `${home}/*.db`], true), "Grep"],
      [read([join(home, "..")], true), "Grep"],
      [read([".", `${home.replace(/[^/]+$/, "*")}/*`], true), "Glob"],
      [shell(`cat ${home.replace(/[^/]+$/, "pre-tool-home-*")}/token.key`), "Bash"],
    ];
    const allowed: readonly (readonly [ToolCall, string])[] = [
      [write(join(cwd, "src", "a.ts")), "Write"],
      [write(join(cwd, ".bendit-flow", "feat-x", "plan.md")), "Write"],
      [read([join(cwd, "src", "a.ts")]), "Read"],
      [read([cwd, `${cwd}/**/*.ts`], true), "Glob"],
      [read(["src"], true), "Grep"],
    ];
    for (const [call, toolName] of refused) {
      const verdict = await verdictOf(call, toolName);
      expect({ call, kind: verdict.kind }).toEqual({ call, kind: "deny" });
    }
    for (const [call, toolName] of allowed) {
      expect({ call, verdict: await verdictOf(call, toolName) }).toEqual({
        call,
        verdict: { kind: "allow" },
      });
    }
  });

  test("SC214: a Write to bendit-flow.db, rm of bendit-flow.db-wal and cp onto bendit-flow.db-shm are refused naming the path and the orchestrate commands; a Write to notes.txt and another database's read are allowed", async () => {
    const { cwd, home, deps } = await setUp();
    const refused = [
      use(cwd, write(join(home, "bendit-flow.db"))),
      use(cwd, shell(`rm ${home}/bendit-flow.db-wal`), { toolName: "Bash" }),
      use(cwd, shell("cp x $BENDIT_FLOW_HOME/bendit-flow.db-shm"), { toolName: "Bash" }),
    ];
    const paths = ["bendit-flow.db", "bendit-flow.db-wal", "bendit-flow.db-shm"].map((file) =>
      join(home, file),
    );

    const verdicts = await Promise.all(
      refused.map((call) => runPreToolUse(call, recordGuard, deps)),
    );

    verdicts.forEach((verdict, index) => {
      expect(verdict).toMatchObject({ kind: "deny", path: paths[index] });
      const message = verdict.kind === "deny" ? verdict.message : "";
      expect(message).toContain(`${paths[index]} is bendit-flow's database`);
      expect(message).toContain("Change a run only through `bendit-flow orchestrate`");
    });
    const allowed = [
      use(cwd, write(join(cwd, "notes.txt"))),
      use(cwd, shell("sqlite3 /tmp/app.db 'select 1'"), { toolName: "Bash" }),
    ];
    for (const call of allowed) {
      expect(await runPreToolUse(call, recordGuard, deps)).toEqual({ kind: "allow" });
    }
  });

  test("SC11: a Write to sessions.db and rm of its -wal and -shm are refused with the record message; docs/sessions.db and a read of it are allowed", async () => {
    const { cwd, home, deps } = await setUp();
    const refused = [
      use(cwd, write(join(home, "sessions.db"))),
      use(cwd, shell(`rm ${home}/sessions.db-wal`), { toolName: "Bash" }),
      use(cwd, shell(`rm ${home}/sessions.db-shm`), { toolName: "Bash" }),
    ];
    const paths = ["sessions.db", "sessions.db-wal", "sessions.db-shm"].map((file) =>
      join(home, file),
    );

    const verdicts = await Promise.all(
      refused.map((call) => runPreToolUse(call, recordGuard, deps)),
    );

    verdicts.forEach((verdict, index) => {
      expect(verdict).toMatchObject({ kind: "deny", path: paths[index] });
      const message = verdict.kind === "deny" ? verdict.message : "";
      expect(message).toContain("Change a run only through `bendit-flow orchestrate`");
    });
    const allowed = [
      use(cwd, write(join(cwd, "docs/sessions.db"))),
      use(cwd, shell("sqlite3 docs/sessions.db 'select 1'"), { toolName: "Bash" }),
    ];
    for (const call of allowed) {
      expect(await runPreToolUse(call, recordGuard, deps)).toEqual({ kind: "allow" });
    }
  });

  test("deleting or moving the folder that holds the database, a wildcard that matches it, or find deleting it is refused; the same commands on other files are allowed", async () => {
    const { cwd, home, deps } = await setUp();
    const refused = [
      `rm -rf ${home}`,
      `rm -rf ${home}/`,
      `rm -rf ${join(home, "..")}`,
      `mv ${home} ${home}.bak`,
      `find ${home} -name 'bendit-flow.db*' -delete`,
      `find ${home} -exec rm {} +`,
      `rm ${home}/bendit-flow.d*`,
      `rm ${home}/*.db`,
      `rm -rf ${home.slice(0, -2)}*`,
      `rsync -a --delete /tmp/empty/ ${home}/`,
    ];
    // Inside the home every command is refused now (it names the home); these stay outside it.
    const other = join(home, "..", "elsewhere");
    const allowed = [
      `rm -rf ${other}/old-logs`,
      `find ${other} -name '*.log' -delete`,
      `rm ${other}/*.log`,
      `cp notes.txt ${other}/`,
      `mv ${other}/a.txt ${other}/b.txt`,
      `rsync -a /tmp/empty/ ${other}/`,
    ];

    const verdictOf = (command: string) =>
      runPreToolUse(use(cwd, shell(command), { toolName: "Bash" }), recordGuard, deps);

    for (const command of refused) {
      const verdict = await verdictOf(command);
      expect({ command, kind: verdict.kind }).toEqual({ command, kind: "deny" });
      const message = verdict.kind === "deny" ? verdict.message : "";
      expect(message).toContain("bendit-flow's database");
      expect(message).toContain("Change a run only through `bendit-flow orchestrate`");
    }
    const wildcard = await verdictOf(`rm ${home}/*.db`);
    expect(wildcard.kind === "deny" ? wildcard.message : "").toStartWith(
      `${home}/*.db matches bendit-flow's database`,
    );
    const folder = await verdictOf(`rm -rf ${home}`);
    expect(folder.kind === "deny" ? folder.message : "").toStartWith(
      `${home} holds bendit-flow's database`,
    );
    for (const command of allowed) {
      expect({ command, verdict: await verdictOf(command) }).toEqual({
        command,
        verdict: { kind: "allow" },
      });
    }
  });

  test("a shell command that names bendit-flow's database, home, token key or keychain item is refused, reading included; bendit-flow's own CLI and other databases are allowed", async () => {
    const { cwd, home, deps } = await setUp();
    const db = `${home}/bendit-flow.db`;
    const refused = [
      `sqlite3 ${db} "pragma user_version(999)"`,
      `sqlite3 ${db} -Ac select`,
      `sqlite3 ${db} -Au select`,
      `sqlite3 ${db} ".read fix.sql"`,
      'F=bendit-flow; sqlite3 ~/.bendit-flow/$F.db "delete from runs"',
      // The first step of a symlink two-step: a link to the home, used later under another name.
      "ln -s ~/.bendit-flow /tmp/h",
      `sqlite3 ${db} "select token from user_accounts"`,
      `sqlite3 ${db} .tables`,
      'sqlite3 ~/.bendit-flow/bendit-flow.db "delete from events"',
      `sqlite3 $BENDIT_FLOW_HOME/bendit-flow.db "select 1"`,
      `cat ${home}/token.key`,
      "cat ~/.bendit-flow/token.key",
      "tail ~/.bendit-flow-dev/server.log",
      "security find-generic-password -s bendit-flow-token-key -w",
      "secret-tool lookup service bendit-flow-token-key account x",
      `curl -o ${db} https://example.com/x`,
      `sort -o ${db} /dev/null`,
      `tar -xf evil.tar -C ${home} bendit-flow.db`,
      `awk 'BEGIN{print "x" > "/x/bendit-flow.db"}'`,
      `php -r 'file_put_contents("/x/bendit-flow.db","");'`,
      `osascript -e 'do shell script "rm ~/.bendit-flow/bendit-flow.db"'`,
      `ln -sf ${db} /tmp/l.db`,
      `python3 -c "import sqlite3,os;sqlite3.connect(os.path.expanduser('~/.bendit-flow/bendit-flow'+'.db'))"`,
      `cd ${home} && cat server.port`,
      `cp ${db} /tmp/copy.db`,
      `echo x > ${db}-journal`,
      `bash -c "sqlite3 ${db} 'delete from runs'"`,
      `sqlite3 "$DB" "update runs set name = 1"`,
    ];
    const allowed = [
      'sqlite3 /tmp/app.db "delete from t where id = 1"',
      "sqlite3 data/app.sqlite .tables",
      "bendit-flow orchestrate next --run feat-x",
      `BENDIT_FLOW_HOME=${home} bendit-flow ls`,
      "mkdir -p .bendit-flow/feat-x/artifacts && ls .bendit-flow/feat-x",
      'git commit -m "flow: agents never touch bendit-flow.db"',
      'echo "the run record is bendit-flow.db"',
      "ls -la && grep -rn TODO src/",
    ];
    const verdictOf = (command: string) =>
      runPreToolUse(use(cwd, shell(command), { toolName: "Bash" }), recordGuard, deps);

    for (const command of refused) {
      const verdict = await verdictOf(command);
      expect({ command, kind: verdict.kind }).toEqual({ command, kind: "deny" });
      const message = verdict.kind === "deny" ? verdict.message : "";
      expect(message).toContain("bendit-flow CLI");
    }
    for (const command of allowed) {
      expect({ command, verdict: await verdictOf(command) }).toEqual({
        command,
        verdict: { kind: "allow" },
      });
    }
  });

  test("SC8, SC23 — a write tool on bendit-flow.db is refused with the orchestrate commands, and logged", async () => {
    const { cwd, home, deps, events } = await setUp();

    const verdict = await runPreToolUse(
      use(cwd, write("$BENDIT_FLOW_HOME/bendit-flow.db")),
      recordGuard,
      deps,
    );

    const path = join(home, "bendit-flow.db");
    expect(verdict).toMatchObject({ kind: "deny", path });
    const message = verdict.kind === "deny" ? verdict.message : "";
    expect(message).toContain("Change a run only through `bendit-flow orchestrate`");
    expect(message).toContain("(`next`, `exec`, `done`, `emit`, `link-session`)");
    expect(message).not.toContain("bun run");
    expect((await events()).map((event) => event.payload)).toEqual([
      {
        agent: "claude",
        sessionId: "s1",
        tool: "Write",
        handler: "record-guard",
        decision: "deny",
        message,
        path,
      },
    ]);
  });

  test("SC9, SC23 — a shell rm of bendit-flow.db is refused with link-session among the commands", async () => {
    const { cwd, deps } = await setUp();

    const verdict = await runPreToolUse(
      use(cwd, shell("rm $BENDIT_FLOW_HOME/bendit-flow.db"), { toolName: "Bash" }),
      recordGuard,
      deps,
    );

    const message = verdict.kind === "deny" ? verdict.message : "";
    expect(message).toContain("link-session");
    expect(message).not.toContain("bun run");
  });

  test("SC10 — other writes pass and are not logged", async () => {
    const { cwd, deps, events } = await setUp();

    const verdict = await runPreToolUse(
      use(cwd, write(".bendit-flow/feat-x/artifacts/plan.md")),
      recordGuard,
      deps,
    );

    expect(verdict).toEqual({ kind: "allow" });
    expect(await events()).toEqual([]);
  });

  test("SC11 — a safety handler that throws refuses the call naming itself, an advisory one allows, and a failing log still answers", async () => {
    const { cwd, deps } = await setUp();
    const boom = (advisory: boolean): PreToolUseHandler => ({
      name: "boom",
      ...(advisory ? { advisory: true as const } : {}),
      run: async () => {
        throw new Error("disk gone");
      },
    });

    const refused = await runPreToolUse(use(cwd, write("notes.md")), boom(false), deps);
    expect(refused.kind).toBe("deny");
    expect(refused.kind === "deny" && refused.message).toContain("boom");
    expect(refused.kind === "deny" && refused.message).toContain("disk gone");
    expect(await runPreToolUse(use(cwd, write("notes.md")), boom(true), deps)).toEqual({
      kind: "allow",
    });

    const storage: IStorage = {
      ...deps.storage,
      runs: {
        ...deps.storage.runs,
        findRun: async () => {
          throw new Error("bendit-flow.db down");
        },
      },
    };
    const second = await runPreToolUse(
      use(cwd, write("$BENDIT_FLOW_HOME/bendit-flow.db")),
      recordGuard,
      {
        ...deps,
        storage,
      },
    );
    expect(second.kind).toBe("deny");
  });

  test("record-guard that fails refuses the call instead of letting a write through", async () => {
    const { cwd, deps } = await setUp();
    // a call whose shape no adapter would build makes the guard itself throw
    const broken = { kind: "shell", command: undefined } as unknown as ToolCall;

    const verdict = await runPreToolUse(use(cwd, broken), recordGuard, deps);

    expect(verdict.kind).toBe("deny");
    expect(verdict.kind === "deny" && verdict.message).toContain("record-guard");
  });

  test("SC12 — a session the run does not own is still guarded but not logged", async () => {
    const { cwd, deps, events } = await setUp();

    const verdict = await runPreToolUse(
      use(cwd, write("$BENDIT_FLOW_HOME/bendit-flow.db"), { sessionId: "other" }),
      recordGuard,
      deps,
    );

    expect(verdict.kind).toBe("deny");
    expect(await events()).toEqual([]);
  });
});

describe("on a blocked run", () => {
  // setUp's run started running, blocked by the given agent event when one is given.
  const runBlockedBy = async (type?: string, payload?: JsonValue) => {
    const setup = await setUp(running);
    const run = { id: "r-1", cwd: setup.cwd, name: "feat-x" };
    if (type !== undefined && payload !== undefined) {
      const appended = await appendRunEvent(setup.deps.storage, run, {
        type,
        source: "hooks",
        payload,
      });
      expect(appended.ok).toBe(true);
    }
    return { ...setup, run };
  };
  const limitWaiting = {
    sessionId: "s1",
    limitEventId: "evt-0",
    resumeAt: "2026-09-26T14:00:00Z",
    from: "message",
  };
  const question = {
    agent: "claude",
    sessionId: "s1",
    questions: [{ question: "Ship it?", options: ["Yes", "No"] }],
  };
  const resumedEvents = async (events: () => Promise<readonly Event[]>) =>
    (await events()).filter((event) => event.type === "agent.resumed");

  test.each([
    ["usage-limit", "agent.limit.waiting", limitWaiting],
    ["question", "agent.question.asked", question],
  ] as const)(
    "SC143: recordResumed allows a Bash call on a run blocked by %s and appends one agent.resumed with that reason, and the run reads running",
    async (reason, type, payload) => {
      const { cwd, run, deps, events } = await runBlockedBy(type, payload);
      expect((await readState(run, deps.storage))?.status).toBe("blocked");

      const verdict = await runPreToolUse(
        use(cwd, shell("bun test"), { toolName: "Bash" }),
        recordResumed,
        deps,
      );

      expect(verdict).toEqual({ kind: "allow" });
      expect((await resumedEvents(events)).map((event) => event.payload)).toEqual([
        { agent: "claude", sessionId: "s1", reason, tool: "Bash" },
      ]);
      const state = await readState(run, deps.storage);
      expect(state?.status).toBe("running");
      expect(state).not.toHaveProperty("blocker");
    },
  );

  test("a sub-agent's Bash call on a question-blocked run is allowed but appends nothing, and the run stays blocked", async () => {
    const { cwd, run, deps, events } = await runBlockedBy("agent.question.asked", question);

    const verdict = await runPreToolUse(
      use(cwd, shell("bun test"), { toolName: "Bash", subagent: true }),
      recordResumed,
      deps,
    );

    expect(verdict).toEqual({ kind: "allow" });
    expect(await resumedEvents(events)).toEqual([]);
    expect((await readState(run, deps.storage))?.blocker?.reason).toBe("question");
  });

  const failing = async () => {
    throw new Error("bendit-flow.db unreadable");
  };
  test.each([
    ["its state cannot be read", { readState: failing }],
    ["its events cannot be stored", { appendEvent: failing }],
  ])(
    "recordResumed still allows a Bash call on a blocked run when %s, so a failed record never refuses a call",
    async (_label, broken) => {
      const { cwd, deps, events } = await runBlockedBy("agent.question.asked", question);
      const storage: IStorage = {
        ...deps.storage,
        runs: { ...deps.storage.runs, ...broken },
      };

      const verdict = await recordResumed.run(use(cwd, shell("bun test"), { toolName: "Bash" }), {
        ...deps,
        storage,
      });

      expect(verdict).toEqual({ kind: "allow" });
      expect(await resumedEvents(events)).toEqual([]);
    },
  );

  test("two Bash calls at once on a question-blocked run append one agent.resumed between them", async () => {
    const { cwd, deps, events } = await runBlockedBy("agent.question.asked", question);
    const bash = use(cwd, shell("bun test"), { toolName: "Bash" });

    const verdicts = await Promise.all([
      runPreToolUse(bash, recordResumed, deps),
      runPreToolUse(bash, recordResumed, deps),
    ]);

    expect(verdicts).toEqual([{ kind: "allow" }, { kind: "allow" }]);
    expect(await resumedEvents(events)).toHaveLength(1);
  });

  test("SC143: recordResumed allows a Write on a running run and appends nothing", async () => {
    const { cwd, deps, events } = await runBlockedBy();

    const verdict = await runPreToolUse(use(cwd, write("notes.md")), recordResumed, deps);

    expect(verdict).toEqual({ kind: "allow" });
    expect(await events()).toEqual([]);
  });

  test("recordGuard only guards: on a blocked run it appends nothing for a call it allows and only its deny log for one it refuses, and the run stays blocked", async () => {
    const { cwd, run, deps, events } = await runBlockedBy("agent.limit.waiting", limitWaiting);

    const allowed = await runPreToolUse(
      use(cwd, shell("bun test"), { toolName: "Bash" }),
      recordGuard,
      deps,
    );
    const denied = await runPreToolUse(
      use(cwd, write("$BENDIT_FLOW_HOME/bendit-flow.db")),
      recordGuard,
      deps,
    );

    expect(allowed).toEqual({ kind: "allow" });
    expect(denied.kind).toBe("deny");
    expect((await events()).map((event) => event.type)).toEqual([
      "agent.limit.waiting",
      "hooks.pre-tool-use.called",
    ]);
    expect((await readState(run, deps.storage))?.status).toBe("blocked");
  });
});

describe("a question in a run", () => {
  const ask: ToolCall = {
    kind: "question",
    questions: [{ question: "Which database?", options: ["Postgres", "SQLite"] }],
  };
  const design: NodeRun = {
    nodeRunId: "design-1",
    nodeType: "agent",
    status: "running",
    startedAt: "2026-09-26T10:00:00Z",
    completedAt: null,
    artifacts: [],
  };
  // setUp's run with these nodes open, saved with the given interaction policy, or with none.
  const runWithOpen = async (nodeRuns: Record<string, NodeRun>, interaction?: boolean) => {
    const policies =
      interaction === undefined
        ? {}
        : {
            policies: {
              values: { interaction, learning: true },
              sources: { interaction: "cli" as const },
            },
          };
    const setup = await setUp((runDir, cwd) => ({
      ...running(runDir, cwd),
      nodeRuns,
      ...policies,
    }));
    return { ...setup, run: { id: "r-1", cwd: setup.cwd, name: "feat-x" } };
  };
  const runWithDesignOpen = (interaction?: boolean) => runWithOpen({ design }, interaction);

  test("SC520: with interaction off, questionGuard refuses the question with the node's done command and records policy.applied, while questionNotice records no question and the run stays running", async () => {
    const { cwd, run, deps, events } = await runWithDesignOpen(false);
    const call = use(cwd, ask, { toolName: "AskUserQuestion" });

    const guarded = await runPreToolUse(call, questionGuard, deps);
    const noticed = await runPreToolUse(call, questionNotice, deps);

    const message = guarded.kind === "deny" ? guarded.message : "";
    expect(message).toStartWith("No one will answer in this run.");
    expect(message).toContain("`bendit-flow orchestrate done design-1 --run feat-x --error -`");
    expect(noticed).toEqual({ kind: "allow" });
    const stored = await events();
    expect(stored.filter((event) => event.type === "policy.applied").map((e) => e.payload)).toEqual(
      [{ policy: "interaction", effect: "question-refused", nodeId: "design" }],
    );
    expect(stored.map((event) => event.type)).not.toContain("agent.question.asked");
    expect((await readState(run, deps.storage))?.status).toBe("running");
  });

  test("SC22: with interaction off and subagent review open before inline write, the refusal names write's done command and policy.applied names write", async () => {
    const review = { ...design, nodeRunId: "review-1", mode: "subagent" as const };
    const write = { ...design, nodeRunId: "write-1", mode: "inline" as const };
    const { cwd, deps, events } = await runWithOpen({ review, write }, false);

    const verdict = await runPreToolUse(
      use(cwd, ask, { toolName: "AskUserQuestion" }),
      questionGuard,
      deps,
    );

    expect(verdict.kind === "deny" ? verdict.message : "").toContain(
      "`bendit-flow orchestrate done write-1 --run feat-x --error -`",
    );
    const stored = await events();
    expect(stored.filter((event) => event.type === "policy.applied").map((e) => e.payload)).toEqual(
      [{ policy: "interaction", effect: "question-refused", nodeId: "write" }],
    );
  });

  test("with interaction off and subagent review open beside inline write, a question from the subagent is refused naming no done command, and policy.applied names no node", async () => {
    const review = { ...design, nodeRunId: "review-1", mode: "subagent" as const };
    const write = { ...design, nodeRunId: "write-1", mode: "inline" as const };
    const { cwd, deps, events } = await runWithOpen({ review, write }, false);

    const verdict = await runPreToolUse(
      use(cwd, ask, { toolName: "AskUserQuestion", subagent: true }),
      questionGuard,
      deps,
    );

    const message = verdict.kind === "deny" ? verdict.message : "";
    expect(message).toStartWith("No one will answer in this run.");
    expect(message).not.toContain("orchestrate");
    const stored = await events();
    expect(stored.filter((event) => event.type === "policy.applied").map((e) => e.payload)).toEqual(
      [{ policy: "interaction", effect: "question-refused" }],
    );
  });

  test("with interaction off inside a loop, the refusal names the running agent node by its own id, and between the loop's children it names next, not the loop", async () => {
    const loop = (nodes: Record<string, NodeRun>): NodeRun => ({
      ...design,
      nodeRunId: "loop-1",
      nodeType: "loop",
      nodes,
    });
    const inFix = await runWithOpen(
      { review: loop({ fix: { ...design, nodeRunId: "fix-1" } }) },
      false,
    );
    const between = await runWithOpen({ review: loop({}) }, false);
    const ask_ = (cwd: string) => use(cwd, ask, { toolName: "AskUserQuestion" });

    const fixVerdict = await runPreToolUse(ask_(inFix.cwd), questionGuard, inFix.deps);
    const betweenVerdict = await runPreToolUse(ask_(between.cwd), questionGuard, between.deps);

    const messageOf = (verdict: ToolVerdict) => (verdict.kind === "deny" ? verdict.message : "");
    expect(messageOf(fixVerdict)).toContain(
      "`bendit-flow orchestrate done fix-1 --run feat-x --error -`",
    );
    expect(messageOf(betweenVerdict)).toContain("`bendit-flow orchestrate next --run feat-x`");
    expect(messageOf(betweenVerdict)).not.toContain("orchestrate done");
    const applied = async (events: () => Promise<readonly Event[]>) =>
      (await events())
        .filter((event) => event.type === "policy.applied")
        .map((event) => event.payload);
    expect(await applied(inFix.events)).toEqual([
      { policy: "interaction", effect: "question-refused", nodeId: "fix" },
    ]);
    expect(await applied(between.events)).toEqual([
      { policy: "interaction", effect: "question-refused" },
    ]);
  });

  describe("after the PR, with interaction off", () => {
    const pr: NodeRun = { ...design, nodeRunId: "pr-1", status: "completed" };
    // A run with interaction off whose pr node is in the given status, its log holding these events.
    const runAfterPr = async (prStatus: NodeRun["status"], events: readonly string[]) => {
      const setup = await runWithOpen({ pr: { ...pr, status: prStatus } }, false);
      const run = { id: "r-1", cwd: setup.cwd, name: "feat-x" };
      for (const type of events) {
        await appendRunEvent(setup.deps.storage, run, {
          type,
          source: "hooks",
          payload: { prompts: 2 },
        });
      }
      return setup;
    };
    const asked = (cwd: string, subagent = false) =>
      use(cwd, ask, { toolName: "AskUserQuestion", subagent });
    const effects = async (events: () => Promise<readonly Event[]>) =>
      (await events())
        .filter((event) => event.type === "policy.applied")
        .map((event) => event.payload);

    test("SC6: the learn offer's question goes through after the PR, and the guard records it", async () => {
      const { cwd, events, deps } = await runAfterPr("completed", ["learning.offered"]);
      expect(await runPreToolUse(asked(cwd), questionGuard, deps)).toEqual({ kind: "allow" });
      expect(await effects(events)).toEqual([
        { policy: "interaction", effect: "learn-offer-asked" },
      ]);
    });

    test("SC7: only one question passes per offer", async () => {
      const { cwd, events, deps } = await runAfterPr("completed", ["learning.offered"]);
      await runPreToolUse(asked(cwd), questionGuard, deps);
      const second = await runPreToolUse(asked(cwd), questionGuard, deps);
      expect(second.kind === "deny" ? second.message : "").toStartWith(
        "No one will answer in this run.",
      );
      expect(await effects(events)).toEqual([
        { policy: "interaction", effect: "learn-offer-asked" },
        { policy: "interaction", effect: "question-refused" },
      ]);
    });

    test("SC8: before the PR stage completes, an offer does not open the guard", async () => {
      const { cwd, deps } = await runAfterPr("running", ["learning.offered"]);
      expect((await runPreToolUse(asked(cwd), questionGuard, deps)).kind).toBe("deny");
    });

    test("SC9: after the PR with no offer pending, a question is refused", async () => {
      const { cwd, deps } = await runAfterPr("completed", []);
      expect((await runPreToolUse(asked(cwd), questionGuard, deps)).kind).toBe("deny");
    });

    test("SC10: a subagent's question never uses the exception", async () => {
      const { cwd, deps } = await runAfterPr("completed", ["learning.offered"]);
      const verdict = await runPreToolUse(asked(cwd, true), questionGuard, deps);
      expect(verdict.kind === "deny" ? verdict.message : "").not.toContain("orchestrate");
    });
  });

  test("question-guard refuses a question when the run cannot be read, while question-notice, advisory, lets it through", async () => {
    const { cwd, deps } = await setUp(running);
    const storage: IStorage = {
      ...deps.storage,
      runs: {
        ...deps.storage.runs,
        readState: async () => {
          throw new Error("bendit-flow.db is locked");
        },
      },
    };
    const ask = use(cwd, {
      kind: "question",
      questions: [{ question: "Ship?", options: ["Yes"] }],
    });

    const guarded = await runPreToolUse(ask, questionGuard, { ...deps, storage });
    const noticed = await runPreToolUse(ask, questionNotice, { ...deps, storage });

    expect(guarded.kind).toBe("deny");
    expect(guarded.kind === "deny" && guarded.message).toContain("bendit-flow.db is locked");
    expect(noticed).toEqual({ kind: "allow" });
  });

  test("a run the environment names that the database does not have, or a session not linked to it, refuses the question; a session outside any run is still asked", async () => {
    const { cwd, deps } = await setUp(running);
    const ask = (sessionId: string) =>
      use(
        cwd,
        { kind: "question", questions: [{ question: "Ship?", options: ["Yes"] }] },
        { sessionId },
      );

    const missing = await runPreToolUse(ask("s1"), questionGuard, {
      ...deps,
      env: { ...deps.env, BENDIT_FLOW_RUN_ID: "r-gone" },
    });
    const unlinked = await runPreToolUse(ask("s-unlinked"), questionGuard, deps);
    const plain = await runPreToolUse(ask("s-unlinked"), questionGuard, { ...deps, env: {} });

    expect(missing.kind === "deny" && missing.message).toContain("r-gone");
    expect(unlinked.kind === "deny" && unlinked.message).toContain("not linked");
    expect(plain).toEqual({ kind: "allow" });
  });

  test("SC521 (regression): with no saved policies, or from a session that names no run, questionGuard allows and records nothing, and questionNotice still records the question", async () => {
    const { cwd, deps, events } = await runWithDesignOpen();
    const call = use(cwd, ask, { toolName: "AskUserQuestion" });
    const stranger = use(cwd, ask, { toolName: "AskUserQuestion", sessionId: "s-9" });

    expect(await runPreToolUse(call, questionGuard, deps)).toEqual({ kind: "allow" });
    expect(await runPreToolUse(stranger, questionGuard, { ...deps, env: {} })).toEqual({
      kind: "allow",
    });
    expect(await events()).toEqual([]);

    expect(await runPreToolUse(call, questionNotice, deps)).toEqual({ kind: "allow" });
    expect((await events()).map((event) => event.type)).toEqual(["agent.question.asked"]);
  });
});

describe("bashAntipatterns", () => {
  const deps = {
    env: {},
    log: noopLogger,
    storage: memoryStorage(),
  };
  const run = (command: string) => bashAntipatterns.run(use(tmpdir(), shell(command)), deps);

  test("SC19 — the vendored script keeps its license and upstream pointer", async () => {
    const text = await readFile(
      join(import.meta.dir, "..", "..", "vendor", "bash-antipatterns.sh"),
      "utf8",
    );

    expect(text.split("\n")[0]).toBe("#!/usr/bin/env bash");
    expect(text).toContain("Copyright (c) 2026 Lauri Gates");
    expect(text).toContain("Permission is hereby granted, free of charge");
    expect(text).toContain(
      "https://github.com/laurigates/claude-plugins/blob/2e07766617d92e8955e9939014e949836b6356ba/hooks-plugin/hooks/bash-antipatterns.sh",
    );
    expect(text).toContain(
      "# PreToolUse hook for Bash tool - detects anti-patterns and reminds Claude",
    );
  });

  test("SC20, SC88 — a shell write to an ordinary file is refused, whichever agent sent it", async () => {
    const verdict = await run("echo hi > notes.md");

    expect(verdict.kind).toBe("deny");
    expect(verdict.kind === "deny" && verdict.message).toContain("Write tool");
  });

  test("SC21, SC88 (regression) — the orchestrate done heredoc still passes", async () => {
    const command = [
      "bendit-flow orchestrate done n1 --run feat-x --output - <<'JSON'",
      '{ "ok": true }',
      "JSON",
    ].join("\n");

    expect(await run(command)).toEqual({ kind: "allow" });
  });

  test("a call that is not a shell command is not its concern", async () => {
    expect(await bashAntipatterns.run(use(tmpdir(), write("notes.md")), deps)).toEqual({
      kind: "allow",
    });
  });

  test.each<[string, string, number]>([
    ["exits 1", "exit 1", 10_000],
    ["is killed by its time limit", "sleep 5", 200],
    ["prints nothing and exits 3", "cat >/dev/null; exit 3", 10_000],
  ])("SC22, SC88 — a guard script that %s refuses the call", async (_label, script, timeoutMs) => {
    const verdict = await checkShell(script, use(tmpdir(), shell("ls")), timeoutMs);

    expect(verdict.kind).toBe("deny");
    expect(verdict.kind === "deny" && verdict.message).toContain("bash-antipatterns");
  });

  test("a guard script's own refusal (exit 2) passes its reason on, and exit 0 allows", async () => {
    const call = use(tmpdir(), shell("ls"));
    expect(await checkShell("echo 'no, because' >&2; exit 2", call, 10_000)).toEqual({
      kind: "deny",
      message: "no, because",
    });
    expect(await checkShell("cat >/dev/null; exit 0", call, 10_000)).toEqual({ kind: "allow" });
  });
});
