import type { Database } from "bun:sqlite";
import { randomBytes } from "node:crypto";
import { and, asc, eq, inArray, isNull, lt, ne, or, sql } from "drizzle-orm";
import type { Result } from "../contracts.ts";
import type { GitHubSignIn, ImportedUser, IUserRepository, UserAccount } from "../repositories.ts";
import * as tables from "../schema.ts";
import { decryptToken, encryptToken } from "../token-crypto.ts";
import {
  type Accounts,
  type ApiToken,
  ApiTokenSchema,
  type UserEntry,
  UserSchema,
} from "../users.ts";
import { type Db, IMMEDIATE, now } from "./common.ts";

// The key GitHub tokens are encrypted with, loaded on first use (the keychain is asked only when a
// token is read or written).
export type TokenKey = () => Uint8Array;

type UserRow = typeof tables.users.$inferSelect;
type AccountRow = typeof tables.userAccounts.$inferSelect;

const { users, userAccounts, apiTokens } = tables;
// A busy CLI would otherwise write last_used_at on every call.
const TOUCH_EVERY_MS = 5 * 60_000;
const GITHUB = "github";
const SLACK = "slack";
const newUserId = (): string => `u_${randomBytes(4).toString("hex")}`;

// A token that no longer decrypts (its key was lost or changed) is left out with a warning, so the
// user signs in again; it is never handed on as text.
const readToken = (stored: string | null, key: TokenKey, userId: string): string | undefined => {
  if (stored === null) return undefined;
  try {
    return decryptToken(stored, key());
  } catch (error) {
    const why = error instanceof Error ? error.message : String(error);
    console.warn(
      `bendit-flow: the GitHub token stored for ${userId} cannot be read (${why}); sign in again`,
    );
    return undefined;
  }
};

const githubAccount = (account: AccountRow | undefined, key: TokenKey): Accounts => {
  if (account === undefined) return {};
  const token = readToken(account.token, key, account.userId);
  return {
    github: {
      id: Number(account.providerId),
      login: account.username ?? "",
      ...(token === undefined ? {} : { token }),
    },
  };
};

const sealToken = (token: string | undefined, key: TokenKey): string | null =>
  token === undefined ? null : encryptToken(token, key());

const toUserEntry = (row: UserRow, accounts: readonly AccountRow[], key: TokenKey): UserEntry => {
  const slack = accounts.find((account) => account.provider === SLACK);
  const user = UserSchema.parse({
    name: row.name,
    email: row.email,
    accounts: githubAccount(
      accounts.find((account) => account.provider === GITHUB),
      key,
    ),
    ...(slack === undefined ? {} : { slack: slack.providerId }),
    ...(row.accessRevokedAt === null ? {} : { accessRevokedAt: row.accessRevokedAt }),
  });
  return [row.id, user];
};

const newTokenId = (): string => `t_${randomBytes(4).toString("hex")}`;

const toApiToken = (row: typeof apiTokens.$inferSelect): ApiToken =>
  ApiTokenSchema.parse({
    id: row.id,
    userId: row.userId,
    name: row.name,
    createdAt: row.createdAt,
    lastUsedAt: row.lastUsedAt,
  });

// All users, or those with the given ids, oldest first.
const userEntries = (db: Db, key: TokenKey, ids?: readonly string[]): readonly UserEntry[] => {
  const all = db.select().from(users);
  const rows = (ids === undefined ? all : all.where(inArray(users.id, [...ids])))
    .orderBy(asc(users.createdAt), asc(users.id))
    .all();
  const owned = inArray(
    userAccounts.userId,
    rows.map((row) => row.id),
  );
  const accounts = db.select().from(userAccounts).where(owned).all();
  return rows.map((row) =>
    toUserEntry(
      row,
      accounts.filter((account) => account.userId === row.id),
      key,
    ),
  );
};

const accountOwner = (db: Db, provider: string, providerId: string): string | undefined =>
  db
    .select({ userId: userAccounts.userId })
    .from(userAccounts)
    .where(and(eq(userAccounts.provider, provider), eq(userAccounts.providerId, providerId)))
    .get()?.userId;

