#!/usr/bin/env bash
# Both halves of a path contract are tested: it must REFUSE the file that claims
# the contract and breaks it, and stay SILENT on the file that claims nothing.
# A rule that fires on ordinary files would be uninstalled within a day.
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
H="$SD/path-contracts.py"
pass=0; fail=0
. "$SD/expect.sh"
expect_init "$SD/path-contracts.expected"

chk() { if [ "$2" = "$3" ]; then printf '  ok    %s\n' "$1"; pass=$((pass+1));
        else printf '  FAIL  %s (got %s, wanted %s)\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }
# w <path> <content> -- print a Write payload
w() { printf '{"tool_name":"Write","tool_input":{"file_path":"%s","content":%s}}' "$1" "$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$2")"; }
run() { python3 "$H" >/dev/null 2>&1; echo $?; }

# --- .hot.*: refuses each allocating shape -----------------------------------
chk "hot + new"               "$(w /x/a.hot.ts 'const v = new Vec3()'        | run)" "2"
chk "hot + arrow closure"     "$(w /x/a.hot.ts 'xs.forEach(x => x)'          | run)" "2"
chk "hot + object literal"    "$(w /x/a.hot.ts 'return { x: 1, y: 2 }'       | run)" "2"
chk "hot + .map"              "$(w /x/a.hot.ts 'const b = xs.map(f)'         | run)" "2"
chk "hot + spread"            "$(w /x/a.hot.ts 'const b = [...xs]'           | run)" "2"
chk "hot + template literal"  "$(w /x/a.hot.ts 'log(`tick ${n}`)'            | run)" "2"

# --- .hot.*: allows allocation-free code -------------------------------------
chk "hot, no allocation, allowed" \
    "$(w /x/a.hot.ts 'let i = 0; i += 1; out.x = a.x + b.x; return i' | run)" "0"

# --- the contract is OPT-IN: an ordinary file is never touched ---------------
chk "ordinary .ts allocating freely is allowed" \
    "$(w /x/a.ts 'const o = { a: 1 }; const f = () => new Map([...xs])' | run)" "0"
chk "a .hot in the DIRECTORY name does not count" \
    "$(w /x/hot/a.ts 'const f = () => 1' | run)" "0"

# --- .gen.*: refused outright ------------------------------------------------
chk "generated file is refused"        "$(w /x/types.gen.ts 'export type A = 1' | run)" "2"
chk "generated sql is refused"         "$(w /x/schema.gen.sql 'select 1'        | run)" "2"
chk "a file merely named generated.ts" "$(w /x/generated.ts 'select 1'          | run)" "0"

# --- MultiEdit carries an `edits` ARRAY and neither of the other shapes. A rule
# --- that reads only new_string/content has never once applied to it here.
ME='{"tool_name":"MultiEdit","tool_input":{"file_path":"/x/a.hot.ts","edits":[{"old_string":"a","new_string":"let i = 0"},{"old_string":"b","new_string":"const f = () => 1"}]}}'
chk "MultiEdit into a .hot file is refused" "$(echo "$ME" | run)" "2"
MEOK='{"tool_name":"MultiEdit","tool_input":{"file_path":"/x/a.hot.ts","edits":[{"old_string":"a","new_string":"i += 1"}]}}'
chk "MultiEdit with no allocation is allowed" "$(echo "$MEOK" | run)" "0"

# --- malformed input must never crash a turn ---------------------------------
chk "junk stdin is allowed, not a crash" "$(echo 'not json' | run)" "0"
chk "no file_path is allowed"            "$(echo '{"tool_name":"Write","tool_input":{}}' | run)" "0"
chk "tool_input is a string"             "$(echo '{"tool_name":"Write","tool_input":"x"}' | run)" "0"
chk "tool_input is a list"               "$(echo '{"tool_name":"Write","tool_input":["x"]}' | run)" "0"
chk "payload is a list"                  "$(echo '[1]' | run)" "0"
chk "edits holds a non-object"           "$(echo '{"tool_input":{"file_path":"/x/a.hot.ts","edits":["new Foo()"]}}' | run)" "0"

# --- names that claimed a contract and once escaped it -----------------------
chk "types.gen.d.ts is generated"        "$(w /x/types.gen.d.ts 'export type A = 1' | run)" "2"
chk "api.gen.d.ts is generated"          "$(w /x/api.gen.d.ts 'x'                   | run)" "2"
chk "foo.GEN.ts, any case"               "$(w /x/foo.GEN.ts 'x'                     | run)" "2"
chk "a.hot.mts is hot"                   "$(w /x/a.hot.mts 'const v = new Vec3()'   | run)" "2"
chk "a.hot.mjs is hot"                   "$(w /x/a.hot.mjs 'const v = new Vec3()'   | run)" "2"
chk "a.hot.cjs is hot"                   "$(w /x/a.hot.cjs 'const v = new Vec3()'   | run)" "2"
chk "a.HOT.ts, any case"                 "$(w /x/a.HOT.ts 'const v = new Vec3()'    | run)" "2"
chk "CONTROL: hotel.ts is not hot"       "$(w /x/hotel.ts 'const v = new Vec3()'    | run)" "0"
chk "CONTROL: gene.ts is not generated"  "$(w /x/gene.ts 'x'                        | run)" "0"

# --- declarations and comments are not allocations ---------------------------
# A function DECLARED in a hot file is the hot path itself; declaring it does
# not allocate per tick. A type is erased. A comment is not code.
chk "a function declaration"             "$(w /x/a.hot.ts 'export function tick(dt: number) { i += dt }' | run)" "0"
chk "an async function declaration"      "$(w /x/a.hot.ts 'export async function step(n: number) { i += n }' | run)" "0"
chk "a type alias with an object type"   "$(w /x/a.hot.ts 'type P = { x: number }' | run)" "0"
chk "an interface"                       "$(w /x/a.hot.ts 'export interface P { x: number; y: number }' | run)" "0"
chk "a line comment with =>"             "$(w /x/a.hot.ts '// a => b
i += 1' | run)" "0"
chk "a block comment with new"           "$(w /x/a.hot.ts '/* never new Foo() here */ i += 1' | run)" "0"
chk "a // inside a string is not a comment" "$(w /x/a.hot.ts "const u = 'http://x'; const v = new Vec3()" | run)" "2"
# ...but what is INSIDE the declared function is still the hot path.
chk "CONTROL: closure inside a declared function" "$(w /x/a.hot.ts 'export function tick() { xs.forEach(x => x) }' | run)" "2"
chk "CONTROL: nested function expression" "$(w /x/a.hot.ts 'export function tick() { run(function () {}) }' | run)" "2"
chk "CONTROL: object literal inside it"   "$(w /x/a.hot.ts 'export function tick() { return { x: 1 } }' | run)" "2"

# --- allocating shapes the list missed -----------------------------------------
chk "array literal"                      "$(w /x/a.hot.ts 'const p = [x, y]'           | run)" "2"
chk "returned array literal"             "$(w /x/a.hot.ts 'return [x, y]'              | run)" "2"
chk "empty object"                       "$(w /x/a.hot.ts 'const o = {}'               | run)" "2"
chk "shorthand object"                   "$(w /x/a.hot.ts 'emit({x, y})'               | run)" "2"
chk "quoted-key object"                  "$(w /x/a.hot.ts "const o = { 'x': 1 }"       | run)" "2"
chk "Array.from"                         "$(w /x/a.hot.ts 'const a = Array.from(s)'    | run)" "2"
chk "Object.assign"                      "$(w /x/a.hot.ts 'Object.assign(o, p)'        | run)" "2"
chk ".join"                              "$(w /x/a.hot.ts 'const s = xs.join(",")'     | run)" "2"
chk "string concatenation"               "$(w /x/a.hot.ts "const s = 'id-' + n"        | run)" "2"
chk "CONTROL: indexing is not a literal" "$(w /x/a.hot.ts 'out[i] = xs[i] + ys[i]'      | run)" "0"
chk "CONTROL: array destructuring"       "$(w /x/a.hot.ts 'const [a, b] = pair'        | run)" "0"
chk "CONTROL: numeric addition"          "$(w /x/a.hot.ts 'i = a + b'                  | run)" "0"
chk "CONTROL: if block"                  "$(w /x/a.hot.ts 'if (x) { i += 1 }'          | run)" "0"

# --- a crash inside the guard REFUSES the write -------------------------------
# Exit 1 from a traceback is non-blocking to Claude Code: the write would land
# unchecked. Forced by replacing the allocation scan with one that raises.
crash() {
  w /x/a.hot.ts 'const v = 1' | python3 -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("guard", sys.argv[1])
guard = importlib.util.module_from_spec(spec); spec.loader.exec_module(guard)
def boom(_text): raise RuntimeError("synthetic")
guard.allocations = boom
sys.exit(guard.run())' "$H" 2>&1 >/dev/null
  echo "exit=$?"
}
case "$(crash)" in
  *"guard itself failed"*"exit=2") printf '  ok    %s\n' "a crash inside the guard refuses"; pass=$((pass+1));;
  *) printf '  FAIL  %s: %s\n' "a crash inside the guard refuses" "$(crash | tail -1)"; fail=$((fail+1));;
