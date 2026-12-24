import { randomBytes, timingSafeEqual } from "node:crypto";
import { closeSync, openSync, readFileSync, writeSync } from "node:fs";
import { join } from "node:path";
import { parse } from "yaml";
import * as z from "zod";
import type { Result } from "./contracts.ts";

// Every run policy: the values it takes, its default and its help text. A new policy is one line
// here; the config, workflows, `bendit-flow run --NAME VALUE` and every step reply pick it up.
export const PoliciesSchema = z.strictObject({
  interaction: z
    .boolean({ error: "must be true or false" })
    .default(true)
    .describe(
      "false: no stage asks the person anything; a question with no sensible default fails the run",
    ),
  learning: z
    .boolean({ error: "must be true or false" })
    .default(true)
    .describe(
      "false: the learn stage does nothing and no learning session is offered after the PR",
    ),
  // The opt-ins: off unless named, and absent from a run that names none. Each lets an unattended
  // run do something a person would otherwise have to agree to.
  autoApprove: z
    .boolean({ error: "must be true or false" })
    .optional()
    .describe("approve every file a stage waits on at once, with no person looking"),
  allowTrustWrites: z
    .boolean({ error: "must be true or false" })
    .optional()
    .describe(
      "let a launch write trust and first-run flags into ~/.claude.json, and start Codex with --dangerously-bypass-hook-trust",
    ),
  allowProjectMcp: z
    .boolean({ error: "must be true or false" })
    .optional()
    .describe("let an unattended Claude turn on every MCP server the repo's .mcp.json names"),
});
export type Policies = z.output<typeof PoliciesSchema>;
export type PolicyName = keyof Policies;
export const POLICY_NAMES = PoliciesSchema.keyof().options;

// Each opt-in and its flag on `bendit-flow run`: a bare switch, kebab-case, like --auto-approve.
export const OPT_IN_FLAGS = {
  autoApprove: "auto-approve",
  allowTrustWrites: "allow-trust-writes",
  allowProjectMcp: "allow-project-mcp",
} as const;
export type OptInName = keyof typeof OPT_IN_FLAGS;
export const isOptIn = (name: string): name is OptInName => name in OPT_IN_FLAGS;

type PolicyShape = typeof PoliciesSchema.shape;

// What one place sets: only the policies it names, each checked, no defaults filled in. partial()
// would fill them, and an empty block would then override a lower layer's value.
export const PolicyLayerSchema = z.strictObject(
  Object.fromEntries(
    POLICY_NAMES.map((name) => [name, PoliciesSchema.shape[name].unwrap().optional()]),
  ) as { [K in PolicyName]: z.ZodOptional<ReturnType<PolicyShape[K]["unwrap"]>> },
);
export type PolicyLayer = z.output<typeof PolicyLayerSchema>;

export const PolicySourceSchema = z.enum(["default", "config", "workflow", "user", "cli"]);

// What the server saves on the run: each value, and where it came from. A policy added after the
// run was saved has no source and reads as its default.
export const SavedPoliciesSchema = z.strictObject({
  values: PoliciesSchema,
  sources: z.partialRecord(PoliciesSchema.keyof(), PolicySourceSchema),
});
export type SavedPolicies = z.output<typeof SavedPoliciesSchema>;

export type PolicyLayers = Readonly<{
  config?: PolicyLayer;
  workflow?: PolicyLayer;
  user?: PolicyLayer;
  cli?: PolicyLayer;
}>;

const LAYER_ORDER = ["config", "workflow", "user", "cli"] as const;

// The opt-ins come only from the person: a flag on the command that starts the run, or their own
// bendit-flow home (USER_OPT_IN_KEYS in ~/.bendit-flow/.env). The repo's orchestrate config and its
// workflows are files an agent working in the repo can write, so an opt-in there is ignored (the
// doctor warns and names the file).
export const USER_OPT_IN_KEYS = {
  autoApprove: "AUTO_APPROVE",
  allowTrustWrites: "ALLOW_TRUST_WRITES",
  allowProjectMcp: "ALLOW_PROJECT_MCP",
} as const satisfies Record<OptInName, string>;

// The opt-ins a person turned on in their bendit-flow home's .env, given parsed: KEY=true.
export const userOptIns = (homeEnv: Readonly<Record<string, string | undefined>>): PolicyLayer =>
  Object.fromEntries(
    Object.entries(USER_OPT_IN_KEYS).flatMap(([name, key]) =>
      homeEnv[key]?.trim().toLowerCase() === "true" ? [[name, true]] : [],
    ),
  );

// THE OPT-IN KEY (final security review, I3). On a server with no sign-in, anything on this
// machine can call the API -- the agent included (curl to the local port). An opt-in in a start
// request is honoured there only when the request carries this key, which the person's own CLI
// reads from their bendit-flow home (0600; bendit's guards keep the agent out of that home), or
// when the person allows API opt-ins in their home: ALLOW_API_OPT_INS=true. Best effort: the
// agent can still run the CLI itself; bendit's shell guard refuses `bendit-flow run` with an
// opt-in flag in the spellings it can read.
export const OPT_IN_KEY_FILE = "opt-in.key";
export const OPT_IN_KEY_HEADER = "x-bendit-flow-opt-in-key";
export const API_OPT_INS_KEY = "ALLOW_API_OPT_INS";

const KEY_SHAPE = /^[0-9a-f]{64}$/;

