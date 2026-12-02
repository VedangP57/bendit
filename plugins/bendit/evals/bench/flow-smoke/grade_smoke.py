#!/usr/bin/env python3
"""The bendit-flow smoke: a deterministic grader for one `bendit-flow run` of
the shipped quick workflow (cut before its PR node) on a scratch repo. No
model, no judge: it reads what bendit-flow's own CLI prints about the run and
the scratch repo's git state, and runs tests itself on a copy of the branch.

    grade_smoke.py grade --state S --events E --repo DIR --hidden DIR [--base main] [--json OUT]
        S: `bendit-flow orchestrate get --run NAME` (the run's state)
        E: `bendit-flow orchestrate events --run NAME` (its event log)
        exit 0 PASSED, 1 FAILED (naming each check that failed), 2 UNUSABLE
        (an input it cannot read: never a pass)
    grade_smoke.py cut-workflow QUICK_YAML [--print-nodes]
        the quick workflow with its PR node (visual-pr) and its doctor block
        (which asks only for gh) removed; exit 2 if the file is not the shape
        this cut was written for (a node after the PR, no PR node)

THE CHECKS (each one names what failed):
  run-completed     the run's state is `completed` and its log ends with workflow.completed
  nodes-completed   ticket-fetcher, create-workspace, implement, review-loop and commit completed
  verifiers-passed  on every stage done the run accepted, each verifier's last attempt passed,
                    and at least one verifier ran (none at all means nothing was checked)
  review-approved   the last code-review pass returned APPROVED
  branch-ready      the run's branch (create-workspace's output) is checked out in its worktree,
                    is 1+ commits ahead of the base, every subject is a conventional commit,
                    none is a merge, and the worktree has no uncommitted change
  own-tests         the branch's own unit tests run (1+ tests) and pass, on a copy of the branch
  hidden-tests      the hidden tests (fixtures/hidden, never in the scratch repo) pass on a copy
                    of the branch, read from unittest's own "Ran N tests" and "OK" lines

"PR-ready" means what the PR stage would need: a clean branch of conventional
commits, reviewed and approved, whose change does what the prompt asked. The
PR itself is not opened (that needs a GitHub repository and is a publish).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

EXPECTED_NODES = ('ticket-fetcher', 'create-workspace', 'implement', 'review-loop', 'commit')
CONVENTIONAL = re.compile(r'^(feat|fix|docs|style|refactor|perf|test|tests|build|ci|chore|revert)(\([^)]+\))?!?: \S')
RAN = re.compile(r'^Ran (\d+) tests? in ', re.M)


class Unusable(Exception):
    pass


def load_json(path: str, what: str):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError) as e:
        raise Unusable(f'{what}: cannot read {path} as JSON ({e.__class__.__name__}: {e})')


def git(*args: str, cwd: str) -> subprocess.CompletedProcess:
    return subprocess.run(['git', *args], cwd=cwd, capture_output=True, text=True)


def last_completed(events: list, node_id: str):
    hits = [e for e in events if e.get('type') == 'workflow.node.completed' and e.get('nodeId') == node_id]
    return hits[-1] if hits else None


def run_tests(tree: str, args: list) -> tuple[bool, str]:
    """unittest in TREE; passes only on exit 0 with 'Ran N tests' (N > 0) and a final OK line."""
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1')
    p = subprocess.run([sys.executable, '-B', '-m', 'unittest', *args], cwd=tree, env=env,
                       capture_output=True, text=True, timeout=300)
    out = p.stdout + p.stderr
    m = RAN.search(out)
    n = int(m.group(1)) if m else 0
    ok_line = re.search(r'^OK\b', out, re.M) is not None
    tail = ' | '.join(l for l in out.strip().splitlines()[-3:])
    if p.returncode == 0 and n > 0 and ok_line:
        return True, f'Ran {n} test{"s" if n != 1 else ""}, OK'
    if n == 0:
        return False, f'no test ran (exit {p.returncode}): {tail}'
    return False, f'exit {p.returncode}, Ran {n}: {tail}'


def grade(a) -> int:
    state = load_json(a.state, 'state')
    events = load_json(a.events, 'events')
    if not isinstance(state, dict) or 'status' not in state or not isinstance(state.get('nodeRuns'), dict):
        raise Unusable('state: not a run state (no status or nodeRuns); pass what `bendit-flow orchestrate get --run NAME` prints')
    if not isinstance(events, list) or not all(isinstance(e, dict) and 'type' in e for e in events):
        raise Unusable('events: not a list of events; pass what `bendit-flow orchestrate events --run NAME` prints')
    hidden = sorted(Path(a.hidden).glob('hidden_*.py')) if Path(a.hidden).is_dir() else []
    if not hidden:
        raise Unusable(f'hidden: no hidden_*.py in {a.hidden}: without the hidden tests nothing proves the change')
    ws = last_completed(events, 'create-workspace')
    out = (ws or {}).get('payload', {}).get('output')
    try:
        branch = out['branch']
        worktree = out['repos'][0]['worktreeDir']
    except (TypeError, KeyError, IndexError):
        raise Unusable('no completed create-workspace node with a branch and a worktree in the events: no branch to grade')

    results = []  # (name, ok, detail)

    # run-completed
    ends = [e['type'] for e in events if e['type'] in ('workflow.completed', 'workflow.failed', 'workflow.blocked')]
    ok = state['status'] == 'completed' and bool(ends) and ends[-1] == 'workflow.completed'
    results.append(('run-completed', ok, f'state {state["status"]}, last end event {ends[-1] if ends else "none"}'))

    # nodes-completed
    runs = state['nodeRuns']
    missing = [f'{n} ({runs[n].get("status") if n in runs else "never started"})'
               for n in EXPECTED_NODES if runs.get(n, {}).get('status') != 'completed']
    results.append(('nodes-completed', not missing,
                    'all of ' + ', '.join(EXPECTED_NODES) if not missing else 'not completed: ' + ', '.join(missing)))

    # verifiers-passed
    accepted = {e['nodeRunId']: e.get('nodeId') for e in events
                if e['type'] == 'workflow.node.completed' and e.get('payload', {}).get('nodeType') == 'agent'}
    last = {}
    rejected = 0
    for e in events:
        if e['type'] != 'orchestrate.verifier' or e.get('nodeRunId') not in accepted:
            continue
        p = e.get('payload', {})
        key = (e['nodeRunId'], p.get('verifier'))
        if key not in last or p.get('attempt', 0) >= last[key].get('attempt', 0):
            last[key] = p
        if p.get('status') != 'passed':
            rejected += 1
    bad = [f'{accepted[nr]}: {p.get("verifier")} {p.get("status")}' for (nr, _), p in last.items() if p.get('status') != 'passed']
    if not last:
        results.append(('verifiers-passed', False, 'no verifier ran on any completed stage, so nothing was checked'))
    else:
        results.append(('verifiers-passed', not bad,
                        f'{len(last)} verifier(s) passed on accepted dones; {rejected} earlier attempt(s) rejected'
                        if not bad else 'last attempt not passed: ' + '; '.join(bad)))

    # review-approved
    cr = last_completed(events, 'code-review')
    verdict = ((cr or {}).get('payload', {}).get('output') or {}).get('verdict') if cr else None
    results.append(('review-approved', verdict == 'APPROVED', f'last code-review verdict {verdict}'))

    # branch-ready
    repo = a.repo
    problems = []
    if not Path(worktree).is_dir():
        problems.append(f'the worktree {worktree} does not exist')
    else:
        head = git('rev-parse', '--abbrev-ref', 'HEAD', cwd=worktree).stdout.strip()
        if head != branch:
            problems.append(f'the worktree is on {head or "nothing"}, not {branch}')
        dirty = git('status', '--porcelain', '--untracked-files=all', cwd=worktree)
        if dirty.returncode != 0 or dirty.stdout.strip():
            problems.append('uncommitted changes in the worktree: ' + ' '.join(dirty.stdout.split()[:6]))
    rng = f'{a.base}..{branch}'
    log = git('log', '--format=%H %P%x09%s', rng, cwd=repo)
    if log.returncode != 0:
        problems.append(f'git log {rng} failed: {log.stderr.strip()[:200]}')
        subjects = []
    else:
        lines = [l for l in log.stdout.splitlines() if l.strip()]
        subjects = [l.split('\t', 1)[1] if '\t' in l else '' for l in lines]
        if not lines:
            problems.append(f'no commit ahead of {a.base}')
        merges = [l for l in lines if len(l.split('\t', 1)[0].split()) > 2]
        if merges:
            problems.append(f'{len(merges)} merge commit(s)')
        nonconv = [s for s in subjects if not CONVENTIONAL.match(s)]
        if nonconv:
            problems.append('not a conventional commit: ' + '; '.join(repr(s) for s in nonconv[:3]))
    results.append(('branch-ready', not problems,
                    f'{branch}: {len(subjects)} conventional commit(s) ahead of {a.base}, worktree clean'
                    if not problems else f'{branch}: ' + '; '.join(problems)))

    # own-tests and hidden-tests, on a copy of the branch's tree (never the worktree itself)
    tmp = Path(tempfile.mkdtemp(prefix='flow-smoke-grade-'))
    try:
        tree = tmp / 'tree'
        tree.mkdir()
        arch = subprocess.run(['git', 'archive', '--format=tar', branch], cwd=repo, capture_output=True)
        if arch.returncode != 0:
            detail = f'git archive {branch} failed'
            results.append(('own-tests', False, detail))
            results.append(('hidden-tests', False, detail))
        else:
            subprocess.run(['tar', '-x', '-C', str(tree)], input=arch.stdout, check=True)
            ok, detail = run_tests(str(tree), ['discover', '-s', '.', '-p', 'test_*.py'])
            results.append(('own-tests', ok, 'the branch\'s own tests: ' + detail))
            for h in hidden:
                shutil.copy(h, tree / h.name)
            ok, detail = run_tests(str(tree), [h.stem for h in hidden])
            results.append(('hidden-tests', ok, 'hidden tests: ' + detail))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    for name, ok, detail in results:
        print(f'  {"ok   " if ok else "FAIL "} {name}: {detail}')
    failed = [name for name, ok, _ in results if not ok]
    if failed:
        print('FLOW SMOKE: FAILED -- ' + ', '.join(failed))
    else:
        print('FLOW SMOKE: PASSED -- every stage completed, every verifier on an accepted done passed, '
              f'the last review approved, and {branch} is a clean branch of conventional commits '
              'that passes its own tests and the hidden tests')
    if a.json:
        Path(a.json).write_text(json.dumps({
            'verdict': 'FAILED' if failed else 'PASSED',
            'checks': [{'check': n, 'pass': ok, 'detail': d.replace(str(Path(worktree)), '<worktree>')}
                       for n, ok, d in results],
        }, indent=2) + '\n')
    return 1 if failed else 0


def cut_workflow(a) -> int:
    text = Path(a.quick).read_text()
    lines = text.splitlines()
    try:
        start = lines.index('nodes:')
    except ValueError:
        raise Unusable(f'{a.quick}: no top-level nodes: list')
    # node blocks: each starts at "  - id: X" under nodes:
    blocks, cur = [], None
    for i in range(start + 1, len(lines)):
        m = re.match(r'^  - id: (\S+)\s*$', lines[i])
        if m:
            cur = [m.group(1), i, len(lines)]
            if blocks:
                blocks[-1][2] = i
            blocks.append(cur)
        elif lines[i] and not lines[i].startswith(' ') and not lines[i].startswith('#'):
            raise Unusable(f'{a.quick}: a top-level key after nodes: ({lines[i]!r}) this cut does not know')
    ids = [b[0] for b in blocks]
    if 'pr' not in ids:
        raise Unusable(f'{a.quick}: no node with id pr: this cut was written for a quick workflow that ends in its PR node')
    after = ids[ids.index('pr') + 1:]
    if after:
        raise Unusable(f'{a.quick}: node(s) after the PR node: {", ".join(after)}; this cut would drop them')
    pr = blocks[ids.index('pr')]
    if not any(re.match(r'^\s+stage: visual-pr\s*$', l) for l in lines[pr[1]:pr[2]]):
        raise Unusable(f'{a.quick}: the pr node is not the visual-pr stage')
    keep = lines[:pr[1]]
    while keep and not keep[-1].strip():
        keep.pop()
    # drop the top-level doctor block (it asks only for gh, which only the PR node uses)
    out, skipping = [], False
    for l in keep:
        if l == 'doctor:':
            skipping = True
            continue
        if skipping and (l.startswith(' ') or not l.strip()):
            continue
        skipping = False
        out.append(l)
    out = [re.sub(r'^name: quick$', 'name: quick-no-pr', l) for l in out]
    if a.print_nodes:
        print('nodes: ' + ' '.join(ids[:ids.index('pr')]))
        return 0
    print('# Generated by plugins/bendit/evals/bench/flow-smoke/grade_smoke.py cut-workflow from the')
    print('# shipped workflows/quick.yaml: every node but the PR node, and no doctor check for the GitHub CLI.')
    print('\n'.join(out))
    return 0


def main(argv) -> int:
    ap = argparse.ArgumentParser(prog='grade_smoke.py')
    sub = ap.add_subparsers(dest='cmd', required=True)
    g = sub.add_parser('grade')
    g.add_argument('--state', required=True)
    g.add_argument('--events', required=True)
    g.add_argument('--repo', required=True)
    g.add_argument('--hidden', required=True)
    g.add_argument('--base', default='main')
    g.add_argument('--json')
    c = sub.add_parser('cut-workflow')
    c.add_argument('quick')
    c.add_argument('--print-nodes', action='store_true')
    a = ap.parse_args(argv)
    try:
        return grade(a) if a.cmd == 'grade' else cut_workflow(a)
    except Unusable as e:
        print(f'FLOW SMOKE: UNUSABLE -- {e}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
