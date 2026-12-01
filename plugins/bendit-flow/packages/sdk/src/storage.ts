import type { Database } from "bun:sqlite";
import { randomBytes } from "node:crypto";
import { existsSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import { drizzle } from "drizzle-orm/bun-sqlite";
import { openDatabase, SESSION_MIGRATIONS } from "./db.ts";
import { benditFlowHome } from "./registry.ts";
import type { IStorage } from "./repositories.ts";
import * as tables from "./schema.ts";
import type { ISessionStore } from "./session-store.ts";
import * as sessionTables from "./sessions-schema.ts";
import { auditRepository } from "./storage/audits.ts";
import { commentRepository } from "./storage/comments.ts";
import { projectRepository } from "./storage/projects.ts";
import { runRepository } from "./storage/runs.ts";
import { sessionLogStore } from "./storage/session-logs.ts";
import { triggerRepository } from "./storage/triggers.ts";
import { encryptPlaintextTokens, type TokenKey, userRepository } from "./storage/users.ts";
import { loadTokenKey } from "./token-crypto.ts";

// Loaded once, on first use: opening the database alone never asks the keychain.
const lazyKey = (load: () => Uint8Array): TokenKey => {
  let key: Uint8Array | undefined;
  return () => {
    key ??= load();
    return key;
  };
};

const sqliteStorage = (sqlite: Database, key: TokenKey): IStorage => {
  const db = drizzle(sqlite, { schema: tables });
  // What a token update frees is zeroed, so an old token's bytes do not linger in a free page.
  sqlite.run("PRAGMA secure_delete = ON");
  encryptPlaintextTokens(sqlite, key);
  return {
    users: userRepository(db, key),
    runs: runRepository(db),
    projects: projectRepository(db),
    comments: commentRepository(db),
    triggers: triggerRepository(db),
    audits: auditRepository(db),
    close: async () => sqlite.close(),
  };
};

export const openStorage = (home: string): IStorage => {
  mkdirSync(home, { recursive: true, mode: 0o700 });
  return sqliteStorage(
    openDatabase(join(home, "bendit-flow.db")),
    lazyKey(() => loadTokenKey(home)),
  );
};

// For the agent hooks: HOME/bendit-flow.db only if the server or CLI already made it. A hook that
// made an empty one would find no run in it and so let the call through.
export const openExistingStorage = (home: string): IStorage => {
  const path = join(home, "bendit-flow.db");
  if (!existsSync(path)) throw new Error(`no bendit-flow.db in ${home}`);
  return sqliteStorage(
    openDatabase(path),
    lazyKey(() => loadTokenKey(home)),
  );
};

// An in-memory database's tokens die with it, so its key is a fresh random one.
export const memoryStorage = (): IStorage =>
  sqliteStorage(
    openDatabase(":memory:"),
    lazyKey(() => randomBytes(32)),
  );

const sqliteSessionStore = (sqlite: Database): ISessionStore =>
  sessionLogStore(drizzle(sqlite, { schema: sessionTables }), () => sqlite.close());

// HOME/sessions.db: the agent sessions' logs. Only the server opens it.
export const openSessionStore = (home: string): ISessionStore => {
  mkdirSync(home, { recursive: true, mode: 0o700 });
  return sqliteSessionStore(openDatabase(join(home, "sessions.db"), SESSION_MIGRATIONS));
};

export const memorySessionStore = (): ISessionStore =>
  sqliteSessionStore(openDatabase(":memory:", SESSION_MIGRATIONS));

// For code that holds no IStorage, such as a skill script: opens HOME/bendit-flow.db for one piece of
// work and closes it after.
export const withStorage = async <T>(
  home: string,
  use: (storage: IStorage) => Promise<T>,
): Promise<T> => {
  const storage = openStorage(home);
  try {
    return await use(storage);
  } finally {
    await storage.close();
  }
};

// The caller's storage, or, for a caller that holds none (a skill script, a subscriber module),
// the bendit-flow home's database opened for this one call.
export const useStorage = <T>(
  storage: IStorage | undefined,
  env: Readonly<Record<string, string | undefined>>,
  use: (storage: IStorage) => Promise<T>,
): Promise<T> => (storage === undefined ? withStorage(benditFlowHome(env), use) : use(storage));
