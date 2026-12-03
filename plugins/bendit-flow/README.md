<h1 align="center">bendit-flow</h1>

<p align="center">
  <strong>Engineering discipline for AI-assisted development</strong><br>
  A Claude Code and Codex plugin that adds the engineering your AI skips: design docs before code, tests before implementation, quality gates before merging
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-lightgrey" alt="Platform: macOS and Linux">
  <a href="https://docs.anthropic.com/en/docs/claude-code"><img src="https://img.shields.io/badge/Claude%20Code-plugin-blueviolet" alt="Claude Code plugin"></a>
  <img src="https://img.shields.io/badge/Codex-plugin-111111" alt="Codex plugin">
</p>

<p align="center">
  <a href="#requirements">Requirements</a> &nbsp;·&nbsp;
  <a href="#installation"><b>Installation</b></a> &nbsp;·&nbsp;
  <a href="#project-setup">Project setup</a> &nbsp;·&nbsp;
  <a href="#your-first-run">First run</a> &nbsp;·&nbsp;
  <a href="#workflows">Workflows</a> &nbsp;·&nbsp;
  <a href="#commands">Commands</a> &nbsp;·&nbsp;
  <a href="#skills">Skills</a> &nbsp;·&nbsp;
  <a href="#learn-more">Learn more</a>
</p>

## What it is

AI coding tools are fast and careless: no design, no tests, no proof the change works. bendit-flow takes a task and a coding agent (Claude Code or Codex) and walks the agent through a workflow of stages until a pull request is open. Each stage has clear inputs, outputs and pass/fail checks, and every step is written to an event log.

```
Ticket → Workspace → Baseline → Design → Plan → Implement → Review → QA → Commit → PR → Retro
```

You type one command. The engine decides what comes next, checks each stage's result with code, and keeps the agent moving when nobody is watching. A workflow is a YAML file: bendit-flow ships four, and you can write your own ([Workflows](#workflows)). Each stage is a skill you can also call on its own inside a normal agent session ([Skills](#skills)).

bendit-flow is part of the public bendit repository. Installing it needs no GitHub account.

For the reasons behind the design, read the [bendit-flow guide](./docs/guide/README.md). [What it is, in 60 seconds](./docs/guide/02-what-it-is.md) is the one-minute version.

## Requirements

bendit-flow runs on macOS and Linux, arm64 and x64. The `bendit-flow` binary has no runtime of its own, but a run uses these tools. Install the ones you are missing, then let `bendit-flow doctor` confirm.