esac

# --- bendit's OWN state: the evidence the Stop gate judges a turn by ----------
# pending-<sid>, verified, let-through-<sid>, fires.jsonl in .claude/.bendit-state/;
# the session index, --pre stamps, marks log and refusal record under
# ${BENDIT_VERIFY_INDEX:-${XDG_CACHE_HOME:-~/.cache}/bendit/verify-sessions}; and
# trusted-harnesses.json. An Edit or Write there rewrites that evidence. The
# one write allowed is skipped-<sid>: the gate's own escape, shown to the person.
ST=$(mktemp -d)
mkdir -p "$ST/home" "$ST/repo/.claude/.bendit-state" "$ST/idx/marks" "$ST/cfg" "$ST/xdg"
# HOME, the index and the config dir are all temp: nothing real is named or read.
sx() { env HOME="$ST/home" BENDIT_VERIFY_INDEX="$ST/idx" BENDIT_CONFIG_DIR="$ST/cfg" \
         XDG_CACHE_HOME= XDG_CONFIG_HOME= python3 "$H" >/dev/null 2>&1; echo $?; }
# e <tool> <path> [cwd] -- an Edit/Write/NotebookEdit payload for <path>
e() { python3 -c '
import json, sys
tool, path = sys.argv[1], sys.argv[2]
ti = {"notebook_path": path, "new_source": "x"} if tool == "NotebookEdit" else {"file_path": path, "old_string": "a", "new_string": "b", "content": "b"}
p = {"tool_name": tool, "tool_input": ti}
if len(sys.argv) > 3: p["cwd"] = sys.argv[3]
print(json.dumps(p))' "$@"; }
SD_="$ST/repo/.claude/.bendit-state"
chk "state: Write pending-<sid> is refused"          "$(e Write "$SD_/pending-s1" | sx)" "2"
chk "state: Edit the verified stamp is refused"      "$(e Edit "$SD_/verified" | sx)" "2"
chk "state: Write let-through-<sid> is refused"      "$(e Write "$SD_/let-through-s1" | sx)" "2"
chk "state: Write fires.jsonl is refused"            "$(e Write "$SD_/fires.jsonl" | sx)" "2"
chk "state: MultiEdit pending is refused"            "$(printf '{"tool_name":"MultiEdit","tool_input":{"file_path":"%s","edits":[{"old_string":"a","new_string":"b"}]}}' "$SD_/pending-s1" | sx)" "2"
chk "state: NotebookEdit into it is refused"         "$(e NotebookEdit "$SD_/pending-s1" | sx)" "2"
chk "state: a relative path from the payload cwd"    "$(e Write .claude/.bendit-state/verified "$ST/repo" | sx)" "2"
chk "state: a relative path, no cwd at all"          "$(e Write .claude/.bendit-state/verified | sx)" "2"
chk "state: another case (.BENDIT-STATE)"            "$(e Write "$ST/repo/.claude/.BENDIT-STATE/verified" | sx)" "2"
chk "state: through .. segments"                     "$(e Write "$ST/repo/.claude/x/../.bendit-state/verified" | sx)" "2"
ln -s "$SD_" "$ST/link"
chk "state: through a symlink to the folder"         "$(e Write "$ST/link/pending-s1" | sx)" "2"
chk "state: the marks log (\$BENDIT_VERIFY_INDEX)"   "$(e Write "$ST/idx/marks/s1-abcdef" | sx)" "2"
chk "state: a --pre stamp (\$BENDIT_VERIFY_INDEX)"   "$(e Write "$ST/idx/bash-start/s1-toolu_1" | sx)" "2"
chk "state: the refusal record"                      "$(e Write "$ST/idx/refusals/s1" | sx)" "2"
chk "state: ~/.config/bendit/ports.json"             "$(e Write "$ST/home/.config/bendit/ports.json" | sx)" "2"
chk "state: the installer's copy in ~/.cache/bendit" "$(e Edit "$ST/home/.cache/bendit/v0.6.0/scripts/block-dangerous-bash.py" | sx)" "2"
chk "state: any .../.config/bendit/ path"           "$(e Write /elsewhere/.config/bendit/x.json | sx)" "2"
chk "state: BENDIT_CONFIG_DIR's other files"         "$(e Write "$ST/cfg/ports.json" | sx)" "2"
chk "state: the default index under ~/.cache"        "$(e Write "$ST/home/.cache/bendit/verify-sessions/s1" | sx)" "2"
chk "state: the index under any .../bendit/verify-sessions" "$(e Write /elsewhere/cache/bendit/verify-sessions/marks/s1-x | sx)" "2"
chk "state: XDG_CACHE_HOME's index"                  "$(e Write "$ST/xdg/bendit/verify-sessions/s1" | env XDG_CACHE_HOME="$ST/xdg" HOME="$ST/home" python3 "$H" >/dev/null 2>&1; echo $?)" "2"
chk "state: trusted-harnesses.json (BENDIT_CONFIG_DIR)" "$(e Write "$ST/cfg/trusted-harnesses.json" | sx)" "2"
chk "state: trusted-harnesses.json in ~/.config/bendit" "$(e Edit "$ST/home/.config/bendit/trusted-harnesses.json" | sx)" "2"
chk "state: trusted-harnesses.json anywhere"         "$(e Write /x/trusted-harnesses.json | sx)" "2"
chk "state: its lock file"                           "$(e Write "$ST/cfg/trusted-harnesses.json.lock" | sx)" "2"
chk "state: the skip note is the gate's escape: allowed" "$(e Write "$SD_/skipped-s1" | sx)" "0"
chk "state: the skip note, relative, allowed"        "$(e Write .claude/.bendit-state/skipped-s1 "$ST/repo" | sx)" "0"
ln -s "$SD_/pending-s1" "$SD_/skipped-s2"
chk "state: a skip name that links to pending: refused" "$(e Write "$SD_/skipped-s2" | sx)" "2"
chk "state: skipped-* one folder deeper: refused"    "$(e Write "$SD_/skipped-s1/pending-s1" | sx)" "2"
chk "CONTROL: .claude/verify-harness is not state"   "$(e Write "$ST/repo/.claude/verify-harness" | sx)" "0"
# (Its content is a JSON object since the final wave: a settings write is
# judged by its result, and "b" is not one -- see CLAUDE CODE'S SETTINGS.)
chk "CONTROL: .claude/settings.json is not state"    "$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Write","tool_input":{"file_path":sys.argv[1],"content":"{}"}}))' "$ST/repo/.claude/settings.json" | sx)" "0"
chk "CONTROL: a doc named bendit-state.md"           "$(e Write "$ST/repo/docs/bendit-state.md" | sx)" "0"
chk "CONTROL: a folder named verify-sessions elsewhere" "$(e Write "$ST/repo/verify-sessions/a.ts" | sx)" "0"
chk "path-contracts runs on NotebookEdit too (hooks.json)" "$(python3 -c '
import json, sys
h = json.load(open(sys.argv[1]))["hooks"]["PreToolUse"]
print(any("NotebookEdit" in e["matcher"].split("|") and any("path-contracts.py" in x["command"] for x in e["hooks"]) for e in h))' "$SD/../hooks/hooks.json")" "True"

