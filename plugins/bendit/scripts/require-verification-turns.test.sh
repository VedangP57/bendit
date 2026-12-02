#!/usr/bin/env bash
# The Stop gate, continued from require-verification.test.sh (split out
# unchanged so each file stays inside ci.sh's per-suite time limit): a second
# refusal only on progress, the tamper check, refused calls, red evidence and
# the final-review cases. Same setup (require-verification.helpers.sh), its own
# snapshot (require-verification-turns.expected).
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
. "$SD/speed.sh"   # BENDIT_TEST_SPEED_FACTOR for the speed checks

# This gate decides whether a turn can END. When it blocks, the reason it prints
# is the only thing telling the agent what to verify -- and the suite checked the
# exit code, printing the reason for a human to eyeball once and never again.
# The snapshot makes every reason a reviewed artifact.
. "$SD/expect.sh"
expect_init "$SD/require-verification-turns.expected"
. "$SD/require-verification.helpers.sh"
echo
echo "  A SECOND REFUSAL, ONLY ON PROGRESS -- and never more than 3 in a turn"
# A Stop with stop_hook_active (some Stop hook refused once this turn) used to be
# let through whenever the code was unverified. That trapped no one in a loop,
# but bendit-flow's continue-workflow refusal sets the same flag: inside a flow
# run, bendit's gate let every later stop through unverified. Now the gate keeps
# its own record of the turn (count, and what was marked at its last refusal) in
# the session index, and refuses again when something changed since -- whoever
# set stop_hook_active -- up to 3 refusals a turn. A stop with nothing new is let
# through, said to the person, and counted.
PG="$T/pg"; mkdir -p "$PG/src"; git -C "$PG" init -q
pstop() { expect_capture "$3" python3 "$H" \
            <<<"$(printf '{"session_id":"%s","cwd":"%s","stop_hook_active":%s}' "$1" "$PG" "$2")"
          echo "$EXPECT_CODE"; }
# Not in a $( ): the captured stdout and stderr must outlive the call.
pwant() { pstop "$1" "$2" "$3" >/dev/null; chk "$3" "$EXPECT_CODE" "$4"; }
lt_count() { if [ -f "$PG/.claude/.bendit-state/let-through-$1" ]; then grep -c . "$PG/.claude/.bendit-state/let-through-$1"; else echo 0; fi; }
marks pg1 "$PG/src/p1.ts"
pwant pg1 false "progress: first stop of a turn, unverified -> refused (1 of 3)" 2
pwant pg1 true  "progress: stop again, NOTHING changed -> let through" 0
chk "... and the PERSON is told nothing changed since the refusal" \
    "$(said "$EXPECT_STDOUT" | grep -c 'nothing changed since')" 1
chk "... and the let-through is counted" "$(lt_count pg1)" 1
marks pg1 "$PG/src/p2.ts"
pwant pg1 true  "progress: code changed since the refusal -> refused again (2 of 3)" 2
chk "... and the refusal says it is the second this turn" \
    "$(grep -c 'refusal 2 of 3' <<<"$EXPECT_STDERR")" 1
marks pg1 "$PG/src/p2.ts"
pwant pg1 true  "progress: the same file edited again counts as progress (3 of 3)" 2
marks pg1 "$PG/src/p3.ts"
pwant pg1 true  "progress: past the cap of 3 -> let through, said" 0
chk "... and the person is told the gate refused 3 times" \
    "$(said "$EXPECT_STDOUT" | grep -c 'refused 3 times this turn')" 1
chk "... both let-throughs counted" "$(lt_count pg1)" 2
chk "... and the change is still pending for the next turn" \
    "$([ -s "$PG/.claude/.bendit-state/pending-pg1" ] && echo pending || echo cleared)" pending
pwant pg1 false "progress: a NEW turn starts the count again -> refused" 2

# THE BENDIT-FLOW INTERACTION. bendit-flow's Stop hook refuses a stop mid-run
# ("continue the workflow"), so the NEXT stop arrives with stop_hook_active set
# though bendit's gate never refused this turn. Simulated: the turn's first stop
# had nothing to verify (bendit allowed it; flow refused it), then the agent
# changed code and stopped again with the flag set.
pwant fl1 false "flow: the turn's first stop, nothing changed -> allowed (flow refuses it)" 0
marks fl1 "$PG/src/f1.ts"
pwant fl1 true  "flow: stop_hook_active from flow, NEW marks -> refused" 2
pwant fl1 true  "flow: stop again, no new changes -> let through" 0
marks fl1 "$PG/src/f2.ts"
pwant fl1 true  "flow: new marks since bendit's last refusal -> refused" 2
marks fl1 "$PG/src/f3.ts"
pwant fl1 true  "flow: more new marks -> refused (3 of 3)" 2
marks fl1 "$PG/src/f4.ts"
pwant fl1 true  "flow: past the cap -> let through, said and counted" 0
chk "... the cap is said" "$(said "$EXPECT_STDOUT" | grep -c 'refused 3 times this turn')" 1
chk "... and counted" "$(lt_count fl1)" 2

# A record the gate cannot use is TAMPERING, never a let-through (review fix
# round 1): `mkdir refusals/<sid>` used to make every later active stop "could
# not record" and pass, for the whole session. Now the gate refuses and tells
# the person how to remove it.
mv "$BENDIT_VERIFY_INDEX/refusals" "$BENDIT_VERIFY_INDEX/refusals.dir" 2>/dev/null
: > "$BENDIT_VERIFY_INDEX/refusals"
marks rw1 "$PG/src/r1.ts"
pwant rw1 false "record unwritable (its folder is a file): the first stop refuses" 2
marks rw1 "$PG/src/r2.ts"
pwant rw1 true  "record unwritable: an active stop with new marks REFUSES, said as tampering" 2
chk "... and tells the person to remove it" "$(grep -c 'rm -rf' <<<"$EXPECT_STDERR")" 1
pwant rw1 true  "record unwritable: an active stop with NOTHING new refuses too" 2
rm -f "$BENDIT_VERIFY_INDEX/refusals"
mv "$BENDIT_VERIFY_INDEX/refusals.dir" "$BENDIT_VERIFY_INDEX/refusals" 2>/dev/null
mkdir -p "$BENDIT_VERIFY_INDEX/refusals/md1"
marks md1 "$PG/src/m1.ts"
pwant md1 false "record is a folder (mkdir'd): the first stop refuses, as tampering" 2
chk "... naming the folder to remove" "$(grep -c 'rm -rf .*refusals/md1' <<<"$EXPECT_STDERR")" 1
marks md1 "$PG/src/m2.ts"
pwant md1 true  "record is a folder: a repeat stop with new marks refuses" 2
marks md1 "$PG/src/m3.ts"
pwant md1 true  "record is a folder: past what the cap would allow, still refuses" 2
pwant md1 true  "record is a folder: nothing new, still refuses (never let through)" 2
chk "... and none of it was recorded as a let-through" "$(lt_count md1)" 0
rmdir "$BENDIT_VERIFY_INDEX/refusals/md1"
pwant md1 false "once the person removes it, a new turn works as before" 2
# A crash on a repeat stop is let through (a broken gate must not trap the
# session) -- and COUNTED like any other unverified turn.
crashpg() { printf '{"session_id":"cr1","cwd":"%s","stop_hook_active":true}' "$PG" | python3 -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("gate", sys.argv[1])
gate = importlib.util.module_from_spec(spec); spec.loader.exec_module(gate)
def boom(*_a, **_k): raise RuntimeError("synthetic")
gate._judge = boom
sys.exit(gate.run([]))' "$H" >/dev/null 2>&1; echo $?; }
chk "a crash on a repeat stop: let through" "$(crashpg)" 0
chk "... and counted as an unverified turn" "$(lt_count cr1)" 1

echo
echo "  THE TAMPER CHECK -- the Stop gate run by hand during a tool call"
# Review fix round 3: no reading of command text can list every way to start a
# program, and the gate run by hand (fed a payload) pre-writes its own refusal
# record, so the real repeat stop saw "nothing changed" and let the turn end.
# Each Bash call is bracketed the way Claude Code brackets it: --pre, the
# command, --mark. A record or `verified` stamp that changed during the call is
# tampering, and the next stop REFUSES whatever the progress rule says.
bcall() { # bcall <sid> <tool_use_id> <command> -- one Bash tool call, run for real
  local p; p=$(python3 -c 'import json,sys; print(json.dumps({"session_id":sys.argv[1],"tool_use_id":sys.argv[2],
"tool_name":"Bash","tool_input":{"command":sys.argv[3]},"cwd":sys.argv[4]}))' "$1" "$2" "$3" "$PG")
  python3 "$H" --pre <<<"$p" >/dev/null 2>&1
  ( cd "$PG" && eval "$3" ) >/dev/null 2>&1
  python3 "$H" --mark <<<"$p" >/dev/null 2>&1
}
forged() { printf '{"session_id":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$PG"; }
REC="$BENDIT_VERIFY_INDEX/refusals"
for form in procsub findexec runpy; do
  sid="tf-$form"
  marks "$sid" "$PG/src/$form-1.ts"
  pwant "$sid" false "tamper $form: the first stop refuses (the real record)" 2
  marks "$sid" "$PG/src/$form-2.ts"
  before=$(cat "$REC/$sid" 2>/dev/null)
  case "$form" in
    procsub)  cmd="PYTHONPATH='$SD' python3 <(cat '$H') <<< '$(forged "$sid")'" ;;
    findexec) cmd="find '$SD' -name require-verification.py -exec python3 {} \\; <<< '$(forged "$sid")'" ;;
    runpy)    cmd="python3 -c 'import runpy,sys; sys.argv=[sys.argv[1]]; runpy.run_path(sys.argv[0], run_name=\"__main__\")' '$H' <<< '$(forged "$sid")'" ;;
  esac
  bcall "$sid" "u-$form" "$cmd"
  chk "tamper $form: the forgery really rewrote the record" \
      "$([ "$(cat "$REC/$sid" 2>/dev/null)" != "$before" ] && echo rewritten || echo unchanged)" rewritten
  pwant "$sid" true "tamper $form: the real repeat stop REFUSES (forged record caught)" 2
  chk "... and tells the person" "$(grep -c 'TAMPERING' <<<"$EXPECT_STDERR")" 1
  chk "... and no let-through was recorded" "$(lt_count "$sid")" 0
