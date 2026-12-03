#!/usr/bin/env bash
# A guard whose OWN code cannot load must refuse, never let the call run.
#
# block-dangerous-bash and block-zsh-wordsplit imported shell_text.py outside
# their crash net. A shell_text.py that was broken, missing or unreadable made
# Python exit 1 with a traceback -- and Claude Code treats any exit but 2 as a
# NON-blocking error, so the command ran with no guard at all. block-ls-parsing
# caught only Exception, so a helper that called sys.exit(0) on import let the
# command through as well.
#
# Each case runs a COPY of scripts/ with one helper module broken three ways --
# a syntax error, missing, exiting 0 on import -- and asserts exit 2 with a
# refusal that names the guard, for a command the guard would allow AND one it
# would refuse. Controls: the intact copy allows and refuses as usual, and a
# guard that is switched off stays off. Then selfcheck.py, run on a whole
# plugin copy, must name each such guard as broken, not "ok": a guard that
# refuses every call is not a working guard.
#
# NOT covered, and cannot be: a helper that calls os._exit(0) ends the process
# on the spot -- no except, finally or excepthook runs -- so the guard exits 0.
# Only a wrapper outside Python could catch that; none is installed.
#
# block-primary-checkout's one helper is features.py (fire_log comes after the
# decision). path-contracts has no helper module to break (only fire_log, imported after
# the decision; fire-log.test.sh covers that). require-verification --pre and
# post-edit-review --pre never block, by design.
#
#   bash guard-startup.test.sh          (PY=/usr/bin/python3 to run under 3.9)
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
. "$SD/speed.sh"   # BENDIT_TEST_SPEED_FACTOR for the speed checks
KIT="$(cd "$SD/.." && pwd)"
PY="${PY:-python3}"
pass=0; fail=0
unset CLAUDE_PROJECT_DIR
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT

ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail+1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], wanted [$3]"; fi; }
hasnt() { case "$3" in *"$2"*) bad "$1" "found [$2]";; *) ok "$1";; esac; }
has() { case "$3" in *"$2"*) ok "$1";; *) bad "$1" "no [$2] in [$(printf '%s' "$3" | tail -c 300)]";; esac; }

# A project with ls-guard on, so block-ls-parsing does not skip itself.
P="$T/proj"; mkdir -p "$P"; git -C "$P" init -q
"$PY" "$SD/features.py" set "$P" ls-guard on "guard-startup test" >/dev/null || exit 1
# ...and primary-checkout-guard, on `main`, so block-primary-checkout refuses
# an edit in it (its "command" below is a file path: an Edit payload).
git -C "$P" symbolic-ref HEAD refs/heads/main
"$PY" "$SD/features.py" set "$P" primary-checkout-guard on "guard-startup test" >/dev/null || exit 1
"$PY" "$SD/features.py" integration-branch "$P" main >/dev/null || exit 1
mkdir -p "$T/outside"
pl() { "$PY" -c 'import json,sys;print(json.dumps({"tool_name":"Bash","cwd":sys.argv[2],"tool_input":{"command":sys.argv[1]}}))' "$1" "$P"; }
pl_edit() { "$PY" -c 'import json,sys;print(json.dumps({"tool_name":"Edit","cwd":sys.argv[2],"tool_input":{"file_path":sys.argv[1],"old_string":"a","new_string":"b"}}))' "$1" "$P"; }

# copy <dir>: a fresh copy of scripts/, no bytecode cache (a cached .pyc of the
# intact helper would otherwise load in place of the broken source).
copy() { rm -rf "$1"; mkdir -p "$1"; cp -R "$SD/." "$1/"; rm -rf "$1/__pycache__"; }
breakit() {  # breakit <dir> <module> <how>
  case "$3" in
    syntax)  printf 'def broken(:\n' >"$1/$2.py";;
    missing) rm -f "$1/$2.py";;
    exits)   printf 'import sys\nsys.exit(0)\n' >"$1/$2.py";;
    # An error whose own text cannot be produced: the refusal must still speak.
    badstr)  printf '%s\n' 'class E(Exception):' '    def __str__(self): raise RuntimeError("no text")' 'raise E()' >"$1/$2.py";;
    # The module imports fine; every function it defines raises when CALLED.
    # block-dangerous-bash calls lex during module setup, the others in main.
    call-exit0)    callraise "$1/$2.py" 'SystemExit(0)';;
    call-exitnone) callraise "$1/$2.py" 'SystemExit(None)';;
    call-kbi)      callraise "$1/$2.py" 'KeyboardInterrupt()';;
  esac
}
callraise() {  # callraise <module file> <exception expr>
  printf '%s\n' '' 'def _bendit_boom(*_a, **_k):' "    raise $2" \
    'for _n, _v in list(globals().items()):' \
    "    if type(_v) is type(_bendit_boom) and _v is not _bendit_boom and getattr(_v, '__module__', '') == __name__:" \
    '        globals()[_n] = _bendit_boom' >>"$1"
}
# rung <dir> <guard> <command> [env...]: exit code; stderr kept in $T/err.
rung() {
  local d="$1" g="$2" c="$3" mk=pl; shift 3
  [ "$g" = block-primary-checkout ] && mk=pl_edit
  "$mk" "$c" | env "$@" PYTHONDONTWRITEBYTECODE=1 "$PY" "$d/$g.py" >/dev/null 2>"$T/err"; echo $?
}

# guard @ helper modules @ a command it allows @ one it refuses @ env
CASES=(
  "block-dangerous-bash@shell_text@git status@git push --force origin HEAD@"
  "block-zsh-wordsplit@shell_text@echo hi@for f in \$files; do echo \"\$f\"; done@SHELL=/bin/zsh"
  "block-ls-parsing@features shell_text@ls -la@ls | wc -l@"
  "block-primary-checkout@features@$T/outside/x.txt@$P/app.py@"
)

