#!/usr/bin/env bash
# Grep pins for command prose, and for the docs that point at the commands
# (README, INSTALL.md, docs/reference.md). A command is a prompt, so its text IS
# its behaviour: this pins the sentences that carry a rule, so an edit that drops
# one fails here. A pin proves the words are present, not that a model obeys them.
#
#   bash commands.test.sh
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
KIT="$(cd "$SD/.." && pwd)"
CMD="$KIT/commands"
pass=0; fail=0
# pin <file> <fixed string>: the file contains the string. hasnt: it does not.
pin() {
  if [ ! -f "$1" ]; then printf '  FAIL  %s: no such file (wanted "%s")\n' "$1" "$2"; fail=$((fail+1))
  elif grep -qF -- "$2" "$1"; then printf '  ok    %s has "%s"\n' "$(basename "$1")" "$2"; pass=$((pass+1))
  else printf '  FAIL  %s is missing "%s"\n' "$1" "$2"; fail=$((fail+1)); fi
}
hasnt() {
  if [ ! -f "$1" ]; then printf '  FAIL  %s: no such file (must not have "%s")\n' "$1" "$2"; fail=$((fail+1))
  elif grep -qF -- "$2" "$1"; then printf '  FAIL  %s has "%s" and must not\n' "$1" "$2"; fail=$((fail+1))
  else printf '  ok    %s lacks "%s"\n' "$(basename "$1")" "$2"; pass=$((pass+1)); fi
}

echo "REVIEW-DIFF: VERDICT BUCKETS AND LEAD JUDGMENT"
RD="$CMD/review-diff.md"
pin "$RD" '### Act on'
pin "$RD" '### Consider'
pin "$RD" '### Noted'
pin "$RD" '### Dismissed'
pin "$RD" 'Each finding states its evidence (file:line) and its impact'
pin "$RD" 'No findings is a valid result'
pin "$RD" '## Lead judgment'
pin "$RD" 'accept or reject each finding, with one reason'
pin "$RD" 'Name every reviewer or check that ran; never skip one silently'

echo; echo "VOCABULARY: SLOP RULE AND JUDGMENT LIST"
VC="$CMD/vocabulary.md"
pin "$VC" '**slop**'
pin "$VC" '`--check` and the'
pin "$VC" 'Rule of three'
pin "$VC" 'Synonym cycling'

echo; echo "GUARD-REPORT: RUN IT, EXPLAIN, NEVER REMOVE"
GR="$CMD/guard-report.md"
pin "$GR" 'scripts/guard-report.py" --days 30'
pin "$GR" 'Explain the result in plain words'
pin "$GR" 'Fires are unknown, not'
pin "$GR" 'never report it as "nothing fired"'
pin "$GR" 'rules that never fire in a long window'
pin "$GR" 'rules the person often overrides'
pin "$GR" 'Never remove, turn off or edit a guard or a rule here'
pin "$GR" "Removing a rule is the person's call"
pin "$GR" '/bendit:adopt --detailed'
hasnt "$GR" 'rm .claude'
pin "$GR" 'The `most recent` column'
pin "$GR" "bendit's own self-tests are never recorded"
hasnt "$GR" 'Bash(rm'
pin "$GR" 'The `stale when` line covers conditions a rule carries for itself'
pin "$GR" '`not known yet` means the log is too short,'
pin "$GR" 'never report it as stale or as fine'
pin "$GR" 'reason to look again, not to remove anything.'