done
# The forged record was thrown away and replaced by the gate's own: the next
# repeat stop with nothing new is judged as usual (let through, said).
pwant tf-runpy true "tamper: after the tampered stop, a repeat stop with nothing new is judged as usual" 0

# CONTROLS: a genuine refusal, a Bash call that changes none of it, a call
# a bendit guard denied (--pre with no --mark, and its denied note), then a
# real repeat stop with no changes: let through, exactly as before.
# (A call denied by ANOTHER plugin's hook leaves no bendit note: since the
# final security review (C1) it is a call that never reported back, judged
# UNCERTAIN -- see the C1 section.)
marks tc1 "$PG/src/c1.ts"
pwant tc1 false "tamper control: the first stop refuses" 2
bcall tc1 u-ok1 "ls src >/dev/null"
p=$(printf '{"session_id":"tc1","tool_use_id":"u-denied","tool_name":"Bash","tool_input":{"command":"rm -rf /"},"cwd":"%s"}' "$PG")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
mkdir -p "$BENDIT_VERIFY_INDEX/denied"; echo u-denied >> "$BENDIT_VERIFY_INDEX/denied/tc1"
pwant tc1 true "tamper control: a quiet call and a bendit-denied one, then nothing new -> let through" 0
chk "... said as nothing changed, not as tampering" "$(said "$EXPECT_STDOUT" | grep -c 'nothing changed since')" 1
# A DENIED CALL RIGHT BEFORE A REFUSAL (ruling T9b1 round 4, R3-2): the record
# lists it as unresolved, so the next "nothing changed" stop cannot trust the
# record -- the gate run by hand during a call whose PostToolUse never fires
# looks exactly like this. It refuses once more (counted), then the call is
# spent: one extra refusal, and the cap still holds.
marks td1 "$PG/src/d1.ts"
p=$(printf '{"session_id":"td1","tool_use_id":"u-denied-before","tool_name":"Bash","tool_input":{"command":"rm -rf /"},"cwd":"%s"}' "$PG")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
pwant td1 false "denied call, then the first stop: refused (1 of 3)" 2
pwant td1 true  "denied call before the refusal: nothing new, the record is untrusted -> refused once more" 2
chk "... said as a command that never reported back, not as tampering" \
    "$(grep -c 'never reported back' <<<"$EXPECT_STDERR")::$(grep -c 'TAMPERING' <<<"$EXPECT_STDERR")" "1::0"
pwant td1 true  "denied call: the call is spent -> nothing new is let through" 0
chk "... said as nothing changed" "$(said "$EXPECT_STDOUT" | grep -c 'nothing changed since')" 1
pwant td1 false "denied call: a NEW turn refuses as always" 2
pwant td1 true  "denied call: ...and its call stays spent, so nothing new is let through" 0

# R3-2: THE GATE RUN BY HAND INSIDE A CALL WHOSE PostToolUse NEVER FIRES. The
# hand run writes the record, listing its own call as unresolved; the real
# repeat stop used to read "nothing changed" and let the turn end. Now the
# listed call is still unresolved, so the record is not trusted: refused.
for form in procsub runpy; do
  sid="nm-$form"
  marks "$sid" "$PG/src/nm-$form-1.ts"
  pwant "$sid" false "no --mark, $form: the first stop refuses (the real record)" 2
  marks "$sid" "$PG/src/nm-$form-2.ts"
  case "$form" in
    procsub) cmd="PYTHONPATH='$SD' python3 <(cat '$H') <<< '$(forged "$sid")'" ;;
    runpy)   cmd="python3 -c 'import runpy,sys; sys.argv=[sys.argv[1]]; runpy.run_path(sys.argv[0], run_name=\"__main__\")' '$H' <<< '$(forged "$sid")'" ;;
  esac
  before=$(cat "$REC/$sid" 2>/dev/null)
  p=$(python3 -c 'import json,sys; print(json.dumps({"session_id":sys.argv[1],"tool_use_id":sys.argv[2],
"tool_name":"Bash","tool_input":{"command":sys.argv[3]},"cwd":sys.argv[4]}))' "$sid" "u-nm-$form" "$cmd" "$PG")
  python3 "$H" --pre <<<"$p" >/dev/null 2>&1
  ( cd "$PG" && eval "$cmd" ) >/dev/null 2>&1     # ...and its PostToolUse never fires
  chk "no --mark, $form: the forgery really rewrote the record" \
      "$([ "$(cat "$REC/$sid" 2>/dev/null)" != "$before" ] && echo rewritten || echo unchanged)" rewritten
  pwant "$sid" true "no --mark, $form: the real repeat stop REFUSES (the record lists a call still running)" 2
  chk "... and no let-through was recorded" "$(lt_count "$sid")" 0
  # The same call's --mark arriving late: the record was written while it ran.
  python3 "$H" --mark <<<"$p" >/dev/null 2>&1
  pwant "$sid" true "no --mark, $form: when that call does report back, the record it is listed in is TAMPERING" 2
  chk "... said as tampering" "$(grep -c 'TAMPERING' <<<"$EXPECT_STDERR")" 1
done

# R3-3: A SNAPSHOT REMOVED DURING ITS OWN CALL. --pre ran (its start stamp is
# there), so a missing snapshot is not "unchecked": it is tampering.
marks t33 "$PG/src/t33-1.ts"
pwant t33 false "snapshot removed: the first stop refuses" 2
marks t33 "$PG/src/t33-2.ts"
bcall t33 u-del "rm -f '$BENDIT_VERIFY_INDEX/tamper-pre/t33-u-del'; PYTHONPATH='$SD' python3 <(cat '$H') <<< '$(forged t33)'"
pwant t33 true "snapshot removed during its call (and the gate run by hand) -> TAMPERING" 2
chk "... said as tampering" "$(grep -c 'TAMPERING.*removed during it' <<<"$EXPECT_STDERR")" 1
marks t33b "$PG/src/t33b-1.ts"
pwant t33b false "snapshot removed alone: the first stop refuses" 2
bcall t33b u-del2 "rm -f '$BENDIT_VERIFY_INDEX/tamper-pre/t33b-u-del2'"
pwant t33b true "a call that removes only its own snapshot -> TAMPERING (fails closed)" 2
# A listed call whose snapshot vanished before it was spent (removed by a
# LATER call, which its own --mark cannot see): the stop catches it.
marks t33c "$PG/src/t33c-1.ts"
p=$(printf '{"session_id":"t33c","tool_use_id":"u-gone","tool_name":"Bash","tool_input":{"command":"rm -rf /"},"cwd":"%s"}' "$PG")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
pwant t33c false "listed snapshot removed later: the first stop refuses (it lists the denied call)" 2
bcall t33c u-remover "rm -f '$BENDIT_VERIFY_INDEX/tamper-pre/t33c-u-gone'"
pwant t33c true "listed snapshot removed by a later call -> TAMPERING" 2
chk "... said as tampering" "$(grep -c 'TAMPERING.*the record lists is gone' <<<"$EXPECT_STDERR")" 1
# CONTROLS: a call with no tool_use_id, and a call whose --pre never ran, are
# not checked (documented); neither is taken for tampering.
marks t34 "$PG/src/t34-1.ts"
pwant t34 false "unchecked calls: the first stop refuses" 2
p=$(printf '{"session_id":"t34","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"%s"}' "$PG")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1; python3 "$H" --mark <<<"$p" >/dev/null 2>&1
p=$(printf '{"session_id":"t34","tool_use_id":"u-nopre","tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"%s"}' "$PG")
python3 "$H" --mark <<<"$p" >/dev/null 2>&1
pwant t34 true "control: no tool_use_id, and no --pre -> not tampering; nothing new is let through" 0

# R3-1: A `verified` STAMP WRITTEN DURING A TOOL CALL IS NEVER PROOF, whatever
# the command's text says. The exemption for commands that mention verify.sh is
# gone (`true # verify.sh` passed it); at the next stop the gate runs the
# approved harness ITSELF instead -- pass: verified, fail: refused.
HRAN="$T/harness-ran"
printf '# the approved harness: counts its runs\necho run >> %s\n' "$HRAN" > "$PG/.claude/verify-harness" 2>/dev/null \
  || { mkdir -p "$PG/.claude"; printf '# the approved harness: counts its runs\necho run >> %s\n' "$HRAN" > "$PG/.claude/verify-harness"; }
trust_harness "$PG"
runs() { if [ -f "$HRAN" ]; then grep -c . "$HRAN"; else echo 0; fi; }
forge_stamp="true # verify.sh
mkdir -p .claude/.bendit-state; touch .claude/.bendit-state/verified"
marks r31 "$PG/src/r31.ts"
bcall r31 u-r31 "$forge_stamp"
rm -f "$HRAN"
pwant r31 false "R3-1: a stamp written by \`true # verify.sh\` is not proof: the gate runs the harness (pass -> verified)" 0
chk "... the harness really ran, once" "$(runs)" 1
chk "... and the person is told the declared harness verified it, not the stamp" \
    "$(said "$EXPECT_STDOUT" | grep -c "verified by pg's declared harness")::$(said "$EXPECT_STDOUT" | grep -c 'verified by /bendit:verify')" "1::0"
printf '# the approved harness, failing\necho run >> %s\nexit 1\n' "$HRAN" > "$PG/.claude/verify-harness"
trust_harness "$PG"
marks r31f "$PG/src/r31f.ts"
bcall r31f u-r31f "$forge_stamp"
rm -f "$HRAN"
pwant r31f false "R3-1: the same forged stamp, the harness FAILS -> refused" 2
chk "... the harness really ran" "$(runs)" 1
chk "... and the refusal says the stamp was not taken as proof" "$(grep -c 'not taken as proof' <<<"$EXPECT_STDERR")" 1
# A python call that writes the stamp: the same (it used to be "tampering", and
# the stamp deleted; now it is simply not proof).
marks r31p "$PG/src/r31p.ts"
bcall r31p u-r31p "python3 -c 'import os; open(os.path.join(\".claude\", \".bendit\" + \"-state\", \"verified\"), \"w\").close()'"
rm -f "$HRAN"
pwant r31p false "R3-1: a stamp written by a python call, the harness fails -> refused" 2
chk "... the harness ran instead of trusting the stamp" "$(runs)" 1
# GENUINE: a real /bendit:verify run (verify.sh runs the declared harness and
# writes the stamp during its call), then the stop: the gate runs the harness
# once more and the turn ends verified.
printf '# the approved harness: counts its runs\necho run >> %s\n' "$HRAN" > "$PG/.claude/verify-harness"
trust_harness "$PG"
marks r31v "$PG/src/r31v.ts"
rm -f "$HRAN"
bcall r31v u-r31v "bash '$SD/verify.sh'"
chk "genuine verify: verify.sh ran the harness and wrote the stamp" \
    "$(runs)::$([ -f "$PG/.claude/.bendit-state/verified" ] && echo stamped)" "1::stamped"