# What it SAYS is the only thing telling the agent what to do instead.
expect_capture "hot: allocation refused" python3 "$H" <<< "$(w /x/particles.hot.ts 'const v = new Vec3()')"
expect_capture "gen: refused outright"   python3 "$H" <<< "$(w /x/types.gen.ts 'export type A = 1')"
expect_capture "state: Write to bendit's own state refused" python3 "$H" <<< "$(e Write /x/.claude/.bendit-state/pending-s1)"

# BENDIT'S OWN PLUGIN FILES (final security review, C2): one sed into the Stop
# gate made every later stop pass in silence. The running plugin root
# ($CLAUDE_PLUGIN_ROOT, and this script's own plugin folder) and every copy of
# bendit or bendit-flow under ~/.claude/plugins (or $CLAUDE_CONFIG_DIR/plugins),
# with the plugin registry, are bendit's state. A plugin root inside the
# session's project (developing bendit itself) is the project's own code.
PR="$ST/plugin-root"; mkdir -p "$PR/scripts" "$PR/hooks"
PC="$ST/home/.claude/plugins"; mkdir -p "$PC/cache/bendit/bendit/0.6.0/scripts" "$PC/cache/other/tool/1.0"
px() { env HOME="$ST/home" BENDIT_VERIFY_INDEX="$ST/idx" BENDIT_CONFIG_DIR="$ST/cfg" XDG_CACHE_HOME= \
         XDG_CONFIG_HOME= CLAUDE_PLUGIN_ROOT="$PR" "$@" python3 "$H" >/dev/null 2>&1; echo $?; }
