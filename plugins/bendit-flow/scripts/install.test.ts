import assert from "node:assert/strict"
import { spawn, spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import { chmodSync, existsSync, mkdtempSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs"
import { createServer } from "node:http"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { after, describe, test } from "node:test"
import { fileURLToPath } from "node:url"

const INSTALL = fileURLToPath(new URL("../install.sh", import.meta.url))
const PATH_LINE = 'case ":$PATH:" in *":$HOME/.bendit-flow/bin:"*) ;; *) export PATH="$HOME/.bendit-flow/bin:$PATH" ;; esac'
const ASSET = `bendit-flow-${process.platform === "darwin" ? "darwin" : "linux"}-${process.arch === "arm64" ? "arm64" : "x64"}`

const temp = (prefix: string): string => mkdtempSync(join(tmpdir(), prefix))

const sha256 = (text: string): string => createHash("sha256").update(text).digest("hex")

// A stand-in release binary: prints its version, and logs "VERSION ARGS" for anything else.
const fakeBenditFlow = (version: string, log: string): string =>
  `#!/bin/sh\nif [ "$1" = "--version" ]; then echo ${version}; exit 0; fi\necho "${version} $*" >> "${log}"\n`

// A release's files, and main's bendit-flow plugin.json (at MAIN, the release's own version unless
// given): what a Claude install would get.
const releaseFiles = (version: string, log: string, checksum?: string, main = version): Record<string, string> => {
  const script = fakeBenditFlow(version, log)
  return {
    [ASSET]: script,
    "checksums.txt": `${checksum ?? sha256(script)}  ${ASSET}\n`,
    "main-plugin.json": `{\n  "name": "bendit-flow",\n  "version": "${main}"\n}\n`,
    "plugin.json": `{\n  "name": "bendit-flow",\n  "version": "${main}"\n}\n`,
  }
}

const servers: { close: () => void }[] = []
after(() => servers.forEach((server) => server.close()))

// Serves FILES by path; returns the server's base URL.
const serve = async (files: Readonly<Record<string, string>>): Promise<string> => {
  const server = createServer((request, response) => {
    const body = files[request.url ?? ""]
    response.writeHead(body === undefined ? 404 : 200)
    response.end(body ?? "")
  })
  servers.push(server)
  await new Promise<void>((listening) => server.listen(0, "127.0.0.1", listening))
  const address = server.address()
  if (address === null || typeof address === "string") throw new Error("the release server has no port")
  return `http://127.0.0.1:${address.port}`
}

const under = (prefix: string, files: Readonly<Record<string, string>>): Record<string, string> =>
  Object.fromEntries(Object.entries(files).map(([name, body]) => [`${prefix}/${name}`, body]))

const fakeAgents = (agents: readonly string[]): string => {
  const bin = temp("bendit-flow-agents-")
  agents.forEach((agent) => {
    writeFileSync(join(bin, agent), "#!/bin/sh\nexit 0\n")
    chmodSync(join(bin, agent), 0o755)
  })
  return bin
}

// A stand-in curl in BIN that logs each URL and, for `-o FILE`, writes the file named by the URL's
// last part from FILES; with FILES null it fails the way curl -f does on a 404.
const fakeCurl = (bin: string, files: Readonly<Record<string, string>> | null): string => {
  const store = temp("bendit-flow-curl-release-")
  Object.entries(files ?? {}).forEach(([name, body]) => writeFileSync(join(store, name), body))
  const fetch =
    files === null
      ? 'echo "curl: (22) The requested URL returned error: 404" >&2; exit 22'
      : `if [ -n "$out" ]; then cp "${store}/$(basename "$url")" "$out"; else cat "${store}/$(basename "$url")"; fi`
  const script = [
    "#!/bin/sh",
    'url=""; out=""; prev=""',
    'for arg in "$@"; do case "$arg" in http*) url="$arg" ;; esac; [ "$prev" = "-o" ] && out="$arg"; prev="$arg"; done',
    `echo "$url" >> "${join(bin, "curl.log")}"`,
    fetch,
  ].join("\n")
  writeFileSync(join(bin, "curl"), `${script}\n`)
  chmodSync(join(bin, "curl"), 0o755)
  return bin
}

type Installed ={ readonly code: number | null; readonly stdout: string; readonly stderr: string }

// Async, because the release server answers from this same process.
const install = (home: string, url: string, agentBin: string, env: Record<string, string> = {}): Promise<Installed> =>
  new Promise((done) => {
    const child = spawn("sh", [INSTALL], {
      env: {
        HOME: home,
        SHELL: "/bin/zsh",
        PATH: `${agentBin}:/usr/bin:/bin`,
        BENDIT_FLOW_RELEASE_URL: url,
        // Main's plugin.json beside the release; with no release URL, the default (fake curl's).
        ...(url === "" ? {} : { BENDIT_FLOW_MAIN_URL: `${url}/main-plugin.json` }),
        ...env,
      },
    })
    let stdout = ""
    let stderr = ""
    child.stdout.on("data", (chunk) => (stdout += chunk))
    child.stderr.on("data", (chunk) => (stderr += chunk))
    child.on("close", (code) => done({ code, stdout, stderr }))
  })

const logLines = (log: string): readonly string[] =>
  existsSync(log) ? readFileSync(log, "utf8").trim().split("\n") : []

const pathLines = (home: string): number =>
  readFileSync(join(home, ".zshrc"), "utf8")
    .split("\n")
    .filter((line) => line === PATH_LINE).length

describe("install.sh", () => {
  test("SC138: installs the verified binary, adds the PATH line once over two runs, and leaves bendit-flow to pick the plugin's agents", async () => {
    const home = temp("bendit-flow-install-home-")
    const log = join(temp("bendit-flow-install-log-"), "log")
    const url = await serve(under("", releaseFiles("0.0.9", log)))
    const agents = fakeAgents(["claude"])

    const first = await install(home, url, agents)
    const second = await install(home, url, agents)

    assert.equal(first.code, 0, first.stderr)
    assert.equal(second.code, 0, second.stderr)
    const binary = join(home, ".bendit-flow/bin/bendit-flow")
    assert.ok((statSync(binary).mode & 0o111) !== 0)
    assert.equal(pathLines(home), 1)
    assert.deepEqual(logLines(log), ["0.0.9 plugin install", "0.0.9 plugin install"])
    assert.match(second.stdout.trim().split("\n").at(-1) ?? "", /^bendit-flow 0\.0\.9 is ready/)
  })

  test("SC4015: puts an executable bendit-flow-remote beside bendit-flow that runs `bendit-flow --remote` with the same arguments", async () => {
    const home = temp("bendit-flow-install-home-")
    const log = join(temp("bendit-flow-install-log-"), "log")
    const url = await serve(under("", releaseFiles("0.0.9", log)))

    const result = await install(home, url, fakeAgents(["claude"]))

    assert.equal(result.code, 0, result.stderr)
    const shortcut = join(home, ".bendit-flow/bin/bendit-flow-remote")
    assert.ok((statSync(shortcut).mode & 0o111) !== 0)
    const ran = spawnSync(shortcut, ["run", "task", "--project", "web"], { encoding: "utf8" })
    assert.equal(ran.status, 0, ran.stderr)
    assert.equal(logLines(log).at(-1), "0.0.9 --remote run task --project web")
  })

  test("SC139: stops on a checksum mismatch and installs nothing", async () => {
    const home = temp("bendit-flow-install-home-")
    const log = join(temp("bendit-flow-install-log-"), "log")
    const url = await serve(under("", releaseFiles("0.0.9", log, "0".repeat(64))))

    const result = await install(home, url, fakeAgents(["claude"]))

    assert.notEqual(result.code, 0)
    assert.match(result.stderr, /checksum mismatch/)
    assert.equal(existsSync(join(home, ".bendit-flow/bin/bendit-flow")), false)
    assert.deepEqual(readdirSync(home), [])
  })

  test("SC140: BENDIT_FLOW_AGENTS=codex installs only codex's plugin, and with no BENDIT_FLOW_AGENTS bendit-flow picks, even with no agent on PATH", async () => {
    const log = join(temp("bendit-flow-install-log-"), "log")
    const url = await serve(under("", releaseFiles("0.0.9", log)))

    const limited = await install(temp("bendit-flow-install-home-"), url, fakeAgents(["claude", "codex"]), {
      BENDIT_FLOW_AGENTS: "codex",
    })
    assert.equal(limited.code, 0, limited.stderr)
    assert.deepEqual(logLines(log), ["0.0.9 plugin install --agent codex"])

    const none = await install(temp("bendit-flow-install-home-"), url, fakeAgents([]))
    assert.equal(none.code, 0, none.stderr)
    assert.deepEqual(logLines(log), ["0.0.9 plugin install --agent codex", "0.0.9 plugin install"])
  })

  test("SC144: running it again with a newer release moves both the binary and the plugin", async () => {
    const home = temp("bendit-flow-install-home-")
    const log = join(temp("bendit-flow-install-log-"), "log")
    const url = await serve({
      ...under("/v0.0.1", releaseFiles("0.0.1", log)),
      ...under("/v0.0.2", releaseFiles("0.0.2", log)),
    })
    const agents = fakeAgents(["claude"])

    const older = await install(home, `${url}/v0.0.1`, agents)
    const newer = await install(home, `${url}/v0.0.2`, agents)

    assert.equal(older.code, 0, older.stderr)
    assert.equal(newer.code, 0, newer.stderr)
    const binary = join(home, ".bendit-flow/bin/bendit-flow")
    assert.equal(spawnSync(binary, ["--version"], { encoding: "utf8" }).stdout.trim(), "0.0.2")
    assert.equal(logLines(log).filter((line) => line.endsWith("plugin install")).at(-1), "0.0.2 plugin install")
    assert.equal(pathLines(home), 1)
  })

  test("a checksum mismatch, or a checksums.txt with no line for the build, leaves the installed binary as it was", async () => {
    const home = temp("bendit-flow-install-home-")
    const log = join(temp("bendit-flow-install-log-"), "log")
    const good = releaseFiles("0.0.1", log)
    const url = await serve({
      ...under("/v0.0.1", good),
      ...under("/bad", releaseFiles("0.0.2", log, "0".repeat(64))),
      ...under("/unlisted", { ...releaseFiles("0.0.2", log), "checksums.txt": `${"a".repeat(64)}  bendit-flow-other\n` }),
    })
    const agents = fakeAgents(["claude"])
    const binary = join(home, ".bendit-flow/bin/bendit-flow")

    const first = await install(home, `${url}/v0.0.1`, agents)
    assert.equal(first.code, 0, first.stderr)
    const before = readFileSync(binary, "utf8")

    const mismatch = await install(home, `${url}/bad`, agents)
    const unlisted = await install(home, `${url}/unlisted`, agents)

    assert.notEqual(mismatch.code, 0)
    assert.match(mismatch.stderr, /checksum mismatch/)
    assert.notEqual(unlisted.code, 0)
    assert.match(unlisted.stderr, /no line for/)
    assert.equal(readFileSync(binary, "utf8"), before)
    assert.equal(spawnSync(binary, ["--version"], { encoding: "utf8" }).stdout.trim(), "0.0.1")
    assert.deepEqual(readdirSync(join(home, ".bendit-flow/bin")).sort(), ["bendit-flow", "bendit-flow-remote"])
    assert.deepEqual(logLines(log), ["0.0.1 plugin install"])
  })

  test("with no release URL, downloads the public release with curl: the named tag, else the newest", async () => {
    const log = join(temp("bendit-flow-install-log-"), "log")
    const agents = fakeCurl(fakeAgents(["claude"]), releaseFiles("0.0.9", log))
    const curlLog = join(agents, "curl.log")

    const pinned = await install(temp("bendit-flow-install-home-"), "", agents, { BENDIT_FLOW_VERSION: "v0.0.9" })
    const latest = await install(temp("bendit-flow-install-home-"), "", agents)

    assert.equal(pinned.code, 0, pinned.stderr)
    assert.equal(latest.code, 0, latest.stderr)
    const base = "https://github.com/VedangP57/bendit/releases"
    const main = "https://raw.githubusercontent.com/VedangP57/bendit/main/plugins/bendit-flow/.claude-plugin/plugin.json"
    assert.deepEqual(logLines(curlLog), [
      `${base}/download/v0.0.9/${ASSET}`,
      `${base}/download/v0.0.9/checksums.txt`,
      main,
      `${base}/latest/download/${ASSET}`,
      `${base}/latest/download/checksums.txt`,
      main,
    ])
  })

  test("when the release has no bendit-flow build, stops, says how to pick a release, and installs nothing", async () => {
    const home = temp("bendit-flow-install-home-")
    const agents = fakeCurl(fakeAgents(["claude"]), null)

    const result = await install(home, "", agents)

    assert.notEqual(result.code, 0)
    assert.match(result.stderr, /BENDIT_FLOW_VERSION=vX\.Y\.Z/)
    assert.match(result.stderr, /VedangP57\/bendit/)
    assert.deepEqual(readdirSync(home), [])
  })

  test("with Claude, refuses a release that is not main's version, or main it cannot read, before installing anything", async () => {
    const home = temp("bendit-flow-install-home-")
    const log = join(temp("bendit-flow-install-log-"), "log")
    const url = await serve({
      ...under("/v0.0.1", releaseFiles("0.0.1", log)),
      ...under("/old", releaseFiles("0.0.1", log, undefined, "0.0.2")),
    })
    const agents = fakeAgents(["claude"])
    const binary = join(home, ".bendit-flow/bin/bendit-flow")
    const first = await install(home, `${url}/v0.0.1`, agents)
    assert.equal(first.code, 0, first.stderr)
    const before = readFileSync(binary, "utf8")

    const behind = await install(home, `${url}/old`, agents)
    const unread = await install(home, `${url}/v0.0.1`, agents, { BENDIT_FLOW_MAIN_URL: "http://127.0.0.1:9/plugin.json" })

    assert.notEqual(behind.code, 0)
    assert.match(behind.stderr, /bendit-flow 0\.0\.1 cannot be installed for Claude/)
    assert.match(behind.stderr, /latest release, 0\.0\.2/)
    assert.match(behind.stderr, /BENDIT_FLOW_AGENTS=codex/)
    assert.notEqual(unread.code, 0)
    assert.match(unread.stderr, /could not read the latest bendit-flow version/)
    assert.equal(readFileSync(binary, "utf8"), before)
    assert.deepEqual(readdirSync(join(home, ".bendit-flow/bin")).sort(), ["bendit-flow", "bendit-flow-remote"])
    assert.deepEqual(logLines(log), ["0.0.1 plugin install"])
  })

  test("without Claude (BENDIT_FLOW_AGENTS=codex, or no claude found) installs an older release and never asks main", async () => {
    const log = join(temp("bendit-flow-install-log-"), "log")
    const url = await serve(under("/old", releaseFiles("0.0.1", log, undefined, "0.0.2")))
    const unread = { BENDIT_FLOW_MAIN_URL: "http://127.0.0.1:9/plugin.json" }

    const codex = await install(temp("bendit-flow-install-home-"), `${url}/old`, fakeAgents(["claude", "codex"]), {
      BENDIT_FLOW_AGENTS: "codex",
      ...unread,
    })
    const none = await install(temp("bendit-flow-install-home-"), `${url}/old`, fakeAgents(["codex"]), unread)

    assert.equal(codex.code, 0, codex.stderr)
    assert.equal(none.code, 0, none.stderr)
    assert.deepEqual(logLines(log), ["0.0.1 plugin install --agent codex", "0.0.1 plugin install"])
  })
})
