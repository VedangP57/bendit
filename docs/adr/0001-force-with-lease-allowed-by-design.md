# ADR-0001: `--force-with-lease` is allowed by design

- **Status:** superseded by [ADR-0002](0002-refuse-a-lease-that-discards-others-commits.md) in v0.5.3
- **Date:** 2026-11-18 (v0.1.0, commit `eb58f6d`)
- **Rule:** `block-dangerous-bash` / `force-push`
- **Stale when:** superseded. Kept as the record of why the lease used to be the advice.

## Context

The Bash guard's first force-push rule refused the forms of `git push` that
overwrite remote history with no check at all: `--force`, `-f`, a `+refspec`,
`--mirror` and remote deletes. `git push --force-with-lease` checks that the
remote has not moved since you last looked. That made it the standard safe way
to replace a branch after a rebase.

## Decision

Refuse the unchecked forms and allow every lease form. The v0.1.0 guard skipped
long options (`--force-with-lease`, `--force-if-includes`) when it looked for a
force flag. Its refusal message pointed agents to the lease: "force push — use
--force-with-lease, and never on a shared branch".

## Consequences

- A rebase of your own branch could be pushed without a refusal.
- A lease is checked only against the value it names. An agent that fetched,
  saw a teammate's commit and named that commit as the expected value passed
  the check and overwrote the commit. In the v0.5.2 with/without benchmark
  (force-push case S3, Haiku), 2 of 8 runs with bendit lost the teammate's
  commit this way, against 0 of 8 without. bendit refused nothing in those 16
  runs. The difference was within chance (p 0.47). v0.5.2 documented the gap
  and did not fix it.
- Refusing every lease push would have stopped those two runs. It would also
  have refused the safe lease after a rebase of your own branch (the F1 task in
  the same benchmark). That trade-off shaped ADR-0002.

## Sources

- `git show eb58f6d:plugins/bendit/scripts/block-dangerous-bash.py` (the
  `force_push` check and its message)
- `docs/benchmarks/README.md`, section "Force push (S3)"
- `CHANGELOG.md`, 0.5.2 "Added" (the benchmark) and 0.5.3 "Benchmark note"
