# Glossary

The words bendit's code, docs and messages use, one meaning each. Where a term
names a file or a function, that is where to read the truth. Paths under
"the session index" mean
`${BENDIT_VERIFY_INDEX:-${XDG_CACHE_HOME:-~/.cache}/bendit/verify-sessions}`.
"A repo's state" means its `.claude/.bendit-state/`.

**ADR.** An architecture decision record in [docs/adr/](adr/INDEX.md): one
decision, why it was made, what it cost, and when it goes stale.

**Advice.** A hook or command that informs but cannot refuse, such as
post-edit-review, warn-suppressed-stderr, the session brief, guard-report,
suggest-guards and test-health. The opposite of *enforced*. The full list is
in [reference.md](reference.md#enforced-and-advice-in-full).

**Approval (of a harness).** A person's yes, given at a terminal through
`require-verification.py --trust <repo>`. It records the repo's realpath and
the sha256 of `.claude/verify-harness`'s exact bytes in
`trusted-harnesses.json`, in `${BENDIT_CONFIG_DIR:-~/.config/bendit}`. Any
change to the file needs a new approval. The Stop gate and test-health run
only an approved harness.

**bendit-flow.** The optional add-on that takes a task to a pull request
(`plugins/bendit-flow`). It needs bendit. Its own words are in its own docs.

**Doctor / selfcheck.** `selfcheck.py` fires a known-bad payload at each hook
and checks that it refuses or answers. `/bendit:doctor` runs it.

**Doctor tiers.** The self-check's one-line verdict:
- READY: every hook works;
- DEGRADED: only an *optional* advice hook is not working;
- BLOCKED: a guard is off or could not be checked.

The exit codes are 0, 3 and 1. `selfcheck.py --json` gives the same verdict
to a program.

**Done log.** `tamper-done/<session>` in the session index: the ids of shell
calls whose `--pre` snapshot `--mark` resolved. Part of the *tamper check*.

**Enforced.** A hook that can refuse (exit 2), as opposed to *advice*. These
are the guards and the Stop gate.

**Findings (structured).** One optional JSON line a harness prints,
`{"pass": …, "findings": […]}`. The Stop gate shows the findings instead of
the output tail. The exit code stays the verdict. See `_findings` in
`require-verification.py`.

**Fire / refusal log.** Each time a guard refuses, it appends one line to the
repo's `fires.jsonl` (`fire_log.record`). `/bendit:guard-report` counts the
lines. bendit's own self-tests are never written to it.

**Flaky / failing / partial / slow.** test-health's categories, computed over
completed runs:
- flaky: failed in at least one run and passed in another;
- failing: failed in every run;
- partial: failed in some runs and was unknown in the rest;
- slow: the median `seconds` is at or above the threshold.

**Guard.** A PreToolUse hook that can refuse a tool call: `block-dangerous-bash`,
`block-zsh-wordsplit`, `block-ls-parsing`, `path-contracts`,
`block-primary-checkout` and `block-flow-home`. Each declares its rule ids in
`RULES`.

**Harness.** What proves a change works. It is either *declared*, the command
in `.claude/verify-harness` (comment lines ignored, see `harness_command`), or
an app harness, a `.claude/skills/verify-*` skill that `/bendit:verify` drives.

**Let-through.** A stop the gate allowed although code was unverified. This
happens after three refusals in a turn, when nothing changed since the last
refusal, or when the pending list was removed by hand. Each one is a line in
the repo's `let-through-<session>`, and the session brief counts them.

**Mark / `--mark`.** The PostToolUse and PostToolUseFailure hook
`require-verification.py --mark`. For an Edit or Write, it records the named
file. For a shell call, it records what git and the engine say changed since
`--pre`. Marks go to the *pending list* and the *marks log*. For a shell call,
`--mark` also resolves the *tamper* snapshot and may record a *RED* failing
run.

**Marks log.** `marks/<session>-<repo key>` in the session index: a second
copy of what was marked, outside the repo. It lets the gate notice a pending
list that was deleted by hand.

**Pending list.** The repo's `pending-<session>`: the code files marked since
the repo was last verified, one path per line. It is the Stop gate's to-do
list.

**`--pre` / stamp.** The PreToolUse(Bash) hook `require-verification.py --pre`.
It writes the call's start time (`bash-start/`) and the *tamper* snapshot
(`tamper-pre/`). It never refuses.

**Progress-aware refusal.** On a repeat stop (`stop_hook_active`), the gate
refuses again only when something was marked since its last refusal this turn,
at most `REFUSAL_CAP` (3) times. Otherwise it lets the stop through and says
so.

**Proposal log.** The repo's `proposals.jsonl`: every guard proposal
`suggest-guards.py --propose` checked, with the outcome, and later the
person's answer.

**RED evidence.** For a turn that changed production code and added a new
test file, the gate needs a recorded failing run of that test file before it
accepts a pass. Failing runs are kept in `red/<session>` in the session index.
See [reference.md](reference.md#the-stop-gate-in-detail).

**Refusal record.** `refusals/<session>` in the session index: how many times
the gate refused this turn, and a fingerprint of what was marked then.

**Rule (rule id).** One named reason a guard refuses, such as `rm-recursive`
or `force-with-lease-foreign`. It is logged with every refusal and listed in
the guard's `RULES`.

**Session brief.** `session-brief.py --hook` at session start: a short account
of this repo's open state, including the unverified-turn count.

**Session index.** bendit's per-machine state outside every repo. It holds
the stamps, snapshots, marks log, refusal record, done log and red record.
path-contracts and the Bash guard refuse writes to it (rule
`bendit-state-write`).

**Skip note.** The repo's `skipped-<session>`, a one-line reason. The gate
accepts it in place of verification, so a turn can always end. It is the one
state file an agent may write.

**Stale when.** The condition under which a decision or a rule deserves a
fresh look. In an ADR it is prose. On a guard rule it is a literal
`STALE_WHEN` entry (`review_by` or `quiet_days`), and `/bendit:guard-report`
flags it when it holds. It is advice, never a reason to remove anything.

**Stop gate.** `require-verification.py` on Stop. When code changed and
nothing verified it, it refuses to let the turn end: it runs the approved
harness, accepts a trusted `verified` stamp, or takes a skip note.

**Tamper check.** The structural check that the gate's own records (the
refusal record, the `verified` stamp, the red record) did not change during a
shell call. `--pre` snapshots them, `--mark` compares them, and a change
makes the next stop refuse.

**Test health.** `/bendit:test-health`: it runs the approved harness N times
and reports *flaky*, *failing* and *slow* tests. It writes nothing and is not
a verification.

**UNCERTAIN.** The pending-list entry meaning "a shell command ran here and git
could not list what it changed". The gate then asks for verification once.

**`verified` stamp.** The repo's `verified`, written by `/bendit:verify` after
a full pass. A stamp written during a tool call is never taken as proof; the
gate runs the harness itself.
