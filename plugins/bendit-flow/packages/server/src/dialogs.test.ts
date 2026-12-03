import { afterEach, describe, expect, test } from "bun:test";
import type { IStorage, ITerminal, ITerminalHost } from "@bendit-flow/sdk";
import { memoryStorage } from "@bendit-flow/sdk/internal";
import { DIALOG_MS, forgetDialogs, waitingDialog, watchDialogs } from "./dialogs.ts";
import { EMPTY_BOX, RULE } from "./fake-host.ts";
import { listRunSummaries } from "./overview.ts";

const TRUST = `${RULE}\n Adding a new directory:\n\n /src/plugins/bendit-flow\n\n Is this a directory you created or one you trust?\n\n ❯ 1. Yes, I trust this folder\n   2. No, exit`;

// Panes by session name, each a screen that a test can change; a session not listed is gone.
const panesHost = (screens: Map<string, string>) => {
  const sent: string[] = [];
  const pane = (name: string): ITerminal => ({
    sendText: async (text) => {
      sent.push(`text:${text}`);
      return { ok: true, value: undefined };
    },
    sendKeys: async (keys) => {
      sent.push(`keys:${keys.join("+")}`);
      return { ok: true, value: undefined };
    },
    capture: async () => {
      const screen = screens.get(name);
      return screen === undefined ? { ok: false, error: "gone" } : { ok: true, value: screen };
    },
    isAlive: async () => screens.has(name),
    kill: async () => ({ ok: true, value: undefined }),
    rename: async () => ({ ok: true, value: undefined }),
    respawn: async () => ({ ok: true, value: undefined }),
    attachCommand: () => ["tmux", "attach-session", "-t", name],
  });
  const host: ITerminalHost = {
    checks: [],
    create: async () => ({ ok: false, error: "no" }),
    find: pane,
    list: async () => [...screens.keys()],
  };
  return { host, sent };
};

// A run as `bendit-flow run` registers it: no name until init, which a session at a dialog never reaches.
const addRun = async (storage: IStorage, id: string, terminal: string) => {
  const project = await storage.projects.findOrAddFolder("/x/acme");
  await storage.runs.addRun({
    id,
    project,
    workflow: "task",
    workflowPath: "/x/acme/task.yaml",
    inputs: {},
    sessions: [],
    name: null,
    terminal,
    config: null,
    tiers: null,
    createdAt: new Date(0).toISOString(),
  });
};

afterEach(() => forgetDialogs());

describe("the dialog watch", () => {
  test("a session at a Claude dialog for more than 30 s shows its first line and the attach command; never sooner, and nothing is typed into it", async () => {
    const storage = memoryStorage();
    await addRun(storage, "r-0000000a", "claude-a");
    const screens = new Map([["claude-a", TRUST]]);
    const { host, sent } = panesHost(screens);
    let now = 1_000_000;
    const deps = { storage, host, now: () => now };

    await watchDialogs(deps);
    expect(waitingDialog("r-0000000a", now)).toBeNull();
    now += DIALOG_MS - 1;
    await watchDialogs(deps);
    expect(waitingDialog("r-0000000a", now)).toBeNull();
    now += 2;
    await watchDialogs(deps);
    expect(waitingDialog("r-0000000a", now)?.line).toBe("Adding a new directory:");
    expect(sent).toEqual([]);
  });

  test("once the dialog is answered (the pane shows the input box) the run no longer waits, and a later dialog starts its own 30 s", async () => {
    const storage = memoryStorage();
    await addRun(storage, "r-0000000b", "claude-b");
    const screens = new Map([["claude-b", TRUST]]);
    const { host } = panesHost(screens);
    let now = 0;
    const deps = { storage, host, now: () => now };
    await watchDialogs(deps);
    now += DIALOG_MS + 1;
    await watchDialogs(deps);
    expect(waitingDialog("r-0000000b", now)).not.toBeNull();

    screens.set("claude-b", EMPTY_BOX);
    await watchDialogs(deps);
    expect(waitingDialog("r-0000000b", now)).toBeNull();
    screens.set("claude-b", TRUST);
    await watchDialogs(deps);
    expect(waitingDialog("r-0000000b", now + 1)).toBeNull();
  });

  test("a session that is gone, or a run with no terminal, never shows a dialog", async () => {
    const storage = memoryStorage();
    await addRun(storage, "r-0000000c", "claude-c");
    const { host } = panesHost(new Map());
    let now = 0;
    await watchDialogs({ storage, host, now: () => now });
    now += DIALOG_MS * 2;
    await watchDialogs({ storage, host, now: () => now });
    expect(waitingDialog("r-0000000c", now)).toBeNull();
  });

  test("the run list puts the waiting dialog on the run, with the attach command", async () => {
    const storage = memoryStorage();
    await addRun(storage, "r-0000000d", "claude-d");
    await addRun(storage, "r-0000000e", "claude-e");
    const { host } = panesHost(
      new Map([
        ["claude-d", TRUST],
        ["claude-e", EMPTY_BOX],
      ]),
    );
    await watchDialogs({ storage, host, now: () => Date.now() - DIALOG_MS - 1 });
    const runs = await listRunSummaries(storage, host);
    const byId = Object.fromEntries(runs.map((run) => [run.id, run.dialog]));
    expect(byId["r-0000000d"]).toEqual({
      line: "Adding a new directory:",
      attach: expect.stringMatching(/^bendit-flow(-dev)? attach --run-id r-0000000d$/),
    });
    expect(byId["r-0000000e"]).toBeNull();
  });
});
