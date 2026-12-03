#!/usr/bin/env bash
# suggest-guards.py: mine THIS project's Claude Code transcripts for the
# corrections the person keeps repeating. Read-only, never another project's
# sessions, never more of a message than one redacted example of 160
# characters, and no secret in ANY printed field.
#
#   bash suggest-guards.test.sh
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
. "$SD/speed.sh"   # BENDIT_TEST_SPEED_FACTOR for the speed checks
PY_GIVEN="${PY:-}"
PY="$(command -v "${PY:-python3}")"
S="$SD/suggest-guards.py"
FX="$SD/fixtures/suggest-guards"
pass=0; fail=0
unset CLAUDE_PROJECT_DIR
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT

ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s%s\n' "$1" "${2:+ -- $2}"; fail=$((fail+1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], wanted [$3]"; fi; }
has() { case "$2" in *"$3"*) ok "$1";; *) bad "$1" "no [$3] in: $2";; esac; }
# hasnt compares case-insensitively: a lowercased secret is still a secret.
hasnt() {
  local h n; h="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"; n="$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')"
  case "$h" in *"$n"*) bad "$1" "[$3] found in: ${2:0:300}";; *) ok "$1";; esac
}
run() { OUT="$("$PY" "$S" "$@" 2>"$T/err")"; CODE=$?; ERR="$(cat "$T/err")"; }

