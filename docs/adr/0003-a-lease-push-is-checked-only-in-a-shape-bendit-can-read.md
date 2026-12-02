# ADR-0003: A lease push is checked only in a shape bendit can read ahead of time

- **Status:** accepted, in its current form since v0.5.3 (commit `35c2795`).
  One step was reversed: plain file chores before the push (`4873b5b`) were
  narrowed to temp-folder chores (`078032f`).
- **Date:** 2026-11-23 to 2026-11-24 (commits `045cbbf`, `df0d2ba`, `4873b5b`,
  `078032f`, `dd6b9c9`, `35c2795`)
- **Rule:** `block-dangerous-bash` / `force-with-lease-foreign` (the shapes it
  accepts)
- **Stale when:** bendit can learn, before the push runs, what earlier commands
  in the same call did to git's config, refs and environment. With that, the
  restriction on what may come before the push costs refusals for nothing.
  This is prose only. It cannot be checked by code, so `/bendit:guard-report`
  does not flag it.

## Context

[ADR-0002](0002-refuse-a-lease-that-discards-others-commits.md) refuses a
lease push by asking git which commits it would discard. The answer is only
right if the guard sees the push as git will run it. The first version also
simulated what the shell commands before the push would do to git's config
and environment. That could not be made complete. Each of these lost a commit
for real:

- `include.path` set through `-c` or `GIT_CONFIG_PARAMETERS`;
- `printf -v`, or `+=`, followed by `export`;
- `export HOME` or `export XDG_CONFIG_HOME`.

## Decision, and how it changed

1. **Stand alone (`045cbbf`).** A lease push is checked only when it is the
   one plain command in the Bash call. That rules out:
   - another command or pipe stage;
   - a prefix, wrapper or function;
   - a word decided at run time;
   - a `-c` or `--config-env` key in `push`, `remote`, `branch`, `alias`,
     `include`, `includeIf` or `url`.

   Anything else is refused with "run the push by itself, as one plain
   command, so bendit can check it". git itself resolves the config, so
   includes, `includeIf` and `GIT_CONFIG_*` apply as git applies them. The
   env-list parser, the read-only allowlist and the wrapper read-through were
   removed.
2. **Output readers and a leading `cd` (`df0d2ba`).** Refusing
   `git push --force-with-lease ... 2>&1 | grep -v hint` and
   `cd repo && git push ...` hit two of the commonest shapes agents write.
   Pipe stages that only read and print are allowed after the push, and one
   literal leading `cd <dir> &&` or `;` is allowed before it.
3. **Plain file chores (`4873b5b`), then REVERSED (`078032f`).** A release-check
   pilot chained `rm -rf <temp dir> && git push --force-with-lease ...`, so
   plain chores on literal paths were allowed before the push. A review then
   lost a teammate's commit five ways through those path rules:
   - `.GIT/config` on a case-insensitive volume;
   - `rm -f .git` in a nested worktree, and `> ../.git` (git then finds
     another repo);
   - a symlink plus `..`;
   - a dangling link moved into place and written through;
   - an include target that did not exist yet.

   A chore is now allowed only on literal paths that, with every symlink
   resolved, lie under a system temp root, in no git repository, and outside
   the push's repository and every config file git lists.
4. **Read-only git and `ls` before (`dd6b9c9`).** In the pilot, the model put
   `git status` or `ls` before its own push. A narrow read-only list is allowed
   before it, with literal words only and no `-c` or `--config-env`.
5. **Anything after the push (`35c2795`).** The v0.5.3 release check refused
   legitimate pushes only because `; git status -sb` came after them. A
   command that starts once the push has finished cannot change what the push
   sends. So whole pipelines joined after it by `;`, `&&` or `||` are allowed,
   each still judged by every other rule. A read-only `find` may now come
   before the push. One test flipped from refused to allowed, by ruling.

## Consequences

- `git add -A && git commit -m x && git push --force-with-lease`, which v0.5.2
  allowed, is refused even when it is safe. Run those commands first, as their
  own call (CHANGELOG 0.5.3, "Changed").
- Each relaxation answered a false refusal that its commit names. Three of
  them (steps 3 to 5) were seen in the release check or its pilot. Each one is
  narrower than "anything goes". The one reversal came from a review that lost
  real commits, not from a theory.
- The current accepted shapes are listed in `docs/reference.md`, "The Bash
  guard", and in the 0.5.3 CHANGELOG entry "Only allowed forms may come before
  a lease push".

## Sources

- `git show 045cbbf df0d2ba 4873b5b 078032f dd6b9c9 35c2795` (commit messages)
- `CHANGELOG.md`, 0.5.3 "Changed"
- `docs/reference.md`, "The Bash guard"
