#!/usr/bin/env bash
# Checks that a release tag agrees with the files it points at: every manifest (root, both plugin
# manifests and each packages/*/package.json) carries its version, and the Codex marketplace pins it.
# Claude installs from bendit's root marketplace, whose relative source needs no pin.
# Prints every mismatch, not just the first.
# Usage: check-release-tag.sh vX.Y.Z[-rc.N]
set -euo pipefail

tag="${1:-}"
if [ -z "$tag" ]; then
  echo "usage: check-release-tag.sh vX.Y.Z[-rc.N]" >&2
  exit 2
fi
cd "$(dirname "$0")/.."

version="${tag#v}"
status=0

# An install reports plugin.json's version, so a tag that disagrees installs as something it is not.
for manifest in package.json .claude-plugin/plugin.json .codex-plugin/plugin.json packages/*/package.json; do
  declared=$(jq -r .version "$manifest")
  if [ "$declared" != "$version" ]; then
    echo "$manifest has version $declared, not $version" >&2
    status=1
  fi
done

# `bendit-flow plugin install` reads the Codex marketplace at the binary's own tag, so it must pin it.
for marketplace in .agents/plugins/marketplace.json; do
  pinned=$(jq -r '.plugins[] | select(.name == "bendit-flow") | .source.ref' "$marketplace")
  if [ "$pinned" != "$tag" ]; then
    echo "$marketplace pins $pinned, not $tag" >&2
    status=1
  fi
done

exit "$status"
