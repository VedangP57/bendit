import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { chmodSync, cpSync, mkdirSync, mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { describe, test } from "node:test"
import { PLATFORMS, TEMPLATES, writeNpmPackages } from "./npm-packages.ts"

const temp = (prefix: string): string => mkdtempSync(join(tmpdir(), prefix))

const readJson = (path: string): Record<string, unknown> => JSON.parse(readFileSync(path, "utf8"))

// Stand-in release binaries: each prints its platform and arguments, then exits with $BENDIT_FLOW_EXIT.
const fakeDist = (): string => {
  const dist = temp("bendit-flow-dist-")
  for (const platform of PLATFORMS) {
    writeFileSync(join(dist, `bendit-flow-${platform}`), `#!/bin/sh\necho "${platform} $*"\nexit "\${BENDIT_FLOW_EXIT:-0}"\n`)
  }
  return dist
}

describe("writeNpmPackages", () => {
  test("writes one package per platform, holding its binary, and a launcher package that depends on all of them", () => {
    const out = temp("bendit-flow-npm-")
    writeNpmPackages(fakeDist(), "1.2.3-rc.1", out)

    for (const platform of PLATFORMS) {
      const [os, cpu] = platform.split("-")
      const manifest = readJson(join(out, `bendit-flow-${platform}`, "package.json"))
      assert.equal(manifest.name, `bendit-flow-${platform}`)
      assert.equal(manifest.version, "1.2.3-rc.1")
      assert.deepEqual(manifest.os, [os])
      assert.deepEqual(manifest.cpu, [cpu])
      assert.equal(statSync(join(out, `bendit-flow-${platform}`, "bin", "bendit-flow")).mode & 0o111, 0o111)
    }

    const main = readJson(join(out, "bendit-flow", "package.json"))
    assert.equal(main.name, "bendit-flow")
    assert.deepEqual(main.bin, { "bendit-flow": "bin/bendit-flow.js", "bendit-flow-remote": "bin/bendit-flow-remote.js" })
    assert.deepEqual(
      main.optionalDependencies,
      Object.fromEntries(PLATFORMS.map((p) => [`bendit-flow-${p}`, "1.2.3-rc.1"])),
    )
  })

  // npm trusted publishing rejects a package whose repository does not match the publishing repo.
  test("names the GitHub repo in every package, so trusted publishing accepts it", () => {
    const out = temp("bendit-flow-npm-")
    writeNpmPackages(fakeDist(), "1.2.3", out)

    for (const name of [...PLATFORMS.map((p) => `bendit-flow-${p}`), "bendit-flow"]) {
      assert.deepEqual(readJson(join(out, name, "package.json")).repository, {
        type: "git",
        url: "git+https://github.com/VedangP57/bendit.git",
      })
    }
  })

  test("the templates in packages/flow-npm leave the version to the release, and each platform's os and cpu match its name", () => {
    for (const platform of PLATFORMS) {
      const [os, cpu] = platform.split("-")
      const manifest = readJson(join(TEMPLATES, `bendit-flow-${platform}`, "package.json"))
      assert.equal(manifest.version, "@@VERSION@@", platform)
      assert.deepEqual([manifest.os, manifest.cpu], [[os], [cpu]], platform)
      assert.equal(manifest.license, "MIT", platform)
    }
    const main = readJson(join(TEMPLATES, "bendit-flow", "package.json"))
    assert.equal(main.version, "@@VERSION@@")
    assert.deepEqual(main.optionalDependencies, Object.fromEntries(PLATFORMS.map((p) => [`bendit-flow-${p}`, "@@VERSION@@"])))
  })

  test("leaves no @@VERSION@@ in any package it writes", () => {
    const out = temp("bendit-flow-npm-")
    writeNpmPackages(fakeDist(), "1.2.3", out)
    for (const name of [...PLATFORMS.map((p) => `bendit-flow-${p}`), "bendit-flow"]) {
      assert.equal(readFileSync(join(out, name, "package.json"), "utf8").includes("@@"), false, name)
    }
  })

  test("fails when a platform binary is missing, before writing anything", () => {
    const dist = temp("bendit-flow-dist-")
    const out = join(temp("bendit-flow-npm-"), "packages")
    assert.throws(() => writeNpmPackages(dist, "1.2.3", out), /bendit-flow-darwin-arm64/)
    assert.throws(() => statSync(out))
  })
})

describe("the launcher", () => {
  // Lays the packages out the way npm installs them, then runs the launcher with node.
  const installed = (exit: string, bin = "bendit-flow.js") => {
    const out = temp("bendit-flow-npm-")
    writeNpmPackages(fakeDist(), "1.2.3", out)
    const scope = join(temp("bendit-flow-prefix-"), "node_modules")
    mkdirSync(scope, { recursive: true })
    const platform = `${process.platform}-${process.arch}`
    cpSync(join(out, "bendit-flow"), join(scope, "bendit-flow"), { recursive: true })
    cpSync(join(out, `bendit-flow-${platform}`), join(scope, `bendit-flow-${platform}`), { recursive: true })
    chmodSync(join(scope, `bendit-flow-${platform}`, "bin", "bendit-flow"), 0o755)
    return spawnSync("node", [join(scope, "bendit-flow", "bin", bin), "run", "--flag"], {
      encoding: "utf8",
      env: { ...process.env, BENDIT_FLOW_EXIT: exit },
    })
  }

  test("runs this platform's binary with the same arguments", () => {
    const result = installed("0")
    assert.equal(result.stdout, `${process.platform}-${process.arch} run --flag\n`)
    assert.equal(result.status, 0)
  })

  test("picks this platform's package when every platform's package is installed beside it", () => {
    const out = temp("bendit-flow-npm-")
    writeNpmPackages(fakeDist(), "1.2.3", out)
    const scope = join(temp("bendit-flow-prefix-"), "node_modules")
    mkdirSync(scope, { recursive: true })
    for (const name of [...PLATFORMS.map((p) => `bendit-flow-${p}`), "bendit-flow"]) {
      cpSync(join(out, name), join(scope, name), { recursive: true })
    }
    const result = spawnSync("node", [join(scope, "bendit-flow", "bin", "bendit-flow.js"), "--version"], { encoding: "utf8" })
    assert.equal(result.stdout, `${process.platform}-${process.arch} --version\n`)
    assert.equal(result.status, 0)
  })

  test("exits with the binary's exit code", () => {
    assert.equal(installed("3").status, 3)
  })

  test("SC4016: bendit-flow-remote runs this platform's binary with --remote in front, and passes its exit code through", () => {
    const result = installed("0", "bendit-flow-remote.js")
    assert.equal(result.stdout, `${process.platform}-${process.arch} --remote run --flag\n`)
    assert.equal(result.status, 0)
    assert.equal(installed("3", "bendit-flow-remote.js").status, 3)
  })

  test("names the missing package when npm skipped this platform's binary", () => {
    const out = temp("bendit-flow-npm-")
    writeNpmPackages(fakeDist(), "1.2.3", out)
    const result = spawnSync("node", [join(out, "bendit-flow", "bin", "bendit-flow.js")], { encoding: "utf8" })
    assert.equal(result.status, 1)
    assert.match(result.stderr, new RegExp(`bendit-flow-${process.platform}-${process.arch}`))
  })
})
