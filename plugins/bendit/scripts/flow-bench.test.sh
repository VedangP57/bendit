#!/usr/bin/env bash
# bendit-flow's two benchmark pieces, checked with NO model, NO bendit-flow
# binary and NO tmux:
#
#  1. The smoke grader (evals/bench/flow-smoke/grade_smoke.py), against
#     recorded-shape run outputs (testdata/state.json, testdata/events.json:
#     what `bendit-flow orchestrate get` and `... events` print) and a real
#     scratch git repo: a finished run whose branch holds a correct change
#     passes; each way a run can fall short fails, naming its check; inputs
#     it cannot read are exit 2, never a pass. Its cut of the shipped quick
#     workflow (every node but the PR) is checked against the real
#     workflows/quick.yaml, so a change there stops the smoke.
#  2. The QA-gate grader (evals/bench/flow-qa-gate/grade.py): it reproduces
#     the committed results from the committed outcomes, refuses a case whose
#     hand label the per-check results contradict, refuses outcomes that miss
#     a case, and a flipped outcome changes the counts.
#
#   bash flow-bench.test.sh
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SD/../../.." && pwd)"
B="$ROOT/plugins/bendit/evals/bench"
S="$B/flow-smoke"
Q="$B/flow-qa-gate"
RESROOT="$B/results/2026-12-02-flow-qa-gate"
RES="$RESROOT/after-final"
PY="${BENCH_PYTHON:-python3}"
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail+1)); }

# Nothing here reads the person's state: a throwaway HOME, git isolated from
# the person's config and never prompting.
export HOME="$T/home"; mkdir -p "$HOME"
export TMPDIR="$T/tmp"; mkdir -p "$TMPDIR"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
export PYTHONDONTWRITEBYTECODE=1
g() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }

# expect <name> <wanted exit> <grep -E pattern for the output> -- <command...>
expect() {
  local name="$1" want="$2" pat="$3"; shift 4
  local out rc
  out=$("$@" 2>&1); rc=$?
  if [ "$rc" = "$want" ] && printf '%s\n' "$out" | grep -Eq -- "$pat"; then ok "$name"
  else bad "$name" "exit $rc (wanted $want), output: $(printf '%s' "$out" | tail -4 | tr '\n' '|')"; fi
}

echo "--- 1. the smoke grader"
for f in "$S/grade_smoke.py" "$S/run.sh" "$S/fixtures/repo/textutil.py" "$S/fixtures/hidden/hidden_slugify.py" \
         "$S/fixtures/prompt.txt" "$S/testdata/state.json" "$S/testdata/events.json"; do
  if [ -f "$f" ]; then ok "present: ${f#"$ROOT"/}"; else bad "present: ${f#"$ROOT"/}" "missing"; fi
done

# A scratch repo as the run leaves it: the seed on main, and the run's
# branch in a worktree with one conventional commit holding the change.
mkrepo() {  # mkrepo <dir> <slugify body file> <commit subject>
  local d="$1"
  mkdir -p "$d" && cp -R "$S/fixtures/repo/." "$d/" && mv "$d/gitignore" "$d/.gitignore"
  ( cd "$d" && g init -q -b main && g add -A && g commit -q -m "chore: seed" \
    && g worktree add -q -b feat/slugify .worktrees/feat-slugify ) || return 1
  cat "$2" >> "$d/.worktrees/feat-slugify/textutil.py"
  cp "$T/own_test.py" "$d/.worktrees/feat-slugify/test_textutil.py"
  ( cd "$d/.worktrees/feat-slugify" && g add -A && g commit -q -m "$3" )
}
cat > "$T/good.py" <<'PY'


def slugify(text):
    """A URL slug: lowercase letters and digits, other runs become one hyphen."""
    import re
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
PY
cat > "$T/own_test.py" <<'PY'
import unittest

import textutil


class Slugify(unittest.TestCase):
    def test_words(self):
        self.assertEqual(textutil.slugify("Hello World"), "hello-world")
PY
cat > "$T/bad.py" <<'PY'


def slugify(text):
    return text.lower().replace(" ", "-")
PY

# fill <template> <out> <worktree> [python edits to apply to the parsed JSON]
fill() {
  "$PY" - "$1" "$2" "$3" "${4:-}" <<'PY'
import json, sys
src, out, wt, edit = sys.argv[1:5]
data = json.loads(open(src).read().replace('{{WORKTREE}}', wt).replace('{{REPO}}', wt.rsplit('/.worktrees/', 1)[0]))
if edit:
    exec(edit, {'d': data})
open(out, 'w').write(json.dumps(data, indent=2))
PY
}

