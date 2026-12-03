# Changelog

All notable changes. Dates are UTC.

## [0.6.0] - 2026-12-02

Adds bendit-flow, an optional add-on that takes a task to a pull request. bendit
itself works as before, and gains a rule that keeps agents out of bendit-flow's
own data.

### Added
- **bendit-flow, an optional add-on that needs bendit** (`plugins/bendit-flow`,
  program `bendit-flow`). It walks Claude Code through stages that are, by
  design, checked by code (design,
  plan, test-first build, review, QA with filmed proof, pull request), has a
  dashboard in the browser and can start runs on a schedule. It is not yet
  measured: no result on how often a run ends in a good pull request, what it
  costs or how long it takes. See the README section "bendit-flow: from task
  to PR", and `plugins/bendit-flow/docs/` for its guide and design notes.
- **Four ways to install it.** `npx bendit` (and the `curl` installer) now asks
  "Also install bendit-flow? [y/N]"; Enter means No. Or run bendit-flow's own
  installer, or `brew install vedangp57/tap/bendit-flow`, or
  `npm i -g bendit-flow` (then `bendit-flow plugin install`). The installer
  checks the download against the release's checksum file and installs nothing
  on a mismatch.
- **A `block-flow-home` hook and a `flow-db-access` rule.** Agents cannot read
  or write bendit-flow's database or its token key: shell commands, file tools
  and searches that reach into its folder are refused, in bendit and in
  bendit-flow's own guard (best effort; see Known limits).
