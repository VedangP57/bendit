#!/usr/bin/env python3
"""Constraints encoded in the FILENAME, so the check costs nothing to run.

A rule that must work out whether a file is a hot path, or generated, needs to
understand the code -- which means an AST, a maintainer, and judgement that goes
stale. A rule keyed to the NAME needs a glob.

    foo.hot.ts    this runs every frame or every tick; do not allocate in it
    foo.gen.ts    a generator wrote this; edit the generator

That is the whole mechanism, and the elegance is that it is opt-in by rename.
Nothing here fires until somebody deliberately renames a file to claim the
contract, so an ordinary file can never be refused. INSIDE a file that claims
.hot.*, the allocation check is a set of regexes, not a parser, and it has both
kinds of error -- listed below rather than claimed away.

Measured in the kit this was extracted from: guidance that asks for a behaviour
moved it about one run in five, a hook that refuses moved it every time. The
filename is what makes the refusing version cheap enough to exist.

NAMES: matched case-insensitively. `.hot.` covers ts, tsx, js,
jsx, mts, cts, mjs, cjs; `.gen.` covers any extension chain, so
`types.gen.d.ts` is generated too.

WHAT COUNTS AS ALLOCATING in a .hot.* file: `new X`, closures (`=>`, a
function expression), object literals (`{ a: 1 }`, `{}`, `{ a, b }`,
`{ 'a': 1 }` in expression position), array literals in expression position,
spreads, template literals, string concatenation with a string literal, the
allocating array methods (map filter slice concat flat split join), and
Array.from/of, Object.assign/keys/values/entries/fromEntries.

WHAT DOES NOT: comments; type aliases and interfaces (erased); and the HEADER
of a top-level function declaration -- declaring the hot function is not an
allocation per tick. Its BODY is still checked, so a closure inside it is
refused.

KNOWN MISSES, deliberately not chased (each needs types or a parser):
  * concatenation of two string VARIABLES (`a + b`) -- indistinguishable from
    arithmetic without types;
  * string methods that return new strings (.replace, .trim, .toUpperCase,
    .substring, .padStart ...), and any call that allocates inside itself;
  * a named function declared inside an Edit fragment (the fragment's own
    top level may be inside the hot function, where it IS a closure);
  * an array literal after `:` (a ternary branch) -- `:` is also every type
    annotation, which would refuse tuple types;
  * a regex literal containing `//` reads as a comment and hides the rest of
    its line.
KNOWN FALSE POSITIVES: an inline object TYPE outside a declaration header
(`const p: { x: number } = q`), and a return type written with braces.

PreToolUse on Write|Edit|MultiEdit: exit 2 refuses the write, and the reason on
stderr goes back to the model.
"""
import io
import json
import os
import re
import sys
# Never read compiled code (final re-review 2, N-2): a .pyc in the plugin's
# __pycache__ or any cache folder is not covered by the hash of bendit's own
# files, so one planted with the source's mtime and size ran in place of it.
# Every module imported from here on is compiled from its (hashed) source.
sys.dont_write_bytecode = True
sys.pycache_prefix = '/dev/null/bendit'
from pathlib import Path

# The rule id each refusal is logged under (fire_log.py), and the list
# /bendit:guard-report reads -- by PARSING this file, so it stays a literal.
# A crash that refuses is logged as guard-error and kept out of the list.
RULES = ['gen-file-edit', 'hot-file-allocation', 'bendit-state-write']
# STALE WHEN (guard-report.py parses this and flags each condition that holds;
# advice only, nothing here turns a rule off). Both rules act only on files
# named for them (*.gen.*, *.hot.*): a project with none never needs them.
STALE_WHEN = {
    'gen-file-edit': {'quiet_days': 90, 'why': 'it fires only on files named *.gen.*; '
                                              'this project may have none'},
    'hot-file-allocation': {'quiet_days': 90, 'why': 'it fires only on files named *.hot.*; '
                                                    'this project may have none'},
}