echo; echo "SUGGEST-GUARDS: READ-ONLY, CHEAPEST LAYER, ASK ONCE"
SG="$CMD/suggest-guards.md"
pin "$SG" 'scripts/suggest-guards.py" --min 2'
pin "$SG" 'No past sessions found for this project'
pin "$SG" 'Arguments: `$ARGUMENTS`'
pin "$SG" '**delete** (L0)'
pin "$SG" '**structure** (L1)'
pin "$SG" '**guard** (L2)'
pin "$SG" '**prose** (L3)'
pin "$SG" 'Then ask once which rows to build'
pin "$SG" 'Only on a yes, run `/bendit:new-guard <name>`'
pin "$SG" 'Write nothing otherwise'
pin "$SG" 'never open the transcripts to read more'
pin "$SG" "Adapted from the \`ruminate\` idea in poteto's brainmaxxing"
pin "$SG" 'one PR per row'
pin "$SG" '| # | source | pattern | count | layer | proposal |'
pin "$SG" '`No pattern repeats`'
pin "$SG" '**Step 1: list.**'
pin "$SG" 'lists every reply the person typed right after'
pin "$SG" '**Step 2: you judge.** Read every listed row.'
pin "$SG" 'Then say in one line how many rows you read, how many you confirmed and how many you dropped.'
pin "$SG" 'Never confirm a row you have not read, and never guess an id.'
pin "$SG" '**Step 3: cluster what you confirmed.**'
pin "$SG" 'scripts/suggest-guards.py" --min 2 --confirm <id,id,...>'
pin "$SG" 'nothing unconfirmed can count toward'
pin "$SG" 'never by their words'
pin "$SG" '**Group them yourself when the command is the wrong key.**'
pin "$SG" '`--confirm "label=id,id;label=id"`. Each label is one cluster.'
pin "$SG" 'an id in two groups is refused (exit 2)'
pin "$SG" '**Step 4: log each proposal, with its evidence.**'
pin "$SG" 'scripts/suggest-guards.py" --propose '"'"'{"source": "session"'
pin "$SG" 'never reword the evidence to fit'
pin "$SG" '`.claude/.bendit-state/proposals.jsonl`, beside the fire log'
pin "$SG" '**Step 5: log the answer.**'
pin "$SG" 'scripts/suggest-guards.py" --outcome '"'"'p-<id>=accepted,p-<id>=declined'"'"
hasnt "$SG" 'maybe'
hasnt "$SG" 'Bash(rm'
hasnt "$SG" '.claude/settings.json'
pin "$KIT/skills/adopt-bendit/references/grow.md" '/bendit:suggest-guards'

echo; echo "TEST-HEALTH: APPROVED HARNESS ONLY, UNKNOWN IS NOT ZERO, NOT A VERDICT"
TH="$CMD/test-health.md"
pin "$TH" 'scripts/test-health.py" --runs 3'
pin "$TH" 'Bash(python3 ${CLAUDE_PLUGIN_ROOT}/scripts/test-health.py *)'
pin "$TH" 'Give the Bash call a timeout of 600000 ms'
pin "$TH" '**Exit 2 means it refused and nothing ran.**'
pin "$TH" 'Never run `--trust` yourself'
pin "$TH" 'never run the harness some other way and call the result test health'
pin "$TH" '**Anything reported as "not measured, because …" is unknown, not zero.**'
pin "$TH" 'Never turn it into "no flaky tests" or'
pin "$TH" 'Never say the runs were shuffled when the report says "not known to be'
pin "$TH" 'This is not verification.'
pin "$TH" 'Never tell the person the work'
hasnt "$TH" 'Bash(rm'
hasnt "$TH" 'Bash(sh'
pin "$KIT/../../README.md" '| `/bendit:test-health` |'
pin "$KIT/../../docs/reference.md" '`/bendit:test-health`'

