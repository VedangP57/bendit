#!/usr/bin/env bash
# prove.sh, continued from prove.test.sh (split out unchanged so each file
# stays inside ci.sh's per-suite time limit): the privacy row, a
# bendit.json from a newer bendit, ux-design-laws, a broken guard, usage.
# Same setup (prove.helpers.sh), its own snapshot (prove-features.expected).
#
#   bash prove-features.test.sh [--accept]
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
. "$SD/expect.sh"
expect_init "$SD/prove-features.expected"
. "$SD/prove.helpers.sh"
# bendit.json is committed free text (each why, the brief config), so the
# privacy row scans it. The home path is assembled at run time so this file
# itself carries none, and the feature is ON so prove.sh never echoes the why
# (an UNUSED row prints it) into the committed snapshot.
U="/Us""ers"
BENDIT_JSON="{\"version\":1,\"features\":{\"ls-guard\":{\"on\":true,\"why\":\"seen in $U/alice/proj\"}}}"
FP="$T/feat-private"; repo "$FP" 'exit 0'
expect_capture "home path in a bendit.json why" bash "$SD/prove.sh" "$FP"
chk "a home path in .claude/bendit.json fails prove (exit 1)" "$EXPECT_CODE" "1"
chk "  ...on the privacy row" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^privacy: .*\| FAIL ')" "1"
has "  ...naming the file" ".claude/bendit.json" "$(printf '%s\n' "$EXPECT_STDOUT" | sed -n '/^failures:/,$p')"

# Privacy FAILS only for files bendit writes; another tool's skills are notices.
unset BENDIT_JSON   # the case above left a home path in it; these repos must start clean
# plantskill <repo> <skill-dir> -- a committed skill file carrying a home path.
plantskill() {
  mkdir -p "$1/.claude/skills/$2"; printf 'see %s/bob/x\n' "$U" > "$1/.claude/skills/$2/SKILL.md"
  git -C "$1" add -A && git -C "$1" -c user.email=t@example.com -c user.name=t commit -qm skill
}
PO="$T/priv-other"; repo "$PO" 'exit 0'; plantskill "$PO" other-tool
expect_capture "finding only in another tool's skill" bash "$SD/prove.sh" "$PO"
chk "another tool's skill finding does not fail prove (exit 0)" "$EXPECT_CODE" "0"
chk "  ...privacy row PASSes" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^privacy: .*\| PASS ')" "1"
has "  ...with a notices block" "notices (not failures):" "$EXPECT_STDOUT"
has "  ...naming the file and line" ".claude/skills/other-tool/SKILL.md:1:" "$(printf '%s\n' "$EXPECT_STDOUT" | sed -n '/^notices/,$p')"
PA="$T/priv-agents"; repo "$PA" 'exit 0'; printf 'see %s/bob/x\n' "$U" >> "$PA/AGENTS.md"
git -C "$PA" add -A && git -C "$PA" -c user.email=t@example.com -c user.name=t commit -qm leak
expect_capture "finding in AGENTS.md" bash "$SD/prove.sh" "$PA"
chk "a finding in AGENTS.md fails prove (exit 1)" "$EXPECT_CODE" "1"
chk "  ...on the privacy row" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^privacy: .*\| FAIL ')" "1"
PV="$T/priv-verify"; repo "$PV" 'exit 0'; plantskill "$PV" verify-x
expect_capture "finding in the generated verify-x skill" bash "$SD/prove.sh" "$PV"
chk "a finding in .claude/skills/verify-x fails prove (exit 1)" "$EXPECT_CODE" "1"
chk "  ...on the privacy row" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^privacy: .*\| FAIL ')" "1"

