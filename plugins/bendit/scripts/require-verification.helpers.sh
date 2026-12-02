# Setup for require-verification.test.sh and require-verification-turns.test.sh
# (sourced; not a suite). Each suite sets SD, sources expect.sh, calls
# expect_init on its own snapshot, then sources this: the scratch repo, the
# scrubs, and the case helpers both halves use.
H="$SD/require-verification.py"
T=$(mktemp -d); pass=0; fail=0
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
# marks <session> <file> -- an Edit marked under a session.
marks() { printf '{"session_id":"%s","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$1" "$2" | python3 "$H" --mark >/dev/null 2>&1; }