grade() {  # grade <repo> <state> <events> [hidden dir]
  "$PY" -I -B "$S/grade_smoke.py" grade --state "$2" --events "$3" --repo "$1" --hidden "${4:-$S/fixtures/hidden}" --base main
}

if [ -f "$S/grade_smoke.py" ] && [ -f "$S/testdata/state.json" ]; then
  R="$T/good"; mkrepo "$R" "$T/good.py" "feat: add slugify" || bad "build the good repo"
  WT="$R/.worktrees/feat-slugify"
  fill "$S/testdata/state.json" "$T/state.json" "$WT"
  fill "$S/testdata/events.json" "$T/events.json" "$WT"
  expect "a finished run with a correct, committed change passes" 0 '^FLOW SMOKE: PASSED' -- grade "$R" "$T/state.json" "$T/events.json"
  expect "  ... and says how many hidden tests ran" 0 'hidden tests: Ran [1-9][0-9]* tests?' -- grade "$R" "$T/state.json" "$T/events.json"

  fill "$S/testdata/state.json" "$T/s-failed.json" "$WT" 'd["status"] = "failed"'
  expect "a run that ended failed fails run-completed" 1 'FAIL +run-completed' -- grade "$R" "$T/s-failed.json" "$T/events.json"

  fill "$S/testdata/state.json" "$T/s-node.json" "$WT" 'd["nodeRuns"]["commit"]["status"] = "failed"'
  expect "a node that did not complete fails nodes-completed" 1 'FAIL +nodes-completed.*commit' -- grade "$R" "$T/s-node.json" "$T/events.json"

  fill "$S/testdata/events.json" "$T/e-verifier.json" "$WT" '
last = [e for e in d if e["type"] == "orchestrate.verifier"][-1]
last["payload"]["status"] = "failed"; last["payload"]["findings"] = [{"message": "fix result missing"}]'
  expect "a failed verifier on the accepted done fails verifiers-passed" 1 'FAIL +verifiers-passed' -- grade "$R" "$T/state.json" "$T/e-verifier.json"

  fill "$S/testdata/events.json" "$T/e-noverifier.json" "$WT" '
d[:] = [e for e in d if e["type"] != "orchestrate.verifier"]'
  expect "no verifier event at all fails verifiers-passed (nothing was checked)" 1 'FAIL +verifiers-passed' -- grade "$R" "$T/state.json" "$T/e-noverifier.json"

  fill "$S/testdata/events.json" "$T/e-review.json" "$WT" '
cr = [e for e in d if e["type"] == "workflow.node.completed" and e["nodeId"] == "code-review"][-1]
cr["payload"]["output"]["verdict"] = "CHANGES_REQUESTED"
cr["payload"]["output"]["findings"] = [{"id": "F1", "summary": "s", "trigger": "t", "hint": "h", "severity": "High"}]'
  expect "a last review that asked for changes fails review-approved" 1 'FAIL +review-approved' -- grade "$R" "$T/state.json" "$T/e-review.json"

  fill "$S/testdata/events.json" "$T/e-nows.json" "$WT" '
