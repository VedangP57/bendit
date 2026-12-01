#!/usr/bin/env bash
# Proves check-old-names.sh can fail: runs a copy of it inside a throwaway git repo laid out like
# bendit's, against files that must be hits, files that must not, and inputs it cannot look at.
# The old names are assembled from pieces so this file never spells them.
# Exit 0 only when every case gives the exit code it should.
set -uo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)/check-old-names.sh"
T="$(mktemp -d)"; trap 'rm -r "$T"' EXIT
pass=0; fail=0
chk() { if [ "$2" = "$3" ]; then printf '  ok    %s\n' "$1"; pass=$((pass+1));
        else printf '  FAIL  %s (got %s, wanted %s)\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }

w1="$(printf '%s%s' 'y' 'ok')"
W1="$(printf '%s' "$w1" | tr 'a-z' 'A-Z')"
C1="$(printf '%s' "${w1:0:1}" | tr 'a-z' 'A-Z')${w1:1}"
w2="$(printf '%s%s%s' 'vert' 'ex' 'cover')"

R="$T/repo"; mkdir -p "$R/plugins/bendit-flow/scripts" "$R/.github/workflows"
git -C "$R" init -q
C="$R/plugins/bendit-flow/scripts/check-old-names.sh"; cp "$SRC" "$C"
run() { git -C "$R" add -A; bash "$C" >/dev/null 2>&1; echo $?; }
put() { printf '%s\n' "$1" > "$R/plugins/bendit-flow/a.md"; }

chk "no file to check -> 2, never 0" "$(run)" 2
put "clean bendit-flow text";    chk "clean -> 0" "$(run)" 0

for w in "run $w1 now" "$C1 is" "${W1}_HOME=1" "${w1}_session" "${w1}-dev" "${w1}Home" "${w1}stra" \
         "create${C1}Client" "is${C1}Repo" "/${w1}:run" "cd .${w1}/x" "${w1}.db" \
         "github.com/${w2}-io/x" "by ${w2}"; do
  put "$w"; chk "hit: $w" "$(run)" 1
done
# Mid-word is no hit: bun.lock's esbuild hash holds the letters inside a longer string.
for w in "BrPetoa0oks${C1:0:1}o${W1:2}oG4ry" "To${w1}o" "ka${w1}ing" "clean text"; do
  put "$w"; chk "miss: $w" "$(run)" 0
done

put clean
printf 'x\0%s\0bin' "$w1" > "$R/plugins/bendit-flow/blob.bin"
chk "binary files are exempt" "$(run)" 0

printf 'on: /%s\n' "$w1" > "$R/.github/workflows/flow-x.yml"
printf '%s\n' "$w1" > "$R/.github/workflows/other.yml"
chk "a flow-*.yml workflow is checked" "$(run)" 1
rm "$R/.github/workflows/flow-x.yml"
chk "...and another workflow is not" "$(run)" 0

for f in .agents/plugins/marketplace.json packages/flow-npm/bendit-flow/package.json packages/homebrew/render-flow.sh \
         scripts/check-release-consistency.sh; do
  mkdir -p "$R/$(dirname "$f")"; printf '%s\n' "$w1" > "$R/$f"
  chk "the shipping file $f is checked" "$(run)" 1
  rm "$R/$f"
done
mkdir -p "$R/packages/homebrew"; printf '%s\n' "$w1" > "$R/packages/homebrew/bendit.rb.tmpl"
chk "...and bendit's own formula is not" "$(run)" 0
rm "$R/packages/homebrew/bendit.rb.tmpl"

printf 'one\ntwo %sstra\n' "$w1" > "$R/plugins/bendit-flow/b.md"; git -C "$R" add -A
case "$(bash "$C" 2>/dev/null)" in
  *"plugins/bendit-flow/b.md:2: two ${w1}stra"*) chk "a hit is printed as file:line: text" ok ok ;;
  *) chk "a hit is printed as file:line: text" missing ok ;;
esac

O="$T/outside"; mkdir -p "$O"; cp "$SRC" "$O/check.sh"
chk "outside a git checkout -> 2" "$(bash "$O/check.sh" >/dev/null 2>&1; echo $?)" 2

echo; echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]