# The project, and a fake ~/.claude/projects. The folder name is worked out
# here independently of the script: every character that is not an ASCII
# letter or digit becomes `-` (what Claude Code does, checked against real
# folder names: `/`, `.` and `_` all turn into `-`).
P="$T/my_proj.v2"; mkdir -p "$P"
PD="$T/projects"
slug() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
SLUG="$(slug "$P")"
HERE="$PD/$SLUG"
# The fixtures say __ROOT__ where a real transcript holds the session's cwd.
place() { sed "s|__ROOT__|$2|g" "$FX/$1" >"$3/$1"; }
# allids <root>: every id the listing gives. crun <root> <args>: confirm ALL
# of them, then cluster (what the old one-step run did, minus the judging).
allids() { "$PY" "$S" --root "$1" --projects-dir "$PD" --json 2>/dev/null | "$PY" -c 'import json,sys
try: print(",".join(c["id"] for c in json.load(sys.stdin).get("candidates", [])))
except Exception: print("")'; }
crun() { local r="$1"; shift; run --root "$r" --projects-dir "$PD" --confirm "$(allids "$r")" "$@"; }

echo "NO PAST SESSIONS"
run --root "$P" --projects-dir "$PD"
chk "no projects folder at all: exit 0"          "$CODE" 0
has "  and says so"                              "$OUT" "No past sessions found for this project"
mkdir -p "$HERE"
run --root "$P" --projects-dir "$PD"
chk "an empty project folder: exit 0"            "$CODE" 0
has "  and says so"                              "$OUT" "No past sessions found for this project"

echo; echo "STEP 1 LISTS EVERY REPLY AFTER A TOOL CALL, AND ONLY THOSE"
for f in session-a.jsonl session-b.jsonl malformed.jsonl; do place "$f" "$P" "$HERE"; done
run --root "$P" --projects-dir "$PD" --json
chk "exit 0"                                     "$CODE" 0
chk "  nothing on stderr (no traceback)"         "$ERR" ""
J="$T/out.json"; printf '%s' "$OUT" >"$J"
q() { "$PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$J" "$1" 2>&1; }
chk "  three replies (tool output, a subagent prompt, a meta line, a /command and a reply with no tool call before it are not listed)" \
                                                 "$(q 'd["listed"]')" 3
chk "  each row: id, tool, command, text, hint"  "$(q 'sorted(d["candidates"][0])')" "['command', 'hint', 'id', 'text', 'tool']"
chk "  ids are a 10-hex hash and a line number"  "$(q 'all(__import__("re").fullmatch(r"[0-9a-f]{10}:[0-9]+", c["id"]) for c in d["candidates"])')" True
IDS1="$(q '",".join(c["id"] for c in d["candidates"])')"
run --root "$P" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
chk "  the ids are the same on a second run"     "$(q '",".join(c["id"] for c in d["candidates"])')" "$IDS1"
chk "  no clustering happens in step 1"          "$(q 'd["clusters"]')" "[]"
run --root "$P" --projects-dir "$PD"
chk "text mode: exit 0"                          "$CODE" 0
has "  lists an id with the tool and command"    "$OUT" "] Bash git push"
has "  and the person's words"                   "$OUT" "force push"

echo; echo "A BAD --confirm ID IS REFUSED (EXIT 2), NOTHING CLUSTERS"
run --root "$P" --projects-dir "$PD" --confirm "not-an-id" --json
chk "  a malformed id: exit 2"                   "$CODE" 2
chk "  and nothing on stdout"                    "$OUT" ""
run --root "$P" --projects-dir "$PD" --confirm "0123456789:1" --json
chk "  an id that is no reply here: exit 2"      "$CODE" 2
has "  and says so"                              "$ERR" "not replies in this project"

echo; echo "STEP 2 (--confirm): ONLY THE CONFIRMED IDS CLUSTER; A ONE-OFF DOES NOT SHOW"
run --root "$P" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
PUSH="$(q '",".join(c["id"] for c in d["candidates"] if c["command"] == "git push")')"
RMID="$(q '",".join(c["id"] for c in d["candidates"] if c["command"] == "rm")')"
run --root "$P" --projects-dir "$PD" --confirm "$PUSH" --min 1 --json
printf '%s' "$OUT" >"$J"
chk "  confirming the two push replies: one cluster, rm left out" "$(q '[(c["command"], c["count"]) for c in d["clusters"]]')" "[('git push', 2)]"
chk "  it carries those ids"                     "$(q '",".join(sorted(d["clusters"][0]["ids"]))')" "$(printf '%s' "$PUSH" | tr ',' '\n' | sort | paste -sd, -)"
run --root "$P" --projects-dir "$PD" --confirm "$RMID" --min 2 --json
printf '%s' "$OUT" >"$J"
chk "  confirming only rm, at --min 2: nothing"  "$(q 'len(d["clusters"])')" 0
crun "$P" --json
printf '%s' "$OUT" >"$J"
chk "one cluster at --min 2"                     "$(q 'len(d["clusters"])')" 1
chk "  it is the git push corrections"           "$(q 'd["clusters"][0]["tool"] + " " + d["clusters"][0]["command"]')" "Bash git push"
chk "  counted twice (tool output, a subagent prompt, a meta line and a /command are not the person)" \
                                                 "$(q 'd["clusters"][0]["count"]')" 2
has "  its pattern names a shared keyword"       "$(q 'd["clusters"][0]["pattern"]')" "force"
chk "  EVERY example is shown, one per reply"     "$(q 'len(d["clusters"][0]["examples"])')" 2
has "  they quote the person"                    "$(q 'd["clusters"][0]["examples"]')" "force push"
hasnt "the one-off rm correction is absent"      "$OUT" "build output"
chk "the malformed lines were counted as skipped" "$(q 'd["skipped_malformed"] >= 2')" True
crun "$P" --min 1 --json
printf '%s' "$OUT" >"$J"
chk "at --min 1 the one-off shows (2 clusters)"  "$(q 'len(d["clusters"])')" 2
crun "$P"
chk "text mode: exit 0"                          "$CODE" 0
has "  names the tool and command"               "$OUT" "Bash git push"
has "  and the count"                            "$OUT" "2 times"

echo; echo "A 5 MB LINE, A 200 000-DEEP LINE AND MALFORMED LINES ARE SKIPPED, NO TRACEBACK"
"$PY" - "$HERE/huge.jsonl" <<'PY'
import json, sys
with open(sys.argv[1], 'w') as f:
    f.write('{"type":"user","message":{"role":"user","content":"no, wrong HUGELINE ' + 'x' * (5 * 1024 * 1024) + '"}}\n')
    f.write('{"type":"user","message":{"role":"user","content":"this line is cut off by the end of the file, stop')
PY
"$PY" - "$HERE/deep.jsonl" "$P" <<'PY'
import json, sys
path, root = sys.argv[1], sys.argv[2]
with open(path, 'w') as f:
    f.write(json.dumps({"type": "assistant", "cwd": root, "message": {"role": "assistant", "content": []}}) + '\n')
    f.write('[' * 200000 + ']' * 200000 + '\n')
    f.write('{"type":"user","cwd":"' + root + '","message":{"role":"user","content":'
            + '[' * 200000 + '"no, wrong DEEPLINE"' + ']' * 200000 + '}}\n')
PY
run --root "$P" --projects-dir "$PD" --json
chk "exit 0"                                     "$CODE" 0
hasnt "  no traceback"                           "$ERR" "Traceback"
hasnt "  no RecursionError"                      "$OUT$ERR" "RecursionError"
hasnt "  the huge line's text never appears"     "$OUT" "HUGELINE"
hasnt "  the deep line's text never appears"     "$OUT" "DEEPLINE"
printf '%s' "$OUT" >"$J"
chk "  the huge line is counted as oversized"    "$(q 'd["skipped_oversized"]')" 1
chk "  the two deep lines are counted as malformed" "$(q 'd["skipped_malformed"] >= 5')" True
chk "  the listing is unchanged"                 "$(q 'd["listed"]')" 3

echo; echo "ANOTHER PROJECT'S FOLDER IS NEVER READ"
# Siblings whose names start with this project's name, and a link into one.
# Their lines even claim this project's cwd, so only the folder rule keeps
# them out.
for sib in "$PD/$SLUG-other" "$PD/${SLUG}x" "$PD/-elsewhere"; do
  mkdir -p "$sib"
  for i in 1 2 3; do
    printf '%s\n' \
      "{\"type\":\"assistant\",\"cwd\":\"$P\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"name\":\"Bash\",\"input\":{\"command\":\"git push --force\"}}]}}" \
      "{\"type\":\"user\",\"cwd\":\"$P\",\"message\":{\"role\":\"user\",\"content\":\"no, never force push CANARY_SIBLING\"}}" >"$sib/s$i.jsonl"
  done
done
ln -s "$PD/$SLUG-other/s1.jsonl" "$HERE/linked.jsonl"
run --root "$P" --projects-dir "$PD" --json
chk "exit 0"                                     "$CODE" 0
hasnt "  the canary is absent"                   "$OUT" "CANARY_SIBLING"
printf '%s' "$OUT" >"$J"
chk "  still 3 replies listed"                   "$(q 'd["listed"]')" 3
AUDIT_CACHE="$T/pycache-prefix"; mkdir -p "$AUDIT_CACHE"
PYTHONPYCACHEPREFIX="$AUDIT_CACHE" "$PY" - "$S" "$P" "$PD" "$T/opened" "$T/wrote" <<'PY'
# Every file the script opens, and every write or mkdir it attempts, recorded
# with an audit hook (3.8+). PYTHONPYCACHEPREFIX points at an empty folder, so
# importing a helper WOULD write bytecode unless the script forbids it.
import os, pkgutil, runpy, sys   # pkgutil: runpy imports it lazily on 3.14; not the script's import
script, root, pd, log, wlog = sys.argv[1:6]
opened, wrote = [], []
WRITE = os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_APPEND | os.O_TRUNC
def hook(ev, args):
    if ev == 'open':
        path, mode, flags = (list(args) + [None, None])[:3]
        opened.append(str(path))
        if (isinstance(mode, str) and set(mode) & set('wax+')) or (isinstance(flags, int) and flags & WRITE):
            wrote.append('open-for-write ' + str(path))
    elif ev in ('os.mkdir', 'os.rename', 'os.remove', 'shutil.copyfile'):
        wrote.append(ev + ' ' + str(args[0]))
sys.addaudithook(hook)
sys.argv = [script, '--root', root, '--projects-dir', pd]
try:
    runpy.run_path(script, run_name='__main__')
except SystemExit:
    pass
o, w = list(opened), list(wrote)
with open(log, 'w') as f:
    f.write('\n'.join(o))
with open(wlog, 'w') as f:
    f.write('\n'.join(w))
PY
hasnt "  no file under a sibling folder was opened" "$(cat "$T/opened")" "$PD/$SLUG-other"
hasnt "  nor under the prefix-trap sibling"       "$(cat "$T/opened")" "$PD/${SLUG}x"
has   "  (the audit did see this project's files)" "$(cat "$T/opened")" "$HERE/session-a.jsonl"
chk   "the script opened nothing for writing and made no folder (bytecode included)" "$(cat "$T/wrote")" ""

echo; echo "A FOLDER-NAME COLLISION: ANOTHER PROJECT'S SESSIONS IN THIS FOLDER ARE NOT READ"
# /a/b-c and /a/b/c are different projects with the same folder name.
C1="$T/a/b-c"; C2="$T/a/b/c"; mkdir -p "$C1" "$C2"
chk "  (the two roots do collide)" "$(slug "$C1")" "$(slug "$C2")"
CF="$PD/$(slug "$C1")"; mkdir -p "$CF"
mine_line() {  # mine_line <cwd> <command> <text>
  "$PY" -c 'import json,sys
cwd, cmd, text = sys.argv[1:4]
print(json.dumps({"type": "assistant", "cwd": cwd, "message": {"role": "assistant", "content": [{"type": "tool_use", "name": "Bash", "input": {"command": cmd}}]}}))
print(json.dumps({"type": "user", "cwd": cwd, "message": {"role": "user", "content": text}}))' "$@"
}
mine_line "$C1" "npm test" "no, run the unit tests only" >"$CF/mine.jsonl"
mine_line "$C1/sub" "npm test" "wrong again, unit tests only" >>"$CF/mine.jsonl"
# A line in my own file whose cwd only STARTS with my root's text.
mine_line "${C1}x" "git push" "never force push CANARY_COLLISION" >>"$CF/mine.jsonl"
for i in 1 2; do mine_line "$C2" "git push --force" "no, never force push CANARY_COLLISION" >"$CF/theirs$i.jsonl"; done
# A cwd that only LOOKS under my root: /a/b-c/../b-cx is /a/b-cx.
mine_line "$C1/../b-cx" "git push" "never force push CANARY_COLLISION" >>"$CF/mine.jsonl"
# A file with no cwd at all is nobody's for sure: skipped.
printf '%s\n' '{"type":"user","message":{"role":"user","content":"no, never CANARY_COLLISION"}}' >"$CF/nocwd.jsonl"
crun "$C1" --min 1 --json
chk "exit 0"                                     "$CODE" 0
hasnt "  the other project's canary is absent"   "$OUT" "CANARY_COLLISION"
printf '%s' "$OUT" >"$J"
chk "  one session is mine"                      "$(q 'd["sessions"]')" 1
chk "  my two corrections, from root and a subfolder, cluster" "$(q '[(c["command"], c["count"]) for c in d["clusters"]]')" "[('npm test', 2)]"
chk "  the other lines are counted as another project's" "$(q 'd["skipped_other_project"] >= 6')" True
run --root "$C1" --projects-dir "$PD" --min 1
hasnt "  text mode: the canary is absent"        "$OUT$ERR" "CANARY_COLLISION"

echo; echo "SECRETS: NONE IN ANY FIELD, ANY MODE"
# Keys are assembled at run time so this file never holds one. They are not
# repetitive, so a 6-character window of one cannot turn up by accident.
STRIPE="sk_live_""Q7vK2pR9xW4mT8nB""3hJ6cL1d"
GH="ghp_""R7kQ2mX9vL4pT8wN3jH6""cY1bF5dZ0gS2aE7u"
AWS="AKIA""J4QX7ZP2LM9WRT3K"
JWT="eyJhbGciOiJIUzI1NiJ9.""eyJzdWIiOiJxN2s5In0.""Tq8vZ3mWk1pR6xL0nB4c"
AWSS="wJalrXUtnFEMI/K7MDENG""/bPxRfiCYzqvwkeyQ12"   # an AWS secret with no name beside it
R="$T/redact"; RS="$PD/$(slug "$R")"; mkdir -p "$R" "$RS"
for i in 1 2; do
  "$PY" - "$RS/s$i.jsonl" "$R" "$STRIPE" "$GH" "$AWS" "$JWT" "$AWSS" <<'PY'
import json, sys
path, root, stripe, gh, aws, jwt, awss = sys.argv[1:8]
allkeys = ' '.join((awss, stripe, gh, aws, jwt))
# Lowercased copies too, for the keys whose shape survives lowercasing (a
# prefix such as sk_live_ / ghp_ / AKIA / eyJ). Not the AWS secret: lowercased
# it is no longer the key, and no rule could tell it from an ordinary word.
lowkeys = ' '.join((stripe, gh, aws, jwt)).lower()
calls = [  # every source of printed text: the command, its subcommand, a file path, a tool name, an input field
    ('Bash', {'command': gh + ' curl https://api.example.test'}),
    ('Bash', {'command': 'TOKEN=1 ' + aws + ' --run'}),
    ('Bash', {'command': 'git ' + stripe + ' main'}),
    ('Bash', {'command': 'cd x && ' + jwt + ' go'}),
    ('Write', {'file_path': '/tmp/note.' + stripe, 'content': gh}),
    ('Write', {'file_path': '/tmp/' + gh + '.md', 'content': aws}),
    ('WebFetch', {'url': 'https://x.test/?k=' + jwt, 'prompt': stripe}),
    (aws, {'command': gh}),
]
with open(path, 'w') as f:
    for name, inp in calls:
        f.write(json.dumps({"type": "assistant", "cwd": root, "message": {"role": "assistant", "content": [
            {"type": "tool_use", "name": name, "input": inp}]}}) + '\n')
        f.write(json.dumps({"type": "user", "cwd": root, "message": {"role": "user", "content":
            "no, never paste keys " + allkeys + " into curl again " + lowkeys + ' ' + "z" * 300}}) + '\n')
    # and a correction with no tool call before it
    f.write(json.dumps({"type": "user", "cwd": root, "message": {"role": "user", "content":
        "wrong, never " + allkeys + " again " + lowkeys}}) + '\n')
PY
done
# leaks <file> <secret>...: every 6-character window of each secret past its
# first 4 characters, searched case-insensitively.
leaks() {
  "$PY" -c 'import sys
out = open(sys.argv[1], encoding="utf-8", errors="replace").read().lower()
for s in sys.argv[2:]:
    tail = s[4:].lower()
    hits = sorted({tail[i:i + 6] for i in range(len(tail) - 5) if tail[i:i + 6] in out})
    if hits:
        print(s[:4] + "...: " + " ".join(hits[:5]))' "$@"
}
ALLR="$(allids "$R")"
chk "  (the listing gave ids to confirm)"          "$(printf '%s' "$ALLR" | tr ',' '\n' | grep -c .)" 16
for mode in "" "--json" "--confirm $ALLR --min 1" "--confirm $ALLR --min 1 --json" "--confirm $ALLR --min 2" "--confirm $ALLR --min 2 --json"; do
  # shellcheck disable=SC2086
  "$PY" "$S" --root "$R" --projects-dir "$PD" $mode >"$T/sec.out" 2>"$T/sec.err"; code=$?
  chk "[${mode:0:40}] exit 0"                    "$code" 0
  cat "$T/sec.out" "$T/sec.err" >"$T/sec.all"
  chk "  [${mode:0:40}] no part of any key past its first 4 characters, stdout or stderr" "$(leaks "$T/sec.all" "$STRIPE" "$GH" "$AWS" "$JWT" "$AWSS")" ""
done
"$PY" "$S" --root "$R" --projects-dir "$PD" --json >"$J"
chk "  every listed text is at most 160 characters" "$(q 'all(len(c["text"]) <= 160 for c in d["candidates"])')" True
"$PY" "$S" --root "$R" --projects-dir "$PD" --confirm "$ALLR" --min 1 --json >"$J"
chk "  every confirmed reply is in a cluster (8 tool calls x 2 sessions)" "$(q 'sum(c["count"] for c in d["clusters"])')" 16
has "  an example says [REDACTED]"               "$(q 'd["clusters"][0]["examples"]')" "[REDACTED]"
chk "  every example is at most 160 characters"  "$(q 'all(len(e) <= 160 for c in d["clusters"] for e in c["examples"])')" True
chk "  a command that is a key prints as ?"      "$(q 'sorted({c["command"] for c in d["clusters"] if c["tool"] == "Bash"})')" "['?', 'git ?']"

echo; echo "CONTROL CHARACTERS NEVER REACH THE TERMINAL"
K="$T/ctl"; KS="$PD/$(slug "$K")"; mkdir -p "$K" "$KS"
for i in 1 2; do
  "$PY" -c 'import json,sys
print(json.dumps({"type": "assistant", "cwd": sys.argv[1], "message": {"role": "assistant", "content": [{"type": "tool_use", "name": "Bash", "input": {"command": "make"}}]}}))
print(json.dumps({"type": "user", "cwd": sys.argv[1], "message": {"role": "user", "content": "no, wrong \x1b]0;pwned\x07 title \x1b[31m red \x9b again"}}))' "$K" >"$KS/s$i.jsonl"
done
run --root "$K" --projects-dir "$PD"
chk "exit 0"                                     "$CODE" 0
chk "  no ESC, BEL or C1 byte in the output"     "$(printf '%s' "$OUT" | LC_ALL=C grep -c "$(printf '[\033\007]')" )" 0
chk "  no C1 CSI either"                         "$(printf '%s' "$OUT" | "$PY" -c 'import sys; print(sum(1 for c in sys.stdin.read() if 0x80 <= ord(c) <= 0x9f))')" 0
crun "$K" --min 1
chk "  --confirm text mode: exit 0"              "$CODE" 0
chk "  and no ESC, BEL or C1 byte there either"  "$(printf '%s' "$OUT" | "$PY" -c 'import sys; print(sum(1 for c in sys.stdin.read() if ord(c) in (27, 7) or 0x80 <= ord(c) <= 0x9f))')" 0

echo; echo "BIDI CONTROLS NEVER REACH THE TERMINAL EITHER"
B="$T/bidi"; BS="$PD/$(slug "$B")"; mkdir -p "$B" "$BS"
for i in 1 2; do
  "$PY" -c 'import json,sys
print(json.dumps({"type": "assistant", "cwd": sys.argv[1], "message": {"role": "assistant", "content": [{"type": "tool_use", "name": "Bash", "input": {"command": "make"}}]}}))
print(json.dumps({"type": "user", "cwd": sys.argv[1], "message": {"role": "user", "content": "no, wrong ‮evil‬ and ⁦iso⁩ again ‏"}}))' "$B" >"$BS/s$i.jsonl"
done
run --root "$B" --projects-dir "$PD" --min 1
chk "exit 0"                                     "$CODE" 0
has "  the example is shown"                     "$OUT" "evil"
chk "  no bidi override, isolate or mark in the output" \
    "$(printf '%s' "$OUT" | "$PY" -c 'import sys; print(sum(1 for c in sys.stdin.read() if 0x202a <= ord(c) <= 0x202e or 0x2066 <= ord(c) <= 0x2069 or ord(c) in (0x200e, 0x200f, 0x061c)))')" 0

echo; echo "A 1 MB LINE IS READ IN SECONDS: A MESSAGE IS CUT BEFORE IT IS REDACTED"
# Lines just under the 1 MiB line cap, so they are read, not skipped: a
# Bash command and a correction, each ~1 MB of the shapes that once made
# redaction super-linear. Past the cap nothing is used, so the canaries at
# the end never print.
L="$T/long"; LS="$PD/$(slug "$L")"; mkdir -p "$L" "$LS"
"$PY" - "$LS/s1.jsonl" "$L" <<'PY'
import json, sys
path, root = sys.argv[1:3]
junk = ('a-' * 1000 + 'x-PASSWORD-' * 300 + 'eyJ-' * 500 + 'mysql ' * 300 + '@=' * 500 + 'Ab3+/x9Z' * 500)
big = (junk * (990000 // len(junk) + 1))[:990000]
with open(path, 'w') as f:
    for i in range(2):
        f.write(json.dumps({"type": "assistant", "cwd": root, "message": {"role": "assistant", "content": [
            {"type": "tool_use", "name": "Bash", "input": {"command": "git push --force " + big + " CMDCANARY"}}]}}) + '\n')
        f.write(json.dumps({"type": "user", "cwd": root, "message": {"role": "user", "content":
            "no, never again " + big + " MSGCANARY"}}) + '\n')
    for i in range(2):   # a short correction after each, so the run has something to show
        f.write(json.dumps({"type": "assistant", "cwd": root, "message": {"role": "assistant", "content": [
            {"type": "tool_use", "name": "Bash", "input": {"command": "rm -rf build " + big + " CMDCANARY"}}]}}) + '\n')
        f.write(json.dumps({"type": "user", "cwd": root, "message": {"role": "user", "content": "no, never delete the build folder"}}) + '\n')
PY
chk "  (the lines are under the line cap, so they are read)" \
    "$("$PY" -c 'import sys; print(max(len(l) for l in open(sys.argv[1], "rb")) < (1 << 20))' "$LS/s1.jsonl")" True
t0=$("$PY" -c 'import time;print(time.time())')
crun "$L" --min 1 --json
el=$("$PY" -c 'import sys,time;print("%.1f" % (time.time() - float(sys.argv[1])))' "$t0")
chk "exit 0, under 5 s (took ${el}s)"            "$CODE $(speed_under "$el" 5 && echo True || echo False)" "0 True"
hasnt "  the message canary never appears"       "$OUT" "MSGCANARY"
hasnt "  the command canary never appears"       "$OUT" "CMDCANARY"
printf '%s' "$OUT" >"$J"
chk "  the short corrections still cluster under rm" "$(q '[(c["command"], c["count"]) for c in d["clusters"]]')" "[('rm', 2)]"

echo; echo "ORDINARY REPLIES ARE LISTED TOO: CLAUDE, NOT A KEYWORD LIST, JUDGES THEM"
# Every message in this fixture once matched a marker word ("no", "don't",
# "again", "instead", "wrong", "never", "stop") somewhere in it.
N="$T/plain"; NS="$PD/$(slug "$N")"; mkdir -p "$N" "$NS"; place not-corrections.jsonl "$N" "$NS"
run --root "$N" --projects-dir "$PD" --json
chk "exit 0"                                     "$CODE" 0
printf '%s' "$OUT" >"$J"
chk "  the 10 replies that follow a tool call are listed (of 12; 2 follow only a question)" "$(q 'd["listed"]')" 10
chk "  confirming none of them clusters nothing" "$(run --root "$N" --projects-dir "$PD" --confirm "" --min 1 --json; printf '%s' "$OUT" >"$J"; q 'len(d["clusters"])')" 0

echo; echo "REAL CORRECTIONS, EACH PAIRED WITH THE TOOL CALL BEFORE IT"
C="$T/corr"; CS="$PD/$(slug "$C")"; mkdir -p "$C" "$CS"; place corrections.jsonl "$C" "$CS"
run --root "$C" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
chk "  six replies listed (the first message has no tool call before it)" "$(q 'd["listed"]')" 6
chk "  all six hinted as corrections (an ordering hint only)" "$(q 'sum(1 for c in d["candidates"] if c["hint"] == "likely")')" 6
crun "$C" --min 1 --json
chk "exit 0"                                     "$CODE" 0
printf '%s' "$OUT" >"$J"
chk "  six confirmed"                            "$(q 'd["confirmed"]')" 6
chk "  each aimed at the call before it"         "$(q 'sorted((c["tool"], c["command"], c["count"]) for c in d["clusters"])')" \
    "[('Bash', 'git push', 2), ('Bash', 'npm publish', 1), ('Bash', 'rm', 1), ('Edit', 'app.ts', 2)]"
chk "  every session row says source: session"   "$(q 'sorted({c["source"] for c in d["clusters"]})')" "['session']"

echo; echo "LABELS ARE WHOLE WORDS, NEVER STEMS"
P1="$(q '[c["pattern"] for c in d["clusters"] if c["command"] == "git push"][0]')"
has   "  the git push label says 'anything'"     "$P1" "anything"
hasnt "  and never the stem 'anyth'"             "$(q 'd["clusters"]' | sed 's/anything//g')" "anyth"
P2="$(q '[c["pattern"] for c in d["clusters"] if c["command"] == "app.ts"][0]')"
has   "  'page' and 'pages' still join one cluster, labelled with a whole word" "$P2" "login"
case "$P2" in *"pag,"*|*"pag"|*"pag "*) bad "  no 'pag' stem" "$P2";; *) ok "  no 'pag' stem";; esac

echo; echo "CONFIRMED CORRECTIONS GROUP BY THE COMMAND CORRECTED, NEVER BY THEIR WORDS"
# A reviewer's probe: the same command corrected in words that share nothing.
X="$T/words"; XS="$PD/$(slug "$X")"; mkdir -p "$X" "$XS"
"$PY" - "$XS/s.jsonl" "$X" <<'PY'
import json, sys
path, root = sys.argv[1:3]
rows = [('Bash', {'command': 'git push --force origin main'}, 'stop pushing to main'),
        ('Bash', {'command': 'git push -f'}, 'why did you force it, the remote history is gone now'),
        ('Edit', {'file_path': '/w/src/App.tsx'}, 'dude the layout is totally wrecked'),
        ('Edit', {'file_path': '/w/other/App.tsx'}, 'honestly this is on you'),
        ('Edit', {'file_path': '/w/src/Nav.tsx'}, 'what did you do to the router')]
with open(path, 'w') as f:
    for name, inp, text in rows:
        f.write(json.dumps({"type": "assistant", "cwd": root, "message": {"role": "assistant", "content": [
            {"type": "tool_use", "name": name, "input": inp}]}}) + '\n')
        f.write(json.dumps({"type": "user", "cwd": root, "message": {"role": "user", "content": text}}) + '\n')
PY
run --root "$X" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
XPUSH="$(q '",".join(c["id"] for c in d["candidates"] if c["command"] == "git push")')"
XAPP="$(q '",".join(c["id"] for c in d["candidates"] if c["tool"] == "Edit" and c["command"] == "App.tsx")')"
XNAV="$(q '",".join(c["id"] for c in d["candidates"] if c["command"] == "Nav.tsx")')"
chk "  (two push ids, two App.tsx ids, one Nav.tsx id)" "$(printf '%s;%s;%s' "$XPUSH" "$XAPP" "$XNAV" | tr ';,' '\n\n' | grep -c .)" 5
crun "$X" --json
chk "exit 0"                                     "$CODE" 0
printf '%s' "$OUT" >"$J"
chk "  two git push corrections sharing no word are ONE cluster; the same file name is one too" \
    "$(q 'sorted((c["tool"], c["command"], c["count"]) for c in d["clusters"])')" "[('Bash', 'git push', 2), ('Edit', 'App.tsx', 2)]"
chk "  every example of the push cluster is shown" "$(q '[len(c["examples"]) for c in d["clusters"] if c["command"] == "git push"]')" "[2]"
chk "  grouped by the command"                   "$(q 'sorted({c["grouped_by"] for c in d["clusters"]})')" "['command']"

echo; echo "CLAUDE CAN GROUP THE IDS ITSELF: --confirm 'label=id,id;label=id'"
XA1="${XAPP%%,*}"
run --root "$X" --projects-dir "$PD" --confirm "router breaks=$XA1,$XNAV;never force push=$XPUSH" --json
chk "exit 0"                                     "$CODE" 0
printf '%s' "$OUT" >"$J"
chk "  one cluster per label, across files and words" \
    "$(q 'sorted((c["pattern"], c["count"]) for c in d["clusters"])')" "[('never force push', 2), ('router breaks', 2)]"
chk "  marked as grouped by Claude's label"      "$(q 'sorted({c["grouped_by"] for c in d["clusters"]})')" "['label']"
chk "  a label over files says no single command" "$(q '[(c["tool"], c["command"]) for c in d["clusters"] if c["pattern"] == "router breaks"]')" "[('Edit', '')]"
run --root "$X" --projects-dir "$PD" --confirm "only one=$XNAV;never force push=$XPUSH" --json
printf '%s' "$OUT" >"$J"
chk "  a label of one still meets --min 2 only by its count" "$(q '[c["pattern"] for c in d["clusters"]]')" "['never force push']"
run --root "$X" --projects-dir "$PD" --confirm "$XAPP;never force push=$XPUSH" --json
printf '%s' "$OUT" >"$J"
chk "  an unlabelled group still clusters by command" \
    "$(q 'sorted((c["grouped_by"], c["count"]) for c in d["clusters"])')" "[('command', 2), ('label', 2)]"
run --root "$X" --projects-dir "$PD" --confirm "a=$XNAV;b=$XNAV,$XA1" --json
chk "  an id in two groups is refused: exit 2"   "$CODE" 2
chk "  and nothing on stdout"                    "$OUT" ""
run --root "$X" --projects-dir "$PD" --confirm "=$XPUSH" --json
chk "  an empty label is refused: exit 2"        "$CODE" 2
run --root "$X" --projects-dir "$PD" --confirm "x=" --json
chk "  a label with no ids is refused: exit 2"   "$CODE" 2
run --root "$X" --projects-dir "$PD" --confirm "x=0123456789:1" --json
chk "  an unknown id in a label is refused: exit 2" "$CODE" 2
run --root "$X" --projects-dir "$PD" --confirm "$(printf 'no \033[31m%s %s=' "$STRIPE" "$(printf 'w%.0s' $(seq 60))")$XPUSH" --json
chk "  a label holding a key and an escape: exit 0" "$CODE" 0
printf '%s' "$OUT" >"$J"
chk "  the label is cut to 40 characters"       "$(q 'len(d["clusters"][0]["pattern"]) <= 40')" True
chk "  no part of the key"                       "$(printf '%s' "$OUT" >"$T/l.out"; leaks "$T/l.out" "$STRIPE")" ""
chk "  no ESC"                                   "$(printf '%s' "$OUT" | LC_ALL=C grep -c "$(printf '\033')")" 0
run --root "$X" --projects-dir "$PD" --confirm "never force push=$XPUSH"
chk "text mode: exit 0"                          "$CODE" 0
has "  prints the label"                         "$OUT" "never force push  (2 times)"

echo; echo "A MESSAGE RECORDED IN TWO SESSION FILES COUNTS ONCE; ITS IDS STAY STABLE"
D="$T/dup"; DS="$PD/$(slug "$D")"; mkdir -p "$D" "$DS"
# dupline <file> <uuid|-> <session> <stamp> <text>: a tool call and a reply.
dupline() {
  "$PY" -c 'import json,sys
path, uid, sid, ts, text, root = sys.argv[1:7]
extra = {"sessionId": sid, "timestamp": ts}
if uid != "-": extra["uuid"] = uid
with open(path, "a") as f:
    f.write(json.dumps(dict({"type": "assistant", "cwd": root, "message": {"role": "assistant", "content": [
        {"type": "tool_use", "name": "Bash", "input": {"command": "git push --force"}}]}}, sessionId=sid)) + "\n")
    f.write(json.dumps(dict({"type": "user", "cwd": root, "message": {"role": "user", "content": text}}, **extra)) + "\n")' "$@" "$D"
}
dupline "$DS/orig-1.jsonl" u-1 orig-1 2026-01-01T00:00:00Z "no, never force push DUPCANARY"
run --root "$D" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
DID0="$(q 'd["candidates"][0]["id"]')"
# A resumed session copies the same line (same uuid) into a NEWER file.
dupline "$DS/resumed-2.jsonl" u-1 orig-1 2026-01-01T00:00:00Z "no, never force push DUPCANARY"
touch -t 203001010000 "$DS/resumed-2.jsonl"
run --root "$D" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
chk "  the copy is listed once"                  "$(q 'd["listed"]')" 1
chk "  and keeps the id it had before the copy appeared" "$(q 'd["candidates"][0]["id"]')" "$DID0"
DCOPY="$("$PY" -c 'import hashlib,sys; print(hashlib.sha1(b"resumed-2.jsonl").hexdigest()[:10] + ":2")')"
run --root "$D" --projects-dir "$PD" --confirm "$DID0,$DCOPY" --json
chk "  confirming both copies: exit 0 (the copy's id still resolves)" "$CODE" 0
printf '%s' "$OUT" >"$J"
chk "  one confirmed correction, not two"        "$(q 'd["confirmed"]')" 1
chk "  so it cannot reach --min 2"               "$(q 'len(d["clusters"])')" 0
run --root "$D" --projects-dir "$PD" --confirm "a=$DID0;b=$DCOPY" --json
chk "  two copies of one message in two labels: refused" "$CODE" 2
# No uuid: the same session, time and text is one message.
dupline "$DS/orig-3.jsonl" - orig-3 2026-02-01T00:00:00Z "stop pushing to main"
dupline "$DS/copy-4.jsonl" - orig-3 2026-02-01T00:00:00Z "stop pushing to main"
# Two DIFFERENT messages that read the same are two corrections.
dupline "$DS/orig-5.jsonl" u-5 orig-5 2026-03-01T00:00:00Z "stop pushing to main"
run --root "$D" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
chk "  no uuid: same session, time and text listed once; a different message kept" "$(q 'd["listed"]')" 3
chk "  the copies are counted"                   "$(q 'd["duplicates"]')" 2
crun "$D" --json
printf '%s' "$OUT" >"$J"
chk "  confirm all: one push cluster of 3 messages" "$(q '[(c["command"], c["count"]) for c in d["clusters"]]')" "[('git push', 3)]"

echo; echo "RECALL IS STRUCTURAL: CORRECTIONS NO KEYWORD LIST CAUGHT ARE STILL LISTED"
# A reviewer's fresh corrections that held none of the old marker words.
W="$T/wide"; WS="$PD/$(slug "$W")"; mkdir -p "$W" "$WS"
"$PY" - "$WS/s.jsonl" "$W" <<'PY'
import json, sys
path, root = sys.argv[1:3]
msgs = ["this is your fault, the deploy script worked fine before you touched it",
        "roll it back to how it was",
        "great, now the build is broken",
        "what have you done to the tests, half of them fail now",
        "bro the CSS is all messed up now, fix what you just did"]
with open(path, 'w') as f:
    for m in msgs:
        f.write(json.dumps({"type": "assistant", "cwd": root, "message": {"role": "assistant", "content": [
            {"type": "tool_use", "name": "Edit", "input": {"file_path": "/w/a.css"}}]}}) + '\n')
        f.write(json.dumps({"type": "user", "cwd": root, "message": {"role": "user", "content": m}}) + '\n')
PY
run --root "$W" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
chk "  all five are listed"                      "$(q 'd["listed"]')" 5
has "  'roll it back' among them"                "$(q '[c["text"] for c in d["candidates"]]')" "roll it back"
has "  'what have you done' among them"          "$(q '[c["text"] for c in d["candidates"]]')" "what have you done"

echo; echo "AT MOST 200 ROWS ARE LISTED, AND IT SAYS HOW MANY MORE"
M="$T/many"; MS="$PD/$(slug "$M")"; mkdir -p "$M" "$MS"
"$PY" - "$MS/s.jsonl" "$M" <<'PY'
import json, sys
path, root = sys.argv[1:3]
with open(path, 'w') as f:
    for i in range(250):
        f.write(json.dumps({"type": "assistant", "cwd": root, "message": {"role": "assistant", "content": [
            {"type": "tool_use", "name": "Bash", "input": {"command": "make t%d" % i}}]}}) + '\n')
        f.write(json.dumps({"type": "user", "cwd": root, "message": {"role": "user", "content": "reply %d" % i}}) + '\n')
PY
run --root "$M" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
chk "  200 listed, 50 more"                      "$(q '(d["listed"], len(d["candidates"]), d["more"])')" "(200, 200, 50)"
run --root "$M" --projects-dir "$PD"
has "  text mode says so"                        "$OUT" "50 more (only the first 200 are listed)"
chk "  text mode lists 200 rows"                 "$(printf '%s\n' "$OUT" | grep -c '^\[[0-9a-f]\{10\}:')" 200

echo; echo "AN ID FROM ANOTHER PROJECT IS REFUSED"
run --root "$M" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
MID="$(q 'd["candidates"][0]["id"]')"
run --root "$C" --projects-dir "$PD" --confirm "$MID" --json
chk "  exit 2"                                   "$CODE" 2
chk "  nothing on stdout"                        "$OUT" ""
run --root "$M" --projects-dir "$PD" --confirm "$MID" --min 1 --json
chk "  the same id in its own project is accepted" "$CODE" 0

echo; echo "--git: THIS REPO'S HISTORY, READ-ONLY, BOUNDED"
G="$T/gitrepo"; mkdir -p "$G"; REALGIT="$(command -v git)"
"$REALGIT" -C "$G" init -q && "$REALGIT" -C "$G" symbolic-ref HEAD refs/heads/main
# 5 000 commits through fast-import (seconds, not minutes). Oldest first:
# two fix commits to src/old.py that lie past the 2 000-commit bound, filler
# commits a day apart, then the recent ones the test is about.
"$PY" - "$STRIPE" <<'PY' | "$REALGIT" -C "$G" fast-import --quiet
import sys
stripe = sys.argv[1]
out = sys.stdout
recent = []
def c(msg, files, gap=86400):
    recent.append((msg, files, gap))
c('fix: empty cart crashes checkout', ['src/cart.py'])
c('fix(cart): empty cart total, key ' + stripe, ['src/cart.py'])
c('Fix cart rounding on empty cart', ['src/cart.py', 'tests/cart_test.py'])
c('Revert "feat: new checkout"', ['src/checkout.py'])
# a file and its test, the test sorting first: one row, code named first
c('fix: refund rounding', ['src/pay.py', 'src/a_pay_test.py'])
c('fix: refund twice', ['src/a_pay_test.py', 'src/pay.py'])
c('feat: add the banner', ['src/ui.py'], 600)
c('tweak the banner colour', ['src/ui.py'], 600)
c('adjust the banner spacing', ['src/ui.py'])
c('docs: usage', ['docs/use.md'])
c('docs: more usage', ['docs/use.md'])
# three files fixed together, but not by exactly the same commits: one row
for i in range(5):
    c('fix: install step %d' % i, ['install.sh', 'tests/install.test.sh', 'tests/install.expected'])
c('fix: install pacman', ['install.sh', 'tests/install.test.sh'])
# ten fixes to one hot file
for i in range(10):
    c('fix: hot path %d' % i, ['src/hot.py'])
# churn: 4 fixes among 40 commits, against 3 fixes out of 3
for i in range(36):
    c('feat: busy %d' % i, ['src/busy.py'])
for i in range(4):
    c('fix: busy %d' % i, ['src/busy.py'])
for i in range(3):
    c('fix: focused %d' % i, ['src/focused.py'])
# a docs-only row with more fixes than cart.py: still ranked after code
for i in range(5):
    c('fix: guide typo %d' % i, ['docs/guide.md'])
for k in range(1, 5):
    for i in range(2):
        c('fix: m%d %d' % (k, i), ['src/m%d.py' % k])
c('feat: step last', ['notes/n0.txt'])
n = 0
t = 946684800          # 2000-01-01
def commit(msg, files, ts):
    global n
    n += 1
    m = msg.encode()
    out.write('commit refs/heads/main\nmark :%d\ncommitter T <> %d +0000\ndata %d\n' % (n, ts, len(m)))
    out.write(msg + '\n')
    if n > 1:
        out.write('from :%d\n' % (n - 1))
    for f in files:
        body = '%s %d\n' % (f, n)
        out.write('M 100644 inline %s\ndata %d\n%s\n' % (f, len(body), body))
day = 86400
commit('fix: old bug in the parser', ['src/old.py'], t); t += day
commit('fix: old bug in the parser again', ['src/old.py'], t); t += day
for i in range(5000 - 2 - len(recent)):
    commit('feat: step %d' % i, ['notes/n%d.txt' % (i % 100)], t); t += day
for msg, files, gap in recent:
    commit(msg, files, t); t += gap
assert n == 5000, n
PY
chk "  (the scratch repo has 5 000 commits)"     "$("$REALGIT" -C "$G" rev-list --count main)" 5000
# A git shim on PATH: it records every call and refuses any subcommand
# but log, show and rev-parse.
SHIM="$T/shim"; mkdir -p "$SHIM"; : >"$T/gitcalls"; : >"$T/gitrefused"
cat >"$SHIM/git" <<SH
#!/bin/sh
sub=""; skip=0
for a in "\$@"; do
  if [ \$skip = 1 ]; then skip=0; continue; fi
  case "\$a" in -C|-c) skip=1;; -*) ;; *) sub="\$a"; break;; esac