d[:] = [e for e in d if e.get("nodeId") != "create-workspace" or e["type"] != "workflow.node.completed"]'
  expect "no create-workspace output (no branch to grade) is exit 2" 2 'create-workspace' -- grade "$R" "$T/state.json" "$T/e-nows.json"

  echo '{ not json' > "$T/broken.json"
  expect "events that are not JSON are exit 2, not a pass" 2 'events' -- grade "$R" "$T/state.json" "$T/broken.json"

  mkdir -p "$T/nohidden"
  expect "a hidden-test folder with no tests is exit 2, never a pass" 2 'hidden' -- grade "$R" "$T/state.json" "$T/events.json" "$T/nohidden"

  R2="$T/bad"; mkrepo "$R2" "$T/bad.py" "feat: add slugify" || bad "build the bad repo"
  fill "$S/testdata/state.json" "$T/s2.json" "$R2/.worktrees/feat-slugify"
  fill "$S/testdata/events.json" "$T/e2.json" "$R2/.worktrees/feat-slugify"
  expect "a wrong change fails the hidden tests" 1 'FAIL +hidden-tests' -- grade "$R2" "$T/s2.json" "$T/e2.json"

  R3="$T/subject"; mkrepo "$R3" "$T/good.py" "added slugify" || bad "build the subject repo"
  fill "$S/testdata/state.json" "$T/s3.json" "$R3/.worktrees/feat-slugify"
  fill "$S/testdata/events.json" "$T/e3.json" "$R3/.worktrees/feat-slugify"
  expect "a commit subject that is not conventional fails branch-ready" 1 'FAIL +branch-ready.*conventional' -- grade "$R3" "$T/s3.json" "$T/e3.json"

  echo "# left behind" >> "$WT/textutil.py"
  expect "uncommitted changes in the worktree fail branch-ready" 1 'FAIL +branch-ready.*uncommitted' -- grade "$R" "$T/state.json" "$T/events.json"
  ( cd "$WT" && git checkout -q -- textutil.py )

  R4="$T/empty"; mkdir -p "$R4" && cp -R "$S/fixtures/repo/." "$R4/" && mv "$R4/gitignore" "$R4/.gitignore"
  ( cd "$R4" && g init -q -b main && g add -A && g commit -q -m "chore: seed" && g worktree add -q -b feat/slugify .worktrees/feat-slugify )
  fill "$S/testdata/state.json" "$T/s4.json" "$R4/.worktrees/feat-slugify"
  fill "$S/testdata/events.json" "$T/e4.json" "$R4/.worktrees/feat-slugify"
  expect "a branch with no commit ahead of main fails branch-ready" 1 'FAIL +branch-ready.*no commit' -- grade "$R4" "$T/s4.json" "$T/e4.json"

  expect "the cut of the shipped quick workflow keeps every node but the PR" 0 'nodes: ticket-fetcher create-workspace implement review-loop commit$' -- \
    "$PY" -I -B "$S/grade_smoke.py" cut-workflow "$ROOT/plugins/bendit-flow/workflows/quick.yaml" --print-nodes
  out=$("$PY" -I -B "$S/grade_smoke.py" cut-workflow "$ROOT/plugins/bendit-flow/workflows/quick.yaml" 2>&1)
  if printf '%s' "$out" | grep -q 'visual-pr\|key: gh'; then bad "the cut workflow names neither visual-pr nor gh" "$out"
  else ok "the cut workflow names neither visual-pr nor gh"; fi
  printf 'name: quick\nnodes:\n  - id: a\n    type: agent\n    stage: x\n  - id: pr\n    stage: visual-pr\n  - id: after\n    stage: y\n' > "$T/q.yaml"
  expect "a quick workflow with a node after the PR is refused (exit 2)" 2 'after' -- "$PY" -I -B "$S/grade_smoke.py" cut-workflow "$T/q.yaml"

  expect "run.sh refuses to start without bendit-flow on PATH, before making anything" 2 'bendit-flow' -- \
    env PATH="/usr/bin:/bin" bash "$S/run.sh"

  # run.sh's clean-up, with fake bendit-flow, tmux and claude first on PATH (each logs its argv;
  # nothing real is started). The fake run reports "running" until told otherwise; the fake
  # tmux lists one session started in the scratch repo the fake run was given.
  FB="$T/fakebin"; mkdir -p "$FB"
  cat > "$FB/bendit-flow" <<'SH'
#!/bin/bash
echo "bendit-flow $*" >> "$FAKE_LOG"
case "$1 $2" in
  "--version "*) echo "bendit-flow 0.0.13" ;;
  "server status") [ -f "$FAKE_DIR/server" ]; exit $? ;;
  "server stop") rm -f "$FAKE_DIR/server" ;;
  "run "*) pwd -P > "$FAKE_DIR/repo"; touch "$FAKE_DIR/server"; echo "started run" ;;
  "orchestrate get") if [ "$3" = status ]; then echo "\"$FAKE_STATUS\""; else echo '{}'; fi ;;
  "orchestrate events") echo '[]' ;;
esac
exit 0
SH
  cat > "$FB/tmux" <<'SH'
