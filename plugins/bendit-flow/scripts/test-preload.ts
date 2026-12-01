import { afterAll } from "bun:test";
import { mkdtempSync, readFileSync, realpathSync, rmSync } from "node:fs";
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
afterAll(() => rmSync(testTmp, { recursive: true, force: true }));

// A run function given no storage opens the bendit-flow home's database, so tests get a home of their own
// and never write the person's bendit-flow.db; a test that needs a home sets its own.
process.env.BENDIT_FLOW_HOME = join(testTmp, "bendit-flow-home");

// GitHub tokens are encrypted with a key from the OS keychain; tests keep theirs in a file in
// their own home, so no test reads or writes the person's keychain.
process.env.BENDIT_FLOW_KEY_STORE = "file";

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
