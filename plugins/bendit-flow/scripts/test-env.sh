#!/bin/bash
# Runs a test command with the person's credentials out of reach, set before bun starts (bun
# resolves a command name with the PATH it started with, not the one a preload sets):
#   * scripts/fake-keychain first on PATH: fake `security`, `secret-tool` and `gh` (the real
#     `gh auth status` reads the GitHub token from the keychain), and the keychain paths bendit-flow
#     reads (BENDIT_FLOW_SECURITY_BIN, BENDIT_FLOW_SECRET_TOOL_BIN, BENDIT_FLOW_GH_BIN) pointing at
#     them, each call logged in $FAKE_LOG;
#   * git with a config of its own (a test name and email, for the tests' commits), no
#     system config, so no credential helper, and no prompt;
#   * no GitHub token from the environment.
# scripts/test-preload.ts refuses to run without this. Usage: scripts/test-env.sh bun test ...
set -u
here="$(cd "$(dirname "$0")" && pwd)"
fakes="$here/fake-keychain"
cfg="$(mktemp "${TMPDIR:-/tmp}/bendit-flow-gitconfig.XXXXXX")"
printf '[user]\n\tname = %s\n\temail = %s\n[commit]\n\tgpgsign = false\n' \
  "bendit-flow test" "test@example.invalid" > "$cfg"
export PATH="$fakes:$PATH"
export BENDIT_FLOW_SECURITY_BIN="$fakes/security" BENDIT_FLOW_SECRET_TOOL_BIN="$fakes/secret-tool"
export BENDIT_FLOW_GH_BIN="$fakes/gh"
# Every fake appends its argv here, for the whole run; kept afterwards, so a run can be checked.
export FAKE_LOG="${FAKE_LOG:-$(mktemp "${TMPDIR:-/tmp}/bendit-flow-fake-calls.XXXXXX")}"
# The latest bendit-flow version is read from the public repo; no test may reach it. Port 9 on
# loopback refuses at once, so a test that forgets its own fake fails instead of going online.
export BENDIT_FLOW_MAIN_URL="${BENDIT_FLOW_MAIN_URL:-http://127.0.0.1:9/plugin.json}"
export GIT_CONFIG_GLOBAL="$cfg" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
"$@"; code=$?
rm -f "$cfg"
echo "test-env: fake credential-tool calls logged in $FAKE_LOG" >&2
exit "$code"