echo; echo "NEW-GUARD: PROVE IT ON A REAL PAST COMMAND, NEVER AN INVENTED ONE"
NG="$CMD/new-guard.md"
GW="$KIT/skills/adopt-bendit/references/grow.md"
pin "$NG" 'new-guard.sh <name> --replay "<the real command>"'
pin "$NG" '`/bendit:guard-report`'
pin "$NG" '`/bendit:suggest-guards`'
pin "$NG" 'ask the person to paste it'
pin "$NG" 'Never invent or retype a command to replay'
pin "$NG" 'Exit 1 on a replay means the guard is not proven'
pin "$NG" 'never weaken the replay'
pin "$NG" 'Adapted from poteto'"'"'s pstack'
# v0.5.4: name the risk first when a description could mean several.
pin "$NG" 'more than one'
pin "$NG" 'readings'
pin "$NG" 'tells it apart'
pin "$NG" 'likeliest'
pin "$NG" "adapted from pstack's /reframe"
hasnt "$NG" '.claude/settings.json" >'
pin "$GW" 'new-guard.sh <name> --replay "<the real command>"'
pin "$GW" '`/bendit:guard-report`'
pin "$GW" 'ask the person to paste it'
pin "$GW" 'Never invent or retype a command to replay'
pin "$GW" '--allow-file'
pin "$GW" 'Adapted from poteto'"'"'s pstack'
pin "$GW" "print a command only through \`fire_log.preview_of\`"
pin "$GW" "print('REFUSED:', preview_of(cmd))"
hasnt "$GW" 'cmd[:160]'
pin "$GW" ".claude/hooks/<name>.py KIT/scripts <<'PY'"
hasnt "$GW" '"$KIT/scripts" <<'
# Run grow.md's own false-positive replay on a transcript holding a secret: the
# secret must not reach the output. The secret is built in two pieces so the
# repo never holds it whole.
RT="$(mktemp -d)"
sed -n "/^python3 - \"\$HOME\/.claude\/projects/,/^PY\$/p" "$GW" | sed '1d;$d' > "$RT/replay.py"
mkdir "$RT/proj"
printf 'import sys\nprint("BLOCKED", file=sys.stderr)\nsys.exit(2)\n' > "$RT/guard.py"
SECRET="hunter2""secretpw"
python3 -c 'import json,sys;print(json.dumps({"message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"git push --force https://bot:"+sys.argv[1]+"@10.0.0.1/r.git main"}}]}}))' "$SECRET" > "$RT/proj/s.jsonl"
out="$(python3 "$RT/replay.py" "$RT/proj" "$RT/guard.py" "$SD" 2>&1)"
if [ -s "$RT/replay.py" ] && printf '%s' "$out" | grep -q '^1 of 1 commands refused' \
   && printf '%s' "$out" | grep -q 'REFUSED: git push --force https://' \
   && ! printf '%s' "$out" | grep -q "$SECRET"; then
  printf '  ok    grow.md replay prints the refused command redacted\n'; pass=$((pass+1))
else printf '  FAIL  grow.md replay leaked or did not run: %s\n' "$(printf '%s' "$out" | sed "s/$SECRET/<SECRET>/g" | head -3)"; fail=$((fail+1)); fi
rm -rf "$RT"

echo; echo "PRIMARY-CHECKOUT-GUARD: --detailed ASKS (DEFAULT NO), QUICK NEVER TURNS IT ON"
REF="$KIT/skills/adopt-bendit/references"
pin "$REF/interview.md" '7. **Edit only in a separate copy?**'
pin "$REF/interview.md" '`git worktree add` instead? [no]"*'
pin "$REF/interview.md" 'Yes: `primary-checkout-guard` on'
pin "$REF/interview.md" 'No, or an empty reply: off'
pin "$REF/interview.md" 'features.py" integration-branch "$ROOT" <name>'
pin "$REF/interview.md" 'the plugin option `integrationBranch` is set (read it'
pin "$REF/interview.md" 'never the plugin option or `AGENTS.md`'
pin "$REF/quick.md" '`primary-checkout-guard` is always off here (only `--detailed` asks), and the summary never mentions it.'
pin "$REF/detect.md" '| `primary-checkout-guard` | never from detection'
pin "$KIT/skills/adopt-bendit/SKILL.md" 'set "$ROOT" primary-checkout-guard off "off unless chosen in /bendit:adopt --detailed"'
# The quick summary (§2's template, up to §3) must not offer it.
QS="$(mktemp)"; sed -n '/^## 2\. The one question/,/^## 3\./p' "$REF/quick.md" > "$QS"
pin "$QS" 'Here is what I'"'"'ll set up'
hasnt "$QS" 'primary-checkout'
hasnt "$QS" 'worktree'
rm -f "$QS"
pin "$KIT/../../README.md" '`primary-checkout-guard`'
pin "$KIT/../../docs/reference.md" '| `primary-checkout-guard` |'