// One account belongs to one bendit-flow user: saving it for userId moves it off anyone who had it. The
// row is replaced whole, so a token left out is dropped.
const putAccount = (
  tx: Db,
  userId: string,
  account: UserAccount,
  at: string,
  key: TokenKey,
): void => {
  const { provider, providerId } = account;
  tx.delete(userAccounts)
    .where(
      and(
        eq(userAccounts.provider, provider),
        eq(userAccounts.providerId, providerId),
        ne(userAccounts.userId, userId),
      ),
    )
    .run();
  const fields = {
    providerId,
    username: account.username ?? null,
    token: sealToken(account.token, key),
    updatedAt: at,
  };
  tx.insert(userAccounts)
    .values({ userId, provider, ...fields, createdAt: at })
    .onConflictDoUpdate({ target: [userAccounts.userId, userAccounts.provider], set: fields })
    .run();
};

// The same GitHub account always maps to the same bendit-flow user; its name, email and login follow
// GitHub's on every sign-in, and the sign-in's token becomes its GitHub connector. The account is
// looked up under the write lock, so two first sign-ins of one account make one user.
const saveGitHubRows = (db: Db, input: GitHubSignIn, key: TokenKey): string =>
  db.transaction((tx) => {
    const at = now();
    const providerId = String(input.id);
    const id = accountOwner(tx, GITHUB, providerId) ?? newUserId();
    const person = { name: input.name, email: input.email, updatedAt: at };
    tx.insert(users)
      .values({ id, ...person, createdAt: at })
      .onConflictDoUpdate({ target: users.id, set: person })
      .run();
    const account = { provider: GITHUB, providerId, username: input.login, token: input.token };
    putAccount(tx, id, account, at, key);
    return id;
  }, IMMEDIATE);

// The rows saveGitHubUser and a Slack link would have written, for a user users.json held.
const importedAccountRows = (
  userId: string,
  { github, slack }: ImportedUser,
  at: string,
  key: TokenKey,
): (typeof userAccounts.$inferInsert)[] => {
  const stamps = { userId, createdAt: at, updatedAt: at };
  return [
    ...(github === undefined
      ? []
      : [
          {
            ...stamps,
            provider: GITHUB,
            providerId: String(github.id),
            username: github.login,
            token: sealToken(github.token, key),
          },
        ]),
    ...(slack === undefined ? [] : [{ ...stamps, provider: SLACK, providerId: slack }]),
  ];
};

// An account another user already holds is refused, so the old file keeps it for the person.
const importUserIn = (
  db: Db,
  id: string,
  user: ImportedUser,
  at: string,
  key: TokenKey,
): Result<void> =>
  db.transaction((tx): Result<void> => {
    const accounts = importedAccountRows(id, user, at, key);
    const clash = accounts
      .map((account) => ({
        account,
        owner: accountOwner(tx, account.provider, account.providerId),
      }))
      .find(({ owner }) => owner !== undefined && owner !== id);
    if (clash !== undefined) {
      const { provider, providerId } = clash.account;
      return {
        ok: false,
        error: `its ${provider} account ${providerId} belongs to user ${clash.owner}`,
      };
    }
    tx.insert(users)
      .values({ id, name: user.name, email: user.email, createdAt: at, updatedAt: at })
      .onConflictDoNothing()
      .run();
    if (accounts.length > 0) tx.insert(userAccounts).values(accounts).onConflictDoNothing().run();
    return { ok: true, value: undefined };
  }, IMMEDIATE);

