import { basename, join, matchesGlob } from "node:path";
import { isInsideDir } from "../workflow/done.ts";
import { expandPath, type PathBase, shellCommands } from "./write-targets.ts";

// bendit-flow's store is its business alone: bendit-flow.db (every run's record, and users' GitHub
// tokens), the token key beside it and in the keychain, and the rest of the bendit-flow home. An agent
// works through the bendit-flow CLI, so a shell command that NAMES any of it is refused, reading
// included. The same rule as bendit's guard (block-dangerous-bash.py, flow-db-access), so a run is
// covered where bendit is not installed. By reference, not by write form: each list of write forms
// a review tried had a hole (pragma user_version(999), sqlite3 -Ac, sort -o, curl -o, php, osascript).
// Not caught: a path a script or program assembles at run time from pieces that name nothing here.

const CLI = /^bendit-flow(?:-dev|-remote)?$/;
const SQLITE: ReadonlySet<string> = new Set(["sqlite3", "sqlite"]);
const VALUED: ReadonlySet<string> = new Set([
  "-cmd",
  "-init",
  "-separator",
  "-newline",
  "-nullvalue",
  "-vfs",
  "-maxsize",
  "-lookaside",
  "-pagecache",
  "-mmap",
  "-heap",
  "-escape",
]);
const SHOWS_ONLY_GIT: ReadonlySet<string> = new Set([
  "commit",
  "tag",
  "log",
  "show",
  "diff",
  "notes",
]);
const NAMES = ["bendit-flow.db", "bendit-flow-token-key"];
const HOME_VARIABLE = /\$\{?BENDIT_FLOW_HOME\b/;
// The default home under any user's home folder, however it is spelled.
const HOME_WORD =
  /(?:^|[\s=:"'(])(?:~[\w.-]*|\$\{?HOME\}?|\/Users\/[^/\s"']+|\/home\/[^/\s"']+|\/root|\/var\/root)\/\.bendit-flow(?:-dev)?(?:\/|$|[\s"')])/;
const RUN_TIME = /[$`*?[]/;
const GLOB = /[*?[]/;

// An absolute glob that can match HOME or a path in it, compared folder by folder.
export const globReaches = (pattern: string, home: string): boolean => {
  const parts = pattern.split("/").filter((part) => part !== "");
  const wanted = home.split("/").filter((part) => part !== "");
  for (const [i, name] of wanted.entries()) {
    const part = parts[i];
    if (part === undefined) return false;
    if (part === "**") return true;
    if (!matchesGlob(name, part)) return false;
  }
  return true;
};

// A glob word that the shell could expand into a home: ~/.b*-flow is the home even when it is not there.
const globIntoHome = (word: string, here: PathBase): boolean => {
  if (!GLOB.test(word)) return false;
  const abs = expandPath(word, here);
  if (abs === undefined) return false;
  const homes = [
    here.benditFlowHome,
    join(here.home, ".bendit-flow"),
    join(here.home, ".bendit-flow-dev"),
  ];
  return homes.some((home) => globReaches(abs, home));
};

// echo, printf, or git commit/tag/log/show/diff/notes show text and open no file; a pipe anywhere
// in the call could hand that text to a shell, so then they count like any other command.
const showsOnly = (name: string, args: readonly string[], command: string): boolean => {
  if (command.includes("|")) return false;
  if (name === "echo" || name === "printf") return true;
  const sub = args.find((arg) => !arg.startsWith("-"));
  return name === "git" && sub !== undefined && SHOWS_ONLY_GIT.has(sub);
};

// sqlite3 whose database is a word only the shell knows ($DB, a glob): it may be bendit-flow.db.
const sqliteFileUnknown = (args: readonly string[]): boolean => {
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i] ?? "";
    if (VALUED.has(arg)) i += 1;
    else if (!arg.startsWith("-")) return RUN_TIME.test(arg.replace(/^~/, ""));
  }
  return false;
};

const insideHome = (path: string | undefined, base: PathBase): boolean =>
  path !== undefined && isInsideDir(base.benditFlowHome, path);

const namesStore = (word: string, here: PathBase): boolean =>
  NAMES.some((name) => word.includes(name)) ||
  HOME_VARIABLE.test(word) ||
  HOME_WORD.test(word) ||
  word.includes(here.benditFlowHome) ||
  insideHome(expandPath(word, here), here) ||
  globIntoHome(word, here);

// The first command in a shell call that reaches bendit-flow's store, or undefined.
export const storeReference = (command: string, base: PathBase): string | undefined =>
  shellCommands(command, base).find(({ name, args, redirects, cwd, bodies }) => {
    const here = { ...base, cwd };
    const cli = CLI.test(basename(name));
    if (insideHome(cwd, base)) return !cli;
    if (redirects.some((word) => namesStore(word, here))) return true;
    if (cli) return false;
    if (SQLITE.has(name) && sqliteFileUnknown(args)) return true;
    if (showsOnly(name, args, command)) return false;
    const words = name === "cat" || name === "tee" ? args : [...args, ...bodies];
    return words.some((word) => namesStore(word, here));
  })?.name;
