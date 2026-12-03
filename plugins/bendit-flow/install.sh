#!/bin/sh
# Installs or upgrades bendit-flow: the binary for this machine, then the agent plugin at its version.
#   curl -fsSL https://raw.githubusercontent.com/VedangP57/bendit/v0.6.0/plugins/bendit-flow/install.sh | sh
# bendit-flow is an add-on to bendit and needs it: bendit's own installer offers to run this one.
# BENDIT_FLOW_VERSION=vX.Y.Z picks a release (bendit's installer passes its own); with none, the
# newest release. BENDIT_FLOW_AGENTS="claude" limits the plugin install. A Claude install tracks
# the latest release, so with Claude a pinned version must be the latest (see MAIN_URL below).
# The binary is checked against the release's checksums.txt before it replaces anything: a
# mismatch, or a checksums.txt with no line for it, installs nothing and leaves the old binary.
set -eu

REPO="VedangP57/bendit"
BIN_DIR="$HOME/.bendit-flow/bin"

say() { printf '%s\n' "$*"; }
die() { printf 'bendit-flow install: %s\n' "$*" >&2; exit 1; }

asset_name() {
  case "$(uname -s)" in
    Darwin) os=darwin ;;
    Linux) os=linux ;;
    *) die "no bendit-flow build for $(uname -s)" ;;
  esac
  case "$(uname -m)" in
    arm64 | aarch64) arch=arm64 ;;
    x86_64 | amd64) arch=x64 ;;
    *) die "no bendit-flow build for $(uname -m)" ;;
  esac
  printf 'bendit-flow-%s-%s' "$os" "$arch"
}

# Where the release's files are. BENDIT_FLOW_RELEASE_URL is a plain server, for tests.
release_url() {
  if [ -n "${BENDIT_FLOW_RELEASE_URL:-}" ]; then printf '%s' "$BENDIT_FLOW_RELEASE_URL"; return 0; fi
  if [ -n "${BENDIT_FLOW_VERSION:-}" ]; then
    printf 'https://github.com/%s/releases/download/%s' "$REPO" "$BENDIT_FLOW_VERSION"
  else
    printf 'https://github.com/%s/releases/latest/download' "$REPO"
  fi
}

# Claude installs bendit-flow's plugin from bendit's marketplace, which is not pinned (bendit
# installs from it too), so a Claude install always gets the latest release: the version in
# bendit-flow's plugin.json on main. A binary of any other version could never match its plugin,
# so it is refused before anything is installed. BENDIT_FLOW_MAIN_URL is a plain server, for tests.
MAIN_URL="https://raw.githubusercontent.com/$REPO/main/plugins/bendit-flow/.claude-plugin/plugin.json"

# 0 when the plugin install will include Claude: named in BENDIT_FLOW_AGENTS or, with none
# named, found the way bendit-flow finds it.
wants_claude() {
  if [ -n "${BENDIT_FLOW_AGENTS:-}" ]; then
    case ",$(printf '%s' "$BENDIT_FLOW_AGENTS" | tr ' ' ',')," in *,claude,*) return 0 ;; esac
    return 1
  fi
  [ -n "${BENDIT_FLOW_CLAUDE_BIN:-}" ] || command -v claude >/dev/null 2>&1
}