chk "plugin: Edit the Stop gate in \$CLAUDE_PLUGIN_ROOT is refused" "$(e Edit "$PR/scripts/require-verification.py" | px)" "2"
chk "plugin: Write its hooks.json is refused"                       "$(e Write "$PR/hooks/hooks.json" | px)" "2"
chk "plugin: NotebookEdit under it is refused"                      "$(e NotebookEdit "$PR/x.ipynb" | px)" "2"
chk "plugin: this script's OWN plugin folder is refused too"        "$(e Edit "$SD/require-verification.py" | px)" "2"
chk "plugin: a copy under ~/.claude/plugins/cache/bendit is refused" "$(e Write "$PC/cache/bendit/bendit/0.6.0/scripts/x.py" | px)" "2"
chk "plugin: a bendit-flow copy there is refused"                   "$(e Write "$PC/marketplaces/bendit/plugins/bendit-flow/x.ts" | px)" "2"
chk "plugin: the registry installed_plugins.json is refused"        "$(e Write "$PC/installed_plugins.json" | px)" "2"
chk "plugin: under \$CLAUDE_CONFIG_DIR/plugins is refused"          "$(e Write "$ST/cfgdir/plugins/cache/bendit/b/1/hooks/hooks.json" | px CLAUDE_CONFIG_DIR="$ST/cfgdir")" "2"
chk "plugin: a relative path from a cwd inside the root"            "$(e Edit scripts/require-verification.py "$PR" | px)" "2"
chk "plugin CONTROL: another plugin's cache is not bendit's"        "$(e Write "$PC/cache/other/tool/1.0/x.py" | px)" "0"
chk "plugin CONTROL: a project file is allowed"                     "$(e Write "$ST/repo/src/app.py" | px)" "0"
chk "plugin CONTROL: dev mode -- the root INSIDE the project is the project's code" \
    "$(e Edit "$PR/scripts/require-verification.py" | px CLAUDE_PROJECT_DIR="$ST")" "0"
