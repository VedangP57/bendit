#!/usr/bin/env bash
# The with/without measurement of bendit-flow's QA verdict gate, end to end.
# No model and no network: measure.ts sends each fixture QA done in cases.json
# through bendit-flow's real done path (under bendit-flow's scripts/test-env.sh,
# with a temp home and fake credential tools) and through a path that trusts the
# claimed verdict; grade.py grades both deterministically.
#
#   bash plugins/bendit/evals/bench/flow-qa-gate/run.sh [OUT_DIR]
#
# OUT_DIR defaults to results/2026-12-02-flow-qa-gate/after-fix (before-fix/ is the first run,
# kept as found). It gets gate-outcomes.jsonl
# (what each arm did), runs.jsonl (one graded row per case and arm) and summary.txt.
# Needs bun and bendit-flow's node_modules (cd plugins/bendit-flow && bun install).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
FLOW="$(cd "$HERE/../../../../bendit-flow" && pwd)"
OUT="${1:-$HERE/../results/2026-12-02-flow-qa-gate/after-fix}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
( cd "$FLOW" && scripts/test-env.sh bun "$HERE/measure.ts" ) > "$OUT/gate-outcomes.jsonl"
python3 -I -B "$HERE/grade.py" --cases "$HERE/cases.json" --outcomes "$OUT/gate-outcomes.jsonl" \
  --out "$OUT/runs.jsonl" > "$OUT/summary.txt"
cat "$OUT/summary.txt"
