import { describe, expect, test } from "bun:test";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { ADVISORY_HOOKS } from "./common.ts";
import { postToolUseHandlers } from "./post-tool-use.ts";
import { preToolUseHandlers } from "./pre-tool-use.ts";
import { sessionStartHandlers } from "./session-start.ts";
import { stopHandlers } from "./stop.ts";
import { stopFailureHandlers } from "./stop-failure.ts";

type Registered = Readonly<{ name: string; advisory?: true }>;

const REGISTRIES: Readonly<Record<string, Readonly<Record<string, Registered>>>> = {
  "pre-tool-use": preToolUseHandlers,
  stop: stopHandlers,
  "session-start": sessionStartHandlers,
  "post-tool-use": postToolUseHandlers,
  "stop-failure": stopFailureHandlers,
};

const every = Object.entries(REGISTRIES).flatMap(([event, handlers]) =>
  Object.values(handlers).map((handler) => ({ id: `${event}:${handler.name}`, handler })),
);

describe("safety and advisory hooks", () => {
  test("the handlers marked advisory in code are exactly the central list, and the safety ones are the guards", () => {
    const marked = every.filter(({ handler }) => handler.advisory === true).map(({ id }) => id);
    expect([...marked].sort()).toEqual([...ADVISORY_HOOKS].sort());
    const safety = every.filter(({ handler }) => handler.advisory !== true).map(({ id }) => id);
    expect(safety.sort()).toEqual([
      "pre-tool-use:bash-antipatterns",
      "pre-tool-use:question-guard",
      "pre-tool-use:record-guard",
      "stop:continue-workflow",
    ]);
  });

  test("the guide lists every hook handler once, saying which are advisory", async () => {
    const guide = await readFile(
      join(import.meta.dir, "..", "..", "..", "..", "docs", "guide", "06-concepts.md"),
      "utf8",
    );
    const lines = guide.split("\n");
    for (const { id, handler } of every) {
      const [event] = id.split(":");
      const rows = lines.filter((line) => line.startsWith(`- \`${event} ${handler.name}\`:`));
      expect(rows).toHaveLength(1);
      const kind = handler.advisory === true ? "advisory" : "safety";
      expect(rows[0]).toContain(`**${kind}**`);
    }
  });
});
