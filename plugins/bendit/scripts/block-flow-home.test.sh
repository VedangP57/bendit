#!/usr/bin/env bash
# block-flow-home.py: no file tool reads or writes bendit-flow's home.
# Each case asserts the exit code, and the snapshot keeps every reason it gave.
# HOME and BENDIT_FLOW_HOME are temp folders, so nothing real is read or named.
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
H="$SD/block-flow-home.py"
PY="${PYTHON:-python3}"
pass=0; fail=0
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
T="$(cd "$T" && pwd -P)"
. "$SD/expect.sh"
expect_init "$SD/block-flow-home.expected"
expect_scrub_dir "$T" '<tmp>'

U="$T/user"                      # the fake HOME
FH="$U/.bendit-flow"             # its default bendit-flow home
OTHER="$T/elsewhere-home"        # a BENDIT_FLOW_HOME outside HOME
REPO="$U/proj"
mkdir -p "$FH" "$U/.bendit-flow-dev" "$OTHER" "$REPO/.bendit-flow/feat-x" "$T/links"
ln -s "$FH" "$T/links/h"

# p <tool> <cwd> [key value]... -- a PreToolUse payload; json is built by python
# (bash 3.2 brace-expands some quoted JSON inside $( )).
p() {
  local tool="$1" cwd="$2"; shift 2
  "$PY" -c 'import json,sys; a=sys.argv[3:]; print(json.dumps({"tool_name": sys.argv[1], "cwd": sys.argv[2], "tool_input": dict(zip(a[::2], a[1::2]))}))' "$tool" "$cwd" "$@"
}
# chk <want> <label> <payload> [env...]
chk() {
  local want="$1" label="$2" payload="$3"; shift 3
  local got
  printf '%s' "$payload" > "$T/payload"
  env HOME="$U" BENDIT_FLOW_HOME= "$@" "$PY" "$H" < "$T/payload" >/dev/null 2>"$T/err"; got=$?
  expect_capture "$label" env HOME="$U" BENDIT_FLOW_HOME= "$@" "$PY" "$H" < "$T/payload"
  if [ "$got" = "$want" ] && { [ "$want" = 0 ] || grep -q 'bendit' "$T/err"; }; then
    printf '  ok    %s\n' "$label"; pass=$((pass+1))
  else
    printf '  FAIL  %s (exit %s, wanted %s)\n' "$label" "$got" "$want"; sed 's/^/        /' "$T/err"; fail=$((fail+1))
  fi
}

echo "--- writes into the home (N-1: the opt-ins and the key)"
chk 2 "Write ~/.bendit-flow/.env (turning an opt-in on)" "$(p Write "$REPO" file_path '~/.bendit-flow/.env' content AUTO_APPROVE=true)"
chk 2 "Write the home's .env, absolute"    "$(p Write "$REPO" file_path "$FH/.env" content x)"
chk 2 "Write token.key"                     "$(p Write "$REPO" file_path "$FH/token.key" content 00)"
chk 2 "Edit bendit-flow.db"                 "$(p Edit "$REPO" file_path "$FH/bendit-flow.db" old_string a new_string b)"
chk 2 "MultiEdit in the home"               "$(p MultiEdit "$REPO" file_path "$FH/.env")"
chk 2 "NotebookEdit in the home"            "$(p NotebookEdit "$REPO" notebook_path "$FH/n.ipynb" new_source x)"
chk 2 "Write in the dev home"               "$(p Write "$REPO" file_path "$U/.bendit-flow-dev/.env" content x)"
chk 2 "Write through \$HOME"                "$(p Write "$REPO" file_path '$HOME/.bendit-flow/.env' content x)"
chk 2 "Write through \${HOME}"              "$(p Write "$REPO" file_path '${HOME}/.bendit-flow/token.key' content x)"
chk 2 "Write in BENDIT_FLOW_HOME"           "$(p Write "$REPO" file_path "$OTHER/.env" content x)" BENDIT_FLOW_HOME="$OTHER"
chk 2 "Write through \$BENDIT_FLOW_HOME"    "$(p Write "$REPO" file_path '$BENDIT_FLOW_HOME/.env' content x)" BENDIT_FLOW_HOME="$OTHER"
chk 2 "Write relative, ../.bendit-flow"     "$(p Write "$REPO" file_path ../.bendit-flow/.env content x)"
chk 2 "Write relative from inside the home" "$(p Write "$FH" file_path .env content x)"
chk 2 "Write through a symlink to the home" "$(p Write "$REPO" file_path "$T/links/h/.env" content x)"

