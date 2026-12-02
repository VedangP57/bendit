---
description: Run this repo's approved test harness a few times and report flaky, failing and slow tests
allowed-tools: Bash(python3 ${CLAUDE_PLUGIN_ROOT}/scripts/test-health.py *)
---

Arguments: `$ARGUMENTS`

Run this from the repo the user is in. Pass on `--runs N` (default 3, at most
10), `--slow SECONDS` or `--seed N` if the arguments hold them, and nothing
else. Give the Bash call a timeout of 600000 ms: the runs together stop at 540
seconds.

```bash
python3 "${CLAUDE_PLUGIN_ROOT}/scripts/test-health.py" --runs 3
```

Read its full output before saying anything.

It runs only the repo's `.claude/verify-harness`, and only while the person's
approval of that exact file holds, the same check the Stop gate makes.

- **Exit 2 means it refused and nothing ran.** The reasons are: no harness,
  an unapproved harness, or one that changed since it was approved. Relay the
  approval command it prints to the person. They run it in their own terminal.
  Never run `--trust` yourself, never edit the harness to get past this, and
  never run the harness some other way and call the result test health.
- Exit 0 means every run passed and no test was flaky or failing.
- Exit 1 means the report found a problem: a failing or timed-out run, or a
  flaky or failing test, or no run that completed at all.

Explain the result in plain words:

- **The harness as a whole**: how many runs passed. FLAKY means it passed in
  some runs and failed in others, and FAILING means it failed in every run.
- **flaky**: tests that failed in at least one run and passed in another.
  Name each one. A flaky test is worth fixing before anyone trusts a pass.
- **failing**: tests that failed in every run.
- **slow**: tests whose median time is at or above the threshold.
- **Anything reported as "not measured, because …" is unknown, not zero.**
  Say so, with the reason it gives. Never turn it into "no flaky tests" or
  "nothing slow". The usual reasons are:
  - only one run completed;
  - the harness names no test when it fails;
  - the harness prints no per-test times.

  To get them measured, the harness can print one JSON line,
  `{"pass": …, "tests": [{"test": "name", "pass": true, "seconds": 0.4}]}`.
- **order**: say whether the runs were shuffled, as reported. Shuffling
  happens only if the harness passes `BENDIT_SHUFFLE_SEED` to its test runner.
  Never say the runs were shuffled when the report says "not known to be
  shuffled".

This is not verification. It writes no `verified` stamp and records nothing,
so the Stop gate still runs the harness itself. Never tell the person the work
is verified because test-health passed.

Then suggest what is worth a look, and nothing more. Do not edit tests, the
harness or any code here unless the person asks.