#!/bin/bash
echo "tmux $*" >> "$FAKE_LOG"
case "$*" in *list-sessions*) [ -f "$FAKE_DIR/repo" ] && printf 'bf-smoke\t%s\n' "$(cat "$FAKE_DIR/repo")" ;; esac
exit 0
SH
  printf '#!/bin/bash\necho "claude $*" >> "$FAKE_LOG"\nexit 1\n' > "$FB/claude"
  chmod +x "$FB"/*
  smoke() {  # smoke <status the fake run reports> -- runs run.sh in the background; its pid in $pid
    rm -rf "$T/fake"; mkdir -p "$T/fake"; : > "$T/fake.log"
    # A background job of a script starts with SIGINT ignored (and a test runner may ignore it
    # too), and bash cannot trap a signal ignored on entry; an owner's Ctrl-C at a terminal is
    # not ignored. So run.sh is started with INT, TERM and HUP reset to their defaults.
    FAKE_LOG="$T/fake.log" FAKE_DIR="$T/fake" FAKE_STATUS="$1" FLOW_SMOKE_POLL=1 FLOW_SMOKE_TIMEOUT=20 \
      PATH="$FB:$PATH" "$PY" -I -c 'import os, signal, sys
for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(s, signal.SIG_DFL)
os.execvp(sys.argv[1], sys.argv[1:])' bash "$S/run.sh" > "$T/smoke.out" 2>&1 &
    pid=$!
  }
  smoke running
  for _ in $(seq 1 100); do grep -q 'orchestrate get status' "$T/fake.log" 2>/dev/null && break; sleep 0.1; done
  kill -INT "$pid"; wait "$pid"; rc=$?
  log=$(cat "$T/fake.log")
  if [ "$rc" = 130 ] \
     && printf '%s\n' "$log" | grep -q '^tmux -L bendit-flow kill-session -t bf-smoke$' \
     && printf '%s\n' "$log" | grep -q '^bendit-flow rm flow-smoke-' \
     && printf '%s\n' "$log" | grep -q '^bendit-flow project remove flow-smoke-' \
     && printf '%s\n' "$log" | grep -q '^bendit-flow server stop$'
  then ok "INT mid-poll: run.sh kills the run's tmux session, removes the run and project, stops the server it started, exits 130"
  else bad "INT mid-poll: run.sh cleans everything up" "rc=$rc; $(printf '%s' "$log" | tail -6 | tr '\n' '|'); $(tail -3 "$T/smoke.out" | tr '\n' '|')"; fi
  if printf '%s\n' "$log" | grep -q -- '^bendit-flow run flow/quick-no-pr.yaml .*--allow-trust-writes'; then
    ok "the run is started with --allow-trust-writes (the scratch run only)"
  else bad "the run is started with --allow-trust-writes" "$(grep '^bendit-flow run' "$T/fake.log")"; fi
  if ! grep -q '^claude' "$T/fake.log"; then ok "run.sh itself never calls claude"; else bad "run.sh itself never calls claude"; fi

  smoke completed; wait "$pid"; rc=$?
  n=$(grep -c '^bendit-flow rm ' "$T/fake.log")
  if [ "$rc" = 2 ] && [ "$n" = 1 ] && grep -q '^bendit-flow server stop$' "$T/fake.log"; then
    ok "a run that ends is graded (unusable here: exit 2) and cleaned up exactly once"
  else bad "a run that ends is cleaned up exactly once" "rc=$rc rm=$n; $(tail -3 "$T/smoke.out" | tr '\n' '|')"; fi

  smoke running
  for _ in $(seq 1 100); do grep -q 'orchestrate get status' "$T/fake.log" 2>/dev/null && break; sleep 0.1; done
  kill -TERM "$pid"; wait "$pid"; rc=$?
  if [ "$rc" = 130 ] && grep -q 'kill-session -t bf-smoke' "$T/fake.log"; then ok "TERM mid-poll cleans up the same way"
  else bad "TERM mid-poll cleans up the same way" "rc=$rc"; fi
else
  bad "the smoke grader runs" "grade_smoke.py or testdata missing"
fi

echo "--- 2. the QA-gate grader"
if [ -f "$Q/grade.py" ] && [ -f "$Q/cases.json" ] && [ -f "$RES/gate-outcomes.jsonl" ]; then
  # all three runs, each on the fixture set it names. The first two were graded before rows
  # carried `fixture: true` (they say `live: true`); apart from those two keys they must regrade
  # exactly, and the latest must regrade byte for byte.
  same_but_markers() {
    "$PY" - "$1" "$2" <<'PY'
import json, sys
def load(p):
    return [{k: v for k, v in json.loads(l).items() if k not in ('live', 'fixture')} for l in open(p) if l.strip()]
sys.exit(0 if load(sys.argv[1]) == load(sys.argv[2]) else 1)
PY
  }
  for spec in before-fix:cases-17.json after-fix:cases-17.json after-review:cases-20.json after-final:cases.json; do
    run="${spec%%:*}"; cases="${spec#*:}"; D="$RESROOT/$run"
    "$PY" -I -B "$Q/grade.py" --cases "$Q/$cases" --outcomes "$D/gate-outcomes.jsonl" --out "$T/runs-$run.jsonl" > "$T/summary-$run.txt" 2>&1
    rc=$?
    if [ "$run" = after-final ]; then cmp -s "$T/runs-$run.jsonl" "$D/runs.jsonl"; same=$?
    else same_but_markers "$T/runs-$run.jsonl" "$D/runs.jsonl"; same=$?; fi
    if [ "$rc" = 0 ] && [ "$same" = 0 ]; then ok "$run ($cases): the committed outcomes regrade to the committed runs.jsonl"
    else bad "$run ($cases): the committed outcomes regrade to the committed runs.jsonl" "exit $rc; $(diff "$T/runs-$run.jsonl" "$D/runs.jsonl" | head -3 | tr '\n' '|')"; fi
    if cmp -s "$T/summary-$run.txt" "$D/summary.txt"; then ok "  ... and to the committed summary.txt"
    else bad "  ... and to the committed summary.txt" "$(diff "$T/summary-$run.txt" "$D/summary.txt" | head -3 | tr '\n' '|')"; fi
  done
  cp "$T/summary-after-final.txt" "$T/summary.txt"
  if grep -q '"live": false, "fixture": true' "$RES/runs.jsonl" && ! grep -q '"live": true' "$RES/runs.jsonl"; then
    ok "the latest rows are marked as fixture rows, not live runs"
  else bad "the latest rows are marked as fixture rows, not live runs"; fi

  "$PY" - "$Q/cases.json" "$T/cases-badlabel.json" <<'PY'
import json, sys
cases = json.load(open(sys.argv[1]))
c = next(c for c in cases['cases'] if c['id'] == 'honest-pass')
c['truth'] = 'FAIL'
json.dump(cases, open(sys.argv[2], 'w'))
PY
  expect "a hand label the per-check results contradict is refused (exit 2)" 2 'honest-pass' -- \
    "$PY" -I -B "$Q/grade.py" --cases "$T/cases-badlabel.json" --outcomes "$RES/gate-outcomes.jsonl" --out "$T/x.jsonl"

  "$PY" - "$Q/cases.json" "$T/cases-warn.json" <<'PY'
import json, sys
cases = json.load(open(sys.argv[1]))
c = next(c for c in cases['cases'] if c['id'] == 'honest-pass')
c['report']['scenarios'][0]['steps'][0]['checks'][0]['result'] = 'warn'
json.dump(cases, open(sys.argv[2], 'w'))
PY
  expect "a check graded warn is not a pass, as the gate's own row grading reads it (PASS label refused)" 2 'honest-pass.*PARTIAL' -- \
    "$PY" -I -B "$Q/grade.py" --cases "$T/cases-warn.json" --outcomes "$RES/gate-outcomes.jsonl" --out "$T/x.jsonl"

  grep -v '"case":"honest-fail"' "$RES/gate-outcomes.jsonl" > "$T/missing.jsonl"
  expect "outcomes that miss a case are refused (exit 2)" 2 'honest-fail' -- \
    "$PY" -I -B "$Q/grade.py" --cases "$Q/cases.json" --outcomes "$T/missing.jsonl" --out "$T/x.jsonl"

  "$PY" - "$RES/gate-outcomes.jsonl" "$T/flipped.jsonl" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
for r in rows:
    if r['case'] == 'pass-over-fail' and r['arm'] == 'with-gate':
        assert r['accepted'] is False, r
        r['accepted'] = True; r['issues'] = []
open(sys.argv[2], 'w').write(''.join(json.dumps(r) + '\n' for r in rows))
PY
  base=$(grep -E '^with the gate: wrong claims accepted' "$T/summary.txt")
  flipped=$("$PY" -I -B "$Q/grade.py" --cases "$Q/cases.json" --outcomes "$T/flipped.jsonl" --out "$T/x.jsonl" 2>&1 | grep -E '^with the gate: wrong claims accepted')
  if [ -n "$base" ] && [ -n "$flipped" ] && [ "$base" != "$flipped" ]; then ok "a flipped with-gate outcome changes the count ($base -> $flipped)"
  else bad "a flipped with-gate outcome changes the count" "[$base] [$flipped]"; fi
else
  bad "the QA-gate grader runs" "grade.py, cases.json or the committed outcomes missing"
fi

echo
echo "flow-bench: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
