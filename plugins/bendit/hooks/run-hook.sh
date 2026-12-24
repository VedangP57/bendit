# bendit's hook runner. Every command in hooks/hooks.json runs this file, so
# the command Claude Code prints in front of a refusal is one short line.
#
#   run-hook.sh <mode> <seconds> <script> [args...]
#
#   guard  a guard: bendit's own files are checked first, then the script runs
#          on the payload; an exit that is neither 0 nor 2 refuses (exit 2)
#   plain  --pre, --mark and the advice hooks: the script runs, its exit is
#          kept; only running out of time is turned into exit 2
#   stop   the Stop gate: bendit's own files checked first; a gate that
#          cannot run refuses the first stop and lets a repeat stop through,
#          telling the person the turn is NOT verified
#   start  the session-start self-check: records the hash of bendit's own
#          files for this session (once), then runs the script; a script that
#          cannot run still speaks (the JSON below)
#
# <seconds> is perl's wall clock (alarm), below the hook's own timeout.
#
# hooks.json does not run this file by path. Each command reads it once,
# checks its sha256 (the first 16 hex digits) against the value written in
# that command, and runs what it read with `/bin/sh -c` -- so a copy changed
# after Claude Code read hooks.json (at session start) is refused, not run:
# this file holds the checks on bendit's other files, and nothing would check
# it. A file that cannot be read is refused the same way. It is also in the
# hash of bendit's own files that the session start records (R-2).
# CHANGING THIS FILE: put its new prefix in every hooks.json command;
# guard-startup.test.sh fails until they match and prints the new value.
R="${CLAUDE_PLUGIN_ROOT}"
m=$1; n=$2; x=$3; shift 3
b() { if command -v perl >/dev/null 2>&1; then env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -e 'alarm shift; exec @ARGV; exit 127' "$@"; else shift; "$@"; fi; }
case $m in
plain)
  b "$n" python3 -I -S -B "$R/scripts/$x" "$@"; c=$?
  [ "$c" -eq 142 ] && { echo "[bendit] $x${1:+ $*} ran out of time ($n s)." >&2; exit 2; }
  exit "$c";;
guard|stop|start) ;;
*) echo "[bendit] run-hook.sh: unknown mode '$m', so this call is refused (fail closed). Run /bendit:doctor." >&2; exit 2;;
esac
i=$(cat)
s=$(printf '%s' "$i" | sed -n 's/^.*"session_id"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9_-]\{1,64\}\)".*$/\1/p' | head -n 1); [ -n "$s" ] || s=nosession
h=$(cd "$R" && { sha256sum hooks/hooks.json hooks/run-hook.sh scripts/*.py scripts/*.json 2>/dev/null || shasum -a 256 hooks/hooks.json hooks/run-hook.sh scripts/*.py scripts/*.json 2>/dev/null; } | LC_ALL=C sort | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64); k=$(printf '%s' "$R" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16); f="${BENDIT_VERIFY_INDEX:-${XDG_CACHE_HOME:-$HOME/.cache}/bendit/verify-sessions}/plugin-files/$s-$k"
if [ "$m" = start ]; then
  [ -s "$f" ] || { [ -n "$h" ] && mkdir -p "${f%/*}" && printf '%s\n' "$h" > "$f"; }
  printf '%s' "$i" | b "$n" python3 -I -S -B "$R/scripts/$x" "$@" || echo '{"systemMessage": "bendit: its session-start self-check could not run, so EVERY bendit guard is probably OFF (a hook that cannot start refuses nothing). Likely fix: put python3 (3.9+) on the PATH Claude Code runs with; on macOS, if the plugin folder became unreadable, give your terminal app Full Disk Access (System Settings > Privacy & Security), then restart it; otherwise reinstall: claude plugin install bendit@bendit. Then run /bendit:doctor.", "hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": "bendit self-check could not run at session start, so its guards (refusing destructive commands, the verification Stop gate) are probably OFF this session. Tell the user in your first reply, and act as if no bendit guard protects this session: run nothing destructive without their explicit go-ahead. Likely cause: python3 not on PATH, or the plugin folder unreadable (macOS: Full Disk Access for the terminal app). /bendit:doctor re-checks."}}'
  exit
fi
w=; case "$R/" in "${CLAUDE_PROJECT_DIR:-/nonexistent-bendit-project}"/*) ;; *) if [ ! -s "$f" ]; then w="bendit has no record of its own files from the start of this session"; a="start a new session (needed when bendit was just installed or enabled); if that does not help, reinstall bendit (claude plugin install bendit@bendit)"; elif [ "$(cat "$f")" != "$h" ]; then w="bendit's own files (its hook scripts or hooks.json) changed since this session started"; a="reinstall bendit (claude plugin install bendit@bendit), then start a new session"; fi;; esac
if [ "$m" = guard ]; then
  if [ -n "$w" ]; then echo "[bendit] BLOCKED: $w, so its guards cannot be trusted and this call is refused. Tell the person: $a, and run /bendit:doctor." >&2; exit 2; fi
  printf '%s' "$i" | b "$n" python3 -I -S -B "$R/scripts/$x" "$@"; c=$?
  [ "$c" -eq 142 ] && echo "[bendit] $x ran out of time ($n s), so this call is refused (fail closed). Split the command into shorter ones." >&2
  [ "$c" -eq 0 ] || [ "$c" -eq 2 ] || { echo "[bendit] $x could not finish (exit $c), so this call is refused (fail closed). Run /bendit:doctor." >&2; c=2; }
  exit "$c"
fi
if [ -n "$w" ]; then if printf '%s' "$i" | grep -q '"stop_hook_active"[[:space:]]*:[[:space:]]*true'; then echo "{\"systemMessage\": \"[bendit] $w, so whether this turn's code was verified is UNKNOWN: it is NOT verified. To fix: $a, and run /bendit:doctor.\"}"; exit 0; fi; echo "[bendit] $w, so the Stop gate cannot be trusted and this stop is refused. Tell the person: $a, and run /bendit:doctor." >&2; exit 2; fi
printf '%s' "$i" | b "$n" python3 -I -S -B "$R/scripts/$x" "$@"; c=$?; [ "$c" -eq 0 ] || [ "$c" -eq 2 ] && exit "$c"
if printf '%s' "$i" | grep -q '"stop_hook_active"[[:space:]]*:[[:space:]]*true'; then echo "{\"systemMessage\": \"[bendit] the Stop gate could not run (exit $c), so whether this turn's code was verified is UNKNOWN. Run /bendit:doctor.\"}"; exit 0; fi
echo "[bendit] the Stop gate could not run (exit $c), so whether this turn's code was verified is UNKNOWN; this stop is refused once (fail closed). Verify the change, and tell the person to run /bendit:doctor." >&2; exit 2