echo; echo "DOCTOR: WHICH BENDIT IS RUNNING, AND WHICH EACH CHECKOUT WILL LOAD"
DR="$CMD/doctor.md"
pin "$DR" 'python3 "${CLAUDE_PLUGIN_ROOT}/scripts/installed-versions.py" --root .'
pin "$DR" 'Bash(python3 ${CLAUDE_PLUGIN_ROOT}/scripts/installed-versions.py *)'
pin "$DR" 'one `version` row: the `running: bendit <version>` line'
pin "$DR" 'another checkout of this repo will load a different bendit'
pin "$DR" 'give each update command exactly as printed'
pin "$DR" 'Exit 2 means the versions could not be read'
pin "$DR" 'Print each block exactly once: the version and checkout rows live in the table only'
pin "$DR" 'never paste a tool output back, whole or cut short'
pin "$DR" '> bendit is running in this window, but not the copy installed for this project.'
pin "$DR" 'the `copy:` line says `installer copy` or'
# UX round: a --plugin-dir checkout or a local-folder marketplace is a source copy,
# fine for testing; the doctor never sends it to reopen, update or adopt.
pin "$DR" '`source copy` is a source or dev copy, and that is fine for'
pin "$DR" 'reopen Claude, update, install or run `/bendit:adopt` because of it'
pin "$DR" '> It is running from a source folder (a dev copy), which is fine for testing.'
pin "$DR" 'Only project-scope installs are compared between checkouts'
hasnt "$DR" 'claude plugin list'
pin "$DR" 'This test is not recorded as a refusal'
pin "$DR" '`/bendit:guard-report` never counts it'
# Review I1: a newer bendit's guard that is ON. Update bendit; never edit the file.
pin "$DR" 'update bendit: `claude plugin update bendit@bendit --scope project`'
pin "$DR" 'Do not edit or delete `.claude/bendit.json` to get past it'
pin "$DR" 'a teammate turned that guard on'
PM="$KIT/skills/adopt-bendit/references/prove.md"
pin "$PM" 'an unknown feature that is on'
pin "$PM" 'Do not edit or delete `.claude/bendit.json` to get past it'
pin "$PM" 'claude plugin update bendit@bendit --scope project'
# Review I2: a user-scope install with no project install here is `installed`;
# the reinstall lines name the scope.
pin "$DR" '`installed` at user scope'
pin "$DR" '`/bendit:adopt` sets bendit up for this project'
pin "$DR" '`claude plugin install bendit@bendit --scope project`'
pin "$DR" 'paste claude plugin install bendit@bendit --scope project into a Terminal window'
hasnt "$DR" 'install bendit@bendit`.'
hasnt "$DR" 'install bendit@bendit into'
# v0.5.2: in a worktree the main checkout's install is the one that loads; the
# worktree's own stale record is a note, or the doctor loops on "update, reopen".
pin "$DR" "In a git worktree, Claude Code loads the main checkout's project install"
pin "$DR" 'never a WARN, never an update command, never a reason to reopen Claude'
pin "$DR" 'a checkout with only a `note:` line is never WARN'
hasnt "$DR" '(WARN when its version differs)'
pin "$DR" 'the main checkout has no bendit install'
# v0.5.4: the table always shows the window and host rows; a git failure is its own WARN row.
pin "$DR" 'one `window` row (`live`, `not live` or `unknown`, with the line'"'"'s text as the detail), one `host` row (`Claude Code`, `Grok Build` or `unknown`), both before the `version` row'
pin "$DR" 'its own row with result WARN'
# UX round (owner's local test): the doctor said READY above a feature row that
# FAILED. The verdict row now agrees with the rows: an advice feature's FAIL
# makes it DEGRADED, a guard feature's BLOCKED; exit codes are unchanged.
pin "$DR" 'The verdict row agrees with the rows under it'
pin "$DR" 'failed its check (a feature is advice, not a guard)'
pin "$DR" 'BLOCKED -- feature <name> failed its check (a guard'
pin "$DR" 'codes stay as they are (selfcheck 0 READY, 1 BLOCKED, 3 DEGRADED; prove.sh 1'
VR="$(python3 - "$DR" "$SD" <<'PYV'
import re, sys
sys.path.insert(0, sys.argv[2]); import features
t = open(sys.argv[1]).read()
sec = t[t.index('**The verdict row agrees with the rows under it.**'):t.index('Every row is rung 4')]
adv = sec[sec.index('- `ux-design-laws`'):sec.index('- `ls-guard`')]
grd = sec[sec.index('- `ls-guard`'):]
named = lambda part: {n for n in features.FEATURES if '`%s`' % n in part.split('FAIL')[0]}
a, g = named(adv), named(grd)
print('ok' if a | g == set(features.FEATURES) and not a & g else 'advice=%s guard=%s all=%s' % (sorted(a), sorted(g), features.FEATURES))
PYV
)"
if [ "$VR" = ok ]; then printf '  ok    every feature in features.FEATURES is named once, as advice or as a guard, in the verdict rule\n'; pass=$((pass+1))
else printf '  FAIL  the verdict rule does not classify every feature once: %s\n' "$VR"; fail=$((fail+1)); fi
# Review M1: the report template names every copy: state.
pin "$REF/quick.md" 'copy: <installed / installer copy / source copy / other copy>'
# Review M2: the step 6 block itself says --pm is for Node only.
pin "$REF/quick.md" '# --pm <pm> only for a Node project (leave it out otherwise)'

