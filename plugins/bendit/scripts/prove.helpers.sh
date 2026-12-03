# Setup for prove.test.sh and prove-features.test.sh (sourced; not a suite).
# Each suite sets SD, sources expect.sh, calls expect_init on its own snapshot,
# then sources this: the scratch dir, chk/has, the scrubs, repo/approve/kitcopy.
# Needs: SD, and expect.sh loaded with expect_init already called.
KIT="$(cd "$SD/.." && pwd)"
T=$(mktemp -d); T=$(cd "$T" && pwd -P); pass=0; fail=0
trap 'rm -rf "$T"' EXIT
export GIT_CEILING_DIRECTORIES="$T"
# A FAIL also prints the failures: block of the last prove.sh run, if it has one:
# an exit code alone does not say which row failed (v0.6.0's macOS run: exit 1
# on a case whose privacy row passed, with nothing to show which row did not).
chk() { if [ "$2" = "$3" ]; then printf '  ok    %s\n' "$1"; pass=$((pass+1));
        else printf '  FAIL  %s (got [%s], wanted [%s])\n' "$1" "$2" "$3"; fail=$((fail+1))
          printf '%s\n' "${EXPECT_STDOUT:-}" | sed -n '/^failures:/,$s/^/        /p' | head -20; fi; }
has() { case "$3" in *"$2"*) chk "$1" y y;; *) chk "$1 (missing '$2' in: $3)" n y;; esac; }

expect_scrub_dir "$T" '<tmp>'
expect_scrub "$KIT" '<kit>'
# The running version changes every release; the snapshot must not.
expect_scrub "$(python3 "$SD/features.py" version)" '<running>'

# repo <dir> <harness-body or ""> [unapproved] -- a committed scratch project.
# BENDIT_JSON, if set, is the body of its .claude/bendit.json.
repo() {
  mkdir -p "$1"; git -C "$1" init -q
  printf 'x = 1\n' > "$1/app.py"; printf '# rules\n' > "$1/AGENTS.md"
  if [ -n "$2" ]; then mkdir -p "$1/.claude"; printf '# what verifies this repo\n%s\n' "$2" > "$1/.claude/verify-harness"; fi
  if [ -n "${BENDIT_JSON:-}" ]; then mkdir -p "$1/.claude"; printf '%s\n' "$BENDIT_JSON" > "$1/.claude/bendit.json"; fi
  git -C "$1" add -A && git -C "$1" -c user.email=t@example.com -c user.name=t commit -qm init
  # A test repo's harness is approved, in a THROWAWAY approval list (below), so
  # each case tests what it names. "unapproved" opts out to test that row.
  [ -n "$2" ] && [ "${3:-}" != unapproved ] && approve "$1"
  return 0
}
# The person's approval list, redirected so no test reads or writes the real one.
export BENDIT_CONFIG_DIR="$T/trust"
approve() { python3 - "$KIT/scripts/require-verification.py" "$1" <<'PY'
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("rv", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.trust_add(pathlib.Path(sys.argv[2]))
PY
}
# kitcopy <dir> -- a copy of this plugin to break one thing in
kitcopy() { mkdir -p "$1"; cp -R "$KIT/." "$1/"; rm -rf "$1/scripts/__pycache__"; }
# A tmp dir of prove.sh's own, so "it cleaned up" is checkable.
export TMPDIR="$T/tmpd"; mkdir -p "$TMPDIR"