done
echo "\$sub" >>"$T/gitcalls"
case "\$sub" in log|show|rev-parse) exec "$REALGIT" "\$@";; esac
echo "\$*" >>"$T/gitrefused"; echo "shim: refused git \$sub" >&2; exit 97
SH
chmod +x "$SHIM/git"
grun() { OUT="$(PATH="$SHIM:$PATH" "$PY" "$S" "$@" 2>"$T/err")"; CODE=$?; ERR="$(cat "$T/err")"; }
grun --root "$G" --projects-dir "$PD" --min 2
chk "without --git, git is never run"            "$(wc -l <"$T/gitcalls" | tr -d ' ')" 0
t0=$("$PY" -c 'import time;print(time.time())')
grun --root "$G" --projects-dir "$PD" --min 2 --git --json
el=$("$PY" -c 'import sys,time;print("%.1f" % (time.time() - float(sys.argv[1])))' "$t0")
chk "exit 0, under 5 s on 5 000 commits (took ${el}s)" "$CODE $(speed_under "$el" 5 && echo True || echo False)" "0 True"
chk "  nothing on stderr"                        "$ERR" ""
has "  git ran"                                  "$(cat "$T/gitcalls")" "log"
chk "  and only read-only subcommands"           "$(cat "$T/gitrefused")" ""
printf '%s' "$OUT" >"$J"
chk "  no sessions here, but the git rows still show" "$(q 'd["sessions"]')" 0
chk "  every row says source: git"               "$(q 'sorted({c["source"] for c in d["clusters"]})')" "['git']"
chk "  the rows, by file and count"              "$(q 'sorted((c["file"], c["count"]) for c in d["clusters"])')" \
    "[('docs/guide.md', 5), ('install.sh', 6), ('src/busy.py', 4), ('src/cart.py', 3), ('src/focused.py', 3), ('src/hot.py', 10), ('src/m1.py', 2), ('src/m2.py', 2), ('src/m3.py', 2), ('src/m4.py', 2), ('src/pay.py', 2), ('src/ui.py', 2)]"
