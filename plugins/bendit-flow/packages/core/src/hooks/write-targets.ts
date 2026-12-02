import { basename, join, matchesGlob, resolve } from "node:path";

// Where a command runs, and what `~`, `$HOME` and `$BENDIT_FLOW_HOME` stand for there.
export type PathBase = Readonly<{ cwd: string; home: string; benditFlowHome: string }>;

const WRAPPERS: ReadonlySet<string> = new Set(["sudo", "command", "nohup", "time", "exec"]);
const REMOVERS: ReadonlySet<string> = new Set(["rm", "unlink", "shred", "truncate", "tee"]);
// Commands whose last operand is the destination; a folder destination gets each source's name.
// mv also takes each source away.
const COPIERS: ReadonlySet<string> = new Set(["cp", "install", "rsync", "ln"]);
const IN_PLACE_EDITORS: ReadonlySet<string> = new Set(["sed", "perl", "ruby"]);
const INTERPRETERS: ReadonlySet<string> = new Set([
  "python",
  "python3",
  "node",
  "bun",
  "deno",
  "perl",
  "ruby",
]);
// `-i`, `-i.bak`, `-pi`, `-pie`: a cluster of lowercase flags holding `i`; not `-Ilib` or `-Mstrict`.
const IN_PLACE_FLAG = /^-[a-z]*i[a-z]*(?:\..*)?$/;
const CODE_FLAGS: ReadonlySet<string> = new Set(["-c", "-e", "-E", "--eval", "-p"]);
const SCRIPT_FLAGS: ReadonlySet<string> = new Set(["-e", "-f", "--expression", "--file"]);
// A call whose first quoted argument is a path it writes, moves or deletes.
const WRITE_CALL =
  /\b(open|(?:write|append)File(?:Sync)?|(?:unlink|rename|rm|truncate)(?:Sync)?|remove|Bun\.write)\s*\(/g;
const PATH_METHOD =
  /\bPath\(\s*(["'])((?:(?!\1).)+)\1\s*\)\s*\.(?:write_text|write_bytes|unlink|rename|replace|touch)\b/g;
const FIRST_QUOTED = /^\s*(["'])((?:(?!\1).)+)\1/;
const WRITE_MODE = /^\s*,\s*(?:mode\s*=\s*)?["'][^"']*[wax+]/;
const HEREDOC = /<<-?\s*(?:'([^']+)'|"([^"]+)"|([A-Za-z_][\w]*))/;
// Output: >, >>, >|, N>, {fd}>, &>, &>>; `>&word` is a file unless word is an fd (digits or -).
const REDIRECT_OPERATOR = /^(?:(?:\d+|\{\w+\})?>[>|]?|&>>?)$/;
const REDIRECT_ATTACHED = /^(?:(?:\d+|\{\w+\})?>[>|]?|&>>?)(.+)$/;
// Input: <, <>, N<, {fd}<, N<>; not << (heredoc), <<< (here-string) or <& (fd duplication).
const READ_OPERATOR = /^(?:\d+|\{\w+\})?<>?$/;
const READ_ATTACHED = /^(?:\d+|\{\w+\})?<>?([^<&>(].*)$/;
const FD = /^(?:\d+|-)$/;
const ASSIGNMENT = /^[A-Za-z_]\w*=/;
const HOME_PREFIX = /^(?:~|\$HOME|\$\{HOME\})(?=\/|$)/;
const BENDIT_FLOW_HOME_PREFIX = /^(?:\$BENDIT_FLOW_HOME|\$\{BENDIT_FLOW_HOME\})(?=\/|$)/;
const SEPARATORS: ReadonlySet<string> = new Set([";", "&", "|", "\n", "(", ")"]);

// The absolute path a word names, or undefined when it holds a variable this cannot know.
export const expandPath = (word: string, base: PathBase): string | undefined => {
  const expanded = word
    .replace(HOME_PREFIX, base.home)
    .replace(BENDIT_FLOW_HOME_PREFIX, base.benditFlowHome);
  return expanded.includes("$") ? undefined : resolve(base.cwd, expanded);
};

type Heredoc = Readonly<{ word: string; strip: boolean }>;
type Body = Readonly<{ opener: string; lines: readonly string[] }>;

const heredocOf = (line: string): Heredoc | undefined => {
  const match = HEREDOC.exec(line);
  if (match === null || line.includes("<<<")) return undefined;
  const word = match[1] ?? match[2] ?? match[3];
  return word === undefined ? undefined : { word, strip: match[0].startsWith("<<-") };
};

// A heredoc body is data for the command that opened it, never a command itself.
const splitHeredocs = (command: string): Readonly<{ text: string; bodies: readonly Body[] }> => {
  const kept: string[] = [];
  const bodies: Body[] = [];
  let open: (Heredoc & { opener: string; lines: string[] }) | undefined;
  for (const line of command.split("\n")) {
    if (open === undefined) {
      kept.push(line);
      const heredoc = heredocOf(line);
      open = heredoc === undefined ? undefined : { ...heredoc, opener: line, lines: [] };
      continue;
    }
    if ((open.strip ? line.replace(/^\t+/, "") : line) !== open.word) {
      open.lines.push(line);
      continue;
    }
    bodies.push({ opener: open.opener, lines: open.lines });
    open = undefined;
  }
  return { text: kept.join("\n"), bodies };
};

const startsWord = (text: string, i: number): boolean =>
  i === 0 || /\s/.test(text.charAt(i - 1)) || SEPARATORS.has(text.charAt(i - 1));

// Where the `$( )` or backtick substitution starting at i ends (the index of its closing character),
// or undefined when there is none there. `$((` is arithmetic, not a command.
const substitutionEnd = (text: string, i: number): number | undefined => {
  if (text.charAt(i) === "`") {
    for (let j = i + 1; j < text.length; j += 1) {
      if (text.charAt(j) === "\\") j += 1;
      else if (text.charAt(j) === "`") return j;
    }
    return text.length - 1;
  }
  if (!text.startsWith("$(", i) || text.startsWith("$((", i)) return undefined;
  let depth = 0;
  let quote: string | undefined;
  // The depth at which each open `case` began: inside one, a `)` at that depth ends a pattern, not
  // the substitution (parked R5-2: `$(case x in x) ...;; esac)` closed at the pattern's `)`).
  const cases: number[] = [];
  const wordAt = (j: number, word: string): boolean =>
    text.startsWith(word, j) &&
    startsWord(text, j) &&
    (j + word.length >= text.length || /[\s;)&|]/.test(text.charAt(j + word.length)));
  for (let j = i + 1; j < text.length; j += 1) {
    const char = text.charAt(j);
    if (quote !== undefined) {
      if (char === "\\" && quote === '"') j += 1;
      else if (char === quote) quote = undefined;
    } else if (char === "'" || char === '"') quote = char;
    else if (char === "\\") j += 1;
    else if (wordAt(j, "case")) {
      cases.push(depth);
      j += 3;
    } else if (wordAt(j, "esac") && cases.length > 0) {
      cases.pop();
      j += 3;
    } else if (char === "(") depth += 1;
    else if (char === ")") {
      if (cases.length > 0 && cases[cases.length - 1] === depth) continue;
      depth -= 1;
      if (depth === 0) return j;
    }
  }
  return text.length - 1;
};

// Splits on separators outside quotes and drops `#` comments; an unclosed quote runs to the end.
// A `$( )` or backtick substitution stays whole inside the word that holds it (its value is part of
// that word), and its own commands follow as segments of their own.
const splitSegments = (text: string): readonly string[] => {
  const segments: string[] = [];
  const inner: string[] = [];
  let current = "";
  let quote: string | undefined;
  for (let i = 0; i < text.length; i += 1) {
    const char = text.charAt(i);
    const end = quote === "'" ? undefined : substitutionEnd(text, i);
    if (end !== undefined) {
      current += text.slice(i, end + 1);
      inner.push(...splitSegments(text.slice(char === "`" ? i + 1 : i + 2, end)));
      i = end;
      continue;
    }
    if (quote !== undefined) {
      current += char;
      if (char === "\\" && quote === '"') {
        current += text.charAt(i + 1);
        i += 1;
      } else if (char === quote) quote = undefined;
      continue;
    }
    if (char === "#" && startsWord(text, i)) {
      const newline = text.indexOf("\n", i);
      i = newline === -1 ? text.length : newline - 1;
    } else if (char === "\\") {
      current += char + text.charAt(i + 1);
      i += 1;
    } else if (char === "'" || char === '"') {
      quote = char;
      current += char;
    } else if (char === "&" && (text.charAt(i - 1) === ">" || text.charAt(i + 1) === ">")) {
      current += char;
    } else if (char === "|" && text.charAt(i - 1) === ">") {
      // `>|` is a redirection (clobber), not a pipe.
      current += char;
    } else if (SEPARATORS.has(char)) {
      segments.push(current);
      current = "";
    } else current += char;
  }
  segments.push(current);
  return [...segments, ...inner];
};

// A quoted { } , or . is text, not brace syntax (bash brace-expands only bare text): with `coded`,
// each is swapped for a private character that braceExpand leaves alone and then swaps back.
export const QUOTED_SPECIAL: Readonly<Record<string, string>> = {
  "{": "\ue001",
  "}": "\ue002",
  ",": "\ue003",
  ".": "\ue004",
};
const quotedChar = (char: string, coded: boolean): string =>
  coded ? (QUOTED_SPECIAL[char] ?? char) : char;

const shellWords = (segment: string, coded = false): readonly string[] | undefined => {
  const words: string[] = [];
  let current = "";
  let inWord = false;
  let quote: string | undefined;
  for (let i = 0; i < segment.length; i += 1) {
    const char = segment.charAt(i);
    const end = quote === "'" ? undefined : substitutionEnd(segment, i);
    if (end !== undefined) {
      // a substitution is one piece of the word, kept as written
      current += segment.slice(i, end + 1);
      inWord = true;
      i = end;
      continue;
    }
    if (quote === "'") {
      if (char === "'") quote = undefined;
      else current += quotedChar(char, coded);
    } else if (quote === '"') {
      if (char === "\\" && (segment.charAt(i + 1) === '"' || segment.charAt(i + 1) === "\\")) {
        current += segment.charAt(i + 1);
        i += 1;
      } else if (char === '"') quote = undefined;
      else current += quotedChar(char, coded);
    } else if (char === "'" || char === '"') {
      quote = char;
      inWord = true;
    } else if (char === "\\") {
      current += quotedChar(segment.charAt(i + 1), coded);
      inWord = true;
      i += 1;
    } else if (/\s/.test(char)) {
      if (inWord) words.push(current);
      current = "";
      inWord = false;
    } else {
      current += char;
      inWord = true;
    }
  }
  if (quote !== undefined) return undefined;
  if (inWord) words.push(current);
  return words;
};

type Split = Readonly<{
  argv: readonly string[];
  redirects: readonly string[];
  reads: readonly string[];
}>;

// The words, the files written by redirection (redirects) and the files read by it (reads; `<>`
// counts as read). fd duplications (2>&1, <&3) name no file.
const splitRedirects = (words: readonly string[]): Split => {
  const argv: string[] = [];
  const redirects: string[] = [];
  const reads: string[] = [];
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i] ?? "";
    const attached = REDIRECT_ATTACHED.exec(word)?.[1];
    const dup = /^(?:\d+|\{\w+\})?[<>]&(.*)$/.exec(word);
    if (REDIRECT_OPERATOR.test(word)) {
      const target = words[i + 1];
      if (target !== undefined) redirects.push(target);
      i += 1;
    } else if (READ_OPERATOR.test(word)) {
      const target = words[i + 1];
      if (target !== undefined) reads.push(target);
      i += 1;
    } else if (dup !== null) {
      // `>&file` writes the file; `>& file` takes the next word; `>&2`, `<&3`, `>&-` are fds.
      const target = dup[1] === "" ? words[i + 1] : dup[1];
      if (dup[1] === "") i += 1;
      if (target !== undefined && !FD.test(target) && word.includes(">")) redirects.push(target);
    } else if (attached !== undefined) {
      redirects.push(attached);
    } else if (READ_ATTACHED.test(word)) {
      reads.push(READ_ATTACHED.exec(word)?.[1] ?? "");
    } else if (!word.startsWith("<")) {
      argv.push(word);
    }
  }
  return { argv, redirects, reads };
};

const dropWrappers = (argv: readonly string[]): readonly string[] => {
  let rest = argv;
  for (;;) {
    const [first = "", ...tail] = rest;
    if (ASSIGNMENT.test(first) || WRAPPERS.has(basename(first))) rest = tail;
    else if (basename(first) === "env")
      rest = tail.filter((word) => !word.startsWith("-") && !ASSIGNMENT.test(word));
    else return rest;
  }
};

const callPath = (name: string, rest: string): readonly string[] => {
  const path = FIRST_QUOTED.exec(rest);
  if (path?.[2] === undefined) return [];
  if (name === "open" && !WRITE_MODE.test(rest.slice(path[0].length))) return [];
  return [path[2]];
};

// The paths interpreter code writes: the first quoted argument of each write call.
const codeWrites = (code: string): readonly string[] => [
  ...[...code.matchAll(WRITE_CALL)].flatMap((call) =>
    callPath(call[1] ?? "", code.slice((call.index ?? 0) + call[0].length)),
  ),
  ...[...code.matchAll(PATH_METHOD)].flatMap((call) => (call[2] === undefined ? [] : [call[2]])),
];

const operandsOf = (args: readonly string[]): readonly string[] =>
  args.filter((arg) => arg !== "" && !arg.startsWith("-"));

const copyTargets = (operands: readonly string[]): readonly string[] => {
  const destination = operands.at(-1);
  if (destination === undefined) return [];
  const intoFolder = operands.slice(0, -1).map((source) => join(destination, basename(source)));
  return [destination, ...intoFolder];
};

// sed takes its script as the first operand unless -e or -f names it; perl and ruby take it after -e.
const inPlaceTargets = (name: string, args: readonly string[]): readonly string[] => {
  if (!args.some((arg) => IN_PLACE_FLAG.test(arg) || arg.startsWith("--in-place"))) return [];
  const withoutCode = args.filter((_, i) => !CODE_FLAGS.has(args[i - 1] ?? ""));
  const operands = operandsOf(withoutCode);
  const scriptFirst = name === "sed" && !args.some((arg) => SCRIPT_FLAGS.has(arg));
  return scriptFirst ? operands.slice(1) : operands;
};

const inlineCodeTargets = (args: readonly string[]): readonly string[] => {
  const flag = args.findIndex((arg) => CODE_FLAGS.has(arg));
  const code = flag === -1 ? undefined : args[flag + 1];
  return code === undefined ? [] : codeWrites(code);
};

const commandTargets = (name: string, args: readonly string[]): readonly string[] => {
  const operands = operandsOf(args);
  if (REMOVERS.has(name)) return operands;
  if (name === "mv") return [...operands.slice(0, -1), ...copyTargets(operands)];
  if (COPIERS.has(name)) return copyTargets(operands);
  if (name === "dd") return args.filter((arg) => arg.startsWith("of=")).map((arg) => arg.slice(3));
  const inPlace = IN_PLACE_EDITORS.has(name) ? inPlaceTargets(name, args) : [];
  const inline = INTERPRETERS.has(name) ? inlineCodeTargets(args) : [];
  return [...inPlace, ...inline];
};

const SHELLS: ReadonlySet<string> = new Set(["bash", "sh", "zsh", "dash"]);
const SHELL_COMMAND_FLAG = /^-[a-z]*c[a-z]*$/;
const MAX_NESTING = 3;

// The script a shell -c or eval runs, which is a command in its own right.
const nestedScript = (name: string, args: readonly string[]): string | undefined => {
  if (name === "eval") return args.join(" ");
  if (!SHELLS.has(name)) return undefined;
  const flag = args.findIndex((arg) => SHELL_COMMAND_FLAG.test(arg));
  return flag === -1 ? undefined : args[flag + 1];
};

type Segment = Readonly<{
  name: string;
  args: readonly string[];
  redirects: readonly string[];
  reads: readonly string[];
  coded: ReadonlyMap<string, string>;
}>;

// A segment's command name, its arguments and its redirection targets; undefined when it can't be read.
const parseSegment = (segment: string): Segment | undefined => {
  const words = shellWords(segment);
  if (words === undefined) return undefined;
  const { argv: raw, redirects, reads } = splitRedirects(words);
  const [command = "", ...args] = dropWrappers(raw);
  const codedWords = shellWords(segment, true) ?? [];
  const coded = new Map<string, string>();
  for (const [i, word] of words.entries()) {
    const form = codedWords[i];
    if (form !== undefined && form !== word && !coded.has(word)) coded.set(word, form);
  }
  return { name: basename(command), args, redirects, reads, coded };
};

// A heredoc feeding an interpreter is its program, so its write calls count.
const heredocTargets = (bodies: readonly Body[]): readonly string[] =>
  bodies.flatMap((body) => {
    const opener = splitSegments(body.opener).find((segment) => segment.includes("<<")) ?? "";
    const name = parseSegment(opener)?.name ?? "";
    return INTERPRETERS.has(name) ? codeWrites(body.lines.join("\n")) : [];
  });

const expandAll = (paths: readonly string[], base: PathBase): readonly string[] =>
  paths.flatMap((path) => {
    const expanded = expandPath(path, base);
    return expanded === undefined ? [] : [expanded];
  });

type TargetsOf = (name: string, args: readonly string[]) => readonly string[];

// The absolute paths targetsOf picks out of each command, redirects included when asked.
const walkShell = (
  command: string,
  base: PathBase,
  targetsOf: TargetsOf,
  withWrites: boolean,
  depth: number,
): readonly string[] => {
  const { text: commands, bodies } = splitHeredocs(command);
  let cwd = base.cwd;
  const targets: string[] = withWrites ? [...expandAll(heredocTargets(bodies), base)] : [];
  for (const text of splitSegments(commands)) {
    const segment = parseSegment(text);
    if (segment === undefined) continue;
    const { name, args, redirects } = segment;
    const here = { ...base, cwd };
    if (name === "cd" && args[0] !== undefined) {
      cwd = expandPath(args[0], here) ?? cwd;
      continue;
    }
    const script = depth < MAX_NESTING ? nestedScript(name, args) : undefined;
    if (script !== undefined) {
      targets.push(...walkShell(script, here, targetsOf, withWrites, depth + 1));
    }
    const named = targetsOf(name, args);
    targets.push(...expandAll(withWrites ? [...redirects, ...named] : named, here));
  }
  return targets;
};

export type ShellCommand = Readonly<{
  name: string;
  // its words after the command name, quotes removed; redirection targets are left out
  args: readonly string[];
  redirects: readonly string[];
  // files its input redirections open: `< f`, `3<f`, `<>f`
  reads: readonly string[];
  // a word whose quoted { } , . differ from bare ones, as QUOTED_SPECIAL codes them
  coded: ReadonlyMap<string, string>;
  cwd: string;
  // every folder it may run in: a `cd` that fails leaves the shell where it was, and the next
  // command still runs, so each cd adds its folder to those before it
  cwds: readonly string[];
  // a cd went somewhere this cannot know (`cd "$X"`, `cd -`)
  cwdUnknown: boolean;
  // the bodies of the heredocs the command's own line opens
  bodies: readonly string[];
}>;

// Every simple command a shell command runs, `sh -c` and eval scripts included, each with the
// heredoc bodies its line opens. A segment it cannot parse is left out.
export const shellCommands = (
  command: string,
  base: PathBase,
  depth = 0,
): readonly ShellCommand[] => {
  const { text: commands, bodies } = splitHeredocs(command);
  let cwd = base.cwd;
  let cwds: readonly string[] = [base.cwd];
  let cwdUnknown = false;
  const found: ShellCommand[] = [];
  for (const text of splitSegments(commands)) {
    const segment = parseSegment(text);
    if (segment === undefined) continue;
    const { name, args, redirects, reads, coded } = segment;
    const here = { ...base, cwd };
    if (name === "cd" || name === "pushd" || name === "popd") {
      const target = args.find((arg) => arg === "-" || !arg.startsWith("-"));
      if (name === "popd" || target === "-" || target?.startsWith("+")) cwdUnknown = true;
      else {
        const next = cwds.map((from) => expandPath(target ?? "~", { ...base, cwd: from }));
        if (next.includes(undefined) || /[*?[`]/.test(target ?? "")) cwdUnknown = true;
        const known = next.filter((path): path is string => path !== undefined);
        cwds = [...new Set([...cwds, ...known])];
        cwd = known.at(-1) ?? cwd;
      }
      if (reads.length === 0 && redirects.length === 0) continue;
    }
    const script = depth < MAX_NESTING ? nestedScript(name, args) : undefined;
    if (script !== undefined) {
      found.push(
        ...shellCommands(script, here, depth + 1).map((inner) => ({
          ...inner,
          cwds: [...new Set([...cwds, ...inner.cwds])],
          cwdUnknown: cwdUnknown || inner.cwdUnknown,
        })),
      );
    }
    const own = text.includes("<<")
      ? bodies
          .filter((body) => body.opener.includes(text.trim()))
          .map((body) => body.lines.join("\n"))
      : [];
    found.push({ name, args, redirects, reads, coded, cwd, cwds, cwdUnknown, bodies: own });
  }
  return found;
};

// The absolute paths a shell command writes, moves or deletes. A segment it cannot parse gives none.
export const shellWriteTargets = (command: string, base: PathBase): readonly string[] =>
  walkShell(command, base, commandTargets, true, 0);

const FIND_DELETERS: ReadonlySet<string> = new Set(["rm", "unlink", "shred"]);
const FIND_NAME_TESTS: ReadonlySet<string> = new Set(["-name", "-iname"]);

// find deletes under its starting points, unless every -name it tests misses fileNames.
const findRemovals = (args: readonly string[], fileNames: readonly string[]): readonly string[] => {
  const deletes = args.some(
    (arg, i) =>
      arg === "-delete" ||
      ((arg === "-exec" || arg === "-execdir") && FIND_DELETERS.has(basename(args[i + 1] ?? ""))),
  );
  if (!deletes) return [];
  const names = args.filter((_, i) => FIND_NAME_TESTS.has(args[i - 1] ?? ""));
  const matches = names.some((pattern) => fileNames.some((file) => matchesGlob(file, pattern)));
  if (names.length > 0 && !matches) return [];
  const expression = args.findIndex((arg) => arg.startsWith("-") || arg === "(" || arg === "!");
  return expression === -1 ? args : args.slice(0, expression);
};

// What a command deletes or moves away whole, folders included: rm's operands, mv's sources, the
// destination rsync --delete prunes, and find's starting points when it deletes.
const removalsOf = (
  name: string,
  args: readonly string[],
  fileNames: readonly string[],
): readonly string[] => {
  const operands = operandsOf(args);
  if (name === "rm" || name === "rmdir" || name === "unlink" || name === "shred") return operands;
  if (name === "mv") return operands.slice(0, -1);
  if (name === "rsync" && args.some((arg) => arg.startsWith("--delete"))) {
    return operands.slice(-1);
  }
  return name === "find" ? findRemovals(args, fileNames) : [];
};

// The absolute paths a shell command deletes or moves away; find counts only when one of its
// -name tests could match fileNames.
export const shellRemovedTargets = (
  command: string,
  base: PathBase,
  fileNames: readonly string[],
): readonly string[] =>
  walkShell(command, base, (name, args) => removalsOf(name, args, fileNames), false, 0);