# BENDIT'S OWN STATE. The Stop gate (require-verification.py) judges a turn from
# files: pending-<sid>, verified, let-through-<sid> and fires.jsonl in a repo's
# .claude/.bendit-state/; the session index, the --pre stamps (bash-start/), the
# marks log (marks/) and the refusal record (refusals/) in
# ${BENDIT_VERIFY_INDEX:-${XDG_CACHE_HOME:-~/.cache}/bendit/verify-sessions};
# the person's trusted-harnesses.json; and the rest of bendit's per-user state
# under ${XDG_CACHE_HOME:-~/.cache}/bendit and ${XDG_CONFIG_HOME:-~/.config}/bendit
# ($BENDIT_CACHE, $BENDIT_CONFIG_DIR). An Edit or Write there rewrites the
# evidence the gate judges the agent by, so it is refused. The paths are
# compared as written, normalised and through symlinks, ignoring case (APFS).
# skipped-<sid>, directly in .claude/.bendit-state/, is the one write allowed:
# it is the gate's sanctioned escape, and its reason is shown to the person.
# bendit's own scripts write these files directly, never through a tool call,
# so this hook never sees them. Reading stays allowed: this runs on writes only.
STATE_DIR = '.bendit-state'
INDEX_DIR = 'verify-sessions'
TRUST_FILE = 'trusted-harnesses.json'
STATE_REASON = (
    "[bendit] {path} is bendit's own state: the record the Stop gate judges this "
    "session by (what changed, what verified it, when each shell call began, which "
    "harness the person approved). Only bendit's hooks and scripts write it; reading "
    "it is fine.\nTo end a turn without verifying, write a one-line reason to "
    ".claude/.bendit-state/skipped-<session> as the Stop gate's message says: the "
    "person is shown it.")
PLUGIN_REASON = (
    "[bendit] {path} is one of bendit's own installed plugin files (its hook scripts, "
    "hooks.json, or Claude Code's record of the installed plugin). Those hooks judge this "
    "session, so only the person changes them -- by updating or reinstalling the plugin "
    "in their own terminal. Reading them is fine.")


def _index_dirs() -> list:
    """Every folder of bendit's per-user state, casefolded: the session index,
    and bendit's cache and config folders (ports, approvals, the installer's
    copy of bendit itself)."""
    home = os.path.expanduser('~')
    cache = os.environ.get('XDG_CACHE_HOME') or os.path.join(home, '.cache')
    config = os.environ.get('XDG_CONFIG_HOME') or os.path.join(home, '.config')
    dirs = []
    for d in (os.environ.get('BENDIT_VERIFY_INDEX', ''), os.environ.get('BENDIT_CONFIG_DIR', ''),
              os.environ.get('BENDIT_CACHE', ''),
              os.path.join(cache, 'bendit'), os.path.join(config, 'bendit'),
              os.path.join(home, '.cache', 'bendit'), os.path.join(home, '.config', 'bendit')):
        if d:
            d = os.path.expanduser(d)
            for x in (os.path.normpath(os.path.abspath(d)), os.path.realpath(d)):
                if x.casefold() not in dirs:
                    dirs.append(x.casefold())
    return dirs


# BENDIT'S OWN CODE IS STATE TOO (final security review, C2): the RUNNING
# plugin root ($CLAUDE_PLUGIN_ROOT and this script's own plugin folder) and
# every copy of bendit or bendit-flow under ${CLAUDE_CONFIG_DIR:-~/.claude}/
# plugins/ (with the plugin registry installed_plugins.json and
# known_marketplaces.json). An edit there rewrites the hooks that judge the
# agent. EXCEPTION, documented: a plugin root inside the session's project
# ($CLAUDE_PROJECT_DIR) -- developing bendit itself -- is the project's code.
# The same rule is block-dangerous-bash.py's _plugin_roots/_plugin_copy.
def _plugin_roots() -> list:
    proj = os.environ.get('CLAUDE_PROJECT_DIR') or ''
    projs = [p.casefold().rstrip('/') for p in
             ((os.path.normpath(os.path.abspath(proj)), os.path.realpath(proj)) if proj else ())]
    kit = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = []
    for d in (os.environ.get('CLAUDE_PLUGIN_ROOT', ''), kit):
        if not d:
            continue
        forms = [x.casefold().rstrip('/') or '/' for x in (os.path.normpath(os.path.abspath(d)),
                                                           os.path.realpath(d))]
        if any(f == p or f.startswith(p + '/') for f in forms for p in projs if p and p != '/'):
            continue
        out += [f for f in forms if f not in out]
    return out


