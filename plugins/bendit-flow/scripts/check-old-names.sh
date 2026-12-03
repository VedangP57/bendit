#!/usr/bin/env bash
# Fails when a tracked bendit-flow file still names one of the old project names.
# The names are assembled at run time from pieces, so no file in the repo spells them.
#
# Looks at: every tracked file under plugins/bendit-flow/ and .github/workflows/flow-*.yml, and
#           the files that ship bendit-flow from outside it (the Codex marketplace, the npm and
#           Homebrew packaging, the release-consistency check and its test), except this script
#           and its self-test.
# Matches:  the old project name in any case as a word or as the start of any identifier
#           (plain, /name, name.db, NAME_HOME, name_session, name-dev, nameHome, the interim
#           name), and camel inside one (createNameClient). Not mid-word in another case, so
#           bun.lock's base64 hashes are no hit. The old organisation name matches anywhere,
#           in any case. Self-test: check-old-names.test.sh.
#
# Exit 0: no hit. Exit 1: hits, each printed as file:line: text. Exit 2: could not look
# (no git, or no file scanned), which is never a pass.
set -euo pipefail

w1="$(printf '%s%s' 'y' 'ok')"
w2="$(printf '%s%s%s' 'vert' 'ex' 'cover')"
export OLD_W1="$w1" OLD_W2="$w2"

root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null)" || {
  echo "check-old-names: not inside a git checkout, so NOTHING was checked" >&2
  exit 2
}
cd "$root"

files=()
while IFS= read -r -d '' f; do
  # This file and its self-test are the checker; they hold no literal name anyway.
  case "$f" in plugins/bendit-flow/scripts/check-old-names.sh | plugins/bendit-flow/scripts/check-old-names.test.sh) continue ;; esac
  [ -f "$f" ] && [ ! -L "$f" ] && files+=("$f")
done < <(git ls-files -z -- plugins/bendit-flow '.github/workflows/flow-*.yml' \
  .agents packages/flow-npm 'packages/homebrew/*flow*' scripts/check-release-consistency.sh \
  plugins/bendit/scripts/release-consistency.test.sh)

if [ "${#files[@]}" -eq 0 ]; then
  echo "check-old-names: no tracked bendit-flow file found, so NOTHING was checked" >&2
  exit 2
fi

# perl, not grep: macOS grep has no lookbehind, and a case-insensitive [a-z] there would
# also skip NAME_HOME. A file holding a NUL is binary and skipped, as grep -I does.
hits="$(perl -e '
  my $w1 = $ENV{OLD_W1}; my $w2 = $ENV{OLD_W2};
  my $camel = ucfirst($w1);
  for my $file (@ARGV) {
    open(my $fh, "<", $file) or die "check-old-names: cannot read $file: $!\n";
    my @lines = <$fh>;
    close $fh;
    next if grep { index($_, "\0") >= 0 } @lines;
    for my $i (0 .. $#lines) {
      my $line = $lines[$i];
      next unless $line =~ /(?<![A-Za-z])\Q$w1\E/i || $line =~ /(?<=[a-z0-9])\Q$camel\E/ || $line =~ /\Q$w2\E/i;
      chomp $line;
      print "$file:", $i + 1, ": $line\n";
    }
  }
' "${files[@]}")"

echo "check-old-names: ${#files[@]} files checked"
if [ -n "$hits" ]; then
  printf '%s\n' "$hits"
  echo "check-old-names: $(printf '%s\n' "$hits" | wc -l | tr -d ' ') line(s) still name an old project; rename them" >&2
  exit 1
fi
echo "check-old-names: no old project names"
