#!/usr/bin/env python3
"""/bendit:test-health: run a repo's APPROVED harness several times and say
which tests are flaky, which fail every time, and which are slow.

    python3 test-health.py [--runs N] [--budget SECONDS] [--slow SECONDS]
                           [--seed N] [--root DIR] [--json]

WHAT IT RUNS. Only the repo's declared harness, `.claude/verify-harness`, and
only while the person's approval list (trusted-harnesses.json, written by
`require-verification.py --trust` at a terminal) holds that file's exact
sha256 for this repo -- the same check, the same command (harness_command) and
the same runner (_run_harness: own process group, killed whole on timeout) as
the Stop gate. No harness, an unapproved one, or one that changed since it was
approved: refused (exit 2), and nothing runs. The file is read again before
every run; if its bytes or its approval changed, the runs stop there.

WHAT IT WRITES. Nothing. It is not a Stop-gate verdict: no `verified` stamp,
no pending list cleared, no mark, no fires.jsonl line, no session index. The
gate still runs the harness itself at the next stop. (The harness itself may
write whatever it writes when the gate runs it.)

HOW LONG. --runs defaults to 3 and is capped at MAX_RUNS. Each run gets the
gate's own per-run limit (BENDIT_HARNESS_TIMEOUT, default 300 s), and every run
together gets --budget (default 540 s, below the Bash tool's 600 s ceiling;
capped there too: MAX_BUDGET). A run the budget cut short is reported as cut, and is
not counted as a pass or a fail.

SHUFFLED, WHERE THE HARNESS SUPPORTS IT. A harness is one shell command, so
bendit cannot reorder its tests. Each run gets BENDIT_SHUFFLE_SEED in its
environment (a different seed per run, printed), and a harness that passes it
to its runner shuffles: e.g. `go test -shuffle=${BENDIT_SHUFFLE_SEED:-off}`,
`pytest -p randomly -p "randomly_seed=..."` (pytest-randomly), `jest
--randomize --seed=$BENDIT_SHUFFLE_SEED`, `vitest --sequence.shuffle
--sequence.seed=$BENDIT_SHUFFLE_SEED`. The report says whether the harness's
command names the variable; it cannot see whether a script the command calls
reads it, so a harness that does not name it is "not known to be shuffled",
never "shuffled".

WHAT IT MEASURES, from code, per completed run (one that exited, not timed
out or cut):
  * the harness as a whole: its exit code (the verdict, as in the gate) and
    its wall time;
  * per test, when the harness says: the LAST line of its stdout (within the
    last SCAN bytes, at most LINE_MAX long) that parses as a JSON object with a
    boolean "pass" and either a "tests" list or a non-empty "findings" list --
    the gate's structured-findings line, with an optional "tests" list of
    {"test": name, "pass": bool, "seconds": number?}. Without one, the gate's
    own FAIL lines (`FAIL ...`, `=== x: FAILED`) name failures.
A run that exited 0 passed every test (the exit code is the verdict) unless
its "tests" list says otherwise. In a failing run with no "tests" list, a test
it did not name is UNKNOWN for that run, not a pass.
  flaky    failed in at least one run and passed in at least one (needs 2 runs)
  failing  failed in every completed run
  partial  failed in some runs and unknown in the rest
  slow     median "seconds" at or above --slow (default 1.0)
Anything it could not measure is reported as "not measured, because ...", and
in --json as null with a "why" -- never as 0.

Exit 0: at least one run completed, every completed run passed, none timed out
and no test was flaky or failing. Exit 1: a report with a problem in it (or no
run completed). Exit 2: refused, nothing ran.
"""
import argparse
import hashlib
import importlib.util
import json
import math
import os
import random
import signal
import re
import statistics
import sys
import time
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_RUNS = 3
MAX_RUNS = 10
DEFAULT_BUDGET = 540.0
MAX_BUDGET = 540.0       # the Bash tool stops a call at 600 s; nothing may outlive it
DEFAULT_SLOW = 1.0
SEED_ENV = 'BENDIT_SHUFFLE_SEED'
SCAN = 1 << 20           # characters searched for the JSON line, from the end
LINE_MAX = 1 << 20       # longest JSON line parsed
TESTS_MAX = 5000         # entries read from one "tests" list
NAME_CHARS = 200
SHOW_MAX = 20            # names listed per category; the rest are counted
_CONTROL = re.compile('[\x00-\x1f\x7f-\x9f؜‎‏‪-‮⁦-⁩]')
ALL = 'all'              # a run that passed every test


