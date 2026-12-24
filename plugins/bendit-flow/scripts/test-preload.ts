import { afterAll } from "bun:test";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";

// Bun 1.4.2 and older hang `bun test --parallel` (oven-sh/bun#44581) and drop process.env changes
// from the processes a test starts, so a run on one never ends. Fail before the first test instead.
const bunRange: string = JSON.parse(
  readFileSync(join(import.meta.dir, "..", "package.json"), "utf8"),
).engines.bun;
if (!Bun.semver.satisfies(Bun.version, bunRange)) {
  throw new Error(
    `Bun ${Bun.version} cannot run this suite: it needs Bun ${bunRange} (run: bun upgrade)`,
  );
}

// `bun run` puts the repo's tool binaries (ast-grep, which the bash guard parses with) on PATH and
// a bare `bun test` does not, so the suite finds them however it is started.
process.env.PATH = `${join(import.meta.dir, "..", "node_modules", ".bin")}${delimiter}${process.env.PATH ?? ""}`;

// Tests leave their temp folders behind, and once the system temp folder holds hundreds of
// thousands of them every bun the e2e tests start there loads several times slower. Each run
// gets a fresh folder, inherited by the processes it spawns. Under --parallel each file loads this
// preload in a worker that never exits, so the folder goes when the file's tests end.
const testTmp = realpathSync(mkdtempSync(join(tmpdir(), "bendit-flow-test-")));
process.env.TMPDIR = testTmp;
// Registered last of all a file's afterAll hooks run, so a file's own cleanup has run by then.
afterAll(() => {
  const leaked = reapLeftovers(testTmp);
  rmSync(testTmp, { recursive: true, force: true });
  if (leaked.length > 0) {
    throw new Error(
      `tests left these running (now killed); stop what a test starts in its own afterAll or finally:\n${leaked.join("\n")}`,
    );
  }
}, 60_000);

// A run function given no storage opens the bendit-flow home's database, so tests get a home of their own
// and never write the person's bendit-flow.db; a test that needs a home sets its own.
process.env.BENDIT_FLOW_HOME = join(testTmp, "bendit-flow-home");

// The person's credentials are out of reach. Two layers:
//   1. scripts/test-env.sh, before bun starts (`bun run test` and CI use it): Bun.spawn and
//      Bun.which resolve a bare command with the PATH bun started with, so only a fake on that PATH
//      stops a bare `security` or `gh`. Without it this refuses to run.
//   2. Here, at load time: the fakes are copied into this file's temp folder and put first on PATH
//      (which node's spawn, sh and every child read), the tools' env paths point at them, HOME and
//      git's global config are temp ones, and git reads no system config and never prompts.
// A run that reached the real `security` once left test items in the login keychain and a password
// dialog open; one that reached the real `gh auth status` read the person's GitHub token.
const FAKE_TOOLS = ["security", "secret-tool", "gh"] as const;
const fakeKeychainDir = realpathSync(join(import.meta.dir, "fake-keychain"));
const isolation: string[] = [];
for (const tool of FAKE_TOOLS) {
  const found = Bun.which(tool);
  if (found === null || realpathSync(found) !== join(fakeKeychainDir, tool)) {
    isolation.push(`${tool} on PATH is ${found ?? "missing"}, not ${join(fakeKeychainDir, tool)}`);
  }
}
for (const name of ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"]) {
  if (process.env[name] !== undefined) isolation.push(`${name} is set`);
}
if (isolation.length > 0) {
  throw new Error(
    `run the tests through scripts/test-env.sh (bun run test does), or they reach your real credentials:\n${isolation.join("\n")}`,
  );
}
const fakeBin = join(testTmp, "fake-bin");
mkdirSync(fakeBin);
for (const tool of FAKE_TOOLS) {
  copyFileSync(join(fakeKeychainDir, tool), join(fakeBin, tool));
  chmodSync(join(fakeBin, tool), 0o755);
}
process.env.PATH = `${fakeBin}${delimiter}${process.env.PATH ?? ""}`;
process.env.BENDIT_FLOW_SECURITY_BIN = join(fakeBin, "security");
process.env.BENDIT_FLOW_SECRET_TOOL_BIN = join(fakeBin, "secret-tool");
process.env.BENDIT_FLOW_GH_BIN = join(fakeBin, "gh");
// Every fake appends its argv here. test-env.sh names one log for the whole run.
process.env.FAKE_LOG ||= join(testTmp, "fake-calls.log");
process.env.BENDIT_FLOW_FAKE_KEYCHAIN = join(testTmp, "fake-keychain");
// The fakes name the test file a call came from.
process.env.BENDIT_FLOW_TEST_FILE = Bun.main;
process.env.HOME = join(testTmp, "home");
mkdirSync(process.env.HOME);
process.env.GIT_CONFIG_GLOBAL = join(testTmp, "gitconfig");
writeFileSync(
  process.env.GIT_CONFIG_GLOBAL,
  "[user]\n\tname = bendit-flow test\n\temail = test@example.invalid\n[commit]\n\tgpgsign = false\n",
);
process.env.GIT_CONFIG_NOSYSTEM = "1";
process.env.GIT_TERMINAL_PROMPT = "0";
process.env.GCM_INTERACTIVE = "never";

