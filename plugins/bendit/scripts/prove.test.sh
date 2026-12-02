#!/usr/bin/env bash
# prove.sh is the check /bendit:adopt reports from, so it is held to the rule it
# enforces: seen to fail. Each case below breaks one thing in a COPY of the
# plugin or in a scratch repo -- a guard that waves everything through, a guard
# that refuses under another kit's name, a Stop gate that never refuses, a hook
# nobody wrote a probe for, a red harness -- and prove.sh must exit non-zero
# and name it. The table it prints is the snapshot (prove.expected).
#
# It must also write NOTHING inside the repo it proves: the adopt session that
# improvised these checks left a pending marker in the project, behind a
# permission wall it could not clear. That is asserted on every file, .git
# included.
#
# The privacy, newer-bendit.json, ux-design-laws, broken-guard and usage
# cases are in prove-features.test.sh, split out unchanged so each file
# stays inside ci.sh's per-suite time limit; the setup is shared
# (prove.helpers.sh), each has its own snapshot.
#
#   bash prove.test.sh [--accept]
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
. "$SD/expect.sh"
expect_init "$SD/prove.expected"
. "$SD/prove.helpers.sh"

echo "A WORKING KIT, A GREEN REPO"
G="$T/good"; repo "$G" 'exit 0'
# Every path under the repo, .git included, with its size and mtime in ns.
snap() { python3 - "$1" <<'PY'
import os, sys
root = sys.argv[1]
for d, dirs, files in os.walk(root):
    for n in sorted(dirs + files):
        p = os.path.join(d, n); st = os.lstat(p)
        print(os.path.relpath(p, root), st.st_size, st.st_mtime_ns)
PY
}
# GIT_OPTIONAL_LOCKS=0: this test's own `git status` must not refresh .git/index
# either, or it would write the very file it is checking nobody wrote.
gst() { GIT_OPTIONAL_LOCKS=0 git -C "$1" status --porcelain --ignored; }
gst "$G" >/dev/null; before=$(gst "$G"; snap "$G"); touch "$T/marker"; sleep 1
expect_capture "green repo, working kit" bash "$SD/prove.sh" "$G"
chk "exit 0 when every check passed" "$EXPECT_CODE" "0"
has "  ...and says so" "passed" "$EXPECT_STDOUT"
newer=$(/usr/bin/find "$G" -newer "$T/marker" | head -3)
after=$(gst "$G"; snap "$G")
chk "NOTHING inside the repo changed (status, listing, sizes, mtimes)" "$([ "$before" = "$after" ] && echo same || echo changed)" same
chk "  ...and no file in it (.git included) is newer than the run's start" "$newer" ""
chk "prove.sh's temp dir is gone (trap cleanup)" "$(/bin/ls -A "$TMPDIR")" ""
# The guards must be fed from the plugin under test, not from the one on PATH.
has "every hook in hooks.json was probed: block-dangerous-bash" "block-dangerous-bash" "$EXPECT_STDOUT"
has "  ...warn-suppressed-stderr" "warn-suppressed-stderr" "$EXPECT_STDOUT"
has "  ...post-edit-review --pre" "post-edit-review --pre" "$EXPECT_STDOUT"

echo
echo "A RED HARNESS"
R="$T/red"; repo "$R" 'echo "2 tests failed" >&2; exit 1'
expect_capture "red harness" bash "$SD/prove.sh" "$R"
chk "a failing harness fails prove (exit 1)" "$EXPECT_CODE" "1"
has "  ...naming the harness's own output" "2 tests failed" "$EXPECT_STDOUT"

echo
echo "NO HARNESS"
N="$T/none"; repo "$N" ''
expect_capture "no harness" bash "$SD/prove.sh" "$N"
chk "no .claude/verify-harness is a failure, not a skip" "$EXPECT_CODE" "1"

echo
echo "A HARNESS THE PERSON HAS NOT APPROVED"
# The Stop gate refuses to run an unapproved harness, so adoption is not done
# until the person approves it -- in their own terminal, never via the agent.
U="$T/unapproved"; repo "$U" 'exit 0' unapproved
expect_capture "unapproved harness" bash "$SD/prove.sh" "$U"
chk "an unapproved harness fails prove (exit 1)" "$EXPECT_CODE" "1"
has "  ...on the approval row" "harness: approved by you for the Stop gate" "$EXPECT_STDOUT"
has "  ...giving the person the exact command" "--trust" "$EXPECT_STDOUT"
has "  ...and saying it is theirs to run" "YOUR OWN terminal" "$EXPECT_STDOUT"
approve "$U"
expect_capture "approved harness" bash "$SD/prove.sh" "$U"
chk "CONTROL: once approved, the same repo passes (exit 0)" "$EXPECT_CODE" "0"
printf 'exit 0 # edited\n' >> "$U/.claude/verify-harness"
expect_capture "harness changed after approval" bash "$SD/prove.sh" "$U"
chk "a harness changed after approval fails again (exit 1)" "$EXPECT_CODE" "1"
has "  ...saying it changed" "changed since you approved it" "$EXPECT_STDOUT"