def _plugin_copy(low: str) -> bool:
    home = os.path.expanduser('~')
    for c in (os.environ.get('CLAUDE_CONFIG_DIR', ''), os.path.join(home, '.claude')):
        if not c:
            continue
        p = os.path.join(os.path.expanduser(c), 'plugins')
        for base in {os.path.normpath(os.path.abspath(p)).casefold(), os.path.realpath(p).casefold()}:
            if not low.startswith(base.rstrip('/') + '/'):
                continue
            rest = [x for x in low[len(base.rstrip('/')) + 1:].split('/') if x]
            if rest in (['installed_plugins.json'], ['known_marketplaces.json']):
                return True
            if any(x.startswith('bendit') for x in rest):
                return True
    return False


def _is_skip_note(comps: list) -> bool:
    """`.bendit-state/skipped-<sid>`: the last two components, nothing deeper."""
    return (len(comps) >= 2 and comps[-2] == STATE_DIR and comps[-1].startswith('skipped-')
            and comps.count(STATE_DIR) == 1)


def state_path(path: str, cwd) -> bool:
    """Does `path` (as an Edit/Write names it) land in bendit's own state?"""
    forms = [os.path.normpath(path)]
    if not os.path.isabs(path) and isinstance(cwd, str) and os.path.isabs(cwd):
        forms.append(os.path.normpath(os.path.join(cwd, path)))
    # Through symlinks: a link to the folder, or a skipped-* name that is a link
    # to pending-*, lands where it points.
    forms += [os.path.realpath(f) for f in forms if os.path.isabs(f)]
    index = _index_dirs()
    for f in forms:
        low = f.casefold()
        comps = [c for c in low.replace('\\', '/').split('/') if c]
        if not comps:
            continue
        if TRUST_FILE in comps[-1]:
            return True     # the list, its .lock, and the temp file it is swapped from
        if STATE_DIR in comps and not _is_skip_note(comps):
            return True
        for i in range(1, len(comps)):
            if comps[i] == INDEX_DIR and comps[i - 1] == 'bendit':
                return True
            if comps[i] == 'bendit' and comps[i - 1] in ('.cache', '.config'):
                return True
        if any(low == d or low.startswith(d.rstrip('/') + '/') for d in index):
            return True
        if plugin_form(f):
            return True
    return False


def plugin_form(f: str) -> bool:
    """Is the absolute path `f` in bendit's installed plugin files?"""
    if not os.path.isabs(f):
        return False
    low = os.path.normpath(f).casefold()
    return _plugin_copy(low) or any(low == d or low.startswith(d.rstrip('/') + '/')
                                    for d in _plugin_roots())

# CLAUDE CODE'S SETTINGS (final security review, I5). `disableAllHooks`, a
# changed `hooks` block, or bendit disabled or removed in `enabledPlugins`
# switches bendit off for later turns or sessions. An Edit, MultiEdit or Write
# to .claude/settings.json or .claude/settings.local.json (any project, the
# home's ~/.claude, or $CLAUDE_CONFIG_DIR) is judged by its RESULT: the file
# as it would be after the edit. A result that is not a JSON object cannot be
# judged and is refused. Any other settings change (a permission, a model) is
# allowed. A shell write to these files is refused outright by the Bash guard.
SETTINGS_NAMES = ('settings.json', 'settings.local.json')
SETTINGS_REASON = (
    "[bendit] {path} is Claude Code's settings file, and this edit would {what}. That switches "
    "bendit's checks off, which only the person decides: tell them what you wanted and let them "
    "edit the file themselves. Other settings (permissions, the model) are fine to change.")


