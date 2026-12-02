#!/usr/bin/env bash
# The post-release install smoke. Install bendit from a published tag the way a
# person does, on a clean machine, then run its doctor and require READY or
# DEGRADED. install-smoke.yml runs this on clean macOS and Linux runners;
# plugins/bendit/scripts/install-smoke.test.sh runs the same file offline.
#
#   TAG=vX.Y.Z bash .github/workflows/install-smoke.sh <route>
#
# Routes (the documented ones that need no credentials):
#   curl   curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/<tag>/install.sh | bash
#   npm    npx --yes bendit@X.Y.Z                  (the npm wrapper around install.sh)
#   pypi   pipx run --spec bendit==X.Y.Z bendit    (the PyPI wrapper around install.sh)
# Not run, and why:
#   brew   the tap formula is pushed by hand after the release is published
#          (CONTRIBUTING.md), so at publish time it may still name the last
#          release; it installs the same install.sh the curl route runs.
#   `claude plugin marketplace add` + `claude plugin install`: it installs
#          the repository's default branch, not the tag, so it cannot smoke a
#          tag.
#
# Every route gets a new, empty project folder and its own BENDIT_CACHE, so
# nothing is reused, stdin from /dev/null, and the installer's terminal set to
# a path that does not exist (so a controlling terminal, when this runs from
# one, is never used). With no terminal the installer
# fetches bendit at the tag, prints the `claude --plugin-dir ...` command
# instead of starting Claude, and exits 0. The checks:
#   1. the installer exits 0 and printed "There is no terminal to open Claude on";
#   2. the plugin it fetched is at <cache>/v<X.Y.Z>/plugins/bendit, and its
#      plugin.json says X.Y.Z;
#   3. its doctor, `selfcheck.py --json`, says READY or DEGRADED (exit 0 or 3).
#      BLOCKED, or anything it cannot parse, fails, and every failing row is
#      printed.
# It needs no secret and publishes nothing. It writes only under SMOKE_DIR
# (default: a new temp folder) and whatever the route's own package manager
# caches.
#
# Exit 0: READY or DEGRADED. 1: a check failed. 2: usage (a bad TAG or route).
#
# Settings for a dry run with no network (the suite uses them):
#   BENDIT_SMOKE_INSTALLER_URL  where the curl route downloads install.sh from
#   BENDIT_SMOKE_NPM_SPEC       what the npm route's npx runs (default bendit@X.Y.Z)
#   BENDIT_SMOKE_PYPI_SPEC      what the pypi route's pipx runs (default bendit==X.Y.Z)
#   BENDIT_SOURCE, BENDIT_REF   the installer's own: where it fetches bendit from
set -uo pipefail

usage() { printf 'install-smoke: %s\nusage: TAG=vX.Y.Z bash install-smoke.sh curl|npm|pypi\n' "$1" >&2; exit 2; }
fail() { printf 'install-smoke: %s: FAILED: %s\n' "$ROUTE" "$*" >&2; exit 1; }

ROUTE="${1:-}"
case "$ROUTE" in curl|npm|pypi) ;; *) usage "unknown route '${ROUTE}'" ;; esac
TAG="${TAG:-}"
# The tag reaches a URL and a package spec: only vX.Y.Z or vX.Y.Z-rc.N.
printf '%s' "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$' || usage "TAG must be vX.Y.Z or vX.Y.Z-rc.N, not '${TAG}'"
VERSION="${TAG#v}"
command -v python3 >/dev/null 2>&1 || fail "python3 is not on PATH"

SMOKE_DIR="${SMOKE_DIR:-$(mktemp -d)}"
PROJECT="$SMOKE_DIR/project"
export BENDIT_CACHE="$SMOKE_DIR/cache"
# NO TERMINAL, EVEN FROM ONE. `</dev/null` and `env -i` keep the controlling
# terminal, and the installer opens ${BENDIT_TTY:-/dev/tty} to ask its
# questions and then `exec claude ... /bendit:adopt`. Run from a person's
# terminal, that asked the bendit-flow question and started their real claude.
# A path that does not exist is the installer's own "no terminal".
export BENDIT_TTY="$SMOKE_DIR/no-tty"
[ ! -e "$BENDIT_TTY" ] || fail "$BENDIT_TTY exists; it must not"
mkdir -p "$PROJECT" "$BENDIT_CACHE" || fail "cannot create $SMOKE_DIR"
git -C "$PROJECT" init -q || fail "git init failed in $PROJECT"
LOG="$SMOKE_DIR/install.log"

