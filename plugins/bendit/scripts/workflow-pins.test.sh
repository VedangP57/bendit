#!/usr/bin/env bash
# Every GitHub Actions workflow in this repo pins what it runs.
#
#   * every `uses:` names an action by its full 40-character commit SHA, with a
#     `# vX.Y.Z` comment saying which release that is -- a tag (`@v4`) can be
#     moved to other code after review; a SHA cannot;
#   * a local workflow or action (`./...`) and a digest-pinned image
#     (`docker://...@sha256:`) are pinned by what they are, and the local file
#     must exist (a job that `uses:` a missing file fails only when it runs);
#   * no `@latest` anywhere, and every `npm i -g` / `npm install -g` / `npx`
#     package names an exact version (`pkg@1.2.3` or `pkg@${VAR}`), since a bare
#     name installs whatever was published last.
#
# The checker runs on fixtures first: one it cannot fail would pass every
# workflow while measuring nothing.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$D/../../.." && pwd)"
pass=0; fail=0
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

# bash 3.2 (macOS) misreads quotes in a heredoc inside $( ), so the checker goes to a file.
CHECK="$T/check.py"
cat > "$CHECK" <<'PY'
import os, re, sys

ROOT = os.environ['PINS_ROOT']

SHA_USE = re.compile(r'^[\w.-]+/[\w.-]+(?:/[^@\s]+)?@[0-9a-f]{40}$')
VERSION_NOTE = re.compile(r'#\s*v\d+(?:\.\d+){0,2}\b')
INSTALL = re.compile(r'\b(?:npm\s+(?:i|install|add)\b[^\n;&|]*?\s-g\b|npm\s+-g\s+(?:i|install)\b|npx\b)([^\n;&|]*)')
PINNED_PACKAGE = re.compile(r'^(?:@[\w.-]+/)?[\w.-]+@(?:\d+\.\d+\.\d+(?:[\w.+-]*)|\$\{?\w+\}?|\$\{\{[^}]+\}\})$')


def problems(path, text):
    found = []
    for n, raw in enumerate(text.splitlines(), 1):
        code = raw.split(' #', 1)[0]   # a YAML comment; ${{ }} and URLs keep their own #
        where = f'{path}:{n}'
        if '@latest' in raw:
            found.append(f'{where}: @latest installs whatever was published last')
        m = re.search(r'\buses:\s*["\']?([^"\'\s#]+)', raw)
        if m:
            target = m.group(1)
            if target.startswith('./'):
                local = os.path.join(ROOT, target[2:])
                if not (os.path.isfile(local) or os.path.isfile(os.path.join(local, 'action.yml'))
                        or os.path.isfile(os.path.join(local, 'action.yaml'))):
                    found.append(f'{where}: {target} does not exist')
            elif target.startswith('docker://'):
                if '@sha256:' not in target:
                    found.append(f'{where}: {target} is not pinned by digest')
            elif not SHA_USE.match(target):
                found.append(f'{where}: {target} is not pinned to a full commit SHA')
            elif not VERSION_NOTE.search(raw):
                found.append(f'{where}: {target} has no "# vX.Y.Z" comment naming its release')
        for words in INSTALL.findall(code):
            for word in words.split():
                word = word.strip('"\'')
                if word.startswith('-') or word in ('&&', '||'):
                    continue
                if word in ('install', 'i', 'add') or '=' in word:
                    continue
                if not PINNED_PACKAGE.match(word):
                    found.append(f'{where}: {word} is installed with no exact version')
    return found


bad = []
for path in sys.argv[1:]:
    with open(path, encoding='utf-8') as f:
        bad += problems(path, f.read())
print('\n'.join(bad))
sys.exit(1 if bad else 0)
PY

# check <expected_exit> <label> <file>...
check() {
  local want="$1" label="$2"; shift 2
  local out code
  out=$(PINS_ROOT="$ROOT" python3 "$CHECK" "$@" 2>&1); code=$?
  if [ "$code" -ne "$want" ]; then
    printf '  FAIL  %-52s exit %s, wanted %s\n%s\n' "$label" "$code" "$want" "$out"; fail=$((fail+1)); return
  fi
  printf '  ok    %-52s\n' "$label"; pass=$((pass+1))
}