echo
echo "PER-PROJECT FEATURES"
expect_capture "no bendit.json" bash "$SD/prove.sh" "$G"
chk "no bendit.json: exit 0 (UNUSED is not a failure)" "$EXPECT_CODE" "0"
chk "  ...five features read UNUSED" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -c '^feature: .*| UNUSED ')" "5"
has "  ...saying why" "UNUSED  not set up by /bendit:adopt yet" "$EXPECT_STDOUT"
has "  ...and the summary counts them" "checks passed (5 unused)" "$EXPECT_STDOUT"
has "  ...readable row passes" "features: .claude/bendit.json readable" "$EXPECT_STDOUT"

BENDIT_JSON='{"version":1,"features":{"browser-driver":{"on":false,"why":"you declined Chrome"}}}'
F1="$T/feat-off"; repo "$F1" 'exit 0'
expect_capture "feature declined" bash "$SD/prove.sh" "$F1"
chk "a declined feature is UNUSED with its reason, exit 0" "$EXPECT_CODE" "0"
has "  ...the reason is shown" "UNUSED  you declined Chrome" "$EXPECT_STDOUT"

BENDIT_JSON='{"version":1,"features":{"browser-driver":{"on":true,"why":"Chrome"}}}'
F2="$T/feat-browser"; repo "$F2" 'exit 0'
K0="$T/kit-nocheck"; kitcopy "$K0"
sed -i.bak "/^    'browser-driver': _check_browser_driver,\$/d" "$K0/scripts/prove.sh"
chk "  (the copy really lost its browser-driver check)" "$(grep -c "'browser-driver': _check_browser_driver" "$K0/scripts/prove.sh")" "0"
expect_capture "browser-driver on, no registered check" bash "$K0/scripts/prove.sh" "$F2"
chk "an ON feature with no registered check fails prove" "$EXPECT_CODE" "1"
has "  ...naming it" "no check for browser-driver" "$EXPECT_STDOUT"
# browser-driver: ON means Playwright is installed (drive-setup.sh --check) AND
# the driver passes its own selftest page. Both are stand-ins in a kit copy
# here, so this pins what the check runs and reads; drive.test.sh drives the
# real browser.
K6="$T/kit-noplaywright"; kitcopy "$K6"
printf '#!/usr/bin/env bash\necho "drive-setup: Playwright is not installed"\nexit 1\n' > "$K6/scripts/drive-setup.sh"
expect_capture "browser-driver on, Playwright not installed" bash "$K6/scripts/prove.sh" "$F2"
chk "browser-driver on with no Playwright fails prove (exit 1)" "$EXPECT_CODE" "1"
has "  ...giving the command that installs it" "drive-setup.sh" "$(printf '%s\n' "$EXPECT_STDOUT" | sed -n '/^failures:/,$p')"
# fakedrive <kit> <exit code>: a drive.mjs that checks it was handed the selftest,
# writes into its --out like the real one, and exits as told.
fakedrive() {
  printf '#!/usr/bin/env bash\nexit 0\n' > "$1/scripts/drive-setup.sh"
  cat > "$1/lib/drive/drive.mjs" <<EOF
import { mkdirSync, writeFileSync } from 'node:fs';
const a = process.argv.slice(2), v = (n) => a[a.indexOf(n) + 1];
const ok = a[0].endsWith('/lib/drive/selftest/pass.json') && String(v('--base')).startsWith('file://') && a.includes('--out');
mkdirSync(v('--out'), { recursive: true }); writeFileSync(v('--out') + '/verdict.md', 'x');
console.log(!ok ? 'VERDICT: NOT VERIFIED -- unexpected args ' + a.join(' ')
  : $2 === 0 ? 'VERDICT: VERIFIED' : 'FAIL  5  expectText  — "Saved"\nVERDICT: NOT VERIFIED');
process.exit(ok ? $2 : 3);
EOF
}
K7="$T/kit-drivefails"; kitcopy "$K7"; fakedrive "$K7" 1
expect_capture "browser-driver on, selftest fails" bash "$K7/scripts/prove.sh" "$F2"
chk "a driver that fails its selftest fails prove (exit 1)" "$EXPECT_CODE" "1"
has "  ...saying the selftest failed" "selftest" "$(printf '%s\n' "$EXPECT_STDOUT" | sed -n '/^failures:/,$p')"
K8="$T/kit-drivepasses"; kitcopy "$K8"; fakedrive "$K8" 0
gst "$F2" >/dev/null; before=$(gst "$F2"; snap "$F2")
expect_capture "browser-driver on, selftest passes" bash "$K8/scripts/prove.sh" "$F2"
chk "browser-driver: installed and the selftest passes -> prove passes" "$EXPECT_CODE" "0"
chk "  ...its row says PASS" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^feature: browser-driver +\| PASS ')" "1"
chk "  ...and the selftest's evidence went nowhere near the repo" "$([ "$before" = "$(gst "$F2"; snap "$F2")" ] && echo same || echo changed)" same
chk "  ...nor stayed in the temp dir" "$(/bin/ls -A "$TMPDIR")" ""