# $1 is the verified, not yet installed binary.
check_claude_tracks_latest() {
  wants_claude || return 0
  url="${BENDIT_FLOW_MAIN_URL:-$MAIN_URL}"
  chmod 755 "$1"
  have=$("$1" --version) || die "the downloaded bendit-flow did not run; nothing installed"
  main=$(curl -fsSL "$url" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  [ -n "$main" ] ||
    die "could not read the latest bendit-flow version from $url, which a Claude install must match; nothing installed"
  [ "$have" = "$main" ] ||
    die "bendit-flow $have cannot be installed for Claude: Claude installs bendit-flow from bendit's marketplace, which tracks the latest release, $main. Nothing installed. Install the latest (unset BENDIT_FLOW_VERSION), or limit it to Codex (BENDIT_FLOW_AGENTS=codex)"
}

# Puts the asset and checksums.txt in $2. bendit and bendit-flow share one release tag, and a
# release that ships only bendit has no bendit-flow build, so a failed download names the way out.
download_release() {
  url=$(release_url)
  command -v curl >/dev/null 2>&1 || die "bendit-flow install needs curl"
  for file in "$1" checksums.txt; do
    curl -fsSL "$url/$file" -o "$2/$file" ||
      die "could not download $file from $url; if that release ships only bendit, pick one with BENDIT_FLOW_VERSION=vX.Y.Z. Nothing installed"
  done
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# Verify, then swap: the download is checked in a temp folder, copied beside the old binary under
# a temp name, and renamed over it. A rename within one folder is atomic, so bendit-flow is always
# either the old binary or the new one, never half of one.
install_binary() {
  asset=$(asset_name)
  tmp=$(mktemp -d)
  next=""
  trap 'rm -rf "$tmp"; [ -z "$next" ] || rm -f "$next"' EXIT
  download_release "$asset" "$tmp"
  # awk, not grep: it matches the asset name as a whole field.
  want=$(awk -v a="$asset" '$2 == a { print $1 }' "$tmp/checksums.txt")
  [ -n "$want" ] || die "checksums.txt has no line for $asset; nothing installed"
  [ "$(sha256_of "$tmp/$asset")" = "$want" ] || die "checksum mismatch for $asset; nothing installed"
  check_claude_tracks_latest "$tmp/$asset"
  mkdir -p "$BIN_DIR"
  next="$BIN_DIR/.bendit-flow.new.$$"
  cp "$tmp/$asset" "$next"
  chmod 755 "$next"
  mv -f "$next" "$BIN_DIR/bendit-flow"
  next=""
  say "Installed $BIN_DIR/bendit-flow"
}

# bendit-flow-remote is `bendit-flow --remote`: it runs the bendit-flow beside it, so both are always one version.
install_remote_shortcut() {
  # shellcheck disable=SC2016 # $0 and $@ belong to bendit-flow-remote, not to this installer
  printf '#!/bin/sh\nexec "$(dirname "$0")/bendit-flow" --remote "$@"\n' > "$BIN_DIR/bendit-flow-remote"
  chmod 755 "$BIN_DIR/bendit-flow-remote"
}

add_to_path() {
  case "${SHELL:-}" in
    */zsh) rc="$HOME/.zshrc" ;;
    */bash) rc="$HOME/.bashrc" ;;
    *) rc="$HOME/.profile" ;;
  esac
  # Guarded, so a shell that re-reads this file inside an agent session never puts
  # ~/.bendit-flow/bin ahead of the session's own bendit-flow.
  line='case ":$PATH:" in *":$HOME/.bendit-flow/bin:"*) ;; *) export PATH="$HOME/.bendit-flow/bin:$PATH" ;; esac'
  if [ -f "$rc" ] && grep -qF "$line" "$rc"; then return 0; fi
  printf '\n%s\n' "$line" >> "$rc"
  say "Added ~/.bendit-flow/bin to PATH in $rc. Open a new shell to use bendit-flow."
}

check_tools() {
  for tool in git tmux; do
    command -v "$tool" >/dev/null 2>&1 && continue
    case "$(uname -s)" in
      Darwin) say "bendit-flow needs $tool to run an agent: brew install $tool" ;;
      *) say "bendit-flow needs $tool to run an agent: sudo apt-get install $tool (or your package manager)" ;;
    esac
  done
}

# bendit-flow picks the agents itself when none is named, so it alone knows which agents it supports.
install_plugins() {
  args=""
  for agent in $(printf '%s' "${BENDIT_FLOW_AGENTS:-}" | tr ',' ' '); do args="$args --agent $agent"; done
  # shellcheck disable=SC2086 # args is a list of flags
  "$BIN_DIR/bendit-flow" plugin install $args
}

install_binary
install_remote_shortcut
add_to_path
check_tools
install_plugins
say "bendit-flow $("$BIN_DIR/bendit-flow" --version) is ready. Run bendit-flow doctor inside a project."
