import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import {
  closeSync,
  mkdirSync,
  openSync,
  readFileSync,
  realpathSync,
  statSync,
  writeSync,
} from "node:fs";
import { join, resolve } from "node:path";

// GitHub tokens are stored in bendit-flow.db encrypted with AES-256-GCM, so a copy of the database
// file (a backup, a stray cp, a byte-grep) holds no usable token. The key never sits in the
// database: it lives in the OS keychain (macOS `security`, Linux `secret-tool`), or, where neither
// is reachable, in a 0600 file beside the database. Stored form: "enc:v1:" + base64(nonce|tag|ct).

const PREFIX = "enc:v1:";
const NONCE_BYTES = 12;
const TAG_BYTES = 16;
const KEY_BYTES = 32;
const KEY_HEX = /^[0-9a-f]{64}$/;
const SERVICE = "bendit-flow-token-key";
const KEY_FILE = "token.key";
// `security` exit code for an item that is not in the keychain.
const KEYCHAIN_NOT_FOUND = 44;

type Env = Readonly<Record<string, string | undefined>>;
export type KeyStore = "keychain" | "secret-tool" | "file";
const KEY_STORES: readonly KeyStore[] = ["keychain", "secret-tool", "file"];

const checkKey = (key: Uint8Array): void => {
  if (key.length !== KEY_BYTES)
    throw new Error(`a token key is ${KEY_BYTES} bytes, not ${key.length}`);
};

export const isEncryptedToken = (stored: string): boolean => stored.startsWith(PREFIX);

export const encryptToken = (plain: string, key: Uint8Array): string => {
  checkKey(key);
  const nonce = randomBytes(NONCE_BYTES);
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  const body = Buffer.concat([cipher.update(plain, "utf8"), cipher.final()]);
  return PREFIX + Buffer.concat([nonce, cipher.getAuthTag(), body]).toString("base64");
};

// Throws on anything but a token this key encrypted: plain text, a changed byte, another key.
export const decryptToken = (stored: string, key: Uint8Array): string => {
  checkKey(key);
  if (!isEncryptedToken(stored)) throw new Error("the stored token is not encrypted");
  const raw = Buffer.from(stored.slice(PREFIX.length), "base64");
  if (raw.length < NONCE_BYTES + TAG_BYTES) throw new Error("the stored token is cut short");
  const decipher = createDecipheriv("aes-256-gcm", key, raw.subarray(0, NONCE_BYTES));
  decipher.setAuthTag(raw.subarray(NONCE_BYTES, NONCE_BYTES + TAG_BYTES));
  const body = raw.subarray(NONCE_BYTES + TAG_BYTES);
  return Buffer.concat([decipher.update(body), decipher.final()]).toString("utf8");
};

const fromHex = (text: string, where: string): Uint8Array => {
  const hex = text.trim();
  if (!KEY_HEX.test(hex)) throw new Error(`${where} does not hold a ${KEY_BYTES}-byte token key`);
  return Buffer.from(hex, "hex");
};

const run = (argv: readonly string[], env: Env, input?: string) => {
  const done = Bun.spawnSync([...argv], {
    env: { ...env } as Record<string, string>,
    stdin: input === undefined ? "ignore" : Buffer.from(input),
    stdout: "pipe",
    stderr: "pipe",
  });
  return {
    code: done.exitCode,
    stdout: done.stdout.toString(),
    stderr: done.stderr.toString().trim(),
  };
};

const realpathOr = (path: string): string => {
  try {
    return realpathSync(path);
  } catch {
    return path;
  }
};

// One account per bendit-flow home, so two homes on one machine never share a key.
const accountOf = (home: string): string => resolve(home);

// `security -i` reads its command from stdin, so the key never shows in a process list.
const quoted = (text: string): string => `"${text.replace(/(["\\])/g, "\\$1")}"`;

// The item trusts one program, the bendit-flow binary (-T); any other program that asks for it
// (`security find-generic-password`, a script) gets macOS's allow/deny prompt instead of the key.
// The trust is to that file: after `bendit-flow update` replaces it, macOS asks once again.
// From source the binary is bun, so every bun program shares the trust: fine for a dev machine.
const keychainKey = (home: string, env: Env, binary: string): Uint8Array => {
  const account = accountOf(home);
  const find = () =>
    run(["security", "find-generic-password", "-s", SERVICE, "-a", account, "-w"], env);
  const found = find();
  if (found.code === 0) return fromHex(found.stdout, "the keychain item");
  if (found.code !== KEYCHAIN_NOT_FOUND) {
    throw new Error(
      `could not read the token key from the keychain: ${found.stderr || `exit ${found.code}`}`,
    );
  }
  const hex = randomBytes(KEY_BYTES).toString("hex");
  const line = `add-generic-password -s ${quoted(SERVICE)} -a ${quoted(account)} -T ${quoted(binary)} -w ${hex}\n`;
  // Another process may add its key first; the add then fails and both use the one stored.
  run(["security", "-i"], env, line);
  const stored = find();
  if (stored.code !== 0) {
    throw new Error(
      `could not store the token key in the keychain: ${stored.stderr || `exit ${stored.code}`}`,
    );
  }
  return fromHex(stored.stdout, "the keychain item");
};