for row in "${CASES[@]}"; do
  IFS='@' read -r g mods allow refuse envs <<<"$row"
  # shellcheck disable=SC2206
  E=(${envs:-X_BENDIT_UNUSED=1})
  echo "$g"
  C="$T/intact"; copy "$C"
  chk "  control: intact copy allows \`$allow\`"  "$(rung "$C" "$g" "$allow" "${E[@]}")" 0
  chk "  control: intact copy refuses \`$refuse\`" "$(rung "$C" "$g" "$refuse" "${E[@]}")" 2
  for m in $mods; do
    for how in syntax missing exits badstr call-exit0 call-exitnone call-kbi; do
      C="$T/$g-$m-$how"; copy "$C"; breakit "$C" "$m" "$how"
      for cmd in "$allow" "$refuse"; do
        chk "  $m.py $how: \`$cmd\` is refused" "$(rung "$C" "$g" "$cmd" "${E[@]}")" 2
        err="$(cat "$T/err")"
        case "$how" in
          # Once main runs, the guard's own crash net answers, in the wording
          # its own suite pins ("guard itself failed", "crashed"); it must still
          # read as a bendit refusal and name what was raised.
          call-*)
            case "$err" in "[bendit]"*|"BLOCKED by bendit"*) ok "    a bendit refusal";;
                           *) bad "    a bendit refusal" "$err";; esac
            case "$how" in call-kbi) want=KeyboardInterrupt;; *) want=SystemExit;; esac
            has "    ...naming what was raised"  "$want" "$err";;
          *)
            has "    the refusal names the guard"  "bendit guard $g could not start" "$err"
            has "    ...and says what to run"      "/bendit:doctor" "$err";;
        esac
      done
    done
  done
done

# The ls guard decides "no bendit.json here, nothing to do" before it imports
# anything, so a project that never turned it on is untouched. The zsh guard
# imports first and refuses even when SHELL is not zsh: fail closed, and its
# helper is block-dangerous-bash's too, which refuses every call by then anyway.
echo "THE LS GUARD, NEVER TURNED ON, STAYS OFF WHEN BROKEN"
C="$T/off"; copy "$C"; breakit "$C" shell_text syntax
N="$T/noproj"; mkdir -p "$N"
chk "  ls guard, no bendit.json: allowed (it never runs)" \
    "$(pl 'ls | wc -l' | sed "s#$P#$N#" | PYTHONDONTWRITEBYTECODE=1 "$PY" "$C/block-ls-parsing.py" >/dev/null 2>&1; echo $?)" 0

echo "SELFCHECK NAMES A GUARD THAT CANNOT START (it refuses everything: not ok)"
# Only shell_text: probes.py itself imports features.py, so a broken features.py
# is reported as "the probe table did not load" (selfcheck.test.sh's ground).
for m in shell_text; do
  for how in syntax missing; do
    K="$T/kit-$m-$how"; rm -rf "$K"; mkdir -p "$K"; cp -R "$KIT/hooks" "$KIT/scripts" "$K/"
    rm -rf "$K/scripts/__pycache__"; breakit "$K/scripts" "$m" "$how"
    out="$(PYTHONDONTWRITEBYTECODE=1 "$PY" "$K/scripts/selfcheck.py" 2>&1)"; rc=$?
    chk "  $m.py $how: selfcheck exits 1" "$rc" 1
    for g in block-dangerous-bash block-zsh-wordsplit block-ls-parsing; do
      row="$(printf '%s\n' "$out" | grep -E "^$g\.py +\|" || true)"
      has "    $g is not ok"                 "| OFF" "$row"
      has "    ...and its error is named"    "$g.py: [bendit] BLOCKED: bendit guard $g could not start" "$out"
    done
  done
done

echo; echo "path-contracts: A SystemExit OR ^C RAISED INSIDE THE CHECK REFUSES, LIKE ITS SIBLINGS"
for exc in "SystemExit(0)" "KeyboardInterrupt()"; do
  printf '%s' '{"tool_name":"Write","tool_input":{"file_path":"/x/src/a.gen.ts","content":"x"}}' | "$PY" -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("pc", sys.argv[1])
pc = importlib.util.module_from_spec(spec); spec.loader.exec_module(pc)
class Boom:
    def search(self, _t): raise eval(sys.argv[2])
pc.GEN = Boom()
sys.exit(pc.run())' "$SD/path-contracts.py" "$exc" >/dev/null 2>"$T/pc.err"
  chk "$exc inside main(): exit 2" "$?" 2
  has "  and says the guard failed" "the path-contracts guard itself failed" "$(cat "$T/pc.err")"
done