echo; echo "DOCS: AN INSTALL RUNBOOK AN AGENT CAN RESUME, CREDITS, NEW COMMANDS"
ROOT="$(cd "$KIT/../.." && pwd)"
IN="$ROOT/INSTALL.md"; RM="$ROOT/README.md"; RF="$ROOT/docs/reference.md"
# Review I3: reference.md says what v0.5.1 changed.
pin "$RF" 'installed-versions.py'
pin "$RF" '`copy: installed`'
pin "$RF" 'user scope'
pin "$RF" 'Do not edit or delete `.claude/bendit.json` to get past it'
pin "$RF" 'is read past, with a note'
pin "$RF" 'BENDIT_PORTS_REGISTER_TEMP'
pin "$RF" 'under the system temp folder is never registered'
pin "$RF" 'per checkout'
pin "$RF" '`most recent`'
pin "$RF" "bendit's own self-tests"
pin "$RF" '--confirm'
pin "$RF" '--git'
# Every numbered step (a "## <n>." heading) has its own "Skip if:" line, so an
# agent that stopped half way can rerun the runbook and resume. Counted per
# section, never in total: one step with two lines must not cover one with none.
if [ -f "$IN" ]; then
  steps="$(grep -cE '^## [0-9]+\. ' "$IN")"
  bare="$(awk '/^## [0-9]+\. /{ if (s && !k) print s; s=$0; k=0; next }
               /^## /{ if (s && !k) print s; s=""; next }
               s && /^\*\*Skip if:\*\*/{ k=1 }
               END{ if (s && !k) print s }' "$IN")"
  if [ "$steps" -ge 6 ]; then printf '  ok    INSTALL.md has %s numbered steps\n' "$steps"; pass=$((pass+1))
  else printf '  FAIL  INSTALL.md has %s numbered steps, wanted at least 6\n' "$steps"; fail=$((fail+1)); fi
  if [ -z "$bare" ]; then printf '  ok    every INSTALL.md step has its own **Skip if:**\n'; pass=$((pass+1))
  else printf '  FAIL  INSTALL.md steps with no **Skip if:**: %s\n' "$bare"; fail=$((fail+1)); fi
else
  printf '  FAIL  %s: no such file\n' "$IN"; fail=$((fail+1))
