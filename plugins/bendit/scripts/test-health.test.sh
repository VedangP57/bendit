#!/usr/bin/env bash
# test-health.py (/bendit:test-health): run the APPROVED harness N times and
# report flaky, failing and slow tests, computed by code. Every case uses a temp
# repo with its own tiny harness, approved in a temp approval list -- never this
# repo's harness, never the person's real list.
#
#   bash test-health.test.sh
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
PY_GIVEN="${PY:-}"
PY="$(command -v "${PY:-python3}")"
S="$SD/test-health.py"
G="$SD/require-verification.py"
pass=0; fail=0
unset CLAUDE_PROJECT_DIR BENDIT_HARNESS_TIMEOUT BENDIT_SHUFFLE_SEED
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
export GIT_CEILING_DIRECTORIES="$T"
export HOME="$T/home"; mkdir -p "$HOME"
export BENDIT_CONFIG_DIR="$T/cfg"
export BENDIT_VERIFY_INDEX="$T/idx"
export BENDIT_LIVE_DIR="$T/live"
export XDG_CACHE_HOME="$T/xdg-cache" XDG_CONFIG_HOME="$T/xdg-config"

ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail+1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], wanted [$3]"; fi; }
has() { case "$2" in *"$3"*) ok "$1";; *) bad "$1" "no [$3] in: ${2:0:600}";; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1" "[$3] found in: ${2:0:600}";; *) ok "$1";; esac; }
run() { OUT="$("$PY" "$S" "$@" 2>"$T/err")"; CODE=$?; ERR="$(cat "$T/err")"; }
# jq-free JSON field read: jget <json> <python expression over d>
jget() { printf '%s' "$1" | "$PY" -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2"; }
approve() { "$PY" -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m); m.trust_add(m.Path(sys.argv[2]))' "$G" "$1"; }
# repo <name> <harness line>: a git repo whose .claude/verify-harness is that line.
repo() { local r="$T/$1"; mkdir -p "$r/.claude"; git -C "$r" init -q
         printf '# test fixture harness\n%s\n' "$2" > "$r/.claude/verify-harness"; echo "$r"; }
# script <repo> <body>: the h.sh the harness runs (approval covers verify-harness only).
script() { printf '%s\n' "$2" > "$1/h.sh"; rm -f "$1/count"; }
COUNT='n=$(cat count 2>/dev/null || echo 0); n=$((n+1)); echo $n > count'

echo "REFUSED: NOTHING RUNS"
run --root "$T"
chk "not a repo: exit 2" "$CODE" 2
has "  and says so" "$ERR" "not inside a git repository"
NH="$T/noharness"; mkdir -p "$NH"; git -C "$NH" init -q
run --root "$NH"
chk "no .claude/verify-harness: exit 2" "$CODE" 2
has "  and says it runs only a declared, approved harness" "$ERR" "runs only a declared harness that a person approved"
U="$(repo unapproved 'sh ./h.sh')"; script "$U" "$COUNT"
run --root "$U"
chk "unapproved harness: exit 2" "$CODE" 2
has "  says nobody approved it" "$ERR" "nobody has approved it on this machine"
has "  and gives the approval command for the person" "$ERR" "require-verification.py --trust"
chk "  and the harness never ran" "$([ -e "$U/count" ] && echo ran || echo none)" none
approve "$U"; printf '# a comment changes the bytes\n' >> "$U/.claude/verify-harness"
run --root "$U"
chk "approved, then changed: exit 2" "$CODE" 2
has "  says it changed since it was approved" "$ERR" "it changed since it was approved"
chk "  and the harness never ran" "$([ -e "$U/count" ] && echo ran || echo none)" none
printf '{not json' > "$BENDIT_CONFIG_DIR/trusted-harnesses.json"
run --root "$U"
chk "unreadable approval list: exit 2" "$CODE" 2
has "  names it" "$ERR" "could not be read"
rm -f "$BENDIT_CONFIG_DIR/trusted-harnesses.json"
E="$(repo empty '')"; printf '# only a comment\n' > "$E/.claude/verify-harness"; approve "$E"
run --root "$E"
chk "a harness of only comments: exit 2" "$CODE" 2
run --root "$U" --runs 0
chk "--runs 0 is an error" "$CODE" 2
run --root "$U" --budget 0
chk "--budget 0 is an error" "$CODE" 2

echo; echo "A PASSING HARNESS: N RUNS, NOTHING WRITTEN"
P="$(repo pass 'sh ./h.sh')"; script "$P" "$COUNT"; approve "$P"
# A pending mark from an edit, as the gate's --mark leaves it.
mkdir -p "$P/src"; echo 'x' > "$P/src/a.ts"
printf '{"session_id":"s1","cwd":"%s","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$P" "$P/src/a.ts" \
  | "$PY" "$G" --mark >/dev/null 2>&1
pend_before="$(cat "$P/.claude/.bendit-state/pending-"* 2>/dev/null | cksum)"
state_before="$(cd "$T" && /usr/bin/find cfg idx live xdg-cache xdg-config home "$P/.claude" -print 2>/dev/null | sort | cksum)"
run --root "$P" --seed 7
chk "3 runs by default, all pass: exit 0" "$CODE" 0
chk "  the harness ran 3 times" "$(cat "$P/count")" 3
has "  says 3 asked, 3 completed" "$OUT" "3 runs asked, 3 completed"
has "  harness as a whole passed every run" "$OUT" "harness as a whole: passed every run (passed 3 of 3 completed runs)"
has "  per-test results come from exit codes" "$OUT" "per test, from: exit 0"
has "  flaky 0, measured" "$OUT" "flaky (failed and passed across runs): 0"
has "  slow is NOT MEASURED, with the reason, never 0" "$OUT" "slow: not measured, because the harness did not print per-test times"
has "  seeds printed" "$OUT" "run 1  seed 7  exit 0"
has "  run 3 got seed 9" "$OUT" "run 3  seed 9  exit 0"
has "  says it is not a Stop-gate verdict" "$OUT" "This is not a Stop-gate verdict"
chk "  no verified stamp" "$([ -e "$P/.claude/.bendit-state/verified" ] && echo stamped || echo none)" none
chk "  the pending list is unchanged" "$(cat "$P/.claude/.bendit-state/pending-"* 2>/dev/null | cksum)" "$pend_before"
chk "  no bendit state anywhere changed (config, index, cache, the repo's .claude)" \
  "$(cd "$T" && /usr/bin/find cfg idx live xdg-cache xdg-config home "$P/.claude" -print 2>/dev/null | sort | cksum)" "$state_before"
# The gate still runs the harness itself at the next stop: test-health is no proof.
script "$P" 'exit 1'
out="$(printf '{"session_id":"s1","cwd":"%s","stop_hook_active":false}' "$P" | "$PY" "$G" 2>&1)"; code=$?
chk "  the next Stop still runs the harness (now failing) and refuses" "$code" 2
has "  ...saying the declared harness FAILED" "$out" "declared harness FAILED"
script "$P" "$COUNT"
run --root "$P" --runs 50 --seed 1
chk "--runs 50 is capped" "$(cat "$P/count")" 10
has "  and says so" "$OUT" "--runs 50 is above the cap, so 10 runs were asked for"
script "$P" "$COUNT"
run --root "$P" --runs 1 --seed 1
has "--runs 1: flaky is not measured, with the reason" "$OUT" "flaky: not measured, because only 1 run completed (flaky needs at least 2)"
run --root "$P" --runs 2 --seed 1 --json
chk "--json: exit 0" "$CODE" 0
chk "  verdict_written is false" "$(jget "$OUT" "d['verdict_written']")" False
chk "  slow.tests is null, not 0 or []" "$(jget "$OUT" "d['slow']['tests']")" None
chk "  slow.measured is false" "$(jget "$OUT" "d['slow']['measured']")" False
has "  slow.why says why" "$(jget "$OUT" "d['slow']['why']")" "did not print per-test times"
chk "  runs_completed 2" "$(jget "$OUT" "d['runs_completed']")" 2
chk "  order: the harness does not name the seed" "$(jget "$OUT" "d['order']['harness_names_it']")" False
has "  ...and says not known to be shuffled" "$(jget "$OUT" "d['order']['text']")" "not known to be shuffled"
( cd "$P/src" && "$PY" "$S" --runs 1 --seed 1 ) >"$T/sub.out" 2>&1
has "with no --root, the cwd's repo is used" "$(cat "$T/sub.out")" "test-health for pass:"

echo; echo "FLAKY, FAILING AND SLOW, FROM A TESTS LIST"
F="$(repo flaky 'sh ./h.sh')"; approve "$F"
script "$F" "$COUNT"'
if [ $((n % 2)) -eq 0 ]; then b=false; else b=true; fi
echo "noise before the line"
echo "{\"pass\": $b, \"tests\": [{\"test\":\"a\",\"pass\":true,\"seconds\":0.1},{\"test\":\"b\",\"pass\":$b,\"seconds\":2.5},{\"test\":\"c\",\"pass\":false,\"seconds\":1.0},{\"nope\":1}]}"
[ "$b" = true ]'
run --root "$F" --seed 3
chk "flaky harness: exit 1" "$CODE" 1
has "  harness as a whole: FLAKY (2 of 3)" "$OUT" "harness as a whole: FLAKY (passed 2 of 3 completed runs)"
has "  per test from the tests list" "$OUT" "per test, from: tests"
has "  b is flaky" "$OUT" "flaky (failed and passed across runs): 1"
has "  ...failed 1, passed 2" "$OUT" "- b  (failed 1, passed 2)"
has "  c fails every run" "$OUT" "- c  (failed 3 of 3)"
has "  slow: b and c at the default 1.0s" "$OUT" "slow (median at or above 1s): 2 of 3 timed tests"
has "  ...b median 2.5" "$OUT" "- b  (median 2.5s)"
hasnt "  a is not slow" "$OUT" "- a  (median"
has "  the malformed entry is counted, not dropped" "$OUT" "skipped 3 malformed entries"
run --root "$F" --seed 3 --slow 3
has "--slow 3: none slow" "$OUT" "slow (median at or above 3s): 0 of 3 timed tests"
run --root "$F" --seed 3 --json
chk "--json flaky names b" "$(jget "$OUT" "[r['test'] for r in d['tests']['flaky']]")" "['b']"
chk "--json failing names c" "$(jget "$OUT" "[r['test'] for r in d['tests']['failing']]")" "['c']"
chk "--json harness verdict FLAKY" "$(jget "$OUT" "d['harness_result']['verdict']")" FLAKY

echo; echo "FINDINGS AND FAIL LINES, WITHOUT A TESTS LIST"
script "$F" "$COUNT"'
if [ $n -eq 1 ]; then echo "{\"pass\": false, \"findings\": [{\"test\": \"t_x\", \"message\": \"boom\"}]}"; exit 1; fi
exit 0'
run --root "$F" --seed 1 --runs 2
has "a test named by findings in run 1, run 2 exit 0: flaky" "$OUT" "- t_x  (failed 1, passed 1)"
has "  source says findings and exit 0" "$OUT" "per test, from: exit 0, findings"
script "$F" 'echo "FAIL t_always"; exit 1'
run --root "$F" --seed 1 --runs 2
chk "FAIL lines every run: exit 1" "$CODE" 1
has "  failing names the line" "$OUT" "- FAIL t_always  (failed 2 of 2)"
has "  harness FAILING" "$OUT" "harness as a whole: FAILING"
script "$F" "$COUNT"'
if [ $n -eq 1 ]; then echo "{\"pass\": false, \"findings\": [\"t_y broke\"]}"; fi
exit 1'
run --root "$F" --seed 1 --runs 2
has "named in run 1, unnamed failure in run 2: partial, not flaky, not failing" "$OUT" "- t_y broke  (failed 1, unknown 1)"
has "  and the unnamed run is said" "$OUT" "1 failing run(s) named no test: unknown there"
script "$F" 'echo "something went wrong"; exit 3'
run --root "$F" --seed 1 --runs 2
has "a failing harness that names nothing: per test NOT MEASURED, with the reason" "$OUT" "per test: not measured, because the harness printed neither"
hasnt "  never reported as 0 flaky" "$OUT" "flaky (failed and passed across runs): 0"
run --root "$F" --seed 1 --runs 2 --json
chk "  --json: flaky is null" "$(jget "$OUT" "d['tests']['flaky']")" None
has "  --json: tests.why says why" "$(jget "$OUT" "d['tests']['why']")" "printed neither"

echo; echo "SHUFFLE SEED"
SH="$(repo shuffle 'echo "$BENDIT_SHUFFLE_SEED" >> seeds')"; approve "$SH"
run --root "$SH" --seed 100
chk "each run got its own seed, in BENDIT_SHUFFLE_SEED" "$(tr '\n' ' ' < "$SH/seeds")" "100 101 102 "
has "  the report says the harness names it" "$OUT" "the harness command names BENDIT_SHUFFLE_SEED"
hasnt "  and never claims it shuffled" "$OUT" "order: shuffled"

echo; echo "BOUNDED TIME"
B="$(repo slow 'sleep 3')"; approve "$B"
t0=$(date +%s)
run --root "$B" --budget 1.5
t1=$(date +%s)
chk "a 1.5s budget against a 3s harness: exit 1" "$CODE" 1
has "  run 1 is cut short, not counted" "$OUT" "cut short by the budget"
has "  harness: not measured, because no run completed" "$OUT" "harness as a whole: not measured, because no run completed"
has "  ...and why it stopped" "$OUT" "was cut short by the 1.5s budget"
chk "  it returned within the budget plus slack" "$([ $((t1 - t0)) -le 6 ] && echo bounded || echo "took $((t1 - t0))s")" bounded
run --root "$B" --budget 600 --runs 1 --seed 1
has "--budget over the cap (540, under the Bash tool's 600 s) is capped and said" "$OUT" "is above the cap, so 540s was used"
BENDIT_HARNESS_TIMEOUT=1 run --root "$B" --runs 2 --seed 1
has "the gate's per-run limit: each run timed out, counted" "$OUT" "run 2  seed 2  timed out after"
has "  harness not measured: both timed out" "$OUT" "2 timed out after 1s"
script "$B" 'sleep 3'

echo; echo "KILLED, TEST-HEALTH TAKES THE HARNESS WITH IT"
# The harness runs in a session of its own; a signal to test-health does not
# reach it. Killed mid-run (Esc on the Bash call, Ctrl-C, a hangup), test-health
# used to leave the suite running, orphaned.
K="$(repo killme 'echo $$ > hpid; exec sleep 47')"; approve "$K"
for sig in TERM INT HUP; do
  rm -f "$K/hpid"
  "$PY" "$S" --root "$K" --runs 1 --seed 1 >/dev/null 2>&1 &
  th=$!
  for _ in $(seq 1 100); do [ -s "$K/hpid" ] && break; sleep 0.1; done
  hp="$(cat "$K/hpid" 2>/dev/null)"
  kill -"$sig" "$th" 2>/dev/null; wait "$th" 2>/dev/null; code=$?
  alive=none
  for _ in $(seq 1 30); do
    if [ -n "$hp" ] && kill -0 "$hp" 2>/dev/null; then alive=alive; sleep 0.1; else alive=none; break; fi
  done
  [ -n "$hp" ] || alive="no harness pid recorded"
  chk "SIG$sig: the harness (sleep) does not survive test-health" "$alive" none
  [ "$alive" = alive ] && kill -9 "$hp" 2>/dev/null
  chk "  test-health exits 128+signal" "$code" "$((128 + $(kill -l "$sig")))"
done

echo; echo "THE HARNESS CHANGES DURING THE RUNS"
C="$(repo changes 'sh ./h.sh')"; approve "$C"
script "$C" 'printf "# changed\n" >> .claude/verify-harness; exit 0'
run --root "$C" --seed 1
has "a harness that rewrites itself: runs stop after run 1" "$OUT" "the harness file changed after run 1, so the runs stopped there"
has "  1 completed" "$OUT" "3 runs asked, 1 completed"

echo; echo "BENDIT'S BASH GUARD ALLOWS THE DOCUMENTED COMMAND"
BG="$SD/block-dangerous-bash.py"
for cmd in "python3 \"$SD/test-health.py\" --runs 3" "python3 \"$SD/test-health.py\" --runs 3 --json"; do
  printf '{"tool_name":"Bash","tool_input":{"command":%s},"cwd":"%s"}' \
    "$("$PY" -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$cmd")" "$P" | "$PY" "$BG" >/dev/null 2>"$T/bg.err"
  chk "allowed: ${cmd#python3 \"$SD/}" "$?" 0
done

if [ -z "$PY_GIVEN" ] && [ -x /usr/bin/python3 ]; then
  echo; echo "=== again under /usr/bin/python3 ($(/usr/bin/python3 -V 2>&1))"
  PY=/usr/bin/python3 bash "$0" || { fail=$((fail+1)); printf '  FAIL  the suite under /usr/bin/python3\n'; }
fi
echo; echo "test-health.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
