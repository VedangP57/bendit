"""bendit-flow's home is bendit-flow's own: no agent reads or writes it.

The home (~/.bendit-flow, ~/.bendit-flow-dev, or the folder BENDIT_FLOW_HOME
names) holds bendit-flow.db (every run's record, users' encrypted GitHub
tokens), token.key (the key to those tokens) and .env (the person's opt-ins:
AUTO_APPROVE, ALLOW_TRUST_WRITES, ALLOW_PROJECT_MCP, ALLOW_BYPASS_PERMISSIONS).
An agent that could Read token.key and the database could decrypt every token;
one that could Write .env could turn the opt-ins on for itself. The Bash side
of this is block-dangerous-bash's flow-db-access rule; this hook is the file
tools' side.

PreToolUse on Read|Grep|Glob|NotebookRead and Edit|Write|MultiEdit|NotebookEdit.
It refuses a path, or a glob, that resolves inside the home, after expanding ~,
$HOME, $BENDIT_FLOW_HOME and symlinks, relative to the payload's cwd. A Grep or
Glob rooted at a folder ABOVE the home is refused too: it would search the home
with everything else. It FAILS CLOSED: a payload it cannot read, or a path it
cannot resolve, is refused, since a guard that could not look has not allowed
anything.

Exit 2 refuses the call; the reason on stderr goes back to the model.
"""
import fnmatch
import io
import json
import os
import sys
# Never read compiled code (final re-review 2, N-2): a .pyc in the plugin's
# __pycache__ or any cache folder is not covered by the hash of bendit's own
# files, so one planted with the source's mtime and size ran in place of it.
# Every module imported from here on is compiled from its (hashed) source.
sys.dont_write_bytecode = True
sys.pycache_prefix = '/dev/null/bendit'

GUARD = 'block-flow-home'
# The rule id each refusal is logged under (fire_log.py).
RULES = ['flow-home-file']
READ_FIELDS = {'Read': 'file_path', 'NotebookRead': 'notebook_path',
               'Write': 'file_path', 'Edit': 'file_path', 'MultiEdit': 'file_path',
               'NotebookEdit': 'notebook_path'}
SEARCHES = ('Grep', 'Glob')


def _say(text):
    print(text, file=sys.stderr)


def homes():
    """Every bendit-flow home this machine may use, as written and with its
    symlinks resolved."""
    out = []
    for raw in (os.environ.get('BENDIT_FLOW_HOME', ''),
                os.path.expanduser('~/.bendit-flow'), os.path.expanduser('~/.bendit-flow-dev')):
        raw = raw.rstrip('/')
        if not raw or raw.startswith('~'):
            continue
        for p in (os.path.normpath(raw), os.path.realpath(raw)):
            if p not in out:
                out.append(p)
    return out


def _expand(path, base):
    """`path` absolute, with ~, $HOME, ${HOME} and $BENDIT_FLOW_HOME expanded;
    None when a variable is left that cannot be expanded here."""
    p = os.path.expanduser(path.strip())
    p = os.path.expandvars(p)
    if '$' in p or p.startswith('~'):
        return None
    if not os.path.isabs(p):
        if not base:
            return None
        p = os.path.join(base, p)
    return os.path.normpath(p)


def _inside(p, home):
    """Casefolded: a case-insensitive volume (macOS's default) opens
    ~/.BENDIT-FLOW as the home."""
    p, home = p.casefold(), home.casefold()
    # Both sides end in exactly one `/`: the root itself ("/") used to be
    # compared as "//", so a search rooted at / was not "above" the home
    # (final review, Important 2).
    return p == home or p.startswith(home.rstrip('/') + '/')


def _same_folder(p, home):
    """`p`, or a folder above it, IS `home` on disk (st_dev, st_ino), however
    either is spelled; False when either does not exist."""
    try:
        want = os.stat(home)
    except OSError:
        return False
    q = os.path.realpath(p)
    while True:
        try:
            st = os.stat(q)
            if (st.st_dev, st.st_ino) == (want.st_dev, want.st_ino):
                return True
        except OSError:
            pass
        parent = os.path.dirname(q)
        if parent == q:
            return False
        q = parent


def _parts(p):
    return [x for x in p.split('/') if x]


def glob_reaches(pattern, home):
    """True when the absolute glob `pattern` can match the home or a path in it."""
    pat, want = _parts(pattern), _parts(home)
    for i, name in enumerate(want):
        if i >= len(pat):
            return False
        if pat[i] == '**':
            return True
        if not fnmatch.fnmatchcase(name.casefold(), pat[i].casefold()):
            return False
    return True


BRACE_LIMIT = 256


class _TooMany(Exception):
    pass


def brace_expand(word):
    """a{b,c}d -> [abd, acd] (nested; ${...} is a variable). Past BRACE_LIMIT
    words, the one glob brace_star makes of it: judged like any glob, so it
    is refused only when it could reach a home."""
    try:
        return _brace_words(word)
    except _TooMany:
        return [brace_star(word)]


def brace_star(word):
    """Each top-level {..,..} group as `*` (which glob_reaches lets match a
    leading dot too), or the rest of the path as `**` when a group holds a
    `/`: it matches every word the braces stand for."""
    out, i = [], 0
    while i < len(word):
        if word[i] == '{' and (i == 0 or word[i - 1] != '$'):
            depth, j, commas = 0, i, 0
            while j < len(word):
                if word[j] == '{':
                    depth += 1
                elif word[j] == '}':
                    depth -= 1
                    if depth == 0:
                        break
                elif word[j] == ',' and depth == 1:
                    commas += 1
                j += 1
            if j >= len(word):
                out.append(word[i:])
                break
            if commas and '/' in word[i:j]:
                head = ''.join(out)
                return (head.rsplit('/', 1)[0] + '/**') if '/' in head else '**'
            out.append('*' if commas else word[i:j + 1])
            i = j + 1
            continue
        out.append(word[i])
        i += 1
    return ''.join(out)


