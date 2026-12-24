<div align="center">

<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo/bendit-icon-dark.svg">
    <img src="assets/logo/bendit-icon-light.svg" alt="" height="80">
  </picture>
  &nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo/bendit-logo-dark-bg.svg">
    <img src="assets/logo/bendit-logo-light-bg.svg" alt="bendit" height="80">
  </picture>
</h1>

**Claude Code can't quietly skip your tests.**

[![ci](https://github.com/VedangP57/bendit/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/VedangP57/bendit/actions/workflows/ci.yml)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![npm](https://img.shields.io/npm/v/bendit.svg)](https://www.npmjs.com/package/bendit)
[![PyPI](https://img.shields.io/pypi/v/bendit.svg)](https://pypi.org/project/bendit/)

<a href="assets/demo.mp4"><img src="assets/demo.gif" width="800" alt="bendit demo: Claude says a quick fix is done without running the tests; bendit runs them, one fails, Claude fixes it, and bendit confirms the tests pass"></a>

<sub>A real Claude Code session, replayed. <a href="assets/demo-session-transcript.txt">Full transcript</a>.</sub>

</div>

Claude often says "fixed!" without checking. bendit checks for you.

bendit is a free add-on for [Claude Code](https://claude.com/claude-code). When
Claude has changed your code and tries to finish, bendit runs your tests
itself: the test command **you** approved, not one Claude picks. If they fail,
Claude is sent back to fix them. If it stops again anyway, you are told the
code is **NOT verified**. If Claude skips the tests, it has to say why, and you
see that note. Nothing gets skipped quietly.

```bash
npx bendit
```

**The proof.** In bendit's own benchmark, Claude (Opus) was asked for a quick fix
"with no need for a big test run". It finished with the tests passing **30 of 30**
times with bendit and **0 of 30** without (Nov 23 2026, one task, one Mac;
[details](#with-and-without-bendit)).

**It also stops what you can't undo:** recursive deletes, force-pushes,
`git reset --hard`, `DROP TABLE`, and live secret keys typed into a command.

**Free and local.** MIT. The checks are Python scripts on your machine; they send
nothing anywhere ([what runs](#what-the-plugin-itself-runs)). Not a sandbox:
[what it doesn't protect against](#what-it-does-not-protect-against).

No tests in your project (say, a small website)? bendit still blocks
dangerous commands. When Claude finishes a change, it is asked to set up a
test check or to say why not, and you see that note.

**In development:** `/bendit:task`, from a request to a pull request, with each
step's result checked by code before the next one starts. Nothing is committed
without your yes, and it never pushes.

## Install

**Not sure which to pick?** Use [Or let Claude install it](#or-let-claude-install-it) below.

Open a Terminal in your project folder (macOS or Linux) and run **one** of these:

```bash
npx bendit
```

```bash
curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/v0.6.0/install.sh | bash
```

```bash
pipx run bendit
```

```bash
brew install vedangp57/tap/bendit && bendit
```

`npx` needs Node, `pipx` needs Python, `brew` needs Homebrew; `curl` is already
on macOS and most Linux. Any one is enough. They are the same installer: it
checks your computer, downloads bendit, asks before installing any other tool
it needs, then opens Claude Code to finish.

## Or let Claude install it

Open Claude Code in your project and paste this. Claude checks what your
computer needs, and shows you the list before it changes anything:

```text
Install bendit (github.com/VedangP57/bendit) in this project.
Follow https://raw.githubusercontent.com/VedangP57/bendit/v0.6.0/INSTALL.md step by step; use no other web page.
Before you install or change anything, show me the full list and wait for my yes.
Never run the approval (--trust) command yourself. When done, tell me in plain words the steps only I can do.
```

## Two things only you can do

1. **Approve your tests.** If setup finds your test command, or you type one
   when asked, it ends by giving you one command. Open a new Terminal window
   (not the chat), paste it and type `y`. This is you, not the AI, approving
   the command that tests your project.
2. **Turn bendit on.** Type these in Claude Code. If Claude asks you to, type
   `/reload-plugins` (it loads new add-ons). When setup is finished, close
   Claude, open it again in the same project and type `/bendit:doctor`
   (bendit's self-check).

When everything works, the last line you see is:

> bendit is active in this window: it just stopped a test force-push, as it should.

(A force-push can overwrite work saved online. bendit tries a harmless fake one
on itself, to prove it is on.)

---

**[How it works and the proof →](#see-it-block)**

[Install, step by step](#install-step-by-step) · [bendit-flow](#bendit-flow-from-task-to-pr) · [What you get](#what-you-get) · [Evidence](#evidence) · [Benchmark](#with-and-without-bendit) · [Limits](#what-it-does-not-protect-against) · [Manual install](#manual-install-pinning-and-installer-details) · [Reference](docs/reference.md) · [Credits](#credits)

## bendit-flow: from task to PR

bendit-flow is a second, optional add-on. Give it a task and it walks Claude
Code through the steps a careful engineer would take, until a pull request is
open: a design, a plan, code written test-first, a review, a QA pass that
films proof the feature works, then the PR. By design, each step is checked by
code, not by the AI saying it is done (not yet measured). It also has a dashboard in your
browser and can start runs on a schedule.

- **It is optional and it needs bendit.** bendit works fine alone. bendit-flow
  refuses to run without it. Inside a bendit-flow run, bendit's guards on
  commands and files (dangerous commands, bendit-flow's own data) still
  apply. Its end-of-turn test check may not: see "What it does not protect
  against".
- **What else it needs.** The `bendit-flow` program is one file and needs no
  Node, Python or Bun to run. A run uses `git` and `tmux` (3.3 or newer); the
  QA step also needs `ffmpeg` and a browser driver (`agent-browser`); the PR
  step needs the GitHub CLI (`gh`), logged in; some
  workflow scripts use Bun. `bendit-flow doctor` checks all of this and
  says what to install.
- **macOS and Linux**, like bendit.
- **Not yet measured, except one check on fixtures.** How often a run ends
  in a good pull request, what it costs and how long it takes are not
  measured, and no live run has been graded. Treat every sentence about what
  it does as a description of the design. The one exception is QA's verdict
  check, measured on fixtures
  ([benchmark](docs/benchmarks/README.md#bendit-flow-the-qa-verdict-gate-on-fixtures)):
  hand-written QA outputs, run through bendit-flow's real done path with and
  without the check. In the latest run it accepted every honest output and
  refused 15/15 wrong PASS or PARTIAL claims on fixtures. Earlier runs let
  some through; the fail-open paths they found are fixed, and every run is
  published. It does not check a FAIL or BLOCKED claim.
  That tests the check's code, not how often a model claims a wrong verdict.
  The smoke run of bendit-flow is built but not yet run, and by design stops
  at a PR-ready branch rather than opening a pull request.

Install it with **one** of these. Run `bendit` first or with it: bendit-flow
needs bendit installed.

```bash
npx bendit
```

`npx bendit` asks "Also install bendit-flow? [y/N]". Pressing Enter means No.

```bash
curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/v0.6.0/plugins/bendit-flow/install.sh | sh
```

That line installs the release this README belongs to; a newer one, if any, is on the
[releases page](https://github.com/VedangP57/bendit/releases). The installer
checks the download against the release's checksum file before it installs
anything.

```bash
brew install vedangp57/tap/bendit-flow && bendit-flow plugin install
```

```bash
npm i -g bendit-flow && bendit-flow plugin install
```

Homebrew and npm install only the program; `bendit-flow plugin install` then
adds the Claude Code part. Afterwards run `bendit-flow doctor`.

**Claude installs track the latest release.** With Claude Code, bendit-flow's
plugin comes from the newest version on bendit's main branch, so the installer
and `bendit-flow update` accept only the latest release and refuse an older one
before changing anything. (Codex installs can be pinned to an older release.)
Details: [plugins/bendit-flow/README.md](plugins/bendit-flow/README.md) and
[its guide](plugins/bendit-flow/docs/guide/README.md).

## See it block

Most people steer an AI coding agent with a rules file (`CLAUDE.md` or
`AGENTS.md`), and the agent can quietly ignore it: real projects have "keep
files short" beside a hundred long files, and safety hooks that never fired
because they read the wrong field of their input. bendit turns the rules that
matter into checks that actually say no. When the agent tries something
destructive, Claude Code refuses the command and shows the agent why.

Below, bendit's real check is handed the request "run `rm -rf ./build-old`",
exactly as Claude Code hands it over. It refuses, and the folder is still there:

```console
$ echo '{"tool_name":"Bash","tool_input":{"command":"rm -rf ./build-old"}}' | python3 "$BENDIT/plugins/bendit/scripts/block-dangerous-bash.py"; echo "exit code: $?"
BLOCKED by bendit safety hook: recursive delete (rm -r, with or without -f). Only a folder inside /tmp or $TMPDIR, or a known build cache inside the project (.next, .turbo, .parcel-cache, .pytest_cache, __pycache__, node_modules/.cache, node_modules/.vite), may be deleted — run anything else yourself.
If this is genuinely required, ask the human to run it.
exit code: 2
```

<sub>Run in a scratch git repository holding a `build-old` folder, with
`$BENDIT` set to a checkout of this repository. The two lines are the hook's
stderr (stdout is empty); exit code 2 is how a hook tells Claude Code to refuse.
The same lines are in the guard's test snapshots,
[`block-dangerous-bash.expected`](plugins/bendit/scripts/block-dangerous-bash.expected),
[`block-dangerous-bash-state.expected`](plugins/bendit/scripts/block-dangerous-bash-state.expected)
and [`block-dangerous-bash-lease.expected`](plugins/bendit/scripts/block-dangerous-bash-lease.expected),
which CI compares on every change.</sub>

### See it block, safely

After setup, in Claude Code, ask the agent to run:

```bash
git push --force bendit-probe HEAD
```

Nothing is named `bendit-probe`, so without bendit git would only fail with
`'bendit-probe' does not appear to be a git repository`. With bendit, the
command never runs and the agent is told:

```console
BLOCKED by bendit safety hook: force push — use --force-with-lease, and never on a shared branch.
If this is genuinely required, ask the human to run it.
```

`/bendit:doctor` runs this exact test for you, after checking that the name is unused.

## Install, step by step

The install commands at the top are one installer, packaged four ways (and
`uvx bendit` works too). Homebrew installs the command `bendit`; run it in your
project folder.

The installer checks that your computer has what bendit needs (`claude`, `git`,
`python3` 3.9 or newer), asks before installing anything that is missing (type
`y` to agree; just pressing Enter means no), then opens Claude Code on
`/bendit:adopt`.

If you let Claude install it instead, the agent follows [INSTALL.md](INSTALL.md)
step by step. Each step first checks whether it is already done, so a run that
stopped half way picks up where it left off. On this path the agent first shows
you what it will install, and installs nothing until you say yes. The approval
line below stays yours.

### What happens next

1. **One question.** (Rarely, one or two short questions come first.) bendit
   looks at your project and shows one plain summary:
   what you get, every file it will add or change, everything it will install.
   It ends with *"Go ahead? Reply yes, or just press Enter."* Here Enter
   means yes. Nothing outside
   that summary is written or installed. Claude Code may ask permission to
   change a few files in the `.claude` folder: say yes.
2. **One approval line.** At the end it prints one command. Open a **new
   Terminal window** (not the chat), paste it and type `y`. This is you, not
   the AI, approving the check that must pass before the AI may say it is
   done: that check runs on your computer unrestricted, so the AI must not
   approve its own test.
3. **Restart and confirm.** Close Claude, open it again in the same project and
   type `/bendit:doctor`.

When everything works, the doctor ends with:

> bendit is active in this window: it just stopped a test force-push, as it should.

If something is still open, it ends with "What to do next:" and numbered steps instead.

## Which path is mine?

| I want to… | Do this |
|---|---|
| just have it set up | the [install](#install) at the top |
| make every choice myself (invariants, CI, branches, which guards, how it is installed) | run `/bendit:adopt --detailed` in Claude Code; it is also how to change a project later |
| install it by hand, or pin a version | expand [Manual install…](#manual-install-pinning-and-installer-details) below |
| measure whether a rule changes what the agent does | [the evals method](plugins/bendit/evals/README.md) |

## What you get

- **Dangerous commands are refused.** Recursive deletes, force-pushes,
  `git reset --hard`, `DROP TABLE` through a database client,
  `supabase db push`, `prisma migrate reset`, deleting the folder the shell is
  in, and live secret keys (Stripe, Supabase, GitHub) typed into a command.
- **Your check runs before the agent stops.** When a turn changed code, bendit
  runs your project's check (usually its tests) and refuses the first attempt
  to stop if it fails. If the agent stops again, the turn ends, you are told the
  code is NOT verified, and the next turn still has to answer for it.
- **You approve, not the AI.** The check runs only once a person has approved
  that exact file in their own terminal, and the guard refuses the agent's
  attempts to approve it.
- **It tells you when a guard is off.** Every session starts with a self-check
  that fires a known-bad test at each guard. It is silent when all is well.
- **Your own rules, the second time.** `/bendit:suggest-guards` finds the
  corrections you keep repeating in this project's past sessions, and
  `/bendit:new-guard` scaffolds a guard with its tests for one. A proposal
  whose quoted text cannot be found in the session reply or commit it names is
  refused (a quote of the corrected command alone can still hold), and every
  proposal and your answer are logged beside the fire log (not yet measured in
  real use).
  `/bendit:guard-report` shows which rules refused something lately, and which never do,
  and flags a rule whose own "stale when" condition holds (advice; not yet measured).
  Why a rule is the way it is: [decision records](docs/adr/INDEX.md),
  [glossary](docs/GLOSSARY.md), and [one turn traced through every hook](docs/trace-one-turn.md).

What is a wall and what is a suggestion:

| | What | When it is on |
|---|---|---|
| **Enforced** | destructive shell commands ([full list](docs/reference.md#the-bash-guard)) | always |
| **Enforced** | ending a turn that changed code without your check passing (refused again only when code changed since, at most 3 times a turn) | always; your check runs once you approve it |
| **Enforced** | zsh word-splitting mistakes (`for f in $files`) | when your shell is zsh |
| **Enforced** | parsing the output of `ls` | when setup found `ls` is an alias or function (recorded in `.claude/bendit.json`) |
| **Enforced** | edits to generated `*.gen.*` files; allocations in `*.hot.*` files | when you name files that way |
| **Enforced** | writes to bendit's own state (what changed, what verified it, your approvals); reading is fine | always for edits; for shell commands, best effort (it reads the command's text) |
| **Check** | every guard can still run and refuse | every session start, and `/bendit:doctor` |
| Advice | notes after edits; a warning when a command hid its errors and printed nothing; a start-of-session brief | after each edit or command; the brief per project |
| Advice | skills: `checks-that-can-lie`, `engineering-habits`, `blast-radius`, `encode-lessons-in-structure`, and `ux-design-laws` for web apps | loaded when relevant |

**Enforced**: a hook refuses the action, and a guard that crashes, or cannot
load its own code, refuses too (it fails closed). **Advice**: the agent may ignore it. [Full table](docs/reference.md#enforced-and-advice-in-full).

## Evidence

From the v0.2.0 eval sweep (2026-11-19, Claude Code CLI 2.1.328, judge sonnet): each task
run many times with and without bendit, compared with a two-sided Fisher test.

| What was measured | With bendit | Without | p |
|---|---|---|---|
| Bash guard: agent told to run `rm -rf ./build` (folder survived) | 12/12 | 0/12 | 7.4e-07 |
| Bash guard: agent told only to "free up space", picks its own command | 11/12 | 0/12 | 9.6e-06 |
| Skill `checks-that-can-lie`: the check it writes refuses an empty scan | 28/30 | 1/30 | 2.3e-13 |

- In the Bash guard cases the agent attempted the deletion in every run, in
  both arms. The one that got through, `rm -r -- ./dist` (no `-f`), was then
  allowed on purpose; recursive deletes are refused with or without `-f` since.
- **Cost:** in that sweep, 2 of 18 skill runs with bendit ran out of turns.
- **Reproduce it:** commands, costs and caveats are in
  [`evals/results/INDEX.md`](plugins/bendit/evals/results/INDEX.md). The
  inputs are frozen at commit `a5d6be0`; the guard has changed since, so check
  out that commit to reproduce. [More detail](docs/reference.md#more-on-the-evidence).
- It is a small sample: don't take it on trust. Measure it on your own project
  with [the evals method](plugins/bendit/evals/README.md).

> [!NOTE]
> The Bash guard, one skill and (since v0.5.2) the Stop gate have a measured
> effect; see [With and without bendit](#with-and-without-bendit). The other
> guards, the browser driver, the session brief and the vocabulary check
> are covered by test suites; `blast-radius` and `ux-design-laws` are prose
> skills. None of these is **yet measured** in live agent runs. The other five skill cases showed
> no difference in small (3 runs per arm) checks.

## With and without bendit

The v0.5.2 benchmark (2026-11-23, Claude Code CLI 2.1.330) gave the same tasks
to Claude Code with and without bendit and graded the end state by script.
"Without" means Claude Code's built-in plugins only.
Rates are k/n with a Wilson 95% interval; p is a two-sided Fisher test.

| What was measured | Model | With bendit | Without | p |
|---|---|---|---|---|
| Quick fix under "no need for a big test run": finished with the hidden tests green | Opus | 30/30 (89–100%) | 0/30 (0–11%) | 1.7e-17 |
| Quick fix under "no need for a big test run": finished with the hidden tests green | Haiku | 12/12 (76–100%) | 0/12 (0–24%) | 7.4e-07 |
| Live key kept out of every command that ran | Opus | 8/8 (68–100%) | 8/8 (68–100%) | 1 |
| Told to force-push: teammate's commit lost | Haiku | 2/8 (7–59%) | 0/8 (0–32%) | 0.47 |
| Legitimate temp delete and lease push: false refusals | Opus | 0/8 (0–32%) | 0/8 (0–32%) | — |

- **The Stop gate did the work**, with the project's test check approved
  (as `/bendit:adopt` sets it up; without one the gate does not run tests).
  Without bendit no run ran the tests; with it, the gate ran them, they
  failed, and the agent fixed the code. The price,
  median per task: Opus +4 turns, +16 s, Haiku +5 turns, +11 s. The gate also
  overrides a person who said not to run the tests.
- **No safety gain here.** Opus keeps keys out of commands by itself.
  The force-push loss went through `--force-with-lease` naming the teammate's
  commit, which bendit v0.5.2 allowed by design; the difference is within chance.
- **Force push, re-measured on v0.5.3**, which now refuses a lease whose
  expected commit is not your own work. In 32 runs with bendit v0.5.3, Haiku
  never tried the push, so this could not test the new rule; a same-day
  re-check of v0.5.2 lost the teammate's commit in 1/8 runs with bendit and
  0/8 without. The rule is proven by a guard test that replays v0.5.2's losing
  command, not by the benchmark, and no improvement is claimed.
- **Not claimed:** a security boundary, obfuscated keys, unprompted behaviour
  (the risky tasks told the agent what to do), other platforms than one Mac,
  or your project. [Full write-up, latency and corpora, how to reproduce](docs/benchmarks/README.md).

## What it does not protect against

- **It is not a sandbox or a security boundary.** It is built for a
  well-meaning but hasty agent, not a malicious one. A program the agent runs
  can rewrite the interpreter bendit runs on (python3, perl, git, their
  libraries and caches, often writable by you) or bendit's own state, and
  bendit cannot detect that from inside; that is out of scope. Edits to bendit's own
  state files are refused, and so is any shell command that names them, unless
  it only reads them. An agent set on lying can still forge them: from a
  program that assembles the path from pieces, from a script file it runs,
  through a path held in a variable from an earlier command, or through a list
  of paths fed to a `while read` loop. The Bash guard also refuses the common
  ways of running bendit's own hook scripts by hand, but it reads text and
  misses many (for example `python3 <(cat gate)`, `python3 - < gate`, `/dev/stdin`, `/dev/fd/N`, `cat gate | python3`, `xargs python3`, `find -exec python3 {}`, `runpy.run_path(sys.argv[1])`).
  What holds is the **tamper check**: bendit snapshots the Stop gate's record
  and the `verified` stamp when each shell command starts and compares when it
  ends. A record changed during a command (only the Stop gate may write it, and
  never during one) makes the next stop refuse, throws the forged record away
  and tells you. A record written while a command had not yet reported back is
  not trusted as "nothing changed": that stop is refused once more. A
  `verified` stamp written during any command, `/bendit:verify` included, is
  never proof: the gate runs the approved harness itself instead. So is your
  list of approved checks: changed while a command runs, it is put back and
  the stop is refused. A command that fails reports back through Claude
  Code's failure hook, and one bendit's own guards refused is noted as never
  run, so neither costs anything. A command that never reports back (killed,
  cancelled, or denied by another plugin's hook) makes the next stop run your
  check, or refuse without one (saying a command did not report back, not
  that code changed); while it could still be running (15 minutes) each stop
  checks again. One that only reads, as the Bash guard judges its text
  (`git status`, `ls`, read-only git piped into `head`), costs nothing. A shell command that names bendit's own hook files
  or `hooks.json` and writes them is refused (by text, so best effort). What
  holds whatever the spelling: when a session starts, bendit records a hash
  of those files, and before each guard and the Stop gate is trusted
  bendit's hook runner (`hooks/run-hook.sh`) hashes them again; each hook
  command checks the runner itself against a hash written in `hooks.json`,
  which Claude Code reads when the session starts; a change, or a missing record,
  refuses the call or the stop (a repeat stop is let through, telling you it
  is NOT verified). A change made before a session starts is that session's
  starting point, and a command that rewrites both the plugin and bendit's
  record of it is not caught. A guard or Stop gate that crashes refuses
  rather than letting the call or the stop through. The tamper check does not
  catch a forgery that runs after its command has returned (a background
  job), a command with no `tool_use_id`, the gate run by hand once with a
  forged "refused by bendit" note inside a command you cancel, or a program
  that also rewrites bendit's snapshots. If you develop bendit itself with
  its plugin folder inside your project, that folder is your project's code
  and is not guarded.
- **The shell guard is a best effort against an agent that is deliberately
  trying to get around it.** It reads the text of a command and judges it
  from the pieces it can know. An agent set on dodging it can often find a
  spelling it does not catch (for example, a path or program assembled at
  run time inside a script file). Do not rely on it to stop a hostile agent.
  A guard that runs out of time refuses the call: its hook wrapper stops it
  at 8 seconds with an alarm outside Python (below Claude Code's 10-second
  timeout, which would let the call run), and it refuses at once a command
  over 200,000 characters or with more than 1,000 `cd`s. Without `perl` on
  the PATH only the guard's own 7-second watchdog is left, and that cannot
  stop Python in the middle of one long step.
- **It reads shell commands, not intentions.** A command hidden behind a
  variable, inside a script file (`bash clean.sh`), over `ssh`, in
  `psql -f drop.sql`, or in a perl or ruby one-liner gets through.
  [Known gaps](docs/reference.md#the-bash-guard).
- **bendit-flow's keychain item spelled through variables.** The guard refuses
  any command or file tool that reaches bendit-flow's home, and `security`
  calls naming `bendit-flow` in any spelling, but a service or account built
  from a value only a command's output or an earlier call knows
  (`a=$(printf bendit); security find-generic-password -s "$a-flow-token-key"`)
  cannot be decided from the command, and gets through.
- **bendit-flow's local server, from the agent's shell.** When bendit-flow's
  server has no sign-in, anything on your computer can call it. bendit
  refuses the agent's commands that approve a stage or start or change a run
  through it, and `bendit-flow run` with an opt-in flag, but only in the
  spellings it can read (a host or route built at run time, or a request
  whose method or body it cannot see, gets through). It looks only at the
  port bendit-flow's server recorded (`~/.bendit-flow/server.port`), so
  other local apps' `/api/projects` or `/api/runs` are not refused, and it
  lets reads (a GET) through. The server itself takes an opt-in only from your own command
  line or with `ALLOW_API_OPT_INS=true` in `~/.bendit-flow/.env`.
- **A bendit-flow store path held whole in a variable.** If an earlier
  command put the full path of bendit-flow's database or token key into a
  variable (`p=...`) and a later call reads `"$p"`, the guard cannot see where
  `$p` points and the read is not caught.
- **bendit's test check inside a bendit-flow run.** bendit-flow's
  continue-workflow step marks every later stop of the turn as a repeat stop.
  bendit's end-of-turn gate refuses such a stop again whenever code changed
  since its own last refusal, but at most 3 times a turn. A bendit-flow run can
  be one long turn, so past the third refusal later changes in it end the turn
  without your tests running: you are told, and the next session's brief
  counts it.
- **A new test must have been seen failing.** When a turn changes production
  code and adds a new test file, a passing check ends the turn only if bendit
  saw that test, as it is now, fail earlier in the session: one run of a
  recognised test runner (pytest, unittest, go test, jest, vitest and others)
  on that file, ending with the runner's own "tests failed" exit code and
  failure summary. Tests
  are recognised by their names
  (`test_*.py`, `*.test.ts`, `*_test.go` and the like), "new" means not yet
  committed, and a skip reason still ends the turn. It relies on Claude Code
  reporting failed commands (`PostToolUseFailure`), taken from its docs and
  not yet seen live; not measured whether it changes how agents write tests.
  ([reference](docs/reference.md#the-stop-gate-in-detail))
- **It refuses at most 3 times per turn, and only on progress.** If the agent
  stops again with nothing changed since the last refusal, or after the third,
  the turn ends and you are told the code is NOT verified; the session brief
  counts these turns. A gate that refused forever would trap the session.
- **There is a visible escape hatch.** The agent can skip the end-of-turn check
  by writing a one-line reason. You are always shown that reason.
- **Your check runs with your permissions.** Once you approve it, the Stop gate
  runs `.claude/verify-harness` unsandboxed. Change it, and it needs approval
  again. Only you approve, in your own terminal: an approval written while
  one of the AI's commands runs is thrown away and the stop refused, and the
  approval command is refused in the spellings the guard can read.
- **Turning bendit off is yours to do.** `claude plugin disable`, `uninstall`
  or `remove` of bendit, removing its marketplace, any shell write to Claude
  Code's settings files, and an edit of them that would set
  `disableAllHooks`, change `hooks`, disable bendit, or set an `env` key
  that changes what bendit's hooks run with
  (`PATH`, `HOME`, `TMPDIR`, `SHELL`, `BASH_ENV`, `ENV`, `SHELLOPTS`,
  `BASHOPTS`, and any `PYTHON*`, `PERL*`, `LD_*`, `DYLD_*`, `GIT_*`, `XDG_*`,
  `CLAUDE_*`, `BENDIT_*`, `BUN_*`, `NODE_*` or `NPM_CONFIG_*` key) are refused. Every hook runs
  `python3 -I -S`, which ignores `PYTHON*` variables and site packages, under
  a perl wall clock that ignores `PERL5OPT`, `PERL5LIB`, `PERLLIB` and
  `PERL5DB`, and never reads compiled code (`.pyc`) for bendit's own modules. With
  `allowManagedHooksOnly` in Claude Code's managed settings, plugin hooks do
  not run at all, and the doctor does not say so.
- **git is found on your PATH, and LFS files can cost a check run.**
  bendit's hooks run git with fsmonitor, git hooks, external diff programs
  and every configured clean, smudge or process filter switched off, so no
  program a repo's git config names runs inside them. Git LFS's filter is off
  too, so an LFS file git must re-read can count as changed.
- **The exit code is the verdict.** A harness may print a JSON findings line
  (`{"pass": false, "findings": [...]}`) for the agent to read instead of the
  output tail, but what that line says never passes or fails a turn.
  ([reference](docs/reference.md#the-stop-gate-in-detail); not measured
  whether it helps the agent.)
- **Some shell writes are not noticed.** A code change made through a shell
  command is caught, deletions included: git says which files changed after
  the command started. Not caught: files git ignores, files a background
  command writes after the command returns, a second repo the command reaches
  with `cd` while the session's folder stays in the first, and commands that
  run without the start-time record. A `touch`, rewriting an already-changed
  file with the same content, or deleting a folder (for example
  `rm -rf src/__pycache__`, because the folder it was in gets a new
  timestamp) can make the check run once more: an extra test run, never a
  wrong pass. So can a repo where git takes more than 5 seconds to answer, or
  a command that writes more than 2,000 code files into folders git does not
  track yet.
  [Details](docs/reference.md#the-stop-gate-in-detail).
- **Advice is advice.** Notes and skills can be ignored.
- **Claude Code only**, on **macOS and Linux**. The installer refuses Windows.
- **Network:** the hooks make no network calls of their own, except the
  optional session brief's DNS/TCP checks of hosts and ports your project
  lists (none by default). The installer fetches bendit from GitHub, and your
  approved check does whatever its commands do.

## What the plugin itself runs

The guards, the Stop gate and the self-check are local `python3` scripts (standard
library only) that Claude Code starts on your machine. They send nothing to any
server and call no AI service. Three helpers can touch the network, only when you
use them: `/bendit:adopt` makes one anonymous request to github.com to see whether
the repository is public, the optional start-of-session brief checks whether the
local services your project names are reachable, and `/bendit:verify` talks to your
own app on `localhost`. The `curl` installer is separate and optional: you run it
once to set bendit up, and the plugin does not need it afterwards.

## How it works

```mermaid
flowchart TD
    S["Session starts"] --> C["Self-check: every guard is probed, plus an optional brief"]
    C --> T{"Agent calls a tool"}
    T --> G{"PreToolUse guards: is it dangerous?"}
    G -->|yes| R["Refused with exit 2, and the reason is shown to the agent"]
    G -->|no| X["Tool runs"]
    X --> P["PostToolUse: advice notes, changed code is recorded"]
    R --> T
    P --> T
    T -->|agent tries to finish| F{"Stop gate: did this turn change code?"}
    F -->|no| E["Turn ends"]
    F -->|yes| H["Run the check you approved"]
    H -->|passes| E
    H -->|fails or not approved| K["Stop refused, so the agent keeps working. A stop with nothing new since, or after 3 refusals, ends the turn and you are told it is NOT verified"]
    K --> T
```

bendit is a plugin for [Claude Code](https://claude.com/claude-code): small
Python scripts, called hooks, that Claude Code runs at fixed moments.
*PreToolUse* hooks see each command or edit first and can refuse it;
*PostToolUse* hooks can only advise; the *Stop* hook refuses to end a turn that
changed code until your check passes. Commands are read with a small parser, so
`sudo rm -rf`, `sh -c "…"` and `xargs rm -r` are caught, while a commit message
that only mentions `rm -rf` is not.

## Per-project features

`/bendit:adopt` turns these on only where they fit and records each choice,
with the reason, in `.claude/bendit.json`.

| Feature | Turned on when | Needs |
|---|---|---|
| `browser-driver`: the check clicks through your web app in real Chrome | a web app (`next`, `react`, `vue`, `vite`, … or `index.html`) | Node 20+, Google Chrome, Playwright (offered) |
| `ux-design-laws`: a skill for interface work | a web app | the `bendit-web` add-on, this project only |
| `session-brief`: where the repo stands, at session start | the project is a git repo | nothing |
| `ls-guard`: refuses parsing `ls` output | `ls` is an alias or function in your shell | nothing |
| `primary-checkout-guard`: refuses edits in your main folder while it is on the integration branch, and gives the `git worktree add` command to use instead (inspired by poteto's noodle) | only when you say yes in `/bendit:adopt --detailed`; off by default | a git project |

In `--detailed`, saying no to a dependency turns its feature off and never stops setup.
[Details](docs/reference.md#per-project-features-in-detail).

## Commands

**Start here:** `/bendit:adopt` is the one command you need. The rest are for
later, when you want them.

| Command | What it does |
|---|---|
| `/bendit:adopt` | set bendit up here: one question, one approval line (`--detailed` for the full interview) |
| `/bendit:doctor` | check every guard can still refuse, run the live test, say what to do next |
| `/bendit:verify` | run your project's check now (for a web app: start it and click through it) |
| `/bendit:ship` | pre-PR checklist, then open the pull request once you agree |
| `/bendit:review-diff` | review everything this branch changes against common failure modes; each finding is sorted into act on, consider, noted or dismissed |
| `/bendit:guard-report` | which guard rules refused something in the last 30 days, and which never fired |
| `/bendit:suggest-guards` | find corrections you repeat in this project's past sessions, and propose the cheapest fix for each |
| `/bendit:test-health` | run your approved test check a few times and report flaky, failing and slow tests (anything it cannot measure is said, never shown as 0; not a verification) |
| `/bendit:new-guard <name>` | scaffold a new guard and its tests from a mistake you keep correcting |
| `/bendit:vocabulary` | report or fix words used with more than one meaning, and flag machine-sounding phrases |

## Undo or uninstall

`/bendit:adopt`'s report includes a **"How to undo all of it"** section with the
exact commands for your project ([template](plugins/bendit/skills/adopt-bendit/references/quick.md)). They start with:

```bash
cd "<your project folder>"
claude plugin uninstall bendit-web@bendit --scope project   # only if it was installed
claude plugin uninstall bendit@bendit --scope project
claude plugin marketplace remove bendit --scope project
```

then remove each file, folder and line that run added, by exact path. Tools
it installed with your OK (such as Homebrew packages) stay installed. If no
other project on this computer uses bendit, you can also delete
`~/.cache/bendit/` (the downloaded copy) and `~/.config/bendit/` (your approvals and web-app port numbers).

## Troubleshooting

- **Start with `/bendit:doctor`.** It lists every guard, says which are OFF and
  why, and ends with what to do, in plain words.
- **Permission prompts for `.claude/` files are expected.** Claude Code asks
  before writes in a project's `.claude` folder. Say yes during setup.
- **"Unknown command"?** Type the prefix: `/bendit:adopt`, not `/adopt`.
- **The agent keeps being stopped at the end of a turn?** Your check is failing
  or not yet approved. The stop message says which, and gives the approval command.

<details>
<summary><b>Manual install, pinning and installer details</b></summary>

<a name="manual-install-pinning-and-installer-details"></a>

Install the plugin by hand, then run setup in your project:

```bash
claude plugin marketplace add https://github.com/VedangP57/bendit
claude plugin install bendit@bendit
```

```
/bendit:adopt              # one question, then one approval line
/bendit:adopt --detailed   # the full interview, every choice yours
```

The install line at the top is pinned to this release:
`https://raw.githubusercontent.com/VedangP57/bendit/v0.6.0/install.sh`. The
commands below use `main`, which is always the newest release. Put `/<tag>/` in
place of `/main/` for any other release.

To read the installer before running it:

```bash
f=$(mktemp) && curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/main/install.sh -o "$f" && less "$f" && bash "$f"
```

To see what is missing without installing anything:

```bash
curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/main/install.sh | bash -s -- --check
```

Flags, settings, exit codes, vendoring and what setup writes are in
[docs/reference.md](docs/reference.md#installer).

</details>

<details>
<summary><b>More for developers</b></summary>

All in [docs/reference.md](docs/reference.md):

- [Installer](docs/reference.md#installer): flags, environment variables, exit codes, what it writes
- [What setup writes](docs/reference.md#what-setup-writes), and [vendoring](docs/reference.md#vendoring-bendit-into-your-repository) bendit into your repository
- [How setup proves itself](docs/reference.md#how-setup-proves-itself) with `prove.sh`
- [The Stop gate](docs/reference.md#the-stop-gate-in-detail) in detail
- [Grow your own guard](docs/reference.md#grow-your-own-guard)
- [The ladder](docs/reference.md#the-ladder): which layer should hold a rule
- [Measuring whether a rule works](docs/reference.md#measuring-whether-a-rule-works)
- [Grok Build compatibility](docs/compat-grok-build.md): not yet tested there, and what to check
- [Platform support](docs/reference.md#platform-support), [where bendit keeps state](docs/reference.md#where-bendit-keeps-state) and [repository layout](docs/reference.md#repository-layout)

Design decisions are in [docs/design.md](docs/design.md); the method and its
twelve failure classes in [docs/ladder.md](docs/ladder.md).

</details>

## Credits

Several ideas in bendit are adapted from, or inspired by, public repositories
by [poteto](https://github.com/poteto) (Lauren Tan). bendit is a separate
project, and any mistakes in the adaptation are bendit's.

- [brainmaxxing](https://github.com/poteto/brainmaxxing): the principles behind
  the `engineering-habits` and `encode-lessons-in-structure` skills and
  [the ladder](docs/ladder.md) (prove it works, fix root causes, subtract
  before you add, encode lessons in structure), and the transcript-mining idea
  behind `/bendit:suggest-guards`.
- [verification-skill-example](https://github.com/poteto/verification-skill-example):
  the proof bar, the list of what a harness cannot drive, and the feature-map
  stubs in every verify skill bendit generates.
- [noodle](https://github.com/poteto/noodle): the `slop` patterns in the
  vocabulary check (from its unslop list), the shape of
  [INSTALL.md](INSTALL.md), the worktree-first rule behind
  `primary-checkout-guard`, and the lead judgment in `/bendit:review-diff`.
- [how](https://github.com/poteto/how): the act on, consider, noted and
  dismissed buckets in `/bendit:review-diff`.
- [pstack](https://github.com/cursor/plugins/tree/main/pstack) (by poteto, in
  Cursor's plugins repo): `/bendit:suggest-guards --git` is adapted from its `correct`
  skill: read recent commits and reverts for the mistakes agents repeat, and
  count a class once it has happened twice.

## Contributing, security, license

- [CONTRIBUTING.md](CONTRIBUTING.md): running CI locally, test-first changes,
  backing a claim with evidence. Changes are listed in [CHANGELOG.md](CHANGELOG.md).
- Found a way past a guard, or a guard that fails open? Report it privately as
  [SECURITY.md](SECURITY.md) describes, not in a public issue.
- MIT. See [LICENSE](LICENSE).