// secret-tool (the Secret Service: GNOME Keyring, KWallet) has no per-program access list: any
// process of this user in the unlocked session can look the item up. It keeps the key off the disk
// and out of backups, but not away from the user's other programs; the guards refuse an agent
// that names the item.
const secretToolKey = (home: string, env: Env): Uint8Array => {
  const attributes = ["service", SERVICE, "account", accountOf(home)];
  const lookup = () => run(["secret-tool", "lookup", ...attributes], env);
  const found = lookup();
  if (found.code === 0 && found.stdout.trim() !== "")
    return fromHex(found.stdout, "the secret-tool item");
  // secret-tool says nothing and exits 1 for a missing item; anything it says is an error.
  if (found.stderr !== "")
    throw new Error(`could not read the token key with secret-tool: ${found.stderr}`);
  const hex = randomBytes(KEY_BYTES).toString("hex");
  const stored = run(
    ["secret-tool", "store", "--label=bendit-flow token key", ...attributes],
    env,
    hex,
  );
  if (stored.code !== 0)
    throw new Error(`could not store the token key with secret-tool: ${stored.stderr}`);
  const again = lookup();
  if (again.code !== 0)
    throw new Error(`could not read the token key with secret-tool: ${again.stderr}`);
  return fromHex(again.stdout, "the secret-tool item");
};

const readKeyFile = (path: string): Uint8Array => {
  const mode = statSync(path).mode & 0o777;
  if ((mode & 0o077) !== 0) {
    throw new Error(`${path} is mode ${mode.toString(8)}; a token key file must be 0600`);
  }
  return fromHex(readFileSync(path, "utf8"), path);
};

// Made with O_EXCL, so two processes starting at once end up with one key, never two.
const fileKey = (home: string): Uint8Array => {
  mkdirSync(home, { recursive: true, mode: 0o700 });
  const path = join(home, KEY_FILE);
  try {
    const fd = openSync(path, "wx", 0o600);
    try {
      writeSync(fd, `${randomBytes(KEY_BYTES).toString("hex")}\n`);
    } finally {
      closeSync(fd);
    }
  } catch (error) {
    if (!(error instanceof Error && "code" in error && error.code === "EEXIST")) throw error;
  }
  return readKeyFile(path);
};

const exists = (path: string): boolean => {
  try {
    statSync(path);
    return true;
  } catch {
    return false;
  }
};

// BENDIT_FLOW_KEY_STORE names the store; without it a key file already made wins (the keychain
// was not reachable when it was made), then the OS keychain, then a new key file.
const pickStore = (home: string, env: Env): KeyStore => {
  const named = env.BENDIT_FLOW_KEY_STORE;
  if (named !== undefined && named !== "") {
    if (!(KEY_STORES as readonly string[]).includes(named)) {
      throw new Error(`BENDIT_FLOW_KEY_STORE=${named}: expected ${KEY_STORES.join(", ")}`);
    }
    return named as KeyStore;
  }
  if (exists(join(home, KEY_FILE))) return "file";
  const path = { PATH: env.PATH ?? "" };
  if (process.platform === "darwin" && Bun.which("security", path) !== null) return "keychain";
  if (
    process.platform === "linux" &&
    Bun.which("secret-tool", path) !== null &&
    (env.DBUS_SESSION_BUS_ADDRESS ?? "") !== ""
  ) {
    return "secret-tool";
  }
  return "file";
};

// The key that encrypts this home's GitHub tokens, made on first use.
// binary: the program the keychain item trusts, this process's own executable by default.
export const loadTokenKey = (
  home: string,
  env: Env = process.env,
  binary: string = realpathOr(process.execPath),
): Uint8Array => {
  const store = pickStore(home, env);
  if (store === "keychain") return keychainKey(home, env, binary);
  if (store === "secret-tool") return secretToolKey(home, env);
  return fileKey(home);
};
