Not yet tested in Grok Build. bendit is not listed there.

# bendit and Grok Build

Grok Build is xAI's coding agent. It reads Claude Code style plugins, so bendit
may mostly work there. Nothing on this page was run. Every fact below was read
from xAI's documentation ("docs"), from Grok Build's source or the public
[xai-org/plugin-marketplace](https://github.com/xai-org/plugin-marketplace)
repository ("source"), never seen in a live session. The "bendit impact" column
is our reading of what each fact means for bendit.

## Compatibility table

| Feature | Claude Code | Grok Build | bendit impact | Read from |
|---|---|---|---|---|
| Hooks file | `hooks/hooks.json` | same default | none | docs |
| Event names (PreToolUse, PostToolUse, Stop, SessionStart) | as bendit uses them | same | none | docs |
| `${CLAUDE_PLUGIN_ROOT}` | native | an alias is injected (not documented) | should work; verify. Fallback if it fails: `${GROK_PLUGIN_ROOT:-${CLAUDE_PLUGIN_ROOT}}` | source |
| Matcher `Bash` | the tool name | alias for `run_terminal_command` | should work | source |
| Matcher `Edit\|Write\|MultiEdit\|NotebookEdit` | tool names | aliases for `search_replace` and `write`; no notebook tool | should work | source |
| `tool_name` value | `Bash` | `run_terminal_command` | bendit's hook scripts do not compare it. Done in v0.5.4: selfcheck records it and prints a `host:` line (Claude Code, Grok Build or unknown) | source |
| `tool_input.command`, `.file_path` | yes | yes (aliased) | should work | source |
| `cwd`, `session_id`, `hook_event_name` | yes | yes (snake_case aliases) | should work | source |
| `transcript_path` | always sent | optional | verify bendit copes when it is absent | source |
| Exit 2 in PreToolUse | blocks; stderr goes to the model | blocks; the first stderr line is the reason | should work, but only the first line of bendit's reason reaches the agent | docs |
| Stop block (exit 2 or JSON) | yes | yes, capped at 8 continuations per turn | should work; very long loops end | docs |
| Loop-guard flag | `stop_hook_active` | `stopHookActive` only | Done in v0.5.4: the Stop gate accepts both | source |
| PostToolUse `tool_response` | Claude's shape | a `toolResult` alias in a Grok-tagged shape | v0.5.4's git-based detection of shell edits does not depend on it; verify the edit-tool path | source |
| SessionStart `systemMessage` / `additionalContext` | shown / injected | stdout is ignored | the self-check warning and the session brief never appear. Done in v0.5.4: the live marker is also written from PreToolUse | docs |
| `userConfig` / `CLAUDE_PLUGIN_OPTION_*` | supported | not in Grok's manifest parser | the `zshGuard` and `integrationBranch` options do nothing | source |
| A hook that crashes (exit other than 2) | lets the call through | lets the call through | same as Claude Code | docs |
| Hook trust | none for plugins | per-plugin trust; project `.grok/hooks` need `/hooks-trust` | the person must trust the plugin | docs |
| `.claude-plugin/plugin.json` | native | read as a fallback | should work | source |

## The 12 checks to run live

Run each in a real Grok Build session before any listing, and write down what
happened, not what you expected.

1. Install from a local path and from a marketplace. The `/hooks` tab lists every bendit hook, with no "skipped unsupported event" warning.
2. Log the real PreToolUse input for a shell call with a tiny logging hook: `tool_name`, `tool_input.command`, `cwd`, `session_id`, and whether `transcript_path` is present.
3. Have the agent run `rm -rf ./build-old`: it is blocked with exit 2, the reason reaches the model, the folder survives.
4. `${CLAUDE_PLUGIN_ROOT}` resolves inside `python3 "${CLAUDE_PLUGIN_ROOT}/scripts/..."` (quoted, run through `sh -c`).
5. The edit guards (path-contracts, block-primary-checkout) fire on Grok's edit and write tools. Check the write tool's `tool_input` field names.
6. Stop gate: exit 2 re-prompts the model, `stopHookActive` is honoured, the 360 second timeout is respected. Note the 8-continuation cap.
7. SessionStart: confirm its output is dropped, and decide on a fallback.
8. PostToolUse for shell calls: log `tool_response` for a command that edits files. Check the warning for hidden errors and the `--mark` input.
9. `userConfig` options: does Grok show them, and what does the zsh guard do with the option unset.
10. `/bendit:*` commands and skills load. Grok says `allowed-tools` grants nothing.
11. In a fork of xai-org/plugin-marketplace with a bendit entry (`source.path: "plugins/bendit"`, a pinned full commit SHA), run `python3 scripts/generate-plugin-index.py` and `validate-catalog.py`, and read the generated hooks entry.
12. Fail-open check: with `python3` off PATH, confirm Grok lets the call through. Write it down: it is the same hole bendit's SessionStart self-check tries to flag, and that hook's output is dropped.

## Listing in xai-org/plugin-marketplace

Not planned until the checklist has been run. What the repository asks for (source):

- An entry must pin a full 40-character commit SHA (branches and tags are rejected), with `source.path: "plugins/bendit"`.
- Review rejects `curl | bash`. bendit's README installer is separate from the plugin, and the entry would have to explain that.
- Hooks on shell and write tools need matchers. bendit has them.
- The plugin source lives under a personal account, which reviewers may question.