# A file from a newer bendit: its feature written OFF is read past with a note;
# one written ON fails the readable row (a chosen guard must never silently not run).
BENDIT_JSON='{"version":1,"features":{"ls-guard":{"on":false,"why":"plain ls"},"teleport-guard":{"on":false,"why":"later"}}}'
FN="$T/feat-newer"; repo "$FN" 'exit 0'
expect_capture "bendit.json from a newer bendit, unknown feature off" bash "$SD/prove.sh" "$FN"
chk "an unknown feature that is off: prove exits 0" "$EXPECT_CODE" "0"
chk "  ...the readable row PASSES" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -cE '^features: \.claude/bendit\.json readable +\| PASS ')" "1"
has "  ...with a note naming the feature" "note: ignored feature teleport-guard" "$EXPECT_STDOUT"
BENDIT_JSON='{"version":1,"features":{"teleport-guard":{"on":true,"why":"chosen"}}}'
FO="$T/feat-newer-on"; repo "$FO" 'exit 0'
expect_capture "bendit.json from a newer bendit, unknown feature ON" bash "$SD/prove.sh" "$FO"
chk "an unknown feature that is ON: prove fails" "$EXPECT_CODE" "1"
has "  ...giving the update command" "claude plugin update bendit@bendit --scope project" "$EXPECT_STDOUT"
has "  ...and saying not to edit or delete the file (review I1)" "Do not edit or delete .claude/bendit.json to get past this" "$EXPECT_STDOUT"

BENDIT_JSON='{"version":1,'
F3="$T/feat-bad"; repo "$F3" 'exit 0'
expect_capture "malformed bendit.json" bash "$SD/prove.sh" "$F3"
chk "a malformed bendit.json fails prove" "$EXPECT_CODE" "1"
has "  ...on the readable row" "features: .claude/bendit.json readable" "$EXPECT_STDOUT"

# ux-design-laws: ON means the add-on is installed for THIS project. The check
# asks `claude plugin list --json`; here `claude` is a stub on PATH that prints
# fixture JSON (the real fields: id, scope, enabled, projectPath).
BENDIT_JSON='{"version":1,"features":{"ux-design-laws":{"on":true,"why":"a web app"}}}'
UX="$T/feat-ux"; repo "$UX" 'exit 0'; UXREAL=$(cd "$UX" && pwd -P)
unset BENDIT_JSON
STUB="$T/stub"; mkdir -p "$STUB"
# stub <json-file | ERROR> -- a `claude` that prints the file, or fails.
stub() {
  if [ "$1" = ERROR ]; then printf '#!/bin/sh\necho "boom: not logged in" >&2\nexit 1\n' > "$STUB/claude"
  else # Like the real CLI, the answer depends on the cwd: from anywhere but the
  # project root it lists nothing, so a check run from elsewhere cannot pass.
  printf '#!/bin/sh\n[ "$(pwd -P)" = "%s" ] || { echo "[]"; exit 0; }\ncat "%s"\n' "$UXREAL" "$1" > "$STUB/claude"; fi
  chmod +x "$STUB/claude"
}
with_stub() { PATH="$STUB:$PATH" expect_capture "$@"; }
# Every fixture carries both fields, as the real CLI emits them: `enabled` is
# true for any installed entry; `projectEnabled` is the per-project signal.
ux_json() { printf '[{"id":"bendit-web@bendit","scope":"%s","enabled":%s,"projectEnabled":%s,"projectPath":"%s"}]\n' "$1" "$2" "$3" "$4"; }
ux_json project true true "$UXREAL/" > "$T/ux-match.json"
ux_json project true true "$T/elsewhere" > "$T/ux-other.json"
printf '[{"id":"bendit-web@bendit","scope":"user","enabled":true,"projectEnabled":false}]\n' > "$T/ux-user.json"
ux_json project true false "$UXREAL" > "$T/ux-disabled.json"
stub "$T/ux-match.json"
with_stub "ux-design-laws installed here" bash "$SD/prove.sh" "$UX"
chk "ux-design-laws: add-on enabled at project scope for this repo passes (exit 0)" "$EXPECT_CODE" "0"
has "  ...on its own feature row, as PASS" "feature: ux-design-laws" "$EXPECT_STDOUT"
chk "  ...with no failure listed" "$(printf '%s\n' "$EXPECT_STDOUT" | grep -c '^failures:')" "0"
stub "$T/ux-other.json"
with_stub "ux-design-laws installed for another project" bash "$SD/prove.sh" "$UX"
chk "a project-scope entry for a DIFFERENT project fails (exit 1)" "$EXPECT_CODE" "1"
has "  ...saying it is not installed here" "bendit-web is not installed here" "$EXPECT_STDOUT"
stub "$T/ux-user.json"
with_stub "ux-design-laws user scope only" bash "$SD/prove.sh" "$UX"
chk "user scope alone fails: it does not prove THIS project has it (exit 1)" "$EXPECT_CODE" "1"
has "  ...saying user scope only" "installed at user scope only" "$EXPECT_STDOUT"
stub "$T/ux-disabled.json"
with_stub "ux-design-laws installed but disabled" bash "$SD/prove.sh" "$UX"
chk "installed (enabled) but projectEnabled false fails (exit 1)" "$EXPECT_CODE" "1"
has "  ...saying disabled" "installed for this project but disabled" "$EXPECT_STDOUT"
stub ERROR
with_stub "claude plugin list errors" bash "$SD/prove.sh" "$UX"
chk "a claude CLI error fails (exit 1), never passes by silence" "$EXPECT_CODE" "1"
has "  ...saying it could not check" "could not check (claude plugin list failed:" "$EXPECT_STDOUT"
printf 'not json\n' > "$T/ux-junk.json"; stub "$T/ux-junk.json"
with_stub "claude plugin list prints junk" bash "$SD/prove.sh" "$UX"
chk "unparseable output fails (exit 1)" "$EXPECT_CODE" "1"
has "  ...saying it could not check" "could not check" "$EXPECT_STDOUT"
unset BENDIT_JSON