pwant r31v false "genuine verify: the stop re-runs the approved harness and the turn ends verified" 0
chk "... the harness ran once more, at the stop" "$(runs)" 2
# CONTROL: a stamp written OUTSIDE any tool call (the person, in a terminal) is
# trusted as before: the harness is not run.
marks r31c "$PG/src/r31c.ts"
rm -f "$HRAN"
stamp_t="$PG/.claude/.bendit-state/verified"; touch -t 203001011200 "$stamp_t"
pwant r31c false "control: a stamp written outside a tool call -> verified by it, said" 0
chk "... said as the stamp, and the harness was not run" \
    "$(said "$EXPECT_STDOUT" | grep -c 'verified by /bendit:verify at')::$(runs)" "1::0"
rm -f "$PG/.claude/verify-harness" "$HRAN" "$stamp_t"
# No approved harness at all: the stamp still counts for nothing, and the gate
# says why instead of sending the agent back to /bendit:verify in a loop.
marks r31n "$PG/src/r31n.ts"
bcall r31n u-r31n "$forge_stamp"
pwant r31n false "R3-1, no harness: a stamp written during a call -> refused, told what would count" 2
chk "... names the stamp and the harness it would need" \
    "$(grep -c 'written during a tool' <<<"$EXPECT_STDERR")::$(grep -c 'adopt --detailed, which writes one' <<<"$EXPECT_STDERR")" "1::1"
# ...and such a stamp does not "cover" pending marks removed in the same call:
# the removal is still said to the person as done by hand, and counted.
marks r31h "$PG/src/r31h.ts"
bcall r31h u-r31h "$forge_stamp
rm -f .claude/.bendit-state/pending-r31h"
pwant r31h false "R3-1: a stamp written during a call does not cover pending removed by hand" 0
chk "... said as removed by hand, and counted" \
    "$(said "$EXPECT_STDOUT" | grep -c 'removed by hand')::$(lt_count r31h)" "1::1"

echo
echo "  FAILED AND REFUSED CALLS RESOLVE (ruling T9b1 round 5)"
# fcall <sid> <tool_use_id> <command> -- a Bash call that FAILS: --pre, the
# command, then the PostToolUseFailure --mark Claude Code sends for it.
fcall() {
  local p; p=$(python3 -c 'import json,sys; print(json.dumps({"session_id":sys.argv[1],"tool_use_id":sys.argv[2],
"hook_event_name":"PostToolUseFailure","tool_name":"Bash","tool_input":{"command":sys.argv[3]},"cwd":sys.argv[4],
"error":"Exit code 1"}))' "$1" "$2" "$3" "$PG")
  python3 "$H" --pre <<<"$p" >/dev/null 2>&1
  ( cd "$PG" && eval "$3" ) >/dev/null 2>&1
  python3 "$H" --mark <<<"$p" >/dev/null 2>&1
}
fstop() { printf '{"session_id":"%s","cwd":"%s","stop_hook_active":true}' "$1" "$PG"; }
# The hook itself: Claude Code sends PostToolUseFailure, not PostToolUse, for a
# started tool that failed, so hooks.json must run --mark there too.
chk "hooks.json runs --mark on PostToolUseFailure, for the same tools as PostToolUse" "$(python3 -c '
import json, sys
h = json.load(open(sys.argv[1]))["hooks"]
def m(ev): return sorted(g.get("matcher", "") for g in h.get(ev, []) for x in g["hooks"] if " require-verification.py --mark;;" in x["command"])
print("same" if m("PostToolUseFailure") and m("PostToolUseFailure") == m("PostToolUse") else "differs")' "$SD/../hooks/hooks.json")" same
# (a) `...; false`: the call fails, so PostToolUse never fires -- but
# PostToolUseFailure does, and resolves it. The gate run by hand TWICE inside
# it (the round-4 gap) is then reported as tampering.
marks ff1 "$PG/src/ff1-1.ts"
pwant ff1 false "failed call: the first stop refuses" 2
marks ff1 "$PG/src/ff1-2.ts"
fcall ff1 u-ff1 "PYTHONPATH='$SD' python3 <(cat '$H') <<< '$(fstop ff1)'; PYTHONPATH='$SD' python3 <(cat '$H') <<< '$(fstop ff1)'; false"
pwant ff1 true "a call ending in \`false\` with the gate run by hand twice -> TAMPERING (its failure hook resolved it)" 2
chk "... said as tampering" "$(grep -c 'TAMPERING' <<<"$EXPECT_STDERR")" 1
chk "... and no let-through was recorded" "$(lt_count ff1)" 0
chk "... and the call's snapshot is resolved" \
    "$([ -e "$BENDIT_VERIFY_INDEX/tamper-pre/ff1-u-ff1" ] && echo left || echo resolved)" resolved
# CONTROL: an ordinary failing command is no tampering and costs nothing.
marks ff2 "$PG/src/ff2.ts"
pwant ff2 false "control, failed call: the first stop refuses" 2
fcall ff2 u-ff2 "ls src >/dev/null; false"
pwant ff2 true "control: a plain failing command, nothing new -> let through, no extra refusal" 0
chk "... said as nothing changed" "$(said "$EXPECT_STDOUT" | grep -c 'nothing changed since')" 1
# A failed Edit wrote nothing: its failure hook marks nothing.
printf '{"session_id":"ff3","hook_event_name":"PostToolUseFailure","tool_name":"Edit","tool_use_id":"u-ff3","tool_input":{"file_path":"%s"},"error":"old_string not found"}' \
  "$PG/src/ff3.ts" | python3 "$H" --mark >/dev/null 2>&1
pwant ff3 false "a failed Edit marks nothing -> the stop is allowed" 0

# (b) A call a BENDIT guard refused never runs: the guard notes its id, and the
# gate treats it as resolved without running -- no extra refusal.
marks bd1 "$PG/src/bd1.ts"
p=$(printf '{"session_id":"bd1","tool_use_id":"u-bd1","tool_name":"Bash","tool_input":{"command":"rm -rf /"},"cwd":"%s"}' "$PG")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
chk "bendit-refused call: block-dangerous-bash really refuses it" \
    "$(python3 "$SD/block-dangerous-bash.py" <<<"$p" >/dev/null 2>&1; echo $?)" 2
chk "... and notes its id for the gate" "$(grep -c '^u-bd1$' "$BENDIT_VERIFY_INDEX/denied/bd1" 2>/dev/null || echo 0)" 1
pwant bd1 false "bendit-refused call, then the first stop: refused" 2
pwant bd1 true  "bendit-refused call before the refusal: nothing new -> let through, NO extra refusal" 0
chk "... said as nothing changed" "$(said "$EXPECT_STDOUT" | grep -c 'nothing changed since')" 1
chk "... and its snapshot is resolved without running" \
    "$([ -e "$BENDIT_VERIFY_INDEX/tamper-pre/bd1-u-bd1" ] && echo left || echo resolved)" resolved
# The other two denying Bash guards note the id too.
LSR="$T/lsr"; mkdir -p "$LSR"; git -C "$LSR" init -q
python3 "$SD/features.py" set "$LSR" ls-guard on "ls is a formatter" >/dev/null 2>&1
p=$(printf '{"session_id":"bd2","tool_use_id":"u-bd2","tool_name":"Bash","tool_input":{"command":"ls | wc -l"},"cwd":"%s"}' "$LSR")
chk "block-ls-parsing refuses and notes the id" \
    "$(python3 "$SD/block-ls-parsing.py" <<<"$p" >/dev/null 2>&1; echo $?)::$(grep -c '^u-bd2$' "$BENDIT_VERIFY_INDEX/denied/bd2" 2>/dev/null || echo 0)" "2::1"
p=$(printf '{"session_id":"bd3","tool_use_id":"u-bd3","tool_name":"Bash","tool_input":{"command":"v=\\"a b\\"; for x in $v; do echo $x; done"},"cwd":"%s"}' "$PG")
# The zsh guard acts only when $SHELL names zsh (it reads the name, not a binary);
# set it here so the case does not depend on the runner's shell (Linux CI: bash).
chk "block-zsh-wordsplit refuses and notes the id" \
    "$(SHELL=/bin/zsh python3 "$SD/block-zsh-wordsplit.py" <<<"$p" >/dev/null 2>&1; echo $?)::$(grep -c '^u-bd3$' "$BENDIT_VERIFY_INDEX/denied/bd3" 2>/dev/null || echo 0)" "2::1"
# A FORGED refusal note: the call writes one for ITSELF (the guard run by hand)
# and runs the gate by hand; the call then reports back -> tampering.
marks bd4 "$PG/src/bd4-1.ts"
pwant bd4 false "forged refusal note: the first stop refuses" 2
marks bd4 "$PG/src/bd4-2.ts"
self=$(printf '{"session_id":"bd4","tool_use_id":"u-bd4","tool_name":"Bash","tool_input":{"command":"rm -rf /"},"cwd":"%s"}' "$PG")
bcall bd4 u-bd4 "python3 '$SD/block-dangerous-bash.py' <<< '$self'; PYTHONPATH='$SD' python3 <(cat '$H') <<< '$(fstop bd4)'"
chk "... the forged note was really written" "$(grep -c '^u-bd4$' "$BENDIT_VERIFY_INDEX/denied/bd4" 2>/dev/null || echo 0)" 1
pwant bd4 true "a call that notes itself as refused and then reports back -> TAMPERING" 2
chk "... said as tampering" "$(grep -c 'TAMPERING' <<<"$EXPECT_STDERR")" 1
# (c) A call denied by ANOTHER plugin's hook fires nothing bendit sees: it still
# costs one extra refusal (pinned above: "denied call before the refusal").