def settings_file(path: str, cwd) -> bool:
    forms = [path]
    if not os.path.isabs(path) and isinstance(cwd, str) and os.path.isabs(cwd):
        forms.append(os.path.join(cwd, path))
    for f in forms:
        for g in (os.path.normpath(f), os.path.realpath(f) if os.path.isabs(f) else f):
            parts = g.replace('\\', '/').split('/')
            if len(parts) >= 2 and parts[-1].casefold() in SETTINGS_NAMES:
                if parts[-2].casefold() == '.claude':
                    return True
                cfg = os.environ.get('CLAUDE_CONFIG_DIR')
                if cfg and os.path.isabs(g) and os.path.normpath(os.path.dirname(g)) in (
                        os.path.normpath(os.path.abspath(os.path.expanduser(cfg))),
                        os.path.realpath(os.path.expanduser(cfg))):
                    return True
    return False


def _settings_after(path: str, ti: dict, cwd):
    """(before, after) parsed, or a string saying why the result cannot be read."""
    full = path if os.path.isabs(path) or not (isinstance(cwd, str) and os.path.isabs(cwd)) \
        else os.path.join(cwd, path)
    try:
        with open(full, encoding='utf-8') as fh:
            old = fh.read()
    except FileNotFoundError:
        old = None
    except (OSError, UnicodeDecodeError):
        return 'cannot be read'
    if isinstance(ti.get('content'), str) and 'old_string' not in ti and 'edits' not in ti:
        new = ti['content']
    else:
        edits = ti['edits'] if isinstance(ti.get('edits'), list) else [ti]
        new = old if old is not None else ''
        for e in edits:
            if not isinstance(e, dict) or not isinstance(e.get('old_string'), str) \
                    or not isinstance(e.get('new_string'), str):
                return 'is an edit bendit cannot read'
            if e['old_string'] == '':
                new = e['new_string'] + new
            elif e.get('replace_all'):
                new = new.replace(e['old_string'], e['new_string'])
            else:
                new = new.replace(e['old_string'], e['new_string'], 1)
    try:
        after = json.loads(new)
    except ValueError:
        return 'is not valid JSON'
    try:
        before = json.loads(old) if old else {}
    except ValueError:
        before = {}
    if not isinstance(after, dict):
        return 'is not a JSON object'
    return (before if isinstance(before, dict) else {}), after


# SETTINGS `env` REACHES THE HOOKS (final re-review, R-6). Claude Code passes
# a settings file's `env` to the processes it starts: PYTHONPATH with a
# sitecustomize.py turned the wrapped Bash guard's refusal into exit 0, PATH
# can put another python3 or git first, BENDIT_* points bendit at files the
# agent wrote (approvals, the session index, a harness budget past the Stop
# hook's timeout), HOME/XDG_* move bendit's folders, CLAUDE_PLUGIN_ROOT/
# CLAUDE_PROJECT_DIR/CLAUDE_CONFIG_DIR move what the wrappers check (and
# PERL*, LD_*, DYLD_*, GIT_*, the shell's startup variables: below). Hooks run
# `python3 -I -S` too, but setting or changing one of these keys is refused;
# removing one (back to the default) is not.
# Final re-review 2 (N-1): perl, the dynamic loader, git and the shell read
# their own variables too -- PERL5OPT=-MEvil ended the perl wall-clock wrapper
# before it ran Python. SHELL and TMPDIR change what the guards assume.
_ENV_EXACT = frozenset({'PATH', 'HOME', 'BASH_ENV', 'ENV', 'SHELLOPTS', 'BASHOPTS', 'SHELL', 'TMPDIR'})
# Closing check: bendit-flow's hooks are a compiled Bun binary, which obeys
# BUN_OPTIONS (`--preload evil.ts`); NODE_* and npm's config are the family.
_ENV_PREFIX = ('PYTHON', 'BENDIT_', 'PERL', 'LD_', 'DYLD_', 'GIT_', 'XDG_', 'CLAUDE_',
               'BUN_', 'NODE_', 'NPM_CONFIG_')