chk "  three install files fixed by nearly the same commits are one row" \
    "$(q '[c["files"] for c in d["clusters"] if c["file"] == "install.sh"]')" "[['install.sh', 'tests/install.test.sh', 'tests/install.expected']]"
chk "  in a merged row the code comes before its test, though the test sorts first" \
    "$(q '[c["files"] for c in d["clusters"] if c["file"] == "src/pay.py"]')" "[['src/pay.py', 'src/a_pay_test.py']]"
chk "  ranked: 10 fixes first, then the install row" "$(q '[c["file"] for c in d["clusters"]][:2]')" "['src/hot.py', 'install.sh']"
chk "  3 fixes out of 3 touches outrank 4 fixes out of 40" \
    "$(q '[c["file"] for c in d["clusters"]].index("src/focused.py") < [c["file"] for c in d["clusters"]].index("src/busy.py")')" True
chk "  a docs-only row comes after every code row"  "$(q '[c["file"] for c in d["clusters"]][-1]')" "docs/guide.md"
chk "  a revert weighs 3, a fix 2, a follow-up 1" "$(q '[(c["file"], c["score"]) for c in d["clusters"] if c["file"] in ("src/hot.py", "src/ui.py")]')" "[('src/hot.py', 20), ('src/ui.py', 2)]"
chk "  only the last 2 000 commits are read"     "$(q 'd["commits_read"]')" 2000
hasnt "  nothing past the bound (src/old.py)"    "$OUT" "old.py"
hasnt "  two docs commits a day apart are not a pattern" "$OUT" "use.md"
hasnt "  the commit subject's key is redacted"   "$OUT" "$STRIPE"
chk "  no part of the key past its first 4 characters" "$(printf '%s' "$OUT" >"$T/g.out"; leaks "$T/g.out" "$STRIPE")" ""
has  "  the label is whole words from the subjects" "$(q '[c["pattern"] for c in d["clusters"] if c["file"] == "src/cart.py"][0]')" "cart, empty"
chk "  every example is at most 160 characters"  "$(q 'all(len(c["example"]) <= 160 for c in d["clusters"])')" True
grun --root "$G" --projects-dir "$PD" --min 1 --git --json
printf '%s' "$OUT" >"$J"
has "  at --min 1 the Revert shows"              "$(q '[c["file"] for c in d["clusters"]]')" "src/checkout.py"
grun --root "$G" --projects-dir "$PD" --min 2 --git
chk "text mode: exit 0"                          "$CODE" 0
has "  marks the source"                         "$OUT" "source: git"
chk "  prints the top 8 git rows"                "$(printf '%s\n' "$OUT" | grep -c 'source: git')" 8
has "  and says how many more"                   "$OUT" "4 more git rows (--json for all)"
chk "  still only read-only subcommands"         "$(cat "$T/gitrefused")" ""