// Launching Claude adds its folder to Claude's trusted list, so tests get a config of their own
// and never write the person's ~/.claude.json.
process.env.CLAUDE_CONFIG_DIR = join(testTmp, "claude-config");

// Tests run outside the bendit-flow CLI, so they set what its entry sets when run from source. Always set,
// never kept: inside a bendit-flow session BENDIT_FLOW_SELF names the installed binary, whose skills and workflows
// are not this checkout's.
process.env.BENDIT_FLOW_SELF = JSON.stringify([
  process.execPath,
  "--no-env-file",
  join(import.meta.dir, "..", "packages", "cli", "src", "index.ts"),
]);

// Started inside a bendit-flow session, a test would see its pane and run: `orchestrate init` renames
// whatever pane $TMUX_PANE names, and `skill run` loads whatever run $BENDIT_FLOW_RUN_ID names. A test
// that needs either passes its own.
for (const name of ["TMUX", "TMUX_PANE", "BENDIT_FLOW_RUN_ID"]) delete process.env[name];

// The stop that ends a run's finishing turn kills the run's registered terminal on bendit-flow's tmux
// server, so tests get a server of their own and never reach the person's real sessions; a test
// that drives tmux passes its own.
process.env.BENDIT_FLOW_TMUX_SOCKET ??= `bendit-flow-test-${process.pid}`;

// What this file's tests started and left running: bendit-flow servers whose binary or home
// (the server's cwd) lies in this file's temp folder, and tmux servers on a bendit-flow-* socket
// that were started with this file's TMPDIR. Each is killed, its whole process group for a
// server, and named, so the suite fails and no test server outlives the run.
function reapLeftovers(tmp: string): string[] {
  const leaked: string[] = [];
  const text = (argv: string[]): string =>
    spawnSync(argv[0] ?? "", argv.slice(1), { encoding: "utf8", timeout: 5000 }).stdout ?? "";
  const ownGroup = Number(text(["ps", "-o", "pgid=", "-p", String(process.pid)]).trim());
  const processes = text(["ps", "-A", "-o", "pid=,pgid=,command="]);
  for (const line of processes.split("\n")) {
    const match = line.match(/^\s*(\d+)\s+(\d+)\s+(.*)$/);
    if (match === null || !(match[3] ?? "").includes("server start")) continue;
    const pid = Number(match[1]);
    const group = Number(match[2]);
    const cwd =
      text(["lsof", "-a", "-p", String(pid), "-d", "cwd", "-Fn"])
        .split("\n")
        .find((field) => field.startsWith("n"))
        ?.slice(1) ?? "";
    if (!(match[3] ?? "").includes(tmp) && !cwd.startsWith(tmp)) continue;
    leaked.push(`server pid ${pid} (cwd ${cwd}): ${match[3]}`);
    try {
      process.kill(group > 1 && group !== ownGroup ? -group : pid, "SIGKILL");
    } catch {}
  }
  // Only sockets a live tmux server answers on: the socket folder holds thousands of dead ones, and
  // asking each would outlast the hook. A server keeps the `tmux -L <name> ...` it was started with.
  const names = new Set<string>();
  for (const line of processes.split("\n")) {
    const socket = line.match(/\btmux\b.*\s-L\s+(\S+)/)?.[1];
    if (socket !== undefined) names.add(socket);
  }
  for (const name of names) {
    const started = text(["tmux", "-L", name, "show-environment", "-g", "TMPDIR"]).trim();
    if (started.replace(/^TMPDIR=/, "").replace(/\/+$/, "") !== tmp) continue;
    leaked.push(`tmux server -L ${name}`);
    spawnSync("tmux", ["-L", name, "kill-server"], { timeout: 5000 });
  }
  return leaked;
}