export const readOptInKey = (home: string): string | undefined => {
  try {
    const key = readFileSync(join(home, OPT_IN_KEY_FILE), "utf8").trim();
    return KEY_SHAPE.test(key) ? key : undefined;
  } catch {
    return undefined;
  }
};

// The key, created (0600, never over an existing file) the first time the person's CLI needs it.
export const readOrCreateOptInKey = (home: string): string | undefined => {
  const have = readOptInKey(home);
  if (have !== undefined) return have;
  try {
    const fd = openSync(join(home, OPT_IN_KEY_FILE), "wx", 0o600);
    try {
      const key = randomBytes(32).toString("hex");
      writeSync(fd, `${key}\n`);
      return key;
    } finally {
      closeSync(fd);
    }
  } catch {
    return readOptInKey(home);
  }
};

export const optInKeyMatches = (home: string, sent: string | undefined): boolean => {
  const key = readOptInKey(home);
  if (key === undefined || sent === undefined || sent.length !== key.length) return false;
  return timingSafeEqual(Buffer.from(sent), Buffer.from(key));
};

// The opt-ins a request turns ON (true); turning one off loosens nothing.
export const optInsTurnedOn = (layer: PolicyLayer | undefined): readonly OptInName[] =>
  optInsIn(layer).filter((name) => layer?.[name] === true);

// A trigger block's permissionMode is in the repo's workflow, so bypassPermissions there is used
// only when the person allows it in their home: ALLOW_BYPASS_PERMISSIONS=true.
export const BYPASS_PERMISSIONS_KEY = "ALLOW_BYPASS_PERMISSIONS";
export const userAllowsBypass = (homeEnv: Readonly<Record<string, string | undefined>>): boolean =>
  homeEnv[BYPASS_PERMISSIONS_KEY]?.trim().toLowerCase() === "true";

// The opt-ins a repo-owned layer names, which resolvePolicies ignores.
export const optInsIn = (layer: PolicyLayer | undefined): readonly OptInName[] =>
  (Object.keys(OPT_IN_FLAGS) as OptInName[]).filter((name) => layer?.[name] !== undefined);

const withoutOptIns = (layer: PolicyLayer | undefined): PolicyLayer =>
  Object.fromEntries(Object.entries(layer ?? {}).filter(([name]) => !isOptIn(name)));

const userLayer = (layer: PolicyLayer | undefined): PolicyLayer =>
  Object.fromEntries(Object.entries(layer ?? {}).filter(([name]) => isOptIn(name)));

const resolveLayers = (layers: PolicyLayers): SavedPolicies => ({
  values: PoliciesSchema.parse({
    ...layers.config,
    ...layers.workflow,
    ...layers.user,
    ...layers.cli,
  }),
  // An opt-in no layer names has no source, so a plain run's policies read as they always have.
  sources: Object.fromEntries(
    POLICY_NAMES.flatMap((name) => {
      const source = LAYER_ORDER.findLast((layer) => layers[layer]?.[name] !== undefined);
      if (source === undefined && isOptIn(name)) return [];
      return [[name, source ?? "default"]];
    }),
  ),
});

// Merged once when the run starts: the CLI wins over the person's home, the home over the workflow,
// the workflow over the config, and the config over the default. Opt-ins in the config or the
// workflow are dropped first.
export const resolvePolicies = (given: PolicyLayers): SavedPolicies => {
  const layers: PolicyLayers = {
    config: withoutOptIns(given.config),
    workflow: withoutOptIns(given.workflow),
    user: userLayer(given.user),
    ...(given.cli === undefined ? {} : { cli: given.cli }),
  };
  return resolveLayers(layers);
};

// A run saved before policies existed has none, and follows the defaults. Only the values are read,
// so a run the server's client hands back, whose JSON type loosens sources, passes as it is.
export const readPolicies = (saved: Pick<SavedPolicies, "values"> | undefined): Policies =>
  saved?.values ?? PoliciesSchema.parse({});

// The launch options a run's opt-ins turn on, for every launch and relaunch of its agent.
export const launchOptIns = (
  saved: Pick<SavedPolicies, "values"> | undefined,
): Readonly<{ allowTrustWrites?: true; allowProjectMcp?: true }> => {
  const policies = readPolicies(saved);
  return {
    ...(policies.allowTrustWrites === true ? { allowTrustWrites: true } : {}),
    ...(policies.allowProjectMcp === true ? { allowProjectMcp: true } : {}),
  };
};

const readYaml = (text: string): unknown => {
  try {
    return parse(text);
  } catch {
    return text;
  }
};

// `bendit-flow run --NAME TEXT`: the text is read as YAML, so `--interaction false` passes the same check
// as `interaction: false` in a file.
export const parsePolicyFlags = (flags: Readonly<Record<string, unknown>>): Result<PolicyLayer> => {
  // An opt-in is a bare switch, so commander hands it over as true.
  const given = POLICY_NAMES.flatMap((name) => {
    const text = flags[name];
    if (typeof text === "string") return [[name, readYaml(text)] as const];
    return text === true && isOptIn(name) ? [[name, true] as const] : [];
  });
  const parsed = PolicyLayerSchema.safeParse(Object.fromEntries(given));
  if (parsed.success) return { ok: true, value: parsed.data };
  const errors = parsed.error.issues.map((issue) => {
    const name = String(issue.path[0]);
    return `--${name} ${String(flags[name])}: ${issue.message}`;
  });
  return { ok: false, error: errors.join("\n") };
};
