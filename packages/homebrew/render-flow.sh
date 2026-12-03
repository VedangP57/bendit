#!/usr/bin/env bash
# render-flow.sh <version> <checksums.txt> > bendit-flow.rb
# Fills packages/homebrew/bendit-flow.rb.tmpl from a release's checksums.txt (the file the
# release workflow attaches next to the four bendit-flow-<os>-<arch> binaries). <version> is
# X.Y.Z with no leading v. Exits 2 on bad input, including a checksums.txt that lacks a build
# or names one with anything but 64 lowercase hex digits.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$#" -ne 2 ]; then
  echo "usage: render-flow.sh <version> <checksums.txt> > bendit-flow.rb" >&2; exit 2
fi
version="$1"; sums="$2"
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "render-flow.sh: version must look like 1.2.3 (got: $version)" >&2; exit 2
fi
[ -f "$sums" ] || { echo "render-flow.sh: no such file: $sums" >&2; exit 2; }
args=(-e "s/@@VERSION@@/$version/g")
for platform in darwin-arm64 darwin-x64 linux-arm64 linux-x64; do
  # awk, not grep: the asset name must be the whole second field.
  sha="$(awk -v a="bendit-flow-$platform" '$2 == a { print $1 }' "$sums")"
  if ! [[ "$sha" =~ ^[0-9a-f]{64}$ ]]; then
    echo "render-flow.sh: $sums has no sha256 for bendit-flow-$platform" >&2; exit 2
  fi
  key="$(printf '%s' "$platform" | tr 'a-z-' 'A-Z_')"
  args+=(-e "s/@@SHA256_${key}@@/$sha/")
done
sed "${args[@]}" "$HERE/bendit-flow.rb.tmpl"