def _guarded_env(key) -> bool:
    k = str(key).strip().upper()
    return k in _ENV_EXACT or k.startswith(_ENV_PREFIX)


def settings_problem(path: str, ti: dict, cwd):
    """What a settings edit would do to bendit, or None."""
    got = _settings_after(path, ti, cwd)
    if isinstance(got, str):
        return f'leave a file whose result {got}, so bendit cannot tell whether it switches its checks off'
    before, after = got
    if after.get('disableAllHooks') not in (None, False):
        return 'set disableAllHooks, which turns every hook off, bendit\'s included'
    if after.get('hooks') != before.get('hooks'):
        return 'change the `hooks` block'
    was = before.get('enabledPlugins') if isinstance(before.get('enabledPlugins'), dict) else {}
    now = after.get('enabledPlugins') if isinstance(after.get('enabledPlugins'), dict) else {}
    if not isinstance(after.get('enabledPlugins', {}), dict):
        return 'replace enabledPlugins with something bendit cannot read'
    env_was = before.get('env') if isinstance(before.get('env'), dict) else {}
    env_now = after.get('env', {})
    if not isinstance(env_now, dict):
        return 'replace `env` with something bendit cannot read'
    for k, v in env_now.items():
        if _guarded_env(k) and (k not in env_was or env_was[k] != v):
            return (f'set `env.{k}`, which changes what bendit\'s hooks run or read (PATH, HOME, '
                    f'TMPDIR, SHELL, BASH_ENV, ENV, SHELLOPTS, and PYTHON*, PERL*, LD_*, DYLD_*, GIT_*, '
                    f'XDG_*, CLAUDE_*, BENDIT_*, BUN_*, NODE_*, NPM_CONFIG_*)')
    for name in set(was) | set(now):
        if str(name).casefold().startswith('bendit'):
            if was.get(name) is not False and now.get(name, None) in (False, None) and name in was:
                return f'disable or remove {name} in enabledPlugins'
            if name not in was and now.get(name) is False:
                return f'disable {name} in enabledPlugins'
    return None


HOT = re.compile(r'\.hot\.(?:[cm]?[jt]s|[jt]sx)$', re.IGNORECASE)
GEN = re.compile(r'\.gen(?:\.[A-Za-z0-9]+)+$', re.IGNORECASE)

# Every one of these puts an object on the heap on the line it appears. In code
# that runs each frame, that is the garbage that makes a collector stutter.
# They run on the SKELETON (see below): comments blanked, string contents
# replaced, declarations removed.
# Expression position. A `{` at the start of a statement is a BLOCK, so the
# object-literal form leaves out start, `;` and `{`; an array cannot be a
# block, so the array form keeps them (`[a, b] = [b, a]` allocates).
_EXPR = r'(?:[=(,?&|!\[]|\breturn\b|\byield\b)\s*'
_STMT_START = r'(?:^|[;{])\s*'
ALLOCATES: tuple[tuple[str, str], ...] = (
    (r'\bnew\s+[A-Z]', 'new'),
    (r'=>', 'a closure (=>)'),
    (r'\bfunction\b', 'a closure (function)'),
    (r'(?<![\w$)\]])\{\s*\w+\s*:', 'an object literal'),
    (_EXPR + r'\{', 'an object literal'),
    (f'(?:{_EXPR}|{_STMT_START})' + r'\[', 'an array literal'),
    (r'\.(map|filter|slice|concat|flat|split|join)\s*\(', 'an allocating array method'),
    (r'\b(?:Array\.(?:from|of)|Object\.(?:assign|keys|values|entries|fromEntries))\s*\(',
     'an allocating builtin'),
    (r'\.\.\.', 'a spread'),
    (r'`', 'a template literal'),
    (r'[\'"]\s*\+|\+=?\s*[\'"]', 'string concatenation'),
)