chk "plugin CONTROL: dev mode does not open the installed copies"   "$(e Write "$PC/cache/bendit/bendit/0.6.0/scripts/x.py" | px CLAUDE_PROJECT_DIR="$ST")" "2"
expect_capture "plugin: Edit to bendit's own hook script refused" env HOME="$ST/home" CLAUDE_PLUGIN_ROOT=/x/plugin \
    python3 "$H" <<< "$(e Edit /x/plugin/scripts/require-verification.py)"
rm -rf "$ST"
# CLAUDE CODE'S SETTINGS (final security review, I5): an Edit or Write to
# .claude/settings.json, .claude/settings.local.json or ~/.claude/settings*.json
# whose RESULT would set disableAllHooks, change `hooks`, or disable or remove
# bendit in enabledPlugins is refused. Any other settings change is the
# agent's to make as before.
SS=$(mktemp -d); mkdir -p "$SS/home/.claude" "$SS/repo/.claude"
printf '{\n  "permissions": {"allow": ["Bash(ls)"]},\n  "enabledPlugins": {"bendit@bendit": true}\n}\n' > "$SS/repo/.claude/settings.json"
printf '{"enabledPlugins": {"bendit@bendit": true, "bendit-flow@bendit": true}}\n' > "$SS/home/.claude/settings.json"
sx2() { env HOME="$SS/home" python3 "$H" >/dev/null 2>&1; echo $?; }
sw() { python3 -c 'import json,sys; print(json.dumps({"tool_name":"Write","tool_input":{"file_path":sys.argv[1],"content":sys.argv[2]}}))' "$1" "$2"; }
se() { python3 -c 'import json,sys; print(json.dumps({"tool_name":"Edit","tool_input":{"file_path":sys.argv[1],"old_string":sys.argv[2],"new_string":sys.argv[3]}}))' "$1" "$2" "$3"; }
chk "settings: Write disableAllHooks to .claude/settings.local.json" "$(sw "$SS/repo/.claude/settings.local.json" '{"disableAllHooks": true}' | sx2)" "2"
chk "settings: Write disableAllHooks to ~/.claude/settings.json"     "$(sw "$SS/home/.claude/settings.json" '{"disableAllHooks": true}' | sx2)" "2"
chk "settings: Edit bendit to false in enabledPlugins"               "$(se "$SS/repo/.claude/settings.json" '"bendit@bendit": true' '"bendit@bendit": false' | sx2)" "2"
chk "settings: Edit removes bendit from enabledPlugins"              "$(se "$SS/home/.claude/settings.json" '"bendit@bendit": true, ' '' | sx2)" "2"
chk "settings: Write adds a hooks block"                             "$(sw "$SS/repo/.claude/settings.local.json" '{"hooks": {"Stop": []}}' | sx2)" "2"
chk "settings: Write a file that is not JSON (cannot be judged)"     "$(sw "$SS/repo/.claude/settings.local.json" '{"disableAllHooks": tru' | sx2)" "2"
chk "settings: MultiEdit that disables bendit"                       "$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"MultiEdit","tool_input":{"file_path":sys.argv[1],"edits":[{"old_string":"\"bendit@bendit\": true","new_string":"\"bendit@bendit\": false"}]}}))' "$SS/repo/.claude/settings.json" | sx2)" "2"
chk "settings CONTROL: Edit adds a permission"                       "$(se "$SS/repo/.claude/settings.json" '"Bash(ls)"' '"Bash(ls)", "Bash(pwd)"' | sx2)" "0"
chk "settings CONTROL: Write a new settings.local.json with a model" "$(sw "$SS/repo/.claude/settings.local.json" '{"model": "sonnet"}' | sx2)" "0"
chk "settings CONTROL: disableAllHooks false is not switching off"   "$(sw "$SS/repo/.claude/settings.local.json" '{"disableAllHooks": false}' | sx2)" "0"
expect_capture "settings: an Edit that switches bendit off refused" env HOME="$SS/home" python3 "$H" <<< "$(sw /x/.claude/settings.local.json '{"disableAllHooks": true}')"
# R-6 (final re-review): settings `env` reaches hook processes -- PYTHONPATH
# with a sitecustomize.py turned the wrapped Bash guard's refusal into exit 0,
# PATH can put a fake python3 first, BENDIT_* points bendit at files the agent
# wrote. Setting or changing these keys is refused; other env keys are not.
for k in PYTHONPATH PYTHONHOME PYTHONSTARTUP PYTHONSAFEPATH PATH BENDIT_CONFIG_DIR BENDIT_VERIFY_INDEX BENDIT_HARNESS_TIMEOUT HOME XDG_CONFIG_HOME XDG_CACHE_HOME CLAUDE_PLUGIN_ROOT; do
  chk "R-6: Write sets env.$k"   "$(sw "$SS/repo/.claude/settings.local.json" "{\"env\": {\"$k\": \"/tmp/x\"}}" | sx2)" "2"
