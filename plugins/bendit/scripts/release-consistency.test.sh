#!/usr/bin/env bash
# scripts/check-release-consistency.sh: bendit and bendit-flow share one release tag, so every
# version place of both must name one version before a tag.
#
# A fixture tree holds one copy of every place at 1.2.3. The check must pass on it (the CONTROL),
# then fail, naming the place, when any ONE place is changed -- so a check that can only pass is
# caught here. Last, it runs on this repo itself and must reach every place there.
set -uo pipefail
SD="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SD/../../.." && pwd)"
CHECK="$ROOT/scripts/check-release-consistency.sh"
pass=0; fail=0
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

chk() { if [ "$2" = "$3" ]; then printf '  ok    %s\n' "$1"; pass=$((pass+1));
        else printf '  FAIL  %s (got %s, wanted %s)\n' "$1" "$2" "$3"; fail=$((fail+1)); fi; }

# fixture <dir> -- every version place, at 1.2.3; templates carry @@VERSION@@.
fixture() {
  local d="$1" p
  mkdir -p "$d/packages/npm" "$d/packages/pypi/src/bendit" "$d/plugins/bendit/.claude-plugin" \
    "$d/plugins/bendit-web/.claude-plugin" "$d/.claude-plugin" "$d/.agents/plugins" \
    "$d/plugins/bendit-flow/.claude-plugin" "$d/plugins/bendit-flow/.codex-plugin" \
    "$d/plugins/bendit-flow/packages/sdk" "$d/plugins/bendit-flow/packages/cli" \
    "$d/packages/homebrew" "$d/packages/flow-npm/bendit-flow" "$d/packages/flow-npm/bendit-flow-linux-x64"
  for p in install.sh packages/npm/install.sh packages/pypi/src/bendit/install.sh; do
    printf '#!/usr/bin/env bash\nBENDIT_VERSION="1.2.3"\n' > "$d/$p"
  done
  for p in plugins/bendit/.claude-plugin/plugin.json plugins/bendit-web/.claude-plugin/plugin.json \
           packages/npm/package.json plugins/bendit-flow/package.json \
           plugins/bendit-flow/.claude-plugin/plugin.json plugins/bendit-flow/.codex-plugin/plugin.json \
           plugins/bendit-flow/packages/sdk/package.json plugins/bendit-flow/packages/cli/package.json; do
    printf '{\n  "name": "x",\n  "version": "1.2.3"\n}\n' > "$d/$p"
  done
  printf '[project]\nname = "bendit"\nversion = "1.2.3"\n' > "$d/packages/pypi/pyproject.toml"
  printf 'curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/v1.2.3/install.sh | bash\n' > "$d/INSTALL.md"
  printf '# bendit\nmeasured on v0.4.0 (history, not an install line)\ncurl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/v1.2.3/install.sh | bash\n' > "$d/README.md"
  printf '#!/bin/sh\n# Installs bendit-flow.\n#   curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/v1.2.3/plugins/bendit-flow/install.sh | sh\n# BENDIT_FLOW_VERSION=vX.Y.Z picks a release (format, not an install line).\n' > "$d/plugins/bendit-flow/install.sh"
  printf '# bendit-flow\ncurl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/v1.2.3/plugins/bendit-flow/install.sh | sh\n- `BENDIT_FLOW_VERSION=v1.2.3` installs one exact release\nThe tag format is vX.Y.Z (prose, not an install line).\n' > "$d/plugins/bendit-flow/README.md"
  printf '{"name":"bendit","plugins":[{"name":"bendit","source":"./plugins/bendit"}]}\n' > "$d/.claude-plugin/marketplace.json"
  printf '{"name":"bendit","plugins":[{"name":"bendit-flow","source":{"source":"local","path":"./plugins/bendit-flow"}}]}\n' > "$d/.agents/plugins/marketplace.json"
  printf '{\n  "workspaces": {\n    "packages/cli": {\n      "name": "@bendit-flow/cli",\n      "version": "1.2.3",\n    },\n    "packages/sdk": {\n      "name": "@bendit-flow/sdk",\n      "version": "1.2.3",\n    },\n  },\n}\n' > "$d/plugins/bendit-flow/bun.lock"
  printf 'class BenditFlow < Formula\n  version "@@VERSION@@"\nend\n' > "$d/packages/homebrew/bendit-flow.rb.tmpl"
  printf '{"name":"bendit-flow","version":"@@VERSION@@","optionalDependencies":{"bendit-flow-linux-x64":"@@VERSION@@"}}\n' > "$d/packages/flow-npm/bendit-flow/package.json"
  printf '{"name":"bendit-flow-linux-x64","version":"@@VERSION@@"}\n' > "$d/packages/flow-npm/bendit-flow-linux-x64/package.json"
}

