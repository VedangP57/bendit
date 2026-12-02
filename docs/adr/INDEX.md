# Architecture decision records

Each record is one decision about bendit: why it was made, what it cost, and
when to look at it again. A record is written from what the repository shows,
meaning commits, the CHANGELOG, the benchmarks and the reference. Every claim
names its source.

| ADR | Decision | Status | Stale when |
|---|---|---|---|
| [0001](0001-force-with-lease-allowed-by-design.md) | `--force-with-lease` is allowed by design | superseded by 0002 (v0.5.3) | superseded |
| [0002](0002-refuse-a-lease-that-discards-others-commits.md) | Refuse a lease push that would discard someone else's commits | accepted (v0.5.3) | no refusal in 180 days (in code; guard-report flags it) |
| [0003](0003-a-lease-push-is-checked-only-in-a-shape-bendit-can-read.md) | A lease push is checked only in a shape bendit can read ahead of time | accepted (v0.5.3); one step reversed | bendit can see what earlier commands did to git before the push (prose only) |

## Writing one

Name it `NNNN-short-title.md`, with the next free number. Add a row above,
then fill in this outline:

```markdown
# ADR-NNNN: <the decision, as a sentence>

- **Status:** proposed | accepted | superseded by ADR-MMMM | reversed by <commit>
- **Date:** YYYY-MM-DD (commits, release)
- **Rule:** <guard> / <rule id>, when the decision is a rule
- **Stale when:** the condition under which this decision should be looked at
  again

## Context
## Decision
## Consequences
## Sources
```

A decision is never edited to say something new. A new record supersedes it,
and the old one's status says which record replaced it.

## "Stale when"

Every record says when it stops being worth trusting without a fresh look.
Where a guard rule carries the decision, the condition can also live in code.
The guard's source then holds a literal `STALE_WHEN` dict beside `RULES`, and
`/bendit:guard-report` flags each condition that holds. The format is
described in [docs/reference.md](../reference.md#stale-when-on-a-guard-rule).
A condition that code cannot check, such as "bendit can see X", stays in the
record as prose. guard-report never claims to check it.
