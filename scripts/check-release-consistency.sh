#!/usr/bin/env bash
# Checks, before a tag, that every version place in bendit and bendit-flow names one version.
# bendit and bendit-flow ship under ONE release tag, vX.Y.Z, so they share one version.
#
#   scripts/check-release-consistency.sh            agree with bendit's plugin.json
#   scripts/check-release-consistency.sh vX.Y.Z     agree with this tag (the release workflow)
#
# Places (all of them, so a bump that misses one fails here, by name):
#   bendit       install.sh and its two wrapper copies (BENDIT_VERSION), both plugin.json files
#                (bendit, bendit-web), packages/npm/package.json, packages/pypi/pyproject.toml,
#                every vX.Y.Z in INSTALL.md, every vX.Y.Z on a README.md line naming the repo,
#                any version in .claude-plugin/marketplace.json
#   install lines  a `curl` or `BENDIT_FLOW_VERSION=` line in README.md, INSTALL.md and
#                plugins/bendit-flow/README.md must not hold the placeholder vX.Y.Z; the
#                bendit-flow README's must name the version's tag
#   bendit-flow  package.json, .claude-plugin/plugin.json, .codex-plugin/plugin.json, every
#                packages/*/package.json (packages/sdk's is the binary's --version), bun.lock's
#                workspace entries, any version or ref in .agents/plugins/marketplace.json
#   templates    packages/homebrew/*.rb.tmpl and packages/flow-npm/*/package.json carry no
#                version of their own: @@VERSION@@ only, filled in at release
# Prints one line per place. Exit 0: all agree. 1: a place disagrees or is missing.
# 2: usage error or a malformed tag. RELEASE_ROOT points it at another tree (its tests).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="${RELEASE_ROOT:-$here/..}"
if [ "$#" -gt 1 ]; then echo "usage: check-release-consistency.sh [vX.Y.Z[-rc.N]]" >&2; exit 2; fi
exec python3 -I - "$root" "${1:-}" <<'PY'
import glob, json, os, re, sys

root, tag = sys.argv[1], sys.argv[2]
SEMVER = r"\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?"
if tag and not re.fullmatch("v" + SEMVER, tag):
    print(f"check-release-consistency: {tag} is not a tag like v1.2.3 or v1.2.3-rc.1", file=sys.stderr)
    sys.exit(2)

rows = []          # (place, found, wanted)

def text(rel):
    try:
        with open(os.path.join(root, rel), encoding="utf-8") as f:
            return f.read()
    except OSError:
        return None

def one(rel, pattern):
    t = text(rel)
    if t is None:
        return None, "missing"
    m = re.search(pattern, t, re.M)
    return (m.group(1), None) if m else (None, "no version")

def json_version(rel):
    t = text(rel)
    if t is None:
        return None, "missing"
    try:
        v = json.loads(t).get("version")
    except ValueError:
        return None, "not JSON"
    return (v, None) if isinstance(v, str) else (None, "no version")

anchor_place = "plugins/bendit/.claude-plugin/plugin.json"
anchor, problem = json_version(anchor_place)
want = tag[1:] if tag else anchor
if want is None:
    print(f"MISMATCH  {anchor_place}: {problem}, so there is no version to compare with")
    sys.exit(1)
print(f"checking every version place against {want}" + (f" (tag {tag})" if tag else f" ({anchor_place})"))

def check(place, found, problem=None, wanted=None):
    rows.append((place, found if problem is None else problem, wanted if wanted is not None else want, problem is None))

# bendit
for rel in ("install.sh", "packages/npm/install.sh", "packages/pypi/src/bendit/install.sh"):
    v, p = one(rel, r'^BENDIT_VERSION="([^"]*)"$')
    check(f"{rel} BENDIT_VERSION", v, p)
for rel in (anchor_place, "plugins/bendit-web/.claude-plugin/plugin.json", "packages/npm/package.json"):
    check(rel, *json_version(rel))
v, p = one("packages/pypi/pyproject.toml", r'^version\s*=\s*"([^"]*)"$')
check("packages/pypi/pyproject.toml", v, p)
for rel, only_repo_lines in (("INSTALL.md", False), ("README.md", True)):
    t = text(rel)
    if t is None:
        check(rel, None, "missing"); continue
    lines = [l for l in t.splitlines() if not only_repo_lines or "VedangP57/bendit" in l]
    tags = sorted({m for l in lines for m in re.findall(r"\bv(\d+\.\d+\.\d+)\b", l)})
    if not tags:
        check(f"{rel} release tags", None, "names no vX.Y.Z")
    for v in tags:
        check(f"{rel} tag v{v}", v)
# Install lines (a line with `curl` or `BENDIT_FLOW_VERSION=`) in the three user-facing docs must
# name the real tag, never the placeholder vX.Y.Z. Prose describing the tag FORMAT is not one.
def install_lines(t):
    return [l for l in t.splitlines() if "curl" in l or "BENDIT_FLOW_VERSION=" in l]