export const userRepository = (db: Db, key: TokenKey): IUserRepository => ({
  list: async () => userEntries(db, key),
  find: async (id) => userEntries(db, key, [id])[0]?.[1],
  findByAccount: async (provider, providerId) => {
    const id = accountOwner(db, provider, providerId);
    return id === undefined ? undefined : userEntries(db, key, [id])[0];
  },
  saveGitHubUser: async (input) => {
    const id = saveGitHubRows(db, input, key);
    const [entry] = userEntries(db, key, [id]);
    if (entry === undefined) throw new Error(`user ${id} was not saved`);
    return entry;
  },
  addUserAccount: async (userId, account) => {
    db.transaction((tx) => putAccount(tx, userId, account, now(), key), IMMEDIATE);
  },
  removeUserAccount: async (userId, provider) => {
    db.delete(userAccounts)
      .where(and(eq(userAccounts.userId, userId), eq(userAccounts.provider, provider)))
      .run();
  },
  importUser: async (id, user) => importUserIn(db, id, user, now(), key),
  // One write each, so a token approved while access is being ended cannot outlive it. Ending
  // access also deletes the stored GitHub token: a revoked user's runs must not act as them.
  setAccessRevokedAt: async (userId, at) => {
    db.transaction((tx) => {
      tx.update(users).set({ accessRevokedAt: at }).where(eq(users.id, userId)).run();
      if (at === null) return;
      tx.delete(apiTokens).where(eq(apiTokens.userId, userId)).run();
      tx.update(userAccounts)
        .set({ token: null })
        .where(and(eq(userAccounts.userId, userId), eq(userAccounts.provider, GITHUB)))
        .run();
    }, IMMEDIATE);
  },
  createToken: async (userId, name, tokenHash) =>
    db.transaction((tx) => {
      const revoked = tx
        .select({ at: users.accessRevokedAt })
        .from(users)
        .where(eq(users.id, userId))
        .get()?.at;
      if (revoked !== null && revoked !== undefined) return undefined;
      const row = tx
        .insert(apiTokens)
        .values({ id: newTokenId(), userId, name, tokenHash, createdAt: now() })
        .returning()
        .get();
      return toApiToken(row);
    }, IMMEDIATE),
  findToken: async (tokenHash) => {
    const row = db.select().from(apiTokens).where(eq(apiTokens.tokenHash, tokenHash)).get();
    return row === undefined ? undefined : toApiToken(row);
  },
  listTokens: async (userId) =>
    db
      .select()
      .from(apiTokens)
      .where(eq(apiTokens.userId, userId))
      .orderBy(sql`rowid`)
      .all()
      .map(toApiToken),
  deleteToken: async (userId, tokenId) =>
    db
      .delete(apiTokens)
      .where(and(eq(apiTokens.userId, userId), eq(apiTokens.id, tokenId)))
      .returning({ id: apiTokens.id })
      .all().length > 0,
  touchToken: async (tokenId, at) => {
    const stale = new Date(at.getTime() - TOUCH_EVERY_MS).toISOString();
    db.update(apiTokens)
      .set({ lastUsedAt: at.toISOString() })
      .where(
        and(
          eq(apiTokens.id, tokenId),
          or(isNull(apiTokens.lastUsedAt), lt(apiTokens.lastUsedAt, stale)),
        ),
      )
      .run();
  },
});

// Tokens an older bendit-flow stored as plain text are encrypted in place, all in one write, so none
// is lost: a failure (no key) leaves every row as it was and opening fails. The caller then scrubs
// the old bytes (scrubFreedBytes).
export const encryptPlaintextTokens = (sqlite: Database, key: TokenKey): number => {
  const plain = sqlite
    .query<{ rowid: number; token: string }, []>(
      "select rowid, token from user_accounts where token is not null and token not like 'enc:v1:%'",
    )
    .all();
  if (plain.length === 0) return 0;
  const update = sqlite.prepare("update user_accounts set token = ? where rowid = ?");
  sqlite
    .transaction(() => {
      for (const row of plain) update.run(encryptToken(row.token, key()), row.rowid);
    })
    .immediate();
  return plain.length;
};

// Takes old plain text out of the file: VACUUM rewrites it without free pages (secure_delete is on,
// so what it frees is zeroed), and a TRUNCATE checkpoint copies the log into the file and empties
// it. True only when the checkpoint finished: another connection's open read keeps it busy, and the
// old pages then stay in the file until a later open scrubs again.
// It does not wait on the other connection (busy_timeout 0 while it runs), so an open stays quick.
export const scrubFreedBytes = (sqlite: Database): boolean => {
  const wait = sqlite.query<{ timeout: number }, []>("PRAGMA busy_timeout").get()?.timeout ?? 0;
  sqlite.run("PRAGMA busy_timeout = 0");
  try {
    sqlite.run("VACUUM");
    const result = sqlite
      .query<{ busy: number; log: number; checkpointed: number }, []>(
        "PRAGMA wal_checkpoint(TRUNCATE)",
      )
      .get();
    return result !== null && result.busy === 0;
  } catch {
    return false;
  } finally {
    sqlite.run(`PRAGMA busy_timeout = ${wait}`);
  }
};