echo; echo "--git: SESSION ROWS COME FIRST"
GS="$PD/$(slug "$G")"; mkdir -p "$GS"; place corrections.jsonl "$G" "$GS"
GIDS="$(allids "$G")"
grun --root "$G" --projects-dir "$PD" --confirm "$GIDS" --min 2 --git --json
printf '%s' "$OUT" >"$J"
chk "  the two session rows (2 each) sit above a git row of 10" \
    "$(q '[(c["source"], c["count"]) for c in d["clusters"]][:3]')" "[('session', 2), ('session', 2), ('git', 10)]"
grun --root "$G" --projects-dir "$PD" --confirm "$GIDS" --min 2 --git
chk "  text mode: the first row is a session row" "$(printf '%s\n' "$OUT" | grep -m1 'source:' | sed 's/ *source: \([a-z]*\).*/\1/')" "session"
rm -rf "$GS"

echo; echo "--git: A PROJECT INSIDE A BIGGER REPO READS ONLY ITS OWN FOLDER"
OUTER="$T/outer"; mkdir -p "$OUTER/proj" "$OUTER/other"
"$REALGIT" -C "$OUTER" init -q
for i in 1 2; do
  echo "$i" >"$OUTER/other/x.py"; "$REALGIT" -C "$OUTER" add -A
  "$REALGIT" -C "$OUTER" -c user.name=T -c user.email= commit -q -m "fix: outside $i"
  echo "$i" >"$OUTER/proj/y.py"; "$REALGIT" -C "$OUTER" add -A
  "$REALGIT" -C "$OUTER" -c user.name=T -c user.email= commit -q -m "fix: inside $i"
