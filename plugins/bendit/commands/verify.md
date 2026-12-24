---
description: Run this repo's verify harness - launch the app, prove it works, report
allowed-tools: Bash(${CLAUDE_PLUGIN_ROOT}/scripts/verify.sh *)
---

Run the verification harness for the repo the user is in:

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/verify.sh
```

What it does depends on what the repo has:

- **An app harness** (`.claude/skills/verify-<name>/`): take this checkout's port
  from the registry, start the app through the harness's `up` (never a bare dev
  server), wait until it serves (a 5xx is not ready), run `doctor`, run every
  `scenarios/*.sh`, tear the app down. Pass a scenario name to run just one --
  that is a partial run and does NOT clear the Stop gate.
- **Only `.claude/verify-harness`** (a library or CLI): run it.

No local setup is needed: `.env.verify.local` is optional overrides (the
committed `.env.verify.example` lists them). From a terminal, without Claude
Code, run `.claude/skills/verify-<name>/bin/verify-<name> verify`; it finds the
kit itself (`BENDIT_KIT_ROOT`, then a copy vendored under
`.claude/vendor/bendit`, then the newest installed plugin) and
`... kit` says which copy it used.

Exit 0 and the Stop gate's `verified` stamp come only from a full run where
everything passed. Zero scenarios is a failure, not a pass. `/bendit:verify` gathers
evidence, but it cannot end a turn on its own: the Stop gate does not take a
stamp written during a tool call as proof. At the next stop it runs the repo's
approved `.claude/verify-harness` itself, so the harness runs once more there.
Without an approved harness the turn cannot end on this run: write
`.claude/verify-harness` (or run `/bendit:adopt --detailed`) and have the
person approve it, or record a skip reason.

## Reading the result

- **"first use of <repo> on this machine: assigned port N ... in <registry>"**
  -> not an error. A fresh clone or a new machine registers itself on its first
  run and continues; nothing needs to be run by hand.
- **"could not ... the port registry" / "no free block left"** -> the port could
  not be allocated (the registry is unwritable, or full). The message names the
  file; fix that, or point `BENDIT_CONFIG_DIR` somewhere writable.
- **"something is already on :PORT"** -> another process holds this repo's port.
  Stop it; verifying against the wrong app is worse than not verifying.
- **doctor fails** -> stop. Every scenario result below it is meaningless.
- **a scenario fails** -> more often a wrong assertion than a defect. Read its
  evidence (`artifacts/<scenario>-<timestamp>/checks.log`, response bodies)
  before reporting anything.
- **everything passes** -> cite the evidence directory, not the fact that it passed.
- **the Stop gate shows `findings (from the harness's JSON line):`** -> the
  harness printed a `{"pass": ..., "findings": [...]}` line, and the gate shows
  those findings instead of the output tail. The harness's exit code is still
  what failed the turn, whatever that line says.
- **the Stop gate says it "never saw it fail"** -> the change adds a new test
  file next to production code, and no failing run of that test was recorded.
  Run that test file on its own with its test runner (for example
  `python3 -m pytest <file>`), as one command whose one target is that file,
  with no `VAR=value` prefix and no redirect to a file (`2>&1` is fine), at a
  point where its tests fail (with the production change set aside), and do
  not edit the test afterwards; then end the turn again. If a failing run
  does not apply, record a skip reason.

## If the repo has no harness

Use the `create-verification-skill` skill to scaffold one. Do not hand-roll a
one-off script -- it will not be there for the next change, and the Stop gate
cannot run it.