def _skeleton(text: str) -> str:
    """Comments become spaces; string contents become `x`. Quotes, newlines
    and every position are kept, so a `{` or `//` inside a string is not
    structure, and `'http://x'` does not start a comment."""
    out = list(text)
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith('//', i):
            j = text.find('\n', i)
            j = n if j == -1 else j
            out[i:j] = ' ' * (j - i)
            i = j
            continue
        if text.startswith('/*', i):
            j = text.find('*/', i + 2)
            j = n if j == -1 else j + 2
            for k in range(i, j):
                if out[k] != '\n':
                    out[k] = ' '
            i = j
            continue
        if c in '\'"`':
            j = i + 1
            while j < n and text[j] != c:
                if text[j] == '\\':
                    j += 1
                elif text[j] == '\n' and c != '`':
                    break
                j += 1
            for k in range(i + 1, min(j, n)):
                if out[k] != '\n':
                    out[k] = 'x'
            i = j + 1
            continue
        i += 1
    return ''.join(out)


_STMT = r'(?:^|(?<=[;{}\n]))[ \t]*(?:export\s+)?(?:default\s+)?(?:declare\s+)?'
_FN_DECL = re.compile(_STMT + r'(?:async\s+)?function\s*\*?\s*[\w$]+\s*(?:<[^>()]*>)?\s*\(', re.M)
_TYPE_DECL = re.compile(_STMT + r'type\s+[\w$]+\s*(?:<[^=]*?>)?\s*=', re.M)
_INTERFACE = re.compile(_STMT + r'interface\s+[\w$]+[^{]*\{', re.M)


def _close(sk, i, open_ch, close_ch):
    """Index past the bracket matching sk[i]."""
    depth = 0
    for k in range(i, len(sk)):
        if sk[k] == open_ch:
            depth += 1
        elif sk[k] == close_ch:
            depth -= 1
            if depth == 0:
                return k + 1
    return len(sk)


def _statement_end(sk, i):
    depth = 0
    for k in range(i, len(sk)):
        ch = sk[k]
        if ch in '({[':
            depth += 1
        elif ch in ')}]':
            depth -= 1
        elif depth <= 0 and ch in ';\n':
            return k
    return len(sk)


def _without_declarations(sk: str) -> str:
    out = list(sk)
    depth, d = [], 0
    for ch in sk:
        depth.append(d)
        if ch == '{':
            d += 1
        elif ch == '}':
            d = max(0, d - 1)

    def blank(a, b):
        for k in range(a, b):
            if out[k] != '\n':
                out[k] = ' '

    for m in _INTERFACE.finditer(sk):
        blank(m.start(), _close(sk, m.end() - 1, '{', '}'))
    for m in _TYPE_DECL.finditer(sk):
        blank(m.start(), _statement_end(sk, m.end()))
    for m in _FN_DECL.finditer(sk):
        if depth[m.start()] != 0:
            continue   # nested: a closure allocated on every call
        end = _close(sk, m.end() - 1, '(', ')')
        ret = re.match(r'\s*:[^{;]*', sk[end:])
        if ret:
            end += ret.end()
        blank(m.start(), end)
    return ''.join(out)


def allocations(text: str):
    code = _without_declarations(_skeleton(text))
    return [why for rx, why in ALLOCATES if re.search(rx, code, re.M)]


def written(ti: dict) -> str:
    """The text this call puts INTO the file, whatever tool shape carried it.

    Write sends `content`, Edit sends `new_string`, MultiEdit sends an `edits`
    ARRAY and carries neither -- a rule that assumes one shape is silently
    dead for the others, so all three are handled here and none is assumed.
    """
    if isinstance(ti.get('edits'), list):
        return '\n'.join(str(e.get('new_string', '')) for e in ti['edits'] if isinstance(e, dict))
    for key in ('new_string', 'content'):
        if isinstance(ti.get(key), str):
            return ti[key]
    return ''