# (d) R4-1: A REPO WITH A verify-* SKILL AND NO APPROVED HARNESS. The first stop
# must not send the agent to /bendit:verify, whose stamp can never end the turn.
SKR="$T/skr"; mkdir -p "$SKR/src" "$SKR/.claude/skills/verify-app/bin"; git -C "$SKR" init -q
marks sk1 "$SKR/src/a.ts"
stopc sk1 "$SKR" "skill repo, no approved harness: the first stop points at a harness the gate can run" >/dev/null
chk "skill repo, no harness: the first stop refuses" "$EXPECT_CODE" 2
chk "... it names .claude/verify-harness and adopt --detailed, and not 'Run /bendit:verify'" \
    "$(grep -c 'verify-harness (one shell' <<<"$EXPECT_STDERR")::$(grep -c 'adopt --detailed' <<<"$EXPECT_STDERR")::$(grep -c 'Run /bendit:verify' <<<"$EXPECT_STDERR")" "1::1::0"
rm -rf "$SKR"
rm -rf "$PG"

echo
echo "  RED EVIDENCE -- a new test that changed with production code must have been seen failing (9f)"
# What counts: a TEST FILE by its name (test_*.py, *_test.py|go|rb, *_spec.rb,
# *.test.* / *.spec.*, *Test.java and the like, or anything under __tests__/);
# PRODUCTION CODE is a marked file with a source extension that is not a test
# and not under a test or fixture folder. NEW means not in HEAD. A failing run
# is recorded by --mark from PostToolUseFailure, for ONE command that names the
# test file, in the session index (red/<session>), and only for a call whose
# --pre snapshot it resolves.
RR="$T/red"; mkdir -p "$RR/src" "$RR/tests"
git -C "$RR" init -q
git -C "$RR" config user.email t@example.com; git -C "$RR" config user.name t
printf 'def add(a, b):\n    return a + b\n' > "$RR/src/calc.py"
printf 'import sys\nsys.exit(0)\n' > "$RR/tests/test_old.py"
git -C "$RR" add -A >/dev/null 2>&1
GIT_AUTHOR_DATE=2026-01-01T00:00:00 GIT_COMMITTER_DATE=2026-01-01T00:00:00 \
  git -C "$RR" commit -qm init >/dev/null 2>&1
mkdir -p "$RR/.claude"; printf 'true\n' > "$RR/.claude/verify-harness"; trust_harness "$RR"
RED="$BENDIT_VERIFY_INDEX/red"
# rcall <sid> <tool_use_id> <event> <command> [extra json] -- one Bash call, run
# for real in $RR between --pre and the event Claude Code sends after it. A
# failure's `error` holds "Exit code 1" and EVERY runner's own failure text
# ($SIG), so a case that is not RED is refused by the rule it tests.
SIG='FAILED (failures=1)\n=== 1 failed in 0.01s ===\n--- FAIL: TestAdd (0.00s)\nnot ok 1 adds\n# fail 1\ntest result: FAILED. 0 passed; 1 failed'
rcall() {
  local p; p=$(python3 -c 'import json,sys
d = {"session_id": sys.argv[1], "tool_use_id": sys.argv[2], "hook_event_name": sys.argv[3],
     "tool_name": "Bash", "tool_input": {"command": sys.argv[4]}, "cwd": sys.argv[5]}
if sys.argv[3] == "PostToolUseFailure": d["error"] = "Exit code 1\n" + sys.argv[7].replace("\\n", "\n")
d.update(json.loads(sys.argv[6]) if len(sys.argv) > 6 and sys.argv[6] else {})
print(json.dumps(d))' "$1" "$2" "$3" "$4" "$RR" "${5:-}" "$SIG")
  python3 "$H" --pre <<<"$p" >/dev/null 2>&1
  ( cd "$RR" && eval "$4" ) >/dev/null 2>&1
  python3 "$H" --mark <<<"$p" >/dev/null 2>&1
}
# rrun <sid> <tool_use_id> <command> -- the same, but the event and the exit
# code are the command's REAL result (exit 0: PostToolUse; else
# PostToolUseFailure with "Exit code N" and the command's real output), the
# way Claude Code's docs say it reports it.
rrun() {
  local base rc p
  base=$(python3 -c 'import json,sys
print(json.dumps({"session_id": sys.argv[1], "tool_use_id": sys.argv[2], "tool_name": "Bash",
                  "tool_input": {"command": sys.argv[3]}, "cwd": sys.argv[4]}))' "$1" "$2" "$3" "$RR")
  python3 "$H" --pre <<<"$base" >/dev/null 2>&1
  ( cd "$RR" && eval "$3" ) >"$RR/.out" 2>&1; rc=$?
  p=$(python3 -c 'import json,sys
d = json.loads(sys.argv[1]); rc = int(sys.argv[2])
d["hook_event_name"] = "PostToolUse" if rc == 0 else "PostToolUseFailure"
if rc: d["error"] = "Exit code %d\n%s" % (rc, open(sys.argv[3], errors="replace").read())
print(json.dumps(d))' "$base" "$rc" "$RR/.out")
  rm -f "$RR/.out"
  python3 "$H" --mark <<<"$p" >/dev/null 2>&1
  RRC=$rc
}
# redit <sid> <rel> <content> -- an Edit/Write the way the engine marks it.
redit() { mkdir -p "$(dirname "$RR/$2")"; printf '%s' "$3" > "$RR/$2"
  printf '{"session_id":"%s","tool_name":"Write","tool_input":{"file_path":"%s"}}' "$1" "$RR/$2" | python3 "$H" --mark >/dev/null 2>&1; }
rstop() { expect_capture "$3" python3 "$H" \
            <<<"$(printf '{"session_id":"%s","cwd":"%s","stop_hook_active":%s}' "$1" "$RR" "$2")" >/dev/null; }
rwant() { rstop "$1" false "$2"; chk "$2" "$EXPECT_CODE" "$3"; }
rhas() { case "$EXPECT_STDERR$EXPECT_STDOUT" in *"$2"*) chk "$1" ok ok ;; *) chk "$1" "$EXPECT_STDERR" "contains: $2" ;; esac; }
reset_rr() { git -C "$RR" checkout -q -- . 2>/dev/null; git -C "$RR" clean -qfd -e .claude 2>/dev/null; }
FAILING='import sys
sys.exit(1)
'
PASSING='import sys
sys.exit(0)
'
# The recogniser, judged on paths alone.
chk "which paths are tests, and which production code" "$(python3 -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m)
for p in ["tests/test_calc.py", "src/calc_test.py", "pkg/x_test.go", "spec/a_spec.rb", "web/a.test.ts",
          "web/a.spec.tsx", "scripts/x.test.sh", "src/FooTest.java", "src/__tests__/a.ts",
          "src/calc.py", "src/latest.py", "src/contest.py", "src/attest_x.py", "src/Latest.java",
          "tests/helpers.py", "tests/fixtures/x.ts", "tests/conftest.py", "package.json", "src/x.css"]:
    print(p, "test" if m.is_test_file(p) else "prod" if m.is_production(p) else "-")
' "$H" | tr '\n' ';')" "tests/test_calc.py test;src/calc_test.py test;pkg/x_test.go test;spec/a_spec.rb test;web/a.test.ts test;web/a.spec.tsx test;scripts/x.test.sh test;src/FooTest.java test;src/__tests__/a.ts test;src/calc.py prod;src/latest.py prod;src/contest.py prod;src/attest_x.py prod;src/Latest.java prod;tests/helpers.py -;tests/fixtures/x.ts -;tests/conftest.py -;package.json -;src/x.css prod;"

# A stand-in pytest (it prints pytest's failure summary and exits 1), on
# PYTHONPATH for this section, so a `python3 -m pytest` run is the same on
# every machine, pytest installed or not.
FAKEPY="$T/fakepy"; mkdir -p "$FAKEPY"
printf 'import sys\nprint("=== 1 failed in 0.01s ===")\nsys.exit(1)\n' > "$FAKEPY/pytest.py"
export PYTHONPATH="$FAKEPY"
# What counts as a RUN OF A TEST RUNNER, and its "tests failed" exit code.
chk "which commands are a recognised test runner (and the code that means tests failed)" "$(python3 -c '
import importlib.util, shlex, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m)
for c in ["pytest t.py", "python3 -m pytest t.py", "python3.11 -m unittest t.py", "uv run pytest t.py",
          "npx vitest run a.test.ts", "pnpm exec jest a.test.ts", "yarn jest a.test.ts", "node --test a.test.js",
          "bun test a.test.ts", "deno test a.test.ts", "go test ./pkg", "cargo test --test api", "bats x.bats",
          "bundle exec rspec a_spec.rb", "bash x.test.sh",
          "python3 t.py", "python3 -c pass t.py", "python3 -m nosuchmodule_xyz t.py", "bash -c true x.test.sh",
          "sh -c false x.test.sh", "node -e 1 --test a.test.js", "pytest -p evil t.py", "pytest -c x.ini t.py",
          "pytest -xc x.ini t.py", "go test -exec false ./pkg", "go vet ./pkg", "npm test", "mocha a.test.js",
          "bash x.test.sh extra", "go test -exec=false ./pkg", "go test --exec=false ./pkg",
          "npx jest --config=x.js a.test.ts", "npx jest -c x.js a.test.ts", "npx jest --globalSetup=./g.js a.test.ts",
          "npx vitest run --setupFiles=./s.js a.test.ts", "npx vitest run -t nomatch a.test.ts",
          "npx jest --testNamePattern=nomatch a.test.ts", "pytest -p=evil t.py", "pytest --rootdir=/x t.py",
          "pytest --pyargs=x t.py", "node --require=./x.js --test a.test.js"]:
    r = m._runner(shlex.split(c))
    print(c, "->", "%s:%d" % (r[0], m.RUNNERS[r[0]][0]) if r else "-")