| Tool | Needed for | macOS | Debian / Ubuntu |
|---|---|---|---|
| Claude Code or Codex | the agent | `npm install -g @anthropic-ai/claude-code` or `npm i -g @openai/codex` | same |
| GitHub CLI, logged in | the PR stage | `brew install gh` | see [GitHub's Linux install page](https://github.com/cli/cli/blob/trunk/docs/install_linux.md) |
| git | the run works in a git worktree | `brew install git` | `sudo apt install git` |
| tmux 3.3 or newer | every agent session lives in a tmux window | `brew install tmux` | `sudo apt install tmux` on Ubuntu 24.04 or newer; 22.04 ships 3.2a, so build from source there |
| Bun | the scripts the `task` workflow's skills run | `brew install oven-sh/bun/bun` | `curl -fsSL https://bun.sh/install \| bash` |
| jq, curl | shell steps inside skills | `brew install jq curl` | `sudo apt install jq curl` |
| ffmpeg, agent-browser | the QA stage films proof of the feature | `brew install ffmpeg`, then `npm i -g agent-browser && agent-browser install` | `sudo apt install ffmpeg`, then the same npm commands |
| agent-device (optional) | the QA stage drives iOS and Android apps | `npm i -g agent-device@0.21.38 && agent-device doctor` | same |

## Installation

### 1. Install the binary and the plugin

bendit-flow is an add-on to bendit and needs it. bendit's own installer (`npx bendit`, or its `curl | bash` line) asks whether to add bendit-flow too; the answer is No unless you type `y`. To install bendit-flow on its own, run its installer from the release you want:

```bash
curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/v0.6.0/plugins/bendit-flow/install.sh | sh
```

The installer downloads the `bendit-flow` binary for your OS and CPU from the public release, checks it against the release's `checksums.txt` (a mismatch installs nothing and leaves any installed binary as it was), puts it in `~/.bendit-flow/bin`, adds that folder to `PATH` in `~/.zshrc`, `~/.bashrc` or `~/.profile` (whichever matches your shell), and installs the bendit-flow plugin into every agent it finds (`claude`, `codex`). The plugin comes from bendit's marketplace, which bendit itself installs from: on Claude, bendit-flow adds it when it is missing and never removes it. That marketplace is not pinned to a release, so **Claude installs track the latest release**: with Claude, the installer and `bendit-flow update` install only the version on bendit's main branch, and refuse any other before changing anything. Codex has its own marketplace holding only bendit-flow, pinned at the binary's release; an update re-pins it.

Options, set as environment variables before the command:

- `BENDIT_FLOW_VERSION=v0.6.0` installs one exact release instead of the newest. With Claude it must be the latest release; an older one is for Codex only (`BENDIT_FLOW_AGENTS=codex`).
- `BENDIT_FLOW_AGENTS=claude` limits the plugin install to one agent.

#### Or with Homebrew or npm

Both install only the binary; then install the plugin:

```bash
brew install VedangP57/tap/bendit-flow      # or: npm i -g bendit-flow
bendit-flow plugin install                       # every agent found on PATH; --agent claude limits it
```

### 2. Check it

Open a new shell, then:

```bash
bendit-flow --version
bendit-flow doctor
```

The doctor prints one row per check marked `OK`, `WARN` or `FAIL`, with the first fix step beside each. Fix every `FAIL`. A `WARN` costs you the one stage it unblocks (for example, no `ffmpeg` means no filmed QA proof).

### 3. Codex only: merge the config

Codex needs subagent concurrency and the bendit-flow permissions profile in its config:

```bash
mkdir -p ~/.codex
cat references/codex-config.toml >> ~/.codex/config.toml
```

Tool names differ between Claude Code and Codex. The mapping is in [references/codex-tools.md](./references/codex-tools.md).

### Upgrading

Run the install command again, or:

```bash
bendit-flow update                    # newest stable release; the plugin moves with it for every agent on PATH
bendit-flow update --agent claude     # move the plugin for claude only (repeat --agent for several)
bendit-flow update --pre-release      # release candidates too
```

On a curl install, `bendit-flow update` swaps the binary in place, and the new binary's plugin install writes the `bendit-flow-remote` shortcut beside it, so an update from any version leaves the same files a fresh install does. On a Homebrew or npm install, `bendit-flow update` runs `brew upgrade bendit-flow` or `npm install -g bendit-flow@latest` (`@next` with `--pre-release`; Homebrew has stable releases only) and then does the same plugin move. After a plain `brew upgrade` or `npm i -g`, run `bendit-flow plugin install` yourself.

`bendit-flow update` needs no GitHub login. A running server keeps running the old version, and `bendit-flow update` never restarts it: it prints a warning asking you to. If bendit-flow started the server for you, run `bendit-flow server restart`; if something else runs it, such as systemd, restart it there. Until then every command that needs the server prints `warning: this CLI is B, the bendit-flow server is A` and carries on, except `bendit-flow run`, `bendit-flow resume` and `bendit-flow retry`: they stop and ask for the restart, because a server of another version refuses the run at its plugin check. A restart leaves the tmux sessions running.

The binary and the plugin always ship at the same version, and `bendit-flow doctor` and `bendit-flow run` stop when they differ. `bendit-flow plugin install` puts the plugin back at the binary's version. Agent sessions that are already open keep the old skills until `/reload-plugins` or a restart.

## Project setup

Do this once per repository.

1. **Add the config.** Create `orchestrate.config.yaml` at the repository root. It names the baseline command, the worktree layout, and each package's typecheck, lint and test commands. This repo's own [orchestrate.config.yaml](./orchestrate.config.yaml) is a working example.

   ```yaml
   version: 2
   baseline: bun run check
   workspace:
     layout: mono
     path: .worktrees/{{ branch }}
     baseBranch: main
     setup: bun install
   packages:
     app:
       path: .
       runner: bun
       commands:
         typecheck: bun run typecheck
         lint: bun run lint
         testAll: bun test
         testFile: bun test {FILE}
   ```

2. **Add secrets, if you need them.** Put `LINEAR_API_KEY` or `ASANA_API_KEY` in a `.env` file at the repository root if your prompts name tickets. Slack notifications need `SLACK_BOT_TOKEN` and `SLACK_CHANNEL_ID`. A plain prompt needs neither.

3. **Ignore run output.** Add `.bendit-flow/` to `.gitignore`. Run artifacts land there.

4. **Check the project.**

   ```bash
   bendit-flow doctor --workflow task
   ```

   This runs the machine checks plus the ones the `task` workflow declares.

## Your first run

Start in the repository you set up:

```bash
bendit-flow run task --prompt "Add rate limiting to the API"
```

`bendit-flow run` starts the bendit-flow server, opens an agent session in tmux, and hands it the task. It prints the run id, an attach command and the run's page URL, opens that page in your browser, and puts your terminal inside the agent's session. Detach with `Ctrl-\` (bendit-flow's tmux has no prefix key, so every other key reaches the agent); pass `--no-attach` to keep your terminal from the start.

When it finishes you have:

- a branch in a worktree under `.worktrees/`, with tidy conventional commits;
- an open pull request with a visual change outline and a proof report;
- a folder `.bendit-flow/RUN_NAME/` holding the design, the plan, the baseline, the QA proof and the full event log;
- a retro report that says what bendit-flow itself should do better next time.

To watch a run later:

```bash
bendit-flow attach RUN_NAME    # the agent's terminal; detach with Ctrl-\
bendit-flow view RUN_NAME      # reopen the run's page in the browser
```

[One task, end to end](./docs/guide/05-one-task-end-to-end.md) follows a real run hop by hop and names the code behind each one.

## Run several tasks

Runs started together run side by side, each in its own session and worktree. To run tasks one after another instead, start each later one with `--after`: it is queued, and the server starts it only once the run it names completes. `--after` takes a run id or the name of a run in the same project, queued or not.

Two lanes, each one task after another:

```bash
# lane 1
bendit-flow run task --name issue-101 --prompt "Fix issue #101" --no-attach
bendit-flow run task --name issue-102 --prompt "Fix issue #102" --after issue-101
bendit-flow run task --name issue-103 --prompt "Fix issue #103" --after issue-102

# lane 2, beside lane 1
bendit-flow run task --name issue-201 --prompt "Fix issue #201" --no-attach
bendit-flow run task --name issue-202 --prompt "Fix issue #202" --after issue-201
```

A queued run prints its id and `queued, after r-…`, and shows that way in `bendit-flow ls` and on the dashboard. Several runs may wait on the same run. If the run it waits on fails, is cancelled, is removed or never starts, the queued run does not start, and `ls` and the dashboard say why; every run queued after it stops the same way. While the run it waits on has lost its agent session, the queued run keeps waiting and says so: resume that run and the lane goes on. Take a queued run out of the queue with `bendit-flow rm r-…`.

A run whose agent session sits at one of Claude's dialogs (a trust screen, a permission prompt) for more than 30 seconds shows under the dashboard's Needs you tab and in `bendit-flow ls`, with the dialog's first line and the attach command. bendit-flow never answers a dialog; attach and answer it yourself.

## Workflows

A workflow is a YAML file of nodes. bendit-flow ships seven, `task`, `quick`, `regression`, `skill`, `pr-fix`, `test-audit`, the weekly unattended test audit, and `test-audit-apply`, which applies the audit fixes people accept. A bare name runs a shipped one, else one from the folder your config's `workflowPath` names; a path, or a name ending in `.yaml` or `.yml`, runs a file from your project. `bendit-flow orchestrate workflows` lists them all with their descriptions.

### task: the full pipeline

[workflows/task.yaml](./workflows/task.yaml) runs twelve stages. Each one is a skill under `skills/`.

| Stage | What it does | What it needs |
|---|---|---|
| `ticket-fetcher` | Turns your prompt into the task. A plain prompt passes through unchanged; a Linear or Asana URL or key is fetched into a ticket bundle. | `LINEAR_API_KEY` or `ASANA_API_KEY` in `.env`, only for a ticket |
| `create-workspace` | Creates the run's branch in a worktree under `.worktrees/`. | the `workspace` block in the config |
| `baseline` | Runs the config's `baseline` command and saves the result, so later stages know what was already broken. | the `baseline` command in the config |
| `design` | Reads the code, asks you about the choices that change the shape of the build, writes a one-page `design.md` you approve. | you, at the terminal and in the browser |
| `planning` | Turns the design into phases, each change written as a diff with its test scenarios, in `plan.md`. You approve it. | you |
| `implement` | Builds each phase test-first and commits it. Independent phases run in parallel. | each package's commands in the config |
| `fix` | Fixes a list from qa or code-review test-first, one commit per item, and records what happened to each. Runs inside the qa and review loops. | each package's commands in the config |
| `code-review` | Five reviewer personas read the diff in parallel. If they ask for changes, `fix` repairs them and the personas re-check only the fix commits, up to 2 passes. | nothing extra |
| `qa` | Drives the feature in a browser or a terminal, films the proof, and writes a proof report. A `FAIL` sends the bugs to `fix`, up to 4 rounds. | `agent-browser`, `ffmpeg` |
| `git-commit` | Squashes the branch, then regroups the changes into conventional commits. Skipped when QA ended `BLOCKED` (it could not verify the change). | git |
| `visual-pr` | Pushes the branch and opens a pull request with a visual change outline and the proof. Skipped with `git-commit`. | `gh`, logged in |
| `retro` | Audits the run's transcripts and writes a ranked report of bendit-flow's own defects. Runs after a failed stage too. | nothing extra |

`ticket-fetcher` is optional in practice. With a plain prompt it changes nothing. Your own workflow can drop it and pass `{{ inputs.prompt }}` straight to `create-workspace`, as the example below does.

### quick: small tickets, fast execution

[workflows/quick.yaml](./workflows/quick.yaml) runs `ticket-fetcher → create-workspace → implement → review loop (code-review, fix) → git-commit → visual-pr`. There is no baseline, design, planning or QA stage, so it asks you nothing up front and films no proof of the change.

```bash
bendit-flow run quick --prompt "Rename the Customer.fullName getter to displayName"
```

Pick `quick` when you already know what the change is and could describe it to a colleague in two sentences: a rename, a copy change, a small bug with an obvious fix. Pick `task` when the change needs decisions, touches more than one part of the system, or must be verified in the running app.

### regression: tests for a flow that already works

[workflows/regression.yaml](./workflows/regression.yaml) runs `ticket-fetcher → create-workspace → find-factors → write-scenarios → baseline → write-regression-tests → review loop → git-commit → visual-pr → retro`. `find-factors` lists what changes the flow's behavior as a checklist, and in the run's page you untick the factors to leave out; `write-scenarios` writes scenarios for the rest as a checklist, and you untick the ones to leave out and approve; `write-regression-tests` writes and pushes the tests. The review loop runs `review-regression-tests` against the scenarios and the testing standard; while it finds problems, `write-regression-tests` fixes them and it reviews again, at most twice.

```bash
bendit-flow run regression --prompt "Signing up with an email invite"
```

Pick `regression` when the code already does the right thing and you want tests that keep it that way. It changes no product code.

### skill: write or edit an agent skill

[workflows/skill.yaml](./workflows/skill.yaml) runs `skill-author → audit loop (skill-audit, skill-fix)` on the `high` tier, which it maps to `claude-fable-5-1` at high effort. `skill-author` plans the skill from Anthropic's skill-creator steps and Matt Pocock's writing-for-agents rules, shows you the plan, and writes the skill so any agent can run it. Each audit pass checks it against a rubric; while blockers or majors remain, `skill-fix` fixes them, at most twice.

```bash
bendit-flow run skill --prompt "Pull every table out of a PDF into CSV files"
bendit-flow run skill --prompt "..." --input scope=user --input folder=.agents
bendit-flow run skill --prompt "..." --input path=~/tools/skills
bendit-flow run skill --prompt "Also handle scanned PDFs" --input skill=pdf-tables
bendit-flow run skill --prompt "Make it a bendit-flow stage" --input skill=pdf-tables --input bendit-flow=true
```

To edit, pass `skill` as the skill's folder or name, or name the skill in the prompt. A name is looked up in `.agents/skills` and `.claude/skills`, in the repo and then in your home folder; if it matches more than one, `skill-author` asks which. An edit changes only what the prompt asks for. Skills inside a plugin cache are never edited.

With `bendit-flow=true`, or a prompt that asks for it, the skill becomes a bendit-flow stage: `skill-author` works out its contract (`outputs`, `produces`, `consumes`, `verifiers` and the rest) from what the skill does, writes the schema and verifier modules with their tests, and runs `bendit-flow verify` on a one-node workflow until the contract loads. A skill that already is a stage stays one, and the audit checks its contract too.

A new skill with no `path` goes to `FOLDER/skills/NAME` in the repo (`scope=project`) or in your home folder (`scope=user`), where `FOLDER` is `.agents` or `.claude`. Whatever you leave out, `skill-author` asks in the same question as the plan. A `path` overrides both. The workflow writes evals but never runs them.

### pr-fix: pick up an open pull request

[workflows/pr-fix.yaml](./workflows/pr-fix.yaml) runs `pr-triage → create-workspace → resolve-merge-conflict → design → planning → implement → review loop → qa loop → pr-reply` on the pull request's own branch. It never opens a branch of its own and never force-pushes. Start it from a terminal, or with a `/bendit-flow` comment on the pull request once the repo has the Action in [.github/workflows/bendit-flow.yml](./.github/workflows/bendit-flow.yml) (see the setup guide).

```bash
bendit-flow run pr-fix --input pr=42 --prompt "fix the review comments and the conflict"
```

### Write your own

Put a file in your project, check it, run it:

```yaml
# my-flow.yaml
name: my-flow
inputs:
  prompt: { type: string, required: true }
nodes:
  - id: create-workspace
    type: agent
    stage: create-workspace
    input:
      request: "{{ inputs.prompt }}"
  - id: implement
    type: agent
    stage: implement
    dependsOn: [create-workspace]
    input:
      workspace: "{{ nodes.create-workspace.output }}"
      task: "{{ inputs.prompt }}"
  - id: review
    type: agent
    stage: code-review
    dependsOn: [implement]
    input:
      workspace: "{{ nodes.create-workspace.output }}"
```

```bash
bendit-flow verify ./my-flow.yaml                     # compile it and print the first error
bendit-flow doctor --workflow ./my-flow.yaml          # also run the checks it declares
bendit-flow run ./my-flow.yaml --prompt "…"
```

Every node has an `id`, an `input`, and optionally `dependsOn`, `when` (an expression that skips the node when false), `allowFailure` and `always`. The node types:

- `agent`: the agent runs a `stage` (a shipped or project skill) or a free `prompt`. `tier` picks the model. `mode: subagent` hands it to a subagent on that tier, so its work stays out of the session's context. A stage that starts its own subagents (implement, code-review, design, planning) runs inline.
- `exec`: runs a `script` with `runtime: sh` or `bun`, or calls `functionName` from a TypeScript `module`. `mode: background` lets it run alongside later nodes.
- `loop`: repeats its `nodes` `until` an expression is true, at most `maxIterations` times.
- `switch`: evaluates an `expression` and runs the `nodes` of the matching case, else `default`.
- `include`: runs another `workflow` file in place.
- `context`: gives the agent a fresh context, `action: new` or `action: compact`.
- `wait`: pauses for `durationMs`.

[demo-workflows/](./demo-workflows/) has a small workflow for each: `kitchen-sink.yaml` uses every node type, `step-demo.yaml` is all `exec` and `wait`, `context-demo.yaml` shows `context`, and `ticket-demo.yaml` adds a ticket provider of your own.

### Run without the notifier

To run with a project's Slack notifier turned off, pass a local config:

```bash
printf 'version: 2\nnotifier: { enabled: false }\n' > /tmp/bendit-flow-local.yaml
bendit-flow run task --prompt "…" --config /tmp/bendit-flow-local.yaml
```

## Commands

| Command | What it does |
|---|---|
| `bendit-flow run WORKFLOW` | Start a run. `--prompt TEXT` (when the workflow takes one), `--name`, `--input KEY=VALUE` (repeatable), `--config FILE`, `--no-attach`, `--no-open`, `--after RUN` (queue it until that run completes) |
| `bendit-flow attach [NAME]` | Attach to a run's agent terminal. `--run-id ID` (or the id as NAME), `--print` |
| `bendit-flow view [NAME]` | Open a run's page in the browser. `--run-id ID`, `--print` |
| `bendit-flow pack [NAME]` | Zip a run's `.bendit-flow/NAME` folder into `.bendit-flow/NAME.zip` and print the zip's path. `--run-id ID` |
| `bendit-flow ls` | List runs, newest 20 first, across every project. `--limit N`, `--all`, `--project NAME`, `--status S1,S2`, `--json`; works with `--remote` |
| `bendit-flow verify WORKFLOW` | Compile a workflow and print the first error |
| `bendit-flow doctor` | Check the tools, repository and config a run needs. `--json`, `--workflow NAME_OR_PATH` |
| `bendit-flow login --server SERVER_URL` | Sign in to a shared server: approve a code in the browser, then save `BENDIT_FLOW_SERVER_URL` and `BENDIT_FLOW_SERVER_TOKEN` to `~/.bendit-flow/.env`. `--no-open` prints the page's address without opening it; needs no `--remote` |
| `bendit-flow logout` | Revoke this machine's token on the server and remove it from `~/.bendit-flow/.env` |
| `bendit-flow server start \| status \| stop \| restart` | Manage the local server. `start` runs it in the foreground; `restart` stops it if it is running and starts it in the background. Stopping it leaves tmux sessions running |
| `bendit-flow update` | Install the newest release, move the plugin to it for every agent on PATH, and warn when a running server needs a restart. `--agent NAME` (repeatable) limits it, `--pre-release` |
| `bendit-flow plugin install` | Reinstall the plugin at the binary's version for every agent on PATH. `--agent NAME` (repeatable) limits it |
| `bendit-flow uninstall` | Remove bendit-flow from this machine. `--plugin`, `--no-plugin` |
| `bendit-flow types` | Write the SDK's type files to `.bendit-flow/types/` for your editor |
| `bendit-flow claude` / `bendit-flow codex` | Open an agent session by hand with the bendit-flow plugin loaded |
| `bendit-flow orchestrate …` | Called by skills during a run, not typed by hand |

## Skills

Each skill is a folder under `skills/`. In Claude Code every one is a slash command, `/bendit-flow:NAME`. In Codex it is `$NAME`. Both work inside any session, with or without a run. Click a name for its README.

| Skill | What it does |
|---|---|
| [design](./skills/design/README.md) | Reads the code, asks you the questions that shape the build, writes a one-page design you approve |
| [planning](./skills/planning/README.md) | Turns an approved design into phases, each change as a diff with its test scenarios |
| [implement](./skills/implement/README.md) | Builds a change or a plan test-first and commits each phase |
| [fix](./skills/fix/README.md) | Fixes a list another stage found, test-first, one commit per item |
| [tdd](./skills/tdd/README.md) | The RED-GREEN-REFACTOR cycle `implement` follows |
| [code-review](./skills/code-review/README.md) | Five reviewer personas read a diff; in a run a separate fix pass repairs and they re-check it |
| [refactor](./skills/refactor/README.md) | Assesses code for extraction, simplification and naming, then applies the changes |
| [code-quality](./skills/code-quality/README.md) | Strict types, immutability, pure functions, early returns; the rules every coding skill follows |
| [qa](./skills/qa/README.md) | Drives the feature, films the proof, writes the proof report |
| [git-commit](./skills/git-commit/README.md) | Groups a dirty tree into conventional commits with hunk-level staging |
| [visual-pr](./skills/visual-pr/README.md) | Creates or updates a PR with a visual change outline and validation evidence |
| [resolve-merge-conflict](./skills/resolve-merge-conflict/README.md) | Resolves a stopped merge or rebase, or a conflicting PR, by recovering each side's intent; pr-fix's merge stage |
| [pr-triage](./skills/pr-triage/README.md) | Reads an open pull request and turns the prompt into the work list pr-fix builds from |
| [pr-reply](./skills/pr-reply/README.md) | Posts pr-fix's one free-text reply on the pull request: what was done, or which step failed |
| [test-audit](./skills/test-audit/README.md) | Finds broken, flaky, slow and redundant tests, then proposes and applies a cleanup plan |
| [run-tests](./skills/run-tests/README.md) | Runs each repo's suite three times and once with coverage for the weekly test audit |
| [test-duplicates](./skills/test-duplicates/README.md) | Finds tests added in the audit's period that duplicate another test, each with its keeper |
| [audit-sort](./skills/audit-sort/README.md) | Turns the test audit's findings into results with proof and a fix |
| [audit-publish](./skills/audit-publish/README.md) | Builds the test audit's metrics and results and publishes them |
| [learn](./skills/learn/README.md) | Turns a correction into a short learning in `docs/learnings/` after you pick between fixes, and logs every proposal |
| [adr](./skills/adr/README.md) | Records one architecture decision in `docs/adr/` and adds it to the index |
| [retro](./skills/retro/README.md) | Audits a finished run's transcripts and writes a ranked report of bendit-flow defects |
| [ticket-fetcher](./skills/ticket-fetcher/README.md) | Fetches a Linear or Asana ticket into a bundle the other stages read |
| [create-workspace](./skills/create-workspace/README.md) | Creates the run's branch and worktree |
| [baseline](./skills/baseline/README.md) | Records the project's checks before any code changes |
| [writing-style](./skills/writing-style/README.md) | How every document a person reads is written: reports, PR bodies, READMEs |
| [orchestrate](./skills/orchestrate/README.md) | Drives a run from inside the agent session. The server starts it; you never type it |
| [run](./skills/run/README.md) | Starts a bendit-flow run from inside your session: picks the workflow, builds the inputs, launches `bendit-flow run` |

## Uninstall

```bash
bendit-flow uninstall               # asks whether to remove the plugin from claude and codex too
bendit-flow uninstall --plugin      # remove the plugin without asking
bendit-flow uninstall --no-plugin   # keep the plugin without asking
```

This stops the bendit-flow server, deletes `~/.bendit-flow` (the binary, the run registry and the server log), and removes the `PATH` line the installer added to `~/.zshrc`, `~/.bashrc` or `~/.profile`. Run folders inside your projects stay, and so do running tmux sessions. Without a terminal to answer the question, the plugin stays. A Homebrew or npm install keeps its binary; finish with `brew uninstall bendit-flow` or `npm rm -g bendit-flow`.

## Extending bendit-flow

A project can extend bendit-flow without forking it: replace one of a shipped skill's scripts, react to run events with its own subscribers, add a ticket provider, or add a stage of its own. These are TypeScript files in your project that import `@bendit-flow/sdk` and `zod`; the binary answers both imports itself, so you install neither. For your editor, run `bendit-flow types` and add the path mapping it prints to `tsconfig.json`. [How to change it](./docs/guide/08-how-to-change-it.md) has one recipe per kind of change.

## Learn more

- [The bendit-flow guide](./docs/guide/README.md): why it exists, what it is, the core principles, the architecture, and one task followed end to end.
- [GLOSSARY.md](./GLOSSARY.md): the project's words, one line each.
- [docs/adr/INDEX.md](./docs/adr/INDEX.md): every architecture decision and why.

## Contributing

Bug reports and pull requests are welcome. [CONTRIBUTING.md](./CONTRIBUTING.md) covers the dev setup, the checks to run, and how releases are cut.

## Inspiration

The skills and CLAUDE.md in this repo were heavily inspired by these projects:

- [obra/superpowers](https://github.com/obra/superpowers): the primary reference for many of the skills here (TDD, code quality, planning, brainstorm, refactor, testing, and more).
- [coelhoxyz/claude-code-global-config](https://github.com/coelhoxyz/claude-code-global-config): inspired the global CLAUDE.md structure and approach to shaping Claude Code's behavior across projects.
- [abhishekray07/claude-md-templates](https://github.com/abhishekray07/claude-md-templates/blob/main/global/CLAUDE.md): another reference for CLAUDE.md patterns, particularly around workflow preferences and coding style directives.
- [citypaul/.dotfiles/claude](https://github.com/citypaul/.dotfiles/tree/main/claude/.claude): a well-organized Claude Code configuration that served as a reference for the overall repo layout and settings.
