import { chmodSync, copyFileSync, existsSync, mkdirSync, realpathSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { fileURLToPath } from "node:url"

/**
 * Lays out the npm packages for a release, from the binaries the release job built:
 * one package per platform holding its binary, and bendit-flow, whose launcher runs the
 * one npm installed. npm skips the platform packages whose os and cpu do not match.
 *   node scripts/npm-packages.ts DIST_DIR VERSION OUT_DIR
 */
export const PLATFORMS = ["darwin-arm64", "darwin-x64", "linux-x64", "linux-arm64"] as const

const LAUNCHER = fileURLToPath(new URL("npm-launcher.cjs", import.meta.url))
const REMOTE_LAUNCHER = fileURLToPath(new URL("npm-launcher-remote.cjs", import.meta.url))

const common = {
  license: "UNLICENSED",
  homepage: "https://github.com/VedangP57/bendit",
  repository: { type: "git", url: "git+https://github.com/VedangP57/bendit.git" },
}

const writeJson = (path: string, value: unknown): void =>
  writeFileSync(path, `${JSON.stringify(value, null, 2)}\n`)

const writePlatform = (dist: string, version: string, out: string, platform: string): void => {
  const [os, cpu] = platform.split("-")
  const dir = join(out, `bendit-flow-${platform}`)
  mkdirSync(join(dir, "bin"), { recursive: true })
  copyFileSync(join(dist, `bendit-flow-${platform}`), join(dir, "bin", "bendit-flow"))
  chmodSync(join(dir, "bin", "bendit-flow"), 0o755)
  writeJson(join(dir, "package.json"), {
    name: `bendit-flow-${platform}`,
    version,
    description: `The bendit-flow binary for ${platform}`,
    ...common,
    os: [os],
    cpu: [cpu],
    files: ["bin"],
  })
}

const writeLauncher = (version: string, out: string): void => {
  const dir = join(out, "bendit-flow")
  mkdirSync(join(dir, "bin"), { recursive: true })
  // bendit-flow-remote.js loads bendit-flow.js from beside it, so the two always ship together.
  const launchers = [[LAUNCHER, "bendit-flow.js"], [REMOTE_LAUNCHER, "bendit-flow-remote.js"]] as const
  for (const [source, name] of launchers) {
    copyFileSync(source, join(dir, "bin", name))
    chmodSync(join(dir, "bin", name), 0o755)
  }
  writeJson(join(dir, "package.json"), {
    name: `bendit-flow`,
    version,
    description: "Run coding agents through a workflow, from ticket to PR",
    ...common,
    bin: { "bendit-flow": "bin/bendit-flow.js", "bendit-flow-remote": "bin/bendit-flow-remote.js" },
    files: ["bin"],
    optionalDependencies: Object.fromEntries(PLATFORMS.map((p) => [`bendit-flow-${p}`, version])),
  })
}

export const writeNpmPackages = (dist: string, version: string, out: string): void => {
  const missing = PLATFORMS.map((p) => `bendit-flow-${p}`).filter((name) => !existsSync(join(dist, name)))
  if (missing.length > 0) throw new Error(`${dist} has no ${missing.join(", ")}`)
  for (const platform of PLATFORMS) writePlatform(dist, version, out, platform)
  writeLauncher(version, out)
}

const isEntrypoint = (): boolean => {
  const invoked = process.argv[1]
  if (invoked === undefined) return false
  try {
    return realpathSync(invoked) === realpathSync(fileURLToPath(import.meta.url))
  } catch {
    return false
  }
}

if (isEntrypoint()) {
  const [dist, version, out] = process.argv.slice(2)
  if (dist === undefined || version === undefined || out === undefined) {
    console.error("usage: node scripts/npm-packages.ts DIST_DIR VERSION OUT_DIR")
    process.exit(2)
  }
  writeNpmPackages(dist, version, out)
  console.log(`wrote ${PLATFORMS.length + 1} packages to ${out}`)
}
