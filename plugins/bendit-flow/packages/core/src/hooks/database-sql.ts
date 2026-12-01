import { basename } from "node:path";
import { expandPath, type PathBase, shellCommands } from "./write-targets.ts";

// Writes to bendit-flow's database that go through a program rather than a file write: sqlite3
// running SQL that writes, and an interpreter whose program names the database. The same rule as
// bendit's guard (block-dangerous-bash.py, flow-db-write), so a run is refused here even where
// bendit is not installed. Reading the database stays allowed. When the SQL cannot be seen
// (`sqlite3 db < fix.sql`, `cat fix.sql | sqlite3 db`), the call is refused.

const SQLITE: ReadonlySet<string> = new Set(["sqlite3", "sqlite"]);
const SQLITE_TOOLS: ReadonlySet<string> = new Set(["sqlite-utils", "litecli"]);
const INTERPRETER = /^(python[\d.]*|node|nodejs|bun|deno|perl|ruby)$/;
// sqlite3 options that take a value; -cmd's value is SQL and -init's a file it runs unseen.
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
const DOT_READS: ReadonlySet<string> = new Set([
  ".tables",
  ".table",
  ".schema",
  ".fullschema",
  ".indexes",
  ".indices",
  ".headers",
  ".header",
  ".mode",
  ".dump",
  ".databases",
  ".dbinfo",
  ".show",
  ".help",
  ".width",
  ".nullvalue",
  ".separator",
  ".timer",
  ".stats",
  ".eqp",
  ".print",
  ".echo",
  ".bail",
  ".changes",
  ".quit",
  ".exit",
]);
const READ_PRAGMAS: ReadonlySet<string> = new Set([
  "table_info",
  "table_xinfo",
  "table_list",
  "index_list",
  "index_info",
  "index_xinfo",
  "foreign_key_list",
  "foreign_key_check",
  "integrity_check",
  "quick_check",
  "database_list",
  "collation_list",
  "compile_options",
  "function_list",
  "module_list",
  "pragma_list",
  "user_version",
  "schema_version",
  "application_id",
  "journal_mode",
  "page_count",
  "page_size",
  "freelist_count",
  "encoding",
]);
const SQL_COMMENT = /\/\*[\s\S]*?\*\/|--[^\n]*/g;
const SQL_STRING = /'(?:[^']|'')*'/g;
const READ_START = /^(select|explain|values|with)\b/i;
const WRITES =
  /\b(insert|update|delete|drop|alter|create|attach|detach|vacuum|reindex|analyze|begin|commit|rollback|savepoint|release|pragma|writefile|load_extension|edit|fts3_tokenizer)\b|\breplace\s+into\b/i;
const READ_PRAGMA = /^pragma\s+(?:\w+\.)?(\w+)\s*(?:\(\s*[\w"'.]*\s*\))?$/i;

// Every statement only reads. Strings are blanked first, so a word inside one is no statement.
export const sqlReadsOnly = (sql: string): boolean =>
  sql
    .replace(SQL_COMMENT, " ")
    .replace(SQL_STRING, "''")
    .split(";")
    .map((statement) => statement.trim())
    .filter((statement) => statement !== "")
    .every((statement) => {
      const pragma = READ_PRAGMA.exec(statement);
      if (pragma !== null) return READ_PRAGMAS.has((pragma[1] ?? "").toLowerCase());
      return READ_START.test(statement) && !WRITES.test(statement);
    });

// A script sqlite3 reads: dot-commands, one per line, and SQL. Only reading ones pass.
const scriptReadsOnly = (script: string): boolean => {
  const lines = script.split("\n");
  const dots = lines.filter((line) => line.trim().startsWith("."));
  const sql = lines.filter((line) => !line.trim().startsWith(".")).join("\n");
  return (
    dots.every((line) => DOT_READS.has((line.trim().split(/\s+/)[0] ?? "").toLowerCase())) &&
    sqlReadsOnly(sql)
  );
};

// sqlite3 doing anything but reading, or running SQL this cannot see.
const sqliteWrites = (args: readonly string[], bodies: readonly string[]): boolean => {
  const scripts: string[] = [];
  let seenFile = false;
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i] ?? "";
    if (arg === "-init") return true;
    if (VALUED.has(arg)) {
      if (arg === "-cmd" && args[i + 1] !== undefined) scripts.push(args[i + 1] ?? "");
      i += 1;
    } else if (arg.startsWith("-")) {
      // an option, before or after the file
    } else if (!seenFile) seenFile = true;
    else scripts.push(arg);
  }
  // With nothing on its line, sqlite3 runs whatever reaches its stdin, which this cannot read.
  if (scripts.length === 0 && bodies.length === 0) return true;
  return ![...scripts, ...bodies].every(scriptReadsOnly);
};

export type DatabaseNames = Readonly<{
  // the database's files, by name: bendit-flow.db, its -wal and -shm, sessions.db...
  files: readonly string[];
  // true when PATH is one of the database's files in this home
  isDatabase: (path: string, base: PathBase) => boolean;
}>;

// A word names the database when it expands to one of its files, or, holding code or a path this
// cannot expand, spells bendit-flow.db, or a database file next to the bendit-flow home's name.
const namesDatabase = (word: string, base: PathBase, names: DatabaseNames): boolean => {
  const expanded = expandPath(word, base);
  if (expanded !== undefined && names.isDatabase(word, base)) return true;
  if (word.includes("bendit-flow.db")) return true;
  const homeNamed =
    word.includes(base.benditFlowHome) ||
    word.includes(".bendit-flow") ||
    word.includes("BENDIT_FLOW_HOME");
  return (
    (homeNamed || expanded === undefined) &&
    names.files.some((file) => word.includes(file) && (homeNamed || basename(word) === file))
  );
};

// The first command in a shell command that writes the database through SQL or a program.
export const databaseProgramWrite = (
  command: string,
  base: PathBase,
  names: DatabaseNames,
): string | undefined =>
  shellCommands(command, base).find(({ name, args, cwd, bodies }) => {
    const here = { ...base, cwd };
    const named = [...args, ...bodies].some((word) => namesDatabase(word, here, names));
    if (!named) return false;
    if (SQLITE.has(name)) return sqliteWrites(args, bodies);
    return SQLITE_TOOLS.has(name) || INTERPRETER.test(name);
  })?.name;