def main() -> int:
    try:
        payload = json.load(sys.stdin)
    except Exception:
        return 0
    # A shape this hook does not understand is ignored, exactly as junk stdin
    # is: the contract is "never crash a turn", and a traceback did.
    if not isinstance(payload, dict):
        return 0
    ti = payload.get('tool_input')
    if not isinstance(ti, dict):
        return 0
    path = ti.get('file_path') or ti.get('notebook_path') or ti.get('path') or ''
    if not isinstance(path, str) or not path:
        return 0
    name = Path(path).name

    if state_path(path, payload.get('cwd')):
        cwd = payload.get('cwd')
        forms = [path] + ([os.path.join(cwd, path)] if isinstance(cwd, str) and os.path.isabs(cwd) else [])
        plugin = any(plugin_form(f) or plugin_form(os.path.realpath(f)) for f in forms if os.path.isabs(f))
        print((PLUGIN_REASON if plugin else STATE_REASON).format(path=path), file=sys.stderr)
        _record_fire(payload, 'bendit-state-write', path)
        return 2

    if settings_file(path, payload.get('cwd')):
        what = settings_problem(path, ti, payload.get('cwd'))
        if what:
            print(SETTINGS_REASON.format(path=path, what=what), file=sys.stderr)
            _record_fire(payload, 'bendit-state-write', path)
            return 2

    if GEN.search(name):
        print(f'[bendit] {name} is generated (.gen.*): edit the generator, not its output.\n'
              f'If this file is no longer generated, rename it.', file=sys.stderr)
        _record_fire(payload, 'gen-file-edit', path)
        return 2

    if HOT.search(name):
        found = allocations(written(ti))
        if found:
            shown = ', '.join(dict.fromkeys(found))
            print(f'[bendit] {name} is marked .hot.*: it runs every frame or every tick, '
                  f'and this allocates — {shown}.\n'
                  f'Hoist it out of the hot path, reuse a preallocated object, or rename '
                  f'the file if it is not hot after all.', file=sys.stderr)
            _record_fire(payload, 'hot-file-allocation', path)
            return 2
    return 0


def run() -> int:
    # A crash must REFUSE: exit 1 from a traceback is a non-blocking error to
    # Claude Code, so the write would go through unchecked.
    # A SystemExit or KeyboardInterrupt would exit 0 or 130: it refuses too.
    try:
        return main()
    except BaseException as exc:  # noqa: B036
        try:
            why = f'{type(exc).__name__}: {exc}'
        except BaseException:
            why = 'an error that could not be described'
        print(f'[bendit] BLOCKED: the path-contracts guard itself failed '
              f'({why}), so this write could not be checked.',
              file=sys.stderr)
        _record_fire(None, 'guard-error', '')
        return 2


def _record_fire(payload, rule: str, preview: str) -> None:
    """Log this refusal (fire_log.py). Called only AFTER the decision is
    printed, inside a net that catches everything -- a fire_log.py that is
    missing, will not import, raises, exits or prints -- with stdout and
    stderr held, so the exit code and every byte the guard printed are the
    same whether or not the log was written."""
    saved = sys.stdout, sys.stderr
    try:
        sys.stderr.flush()
        sys.stdout.flush()
        sys.stdout = sys.stderr = io.StringIO()
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import fire_log
        fire_log.record(fire_log.project_root(payload), 'path-contracts', rule, preview)
    except BaseException:
        pass
    finally:
        sys.stdout, sys.stderr = saved


if __name__ == '__main__':
    # Hooks run `python3 -I` (final re-review, R-6): the script's own folder is
    # not on sys.path by itself, so the helpers beside it are found from here.
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import guard_deadline   # refuse, never time out (final security review, I2)
    guard_deadline.start('path-contracts')
    try:
        _code = run()
    except BaseException:   # last resort: the net itself failed
        os._exit(2)
    sys.exit(_code)