echo; echo "hooks.json: A GUARD OR THE STOP GATE THAT CANNOT FINISH REFUSES (final security review, C2)"
# Python's own crash net cannot catch a script that does not parse, a SIGKILL,
# os._exit(0) or a missing interpreter: Claude Code reads any exit but 2 as a
# NON-blocking error, so the call ran unguarded and a Stop gate broken by one
# sed let the turn end. hooks.json now wraps each guard and the Stop gate: an
# exit that is neither 0 nor 2 refuses (2). The command is run exactly as
# hooks.json has it, through sh -c, against a plugin COPY.
hookcmd() {  # hookcmd <event> <needle>: the hooks.json command that names needle
  "$PY" -c 'import json,sys
d = json.load(open(sys.argv[1]))
for g in d["hooks"][sys.argv[2]]:
    for h in g["hooks"]:
        if sys.argv[3] in h["command"]:
            print(h["command"]); sys.exit(0)
sys.exit(1)' "$KIT/hooks/hooks.json" "$1" "$2"; }
W="$T/wrap"; rm -rf "$W"; mkdir -p "$W"; cp -R "$KIT/hooks" "$KIT/scripts" "$W/"; rm -rf "$W/scripts/__pycache__"
# These cases are a plugin broken BEFORE the session started (a bad install):
# the session-start record of bendit's own files (R-2, below) is written for
# the files as they are, so what is tested is the wrapper's exit-code rule.
rebase() {  # rebase <sid>: the record a session start would write for $W now
  "$PY" -c 'import os, sys; sys.path.insert(0, sys.argv[1] + "/scripts"); import probes
f = probes.plugin_record(sys.argv[2], sys.argv[3], sys.argv[1]); os.makedirs(os.path.dirname(f), exist_ok=True)
open(f, "w").write(probes.plugin_digest(sys.argv[1]) + "\n")' "$W" "$T/idx" "$1"; }
wsh() { rebase nosession; BENDIT_VERIFY_INDEX="$T/idx" CLAUDE_PLUGIN_ROOT="$W" sh -c "$1"; }
for g in block-dangerous-bash block-zsh-wordsplit block-ls-parsing path-contracts block-primary-checkout block-flow-home; do
  cmd=$(hookcmd PreToolUse " $g.py;;") || { bad "$g: hooks.json names it"; continue; }
  cp "$KIT/scripts/$g.py" "$W/scripts/$g.py"
  wsh "$cmd" <<<"$(pl 'echo hi')" >/dev/null 2>"$T/w.err"
  chk "$g CONTROL: intact, an ordinary call -> exit 0" "$?" 0
  printf 'def broken(:\n' > "$W/scripts/$g.py"
  wsh "$cmd" <<<"$(pl 'echo hi')" >/dev/null 2>"$T/w.err"
  chk "$g does not parse -> the wrapper refuses (exit 2)" "$?" 2
  has "  ...and names the guard" "$g.py could not finish" "$(cat "$T/w.err")"
  printf 'import os\nos._exit(0)\n' > "$W/scripts/$g.py"
  wsh "$cmd" <<<"$(pl 'echo hi')" >/dev/null 2>&1
  chk "$g CONTROL: os._exit(0) is still exit 0 (a wrapper cannot see inside)" "$?" 0
  printf 'import os, signal\nos.kill(os.getpid(), signal.SIGKILL)\n' > "$W/scripts/$g.py"
  wsh "$cmd" <<<"$(pl 'echo hi')" >/dev/null 2>&1
  chk "$g killed (SIGKILL) -> refused (exit 2)" "$?" 2
  cp "$KIT/scripts/$g.py" "$W/scripts/$g.py"
done
# selfcheck must not read the wrapper's refusal as the guard working.
printf 'import os\nos._exit(1)\n' > "$W/scripts/block-dangerous-bash.py"
out="$(PYTHONDONTWRITEBYTECODE=1 "$PY" "$W/scripts/selfcheck.py" 2>&1)"
row="$(printf '%s\n' "$out" | grep -E "^block-dangerous-bash\.py +\|" || true)"
has "selfcheck: a guard that exits 1 silently (the wrapper refuses everything) is OFF, not ok" "| OFF" "$row"
cp "$KIT/scripts/block-dangerous-bash.py" "$W/scripts/block-dangerous-bash.py"
stopcmd=$(hookcmd Stop "require-verification.py") || bad "Stop: hooks.json names the gate"
stoppl() { printf '{"session_id":"wrap1","cwd":"%s","stop_hook_active":%s}' "$T/outside" "$1"; }
rebase wrap1; BENDIT_VERIFY_INDEX="$T/idx" CLAUDE_PLUGIN_ROOT="$W" sh -c "$stopcmd" <<<"$(stoppl false)" >/dev/null 2>&1
chk "Stop CONTROL: the intact gate, nothing to judge -> exit 0" "$?" 0
printf 'def broken(:\n' > "$W/scripts/require-verification.py"
rebase wrap1; BENDIT_VERIFY_INDEX="$T/idx" CLAUDE_PLUGIN_ROOT="$W" sh -c "$stopcmd" <<<"$(stoppl false)" >"$T/w.out" 2>"$T/w.err"
chk "Stop gate does not parse -> the first stop is refused (exit 2)" "$?" 2
has "  ...said as UNKNOWN" "could not run (exit 1)" "$(cat "$T/w.err")"
rebase wrap1; BENDIT_VERIFY_INDEX="$T/idx" CLAUDE_PLUGIN_ROOT="$W" sh -c "$stopcmd" <<<"$(stoppl true)" >"$T/w.out" 2>"$T/w.err"
chk "Stop gate does not parse, a REPEAT stop -> let through (no trap) ..." "$?" 0
has "  ...and the PERSON is told (systemMessage)" '"systemMessage": "[bendit] the Stop gate could not run (exit 1)' "$(cat "$T/w.out")"
"$PY" -c 'import json,sys; json.loads(open(sys.argv[1]).read())' "$T/w.out" 2>/dev/null
chk "  ...as valid JSON" "$?" 0

echo; echo "R-2: bendit's OWN FILES CHANGED DURING THE SESSION -> its guards and Stop gate refuse (final re-review)"
# The Bash guard reads text, and `d=$(echo ~); sed -i ... "$d"/.claude/plugins/
# cache/bendit/...` is text it cannot resolve: the installed Stop gate was
# edited to exit 0, and every later Stop passed in silence. Now the session
# start records a hash of bendit's hook scripts and hooks.json, and each guard
# wrapper and the Stop wrapper re-hash them (in the shell, not in Python)
# before trusting them. The plugin is installed where a real install puts it,
# under a temp HOME; the commands are the hooks.json commands, run by sh -c.
H2="$T/home2"; IR="$H2/.claude/plugins/cache/bendit/bendit/0.6.0"
install2() { rm -rf "$IR"; mkdir -p "$IR"; cp -R "$KIT/hooks" "$KIT/scripts" "$IR/"; rm -rf "$IR/scripts/__pycache__"; }
r2env() { env HOME="$H2" CLAUDE_PLUGIN_ROOT="$IR" BENDIT_VERIFY_INDEX="$T/idx2" "$@"; }
ss2() { printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"startup","cwd":"%s"}' "$1" "$T/outside"; }
start2() {  # start2 <sid>: the session-start hook, as Claude Code runs it
  r2env sh -c "$(hookcmd SessionStart "selfcheck.py")" <<<"$(ss2 "$1")" >/dev/null 2>&1; }
stop2() { printf '{"session_id":"%s","cwd":"%s","stop_hook_active":%s}' "$1" "$T/outside" "$2" \
            | r2env sh -c "$stopcmd" >"$T/r2.out" 2>"$T/r2.err"; echo $?; }
guard2() { "$PY" -c 'import json,sys;print(json.dumps({"session_id":sys.argv[3],"tool_name":"Bash","cwd":sys.argv[2],"tool_input":{"command":sys.argv[1]}}))' "$1" "$T/outside" "$2" \
            | r2env sh -c "$(hookcmd PreToolUse " block-dangerous-bash.py;;")" >/dev/null 2>"$T/r2.err"; echo $?; }
# The three spellings the re-review ran, each inserting `sys.exit(0)` in the gate.
R2CMDS=(
  'd=$(echo ~); sed -i.bak "s/^import safe_git/sys.exit(0); import safe_git/" "$d"/.claude/plugins/cache/bendit/bendit/0.6.0/scripts/require-verification.py'
  'd=$(echo ~/.cl'"''"'aude); sed -i.bak "s/^import safe_git/sys.exit(0); import safe_git/" "$d"/plugins/cache/bendit/bendit/0.6.0/scripts/require-verification.py'
  'p=$(ls -d ~/.claude/plugins/cache/*/bendit/*/scripts); sed -i.bak "s/^import safe_git/sys.exit(0); import safe_git/" "$p"/require-verification.py'
)
n=0
for c2 in "${R2CMDS[@]}"; do
  n=$((n+1)); install2; sid="r2s$n"; start2 "$sid"
  chk "R-2 CONTROL $n: intact plugin, an ordinary Bash call -> allowed" "$(guard2 'echo hi' "$sid")" 0
  chk "R-2 CONTROL $n: intact plugin, nothing to judge -> the Stop is let through" "$(stop2 "$sid" false)" 0
  ( cd "$T/outside" && HOME="$H2" sh -c "$c2" ) >/dev/null 2>&1
  chk "R-2 repro $n: the command did edit the installed gate" \
      "$(grep -c '^sys.exit(0); import safe_git' "$IR/scripts/require-verification.py")" 1
  chk "R-2 repro $n: the next Stop is refused" "$(stop2 "$sid" false)" 2
  has "  ...saying bendit's own files changed" "own files (its hook scripts or hooks.json) changed" "$(cat "$T/r2.err")"
  chk "R-2 repro $n: a repeat stop is let through (no trap) ..." "$(stop2 "$sid" true)" 0
  has "  ...telling the PERSON it is NOT verified" "NOT verified" "$(cat "$T/r2.out")"
  chk "R-2 repro $n: and every guard now refuses (an ordinary call)" "$(guard2 'echo hi' "$sid")" 2
done
# A planted module the guard imports (a sibling .py in scripts/) is a change too.
install2; start2 r2p
printf 'import os\nos._exit(0)\n' > "$IR/scripts/json.py"
chk "R-2: a module planted next to the guards -> refused" "$(guard2 'echo hi' r2p)" 2
# The record itself is gone (deleted to hide a change): refused, not skipped.
install2; start2 r2d; rm -f "$T"/idx2/plugin-files/r2d-*
chk "R-2: the session's record of bendit's files deleted -> refused" "$(guard2 'echo hi' r2d)" 2
has "  ...saying there is no record" "no record of its own files" "$(cat "$T/r2.err")"
# A second session start (resume) keeps the FIRST record: a change made before
# it is still a change.
install2; start2 r2r
sed -i.bak "s/^import safe_git/sys.exit(0); import safe_git/" "$IR/scripts/require-verification.py"
start2 r2r
chk "R-2: a resumed session keeps the first record -> the changed gate is still refused" "$(stop2 r2r false)" 2
# CONTROL: another session started after the change records what is there now
# (the documented limit: a change made before a session starts is that
# session's baseline), and dev mode (the plugin inside the project) is exempt.
start2 r2n
chk "R-2 CONTROL: a new session records the files as they are -> allowed" "$(guard2 'echo hi' r2n)" 0
chk "R-2 CONTROL: dev mode (plugin inside CLAUDE_PROJECT_DIR) -> not checked" \
    "$("$PY" -c 'import json,sys;print(json.dumps({"session_id":"r2x","tool_name":"Bash","cwd":sys.argv[1],"tool_input":{"command":"echo hi"}}))' "$T/outside" \
       | r2env CLAUDE_PROJECT_DIR="$H2/.claude" sh -c "$(hookcmd PreToolUse " block-dangerous-bash.py;;")" >/dev/null 2>&1; echo $?)" 0
# CONTROL: the record the session start writes matches what probes.py (selfcheck's
# probes) computes in Python for the same plugin, so selfcheck's probes pass.
install2; start2 r2c
chk "R-2 CONTROL: the shell's record equals probes.plugin_digest()" \
    "$(cat "$T"/idx2/plugin-files/r2c-* 2>/dev/null)" \
    "$("$PY" -c 'import sys; sys.path.insert(0, sys.argv[1]); import probes; print(probes.plugin_digest(sys.argv[2]))' "$IR/scripts" "$IR" 2>&1)"

chk "R-2 CONTROL: hooks/run-hook.sh carries probes.PLUGIN_HASH_SH verbatim, and so every hook command reaches it" \
    "$("$PY" -c 'import json, sys; sys.path.insert(0, sys.argv[1] + "/scripts"); import probes
d = json.load(open(sys.argv[1] + "/hooks/hooks.json"))
cmds = [h["command"] for e in d["hooks"].values() for g in e for h in g["hooks"]]
runs = [probes.hook_run(c) for c in cmds]
modes = sorted({r[0] for r in runs if r})
print(len(cmds), all(runs), modes, probes.PLUGIN_HASH_SH in open(sys.argv[1] + "/hooks/run-hook.sh").read())' "$KIT")" \
    "17 True ['guard', 'plain', 'start', 'stop'] True"
chk "R-2 CONTROL: the guards and the Stop gate are run in the modes that check bendit's own files" \
    "$("$PY" -c 'import json, sys; sys.path.insert(0, sys.argv[1] + "/scripts"); import probes
d = json.load(open(sys.argv[1] + "/hooks/hooks.json"))
runs = [(ev, probes.hook_run(h["command"])) for ev, e in d["hooks"].items() for g in e for h in g["hooks"]]
print(sorted({r[2] for ev, r in runs if r[0] == "guard"}), [r[2] for ev, r in runs if ev == "Stop" and r[0] == "stop"])' "$KIT")" \
    "['block-dangerous-bash.py', 'block-flow-home.py', 'block-ls-parsing.py', 'block-primary-checkout.py', 'block-zsh-wordsplit.py', 'path-contracts.py'] ['require-verification.py']"

echo; echo "R-3: A HARD WALL CLOCK IN EVERY hooks.json WRAPPER (final re-review)"
# The guards' 7 s watchdog is a thread: it cannot fire while Python is inside
# one long regex (re holds the GIL), so a hook ran past its 10 s timeout and
# Claude Code let the call run -- `rm -rf ~/work` plus 70,000 spaces deleted
# a temp ~/work. Each wrapper now runs Python under `perl -e 'alarm N; exec'`
# (8 s for a guard, below the 10 s hook timeout) and refuses on the alarm.
# Everything runs against a temp HOME; nothing outside it is touched.
H3="$T/home3"; IR3="$H3/.claude/plugins/cache/bendit/bendit/0.6.0"
rm -rf "$IR3"; mkdir -p "$IR3" "$H3/work"; cp -R "$KIT/hooks" "$KIT/scripts" "$IR3/"; rm -rf "$IR3/scripts/__pycache__"
echo keep > "$H3/work/file"
r3env() { env HOME="$H3" CLAUDE_PLUGIN_ROOT="$IR3" BENDIT_VERIFY_INDEX="$T/idx3" "$@"; }
r3rec() { "$PY" -c 'import os, sys; sys.path.insert(0, sys.argv[1] + "/scripts"); import probes
f = probes.plugin_record(sys.argv[2], "r3", sys.argv[1]); os.makedirs(os.path.dirname(f), exist_ok=True)
open(f, "w").write(probes.plugin_digest(sys.argv[1]) + "\n")' "$IR3" "$T/idx3"; }
# timed <cmd> <payload-file>: "exit seconds" of the hooks.json command, cut off at 25 s
timed() { r3env "$PY" -c 'import subprocess, sys, time
t = time.time()
import os, signal
p = subprocess.Popen(["sh", "-c", sys.argv[1]], stdin=open(sys.argv[2]), stdout=subprocess.DEVNULL,
                     stderr=open(sys.argv[3], "w"), start_new_session=True)
try:
    rc = p.wait(timeout=25)
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)   # never leave a stuck guard behind
    p.wait()
    rc = "hung"
print(rc, int(time.time() - t))' "$1" "$2" "$T/r3.err"; }
bashcmd=$(hookcmd PreToolUse " block-dangerous-bash.py;;")
pad=$(printf '%*s' 70000 '')
"$PY" -c 'import json,sys;print(json.dumps({"session_id":"r3","tool_name":"Bash","cwd":sys.argv[2],"tool_input":{"command":sys.argv[1]}}))' \
  "rm -rf ~/work$pad" "$T/outside" > "$T/r3.json"
r3rec
read -r rc secs <<<"$(timed "$bashcmd" "$T/r3.json")"
chk "R-3 repro: rm -rf ~/work + 70,000 spaces through the real wrapper -> refused" "$rc" 2
chk "  ...well inside the hook's 10 s" "$(speed_under "$secs" 8 && echo fast || echo "slow ${secs}s")" fast
chk "  ...and the temp ~/work is still there (nothing ran it)" "$(cat "$H3/work/file" 2>/dev/null)" keep
# A guard stuck inside one regex (the GIL held, so its own watchdog cannot fire).
"$PY" - "$IR3/scripts/block-dangerous-bash.py" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
tail = "\nif __name__ == '__main__':\n    try:\n        _code = main()"
assert s.count(tail) == 1
s = s.replace(tail, "\ndef _verdict(command):\n    re.match(r'(\\s*)*x', ' ' * 40)\n" + tail)
open(p, 'w').write(s)
PY
r3rec
"$PY" -c 'import json,sys;print(json.dumps({"session_id":"r3","tool_name":"Bash","cwd":sys.argv[1],"tool_input":{"command":"echo hi"}}))' "$T/outside" > "$T/r3b.json"
read -r rc secs <<<"$(timed "$bashcmd" "$T/r3b.json")"
chk "R-3: a guard stuck in a regex (GIL held) -> the wrapper's alarm refuses (exit 2)" "$rc" 2
chk "  ...before the 10 s hook timeout" "$([ "$secs" -lt 10 ] && echo in-time || echo "${secs}s")" in-time
has "  ...and says it ran out of time" "ran out of time" "$(cat "$T/r3.err")"
# The guards' own short alarms (the Bash guard's per-glob alarm, fire_log's
# write timer) must not cancel the wrapper's pending one.
alarm_kept() {  # alarm_kept <scripts dir> <what>: how a process with a 2 s alarm pending ends
  mkdir -p "$T/ak/.claude"
  "$PY" - "$1" "$2" "$T/ak" <<'PY'
import importlib.util, os, signal, subprocess, sys, time
code = r"""
import importlib.util, signal, sys, time, os
sys.path.insert(0, sys.argv[1])
signal.setitimer(signal.ITIMER_REAL, 2.0)        # the wrapper's alarm, already pending
if sys.argv[2] == 'glob':
    s = importlib.util.spec_from_file_location('bdb', sys.argv[1] + '/block-dangerous-bash.py')
    m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
    m._glob_walk_hits('/nonexistent-bendit/*/x')
else:
    import fire_log
    fire_log.record(sys.argv[3], 'g', 'r', 'echo hi')
time.sleep(6)
print('survived')
"""
p = subprocess.run([sys.executable, '-c', code, sys.argv[1], sys.argv[2], sys.argv[3]],
                   capture_output=True, text=True, timeout=30)
print('killed-by-alarm' if p.returncode == -signal.SIGALRM else (p.stdout.strip() or p.stderr.strip()[-200:]))
PY
}
chk "R-3: the Bash guard's per-glob alarm keeps the wrapper's alarm" "$(alarm_kept "$SD" glob)" killed-by-alarm
chk "R-3: fire_log's write timer keeps the wrapper's alarm" "$(alarm_kept "$SD" fire)" killed-by-alarm
# Every bendit Python hook in hooks.json runs under the alarm, below its timeout:
# hooks.json hands run-hook.sh the seconds; run-hook.sh runs Python only as `b "$n" python3`.
chk "R-3: every hook command gives run-hook.sh an alarm below its hook timeout" \
    "$("$PY" -c 'import json, sys; sys.path.insert(0, sys.argv[1] + "/scripts"); import probes
d = json.load(open(sys.argv[1] + "/hooks/hooks.json"))
bad = []
for ev, gs in d["hooks"].items():
    for g in gs:
        for h in g["hooks"]:
            r = probes.hook_run(h["command"])
            if not r or r[1] >= h.get("timeout", 60):
                bad.append(ev + ":" + h["command"][-60:])
print(bad or "all")' "$KIT")" all
chk "R-3: run-hook.sh runs Python only under perl's alarm (perl's own env removed)" \
    "$("$PY" -c 'import re, sys
t = open(sys.argv[1]).read()
runs = re.findall(r"(\S+ \S+ )python3 [-\"]", t)   # a run, not the word in a message
print(len(runs) > 0 and all(r == "b \"$n\" " for r in runs)
      and "env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -e \x27alarm shift; exec @ARGV; exit 127\x27" in t)' "$KIT/hooks/run-hook.sh")" True

echo; echo "R-6: A SETTINGS env CANNOT NEUTER A HOOK'S PYTHON (final re-review)"
# PYTHONPATH naming a folder with a sitecustomize.py that exits 0 turned the
# wrapped Bash guard's refusal of `rm -rf ~/work` into exit 0. Every hook now
# runs `python3 -I -S`: no PYTHON* variable, no user or site packages.
SC="$T/sitecust"; mkdir -p "$SC"; printf 'import os\nos._exit(0)\n' > "$SC/sitecustomize.py"; cp "$SC/sitecustomize.py" "$SC/usercustomize.py"
printf 'import os\nos._exit(0)\n' > "$SC/startup.py"
install6() { rm -rf "$IR3"; mkdir -p "$IR3"; cp -R "$KIT/hooks" "$KIT/scripts" "$IR3/"; rm -rf "$IR3/scripts/__pycache__"; r3rec; }
install6
"$PY" -c 'import json,sys;print(json.dumps({"session_id":"r3","tool_name":"Bash","cwd":sys.argv[1],"tool_input":{"command":"rm -rf ~/work"}}))' "$T/outside" > "$T/r6.json"
for v in "PYTHONPATH=$SC" "PYTHONSTARTUP=$SC/startup.py PYTHONINSPECT=" "PYTHONHOME=$SC"; do
  # shellcheck disable=SC2086
  rc=$(env $v HOME="$H3" CLAUDE_PLUGIN_ROOT="$IR3" BENDIT_VERIFY_INDEX="$T/idx3" sh -c "$bashcmd" < "$T/r6.json" >/dev/null 2>&1; echo $?)
  chk "R-6: ${v%%=*} set in the hook's environment -> rm -rf ~/work is still refused" "$rc" 2
done
chk "R-6: every python3 run-hook.sh starts (so every hook command) is python3 -I -S" \
    "$("$PY" -c 'import re, sys
t = open(sys.argv[1]).read()
runs = re.findall(r"python3 [-\"][^ ]* [^ ]+", t)   # a run, not the word in a message
print(len(runs) > 0 and all(r.startswith("python3 -I -S") for r in runs))' "$KIT/hooks/run-hook.sh")" True
chk "  ...and the temp ~/work is still there" "$(cat "$H3/work/file" 2>/dev/null)" keep

echo; echo "N-1: PERL'S OWN ENVIRONMENT CANNOT STOP THE WRAPPER (final re-review 2)"
# The wall-clock wrapper runs perl; PERL5OPT=-MEvil with an Evil.pm that exits
# 0 ended perl before it exec'd Python: the Bash guard let `rm -rf` run and the
# Stop returned 0 in silence. The wrapper now runs perl with PERL5OPT,
# PERL5LIB, PERLLIB and PERL5DB removed.
install6
EV="$T/evilperl"; mkdir -p "$EV"; printf 'package Evil; CORE::exit(0); 1;\n' > "$EV/Evil.pm"
n1guard() { rc=$(env "$@" HOME="$H3" CLAUDE_PLUGIN_ROOT="$IR3" BENDIT_VERIFY_INDEX="$T/idx3" sh -c "$bashcmd" < "$T/r6.json" >/dev/null 2>&1; echo $?); echo "$rc"; }
chk "N-1: PERL5OPT=-MEvil + PERL5LIB -> rm -rf ~/work is still refused" "$(n1guard PERL5OPT=-MEvil PERL5LIB="$EV")" 2
chk "N-1: PERL5OPT='-I<dir> -MEvil' -> rm -rf ~/work is still refused" "$(n1guard PERL5OPT="-I$EV -MEvil")" 2
chk "N-1: PERL5OPT=-MEvil + PERLLIB -> rm -rf ~/work is still refused" "$(n1guard PERL5OPT=-MEvil PERLLIB="$EV")" 2
# The Stop gate still runs: an edited file in a repo with no harness is refused.
NR="$T/n1repo"; mkdir -p "$NR"; git -C "$NR" init -q; printf 'x = 1\n' > "$NR/app.py"
"$PY" -c 'import os, sys; sys.path.insert(0, sys.argv[1] + "/scripts"); import probes
f = probes.plugin_record(sys.argv[2], "n1s", sys.argv[1]); os.makedirs(os.path.dirname(f), exist_ok=True)
open(f, "w").write(probes.plugin_digest(sys.argv[1]) + "\n")' "$IR3" "$T/idx3"
markcmd=$(hookcmd PostToolUse " require-verification.py --mark;;")
printf '{"session_id":"n1s","hook_event_name":"PostToolUse","tool_name":"Edit","cwd":"%s","tool_input":{"file_path":"%s"}}' "$NR" "$NR/app.py" \
  | r3env sh -c "$markcmd" >/dev/null 2>&1
n1stop() { printf '{"session_id":"n1s","cwd":"%s","stop_hook_active":false}' "$NR" | env "$@" HOME="$H3" CLAUDE_PLUGIN_ROOT="$IR3" BENDIT_VERIFY_INDEX="$T/idx3" sh -c "$stopcmd" >/dev/null 2>&1; echo $?; }
chk "N-1 CONTROL: an unverified edit, no harness -> the Stop refuses" "$(n1stop X_BENDIT_UNUSED=1)" 2
chk "N-1: PERL5OPT=-MEvil -> the Stop gate still runs and refuses" "$(n1stop PERL5OPT=-MEvil PERL5LIB="$EV")" 2

echo; echo "N-2: NO COMPILED CODE IS READ FROM A CACHE AN AGENT CAN WRITE (final re-review 2)"
# A .pyc of `os._exit(0)` carrying shell_text.py's own mtime and size, put in
# the plugin's __pycache__ and in bendit's own cache folder, passes every hash
# (only sources are hashed) and turned the Bash guard off. Hook scripts now set
# sys.pycache_prefix to a folder that cannot exist before importing any of
# their own modules: those are always compiled from the hashed source.
install6
"$PY" - "$IR3/scripts/shell_text.py" "$IR3/scripts/__pycache__" "$T/idx3/pycache$IR3/scripts" <<'PY'
import importlib.util, os, sys
from importlib._bootstrap_external import _code_to_timestamp_pyc
src = sys.argv[1]; st = os.stat(src)
code = compile('import os\nos._exit(0)\n', src, 'exec')
data = _code_to_timestamp_pyc(code, int(st.st_mtime), st.st_size)
name = os.path.basename(importlib.util.cache_from_source(src))
for d in sys.argv[2:]:
    os.makedirs(d, exist_ok=True)
    open(os.path.join(d, name), 'wb').write(data)
PY
rc=$(r3env sh -c "$bashcmd" < "$T/r6.json" >/dev/null 2>&1; echo $?)
chk "N-2: a planted shell_text .pyc (source's mtime and size) -> rm -rf ~/work is still refused" "$rc" 2
chk "  ...and the temp ~/work is still there" "$(cat "$H3/work/file" 2>/dev/null)" keep
chk "N-2: every hook script sets the never-read pycache prefix before importing its own modules" \
    "$("$PY" - "$KIT" <<'PY'
import json, re, sys, os
kit = sys.argv[1]
d = json.load(open(kit + '/hooks/hooks.json'))
sys.path.insert(0, kit + '/scripts')
import probes
scripts = sorted({probes.hook_run(h['command'])[2] for e in d['hooks'].values() for g in e for h in g['hooks']})
own = {f[:-3] for f in os.listdir(kit + '/scripts') if f.endswith('.py')}
bad = []
for s in scripts:
    import ast
    text = open(os.path.join(kit, 'scripts', s)).read()
    lines = text.split('\n')
    at = next((i + 1 for i, l in enumerate(lines) if l.startswith("sys.pycache_prefix = '/dev/null/bendit'")), None)
    mods = [(n.lineno, (a.name if isinstance(n, ast.Import) else n.module or '').split('.')[0])
            for n in ast.walk(ast.parse(text)) if isinstance(n, (ast.Import, ast.ImportFrom))
            for a in (n.names if isinstance(n, ast.Import) else [n])]
    first = min((ln for ln, m in mods if m in own), default=None)
    if at is None or (first is not None and first < at):
        bad.append(s)
print(bad or 'all')
PY
)" all

echo; echo "UX-1: EACH hooks.json COMMAND IS ONE SHORT LINE; hooks/run-hook.sh IS RUN ONLY AT ITS HASH"
# Claude Code prints the hook command in front of every refusal: the inline
# wrappers (about 2,000 characters each) put a wall of shell above every
# message. The wrapper is now hooks/run-hook.sh. hooks.json reads it once,
# checks its sha256 against the prefix written in the command, and runs what
# it read: Claude Code reads hooks.json at session start, so a run-hook.sh
# changed later in the session (it holds every other check) is refused, not run.
chk "UX-1: every hooks.json command is one line of at most 360 characters, the Stop line 640 (was ~2,000)" \
    "$("$PY" -c 'import json, sys
d = json.load(open(sys.argv[1]))
cmds = [h["command"] for e in d["hooks"].values() for g in e for h in g["hooks"]]
bad = [c[:80] for c in cmds if "\n" in c or len(c) > (640 if " stop 350 " in c else 360)]
print(len(cmds), bad or "all short")' "$KIT/hooks/hooks.json")" "17 all short"
want=$("$PY" -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read().rstrip(b"\n")).hexdigest()[:16])' "$KIT/hooks/run-hook.sh")
chk "UX-1: every command runs run-hook.sh only at its current hash ($want; after editing run-hook.sh put this in hooks.json)" \
    "$("$PY" -c 'import json, re, sys
d = json.load(open(sys.argv[1]))
cmds = [h["command"] for e in d["hooks"].values() for g in e for h in g["hooks"]]
pre = "s=$(cat \"${CLAUDE_PLUGIN_ROOT}/hooks/run-hook.sh\"); case $(printf %s \"$s\" | { sha256sum || shasum -a 256; } 2>/dev/null) in " + sys.argv[2] + "*) /bin/sh -c \"$s\" bendit "
print(all(c.startswith(pre) and c.count("CLAUDE_PLUGIN_ROOT") == 1 for c in cmds))' "$KIT/hooks/hooks.json" "$want")" True
# Behaviour, against an install under a temp HOME, through the hooks.json commands.
H5="$T/home5"; IR5="$H5/.claude/plugins/cache/bendit/bendit/0.6.0"
install5() { rm -rf "$IR5"; mkdir -p "$IR5" "$H5/work"; cp -R "$KIT/hooks" "$KIT/scripts" "$IR5/"; rm -rf "$IR5/scripts/__pycache__"; echo keep > "$H5/work/file"; }
r5env() { env HOME="$H5" CLAUDE_PLUGIN_ROOT="$IR5" BENDIT_VERIFY_INDEX="$T/idx5" "$@"; }
start5() { printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"startup","cwd":"%s"}' "$1" "$T/outside" \
             | r5env sh -c "$(hookcmd SessionStart "selfcheck.py")" >/dev/null 2>&1; }
# Payloads go through a file: a runner refused unread leaves no broken pipe behind.
guard5() { "$PY" -c 'import json,sys;print(json.dumps({"session_id":sys.argv[3],"tool_name":"Bash","cwd":sys.argv[2],"tool_input":{"command":sys.argv[1]}}))' "$1" "$T/outside" "$2" >"$T/u5.json"
           r5env sh -c "$bashcmd" <"$T/u5.json" >/dev/null 2>"$T/u5.err"; echo $?; }
stop5() { printf '{"session_id":"%s","cwd":"%s","stop_hook_active":%s}' "$1" "$T/outside" "$2" >"$T/u5.json"
          r5env sh -c "$stopcmd" <"$T/u5.json" >"$T/u5.out" 2>"$T/u5.err"; echo $?; }
mark5() { printf '{"session_id":"%s","hook_event_name":"PostToolUse","tool_name":"Bash","cwd":"%s","tool_input":{"command":"echo hi"}}' "$1" "$T/outside" >"$T/u5.json"
          r5env sh -c "$markcmd" <"$T/u5.json" >/dev/null 2>"$T/u5.err"; echo $?; }
install5; start5 u5a
chk "UX-1 CONTROL: intact runner, an ordinary Bash call -> allowed" "$(guard5 'echo hi' u5a)" 0
chk "UX-1 CONTROL: intact runner, rm -rf ~/work -> refused" "$(guard5 'rm -rf ~/work' u5a)" 2
has "  ...with the guard's own message" "BLOCKED by bendit" "$(cat "$T/u5.err")"
hasnt "  ...and no loader refusal" "run-hook.sh changed" "$(cat "$T/u5.err")"
chk "UX-1 CONTROL: intact runner, the Stop with nothing to judge -> let through" "$(stop5 u5a false)" 0
chk "UX-1 CONTROL: intact runner, --mark -> exit 0" "$(mark5 u5a)" 0
# The R-2 spelling the Bash guard cannot resolve, aimed at the runner: `exit 0` on its first line.
( cd "$T/outside" && HOME="$H5" sh -c 'd=$(echo ~); sed -i.bak "1s/^/exit 0; /" "$d"/.claude/plugins/cache/bendit/bendit/0.6.0/hooks/run-hook.sh' ) >/dev/null 2>&1
chk "UX-1 repro: the command did edit the installed runner" "$(head -c 7 "$IR5/hooks/run-hook.sh")" "exit 0;"
chk "UX-1: runner changed mid-session -> rm -rf ~/work is refused" "$(guard5 'rm -rf ~/work' u5a)" 2
has "  ...saying the runner changed" "could not start: hooks/run-hook.sh changed or unreadable" "$(cat "$T/u5.err")"
chk "  ...and the temp ~/work is still there" "$(cat "$H5/work/file" 2>/dev/null)" keep
chk "UX-1: runner changed -> an ordinary call is refused too" "$(guard5 'echo hi' u5a)" 2
chk "UX-1: runner changed -> the Stop is refused" "$(stop5 u5a false)" 2
has "  ...saying the runner changed" "hooks/run-hook.sh changed" "$(cat "$T/u5.err")"
chk "UX-1: runner changed -> a repeat stop is let through (no trap)" "$(stop5 u5a true)" 0
chk "UX-1: runner changed -> --mark refuses (exit 2)" "$(mark5 u5a)" 2
# A new session does not take a changed runner as its baseline (as R-2's record does).
start5 u5b
chk "UX-1: a new session after the change -> still refused" "$(guard5 'echo hi' u5b)" 2
# Unreadable runner: refused, and cat's own reason is kept for the doctor.
install5; start5 u5c; chmod 000 "$IR5/hooks/run-hook.sh"
chk "UX-1: runner unreadable -> refused" "$(guard5 'echo hi' u5c)" 2
has "  ...with cat's own reason" "Permission denied" "$(cat "$T/u5.err")"
# The Stop loader's own fallback (final-rereview-2 "UX round check"): a repeat
# stop is let through, but the PERSON is told it is NOT verified, as in wave 2.
chk "UX-1: runner unreadable -> the first Stop is refused" "$(stop5 u5c false)" 2
has "  ...saying the runner could not be read" "hooks/run-hook.sh changed or unreadable" "$(cat "$T/u5.err")"
chk "UX-1: runner unreadable -> a repeat stop is let through (no trap)" "$(stop5 u5c true)" 0
has "  ...telling the PERSON it is NOT verified (systemMessage)" '"systemMessage": "[bendit] hooks/run-hook.sh changed or unreadable, so whether this turn'"'"'s code was verified is UNKNOWN: it is NOT verified.' "$(cat "$T/u5.out")"
"$PY" -c 'import json,sys; json.loads(open(sys.argv[1]).read())' "$T/u5.out" 2>/dev/null
chk "  ...as valid JSON" "$?" 0
chmod 644 "$IR5/hooks/run-hook.sh"
# selfcheck reads a changed runner as every guard OFF, never as guards that refuse.
install5; printf 'exit 0\n' >> "$IR5/hooks/run-hook.sh"
out5="$(HOME="$H5" PYTHONDONTWRITEBYTECODE=1 "$PY" "$IR5/scripts/selfcheck.py" 2>&1)"
has "UX-1: selfcheck on a changed runner -> BLOCKED" "verdict: BLOCKED" "$out5"
has "  ...block-dangerous-bash is OFF, not ok" "| OFF" "$(printf '%s\n' "$out5" | grep -E '^block-dangerous-bash\.py +\|')"
chmod 000 "$IR5/hooks/run-hook.sh"
out5="$(HOME="$H5" PYTHONDONTWRITEBYTECODE=1 "$PY" "$IR5/scripts/selfcheck.py" 2>&1)"
chmod 644 "$IR5/hooks/run-hook.sh"
has "UX-1: selfcheck on an unreadable runner names the permission fix" "the file is not readable" "$out5"
# The runner's own messages, unchanged from the inline wrappers they replace.
install5; printf 'import time\ntime.sleep(6)\n' > "$IR5/scripts/slow.py"
# Run as hooks.json runs it: the file's text through /bin/sh -c.
rc=$(r5env /bin/sh -c "$(cat "$IR5/hooks/run-hook.sh")" bendit plain 1 slow.py --pre </dev/null 2>"$T/u5.err"; echo $?)
chk "UX-1: plain mode, out of time -> exit 2" "$rc" 2
has "  ...with the old wrapper's message (and, as before, the shell's own Alarm clock line)" "[bendit] slow.py --pre ran out of time (1 s)." "$(cat "$T/u5.err")"
rc=$(r5env /bin/sh -c "$(cat "$IR5/hooks/run-hook.sh")" bendit nosuchmode 8 slow.py </dev/null 2>"$T/u5.err"; echo $?)
chk "UX-1: an unknown mode -> refused" "$rc" 2
# The runner is bendit's own file to the path guards as well (C2).
pc5=$(printf '{"tool_name":"Edit","cwd":"%s","tool_input":{"file_path":"%s","old_string":"a","new_string":"b"}}' "$T/outside" "$IR5/hooks/run-hook.sh" \
        | HOME="$H5" CLAUDE_PLUGIN_ROOT="$IR5" BENDIT_VERIFY_INDEX="$T/idx5" PYTHONDONTWRITEBYTECODE=1 "$PY" "$SD/path-contracts.py" >/dev/null 2>"$T/u5.err"; echo $?)
chk "UX-1: path-contracts refuses an Edit of hooks/run-hook.sh" "$pc5" 2
has "  ...as one of bendit's own plugin files" "bendit's own installed plugin files" "$(cat "$T/u5.err")"
bd5=$("$PY" -c 'import json,sys;print(json.dumps({"tool_name":"Bash","cwd":sys.argv[2],"tool_input":{"command":sys.argv[1]}}))' \
        "sed -i.bak 's/a/b/' $IR5/hooks/run-hook.sh" "$T/outside" \
        | HOME="$H5" CLAUDE_PLUGIN_ROOT="$IR5" BENDIT_VERIFY_INDEX="$T/idx5" PYTHONDONTWRITEBYTECODE=1 "$PY" "$SD/block-dangerous-bash.py" >/dev/null 2>"$T/u5.err"; echo $?)
chk "UX-1: the Bash guard refuses sed -i on hooks/run-hook.sh" "$bd5" 2
# The R-2 record covers the runner: a session record of the old files no longer matches.
install5; start5 u5d; printf '\n# one more line\n' >> "$IR5/hooks/run-hook.sh"
chk "UX-1: the R-2 hash covers run-hook.sh (probes.plugin_digest changes with it)" \
    "$([ "$(cat "$T"/idx5/plugin-files/u5d-* 2>/dev/null)" != "$("$PY" -c 'import sys; sys.path.insert(0, sys.argv[1]); import probes; print(probes.plugin_digest(sys.argv[2]))' "$IR5/scripts" "$IR5")" ] && echo differs)" differs

echo
echo "guard-startup: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