def _gate():
    spec = importlib.util.spec_from_file_location(
        'bendit_rv', os.path.join(HERE, 'require-verification.py'))
    rv = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(rv)
    return rv


def clean(text) -> str:
    return _CONTROL.sub('?', str(text))[:NAME_CHARS]


def _identity(f):
    """The name one finding is counted under across runs."""
    if isinstance(f, str):
        return clean(f.strip()) or None
    if isinstance(f, dict):
        if isinstance(f.get('test'), str) and f['test'].strip():
            return clean(f['test'].strip())
        if isinstance(f.get('file'), str) and f['file'].strip():
            line = f.get('line')
            return clean(f['file'].strip() + (f':{line}' if isinstance(line, int) else ''))
    try:
        return clean(json.dumps(f, sort_keys=True, separators=(',', ':')))
    except (TypeError, ValueError):
        return None


def structured(out: str):
    """The harness's JSON line as (tests, findings, malformed) or None.
    tests: [(name, passed, seconds or None)] or None; findings: [name]."""
    for line in reversed(out[-SCAN:].splitlines()):
        line = line.strip()
        if not line.startswith('{') or len(line) > LINE_MAX:
            continue
        try:
            obj = json.loads(line)
        except ValueError:
            continue
        if not isinstance(obj, dict) or not isinstance(obj.get('pass'), bool):
            continue
        tests, findings = obj.get('tests'), obj.get('findings')
        has_tests = isinstance(tests, list)
        has_findings = isinstance(findings, list) and len(findings) > 0
        if not (has_tests or has_findings):
            continue
        parsed, bad = None, 0
        if has_tests:
            parsed = []
            for t in tests[:TESTS_MAX]:
                if not (isinstance(t, dict) and isinstance(t.get('test'), str) and t['test'].strip()
                        and isinstance(t.get('pass'), bool)):
                    bad += 1
                    continue
                sec = t.get('seconds')
                ok = (isinstance(sec, (int, float)) and not isinstance(sec, bool)
                      and math.isfinite(sec) and sec >= 0)
                if sec is not None and not ok:
                    bad += 1
                parsed.append((clean(t['test'].strip()), t['pass'], float(sec) if ok else None))
            bad += max(0, len(tests) - TESTS_MAX)
        names = [n for n in (_identity(f) for f in (findings if has_findings else [])) if n]
        return parsed, names, bad
    return None


def judge_run(rc, out: str, rv) -> dict:
    """What one completed run says, per test."""
    r = {'source': None, 'passed': set(), 'failed': set(), 'times': {}, 'malformed': 0}
    s = structured(out)
    if s is not None and s[0] is not None:
        tests, _names, bad = s
        r['source'], r['malformed'] = 'tests', bad
        for name, ok, sec in tests:
            (r['passed'] if ok else r['failed']).add(name)
            if sec is not None:
                r['times'][name] = sec
        r['passed'] -= r['failed']          # a name listed both ways counts as failed
        return r
    if rc == 0:
        r['source'], r['passed'] = 'exit 0', ALL
        return r
    if s is not None and s[1]:
        r['source'], r['failed'], r['malformed'] = 'findings', set(s[1]), s[2]
        return r
    lines = [clean(l.strip()) for l in rv._failure_lines(out)]
    if lines:
        r['source'], r['failed'] = 'FAIL lines', set(lines)
    return r


def classify(runs: list) -> dict:
    """flaky / failing / partial over the completed runs' per-test results."""
    done = [r for r in runs if r['completed']]
    names = set()
    for r in done:
        names |= r['tests']['failed']
        if r['tests']['passed'] != ALL:
            names |= r['tests']['passed']
    flaky, failing, partial = [], [], []
    for n in sorted(names):
        f = sum(1 for r in done if n in r['tests']['failed'])
        p = sum(1 for r in done if r['tests']['passed'] == ALL or n in r['tests']['passed'])
        if f == 0:
            continue
        row = {'test': n, 'failed': f, 'passed': p, 'unknown': len(done) - f - p}
        if p:
            flaky.append(row)
        elif f == len(done):
            failing.append(row)
        else:
            partial.append(row)
    return {'flaky': flaky, 'failing': failing, 'partial': partial}


def _shuffle_text(cmd: str):
    if SEED_ENV in cmd:
        return True, (f'the harness command names {SEED_ENV}, so each run got its own seed '
                      f'(bendit does not check what the harness does with it)')
    return False, (f'not known to be shuffled: the harness command does not name {SEED_ENV}, so '
                   f'every run used the harness\'s usual order (a script it calls might read the variable; '
                   f'bendit cannot tell)')