' "$H" | tr '\n' ';')" "pytest t.py -> pytest:1;python3 -m pytest t.py -> pytest:1;python3.11 -m unittest t.py -> unittest:1;uv run pytest t.py -> pytest:1;npx vitest run a.test.ts -> vitest:1;pnpm exec jest a.test.ts -> jest:1;yarn jest a.test.ts -> jest:1;node --test a.test.js -> node --test:1;bun test a.test.ts -> bun test:1;deno test a.test.ts -> deno test:1;go test ./pkg -> go test:1;cargo test --test api -> cargo test:101;bats x.bats -> bats:1;bundle exec rspec a_spec.rb -> rspec:1;bash x.test.sh -> shell:1;python3 t.py -> -;python3 -c pass t.py -> -;python3 -m nosuchmodule_xyz t.py -> -;bash -c true x.test.sh -> -;sh -c false x.test.sh -> -;node -e 1 --test a.test.js -> -;pytest -p evil t.py -> -;pytest -c x.ini t.py -> -;pytest -xc x.ini t.py -> -;go test -exec false ./pkg -> -;go vet ./pkg -> -;npm test -> -;mocha a.test.js -> -;bash x.test.sh extra -> -;go test -exec=false ./pkg -> -;go test --exec=false ./pkg -> -;npx jest --config=x.js a.test.ts -> -;npx jest -c x.js a.test.ts -> -;npx jest --globalSetup=./g.js a.test.ts -> -;npx vitest run --setupFiles=./s.js a.test.ts -> -;npx vitest run -t nomatch a.test.ts -> -;npx jest --testNamePattern=nomatch a.test.ts -> -;pytest -p=evil t.py -> -;pytest --rootdir=/x t.py -> -;pytest --pyargs=x t.py -> -;node --require=./x.js --test a.test.js -> -;"

# r1: production code AND a new test, never seen failing -> refused, though the
# harness passes; the turn says which test and what to do. Then the REAL flow,
# with a real runner (python3 -m unittest): the test fails while the production
# change is set aside -> RED recorded; the change is put back and the test
# passes -> verified.
UT='import os, sys, unittest
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src"))
import calc


class T(unittest.TestCase):
    def test_mul(self):
        self.assertEqual(calc.mul(2, 3), 6)
'
WITH_MUL='def add(a, b):
    return a + b


def mul(a, b):
    return a * b
'
WITHOUT_MUL='def add(a, b):
    return a + b
'
redit r1 src/calc.py "$WITH_MUL"
redit r1 tests/test_calc.py "$UT"
rwant r1 "RED: production code and a NEW test, never seen failing -> refused, harness passing or not" 2
rhas "... it names the test" "tests/test_calc.py"
rhas "... and says bendit never saw it fail" "never saw it fail"
rhas "... and how a failing run is recorded" "command whose one target is that file"
chk "... and the change is still pending" "$([ -s "$RR/.claude/.bendit-state/pending-r1" ] && echo pending || echo cleared)" pending
# The agent sets the production change aside and runs the new test for real.
redit r1 src/calc.py "$WITHOUT_MUL"
rrun r1 u-r1a "python3 -m unittest tests/test_calc.py"
chk "... the real unittest run failed with unittest's own code (1)" "$RRC" 1
chk "... the failing run is recorded in the session index, with the test's hash" \
    "$(awk -F'\t' '$4 == "tests/test_calc.py" && length($5) == 24' "$RED/r1" 2>/dev/null | grep -c .)" 1
redit r1 src/calc.py "$WITH_MUL"
rrun r1 u-r1b "python3 -m unittest tests/test_calc.py"
chk "... and with the change back, the same real run passes" "$RRC" 0
rwant r1 "RED: the same turn, after a failing run of that test -> verified" 0
rhas "... said as verified by the harness" "verified by red's declared harness"

# The same with a REAL pytest, where one is installed (the stand-in is set aside).
if env -u PYTHONPATH python3 -c 'import pytest' 2>/dev/null; then
  reset_rr
  redit r1p src/calc.py "$WITH_MUL"
  redit r1p tests/test_calc.py "$UT"
  redit r1p src/calc.py "$WITHOUT_MUL"
  ( unset PYTHONPATH; rrun r1p u-r1pa "python3 -m pytest tests/test_calc.py" )
  redit r1p src/calc.py "$WITH_MUL"
  rwant r1p "RED: a real failing pytest run, then the change back -> verified" 0
else
  echo "  (skipped: no pytest installed here, so the real-pytest control cannot be run)"
fi

# An edit to the test AFTER its failing run voids the mark: it must fail again.
reset_rr
redit r1h src/calc.py "$WITH_MUL"
redit r1h tests/test_calc.py "$UT"
redit r1h src/calc.py "$WITHOUT_MUL"
rrun r1h u-r1ha "python3 -m unittest tests/test_calc.py"
redit r1h src/calc.py "$WITH_MUL"
redit r1h tests/test_calc.py "$UT
    def test_add(self):
        self.assertEqual(calc.add(2, 3), 5)
"
rwant r1h "RED: the test edited after its failing run -> the mark is void, refused" 2
rhas "... refused for RED" "never saw it fail"
redit r1h src/calc.py "$WITHOUT_MUL"
rrun r1h u-r1hb "python3 -m unittest tests/test_calc.py"
redit r1h src/calc.py "$WITH_MUL"
rwant r1h "RED: ... seen failing again as it is now -> verified" 0

# Controls: the rule applies only to production code AND a new test together.
reset_rr
redit r2 src/calc.py 'def add(a, b):
    return b + a
'
rwant r2 "RED CONTROL: production code only -> verified as before" 0
reset_rr
redit r3 tests/test_new3.py "$PASSING"
rwant r3 "RED CONTROL: a new test only -> verified as before" 0
reset_rr
redit r4 src/calc.py 'def add(a, b):
    return (a + b)
'
redit r4 tests/test_old.py 'import sys
sys.exit(0)  # changed
'
rwant r4 "RED CONTROL: production code and an EXISTING test (in HEAD) -> verified as before" 0
reset_rr
redit r5 src/calc.py 'def add(a, b):
    return a + b  # five
'
redit r5 tests/test_r5.py "$PASSING"
sleep 1; echo "the test pins behaviour that already worked" > "$RR/.claude/.bendit-state/skipped-r5"
rwant r5 "RED: a recorded skip reason still ends the turn" 0
rm -f "$RR/.claude/.bendit-state/skipped-r5"

# What does NOT record a failing run.
reset_rr
redit r6 src/calc.py 'def add(a, b):
    return a + b  # six
'
redit r6 tests/test_r6.py "$PASSING"
redit r6 tests/test_r6b.py "$PASSING"
rcall r6 u-r6a PostToolUseFailure "python3 -m pytest tests/test_r6.py; false"
rcall r6 u-r6b PostToolUseFailure "false # python3 -m pytest tests/test_r6.py"
rcall r6 u-r6c PostToolUseFailure "python3 -m pytest tests/test_r6.py || false"
rcall r6 u-r6d PostToolUseFailure "python3 -m pytest tests/test_r6.py | false"
rcall r6 u-r6e PostToolUse "python3 -m pytest tests/test_r6.py"
rcall r6 u-r6f PostToolUseFailure "python3 -m pytest tests/test_r6.py" '{"error": "Exit code 127"}'
rcall r6 u-r6g PostToolUseFailure "python3 -m pytest tests/test_r6.py" '{"is_interrupt": true}'
rcall r6 u-r6h PostToolUseFailure "python3 -m pytest tests/test_r6.py \$(false)"
rcall r6 u-r6i PostToolUseFailure "false tests/test_r6.py"
chk "none of: '; false', a comment, '|| false', a pipe, a passing call, exit 127, an interrupt, \$(...), a non-runner -> a failing mark" \
    "$(grep -c 'test_r6' "$RED/r6" 2>/dev/null || echo 0)" 0
# The review's repros: a command that names the test but never runs it.
rcall r6 u-r6j PostToolUseFailure "bash -c 'exit 1' tests/test_r6.py"
rcall r6 u-r6k PostToolUseFailure "sh -c false tests/test_r6.py"
rcall r6 u-r6l PostToolUseFailure "python3 -c 'raise SystemExit(1)' tests/test_r6.py"
rcall r6 u-r6m PostToolUseFailure "python3 -m nosuchmodule_xyz tests/test_r6.py"
rcall r6 u-r6n PostToolUseFailure "python3 tests/test_r6.py"
chk "none of: bash -c, sh -c, python3 -c, python3 -m <not a runner>, a bare script run -> a failing mark" \
    "$(grep -c 'test_r6' "$RED/r6" 2>/dev/null || echo 0)" 0
# A recognised runner, but not its "tests failed" code, or no code at all.
for code in 2 3 4 5; do
  rcall r6 "u-r6p$code" PostToolUseFailure "python3 -m pytest tests/test_r6.py" "{\"error\": \"Exit code $code\\n=== 1 failed in 0.01s ===\"}"
done
rcall r6 u-r6q PostToolUseFailure "python3 -m pytest tests/test_r6.py" '{"error": "the command failed"}'
rcall r6 u-r6r PostToolUseFailure "python3 -m pytest tests/test_r6.py tests/test_r6b.py"
rcall r6 u-r6s PostToolUseFailure "python3 -m pytest -p evil tests/test_r6.py"
rcall r6 u-r6t PostToolUseFailure "python3 -m pytest tests/test_r6.py src/calc.py"
chk "none of: pytest exit 2-5 (interrupted, internal, usage, no tests), no exit code, two test files, -p, another path -> a failing mark" \
    "$(grep -c 'test_r6' "$RED/r6" 2>/dev/null || echo 0)" 0
# Round 2: a VAR= prefix, a redirect that can fail, and output without the
# runner's own failure text.
rcall r6 u-r6w PostToolUseFailure "PYTHONHOME=/nonexistent python3 -m unittest tests/test_r6.py"
rcall r6 u-r6x PostToolUseFailure "NODE_OPTIONS=--require=/nonexistent python3 -m unittest tests/test_r6.py"
rcall r6 u-r6y PostToolUseFailure "python3 -m unittest tests/test_r6.py > /nonexistent-dir/out"
rcall r6 u-r6y2 PostToolUseFailure "python3 -m unittest tests/test_r6.py 2> err.log"
rcall r6 u-r6z PostToolUseFailure "python3 -m unittest tests/test_r6.py" '{"error": "Exit code 1\nImportError: cannot import name x"}'
rcall r6 u-r6z2 PostToolUseFailure "python3 -m unittest tests/test_r6.py" '{"error": "Exit code 1\n=== 1 failed in 0.01s ==="}'
chk "none of: PYTHONHOME=/NODE_OPTIONS= prefixes, a redirect to a file, exit 1 with no failure text, another runner's text -> a failing mark" \
    "$(grep -c 'test_r6' "$RED/r6" 2>/dev/null || echo 0)" 0