fi
pin "$IN" '/bendit:adopt'
pin "$IN" '/bendit:doctor'
pin "$IN" 'require-verification.py" --trust "<project folder>"'
pin "$IN" 'Never run it yourself'
pin "$IN" 'claude plugin install bendit@bendit --scope project'
# Nothing is installed before the person has seen one summary and said yes, and
# before install-route.sh has checked that the global name `bendit` is not
# someone else's (marketplace names are per computer, not per project).
pin "$IN" 'Go ahead? (yes or no)'
pin "$IN" 'install-route.sh" route https://github.com/VedangP57/bendit'
pin "$IN" 'install-route.sh" conflict'
pin "$IN" 'Any other exit: show the person its message exactly as printed, and stop'
# The skip check proves the right source and an install that is on for THIS project.
pin "$IN" 'known_marketplaces.json'
pin "$IN" 'p.get("projectEnabled") is True'
# Step 5 is done when there is nothing to approve.
pin "$IN" 'if not os.path.isfile(harness):'
first_line() { grep -nF -- "$2" "$1" | head -1 | cut -d: -f1; }
l_yes="$(first_line "$IN" 'Go ahead? (yes or no)')"
l_conf="$(first_line "$IN" 'install-route.sh" conflict')"
l_add="$(first_line "$IN" 'claude plugin marketplace add')"
if [ -n "$l_yes" ] && [ -n "$l_conf" ] && [ -n "$l_add" ] && [ "$l_yes" -lt "$l_conf" ] && [ "$l_conf" -lt "$l_add" ]; then
  printf '  ok    INSTALL.md: summary (line %s), then conflict check (%s), then marketplace add (%s)\n' "$l_yes" "$l_conf" "$l_add"; pass=$((pass+1))
else
  printf '  FAIL  INSTALL.md order must be summary < conflict check < marketplace add (got %s, %s, %s)\n' "${l_yes:-none}" "${l_conf:-none}" "${l_add:-none}"; fail=$((fail+1))
fi
hasnt "$IN" '`/bendit:adopt --detailed` explains the'
hasnt "$RM" 'The approval in step 2 below'
hasnt "$RF" '(`integrationBranch` in `.claude/bendit.json`'
# NOTICE: noodle's MIT notice, for the unslop phrases in vocabulary.json.
NT="$ROOT/NOTICE"
pin "$NT" 'Copyright (c) 2026 Lauren Tan'
pin "$NT" 'Permission is hereby granted, free of charge, to any person obtaining a copy'
pin "$NT" 'THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND'
pin "$NT" 'plugins/bendit/scripts/vocabulary.json'
pin "$NT" 'https://github.com/poteto/noodle'
pin "$KIT/scripts/vocabulary.json" '"notice": "NOTICE'
# The README's paste-in prompt, line by line: it pins the runbook to this
# release's tag (install.test.sh binds the tag to plugin.json) and carries the
# two guardrails that hold even if the fetched file were tampered with.
pin "$RM" 'Install bendit (github.com/VedangP57/bendit) in this project.'
pin "$RM" 'step by step; use no other web page.'
pin "$RM" 'Before you install or change anything, show me the full list and wait for my yes.'
pin "$RM" 'Never run the approval (--trust) command yourself. When done, tell me in plain words the steps only I can do.'
hasnt "$RM" 'bendit/main/INSTALL.md'
# The first screen (everything above the "How it works and the proof" link) is
# for a reader who is not an engineer: none of the expert words below.
FS="$(mktemp)"; sed -n '1,/How it works and the proof/p' "$RM" > "$FS"
if grep -q 'How it works and the proof' "$FS" && [ "$(wc -l < "$FS")" -lt "$(wc -l < "$RM")" ]; then
  printf '  ok    README first screen found (%s lines)\n' "$(wc -l < "$FS" | tr -d ' ')"; pass=$((pass+1))
