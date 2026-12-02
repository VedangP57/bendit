#!/usr/bin/env bash
# OWNER STEP: the bendit-flow smoke, one command. It runs the REAL claude
# (through bendit-flow, in tmux), so it costs usage and is never run by an
# agent or CI. Everything else about it is checked offline by
# plugins/bendit/scripts/flow-bench.test.sh.
#
#   bash plugins/bendit/evals/bench/flow-smoke/run.sh
#
# What it does:
#  1. Makes a scratch repo in a new temp folder: fixtures/repo (a tiny Python
#     module, its orchestrate.config.yaml) committed on main, with a local
#     bare repo as origin (nothing leaves this machine).
#  2. Writes flow/quick-no-pr.yaml into it: the shipped
#     plugins/bendit-flow/workflows/quick.yaml with its PR node (visual-pr)
#     and its gh doctor check cut off (grade_smoke.py cut-workflow refuses a
#     quick.yaml of another shape). Opening a PR needs a GitHub repository
#     and is a publish, so the smoke stops at a PR-ready branch.
#  3. `bendit-flow run flow/quick-no-pr.yaml --prompt <fixtures/prompt.txt>
#     --no-attach --no-open --allow-trust-writes`, then waits for the run to
#     end (completed, failed, cancelled or blocked), at most
#     FLOW_SMOKE_TIMEOUT seconds (default 3600). Watch it with the
#     `bendit-flow attach` line it prints.
#     --allow-trust-writes is needed because nobody is at the terminal to
#     answer Claude's "trust this folder?" dialog in a run started this way.
#     It lets bendit-flow write ONE entry into your Claude config: trust for
#     this run's temp scratch folder (and Claude's one-time first-run flags).
#     It is given only to this scratch run, and the entry is harmless once the
#     temp folder is gone.
#  4. Saves what bendit-flow's own CLI says about the run
#     (`orchestrate get` -> state.json, `orchestrate events` -> events.json)
#     and grades it with grade_smoke.py (see its header for the checks).
#  5. Removes the run (`bendit-flow rm`, which closes its tmux session) and
#     the scratch project bendit-flow added for it, and, if the bendit-flow
#     server was not running before, stops it. Set FLOW_SMOKE_KEEP=1 to keep
#     the finished run, its project and the server.
#  On Ctrl-C (INT), TERM or HUP, and on any exit, a trap stops the run first:
#  it kills the run's tmux session(s) on bendit-flow's tmux socket (those
#  started in the scratch repo), so no Claude session keeps spending, then
#  removes the run and the project and stops a server it started. It runs
#  once; FLOW_SMOKE_KEEP does not keep a run that was interrupted.
#
# Exit: 0 PASSED, 1 FAILED, 2 could not run or grade. The temp folder (the
# scratch repo, state.json, events.json, grade.txt, summary.json) is kept and
# printed; summary.json holds no local path.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../../../.." && pwd)"
QUICK="$ROOT/plugins/bendit-flow/workflows/quick.yaml"
say() { printf 'flow smoke: %s\n' "$*"; }
die() { printf 'flow smoke: %s\n' "$*" >&2; exit 2; }

# Refuse before making anything.
for tool in bendit-flow tmux git python3; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is not on PATH; install it (bendit-flow doctor lists what a run needs) and run this again"
done
[ -f "$QUICK" ] || die "no $QUICK"
TIMEOUT="${FLOW_SMOKE_TIMEOUT:-3600}"
case "$TIMEOUT" in ''|*[!0-9]*) die "FLOW_SMOKE_TIMEOUT must be a number of seconds" ;; esac

T="$(mktemp -d "${TMPDIR:-/tmp}/bendit-flow-smoke.XXXXXX")" || die "cannot make a temp folder"
T="$(cd "$T" && pwd -P)"
# The run, the scratch repo's folder and so the bendit-flow project it is added as all take this
# name, so a second smoke never meets the first one's project.
NAME="flow-smoke-$(date -u +%Y%m%d%H%M%S)"
REPO="$T/$NAME"
say "bendit-flow $(bendit-flow --version 2>/dev/null || echo '(version unknown)'), run $NAME, files in $T"