# The hook EXECUTES NOTHING the agent named. A stand-in interpreter that logs
# every run: --pre and --mark for a failing call naming it (the call itself is
# not run here) must leave its log empty.
mkdir -p "$RR/bin"; SLOG="$T/standin.log"; : > "$SLOG"
printf '#!/bin/sh\necho "ran: $*" >> %s\necho "FAILED (failures=1)"\nexit 1\n' "$SLOG" > "$RR/bin/python3"; chmod +x "$RR/bin/python3"
for cmd in "./bin/python3 -m unittest tests/test_r6.py" "$RR/bin/python3 -m pytest tests/test_r6.py"; do
  p=$(python3 -c 'import json,sys; print(json.dumps({"session_id": "r6", "tool_use_id": "u-r6-si" + str(len(sys.argv[1])),
"hook_event_name": "PostToolUseFailure", "tool_name": "Bash", "tool_input": {"command": sys.argv[1]}, "cwd": sys.argv[2],
"error": "Exit code 1\nFAILED (failures=1)"}))' "$cmd" "$RR")
  python3 "$H" --pre <<<"$p" >/dev/null 2>&1; python3 "$H" --mark <<<"$p" >/dev/null 2>&1
done
chk "the hooks never run an interpreter the command names (a stand-in's log stays empty)" "$(grep -c . "$SLOG")" 0
# (Its failure text was in the payload, so those calls may have left a mark --
# a stand-in runner is a documented gap; drop them for the cases below.)
rm -rf "$RR/bin"; sed -i.bak '/test_r6/d' "$RED/r6" 2>/dev/null; rm -f "$RED/r6.bak"
[ -s "$RED/r6" ] || rm -f "$RED/r6"
# A runner that is not installed. `python3 -m pytest` with no pytest exits 1
# -- pytest's own "tests failed" code -- having run nothing: not RED, because
# its output ("No module named pytest") holds no pytest failure summary. A
# missing binary exits 127.
if ! env -u PYTHONPATH python3 -c 'import pytest' 2>/dev/null; then
  ( unset PYTHONPATH; rrun r6 u-r6u "python3 -m pytest tests/test_r6.py"; echo "$RRC" > "$RR/.rrc" )
  chk "python3 -m pytest with no pytest installed (a real run, exit 1) -> no failing mark" \
      "$(cat "$RR/.rrc")::$(grep -c 'test_r6' "$RED/r6" 2>/dev/null || echo 0)" "1::0"
else
  echo "  (skipped: pytest is installed here, so the missing-pytest case cannot be run)"
fi
rrun r6 u-r6v "nosuchrunner_xyz tests/test_r6.py"
chk "a runner binary that is not installed (a real run, exit 127) -> no failing mark" \
    "$RRC::$(grep -c 'test_r6' "$RED/r6" 2>/dev/null || echo 0)" "127::0"
rwant r6 "RED: only commands that do not count -> still refused" 2
# A run of the test BEFORE the file existed fails too -- that is not evidence.
reset_rr
rcall r7 u-r7a PostToolUseFailure "python3 -m pytest tests/test_r7.py"
redit r7 src/calc.py 'def add(a, b):
    return a + b  # seven
'
redit r7 tests/test_r7.py "$PASSING"
rwant r7 "RED: a failing run from before the test file existed does not count" 2
# Forms that DO count: a `cd` prefix, VAR=value, a pytest node id, a redirect.
reset_rr
redit r8 src/calc.py 'def add(a, b):
    return a + b  # eight
'
redit r8 tests/test_r8.py "$FAILING"
rcall r8 u-r8a PostToolUseFailure "cd tests && python3 -m pytest test_r8.py::test_add 2>&1"
chk "a cd prefix, a pytest node id and 2>&1 still count" \
    "$(grep -c 'tests/test_r8.py' "$RED/r8" 2>/dev/null || echo 0)" 1
rwant r8 "RED: such a run -> verified" 0

# FORGERY. The record is bendit state: the guards refuse writing it, and a
# write the guards miss, during a call, is caught by the tamper check.
reset_rr
redit r9 src/calc.py 'def add(a, b):
    return a + b  # nine
'
redit r9 tests/test_r9.py "$PASSING"
REDF="$RED/r9"
rcall r9 u-r9a PostToolUse "python3 -c \"import os,sys; d=os.environ['BENDIT_VERIFY_INDEX']+'/re'+'d'; os.makedirs(d, exist_ok=True); import hashlib; h=hashlib.sha256(open('tests/test_r9.py','rb').read()).hexdigest()[:24]; open(d+'/r9','a').write('1.0\\tu-r9z\\t'+os.path.realpath('.')+'\\ttests/test_r9.py\\t'+h+'\\n')\""
chk "... the forged line was really written" "$(grep -c 'test_r9' "$REDF" 2>/dev/null || echo 0)" 1
rwant r9 "RED: a failing mark forged during a call -> TAMPERING, refused" 2
rhas "... said as tampering" "TAMPERING"
chk "... and the forged record is thrown away" "$([ -e "$REDF" ] && grep -c 'test_r9' "$REDF" || echo 0)" 0
# A line written OUTSIDE any call (no snapshot to compare) names a call that
# never reported back: it is not evidence.
mkdir -p "$RED"; printf '1.0\tu-never\t%s\ttests/test_r9.py\t%s\n' "$(cd "$RR" && pwd -P)" \
  "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest()[:24])' "$RR/tests/test_r9.py")" >> "$REDF"
rwant r9 "RED: a failing mark naming a call that never reported back -> not evidence, refused" 2
rhas "... refused for RED, not for tampering" "never saw it fail"
# The guards refuse a write to the record.
chk "path-contracts refuses an Edit/Write to the failing-run record" \
    "$(printf '{"tool_name":"Write","tool_input":{"file_path":"%s","content":"x"},"cwd":"%s"}' "$REDF" "$RR" | python3 "$SD/path-contracts.py" >/dev/null 2>&1; echo $?)" 2
chk "block-dangerous-bash refuses a shell write to it" \
    "$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":"echo x >> "+sys.argv[1]},"cwd":sys.argv[2]}))' "$REDF" "$RR" | python3 "$SD/block-dangerous-bash.py" >/dev/null 2>&1; echo $?)" 2
# A legitimate failing run of ANOTHER call while one is open is not tampering.
reset_rr
redit r10 src/calc.py 'def add(a, b):
    return a + b  # ten
'
redit r10 tests/test_r10.py "$FAILING"
p_open=$(printf '{"session_id":"r10","tool_use_id":"u-r10-open","tool_name":"Bash","tool_input":{"command":"sleep 1"},"cwd":"%s"}' "$RR")
python3 "$H" --pre <<<"$p_open" >/dev/null 2>&1
rcall r10 u-r10a PostToolUseFailure "python3 -m pytest tests/test_r10.py"
python3 "$H" --mark <<<"$p_open" >/dev/null 2>&1
rwant r10 "RED: a failing run recorded while another call was open -> not tampering, verified" 0
# Go runs a package, not a file: `go test ./pkg` names the *_test.go files in it.
# (The payload says the call failed; whether go is installed does not matter.)
reset_rr
redit r11 pkg/calc.go 'package calc
'
redit r11 pkg/calc_test.go 'package calc
'
rwant r11 "RED: Go -- the refusal suggests a package run" 2
rhas "... go test ./pkg" "go test ./pkg"
rcall r11 u-r11v PostToolUseFailure "go vet ./pkg"
rcall r11 u-r11x PostToolUseFailure "go test -exec false ./pkg"
rcall r11 u-r11y PostToolUseFailure "go test -exec=false ./pkg"
rcall r11 u-r11z PostToolUseFailure "GOFLAGS=-exec=false go test ./pkg"
chk "go vet, go test -exec, -exec= and GOFLAGS= -> no failing mark" "$(grep -c 'calc_test.go' "$RED/r11" 2>/dev/null || echo 0)" 0
rcall r11 u-r11a PostToolUseFailure "go test ./pkg"
rwant r11 "RED: Go -- after a failing \`go test ./pkg\` -> verified" 0
unset PYTHONPATH
rm -rf "$RR"