for rel in ("README.md", "INSTALL.md", "plugins/bendit-flow/README.md"):
    t = text(rel)
    if t is None:
        if rel != "README.md" and rel != "INSTALL.md":
            check(rel, None, "missing")
        continue
    lines = install_lines(t)
    left = [l for l in lines if re.search(r"\bvX\.Y\.Z\b", l)]
    check(f"{rel} install line", "placeholder vX.Y.Z" if left else f"no placeholder", wanted="no placeholder")
    if rel.startswith("plugins/"):
        tags = sorted({m for l in lines for m in re.findall(r"\bv(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)", l)})
        if not tags:
            check(f"{rel} install lines", None, "name no vX.Y.Z")
        for v in tags:
            check(f"{rel} tag v{v}", v)
# bendit-flow's installer shows its own usage line (`#   curl ... | sh`): the real tag, too.
rel = "plugins/bendit-flow/install.sh"
t = text(rel)
if t is None:
    check(rel, None, "missing")
else:
    lines = [l for l in t.splitlines() if l.startswith("#") and "curl" in l]
    if not lines:
        check(f"{rel} usage line", None, "names no curl line")
    left = [l for l in lines if re.search(r"\bvX\.Y\.Z\b", l)]
    check(f"{rel} usage line", "placeholder vX.Y.Z" if left else "no placeholder", wanted="no placeholder")
    for v in sorted({m for l in lines for m in re.findall(r"\bv(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)", l)}):
        check(f"{rel} usage tag v{v}", v)
market = text(".claude-plugin/marketplace.json")
if market is None:
    check(".claude-plugin/marketplace.json", None, "missing")
else:
    for entry in json.loads(market).get("plugins", []):
        if "version" in entry:
            check(f".claude-plugin/marketplace.json {entry.get('name')}", entry["version"])

# bendit-flow
flow = "plugins/bendit-flow"
for rel in ("package.json", ".claude-plugin/plugin.json", ".codex-plugin/plugin.json"):
    check(f"{flow}/{rel}", *json_version(f"{flow}/{rel}"))
manifests = sorted(glob.glob(os.path.join(root, flow, "packages", "*", "package.json")))
if not manifests:
    check(f"{flow}/packages/*/package.json", None, "missing")
for path in manifests:
    rel = os.path.relpath(path, root)
    check(rel + (" (the binary's --version)" if "/sdk/" in rel else ""), *json_version(rel))
lock = text(f"{flow}/bun.lock")
if lock is None:
    check(f"{flow}/bun.lock", None, "missing")
else:
    found = re.findall(r'"(packages/[^"]+)": \{\n\s+"name": "[^"]+",\n\s+"version": "([^"]*)"', lock)
    if not found:
        check(f"{flow}/bun.lock workspace entries", None, "none found")
    for pkg, v in found:
        check(f"{flow}/bun.lock {pkg}", v)
codex = text(".agents/plugins/marketplace.json")
if codex is None:
    check(".agents/plugins/marketplace.json", None, "missing")
else:
    for entry in json.loads(codex).get("plugins", []):
        if "version" in entry:
            check(f".agents/plugins/marketplace.json {entry.get('name')} version", entry["version"])
        ref = (entry.get("source") or {}).get("ref") if isinstance(entry.get("source"), dict) else None
        if ref is not None:
            check(f".agents/plugins/marketplace.json {entry.get('name')} ref", ref, wanted=f"v{want}")

# templates: no version of their own
templates = sorted(glob.glob(os.path.join(root, "packages/homebrew/*.rb.tmpl"))) + \
    sorted(glob.glob(os.path.join(root, "packages/flow-npm/*/package.json")))
if not templates:
    check("packages/homebrew and packages/flow-npm templates", None, "missing")
for path in templates:
    rel = os.path.relpath(path, root)
    t = text(rel)
    literal = re.findall(r"\b\d+\.\d+\.\d+\b", t)
    if path.endswith(".json"):
        data = json.loads(t)
        values = [data.get("version")] + list((data.get("optionalDependencies") or {}).values())
        bad = [v for v in values if v != "@@VERSION@@"]
        check(rel, "@@VERSION@@" if not bad else ", ".join(map(str, bad)), wanted="@@VERSION@@")
    else:
        check(rel, "@@VERSION@@" if "@@VERSION@@" in t and not literal else (", ".join(literal) or "no @@VERSION@@"), wanted="@@VERSION@@")

bad = 0
for place, found, wanted, readable in rows:
    if readable and found == wanted:
        print(f"ok        {place}: {found}")
    else:
        bad += 1
        print(f"MISMATCH  {place}: {found}, not {wanted}")
print(f"check-release-consistency: {len(rows)} places, {bad} disagree")
sys.exit(1 if bad else 0)
PY