def _fmt_s(x) -> str:
    return f'{x:.1f}s'


# KILLED, IT TAKES THE HARNESS WITH IT. The harness runs in a session of its
# own (so a timeout kills its whole group), which also means a signal to this
# script never reaches it: killed by Esc on the Bash call, a Ctrl-C or a hangup,
# test-health exited and left the suite running, orphaned. So on SIGTERM,
# SIGINT and SIGHUP the running harness's group is killed first.
_RUNNING: list = []


def _on_signal(signum, _frame):
    for p in list(_RUNNING):
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
    os._exit(128 + signum)


def main(argv) -> int:
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, _on_signal)
    ap = argparse.ArgumentParser(prog='test-health.py',
                                 description="Run the approved harness N times; report flaky, failing and slow tests.")
    ap.add_argument('--runs', type=int, default=DEFAULT_RUNS, help=f'runs (default {DEFAULT_RUNS}, at most {MAX_RUNS})')
    ap.add_argument('--budget', type=float, default=DEFAULT_BUDGET,
                    help=f'seconds for every run together (default {DEFAULT_BUDGET:.0f}, at most {MAX_BUDGET:.0f})')
    ap.add_argument('--slow', type=float, default=DEFAULT_SLOW, help='a test is slow at this median, in seconds')
    ap.add_argument('--seed', type=int, help=f'first {SEED_ENV} (run i gets seed+i); default random')
    ap.add_argument('--root', help='the repo (default: CLAUDE_PROJECT_DIR, else this folder)')
    ap.add_argument('--json', action='store_true', help='print the report as JSON')
    args = ap.parse_args(argv)
    notes = []
    if args.runs < 1:
        ap.error('--runs must be 1 or more')
    if args.runs > MAX_RUNS:
        notes.append(f'--runs {args.runs} is above the cap, so {MAX_RUNS} runs were asked for')
        args.runs = MAX_RUNS
    if not (args.budget > 0) or not math.isfinite(args.budget):
        ap.error('--budget must be a positive number of seconds')
    if args.budget > MAX_BUDGET:
        notes.append(f'--budget {args.budget:.0f} is above the cap, so {MAX_BUDGET:.0f}s was used')
        args.budget = MAX_BUDGET
    if not (args.slow > 0) or not math.isfinite(args.slow):
        ap.error('--slow must be a positive number of seconds')

    rv = _gate()
    start = Path(args.root or os.environ.get('CLAUDE_PROJECT_DIR') or os.getcwd())
    root = rv.repo_root(start.resolve()) if start.exists() else None
    if root is None:
        print(f'[bendit] test-health: {start} is not inside a git repository, so there is no '
              f'harness to run. Nothing ran.', file=sys.stderr)
        return 2
    declared = root / '.claude' / 'verify-harness'
    if not declared.is_file():
        print(f'[bendit] test-health: {root.name} has no .claude/verify-harness. test-health runs '
              f'only a declared harness that a person approved; nothing ran. /bendit:verify '
              f'explains how a repo declares one.', file=sys.stderr)
        return 2
    try:
        data = declared.read_bytes()    # read ONCE: what is checked is what runs
    except OSError as e:
        print(f'[bendit] test-health: cannot read {declared} ({type(e).__name__}). Nothing ran.',
              file=sys.stderr)
        return 2
    cmd = rv.harness_command(data)
    if not cmd:
        print(f'[bendit] test-health: {declared} holds no command. Nothing ran.', file=sys.stderr)
        return 2
    state = rv._trust_state(root, data)
    if state != 'trusted':
        why = {'never': 'nobody has approved it on this machine',
               'changed': 'it changed since it was approved'}.get(
            state, 'the approval list ' + state[len('unreadable: '):])
        print(f'[bendit] test-health refuses: {declared} is not approved ({why}). It runs only '
              f'the exact harness a person approved, as the Stop gate does. Nothing ran.\n'
              f'The person approves it in their own terminal:\n  {rv.trust_command(root)}',
              file=sys.stderr)
        return 2
    sha = hashlib.sha256(data).hexdigest()

    per_run = rv.harness_budget()
    base = args.seed if args.seed is not None else random.SystemRandom().randrange(1, 2 ** 31)
    shuffled, order = _shuffle_text(cmd)
    deadline = time.monotonic() + args.budget
    runs, stopped = [], None
    for i in range(args.runs):
        try:
            now = declared.read_bytes()
        except OSError:
            now = None
        if now != data:
            stopped = f'the harness file changed after run {i}, so the runs stopped there'
            break
        if rv._trust_state(root, data) != 'trusted':
            stopped = f'its approval changed after run {i}, so the runs stopped there'
            break
        left = deadline - time.monotonic()
        if left < 1:
            stopped = f'the {args.budget:g}s budget was spent after run {i}'
            break
        limit = min(per_run, left)
        seed = base + i
        os.environ[SEED_ENV] = str(seed)
        t0 = time.monotonic()
        try:
            rc, out = rv._run_harness(cmd, root, limit, started=_RUNNING.append)
        except OSError as e:
            stopped = f'the harness could not start ({e})'
            break
        _RUNNING.clear()
        took = time.monotonic() - t0
        cut = rc is None and limit < per_run
        run = {'n': i + 1, 'seed': seed, 'exit': rc, 'seconds': round(took, 3),
               'timed_out': rc is None and not cut, 'cut': cut, 'completed': rc is not None}
        run['tests'] = judge_run(rc, out, rv) if rc is not None else None
        runs.append(run)
        if cut:
            stopped = f'run {i + 1} was cut short by the {args.budget:g}s budget'
            break

    report = build(root, sha, cmd, args, per_run, base, shuffled, order, runs, stopped, notes)
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(render(report))
    return report['exit']


