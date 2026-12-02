#!/usr/bin/env bash
# .github/workflows/install-smoke.sh: after a release, install bendit from the
# tag the way a person does, then run its doctor and require READY or
# DEGRADED. The workflow runs it on clean GitHub runners against the published
# tag; this suite runs THE SAME SCRIPT offline, against a temp clone of this
# repo (the installer's own BENDIT_SOURCE/BENDIT_REF settings) and a file://
# installer URL. `claude` is a fake on PATH that only answers --version: the
# real CLI is never run here.
#
#   bash install-smoke.test.sh
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SD/../../.." && pwd)"
SMOKE="$ROOT/.github/workflows/install-smoke.sh"
pass=0; fail=0
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT

ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail+1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], wanted [$3]"; fi; }
has() { case "$2" in *"$3"*) ok "$1";; *) bad "$1" "no [$3] in: ${2:0:1500}";; esac; }

VERSION="$(sed -n 's/^BENDIT_VERSION="\(.*\)"$/\1/p' "$ROOT/install.sh")"
[ -n "$VERSION" ] || bad "install.sh names its version" "no BENDIT_VERSION line"

# A clean machine: its own HOME and caches, and a fake claude that logs its calls.
mkdir -p "$T/home" "$T/bin"
cat > "$T/bin/claude" <<SH
#!/bin/sh
echo "\$*" >> "$T/claude-calls"
[ "\$1" = "--version" ] && { echo "2.1.328 (Claude Code)"; exit 0; }
exit 1
SH
chmod +x "$T/bin/claude"
# The source: a clone of this repo's committed HEAD, with a branch the installer
# can fetch by name (a CI checkout is a detached HEAD).
git clone -q --no-local "$ROOT" "$T/src" 2>/dev/null
git -C "$T/src" branch -f smoke-ref HEAD >/dev/null
smoke() {  # smoke <route> [VAR=value ...] -- the script, as the workflow runs it
  local route="$1"; shift
  OUT="$(cd "$T" && env -i PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin:$(dirname "$(command -v python3)"):$(dirname "$(command -v git)")" \
    HOME="$T/home" TMPDIR="$T" TAG="v$VERSION" SMOKE_DIR="$T/run-$route" \
    BENDIT_SMOKE_INSTALLER_URL="file://$ROOT/install.sh" \
    BENDIT_SOURCE="$T/src" BENDIT_REF=smoke-ref BENDIT_TTY="$T/no-tty" "$@" bash "$SMOKE" "$route" </dev/null 2>&1)"; CODE=$?
}
# under_pty <seconds> <command...> -- run it with a pseudo-terminal as its
# controlling terminal (as from a person's terminal), killed whole after
# <seconds>: a case that waits on a question can never hang the suite.
cat > "$T/under_pty.py" <<'PY'
import os, pty, select, signal, sys, time
limit, argv = float(sys.argv[1]), sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(argv[0], argv)
out, end, timed = b'', time.time() + limit, False
while True:
    left = end - time.time()
    if left <= 0:
        timed = True
        break
    r, _, _ = select.select([fd], [], [], min(left, 1.0))
    if r:
        try:
            d = os.read(fd, 65536)
        except OSError:
            break
        if not d:
            break
        out += d
if timed:
    try:
        os.killpg(pid, signal.SIGKILL)
    except OSError:
        pass
_, st = os.waitpid(pid, 0)
sys.stdout.write(out.decode('utf-8', 'replace'))
if timed:
    print('\nPTY-TIMEOUT')
    sys.exit(124)
sys.exit(os.WEXITSTATUS(st) if os.WIFEXITED(st) else 128 + os.WTERMSIG(st))
PY

echo "USAGE: A TAG IT CAN TRUST, A ROUTE IT KNOWS"
smoke curl TAG='v1.2.3; touch pwned'
chk "a tag that is not vX.Y.Z: exit 2" "$CODE" 2
chk "  and nothing ran" "$([ -e "$T/pwned" ] || [ -e "$T/run-curl" ] && echo ran || echo none)" none
smoke nosuch
chk "an unknown route: exit 2" "$CODE" 2
smoke curl TAG=
chk "no TAG: exit 2" "$CODE" 2

echo; echo "THE CURL ROUTE, OFFLINE: INSTALL FROM THE TAG, THEN THE DOCTOR"
smoke curl
chk "curl route: exit 0" "$CODE" 0
has "  the installer had no terminal, so it printed the claude command" "$OUT" "There is no terminal to open Claude on"
has "  the fetched copy is the tag's version" "$OUT" "bendit $VERSION"
has "  the doctor ran and said READY or DEGRADED" "$OUT" "install-smoke: curl: READY"
chk "  the fetched plugin is under the route's own cache" \
  "$([ -f "$T/run-curl/cache/v$VERSION/plugins/bendit/.claude-plugin/plugin.json" ] && echo yes || echo no)" yes
chk "  claude was only ever asked --version" "$(sort -u "$T/claude-calls")" "--version"
chk "  nothing was written to the fake HOME's bendit config" "$([ -e "$T/home/.config/bendit" ] && echo written || echo none)" none

