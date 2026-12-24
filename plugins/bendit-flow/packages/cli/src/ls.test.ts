import { expect, test } from "bun:test";
import { renderRuns } from "@bendit-flow/server";

const run = (id: string, project: string | null) => ({
  id,
  name: null,
  workflow: "ok",
  folder: "repo",
  cwd: "/srv/repo",
  prompt: null,
  status: "completed" as const,
  steps: { done: 3, total: 3 },
  current: null,
  agent: null,
  tier: null,
  model: null,
  blocker: null,
  startedAt: "2026-10-29T10:00:00.000Z",
  completedAt: null,
  pr: null,
  policies: {},
  project,
});

const NO_FLAGS = { project: undefined, status: undefined };
const HINT = "Use --limit N or --all to see more";

test("SC5001: 2 of 3 runs on a terminal print 'Showing 2 of 3 runs', a PROJECT column showing demo and -, and the --limit hint last", () => {
  const lines = renderRuns(
    { runs: [run("r-2", "demo"), run("r-1", null)], total: 3 },
    NO_FLAGS,
    true,
  ).split("\n");

  expect(lines[0]).toBe("Showing 2 of 3 runs");
  expect(lines[1]?.split(/\s{2,}/)).toEqual([
    "ID",
    "NAME",
    "PROJECT",
    "WORKFLOW",
    "STATUS",
    "STEPS",
    "STARTED (UTC)",
  ]);
  expect(lines[2]?.split(/\s{2,}/)).toContain("demo");
  expect(lines[3]?.split(/\s{2,}/)).toEqual([
    "r-1",
    "-",
    "-",
    "ok",
    "completed",
    "3/3",
    "10-29 10:00",
  ]);
  expect(lines.at(-1)).toBe(HINT);
});

test("SC5002: 3 of 3 runs with --project demo print '3 demo runs' and no hint", () => {
  const runs = [run("r-3", "demo"), run("r-2", "demo"), run("r-1", "demo")];

  const text = renderRuns({ runs, total: 3 }, { project: "demo", status: undefined }, true);

  expect(text.split("\n")[0]).toBe("3 demo runs");
  expect(text).not.toContain(HINT);
});

test("SC5003: no runs says how to start one, and a filtered-empty list says nothing matched", () => {
  const empty = { runs: [], total: 0 };

  expect(renderRuns(empty, NO_FLAGS, true)).toBe("No runs yet. Start one with bendit-flow run");
  expect(renderRuns(empty, { project: undefined, status: "blocked" }, true)).toBe("No runs match");
});

test("SC5004: piped output is the header and two rows, with no count line and no hint", () => {
  const lines = renderRuns(
    { runs: [run("r-2", "demo"), run("r-1", null)], total: 3 },
    NO_FLAGS,
    false,
  ).split("\n");

  expect(lines).toHaveLength(3);
  expect(lines[0]).toStartWith("ID");
  expect(lines.join("\n")).not.toContain("Showing");
  expect(lines.join("\n")).not.toContain(HINT);
});

// A session at a Claude dialog waits on the person: ls says so under the table, with the
// dialog's first line and the command that attaches to it.
test("a run waiting at a Claude dialog is listed under 'Needs you' with its first line and attach command; a script's plain table is unchanged", () => {
  const waiting = {
    ...run("r-0000000a", "demo"),
    status: "starting" as const,
    dialog: { line: "Adding a new directory:", attach: "bendit-flow attach --run-id r-0000000a" },
  };
  const list = { runs: [waiting, run("r-1", "demo")], total: 2 };
  const lines = renderRuns(list, NO_FLAGS, true).split("\n");
  expect(lines.slice(-2)).toEqual([
    "Needs you:",
    '  r-0000000a  Claude waits at a dialog: "Adding a new directory:"  answer it with: bendit-flow attach --run-id r-0000000a',
  ]);
  expect(renderRuns(list, NO_FLAGS, false)).not.toContain("Needs you");
  expect(renderRuns({ runs: [run("r-1", "demo")], total: 1 }, NO_FLAGS, true)).not.toContain(
    "Needs you",
  );
});

test("a queued run's status names the run it waits on, and a run that did not start says why under the table", () => {
  const waiting = {
    ...run("r-0000000b", "demo"),
    status: "queued" as const,
    queued: { after: "r-0000000a", reason: null },
  };
  const dropped = {
    ...run("r-0000000c", "demo"),
    status: "not-started" as const,
    queued: { after: "r-0000000a", reason: "r-0000000a failed, so this run did not start" },
  };
  const list = { runs: [waiting, dropped], total: 2 };
  const plain = renderRuns(list, NO_FLAGS, false).split("\n");
  expect(plain[1]?.split(/\s{2,}/)[4]).toBe("queued, after r-0000000a");
  expect(plain[2]?.split(/\s{2,}/)[4]).toBe("not started, after r-0000000a");
  const lines = renderRuns(list, NO_FLAGS, true).split("\n");
  expect(lines.slice(-2)).toEqual([
    "Queued:",
    "  r-0000000c  r-0000000a failed, so this run did not start",
  ]);
});
