#!/usr/bin/env bash
# guard-report.py: which guard rules fired in the last N days, and which never
# did. A log it cannot read is named and exits 2 -- never reported as "0 fires",
# which would read as "nothing needed refusing".
#
#   bash guard-report.test.sh [--accept]
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
R="$SD/guard-report.py"
pass=0; fail=0
unset CLAUDE_PROJECT_DIR
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
. "$SD/expect.sh"
expect_init "$SD/guard-report.expected"
expect_scrub_dir "$T" '<tmp>'

ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail+1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], wanted [$3]"; fi; }
has() { case "$2" in *"$3"*) ok "$1";; *) bad "$1" "no [$3] in: $2";; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1" "[$3] found in: $2";; *) ok "$1";; esac; }

P="$T/proj"; mkdir -p "$P/.claude/.bendit-state" "$P/sub"; git -C "$P" init -q
LOG="$P/.claude/.bendit-state/fires.jsonl"
# fixture <days-ago> <guard> <rule>: one line, timestamped relative to now so
# the --days window is stable whatever day the suite runs.
fixture() {
  python3 -c '
import datetime, json, sys
ts = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=float(sys.argv[1]))
print(json.dumps({"ts": ts.strftime("%Y-%m-%dT%H:%M:%SZ"), "guard": sys.argv[2], "rule": sys.argv[3],
                  "preview": sys.argv[4] if len(sys.argv) > 4 else "x"}))' "$@" >>"$LOG"
}

echo "NO LOG YET"
expect_capture "no log: says so, exit 0" python3 "$R" --root "$P"
chk "no log exits 0"                          "$EXPECT_CODE" 0
has "  and says no refusals recorded yet"     "$EXPECT_OUT" "no refusals recorded yet"

echo; echo "A FIXTURE LOG: COUNTS, AND THE RULES THAT NEVER FIRED"
fixture 1 block-dangerous-bash rm-recursive
fixture 2 block-dangerous-bash rm-recursive
fixture 3 block-dangerous-bash rm-recursive
fixture 5 block-dangerous-bash force-push
fixture 6 path-contracts gen-file-edit
fixture 7 block-dangerous-bash guard-error
fixture 40 block-dangerous-bash git-reset-hard
expect_capture "fixture: 30-day table" python3 "$R" --root "$P"
chk "exit 0"                                  "$EXPECT_CODE" 0
OUT="$EXPECT_STDOUT"
has "rm-recursive counted 3"                  "$OUT" "rm-recursive"
chk "  with count 3"                          "$(printf '%s\n' "$OUT" | awk '$2=="rm-recursive"{print $3}')" 3
chk "force-push counted 1"                    "$(printf '%s\n' "$OUT" | awk '$2=="force-push"{print $3}')" 1
chk "a refusal outside RULES (guard-error) still shows" "$(printf '%s\n' "$OUT" | awk '$2=="guard-error"{print $3}')" 1
NEVER="$(printf '%s\n' "$OUT" | sed -n 's/^never fired in 30 days: //p')"
has "never-fired names a quiet rule"          "$NEVER" "block-dangerous-bash/find-delete"
has "  and the 40-day-old one, outside the window" "$NEVER" "block-dangerous-bash/git-reset-hard"
has "  and other guards' rules"               "$NEVER" "block-zsh-wordsplit/zsh-bare-scalar-loop"
hasnt "  but not a rule that fired"           "$NEVER" "rm-recursive"
hasnt "  nor path-contracts/gen-file-edit"    "$NEVER" "gen-file-edit"
expect_capture "fixture: --days 50 takes in the old one" python3 "$R" --root "$P" --days 50
chk "--days 50 counts git-reset-hard"         "$(printf '%s\n' "$EXPECT_STDOUT" | awk '$2=="git-reset-hard"{print $3}')" 1
(cd "$P/sub" && python3 "$R") >"$T/sub.out" 2>&1
chk "with no --root, the cwd's git toplevel is used" "$(awk '$2=="rm-recursive"{print $3}' "$T/sub.out")" 3

