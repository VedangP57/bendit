#!/usr/bin/env bash
# The with/without measurement of bendit-flow's QA verdict gate, end to end.
# No model and no network: measure.ts sends each fixture QA done through
# bendit-flow's real done path (under bendit-flow's scripts/test-env.sh, with a
# temp home and fake credential tools) and through a path that trusts the
# claimed verdict; grade.py grades both deterministically.
#
#   bash plugins/bendit/evals/bench/flow-qa-gate/run.sh [OUT_DIR [CASES_FILE]]
#
# OUT_DIR defaults to a NEW temp folder, so a reproduction never overwrites the
# published runs in results/2026-12-02-flow-qa-gate/ (before-fix/ and after-fix/
# used cases-17.json; after-review/ cases-20.json; after-final/ cases.json). OUT_DIR must not exist yet.
# CASES_FILE defaults to cases.json. It writes gate-outcomes.jsonl (what each arm
# did), runs.jsonl (one graded row per case and arm) and summary.txt.
# Needs bun and bendit-flow's node_modules (cd plugins/bendit-flow && bun install).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
FLOW="$(cd "$HERE/../../../../bendit-flow" && pwd)"
if [ "$#" -ge 1 ]; then
  [ -e "$1" ] && { echo "run.sh: $1 already exists; give a new folder" >&2; exit 2; }
  mkdir -p "$1"; OUT="$(cd "$1" && pwd)"
else
  OUT="$(mktemp -d "${TMPDIR:-/tmp}/flow-qa-gate.XXXXXX")"
fi
CASES="$(cd "$(dirname "${2:-$HERE/cases.json}")" && pwd)/$(basename "${2:-$HERE/cases.json}")"
( cd "$FLOW" && scripts/test-env.sh bun "$HERE/measure.ts" "$CASES" ) > "$OUT/gate-outcomes.jsonl"
python3 -I -B "$HERE/grade.py" --cases "$CASES" --outcomes "$OUT/gate-outcomes.jsonl" \
  --out "$OUT/runs.jsonl" > "$OUT/summary.txt"
cat "$OUT/summary.txt"
echo "run.sh: written to $OUT"