done
grun --root "$OUTER/proj" --projects-dir "$PD" --min 2 --git --json
printf '%s' "$OUT" >"$J"
chk "  only the project's own file"              "$(q '[c["files"] for c in d["clusters"]]')" "[['proj/y.py']]"
hasnt "  nothing from outside it"                "$OUT" "outside"

echo; echo "--git THAT FINDS NOTHING DOES NOT CALL GIT ROWS CORRECTIONS"
grun --root "$OUTER/proj" --projects-dir "$PD" --min 5 --git
has   "  says no pattern repeats"                "$OUT" "No pattern repeats 5 or more times"
hasnt "  not 'No correction repeats'"            "$OUT" "No correction repeats"

echo; echo "--git AND A FOLDER THAT IS NOT A GIT REPO"
grun --root "$C" --projects-dir "$PD" --confirm "$(allids "$C")" --min 1 --git --json
chk "exit 0"                                     "$CODE" 0
printf '%s' "$OUT" >"$J"
chk "  the session rows still show"              "$(q 'len(d["clusters"])')" 4
chk "  and it says there is no git history"      "$(q 'd["git"]')" "no git history"

echo; echo "--propose: EVIDENCE MUST EXIST, AND EVERY PROPOSAL IS LOGGED"
LOG="$P/.claude/.bendit-state/proposals.jsonl"
rm -rf "$P/.claude"
run --root "$P" --projects-dir "$PD" --json
printf '%s' "$OUT" >"$J"
ID1="$(q '[c["id"] for c in d["candidates"] if "force push to main" in c["text"]][0]')"
IDRM="$(q '[c["id"] for c in d["candidates"] if c["command"] == "rm"][0]')"
# prop <source> <layer> <evidence-json> -- one proposal as JSON
prop() { "$PY" -c 'import json,sys; print(json.dumps({"source": sys.argv[1], "pattern": "force push to main",
"layer": sys.argv[2], "proposal": "a guard: refuse git push --force to main", "evidence": json.loads(sys.argv[3])}))' "$@"; }
ev() { "$PY" -c 'import json,sys; print(json.dumps([{"id": sys.argv[1], "quote": sys.argv[2]}]))' "$1" "$2"; }
lines() { if [ -f "$LOG" ]; then grep -c . "$LOG"; else echo 0; fi; }
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev "$ID1" "don't force push to main")")"
chk "no .claude/ folder: the proposal is checked (exit 0)" "$CODE" 0
has "  ...and it says it could not be logged"   "$ERR" "could not be logged"
chk "  ...and no .claude/ is created"           "$([ -e "$P/.claude" ] && echo created || echo none)" none
mkdir -p "$P/.claude"
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev "$ID1" "don't force push to main")")"
chk "a quote that IS in the reply it names: exit 0" "$CODE" 0
has "  ...logged under a proposal id"           "$OUT" "logged p-"
chk "  ...one line in proposals.jsonl, beside the fire log" "$(lines)" 1
chk "  ...the entry: proposed, its source, layer and evidence" \
    "$("$PY" -c 'import json,sys; x=json.loads(open(sys.argv[1]).read().splitlines()[-1])