def build(root, sha, cmd, args, per_run, base, shuffled, order, runs, stopped, notes) -> dict:
    done = [r for r in runs if r['completed']]
    passed = sum(1 for r in done if r['exit'] == 0)
    failed = len(done) - passed
    timed_out = sum(1 for r in runs if r['timed_out'])
    cut = sum(1 for r in runs if r['cut'])
    if not done:
        verdict, vwhy = None, ('no run completed' + (f' ({stopped})' if stopped else '')
                               + (f'; {timed_out} timed out after {per_run:g}s' if timed_out else ''))
    elif failed == 0:
        verdict, vwhy = 'passed every run', None
    elif passed == 0:
        verdict, vwhy = 'FAILING', None
    else:
        verdict, vwhy = 'FLAKY', None

    # Per test.
    tests = {'flaky': None, 'failing': None, 'partial': None, 'sources': [], 'why': None}
    named = [r for r in done if r['tests']['source'] is not None]
    if not done:
        tests['why'] = 'no run completed'
    elif not [r for r in done if r['tests']['source'] in ('tests', 'findings', 'FAIL lines')] \
            and any(r['exit'] != 0 for r in done):
        tests['why'] = ('the harness printed neither a JSON line with a "tests" list or '
                        '"findings", nor FAIL lines, so a failing run names no test; only the '
                        'harness as a whole was measured')
    else:
        c = classify(runs)
        tests.update(c)
        tests['sources'] = sorted({r['tests']['source'] for r in named})
        if len(done) < 2:
            tests['flaky'] = None
            tests['flaky_why'] = f'only {len(done)} run completed (flaky needs at least 2)'
    unnamed = sum(1 for r in done if r['exit'] != 0 and r['tests']['source'] is None)
    malformed = sum(r['tests']['malformed'] for r in done)

    # Slow.
    times = {}
    for r in done:
        for n, s in r['tests']['times'].items():
            times.setdefault(n, []).append(s)
    if not done:
        slow = {'measured': False, 'why': 'no run completed', 'threshold': args.slow, 'tests': None}
    elif not times:
        slow = {'measured': False, 'threshold': args.slow, 'tests': None,
                'why': 'the harness did not print per-test times ("seconds" in a "tests" list on '
                       'its JSON line)'}
    else:
        med = sorted(((n, statistics.median(v)) for n, v in times.items()), key=lambda x: (-x[1], x[0]))
        slow = {'measured': True, 'why': None, 'threshold': args.slow, 'timed': len(med),
                'tests': [{'test': n, 'median_seconds': round(m, 3)} for n, m in med if m >= args.slow]}
    wall = [r['seconds'] for r in done]
    healthy = (bool(done) and failed == 0 and timed_out == 0
               and not (tests.get('flaky') or tests.get('failing') or tests.get('partial')))
    return {
        'repo': str(root), 'harness': cmd, 'sha256': sha, 'notes': notes,
        'runs_asked': args.runs, 'runs_completed': len(done), 'budget_seconds': args.budget,
        'per_run_limit_seconds': per_run, 'first_seed': base,
        'order': {'seed_env': SEED_ENV, 'harness_names_it': shuffled, 'text': order},
        'stopped': stopped, 'runs': [{k: v for k, v in r.items() if k != 'tests'} for r in runs],
        'harness_result': {'passed': passed, 'failed': failed, 'timed_out': timed_out, 'cut': cut,
                           'verdict': verdict, 'why': vwhy},
        'tests': tests, 'unnamed_failing_runs': unnamed, 'malformed_entries': malformed,
        'slow': slow,
        'wall_seconds': ({'min': min(wall), 'median': round(statistics.median(wall), 3), 'max': max(wall)}
                         if wall else None),
        'verdict_written': False,
        'exit': 0 if healthy else 1,
    }


