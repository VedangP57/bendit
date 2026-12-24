import { statSync } from "node:fs";
import { basename, dirname, join, matchesGlob } from "node:path";
import { isInsideDir } from "../workflow/done.ts";
import { expandPath, type PathBase, QUOTED_SPECIAL, shellCommands } from "./write-targets.ts";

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
// The default home under any user's home folder, however it is spelled, in any letter case: a
// macOS volume ignores case, so ~/.BENDIT-FLOW/token.key opens the real key.
const HOME_WORD =
  /(?:^|[\s=:"'(`])(?:~[\w.-]*|\$\{?HOME\}?|\/Users\/[^/\s"']+|\/home\/[^/\s"']+|\/root|\/var\/root)\/\.bendit-flow(?:-dev)?(?:\/|$|[\s"')`])/i;
const RUN_TIME = /[$`*?[]/;
// A brace list too big to expand stands for any text, a leading dot included: this wildcard, unlike
// `*`, may match a dot-name (`{.bendit-flow,a1,...}` can name the home).
const STAR_DOT = "\ue010";
export const GLOB = /[*?[\ue010]/;
const BRACE_LIMIT = 256;
const SUBSTITUTE_LIMIT = 16;
const CWD_LIMIT = 32;
const RANGE = /^(-?\d+|[A-Za-z])\.\.(-?\d+|[A-Za-z])$/;
const UNQUOTED_SPECIAL = new Map(
  Object.entries(QUOTED_SPECIAL).map(([bare, code]) => [code, bare]),
);
const SUBSTITUTION = /\$\(([^()]*)\)|`([^`]*)`/g;
const ASSIGNMENT =
  /(?:^|[;&|\n(]|\bexport\s+|\s)\s*([A-Za-z_]\w*)=((?:"[^"]*"|'[^']*'|[^\s;&|)])*)/g;
const SEARCHERS: ReadonlySet<string> = new Set(["grep", "egrep", "fgrep", "rg", "ag"]);
const SEARCH_VALUED: ReadonlySet<string> = new Set([
  "-e",
  "-f",
  "-m",
  "-A",
  "-B",
  "-C",
  "-g",
  "--glob",
  "-t",
  "--type",
  "-T",
  "-j",
  "-M",
  "--regexp",
  "--file",
  "--max-count",
  "--context",
  "--include",
  "--exclude",
  "--exclude-dir",
]);
const FIND_ACTIONS: ReadonlySet<string> = new Set([
  "-exec",
  "-execdir",
  "-ok",
  "-okdir",
  "-delete",
  "-fprint",
  "-fprint0",
  "-fprintf",
  "-fls",
]);
// What takes a list of files and runs, reads or archives each: a find/fd feeding one walks the home.
const FEEDERS = /\|\s*(?:xargs|parallel|cpio|pax)\b|\bwhile\b[^;]*\bread\b|<\s*<\(/;
const COPIERS: ReadonlySet<string> = new Set([
  "cp",
  "mv",
  "ln",
  "scp",
  "rsync",
  "ditto",
  "install",
]);
const ARCHIVERS: ReadonlySet<string> = new Set([
  "tar",
  "bsdtar",
  "gtar",
  "zip",
  "pax",
  "cpio",
  "7z",
  "7za",
  "7zz",
  "7zr",
]);

class TooMany extends Error {}

// The `}` closing the `{` at i, and its top-level commas; undefined when it is never closed.
const braceGroup = (word: string, i: number): { end: number; commas: number[] } | undefined => {
  let depth = 0;
  const commas: number[] = [];
  for (let j = i; j < word.length; j += 1) {
    if (word[j] === "{") depth += 1;
    else if (word[j] === "}") {
      depth -= 1;
      if (depth === 0) return { end: j, commas };
    } else if (word[j] === "," && depth === 1) commas.push(j);
  }
  return undefined;
};

const rangeParts = (body: string): readonly string[] | undefined => {
  const match = RANGE.exec(body);
  if (match === null) return undefined;
  const [, a = "", b = ""] = match;
  const numeric = /^-?\d+$/;
  if (numeric.test(a) !== numeric.test(b)) return undefined;
  const [low, high] = numeric.test(a) ? [Number(a), Number(b)] : [a.charCodeAt(0), b.charCodeAt(0)];
  if (Math.abs(high - low) > BRACE_LIMIT) throw new TooMany();
  const step = high >= low ? 1 : -1;
  const out: string[] = [];
  for (let n = low; n !== high + step; n += step) {
    out.push(numeric.test(a) ? String(n) : String.fromCharCode(n));
  }
  return out;
};

const braceWords = (word: string): readonly string[] => {
  for (let i = 0; i < word.length; i += 1) {
    if (word[i] !== "{" || word[i - 1] === "$") continue;
    const group = braceGroup(word, i);
    if (group === undefined) return [word];
    const { end: j, commas } = group;
    const cuts = [i, ...commas, j];
    const parts =
      commas.length > 0
        ? cuts.slice(0, -1).map((cut, k) => word.slice(cut + 1, cuts[k + 1]))
        : rangeParts(word.slice(i + 1, j));
    if (parts === undefined) {
      i = j;
      continue;
    }
    const out: string[] = [];
    for (const part of parts) {
      out.push(...braceWords(word.slice(0, i) + part + word.slice(j + 1)));
      if (out.length > BRACE_LIMIT) throw new TooMany();
    }
    return out;
  }
  return [word];
};

// A brace word too big to expand, as one glob: a range becomes `*` (never a dot), a list STAR_DOT,
// and a group that can hold a `/` ends the glob in `**`. It matches every word the braces stand for.
const braceStar = (word: string): string => {
  let out = "";
  for (let i = 0; i < word.length; i += 1) {
    const group = word[i] === "{" && word[i - 1] !== "$" ? braceGroup(word, i) : undefined;
    if (group === undefined) {
      out += word[i];
      continue;
    }
    const body = word.slice(i + 1, group.end);
    const expands = group.commas.length > 0 || RANGE.test(body);
    if (expands && body.includes("/")) {
      return out.includes("/") ? `${out.slice(0, out.lastIndexOf("/"))}/**` : "**";
    }
    out += !expands ? word.slice(i, group.end + 1) : group.commas.length > 0 ? STAR_DOT : "*";
    i = group.end;
  }
  return out;
};

// a{b,c}d is abd and acd, {1..3} is 1 2 3; ${...} is a variable. `coded` is the word with its
// quoted { } , . coded (QUOTED_SPECIAL), which are text. Past BRACE_LIMIT words, braceStar's glob.
export const braceExpand = (word: string, coded = word): readonly string[] => {
  let words: readonly string[];
  try {
    words = braceWords(coded);
  } catch (error) {
    if (!(error instanceof TooMany)) throw error;
    words = [braceStar(coded)];
  }
  return coded === word
    ? words
    : words.map((one) => [...one].map((char) => UNQUOTED_SPECIAL.get(char) ?? char).join(""));
};

// d=... set in this same command: each value a name is given (for $d and ${d} later on).
const assignmentsOf = (command: string): ReadonlyMap<string, readonly string[]> => {
  const found = new Map<string, string[]>();
  for (const [, name = "", raw = ""] of command.matchAll(ASSIGNMENT)) {
    const value = /^(["']).*\1$/.test(raw) ? raw.slice(1, -1) : raw;
    if (value.includes("$(") || value.includes("`")) continue;
    const values = found.get(name) ?? [];
    if (!values.includes(value)) values.push(value);
    found.set(name, values);
  }
  return found;
};

// The spellings of a word with this command's variables substituted, through chains (e=$d/x).
const substitute = (
  word: string,
  values: ReadonlyMap<string, readonly string[]>,
): readonly string[] => {
  let forms: readonly string[] = [word];
  // A name still unresolved after these rounds stays in the word, where unknownPartsNameStore judges
  // it as unknowable, never as resolved.
  for (let round = 0; round < 16; round += 1) {
    const next = new Set<string>();
    for (const form of forms) {
      let outs: readonly string[] = [form];
      const names = new Set(
        [...form.matchAll(/\$\{(\w+)\}|\$(\w+)/g)].map(([, braced, bare]) => braced ?? bare ?? ""),
      );
      for (const name of names) {
        const options = values.get(name);
        if (options === undefined) continue;
        const pattern = new RegExp(`\\$\\{${name}\\}|\\$${name}(?!\\w)`, "g");
        outs = outs.flatMap((out) => options.map((value) => out.replace(pattern, () => value)));
      }
      for (const out of outs) next.add(out);
    }
    const settled = [...next].slice(0, SUBSTITUTE_LIMIT);
    if (settled.length === forms.length && settled.every((form, i) => form === forms[i])) break;
    forms = settled;
  }
  return forms;
};

const homesOf = (here: PathBase): readonly string[] => [
  here.benditFlowHome,
  join(here.home, ".bendit-flow"),
  join(here.home, ".bendit-flow-dev"),
];

// An absolute glob that can match HOME or a path in it, compared folder by folder, in any case.
export const globReaches = (pattern: string, home: string): boolean => {
  const parts = pattern.split("/").filter((part) => part !== "");
  const wanted = home.split("/").filter((part) => part !== "");
  for (const [i, name] of wanted.entries()) {
    const part = parts[i];
    if (part === undefined) return false;
    if (part === "**") return true;
    if (name.startsWith(".") && !part.startsWith(".") && !part.startsWith(STAR_DOT)) return false;
    if (!matchesGlob(name.toLowerCase(), part.replaceAll(STAR_DOT, "*").toLowerCase()))
      return false;
  }
  return true;
};

const identity = (path: string): string | undefined => {
  try {
    const stat = statSync(path);
    return `${stat.dev}:${stat.ino}`;
  } catch {
    return undefined;
  }
};

// Inside a home by filesystem identity where the path exists (one of its folders IS the home,
// however it is spelled), else by lowercased path.
export const inAHome = (path: string, homes: readonly string[]): boolean => {
  const lower = path.toLowerCase();
  if (homes.some((home) => isInsideDir(home.toLowerCase(), lower))) return true;
  const ids = new Set(homes.map(identity).filter((id) => id !== undefined));
  if (ids.size === 0) return false;
  for (let at = path; ; at = dirname(at)) {
    const id = identity(at);
    if (id !== undefined && ids.has(id)) return true;
    if (dirname(at) === at) return false;
  }
};

// A folder holding a home (or the home): copying, archiving or searching it whole takes the home.
const aboveAHome = (path: string | undefined, homes: readonly string[]): boolean =>
  path !== undefined && homes.some((home) => isInsideDir(path.toLowerCase(), home.toLowerCase()));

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

type Judge = Readonly<{
  here: PathBase;
  homes: readonly string[];
  values: ReadonlyMap<string, readonly string[]>;
  coded: ReadonlyMap<string, string>;
  cwdUnknown: boolean;
}>;

// A relative path one of whose folders is spelled like a home's own name (.bendit-flow in any case,
// or a glob that can be it): judged so when a cd went somewhere this cannot know.
const namesAHomeFolder = (word: string, homes: readonly string[]): boolean => {
  const names = new Set([...homes.map((home) => basename(home).toLowerCase()), ".bendit-flow"]);
  return word.split("/").some((part) => {
    if (part === "" || part === "." || part === "..") return false;
    const lower = part.toLowerCase();
    return GLOB.test(part)
      ? [...names].some((name) => globReaches(`/${lower}`, `/${name}`))
      : names.has(lower);
  });
};

// UNKNOWABLE PARTS. A word holding a variable this command never resolves (set in an earlier call,
// never set, or a chain past the substitution bound) or a command substitution may be any path:
// `$e` may be ~, `$(find ~ -name '.b*')` may be the home. It is judged by its KNOWN pieces: a path
// component spelled like a home's folder or a store file (in any case, a glob in it honoured)
// refuses. A component holding a wildcard or an unknown part counts only with KNOWN_LETTERS letters
// or digits of its own, so `"$D"/*`, `$f.$ext` and `$NAME.key` do not.
const UNKNOWN_PART = "\ue011";
const STORE_FILES = [
  "token.key",
  "bendit-flow.db",
  "bendit-flow.db-wal",
  "bendit-flow.db-shm",
  "bendit-flow.db-journal",
];
const KNOWN_LETTERS = 4;
const PARAM = /^\$(?:[A-Za-z_]\w*|[0-9@*#?$!-])/;

// The word with each $( ), $(( )), backtick, ${..} and $name as one UNKNOWN_PART.
const maskUnknown = (word: string): string => {
  let out = "";
  for (let i = 0; i < word.length; ) {
    const two = word.slice(i, i + 2);
    if (two === "$(" || two === "${") {
      const [open, close] = two === "$(" ? ["(", ")"] : ["{", "}"];
      let depth = 0;
      let j = i + 1;
      for (; j < word.length; j += 1) {
        if (word[j] === open) depth += 1;
        else if (word[j] === close) {
          depth -= 1;
          if (depth === 0) break;
        }
      }
      out += UNKNOWN_PART;
      i = j + 1;
    } else if (word[i] === "`") {
      const j = word.indexOf("`", i + 1);
      out += UNKNOWN_PART;
      i = j === -1 ? word.length : j + 1;
    } else {
      const param = PARAM.exec(word.slice(i));
      out += param === null ? word[i] : UNKNOWN_PART;
      i += param === null ? 1 : param[0].length;
    }
  }
  return out;
};

const unknownPartsNameStore = (word: string, homes: readonly string[]): boolean => {
  const masked = maskUnknown(word);
  if (!masked.includes(UNKNOWN_PART)) return false;
  const names = [
    ...new Set([
      ...homes.map((home) => basename(home).toLowerCase()),
      ".bendit-flow",
      ".bendit-flow-dev",
    ]),
  ];
  return masked.split("/").some((part) => {
    const known = part.replaceAll(UNKNOWN_PART, "");
    if (known === "" || known === "." || known === "..") return false;
    const lower = part.toLowerCase();
    if (!part.includes(UNKNOWN_PART) && !GLOB.test(part)) {
      return names.includes(lower) || STORE_FILES.includes(lower);
    }
    if ((known.match(/[A-Za-z0-9]/g)?.length ?? 0) < KNOWN_LETTERS) return false;
    const pattern = lower.replaceAll(UNKNOWN_PART, STAR_DOT);
    return [...names, ...STORE_FILES].some((name) => globReaches(`/${pattern}`, `/${name}`));
  });
};

// One spelling of a word: brace-expanded and with this command's variables substituted.
const namesStoreAs = (word: string, { here, homes, cwdUnknown }: Judge): boolean => {
  const lower = word.toLowerCase();
  if (NAMES.some((name) => lower.includes(name))) return true;
  if (HOME_VARIABLE.test(word) || HOME_WORD.test(word)) return true;
  if (/[$`]/.test(word) && unknownPartsNameStore(word, homes)) return true;
  if (homes.some((home) => lower.includes(home.toLowerCase()))) return true;
  if (cwdUnknown && !/^[/~$]/.test(word) && namesAHomeFolder(word, homes)) return true;
  const abs = expandPath(word, here);
  if (abs === undefined) return false;
  return GLOB.test(abs) ? homes.some((home) => globReaches(abs, home)) : inAHome(abs, homes);
};

// A word names the store or reaches a home in any spelling.
const namesStore = (word: string, judge: Judge): boolean => {
  for (const [, dollar, tick] of word.matchAll(SUBSTITUTION)) {
    const inner = dollar ?? tick ?? "";
    if (inner.split(/\s+/).some((part) => part !== "" && namesStore(part, judge))) return true;
  }
  return braceExpand(word, judge.coded.get(word)).some((one) =>
    [one, ...substitute(one, judge.values)].some((form) => namesStoreAs(form, judge)),
  );
};

const operands = (args: readonly string[]): readonly string[] =>
  args.filter((arg) => !arg.startsWith("-"));

// grep/rg/ag (and git grep) may search FOR the store's names: their pattern is not a path.
const searchPaths = (args: readonly string[]): readonly string[] => {
  const paths: string[] = [];
  let pattern = false;
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i] ?? "";
    if (SEARCH_VALUED.has(arg)) {
      if (arg === "-e" || arg === "--regexp" || arg === "-f" || arg === "--file") pattern = true;
      if (arg === "-f" || arg === "--file") paths.push(args[i + 1] ?? "");
      i += 1;
    } else if (!arg.startsWith("-")) {
      if (pattern) paths.push(arg);
      pattern = true;
    }
  }
  return paths;
};

// rg's --hidden in any spelling: -., -uu, -uuu, also inside a cluster.
const hiddenFlag = (arg: string): boolean =>
  arg === "--hidden" ||
  arg === "--unrestricted" ||
  (/^-[A-Za-z.]+$/.test(arg) && (arg.includes(".") || (arg.match(/u/g)?.length ?? 0) >= 2));

const resolveIn = (word: string, judge: Judge): readonly (string | undefined)[] =>
  substitute(word, judge.values).map((form) => expandPath(form, judge.here));

// A walk, search, copy or archive that takes a whole folder above the home with it.
const takesHome = (
  name: string,
  args: readonly string[],
  command: string,
  judge: Judge,
): boolean => {
  const above = (word: string): boolean =>
    resolveIn(word, judge).some((path) => aboveAHome(path, judge.homes));
  if (name === "find" || name === "fd" || name === "fdfind") {
    const runs =
      FEEDERS.test(command) ||
      args.some(
        (arg) => FIND_ACTIONS.has(arg) || ["-x", "--exec", "-X", "--exec-batch"].includes(arg),
      );
    const pruned = args.some(
      (arg, i) => arg === "-prune" && /bendit-flow/i.test(args[i - 1] ?? ""),
    );
    const firstTest = args.findIndex((arg) => arg.startsWith("-") || arg === "(" || arg === "!");
    const roots =
      name === "find"
        ? firstTest === -1
          ? args
          : args.slice(0, firstTest)
        : operands(args).slice(1);
    // fd skips dot-folders, such as the default home, unless told to show them.
    const hidden = name === "find" || args.some(hiddenFlag) || args.includes("-H");
    return runs && hidden && !pruned && (roots.length === 0 ? ["."] : roots).some(above);
  }
  if (SEARCHERS.has(name)) {
    const recursive =
      name !== "grep" && name !== "egrep" && name !== "fgrep"
        ? args.some(hiddenFlag)
        : args.some((arg) => /^-[A-Za-z]*[rR]/.test(arg) || arg === "--recursive");
    return recursive && (searchPaths(args).length === 0 ? ["."] : searchPaths(args)).some(above);
  }
  if (COPIERS.has(name)) return operands(args).slice(0, -1).some(above);
  if (ARCHIVERS.has(name)) return operands(args).some(above);
  return false;
};

// The first command in a shell call that reaches bendit-flow's store, or undefined.
// Each command is judged from every folder it may run in (ShellCommand.cwds); too many to check
// refuses.
export const storeReference = (command: string, base: PathBase): string | undefined => {
  const values = assignmentsOf(command);
  const homes = homesOf(base);
  return shellCommands(command, base).find(
    ({ name, args, redirects, reads, coded, cwds, cwdUnknown, bodies }) => {
      const cli = CLI.test(basename(name));
      if (cwds.length > CWD_LIMIT) return true;
      if (cwds.some((cwd) => inAHome(cwd, homes))) return !cli;
      return cwds.some((cwd) => {
        const judge: Judge = { here: { ...base, cwd }, homes, values, coded, cwdUnknown };
        // Every redirection opens its file, read or write, on any command or on none (`exec 3<f`).
        if ([...redirects, ...reads].some((word) => namesStore(word, judge))) return true;
        if (cli) return false;
        if (SQLITE.has(name) && sqliteFileUnknown(args)) return true;
        if (showsOnly(name, args, command)) return false;
        const search = SEARCHERS.has(name) || (name === "git" && operands(args)[0] === "grep");
        const judged = search
          ? searchPaths(name === "git" ? args.slice(args.indexOf("grep") + 1) : args)
          : name === "cat" || name === "tee"
            ? args
            : [...args, ...bodies];
        return (
          judged.some((word) => namesStore(word, judge)) || takesHome(name, args, command, judge)
        );
      });
    },
  )?.name;
};
