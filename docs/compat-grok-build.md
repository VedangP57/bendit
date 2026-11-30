Not yet tested in Grok Build. bendit is not listed there.

# bendit and Grok Build

Grok Build is xAI's coding agent. It reads Claude Code style plugins, so bendit
may mostly work there. Nothing on this page was run. Every row below comes from
reading documentation and source, and from bendit's own code and tests, never
from a session in Grok Build. bendit is not listed in
[xai-org/plugin-marketplace](https://github.com/xai-org/plugin-marketplace),
and will not be until the checklist below has been run live.

## What is known from reading (not run)

| Area | What was read | What bendit does about it |
|---|---|---|
| Hooks and matchers | Hook events and tool matchers appear to alias to Grok Build's own names | Nothing yet; this is the first thing the checklist proves |
| Shell tool name | Grok Build calls its shell tool `run_terminal_command`, Claude Code calls it `Bash` | Done in v0.5.4: `selfcheck` records the tool name it saw and prints a `host:` line (Claude Code, Grok Build or unknown) |
| Stop payload | The loop-guard flag arrives as `stopHookActive`, not `stop_hook_active` | Done in v0.5.4: the Stop gate accepts either spelling |
| SessionStart output | Grok Build drops what a SessionStart hook prints | The start-of-session brief and self-check text may not be shown; v0.5.4 also writes the live marker from the first PreToolUse(Bash) hook, so the check does not depend on SessionStart output |
| `tool_response` shape | Differs from Claude Code's | Open: the PostToolUse recorders may not see what they expect until checked |

## The 12 checks to run live

Run each in a real Grok Build session with bendit installed. Write down what
happened, not what you expected.

1. The plugin installs and loads. Grok Build lists bendit and its hooks.
2. The PreToolUse hook fires for the shell tool (`run_terminal_command`), not only for `Bash`.
3. A dangerous command (`rm -rf ./build-old`) is refused, and the reason reaches the agent.
4. A guard that crashes or cannot load still refuses (fails closed), under Grok Build's hook runner.
5. The exit code and message of a refusal are read the way bendit expects (exit 2, reason on stderr).
6. `selfcheck` prints `host: Grok Build`, not `host: unknown`.
7. The live marker is written from the first PreToolUse(Bash) hook, with the tool name recorded.
8. The SessionStart hook runs. Note whether its output is shown, since it may be dropped.
9. The PostToolUse recorders read Grok Build's `tool_response` and record changed files.
10. The Stop gate refuses a turn that changed code without a passing check, and refuses only once per turn (`stopHookActive` honoured, no loop).
11. Slash commands (`/bendit:doctor`, `/bendit:adopt`) are found and run.
12. Skills load when relevant, and the plugin's files resolve through the plugin root variable.

Items 2 to 5 and 10 matter most: they are the ones that make bendit refuse
something. If any fails, bendit would not protect a Grok Build session, so say
so plainly rather than listing it as supported.
