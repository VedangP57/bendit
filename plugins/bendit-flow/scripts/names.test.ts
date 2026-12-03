import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { existsSync, lstatSync, readFileSync } from "node:fs"
import { join } from "node:path"
import { describe, test } from "node:test"
import { fileURLToPath } from "node:url"

const ROOT = fileURLToPath(new URL("..", import.meta.url))

// Split so this file never names an old product itself.
const OLD = ["har", "ness"].join("")
// Old project names, and an interim name before the first.
const PRIOR = ["y", "ok"].join("")
const INTERIM = `${PRIOR}stra`
const PRIOR_CAMEL = `${PRIOR[0]?.toUpperCase()}${PRIOR.slice(1)}`
const PRIOR_CAMEL_ONLY = new RegExp(`(?<=[a-z0-9])${PRIOR_CAMEL}`)
const ORG = ["vert", "ex", "cover"].join("")

const readJson = (file: string): Record<string, unknown> => JSON.parse(readFileSync(join(ROOT, file), "utf8"))

const pluginNames = (marketplace: Record<string, unknown>): readonly unknown[] =>
  Array.isArray(marketplace.plugins) ? marketplace.plugins.map((plugin) => plugin?.name) : []

describe("plugin and marketplace names", () => {
  test("SC8: both plugin manifests name the plugin bendit-flow, and bendit's marketplaces carry it", () => {
    for (const manifest of [".claude-plugin/plugin.json", ".codex-plugin/plugin.json"]) {
      assert.equal(readJson(manifest).name, "bendit-flow", manifest)
    }
    // Claude: one plugin of bendit's root marketplace, never a marketplace of its own.
    assert.equal(existsSync(join(ROOT, ".claude-plugin/marketplace.json")), false)
    const bendit = readJson("../../.claude-plugin/marketplace.json")
    assert.equal(bendit.name, "bendit")
    const entry = Array.isArray(bendit.plugins)
      ? bendit.plugins.find((plugin) => plugin?.name === "bendit-flow")
      : undefined
    assert.equal(entry?.source, "./plugins/bendit-flow")
    // Codex reads a marketplace at the root of the repo it adds, so bendit-flow's sits at bendit's
    // root, and its local source points at this plugin, at the tag the marketplace was added at.
    assert.equal(existsSync(join(ROOT, ".agents/plugins/marketplace.json")), false)
    const codex = readJson("../../.agents/plugins/marketplace.json")
    assert.equal(codex.name, "bendit")
    assert.deepEqual(pluginNames(codex), ["bendit-flow"])
    const source = (codex.plugins as { source?: { source?: string; path?: string } }[])[0]?.source
    assert.deepEqual(source, { source: "local", path: "./plugins/bendit-flow" })
    assert.equal(readJson(join("../..", source?.path ?? "", ".codex-plugin/plugin.json")).name, "bendit-flow")
  })
})

describe("plugin hooks", () => {
  test("SC9: the plugin ships no hooks file and neither manifest names one", () => {
    assert.equal(existsSync(join(ROOT, "hooks/hooks.json")), false)
    for (const manifest of [".claude-plugin/plugin.json", ".codex-plugin/plugin.json"]) {
      assert.equal("hooks" in readJson(manifest), false, manifest)
    }
  })
})

const SYMLINK_MODE = "120000"

const trackedTextFiles = (): readonly string[] =>
  execFileSync("git", ["ls-files", "-s"], { cwd: ROOT, encoding: "utf8" })
    .split("\n")
    .flatMap((line) => {
      const [meta = "", path = ""] = line.split("\t")
      return path === "" || meta.startsWith(SYMLINK_MODE) ? [] : [path]
    })
    .filter((path) => !path.startsWith("docs/") && path !== "bun.lock")
    .filter((path) => existsSync(join(ROOT, path)) && lstatSync(join(ROOT, path)).isFile())

const OLD_FORMS = [`@${OLD}/`, `${OLD.toUpperCase()}_`, `.${OLD}/`]
const OLD_WORD = new RegExp(`\\b${OLD}\\b(?!-engineering)`, "i")
// The one place the word means a test rig, not the product.
const GENERIC_USE = { file: "skills/tdd/references/hermetic-e2e.md", phrase: `integration ${OLD}` }

// The quoted word is a session role, not the product: rows the program running an agent wrote,
// stored and compared as that value. A bare mention is still the old name.
const ROLE_VALUE = new RegExp(`(["'])${OLD}\\1`, "g")

// A word or the start of an identifier in any case (PRIOR_HOME, PRIORHome), or camel inside
// one (createPriorClient). Never mid-word in other cases, so a base64 hash that happens to hold the letters is no hit.
const namesPrior = (line: string): boolean =>
  new RegExp(`(?<![A-Za-z])${PRIOR}`, "i").test(line) || PRIOR_CAMEL_ONLY.test(line)

const namesOldProduct = (file: string, line: string): boolean => {
  if (OLD_FORMS.some((form) => line.includes(form))) return true
  if (line.toLowerCase().includes(INTERIM)) return true
  if (namesPrior(line) || line.toLowerCase().includes(ORG)) return true
  const generic = file === GENERIC_USE.file ? line.replaceAll(GENERIC_USE.phrase, "") : line
  const rest = generic.replace(ROLE_VALUE, "")
  return OLD_WORD.test(rest)
}

const oldNameLines = (file: string): readonly string[] => {
  const text = readFileSync(join(ROOT, file), "utf8")
  if (text.includes("\0")) return []
  return text
    .split("\n")
    .flatMap((line, index) => (namesOldProduct(file, line) ? [`${file}:${index + 1}: ${line.trim()}`] : []))
}

describe("the old-name matcher", () => {
  test("SC10a: flags each old name, as a word or as the start of an identifier, and leaves look-alikes", () => {
    const named = [
      INTERIM,
      `run ${PRIOR} now`,
      `${PRIOR.toUpperCase()}_HOME`,
      `${PRIOR}_session`,
      `${PRIOR}Home`,
      `create${PRIOR[0]?.toUpperCase()}${PRIOR.slice(1)}Client`,
      `/${PRIOR}:run`,
      `${OLD} rig`,
      `by ${ORG}-io`,
    ]
    for (const line of named) assert.equal(namesOldProduct("x.ts", line), true, line)
    for (const line of ["bendit-flow run", `To${PRIOR}o`, `s${PRIOR_CAMEL.slice(0, 2)}${PRIOR.charAt(2).toUpperCase()}X`, "the bendit-flow-stage switch"]) {
      assert.equal(namesOldProduct("x.ts", line), false, line)
    }
  })
})

describe("the rename sweep", () => {
  test("SC10: no tracked file outside docs/ and bun.lock still names an old product", () => {
    assert.deepEqual(trackedTextFiles().flatMap(oldNameLines), [])
  })
})
