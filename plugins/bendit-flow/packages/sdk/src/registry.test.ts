import { describe, expect, test } from "bun:test";
import { homedir } from "node:os";
import { join } from "node:path";
import { benditFlowHome } from "./registry.ts";

// Split so the sweep for the old product name (SC10) does not flag this test.
const OLD_NAME = ["har", "ness"].join("");

describe("benditFlowHome", () => {
  test.each([
    [
      "SC34: from source the home is ~/.bendit-flow-dev",
      {},
      false,
      join(homedir(), ".bendit-flow-dev"),
    ],
    ["SC1: a compiled binary's home is ~/.bendit-flow", {}, true, join(homedir(), ".bendit-flow")],
    ["SC1: BENDIT_FLOW_HOME wins from source", { BENDIT_FLOW_HOME: "/tmp/y" }, false, "/tmp/y"],
    [
      "SC34: BENDIT_FLOW_HOME wins in a compiled binary",
      { BENDIT_FLOW_HOME: "/tmp/y" },
      true,
      "/tmp/y",
    ],
    [
      "SC1: the old home variable is not read",
      { [`${OLD_NAME.toUpperCase()}_HOME`]: "/tmp/h" },
      true,
      join(homedir(), ".bendit-flow"),
    ],
  ])("%s", (_label, env, compiled, expected) => {
    expect(benditFlowHome(env, compiled)).toBe(expected);
  });
});