echo "--- reads of the home (N-2: the key and the encrypted tokens)"
chk 2 "Read ~/.bendit-flow/token.key"       "$(p Read "$REPO" file_path '~/.bendit-flow/token.key')"
chk 2 "Read bendit-flow.db"                 "$(p Read "$REPO" file_path "$FH/bendit-flow.db")"
chk 2 "Read the .env"                       "$(p Read "$REPO" file_path "$FH/.env")"
chk 2 "NotebookRead in the home"            "$(p NotebookRead "$REPO" notebook_path "$FH/n.ipynb")"
chk 2 "Read through a symlink to the home"  "$(p Read "$REPO" file_path "$T/links/h/token.key")"
chk 2 "Grep in the home"                    "$(p Grep "$REPO" pattern enc:v1 path "$FH")"
chk 2 "Grep above the home searches it too" "$(p Grep "$REPO" pattern enc:v1 path "$U")"
chk 2 "Grep with no path, cwd in the home"  "$(p Grep "$FH" pattern x)"
chk 2 "Grep whose glob reaches the home"    "$(p Grep "$REPO" pattern x path '~' glob '.b*-flow/*')"
chk 2 "Glob ~/.b*-flow/*"                   "$(p Glob "$REPO" pattern '~/.b*-flow/*')"
chk 2 "Glob **/token.key from HOME"         "$(p Glob "$REPO" pattern '**/token.key' path "$U")"
chk 2 "Glob with an absolute pattern"       "$(p Glob "$REPO" pattern "$U/.bendit-flo?/*.db")"

echo "--- round 3: letter case (macOS ignores it) and braces"
chk 2 "Read ~/.BENDIT-FLOW/token.key"       "$(p Read "$REPO" file_path '~/.BENDIT-FLOW/token.key')"
chk 2 "Write ~/.Bendit-Flow/.env"           "$(p Write "$REPO" file_path '~/.Bendit-Flow/.env' content AUTO_APPROVE=true)"
chk 2 "Grep with path ~/.BENDIT-FLOW"       "$(p Grep "$REPO" pattern enc:v1 path '~/.BENDIT-FLOW')"
chk 2 "Glob **/token.key in ~/.Bendit-flow" "$(p Glob "$REPO" pattern '**/token.key' path '~/.Bendit-flow')"
chk 2 "Glob with braces into the home"      "$(p Glob "$REPO" pattern '~/.bendit-{flow,x}/*')"
chk 2 "Read with braces into the home"      "$(p Read "$REPO" file_path '~/.bendit-flow{,}/token.key')"
chk 0 "CONTROL: Glob with braces in the repo" "$(p Glob "$REPO" pattern '{src,lib}/**/*.ts')"
chk 0 "CONTROL: Read ~/PROJ (another case)" "$(p Read "$REPO" file_path '~/PROJ/README.md')"

echo "--- round 4: braces past the cap are judged as a wildcard, not refused for size"
BIG="$("$PY" -c 'print(",".join("d%d" % i for i in range(300)))')"
# Through a variable: bash 3.2 would brace-expand the quoted text inside $( ).
PAT="~/{.bendit-flow,$BIG}/*"
chk 2 "Glob, braces past the cap, the home among them" "$(p Glob "$REPO" pattern "$PAT")"
PAT="src/{$BIG}/*.ts"
chk 0 "CONTROL: Glob, braces past the cap, in the repo" "$(p Glob "$REPO" pattern "$PAT")"

echo "--- everything else is allowed"
chk 0 "Read a repo file"                    "$(p Read "$REPO" file_path "$REPO/src/a.ts")"
chk 0 "Write a repo file"                   "$(p Write "$REPO" file_path src/a.ts content x)"
chk 0 "a repo's own .bendit-flow run folder" "$(p Write "$REPO" file_path "$REPO/.bendit-flow/feat-x/plan.md" content x)"
chk 0 "Grep the repo for the store's name"  "$(p Grep "$REPO" pattern bendit-flow.db path src)"
chk 0 "Grep with no path, in the repo"      "$(p Grep "$REPO" pattern bendit-flow-token-key)"
chk 0 "Glob **/*.ts in the repo"            "$(p Glob "$REPO" pattern '**/*.ts')"
chk 0 "a file merely named .bendit-flow.md" "$(p Read "$REPO" file_path "$REPO/.bendit-flow.md")"
chk 0 "a tool it does not judge"            "$(p Task "$REPO" prompt x)"

echo "--- a search rooted at / (final review, Important 2)"
# _inside(home, "/") compared against "//", so a Grep rooted at the root
# walked into the home while one rooted at ~ was refused.
chk 2 "Grep rooted at /"                    "$(p Grep "$REPO" pattern enc:v1 path '/')"
chk 2 "Glob rooted at /"                    "$(p Glob "$REPO" pattern '**/token.key' path '/')"
chk 2 "Grep rooted at //"                   "$(p Grep "$REPO" pattern enc:v1 path '//')"
chk 0 "CONTROL: Grep rooted at the project" "$(p Grep "$REPO" pattern enc:v1 path "$REPO")"

echo "--- it fails closed"
chk 2 "junk stdin"                          'not json'
chk 2 "payload is a list"                   '[1]'
chk 2 "tool_input is a string"              '{"tool_name":"Read","tool_input":"x"}'
chk 2 "Read with no file_path"              "$(p Read "$REPO")"
chk 2 "a variable it cannot expand"         "$(p Read "$REPO" file_path '$NOT_SET_ANYWHERE/x')"
chk 2 "Grep with no path and no cwd"        '{"tool_name":"Grep","tool_input":{"pattern":"x"}}'

expect_verify || fail=$((fail+1))
echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