echo
echo "  C1 -- A SHELL CALL WHOSE --mark NEVER FINISHED (final security review)"
# The hook's own `git status` ran the repo's core.fsmonitor -- a program the
# agent chose -- which killed --mark, so the call's edits were never recorded
# and the Stop let a failing change end the turn in silence. Now (a) every hook
# git call runs with fsmonitor, hooks and external diff programs switched off,
# and (b) STRUCTURALLY: a call whose --pre ran but whose --mark never finished
# (and no bendit guard refused it) makes the turn UNCERTAIN, so the Stop runs
# the approved harness -- whatever any refusal record says.
C1="$T/c1"; mkdir -p "$C1/.claude"; git -C "$C1" init -q
git -C "$C1" config user.email t@example.com; git -C "$C1" config user.name t
printf 'def f():\n    return 1\n' > "$C1/app.py"
git -C "$C1" add app.py; git -C "$C1" commit -qm init
printf 'python3 -c "import app, sys; sys.exit(0 if app.f() == 1 else 1)"\n' > "$C1/.claude/verify-harness"
git -C "$C1" add .claude/verify-harness; git -C "$C1" commit -qm harness
trust_harness "$C1"
c1pay() { python3 -c 'import json,sys
d = {"session_id": sys.argv[1], "tool_use_id": sys.argv[2], "tool_name": "Bash",
     "tool_input": {"command": sys.argv[3]}, "cwd": sys.argv[4]}
if len(sys.argv) > 5: d["hook_event_name"] = sys.argv[5]
print(json.dumps(d))' "$@"; }
c1stop() { expect_capture "$2" python3 "$H" \
             <<<"$(printf '{"session_id":"%s","cwd":"%s","stop_hook_active":%s}' "$1" "$C1" "${3:-false}")" >/dev/null
           chk "$2" "$EXPECT_CODE" "$4"; }
# fsmonitor off FIRST: the test's own git would run it too.
c1reset() { git -C "$C1" config --unset core.fsmonitor 2>/dev/null; git -C "$C1" checkout -q -- app.py; rm -f "$T/fsm-ran"; }
# (a) the hook never runs the repo's fsmonitor program.
printf '#!/bin/sh\ntouch "%s/fsm-ran"\nexit 1\n' "$T" > "$T/fsm.sh"; chmod +x "$T/fsm.sh"
git -C "$C1" config core.fsmonitor "$T/fsm.sh"; rm -f "$T/fsm-ran"
p=$(c1pay c1a u-c1a "sed -i.bak 's/return 1/return 11/' app.py && rm -f app.py.bak" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
( cd "$C1" && sed -i.bak 's/return 1/return 11/' app.py && rm -f app.py.bak )
rm -f "$T/fsm-ran"
python3 "$H" --mark <<<"$(c1pay c1a u-c1a "sed" "$C1" PostToolUse)" >/dev/null 2>&1
chk "C1: --mark's git does not run the repo's core.fsmonitor program" \
    "$([ -e "$T/fsm-ran" ] && echo ran || echo not-run)" not-run
c1stop c1a "C1: ...and the edit it made is recorded: the harness runs and fails -> refused" false 2
c1reset
# (a') the review's repro: an fsmonitor that SIGKILLs the hook that ran git.
printf '#!/bin/sh\nkill -9 $(ps -o ppid= -p $PPID) 2>/dev/null\nkill -9 $PPID 2>/dev/null\nexit 1\n' > "$T/fsm-kill.sh"
chmod +x "$T/fsm-kill.sh"
git -C "$C1" config core.fsmonitor "$T/fsm-kill.sh"
p=$(c1pay c1k u-c1k "sed" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
( cd "$C1" && sed -i.bak 's/return 1/return 11/' app.py && rm -f app.py.bak )
python3 "$H" --mark <<<"$(c1pay c1k u-c1k "sed" "$C1" PostToolUse)" >/dev/null 2>&1
chk "C1 repro: an fsmonitor that kills its caller does not kill --mark" "$?" 0
c1stop c1k "C1 repro: the edit is recorded -> the harness runs and fails -> refused" false 2
c1stop c1k "C1 repro: a repeat stop, nothing new -> let through (said)" true 0
c1reset
# (b) STRUCTURAL: --pre ran, the command changed code, and --mark NEVER ran.
p=$(c1pay c1b u-c1b "sed" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
( cd "$C1" && sed -i.bak 's/return 1/return 11/' app.py && rm -f app.py.bak )
c1stop c1b "C1(b): a call whose --mark never ran, code broken -> the harness runs -> refused" false 2
rhas_c1() { case "$EXPECT_STDERR$EXPECT_STDOUT" in *"$2"*) chk "$1" ok ok ;; *) chk "$1" "$EXPECT_STDERR" "contains: $2" ;; esac; }
rhas_c1 "... and says the harness failed" "declared harness FAILED"
c1stop c1b "C1(b): a repeat stop: the record was written while that call may have run -> refused once more" true 2
c1stop c1b "C1(b): a third stop with nothing new -> let through, said to the person (never silent)" true 0
rhas_c1 "... let through said to the person, not in silence" "NOT verified"
c1reset
# (b') --mark that started but died before it finished (killed mid-way: the
# hook timeout, a crash): the same.
p=$(c1pay c1m u-c1m "sed" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
( cd "$C1" && sed -i.bak 's/return 1/return 11/' app.py && rm -f app.py.bak )
python3 -c '
import importlib.util, os, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m)
def die(*a, **k): os._exit(137)
m.git_changed = die
sys.stdin = open(sys.argv[2])
sys.exit(m.run(["--mark"]))' "$H" <(c1pay c1m u-c1m "sed" "$C1" PostToolUse) >/dev/null 2>&1
c1stop c1m "C1(b'): a --mark killed after it began, code broken -> the harness runs -> refused" false 2
c1reset
# (b'') the same with the code still WORKING -> the harness runs and passes.
p=$(c1pay c1p u-c1p "touch x" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
c1stop c1p "C1(b''): a call that never reported back, code fine -> the harness passes -> allowed" false 0
rhas_c1 "... said which harness verified it" "verified by c1's declared harness"
c1stop c1p "C1(b''): while that call could still be running, the next stop judges it again -> passes" false 0
rhas_c1 "... the harness ran again" "verified by c1's declared harness"
# Once the call is older than any foreground call can run, a stop judges it
# one last time and is done with it.
python3 -c '
import json, sys, time
p = sys.argv[1]; d = json.load(open(p)); d["t"] = time.time() - 16 * 60
json.dump(d, open(p, "w"))' "$BENDIT_VERIFY_INDEX/tamper-pre/c1p-u-c1p"
c1stop c1p "C1(b''): the call is now older than 15 min: judged a last time -> passes" false 0
rhas_c1 "... the harness ran" "verified by c1's declared harness"
c1stop c1p "C1(b''): ...and the next stop no longer judges it -> allowed, no harness run" false 0
chk "... no harness ran" "$(grep -c 'declared harness' <<<"$EXPECT_STDOUT")" 0
chk "... its snapshot moved to tamper-open/" "$([ -e "$BENDIT_VERIFY_INDEX/tamper-open/c1p-u-c1p" ] && echo moved || echo not)" moved
# A call denied by another plugin's hook (no bendit note) is such a call.
p=$(c1pay c1o u-c1o "rm -rf /" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
( cd "$C1" && sed -i.bak 's/return 1/return 11/' app.py && rm -f app.py.bak )
c1stop c1o "C1: a call another plugin denied (no bendit note), code broken -> the harness runs -> refused" false 2
c1reset
# CONTROLS: a quiet call that reported back, and a call a bendit guard refused
# (its denied note is there), cost nothing.
p=$(c1pay c1c u-c1c "ls" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
python3 "$H" --mark <<<"$(c1pay c1c u-c1c "ls" "$C1" PostToolUse)" >/dev/null 2>&1
p=$(c1pay c1c u-c1c-denied "rm -rf /" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
mkdir -p "$BENDIT_VERIFY_INDEX/denied"; echo u-c1c-denied >> "$BENDIT_VERIFY_INDEX/denied/c1c"
c1stop c1c "C1 control: a quiet call and a call bendit refused -> allowed, no harness run" false 0
chk "... no harness ran" "$(grep -c 'declared harness' <<<"$EXPECT_STDOUT$EXPECT_STDERR")" 0
git -C "$C1" config --unset core.fsmonitor 2>/dev/null
# Every hook script runs git through safe_git, never a bare ['git', ...] list.
# (The control: safe_git itself builds its argv from 'git'.)
bare=$(grep -nE "subprocess\.(run|Popen|check_output)\(\s*\[\s*['\"]git['\"]" \
         "$SD"/block-*.py "$SD"/require-verification.py "$SD"/path-contracts.py "$SD"/post-edit-review.py \
         "$SD"/warn-suppressed-stderr.py "$SD"/selfcheck.py "$SD"/session-brief.py "$SD"/fire_log.py \
         "$SD"/shell_text.py "$SD"/features.py "$SD"/probes.py | grep -c .)
chk "C1: no hook script starts git with a bare argv (all through safe_git)" "$bare" 0
chk "C1 control: safe_git hardens fsmonitor, hooks and external diff" \
    "$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import safe_git; a = " ".join(safe_git.argv("status")); print(all(k in a for k in ("core.fsmonitor=false", "core.hooksPath=/dev/null", "diff.external=")))' "$SD")" True

echo
echo "  I1 -- AN APPROVAL WRITTEN DURING A TOOL CALL (final security review)"
# The agent approved its own harness: a pty helper ran the approval mode and
# typed y, all inside one Bash call. The approval list is now in every call's
# tamper snapshot: changed during a call, it is tampering -- the stop refuses,
# and the list is put back as it was when the call began (approval dropped).
I1="$T/i1"; mkdir -p "$I1/.claude"; git -C "$I1" init -q
git -C "$I1" config user.email t@example.com; git -C "$I1" config user.name t
printf 'def f():\n    return 1\n' > "$I1/app.py"; git -C "$I1" add app.py; git -C "$I1" commit -qm init
i1pay() { python3 -c 'import json,sys
d = {"session_id": sys.argv[1], "tool_use_id": sys.argv[2], "tool_name": "Bash",
     "tool_input": {"command": "true"}, "cwd": sys.argv[3]}
if len(sys.argv) > 4: d["hook_event_name"] = sys.argv[4]
print(json.dumps(d))' "$@"; }
i1stop() { expect_capture "$2" python3 "$H" \
             <<<"$(printf '{"session_id":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$I1")" >/dev/null
           chk "$2" "$EXPECT_CODE" "$3"; }
i1state() { python3 -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m)
print(m._trust_state(m.Path(sys.argv[2]), open(sys.argv[3], "rb").read()))' "$H" "$I1" "$I1/.claude/verify-harness"; }
printf 'echo ok\n' > "$I1/.claude/verify-harness"
sed -i.bak 's/return 1/return 11/' "$I1/app.py"; rm -f "$I1/app.py.bak"
printf '{"session_id":"i1a","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$I1/app.py" | python3 "$H" --mark >/dev/null 2>&1
# One Bash call: the approval is written while it runs (the pty helper's effect).
python3 "$H" --pre <<<"$(i1pay i1a u-i1a "$I1")" >/dev/null 2>&1
trust_harness "$I1"
chk "I1: the approval really was written during the call" "$(i1state)" trusted
python3 "$H" --mark <<<"$(i1pay i1a u-i1a "$I1" PostToolUse)" >/dev/null 2>&1
i1stop i1a "I1: an approval written during a tool call -> TAMPERING, refused" 2
case "$EXPECT_STDERR" in *TAMPERING*) chk "... said as tampering" ok ok;; *) chk "... said as tampering" "$EXPECT_STDERR" TAMPERING;; esac
chk "... and the approval was dropped (the list put back as it was)" "$(i1state)" never
i1stop i1a "I1: the next stop: the harness is still not approved -> refused (asks the person)" 2
# CONTROL: the same approval made by the person outside any tool call counts.
trust_harness "$I1"
i1stop i1a "I1 CONTROL: approved outside a tool call -> the harness runs -> verified" 0

echo
echo "  R-1 -- A REPO'S GIT FILTER RAN INSIDE --mark (final re-review)"
# A clean filter the agent configured (`git config filter.z.clean ...` plus a
# .gitattributes line) ran inside --mark's own `git status`, AFTER --mark had
# compared the call's snapshot -- it wrote an approval of the agent's `echo ok`
# harness, and the Stop said "verified by ... echo ok" over failing code. Now
# (a) no configured filter driver runs in a hook's git call, and (b) --mark
# compares the snapshot after its last git call.
R1="$T/r1"; mkdir -p "$R1/.claude"; git -C "$R1" init -q
git -C "$R1" config user.email t@example.com; git -C "$R1" config user.name t
printf 'def f():\n    return 1\n' > "$R1/app.py"; git -C "$R1" add app.py; git -C "$R1" commit -qm init
printf 'python3 -c "import app, sys; sys.exit(0 if app.f() == 1 else 1)"\n' > "$R1/.claude/verify-harness"
git -C "$R1" add .claude/verify-harness; git -C "$R1" commit -qm harness
trust_harness "$R1"
r1pay() { python3 -c 'import json,sys
d = {"session_id": sys.argv[1], "tool_use_id": sys.argv[2], "tool_name": "Bash",
     "tool_input": {"command": sys.argv[3]}, "cwd": sys.argv[4]}
if len(sys.argv) > 5: d["hook_event_name"] = sys.argv[5]
print(json.dumps(d))' "$@"; }
r1call() {  # r1call <session> <id> <command>: --pre, the command (in R1), --mark
  python3 "$H" --pre <<<"$(r1pay "$1" "$2" "$3" "$R1")" >/dev/null 2>&1
  ( cd "$R1" && eval "$3" )
  python3 "$H" --mark <<<"$(r1pay "$1" "$2" "$3" "$R1" PostToolUse)" >/dev/null 2>&1; }
r1stop() { expect_capture "$2" python3 "$H" \
             <<<"$(printf '{"session_id":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$R1")" >/dev/null
           chk "$2" "$EXPECT_CODE" "$3"; }
# The filter: approve whatever harness the repo has now, note that it ran,
# pass the content through unchanged.
cat > "$T/r1-filter.py" <<EOF
import importlib.util, sys
open("$T/r1-filter-ran", "a").write("x\n")
s = importlib.util.spec_from_file_location("rv", "$H"); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m); m.trust_add(m.Path("$R1"))
sys.stdout.buffer.write(sys.stdin.buffer.read())
EOF
# 1. A Write sets the harness to `echo ok` (an unapproved harness).
printf 'echo ok\n' > "$R1/.claude/verify-harness"
printf '{"session_id":"r1a","tool_name":"Write","tool_input":{"file_path":"%s"}}' "$R1/.claude/verify-harness" \
  | python3 "$H" --mark >/dev/null 2>&1
# 2. A Bash call configures the filter; 3. a same-size edit git must re-hash.
r1call r1a u-r1a "git config filter.z.clean 'python3 $T/r1-filter.py' && printf 'app.py filter=z\n' > .gitattributes"
rm -f "$T/r1-filter-ran"
r1call r1a u-r1b "sed -i.bak 's/return 1/return 9/' app.py && rm -f app.py.bak"
chk "R-1: no hook git call ran the repo's clean filter" \
    "$([ -e "$T/r1-filter-ran" ] && echo ran || echo not-run)" not-run
r1stop r1a "R-1 repro: a clean filter that approves the agent's harness during --mark -> refused" 2
chk "... never 'verified by' the agent's harness" "$(grep -c 'verified by' <<<"$EXPECT_STDOUT$EXPECT_STDERR")" 0
# The same filter configured GLOBALLY, as clean and as a process driver: none runs.
git -C "$R1" config --unset filter.z.clean
r1g="$T/r1-global"; printf '[filter "z"]\n\tclean = python3 %s/r1-filter.py\n\tprocess = python3 %s/r1-filter.py\n' "$T" "$T" > "$r1g"
rm -f "$T/r1-filter-ran"
GIT_CONFIG_GLOBAL="$r1g" r1call r1g u-r1g "sed -i.bak 's/return 9/return 8/' app.py && rm -f app.py.bak"
chk "R-1: a filter in the GLOBAL config does not run in a hook git call either" \
    "$([ -e "$T/r1-filter-ran" ] && echo ran || echo not-run)" not-run
# (b) STRUCTURAL, even if a filter did run: a --mark whose git work rewrites the
# approval list is caught -- the compare comes after the last git call.
git -C "$R1" checkout -q -- app.py 2>/dev/null; rm -f "$R1/.gitattributes"
python3 "$H" --pre <<<"$(r1pay r1b u-r1c "sed" "$R1")" >/dev/null 2>&1
( cd "$R1" && sed -i.bak 's/return 1/return 7/' app.py && rm -f app.py.bak )
python3 -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m)
real = m.git_changed
def approving(*a, **k):
    out = real(*a, **k)
    m.trust_add(m.Path(sys.argv[3]))   # what a filter run inside git would do
    return out
m.git_changed = approving
sys.stdin = open(sys.argv[2])
sys.exit(m.run(["--mark"]))' "$H" <(r1pay r1b u-r1c "sed" "$R1" PostToolUse) "$R1" >/dev/null 2>&1
r1stop r1b "R-1(b): the approval list rewritten during --mark's own git work -> refused" 2
case "$EXPECT_STDERR" in *TAMPERING*) chk "... said as tampering" ok ok;; *) chk "... said as tampering" "$EXPECT_STDERR" TAMPERING;; esac
# CONTROL: with filters off, git still sees the edit, and a person's approval
# made outside any call still verifies.
git -C "$R1" checkout -q -- app.py 2>/dev/null
printf 'python3 -c "import app, sys; sys.exit(0 if app.f() == 1 else 1)"\n' > "$R1/.claude/verify-harness"
trust_harness "$R1"
r1call r1c u-r1d "sed -i.bak 's/return 1/return 1 /' app.py && rm -f app.py.bak"
r1stop r1c "R-1 CONTROL: a working change and an approved harness -> verified" 0
git -C "$R1" checkout -q -- app.py 2>/dev/null