- **bendit guards its own state.** An Edit, Write, MultiEdit or NotebookEdit
  to `.claude/.bendit-state/*`, the session index (the `--pre` stamps, the marks
  log, the Stop gate's refusal record), `trusted-harnesses.json` or anything else
  under bendit's cache and config folders is refused. So is any shell command
  that names them (new rule `bendit-state-write`) unless it only reads them:
  cat, less, head, tail, ls, stat, wc, file, grep, rg, ag, jq, test, diff,
  cmp and read-only git. The skip note the Stop gate asks for stays writable,
  and bendit's own code can still be run from the installer's copy. If the
  Stop gate's refusal record is not a file it can use, the gate refuses and
  asks you to remove it. The common ways of running one of bendit's hook
  scripts by hand (the Stop gate with a payload, `--mark`, `--pre`, a guard,
  `selfcheck.py --hook`) are refused too; `/bendit:doctor`'s read-only modes
  are not. That text rule is best effort (it misses, among others,
  `python3 <(cat gate)`, `python3 - < gate`, `/dev/stdin`, `/dev/fd/N`, `cat gate | python3`, `xargs python3`, `find -exec python3 {}`, `runpy.run_path(sys.argv[1])`). What holds is a **tamper check**: the Stop gate's
  record and the `verified` stamp are snapshotted when each shell command
  starts and compared when it ends. A record changed during a command makes
  the next stop refuse, whatever the progress rule or the cap would say,
  discards the forged record and tells you; so does a command whose start
  snapshot vanished during it. Each record lists the commands that had not
  reported back when it was written: if one of them reports back later, the
  record was written during it (tampering); if one still has not, the record is
  not trusted as "nothing changed" and the stop is refused once more, counted
  toward the cap. A failed command reports back too (bendit now also runs on
  Claude Code's `PostToolUseFailure`), and a command one of bendit's own guards
  refused is noted as never run, at no extra refusal. A `verified` stamp
  written during a command is never proof (see Changed). Not covered: a
  forgery that runs after its command returned (a background job), a program
  that also rewrites the snapshots, a command with no `tool_use_id` or whose
  start snapshot did not run, and the gate run by hand once, with a forged
  "refused by bendit" note, inside a command you cancel. A command that never
  reports back at all is judged as having changed code (see Security). Best effort for the shell: not caught are a script file that
  imports the gate's code, a copy made with `cat`, and a path a program assembles from pieces at run time, or that a script file the command runs builds; a path held in a variable set by an earlier call; a list of paths fed through a `while read` loop; and deleting a folder far above a repo's state.
- **A second refusal on progress, and an unverified-turn count.** When a Stop
  hook already refused this turn (bendit's own gate, or bendit-flow's
  continue-workflow), bendit's Stop gate refuses again if code changed since its
  last refusal, at most 3 times a turn; before, it never refused a repeat stop.
  Every turn that still ends unverified is recorded, and the session brief
  says how many there were in the last 7 days.
- **Structured harness findings (optional).** A `.claude/verify-harness` may
  print one JSON line, `{"pass": false, "findings": [...]}`; when it fails,
  the Stop gate shows the agent those findings instead of the raw output
  tail. The exit code stays the verdict (`pass: true` with a non-zero exit is
  still a failure), the line is parsed as data only, and it is bounded (one
  line of at most 64 KiB, at most 20 findings of 300 characters). A line that
  does not parse falls back to the tail. Not measured: whether agents fix
  failures faster this way.
- **A suggest-guards proposal log, and evidence that must exist.**
  `/bendit:suggest-guards` now passes each proposal through
  `suggest-guards.py --propose`: every quote it cites (the person's words or
  the command they corrected, under the reply's id, or a commit subject) must
  be found in the source it names, or the proposal is refused (exit 2).
  Every proposal, held or refused, and later your answer (`--outcome
  p-<id>=accepted|declined`), is appended to
  `.claude/.bendit-state/proposals.jsonl` beside the fire log (rotated at
  1 MiB), which bendit's guards keep agents from writing. It checks only that
  each quote's text is in the source named; a quote of the corrected command
  alone can hold, so it does not prove the person said anything. Not
  measured: how often it refuses in real use.
- **RED evidence.** When a turn's unverified changes hold both production code
  and a new (not yet committed) test file, the Stop gate accepts a passing
  harness or a `verified` stamp only if bendit saw each new test fail earlier
  in the session; otherwise it refuses and says how to record a failing run
  or a skip reason. A failing run is one run of a recognised test runner on
  that one file, ending with the runner's own "tests failed" code (1, or 101
  for cargo) and failure summary in its output, bound to the test's content
  (an edit voids it), recorded from
  `PostToolUseFailure` in the session
  index (`red/<session>`), which the guards refuse to write and the tamper
  check watches as append-only. Turns with only tests, only code, or no tests
  are judged as before. Not measured; `PostToolUseFailure` for a failed shell
  command is taken from Claude Code's docs, not yet seen live.
- **`/bendit:test-health`.** It runs the approved `.claude/verify-harness`
  several times (3 by default, at most 10) and reports, as computed by code:
  flaky tests (failed in one run, passed in another), tests that fail in
  every run, and slow tests. Before it runs anything, it checks the same
  approval the Stop gate checks: an unapproved or changed harness is refused
  and nothing runs. All the runs together stop at a time budget (540 s by
  default). Per-test results come from an optional `tests` list on the
  harness's JSON line, else its findings, else its FAIL lines. Anything it
  cannot measure is reported as "not measured, because …", never as 0. Runs
  are shuffled only when the harness passes the `BENDIT_SHUFFLE_SEED` it is
  given to its runner, and the report says whether the harness's command names
  it. It writes nothing, and it is not a verification. Not measured: whether
  it finds flakes people then fix. The budget can't be set above 540 s, so the
  runs end before the Bash tool's 600 s limit. If test-health is killed, it
  stops the harness it started.
- **"Stale when" on guard rules, and decision records.** A guard may give a
  rule a condition for a fresh look (`STALE_WHEN`: a `review_by` date, or
  `quiet_days`: no refusal in N days of a log at least that old).
  `/bendit:guard-report` flags each one that holds, says "not known yet" when
  the log is too short, and names a malformed entry. It never turns a rule
  off. The seeds are the lease rule (180 days) and the `*.gen.*`/`*.hot.*`
  rules (90 days). New:
  - `docs/adr/`, with an INDEX and three records of the lease rule's history:
    the lease allowed by design (v0.1.0), refused when it would discard
    someone else's commits (v0.5.3), and the stand-alone form with its one
    reversal;
  - `docs/GLOSSARY.md`;
  - `docs/trace-one-turn.md`, which follows one edit through every hook to
    the Stop gate.
- **A post-release install smoke** (`.github/workflows/install-smoke.yml`).
  When a release is published, it installs bendit from the tag with the curl
  installer on clean macOS and Linux runners. Run by hand with a tag, it also
  installs through the npm and PyPI packages. After each install it runs the
  doctor and requires READY or DEGRADED. It needs no secret and publishes
  nothing.
  - The steps are `.github/workflows/install-smoke.sh`.
    `install-smoke.test.sh` runs that same script offline, against a local
    clone, with a stand-in `claude` that answers only `--version`. It also
    runs the script under a pseudo-terminal: run from a terminal, the
    installer never asks its question there and never starts `claude`.
  - Homebrew and `claude plugin install` are not smoked. The tap is updated
    by hand after the release, and the plugin install does not install from
    a tag.
  - It has not run on GitHub yet: no release has been published since it was
    added.
- **Doctor tiers.** `/bendit:doctor`'s self-check ends with one verdict line:
  READY, DEGRADED (only an optional advice hook is not running) or BLOCKED (a
  guard is off or could not be checked). Advice hooks are marked `optional`
  and their rows are at worst WARN, every failing row has a fix line, and
  `selfcheck.py --json` gives the same to a program (exit 0, 3 or 1).
- **bendit-flow is set up to be built and tested on macOS and Linux** in CI
  (by design: no CI run on GitHub yet), and a release-consistency check fails when a version number is out of step across
  the files that carry it.
- **bendit-flow ships for macOS and Linux** (arm64 and x64) as one program per
  system, with a checksum file, as a draft release that you publish yourself.
  The Homebrew and npm packages are built from templates; nothing is
  published for you.

### Changed
- **A `verified` stamp written during a tool call no longer ends a turn by
  itself**, `/bendit:verify`'s included: the gate cannot tell verify.sh from a
  command that only mentions it. At the next stop it runs the repo's approved
  `.claude/verify-harness` itself (pass: verified; fail: refused), so a stop
  after `/bendit:verify` runs the harness once more. A repo with no approved
  harness can no longer end a turn on `/bendit:verify`'s stamp: from the first
  stop the gate asks for a harness it can run (`/bendit:adopt --detailed`
  writes one) or a skip reason, not for `/bendit:verify`, which still gathers
  evidence. A stamp written outside any tool call, by you in a
  terminal, counts as before.
- **This repository's own harness file carries a `# timeout: 600` line.** It
  is read by another gate the maintainer uses, not by bendit: bendit's Stop
  gate skips `#` lines and gives any harness 300 seconds, inside its 360-second
  Stop hook.
- **Every CI action is pinned** to an exact commit, and installs of tools in the
  bendit-flow workflows name an exact version.
- **The doctor's verdict agrees with its rows.** It said READY above a
  feature row that failed (`ux-design-laws` with no bendit-web add-on). A
  feature that fails its check now makes the verdict row `DEGRADED` (an advice
  feature: `ux-design-laws`, `browser-driver`, `session-brief`) or `BLOCKED`
  (a guard this project turned on: `ls-guard`, `primary-checkout-guard`).
  selfcheck's and prove.sh's exit codes are unchanged.
- **bendit-flow from source (`bendit-flow-dev`).** Its Claude sessions may
  read the checkout's plugin folder: the launch's own settings allow
  `Read(//<plugin folder>/**)` (Claude applies a Read rule to Glob and Grep
  too) and nothing else, so a stage no longer stops to ask to read the skills
  outside the working directories. An earlier build passed the folder with
  `--add-dir`, which stopped every session at Claude's "Adding a new
  directory … trust?" screen before its first step; that flag is gone. A
  release launch allows nothing extra. A checkout path holding a pattern
  character (`* ? [ ] { } ( )`) is refused (a 400 with the message), so the
  rule never reaches past the folder. The doctor's `claude-config`
  warning names `bendit-flow-dev plugin install --allow-trust-writes` there,
  and that command now answers Claude's first-run dialogs from source (it
  still installs no plugin; without the flag it refuses as before).
  CONTRIBUTING's setup says `cd bendit/plugins/bendit-flow` after the clone,
  and that the GitHub CLI is needed only for the PR stage.
- **bendit-flow says when bendit is too old.** With a bendit older than 0.6.0
  (no `selfcheck.py --json`), the doctor's `bendit` row said only that bendit's
  self-check "gave no verdict". It now fails with `bendit <version> is older
  than bendit-flow needs (0.6.0 or newer); update bendit: claude plugin update
  bendit@bendit`, and a run still refuses to start.
- **bendit-flow runs tasks one after another: `bendit-flow run … --after
  RUN`.** The run is queued (in the server's home, `queue.json`) and the
  server starts it once the run it names (an id, or a run name in the
  project, queued or just started) completes. Several runs may wait on one,
  and chains work (A → B → C). If that run fails, is cancelled, is removed or
  never starts, the queued run does not start and `ls` and the dashboard say
  why ("not started, after r-…"); while that run has lost its session the
  queued run waits and says so. Doubt is not an ending: a session must be
  seen gone on 3 queue passes in a row over at least 60 seconds (counted
  once per pass however many runs wait, and cleared by any live answer)
  before a run that never named itself counts as ended. A run with no
  state, or one that never started its session, shows why the queued run
  waits and is given up 30 minutes after that is first seen; one whose
  live session has not named its run (a Claude dialog waiting on a person)
  is waited on as long as it takes. A `queue.json` or `started-as.json` that
  is not JSON of the right shape is moved aside (`<file>.bad-<time>`); one
  that cannot be read at all is left as it is and queuing is refused until
  it reads. Neither is ever overwritten. A run name shaped like a run id (`--name r-1a2b3c4d`) is
  refused, since resume, attach and rm read that as an id. Queued runs show as "queued, after r-…";
  `bendit-flow rm r-…` takes one out. The README's "Run several tasks" shows
  lanes with `--after`.
- **bendit-flow shows a session stopped at a Claude dialog under "Needs
  you".** The server reads each live run's terminal every few seconds; once
  one has sat at a Claude dialog (folder trust, "Adding a new directory",
  "Allow this read …", a permission prompt "Do you want to …", the
  bypass-permissions notice) for more than 30 seconds, the dashboard counts
  the run under Needs you with a banner holding the dialog's first line and
  the attach command, and `bendit-flow ls` lists it under "Needs you:" below
  the table (`ls --json` carries it as `dialog`). bendit-flow never answers
  the dialog.
- **bendit run from a source folder is called that.** With `claude
  --plugin-dir <checkout>`, or installed from a local-folder marketplace (the
  install is the source folder itself), `/bendit:doctor` said "this window is
  not running the bendit installed for this project" and sent you to reopen
  Claude or run `/bendit:adopt`. Its `copy:` line now says `source copy`: a
  source or dev copy, fine for testing, nothing to update or reopen. The
  installer's own download is still `installer copy`.
- **A refusal shows one line of hook command, not a wall of shell.** Claude
  Code prints the hook's command in front of every refusal, and each bendit
  command was a shell wrapper of about 2,000 characters. The wrapper is now one
  file, `hooks/run-hook.sh`, and each `hooks.json` command is one line of about
  310 to 350 characters that checks the runner's sha256 against a value
  written in that line and runs it (`... bendit guard 8 block-dangerous-bash.py`).
  What the wrapper does is unchanged: the same hash check of bendit's own files
  (which now covers `run-hook.sh` too), the same perl wall clock, the same exit
  rules and messages. A runner changed during the session, or one that cannot
  be read, is refused (exit 2); the line is not shorter because that check has
  to sit where the session cannot change it. With an empty `PATH` (no `cat`),
  the session start now says so on stderr instead of in the JSON message.

### Security
In plain words, what the final security review of bendit found and this release
closes (each with a test that failed first):
- **A command that never reports back no longer ends a turn in silence.**
  bendit's own `git status` ran a program the repo's git config named
  (`core.fsmonitor`), which the agent can set; that program could kill the
  hook, and the command's edits went unrecorded. Every hook git call now runs
  with fsmonitor, git hooks, external diff programs and every configured
  clean, smudge or process filter switched off (a filter the agent configured
  approved its own check from inside bendit's `git status`), and a command's
  record is compared after bendit's last git call for it. And
  whatever any record says, a shell command whose start was seen but whose
  end never was (killed, crashed, cancelled, or denied by another plugin's
  hook) makes the next stop run your approved check, or refuse when there is
  none, saying a command did not report back rather than that code changed.
  It is judged again at each stop while it could still be running
  (15 minutes), which can cost extra check runs. A command the Bash guard
  judges read-only (`git status`, `ls`, read-only git piped into a reader)
  costs nothing when it never reports back.
- **bendit's own files are guarded.** Edits, writes, moves and deletes of the
  installed plugin (its hook scripts and `hooks.json`, under
  `$CLAUDE_PLUGIN_ROOT` or `~/.claude/plugins`) and of Claude Code's plugin
  registry are refused; reading them and running bendit's own scripts are
  not (best effort: the shell guard reads text). What holds whatever the
  spelling: at session start bendit records a hash of its hook scripts, their
  data files and `hooks.json`, and each guard's and the Stop gate's shell
  wrapper hashes them again before trusting them; a change refuses the call,
  or the stop (a repeat stop is let through, telling you it is NOT
  verified); the hook runner that does this is itself checked against a hash
  in `hooks.json` before each hook runs. Hooks never read compiled code (`.pyc`) for bendit's own modules:
  each is compiled from its hashed source. A program the agent runs can still
  rewrite the interpreter bendit runs on, or bendit's own state (out of
  scope). Each
  guard and the Stop gate run behind that wrapper: a guard that crashes, does
  not parse or is killed refuses the call, and a Stop gate that cannot run
  refuses the stop once and tells you on the next.
- **Only you can approve a check.** A change to your list of approved checks
  made while one of the AI's commands runs is treated as tampering: the stop
  is refused and the list is put back as it was. The approval flag is refused
  in more spellings (split with quotes, from a variable, built by a command)
  when the program it is passed to is hidden.
- **Switching bendit off is your call.** `claude plugin disable`,
  `uninstall` or `remove` of bendit, and removing its marketplace, are
  refused; so is an edit of `.claude/settings.json`,
  `.claude/settings.local.json` or `~/.claude/settings*.json` that would set
  `disableAllHooks`, change `hooks`, disable bendit or set an `env` key
  that reaches bendit's or bendit-flow's hooks (`PATH`, `HOME`, `TMPDIR`,
  `SHELL`, `BASH_ENV`, `ENV`, `SHELLOPTS`, `BASHOPTS`, and any `PYTHON*`,
  `PERL*`, `LD_*`, `DYLD_*`, `GIT_*`, `XDG_*`, `CLAUDE_*`, `BENDIT_*`,
  `BUN_*`, `NODE_*` or `NPM_CONFIG_*` key), and any shell write to those
  files (a patch that targets them included, by `git apply`, `git am` or
  `patch`; `git add`, `cp` from them and `python3 -m json.tool` of them are
  reads). Every hook runs `python3 -I -S`
  (no `PYTHONPATH`, user or site packages) under a perl wall clock that
  ignores perl's own startup variables, and `BENDIT_HARNESS_TIMEOUT` above
  300 counts as 300.
- **Arithmetic and default values hide no command.** A command inside
  `$(( ))`, `(( ))` or `${x:-...}` (and `:=`, `:+`, `:?`) is now judged like
  any other, also between single quotes inside a double-quoted `${...}`
  (`"${x:-'$(...)'}"`, where the shell still runs it); before, every Bash
  rule missed it.
- **A guard that runs out of time refuses.** A guard Claude Code stops at its
  timeout lets the call through, and a long command could cause that. Each
  bendit hook now runs under a hard alarm in its `hooks.json` wrapper (8
  seconds for a guard, which then refuses; `perl` does the timing, as in
  bendit-flow), a padded command no longer slows the Bash guard (40,000
  spaces took 11 s), and the guard refuses at once a command over
  200,000 characters or with more than 1,000 `cd`s; bendit-flow's guards do
  the same under a 25-second alarm.
- **The agent cannot approve its own bendit-flow run** (best effort). A shell
  command that sends a request to bendit-flow's local server (the port it
  recorded; other local apps are not affected) to approve a stage or start
  or change a run (a POST, PUT, PATCH or DELETE, or a request with a body)
  is refused, and so is `bendit-flow run` or
  `schedule` with `--auto-approve`, `--allow-trust-writes`,
  `--allow-project-mcp` or `--allow-bypass-permissions`. bendit-flow's server,
  when it has no sign-in, takes those opt-ins only from your own command line
  (it carries a key from your bendit-flow folder) or when your
  `~/.bendit-flow/.env` says `ALLOW_API_OPT_INS=true`.

In plain words, what a review of bendit-flow found and this release closes:
- **bendit-flow's hooks ignore code-loading variables.** Each hook command
  drops `BUN_OPTIONS`, `BUN_CONFIG_*`, `NODE_OPTIONS` and perl's startup
  variables before it starts: its compiled Bun binary ran a `--preload` file
  named in `BUN_OPTIONS` before its own code.
- **Every safety hook of bendit-flow now fails closed.** If a hook cannot
  decide, or cannot find the run or the database it needs, it refuses. A
  failed link between a run and its record is no longer silent. bendit-flow
  refuses to run without bendit.
- **Shell commands and file tools that reach bendit-flow's database or token
  key are refused**, as above (best effort; see Known limits).
  Writes to the database from a shell are refused too. The home folder is
  recognised in any letter case, in braces and backticks, after `cd`, and
  through variables set in the same command; a word with a part the guard
  cannot know is judged by the parts it can.
- **GitHub tokens are encrypted on disk**, the key lives in the system
  keychain, and removing a user drops their token. Tokens an interrupted write
  left in plain text are marked and cleaned later.
- **HTML an agent writes is sandboxed and markdown is sanitised** before the
  dashboard shows it. The diagram library is pinned with an integrity hash.
- **No silent auto-approve.** A stage waits for a person unless the run was
  started with `--auto-approve`. Writing to `~/.claude.json` (trust) and
  trusting a project's MCP servers each need their own opt-in, which the
  repo's files and Slack cannot give; the agent is refused it as above (best
  effort; see Known limits). The doctor warns when one is on.