echo; echo "EACH RULE SHOWS ITS MOST RECENT EXAMPLE, REDACTED AGAIN AT PRINT"
# The live report counted 4 force-push fires and could not say what they were,
# though each line holds its (redacted) preview. The newest one in the window
# is printed per rule; fire_log.redact runs again on it, so a log written by
# an older bendit, or by hand, still cannot put a key on the screen.
X="$T/examples"; mkdir -p "$X/.claude/.bendit-state"; git -C "$X" init -q
SAVED_LOG="$LOG"; LOG="$X/.claude/.bendit-state/fires.jsonl"
fixture 4 block-dangerous-bash force-push 'git push --force origin old-branch'
fixture 2 block-dangerous-bash force-push 'git push --force origin main'
fixture 3 block-dangerous-bash force-push 'git push --force origin middle'
fixture 40 block-dangerous-bash rm-recursive 'rm -rf ./outside-window'
fixture 1 block-dangerous-bash rm-recursive "rm -rf ./b && curl -u admin:hunter2secret https://x.test"
fixture 1 block-ls-parsing parses-ls-output "ls | wc -l $(printf '\033')[31m"
LOG="$SAVED_LOG"
expect_capture "most recent example per rule" python3 "$R" --root "$X"
chk "exit 0"                                  "$EXPECT_CODE" 0
EX="$EXPECT_STDOUT"
has "force-push shows its newest preview"     "$EX" "git push --force origin main"
hasnt "  not an older one"                    "$EX" "old-branch"
hasnt "  nor the middle one"                  "$EX" "origin middle"
chk "  on the force-push row"                 "$(printf '%s\n' "$EX" | awk '$2=="force-push"{print $3}')" 3
has "  in a column named for it"              "$EX" "most recent"
hasnt "a fire outside the window is never the example" "$EX" "outside-window"
has "a preview is redacted again at print"    "$EX" "curl -u admin:***"
hasnt "  the password never reaches the screen" "$EX" "hunter2secret"
hasnt "  no escape character from a preview"  "$EX" "$(printf '\033')"
has "  the preview still shows, made safe"    "$EX" "ls | wc -l ?[31m"

echo; echo "CORRUPT LINES ARE SKIPPED, AND COUNTED"
printf '%s\n' '{not json' '["a list"]' '{"ts": "yesterday", "guard": "g", "rule": "r"}' >>"$LOG"
expect_capture "corrupt lines: skipped and counted" python3 "$R" --root "$P"
chk "exit 0"                                  "$EXPECT_CODE" 0
has "says how many were skipped"              "$EXPECT_OUT" "skipped 3 unreadable lines"
chk "  and still counts the good ones"        "$(printf '%s\n' "$EXPECT_STDOUT" | awk '$2=="rm-recursive"{print $3}')" 3

echo; echo "A LOG IT CANNOT READ: NAMED, EXIT 2, NEVER '0 fires'"
U="$T/unreadable"; mkdir -p "$U/.claude/.bendit-state/fires.jsonl"; git -C "$U" init -q
expect_capture "log is a folder: named, exit 2" python3 "$R" --root "$U"
chk "a folder where the log should be exits 2" "$EXPECT_CODE" 2
has "  and names the log"                     "$EXPECT_STDERR" "fires.jsonl"
hasnt "  and never says no refusals"          "$EXPECT_OUT" "no refusals recorded"
if [ "$(id -u)" != 0 ]; then
  U2="$T/unreadable2"; mkdir -p "$U2/.claude/.bendit-state"; git -C "$U2" init -q
  echo '{}' >"$U2/.claude/.bendit-state/fires.jsonl"; chmod 000 "$U2/.claude/.bendit-state/fires.jsonl"
  python3 "$R" --root "$U2" >"$T/u2.out" 2>&1
  chk "a chmod-0 log exits 2"                 "$?" 2
else
  echo "  skip  a chmod-0 log exits 2 (running as root, which can read it anyway)"
fi

echo; echo "A LOG FROM A CLONED REPO CANNOT DRIVE THE TERMINAL"
# fires.jsonl in a repo someone else made is their text: escape sequences,
# C1 controls and bidi overrides in guard or rule print as '?'.
E="$T/escapes"; mkdir -p "$E/.claude/.bendit-state"; git -C "$E" init -q
python3 -c '
import datetime, json
ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
print(json.dumps({"ts": ts, "guard": "evil\x1b]0;pwned\x07guard", "rule": "r\x1b[31m\x9bred\u202eltr", "preview": "x"}))' \
  >"$E/.claude/.bendit-state/fires.jsonl"
python3 "$R" --root "$E" >"$T/esc.out" 2>&1
chk "exit 0"                                  "$?" 0
chk "  no ESC, BEL, C1 or bidi character in the output" \
    "$(python3 -c 'import sys; print(sum(1 for c in open(sys.argv[1], encoding="utf-8").read() if ord(c) in (0x1b, 0x07) or 0x80 <= ord(c) <= 0x9f or 0x202a <= ord(c) <= 0x202e or 0x2066 <= ord(c) <= 0x2069))' "$T/esc.out")" 0
