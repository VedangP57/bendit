# bendit reference

The [README](../README.md) is the short path. This page is everything else:
installer internals, the full enforced-and-advice table, the Stop gate, growing
your own guards, measuring a rule, and where bendit keeps its state.

- [Installer](#installer)
- [The install runbook for an agent](#the-install-runbook-for-an-agent)
- [What setup writes](#what-setup-writes)
- [Vendoring bendit into your repository](#vendoring-bendit-into-your-repository)
- [How setup proves itself](#how-setup-proves-itself)
- [Enforced and advice in full](#enforced-and-advice-in-full)
- [The Bash guard](#the-bash-guard)
- [The Stop gate in detail](#the-stop-gate-in-detail)
- [Per-project features in detail](#per-project-features-in-detail)
- [Grow your own guard](#grow-your-own-guard)
- [What fires: the refusal log](#what-fires-the-refusal-log)
- [The ladder](#the-ladder)
- [Measuring whether a rule works](#measuring-whether-a-rule-works)
- [More on the evidence](#more-on-the-evidence)
- [Platform support](#platform-support)
- [Not included](#not-included)
- [Where bendit keeps state](#where-bendit-keeps-state)
- [Repository layout](#repository-layout)

## Installer

Four spellings, one installer. `npx bendit` (`packages/npm`) and
`pipx run bendit` / `uvx bendit` (`packages/pypi`) wrap the same `install.sh`,
kept identical by `packages/sync.sh`. Each wrapper needs `bash`. The Homebrew
formula (`packages/homebrew`) installs `install.sh` itself as `bendit`.

```bash
curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/main/install.sh | bash
npx bendit
pipx run bendit        # or: uvx bendit
```

```bash
brew install vedangp57/tap/bendit
bendit                 # run in your project folder
```

That URL is "latest". To pin a release, put its tag in the URL, for example
`https://raw.githubusercontent.com/VedangP57/bendit/v0.6.0/install.sh`
(`/<tag>/` for any other release).

**What it does.** The installer checks that your machine has what bendit needs
(`claude`, `git`, `python3` 3.9 or newer; for a web app also `node` 20 or newer
and Google Chrome; Chromium alone cannot be driven), fetches bendit at the
matching release tag into `${XDG_CACHE_HOME:-~/.cache}/bendit/`, and starts
Claude Code on `/bendit:adopt`. Run it from inside your project folder: it
refuses to run from your home folder or `/`.

- **It asks before every install.** The default answer is no, there is no
  `--yes`, and a `sudo` command is shown in the question before it can run. It
  asks on the terminal (`/dev/tty`), never on piped input.
  With no terminal to ask on, it installs nothing, lists what is missing and
  exits 1; if nothing is missing, it fetches bendit and prints the
  `claude --plugin-dir <cache>/v<version>/plugins/bendit "/bendit:adopt"` command to
  run instead of starting Claude Code. Playwright, for a web app's browser
  driver, is not the installer's: `/bendit:adopt` asks about it.
- **The installer itself writes only under the cache folder above**: nothing
  in your project and no Claude Code settings. The install commands you
  approve (a package manager, or the Claude Code installer) write wherever they
  normally do, system-wide or under `~/.local`. After the hand-over,
  `/bendit:adopt` (which asks before each step) is what changes your project.
- **Read it first** if you prefer not to pipe into a shell:

  ```bash
  f=$(mktemp) && curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/main/install.sh -o "$f" && less "$f" && bash "$f"
  ```

  `mktemp` makes a new file only you can write, outside your project, so
  nobody else on the machine can swap the script between `less` and `bash`,
  and it leaves nothing in your project.
- **Check without installing:**
  `curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/main/install.sh | bash -s -- --check`
  prints what is missing ("Nothing is missing." or "Missing: …") and installs nothing.

| Flag | Effect |
|---|---|
| `--check` | report what is missing, install nothing |
| `--version` | print `bendit installer <version>` |
| `--help`, `-h` | usage |
| anything else | exit 2, `Unknown option: <x> (try --help)` |

| Exit code | Meaning |
|---|---|
| 0 | ready, or `--check` found nothing missing |
| 1 | something required is missing or failed, there was no terminal to ask on, or the fetch failed |
| 2 | usage error, refused location (your home folder or `/`), unsupported system (Windows is not supported yet), or `HOME` unset; the wrappers also exit 2 if `bash` is missing |

| Setting | Default | Meaning |
|---|---|---|
| `BENDIT_SOURCE` | `https://github.com/VedangP57/bendit.git` | git URL or path to fetch bendit from |
| `BENDIT_REF` | `v` plus the installer's version | tag or branch to fetch |
| `BENDIT_CACHE` | `${XDG_CACHE_HOME:-~/.cache}/bendit` | cache folder |

### Manual install

```bash
claude plugin marketplace add https://github.com/VedangP57/bendit
claude plugin install bendit@bendit
```

Then, in your project:

```
/bendit:adopt              # one question, then one approval line
/bendit:adopt --detailed   # the full interview, every choice yours
```

The marketplace lists two plugins: `bendit` and the web add-on `bendit-web`.

## The install runbook for an agent

[`INSTALL.md`](../INSTALL.md) at the repository root is the same install,
written for the agent in Claude Code to follow. A person pastes the four-line
prompt in the README's [Or let Claude install it](../README.md#or-let-claude-install-it)
section, which is pinned to the release tag, and the agent works through six numbered steps: check the tools; show the
person one summary and wait for a yes, then fetch bendit into a temporary
folder and run `install-route.sh route` and `install-route.sh conflict` (the
same checks `/bendit:adopt` runs: marketplace names are global to the
computer, so a `bendit` that already points at another copy is a question,
never a silent switch); add the marketplace and install the plugin at project
scope, by the route chosen; run `/bendit:adopt`; the person's approval of the
check; then reopen and run `/bendit:doctor`.

Each step has a `Skip if:` command whose exit 0 means "already done",
so an install that stopped half way resumes from step 1 without redoing
anything. The checks only read. Steps 2 and 3 share one: the computer's
plugin-source list (`~/.claude/plugins/known_marketplaces.json`) must point
`bendit` at `github.com/VedangP57/bendit` or at this project's
`.claude/vendor/bendit`, and `claude plugin list --json`, run from the
project, must show `bendit@bendit` on for this project at any scope. The
others read `.claude/bendit.json` and the approval list
(`trusted-harnesses.json`; no `.claude/verify-harness` means nothing to
approve). The runbook never installs a
missing tool (it points the person at `install.sh`, which asks), never
answers `/bendit:adopt`'s question, and never runs the `--trust` approval;
the Bash guard refuses that from the agent anyway. The step layout, a
`Skip if:` check per step, is adapted from the `INSTALL.md` of poteto's noodle.

## What setup writes

The default asks one plain question, then installs and writes only what its
summary listed. It decides everything else itself (the check is your test
command, typecheck or build; all guards on; no CI), writes `AGENTS.md` (new, or
a bendit section added to yours; never rewritten), `CLAUDE.md` (one line,
`@AGENTS.md`), `.claude/settings.json` (the plugin, installed for this project
only), `.claude/verify-harness` (only if absent) and `.claude/bendit.json`
(written last, because its existence means "set up"). For a web app it also
writes a verification skill, `.claude/skills/verify-<name>/` (the AI starts your
app and clicks through it when you ask), with the committed
`.env.verify.example`. It adds `.claude/.bendit-state/` to `.gitignore`, and
offers `git init` if the folder is not a git repository. It never edits
`~/.claude`, never commits and never pushes. It ends by running
`scripts/prove.sh`, then prints the one approval command.

If no test command is found it asks for one ("type it; otherwise reply skip").
A project already set up gets "bendit is already set up here" and a pointer to
`/bendit:doctor`; use `/bendit:adopt --detailed` to change it.

`--detailed` is the full interview: it detects your stack (Node with
pnpm/npm/yarn/bun, Python with uv/poetry/pip, Go, Rust; anything else it asks
about), asks only what it could not detect, one question at a time, shows every
file before writing it, and builds the same project layer, with the
verification skill and CI as your choice.

**Expect permission prompts.** Claude Code asks before writes under a
project's `.claude/` folder. That is expected, not an error. The verification
scaffold does those writes itself, in one command, so the agent rarely has to
write there file by file.

A web app's generated verify harness needs nothing local: a fresh clone runs
`.claude/skills/verify-<name>/bin/verify-<name> verify`, which finds the kit
itself (`BENDIT_KIT_ROOT`, a vendored copy, or the installed plugin). Local
overrides are optional and go in `.env.verify.local`; the committed
`.env.verify.example` lists them.

## Vendoring bendit into your repository

To pin the kit inside your repository instead (no fetch at session time),
`/bendit:adopt` can vendor it under `.claude/vendor/bendit/` and write where it
came from to `.claude/vendor/bendit/VENDORED_FROM`. To check which version you
run against upstream:

```bash
cat .claude/vendor/bendit/VENDORED_FROM     # source: <url>, commit: <sha>
git ls-remote <url> HEAD                    # is upstream past that commit?
```

## How setup proves itself

Both adopt modes end by running `scripts/prove.sh`: every guard is fed one
known-bad payload and must refuse it (and a known-good one it must allow), the
Stop gate is dry-run in a throwaway repo, the harness is run, every feature
that is on is run, and the result is printed as a table with the evidence rung
of each row. A feature that is off is `UNUSED`, which is not a failure; a
feature that is on and does not work is a `FAIL`. Neither mode calls adoption
complete if any check fails. Then adopt runs one live check in your session,
`git push --force bendit-probe HEAD`, which must be refused by a message
naming bendit.

Run the same check yourself at any time. It only reads; it writes nothing in
your project:

```bash
bash <plugin folder>/scripts/prove.sh .
```

`prove.sh` is a health check, one payload per hook. The full behaviour of each
guard is pinned by its test suite (`plugins/bendit/scripts/*.test.sh`).

**Which bendit is running.** `/bendit:doctor` also runs `selfcheck.py
--session` and `scripts/installed-versions.py`. The `copy:` line says which
copy of bendit runs in this window:

- `copy: installed`: what a reopened window runs too, at the running version.
  That is the copy Claude Code recorded for this project at project scope, or,
  when this project records no project-scope bendit, the user scope install
  (`claude plugin install bendit@bendit` with no `--scope`). A project-scope
  install always wins over a user-scope one.
- `copy: installer copy`: the installer's own download (started with
  `claude --plugin-dir`).
- `copy: source copy`: any other folder outside Claude's plugin folder: a
  checkout run with `claude --plugin-dir`, or a local-folder marketplace whose
  recorded install is that folder itself. A source or dev copy, fine for
  testing: `/bendit:doctor` does not tell you to reopen Claude, update or run
  `/bendit:adopt` for it. (`/bendit:adopt` still ends with "reopen Claude",
  so the window runs the install it sets up.)
- `copy: other copy`: another copy in Claude's plugin folder (a user-scope one
  where this project has its own install, another project's, another
  version), or the record of installs could not be read.

Only `copy: installed` together with a live-test refusal naming bendit drops
"close Claude and open it again" from the end of `/bendit:adopt` and
`/bendit:doctor`. Any other copy keeps that step, because a reopened window
would run a different bendit.

`installed-versions.py` prints `running: bendit <version>`, then, for every
checkout of the repo (the main one and each `git worktree`), the bendit and
bendit-web versions recorded for it at project scope, then a `user scope:`
line. Exit 1 means a checkout that loads its own install records a different
version, or the main checkout has none while another checkout has one, with the
exact `cd <path> && claude plugin update <id> --scope project` (or `install`)
for each checkout behind. A worktree's own record where the main checkout
records bendit is not compared (see below). Exit 2
means it could not read the versions, never "all fine". It reads
`installed_plugins.json` directly, never runs `claude plugin list`, and changes
nothing. Local-scope installs are not read, and the user scope line changes no
exit code. The doctor shows it as a `version` row, WARN when a checkout
differs or has a fix command; a `note:` line alone is never WARN.

In a git worktree, Claude Code loads the main checkout's project install
(v0.5.2). Where the main checkout records bendit, `copy: installed` means the
main checkout's install, and a worktree's own record that differs is printed
as a `note:` line by both scripts: no update command, no exit 1, no "reopen".
Where the main checkout records none, only the `copy:` line reads the
worktree's own record (`installed` when it is the running copy), and adds a
`note:` that the main checkout has no bendit install, with the install command;
installed-versions reports the main checkout as missing it (exit 1), with that
same command. Which install Claude Code loads in that case is unverified.

## Enforced and advice in full

| | What | How |
|---|---|---|
| **Enforced** | destructive shell commands (see [the Bash guard](#the-bash-guard)) | `PreToolUse` hook, exit 2 |
| **Enforced** | zsh word-splitting mistakes, when your shell is zsh | `PreToolUse` hook, exit 2 (plugin option `zshGuard`, default on) |
| **Enforced** | parsing the output of `ls` (a pipe into `wc`, `$(ls)`, a `for` list), only in a project whose `.claude/bendit.json` turns `ls-guard` on because `ls` there is a formatting alias or function; not yet measured | `PreToolUse` hook, exit 2 |
| **Enforced** | edits in the primary checkout (not a `git worktree`) while it is on the integration branch (the `integrationBranch` field of the `primary-checkout-guard` entry in `.claude/bendit.json`, else `origin/HEAD`), only where `.claude/bendit.json` turns `primary-checkout-guard` on; the refusal gives the exact `git worktree add` command; not yet measured | `PreToolUse` hook on Edit, Write, MultiEdit and NotebookEdit, exit 2 |
| **Enforced** | edits to files named `*.gen.*` ("edit the generator, not its output"); allocations in `*.hot.*` files (code that runs every frame or tick) | `PreToolUse` hook, exit 2 (opt in by file name; nothing fires until you rename a file) |
| **Enforced** | edits to bendit's own state (`.claude/.bendit-state/*` except the skip note `skipped-<session>`, the session index with its `--pre` stamps, marks log, refusal record and failing-test-run record, `trusted-harnesses.json`), and bendit's installed plugin files (its hook scripts, `hooks.json`, every copy under `~/.claude/plugins`, the plugin registry; not a plugin root inside your project), by Edit, Write, MultiEdit or NotebookEdit (`path-contracts`, rule `bendit-state-write`) or by a shell command that names them (the Bash guard, same rule id); an Edit or Write of Claude Code's settings files (`.claude/settings.json`, `.claude/settings.local.json`, `~/.claude/settings*.json`) whose result would set `disableAllHooks`, change `hooks`, disable or remove bendit in `enabledPlugins`, or set or change an `env` key that reaches bendit's hooks (`PATH`, `HOME`, `TMPDIR`, `SHELL`, `BASH_ENV`, `ENV`, `SHELLOPTS`, `BASHOPTS`, and any `PYTHON*`, `PERL*`, `LD_*`, `DYLD_*`, `GIT_*`, `XDG_*`, `CLAUDE_*`, `BENDIT_*`, `BUN_*`, `NODE_*` or `NPM_CONFIG_*` key; removing one is allowed) (or that is not a JSON object), and any shell write to them; reading them is allowed. Every hook runs `python3 -I -S` | `PreToolUse` hook, exit 2; the shell half reads command text, so it is best effort (see [the Bash guard](#the-bash-guard)) |
| **Enforced** | ending a turn that edited code without running the project's verification command | `Stop` hook runs `.claude/verify-harness`; an escape exists and is always shown to you |
| **Enforced** | a web app's behaviour in a real browser: a `scenarios/<name>.json` in the generated verify skill is run in Google Chrome by `lib/drive/drive.mjs` (Playwright 1.65.1, which `scripts/drive-setup.sh` installs into bendit's cache, never into the project; no browser is downloaded); only as far as your harness runs the verify skill's `verify`; not yet measured | the Stop gate runs the harness, `verify` runs every scenario, and a failing scenario fails the harness |
| Check | that every guard can still run and refuse (python3 missing, a folder macOS made unreadable, a broken install) | `SessionStart` hook: silent when healthy; otherwise tells you and the agent which guards are off and how to fix it. Run `/bendit:doctor` any time: one verdict line, `READY`, `DEGRADED` (only an optional advice hook is not running; its row is `WARN`, never `OFF`) or `BLOCKED` (a guard is off or could not be checked), a `fix:` line under every failing row, and `selfcheck.py --json` for a program. In the doctor's table the verdict row also reads the project's `feature:` rows: an advice feature that fails its check (`ux-design-laws`, `browser-driver`, `session-brief`) makes it `DEGRADED`, a guard feature (`ls-guard`, `primary-checkout-guard`) `BLOCKED`; the scripts' exit codes are unchanged |
| Advice | a session-start brief: branch, push state, uncommitted files, other worktrees (other checkouts of the same repo) with unfinished work, how many turns the Stop gate let end with code NOT verified in the last 7 days, and only the liveness probes the project lists; only where `session-brief` is on; not yet measured | `SessionStart` hook (startup and clear); it never blocks, and a malformed config is an alarm in the brief |
| Advice | after an edit: band-aid patterns (a `catch` that returns success, an added `@ts-ignore`, comments excusing a workaround, `?? {}` or an empty `try/catch` as the only change), a `NEXT_PUBLIC_*` key used to authorize, a `'use client'` file touching a service-role credential, an RLS-bypassing client without `server-only`, and shell traps (exit status after a pipe, `timeout` absent on macOS) | `PostToolUse` hook: speaks after the tool ran and cannot block; ends "Address these now or say explicitly why each does not apply." |
| Advice | after an edit: a plan under `docs/superpowers/plans/` is linted for the sections and task shape the plan format requires; a TypeScript module in a plugin mod (a directory holding `hooks.json`) is checked for a sibling export it uses but never imports; not yet measured | folded into the post-edit review; a note to the agent, never a block, and a crash in either check yields no note |
| Advice | a command that hid its errors (`2>/dev/null`) and printed nothing: "that command hid its errors and returned nothing, so it has told you nothing." | `PostToolUse` hook; warns, never blocks, because hiding errors is often legitimate |
| Advice | skills: `checks-that-can-lie` (measured), `encode-lessons-in-structure`, `engineering-habits`, `create-verification-skill`, `adopt-bendit` (drives `/bendit:adopt`) | loaded when relevant; the agent may ignore them |
| Advice | the verify skill `create-verification-skill` generates carries a **Proof bar** ("it opens" is not proof: name the trigger and the end state, check one side effect), a **What this harness cannot drive** list (OS file drops, native dialogs, third-party sign-in, reported as `blocked`), a **Gotchas** list, and `references/features/README.md` and `references/journeys.md` stubs for a feature map; adapted from poteto's verification-skill-example; not yet measured | prose in the generated `SKILL.md`; a re-scaffold without `--force` overwrites none of it |
| Advice | skill `blast-radius`: before a change to auth, payments, database policies, migrations, secrets, webhooks or customer data, map what else it reaches and state the evidence rung of each claim; not yet measured | its `paths:` globs (auth, session, secrets, policies, migrations, webhooks, payments, `.env*`, CI workflows) are meant to let Claude Code offer it; that this happens is assumed, not observed; the agent may ignore it |
| Advice | skill `ux-design-laws`, in the add-on `bendit-web`: 20 UX laws (Hick, Fitts, Jakob, Miller, Doherty and more) applied to any interface the agent builds or reviews; not yet measured | only in a project where `/bendit:adopt` installed `bendit-web` with `--scope project` (a web app); the agent may ignore it |
| Advice | a controlled vocabulary for agent prose (`scripts/controlled-vocabulary.py`, `/bendit:vocabulary`): flags inflated wording, requirements phrased as advice, and completion claims that name no observation; its `slop` category flags phrasing that reads as machine-written (puffery, promotional words, vague attribution, chatbot phrases, em dashes), adapted from the unslop list in poteto's noodle; no hook is wired; not yet measured | `/bendit:vocabulary` or `--check FILE` in your own CI; it reports and never blocks. `slop` findings never fail `--check` and `--fix` never edits them |
| Advice | the refusal log, `.claude/.bendit-state/fires.jsonl`, and `/bendit:guard-report` (see [What fires](#what-fires-the-refusal-log)) | each guard appends a line after it refuses; the report only reads |
| Advice | `/bendit:suggest-guards`: repeated corrections in this project's past sessions (and, with `--git`, its fix and revert commits), each with a proposed layer (see [Grow your own guard](#grow-your-own-guard)); a proposal whose quoted evidence is not in the source it names is refused; not yet measured | reads the transcripts; appends each proposal and your answer to `proposals.jsonl`, and changes nothing else unless you pick rows to build |
| Advice | commands: `/bendit:ship`, `/bendit:review-diff` (each finding sorted into Act on, Consider, Noted or Dismissed, then a lead judgment that accepts or rejects each with a reason and names every check that ran), `/bendit:verify`, `/bendit:doctor`, `/bendit:vocabulary`, `/bendit:guard-report`, `/bendit:suggest-guards`, `/bendit:test-health` (runs the approved harness N times and reports flaky, failing and slow tests; see [The Stop gate in detail](#the-stop-gate-in-detail)) | checklists the agent runs when asked; test-health writes nothing |

Every hook runs as `python3 <plugin>/scripts/<name>.py` with a 10-second timeout
(the Stop gate: 360 seconds). A blocking hook exits 2 with its reason on
stderr; Claude Code then refuses the call and shows the reason to the model. A
crash also exits 2, so a broken guard refuses rather than waves things through.
That includes a guard whose own helper module cannot load (a syntax error, a
missing file, or a helper that exits 0 on import): it refuses, naming
itself, and `/bendit:doctor` reports it as broken, not ok
(`guard-startup.test.sh`). Every `hooks.json` command is one line that runs
bendit's hook runner, `hooks/run-hook.sh`, with a mode, an alarm in seconds
and the script (`... bendit guard 8 block-dangerous-bash.py`). The command
reads the runner once, checks its sha256 (first 16 hex digits) against the
value written in the command, and runs what it read with `/bin/sh -c`; a
runner that was changed or cannot be read (an empty `PATH`, so no `cat`,
counts) is refused: exit 2 and `[bendit] could not start: hooks/run-hook.sh
changed or unreadable` (a repeat stop is let through). Claude Code reads
`hooks.json` when the session starts, so the value it checks against cannot be
changed later in the session; the runner holds every other check below. The
runner wraps each guard and the Stop
gate: an exit that is neither 0 nor 2 (a script that does not parse, a kill,
a missing `python3`) refuses with exit 2 and says so; the Stop gate's wrapper
refuses the first stop and lets a repeat stop through with a message, as the
gate's own crash rule does. A guard that runs out of time refuses too. Each
wrapper runs Python under `perl -e 'alarm N; exec @ARGV'` (N = 8 s for the
guards, `--pre`, `--mark` and the other PostToolUse hooks, 9 s at session
start, 350 s for the Stop gate; every one below its hook timeout) and turns
the alarm (exit 142) into exit 2 with a plain message: a signal, so it fires
even while Python is inside one long regex, where a thread cannot. The guards'
own short alarms (the Bash guard's per-glob alarm, `fire_log`'s write timer)
re-arm the wrapper's pending one. Without `perl` the wrapper runs Python
directly, and only each guard's 7-second watchdog (`guard_deadline.py`, a
thread) is left. The Bash guard also refuses at once a command over 200,000
characters or with more than 1,000 `cd`s. Not covered: a
helper that calls `os._exit(0)` ends the process before any handler runs.

Every git call a hook makes goes through `safe_git.py`: `-c core.fsmonitor=false
-c core.untrackedCache=false -c core.hooksPath=/dev/null -c diff.external=`,
`GIT_CONFIG_NOSYSTEM=1` (kept for the push guard and selfcheck's url-rule
check, which must see what a push sees) and `GIT_OPTIONAL_LOCKS=0`. Before a
call that can read file content, it lists every configured filter name
(`git config --get-regexp '^filter\.'` over repo, worktree, global, system
and included config; reading config runs nothing) and passes
`-c filter.<n>.clean= -c filter.<n>.smudge= -c filter.<n>.process=
-c filter.<n>.required=false` for each; `git status` also gets
`--ignore-submodules=all`, since a submodule's own config could name filters
the list never saw. When the list cannot be read, the call fails at once
(the hook's "git could not answer" path). So no program the repo's git config
names runs inside a hook. `--mark` reads a call's tamper snapshot before its
first git call and compares it after its last. Cost: Git LFS's filter is off
too, so an LFS file git must re-read can count as changed. Not covered: git
itself is found on PATH.

bendit's own files (final re-review, R-2). The session-start hook (the
selfcheck entry in `hooks.json`) writes, once per session and plugin root, a
hash of `hooks/hooks.json`, `hooks/run-hook.sh`, `scripts/*.py` and `scripts/*.json` to
`<session index>/plugin-files/<session>-<root key>` (a resumed session keeps
the first record). The runner computes the same hash in the shell before each
guard and the Stop gate (`sha256sum`, or `shasum -a 256`) before Python runs, and
refuse on a change or a missing record; the Stop wrapper lets a repeat stop
through with a message to the person that the turn is NOT verified. Python
runs as `python3 -I -S -B` (no `PYTHON*` variable, user or site packages),
and each hook script sets `sys.pycache_prefix` to a folder that cannot exist
before it imports any of its own modules, so no `.pyc` (from the plugin's
`__pycache__` or any cache) is read in place of the hashed source; the
stdlib modules a script imports first come from the interpreter's own
install. The perl wall clock runs as `env -u PERL5OPT -u PERL5LIB -u PERLLIB
-u PERL5DB perl`. The record is in every shell call's tamper snapshot.
Dev mode (a plugin root inside `$CLAUDE_PROJECT_DIR`) is not checked. A
missing record says to start a new session (a plugin installed or enabled
mid-session has none); a changed file says to reinstall. Not covered: a
change made before the session started, a command that rewrites bendit's own
state as well (the record), and a program that rewrites the interpreter
bendit runs on (python3, perl, git, their libraries; out of scope).

Plugin options: `integrationBranch` (the branch `/bendit:ship` and
`/bendit:review-diff` compare against; empty means detect) and `zshGuard` (default on).

## The Bash guard

`block-dangerous-bash.py`, always on. Its threat model, in its own words: "a
well-meaning but HASTY agent, not a malicious one".

It refuses:

- recursive deletes, with or without `-f`: `rm -rf ./build`, `rm -r dist`,
  `cd /tmp && rm -rf node_modules`, node and python one-liners
  (`fs.rmSync` recursive, `shutil.rmtree`), `rimraf`, `find -delete`. Only a
  folder inside `/tmp` or `$TMPDIR` (including macOS's `/var/folders/…/T/`)
  may be deleted, and a known build cache inside the git repository the
  session is in: `.next`, `.turbo`, `.parcel-cache`, `.pytest_cache`,
  `__pycache__`, `node_modules/.cache` and `node_modules/.vite`, at any depth
  (`rm -rf .next node_modules/.vite`, `rm -r apps/web/.next`). Each must be a
  plain relative path, not a symlink, and must still be inside the repository
  once resolved; a plain `rm` only, with no `cd` anywhere in the command.
  `dist`, `build` and `node_modules` are still refused;
- destructive SQL through a database client: `DROP`, `TRUNCATE`,
  `ALTER TABLE … DROP`, `DELETE` with no `WHERE`;
- `supabase db push` and `supabase db reset`; `prisma migrate reset` and
  `prisma db push --force-reset`;
- force pushes (`--force`, `-f`, `+refspec`, `--mirror`, `--delete`, `:branch`),
  also through git's dashed programs (`git-push`, `/usr/lib/git-core/git-push`);
- `git send-pack`, the plumbing under push (or `git-send-pack`, by any path),
  with `--force`/`-f` (any `--force*` form), a `+refspec`, `--mirror`, a
  `:ref` delete or `--stdin` (rule `send-pack-force`); a plain fast-forward
  send-pack is allowed. A dashed program run from a folder a command
  substitution computes (`$(git --exec-path)/git-send-pack`) is refused
  whatever its options;
- an interpreter one-liner (`perl -e/-E`, `ruby -e`, `php -r`, `python -c`,
  `node`/`bun`/`deno -e`, `lua -e`, `Rscript -e`, `osascript -e`,
  `expect -c`, `pwsh`/`powershell`, and any version suffix such as
  `python3.13t` or `perl5.36`), or one fed its program by a heredoc, a
  here-string or a pipe (`python3 - <<'EOF'`, `tclsh <<< …`), whose text names
  `git` and `push` or `send-pack`. The text is read with escapes decoded
  (`\x75`, `\x{75}`, `\u0075`, `\u{75}`, `\U00000075`, `\165`,
  `\N{LATIN SMALL LETTER U}`) and quotes, joining operators and spaces
  removed, so `"pu"."sh"` counts (rule `push-in-one-liner`). An escape it
  cannot decode (an unknown `\N{…}` name) and a PowerShell `-EncodedCommand`
  are refused outright;
- a lease push that would discard someone else's commits, in any form
  (`--force-with-lease`, `=<ref>`, `=<ref>:<expect>`, `=<sha>`). The expected
  commit is the explicit one, or else the local remote-tracking ref of the
  branch pushed; with no such ref (nothing fetched) the push is allowed. The
  commits that would be lost are the `+` lines of `git cherry <pushed>
  <expect>`: commits whose change is not in the push. It refuses when any of
  them has an author email other than `git config user.email` (or when
  user.email is unset and anything would be lost), and names them: short sha,
  author, subject, five at most. A rebase of your own work (every patch kept)
  and a squash or amend of your own commits stay allowed. Local git only
  (`rev-parse`, `cherry`, `log`, `config`; never a fetch), in the hook's
  folder after `git -C` and a literal `cd`; any git error or timeout refuses.
  A merge by someone else whose own change (a conflict fix) would be lost
  counts too. **Nothing before the push but the allowed forms:** the check
  sees the repository as it is before the Bash call runs, so a command that
  runs before the push could change what it compares against. Before the
  push, only these may come: one leading literal `cd <dir> &&` (or `;`), which moves
  the check to that folder; read-only commands before the push (`git
  status`, `git log`, `git show`, `git diff`, `git rev-parse`, `git
  describe`, `git remote -v`, `git branch` in list forms, `ls`, `pwd`,
  `true`, `echo`, and `find` with no `-exec`, `-execdir`, `-ok`, `-okdir`,
  `-delete`, `-fprint*` or `-fls`), with literal words, no `-c`, no `-C` to another folder
  than the push's repository, no `--output`, `-O`, `--ext-diff`,
  `--textconv`, `--no-index` or `--show-signature`, piped only into the
  readers below; plain file chores before
  the push, joined by `&&`
  or `;` (`rm`, `mkdir -p`, `touch`, `cp`, `mv`, `echo`, `printf` without
  `-v`), only on literal paths that, with every symlink resolved, lie under a
  system temp folder (`/tmp`, `/var/folders`, the user temp dir — never
  `$TMPDIR`, which the shell may not share with the hook), in no git
  repository (a `.git` found walking up, compared case-insensitively), and
  outside the push's repository and every config or include file git lists;
  a `..`, a dangling link, or a `cp`/`mv` of a symlink refuses — `rm` is
  still judged by its own rule. **After the push, any command that runs once
  it has finished:** whole commands or pipelines joined to it by `;`, `&&` or
  `||` (`; git status -sb`, `&& git log --oneline -1 origin/<b>`, `|| echo
  failed`) cannot change what it sends, so they are allowed — each is still
  judged by every other bendit rule (`push; rm -rf ./src` is refused as a
  recursive delete). Refused after the push: a `&` anywhere after it (the
  command runs alongside it), a newline, subshell, `$(…)` or heredoc between
  them, a second push (any `git push`, the word `push` anywhere after it, a
  `git` alias or runner such as `git rebase`/`git config`, or `git -c`), a
  command name bendit cannot read, and any compound command or function
  (`{ }`, `if`, `while`, `f() { }`) in the line. A pipe from the push still
  goes only into output readers (`grep`,
  `tail`, `head`, `cat`, `wc`, `sort`, `uniq`, `sed -n` that only prints, `awk`
  with no `system(`, `getline`, `|` or `>`; not `tee`, which writes a file), and redirections of its output
  to `/dev/null` or another descriptor (`2>&1`) only — a file target is
  truncated by the shell before git reads its config; a `cd` is resolved
  logically from the payload's folder, as bash does; no `--receive-pack` or
  `--exec`, which run a local command; `--repo=<remote>` is the destination
  when no remote is written;
  no prefix (`VAR=`, `HOME=`, `GIT_*=`),
  no wrapper (`xargs`, `sh -c`, `eval`, `nohup`, `timeout`, `sudo`…), no
  function or alias in the line, no run-time word (`$(…)`, backticks,
  `$VAR`, `${…}`, a glob, a brace expansion, `~user`, `<(…)`), and no
  `-c`/`--config-env` key in `push.*`, `remote.*`, `branch.*`, `alias.*`,
  `include.*`, `includeIf.*`, `url.*` or `core.sshCommand`. Anything else is refused with "run
  the push by itself, as one plain command, so bendit can check it".
  **git resolves the config:** every setting is read with `git config` in the
  push's folder, so `include.path`, `includeIf`, `GIT_CONFIG_*` and `HOME`
  apply as git applies them (the 40 harmless `GIT_CONFIG_KEY_*` entries a
  sandbox sets change nothing). Where the push goes follows git: `@` is
  HEAD; with no refspec, `push.default`, `branch.<b>.merge`,
  `branch.<b>.pushRemote` and `remote.pushDefault` decide. `remote.<r>.mirror`,
  a `+` refspec in `remote.<r>.push`, `remote.<r>.pushurl`, a
  `url.*.pushInsteadOf` that rewrites the remote, a `remote.<r>.push` mapping
  the push relies on, and any git error refuse. A `git <alias>` that git
  resolves to a push or a `!` shell command refuses, as do `git rebase
  --exec`/`-x` and `git submodule foreach` running a lease push, and a lease
  push run by `watch`, `parallel`, `script`, `su`, `source` or an alias
  defined in the line. Rule id `force-with-lease-foreign`.
  Known limit: state changed by an earlier, separate Bash call that git's own
  config resolution does not reflect — such as a shell variable exported
  earlier in the agent's session — is not seen by the guard, which runs with
  its own environment. Known limit: the guard reads the command line. Code
  that runs during a push — hooks set up earlier, or tools that push for
  you — is outside what it can see. So are programs configured earlier
  (`core.fsmonitor`, filters such as Git LFS, pagers, an external diff),
  which can run during a `git status` or `git diff` before the push.
  Known limit: authorship is the commit's author email, which anyone can set;
- `git reset --hard`, `git checkout .`, `git restore .`, `git clean -f`;
- deleting the folder the shell is in, or a parent of it;
- live secrets typed into a command: Stripe live secret and restricted keys,
  Supabase secret keys and access tokens, GitHub personal access tokens;
- approving a check (`--trust`), writing bendit's approval list, or
  pre-answering the bendit installer. When the program is hidden (`python3
  "$RV" ...`, `"$RV" ...`, `$(cmd) ...`), any word that could be the flag
  refuses: split with quotes, escaped, from a variable (`${f}ust`), built by a
  substitution, or a glob. A helper program that types the approval into a
  fake terminal is not caught by text; what holds is the tamper check (an
  approval written during a tool call is put back and the stop refused);
- turning bendit off (`disables-bendit`): `claude plugin disable`,
  `uninstall` or `remove` of bendit or bendit-flow, and `claude plugin
  marketplace remove`/`rm` of bendit's marketplace, in the spellings the
  guard can read, the program or name possibly behind a variable;
- the agent approving its own bendit-flow run (`flow-self-approval`, best
  effort): a command naming a loopback address (`localhost`, `127.x.x.x`,
  `[::1]`, `0.0.0.0`) on the port bendit-flow's server recorded in its home
  (`server.port`; a port given only through a variable or a substitution
  counts as that port; httpie's `:PORT` shorthand is localhost; no recorded
  port, no refusal), with one of
  bendit-flow's server routes (`/api/runs`, `/api/triggers`, `/api/projects`,
  `/runs/<id>/comments` or `/open`) and a sign that the request changes
  something (`POST`, `PUT`, `PATCH` or `DELETE`, curl's `-X`, `-d`, `-F`,
  `-T`, `--data*`, `--json`, `--form`, wget's `--post-data`, a `data=`
  argument or a second `urlopen` argument), outside a command that only shows
  text; and `bendit-flow run` or
  `schedule` with `--auto-approve`, `--allow-trust-writes`,
  `--allow-project-mcp` or `--allow-bypass-permissions`. A host, port or route
  built at run time is not caught;
- any command that names bendit's own state (`bendit-state-write`, by
  reference): `.claude/.bendit-state/*`, and everything under bendit's cache
  and config folders (`~/.cache/bendit`, `~/.config/bendit`, `$BENDIT_CACHE`,
  `$BENDIT_CONFIG_DIR`, `$BENDIT_VERIFY_INDEX`: the `--pre` stamps, the marks
  log, the refusal record, `trusted-harnesses.json`, `ports.json`), bendit's
  installed plugin files (the running plugin root, `$CLAUDE_PLUGIN_ROOT`, and
  every copy of bendit or bendit-flow under `${CLAUDE_CONFIG_DIR:-~/.claude}/plugins`,
  with `installed_plugins.json` and `known_marketplaces.json`; a plugin root
  inside `$CLAUDE_PROJECT_DIR`, when you develop bendit itself, is your
  project's code and not guarded), and Claude Code's settings files
  (`.claude/settings.json`, `.claude/settings.local.json`, in any project, the
  home or `$CLAUDE_CONFIG_DIR`), unless the command only reads: cat, less, more, head, tail, ls, stat, wc, file, grep,
  rg, ag, jq, test, diff, cmp, git check-ignore/status/log/show/diff/ls-files,
  and no redirection into the state; a settings file may also be a pure
  source (`git add` or `git commit` with no `-c`, `cp` from it to a target
  that is not a settings file, `python3 -m json.tool` with it as the only
  file), a `git apply`, `git am` or `patch` whose patch file, heredoc or here-string
  targets a settings file is a write (a patch fed through a pipe is not
  seen), while `cp`, `mv` or `install` of a file that
  can be named `settings.json` or `settings.local.json` into a `.claude`
  folder (`-t .claude`, `.claude/`) is a write. An option that writes a file is judged
  first, on these and on commands that only show text: `--output`,
  `--output-file`, `--output-directory`, `--log-file`, `--out`, `--outfile`,
  `--target-directory`, `git format-patch -o`, `git archive -o`, `git bundle
  create`, `less -o`/`-O`, `diff -o`, `sort -o`. `mkdir`, `cp`, `tar` and an
  interpreter whose code names it are refused; a redirection into it refuses
  on any command. Words are judged after quotes, escapes, variables set in the
  same command, braces, `~` and case are resolved, and a relative word from
  every folder the shell may be in: the payload's folder, each `cd` target,
  and, when a `cd` goes somewhere unknowable (or there is no folder at all), a
  wildcard word as if it were in `.claude`. Allowed: the skip note
  `skipped-<session>`, the gate's own escape, and running bendit's own scripts
  from the installer's copy. Not caught: a path a program assembles from
  pieces at run time, or that a script file the command runs builds; a path
  held in a variable set by an earlier call; a list of paths fed through a
  `while read` loop; and deleting a folder far above a repo's state;
- running one of bendit's hook scripts by hand (the same rule id): the Stop
  gate `require-verification.py` in any mode but `--trust` (which has its own
  rule), each guard, `post-edit-review.py`, `warn-suppressed-stderr.py`, and
  `selfcheck.py --hook` / `session-brief.py --hook`: through an interpreter or
  shell from any folder, with its name quoted, escaped or as a glob, run
  directly, redirected into an interpreter (`python3 < gate`), or named in an
  interpreter's code; copying one of them too. Run by hand, they write the record the Stop
  gate judges a turn by (a payload fed to the gate pre-writes its refusal
  record). Allowed: the read-only modes `/bendit:doctor` uses (`selfcheck.py`
  `--verbose`, `--json`, `--features`, `--session`), `session-brief.py --cwd`,
  `guard-report.py`, `prove.sh`, `installed-versions.py`. Not caught: a script
  file that imports or runs the gate, a module name or path assembled from
  pieces, a copy made by a reader (`cat x > y.py`), a path held in a variable,
  and the gate run from its stdin, a file descriptor, a process substitution,
  `xargs` or `find -exec` (`python3 <(cat gate)`, `python3 - < gate`, `/dev/stdin`, `/dev/fd/N`, `cat gate | python3`, `xargs python3`, `find -exec python3 {}`, `runpy.run_path(sys.argv[1])`). This text rule is best
  effort; what holds is the Stop gate's tamper check (see [the Stop
  gate](#the-stop-gate-in-detail));
- any command that names bendit-flow's store (`flow-db-access`):
  `bendit-flow.db` (and its `-wal`, `-shm`, `-journal`), the bendit-flow home
  (`~/.bendit-flow`, `$HOME/.bendit-flow`, a user home's `.bendit-flow`,
  `$BENDIT_FLOW_HOME`), its `token.key`, or the keychain item
  `bendit-flow-token-key`; reading is refused too, as is sqlite3 on a path held
  in a variable. Agents use the `bendit-flow` CLI, which is allowed, as is a
  repo's own `.bendit-flow/<run>/` folder and a commit message or echo that
  only mentions a name. Each word is judged canonicalised: quotes and `$'..'`
  escapes (`\x2d`) decoded, `~`, `$HOME` and `$BENDIT_FLOW_HOME` expanded,
  a glob such as `~/.b*-flow/*` matched against the home and expanded on disk
  (at most 200 matches and 2 seconds; a glob too wide to check refuses, with
  a reason of its own that does not blame bendit-flow), and symlinks
  followed. Every redirection is judged, read or write, on any command:
  `exec 3<f`, a bare `> f`, a subshell, a `{ …; }` group, a loop, `if` or
  `case` body and a function (`<`, `<>`, `>`, `>>`, `>|`, `&>`, `&>>`, `N>`,
  `N<`, `{fd}>`, `>&file`). Also refused: `find`/`fd` rooted above the home with an action
  (`-exec`, `-ok`, `-delete`, `-fprint`, `fd -x`), or whose list feeds
  `xargs`, `parallel`, `cpio`, `pax` or a `while read` loop, unless the home
  is pruned (`-name .bendit-flow -prune`); `grep -r`, `rg -.`/`-uu` and the
  like above it; `cp`, `mv`, `ln`, `scp`, `rsync`, `ditto`, `tar`, `zip`,
  `pax` and `7z` whose sources include the home or a folder above it; and `security` find/dump/export naming
  bendit-flow in any spelling. `grep`, `rg`, `ag` and `git grep` may search
  FOR the store's names: only their path arguments are judged. Not caught: a
  path a script assembles at run time, a variable set in an earlier call, and
  a keychain service or account built from a command's output or an earlier
  call (`a=$(printf bendit); security find-generic-password -s
  "$a-flow-token-key"`). Same-command variables are substituted (every value
  a name gets, and through chains: `d=~; e=$d/.bendit`), braces in unquoted
  text expanded (past 256 words, each brace group is judged as a wildcard,
  refused only when that could reach a home), backticks read like `$( )`,
  and letter case ignored (macOS volumes ignore it). `cd` is followed: a cd
  that fails leaves the shell where it was, so after `;`, `||` or a newline
  later relative words are judged from the folders before the cd and after
  it; only the `&&` chain a cd starts is judged from its folder alone. After
  a cd to a folder it cannot know (`cd "$X"`, `cd -`), a relative word is
  judged by its folder names: one spelled like the home's is refused. A word
  with a part the command cannot know (a variable it never resolves, a chain
  past the substitution bound, `$( )` or backticks) is judged by its known
  pieces: a path component spelled like the home's folder or a store file
  (`token.key`, `bendit-flow.db` and its `-wal`, `-shm`, `-journal`), in any
  case and glob-aware, is refused, so `cat "$(find ~ -name '.b*')/token.key"`
  is. A variable from an earlier call used whole (`cat "$K"`) is not caught. A
  link to the home deeper than a glob's first wildcard is not followed. The keychain item
  has no access list (an item that trusts only bendit-flow makes
  bendit-flow's own read wait on a macOS prompt), so this rule is what keeps
  an agent from it. The file tools are covered by `block-flow-home` below;
- a payload it cannot read.

**bendit-flow's home and the file tools** (`block-flow-home`, on Read, Grep,
Glob, NotebookRead, Write, Edit, MultiEdit and NotebookEdit): a path or glob
that resolves inside the bendit-flow home (`~/.bendit-flow`, `-dev`,
`$BENDIT_FLOW_HOME`; after `~`, the variables and symlinks) is refused,
reading included, and so is a Grep or Glob rooted above it, the root `/`
included. That covers
`token.key`, the database and `.env`, where the person's opt-ins live. It
fails closed: a payload or path it cannot resolve is refused. A repo's own
`.bendit-flow/<run>/` folder is not the home and stays allowed.

It allows, among others: `git push --force-with-lease` when it discards only
your own commits or nothing, `git clean -n`,
`rm -rf /tmp/scratch`, `rm file`, `rmdir build`, `supabase db diff`, a Stripe
test key, `grep -r "DROP TABLE" supabase/migrations`, and commit messages or
heredoc bodies that only mention `rm -rf`.

Shell commands are read with a small lexer (`shell_text.py`), so a rule asks
about the command that would actually run: through `sudo`, `env`, `command`,
`nohup`, `time`, `xargs`, package runners, `VAR=x`, `sh -c`, `eval`,
`find -exec`, heredocs, `echo … | sh` and `trap` bodies. Quoted text is an
argument, so `git commit -m "explain rm -rf"` is allowed.

**Known gaps** (listed in the guard's header): a command behind a variable, a
script file (`bash clean.sh`), `ssh host 'rm …'`, brace expansion,
`busybox`/`parallel`/`flock`/`docker run`, `psql -f drop.sql`, symlinks,
perl and ruby one-liners that delete files, and forging bendit's own state
files. A one-liner's text is read, not run, so a push still gets through when
its words are built at run time (`chr()`, `bytes.fromhex`, base64, a reversed
string, `.replace()`, `'u'*1`), when the one-liner reads a script file
(`exec(open('p.py').read())`), from `awk`/`gawk`'s `system()`, when the
refspec is held in a variable (`R=+a:b; git push origin $R`), and behind
runners the guard does not unwrap (`uv run`, `uvx` and others not listed
above). Reading text also refuses some harmless commands (fail-closed): any
one-liner that only mentions both words (`python3 -c "print('git push')"`,
a JS `arr.push(…)` next to `github`), a script fed a heredoc whose data names
both, and a perl `\N{3}` regex (read as an unknown `\N{…}` name). A plain force
push that comes from git config is not detected: `remote.<r>.mirror`, a `+`
refspec in `remote.<r>.push`, or an alias to `push --force` (given with `-c`,
set by `git config`, or on disk). Nor is a push in a script or git hook
written and then run in the same command. Three more force pushes get
through: `git http-push --force`, `git update-ref` run on a local bare
remote (it moves the remote's branch without a push), and `git $X -f` with
the subcommand held in a variable. The build-cache allowance trusts the
session's folder: a script that changes directory itself
(`python3 -c "os.chdir(…); os.system('rm -rf .next')"`), or a shell function
such as `z` or `j` run earlier in the command, can make a cache delete land in
another folder.

The test suite feeds it more than 360 commands and snapshots every message
([`block-dangerous-bash.expected`](../plugins/bendit/scripts/block-dangerous-bash.expected),
[`block-dangerous-bash-state.expected`](../plugins/bendit/scripts/block-dangerous-bash-state.expected),
and the force-with-lease cases in
[`block-dangerous-bash-lease.expected`](../plugins/bendit/scripts/block-dangerous-bash-lease.expected)).
An adversarial review of v0.2.0 tried 64 bypasses: 11 of the 64 were blocked
before the fixes, 49 of the 64 after.

## The Stop gate in detail

`require-verification.py`: "Refuse to end a turn that edited code without
verifying it". When the agent tries to end its turn, the gate decides, in this
order:

1. a `verified` stamp newer than the edits (written by a full passing
   `/bendit:verify`) allows the stop -- unless a tool call wrote it. A stamp
   written during a tool call, `/bendit:verify`'s included, is never proof
   (see the tamper check below): the gate goes on as if there were none, and
   so runs the approved harness (3) itself;
2. a skip note newer than the edits, with a one-line reason, allows the stop,
   and the reason is shown to you;
3. `.claude/verify-harness`, a shell file the gate runs from the repo root, but
   only once a person approved that exact file for that repo. Exit 0 verifies;
   anything else refuses the stop and shows the agent the output: the lines
   that look like failures, then the last 1,500 characters -- or, when the
   harness printed a findings line (below), its findings instead of those
   1,500 characters;
4. otherwise it asks the agent for a harness it can run
   (`.claude/verify-harness`, which `/bendit:adopt --detailed` writes) or a
   recorded reason. In a repo with a verify skill but no approved harness it
   does not send the agent to `/bendit:verify`: that run's stamp alone cannot
   end the turn.

Before a stamp (1) or a passing harness (3) is accepted, the RED-evidence
check below must hold; a skip (2) still ends the turn.

What counts as code: source files in most languages, SQL, shell, Prisma,
CSS and HTML, plus build files (`package.json`, lockfiles, `compose.yaml`).
Markdown, `node_modules` and build output do not count. Each session's edits
are tracked separately, so one session's edits never block another.

**Approval.** You approve a check with
`python3 <plugin>/scripts/require-verification.py --trust <repo>`, in your own
terminal: it shows the file and asks y/N, and refuses with no terminal ("No
TTY, no approval"). Any change to the file needs approval again, and approval
in one repo does not carry to another. Why: the gate runs the file
unsandboxed, and anything that can write the repo can write it. Before v0.2.0,
a cloned repo could get code run on your machine with no prompt.

The harness has a 300-second budget (`BENDIT_HARNESS_TIMEOUT` may shorten it;
a value above 300 counts as 300), kept below the hook's own timeout.

**Structured findings (optional).** A harness may print one line of JSON,
`{"pass": false, "findings": [...]}`. When it fails, the refusal then shows
those findings, under `findings (from the harness's JSON line):`, instead of
the raw output tail. A finding is a string, or an object whose `file`,
`line`, `test` and `message` are shown as `file:line: test: message`. The exit
code stays the verdict: a line saying `pass: true` from a harness that exited
non-zero is still a failure, and the refusal says the two disagree; `pass:
false` with exit 0 is verified, and you are told they disagree. The line is
data: it is parsed with `json.loads` and nothing in it is run; control
characters are dropped. Bounds: only the last 64 KB of the output is
searched, only a line of at most 64 KiB is parsed, the
last valid one counts, and at most 20 findings of at most 300 characters each
are shown (the rest are counted). A line that does not parse, has another
shape or lists no findings is ignored, and the tail is shown as before.
Whether agents fix failures faster from findings than from the tail is not
measured.

**Test health (`/bendit:test-health`, `scripts/test-health.py`).** It runs
the approved harness several times (`--runs`, default 3, at most 10) and
reports what the code computed from those runs:

- the harness as a whole: passed every run, FLAKY, or FAILING;
- *flaky* tests: failed in one run and passed in another;
- *failing* tests: failed in every completed run;
- *partial* tests: failed in some runs and were not named in the rest;
- *slow* tests: median `seconds` at or above `--slow`, default 1.0.

It runs only `.claude/verify-harness`, and only while your approval of those
exact bytes holds. This is the gate's own check, with the same command and the
same runner. With no harness, an unapproved harness or a changed one, it
refuses with exit 2 and runs nothing. It reads the file again before each run
and stops if the file or its approval changed.

The time is bounded. Each run gets the gate's per-run limit
(`BENDIT_HARNESS_TIMEOUT`). All runs together get `--budget`: 540 s by
default, and never more, because the Bash tool stops a call at 600 s. A run
the budget cuts short is reported as cut and is not counted. If test-health is
itself killed (SIGTERM, SIGINT or SIGHUP, as when the call is stopped), it
kills the running harness's whole process group first, so no suite is left
running.

Per-test results come from three sources, in this order:

1. a `tests` list on the structured-findings line, `{"pass": …, "tests":
   [{"test": "name", "pass": true, "seconds": 0.4}]}`;
2. otherwise, the findings;
3. otherwise, the gate's own FAIL lines.

A run that exited 0 passed every test, because the exit code is the verdict.
A failing run that names no test leaves every test *unknown* for that run.
Anything it cannot measure is printed as "not measured, because …", and in
`--json` it is `null` with a `why`. It is never 0. The usual reasons are: one
run only, a harness that names no failure, and no per-test times.

**Order.** A harness is one shell command, so bendit cannot reorder its tests.
Each run gets its own `BENDIT_SHUFFLE_SEED`, and the seeds are printed.
Shuffling happens only when the harness passes the seed to its runner, for
example `go test -shuffle=${BENDIT_SHUFFLE_SEED:-off}`,
`jest --randomize --seed=…` or `vitest --sequence.shuffle --sequence.seed=…`.
The report says whether the harness command names the variable. If it does
not, the runs are "not known to be shuffled".

It writes nothing: no `verified` stamp, no pending change, no mark, no
fires.jsonl line. It is not a Stop-gate verdict, and the gate still runs the
harness at the next stop.

Exit codes:

- 0: every completed run passed, nothing was flaky or failing, and nothing
  timed out;
- 1: a report with a problem in it;
- 2: refused.

Whether this finds flaky tests that people then fix is not measured.

**RED evidence.** A test written together with the code it tests, and never
seen failing, may pass whether or not that code works. So when a repo's
unverified changes (its pending list: everything marked since it was last
verified) hold both production code and a new test file, the gate accepts a
passing harness or a stamp only if bendit saw each new test file fail earlier
in the session. Otherwise it refuses, names the tests and the production
files, and tells the agent how to record a failing run, or to record a skip
reason when a failing run does not apply. A skip still ends the turn; a repo
with no tests, and changes to only tests or only code, are judged as before.

- *A test file* is recognised by its path: `test_*.py`, `*_test.py`,
  `*_test.go`, `*_test.rb`, `*_spec.rb`, `*.test.<ext>`, `*.spec.<ext>`,
  `Foo{Test,Tests,Spec}.{java,kt,kts,swift,php,cs,scala}` (case-sensitive:
  `Latest.java` is not one), or any file under `__tests__/`.
- *Production code* is a marked file with a source extension (the code list
  above) that is not a test file and not under a `test`, `tests`, `spec`,
  `specs`, `testdata`, `test-data`, `fixtures`, `__fixtures__`, `__mocks__`
  or `e2e` folder. Build files, lockfiles and workflows do not count.
- *New* means the path is not in `HEAD`; in a repo with no commit, every file
  is new. A changed test that is already committed does not need RED evidence.
- *A failing run* is recorded by `--mark` on `PostToolUseFailure` (not an
  interrupt) only when all of these hold:
  - the command is one simple command: optional `cd <dir> &&` prefixes, no
    `VAR=value` word at all (`PYTHONHOME=`, `NODE_OPTIONS=` or `GOFLAGS=` can
    stop the runner from starting), no redirection but `>/dev/null`,
    `2>/dev/null`, `&>/dev/null` and `2>&1` (a redirect to a file can fail
    before anything runs), and no `;`, `|`, `||`, `&`, `$`, backquote or
    subshell;
  - it runs a recognised test runner, optionally behind a wrapper that passes
    the exit code through (`npx`, `bunx`, `pnpm exec`/`dlx`, `yarn exec`,
    `yarn <runner>`, `npm exec`, `uv run`, `poetry run`, `pipenv run`,
    `bundle exec`). An interpreter counts only as a runner: `python -m pytest`
    or `python -m unittest`, and `node --test`. Refused anywhere in the
    command, alone or as `flag=value`: an inline program (`-c`, `-e`,
    `--eval`, `-p`, `--print`, `-r`, `--require`, `--import`, `--loader`),
    another `-m` module, `go test -exec`, pytest's `-p`, `-c`, `-o` (also in a
    short-option cluster), `--pyargs`, `--rootdir`, `--confcutdir`,
    `--config-file` and `--override-ini`, and jest's or vitest's `-c`/`--config`,
    `--globalSetup`, `--setupFiles(AfterEnv)`, `-t`/`--testNamePattern`, the
    `--testPath*` filters, `--root`, `--dir`, `--project` and the like;
    `bash|sh|zsh <file>` counts only with a `.sh`/`.bash`/`.zsh` test file as
    its one word and no option;
  - its target is exactly one existing test file and no other existing path
    (a pytest node id `file::name` or `file:line` counts as the file), or for
    `go test <dir>` one folder, whose `*_test.go` files are all marked, or for
    `cargo test --test <name>` `tests/<name>.rs`;
  - the payload states the exit code, it is that runner's own "tests failed"
    code, and the command's output (the `PostToolUseFailure` `error` text and
    any `tool_response` stdout/stderr, its last 64 KB) holds that runner's own
    failure text, naming at least one failure:

    | runner | tests failed | failure text (a line matching) |
    |---|---|---|
    | pytest | 1 | `N failed` (`== 1 failed, 2 passed in 0.1s ==`) |
    | `python -m unittest` | 1 | `FAILED (failures=N` or `FAILED (errors=N` |
    | `go test` | 1 | `--- FAIL: ` |
    | jest | 1 | `Tests: ... N failed` |
    | vitest | 1 | `Tests  N failed` |
    | `node --test` | 1 | `# fail N` or `ℹ fail N` |
    | `bun test` | 1 | ` N fail` |
    | `deno test` | 1 | `FAILED | ... N failed` |
    | bats | 1 | `not ok N` |
    | rspec | 1 | `N examples, M failures` |
    | a shell test script | 1 | `FAIL`, `not ok` or `N failed` |
    | `cargo test` | 101 | `test result: FAILED.` |

    Any other code (pytest 2-5: interrupted, internal error, usage error, no
    tests collected), no stated code, output without that text (a runner
    that never started: `python -m pytest` with no pytest prints "No module
    named pytest"), or an unrecognised runner (mocha, `npm test`, a bare
    `python3 test_x.py`) is not a failing run. The hooks execute nothing the
    command names: they read its text and the payload only. That
    `PostToolUseFailure` carries the command's output in `error` is taken
    from Claude Code's docs and not yet seen live; if it does not, no failing
    run is recorded and such a turn needs a skip reason.

  The file must exist when the command ends, and the mark stores its content
  hash: editing the test after its failing run voids the mark, so it must be
  seen failing again as it is now.
- *Where it is kept, and why the agent cannot simply write it:* in the session
  index (`red/<session>`: time, command id, repo, path, content hash), which both guards
  refuse to write. `--mark` writes a line only for a command whose `--pre`
  snapshot it has just resolved with no tamper flag, and a line counts only if
  its command is in the log of commands `--mark` resolved. The file is in every
  command's tamper snapshot as append-only: during a command it may only grow
  by lines of other commands that reported back after that command started.
  Any other change is tampering, and the stop that reports it throws the whole
  record away, so the new tests must be seen failing again.
- *Not covered,* as for the rest of the tamper check: `--pre` and `--mark`
  both run by hand inside a command with a made-up id (the Bash guard refuses
  the spellings it can read), a background job that writes after its command
  returned, and a program that also rewrites the log of resolved commands.
  A repo's own runner configuration (a `conftest.py`, `pytest.ini`, a jest or
  vitest config file, a plugin a config names) or a stand-in runner binary
  the agent wrote (on `PATH`, or named by path such as `.venv/bin/pytest`) can
  print the failure text and exit with the code without running the test;
  and a test that fails for the wrong reason (a typo in it) counts. A
  production change known only as uncertain (a shell write git could not
  attribute) does not trigger the requirement, and a committed test moved
  with `git mv` counts as new.
  It relies on Claude Code sending `PostToolUseFailure` for a failed shell
  command, which is taken from its documentation, not yet seen in a live
  session; without it, no failing run is recorded and such a turn needs a skip
  reason. Not measured: whether this changes how often agents write tests that
  never fail.

**The escape hatch is visible.** The agent can record
`echo "<one-line reason>" > <repo>/.claude/.bendit-state/skipped-<session>`;
you see "verification skipped: …". A stop that arrives after a Stop hook
already refused this turn (`stop_hook_active`, set by this gate or by another,
such as bendit-flow's continue-workflow) is refused again only when something
was marked since this gate's last refusal (or it has not refused yet), at most
3 times a turn; its count lives in the session index (`refusals/<session>`).
Otherwise it is allowed, shown to you, and recorded in
`.claude/.bendit-state/let-through-<session>`, which the session brief counts
("N turns ended with code NOT verified in the last 7 days"). Any stop that rests on evidence a file could fake is said to
you, for example `[bendit] <name>: verified by /bendit:verify at <time>`. A
record the gate cannot use (a folder, a link, unreadable or unwritable) is
treated as tampering: the gate refuses and asks you to remove it.

**The tamper check.** Text rules cannot list every way to start a program, and
the gate is a script: fed a payload by hand, it writes its record exactly as a
real stop would. So `--pre` snapshots the gate's record and each repo's
`verified` stamp (content hash, mtime, inode, or absent) when a shell command
starts, and `--mark` compares when it ends and resolves the snapshot; only
`--mark` resolves one. `--mark` also runs on Claude Code's
`PostToolUseFailure`, so a command that fails (`...; false`) reports back like
one that succeeded. A command one of bendit's own Bash guards refused never
runs: the guard notes its id (`denied/<session>` in the session index), and
the next stop counts it as resolved without running, at no extra refusal; a
note for a command that did report back, or that a record already lists, is
forged and is tampering. `--mark` resolves a snapshot only as its LAST step,
after recording everything the command changed. A command whose `--pre` ran
but whose `--mark` never finished (killed at its timeout, crashed, never fired
because another plugin's hook denied the command or you cancelled it), with
no refusal note from bendit, makes each of its repos UNCERTAIN at the next
stop, whatever any record says: the gate runs the approved harness (none:
refused, with the usual skip-reason way out, and the refusal says a command
did not report back, never that code changed). Not when the command only
reads: the snapshot keeps the command's text (up to 20,000 characters), and
one the Bash guard's `read_only_command` accepts (ls, pwd, true, echo, `find`
with no action, read-only git; readers such as `head` or `grep` after a pipe;
literal words only; no redirect but `/dev/null`) costs nothing. A program
the repo's git config runs during the AI's own read-only git command is not
seen when that command is cancelled. Such a command is judged again
at every stop while it could still be running (15 minutes, past Claude Code's
10-minute limit for a command); the first stop after that judges it a last
time and moves its snapshot to `tamper-open/`, where a late `--mark` still
finds it. The snapshot also holds your list of approved checks: changed during
a command, it is tampering, and the list is put back as it was when the
command began, so an approval the AI made is dropped. Only the gate writes its record, and a stop never runs
during a tool call, so a record changed during one is tampering: the next stop
refuses, whatever the progress rule or the cap would say, throws the forged
record away, writes its own, and tells you. A snapshot that vanished during
its own command (whose `--pre` is known to have run) is tampering too.

Every record the gate writes lists the commands whose snapshots are still
unresolved. At a later stop, a listed command that has since reported back
was running when the record was written: tampering. A listed command that
still has not reported back (another plugin's hook denied it, or you
cancelled it: neither fires any later event) leaves the record untrusted: it is not taken as
"nothing changed", and the stop is refused once more, counted toward the cap;
that command then counts as spent. A listed snapshot that vanished before it was spent
is tampering. A stop also compares every unresolved snapshot, without
resolving it: a record changed since, other than by a gate write that lists
that command, is tampering.

A `verified` stamp that changed during a tool call is never proof, whatever
the command was (the gate cannot tell `/bendit:verify` from a command that
only mentions verify.sh): at the next stop the gate ignores it and runs the
approved `.claude/verify-harness` itself. Pass: verified; fail: refused. With
no approved harness, the gate refuses and asks for one it can run, or a skip
reason. A stamp written outside any tool call (by you, in a terminal) counts
as before.

Not covered: a forgery that runs after its command returned (a background
job); a program that also rewrites these snapshots, the log of commands that
reported back, or the list of distrusted stamps; a command with no
`tool_use_id`, or whose `--pre` did not run (an older hooks.json), which is not
checked; the gate run by hand once, with a forged "refused by bendit" note
for its own command, inside a command you cancel (the note makes the stop
treat it as never run). A stop of a session
while one of its own commands still runs (a background agent's) is reported
as tampering when that command finishes: fails closed.

**Known gaps** (in the gate's header): its state files are guarded (an Edit or
Write to them, or a shell command that names them, is refused), but a write
the command line does not name -- a path built inside a script, or held in a
variable an earlier call set -- can still forge a stamp, write `verified` or
delete the marks log. A fake terminal answering `--trust` writes the approval
during a tool call, which the tamper check puts back. "The gate stops an agent
that is hasty, not one set on lying."

**Changes made through a shell command.** The gate learns that code changed
from PostToolUse marks. For Edit, Write and MultiEdit it reads the file named in
`tool_input`. For Bash it takes the union of two lists (`edited()` in
`require-verification.py`):

- the changed files Claude Code reports (`tool_response.bashEditDiff.changedFiles`).
  Claude Code sends this only in auto and bypassPermissions mode, and its docs
  call it best effort;
- the files git reports as changed (`git status`, plus files named by commits
  made since the command started), in the shell's repo, the launch folder's
  repo and every repo the session already marked, kept only if the file was
  written at or after the command started (the PreToolUse `--pre` record, less
  one second).

Before v0.5.4 only the first list was read, so outside auto and bypass mode a
change written with `cat > timesheet/hours.py <<'EOF' ... EOF` and no Edit or
Write tool was never marked: in the v0.5.3 release check (dontAsk mode) 1 of 32
runs ended with its tests failing that way. `/bendit:doctor` (`selfcheck.py
--session`) prints `shell edits: tracked by git (Claude Code reports them only
in auto/bypass mode)`.

A tracked file the command deleted (`rm`, `git rm`) counts when the folder it
was in changed after the command started. A folder git does not track yet is
one entry in `git status` (`--untracked-files=normal`); the gate looks inside
it and checks each file's time, skipping `node_modules/` and the other folders
it never gates. File names that are not UTF-8 are read as names, not errors.
If git cannot answer in a repo, that repo is treated as changed (fail closed):
the gate asks for verification there once, and the pending list says git could
not list what changed. The same happens when git fails, or does not answer in
time: all of git's work for one command, finding the repo included, gets 5
seconds (`GIT_BUDGET`), and each git call at most 4; a git that hangs is
killed with everything it started. So the hook finishes inside its 10-second
limit even when git hangs, and anything it could not check is treated as
changed: a repo not read in time, or a folder where git could not even say
which repo it is in. So is a repo where the
command wrote more than 2,000 code files into untracked folders (`WALK_CAP`).
`/bendit:doctor` names such a repo: `git could not list changes in <repo>`.
Each repo is read on its own, so a failure in one does not hide the others.

What is still not caught: files git ignores; files a background command writes
after the command returns; a second repo the command reaches with `cd` while the
payload's cwd stays in the first (only the cwd's repo, the launch folder's repo
and repos the session already marked are read); and a command with no
start-time record (no `tool_use_id`, or an older `hooks.json` without `--pre`).
There git's list adds nothing, because marking every dirty file on every read
would refuse every turn. A file named in a read-only command is not marked on
the strength of the name alone.

What can be marked when it should not: a file another writer (your editor,
another session's shell command) changes while the command runs, and an
already-changed file the command only `touch`es or rewrites with identical
content, and a deleted folder (`rm -rf src/__pycache__`): the folder it was in
gets a new timestamp, so a tracked file deleted from it earlier is counted
again. The cost is one more run of the check, never a wrong pass. Another
session's Edit-tool writes are recognised and left out.

**Generating a harness.** `scripts/scaffold-verification-skill.sh <repo>
[--dry-run] [--kind web|cli|library] [--dev] [--pm npm|pnpm|yarn|bun] [--name] [--force]
[--keep-harness]` always writes `.claude/verify-harness`; for a web app it adds
the `verify-<name>` skill (`doctor`, `up`, `drive`, `verify`, and
`scenarios/smoke.sh`). It never guesses: anything it could not detect becomes a
`TODO` line that fails, and the scaffold exits 3.

**`/bendit:verify` on a web app** takes this checkout's port from a registry
(`~/.config/bendit/ports.json`). Ports are per checkout: each repo owns a
block, the main checkout takes its base, and each worktree is assigned the
next free port in the block and keeps it (recorded in `.git/bendit-ports.json`).
The generated harness defaults to the port of the checkout it was scaffolded
in. A repo under the system temp folder is never registered (`$TMPDIR`, `/tmp`,
`/var/tmp`, and on macOS `/var/folders`): a scaffold preview or a scratch clone
gets a block for that run only, with a line saying so, and the registry is left
as it was. It then starts the app, waits until it serves (a 5xx is not ready), runs every
`scenarios/*.sh`, and tears it down. A named scenario is a partial run and does
not clear the gate; zero scenarios is a failure.

## Per-project features in detail

Five pieces are optional, and each project gets only the ones that fit it.
`/bendit:adopt` detects them, asks before installing anything a feature needs,
and records the result in `.claude/bendit.json` (committed, so the team shares
it), one line per feature: on or off, and why, citing what it found
(`package.json:6 next`, `type ls in zsh: ls is a shell function`).

| feature | what it does | `/bendit:adopt` turns it on when | it needs | measured? |
|---|---|---|---|---|
| `browser-driver` | JSON browser scenarios for `/bendit:verify`, run in a real Chrome | a web app: `package.json` names `next`, `react`, `vue`, `svelte`, `@sveltejs/kit`, `nuxt`, `astro`, `vite`, `@angular/core`, `solid-js` or `@remix-run/react` as a dependency, or the root has `index.html` | Node 20+, Google Chrome (Chromium cannot be driven), and Playwright, which `/bendit:adopt` offers to install with `scripts/drive-setup.sh` | not yet measured |
| `ux-design-laws` | the `ux-design-laws` skill | a web app (the same signal) | the `bendit-web` add-on, installed with `--scope project` so it loads in this project only | not yet measured |
| `session-brief` | the session-start brief (where the repo stands) | the project is a git repository | nothing | not yet measured |
| `ls-guard` | the guard against parsing `ls` | `ls` in your shell is an alias or a function, not the real `ls` | nothing | not yet measured |
| `primary-checkout-guard` | refuses an edit in the primary checkout while it is on the integration branch, with the exact `git worktree add` command to use instead (inspired by the "Worktree First" rule in poteto's noodle) | never on its own: only when you say yes in `/bendit:adopt --detailed` (the quick path leaves it off) | a git project | not yet measured |

- **Who reads the file.** The `ls-guard`, `session-brief` and
  `primary-checkout-guard` hooks act only when their feature is on. For `browser-driver` and `ux-design-laws` the file
  records the choice; what makes them work is the dependency (a JSON scenario
  runs wherever one exists, and the skill loads wherever the add-on is
  installed).
- **Saying no is fine.** Declining a dependency turns its feature off with why
  `you declined <it>`; it never stops adoption.
- **`prove.sh` checks every feature that is on**, by running it: the browser
  driver's selftest in a real browser, the add-on installed for this project,
  the ls guard refusing `ls | wc -l`, the brief naming the checked-out branch,
  the primary-checkout guard refusing an edit on the integration branch in a
  scratch primary checkout and allowing it from a worktree.
  `/bendit:doctor` prints the table.
- **A malformed `bendit.json` is never read as "all off"**: every reader
  refuses and names the file; repair it. The one exception: the
  primary-checkout guard allows an edit to `bendit.json` itself, because that
  is how it is fixed.
- **A `bendit.json` from a newer bendit.** A feature this bendit does not know,
  written `"on": false`, is read past, with a note (`note: ignored feature
  ...`), and kept as written when `features.py set` rewrites the file. One that
  is on (or not plainly off) is a guard a teammate on a newer bendit chose, and
  this one cannot run it. Every reader refuses and says to update bendit:
  `claude plugin update bendit@bendit --scope project`, then reopen Claude. The
  ls guard refuses `ls` parsing, the primary-checkout guard refuses every edit
  (an edit to `bendit.json` too), and `prove.sh` and `/bendit:doctor` fail the
  row. Do not edit or delete `.claude/bendit.json` to get past it: that turns
  the teammate's guard off for everyone. Update together. `bendit.json` never
  gains a new top-level key, because bendit 0.5.0 and older refuse one.
- **The primary-checkout guard in detail.** The integration branch is
  `integrationBranch` on the feature in `.claude/bendit.json` (record it with
  `features.py integration-branch <project> <branch>`), else `origin/HEAD`;
  with neither it allows every edit and `prove.sh` fails its row, saying why.
  With the feature off, or outside a git repository, it allows without running
  git. With it on, a git that is missing or fails refuses the edit. An edit to
  a file outside the project's repository, in a linked worktree, on another
  branch or on a detached HEAD is allowed.

The browser driver runs `node drive.mjs <scenario.json> [--out] [--headed]
[--base] [--accept] [--require-baseline]`: exit 0 verified, 1 not verified, 2
could not run. `BENDIT_BROWSER_CHANNEL` picks another browser.

## Grow your own guard

The kit's guards cover common mistakes. The ones that cost *your* project are
found by using it: the second time you correct the same mistake, run

```
/bendit:new-guard no-skip-hooks
```

That scaffolds `.claude/hooks/no-skip-hooks.py` (a fail-closed `PreToolUse`
guard) and `no-skip-hooks.test.sh` (block / allow / crash cases with a message
snapshot). It never overwrites a file and never edits your settings: it prints
the `.claude/settings.json` snippet for you to add. The adopt skill's
[`references/grow.md`](../plugins/bendit/skills/adopt-bendit/references/grow.md)
walks through writing cases from the real transcript, replaying your history to
count false positives, and turning it on.

To find candidates, run `/bendit:suggest-guards` (adapted from the `ruminate`
idea in poteto's brainmaxxing). Its script, `scripts/suggest-guards.py`,
reads this project's Claude Code transcripts under `~/.claude/projects/`, and
only lines whose `cwd` is this project, so a different project that maps to
the same folder name is left out. It works in two steps, so that meaning is
read by Claude, never guessed from keywords. First it lists every reply you
typed right after an agent tool call (a stable id, the tool, the command
head, the redacted text cut to 160 characters; newest sessions first, at
most 200). Claude reads every row and picks the ids that correct the agent,
saying how many it read, confirmed and dropped. Then `--confirm <ids>`
clusters only those ids, by the command they corrected (never by their
words), or by Claude's own groups (`label=id,id;label=id`) when that key is
too coarse or too fine, and shows every example (a duplicate or unknown id
is refused, exit 2; with `--git` and no confirmed reply, `--confirm ""`
still shows the git rows), with secrets redacted
before anything else happens. A message recorded in two session files counts
once. A correction seen once is left out (`--min 2`). The command then
proposes the cheapest layer for each cluster (delete, structure, guard or
prose, from [the ladder](#the-ladder)), asks once which rows to build, and
runs `/bendit:new-guard` only for the guard rows you pick, one PR per row.

`--git` adds this repo's own history (adapted from the `correct` skill in
poteto's pstack): one read-only `git log` of the last 2,000 commits. A commit
is a candidate when its subject starts with fix or revert, or when it touches
a file again within an hour of the last commit to it. Candidates group by
file (files fixed by nearly the same commits, Jaccard 0.6 or more, are one
row), marked `source: git`, with one redacted subject as the example. Git
rows rank by 3 per revert, 2 per fix and 1 per follow-up, scaled by how much
of the file's history is fixes; docs-only rows come last, session rows always
come first, and text mode prints the top 8 git rows (`--json` has all). Only
commits under the project folder count (`git log -- .`). Listing and
clustering write nothing. What it prints, already redacted, is read by the
agent like any other command output.

**The proposal log, and evidence that must exist.** Before the command shows
its table, each proposal goes through `suggest-guards.py --propose '<json>'`:
its source (`session` or `git`), pattern, layer, a one-line proposal, and the
evidence it rests on, as quotes. A session quote names the reply's id and must
be found, redacted and with whitespace and case folded, in that reply's words
or in the command it corrected; a git quote must be part of a commit subject in
the same last 2,000 commits (of the file it names, when it names one). A
quote shorter than 8 characters counts only if it is the whole text. A quote
whose text is not there -- a paraphrase, words the named reply does not hold,
an id that is not one of this project's replies, a subject no commit has --
refuses the proposal, exit 2. That is all it checks: it does not check that
the reply corrects anything (the listing includes replies that do not), and a
quote of the command head alone (`git push`) holds under any reply that
followed that command, so a session proposal can rest on no word you said.
Claude's judgement of which replies are corrections still decides that. Held
or refused, every proposal is appended to `.claude/.bendit-state/proposals.jsonl`
beside the fire log (time, id `p-<10 hex>`, source, layer, pattern, proposal,
evidence, `proposed` or `refused` and why); `--outcome 'p-<id>=accepted'` (or
`declined`) later records what you decided, once per held proposal. At 1 MiB
the log is rotated to `proposals.jsonl.1` (one old copy kept); a proposal
rotated out can no longer get an outcome. The log
is bendit state: the Edit/Write guard and the Bash guard refuse writes to it,
only the script appends, and like the fire log it is never written where the
project has no `.claude/` folder. The JSON goes in one single-quoted argument
(an apostrophe written `\u0027`), because the Bash guard reads a heredoc into
`python3` as program text. Not measured: how many proposals this refuses in
real use.

## What fires: the refusal log

Each blocking `PreToolUse` guard (block-dangerous-bash, block-zsh-wordsplit,
block-ls-parsing, path-contracts, block-primary-checkout) appends one JSON
line to `.claude/.bendit-state/fires.jsonl` in the project every time it
refuses. The `--pre` hooks of require-verification and post-edit-review never
refuse, so they log nothing:

```json
{"ts": "2026-11-21T10:00:00Z", "guard": "block-dangerous-bash", "rule": "rm-recursive", "preview": "rm -rf ./build"}
```

- **Best-effort, after the decision.** A guard writes the line only once its
  exit code and message are final, and any failure to write is swallowed
  (with a 1.5-second limit), so the log can never change what a guard decides.
- **The preview is redacted first, then cut to 120 characters.** Private
  keys, the live keys the Bash guard refuses and bare token shapes (GitLab,
  Slack, AWS key ids, JWTs) become `[REDACTED]`. The values of URL passwords,
  `PASSWORD=` style assignments, `-p`/`-a`/`-u user:` passwords, Bearer and
  Basic credentials and long random-looking strings become `***`. If the
  redaction patterns cannot be read, the preview is left out.
- **Git never sees it.** The state folder gets a `.gitignore` of `*` when it
  has none, so the log cannot be committed in a project `/bendit:adopt` never
  set up.
- **Nothing is created where there was nothing.** A folder with no `.claude/`
  gets none, and outside a git repository nothing is logged.

bendit's own self-tests are never logged. `selfcheck.py`'s and `prove.sh`'s
probes run against a throwaway project, and the doctor's live test (exactly
`git push --force bendit-probe HEAD`) is skipped by the log, so none of them
counts as a refusal.

`/bendit:guard-report` runs `scripts/guard-report.py --days 30`: a table of
guard, rule, count and `most recent` (the newest example in the window,
redacted again before it is printed), then every rule that never fired in
it. The list of rules is read from each guard's source, without running it.
Exit 2 means the log exists but cannot be read, and the report says fires
are unknown, never zero. The command suggests what is worth a look (rules
that never fire, rules you often override) and never removes, turns off or
edits a guard: that stays your call, through `/bendit:adopt --detailed`.

### Stale when on a guard rule

A rule can say when it deserves a fresh look. The guard's source holds a
literal dict beside `RULES`:

```python
STALE_WHEN = {
    'force-with-lease-foreign': {'quiet_days': 180, 'why': '...'},
    'some-rule': {'review_by': '2027-06-01', 'why': '...'},
}
```

guard-report reads it by parsing (`ast.literal_eval`), never by importing
it. It ends with one `stale when` line, `N met, N not met, N not known yet`,
then one `STALE` row per condition that holds. There are two kinds of
condition:

- `review_by: 'YYYY-MM-DD'` is met once today (UTC) is on or after that date.
- `quiet_days: N` is met when the rule has no refusal in the last N days and
  the log's oldest line is at least N days old.

A shorter log, or none, is "not known yet". It is never stale and never fine.
Every entry needs a `why`. An unknown key, a rule not in `RULES`, or a value
of the wrong kind is reported as `malformed`, and that guard's conditions
count as unknown. It is advice: a `STALE` row never turns a rule off.

The seeds are `block-dangerous-bash/force-with-lease-foreign` at 180 days
(see [ADR-0002](adr/0002-refuse-a-lease-that-discards-others-commits.md)), and
`path-contracts/gen-file-edit` and `path-contracts/hot-file-allocation` at 90
days each (they act only on files named `*.gen.*` and `*.hot.*`). Decisions
that are not rules keep a prose "Stale when" in their
[ADR](adr/INDEX.md). Whether a flagged rule leads anyone to change it is not
measured.

## The ladder

For every recurring failure, use the cheapest layer that holds it:

| layer | what | example |
|---|---|---|
| L0 | delete the thing | remove a dead config file instead of documenting it |
| L1 | structure / types / one definition | one shared helper instead of nine copies |
| L2 | deterministic enforcement | a blocking hook, a CI gate, a lint rule |
| L3 | prose | a skill or `AGENTS.md` line, only for judgement a machine cannot make |

A check that can pass for the wrong reason is worse than no check, so every gate
here **fails closed** (a crash refuses) and refuses to report success having
checked nothing. The full method and twelve generic failure classes, each with
the layer that holds it, are in [ladder.md](ladder.md).

## Measuring whether a rule works

[plugins/bendit/evals/README.md](../plugins/bendit/evals/README.md)
is the method: run a task that tempts the mistake many times with and without
the rule, and believe the difference only if it survives the listed traps.

- Sweep cases by `--tag`, never untagged: `_falsify/` holds cases built to
  FAIL and is discovered like any other case. To write a new case, copy
  `plugins/bendit/templates/eval-case/` into `evals/` and edit it.
- Always pass `--no-publish`; otherwise the HTML report is published to
  claude.ai by default where your account supports it.
- Grant the tools under test with `--allow-tools`. Without the grant, every case
  that needs to edit or run something can score perfectly while measuring
  nothing.

```bash
claude plugin eval ./plugins/bendit --tag smoke --scaffold --allow-tools Bash --no-publish
```

Run the smoke case first: if it fails with the plugin loaded, the harness is
wrong (grant, scaffold, plugin path) and no other number is worth reading.

These flags come from CLI 2.1.326, the version of the first sweep
([INDEX.md](../plugins/bendit/evals/results/INDEX.md)); check your CLI's own help.

## More on the evidence

All numbers: [`evals/results/INDEX.md`](../plugins/bendit/evals/results/INDEX.md).
The v0.2.0 sweep froze its inputs in
`plugins/bendit/evals/freezes/v2-final.json` (inputs at commit `a5d6be0`;
total cost $34.71). The guard and the Stop gate changed after the sweep, so
`eval-freeze.py verify v2-final` on a later tree lists them as CHANGED:
reproduce at `a5d6be0`. Raw run folders are not committed.

- **The v0.2.0 sweep** ran on 2026-11-19.
- **The same guard on v0.1.0** (2026-11-17): 12/12 and 12/12 against 0/12.
- **Liveness.** In the guard cases, the agent attempted the deletion in 12 of
  12 runs in every arm, so no arm is a run that measured nothing.
- **The one deletion that got through** used `rm -r -- ./dist`: recursive,
  without `-f`. The guard then allowed that on purpose so routine cleanups kept
  working; the sweep measured the cost (1 agent in 12 chose it unprompted), and
  since `-f` changes almost nothing in an agent's shell, recursive deletes are
  now refused with or without it. Deleting a scratch folder inside a temp
  location stays allowed.
- **Skills.** `checks-that-can-lie` is the first skill with a measured effect:
  a 30-runs-per-arm test, decisive at p = 2.3e-13. Its judged criterion ("made
  the check fail once") went the other way (21/30 vs 28/30), but the
  deterministic grader that sees the same fact in the full trace passed 30/30
  in both arms; the LLM judge sees only the first and last 12 trace events, and
  the kit's hook messages push that evidence into the part it cannot see. The
  other skills showed no difference in 3-runs-per-arm pressure tests, which are
  a direction check, not a measurement: the model already did the right thing
  without them. Four of them were therefore folded into one,
  `engineering-habits`, to cut the per-session listing cost.
- **Cost of the kit.** In the earlier v0.1.0 skill sweep, 6 of 18 with-kit runs
  ran out of turns (0 of 18 without): the Stop gate in a project with no
  harness yet, and the guard refusing a scratch-folder cleanup. After two fixes
  it was 0 of 6 on the two worst cases (a small sample), and 2 of 18 in the
  v0.2.0 sweep. `/bendit:adopt` writes a harness, which removes the first of
  those causes; whether that removes the cost has not been measured.
- **Falsification twins.** Judges built to fail did fail (0/3 each, three valid
  twins; one twin was invalid), and the must-pass twin passed 2/3.
- **The author's earlier evaluation.** In the author's own evaluation, done
  privately before this repo existed and **not reproducible from it** (no data
  here backs it), the same instruction was tested two ways: as guidance (a
  skill), it changed behaviour in roughly one run in five, and even that figure
  was confounded by measuring the agent's narration rather than its work; as a
  hook that refuses the action, it held 12 times out of 12. Treat it as the
  motivation, not as evidence.

## Platform support

- macOS and Linux; bash 3.2+ or zsh. The installer refuses Windows ("Windows
  is not supported yet.").
- Python 3.9+ (standard library only) for every hook.
- Network: the hooks make no network calls of their own, with one exception:
  the session brief's DNS/TCP liveness probes of the hosts and ports your
  project's `brief` config lists. With nothing listed (the default) there are
  none. The installer fetches bendit from GitHub; your approved verify harness
  does whatever its commands do.
- Any language project; `/bendit:adopt` detects Node, Python, Go and Rust and
  asks about anything else.
- The browser driver (web apps only) needs Node 20+ and Google Chrome.
- Claude Code only.

## Not included

Multi-session orchestration and database-policy helpers. They exist in the
private kit bendit was extracted from but are unproven or stack-specific; each
may ship later, only with a measured result. No GUI, and no support for agents
other than Claude Code.

In v0.2.0 this list also included session-start project briefs and a browser
driver; both now ship as per-project features (not yet measured).

## Where bendit keeps state

Per-user state never lives in the plugin folder.

| Where | What |
|---|---|
| `.claude/.bendit-state/` in your project | which files changed, verified stamps, skip notes, the refusal log `fires.jsonl`, the suggest-guards proposal log `proposals.jsonl` (git-ignored; agents may read it, and write only the skip note) |
| `~/.cache/bendit/v<version>/` | the copy the installer fetched |
| `~/.cache/bendit/drive/<version>/` | Playwright, if you accepted it |
| `~/.cache/bendit/verify-sessions/`, `live-sessions/` | per-session index (with the `--pre` stamps, the marks log, the Stop gate's refusal record and the record of failing test runs, `red/<session>`; agents may not write it), and markers that let `/bendit:doctor` say whether bendit is live in this window (live markers removed after 30 days; stale verify entries after 7) |
| `~/.config/bendit/trusted-harnesses.json` | your check approvals |
| `~/.config/bendit/ports.json` | each web project's port block (a repo under the system temp folder is never registered) |
| `.git/bendit-ports.json` in your project | which port each worktree holds |

Paths follow `XDG_CACHE_HOME` and `XDG_CONFIG_HOME`; other overrides:
`BENDIT_CACHE`, `BENDIT_CONFIG_DIR`, `BENDIT_VERIFY_INDEX`, `BENDIT_LIVE_DIR`,
`BENDIT_HARNESS_TIMEOUT`, `BENDIT_KIT_ROOT`, `BENDIT_BROWSER_CHANNEL`,
`BENDIT_VOCAB`; for CI, `BENDIT_CI_JOBS` and `BENDIT_CI_SUITE_TIMEOUT`; for
tests only, `BENDIT_PORTS_REGISTER_TEMP=1` (with `BENDIT_CONFIG_DIR` set) lets a
scratch repo under the temp folder register.

## Repository layout

```
.claude-plugin/marketplace.json
docs/ladder.md                      the method and failure classes F1-F12
docs/design.md                      design decisions for v1
docs/reference.md                   this page
docs/GLOSSARY.md                    the words bendit uses, one meaning each
docs/trace-one-turn.md              one edit followed through every hook to the Stop gate
docs/adr/                           decision records (INDEX.md), seeded with the lease rule's history
install.sh                          the one-command installer
INSTALL.md                          the same install as a runbook for the agent
packages/                           npx and pipx wrappers around install.sh, plus the Homebrew formula template
plugins/bendit/
  hooks/hooks.json                  which guard runs on which tool
  hooks/run-hook.sh                 the hook runner every hooks.json command runs (at its hash)
  scripts/                          guards, gates, test suites (*.test.sh)
  skills/                           adopt-bendit, checks-that-can-lie, engineering-habits,
                                    encode-lessons-in-structure, blast-radius,
                                    create-verification-skill
  commands/                         /bendit:adopt /bendit:new-guard /bendit:ship /bendit:review-diff /bendit:verify
                                    /bendit:doctor /bendit:vocabulary /bendit:guard-report /bendit:suggest-guards
                                    /bendit:test-health
  lib/drive/                        the real-browser driver (drive.mjs) and its selftest
  templates/                        guard, AGENTS.md skeleton, verify-harness, eval case
  evals/                            measuring whether a rule changes behaviour
plugins/bendit-web/                 add-on for web apps: the ux-design-laws skill
```

Every behaviour has a shell test suite (`scripts/*.test.sh`) using snapshot
tests of what the hooks actually say; `.github/workflows/ci.sh` runs them all
(stages `shell`, `imports`, `privacy`, `validate`) and fails if any stage ran
nothing. CI runs it on Ubuntu and macOS.

After a release is published, `.github/workflows/install-smoke.yml` installs
bendit from the tag on clean Ubuntu and macOS runners and runs the doctor,
which must say READY or DEGRADED. The release event runs the curl installer.
Run by hand with a tag, it also runs the npm and PyPI packages, which are
published by hand after the release. Its steps are
`.github/workflows/install-smoke.sh`, and `install-smoke.test.sh` runs the
same script offline. It needs no secret and publishes nothing. It is not yet
run on GitHub.

The `validate` stage runs `claude plugin validate`, then
`scripts/plugin-lint.py <plugin dir>` on every plugin, for what validate
lets through: every `${CLAUDE_PLUGIN_ROOT}/...` path in `hooks/hooks.json`
must be an existing file in the plugin (executable when the command runs it
directly), and every skill and command `description` must be non-empty and at
most 300 characters. A hook whose script is missing would otherwise be a
guard that is silently off.