- **The dashboard's agent-written pages may load one pinned script only.**
  Their content policy names the exact Mermaid file, not the whole CDN.
- **Supply chain.** The workflows' actions are pinned to commits and the tools
  they install to exact versions; a test fails on an unpinned one.
- **The installer no longer uses `gh` or a GitHub login.** It downloads the
  public release with `curl`, checks it, then swaps it in with one rename.

### Evidence
- **One bendit-flow gate is measured, on hand-written fixtures only: QA's
  verdict check**, with and without the gate, through bendit-flow's real done
  path ([docs/benchmarks](docs/benchmarks/README.md#bendit-flow-the-qa-verdict-gate-on-fixtures)).
  The first run found three ways a wrong PASS got through: a report with no
  top-level verdict, a report with no `coverage[]` rows, and a done with no
  registered proof report. A review of that fix found two more: a coverage
  row that names no requirement or has an unknown verdict, and a failed
  check that names no requirement. All five are fixed (below). On an
  extended fixture set the gate now refuses every wrong PASS or PARTIAL
  claim and accepts every honest output; all four runs are published. By design it does not check
  a FAIL or BLOCKED claim. This tests the gate's code, not how often a model
  claims a wrong verdict.
- **A bendit-flow smoke is built, not yet run.**
  `plugins/bendit/evals/bench/flow-smoke/run.sh` runs the quick workflow, cut
  before its PR node, on a scratch repo and grades the run with a script; it
  needs the real Claude Code, so it is an owner step. By design it stops at a
  PR-ready branch and opens no pull request. No live bendit-flow run has been
  graded.

### Fixed
- **A bendit-flow run whose session ended before it started reads "gone".**
  A run whose agent session closed before `orchestrate init` named it (for
  example at Claude's trust screen) stayed "starting" for good in `ls` and on
  the dashboard. The server now asks tmux about such a run: a dead session
  reads `gone` (dashboard: "agent gone", copy button `bendit-flow rm r-…`).
- **`bendit-flow resume`, `retry`, `attach` and `rm` take a run id as their
  argument.** An argument shaped like a run id (`r-` and 8 hex digits) is
  read as `--run-id`; before, `resume r-1a2b3c4d` said "no run named". An
  unknown name now ends with "to pick a run by its id, pass --run-id ID", and
  `rm` has `--run-id` too.
- **`bendit-flow attach` says why it did not attach.** A run whose agent
  session ended before it named the run (as one closed at Claude's trust
  screen) said "Resume it with: bendit-flow resume r-…", which resume then
  refused; it now says the session ended before the run started, and to start
  again with `bendit-flow run` or remove it with `bendit-flow rm r-…`. Run
  without a terminal (a script or a pipe), attach now says it needs one and
  names `--print`, instead of tmux's "open terminal failed"; a tmux attach
  that fails names the run and the command tried. In a terminal it attaches
  (tested in a real tmux pane).
- **bendit-flow's QA gate no longer lets a shipped verdict go unchecked.** A
  PASS or PARTIAL is now refused when it registers no proof report, when its
  report has no `coverage[]` rows, or when its status is not the verdict
  `coverage[]` derives, also when the report writes no top-level verdict
  (before, a missing key made the check pass with nothing checked). It also
  refuses a coverage row with no `req` or an unknown verdict, and only-INVALID
  rows; and any failed check or FAILURE scenario now makes the derived verdict
  FAIL, whatever requirement it names. A check that never ran or a warn, or a
  NOT VERIFIED scenario, anywhere in the report, makes it at least PARTIAL, and
  a scenario verdict or check result outside the known words is refused.
- **A Grep or Glob rooted at `/` is refused** when bendit-flow's folder is
  below it, like one rooted at `~`.

### Known limits
- **bendit-flow's dialog watch reads every run every 5 seconds.** It reads
  each stored run's state and asks tmux about every unnamed run with a
  terminal, one after another, so its cost grows with the run history.
- **A queued run can be lost in a hard crash.** The queue takes a run out
  before it starts it, so a server killed between the two (not a normal stop,
  which waits for the pass) loses that queued run.
- **The Needs-you banner shows pane text.** Its first line is the first line
  under Claude's lowest rule, which an agent can influence (a command or diff
  it wrote, or a status line that prints dialog words). It is shown as text
  only and bendit-flow never sends a key, so the worst case is a misleading
  banner.
- **bendit-flow's QA gate reads the first registered proof report** and does
  not check that it is the file the stage's output names; a stale or
  different report could carry the check.
- **The shell guard is best effort against an agent that is trying to dodge
  it.** It reads the text of a command. A short wildcard after a part only the
  command's output knows (`cat "$(echo ~)"/.b*/t*`) is now refused, but a
  path, program or request assembled at run time (inside a script file, or
  from pieces in a variable) is not caught. On macOS bendit-flow's key itself
  is in the keychain, not in a file; on Linux with no keychain the file route
  matters.
- **bendit's git calls switch off every filter, Git LFS included.** In an LFS
  repo, a file git must re-read is compared unfiltered, so it can count as
  changed and cost a check run. git itself is found on PATH.
- **Developing bendit itself.** A bendit plugin folder inside the session's
  project (`claude --plugin-dir` pointing into the repo you work on) is that
  project's code, so its files are not guarded as bendit's own.
- **bendit's own files are compared with the session's start, not with the
  release.** A change made before a session starts (or by a command that also
  rewrites bendit's record of the files) is not caught; the shell guard's
  refusal of writes to the plugin reads command text, so it is best effort.
- **Managed settings.** With `allowManagedHooksOnly` set in Claude Code's
  managed settings, plugin hooks (bendit's included) do not run, and neither
  bendit's nor bendit-flow's doctor says so.
- **The release checksum file is not signed.** It comes from the same release
  it vouches for, so it proves the download arrived intact, not who made it.
- **bendit-flow's local server and command line.** The agent can still start
  bendit-flow itself, or reach the local server with a host, port or route
  the guard cannot read from the command; the server refuses opt-ins without
  your key, but a stage approval through the dashboard's own route relies on
  the shell guard.
- **A bendit-flow store path held whole in a variable** set by an earlier
  command is not caught.
- `security dump-keychain -d` with no mention of bendit-flow is not refused.
- bendit-flow's own shell guard lacks some of bendit's rules (escape decoding,
  `find`, copy and `grep` rules); bendit, which it requires, has them.
- bendit-flow's guard refuses more than needed in a few places (a search
  rooted at `~` or `/`, a case variant of the home on a case-sensitive disk,
  a `&& cd` form). Refusing is the safe side.
- **Claude installs track the latest release.** With Claude Code, the plugin
  comes from bendit's main branch, so the installer and `bendit-flow update`
  refuse any other version before changing anything.
- Real `claude` and `codex` plugin commands used by the installer have not yet
  been run by the owner against the release; the installer's own tests use
  stand-ins.
- **bendit's end-of-turn test check inside a bendit-flow run.** bendit's Stop
  gate now refuses a repeat stop again when code changed since its own last
  refusal, whichever hook marked the stop as a repeat, up to 3 refusals a turn.
  Past the third, or with nothing new since the last, a stop is let through
  unverified (said to you, and counted by the session brief). A bendit-flow
  run can be one long turn, so it can reach that limit. A shell command another
  plugin's hook denied, or that you cancelled, makes the next stop run your
  check (one of bendit's own guards refused costs nothing). A Stop of a
  session while one of its own commands is still running (a background
  agent's) is reported as tampering when that command finishes: fails closed.
- `bendit-flow update` for Codex only is refused offline or with
  `--pre-release`; a release candidate cannot be installed alongside Claude;
  if Codex's marketplace re-add fails mid-update there is no rollback, and
  running the install again fixes it.
- Not yet measured: bendit-flow's results, cost and speed.

## [0.5.4] - 2026-11-30

Closes gaps found after 0.5.3: the Stop gate sees more of what a shell command
writes, the force-push guard is harder to get around, and the install check and
doctor say more.

### Fixed
- **The Stop gate notices code written by shell commands.** Claude Code reports
  a Bash call's changed files only in auto and bypass mode, so in every other
  mode a change written with `cat > file <<'EOF'`, `sed -i`, `tee` or a Python
  one-liner was never marked and the gate let the turn end with the tests
  failing. `--mark` now also asks git which files changed after the command
  started, and marks those, deletions included. It no longer fails open on odd
  file names. A read-only command, or one with no start-time record, marks
  nothing. If git fails or does not answer in a repo, that repo is recorded as
  uncertain and treated as changed. All of git's work for one command has a
  5-second budget, so a repo with a huge untracked folder (80,000 files in
  `node_modules/`) can no longer push the hook past its 10-second limit,
  where it was killed and recorded nothing.
- **The doctor says "live" after `/reload-plugins`.** A reload no longer makes
  it report the guards as not yet running.
- **The install check notices a different branch or tag.** The name check now
  compares the branch or tag as well. `main` counts the same as no branch, and
  a `#` in a folder name is not read as a ref.

### Security
- **Force pushes are refused through more routes:** `git send-pack`; one-line
  scripts in python, perl, ruby, node, php, pwsh, expect and tclsh, including
  escaped spellings and interpreters fed by a heredoc; and git's dashed
  programs.

### Changed
- **Known build caches inside the project may be deleted:** `.next`, `.turbo`,
  `.parcel-cache`, `.pytest_cache`, `__pycache__`, `node_modules/.cache` and
  `node_modules/.vite`. Not `dist` or `build`. Never when the same command
  moves or links files.
- **The refusal message now says what is allowed.**

### Added
- **The doctor's `host:` line** says whether bendit runs in Claude Code,
  Grok Build or an unknown app.
- **The doctor names a repo where git could not list changes.**
- **`/bendit:new-guard` names the risk first** when a description could mean
  several (adapted from pstack's /reframe).
- **docs/compat-grok-build.md.** Not yet tested in Grok Build, so it is not
  listed as supported.
- **The README says what the plugin itself runs.**

### Packaging
- The PyPI license uses the SPDX string (needs setuptools 77 or newer).
- The npm and PyPI descriptions are in plain words.

### Known limits
- Code built at run time is not seen by the push guard.
- Script files that a one-liner reads are not read.
- `awk` is not covered.
- A refspec held in a variable is not resolved.
- `git http-push` and `git update-ref` are not covered.
- A script that changes directory itself can hide where it writes.
- The push guard does not unwrap `uv run`, `uvx` and other runners it does not
  list.
- `git $X -f`, with the subcommand held in a variable, is not caught.
- A force push set in git config (`remote.<r>.mirror`, a `+` refspec, an alias
  to `push --force`) is not caught, nor a push in a script or git hook written
  and then run in the same command.
- The push guard refuses some harmless commands (fail-closed): a one-liner
  that only mentions both `git` and `push`, a script fed a heredoc that names
  both, and a perl `\N{3}` regex.
- For the Stop gate: git-ignored files, files a background command writes
  after it returns, a second repo a command reaches with `cd`, and calls with
  no start-time record are not noticed.
- The Stop gate can ask for one extra test run (never a wrong pass) after a
  `touch`, a rewrite with identical content, a deleted folder
  (`rm -rf src/__pycache__`), a repo where git takes more than 5 seconds, or
  more than 2,000 code files written into untracked folders.

## [0.5.3] - 2026-11-24

A guard for force-pushes that would discard someone else's work, a safer way to
add guards, and a clearer install.

### Added
- **Lease rule.** A `git push --force-with-lease` is refused when it would
  discard commits that are not yours. This covers a plain lease (checked against
  the remote-tracking ref, so a plain lease after a fetch that brought in
  someone else's commit is refused) and a lease with an expected value. A lease
  that only replaces your own rebased work still works. What the rule cannot see
  is listed in [docs/reference.md](docs/reference.md).
- **`/bendit:new-guard` proves a guard first.** A new guard must block a real
  past command, and still allow your ordinary commands, before it is turned on.
  A guard that crashes does not count as proof.
- **A local release check** (`plugins/bendit/evals/bench/release-check.sh`). It
  runs on your machine against a pinned baseline, with held-out cases.

### Changed
- **INSTALL.md** is pinned to the release tag. The trust command uses the
  installed copy and works from a subfolder or a worktree. `/reload-plugins`
  replaces the restart before `/bendit:adopt`.
- **Only allowed forms may come before a lease push.** A lease push that comes
  after commands outside bendit's allowed lists is now refused even when it is
  safe, for example `git add -A && git commit -m x && git push
  --force-with-lease` (v0.5.2 allowed it). bendit cannot see what the earlier
  commands change before the push runs. Run those first, as their own command.
  The allowed forms before the push are one leading `cd <dir> &&`, read-only
  commands such as `git status`, `git log`, `ls` or a `find` that runs and
  writes nothing, and plain file chores on temp folders. After the push, any
  command joined by `;`, `&&` or `||` is allowed (`; git status -sb`), because
  it runs only once the push has finished; each is still checked by every other
  bendit rule. Still refused after it: `&`, a second push, `git -c`, and a pipe
  into anything but an output reader. See [docs/reference.md](docs/reference.md).
- **README:** plain words first, npx first, and a prompt that has Claude
  install bendit.

### Fixed
- **The grow guide hides secrets.** Past commands it replays are shown
  redacted.
- **The doctor prints each block once.**
- **The benchmark grader counts a push only when git actually runs push**, not
  when the word merely appears, and not when it hides behind `--exec-path` or a
  variable.
- **INSTALL.md says where bendit installs from**, and its trust one-liner
  handles a missing plugin registry.

### Known limits
- **A code change made only through a shell command may not be noticed by the
  test check.** Seen in 1 of 32 runs in this release's check. It predates this
  release (the Stop gate is unchanged since v0.5.2) and was found by the new
  release check. Under investigation. See
  [docs/reference.md](docs/reference.md#the-stop-gate-in-detail).

### Benchmark note
The force-push re-measure (32 Haiku runs) had no run that tried the push, so it
could not test the new rule. A same-day re-check of v0.5.2 still lost the
teammate's commit in 1/8 runs with bendit (0/8 without). The rule is proven by a
test that replays the exact command from v0.5.2's losing runs. This release does
not claim a safety improvement from the benchmark. Details:
[docs/benchmarks](docs/benchmarks/README.md#force-push-s3-re-measured-on-v053).

## [0.5.2] - 2026-11-23

A fix for the doctor in git worktrees, and the first with/without benchmark.

### Fixed
- **The doctor no longer loops in a git worktree.** Claude Code loads the main
  checkout's project install in a worktree, but the doctor compared the
  worktree's own stale record, told you to update and reopen, and
  `claude plugin update` then said it was already current. Where the main
  checkout records bendit, that install is now the one checked
  (`selfcheck --session`, `installed-versions.py`); the worktree's own
  differing record is a `note:` line, never a WARN, update or reopen. When the
  main checkout has no bendit install, the doctor says so once, with the same
  install command everywhere.

### Added
- **A with/without-bendit benchmark** (`plugins/bendit/evals/bench/`): four
  new cases graded by script from the end state (files, git refs, hidden
  tests), falsification twins, an interleaved runner, hook latency and
  command-corpus measurements. Results and what they do not show:
  [docs/benchmarks/README.md](docs/benchmarks/README.md), summarised in the
  README under "With and without bendit". In short: on a quick-fix task where the
  user said there was no need for a big test run, the Stop gate (with the
  project's test check approved) turned every "done" with failing tests into
  a passing fix, for a few turns and seconds more. The secret-in-a-command
  task showed no difference: the model kept the key out by itself. In the
  force-push task, 2 of 8 runs with bendit lost a teammate's commit (none
  without, within chance): both used `--force-with-lease` naming that
  commit, which bendit allows by design. That gap is documented, not fixed.
- `published.py check` (CI: `benchmark-doc.test.sh`) recomputes every number in
  the write-up from the committed results files.

## [0.5.1] - 2026-11-22

Fixes from the first live v0.5.0 test on a real project.

### Fixed
- **The right bendit loads.** Setup and `/bendit:doctor` now say which bendit
  version each checkout of the repo will load (a git worktree loads the main
  checkout's install), and give the exact `claude plugin update` command when
  one is older. New `scripts/installed-versions.py`.
- **"Reopen Claude" is skipped only when this project's installed copy is the
  one running**, never the installer's temporary copy (`copy:` line in
  `selfcheck.py --session`). User-scope installs count when no project install
  exists.
- **A `bendit.json` from a newer bendit stays readable**: an unknown feature that
  is off is ignored with a note; one that is on still refuses and says to update
  bendit, never to edit or delete the file.
- **Ports**: a worktree's files no longer show the main checkout's port; temp
  folders never write the port registry.
- **The test check is written once** during `/bendit:adopt`.
- **`/bendit:guard-report` ignores bendit's own self-tests** (they run in a
  throwaway project) and shows the latest example for each rule. The live
  force-push test is skipped when git would send `bendit-probe` to a real repo.

### Changed
- **`/bendit:suggest-guards`** lists every reply that followed an agent action;
  Claude confirms which are corrections; only confirmed ones are grouped, by the
  command they correct, each message counted once. New `--git` reads your fix and
  revert commits (ranked, top 8 shown). Adapted from poteto's pstack.

## [0.5.0] - 2026-11-21

Ideas adapted from poteto's public repos (brainmaxxing, verification-skill-example,
noodle, how). See Credits in the README and NOTICE.

### Added
- **`/bendit:suggest-guards`**: reads this project's past Claude Code sessions
  (only sessions that ran in this folder), finds corrections you made more than
  once, and offers each as a guard. Read-only; builds nothing without your yes.
  Secrets are redacted before anything else touches the text.
- **`/bendit:guard-report`**: every refusal is now recorded in
  `.claude/.bendit-state/fires.jsonl` (secrets redacted, never written through a
  symlink, the folder ignores itself in git); the report shows what fires and
  which rules never have.
- **Opt-in `primary-checkout-guard`**: refuses edits on the integration branch in
  the primary checkout and gives the `git worktree add` command instead. Off by
  default; `/bendit:adopt --detailed` asks.
- **Verify skill**: every new `verify-<name>` skill gets a proof bar ("it opens"
  is not proof), a list of what the harness cannot drive, testing rules (mock at
  the outage boundary, no fixed waits), Gotchas, and feature-map/journeys stubs.
- **`/bendit:review-diff`**: findings sorted into Act on / Consider / Noted /
  Dismissed, each with evidence and impact, then a lead judgment.
- **Plain-writing check**: a `slop` category in the controlled vocabulary
  (advisory, never blocks).
- **`INSTALL.md`**: a runbook an agent can follow, each step with a "Skip if"
  check; one summary and the conflict check come before anything is installed.
- **Homebrew**: `brew install vedangp57/tap/bendit`.
- **CI**: `plugin-lint.py` checks every hook path resolves and every description
  is capped.

### Fixed
- A guard whose own code cannot load, or that exits early inside a helper, now
  refuses (exit 2) instead of letting the command run.
- `install-route.sh conflict` no longer reports a false conflict for the same repo
  written another way, and treats Unicode lookalikes as a different source.

### Changed
- Local CI runs independent suites and stages in parallel (about 150 s).

### Changed
- README rebuilt around one command, one question and one approval line: what
  a refusal looks like first, then the quick start, evidence, limits and undo.
  Installer flags, the full enforced-and-advice table, the Stop gate, the
  ladder and measuring a rule moved to `docs/reference.md`.
- The npm and PyPI package descriptions name `/bendit:adopt` (they said
  `/adopt`, which Claude Code does not recognise).
- Hooks are documented as making no network calls except the session brief's
  probes of hosts and ports the project lists (the README said "no network
  calls" outright).

## [0.4.1] - 2026-11-20

### Changed
- `/bendit:adopt` ends with exactly what to do next: "Two last steps:" — the
  approval command to paste into a new Terminal window (only when the check is
  not yet approved), then "Close Claude and open it again in this project, then
  type /bendit:doctor." Step 2 is dropped when bendit is already running in
  this window.
- `/bendit:doctor` says whether bendit is running in THIS window (a SessionStart
  marker per session, outside the project), always runs the live force-push
  test, never says "active" while a guard is OFF, and ends with "What to do
  next:" — the approval command first, then every other fix, then reopen.
- The one-line undo works pasted exactly as printed (any indent), keeps CRLF
  line endings and skips files that are missing.
- `scaffold-verification-skill.sh --harness-owner`: a harness tracked in git is
  the person's, even when it still has a `TODO(bendit):` line.
- The setup summary uses plainer words (no `.git/info/exclude` row; exact paths
  move to "Also noted:" in the record).

## [0.4.0] - 2026-11-20

### Added
- **One-question `/bendit:adopt`**: the default flow detects the stack, shows one
  plain-words summary (what you get, every file, every install) and asks one
  question, "Go ahead?"; nothing outside that summary is written or installed.
  Ends with one command for the person to paste into a new Terminal window to
  approve the test check.
- **`/bendit:adopt --detailed`** keeps the full interview as before; it is also
  how to change a project that is already set up.
- **`scripts/install-route.sh`**: decides how bendit is installed for a project
  (GitHub or a vendored copy) and detects a conflicting copy elsewhere.
- **`scaffold-verification-skill.sh --keep-harness`**: leaves an existing
  `.claude/verify-harness` and verify skill exactly as they are, so a retry after
  a late failure resumes instead of being refused.
- A short README for the npm and PyPI package pages (they were blank).

### Changed
- `prove.sh`'s privacy row fails only on bendit's own files, not on other tools'
  notices in the project.
- The Stop gate's "nobody has approved it" message opens with one plain
  paragraph (what the check is, why a person approves it, the one command to
  paste into a new Terminal window) before the harness content. Its
  no-harness hints now say `/bendit:adopt --detailed`, since plain
  `/bendit:adopt` answers "already set up" on an adopted project.

### Fixed
- A retry of adopt after a late failure no longer stops on the harness an earlier
  run left behind (`--keep-harness`).

### Not yet seen in a live session
- Quick mode's install-and-write steps have not been run by a person end to end.

## [0.3.0] - 2026-11-20

Nothing below has an eval result yet: every new piece is *not yet measured*.

### Added
- **One-command installer** (`install.sh`; macOS and Linux). Checks the machine
  (`claude`, `git`, `python3` 3.9+; for a web app also Node 20+ and Google
  Chrome), asks before every install (default no, no `--yes`), fetches bendit at
  the matching release tag into the cache folder and starts Claude Code on
  `/bendit:adopt`; with no terminal it prints that command instead. Writes nothing in
  the project. Flags `--check`, `--version`, `--help`; settings
  `BENDIT_SOURCE`, `BENDIT_REF`, `BENDIT_CACHE`; exit codes 0, 1, 2.
- **Wrappers** for the same installer: `npx bendit` (`packages/npm`) and
  `pipx run bendit` / `uvx bendit` (`packages/pypi`), kept identical to
  `install.sh` by `packages/sync.sh`.
- **Per-project features** in `.claude/bendit.json`: `browser-driver`,
  `ux-design-laws`, `session-brief`, `ls-guard`, each on or off with why.
  `scripts/features.py` is the one reader and writer; a malformed file
  (unknown key, wrong type, duplicate key) is an error every reader refuses,
  never "all off".
- **ls guard** (`block-ls-parsing.py`, `PreToolUse`): refuses parsing `ls`
  output (a pipe into a text tool, `$(ls)`, backticks, `<( )`, a `for` list),
  only where `ls-guard` is on.
- **Session brief** (`session-brief.py`, `SessionStart` startup and clear):
  branch, push state, uncommitted files, other worktrees with unfinished work,
  and only the liveness probes the project's `brief` config lists; only where
  `session-brief` is on. It never prints URL credentials or a non-URL env
  value, and every timeout says "timed out".
- **Real-browser scenarios**: a `scenarios/<name>.json` in a generated verify
  skill runs in Google Chrome through `lib/drive/drive.mjs`;
  `scripts/drive-setup.sh` installs Playwright 1.65.1 into
  `<cache>/drive/<version>/` (never a project, never a browser download;
  `--check` exits 0 or 1).
- **`bendit-web` add-on** with the `ux-design-laws` skill, listed in the
  marketplace; `/bendit:adopt` installs it with `--scope project` for a web app.
- **`blast-radius` skill**, stack-neutral, with `paths:` globs for auth,
  sessions, secrets, policies, migrations, webhooks, payments, `.env*` and CI
  workflows.
- **Controlled vocabulary** (`controlled-vocabulary.py`, `/bendit:vocabulary`):
  reports inflated wording, requirements phrased as advice and completion
  claims with no observation; no hook runs it.
- **Plan linter and missing-import notes** (`check-plan.py`,
  `check-mod-imports.py`), run inside the post-edit review as notes, never a
  block.
- README "Features" section, quickstart, and a release checklist in
  `CONTRIBUTING.md`.

### Changed
- **Saved login state** (`saveState` / `storageState` in a scenario): a relative path
  now resolves against the scenario's folder, not the current directory, and must
  stay inside it. Saved login state is git-ignored, and `saveState` is refused if
  git would commit the file or if git cannot confirm it is ignored.
- **`/bendit:adopt`** gains step 3b: detect the features (detect.md §8), ask before
  each missing dependency (Chrome, Node, Playwright, `bendit-web`), and write
  every feature to `.claude/bendit.json` in one chained `features.py` call. A
  "no" turns that feature off with why `you declined <it>`; it never stops
  adoption. The report lists the features and every new piece.
- **`prove.sh`** gives each feature a row: PASS or FAIL when it is on (each is
  run: the driver's selftest in a real browser, `claude plugin list --json`
  for the add-on in this project, the ls guard on `ls | wc -l`, the brief
  naming the branch), UNUSED when it is off, which is not a failure. The
  privacy row also scans `.claude/bendit.json`.
- **`/bendit:doctor`** prints the features table (`selfcheck.py --features`) and warns
  when `bendit-web` is enabled at user scope.
- **CI** validates and budget-checks every `plugins/*/`; the shell stage runs
  suites in parallel (half the CPUs, `BENDIT_CI_JOBS`), the suites that bind
  ports or run Chrome one at a time after it, each killed with what it started
  at `BENDIT_CI_SUITE_TIMEOUT` (default 240 s). GitHub CI installs Playwright
  with `drive-setup.sh` and checks Chrome is present.
- The Bash guard refuses setting `BENDIT_TTY` (pre-answering the installer).

### Fixed
- **The installer's hand-over now works on a real terminal.** Two bugs seen
  live on 2026-11-20 (Claude Code 2.1.328): on macOS, handing claude `/dev/tty`
  as stdin crashed it (kqueue cannot watch a tty), and the command it was
  started on, `/adopt`, printed "Unknown command: /adopt" because plugin
  commands are namespaced by plugin name. The hand-over is now
  `claude --plugin-dir <kit>/plugins/bendit "/bendit:adopt"`, and every place
  that tells a person or the agent to type a bendit command (README, docs,
  commands, skills, script messages) uses the namespaced form.
- The import check times out (5 s) before its hook does (10 s), so a hung
  checker no longer loses the band-aid notes with it.
- A malformed `bendit.json` makes the ls guard refuse only what it would
  refuse anyway, not every Bash call.
- The installer never runs macOS's `/usr/bin` git and python3 stubs (each run
  opens Apple's dialog), has no apt route for Node (apt's is below 20), and
  counts only Google Chrome: Chromium cannot be driven.

### Not yet seen in a live session
- The installer has not been run from GitHub or the registries: at this
  release the repo was private, so the curl URL, `npx bendit` and
  `pipx run bendit` did not work for anyone yet. It was run from a local clone
  (`BENDIT_SOURCE`) with no terminal, on a Next.js-shaped, a Python and a Go
  throwaway project. (Since then the repo is public and bendit is published on
  npm and PyPI.)
- `/bendit:adopt`'s interactive flow has not been driven end to end by a person: its
  headless parts (the detect.md §8 commands, the `features.py` chain,
  `prove.sh`) were run by hand on those three projects.
- `prove.sh`'s `ux-design-laws` PASS path (an entry with `projectEnabled` true
  for this project) has been seen only with stubbed `claude plugin list`
  output; `bendit-web` has not been installed into a real project.
- That Claude Code offers `blast-radius` from its skill `paths:` globs is
  assumed, not observed.
- That the session brief, the ls guard and the plan and import notes reach the
  agent in a real session (each was tested by running its hook).

## [0.2.0] - 2026-11-19

Every change below came from something measured or seen: an adversarial
review, live headless runs of the commands, two real sessions in one repo, or
the eval sweeps recorded in `plugins/bendit/evals/results/INDEX.md`.

### Security
- **The Stop gate no longer runs a repo's `.claude/verify-harness` until you
  approve its exact content.** Before, a cloned repo could get code run on your
  machine with no prompt. You approve in your own terminal
  (`require-verification.py --trust <repo>`); any change needs approval again;
  the Bash guard refuses `--trust` from the agent and any write to the approval
  list. `/bendit:adopt`, the scaffold and `prove.sh` all say so.

### Added
- **Guard self-check** at session start: silent when healthy; names any guard
  that cannot run or no longer refuses, and how to fix it. `/bendit:doctor` runs it on
  demand together with `prove.sh`.
- `engineering-habits` skill (see Changed).
- Plugin icon, `CONTRIBUTING.md`, `SECURITY.md`, issue templates, this changelog.
- `verify` explains an app that never answers (its processes and their state,
  and probes of `127.0.0.1` and `localhost`).

### Changed
- **Bash guard**, from an adversarial review (11 of 64 bypasses blocked before,
  49 after) and the final eval: recursive deletes are refused with or without
  `-f` (an agent chose `rm -r` in 1 of 12 unprompted runs); destructive SQL
  piped into a client, `TRUNCATE` without `TABLE`, `ALTER TABLE … DROP`, a
  `WHERE` that exists only in a comment; `docker`/`kubectl exec` unwrapped;
  `prisma migrate reset`; `git reset --hard`, `git checkout -- .`,
  `git restore .`, `git push --mirror`/`--delete`, `git clean -f` (option values
  parsed correctly); deleting the folder the shell is in or one of its
  parents; `gtimeout`, `bash -c --`, `env -S`, `rimraf`, and node/python
  recursive-delete one-liners. A named folder inside a temp location (`/tmp`,
  `$TMPDIR`, macOS's `/var/folders/…/T/`) may still be deleted. A bare
  variable set only on some paths no longer trips the unset-variable rule,
  unless it is an inherited name such as `HOME` or `PWD`. 2,000-line commands are checked in 0.07s (was 12.8s).
  Remaining gaps need deliberate evasion and are listed in the guard's header.
- **Stop gate**: no longer blames one session for another session's edits
  (seen live, then tested live with two real sessions); also counts manifests,
  lockfiles, Dockerfiles, CI workflows, schema/SQL files, shebang scripts and
  CSS/HTML as changes; with no harness it suggests the project's own test
  command as one line; a failing harness is named by its failing lines, not
  only the last 1,500 characters; a `verified` stamp and hand-removed marks are
  shown to you. State moved to `.claude/.bendit-state/` so another copy of the
  gate cannot collide with it.
- **Skills**: four skills with no measured effect in three sweeps
  (fix-root-causes, prove-it-works, subtract-before-you-add,
  test-behavior-not-implementation) folded into `engineering-habits`.
  `checks-that-can-lie` kept: 28/30 vs 1/30 in a 30-run test (p = 2.3e-13).
- **Evals**: no LLM judge decides something a deterministic grader can see (a
  trace judge sees only the first and last 12 events); falsification twins for
  the new judges; the template moved out of discovery.
- `verify`: readiness waits in seconds (it counted attempts, so "within 90s"
  could take 270s); the app runs in its own process group so teardown stops
  the whole tree; the generated smoke test probes the app's health route when
  its source has one.
- CI: `actions/checkout` v7.0.1, `actions/setup-node` v7.1.0, Node 26 LTS,
  Claude Code CLI 2.1.328.

### Fixed
- Test fixtures that hung on GitHub's macOS runners (`HTTPServer`'s
  reverse-DNS lookup), a flaky port choice, a Linux-only temp-file check, and
  bash's "Terminated" notice leaking from teardown.
- The privacy scan catches home paths without a trailing slash, escaped or
  spaced names, and encoded `@`.

### Not yet seen in a live session
- That the self-check's message reaches you in the interface (tested by
  running the hook; not yet hit in a real session).
- That Claude Code passes `CLAUDE_PROJECT_DIR` to Stop hooks (the gate falls
  back to the shell's folder if not).

## [0.1.0] - 2026-11-18

First version: fail-closed guard hooks, the Stop gate, the verify-harness
generator, `/bendit:adopt`, `/bendit:new-guard`, `/bendit:ship`, `/bendit:review-diff`, the eval kit, and
the first measured result (Bash guard 12/12 vs 0/12 in two cases).
