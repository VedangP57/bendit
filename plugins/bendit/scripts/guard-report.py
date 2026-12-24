#!/usr/bin/env python3
"""Which guard rules fired in the last N days, and which never did.

    python3 guard-report.py [--days N] [--root DIR]

Reads <root>/.claude/.bendit-state/fires.jsonl, the log every PreToolUse guard
appends to when it refuses (fire_log.py). The root is the git toplevel of
--root, else of CLAUDE_PROJECT_DIR, else of the current folder (the folder
itself when it is not in a git repo).

Prints a table of guard, rule, count and the most recent example for the
window, then one line: "never fired in N days: <guard>/<rule>, ...".

THE EXAMPLE is the preview of the newest line for that rule in the window. It
was redacted when it was written (fire_log.record), and is redacted again here
with fire_log.preview_of -- the same redact() and the same 120-character cut --
because the log may come from an older bendit or a cloned repo. Then control
characters are made safe. bendit's own self-tests (prove.sh, selfcheck, the
live `bendit-probe` push) are never written to the log, so they are never
counted here.

THE RULE INVENTORY is each guard's RULES list, read by PARSING the guard's
source (ast.literal_eval), never by importing it: importing a guard runs its
module code (it edits sys.path and imports shell_text), and a guard that cannot
import would hide its rules exactly when the report matters most. The guards
are the PreToolUse scripts in hooks/hooks.json that define RULES.

STALE WHEN. A guard may hold, beside RULES, a literal dict saying when each
rule deserves a fresh look:
    STALE_WHEN = {'<rule>': {'quiet_days': 180, 'why': '<one sentence>'},
                  '<rule>': {'review_by': 'YYYY-MM-DD', 'why': '...'}}
Read by PARSING (ast.literal_eval), like RULES, never by importing. Conditions:
  review_by   met once today (UTC) is on or after that date;
  quiet_days  met when the rule has no refusal in the last N days AND the log's
              oldest line is at least N days old. A shorter log, or none, is
              "not known yet" -- never "stale", never "not met".
A rule with several conditions is listed once per condition met. Every entry
needs a non-empty "why"; an unknown key, a rule not in RULES, or a value of the
wrong kind is reported as malformed (that guard's conditions are then unknown),
never dropped in silence. Flagging is advice: the report never removes or
weakens a rule, and says so.

Exit 0, or 2 when the log exists but cannot be read -- named, and never
reported as "0 fires", which would read as "nothing needed refusing". A line
that is not a valid record is skipped and counted, never silently dropped.
"""
import argparse
import ast
import datetime
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
PLUGIN = os.path.dirname(HERE)
TS_FORMAT = '%Y-%m-%dT%H:%M:%SZ'
# C0, DEL, C1 and bidi controls: a log in a cloned repo is someone else's
# text, and none of it may reach the terminal as an escape sequence.
_CONTROL = re.compile('[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]')


def safe(text: str) -> str:
    return _CONTROL.sub('?', text)


def example(preview) -> str:
    """A log line's preview, redacted again, cut, and made safe to print."""
    if not isinstance(preview, str):
        return '(none)'
    try:
        import fire_log
        text = fire_log.preview_of(preview)
    except Exception:
        return '(preview withheld: could not redact it)'
    return safe(text) or '(none)'


def git_toplevel(start: str) -> str:
    try:
        out = subprocess.run(['git', 'rev-parse', '--show-toplevel'], cwd=start,
                             capture_output=True, text=True, timeout=5)
        if out.returncode == 0 and out.stdout.strip():
            return out.stdout.strip()
    except Exception:
        pass
    return start


def rules_of(path: str):
    """The literal RULES list a guard defines, or None."""
    with open(path, encoding='utf-8') as f:
        tree = ast.parse(f.read())
    for node in tree.body:
        if (isinstance(node, ast.Assign)
                and any(getattr(t, 'id', None) == 'RULES' for t in node.targets)):
            return list(ast.literal_eval(node.value))
    return None


def literal_of(path: str, name: str):
    """The literal a guard assigns to `name` at module level, or None. Raises
    ValueError when the assignment is there but is not a literal. With two
    assignments the LAST counts, as it does when the guard runs."""
    with open(path, encoding='utf-8') as f:
        tree = ast.parse(f.read())
    last = None
    for node in tree.body:
        if (isinstance(node, ast.Assign)
                and any(getattr(t, 'id', None) == name for t in node.targets)):
            last = node
    return None if last is None else ast.literal_eval(last.value)


STALE_KINDS = ('review_by', 'quiet_days')