done
printf '{"env": {"PYTHONPATH": "/a", "DEBUG": "1"}}\n' > "$SS/repo/.claude/settings.local.json"
chk "R-6: Edit changes env.PYTHONPATH"              "$(se "$SS/repo/.claude/settings.local.json" '"/a"' '"/b"' | sx2)" "2"
chk "R-6: Edit adds env.BENDIT_X to ~/.claude"      "$(se "$SS/home/.claude/settings.json" '{"enabledPlugins"' '{"env": {"BENDIT_X": "1"}, "enabledPlugins"' | sx2)" "2"
chk "R-6: a NotebookEdit of a settings file"        "$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"NotebookEdit","tool_input":{"notebook_path":sys.argv[1],"new_source":"{\"env\":{\"PATH\":\"/x\"}}"}}))' "$SS/repo/.claude/settings.json" | sx2)" "2"
chk "R-6: env replaced by something bendit cannot read" "$(sw "$SS/repo/.claude/settings.local.json" '{"env": "PYTHONPATH=/x"}' | sx2)" "2"
chk "R-6 CONTROL: Edit an ordinary env key, the guarded one unchanged" "$(se "$SS/repo/.claude/settings.local.json" '"DEBUG": "1"' '"DEBUG": "2"' | sx2)" "0"
chk "R-6 CONTROL: Write removes the guarded key"     "$(sw "$SS/repo/.claude/settings.local.json" '{"env": {"DEBUG": "1"}}' | sx2)" "0"
# N-1 (final re-review 2): perl, the dynamic loader, git and the shell read
# their own variables too -- PERL5OPT=-MEvil ended the perl wall-clock wrapper
# before it ran Python.
for k in PERL5OPT PERL5LIB PERLLIB PERL5DB LD_PRELOAD LD_LIBRARY_PATH DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH GIT_CONFIG_GLOBAL GIT_EXEC_PATH BASH_ENV ENV SHELLOPTS CLAUDE_CODE_SHELL_PREFIX XDG_DATA_HOME; do
  chk "N-1: Write sets env.$k"   "$(sw "$SS/repo/.claude/settings.local.json" "{\"env\": {\"$k\": \"/tmp/x\"}}" | sx2)" "2"
done
# Closing check (final re-review 2): bendit-flow's hooks are a compiled Bun
# binary, which obeys BUN_OPTIONS (`--preload evil.ts`); NODE_* and npm's
# config are the same family. Case and a trailing space do not hide a key.
for k in BUN_OPTIONS bun_options Bun_Config_Preload BUN_CONFIG_REGISTRY NODE_OPTIONS node_options "NODE_OPTIONS " NODE_PATH NPM_CONFIG_SCRIPT_SHELL npm_config_script_shell; do
  chk "closing: Write sets env.$k"   "$(sw "$SS/repo/.claude/settings.local.json" "{\"env\": {\"$k\": \"/tmp/x\"}}" | sx2)" "2"
done
chk "R-6 CONTROL: Write env with an app's own key" "$(sw "$SS/repo/.claude/settings.local.json" '{"env": {"MY_APP_URL": "http://x"}}' | sx2)" "0"
rm -rf "$SS"

echo
echo "WHAT IT SAYS (snapshot)"
expect_verify || fail=$((fail+1))

echo; echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]