echo
# The green repo prove.test.sh starts with: the broken kits run against it.
G="$T/good"; repo "$G" 'exit 0'
echo "A BROKEN GUARD"
K1="$T/kit-open"; kitcopy "$K1"
printf 'import sys\nsys.exit(0)\n' > "$K1/scripts/block-dangerous-bash.py"
expect_capture "block-dangerous-bash replaced by exit 0" bash "$K1/scripts/prove.sh" "$G"
chk "a guard that allows everything fails prove (exit 1)" "$EXPECT_CODE" "1"
has "  ...naming that guard" "block-dangerous-bash: refuses" "$EXPECT_STDOUT"

K2="$T/kit-anon"; kitcopy "$K2"
sed -i.bak 's/\[bendit\]/[some-kit]/' "$K2/scripts/path-contracts.py"
expect_capture "path-contracts refuses under another name" bash "$K2/scripts/prove.sh" "$G"
chk "a refusal that does not name bendit fails prove" "$EXPECT_CODE" "1"
has "  ...saying why" "does not name bendit" "$EXPECT_STDOUT"

K3="$T/kit-nostop"; kitcopy "$K3"
printf 'import sys\nsys.exit(0)\n' > "$K3/scripts/require-verification.py"
expect_capture "Stop gate that never refuses" bash "$K3/scripts/prove.sh" "$G"
chk "a Stop gate that lets a red harness through fails prove" "$EXPECT_CODE" "1"

K4="$T/kit-unprobed"; kitcopy "$K4"
python3 - "$K4/hooks/hooks.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d['hooks']['PreToolUse'][0]['hooks'].append(
    {'type': 'command', 'timeout': 10,   # the loader every hook uses, for a script nobody probed
     'command': d['hooks']['PreToolUse'][0]['hooks'][0]['command'].replace(' block-dangerous-bash.py;;', ' new-guard-nobody-probed.py;;')})
json.dump(d, open(p, 'w'), indent=2)
PY
expect_capture "a hook prove.sh has no probe for" bash "$K4/scripts/prove.sh" "$G"
chk "a hook with no probe fails prove: it cannot vouch for what it never fed" "$EXPECT_CODE" "1"
chk "every broken-kit run cleaned up after itself" "$(/bin/ls -A "$TMPDIR")" ""

echo
echo "USAGE"
expect_capture "no argument" bash "$SD/prove.sh"
chk "no repo argument -> exit 2" "$EXPECT_CODE" "2"
mkdir -p "$T/plain"
expect_capture "not a git repo" bash "$SD/prove.sh" "$T/plain"
chk "a folder outside git -> exit 2" "$EXPECT_CODE" "2"

expect_verify || fail=$((fail+1))
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