BENDIT_JSON='{"version":1,"features":{"ls-guard":{"on":true,"why":"ls is a formatter"}}}'
F2b="$T/feat-ls"; repo "$F2b" 'exit 0'
expect_capture "ls-guard on" bash "$SD/prove.sh" "$F2b"
chk "ls-guard on: the check runs the hook and prove passes" "$EXPECT_CODE" "0"
chk "  ...its row says PASS" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^feature: ls-guard +\| PASS ')" "1"

echo
echo "PROVE'S OWN PROBES ARE NOT REFUSALS"
# Inside Claude Code, CLAUDE_PROJECT_DIR names the project being proved, and
# every probe's refusal used to land in ITS fires.jsonl: /bendit:guard-report
# then showed bendit's self-test as the project's refusals. This project has a
# .claude/ (bendit.json), so a guard that logs would write there.
FL="$F2b/.claude/.bendit-state/fires.jsonl"
CLAUDE_PROJECT_DIR="$F2b" bash "$SD/prove.sh" "$F2b" >"$T/pl.out" 2>&1
chk "prove.sh run as a session runs it: still exit 0" "$?" "0"
chk "  ...and the project's refusal log has no line from it" \
    "$(if [ -f "$FL" ]; then wc -l <"$FL" | tr -d ' '; else echo 0; fi)" "0"
chk "  ...so guard-report says nothing was refused" \
    "$(python3 "$SD/guard-report.py" --root "$F2b" | head -1 | cut -c1-27)" "no refusals recorded yet (n"

# primary-checkout-guard: PASS means the guard, run as hooks.json runs it, refused
# an edit in a scratch primary checkout on THIS repo's integration branch, and
# allowed the same edit from a linked worktree. No branch resolvable: not PASS.
BENDIT_JSON='{"version":1,"features":{"primary-checkout-guard":{"on":true,"why":"chosen in --detailed"}}}'
F2d="$T/feat-pcg"; repo "$F2d" 'exit 0'
git -C "$F2d" update-ref refs/remotes/origin/trunk HEAD
git -C "$F2d" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
expect_capture "primary-checkout-guard on (origin/HEAD)" bash "$SD/prove.sh" "$F2d"
chk "primary-checkout-guard on, origin/HEAD set: prove passes" "$EXPECT_CODE" "0"
chk "  ...its row says PASS" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^feature: primary-checkout-guard +\| PASS ')" "1"
git -C "$F2d" symbolic-ref --delete refs/remotes/origin/HEAD
expect_capture "primary-checkout-guard on, no integration branch" bash "$SD/prove.sh" "$F2d"
chk "on, but no integration branch resolves: prove fails (exit 1)" "$EXPECT_CODE" "1"
chk "  ...its row says FAIL, not PASS" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^feature: primary-checkout-guard +\| FAIL ')" "1"
has "  ...saying why" "no integration branch" "$(printf '%s\n' "$EXPECT_STDOUT" | sed -n '/^failures:/,$p')"
python3 "$SD/features.py" integration-branch "$F2d" release >/dev/null
expect_capture "primary-checkout-guard on (integrationBranch)" bash "$SD/prove.sh" "$F2d"
chk "on, integrationBranch recorded: prove passes" "$EXPECT_CODE" "0"
chk "  ...its row says PASS" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^feature: primary-checkout-guard +\| PASS ')" "1"
BENDIT_JSON='{"version":1,"features":{"primary-checkout-guard":{"on":false,"why":"you said no"}}}'
F2e="$T/feat-pcg-off"; repo "$F2e" 'exit 0'
expect_capture "primary-checkout-guard off" bash "$SD/prove.sh" "$F2e"
chk "off: its row says UNUSED" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^feature: primary-checkout-guard +\| UNUSED ')" "1"

BENDIT_JSON='{"version":1,"features":{"session-brief":{"on":true,"why":"git project","brief":{"local_ports":[]}}}}'
F2c="$T/feat-brief"; repo "$F2c" 'exit 0'
git -C "$F2c" checkout -q -b brief-branch   # not the init default: that differs per machine
expect_capture "session-brief on" bash "$SD/prove.sh" "$F2c"
chk "session-brief on: the brief runs on the repo and prove passes" "$EXPECT_CODE" "0"
chk "  ...its row says PASS" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^feature: session-brief +\| PASS ')" "1"
# A brief that prints valid JSON but does not name the branch must FAIL the
# row: the check reads the context, not just the exit code. (It stays silent
# for --hook, so only the feature row can catch it.)
K5="$T/kit-blindbrief"; kitcopy "$K5"
printf 'import sys, json\nif "--cwd" in sys.argv: print(json.dumps({"context": "nothing", "toast": ""}))\n' > "$K5/scripts/session-brief.py"
expect_capture "session-brief that names no branch" bash "$K5/scripts/prove.sh" "$F2c"
chk "a brief that does not name the branch fails prove (exit 1)" "$EXPECT_CODE" "1"
has "  ...saying what is missing" "the brief does not name the checked-out branch" "$EXPECT_STDOUT"

expect_verify || fail=$((fail+1))
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