fixture() { printf '%s\n' "$2" > "$T/$1.yml"; echo "$T/$1.yml"; }

echo "THE CHECKER FAILS WHAT IT MUST (fixtures)"
check 1 "a tag: actions/checkout@v4"          "$(fixture tag '      - uses: actions/checkout@v4')"
check 1 "a short SHA"                          "$(fixture short '      - uses: actions/checkout@3d3c42e # v7.0.1')"
check 1 "a branch: @main"                      "$(fixture branch '      - uses: some/action@main')"
check 1 "a SHA with no version comment"        "$(fixture nonote '      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1')"
check 1 "a quoted tag"                         "$(fixture quoted "      - uses: 'actions/checkout@v7'")"
check 1 "a reusable workflow by tag"           "$(fixture reuse '    uses: org/repo/.github/workflows/x.yml@v1')"
check 1 "docker by tag"                        "$(fixture docker '      - uses: docker://alpine:3')"
check 1 "npm install -g npm@latest"            "$(fixture npmlatest '      - run: npm install -g npm@latest')"
check 1 "npm i -g with no version"             "$(fixture bare '      - run: npm i -g agent-browser @ast-grep/cli')"
check 1 "npm i -g, second package unpinned"    "$(fixture second '      - run: npm i -g agent-browser@0.45.0 @ast-grep/cli')"
check 1 "npx with no version"                  "$(fixture npx '      - run: npx some-tool --flag')"
check 1 "a local workflow that does not exist" "$(fixture nolocal '    uses: ./.github/workflows/no-such-workflow.yml')"
check 1 "a local action that does not exist"   "$(fixture noaction '      - uses: ./.github/actions/no-such-action')"
check 0 "CONTROL: SHA with a version comment"  "$(fixture good '      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1')"
check 0 "CONTROL: a local workflow"            "$(fixture local '    uses: ./.github/workflows/flow-test.yml')"
check 0 "CONTROL: docker by digest"            "$(fixture digest '      - uses: docker://alpine@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef')"
check 0 "CONTROL: npm i -g with exact versions" "$(fixture exact '      - run: npm i -g agent-browser@0.45.0 @ast-grep/cli@0.51.1')"
check 0 "CONTROL: a version from the env"      "$(fixture envver '      - run: npm install -g "agent-browser@${AGENT_BROWSER_VERSION}"')"
check 0 "CONTROL: npm run and npm ci"          "$(fixture npmrun '      - run: npm run test:scripts && npm ci')"

echo
echo "EVERY WORKFLOW IN THIS REPO"
files=()
for f in "$ROOT"/.github/workflows/*.yml "$ROOT"/.github/workflows/*.yaml; do [ -f "$f" ] && files+=("$f"); done
if [ "${#files[@]}" -eq 0 ]; then
  printf '  FAIL  %-52s\n' "no workflow found under .github/workflows, so NOTHING was checked"; fail=$((fail+1))
else
  for f in "${files[@]}"; do check 0 "${f#"$ROOT"/}" "$f"; done
fi

echo
echo "A JOB THAT INSTALLS PACKAGES KEEPS NO GIT CREDENTIALS (final re-review, minor)"
# A package's install script runs with the job's checkout: a token left in
# .git/config by actions/checkout is readable by it.
creds=$(python3 - "$ROOT"/.github/workflows/*.yml <<'PY'
import re, sys
bad = []
for f in sys.argv[1:]:
    text = open(f).read()
    jobs = re.split(r'(?m)^  (?=[\w-]+:\s*$)', text.split('\njobs:', 1)[-1])
    for job in jobs:
        if not re.search(r'\b(?:bun|npm|pnpm|yarn) (?:install|ci)\b', job):
            continue
        for step in re.split(r'(?m)^      - ', job):
            if step.startswith('uses: actions/checkout') and 'persist-credentials: false' not in step:
                bad.append(f.rsplit('/', 1)[-1] + ':' + job.split(':', 1)[0].strip())
print(' '.join(bad) or 'none')
PY
)
if [ "$creds" = none ]; then printf '  ok    %-52s\n' "every checkout in an installing job sets persist-credentials: false"; pass=$((pass+1))
else printf '  FAIL  %-52s %s\n' "checkout keeps credentials in an installing job" "$creds"; fail=$((fail+1)); fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
