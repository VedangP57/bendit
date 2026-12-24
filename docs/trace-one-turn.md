# Trace one turn

This page follows one edit through every bendit hook to the end of the turn,
as the code does it today (v0.6.0). The turn has three steps. The agent edits
`src/calc.py`, adds `tests/test_calc.py`, and runs that test. Then it tries to
stop. The hook order is `plugins/bendit/hooks/hooks.json`, and every behaviour
named here is in `plugins/bendit/scripts/require-verification.py` unless
another file is named. Words in *italics* are defined in the
[glossary](GLOSSARY.md).

## 1. The Edit of `src/calc.py`

**PreToolUse (Write|Edit|MultiEdit, NotebookEdit).** Four guards run, and any
of them can refuse (exit 2):

- `path-contracts.py` refuses a write to bendit's own state first (rule
  `bendit-state-write`: the repo's `.claude/.bendit-state/*` except the skip
  note, the *session index*, and bendit's config and cache). It also refuses
  a `*.gen.*` file and an allocation in a `*.hot.*` file.
- `post-edit-review.py --pre` stashes the file's old content and never
  refuses.
- `block-primary-checkout.py` refuses only where the project turned it on and
  the checkout is the primary one on the integration branch.
- `block-flow-home.py` refuses paths inside bendit-flow's home.

Each refusal appends a line to `fires.jsonl` (`fire_log.record`).

**The edit happens.**

**PostToolUse.**

- `post-edit-review.py` may flag a known mistake in the new lines. This is
  advice: the edit already happened.
- `require-verification.py --mark` sees a `file_path`, keeps it if it is code
  (`wanted`), finds its repo, and:
  - appends `src/calc.py` to the repo's *pending list* (`pending-<session>`);
  - appends it to the *marks log* outside the repo;
  - records a claim (`claims-<session>`), so another session's shell call is
    not blamed for this write;
  - adds the repo to the session index.

A named file is marked even when it is not dirty in git. The agent's own edit
is the evidence.

## 2. The Write of `tests/test_calc.py`

It goes through the same path. The pending list now holds both files.
`tests/test_calc.py` is a *test file* by its name (`is_test_file`), and
`src/calc.py` is *production* (`is_production`).

## 3. The shell call `python3 -m pytest tests/test_calc.py`

**PreToolUse (Bash).** These run in order:

1. `block-dangerous-bash.py`: destructive commands, force pushes, secrets,
   writes to bendit's state, and bendit's hook scripts run by hand.
2. `block-zsh-wordsplit.py`.
3. `block-ls-parsing.py`.
4. `require-verification.py --pre`, which never refuses. It writes the call's
   start time (`bash-start/`) and the *tamper* snapshot (`tamper-pre/`): the
   content hash of the *refusal record*, the *red* record and each repo's
   `verified` stamp.

If a guard refuses, the call never runs, and the guard notes its id
(`denied/`). At the next Stop, that snapshot is "resolved without running".

**The command runs and fails (exit 1, pytest's "tests failed").**

**PostToolUseFailure (Bash) → `--mark`.**

- `_tamper_post` reads the snapshot (before any git call) and logs the call's
  id in the *done log*.
- The changed files are what git lists as changed since the start time, plus
  any files the engine reported. Those the call provably did not touch are
  dropped (`this_call`). They go to the pending list as above. If git could
  not answer, the repo gets the *UNCERTAIN* line. (Every hook git call runs
  with the repo's filters, fsmonitor, hooks and diff programs switched off.)
- `_tamper_compare`, after the last git call, compares the snapshot with the
  files now. If a record changed during the call, that is a tamper flag for
  the next stop. The snapshot is resolved last of all.
- *RED evidence*: the snapshot resolved cleanly, so the lines `_red_lines`
  worked out from the command are written. It is one runner command (`python -m pytest`), naming exactly one
  existing test file, with exit 1 and pytest's own "N failed" line in the
  output. So it appends a line to `red/<session>`: the time, the call id, the
  repo, `tests/test_calc.py`, and the file's hash.

`warn-suppressed-stderr.py` runs on PostToolUse only, so not here.

The agent then fixes `src/calc.py`. That is another Edit, and step 1 again.

## 4. The agent stops

**Stop → `require-verification.py` (`check`)**, under the hook's 360 s
timeout.

1. **The tamper check runs before anything is judged** (`_tamper_scan`,
   `_tamper_take`).
   - The gate compares every unresolved snapshot.
   - It checks the calls listed in the last refusal record. One that reported
     back later means the record was written during it, which is tampering.
     One that never reported back makes the record untrusted.
   - On a tamper flag, the forged record is discarded and this stop refuses
     whatever else holds.
2. **A new turn.** This is a Stop without `stop_hook_active`, so the refusal
   record is reset to 0.
3. **Which repos.** The cwd's repo, plus every repo the session index lists
   for this session. The skip note is offered under `CLAUDE_PROJECT_DIR`, the
   folder the session started in.
4. **Per repo, `_judge`**, all repos sharing one harness budget
   (`BENDIT_HARNESS_TIMEOUT`, 300 s):
   - It prunes week-old state and reads the pending list. If the list is
     empty but the marks log holds marks that nothing verified or skipped,
     someone removed the list by hand. The stop is allowed, the person is
     told, and a *let-through* is recorded.
   - **A `verified` stamp** newer than the last mark is accepted only if no
     tool call wrote it (`_stamp_untrusted`). An accepted stamp still goes
     through the RED check below.
   - **A skip note** (`skipped-<session>`) newer than the last mark clears the
     list and ends the turn with its reason shown.
   - **The declared harness**, `.claude/verify-harness`:
     - `harness_command` takes its non-comment lines;
     - `_trust_state` requires the *approval* of those exact bytes, and
       otherwise refuses and shows the file plus the approval command for the
       person;
     - `_run_harness` runs it in its own process group, killed whole on
       timeout.
     - On a pass, `_red_gap` asks whether the pending list holds production
       code plus a test file not in `HEAD` with no matching red mark (same
       call resolved in the done log, same file hash). Here the mark exists,
       so the list is cleared and the turn ends with "verified by …'s
       declared harness".
     - On a fail, the refusal shows the *structured findings* (or the FAIL
       lines and the output tail). The exit code is the verdict.
   - With no declared harness, the gate asks for a `verify-*` skill or a skip
     note.
5. **Refusing, and the second refusal.**
   - On the turn's first refusal, the gate writes the refusal record (count
     1, plus a fingerprint of the marks) and exits 2. Claude Code shows the
     agent the reason.
   - On a repeat stop, the gate refuses again only if something was marked
     since its last refusal, and at most 3 times a turn.
   - Otherwise the stop is allowed, the person is told that the code is NOT
     verified, and a let-through line is written. The session brief counts
     these.

## What did not happen

The gate never ran pytest on its own. It ran only the approved harness.
`/bendit:test-health` would run that same harness several times and write
nothing, so it cannot end a turn.

Had the failing run not been recorded, the passing harness would still have
been refused with the RED text. That text names the new test, and gives the
command to run it on its own, or the skip line. Examples are a run through a
pipe, a missing exit code, or pytest exit 4.
