import { chmodSync, cpSync, existsSync, readFileSync, realpathSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { fileURLToPath } from "node:url"

/**
 * Lays out the npm packages for a release, from the binaries the release job built and the
 * templates in the repo's packages/flow-npm: one package per platform holding its binary, and
 * bendit-flow, whose launcher runs the one npm installed. npm skips the platform packages whose os
 * and cpu do not match. Each template's package.json says @@VERSION@@ wherever the version goes.
 *   node scripts/npm-packages.ts DIST_DIR VERSION OUT_DIR
 * CI builds these; the owner publishes them (CONTRIBUTING.md, Releasing).
 */
export const PLATFORMS = ["darwin-arm64", "darwin-x64", "linux-x64", "linux-arm64"] as const

export const TEMPLATES = fileURLToPath(new URL("../../../packages/flow-npm", import.meta.url))

const PLACEHOLDER = "@@VERSION@@"

// Copies one template package to OUT/NAME with the version filled in.
const fromTemplate = (name: string, version: string, out: string): string => {
  const dir = join(out, name)
  cpSync(join(TEMPLATES, name), dir, { recursive: true })
  const manifest = join(dir, "package.json")
  const text = readFileSync(manifest, "utf8")
  if (!text.includes(PLACEHOLDER)) throw new Error(`${name}/package.json has no ${PLACEHOLDER}`)
  writeFileSync(manifest, text.replaceAll(PLACEHOLDER, version))
  return dir
}

const writePlatform = (dist: string, version: string, out: string, platform: string): void => {
  const dir = fromTemplate(`bendit-flow-${platform}`, version, out)
  const binary = join(dir, "bin", "bendit-flow")
  cpSync(join(dist, `bendit-flow-${platform}`), binary)
  chmodSync(binary, 0o755)
}

// bendit-flow-remote.js loads bendit-flow.js from beside it, so the two always ship together.
const writeLauncher = (version: string, out: string): void => {
  const dir = fromTemplate("bendit-flow", version, out)
  for (const name of ["bendit-flow.js", "bendit-flow-remote.js"]) chmodSync(join(dir, "bin", name), 0o755)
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