mkdir -p "$REPO/flow" && cp -R "$HERE/fixtures/repo/." "$REPO/" && mv "$REPO/gitignore" "$REPO/.gitignore" || die "cannot copy the seed repo"
python3 -I -B "$HERE/grade_smoke.py" cut-workflow "$QUICK" > "$REPO/flow/quick-no-pr.yaml" || exit 2
( cd "$REPO" && git init -q -b main && git add -A \
  && git -c user.name="flow smoke" -c user.email=flow-smoke@example.invalid -c commit.gpgsign=false \
       commit -q -m "chore: seed the smoke repo" \
  && git init -q --bare "$T/origin.git" && git remote add origin "$T/origin.git" && git push -q origin main ) \
  || die "cannot set up the scratch repo's git"

server_was_running=0
bendit-flow server status >/dev/null 2>&1 && server_was_running=1

SOCKET="${BENDIT_FLOW_TMUX_SOCKET:-bendit-flow}"
POLL="${FLOW_SMOKE_POLL:-20}"
cleaned=0 interrupted=0 sleeper=""

# The run's tmux sessions: those on bendit-flow's socket that started in the scratch repo.
stop_sessions() {
  local name path
  tmux -L "$SOCKET" list-sessions -F '#{session_name}	#{session_path}' 2>/dev/null |
    while IFS='	' read -r name path; do
      case "$path" in "$REPO"|"$REPO"/*)
        tmux -L "$SOCKET" kill-session -t "$name" >/dev/null 2>&1 && say "stopped tmux session $name" ;;
      esac
    done
}

cleanup() {
  [ "$cleaned" = 1 ] && return
  cleaned=1
  [ -n "$sleeper" ] && kill "$sleeper" 2>/dev/null
  if [ "$interrupted" = 0 ] && [ "${FLOW_SMOKE_KEEP:-0}" = 1 ]; then
    say "kept the run, its project and the server (FLOW_SMOKE_KEEP=1): from $REPO, bendit-flow rm $NAME, then bendit-flow project remove $NAME"
    return
  fi
  stop_sessions
  ( cd "$REPO" && bendit-flow rm "$NAME" >/dev/null 2>&1 ) && say "removed run $NAME and its session"
  bendit-flow project remove "$NAME" >/dev/null 2>&1 && say "removed the scratch project $NAME from bendit-flow"
  if [ "$server_was_running" = 0 ] && bendit-flow server status >/dev/null 2>&1; then
    bendit-flow server stop >/dev/null 2>&1 && say "stopped the bendit-flow server this smoke started"
  fi
}
on_signal() {
  interrupted=1
  say "interrupted: stopping the run and cleaning up"
  cleanup
  exit 130
}
trap cleanup EXIT
trap on_signal INT TERM HUP

say "starting: bendit-flow run flow/quick-no-pr.yaml (the real claude; this costs usage)"
if ! ( cd "$REPO" && bendit-flow run flow/quick-no-pr.yaml --prompt "$(cat "$HERE/fixtures/prompt.txt")" \
        --name "$NAME" --no-attach --no-open --allow-trust-writes ); then
  die "bendit-flow run did not start the run (see above); nothing was graded"
fi

deadline=$((SECONDS + TIMEOUT)); status=""
while [ "$SECONDS" -lt "$deadline" ]; do
  status="$( (cd "$REPO" && bendit-flow orchestrate get status --run "$NAME") 2>/dev/null | tr -d '"[:space:]')"
  case "$status" in completed|failed|cancelled|blocked) break ;; esac
  # in the background, so a signal is handled at once rather than after the sleep
  sleep "$POLL" & sleeper=$!
  wait "$sleeper"; sleeper=""
done
say "run ended as: ${status:-unknown}"
[ "$status" = blocked ] && say "blocked runs wait on a person; the grade below fails run-completed"

( cd "$REPO" && bendit-flow orchestrate get --run "$NAME" ) > "$T/state.json" 2> "$T/state.err"
( cd "$REPO" && bendit-flow orchestrate events --run "$NAME" ) > "$T/events.json" 2> "$T/events.err"
python3 -I -B "$HERE/grade_smoke.py" grade --state "$T/state.json" --events "$T/events.json" \
  --repo "$REPO" --hidden "$HERE/fixtures/hidden" --base main --json "$T/summary.json" 2>&1 | tee "$T/grade.txt"
rc=${PIPESTATUS[0]}
cleanup
trap - EXIT
say "files kept in $T (grade.txt, summary.json, state.json, events.json, the scratch repo)"
exit "$rc"