has "  the row still shows, made safe"       "$(cat "$T/esc.out")" "evil?]0;pwned?guard"

echo; echo "STALE WHEN: EACH RULE'S OWN CONDITION FOR A FRESH LOOK, FLAGGED WHEN IT HOLDS"
# A fake plugin: guard-report and fire_log copied beside one fixture guard whose
# STALE_WHEN covers every condition kind, so dates and windows are the test's.
FP="$T/fakeplug"; mkdir -p "$FP/hooks" "$FP/scripts"
# fire_log reads its secret patterns from the Bash guard, so that is copied too.
cp "$R" "$SD/fire_log.py" "$SD/block-dangerous-bash.py" "$FP/scripts/"
cat >"$FP/hooks/hooks.json" <<'JSON'
{"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [
  {"type": "command", "command": "s=$(cat \"${CLAUDE_PLUGIN_ROOT}/hooks/run-hook.sh\"); case x in x) /bin/sh -c \"$s\" bendit guard 8 g1.py;; esac"},
  {"type": "command", "command": "s=$(cat \"${CLAUDE_PLUGIN_ROOT}/hooks/run-hook.sh\"); case x in x) /bin/sh -c \"$s\" bendit guard 8 g2.py;; esac"}]}]}}
JSON
cat >"$FP/scripts/g1.py" <<'PY'
RULES = ['old-date', 'future-date', 'quiet', 'busy', 'long-quiet', 'no-cond']
STALE_WHEN = {
    'old-date': {'review_by': '2020-01-01', 'why': 'the 2020 review'},
    'future-date': {'review_by': '2999-01-01', 'why': 'far off'},
    'quiet': {'quiet_days': 30, 'why': 'quiet means unneeded here'},
    'busy': {'quiet_days': 30, 'why': 'busy rules are needed'},
    'long-quiet': {'quiet_days': 400, 'why': 'needs a long log'},
}
PY
printf "RULES = ['r']\nSTALE_WHEN = {'r': {'quiet_days': 'ten', 'why': 'bad'}}\n" >"$FP/scripts/g2.py"
FR="$FP/scripts/guard-report.py"
SP="$T/staleproj"; mkdir -p "$SP/.claude/.bendit-state"; git -C "$SP" init -q
SAVED_LOG="$LOG"; LOG="$SP/.claude/.bendit-state/fires.jsonl"
expect_capture "stale-when: no log yet" python3 "$FR" --root "$SP"
chk "no log: exit 0" "$EXPECT_CODE" 0
SO="$EXPECT_STDOUT"
has "  a passed review date is flagged even with no log" "$SO" "STALE  g1/old-date: review date 2020-01-01 has passed -- the 2020 review"
has "  a quiet rule is NOT KNOWN with no log, never flagged" "$SO" "g1/quiet (no refusal log yet)"
hasnt "  ...and never called stale" "$SO" "STALE  g1/quiet"
hasnt "  a future review date is not flagged" "$SO" "STALE  g1/future-date"
has "  a malformed STALE_WHEN is named, not dropped" "$SO" "malformed: g2's STALE_WHEN"
has "  the summary counts each kind" "$SO" "1 met, 1 not met, 3 not known yet"
fixture 40 g1 other
fixture 2 g1 busy
fixture 35 g1 quiet
expect_capture "stale-when: a 40-day log" python3 "$FR" --root "$SP"
SO="$EXPECT_STDOUT"
has "quiet 30 days, last fire 35 days ago, log covers 40: STALE" "$SO" "STALE  g1/quiet: no refusal in the last 30 days (the log covers 40) -- quiet means unneeded here"
hasnt "busy (fired 2 days ago) is not stale" "$SO" "STALE  g1/busy"
has "a 400-day condition on a 40-day log is not known yet" "$SO" "g1/long-quiet (the log covers only 40 of 400 days)"
has "  summary" "$SO" "2 met, 2 not met, 1 not known yet"
hasnt "a rule with no condition is never listed under stale when" "$(printf '%s\n' "$SO" | sed -n '/^stale when/,$p')" "no-cond"
LOG="$T/short.jsonl"; SP2="$T/shortproj"; mkdir -p "$SP2/.claude/.bendit-state"; git -C "$SP2" init -q
LOG="$SP2/.claude/.bendit-state/fires.jsonl"; fixture 5 g1 other
python3 "$FR" --root "$SP2" >"$T/short.out" 2>&1
has "a 5-day log: quiet 30 is not known yet" "$(cat "$T/short.out")" "g1/quiet (the log covers only 5 of 30 days)"
printf "RULES = ['r']\nSTALE_WHEN = {'nope': {'quiet_days': 3, 'why': 'x'}}\n" >"$FP/scripts/g2.py"
has "a condition on a rule the guard does not have is malformed" "$(python3 "$FR" --root "$SP2" 2>&1)" "names a rule not in RULES: nope"
printf "RULES = ['r']\nSTALE_WHEN = {'r': {'quiet_days': 3, 'why': 'x', 'when_bored': 1}}\n" >"$FP/scripts/g2.py"
has "an unknown condition kind is malformed" "$(python3 "$FR" --root "$SP2" 2>&1)" "unknown condition when_bored"
printf "RULES = ['r']\nSTALE_WHEN = {'r': {'quiet_days': 3}}\n" >"$FP/scripts/g2.py"
has "a condition with no why is malformed" "$(python3 "$FR" --root "$SP2" 2>&1)" "needs a why"
printf "RULES = ['r']\nSTALE_WHEN = {'r': {'review_by': '2020-13-45', 'why': 'x'}}\n" >"$FP/scripts/g2.py"
has "a review date that is not a date is malformed" "$(python3 "$FR" --root "$SP2" 2>&1)" "review_by is not a YYYY-MM-DD date"
printf "RULES = ['r']\nSTALE_WHEN = {'r': {'quiet_days': True, 'why': 'x'}}\n" >"$FP/scripts/g2.py"
has "quiet_days True is not a number of days" "$(python3 "$FR" --root "$SP2" 2>&1)" "quiet_days is not a whole number of days"
printf "RULES = ['r']\nSTALE_WHEN = {'r': {'quiet_days': 'bad', 'why': 'x'}}\nSTALE_WHEN = {'r': {'review_by': '2020-01-01', 'why': 'the last one wins'}}\n" >"$FP/scripts/g2.py"
has "two STALE_WHEN assignments: the last counts, as at run time" "$(python3 "$FR" --root "$SP2" 2>&1)" "STALE  g2/r: review date 2020-01-01 has passed -- the last one wins"
FUT="$T/futureproj"; mkdir -p "$FUT/.claude/.bendit-state"; git -C "$FUT" init -q
LOG="$FUT/.claude/.bendit-state/fires.jsonl"; fixture -3 g1 other
python3 "$FR" --root "$FUT" >"$T/fut.out" 2>&1
has "a log whose oldest line is in the future covers 0 days, never a negative count" "$(cat "$T/fut.out")" "g1/quiet (the log covers only 0 of 30 days)"
LOG="$SP2/.claude/.bendit-state/fires.jsonl"
printf "RULES = ['r']\nSTALE_WHEN = open('/etc/passwd').read()\n" >"$FP/scripts/g2.py"
python3 "$FR" --root "$SP2" >"$T/code.out" 2>&1
chk "STALE_WHEN that is code is never run: exit 0" "$?" 0
has "  and is reported malformed" "$(cat "$T/code.out")" "malformed: g2's STALE_WHEN"
# The real guards' seeds.
RP="$T/realseeds"; mkdir -p "$RP/.claude/.bendit-state"; git -C "$RP" init -q
LOG="$RP/.claude/.bendit-state/fires.jsonl"; fixture 200 block-dangerous-bash rm-recursive; fixture 1 path-contracts gen-file-edit
expect_capture "stale-when: the real seeds on a 200-day log" python3 "$R" --root "$RP"
SO="$EXPECT_STDOUT"
has "seed: force-with-lease-foreign quiet 180 days is flagged" "$SO" "STALE  block-dangerous-bash/force-with-lease-foreign: no refusal in the last 180 days (the log covers 200)"
has "seed: hot-file-allocation quiet 90 days is flagged" "$SO" "STALE  path-contracts/hot-file-allocation: no refusal in the last 90 days (the log covers 200)"
hasnt "seed: gen-file-edit fired yesterday, not stale" "$SO" "STALE  path-contracts/gen-file-edit"
fixture 10 block-dangerous-bash force-with-lease-foreign
python3 "$R" --root "$RP" >"$T/seed2.out" 2>&1
hasnt "  once the lease rule fires, it is no longer stale" "$(cat "$T/seed2.out")" "STALE  block-dangerous-bash/force-with-lease-foreign"
LOG="$SAVED_LOG"

echo; echo "BAD ARGUMENTS"
python3 "$R" --days nope --root "$P" >/dev/null 2>&1
chk "--days must be a whole number of days" "$?" 2

echo; echo "WHAT IT SAYS (snapshot)"
expect_verify || fail=$((fail+1))

echo; echo "guard-report.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