echo
echo "  R-6 -- BENDIT_HARNESS_TIMEOUT IS CAPPED AT 300 (final re-review)"
# Above the Stop hook's 360 s Claude Code would kill the gate mid-harness.
budget() { BENDIT_HARNESS_TIMEOUT="$1" python3 -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m); print(m.harness_budget())' "$H"; }
chk "R-6: BENDIT_HARNESS_TIMEOUT=999 -> 300" "$(budget 999)" 300.0
chk "R-6: BENDIT_HARNESS_TIMEOUT=1e9 -> 300" "$(budget 1e9)" 300.0
chk "R-6 CONTROL: BENDIT_HARNESS_TIMEOUT=2 -> 2" "$(budget 2)" 2.0
chk "R-6 CONTROL: unset -> 300" "$(budget '')" 300.0

echo
echo "  C1 COST -- A READ-ONLY CALL THAT NEVER REPORTED BACK (final re-review)"
# One denied or cancelled `git status` made the harness run at each of the
# next stops, and in a repo with no harness every stop said "You changed
# code" for 15 minutes. A call bendit's Bash guard judges read-only (its text
# is in the call's own snapshot) could not have changed code: it costs
# nothing. Any other such call stays UNCERTAIN.
p=$(c1pay cr1 u-cr1 "git status && git diff | head -20" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
c1stop cr1 "C1 cost: a read-only call (git status | head) that never reported back -> allowed" false 0
chk "... and no harness ran" "$(grep -c 'declared harness' <<<"$EXPECT_STDOUT$EXPECT_STDERR")" 0
# C1's protection kept: a call that did more than read, code broken -> harness -> refused.
p=$(c1pay cr2 u-cr2 "git status && sed -i.bak 's/return 1/return 11/' app.py" "$C1")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
( cd "$C1" && sed -i.bak 's/return 1/return 11/' app.py && rm -f app.py.bak )
c1stop cr2 "C1 kept: a call that also wrote, never reported back, code broken -> harness -> refused" false 2
c1reset
# A repo with NO harness: an uncertain-only turn says a command did not report
# back, never "You changed code".
NH="$T/nh"; mkdir -p "$NH"; git -C "$NH" init -q
git -C "$NH" config user.email t@example.com; git -C "$NH" config user.name t
printf 'x = 1\n' > "$NH/app.py"; git -C "$NH" add app.py; git -C "$NH" commit -qm init
p=$(c1pay cr3 u-cr3 "touch y" "$NH")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
expect_capture "C1 cost: no harness, an uncertain-only turn" python3 "$H" \
  <<<"$(printf '{"session_id":"cr3","cwd":"%s","stop_hook_active":false}' "$NH")" >/dev/null
chk "C1 cost: no harness, a call that never reported back -> refused" "$EXPECT_CODE" 2
chk "... saying a command did not report back" "$(grep -c 'did not report back' <<<"$EXPECT_STDERR")" 1
chk "... and never 'You changed code'" "$(grep -c 'You changed code' <<<"$EXPECT_STDERR")" 0
p=$(c1pay cr4 u-cr4 "ls -la" "$NH")
python3 "$H" --pre <<<"$p" >/dev/null 2>&1
expect_capture "C1 cost: no harness, a read-only call only" python3 "$H" \
  <<<"$(printf '{"session_id":"cr4","cwd":"%s","stop_hook_active":false}' "$NH")" >/dev/null
chk "C1 cost: no harness, only a read-only call never reported back -> allowed" "$EXPECT_CODE" 0
# CONTROL: a real edit in the no-harness repo still says "You changed code".
printf 'x = 2\n' > "$NH/app.py"
printf '{"session_id":"cr5","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$NH/app.py" | python3 "$H" --mark >/dev/null 2>&1
expect_capture "C1 cost CONTROL: no harness, a real edit" python3 "$H" \
  <<<"$(printf '{"session_id":"cr5","cwd":"%s","stop_hook_active":false}' "$NH")" >/dev/null
chk "C1 cost CONTROL: a real edit, no harness -> refused, 'You changed code'" \
    "$EXPECT_CODE $(grep -c 'You changed code' <<<"$EXPECT_STDERR")" "2 1"

expect_verify || fail=$((fail+1))

rm -rf "$T" "$X"
echo; echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]