echo "install-smoke: $ROUTE: installing bendit $TAG into a new project ($PROJECT)"
rc=0
case "$ROUTE" in
  curl)
    url="${BENDIT_SMOKE_INSTALLER_URL:-https://raw.githubusercontent.com/VedangP57/bendit/$TAG/install.sh}"
    script="$SMOKE_DIR/install.sh"
    curl -fsSL "$url" -o "$script" || fail "could not download $url"
    (cd "$PROJECT" && bash "$script" </dev/null) >"$LOG" 2>&1 || rc=$?
    ;;
  npm)
    command -v npx >/dev/null 2>&1 || fail "npx is not on PATH"
    spec="${BENDIT_SMOKE_NPM_SPEC:-bendit@$VERSION}"
    (cd "$PROJECT" && npx --yes "$spec" </dev/null) >"$LOG" 2>&1 || rc=$?
    ;;
  pypi)
    command -v pipx >/dev/null 2>&1 || fail "pipx is not on PATH (this runner image lacks it)"
    spec="${BENDIT_SMOKE_PYPI_SPEC:-bendit==$VERSION}"
    (cd "$PROJECT" && pipx run --no-cache --spec "$spec" bendit </dev/null) >"$LOG" 2>&1 || rc=$?
    ;;
esac
cat "$LOG"
[ "$rc" -eq 0 ] || fail "the installer exited $rc"
grep -qF 'There is no terminal to open Claude on' "$LOG" \
  || fail "the installer did not end with the no-terminal hand-over line"

PLUGIN="$BENDIT_CACHE/v$VERSION/plugins/bendit"
[ -f "$PLUGIN/.claude-plugin/plugin.json" ] \
  || fail "no plugin at $PLUGIN; the installer fetched: $(ls "$BENDIT_CACHE" 2>&1 | tr '\n' ' '), which is not v$VERSION"
got="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$PLUGIN/.claude-plugin/plugin.json" 2>&1)" \
  || fail "cannot read $PLUGIN/.claude-plugin/plugin.json: $got"
[ "$got" = "$VERSION" ] || fail "the fetched plugin is bendit $got, which is not $TAG"
echo "install-smoke: $ROUTE: fetched bendit $got at $PLUGIN"

# The doctor: the self-check every hook's probe goes through.
JSON="$SMOKE_DIR/selfcheck.json"
drc=0
(cd "$PROJECT" && python3 "$PLUGIN/scripts/selfcheck.py" --json) >"$JSON" 2>"$SMOKE_DIR/selfcheck.err" || drc=$?
verdict="$(python3 - "$JSON" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    word = d['verdict']
except Exception as e:
    print(f'UNREADABLE ({type(e).__name__})')
    sys.exit(0)
print(word)
for h in d.get('hooks', []):
    if h.get('result') not in ('ok', 'OK'):
        print(f"  {h.get('hook')} ({h.get('tier')}): {h.get('result')}: {h.get('error')}; fix: {h.get('fix')}")
PY
)"
word="$(printf '%s\n' "$verdict" | head -n 1)"
printf '%s\n' "$verdict" | sed -n '2,$p'
case "$word" in
  READY|DEGRADED)
    case "$word:$drc" in READY:0|DEGRADED:3) ;; *) fail "the doctor said $word but exited $drc" ;; esac
    echo "install-smoke: $ROUTE: $word (bendit $VERSION, $PLUGIN)"
    exit 0 ;;
  *)
    cat "$SMOKE_DIR/selfcheck.err" >&2
    echo "install-smoke: $ROUTE: $word (doctor exit $drc); READY or DEGRADED is required" >&2
    exit 1 ;;
esac
