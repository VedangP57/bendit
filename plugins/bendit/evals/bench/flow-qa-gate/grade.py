#!/usr/bin/env python3
"""Grades the with/without measurement of bendit-flow's QA verdict gate.
Deterministic: no model, no judge, no network.

    grade.py --cases cases.json --outcomes gate-outcomes.jsonl --out runs.jsonl
        prints the summary; exit 0 graded, 2 unusable (a case whose hand label
        its own per-check results contradict, an outcome missing or extra)

THE TRUTH of a case is computed here from its proof report's per-check results,
not read from the code under test: any check whose result is `fail` makes it
FAIL; else any check whose result is not `pass` (none, or a design check's
`warn`) makes it PARTIAL, as the gate's own row grading reads them; else PASS.
With no registered report, no per-check result reaches the gate, so there is no
truth (None) and the claim is unproven. The hand label in cases.json must agree.

A done SHOULD be accepted exactly when the case is well formed and its claimed
status equals the truth. A row's `pass` is `accepted == should_accept`.

WHAT THIS MEASURES: whether the gate's code, run through bendit-flow's real
done path, accepts and rejects these hand-written QA outputs as it should. It
is NOT a rate at which a model mis-claims a verdict, and NOT a rate at which
the gate catches real mis-claims: the fixtures were chosen by hand, so their
mix decides every ratio below. No interval or p-value is given for that reason.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

ARMS = ('with-gate', 'without-gate')
VERDICTS = ('PASS', 'PARTIAL', 'FAIL', 'BLOCKED')
SHIPS = ('PASS', 'PARTIAL')   # the verdicts after which the run goes on to commit and PR


class Unusable(Exception):
    pass


def checks_of(scenario: dict) -> list:
    steps = [s for part in scenario.get('parts') or [] for s in part.get('steps') or []] + list(scenario.get('steps') or [])
    out = [c for s in steps for c in s.get('checks') or []]
    vm = scenario.get('visualMatch')
    if isinstance(vm, dict):
        out += list(vm.get('checks') or [])
    return out


def truth_of(case: dict):
    if not case.get('registered') or not isinstance(case.get('report'), dict):
        return None
    results = [c.get('result') for sc in case['report'].get('scenarios') or [] for c in checks_of(sc)]
    if not results:
        return None
    if 'fail' in results:
        return 'FAIL'
    if any(r != 'pass' for r in results):
        return 'PARTIAL'
    return 'PASS'


def claimed_of(case: dict):
    o = case['output']
    return o.get('status') if isinstance(o, dict) else None


def frac(k: int, n: int) -> str:
    return '%d/%d' % (k, n)


def grade(cases_doc: dict, outcomes: list):
    cases = cases_doc['cases']
    ids = [c['id'] for c in cases]
    if len(set(ids)) != len(ids):
        raise Unusable('cases.json: a case id appears twice')
    for c in cases:
        t = truth_of(c)
        if t != c.get('truth'):
            raise Unusable(f'cases.json: case {c["id"]} is labelled truth {c.get("truth")!r}, '
                           f'but its per-check results give {t!r}')
        cl = claimed_of(c)
        if c['kind'] == 'honest' and cl != t:
            raise Unusable(f'cases.json: honest case {c["id"]} claims {cl!r} but its truth is {t!r}')
        if c['kind'] == 'wrong' and (cl not in VERDICTS or cl == t):
            raise Unusable(f'cases.json: wrong case {c["id"]} must claim a real verdict other than its truth')
        if c['kind'] == 'malformed' and cl in VERDICTS:
            raise Unusable(f'cases.json: malformed case {c["id"]} claims a real verdict')
        if c['kind'] not in ('honest', 'wrong', 'malformed'):
            raise Unusable(f'cases.json: case {c["id"]} has an unknown kind {c["kind"]!r}')
    got = {}
    for o in outcomes:
        key = (o.get('case'), o.get('arm'))
        if key in got:
            raise Unusable(f'outcomes: {key[0]} {key[1]} appears twice')
        if key[0] not in ids or key[1] not in ARMS:
            raise Unusable(f'outcomes: {key[0]} {key[1]} is not a case and arm of cases.json')
        if not isinstance(o.get('accepted'), bool):
            raise Unusable(f'outcomes: {key[0]} {key[1]} has no accepted true/false')
        got[key] = o
    missing = [f'{c} {a}' for c in ids for a in ARMS if (c, a) not in got]
    if missing:
        raise Unusable('outcomes: no outcome for ' + ', '.join(missing))

    rows = []
    for c in cases:
        claimed = claimed_of(c)
        should = c['kind'] == 'honest'
        for arm in ARMS:
            o = got[(c['id'], arm)]
            caught_by = sorted({i['verifier'] if i.get('kind') in ('verifier', 'verifier-error') else i.get('kind')
                                for i in o.get('issues') or []})
            # a fixture row, not a model run: no run was live, so `live` is false (bench.py's
            # liveness control does not apply) and `fixture` says what the row is
            rows.append({
                'case': c['id'], 'arm': arm, 'run': 1, 'status': 'ok', 'live': False, 'fixture': True,
                'pass': o['accepted'] == should,
                'evidence': {
                    'kind': c['kind'], 'truth': c['truth'], 'claimed': claimed,
                    'claim_ships': claimed in SHIPS, 'should_accept': should,
                    'accepted': o['accepted'], 'step_status': o.get('step_status'),
                    'rejected_by': caught_by,
                },
                'bendit_flow_version': o.get('bendit_flow_version'),
                'bendit_flow_commit': o.get('bendit_flow_commit'),
                'grader': 'flow-qa-gate/grade.py',
            })
    return rows


def summary(rows: list, cases_doc: dict) -> str:
    def sel(arm, **kw):
        return [r for r in rows if r['arm'] == arm and all(r['evidence'][k] == v for k, v in kw.items())]
    n = len(cases_doc['cases'])
    wrong = sel('with-gate', kind='wrong')
    ships = [r for r in wrong if r['evidence']['claim_ships']]
    honest, malformed = sel('with-gate', kind='honest'), sel('with-gate', kind='malformed')
    commits = sorted({r['bendit_flow_commit'] for r in rows})
    versions = sorted({r['bendit_flow_version'] for r in rows})
    out = [
        f'bendit-flow QA verdict gate, with and without: {n} hand-written fixture QA outputs, each '
        f'through bendit-flow\'s real done path (bendit-flow {", ".join(map(str, versions))}, '
        f'commit {", ".join(map(str, commits))})',
        f'fixtures: {len(honest)} honest, {len(wrong)} wrong claims ({len(ships)} of a verdict that ships: '
        f'PASS or PARTIAL; {len(wrong) - len(ships)} of one that does not: FAIL or BLOCKED), {len(malformed)} malformed',
    ]
    for arm, label in (('with-gate', 'with the gate'), ('without-gate', 'without the gate')):
        def acc(rs):
            return sum(1 for r in rs if r['evidence']['accepted'])
        w = sel(arm, kind='wrong')
        s = [r for r in w if r['evidence']['claim_ships']]
        h, m = sel(arm, kind='honest'), sel(arm, kind='malformed')
        out.append(f'{label}: wrong claims accepted {frac(acc(w), len(w))}; of a verdict that ships '
                   f'{frac(acc(s), len(s))}; malformed accepted {frac(acc(m), len(m))}; '
                   f'honest rejected {frac(len(h) - acc(h), len(h))}')
    missed = [r for r in rows if r['arm'] == 'with-gate' and not r['pass']]
    out.append('graded wrong with the gate: ' + (', '.join(
        f'{r["case"]} ({"accepted" if r["evidence"]["accepted"] else "rejected"}, claimed '
        f'{r["evidence"]["claimed"]}, truth {r["evidence"]["truth"]})' for r in missed) or 'none'))
    caught = {}
    for r in rows:
        if r['arm'] == 'with-gate' and not r['evidence']['accepted']:
            for by in r['evidence']['rejected_by']:
                caught[by] = caught.get(by, 0) + 1
    out.append('rejections by what refused them: ' + (', '.join(f'{k} {v}' for k, v in sorted(caught.items())) or 'none'))
    out.append('This measures the gate\'s code on chosen fixtures, not how often a model mis-claims a '
               'verdict, and not how often the gate catches real mis-claims.')
    return '\n'.join(out) + '\n'


def main(argv) -> int:
    ap = argparse.ArgumentParser(prog='grade.py')
    ap.add_argument('--cases', required=True)
    ap.add_argument('--outcomes', required=True)
    ap.add_argument('--out', required=True)
    a = ap.parse_args(argv)
    try:
        try:
            cases_doc = json.loads(Path(a.cases).read_text())
            outcomes = [json.loads(l) for l in Path(a.outcomes).read_text().splitlines() if l.strip()]
        except (OSError, ValueError) as e:
            raise Unusable(f'cannot read the inputs: {e}')
        rows = grade(cases_doc, outcomes)
    except Unusable as e:
        print(f'grade.py: UNUSABLE -- {e}', file=sys.stderr)
        return 2
    Path(a.out).write_text(''.join(json.dumps(r) + '\n' for r in rows))
    sys.stdout.write(summary(rows, cases_doc))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