else printf '  FAIL  README has no "How it works and the proof" line ending its first screen\n'; fail=$((fail+1)); fi
jargon="$(grep -inwE 'hooks?|guards?|PreToolUse|harness|fail(s)? closed|the user' "$FS")"
if [ -z "$jargon" ]; then printf '  ok    README first screen has no expert words\n'; pass=$((pass+1))
else printf '  FAIL  README first screen has expert words: %s\n' "$jargon"; fail=$((fail+1)); fi
rm -f "$FS"
pin "$RM" '**Start here:**'
# INSTALL step 2's "Skip if" accepts every URL form install-route accepts
# for this repo (else a false "not installed", a needless re-run), and no other repo.
skip_re="$(python3 - "$IN" <<'PY'
import re, sys
line = next(l for l in open(sys.argv[1]) if 'm = re.match(r"' in l)
rx = re.compile(re.search(r'm = re\.match\(r"(.*?)", src', line).group(1))
yes = ["VedangP57/bendit", "https://github.com/VedangP57/bendit.git", "https://github.com/vedangp57/bendit/",
       "http://github.com/VedangP57/bendit", "https://tok" + chr(64) + "github.com/VedangP57/bendit",
       "git@github.com:VedangP57/bendit.git", "ssh://git@github.com/VedangP57/bendit.git",
       "git@github.com/VedangP57/bendit"]
no = ["https://github.com/other/bendit", "https://evil.test/VedangP57/bendit", "VedangP57/bendit-fork"]
ok = lambda u: bool(rx.match(u)) and rx.match(u).group(1).lower() == "vedangp57/bendit"
print(" ".join([u for u in yes if not ok(u)] + ["FALSE-SKIP:" + u for u in no if ok(u)]) or "ok")
PY
)"
if [ "$skip_re" = ok ]; then printf '  ok    INSTALL.md step 2 Skip-if: every URL form of this repo, no other repo\n'; pass=$((pass+1))
else printf '  FAIL  INSTALL.md step 2 Skip-if regex: %s\n' "$skip_re"; fail=$((fail+1)); fi
pin "$RM" '## Credits'
pin "$RM" '(https://github.com/poteto/brainmaxxing)'
pin "$RM" '(https://github.com/poteto/verification-skill-example)'
pin "$RM" '(https://github.com/poteto/noodle)'
pin "$RM" '(https://github.com/poteto/how)'
pin "$RM" '| `/bendit:guard-report` |'
pin "$RM" '| `/bendit:suggest-guards` |'
pin "$RF" '`/bendit:guard-report`'
pin "$RF" '`/bendit:suggest-guards`'
pin "$RF" 'fires.jsonl'
pin "$RF" 'plugin-lint.py'
# Credit, never overclaim: poteto inspired parts of bendit; she did not write
# or endorse it, and no doc may read as if she did. Checked on the README's
# Credits section as a whole, and on every line anywhere that names poteto
# ("written by" elsewhere, about a stamp file, is fine).
OVER='written by|wrote|authored|co-author|endorse|built by|made by|maintained by|official'
CR="$(mktemp)"; sed -n '/^## Credits/,/^## [^C]/p' "$RM" > "$CR"
for f in "$CR" "$RM" "$IN" "$RF"; do
  if [ ! -s "$f" ]; then printf '  FAIL  %s is missing or empty, so nothing was checked\n' "$f"; fail=$((fail+1)); continue; fi
  if [ "$f" = "$CR" ]; then hits="$(grep -inE "$OVER" "$f")"; what="the Credits section"
  else hits="$(grep -i 'poteto' "$f" | grep -iE "$OVER")"; what="$(basename "$f")'s lines naming poteto"; fi
  if [ -z "$hits" ]; then printf '  ok    %s: no authorship or endorsement claimed\n' "$what"; pass=$((pass+1))
  else printf '  FAIL  %s overclaim: %s\n' "$what" "$hits"; fail=$((fail+1)); fi
done
# The person, linked, not only her repositories' URLs (which also hold "poteto").
if grep -qF '[poteto](https://github.com/poteto)' "$CR"; then printf '  ok    the Credits section names and links poteto\n'; pass=$((pass+1))
else printf '  FAIL  the Credits section does not name and link poteto\n'; fail=$((fail+1)); fi
rm -f "$CR"

echo; echo "commands.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
