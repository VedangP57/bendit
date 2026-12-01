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

export const PolicySourceSchema = z.enum(["default", "config", "workflow", "cli"]);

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
  cli?: PolicyLayer;
}>;

const LAYER_ORDER = ["config", "workflow", "cli"] as const;

// Merged once when the run starts: the CLI wins over the workflow, the workflow over the config,
// and the config over the default.
export const resolvePolicies = (layers: PolicyLayers): SavedPolicies => ({
  values: PoliciesSchema.parse({ ...layers.config, ...layers.workflow, ...layers.cli }),
  // An opt-in no layer names has no source, so a plain run's policies read as they always have.
  sources: Object.fromEntries(
    POLICY_NAMES.flatMap((name) => {
      const source = LAYER_ORDER.findLast((layer) => layers[layer]?.[name] !== undefined);
      if (source === undefined && isOptIn(name)) return [];
      return [[name, source ?? "default"]];
    }),
  ),
});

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