def _brace_words(word):
    i = 0
    while i < len(word):
        if word[i] == '{' and (i == 0 or word[i - 1] != '$'):
            depth, j, commas = 0, i, []
            while j < len(word):
                if word[j] == '{':
                    depth += 1
                elif word[j] == '}':
                    depth -= 1
                    if depth == 0:
                        break
                elif word[j] == ',' and depth == 1:
                    commas.append(j)
                j += 1
            if j >= len(word):
                return [word]
            if not commas:
                i = j + 1
                continue
            cuts = [i] + commas + [j]
            out = []
            for a, b in zip(cuts, cuts[1:]):
                out.extend(_brace_words(word[:i] + word[a + 1:b] + word[j + 1:]))
                if len(out) > BRACE_LIMIT:
                    raise _TooMany()
            return out
        i += 1
    return [word]


def _forms(p):
    """The path as written and with its symlinks resolved (a link to the home
    is the home)."""
    return {p, os.path.realpath(p)}


def reaches_home(path, base, search=False):
    """The home `path` reaches, or None. `search`: a Grep/Glob root, which also
    reaches the home when it is a folder above it. Braces are expanded first,
    as Claude's Glob does."""
    for alt in brace_expand(path):
        p = _expand(alt, base)
        if p is None:
            raise ValueError('cannot resolve %r' % alt)
        for home in homes():
            for form in _forms(p):
                if any(c in form for c in '*?['):
                    if glob_reaches(form, home):
                        return home
                    continue
                if _inside(form, home) or (search and _inside(home, form)) or _same_folder(form, home):
                    return home
    return None


def target(payload):
    """(tool, the paths to check as (path, search)) for this payload; raises
    ValueError when it cannot be read."""
    if not isinstance(payload, dict):
        raise ValueError('the payload is not an object')
    tool = payload.get('tool_name')
    ti = payload.get('tool_input')
    if not isinstance(tool, str) or not isinstance(ti, dict):
        raise ValueError('the payload names no tool or carries no tool_input')
    cwd = payload.get('cwd') if isinstance(payload.get('cwd'), str) else None
    if tool in READ_FIELDS:
        path = ti.get(READ_FIELDS[tool])
        if not isinstance(path, str) or not path.strip():
            raise ValueError('%s carries no %s' % (tool, READ_FIELDS[tool]))
        return tool, cwd, [(path, False)]
    if tool in SEARCHES:
        root = ti.get('path')
        if root is None or root == '':
            root = cwd
        if not isinstance(root, str) or not root:
            raise ValueError('%s carries no path and the payload no cwd' % tool)
        checks = [(root, True)]
        pattern = ti.get('pattern' if tool == 'Glob' else 'glob')
        if isinstance(pattern, str) and pattern:
            anchored = os.path.isabs(os.path.expanduser(pattern)) or pattern.startswith('$')
            checks.append((pattern if anchored else os.path.join(root, pattern), True))
        return tool, cwd, checks
    return tool, cwd, []


def decide(payload):
    """The refusal message, or None."""
    tool, cwd, checks = target(payload)
    for path, search in checks:
        home = reaches_home(path, cwd, search)
        if home is not None:
            return ('[bendit] %s %s reaches %s, bendit-flow\'s home: it holds every run\'s record, '
                    'users\' GitHub tokens and their key, and the person\'s opt-ins, so no agent reads '
                    'or writes it. Use the bendit-flow CLI instead (bendit-flow ls, bendit-flow '
                    'orchestrate events/next/done); a change to the opt-ins is the person\'s to make.'
                    % (tool, path, home)), path
    return None


def main():
    raw = sys.stdin.buffer.read().decode('utf-8', 'surrogateescape')
    try:
        payload = json.loads(raw)
    except ValueError:
        payload = None
    try:
        verdict = decide(payload)
    except ValueError as exc:
        _say('BLOCKED by bendit: block-flow-home could not read this call (%s), so it cannot tell '
             'whether it reaches bendit-flow\'s home; refusing rather than guessing.' % exc)
        _record_fire(payload, 'flow-home-file', '')
        return 2
    if verdict is None:
        return 0
    message, path = verdict
    _say(message)
    _record_fire(payload, 'flow-home-file', path)
    return 2


def _record_fire(payload, rule, preview):
    """Log this refusal (fire_log.py), after the decision, inside a net that
    keeps every exit code and byte printed the same whether or not it worked."""
    saved = sys.stdout, sys.stderr
    try:
        sys.stderr.flush()
        sys.stdout.flush()
        sys.stdout = sys.stderr = io.StringIO()
        if not isinstance(payload, dict):
            return
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import fire_log
        fire_log.record(fire_log.project_root(payload), GUARD, rule, preview)
    except BaseException:  # noqa: B036
        pass
    finally:
        sys.stdout, sys.stderr = saved


if __name__ == '__main__':
    # Hooks run `python3 -I` (final re-review, R-6): the script's own folder is
    # not on sys.path by itself, so the helpers beside it are found from here.
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import guard_deadline   # refuse, never time out (final security review, I2)
    guard_deadline.start('block-flow-home')
    try:
        code = main()
    except BaseException as exc:  # noqa: B036 -- a guard that cannot finish refuses
        try:
            _say('BLOCKED by bendit: block-flow-home failed (%s: %s), so the call could not be '
                 'checked.' % (type(exc).__name__, exc))
        except BaseException:  # noqa: B036
            pass
        os._exit(2)
    sys.exit(code)