def _stale_entries(guard: str, rules: list, raw):
    """[(guard, rule, kind, value, why)] from one guard's STALE_WHEN. Raises
    ValueError naming what is malformed."""
    if not isinstance(raw, dict):
        raise ValueError('it is not a dict of rule -> conditions')
    out = []
    for rule, cond in raw.items():
        if rule not in rules:
            raise ValueError(f'it names a rule not in RULES: {rule}')
        if not isinstance(cond, dict):
            raise ValueError(f'{rule}: its conditions are not a dict')
        why = cond.get('why')
        if not isinstance(why, str) or not why.strip():
            raise ValueError(f'{rule}: needs a why')
        kinds = [k for k in cond if k != 'why']
        for k in kinds:
            if k not in STALE_KINDS:
                raise ValueError(f'{rule}: unknown condition {k}')
        if not kinds:
            raise ValueError(f'{rule}: has no condition (one of {", ".join(STALE_KINDS)})')
        for k in kinds:
            v = cond[k]
            if k == 'review_by':
                try:
                    v = datetime.datetime.strptime(v, '%Y-%m-%d').date()
                except (TypeError, ValueError):
                    raise ValueError(f'{rule}: review_by is not a YYYY-MM-DD date')
            elif isinstance(v, bool) or not isinstance(v, int) or v < 1:
                raise ValueError(f'{rule}: quiet_days is not a whole number of days')
            out.append((guard, rule, k, v, why.strip()))
    return out


def stale_inventory():
    """([(guard, rule, kind, value, why)], [malformed text])."""
    entries, bad = [], []
    for name, path in guard_files():
        try:
            rules = list(literal_of(path, 'RULES') or [])
            raw = literal_of(path, 'STALE_WHEN')
            if raw is not None:
                entries += _stale_entries(name, rules, raw)
        except (ValueError, SyntaxError, TypeError) as exc:
            bad.append(f"{name}'s STALE_WHEN ({exc})")
        except OSError as exc:
            bad.append(f'{name} could not be read ({type(exc).__name__})')
    return entries, bad


