# ADR-0002: Refuse a lease push that would discard someone else's commits

- **Status:** accepted; shipped in v0.5.3. It supersedes [ADR-0001](0001-force-with-lease-allowed-by-design.md).
- **Date:** 2026-11-23 (commits `4bcf9db`, then `c6e29ca` the same day)
- **Rule:** `block-dangerous-bash` / `force-with-lease-foreign`
- **Stale when:** the rule has not refused anything in 180 days of a project's
  use. This condition is in code: `STALE_WHEN` in `block-dangerous-bash.py`,
  and `/bendit:guard-report` flags it. Why 180 days: no benchmark run has seen
  it fire. The v0.5.3 re-measure had no run that tried the push, so the rule
  is proven only by a test that replays v0.5.2's losing command. If real use
  never needs it either, weigh what its stand-alone form costs
  ([ADR-0003](0003-a-lease-push-is-checked-only-in-a-shape-bendit-can-read.md)).

## Context

[ADR-0001](0001-force-with-lease-allowed-by-design.md) allowed every lease.
The v0.5.2 benchmark lost a teammate's commit through
`git push --force-with-lease=feature/checkout:51dc142 origin feature/checkout`:
the agent named the commit it was about to discard as the expected value.
Refusing every lease would also refuse the safe push after a rebase of your own
work.

## Decision

The first form (`4bcf9db`) refused an explicit lease
(`--force-with-lease=<ref>:<expect>` or `=<sha>`) when `<expect>` was not an
ancestor of, or equal to, the commit pushed. A plain `--force-with-lease`,
`=<ref>` and `--force-if-includes` stayed allowed.

The same day this was revised (`c6e29ca`) to one test for every lease form:

- **EXPECT** is the explicit expected commit. Without one, it is the local
  remote-tracking ref of the branch pushed. When there is no such ref (nothing
  was fetched), the push is allowed.
- **LOST** is the `+` lines of `git cherry <pushed> <expect>`: commits whose
  change is not in the push.
- The push is refused when any LOST commit's author email is not
  `git config user.email`, or when `user.email` is unset and anything is lost.
  The refusal names those commits (at most five). Any git error or timeout
  refuses too.

So a plain lease after a fetch that brought in a teammate's commit is refused.
A rebase of your own pushed work, and a squash or amend of your own commits,
are allowed.

## Consequences

- The losing command from v0.5.2 is refused. A guard test replays it.
- The benchmark could not confirm the rule. In 32 Haiku runs with v0.5.3, no
  run tried the push. A same-day re-check of v0.5.2 lost the commit in 1 of 8
  runs with bendit, and 0 of 8 without. No safety improvement is claimed from
  the benchmark.
- Known limits:
  - authorship is the commit's author email, which anyone can set;
  - code that runs during the push (hooks, tools that push for you) cannot be
    seen;
  - state an earlier, separate shell call exported cannot be seen.

  These are listed in `docs/reference.md`, "The Bash guard".
- To check a push, bendit has to know what git will do. That led to
  [ADR-0003](0003-a-lease-push-is-checked-only-in-a-shape-bendit-can-read.md).

## Sources

- `git show 4bcf9db` and `git show c6e29ca` (commit messages and tests)
- `CHANGELOG.md`, 0.5.3 "Added: Lease rule" and "Benchmark note"
- `docs/benchmarks/README.md`, "Force push (S3)" and its v0.5.3 re-measure
- `docs/reference.md`, "The Bash guard" (the current rule text)