run() { RELEASE_ROOT="$1" bash "$CHECK" "${@:2}" >"$T/out" 2>"$T/err"; echo $?; }

echo "CONTROL: a tree whose places all say 1.2.3"
F="$T/base"; fixture "$F"
chk "exits 0" "$(run "$F")" 0
chk "says no place disagrees" "$(grep -c ', 0 disagree$' "$T/out")" 1
chk "agrees with the tag v1.2.3" "$(run "$F" v1.2.3)" 0
chk "prose naming the tag FORMAT (vX.Y.Z, no curl) is not an install line" "$(grep -c 'MISMATCH' "$T/out")" 0
chk "a history version on a README line without the repo is not a place" "$(grep -c 'v0.4.0' "$T/out")" 0

echo; echo "ONE PLACE CHANGED: fails and names it"
# mutate <label> <file> <sed expression> <text the MISMATCH line must contain>
mutate() {
  local d="$T/m$((pass+fail))"
  rm -rf "$d"; fixture "$d"
  sed -i.bak "$3" "$d/$2" && rm -f "$d/$2.bak"
  local rc; rc="$(run "$d")"
  chk "$1: exits 1" "$rc" 1
  chk "$1: the MISMATCH line names it" "$(grep '^MISMATCH' "$T/out" | grep -cF -- "$4")" 1
}
mutate "install.sh"                 install.sh 's/1.2.3/1.2.4/' 'install.sh BENDIT_VERSION: 1.2.4, not 1.2.3'
mutate "npm wrapper's install.sh"   packages/npm/install.sh 's/1.2.3/1.2.4/' 'packages/npm/install.sh BENDIT_VERSION'
mutate "PyPI wrapper's install.sh"  packages/pypi/src/bendit/install.sh 's/1.2.3/1.2.4/' 'packages/pypi/src/bendit/install.sh'
mutate "bendit-web plugin.json"     plugins/bendit-web/.claude-plugin/plugin.json 's/1.2.3/1.2.4/' 'plugins/bendit-web/.claude-plugin/plugin.json: 1.2.4'
mutate "npm package.json"           packages/npm/package.json 's/1.2.3/1.2.4/' 'packages/npm/package.json: 1.2.4'
mutate "pyproject.toml"             packages/pypi/pyproject.toml 's/1.2.3/1.2.4/' 'packages/pypi/pyproject.toml: 1.2.4'
mutate "INSTALL.md"                 INSTALL.md 's/v1.2.3/v1.2.2/' 'INSTALL.md tag v1.2.2'
mutate "README.md install line"     README.md 's/v1.2.3/v1.2.2/' 'README.md tag v1.2.2'
mutate "a version in bendit's marketplace" .claude-plugin/marketplace.json 's/"name":"bendit","source"/"name":"bendit","version":"1.0.0","source"/' 'marketplace.json bendit: 1.0.0'
# A literal vX.Y.Z left in an install line is a placeholder nobody replaced; one tag on such a line
# that is not the version is a stale install line. Prose naming the FORMAT (no curl) is fine.
mutate "README placeholder in a curl line" README.md 's#/v1.2.3/#/vX.Y.Z/#' 'README.md install line: placeholder vX.Y.Z'
mutate "INSTALL placeholder in a curl line" INSTALL.md 's#/v1.2.3/#/vX.Y.Z/#' 'INSTALL.md install line: placeholder vX.Y.Z'
mutate "flow README placeholder in its curl line" plugins/bendit-flow/README.md 's#/v1.2.3/#/vX.Y.Z/#' 'plugins/bendit-flow/README.md install line: placeholder vX.Y.Z'
mutate "flow README placeholder in BENDIT_FLOW_VERSION=" plugins/bendit-flow/README.md 's#VERSION=v1.2.3#VERSION=vX.Y.Z#' 'plugins/bendit-flow/README.md install line: placeholder vX.Y.Z'
mutate "flow install.sh usage line placeholder" plugins/bendit-flow/install.sh 's#/v1.2.3/#/vX.Y.Z/#' 'plugins/bendit-flow/install.sh usage line: placeholder vX.Y.Z'
mutate "flow install.sh usage line names another tag" plugins/bendit-flow/install.sh 's#/v1.2.3/#/v1.2.2/#' 'plugins/bendit-flow/install.sh usage tag v1.2.2: 1.2.2, not 1.2.3'
mutate "flow README curl line names another tag" plugins/bendit-flow/README.md 's#/v1.2.3/#/v1.2.2/#' 'plugins/bendit-flow/README.md tag v1.2.2: 1.2.2, not 1.2.3'
mutate "flow README BENDIT_FLOW_VERSION= names another tag" plugins/bendit-flow/README.md 's#VERSION=v1.2.3#VERSION=v1.2.2#' 'plugins/bendit-flow/README.md tag v1.2.2'
mutate "bendit-flow package.json"   plugins/bendit-flow/package.json 's/1.2.3/0.0.13/' 'plugins/bendit-flow/package.json: 0.0.13'
mutate "bendit-flow Claude manifest" plugins/bendit-flow/.claude-plugin/plugin.json 's/1.2.3/0.0.13/' 'plugins/bendit-flow/.claude-plugin/plugin.json'
mutate "bendit-flow Codex manifest" plugins/bendit-flow/.codex-plugin/plugin.json 's/1.2.3/0.0.13/' 'plugins/bendit-flow/.codex-plugin/plugin.json'
mutate "the binary's version (sdk)" plugins/bendit-flow/packages/sdk/package.json 's/1.2.3/0.0.13/' "packages/sdk/package.json (the binary's --version): 0.0.13"
mutate "a workspace package"        plugins/bendit-flow/packages/cli/package.json 's/1.2.3/0.0.13/' 'packages/cli/package.json: 0.0.13'
mutate "bun.lock"                   plugins/bendit-flow/bun.lock '/packages\/cli/,/version/s/1.2.3/0.0.13/' 'bun.lock packages/cli: 0.0.13'
mutate "a ref in the Codex marketplace" .agents/plugins/marketplace.json 's/"source":"local"/"source":"url","ref":"v0.0.13"/' 'bendit-flow ref: v0.0.13, not v1.2.3'
mutate "a version in a Homebrew template" packages/homebrew/bendit-flow.rb.tmpl 's/@@VERSION@@/1.2.3/' 'packages/homebrew/bendit-flow.rb.tmpl: 1.2.3'
mutate "a version in the npm launcher template" packages/flow-npm/bendit-flow/package.json 's/"bendit-flow-linux-x64":"@@VERSION@@"/"bendit-flow-linux-x64":"1.2.3"/' 'packages/flow-npm/bendit-flow/package.json: 1.2.3'
mutate "a version in a platform template" packages/flow-npm/bendit-flow-linux-x64/package.json 's/@@VERSION@@/1.2.3/' 'bendit-flow-linux-x64/package.json: 1.2.3'