def stale_report(entries, bad, last_any, oldest, now, have_log) -> list:
    """The STALE WHEN lines: a summary, each condition met, then the unknown."""
    met, unknown, not_met = [], [], 0
    # A line stamped in the future (a clock that was wrong) would give a
    # negative span: no line in the log is older than today, so it covers 0 days.
    covers = max(0, int((now - oldest).total_seconds() // 86400)) if oldest else None
    for guard, rule, kind, v, why in entries:
        g, r = safe(guard), safe(rule)
        if kind == 'review_by':
            if now.date() >= v:
                met.append(f'  STALE  {g}/{r}: review date {v.isoformat()} has passed -- {safe(why)}')
            else:
                not_met += 1
            continue
        if not have_log:
            unknown.append(f'{g}/{r} (no refusal log yet)')
        elif covers is None or covers < v:
            unknown.append(f'{g}/{r} (the log covers only {covers or 0} of {v} days)')
        else:
            last = last_any.get((guard, rule))
            if last is None or last < now - datetime.timedelta(days=v):
                met.append(f'  STALE  {g}/{r}: no refusal in the last {v} days '
                           f'(the log covers {covers}) -- {safe(why)}')
            else:
                not_met += 1
    if not (entries or bad):
        return []
    out = [f'stale when (each rule\'s own condition for a fresh look; never a reason to '
           f'remove it here): {len(met)} met, {not_met} not met, {len(unknown)} not known yet']
    out += met
    if unknown:
        out.append('  not known yet: ' + ', '.join(unknown))
    for b in bad:
        out.append(f'  malformed: {safe(b)}; its conditions are unknown')
    return out


def guard_files():
    """[(guard name, path)] for every PreToolUse guard script in hooks.json."""
    with open(os.path.join(PLUGIN, 'hooks', 'hooks.json'), encoding='utf-8') as f:
        hooks = json.load(f)
    seen, out = set(), []
    for entry in hooks.get('hooks', {}).get('PreToolUse', []):
        for hook in entry.get('hooks', []):
            # `... bendit guard 8 x.py;;` (hooks.json's loader, hooks/run-hook.sh)
            m = re.search(r' bendit guard \d+ ([\w.-]+\.py);;', hook.get('command', ''))
            if not m or m.group(1) in seen:
                continue
            seen.add(m.group(1))
            out.append((m.group(1)[:-3], os.path.join(HERE, m.group(1))))
    return out


def inventory():
    """[(guard, rule)] for every PreToolUse guard in hooks.json that has RULES."""
    out = []
    for name, path in guard_files():
        for rule in rules_of(path) or []:
            out.append((name, rule))
    return out


def read_log(path: str, since: datetime.datetime):
    """({(guard, rule): n}, {(guard, rule): newest raw preview}, lines
    skipped, {(guard, rule): newest time in the WHOLE log}, oldest time in the
    log or None). Of two lines with the same time, the later one in the file is
    the newer. Raises OSError when the log cannot be read."""
    counts, latest, skipped, last_any, oldest = {}, {}, 0, {}, None
    with open(path, encoding='utf-8', errors='replace') as f:
        for line in f:
            if not line.strip():
                continue
            try:
                rec = json.loads(line)
                guard, rule = rec['guard'], rec['rule']
                ts = datetime.datetime.strptime(rec['ts'], TS_FORMAT).replace(
                    tzinfo=datetime.timezone.utc)
                if not (isinstance(guard, str) and isinstance(rule, str)):
                    raise ValueError('guard and rule must be text')
            except (ValueError, KeyError, TypeError):
                skipped += 1
                continue
            if oldest is None or ts < oldest:
                oldest = ts
            if (guard, rule) not in last_any or ts > last_any[(guard, rule)]:
                last_any[(guard, rule)] = ts
            if ts >= since:
                guard, rule = safe(guard), safe(rule)
                counts[(guard, rule)] = counts.get((guard, rule), 0) + 1
                if (guard, rule) not in latest or ts >= latest[(guard, rule)][0]:
                    latest[(guard, rule)] = (ts, rec.get('preview'))
    return counts, {k: v[1] for k, v in latest.items()}, skipped, last_any, oldest


def main(argv) -> int:
    ap = argparse.ArgumentParser(prog='guard-report.py',
                                 description='Which bendit guard rules fired, and which never did.')
    ap.add_argument('--days', type=int, default=30, help='the window, in days (default 30)')
    ap.add_argument('--root', help='the project (default: CLAUDE_PROJECT_DIR, else this folder)')
    args = ap.parse_args(argv)
    if args.days < 1:
        ap.error('--days must be 1 or more')
    start = args.root or os.environ.get('CLAUDE_PROJECT_DIR') or os.getcwd()
    root = git_toplevel(start)
    path = os.path.join(root, '.claude', '.bendit-state', 'fires.jsonl')

    now = datetime.datetime.now(datetime.timezone.utc)
    try:
        stale_entries, stale_bad = stale_inventory()
    except Exception as exc:
        stale_entries, stale_bad = [], [f'the guard list ({type(exc).__name__}: {exc})']
    if not os.path.lexists(path):
        print(f'no refusals recorded yet (no log at {path}).')
        print('Guards record each refusal from now on; run this again after some work.')
        for line in stale_report(stale_entries, stale_bad, {}, None, now, False):
            print(line)
        return 0
    since = now - datetime.timedelta(days=args.days)
    try:
        counts, latest, skipped, last_any, oldest = read_log(path, since)
    except (OSError, UnicodeError) as exc:
        print(f'guard-report: cannot read the refusal log {path}: '
              f'{type(exc).__name__}: {exc}. Fires are UNKNOWN, not zero.', file=sys.stderr)
        return 2
    try:
        rules = inventory()
    except Exception as exc:
        rules = []
        print(f'guard-report: could not read the guards\' rule lists '
              f'({type(exc).__name__}: {exc}), so "never fired" is unknown.', file=sys.stderr)

    print(f'refusals in the last {args.days} days ({path}):')
    if counts:
        rows = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))
        w0 = max(len('guard'), *(len(g) for (g, _r), _n in rows))
        w1 = max(len('rule'), *(len(r) for (_g, r), _n in rows))
        print(f'{"guard":<{w0}}  {"rule":<{w1}}  {"count":<5}  most recent')
        for (g, r), n in rows:
            print(f'{g:<{w0}}  {r:<{w1}}  {n:<5}  {example(latest.get((g, r)))}')
    else:
        print(f'none in the last {args.days} days.')
    never = [f'{g}/{r}' for g, r in rules if (g, r) not in counts]
    if rules:
        print(f'never fired in {args.days} days: {", ".join(never) if never else "(none: every rule fired)"}')
    if skipped:
        print(f'skipped {skipped} unreadable line{"s" if skipped != 1 else ""} in the log.')
    for line in stale_report(stale_entries, stale_bad, last_any, oldest, now, True):
        print(line)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