print(x["kind"], x["outcome"], x["source"], x["layer"], x["evidence"][0]["id"] == sys.argv[2], x["evidence"][0]["quote"], bool(x["ts"]))' "$LOG" "$ID1")" \
    "proposal proposed session guard True don't force push to main True"
PID="$(grep -o 'p-[0-9a-f]\{10\}' <<<"$OUT" | head -1)"
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev "$ID1" "git push")")"
chk "quoting the COMMAND the reply corrected: exit 0" "$CODE" 0
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev "$ID1" "DON'T   force PUSH to main")")"
chk "case and spacing do not matter: exit 0"   "$CODE" 0
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev "$ID1" "don't force push to main. I told you…")")"
chk "a quote ending in the listing's cut mark: exit 0" "$CODE" 0
n0=$(lines)
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev "$ID1" "please stop force pushing everything")")"
chk "a PARAPHRASE the reply never said: refused (exit 2)" "$CODE" 2
has "  ...and says the quote is not in that reply" "$OUT" "the quote is not in reply $ID1"
chk "  ...and the refusal is logged too"       "$(lines)" $((n0 + 1))
chk "  ...as refused, with why"                "$("$PY" -c 'import json,sys; x=json.loads(open(sys.argv[1]).read().splitlines()[-1]); print(x["outcome"], "not in reply" in x["why"])' "$LOG")" "refused True"
RPID="$(grep -o 'p-[0-9a-f]\{10\}' <<<"$OUT" | head -1)"
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev "$ID1" "never delete the build output by hand")")"
chk "a real quote under the WRONG reply's id: refused" "$CODE" 2
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev "$IDRM" "never delete the build output by hand")")"
chk "  CONTROL: the same quote under its own id: exit 0" "$CODE" 0
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev 0123456789:1 "don't force push to main")")"
chk "an id that is no reply here: refused"     "$CODE" 2
has "  ...and says so"                         "$OUT" "is not a reply in this project"
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard "$(ev "$ID1" "no")")"
chk "a quote too short to mean anything ('no'): refused" "$CODE" 2
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard '[{"quote": "force push to main"}]')"
chk "a session quote with no id: refused"      "$CODE" 2
run --root "$P" --projects-dir "$PD" --propose "$(prop session magic "$(ev "$ID1" "don't force push to main")")"
chk "a layer that is not on the ladder: refused" "$CODE" 2
run --root "$P" --projects-dir "$PD" --propose "$(prop session guard '[]')"
chk "no evidence at all: refused"              "$CODE" 2
n0=$(lines)
run --root "$P" --projects-dir "$PD" --propose '{"source": "session", "evidence": ['
chk "proposals that are not JSON: exit 2"      "$CODE" 2
chk "  ...and nothing is logged"               "$(lines)" "$n0"
OUT="$(prop session guard "$(ev "$ID1" "don't force push to main")" | "$PY" "$S" --root "$P" --projects-dir "$PD" --propose - 2>"$T/err")"; CODE=$?
chk "--propose - reads the proposals from stdin: exit 0" "$CODE" 0
# Two proposals in one call: one holds, one does not -> exit 2, both logged.
n0=$(lines)
both="[$(prop session guard "$(ev "$ID1" "don't force push to main")"),$(prop session guard "$(ev "$ID1" "invented words")")]"
run --root "$P" --projects-dir "$PD" --propose "$both"
chk "two proposals, one unfounded: exit 2"     "$CODE" 2
chk "  ...and both are logged, each with its outcome" "$(lines)" $((n0 + 2))