def _rows(rows, what) -> list:
    out = [f'    - {r["test"]}  ({what(r)})' for r in rows[:SHOW_MAX]]
    if len(rows) > SHOW_MAX:
        out.append(f'    (+{len(rows) - SHOW_MAX} more)')
    return out


def render(rep: dict) -> str:
    L = [f'[bendit] test-health for {Path(rep["repo"]).name}: its approved harness '
         f'(sha256 {rep["sha256"][:12]}), {rep["runs_asked"]} runs asked, '
         f'{rep["runs_completed"]} completed']
    first = rep['harness'].splitlines()[0] if rep['harness'] else ''
    more = ' ...' if '\n' in rep['harness'] else ''
    L.append(f'  harness: {clean(first)}{more}')
    for n in rep['notes']:
        L.append(f'  note: {n}')
    L.append(f'  order: {rep["order"]["text"]}')
    L.append(f'  limits: {rep["budget_seconds"]:.0f}s for every run together, '
             f'{rep["per_run_limit_seconds"]:.0f}s per run')
    for r in rep['runs']:
        if r['cut']:
            res = f'cut short by the budget after {_fmt_s(r["seconds"])} (not counted)'
        elif r['timed_out']:
            res = f'timed out after {_fmt_s(r["seconds"])}'
        else:
            res = f'exit {r["exit"]}, {_fmt_s(r["seconds"])}'
        L.append(f'    run {r["n"]}  seed {r["seed"]}  {res}')
    if rep['stopped']:
        L.append(f'  stopped: {rep["stopped"]}')
    h = rep['harness_result']
    if h['verdict'] is None:
        L.append(f'  harness as a whole: not measured, because {h["why"]}')
    else:
        L.append(f'  harness as a whole: {h["verdict"]} (passed {h["passed"]} of '
                 f'{rep["runs_completed"]} completed runs)'
                 + (f'; {h["timed_out"]} more timed out' if h['timed_out'] else ''))
    t = rep['tests']
    if t['why']:
        L.append(f'  per test: not measured, because {t["why"]}')
    else:
        L.append(f'  per test, from: {", ".join(t["sources"]) or "exit codes"}'
                 + (f' ({rep["unnamed_failing_runs"]} failing run(s) named no test: unknown there)'
                    if rep['unnamed_failing_runs'] else ''))
        if t['flaky'] is None:
            L.append(f'  flaky: not measured, because {t.get("flaky_why")}')
        else:
            L.append(f'  flaky (failed and passed across runs): {len(t["flaky"])}')
            L += _rows(t['flaky'], lambda r: f'failed {r["failed"]}, passed {r["passed"]}'
                       + (f', unknown {r["unknown"]}' if r['unknown'] else ''))
        L.append(f'  failing (failed in every completed run): {len(t["failing"])}')
        L += _rows(t['failing'], lambda r: f'failed {r["failed"]} of {r["failed"]}')
        if t['partial']:
            L.append(f'  failed in some runs, unknown in the others: {len(t["partial"])}')
            L += _rows(t['partial'], lambda r: f'failed {r["failed"]}, unknown {r["unknown"]}')
    if rep['malformed_entries']:
        L.append(f'  skipped {rep["malformed_entries"]} malformed entries in the harness\'s JSON line')
    s = rep['slow']
    if not s['measured']:
        L.append(f'  slow: not measured, because {s["why"]}')
    else:
        L.append(f'  slow (median at or above {s["threshold"]:g}s): {len(s["tests"])} of '
                 f'{s["timed"]} timed tests')
        L += _rows(s['tests'], lambda r: f'median {r["median_seconds"]:g}s')
    w = rep['wall_seconds']
    L.append('  wall time per completed run: ' + (
        f'min {_fmt_s(w["min"])}, median {_fmt_s(w["median"])}, max {_fmt_s(w["max"])}'
        if w else 'not measured, because no run completed'))
    L.append('  This is not a Stop-gate verdict: nothing was stamped or recorded, and the gate '
             'still runs the harness itself at the next stop.')
    return '\n'.join(L)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