echo; echo "IT CAN FAIL: A RELEASE WHOSE GUARD CANNOT START IS BLOCKED"
B="$T/broken"; git clone -q --no-local "$T/src" "$B" 2>/dev/null
printf 'this is not python (\n' > "$B/plugins/bendit/scripts/block-ls-parsing.py"
git -C "$B" -c user.email=t@example.com -c user.name=t commit -qam 'break a guard'
git -C "$B" branch -f smoke-ref HEAD >/dev/null
smoke curl BENDIT_SOURCE="$B" SMOKE_DIR="$T/run-broken"
chk "a guard that cannot start: exit 1" "$CODE" 1
has "  says BLOCKED" "$OUT" "install-smoke: curl: BLOCKED"
has "  and names the guard" "$OUT" "block-ls-parsing"

echo; echo "IT CAN FAIL: THE WRONG VERSION"
smoke curl TAG=v9.9.9 SMOKE_DIR="$T/run-wrong"
chk "a tag the installer is not: exit 1" "$CODE" 1
has "  says which version it got" "$OUT" "is not v9.9.9"

echo; echo "IT CAN FAIL: NO INSTALLER AT THE URL"
smoke curl BENDIT_SMOKE_INSTALLER_URL="file://$T/no-such-install.sh" SMOKE_DIR="$T/run-nourl"
chk "an installer that cannot be downloaded: exit 1" "$CODE" 1

echo; echo "THE NPM ROUTE (npx), OFFLINE: THE NPM PACKAGE FOLDER IN PLACE OF THE REGISTRY"
if command -v npx >/dev/null 2>&1; then
  NODE_DIR="$(dirname "$(command -v npx)")"
  smoke npm PATH="$T/bin:/usr/bin:/bin:$NODE_DIR:$(dirname "$(command -v python3)"):$(dirname "$(command -v git)")" \
    BENDIT_SMOKE_NPM_SPEC="$ROOT/packages/npm" npm_config_cache="$T/npm-cache" npm_config_offline=true
  chk "npm route: exit 0" "$CODE" 0
  has "  the doctor ran" "$OUT" "install-smoke: npm: READY"
else
  echo "  skip  npm route: npx is not on this machine (not measured here; the workflow runs it)"
fi

echo; echo "FROM A TERMINAL: THE SCRIPT ITSELF KEEPS THE INSTALLER OFF IT (pty, hard time limit)"
# The cases above give the installer no terminal by setting it. A person runs
# this from a terminal, where `</dev/null` and `env -i` keep the controlling
# tty: the installer then asked its y/N question there and exec'd claude. So
# here the script runs under a real pty with NO terminal setting of ours.
if [ -z "${INSTALL_SMOKE_NESTED:-}" ]; then
  : > "$T/claude-calls"
  OUT="$(cd "$T" && python3 "$T/under_pty.py" 120 env -i PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin:$(dirname "$(command -v python3)"):$(dirname "$(command -v git)")" \
    HOME="$T/home" TMPDIR="$T" TAG="v$VERSION" SMOKE_DIR="$T/run-pty" \
    BENDIT_SMOKE_INSTALLER_URL="file://$ROOT/install.sh" BENDIT_SOURCE="$T/src" BENDIT_REF=smoke-ref \
    bash "$SMOKE" curl 2>&1)"; CODE=$?
  chk "under a pty: the curl route still exits 0 (not 124: it never waited on a question)" "$CODE" 0
  # The installer's output goes to the smoke's log (shown only once it returns),
  # so the question is looked for there as well as on the terminal.
  case "$OUT$(cat "$T/run-pty/install.log" 2>/dev/null)" in
    *"[y/N]"*) bad "  no question was asked" "a [y/N] prompt appeared";;
    *) ok "  no question was asked";; esac
  has "  the installer took its no-terminal path" "$OUT" "There is no terminal to open Claude on"
  chk "  claude was only ever asked --version (never exec'd with /bendit:adopt)" "$(sort -u "$T/claude-calls")" "--version"
  # The whole suite, from a terminal, as a person running ci.sh would.
  OUT="$(python3 "$T/under_pty.py" 200 env INSTALL_SMOKE_NESTED=1 bash "$0" 2>&1)"; CODE=$?
  chk "the whole suite under a pty: exit 0, within its time limit" "$CODE" 0
  has "  every case passed there" "$OUT" " 0 failed"
fi

echo; echo "THE WORKFLOW: TRIGGERS, NO SECRETS, NOTHING PUBLISHED, EVERY ROUTE"
WF="$ROOT/.github/workflows/install-smoke.yml"
W="$(cat "$WF" 2>/dev/null)"
has "runs when a release is published" "$W" "types: [published]"
has "or by hand with a tag" "$W" "workflow_dispatch:"
case "$W" in *secrets.*) bad "uses no secret" "secrets. found";; *) ok "uses no secret";; esac
case "$W" in *"npm publish"*|*"twine"*|*"gh release"*|*"contents: write"*) bad "publishes nothing" "a publish step or write permission";; *) ok "publishes nothing, and asks for no write permission";; esac
has "runs the same script this suite runs" "$W" "bash smoke-src/.github/workflows/install-smoke.sh"
has "on macOS" "$W" "macos-latest"
has "and on Linux" "$W" "ubuntu-latest"
has "the release route: install-smoke.sh curl" "$W" "install-smoke.sh curl"
has "the package routes: route: [npm, pypi]" "$W" "route: [npm, pypi]"
has "requires READY or DEGRADED (the script's own verdict)" "$(cat "$SMOKE" 2>/dev/null)" "READY|DEGRADED"

echo; echo "install-smoke.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
