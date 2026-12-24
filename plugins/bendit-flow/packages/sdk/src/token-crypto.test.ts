import { afterEach, describe, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { decryptToken, encryptToken, isEncryptedToken, loadTokenKey } from "./token-crypto.ts";

const KEY = new Uint8Array(32).fill(7);
const OTHER_KEY = new Uint8Array(32).fill(9);
const TOKEN = "gho_PlainTextTokenThatMustNotShow123";

const dirs: string[] = [];
const freshDir = (): string => {
  const dir = mkdtempSync(join(tmpdir(), "bendit-flow-key-"));
  dirs.push(dir);
  return dir;
};
afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

describe("encryptToken and decryptToken", () => {
  test("a token comes back from its ciphertext, which holds none of its text", () => {
    const stored = encryptToken(TOKEN, KEY);
    expect(isEncryptedToken(stored)).toBe(true);
    expect(stored).not.toContain(TOKEN);
    expect(stored).not.toContain(Buffer.from(TOKEN).toString("base64"));
    expect(decryptToken(stored, KEY)).toBe(TOKEN);
  });

  test("two encryptions of one token differ, since each takes a fresh nonce", () => {
    expect(encryptToken(TOKEN, KEY)).not.toBe(encryptToken(TOKEN, KEY));
  });

  test("the wrong key, a changed byte, or plain text refuses rather than returning anything", () => {
    const stored = encryptToken(TOKEN, KEY);
    expect(() => decryptToken(stored, OTHER_KEY)).toThrow();
    const body = Buffer.from(stored.slice("enc:v1:".length), "base64");
    body[body.length - 1] = (body[body.length - 1] ?? 0) ^ 1;
    expect(() => decryptToken(`enc:v1:${body.toString("base64")}`, KEY)).toThrow();
    expect(() => decryptToken(TOKEN, KEY)).toThrow();
  });

  test("a key that is not 32 bytes is refused", () => {
    expect(() => encryptToken(TOKEN, new Uint8Array(16))).toThrow("32");
  });
});

// A fake `security` that keeps one password per account in a folder, records every argv, and
// reads `security -i` commands from stdin, as the real one does.
const fakeSecurity = (dir: string): string => {
  const bin = join(dir, "bin");
  const store = join(dir, "store");
  Bun.spawnSync(["mkdir", "-p", bin, store]);
  const script = `#!/bin/bash
echo "$*" >> "${dir}/argv.log"
acct=""; svc=""
parse() { while [ $# -gt 0 ]; do case "$1" in -a) acct="$2"; shift 2;; -s) svc="$2"; shift 2;; -w) if [ $# -ge 2 ]; then pw="$2"; shift 2; else shift; fi;; *) shift;; esac; done; }
if [ "$1" = "-i" ]; then
  line="$(cat)"; echo "stdin:$line" >> "${dir}/stdin.log"
  eval "set -- $line"; cmd="$1"; shift; parse "$@"
  f="${store}/$(printf %s "$svc|$acct" | shasum | cut -c1-40)"
  [ -e "$f" ] && { echo "already exists" >&2; exit 45; }
  printf %s "$pw" > "$f"; exit 0
fi
cmd="$1"; shift; parse "$@"
f="${store}/$(printf %s "$svc|$acct" | shasum | cut -c1-40)"
[ "$cmd" = find-generic-password ] || exit 1
[ -e "$f" ] || { echo "could not be found" >&2; exit 44; }
cat "$f"; echo
`;
  writeFileSync(join(bin, "security"), script, { mode: 0o755 });
  return bin;
};

// First on PATH in every keychain test: the tools are reached by the path in
// BENDIT_FLOW_SECURITY_BIN / BENDIT_FLOW_SECRET_TOOL_BIN, so one found on PATH means that path was
// ignored. This one fails loudly; without it the real /usr/bin/security would answer.
const tripwire = (dir: string): string => {
  const bin = join(dir, "tripwire");
  Bun.spawnSync(["mkdir", "-p", bin]);
  for (const tool of ["security", "secret-tool"]) {
    writeFileSync(
      join(bin, tool),
      "#!/bin/sh\necho 'reached the keychain tool on PATH' >&2\nexit 99\n",
      {
        mode: 0o755,
      },
    );
  }
  return bin;
};

describe("loadTokenKey", () => {
  test("the file store makes a 32-byte key in a 0600 file beside the database, and reads the same key back", () => {
    const home = freshDir();
    const env = { BENDIT_FLOW_KEY_STORE: "file" };
    const first = loadTokenKey(home, env);
    const path = join(home, "token.key");
    expect(first.length).toBe(32);
    expect(statSync(path).mode & 0o777).toBe(0o600);
    expect(Buffer.from(loadTokenKey(home, env))).toEqual(Buffer.from(first));
  });

  test("a key file others can read, or one that does not hold a key, is refused", () => {
    const home = freshDir();
    const env = { BENDIT_FLOW_KEY_STORE: "file" };
    loadTokenKey(home, env);
    chmodSync(join(home, "token.key"), 0o644);
    expect(() => loadTokenKey(home, env)).toThrow("0600");
    chmodSync(join(home, "token.key"), 0o600);
    writeFileSync(join(home, "token.key"), "short");
    expect(() => loadTokenKey(home, env)).toThrow("token.key");
  });

  test("the macOS keychain store keeps the key under the home's own account, never on a command line", () => {
    const dir = freshDir();
    const home = join(dir, "home");
    const env = {
      BENDIT_FLOW_KEY_STORE: "keychain",
      BENDIT_FLOW_SECURITY_BIN: join(fakeSecurity(dir), "security"),
      PATH: `${tripwire(dir)}:/usr/bin:/bin`,
    };
    const first = loadTokenKey(home, env);
    const again = loadTokenKey(home, env);
    const hex = Buffer.from(first).toString("hex");

    expect(first.length).toBe(32);
    expect(Buffer.from(again)).toEqual(Buffer.from(first));
    expect(readFileSync(join(dir, "argv.log"), "utf8")).not.toContain(hex);
    expect(readFileSync(join(dir, "stdin.log"), "utf8")).toContain(hex);
    expect(existsSync(join(home, "token.key"))).toBe(false);
    const other = loadTokenKey(join(dir, "other-home"), env);
    expect(Buffer.from(other)).not.toEqual(Buffer.from(first));
  });

  test("a keychain that answers with an error other than not-found refuses, and makes no new key", () => {
    const dir = freshDir();
    const bin = join(dir, "bin");
    Bun.spawnSync(["mkdir", "-p", bin]);
    writeFileSync(join(bin, "security"), "#!/bin/sh\necho 'keychain locked' >&2\nexit 51\n", {
      mode: 0o755,
    });
    const env = {
      BENDIT_FLOW_KEY_STORE: "keychain",
      BENDIT_FLOW_SECURITY_BIN: join(bin, "security"),
      PATH: `${tripwire(dir)}:/usr/bin:/bin`,
    };
    expect(() => loadTokenKey(join(dir, "home"), env)).toThrow("keychain locked");
  });

  test("Linux's secret-tool store keeps the key under the home's account, given on stdin", () => {
    const dir = freshDir();
    const bin = join(dir, "bin");
    Bun.spawnSync(["mkdir", "-p", bin]);
    const store = join(dir, "secret");
    writeFileSync(
      join(bin, "secret-tool"),
      `#!/bin/bash
echo "$*" >> "${dir}/argv.log"
if [ "$1" = lookup ]; then [ -e "${store}" ] && cat "${store}"; exit $([ -e "${store}" ] && echo 0 || echo 1); fi
if [ "$1" = store ]; then cat > "${store}"; exit 0; fi
exit 2
`,
      { mode: 0o755 },
    );
    const env = {
      BENDIT_FLOW_KEY_STORE: "secret-tool",
      BENDIT_FLOW_SECRET_TOOL_BIN: join(bin, "secret-tool"),
      PATH: `${tripwire(dir)}:/usr/bin:/bin`,
    };
    const first = loadTokenKey(join(dir, "home"), env);
    expect(Buffer.from(loadTokenKey(join(dir, "home"), env))).toEqual(Buffer.from(first));
    expect(readFileSync(join(dir, "argv.log"), "utf8")).not.toContain(
      Buffer.from(first).toString("hex"),
    );
    expect(readFileSync(join(dir, "argv.log"), "utf8")).toContain(join(dir, "home"));
  });

  test("with no store named, a key file wins, else the keychain tool BENDIT_FLOW_SECURITY_BIN names", () => {
    if (process.platform !== "darwin") return;
    const dir = freshDir();
    const env = {
      BENDIT_FLOW_SECURITY_BIN: join(fakeSecurity(dir), "security"),
      PATH: `${tripwire(dir)}:/usr/bin:/bin`,
    };
    loadTokenKey(join(dir, "home"), env);
    expect(readFileSync(join(dir, "argv.log"), "utf8")).toContain("find-generic-password");
    expect(existsSync(join(dir, "home", "token.key"))).toBe(false);
  });

  test("an unknown key store is refused by name", () => {
    expect(() => loadTokenKey(freshDir(), { BENDIT_FLOW_KEY_STORE: "plain" })).toThrow("plain");
  });
});