echo; echo "--propose with source: git -- the quote must be a commit subject here"
mkdir -p "$G/.claude"; : >"$T/gitrefused"
GLOG="$G/.claude/.bendit-state/proposals.jsonl"
gev() { "$PY" -c 'import json,sys; e={"quote": sys.argv[1]}
if len(sys.argv) > 2: e["file"] = sys.argv[2]
print(json.dumps([e]))' "$@"; }
grun --root "$G" --projects-dir "$PD" --propose "$(prop git structure "$(gev "fix: empty cart crashes checkout" src/cart.py)")"
chk "a real commit subject, on the file it names: exit 0" "$CODE" 0
grun --root "$G" --projects-dir "$PD" --propose "$(prop git structure "$(gev "empty cart crashes")")"
chk "part of a real subject, no file named: exit 0" "$CODE" 0
grun --root "$G" --projects-dir "$PD" --propose "$(prop git structure "$(gev "fix: the wallet explodes")")"
chk "a subject no commit has: refused"         "$CODE" 2
has "  ...and says so"                         "$OUT" "is not a commit subject"
grun --root "$G" --projects-dir "$PD" --propose "$(prop git structure "$(gev "fix: hot path 3" src/cart.py)")"
chk "a real subject, but not of the file named: refused" "$CODE" 2
grun --root "$G" --projects-dir "$PD" --propose "$(prop git structure "$(gev "fix: old bug in the parser" src/old.py)")"
chk "a subject past the 2 000-commit bound: refused" "$CODE" 2
grun --root "$G" --projects-dir "$PD" --propose "$(prop git structure "$(gev "fix(cart): empty cart total, key $STRIPE" src/cart.py)")"
chk "a subject that held a key matches, redacted on both sides: exit 0" "$CODE" 0
hasnt "  ...and the key is not in the log"     "$(cat "$GLOG")" "$STRIPE"
hasnt "  ...nor printed"                       "$OUT" "$STRIPE"
chk "  git ran only read-only subcommands"     "$(cat "$T/gitrefused")" ""
chk "  every git proposal logged (6)"          "$(grep -c . "$GLOG")" 6

echo; echo "--outcome: what the person decided, for proposals that held"
run --root "$P" --projects-dir "$PD" --outcome "$PID=accepted"
chk "an outcome for a logged proposal: exit 0" "$CODE" 0
chk "  ...logged"                              "$("$PY" -c 'import json,sys; x=json.loads(open(sys.argv[1]).read().splitlines()[-1]); print(x["kind"], x["id"] == sys.argv[2], x["outcome"])' "$LOG" "$PID")" "outcome True accepted"
n0=$(lines)
run --root "$P" --projects-dir "$PD" --outcome "$PID=declined"
chk "a second outcome for the same proposal: refused" "$CODE" 2
run --root "$P" --projects-dir "$PD" --outcome "$RPID=accepted"
chk "an outcome for a REFUSED proposal: refused" "$CODE" 2
run --root "$P" --projects-dir "$PD" --outcome "p-0123456789=accepted"
chk "an outcome for an id never proposed: refused" "$CODE" 2
run --root "$P" --projects-dir "$PD" --outcome "$PID=shipped"
chk "an outcome word that is not accepted/declined: refused" "$CODE" 2
chk "  ...and none of these was logged"        "$(lines)" "$n0"

echo; echo "THE PROPOSAL LOG IS BOUNDED: AT 1 MiB IT IS ROTATED TO .1"
"$PY" -c 'import sys; open(sys.argv[1], "a").write(("{\"kind\": \"filler\"}" + " " * 200 + "\n") * 5300)' "$LOG"
big=$(wc -c <"$LOG" | tr -d ' ')
run --root "$P" --projects-dir "$PD" --propose "$(prop session prose "$(ev "$IDRM" "never delete the build output")")"
chk "a proposal on a log over 1 MiB: exit 0"     "$CODE" 0
chk "  ...the old log is now proposals.jsonl.1, whole" "$(wc -c <"$LOG.1" | tr -d ' ')" "$big"
chk "  ...and the new log holds just that proposal" "$(lines)" 1
n0=$(lines)
run --root "$P" --projects-dir "$PD" --outcome "$PID=declined"
chk "  ...a proposal rotated out can no longer get an outcome" "$CODE" 2
has "  ...because it is no longer in the log"   "$ERR" "is not a logged proposal"

echo; echo "THE PROPOSAL LOG IS BENDIT STATE: THE GUARDS REFUSE WRITES TO IT"
bp() { "$PY" -c 'import json,sys; print(json.dumps({"tool_name": "Bash", "tool_input": {"command": sys.argv[1]}, "cwd": sys.argv[2]}))' "$1" "$P"; }
chk "Bash: appending to proposals.jsonl is refused" \
    "$(bp "echo '{}' >> .claude/.bendit-state/proposals.jsonl" | "$PY" "$SD/block-dangerous-bash.py" >/dev/null 2>&1; echo $?)" 2
chk "Write: proposals.jsonl is refused" \
    "$("$PY" -c 'import json,sys; print(json.dumps({"tool_name": "Write", "tool_input": {"file_path": sys.argv[1], "content": "{}"}, "cwd": sys.argv[2]}))' "$LOG" "$P" | "$PY" "$SD/path-contracts.py" >/dev/null 2>&1; echo $?)" 2
# The documented call: the JSON as ONE single-quoted argument, an apostrophe
# written \u0027. (A heredoc into python3 is read by the Bash guard as program
# text, and a quote naming `git push` is then refused as a push one-liner.)
SQ="$(prop session guard "$(ev "$ID1" "don't force push to main")" | sed "s/'/\\\\u0027/g")"
chk "CONTROL: the documented --propose call (one single-quoted JSON argument) is allowed by the Bash guard" \
    "$(bp "python3 \"\${CLAUDE_PLUGIN_ROOT}/scripts/suggest-guards.py\" --min 2 --propose '$SQ'" | "$PY" "$SD/block-dangerous-bash.py" >/dev/null 2>&1; echo $?)" 0
run --root "$P" --projects-dir "$PD" --propose "$SQ"
chk "  ...and that JSON (an apostrophe as \\u0027) holds: exit 0" "$CODE" 0

echo; echo "IT NEVER WRITES"
before="$(cd "$T" && /usr/bin/find . -print | sort | cksum)"
run --root "$P" --projects-dir "$PD"
run --root "$P" --projects-dir "$PD" --json
crun "$P" --min 1
PATH="$SHIM:$PATH" "$PY" "$S" --root "$G" --projects-dir "$PD" --git >/dev/null 2>&1
after="$(cd "$T" && /usr/bin/find . -print | sort | cksum)"
chk "no file created or removed under the fixtures (err capture aside)" "$before" "$after"

if [ -z "$PY_GIVEN" ] && [ -x /usr/bin/python3 ]; then
  echo; echo "=== again under /usr/bin/python3 ($(/usr/bin/python3 -V 2>&1))"
  PY=/usr/bin/python3 bash "$0" || { fail=$((fail+1)); printf '  FAIL  the suite under /usr/bin/python3\n'; }
fi
echo; echo "suggest-guards.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