echo; echo "MISSING PLACES AND TAGS"
F="$T/gone"; fixture "$F"; rm "$F/plugins/bendit-flow/.codex-plugin/plugin.json"
chk "a missing manifest: exits 1" "$(run "$F")" 1
chk "a missing manifest: named as missing" "$(grep -c '^MISMATCH  plugins/bendit-flow/.codex-plugin/plugin.json: missing' "$T/out")" 1
F="$T/base"
chk "a tag one patch ahead: exits 1" "$(run "$F" v1.2.4)" 1
chk "a tag one patch ahead: every version place disagrees" "$(grep -c '^MISMATCH' "$T/out")" "$(grep -c '^ok .*: 1\.2\.3$' <(RELEASE_ROOT="$F" bash "$CHECK"))"
chk "a tag without its v: exits 2" "$(run "$F" 1.2.3)" 2
chk "two arguments: exits 2" "$(run "$F" v1.2.3 v1.2.4)" 2

echo; echo "THIS REPO"
rc="$(run "$ROOT")"
chk "runs on this repo and decides (exit 0 or 1, never 2)" "$([ "$rc" = 0 ] || [ "$rc" = 1 ] && echo decided || echo "exit $rc")" decided
for place in install.sh packages/pypi/pyproject.toml plugins/bendit-flow/.codex-plugin/plugin.json \
             "plugins/bendit-flow/packages/sdk/package.json (the binary's --version)" \
             "plugins/bendit-flow/bun.lock packages/sdk" packages/homebrew/bendit-flow.rb.tmpl \
             packages/flow-npm/bendit-flow-darwin-arm64/package.json; do
  chk "reaches $place" "$(grep -cF -- "  $place" "$T/out")" 1
done
n="$(sed -n 's/^check-release-consistency: \([0-9]*\) places.*/\1/p' "$T/out")"
chk "checks at least 30 places here" "$([ "${n:-0}" -ge 30 ] && echo yes || echo "only ${n:-0}")" yes

echo; echo "$pass passed, $fail failed"
[ "$pass" -gt 0 ] && [ "$fail" -eq 0 ]
