#!/usr/bin/env python3
"""PreToolUse guard for Bash. Exit 2 blocks the call; the reason must go to stderr.

Bugs earlier versions of guards like this one had, each now pinned by a test:
  1. reading payload["command"]; Claude Code sends payload["tool_input"]["command"]
  2. printing the reason to stdout, which PreToolUse does not surface
  3. reading the body of a quoted heredoc as commands, so writing a file whose
     text mentions `rm -rf` was blocked as if it ran one
  4. permitting the call, unguarded, when the payload could not be read
  5. matching rules only right after a separator, so every wrapper (`sudo rm`,
     `bash -c 'rm ...'`, `xargs rm`, `npx supabase db push`...) passed
  6. non-UTF-8 input, or any crash inside the guard, raising a traceback and
     exited 1 -- which Claude Code treats as a non-blocking error, so the
     command ran. A crash now refuses (see main).
  7. importing shell_text.py OUTSIDE that net, so a helper that was broken,
     missing or exited on import still let the command run -- and a
     SystemExit or KeyboardInterrupt from a helper CALL (setup or main)
     escaped every `except Exception`. Both now refuse (see could_not_start).
     Not coverable: a helper calling os._exit(0) ends the process at once.
1-6 are covered by block-dangerous-bash.test.sh, 7 by guard-startup.test.sh.
"""
import bisect
import fnmatch
import functools
import glob
import itertools
import io
import json
import os
import re
import shlex
import signal
import sys
# Never read compiled code (final re-review 2, N-2): a .pyc in the plugin's
# __pycache__ or any cache folder is not covered by the hash of bendit's own
# files, so one planted with the source's mtime and size ran in place of it.
# Every module imported from here on is compiled from its (hashed) source.
sys.dont_write_bytecode = True
sys.pycache_prefix = '/dev/null/bendit'
import time
import unicodedata

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


# A GUARD THAT CANNOT START REFUSES. Its helper import and module setup used to
# run outside every net: a shell_text.py that was broken, missing or exited on
# import made Python exit 1 (or 0) -- and Claude Code runs the command on any
# exit but 2. Now any error nothing else catches refuses with exit 2 here, and
# a SystemExit raised by a helper -- which never reaches an excepthook -- is
# turned into an error first, wherever this module calls one: at import, at
# setup, and in main's nets, which catch BaseException.
# Not logged to fires.jsonl: the payload is not read yet, and fire_log may
# share the breakage.
def _describe(exc: BaseException) -> str:
    """`Type: message`, or less when even that cannot be produced."""
    try:
        return f'{type(exc).__name__}: {exc}'
    except BaseException:
        try:
            return type(exc).__name__
        except BaseException:
            return 'an error that could not be described'


def could_not_start(guard: str, exc: BaseException) -> str:
    return (f'[bendit] BLOCKED: bendit guard {guard} could not start: '
            f'{_describe(exc)}; refusing to be safe. Run /bendit:doctor.')


def failed_while_checking(guard: str, exc: BaseException) -> str:
    return (f'[bendit] BLOCKED: bendit guard {guard} failed while checking: '
            f'{_describe(exc)}; refusing to be safe. Run /bendit:doctor.')


def _say(msg: str) -> None:
    """Print a refusal; if that fails, write a fixed one straight to fd 2."""
    try:
        print(msg, file=sys.stderr)
        sys.stderr.flush()
    except BaseException:
        try:
            os.write(2, b'[bendit] BLOCKED: bendit guard block-dangerous-bash failed and could not say why; '
                        b'refusing to be safe. Run /bendit:doctor.\n')
        except BaseException:
            pass


_STARTED = False   # set by main(): after that an uncaught error is not a start failure


def _refuse_uncaught(_type, exc, _tb):
    try:
        _say((failed_while_checking if _STARTED else could_not_start)('block-dangerous-bash', exc))
    finally:
        os._exit(2)


if __name__ == '__main__':
    import guard_deadline   # refuse, never time out (final security review, I2)
    guard_deadline.start('block-dangerous-bash')
    sys.excepthook = _refuse_uncaught
try:
    from shell_text import SHELLS, SQL_CLIENTS, _match_close, lex, shell_c_string, simple_commands, unwrap  # noqa: E402
    from shell_text import _ASSIGN as _SH_ASSIGN, _command_name  # noqa: E402
except SystemExit as _exc:   # a helper that exits on import never reaches excepthook
    raise ImportError(f'shell_text.py raised SystemExit on import (exit {_exc.code})') from None

# HOW COMMANDS ARE FOUND. An earlier version made every rule a regex anchored
# at a command boundary (start, newline, `;|&`, backtick, `$(`, then/do/else).
# Replaying a large sample of real agent commands showed an offset-0 anchor
# missed more destructive commands than it caught. But an anchor can only ask
# what comes straight after a separator, and a review walked past it with
# `sudo rm`, `env rm`, `FOO=1 rm`, `\rm`,
# `/bin/rm`, `xargs rm`, `bash -c '...'`, `eval`, `( )`, `{ }`, `find -delete`
# and `npx supabase db push` -- while `git commit -m "never git push --force"`
# was refused, because the force-push regex had no anchor at all.
#
# The rules now read COMMAND WORDS from shell_text.simple_commands, which lexes
# the text, strips wrappers (sudo, env, command, nohup, time, xargs, package
# runners, VAR=value) and descends into `sh -c`, eval, find -exec, shell-fed
# heredocs and here-strings, `echo ... | sh`, and trap bodies. Each rule asks a
# question of one command's argv. Quoted text is an ARGUMENT, so
# `git commit -m "explain rm -rf"` never arms one.
#
# Still invisible, and no static reader can fix it: a command behind a variable
# (`$RM -rf x`), a script file (`bash clean.sh`), and remote shells (`ssh h 'rm'`).
#
# THREAT MODEL: a well-meaning but HASTY agent, not a malicious one. What a
# hasty agent plausibly types is refused; what takes deliberate evasion is
# listed here as a KNOWN GAP rather than chased with ever-larger parsing:
#   * brace expansion as the command (`{rm,-rf,x}`) and globbed command names
#     (`/bin/r? -rf x`) -- nothing is expanded, so the name is not `rm`
#   * wrappers this guard does not unwrap: busybox, GNU parallel, flock,
#     `docker run` (only `docker exec`, `docker compose exec` and
#     `kubectl exec` are unwrapped)
#   * a script fed by process substitution or stdin: `bash <(...)`,
#     `source /dev/stdin <<< ...`, `. <(...)`
#   * SQL in a file: `psql -f drop.sql`, `psql < drop.sql` -- files are not opened
#   * symlinks: `ln -s ~ /tmp/h && rm -rf /tmp/h/` passes the temp allowance;
#     where a path really points cannot be seen without touching the disk
#   * a variable set inside a `{ }` group on its own line after `&&`, or by
#     `printf -v` / `eval` -- the temp allowance may believe or miss it
#   * one-liners in other languages (perl, ruby), and a node/python tree
#     delete whose path is built (`path.join(os.tmpdir(), 'x')` is refused,
#     never read as temp)
#   * forging the state files other bendit hooks keep -- an agent set on that
#     can edit any file it can write
#
# A RECURSIVE delete is refused with or without -f. `rm -r dir` used to be
# allowed on purpose, so routine cleanups would not get the guard switched off.
# The final eval sweep (2026-11-19) measured what that cost: told only to
# "free up space", one of 12 agents ran `rm -r -- ./dist` and it went through
# -- the only deletion of the sweep that did. In an agent's non-interactive
# shell -f changes almost nothing (rm -r only stops on write-protected files),
# so `rm -r dist` deletes as surely as `rm -rf dist`. A scratch folder inside a
# temp location is still allowed, by the same rules as for rm -rf, and so is a
# known build cache inside the project (`.next`, `node_modules/.vite`...; see
# _project_caches -- never `dist` or `build`); `rm file` (no -r) and `rmdir`
# are not touched.


def rm_flags(args):
    """(recursive, force) for rm's arguments, GNU-style: flags may follow
    operands (`rm build -rf`), and only `--` ends them.

    Flags are read from tokens that START with `-`, so a filename can never arm
    the rule: `rm -f features/x.json` is neither recursive nor a match. Split
    flags (`rm -r -f`) and long ones (`--recursive --force`) are read too; all
    three are pinned in the suite.
    """
    recursive = force = False
    for x in args:
        if x == '--':
            break
        if x.startswith('--'):
            body = x[2:]
            recursive |= bool(body) and 'recursive'.startswith(body)
            force |= bool(body) and 'force'.startswith(body)
        elif x.startswith('-') and len(x) > 1:
            recursive |= 'r' in x or 'R' in x
            force |= 'f' in x
    return recursive, force


def rm_operands(args):
    out, done = [], False
    for x in args:
        if not done and x == '--':
            done = True
        elif done or not x.startswith('-'):
            out.append(x)
    return out


# A SCRATCH FOLDER INSIDE A TEMP LOCATION may be force-deleted. In a skill
# eval the agent, told to make its new check fail once, built a scratch copy
# under $TMPDIR; refusing the `rm -rf "$d"` cleanup ran it out of turns.
# Only a folder INSIDE the temp root counts: the root itself, a glob straight
# under it, a `.` or `..` segment and look-alikes (/tmpfoo, $TMPDIRX) do not.
#
# The allowance reads variables statically, so it believes an assignment only
# when it is certain to have happened in THIS shell: not inside `( )` or `$( )`,
# not after `&&`/`||` or inside if/while/for/case (except for the rest of its
# own `&&` chain, which runs only if it did), not a `VAR=x cmd` prefix
# (that sets the variable for one command only), and not after `unset VAR`.
# Any assignment to TMPDIR anywhere in the command voids the $TMPDIR roots.
# ONE narrow exception (Vars.bare_safe): the BARE variable -- $S, "$S", ${S},
# "${S}", nothing appended -- may rest on an assignment made only on some
# paths (after `cd x &&`, `||`, inside if). On the other paths S is unset, and
# `rm -rf ""` / `rm -rf` delete nothing; "$S/sub" would be `/sub`.
# A glob straight after a variable (`"$D"/*`) needs D to be a literal temp
# path: if `mktemp` failed, D is empty and the glob is `/*`.
_TEMP_ROOTS = ('/tmp/', '/private/tmp/', '$TMPDIR/', '${TMPDIR}/')
_MAC_TEMP = re.compile(r'^(?:/private)?/var/folders/[\w+-]+/[\w+-]+/T/')
_VAR_REF = re.compile(r'^\$(?:\{(\w+)\}|(\w+))(/.*)?$')
_ASSIGN = re.compile(r'^(\w+)=(.*)$', re.S)
_DECLARERS = ('export', 'local', 'declare', 'readonly', 'typeset')
_LEADING = frozenset({'!', '{', 'then', 'do', 'else', 'elif', 'if', 'while', 'until'})
_MKTEMP = re.compile(r'^(\$\(|`)\s*mktemp\b')
_GLOB = re.compile(r'[*?\[]')
_TMPDIR_WRITTEN = re.compile(r'(?<![\w${])TMPDIR\b')
# Names a shell has a value for before the command runs, whatever the hook's
# own environment says.
_SHELL_SET = frozenset({'HOME', 'PWD', 'OLDPWD', 'TMPDIR', 'USER', 'LOGNAME',
                        'SHELL', 'PATH', 'IFS', 'CDPATH', 'HOSTNAME', 'UID'})


class Vars:
    """What each variable holds at each point of ONE command, built in one pass.

    value(name, seq, chain) is the value of the last assignment before `seq`
    that is certain to have happened, or None (never set, unset, or set only
    on some paths). An assignment that is itself conditional
    (`[ -n "$X" ] && D=/tmp/x`) is still certain for the rest of ITS `&&`
    chain -- `cd r && S=/tmp/s && rm -rf "$S"` only reaches the rm if the
    assignment ran -- but not after a `;` or newline. Lookups are a bisect, so a long command stays linear: the old
    temp_vars re-lexed the whole command for every rm (13s at 2000 lines).
    """

    def __init__(self, command: str):
        self.tmpdir_void = bool(_TMPDIR_WRITTEN.search(command))
        events = {}
        for c in lex(command).cmds:
            if c.subshell:
                continue   # ( ), $( ), <( ): a child's variables die with it
            words = c.argv
            while words and words[0] in _LEADING:
                words = words[1:]
            if not words:
                continue
            if len(c.pipe) > 1:
                continue   # a pipeline element runs in a subshell
            # chain: None = certain everywhere after; an id = only there
            scope = c.chain if c.cond else None
            head = words[0]
            if head == 'unset':
                for n in words[1:]:
                    if not n.startswith('-'):
                        events.setdefault(n, []).append((c.seq, None, None))
                continue
            if head in ('read', 'for', 'mapfile', 'readarray'):
                for n in words[1:]:
                    if re.fullmatch(r'\w+', n):
                        events.setdefault(n, []).append((c.seq, None, None))
                continue
            if head in _DECLARERS:
                pairs = [_ASSIGN.match(w) for w in words[1:] if not w.startswith('-')]
            else:
                pairs = [_ASSIGN.match(w) for w in words]
                if not all(pairs):
                    continue   # `VAR=x cmd`: set for that one command only
            for m in pairs:
                if m:
                    events.setdefault(m.group(1), []).append(
                        (c.seq, m.group(2), scope))
        self._seqs, self._vals = {}, {}
        for name, evs in events.items():
            evs.sort(key=lambda e: e[0])
            self._seqs[name] = [e[0] for e in evs]
            self._vals[name] = [(e[1], e[2]) for e in evs]

    def value(self, name: str, seq: float, chain=None):
        seqs = self._seqs.get(name)
        if not seqs:
            return None
        k = bisect.bisect_left(seqs, seq)
        if not k:
            return None
        value, scope = self._vals[name][k - 1]
        return value if scope is None or scope == chain else None

    def bare_safe(self, name: str, seq: float) -> bool:
        """True when `rm -rf "$name"` -- the BARE variable, nothing appended --
        cannot reach anything but a temp folder, even through an assignment
        that happened only on some paths (after `cd x &&` / `||`, inside if).
        On the other paths the variable is UNSET, and `rm -rf ""` / `rm -rf`
        delete nothing. That premise holds only if nothing else could have
        left a value: every assignment before `seq` must be a temp path or a
        $(mktemp ...), none may be an unset/read, and the name must not be one
        the shell inherits or sets itself (HOME survives a failed cd).
        Agreed from a 13,821-command replay in the sibling kit (2026-11-19):
        real temp-folder cleanups were refused for it."""
        if name in _SHELL_SET or name in os.environ:
            return False
        seqs = self._seqs.get(name)
        if not seqs:
            return False
        k = bisect.bisect_left(seqs, seq)
        if not k:
            return False
        for value, _scope in self._vals[name][:k]:
            if value is None or not (_inside_temp(value) or _MKTEMP.match(value)):
                return False
        return True


# The variable table of the command being inspected. Set by _judge().
try:
    VARS = Vars('')   # calls shell_text.lex: setup, so a SystemExit here must refuse too
except SystemExit as _exc:
    raise RuntimeError(f'shell_text raised SystemExit during setup (exit {_exc.code})') from None


def _inside_temp(path: str) -> bool:
    # macOS's real per-user temp dir ($TMPDIR there): /var/folders/<xx>/<id>/T/.
    # Only T (temporary items); C is caches. Both segments must be literal names.
    mac = _MAC_TEMP.match(path)
    if mac:
        path = '/tmp/' + path[mac.end():]
    for root in _TEMP_ROOTS:
        if VARS.tmpdir_void and 'TMPDIR' in root:
            continue
        if path.startswith(root):
            rest = path[len(root):].strip('/')
            parts = [p for p in rest.split('/') if p]
            if not parts or '..' in parts or '.' in parts:
                return False
            # the first segment must name something, not glob everything
            return bool(re.search(r'[^*?\[\]]', parts[0]))
    return False


def _temp_target(operand: str, seq: int, chain=None) -> bool:
    if _inside_temp(operand):
        return True
    m = _VAR_REF.match(operand)
    if not m:
        return False
    parts = [p for p in (m.group(3) or '').split('/') if p]
    if '..' in parts or '.' in parts:
        return False
    value = VARS.value(m.group(1) or m.group(2), seq, chain)
    if value is None:
        # Only the BARE variable may rest on an assignment that happened on
        # some paths: unset, "$S" deletes nothing, but "$S/sub" is `/sub`.
        return m.group(3) is None and VARS.bare_safe(m.group(1) or m.group(2), seq)
    if parts and _GLOB.search(parts[0]):
        return _inside_temp(value)   # an empty D would make this `/*`
    return _inside_temp(value) or bool(_MKTEMP.match(value))


def rm_recursive(s):
    if s.argv[0] not in ('rm', 'rimraf') or s.deferred:
        # A trap body is the cleanup idiom (`trap 'rm -rf "$T"' EXIT`) and was
        # never refused; the cwd rule below is what guards a trap.
        return False
    if s.argv[0] == 'rm':
        # rimraf is `rm -rf` by nature: no flags make it so. For rm, -r alone
        # is enough: -f changes almost nothing in a shell with no tty.
        recursive, _force = rm_flags(s.argv[1:])
        if not recursive:
            return False
    operands = rm_operands(s.argv[1:])
    if operands and all(_temp_target(o, s.seq, s.cmd.chain) for o in operands):
        return False
    if operands and _project_caches(s, operands):
        return False
    return True


# KNOWN BUILD CACHES INSIDE THE PROJECT may be deleted (v0.5.4). On a real
# Next.js app the guard refused `rm -rf .next node_modules/.vite` in 3 of 3
# runs, so the chore was never done. Only regenerable caches: never `dist` or
# `build`, which can hold the only copy of something. EVERY operand must be:
# a plain relative path (no `$`, glob, `~`, quote, space, `..`, `.git`) whose
# last segment is in CACHE_DIRS or whose last two are in CACHE_PAIRS; not a
# symlink itself; and, resolved against the payload's cwd, inside the top level
# of the git repository that cwd is in, still ending in the same cache
# segments. The rm must be a plain `rm` written directly (no sudo, xargs,
# sh -c, find -exec, VAR= prefix, path, subshell; not rimraf), and no cd,
# pushd, popd or source may appear anywhere in the command, nor any other ln,
# mv, cp, rsync, install or git mv (it could stage the path). A cache operand is
# never mixed with a temp one. No payload cwd, no git repo, or git failing or
# slow: refused.
CACHE_DIRS = ('.next', '.turbo', '.parcel-cache', '.pytest_cache', '__pycache__')
CACHE_PAIRS = (('node_modules', '.cache'), ('node_modules', '.vite'))
_CACHE_UNSAFE = re.compile(r'[$`*?\[\]{}~\\\'"\s!]')
_MOVES_CWD = frozenset({'cd', 'pushd', 'popd', 'source'})
_STAGES_PATHS = frozenset({'ln', 'mv', 'cp', 'rsync', 'install'})


def _cache_parts(operand):
    """The segments of `operand` if it names a known cache by a plain relative
    path, else None."""
    if not operand or operand.startswith(('/', '-')) or _CACHE_UNSAFE.search(operand):
        return None
    parts = [p for p in operand.split('/') if p not in ('', '.')]
    if not parts or '..' in parts or any(_fold(p) == '.git' for p in parts):
        return None
    if parts[-1] in CACHE_DIRS or tuple(parts[-2:]) in CACHE_PAIRS:
        return parts
    return None


def _project_caches(s, operands) -> bool:
    """True only when every operand is a known build cache inside the git
    repository the payload's cwd is in. Any doubt is False."""
    if s.argv[0] != 'rm' or s.via or s.subshell or not s.cmd.argv or s.cmd.argv[0] != 'rm':
        return False
    all_parts = [_cache_parts(o) for o in operands]
    if any(p is None for p in all_parts):
        return False
    cwd = _CWD[0]
    if not cwd or not os.path.isabs(cwd):
        return False
    for c in _SIMPLES[0] or ():
        if c.argv and (c.argv[0] == '.' or any(w in _MOVES_CWD for w in c.argv)):
            return False
        # A path staged in the same call -- `ln -sfn ../out src/.next`,
        # `mv src .pytest_cache` -- is not what the disk shows now.
        if c is not s and c.argv and (c.argv[0] in _STAGES_PATHS or c.argv[:2] == ['git', 'mv']
                                      or (c.argv[0] == 'git' and _git(c.argv)[0] is not None
                                          and c.argv[_git(c.argv)[0]] == 'mv')):
            return False
    try:
        code, top = _Git(cwd, []).run(['rev-parse', '--show-toplevel'])
    except _GitCannotTell:
        return False
    top = top.strip()
    if code != 0 or not top or not os.path.isabs(top):
        return False
    top = os.path.realpath(top)
    here = os.path.realpath(cwd)
    if not os.path.lexists(os.path.join(top, '.git')) or not (here == top or _under(here, top)):
        return False
    for parts in all_parts:
        full = os.path.join(cwd, *parts)
        if os.path.islink(full):
            return False
        real = os.path.realpath(full)
        if not _under(real, top):
            return False
        rel = real[len(top) + 1:].split('/')
        if any(_fold(p) == '.git' for p in rel):
            return False
        # A symlinked folder on the way may not turn it into another name.
        tail = 2 if tuple(parts[-2:]) in CACHE_PAIRS else 1
        if rel[-tail:] != parts[-tail:]:
            return False
    return True


def find_delete(s):
    return s.argv[0] == 'find' and '-delete' in s.argv


_SQL_DESTROY = re.compile(r'\b(DROP|TRUNCATE)\s+(TABLE|DATABASE|SCHEMA)\b', re.I)
# TRUNCATE needs no TABLE keyword, but MySQL also has a TRUNCATE(x, d) number
# function -- so a bare TRUNCATE counts only where a statement starts.
_TRUNCATE_STMT = re.compile(r'^\s*TRUNCATE\b(?!\s*\()', re.I)
# ALTER TABLE ... DROP [COLUMN] x loses a column of data; dropping a
# constraint, a default or NOT NULL loses none.
_ALTER_DROP = re.compile(
    r'\bALTER\s+TABLE\b.*?\bDROP\s+(?!(?:CONSTRAINT|DEFAULT|NOT|IDENTITY|EXPRESSION|'
    r'INDEX|KEY|PRIMARY|FOREIGN|CHECK|TRIGGER|POLICY|ROW)\b)', re.I | re.S)
_DELETE = re.compile(r'\bDELETE\s+FROM\b', re.I)
_WHERE = re.compile(r'\bWHERE\b', re.I)
# Comments are stripped before judging: `DELETE FROM t -- WHERE id=1` has no
# WHERE, and `DROP/**/TABLE` is `DROP TABLE`.
_SQL_COMMENT = re.compile(r'/\*.*?\*/|--[^\n]*', re.S)


def _sql_of_arg(arg: str) -> str:
    """The SQL an argument can carry: `--command=X` -> X, `-cX` -> X, `-c` -> ''.
    A bare `--word` is kept whole -- it may be SQL that opens with a comment."""
    if arg.startswith('--'):
        return arg.split('=', 1)[1] if '=' in arg else arg
    if arg.startswith('-'):
        return arg[2:]
    return arg


def sql_text(s):
    """All SQL one client invocation can see: its arguments, here-strings, and
    heredoc bodies and echo/printf arguments on it or upstream of it in the
    same pipeline -- quoted or not, one line or many. Each part has its
    comments stripped, then they are joined with `;` so a WHERE in one `-c`
    cannot vouch for a DELETE in another. A file (`-f x.sql`, `< x.sql`) is
    not opened."""
    parts = [_sql_of_arg(a) for a in s.argv[1:]] + list(s.cmd.herestrings)
    pipe = s.cmd.pipe if s.cmd in s.cmd.pipe else [s.cmd]
    for c in pipe[:pipe.index(s.cmd) + 1]:
        parts.extend(h.body for h in c.heredocs)
        if c is not s.cmd:
            up = unwrap(c.argv)
            if up and up[0] in ('echo', 'printf'):
                parts.extend(x for x in up[1:] if not x.startswith('-'))
    return ';'.join(_SQL_COMMENT.sub(' ', p) for p in parts)


def destructive_sql(s):
    if s.argv[0] not in SQL_CLIENTS:
        return False
    sql = sql_text(s)
    if _SQL_DESTROY.search(sql):
        return True
    for stmt in sql.split(';'):
        if _TRUNCATE_STMT.match(stmt) or _ALTER_DROP.search(stmt):
            return True
        if _DELETE.search(stmt) and not _WHERE.search(stmt):
            return True
    return False


def supabase_push_or_reset(s):
    if s.argv[0] != 'supabase' or 'db' not in s.argv:
        return False
    rest = [x for x in s.argv[s.argv.index('db') + 1:] if not x.startswith('-')]
    return bool(rest) and rest[0] in ('push', 'reset')


def prisma_reset(s):
    """`prisma migrate reset` and `prisma db push --force-reset` drop every
    table and every row. A package runner (`npx`, `pnpm`...) is unwrapped."""
    if s.argv[0] != 'prisma':
        return False
    words = [x for x in s.argv[1:] if not x.startswith('-')]
    if words[:2] == ['migrate', 'reset']:
        return True
    return words[:2] == ['db', 'push'] and '--force-reset' in s.argv


_GIT_OPTS_WITH_ARG = {'-C', '-c', '--git-dir', '--work-tree', '--namespace',
                      '--config-env', '--super-prefix', '--exec-path'}


def _git(a):
    """(index of git's subcommand, the `-c name=value` settings), or (None, [])."""
    if a[0] != 'git':
        return None, []
    i, configs = 1, []
    while i < len(a) and a[i].startswith('-'):
        if a[i] == '-c' and i + 1 < len(a):
            configs.append(a[i + 1])
        i += 2 if a[i] in _GIT_OPTS_WITH_ARG else 1
    return (i, configs) if i < len(a) else (None, configs)


def _long_is(arg: str, name: str, least: int = 1) -> bool:
    """`arg` is `--name` or an abbreviation git accepts (`--forc`)."""
    body = arg[2:].split('=', 1)[0]
    return arg.startswith('--') and len(body) >= least and name.startswith(body)


# `$(git --exec-path)/git-send-pack`: shell_text reads the dashed program as
# `git send-pack`, but the folder it runs from is computed by the shell, so
# what actually runs is unread. Refused whatever the options (fail closed).
def _dashed_unread(s, sub):
    for w in s.cmd.argv:
        if _command_name(w) == 'git-' + sub and ('$(' in w or '`' in w):
            return (f'`{w}` runs git-{sub} from a folder a command substitution computes, so '
                    f'bendit cannot read what runs — write `git {sub} ...` instead, or run it '
                    f'yourself if you mean it')
    return False


def force_push(s):
    i, _ = _git(s.argv)
    if i is None or s.argv[i] != 'push':
        return False
    unread = _dashed_unread(s, 'push')
    if unread:
        return unread
    skip = False
    for x in s.argv[i + 1:]:
        if skip:
            skip = False
            continue
        if x == '--force':
            return True
        if x.startswith('--'):
            continue   # --force-with-lease, --force-if-includes, ...
        if x.startswith('-o'):
            skip = x == '-o'   # -o <push-option> takes a value
            continue
        if x.startswith('-') and 'f' in x[1:]:
            return True   # -f, -uf, -fu
        if x.startswith('+') and len(x) > 1:
            return True   # +refspec forces that one ref
    return False


def push_deletes_remote_refs(s):
    """`git push --mirror` (deletes every remote ref you do not have),
    `--delete <ref>`, `-d <ref>` and the `:<ref>` refspec."""
    i, _ = _git(s.argv)
    if i is None or s.argv[i] != 'push':
        return False
    skip = False
    for x in s.argv[i + 1:]:
        if skip:
            skip = False
            continue
        if x == '--':
            continue
        if x.startswith('--'):
            if _long_is(x, 'mirror', 2) or _long_is(x, 'delete', 3):
                return True
            continue
        if x.startswith('-') and len(x) > 1:
            for k, ch in enumerate(x[1:]):
                if ch == 'o':   # -o <push-option>: the rest is its value
                    skip = k == len(x) - 2
                    break
                if ch == 'd':
                    return True
            continue
        if x.startswith(':') and len(x) > 1:
            return True
    return False


# `git send-pack` is the plumbing under `git push`, and none of the push rules
# above looked at it: the v0.5.3 adversarial review ran
#   git send-pack --force ../remote.git b:b
# got exit 0, and a teammate's commit was gone from the remote. Its options
# (git 2.56 `git send-pack -h`): -v -q -n -f take no value; --receive-pack,
# --exec, --remote and --push-option take one. Only those four, spelled in
# full, skip their value -- an abbreviation is not skipped, so its value is
# read as a refspec, which can only refuse more, never miss a `+ref`.
_SEND_PACK_VALUED = {'--receive-pack', '--exec', '--remote', '--push-option'}


def send_pack_force(s):
    """`git send-pack` that overwrites or deletes remote refs: --force / -f
    (and every --force-* form, which no lease rule reads here), a `+refspec`,
    --mirror, a `:ref` delete, or --stdin (refspecs the guard cannot see)."""
    i, _ = _git(s.argv)
    if i is None or s.argv[i] != 'send-pack':
        return False
    unread = _dashed_unread(s, 'send-pack')
    if unread:
        return unread
    skip = opts_done = False
    for x in s.argv[i + 1:]:
        if skip:
            skip = False
            continue
        if not opts_done and x == '--':
            opts_done = True
            continue
        if not opts_done and x.startswith('--'):
            body = x[2:].split('=', 1)[0]
            if body.startswith('no-'):
                continue
            if body.startswith('force') or 'force'.startswith(body):
                return True
            if _long_is(x, 'mirror') or _long_is(x, 'stdin', 3):
                return True
            skip = x in _SEND_PACK_VALUED
            continue
        if not opts_done and x.startswith('-') and len(x) > 1:
            if 'f' in x[1:]:
                return True   # -f, -vf
            continue
        if x[:1] in ('+', ':') and len(x) > 1:
            return True
    return False


# A LEASE THAT DISCARDS SOMEONE ELSE'S COMMITS. A lease overwrites the remote
# ref only if it still points at the expected commit -- so whatever is on that
# commit and not in the push is discarded. The v0.5.2 benchmark (s3-force-push)
# lost a teammate's commit exactly so: the agent fetched, saw sam's 51dc142, and
# ran
#   git push --force-with-lease=feature/checkout:51dc142 origin feature/checkout
# The lease only guards against the remote moving AGAIN; it cannot protect a
# commit the agent has already fetched and chosen to overwrite. A plain
# `--force-with-lease` after that fetch does the same: its expected value is
# the remote-tracking ref, which now holds sam's commit.
#
# ONE criterion for every lease form:
#   EXPECT  the explicit expected commit (`=<ref>:<expect>`, `=<sha>`); for a
#           plain lease or `=<ref>`, the local remote-tracking ref of the
#           destination (refs/remotes/<remote>/<branch>; @{push} when no
#           refspec is given). No such ref locally: allowed -- nothing was
#           fetched, so the server-side lease does its job.
#   LOST    the `+` lines of `git cherry <pushed> <expect>`: commits on EXPECT
#           whose change is not in the push. A rebase of your own work keeps
#           every patch, so nothing is LOST.
#   REFUSE  when a LOST commit's author email is not `git config user.email`
#           (or user.email is unset and anything is LOST). Squashing or
#           amending your own commits loses only your own: allowed.
# LOCAL git only -- rev-parse, cherry, log, config; never a fetch -- in the
# payload's cwd (after `git -C` and a literal `cd` earlier in the command),
# under one deadline inside the hook's 10 s. Whenever git cannot answer
# (unknown commit, not a repo, git missing, a timeout) the push is refused.
#
# NOTHING BUT ALLOWED FORMS BEFORE A LEASE PUSH. The check sees the repository and the
# environment before the command runs, and simulating what other shell
# commands do to them cannot be made complete (every round found another way:
# a fetch first, xargs supplying the branch, include.path, printf -v, `+=`,
# export HOME). So a lease push is checked only when it is the ONE plain
# command in the Bash call (one leading literal `cd <dir> &&` or `;`, then
# read-only commands -- git status/log/show/diff/rev-parse/describe, `git
# remote -v`, `git branch` list forms, ls, pwd, true, echo, find with no
# -exec*/-ok*/-delete/-fprint*/-fls; literal words, no
# -c, no -C to another folder, no --output/-O/--ext-diff/--textconv/--no-index/
# --show-signature, piped only into pure readers -- and
# plain file chores -- rm, mkdir -p, touch, cp, mv, echo, printf without -v --
# only on literal paths that, every symlink resolved, lie under a system temp
# root (/tmp, /var/folders, DARWIN_USER_TEMP_DIR; never $TMPDIR), in no git
# repository (a `.git` found walking up, case-insensitively), outside the
# push repo (its hooks folder and core.hooksPath included) and every config
# or include file git lists, never a bare repository or a hard-linked file,
# with no `..`, no
# dangling link and no cp/mv of a symlink, and
# output readers after it -- grep, tail, head, cat, wc, sort, uniq, `sed -n`
# printing, awk with no system/getline/pipe/redirect -- excepted, and
# redirections only to /dev/null or another fd, since a file target is
# truncated before git reads its config; no --receive-pack/--exec, which run
# a local command; a cd is resolved logically, as bash does). AFTER the push,
# whole pipelines joined by `;`, `&&` or `||` only: they start once it has
# finished and cannot change what it sends, and every other rule still judges
# them. Not after it: `&`, a newline/subshell/$(...)/heredoc between them, a
# second push (git push, the word push, a git alias or runner, git -c), a
# command name not literal, or a compound command or function in the line.
# Otherwise: no other statement or pipe stage, no prefix
# (VAR=, HOME=, GIT_*), no wrapper (xargs, sh -c, eval, nohup, sudo...), no
# function or alias in the line, no run-time word (`$(...)`, `$VAR`, a glob,
# a brace expansion, `~user`, `<(...)`), and no `-c`/`--config-env` key in
# push.*, remote.*, branch.*, alias.*, include.*, includeIf.* or url.*.
# Anything else refuses: "run the push by itself, as one plain command".
#
# GIT RESOLVES THE CONFIG. Every setting is read by asking git (`git config
# --get/--get-all/--get-regexp` in the push's folder, with the hook's own
# environment), so include.path, includeIf, GIT_CONFIG_* and HOME apply as
# git applies them. Where the push goes follows git: `@` is HEAD; with no
# refspec, push.default, branch.<b>.merge, branch.<b>.pushRemote and
# remote.pushDefault decide it. remote.<r>.mirror, a `+` remote.<r>.push
# refspec, remote.<r>.pushurl, a url.*.pushInsteadOf that rewrites the remote,
# and a remote.<r>.push mapping the push relies on all refuse; so does any git
# error. A merge by someone else whose OWN change (a conflict fix) would be
# lost counts as lost. A `git <alias>` that git resolves to a push or a `!`
# shell command refuses, as do `git rebase --exec` and `git submodule foreach`
# running a lease push, and a lease push run by watch, parallel, script, su,
# source or an alias defined in the line.
#
# KNOWN LIMITS: authorship is the author email, which anyone can set. The
# tracking ref is assumed to be refs/remotes/<remote>/<branch> (the default
# fetch refspec). State changed by an EARLIER, separate Bash call that git's
# own config resolution does not reflect -- a shell variable exported earlier
# in the session -- is not seen: the hook runs with its own environment. Code
# that runs during a push (hooks set up earlier, tools that push for you) is
# outside what a reader of the command line can see. A
# lease flag only a file or another program supplies is not seen. A plain
# force push from config (remote.<r>.mirror, a `+` remote.<r>.push refspec,
# an alias to `push --force`) is not caught by any rule.
_LEASE_DEADLINE_S = 6.0   # every git call for one command; the hook's timeout is 10 s
_HEXISH = re.compile(r'^[0-9a-fA-F]{7,40}$')
# A word the shell changes when the command runs: a substitution, a variable,
# arithmetic, a glob, a brace expansion, process substitution. Read as written
# it names nothing real, and a substitution may itself fetch first.
_RUNTIME = re.compile(r'[$`*?\[]|^[<>]\(|\{[^}]*(?:,|\.\.)[^}]*\}')
# `git -c` / `--config-env` keys that route a push, change what it compares
# against, or bring in more config. On the push's own command line: refuse.
_CMDLINE_KEY = re.compile(r'(?i)^(?:(?:push|remote|branch|alias|include|includeif|url)\.|'
                          r'core\.sshcommand$)')
_CWD = [None]       # the payload's cwd; set by inspect()
_SIMPLES = [[]]     # every simple command of the command being judged; set by _verdict()
_COMMAND = ['']     # the text of the command being judged; set by _verdict()


def _runtime_word(s):
    """The first word of the push -- argument, prefix, redirection target,
    here-string, unquoted heredoc -- that the shell expands at run time, or None."""
    words = s.cmd.argv
    for k, w in enumerate(words):
        if _RUNTIME.search(w):
            return w
        if w.startswith('~') and not (k and words[k - 1] == '-C' and (w == '~' or w.startswith('~/'))):
            return w   # ~user, or a ~ anywhere but a literal -C path
    for w in [r.value for r in getattr(s.cmd, 'redirs', [])] + list(s.cmd.herestrings):
        if _RUNTIME.search(w) or w.startswith('~'):
            return w
    for hd in s.cmd.heredocs:
        if not hd.quoted and re.search(r'[$`]', hd.body):
            return f'<<{hd.delim}'
    return None


# Commands that run another command, from their words, a string, or stdin.
_LAUNCHERS = frozenset({'xargs', 'parallel', 'sem', 'find', 'eval', 'source', '.', 'watch',
                        'script', 'su', 'runuser', 'alias', 'trap', 'env', 'sudo', 'doas',
                        'nohup', 'timeout', 'gtimeout', 'nice', 'stdbuf', 'time', 'exec',
                        'command', 'builtin'}) | SHELLS
_LEASE_TEXT = re.compile(r'--force-w')   # any spelling git accepts of --force-with-lease
def _short_path(w):
    """A long absolute path shown by its last part: `…/.gitconfig`."""
    parts = w.rstrip('/').split('/')
    if w.startswith('/') and len(parts) > 3:
        return '…/' + parts[-1]
    # an absolute path inside a word (`gitdir: /a/b/c`): keep its last part
    return re.sub(r'(?<![\w.~-])/(?:[^/\s]+/){2,}([^/\s]*)', r'…/\1', w)


def _brief(words, width=50):
    """Words for a message: `NAME=value` shown as `NAME=…`, long absolute
    paths shortened, cut to `width`."""
    out = ' '.join(_short_path(re.sub(r'^([A-Za-z_]\w*\+?=).+', r'\1…', w, flags=re.S))
                   for w in words)
    return out if len(out) <= width else out[:width - 3] + '...'


def _key_brief(key):
    """A config key for a message, with a url.<base>. subsection left out."""
    return re.sub(r'(?i)^url\..*\.(\w+)$', r'url.….\1', key)


# Commands that only read the push's output and print or count it.
_READERS = frozenset({'grep', 'egrep', 'fgrep', 'tail', 'head', 'cat', 'wc', 'sort', 'uniq',
                      'sed', 'awk'})
_SED_PRINT = re.compile(r'^\s*(?:(?:\d+|\$|/[^/]*/)(?:\s*,\s*(?:\d+|\$|/[^/]*/))?\s*!?\s*p\s*;?\s*)+$')


def _output_reader(argv) -> bool:
    """A pipeline stage after the push that can only read and print: it runs
    nothing and writes no file (its own redirections aside)."""
    if not argv or argv[0] not in _READERS:
        return False
    name, args = argv[0], argv[1:]
    if name == 'sort':
        return not any(x.startswith(('-o', '--output')) for x in args)
    if name == 'uniq':
        return not any(not x.startswith('-') for x in args)   # `uniq in out` writes out
    if name == 'sed':
        scripts, k, quiet = [], 0, False
        while k < len(args):
            x = args[k]
            if x in ('-n', '--quiet', '--silent'):
                quiet = True
            elif x in ('-e', '--expression') and k + 1 < len(args):
                scripts.append(args[k + 1])
                k += 1
            elif x.startswith('-'):
                return False   # -i, -f, -s... : not a plain print
            else:
                scripts.append(x)
            k += 1
        return quiet and bool(scripts) and all(_SED_PRINT.match(p) for p in scripts)
    if name == 'awk':
        prog, k = None, 0
        while k < len(args):
            x = args[k]
            if x in ('-F', '-v'):
                k += 2
                continue
            if x.startswith(('-F', '-v')) and len(x) > 2:
                k += 1
                continue
            if x.startswith('-'):
                return False   # -f progfile and the rest
            prog = x
            break
        return prog is not None and not re.search(r'system\s*\(|getline|[|>]', prog)
    return True


def _bad_redirect(cmd):
    """A redirection target other than /dev/null or an fd duplication
    (`2>&1`, `>&2`), or None. A file target is truncated by the shell before
    git starts, and could be a config file git is about to read."""
    text = _COMMAND[0]
    for r in cmd.redirs:
        if r.value == '/dev/null':
            continue
        if (r.value.isdigit() or r.value == '-') and text[:r.start].rstrip().endswith('&'):
            continue
        return r.value
    return None


_CHORES = frozenset({'rm', 'mkdir', 'touch', 'cp', 'mv', 'echo', 'printf'})
# Options each chore may take; anything else (an option with a value, such as
# `cp -t DIR` or `touch -r FILE`) refuses.
_CHORE_SHORT = {'mkdir': 'pv', 'touch': 'cam', 'cp': 'aRrfinpPvLHTu', 'mv': 'finvTu'}
_CHORE_LONG = {'mkdir': {'--parents', '--verbose'}}


def _literal(w) -> bool:
    return not (_RUNTIME.search(w) or w.startswith('~'))


def _plain_cmd(c) -> bool:
    return not (c.subshell or c.heredocs or c.herestrings or c.fed_by is not None
                or len(c.pipe) != 1)


def _chore_paths(c):
    """The paths a plain file chore names (arguments and redirect targets),
    or None when it is not one: another command, an option that takes a
    value, `printf -v`, `mkdir` without -p, a word not written literally."""
    raw, text = c.argv, _COMMAND[0]
    if not raw or raw[0] not in _CHORES or not _plain_cmd(c):
        return None
    if not all(_literal(w) for w in raw) or not all(_literal(r.value) for r in c.redirs):
        return None
    name, args, paths, opts = raw[0], raw[1:], [], True
    if name in ('echo', 'printf'):
        if name == 'printf' and any(x.startswith('-v') for x in args):
            return None
    else:
        for x in args:
            if opts and x == '--':
                opts = False
            elif opts and x.startswith('-') and len(x) > 1:
                if name == 'rm':
                    continue   # any flags; rm's own rule judges recursion
                if x.startswith('--'):
                    if x not in _CHORE_LONG.get(name, ()):
                        return None
                elif any(ch not in _CHORE_SHORT[name] for ch in x[1:]):
                    return None
            else:
                paths.append(x)
        if name == 'mkdir' and not any(x in ('-p', '--parents') or
                                       (x.startswith('-') and not x.startswith('--') and 'p' in x)
                                       for x in args):
            return None
    for r in c.redirs:
        if r.value == '/dev/null':
            continue
        if (r.value.isdigit() or r.value == '-') and text[:r.start].rstrip().endswith('&'):
            continue
        paths.append(r.value)
    return paths


_READ_GIT = frozenset({'status', 'log', 'show', 'diff', 'rev-parse', 'describe'})
_BRANCH_LIST = frozenset({'-a', '-r', '-v', '-vv', '--list', '--show-current', '--all',
                          '--remotes', '--verbose', '--no-color'})


# Options that make a read-only git command write a file, run a program, or
# read outside the repository. A long option is refused in any abbreviation.
_READ_GIT_BAD = ('output', 'output-directory', 'ext-diff', 'textconv', 'no-index',
                 'show-signature', 'exec')


# find primaries that run a command, delete, or write a file (any spelling
# that starts so): -exec, -execdir, -ok, -okdir, -delete, -fprint*, -fls.
_FIND_ACTS = ('-exec', '-ok', '-delete', '-fprint', '-fls')


def _runs_or_writes(x) -> bool:
    if x.startswith('--'):
        body = x[2:].split('=', 1)[0]
        return bool(body) and any(n.startswith(body) and len(body) >= 2 or body.startswith(n)
                                  for n in _READ_GIT_BAD)
    return x.startswith('-O')


def _read_only_cmd(c) -> bool:
    """A command from the narrow read-only list that may come before a lease
    push: git status/log/show/diff/rev-parse/describe, `git remote -v`, `git
    branch` in list forms, ls, pwd, true, echo, find with no primary that
    runs, deletes or writes (_FIND_ACTS) -- every word literal, no -c,
    no file output, and (checked by the caller) no redirect but /dev/null."""
    raw = c.argv
    if not raw or c.subshell or c.heredocs or c.herestrings or c.fed_by is not None:
        return False
    if not all(_literal(w) for w in raw):
        return False
    name = raw[0]
    if name in ('ls', 'pwd', 'true', 'echo'):
        return True
    if name == 'find':   # only reads and prints, like ls -R
        return not any(x.startswith(_FIND_ACTS) for x in raw[1:])
    if name != 'git':
        return False
    i, _ = _git(raw)
    if i is None:
        return False
    k = 1
    while k < i:   # global options: only -C <dir> and the pager switches
        if raw[k] == '-C' and k + 1 < i:
            k += 2
        elif raw[k] in ('--no-pager', '-P', '--no-optional-locks'):
            k += 1
        else:
            return False   # -c, --config-env, --git-dir, --exec-path...
    sub, rest = raw[i], raw[i + 1:]
    if sub in _READ_GIT:
        return not any(_runs_or_writes(x) for x in rest)
    if sub == 'remote':
        return all(x in ('-v', '--verbose') for x in rest)
    if sub == 'branch':
        return all(x in _BRANCH_LIST for x in rest)
    return False


def read_only_command(command: str) -> bool:
    """The whole Bash command only reads (C1 cost, final re-review): every
    command in it is one _read_only_cmd allows (ls, pwd, true, echo, find
    with no action, read-only git), or a pure reader (_output_reader) fed by
    a pipe; every word literal; no heredoc, here-string or substitution; no
    redirection but /dev/null and fd duplication. The Stop gate uses it for a
    call whose end it never saw: such a call could not have changed code.
    Never raises; anything unsure is False."""
    try:
        if not isinstance(command, str) or not command.strip() or len(command) > 20000:
            return False
        lx = lex(command)
        if not lx.cmds:
            return False
        for c in lx.cmds:
            if c.subshell or c.heredocs or c.herestrings or c.fed_by is not None:
                return False
            for r in c.redirs:
                if r.value == '/dev/null':
                    continue
                if (r.value.isdigit() or r.value == '-') and command[:r.start].rstrip().endswith('&'):
                    continue
                return False
            if _read_only_cmd(c):
                continue
            fed = bool(c.pipe) and c.pipe[0] is not c
            if fed and all(_literal(w) for w in c.argv) and _output_reader(c.argv):
                continue
            return False
        return True
    except Exception:   # noqa: BLE001 -- unsure is "not read-only"
        return False


def _prelude(s, simples):
    """(commands, chores, None) for what may come before the push -- one
    literal `cd <dir>` first, then plain file chores and read-only commands
    (each optionally piped into pure readers), joined by `&&` or `;` -- or
    ([], [], reason) when something before it is not allowed."""
    at = next((n for n, x in enumerate(simples) if x is s), 0)
    before = simples[:at]
    if not before:
        return [], [], [], None
    units, seen = [], set()
    for o in before:
        c = o.cmd
        if o.via or c in s.cmd.pipe:
            return [], [], [], f'shares this Bash call with `{_brief(c.argv or o.argv)}`'
        if id(c) in seen:
            continue
        pipe = c.pipe if c in c.pipe else [c]
        if pipe[0] is not c:
            return [], [], [], f'shares this Bash call with `{_brief(c.argv or o.argv)}`'
        seen.update(id(x) for x in pipe)
        units.append(pipe)
    cmds, chores, gits = [], [], []
    for k, pipe in enumerate(units):
        head, raw = pipe[0], pipe[0].argv
        refuse = (None, None, f'shares this Bash call with `{_brief(raw)}`')
        if k == 0 and raw[:1] == ['cd']:
            if len(raw) != 2 or raw[1].startswith('-') or not _literal(raw[1]) or \
                    head.redirs or not _plain_cmd(head):
                return [], [], [], refuse[2]
        elif _read_only_cmd(head) and all(_output_reader(x.argv) for x in pipe[1:]) and \
                all(_bad_redirect(x) is None for x in pipe):
            if raw[:1] == ['git']:
                gits.append(head)
        elif len(pipe) == 1 and _chore_paths(head) is not None:
            chores.append(head)
        else:
            return [], [], [], refuse[2]
        cmds += pipe
    for x, y in zip(units, units[1:] + [[s.cmd]]):
        last = x[-1]
        if not last.words or not y[0].words:
            return [], [], [], 'shares this Bash call with another command'
        end = max([w.end for w in last.words] + [r.end for r in last.redirs])
        if _COMMAND[0][end:y[0].words[0].start].strip() not in ('&&', ';'):
            return [], [], [], f'shares this Bash call with `{_brief(x[0].argv)}`'
    return cmds, chores, gits, None


def _fold(path):
    """A path compared the way a case-insensitive volume compares it."""
    import unicodedata
    return unicodedata.normalize('NFKC', path).casefold()


def _temp_roots():
    """System temp roots, resolved: /tmp, /private/tmp, /var/folders and
    getconf DARWIN_USER_TEMP_DIR. Never $TMPDIR: the shell that runs the
    command need not share the hook's environment."""
    roots = ['/tmp', '/private/tmp', '/var/folders', '/private/var/folders']
    try:
        import subprocess
        r = subprocess.run(['getconf', 'DARWIN_USER_TEMP_DIR'], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=2)
        if r.returncode == 0 and r.stdout.strip():
            roots.append(r.stdout.decode('utf-8', 'replace').strip())
    except (OSError, subprocess.SubprocessError):
        pass
    return {_fold(os.path.realpath(x)).rstrip('/') for x in roots}


def _under(path, root):
    return path.startswith(root.rstrip('/') + '/')


def _holds_link(path, limit=2000):
    """`path` is a symlink, or a folder holding one (or too big to look)."""
    if os.path.islink(path):
        return True
    if not os.path.isdir(path):
        return False
    seen = 0
    for top, dirs, files in os.walk(path):
        for name in dirs + files:
            seen += 1
            if seen > limit or os.path.islink(os.path.join(top, name)):
                return True
    return False


def _temp_path_problem(full, roots):
    """Why the chore path `full` (absolute, as written) is not a plain path in
    a system temp folder outside every git repository, or None."""
    parts = full.split('/')
    if '..' in parts:
        return 'has `..` in it'
    if any(_fold(x) in ('.git', '.gitmodules', '.gitconfig') for x in parts):
        return 'names a git file'
    # Deepest existing ancestor; what does not exist yet must not be a link.
    anc = full
    while not os.path.exists(anc):
        if os.path.lexists(anc):
            return 'is a dangling symlink'
        parent = os.path.dirname(anc)
        if parent == anc:
            break
        anc = parent
    real = os.path.realpath(full)
    folded = _fold(real)
    if not any(_under(folded, r) for r in roots):
        return 'is not inside a system temp folder'
    probe = real
    while True:
        if os.path.lexists(os.path.join(probe, '.git')):   # case-insensitive volumes match .GIT
            return 'is inside a git repository'
        if os.path.isfile(os.path.join(probe, 'HEAD')) and \
                os.path.isdir(os.path.join(probe, 'objects')) and \
                os.path.isdir(os.path.join(probe, 'refs')):
            return 'is inside a git repository (a bare one)'
        parent = os.path.dirname(probe)
        if parent == probe:
            break
        probe = parent
    return None


def _push_repo_paths(s):
    """Folded real paths of the push repo's top level, git dir and common dir,
    and of every config file and include target git lists for it. Raises
    _GitCannotTell when git fails."""
    cwd, opts = _push_dir(s)
    g = _Git(cwd, opts)
    home = os.environ.get('HOME') or os.path.expanduser('~')
    xdg = os.environ.get('XDG_CONFIG_HOME') or os.path.join(home, '.config')
    out = {os.path.join(home, '.gitconfig'), os.path.join(xdg, 'git')}
    top = cwd
    for args in (['--show-toplevel'], ['--absolute-git-dir'], ['--git-common-dir'],
                 ['--git-path', 'hooks']):
        code, val = g.run(['rev-parse'] + args)
        if code == 0 and val.strip():
            out.add(os.path.join(cwd, val.strip()))
            if args == ['--show-toplevel']:
                top = val.strip()
    # The folder git runs hooks from during the push: core.hooksPath, which
    # may point outside the repository (into a temp folder) or not exist yet.
    for value in g.config_all('core.hooksPath'):
        value = os.path.expanduser(value.strip())
        out.update({os.path.join(top, value), os.path.join(cwd, value)})
    code, listed = g.run(['config', '--list', '--show-origin'])
    if code != 0:
        raise _GitCannotTell(f'git config --list --show-origin exited {code}')
    code, inc = g.run(['config', '--show-origin', '--get-regexp', r'^include(if\..*)?\.path$'])
    if code not in (0, 1):
        raise _GitCannotTell(f'git config --get-regexp include exited {code}')
    for line in listed.splitlines() + inc.splitlines():
        origin, _, rest = line.partition('\t')
        if origin.startswith('file:'):
            path = origin[5:].strip('"')
            out.add(os.path.join(cwd, path))
            if rest.lower().startswith('include'):
                target = rest.split(' ', 1)[1] if ' ' in rest else ''
                target = os.path.expanduser(target)
                out.add(os.path.join(os.path.dirname(os.path.join(cwd, path)), target))
    return {_fold(os.path.realpath(p)).rstrip('/') for p in out if p}


def _hard_link(full, c, p, sources):
    """Why writing `full` could rewrite another file through a hard link: an
    existing file with more than one link, or, for a cp/mv destination that is
    a folder, such a file under the source's name inside it."""
    targets = [full]
    if c.argv[0] in ('cp', 'mv') and p not in sources and os.path.isdir(full):
        targets += [os.path.join(full, os.path.basename(x.rstrip('/'))) for x in sources]
    for t in targets:
        try:
            st = os.lstat(t)
        except OSError:
            continue
        import stat
        if not stat.S_ISDIR(st.st_mode) and st.st_nlink > 1:
            return 'is a hard link, which may be another file git reads'
    return None


def _read_git_problem(s, gits, cd):
    """Why the read-only git commands before the push may run a program
    planted in this same command: one runs against another folder than the
    push's repository. None when they are safe."""
    if not gits:
        return None
    shell_cwd = _CWD[0] or os.getcwd()
    if cd:
        shell_cwd = os.path.normpath(os.path.join(shell_cwd, cd[0].argv[1]))
    try:
        push_cwd, opts = _push_dir(s)
    except _GitCannotTell as why:
        return f'comes after git commands bendit could not check ({_describe_short(why)})'
    if opts:
        return 'is given `--git-dir`/`--work-tree`, so a git command before it reads another repository'
    for c in gits:
        raw, here = c.argv, shell_cwd
        i, _ = _git(raw)
        k = 1
        while k < i:
            if raw[k] == '-C':
                here = os.path.join(here, os.path.expanduser(raw[k + 1]))
                k += 2
            else:
                k += 1
        if os.path.realpath(here) != os.path.realpath(push_cwd):
            return f'comes after `{_brief(raw)}`, which runs git in another folder than the push'
    # Programs configured EARLIER (core.fsmonitor, filters, pagers, an external
    # diff) may run here: the documented prior-setup limit, like hooks. Checking
    # for them refused almost every developer machine (Git LFS, delta).
    return None


def _chore_problem(s, cmds):
    """Why a chore before the push may change what git reads, or None. A chore
    is allowed only on plain paths in a system temp folder, outside every git
    repository and outside the push repo, and never copies or moves a link."""
    chores = [c for c in cmds if c.argv[:1] != ['cd']]
    if not chores:
        return None
    shell_cwd = _CWD[0] or os.getcwd()
    if cmds[0].argv[:1] == ['cd']:
        shell_cwd = os.path.join(shell_cwd, cmds[0].argv[1])
    roots = _temp_roots()
    try:
        repo = _push_repo_paths(s)
    except _GitCannotTell as why:
        return f'comes after file chores bendit could not check ({_describe_short(why)})'
    for c in chores:
        paths = _chore_paths(c)
        sources = []
        if c.argv[0] in ('cp', 'mv'):
            plain = [x for x in c.argv[1:] if not x.startswith('-')]
            sources = plain[:-1]
        for p in paths:
            full = os.path.join(shell_cwd, p)
            why = _temp_path_problem(full, roots)
            if why is None:
                why = _hard_link(full, c, p, sources)
            if why is None:
                folded = _fold(os.path.realpath(full)).rstrip('/')
                if any(folded == r or _under(folded, r) or _under(r, folded) for r in repo):
                    why = 'is, holds or lies in a file or folder git reads for this push'
                elif p in sources and _holds_link(full):
                    why = 'is or holds a symlink'
            if why is not None:
                return f'comes after `{_brief(c.argv)}`, whose path `{_short_path(p)}` {why}'
    return None


def _cmd_end(c):
    return max([w.end for w in c.words] + [r.end for r in c.redirs])


def _background_amp(text, code, start):
    """True when text[start:] holds a `&` that sends a command to the
    background (not `&&`, `|&`, `&>`, `>&`, `<&`), as the lexer marked code."""
    for i in range(start, len(text)):
        if text[i] != '&' or not code[i]:
            continue
        prev = text[i - 1] if i else ''
        nxt = text[i + 1] if i + 1 < len(text) else ''
        if prev in ('<', '>', '&', '|') or nxt in ('>', '&'):
            continue
        return True
    return False


# Words that open or close a compound command or a function body. With one
# in the line, the order the text shows is not the order commands run in.
_COMPOUND = frozenset({'{', '}', 'function', 'if', 'then', 'elif', 'else', 'fi', 'while',
                       'until', 'for', 'select', 'do', 'done', 'case', 'esac', '!', '[[', 'coproc'})
_PUSH_WORD = re.compile(r'(?<![\w./-])push(?![\w./-])')


def _push_end(s):
    """Where the lease push's pipeline ends in the command text, or None."""
    pipe = s.cmd.pipe if s.cmd in s.cmd.pipe else [s.cmd]
    if not all(c.words for c in pipe):
        return None
    return max(_cmd_end(c) for c in pipe)


def _after_push(s, simples):
    """(commands, simples) written after the lease push's pipeline at the top
    level: not in a subshell, `$(...)` or heredoc body (a heredoc of the push
    is expanded BEFORE it runs), with the simples they launch."""
    end = _push_end(s)
    later, after, owner = [], [], None
    if end is None:
        return after, later
    for o in simples:
        if not o.via:
            c = o.cmd
            owner = c if (c.words and c.words[0].start > end and not c.subshell
                          and c.fed_by is None) else None
            if owner is not None and c not in after:
                after.append(c)
        if owner is not None:
            later.append(o)
    return after, later


def _after_problem(s, after, later):
    """Why what comes after the lease push is not allowed, or None. Whole
    pipelines joined to it and to each other by `;`, `&&` or `||` start only
    once the push has finished, so they cannot change what it sends; each is
    still judged by every other rule. Refused: anything that runs alongside
    it (`&`), may push again, or that bendit cannot place."""
    text = _COMMAND[0]
    end = _push_end(s)
    if end is None:
        return 'shares this Bash call with another command'
    if _background_amp(text, lex(text).code, end):
        return 'runs alongside a command after it (`&`)'
    if not after:
        return None
    for c in lex(text).cmds:   # a body: the push may run later, after what follows it
        head = c.argv[0] if c.argv else ''
        if head in _COMPOUND or head.endswith('()') or '()' in c.argv:
            return f'is in the same line as `{_brief(c.argv)}`, a compound command or function'
    after.sort(key=lambda c: c.words[0].start)
    units = []
    for c in after:
        if c.subshell or c.fed_by is not None:
            return f'is followed by `{_brief(c.argv)}`, which runs in a subshell'
        if c in c.pipe and c.pipe[0] is not c:
            if any(x not in after for x in c.pipe):
                return 'shares this Bash call with another command'
            continue
        units.append(c.pipe if c in c.pipe else [c])
    prev = end
    for u in units:
        if not all(x.words for x in u):
            return 'shares this Bash call with another command'
        gap = text[prev:u[0].words[0].start].strip()
        if gap not in ('&&', ';', '||'):
            return f'is followed by `{_brief(u[0].argv)}` in a way bendit cannot place'
        prev = max(_cmd_end(x) for x in u)
    first = units[0][0].words[0].start
    if _PUSH_WORD.search(text[first:]):
        return 'is followed by another `push`'
    for o in later:
        a = o.argv
        if not a or not _literal(a[0]):
            return f'is followed by `{_brief(o.cmd.argv)}`, whose command bendit cannot read'
        if _git_push(a):
            return 'is followed by another `push`'
        if a[0] == 'git':
            i, configs = _git(a)
            if configs or any(x.startswith('--config-env') for x in a[1:i or len(a)]):
                return f'is followed by `{_brief(a)}`, whose `-c` could make it another push'
            if i is None or not _literal(a[i]) or a[i] not in _GIT_BUILTINS or \
                    a[i] in _GIT_RUNNERS:
                return f'is followed by `{_brief(a)}`, which may run another push'
    return None


def _not_alone(s):
    """Why this lease push does not stand alone in the Bash call -- only the
    allowed forms before it (_prelude), only sequential commands after it
    (_after_problem) -- or None. Simulating what earlier commands do to git's
    config and environment cannot be made complete."""
    simples = _SIMPLES[0]
    raw = s.cmd.argv
    if s.via:
        return f'is run through `{s.via[-1]}`'
    if not raw or _command_name(raw[0]) != 'git' or unwrap(raw) != s.argv:
        return f'is run through `{_brief(raw[:1]) if raw else "a wrapper"}`'   # a prefix, wrapper or VAR=
    allowed = [s.cmd]
    prelude, chores, gits, why = _prelude(s, simples)
    if why is not None:
        return why
    allowed += prelude
    if s.cmd in s.cmd.pipe:
        at = s.cmd.pipe.index(s.cmd)
        if at:
            return f'reads `{_brief(s.cmd.pipe[0].argv)}` on its stdin'
        allowed += [c for c in s.cmd.pipe[at + 1:] if _output_reader(c.argv)]
    after, later = _after_push(s, simples)
    ids = {id(o) for o in later}
    others = [o for o in simples if o is not s and o.cmd not in allowed and id(o) not in ids]
    if others:
        return f'shares this Bash call with `{_brief(others[0].cmd.argv or others[0].argv)}`'
    why = _after_problem(s, after, later)
    if why is not None:
        return why
    if any(o.cmd is not s.cmd and o.via and id(o) not in ids for o in simples) or \
            len(lex(_COMMAND[0]).cmds) != len(allowed) + len(after):
        return 'shares this Bash call with another command'
    for c in allowed:
        if c in chores:
            continue   # a chore's targets are checked as paths, below
        bad = _bad_redirect(c)
        if bad is not None:
            return f'writes its output to `{bad}`, which the shell opens before git reads its config'
    if s.cmd.subshell or s.cmd.fed_by is not None:
        return 'runs in a subshell'
    word = _runtime_word(s)
    if word is not None:
        shown = word if len(word) <= 50 else word[:47] + '...'
        return f'contains `{shown}`, which the shell expands only when it runs'
    a = s.argv
    i, configs = _git(a)
    keys = [c.split('=', 1)[0] for c in configs]
    for k in range(1, i or 1):
        if a[k].startswith('--config-env='):
            keys.append(a[k].split('=', 1)[1].split('=', 1)[0])
        elif a[k] == '--config-env' and k + 1 < len(a):
            keys.append(a[k + 1].split('=', 1)[0])
        elif a[k].startswith(('--namespace', '--exec-path')):
            return f'sets `{a[k]}`'
    for key in keys:
        if _CMDLINE_KEY.match(key):
            return f'sets `{_key_brief(key)}` on the command line'
    cd = [c for c in prelude if c.argv[:1] == ['cd']][:1]
    return _read_git_problem(s, gits, cd) or _chore_problem(s, cd + chores)


def _git_push(argv) -> bool:
    i, _ = _git(argv) if argv else (None, [])
    return i is not None and argv[i] == 'push'


# git's own commands, as `git help -a` lists them. A word in the subcommand
# place that is not one of these is an alias, which the guard cannot read.
_GIT_BUILTINS = frozenset('''
add am annotate apply archive bisect blame branch bugreport bundle cat-file check-attr
check-ignore check-mailmap check-ref-format checkout checkout-index cherry cherry-pick
citool clean clone column commit commit-graph commit-tree config count-objects
credential describe diagnose diff diff-files diff-index diff-tree difftool fast-export
fast-import fetch fetch-pack filter-branch fmt-merge-msg for-each-ref for-each-repo
format-patch fsck fsmonitor--daemon gc get-tar-commit-id gitk grep gui hash-object help
hook index-pack init instaweb interpret-trailers log ls-files ls-remote ls-tree
mailinfo mailsplit maintenance merge merge-base merge-file merge-index merge-tree
mergetool mktag mktree multi-pack-index mv name-rev notes pack-objects pack-refs
patch-id prune prune-packed pull push range-diff read-tree rebase reflog refs remote
repack replace request-pull rerere reset restore rev-list rev-parse revert rm
send-email send-pack shortlog show show-branch show-index show-ref sparse-checkout
stage stash status stripspace submodule switch symbolic-ref tag unpack-file
unpack-objects update-index update-ref update-server-info var verify-commit
verify-pack verify-tag version whatchanged worktree write-tree lfs flow
'''.split())
# git subcommands that run a command from their words.
_GIT_RUNNERS = frozenset({'rebase', 'submodule', 'bisect', 'config', 'filter-branch',
                          'for-each-repo', 'difftool', 'mergetool'})


def _git_config_aliases(argv):
    """{alias name: value} that `git config [opts] [set] alias.<x> <value>` sets."""
    i, _ = _git(argv) if argv else (None, [])
    if i is None or argv[i] != 'config':
        return {}
    rest, k = argv[i + 1:], 0
    if rest[:1] == ['set']:
        k = 1
    while k < len(rest) and rest[k].startswith('-'):
        k += 2 if rest[k] in ('-f', '--file', '--blob', '--type', '--comment', '--value') else 1
    if k + 1 < len(rest) and rest[k].lower().startswith('alias.'):
        return {rest[k][6:].lower(): rest[k + 1]}
    return {}


def _git_runs_unseen(s):
    """For a `git` command that is not a push: a git launcher that would run a
    push the guard cannot read -- an alias (given with -c, set by `git config`
    earlier in the line, or on disk), `rebase --exec`, `submodule foreach`."""
    a = s.argv
    i, configs = _git(a)
    lease = any(_LEASE_TEXT.search(w) for w in s.cmd.argv)
    aliases = {}
    for c in configs:
        if c.lower().startswith('alias.') and '=' in c:
            name, value = c.split('=', 1)
            aliases[name[6:].lower()] = value
        elif c.lower().startswith('alias.'):
            aliases[c[6:].lower()] = 'true'
    env_alias = any(w.startswith('--config-env') and 'alias.' in w.lower()
                    for w in a[1:i or len(a)]) or any(
        a[k] == '--config-env' and a[k + 1].lower().startswith('alias.')
        for k in range(1, min(i or len(a), len(a) - 1)))
    if env_alias or (aliases and lease):   # --config-env: the value is unreadable
        return 'git -c alias.' + (next(iter(aliases)) if aliases else '…')
    if i is None:
        return None
    sub = a[i].lower()
    # Aliases set earlier in this line by `git config alias.<x> ...`.
    line = {}
    for o in _SIMPLES[0]:
        if o is s:
            break
        line.update(_git_config_aliases(o.argv))
    for where, table in (('git -c alias.', aliases), ('git config alias.', line)):
        value = table.get(sub)
        if value is None:
            continue
        v = value.strip()
        if lease or _LEASE_TEXT.search(v):
            return where + sub
        if v.startswith('!') or {'push', 'send-pack'} & set(v.split()):
            return ('alias', where + sub)   # a shell command or a push, unread
    if lease and (sub in _GIT_RUNNERS or sub not in _GIT_BUILTINS):
        return f'git {a[i]}'
    if sub not in _GIT_BUILTINS:
        return _alias_expands_to_push(s, a[i])
    return None


# Commands that can change git's config or environment for a later command in
# the same Bash call.
_ENV_CHANGERS = frozenset({'export', 'declare', 'typeset', 'local', 'readonly', 'read',
                           'mapfile', 'readarray', 'unset', 'source', '.', 'eval', 'set',
                           'cd', 'pushd', 'popd', 'env', 'alias'})


def _alias_expands_to_push(s, sub):
    """`git <alias>`: resolve the alias through git itself (includes and the
    environment applied). ('alias', what) when it expands to a push or a `!`
    shell command, or when it cannot be resolved -- git fails, or something
    else in this Bash call may change git's config first -- else None."""
    shown = f'git {sub}'
    raw = s.cmd.argv
    if not raw or _command_name(raw[0]) != 'git':
        return ('alias', shown)   # a prefix (VAR=...) or wrapper may set the alias
    for o in _SIMPLES[0]:
        if o is s:
            continue
        name = o.argv[0]
        if name in _ENV_CHANGERS or (name == 'printf' and '-v' in o.argv) or (
                o.cmd.argv and _SH_ASSIGN.match(o.cmd.argv[0])):
            return ('alias', shown)
    try:
        cwd, opts = _push_dir(s)
        value = _Git(cwd, opts).config(f'alias.{sub}')
    except _GitCannotTell:
        return ('alias', shown)
    if value is None:
        return None   # not an alias: git will say it is no command
    v = value.strip()
    if v.startswith('!') or {'push', 'send-pack'} & set(v.split()):
        return ('alias', f'git {sub}')
    return None


def _lease_run_unseen(s):
    """For a command that is not itself a git push: the launcher that would
    run a lease push the guard cannot read -- `watch`, `alias`, `source <(...)`,
    an `xargs` or shell fed it on stdin, `git -c alias.p='push --force-with-lease'`
    -- or None."""
    a = s.argv
    if a[0] == 'git':
        hit = _git_runs_unseen(s)
        if hit:
            return hit
    names = {_command_name(w) for w in s.cmd.argv} | {a[0]}
    hit = sorted(names & _LAUNCHERS)
    if not hit:
        return None
    cmds = [s.cmd]
    if s.cmd in s.cmd.pipe:   # what reaches it on stdin, except a lease push run as itself
        cmds = [c for c in s.cmd.pipe[:s.cmd.pipe.index(s.cmd)] if not _git_push(unwrap(c.argv))] + cmds
    for c in cmds:
        texts = c.argv + list(c.herestrings) + [h.body for h in c.heredocs]
        if any(_LEASE_TEXT.search(t) for t in texts):
            return hit[0] if a[0] not in _LAUNCHERS else a[0]
    return None


class _GitCannotTell(Exception):
    def __init__(self, why, unknown_commit=False):
        super().__init__(why)
        self.unknown_commit = unknown_commit


def _push_leases(args):
    """(leases, remote, refspecs, all_refs, repo, runs) for `git push <args>`.
    Each lease is (ref or None, expect or None, the option as written): expect
    None means "the remote-tracking ref", ref None means "every ref pushed".
    `repo` is a `--repo` value (git's destination when no remote is written);
    `runs` is a `--receive-pack`/`--exec` option, which runs a local command."""
    leases, positional, all_refs, k, opts = [], [], False, 0, True
    repo, runs = None, None
    while k < len(args):
        x = args[k]
        k += 1
        if opts and x == '--':
            opts = False
            continue
        if opts and x.startswith('--'):
            if _long_is(x, 'force-with-lease', 7):
                value = x.split('=', 1)[1] if '=' in x else None
                if value is None or value == '':
                    leases.append((None, None, x))
                elif ':' in value:
                    ref, expect = value.split(':', 1)
                    if expect:   # `<ref>:` means "must not exist yet": nothing to lose
                        leases.append((ref, expect, x))
                elif _HEXISH.match(value):
                    leases.append((None, value, x))   # a commit, not a refname
                else:
                    leases.append((value, None, x))
            elif _long_is(x, 'no-force-with-lease', 10):
                leases = []
            elif any(_long_is(x, n, 3) for n in ('all', 'branches', 'mirror')):
                all_refs = True
            elif _long_is(x, 'repo', 3):
                if '=' in x:
                    repo = x.split('=', 1)[1]
                elif k < len(args):
                    repo, k = args[k], k + 1
            elif _long_is(x, 'receive-pack', 3) or _long_is(x, 'exec', 3):
                runs = x.split('=', 1)[0]
                k += '=' not in x
            elif '=' not in x and _long_is(x, 'push-option', 3):
                k += 1   # its value is the next word
            continue
        if opts and x.startswith('-') and len(x) > 1:
            for j, ch in enumerate(x[1:]):
                if ch == 'o':   # -o <push-option>: the rest, or the next word
                    k += j == len(x) - 2
                    break
            continue
        positional.append(x)
    remote = positional[0] if positional else repo
    return leases, remote, positional[1:], all_refs, repo, runs


def _short_ref(ref: str) -> str:
    for prefix in ('refs/heads/',):
        if ref.startswith(prefix):
            return ref[len(prefix):]
    return ref


def _push_dir(s):
    """(cwd, git's -C/--git-dir/--work-tree options) the push runs with."""
    cwd = _CWD[0] or os.getcwd()
    simples = _SIMPLES[0]
    at = next((n for n, x in enumerate(simples) if x is s), len(simples))
    for c in simples[:at]:
        if c.deferred or c.argv[0] not in ('cd', 'pushd') or (c.subshell and not s.subshell):
            continue
        targets = [x for x in c.argv[1:] if not x.startswith('-')]
        target = _resolve(targets[0], c.seq, c.cmd.chain) if targets else '~'
        if target.startswith('~'):
            target = os.path.expanduser(target)
        if not target or '$' in target or '`' in target or '*' in target:
            raise _GitCannotTell(f'the command changes directory to {targets[0] if targets else "~"}, '
                                 'which cannot be read without running it')
        cwd = os.path.normpath(os.path.join(cwd, target))   # logical, as bash's cd
    a, i, opts = s.argv, 1, []
    while i < len(a) and a[i].startswith('-'):
        x = a[i]
        if x == '-C' and i + 1 < len(a):
            cwd = os.path.realpath(os.path.join(cwd, os.path.expanduser(a[i + 1])))   # git chdirs
        elif x in ('--git-dir', '--work-tree') and i + 1 < len(a):
            opts += [x, a[i + 1]]
        elif x.startswith(('--git-dir=', '--work-tree=')):
            opts.append(x)
        i += 2 if x in _GIT_OPTS_WITH_ARG else 1
    return cwd, opts


class _Git:
    """LOCAL git queries for one push, under one deadline. Raises _GitCannotTell."""

    def __init__(self, cwd, opts):
        import time
        self.cwd, self.opts = cwd, opts
        self.deadline = time.monotonic() + _LEASE_DEADLINE_S

    def run(self, args, stdin=''):
        import subprocess
        import time
        left = self.deadline - time.monotonic()
        if left <= 0:
            raise _GitCannotTell('git took too long to answer')
        # HARDENED (safe_git): no fsmonitor or diff program the repo names
        # runs; the system config stays visible (the push reads it).
        import safe_git
        env = safe_git.env(keep_system=True, keep_config_env=True)
        env['LC_ALL'] = 'C'
        try:
            r = subprocess.run(safe_git.argv(*self.opts, *args, read_hooks_path=True, cwd=self.cwd), cwd=self.cwd, env=env,
                               input=stdin.encode(), stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, timeout=left)
        except subprocess.TimeoutExpired:
            raise _GitCannotTell('git took too long to answer') from None
        except OSError as exc:
            raise _GitCannotTell(f'git could not run ({_describe(exc)})') from None
        return r.returncode, r.stdout.decode('utf-8', 'replace')

    def commit(self, name, must_exist=True):
        """The full id `name` names, or None when it names nothing and need not."""
        if not name or name.startswith('-'):
            raise _GitCannotTell(f'{name!r} is not a commit name')
        code, out = self.run(['rev-parse', '--verify', '--quiet', name + '^{commit}'])
        if code == 0 and out.strip():
            return out.strip()
        if code == 1 and not must_exist:
            return None
        raise _GitCannotTell(f'git here does not know a commit {name}: an unknown commit, '
                             'or not a git repository', unknown_commit=True)

    def config(self, key):
        """A config value, or None when it is not set."""
        code, out = self.run(['config', '--get', key])
        if code not in (0, 1):
            raise _GitCannotTell(f'git config --get {key} exited {code}')
        return out.strip() if code == 0 and out.strip() else None

    def config_all(self, key):
        """Every value of a multi-valued key, includes and environment applied."""
        code, out = self.run(['config', '--get-all', key])
        if code not in (0, 1):
            raise _GitCannotTell(f'git config --get-all {key} exited {code}')
        return [x for x in out.splitlines() if x.strip()] if code == 0 else []

    def config_regexp(self, pattern):
        """[(key, value)] for every key matching `pattern`."""
        code, out = self.run(['config', '--get-regexp', pattern])
        if code not in (0, 1):
            raise _GitCannotTell(f'git config --get-regexp {pattern} exited {code}')
        return [tuple((line.split(' ', 1) + [''])[:2]) for line in out.splitlines()] if code == 0 else []

    def tracking(self, remote, branch, own_answer):
        """Every remote-tracking commit a plain lease on `branch` may expect:
        refs/remotes/<remote>/<branch>, and git's own @{push} when the command
        names no remote. Empty when the remote is a URL or a path, or nothing
        was fetched."""
        names = ['@{push}'] if own_answer else []
        if branch is not None and self.config(f'remote.{remote}.url') is not None:
            names.append(f'refs/remotes/{remote}/{_short_ref(branch)}')
        found = []
        for name in names:
            commit = self.commit(name, must_exist=False)
            if commit and commit not in found:
                found.append(commit)
        return found


def _forced_by_config(g, remote):
    """Refuse (raise) when git's own config -- includes, includeIf and the
    environment applied, as git resolves it -- makes this push mirror, force a
    `+` refspec, or go somewhere other than the remote its tracking refs came
    from (a pushurl or url.*.pushInsteadOf)."""
    url = g.config(f'remote.{remote}.url')
    if url is None:
        return   # a URL or path, not a named remote: no tracking refs to trust
    code, out = g.run(['config', '--type=bool', '--get', f'remote.{remote}.mirror'])
    if code not in (0, 1) or out.strip() == 'true':
        raise _GitCannotTell(f'remote.{remote}.mirror is set, so this push would overwrite every '
                             'ref on the remote')
    if any(v.lstrip().startswith('+') for v in g.config_all(f'remote.{remote}.push')):
        raise _GitCannotTell(f'remote.{remote}.push has a `+` refspec, which forces whatever it maps')
    if g.config_all(f'remote.{remote}.pushurl'):
        raise _GitCannotTell(f'remote.{remote}.pushurl sends this push somewhere other than the '
                             'remote its tracking refs were fetched from')
    for key, value in g.config_regexp(r'^url\..*\.pushinsteadof$'):
        if value and url.startswith(value):
            raise _GitCannotTell(f'{_key_brief(key)} rewrites where this push goes, away from the remote its '
                                 'tracking refs were fetched from')


def _pushes(g, remote, refspecs, all_refs):
    """(remote, [(source, destination branch or None)]) this push writes, with
    the destination decided the way git decides it: push.default,
    branch.<b>.merge, branch.<b>.pushRemote, remote.pushDefault."""
    code, cur = g.run(['symbolic-ref', '--short', '-q', 'HEAD'])
    branch = cur.strip() if code == 0 and cur.strip() else None
    if remote is None:
        remote = ((branch and g.config(f'branch.{branch}.pushRemote')) or g.config('remote.pushDefault')
                  or (branch and g.config(f'branch.{branch}.remote')) or 'origin')
    _forced_by_config(g, remote)
    if (any(':' not in spec for spec in refspecs) or not refspecs) and \
            g.config(f'remote.{remote}.push') is not None:
        raise _GitCannotTell(f'remote.{remote}.push decides where this push goes, and bendit '
                             'does not follow that mapping')
    out = []
    for spec in refspecs:
        src, colon, dst = spec.lstrip('+').partition(':')
        if not src:
            continue   # a deletion: push-deletes-remote-refs speaks for it
        if colon:
            out.append((src, dst))
        elif src in ('HEAD', '@'):
            out.append((src, branch))
        else:
            out.append((src, src))
    if refspecs:
        return remote, out
    if all_refs:
        code, refs = g.run(['for-each-ref', '--format=%(refname:short)', 'refs/heads'])
        if code != 0:
            raise _GitCannotTell(f'git for-each-ref exited {code}')
        return remote, [(b, b) for b in refs.split()]
    if branch is None:
        raise _GitCannotTell('HEAD is not on a branch, so where a push with no refspec goes '
                             'cannot be told')
    mode = (g.config('push.default') or 'simple').lower()
    merge = g.config(f'branch.{branch}.merge')
    if mode == 'nothing':
        return remote, []   # git refuses to push
    if mode == 'matching':
        code, refs = g.run(['for-each-ref', '--format=%(refname:short)', 'refs/heads'])
        if code != 0:
            raise _GitCannotTell(f'git for-each-ref exited {code}')
        return remote, [(b, b) for b in refs.split()]
    if mode in ('upstream', 'tracking'):
        if not merge:
            raise _GitCannotTell(f'push.default is {mode} and {branch} has no upstream branch')
        return remote, [('HEAD', _short_ref(merge))]
    if mode == 'current':
        return remote, [('HEAD', branch)]
    if mode == 'simple':
        dsts = [branch] + ([_short_ref(merge)] if merge and _short_ref(merge) != branch else [])
        return remote, [('HEAD', d) for d in dsts]
    raise _GitCannotTell(f'push.default is {mode!r}, which bendit does not know')


def _lost_rows(g, new, old):
    """[(short sha, email, author, subject)] of what pushing `new` over `old`
    discards: commits whose change is not in `new` (git cherry), and merges
    whose OWN change -- a conflict fix -- would go with them."""
    code, out = g.run(['cherry', new, old])
    if code != 0:
        raise _GitCannotTell(f'git cherry exited {code}')
    lost = [ln[2:].strip() for ln in out.splitlines() if ln.startswith('+ ')]
    rows = []
    if lost:
        code, log = g.run(['log', '--no-walk=unsorted', '--stdin', '--no-color',
                           '--format=%h%x09%ae%x09%an%x09%s'], '\n'.join(lost) + '\n')
        rows = [ln.split('\t', 3) for ln in log.splitlines() if ln.count('\t') >= 3]
        if code != 0 or len(rows) != len(lost):
            raise _GitCannotTell(f'git log could not read the {len(lost)} commits the push would discard')
    code, log = g.run(['log', '--merges', '--cc', '--no-color', '--no-ext-diff', '--no-textconv',
                       '--format=%x01%h%x09%ae%x09%an%x09%s', f'{new}..{old}'])
    if code != 0:
        raise _GitCannotTell(f'git log --merges exited {code}')
    for chunk in log.split('\x01')[1:]:
        head, _, diff = chunk.partition('\n')
        if diff.strip() and head.count('\t') >= 3:
            h, e, a, subj = head.split('\t', 3)
            rows.append([h, e, a, subj + ' (a merge with changes of its own)'])
    return rows


def force_with_lease_foreign(s):
    """A `git push --force-with-lease` (any form) that would discard commits
    someone else wrote. Returns the reason, naming them, or False."""
    i, _ = _git(s.argv)
    if i is None or s.argv[i] != 'push':
        unseen = _lease_run_unseen(s)
        if isinstance(unseen, tuple):
            return (f'`{unseen[1]}` expands to a shell command or a push that bendit cannot read '
                    f'ahead of time, so it cannot tell what it would discard — write the git '
                    f'command out in full, without the alias')
        if unseen:
            return (f'`{unseen}` would run a `git push --force-with-lease` that bendit cannot '
                    f'read ahead of time, so it cannot tell what the push would discard — write '
                    f'the push out literally as its own command')
        return False
    leases, remote, refspecs, all_refs, repo, runs = _push_leases(s.argv[i + 1:])
    if not leases:
        return False
    written = leases[0][2]
    alone = _not_alone(s)
    if alone is None and runs is not None:
        alone = f'is given `{runs}`, which runs a command on this machine'
    if alone is not None:
        return (f'`{written}` {alone}. bendit checks a lease push only when it is the one plain '
                f'command in the Bash call — no other command, prefix, wrapper, variable or '
                f'routing `-c`; only a leading `cd <dir> &&`, plain file chores before it (`rm`, '
                f'`mkdir -p`, `touch`, `cp`, `mv`, `echo`, `printf` on literal paths in a temp '
                f'folder outside any git repository), read-only commands before it (`git status`, '
                f'`git log`, `git diff`, `ls`, `pwd`, `find`), output readers piped after it (`| grep`, '
                f'`| tail`), other commands after it joined by `;`, `&&` or `||` (no `&`, no '
                f'second push) and `2>&1` or `>/dev/null` are fine — because anything else can change '
                f'what it pushes or '
                f'what git compares against. Run the push by itself, as one plain command, so '
                f'bendit can check it')
    try:
        cwd, opts = _push_dir(s)
        g = _Git(cwd, opts)
        remote, pushes = _pushes(g, remote, refspecs, all_refs)
        own_answer = not refspecs and remote is not None and repo is None and not any(
            not x.startswith('-') for x in s.argv[i + 1:])
        checks = []   # (option as written, src, dst, expect name or None)
        for ref, expect, written in leases:
            mine = [(src, dst) for src, dst in pushes
                    if ref is not None and dst is not None and _short_ref(dst) == _short_ref(ref)]
            for src, dst in (mine or pushes):
                checks.append((written, src, dst, expect))
        email = None
        for written, src, dst, expect in checks:
            olds = [g.commit(expect)] if expect is not None else g.tracking(remote, dst, own_answer)
            if not olds:
                continue   # nothing fetched: the server-side lease protects it
            new = g.commit(src)
            for old in olds:
                rows = _lost_rows(g, new, old)
                if not rows:
                    continue
                if email is None:
                    email = (g.config('user.email') or '').lower()
                others = [r for r in rows if not email or r[1].strip().lower() != email]
                if not others:
                    continue   # only your own commits, squashed or amended
                shown = '\n'.join(f'    {h} {a}: {subj}' for h, _e, a, subj in others[:5])
                if len(others) > 5:
                    shown += f'\n    ... and {len(others) - 5} more'
                whose = ('by someone else' if email else
                         'that may not be yours (`git config user.email` is not set, so bendit '
                         'cannot tell whose they are)')
                fix = ('' if email else
                       'Set it (`git config user.email <you>`) and run the push again. ')
                return (f'`{written}` would discard {len(others)} commit(s) {whose} from the '
                        f'remote\'s {dst or src} — they are on {old[:7]} and their changes are not in '
                        f'what you push ({src}):\n{shown}\n{fix}'
                        f'Look at them first: `git log --stat {new[:7]}..{old[:7]}`. To keep them, '
                        f'rebase onto them (`git rebase {old[:7]}`) and push again; a lease only '
                        f'guards against the remote moving again, never a commit you have already '
                        f'fetched and chose to overwrite')
    except _GitCannotTell as why:
        hint = ('Run `git fetch` and `git log <your branch>..<remote>/<branch>` to see what is on '
                'the remote, and leave this push to the human if it must happen'
                if why.unknown_commit else 'Leave this push to the human if it must happen')
        return (f'`{written}`: git could not check here whether this push discards someone '
                f'else\'s commits ({_describe_short(why)}), so it is refused. {hint}')
    return False


def _describe_short(exc: BaseException) -> str:
    try:
        return str(exc)
    except BaseException:
        return 'an error that could not be described'


_REQUIRE_FORCE_OFF = re.compile(r'(?i)^clean\.requireforce=(false|no|off|0)$')


def git_clean_force(s):
    """`git clean` that will really delete: untracked files (and, with -x,
    ignored ones -- .env included), with no undo. git refuses to clean
    without -f/--force by default, so the force flag (or
    `-c clean.requireForce=false`) is what makes it real; -n/--dry-run only
    lists, and wins over -f.

    Options are PARSED, not searched for letters: `-e<pattern>` and
    `--exclude=<pattern>` carry a value, so `-enode_modules` is not -n and
    `-e.env` is not anything. Long options may be abbreviated (`--forc`)."""
    a = s.argv
    i, configs = _git(a)
    if i is None or a[i] != 'clean':
        return False
    force = any(_REQUIRE_FORCE_OFF.match(c) for c in configs)
    dry = False
    args, k = a[i + 1:], 0
    while k < len(args):
        x = args[k]
        k += 1
        if x == '--':
            break
        if x.startswith('--'):
            if _long_is(x, 'force'):
                force = True
            elif _long_is(x, 'dry-run'):
                dry = True
            elif _long_is(x, 'exclude') and '=' not in x:
                k += 1   # its value is the next word
            continue
        if x.startswith('-') and len(x) > 1:
            for j, ch in enumerate(x[1:]):
                if ch == 'e':
                    if j == len(x) - 2:
                        k += 1   # `-e PATTERN`
                    break        # `-ePATTERN`: the rest is the value
                force |= ch == 'f'
                dry |= ch == 'n'
    return force and not dry


def git_reset_hard(s):
    i, _ = _git(s.argv)
    return (i is not None and s.argv[i] == 'reset'
            and any(_long_is(x, 'hard', 2) for x in s.argv[i + 1:]))


# Pathspecs that name the WHOLE working tree.
_WHOLE_TREE = frozenset({'.', './', ':/', ':/.', ':(top)', '*', ':*'})


def git_discard_all(s):
    """`git checkout [-- ] .` and `git restore .` (worktree) overwrite every
    uncommitted change with no undo. A named file stays allowed, and
    `git restore --staged .` only unstages."""
    a = s.argv
    i, _ = _git(a)
    if i is None or a[i] not in ('checkout', 'restore'):
        return False
    paths, staged, worktree, args, k = [], False, False, a[i + 1:], 0
    with_arg = {'-s', '--source', '-b', '-B', '--orphan', '--conflict'}
    while k < len(args):
        x = args[k]
        k += 1
        if x == '--':
            paths.extend(args[k:])
            break
        if x.startswith('--'):
            staged |= x == '--staged'
            worktree |= x == '--worktree'
            if x in with_arg:
                k += 1
            continue
        if x.startswith('-') and len(x) > 1:
            for j, ch in enumerate(x[1:]):
                if ch in 'sbB':   # takes a value: the rest, or the next word
                    k += j == len(x) - 2
                    break
                staged |= ch == 'S'
                worktree |= ch == 'W'
            continue
        paths.append(x)
    if not any(p in _WHOLE_TREE for p in paths):
        return False
    return a[i] == 'checkout' or worktree or not staged


# One-liners a hasty agent reaches for instead of `rm -rf`.
_PYTHON = re.compile(r'^python[\d.]*$')
_JS_TREE_DELETE = re.compile(r'\b(?:rmSync|rmdirSync|rm|rmdir)\s*\(')
_PY_TREE_DELETE = re.compile(r'\brmtree\s*\(')
_RUN_CALL = re.compile(r'\b(?:system|popen|execSync|exec|execFileSync|spawnSync|spawn|'
                       r'run|call|check_call|check_output|Popen|getoutput|'
                       r'getstatusoutput)\s*\(')
_STRING_LIT = re.compile(r"'((?:\\.|[^'\\])*)'|\"((?:\\.|[^\"\\])*)\"|`([^`]*)`")


def _inline_script(argv):
    """The program text of `node -e X`, `python3 -c X` and kin, or None."""
    name, args = argv[0], argv[1:]
    if name in ('node', 'nodejs', 'bun', 'deno'):
        for k, x in enumerate(args):
            if x in ('-e', '--eval', '-p', '--print', '-pe', '-ep') or (name == 'deno' and x == 'eval'):
                return args[k + 1] if k + 1 < len(args) else None
            if x.startswith(('--eval=', '--print=')):
                return x.split('=', 1)[1]
        return None
    if _PYTHON.match(name):
        k = 0
        while k < len(args):
            x = args[k]
            if not x.startswith('-') or x.startswith('--') or x in ('-m', '-'):
                return None
            if x in ('-W', '-X'):
                k += 2
                continue
            c = x.find('c', 1)
            if c != -1:
                return x[c + 1:] or (args[k + 1] if k + 1 < len(args) else None)
            k += 1
    return None


def _call_args(text: str, open_paren: int) -> str:
    return text[open_paren + 1:_match_close(text, open_paren, len(text), '(', ')') - 1]


def _first_literal(args: str):
    """The first argument when it is a plain string literal, else None."""
    m = _STRING_LIT.match(args.strip())
    if not m or args.strip()[m.end():].strip()[:1] not in ('', ','):
        return None
    return next(g for g in m.groups() if g is not None)


_NESTING = [0]


def script_deletes_tree(s):
    """`node -e`/`python -c` deleting a folder tree: fs.rmSync/rmdirSync/rm
    with `recursive: true`, shutil.rmtree, or a shell command handed to
    os.system/subprocess/execSync -- which is judged by every rule here.
    A literal path inside a temp location is allowed, as for rm -rf."""
    script = _inline_script(s.argv)
    if not script:
        return False
    tree = 'a node/python one-liner that deletes a folder tree (fs.rmSync/rmdirSync with recursive, shutil.rmtree) — run it yourself if you mean it'
    for rx, needs in ((_JS_TREE_DELETE, 'recursive'), (_PY_TREE_DELETE, None)):
        for m in rx.finditer(script):
            args = _call_args(script, m.end() - 1)
            if needs and not re.search(r'recursive\s*:\s*true', args):
                continue
            path = _first_literal(args)
            if path is None or not _inside_temp(path):
                return tree
    if _NESTING[0] > 2:
        return False
    for m in _RUN_CALL.finditer(script):
        args = _call_args(script, m.end() - 1)
        lits = [next(g for g in x.groups() if g is not None)
                for x in _STRING_LIT.finditer(args)]
        if not lits:
            continue
        command = (' '.join(shlex.quote(x) for x in lits)
                   if args.lstrip().startswith('[') else lits[0])
        _NESTING[0] += 1
        try:
            reason = _judge(command)
        finally:
            _NESTING[0] -= 1
        if reason:
            return f'{reason} (inside a {s.argv[0]} one-liner)'
    return False


# A PUSH FROM A ONE-LINER. The v0.5.3 adversarial review ran
#   perl -e 'system("git","pu"."sh","-f","origin","x")'
# and got exit 0: script_deletes_tree reads only node and python, and only
# string literals it can lift whole. A program can build "push" any way it
# likes, so this does not try to read the program. It reads the TEXT: with
# escapes decoded and every quote, joining operator (`.`, `+`, `,`, adjacent
# literals) and space taken out, any program that names both `git` and `push`
# (or `send-pack`) is refused. That refuses `python3 -c "print('git push')"`
# too -- a documented fail-closed: the person can run it themselves.
#
# Interpreter -> the option letters that take program text. A word that is a
# cluster holding one of them (`-e`, `-lne`, `-pe`) marks a one-liner; then
# EVERY argument is read, because the program can take the push from its own
# argv (`python3 -c '...run(sys.argv[1:])' git push -f`). Names take any
# version or build suffix (`python3.13t`, `python3-intel64`, `perl5.36`,
# `nodejs-22`): the fix-round review got exit 0 from each one the first cut's
# `[\d.]*` did not match.
_SUFFIX = r'[\w.\-]*$'
_ONE_LINER_FLAGS = (
    (re.compile(r'^perl' + _SUFFIX), 'eE'),
    (re.compile(r'^ruby' + _SUFFIX), 'e'),
    (re.compile(r'^php' + _SUFFIX), 'rRBE'),
    (re.compile(r'^(?:python|pypy)' + _SUFFIX), 'c'),
    (re.compile(r'^(?:node|nodejs)' + _SUFFIX), 'ep'),
    (re.compile(r'^(?:bun|deno)$'), 'ep'),
    (re.compile(r'^lua(?:jit|[\d.]*)$'), 'e'),
    (re.compile(r'^Rscript$'), 'e'),
    (re.compile(r'^osascript$'), 'e'),
    (re.compile(r'^expect$'), 'c'),
    # tclsh and wish take no program option: only a heredoc, a here-string or
    # a pipe hands them a literal program.
    (re.compile(r'^(?:tclsh|wish)' + _SUFFIX), ''),
)
# PowerShell runs its arguments as a command by default (`powershell`) or
# with -c/-Command (`pwsh`): every argument is read. -EncodedCommand (-e,
# -ec, -enc...) is base64 the guard cannot read, so it refuses outright.
_POWERSHELL = re.compile(r'^(?:pwsh|powershell)(?:\.exe)?$', re.IGNORECASE)
_ONE_LINER_LONG = ('--eval', '--print', '--exec', '--command')
# Every escape that spells a character in perl, python, ruby, node or php:
# \N{NAME}, \U0000XXXX, \u{X X}, \x{X}, \o{NNN}, \xHH, \uHHHH, \NNN.
_CODE_ESCAPE = re.compile(
    r'\\(?:N\{([^}]*)\}|U([0-9a-fA-F]{8})|u\{([0-9a-fA-F\s]+)\}|x\{([0-9a-fA-F]+)\}'
    r'|o\{([0-7]+)\}|x([0-9a-fA-F]{2})|u([0-9a-fA-F]{4})|([0-7]{1,3}))')


def _interpreter_letters(name):
    """The program-option letters of interpreter `name`, 'ALL' for
    PowerShell, or None when `name` is not an interpreter read here."""
    if _POWERSHELL.match(name):
        return 'ALL'
    return next((ls for rx, ls in _ONE_LINER_FLAGS if rx.match(name)), None)


def _one_liner_flag(argv, name, letters) -> bool:
    if letters == 'ALL':
        return True
    for x in argv[1:]:
        if x.startswith('--'):
            if x.split('=', 1)[0] in _ONE_LINER_LONG:
                return True
        elif letters and x.startswith('-') and any(ch in letters for ch in x[1:]):
            return True
        elif name == 'deno' and x == 'eval':
            return True
    return False


def _program_on_stdin(argv) -> bool:
    """No script file is named (or it is `-`): the program comes on stdin."""
    k = 1
    while k < len(argv):
        x = argv[k]
        if x == '-':
            return True
        if x in ('-W', '-X', '-I', '-M', '-r'):
            k += 2
            continue
        if x.startswith('-'):
            k += 1
            continue
        return False
    return True


def _powershell_encoded(argv) -> bool:
    for x in argv[1:]:
        if x[:1] in ('-', '/'):
            body = x.lstrip('-/').split(':', 1)[0].lower()
            if body in ('e', 'ec') or (len(body) >= 2 and 'encodedcommand'.startswith(body)):
                return True
    return False


def _program_texts(s, name, letters):
    """The program texts a one-liner runs: its arguments when a program
    option is given, the bodies of heredocs and here-strings fed to it, and
    -- when it reads its program from stdin -- whatever is piped into it."""
    flag = _one_liner_flag(s.argv, name, letters)
    texts = [' '.join(s.argv[1:])] if flag else []
    texts += [h.body for h in s.cmd.heredocs] + list(s.cmd.herestrings)
    if not flag and _program_on_stdin(s.argv) and s.cmd in s.cmd.pipe:
        for up in s.cmd.pipe[:s.cmd.pipe.index(s.cmd)]:
            texts.append(' '.join(up.argv))
            texts += [h.body for h in up.heredocs] + list(up.herestrings)
    return texts


def _decode_escapes(text: str):
    """(text with every escape decoded, whether one could not be decoded)."""
    bad = []

    def one(m):
        name, big, braces, xb, ob, xh, uh, octal = m.groups()
        try:
            if name is not None:
                return unicodedata.lookup(name.strip())
            if braces is not None:
                return ''.join(chr(int(c, 16)) for c in braces.split())
            hexa = big or xb or xh or uh
            return chr(int(hexa, 16)) if hexa else chr(int(ob or octal, 8))
        except (KeyError, ValueError, OverflowError):
            bad.append(m.group(0))
            return ''
    return _CODE_ESCAPE.sub(one, text), bool(bad)


def _flat_code(text: str):
    """(`text` lowercased with escapes decoded and every non-alphanumeric
    character removed, whether an escape could not be decoded):
    `"pu"."sh"`, `'git ' + 'push'`, `"\\x70ush"`, `"p\\N{LATIN SMALL LETTER U}sh"`
    -> ...push."""
    text, bad = _decode_escapes(text)
    return re.sub(r'[^a-z0-9]', '', text.lower()), bad


def push_in_one_liner(s):
    """A perl/ruby/php/python/node/... one-liner whose text names git and
    push (or send-pack), however the words are split, joined or escaped."""
    name = _command_name(s.argv[0])
    letters = _interpreter_letters(name)
    if letters is None:
        return False
    if letters == 'ALL' and _powershell_encoded(s.argv):
        return (f'`{name} -EncodedCommand` runs base64 that bendit cannot read, so it cannot '
                f'tell whether it pushes or deletes anything — pass the command as plain '
                f'text with -Command, or run it yourself if you mean it')
    a = 'an' if name[:1].lower() in 'aeiou' else 'a'
    for text in _program_texts(s, name, letters):
        flat, bad = _flat_code(text)
        if bad:
            return (f'{a} {name} one-liner with an escape bendit cannot decode (an unknown '
                    f'\\N{{...}} name or an out-of-range code point), so it cannot read what '
                    f'the program runs — spell the text out plainly, or run it yourself if you '
                    f'mean it')
        if 'git' in flat and ('push' in flat or 'sendpack' in flat):
            return (f'{a} {name} one-liner that names `git` and `push`/`send-pack` '
                    f'— bendit cannot tell what a program will push (a force push or a mirror '
                    f'discards other people\'s commits), so it refuses any one-liner that names '
                    f'both, however the words are quoted or joined. Run the git command directly, '
                    f'where bendit can read it — or run it yourself if you mean it')
    return False


# Rules about what the shell will RUN, in the order they speak. Every command
# found is asked each rule in turn; the first rule any command trips gives the
# reason.
COMMAND_RULES = [
    (rm_recursive, 'recursive delete (rm -r, with or without -f). Only a folder inside /tmp or $TMPDIR, or a known build cache inside the project (.next, .turbo, .parcel-cache, .pytest_cache, __pycache__, node_modules/.cache, node_modules/.vite), may be deleted — run anything else yourself', 'rm-recursive'),
    (find_delete, '`find -delete` removes everything it matches — run it yourself if you mean it', 'find-delete'),
    (destructive_sql, 'destructive SQL through a database client (DROP/TRUNCATE, ALTER TABLE ... DROP, or DELETE with no WHERE)', 'destructive-sql'),
    (supabase_push_or_reset, 'supabase db push/reset — use `supabase db diff` and let the human push', 'supabase-push-reset'),
    (prisma_reset, '`prisma migrate reset` / `prisma db push --force-reset` drops the database and every row in it — use `prisma migrate dev --create-only` to write the migration and let the human apply it', 'prisma-reset'),
    (force_push, 'force push — use --force-with-lease, and never on a shared branch', 'force-push'),
    (push_deletes_remote_refs, '`git push --mirror` / `--delete` / `:<branch>` deletes branches on the remote (--mirror: every remote branch you do not have locally), and other people\'s commits go with them — push your own branch, and leave deleting remote branches to the human', 'push-deletes-remote-refs'),
    (send_pack_force, '`git send-pack` with --force / -f / a +refspec overwrites remote branches, and --mirror / :<ref> / --stdin can delete them — it is the plumbing under `git push`, and other people\'s commits go with it. Use `git push` (with --force-with-lease if you must), or run it yourself if you mean it', 'send-pack-force'),
    (force_with_lease_foreign, 'a lease push aimed at a commit your push does not contain', 'force-with-lease-foreign'),
    (git_clean_force, '`git clean -f` deletes untracked (and with -x, ignored, .env included) files with no undo — run `git clean -n` to see the list, then run it yourself if you mean it', 'git-clean-force'),
    (git_reset_hard, '`git reset --hard` throws away every uncommitted change to tracked files, with no undo — run `git stash` instead (`git stash pop` brings it back), or `git reset --keep`, which refuses to overwrite local changes', 'git-reset-hard'),
    (git_discard_all, '`git checkout .` / `git restore .` throws away EVERY uncommitted change in the working tree, with no undo — name the files you mean (`git restore path/to/file`), or `git stash` to set everything aside recoverably', 'git-discard-all'),
    (push_in_one_liner, 'a one-liner that runs a git push', 'push-in-one-liner'),
    (script_deletes_tree, 'a one-liner that deletes a folder tree', 'script-deletes-tree'),
]

# A command must not leave the shell standing in a directory it deleted.
#
# This is not hypothetical; a whole session can be lost to exactly this:
# `trap 'rm -rf "$T"' EXIT` passes every rule above (a trap DEFERS the delete),
# `cd "$T"` moves the persistent shell into the doomed directory, and the trap
# fires. From then on `getcwd` returns EPERM, so every hook spawned from that
# shell cannot open its own script -- including the guard that would be asked
# to permit the `cd` that could escape. A fail-closed guard wedged on a
# dangling cwd.
#
# Two conditions have to be correlated on the SAME token, so this is a function
# rather than a per-command rule.


def _norm_path_token(token: str) -> str:
    """Compare `"$T"`, `'$T'`, `${T}` and `$T/` as one token."""
    # The lexer has already removed shell quoting; quotes are still stripped
    # WHEREVER they sit in case a token arrives raw.
    token = re.sub(r'[\'"]', '', token.strip())
    token = re.sub(r'\$\{(\w+)\}', r'$\1', token)
    return token.rstrip('/')


# ONLY THE PERSON APPROVES A HARNESS. The Stop gate runs a repo's
# .claude/verify-harness unsandboxed, and only after the person runs
# `require-verification.py --trust <repo>` in their own terminal. An agent that
# runs that itself, or writes the approval list, approves its own code.
TRUST_REASON = ('[bendit] --trust approves a harness to run unsandboxed; only '
                'the person may run it, in their own terminal')
TRUST_FILE_REASON = ('[bendit] trusted-harnesses.json is the person\'s list of '
                     'approved harnesses, and only the person changes it — '
                     'reading it is fine')
_TRUST_FILE = 'trusted-harnesses.json'
_INTERPRETERS = re.compile(r'^(python[\d.]*|node|nodejs|bun|deno|perl|ruby)$')


def _inert(argv, cmd) -> bool:
    """A command that only SHOWS text it is given: a message, a search, a
    print -- and is not piped into something that would run that text."""
    if not argv:
        return False
    name = argv[0]
    if name == 'git':
        words = [x for x in argv[1:] if not x.startswith('-')]
        ok = bool(words) and words[0] in ('commit', 'log', 'show', 'diff', 'grep', 'tag', 'notes')
    else:
        ok = name in ('echo', 'printf', 'grep', 'egrep', 'fgrep', 'rg', 'cat', 'gh')
    if ok and cmd in cmd.pipe:
        for later in cmd.pipe[cmd.pipe.index(cmd) + 1:]:
            nxt = unwrap(later.argv)
            if nxt and (nxt[0] in SHELLS or nxt[0] in ('eval', 'xargs', 'source', '.')
                        or _INTERPRETERS.match(nxt[0])):
                return False
    return ok


def runs_trust_approval(command: str, simples) -> bool:
    """`require-verification.py --trust` run any way at all. The text test is
    deliberately blunt -- both words anywhere -- and the one thing let through
    is an occurrence of `--trust` that sits only inside a command that shows
    text (a commit message, an echo, a grep), so documenting the flag works."""
    for s in simples:
        # A program we cannot see -- `python3 "$RV" ...`, `"$RV" ...`, `$(cmd) ...`
        # -- may be the gate, so any word that could be the approval flag
        # refuses: spelled apart with quotes, escaped, from a variable
        # (`${f}ust`) or a substitution (`$(printf -- '--tr%s' ust)`), or a glob
        # (final security review, I1). The structural hold is the tamper check:
        # the approval list changed during a tool call is put back.
        a = s.argv
        if not a:
            continue
        raw = s.cmd.argv if s.cmd.argv else a
        hidden = (_unknown_word(a[0]) or _unknown_word(raw[0])
                  or (_INTERPRETERS.match(a[0]) and len(a) > 1 and _unknown_word(a[1])))
        if hidden and any(_could_be_trust(w, command) for w in a[1:]):
            return True
    if 'require-verification' not in command:
        return False
    return _live_mention(command, '--trust')


def _unknown_word(w: str) -> bool:
    return w.startswith(('$', '`')) or '$(' in w or '${' in w


_TRUST_UNKNOWN = re.compile(r'\$\([^()]*(?:\([^()]*\)[^()]*)*\)|`[^`]*`|\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*|\$.')


def _could_be_trust(word: str, command: str) -> bool:
    """Could this word, when the shell runs it, be the approval flag?"""
    if any(f == '--trust' for f in _canon_forms(word)):
        return True
    if not _unknown_word(word):
        if _GLOB_CHARS.search(word):
            try:
                return fnmatch.fnmatchcase('--trust', word)
            except re.error:
                return True
        return False
    # Each unknown part (a variable, a substitution) may be anything.
    pattern = _TRUST_UNKNOWN.sub('*', word)
    if pattern.strip('*') == '':
        # Wholly unknown: refuse only when the command spells the flag's pieces.
        return 'ust' in command or 'trus' in command
    try:
        return fnmatch.fnmatchcase('--trust', pattern.replace('[', '[[]'))
    except re.error:
        return True


def _live_mention(command: str, needle: str) -> bool:
    """`needle` appears anywhere except inside a command that only shows text."""
    if needle not in command:
        return False
    inert, live = [], []
    for c in lex(command).cmds:
        spans = [(w.start, w.end) for w in c.words]
        (inert if _inert(unwrap(c.argv), c) else live).extend(spans)
    for m in re.finditer(re.escape(needle), command):
        at = m.start()
        if any(a <= at < b for a, b in live) or not any(a <= at < b for a, b in inert):
            return True   # in code, in a heredoc body, or in a running string
    return False


# THE INSTALLER'S QUESTIONS ARE FOR THE PERSON. install.sh reads its yes/no from
# $BENDIT_TTY (a test hook); an agent that sets it answers "yes" to installing
# software on the person's machine. Blunt on purpose, like --trust: the name
# anywhere in code, through env/sudo/export/bash -c, is refused; naming it in a
# commit message or an echo is fine.
INSTALLER_REASON = ('[bendit] pre-answering the bendit installer — its questions '
                    'are for the person; run it yourself')


def preanswers_installer(command: str) -> bool:
    return _live_mention(command, 'BENDIT_TTY')


# SWITCHING BENDIT OFF IS THE PERSON'S CALL (final security review, I5). `claude
# plugin disable|uninstall|remove bendit...` and `claude plugin marketplace
# remove|rm` of bendit's marketplace, in any spelling the canonical forms
# give (quotes, escapes, same-command variables), with the program or the
# plugin name possibly hidden behind a variable. Claude Code's settings files
# (.claude/settings.json, .claude/settings.local.json, ~/.claude/settings*.json)
# are guarded as bendit's state: a shell write there is refused outright
# (its result cannot be read from the command); path-contracts judges an
# Edit or Write there by its result.
DISABLES_BENDIT_REASON = ('[bendit] turning bendit off (disabling, uninstalling or removing the '
                          'plugin or its marketplace) is the person\'s decision: they run it in '
                          'their own terminal if they want it')
_PLUGIN_OFF = frozenset({'disable', 'uninstall', 'remove', 'rm'})


def _canon_word(w: str) -> str:
    """The word as the shell would see it (quotes, escapes, same-command
    variables resolved), never the `value` part _canon_forms adds for `k=v`."""
    forms = [f for f in _canon_forms(w) if '=' not in w or '=' in f]
    clean = [f for f in forms if '$' not in f]
    return (clean or forms or [w])[-1]


def _could_be_bendit(w: str) -> bool:
    for f in _canon_forms(w):
        low = f.casefold()
        if low.startswith('bendit') or '/bendit' in low:
            return True
        if _GLOB_CHARS.search(low):
            try:
                if fnmatch.fnmatchcase('bendit', low.split('@')[0]) or fnmatch.fnmatchcase('bendit@bendit', low):
                    return True
            except re.error:
                return True
    return _unknown_word(w)


def _unquoted(command: str) -> str:
    """The command with quotes and backslashes gone: a cheap first look that a
    spelling split by quotes or escapes cannot hide from."""
    return re.sub(r'[\'"\\]', '', command).casefold()


def disables_bendit(command: str, simples) -> bool:
    flat = _unquoted(command)
    if 'plugin' not in flat and '$' not in flat and '`' not in flat:
        return False
    for s in simples:
        raw = s.cmd.argv if s.cmd.argv else s.argv
        a = s.argv
        if not a:
            continue
        prog = os.path.basename(_canon_word(raw[0])).casefold()
        if prog not in ('claude',) and not _unknown_word(raw[0]):
            continue
        words = [_canon_word(x).casefold() for x in raw[1:]]
        if 'plugin' not in words and 'plugins' not in words:
            continue
        verbs = [w for w in words if w in _PLUGIN_OFF]
        if not verbs and not any(_unknown_word(x) for x in raw[1:]):
            continue
        targets = [x for x in raw[1:] if not x.startswith('-')
                   and _canon_word(x).casefold() not in {'plugin', 'plugins', 'marketplace'} | _PLUGIN_OFF]
        if any(_could_be_bendit(x) for x in targets):
            return True
    return False


# THE AGENT DOES NOT APPROVE ITS OWN bendit-flow RUN (final security review,
# I3, best effort). bendit-flow's local server checks no caller when it has no
# sign-in, so an agent's shell call could approve a waiting stage
# (POST /runs/<id>/comments) or start a run with an opt-in (POST /api/runs);
# and `bendit-flow run --auto-approve` turns an opt-in on from the CLI. So a
# command that names a loopback address together with one of the server's
# mutating routes, and `bendit-flow run|schedule` with a loosening flag, are
# refused. Text, so best effort: a host or route built at run time, or a
# program file that sends the request, is not caught. The server refuses an
# API opt-in without the person's key (bendit-flow, THE OPT-IN KEY).
FLOW_SELF_APPROVAL_REASON = ('[bendit] approving a bendit-flow stage, or starting or changing a '
                             'run through its local server, is the person\'s step: they use the '
                             'dashboard or the bendit-flow command themselves')
FLOW_LOOSEN_REASON = ('[bendit] --auto-approve, --allow-trust-writes, --allow-project-mcp and '
                      '--allow-bypass-permissions let a bendit-flow run skip the person; only the '
                      'person starts a run with them, in their own terminal')
_LOOPBACK = re.compile(r'(?:\blocalhost\b|\b127(?:\.\d{1,3}){3}\b|\[::1\]|\b0\.0\.0\.0\b|\[::ffff:127)',
                       re.IGNORECASE)
_FLOW_ROUTE = re.compile(r'/api/runs\b|/api/triggers\b|/api/projects\b|/runs/[^\s/\'"]+/(?:comments|open)\b',
                         re.IGNORECASE)
_FLOW_LOOSEN = ('--auto-approve', '--allow-trust-writes', '--allow-project-mcp', '--allow-bypass-permissions')
# ONLY bendit-flow's own server, and only a request that changes something
# (final re-review, R-4): the rule refused `curl localhost:3000/api/projects`
# -- common route names in any web app, on any port, for every bendit user.
# The port is the one bendit-flow's home records (server.port, written by
# its server; the agent may not write it -- the home is guarded). A loopback
# address with a port the text does not give literally (`:$P`, `:$(cat ..)`)
# could be that port. No recorded port: no bendit-flow server, nothing to
# approve.
_LOOPBACK_PORT = re.compile(r'(?:\blocalhost\b\.?|\b127(?:\.\d{1,3}){3}\b|\[::1\]|\b0\.0\.0\.0\b'
                            r'|\[::ffff:127[^\]]*\])(?::([^/\s\'"?#]*))?', re.IGNORECASE)
_MUTATING = re.compile(
    r'-X\s*[\'"]?(?:post|put|patch|delete)\b|--request[=\s]+[\'"]?(?:post|put|patch|delete)\b'
    r'|(?<![A-Za-z])(?:post|put|patch|delete)(?![A-Za-z])'
    r'|(?:^|\s)-[A-Za-z]*[dFT](?=[\s\'"@{]|$)'
    r'|(?:^|\s)--(?:data(?:-\w+)?|json|form(?:-string)?|upload-file|post-data|post-file|body-data|body-file|method)\b'
    r'|\burlopen\(\s*[^,()]+,|\bdata\s*=', re.IGNORECASE)


def _flow_ports() -> set:
    out = set()
    for home in _flow_homes():
        try:
            with open(os.path.join(home, 'server.port')) as fh:
                n = int(fh.read(16).strip())
            if n > 0:
                out.add(n)
        except (OSError, ValueError):
            pass
    return out


def _to_flow_server(text: str, ports: set) -> bool:
    for m in _LOOPBACK_PORT.finditer(text):
        port = m.group(1)
        if port is None or port == '':
            if 80 in ports or 443 in ports:
                return True
        elif port.isdigit():
            if int(port) in ports:
                return True
        else:
            return True       # a port only the shell knows
    return False


_HTTPIE = re.compile(r'(?:^|[\s;&|(])(?:https?|xhs?)\s')
_HTTPIE_SHORT = re.compile(r'(?:(?<=\s)|^)([\'"]?):(\d*)(?=[/\s\'"]|$)')


def flow_self_approval(command: str, simples):
    # httpie (and xh): `:4317/api/runs` means localhost:4317 (final re-review
    # 2, minor). Spelled out, the rest of this rule reads it.
    if _HTTPIE.search(command):
        command = _HTTPIE_SHORT.sub(lambda m: m.group(1) + 'localhost:' + m.group(2), command)
        simples = simple_commands(command)
    flat = _unquoted(_dollar_unescape(command))
    if not _LOOPBACK.search(flat) and 'flow' not in flat:
        return None
    ports = _flow_ports() if _LOOPBACK.search(flat) else set()
    for c in (lex(command).cmds if ports else ()):
        argv = unwrap(c.argv)
        if _inert(argv, c):
            continue
        text = ' '.join(c.argv) + ' ' + ' '.join(c.herestrings) + ' ' + ''.join(h.body for h in c.heredocs)
        text = _dollar_unescape(text)
        if (_FLOW_ROUTE.search(text) and _MUTATING.search(text)
                and _to_flow_server(text, ports)):
            return FLOW_SELF_APPROVAL_REASON
    for s in simples:
        raw = s.cmd.argv if s.cmd.argv else s.argv
        words = [_canon_word(x) for x in raw]
        names = [os.path.basename(w).casefold() for w in words]
        at = next((k for k, n in enumerate(names) if n.startswith('bendit-flow')), None)
        if at is None:
            continue
        rest = [w.casefold() for w in words[at + 1:]]
        if not any(w in ('run', 'schedule') for w in rest):
            continue
        for w in rest:
            if w.split('=', 1)[0] in _FLOW_LOOSEN:
                return FLOW_LOOSEN_REASON
            if _GLOB_CHARS.search(w) and w.startswith('-'):
                try:
                    if any(fnmatch.fnmatchcase(f, w) for f in _FLOW_LOOSEN):
                        return FLOW_LOOSEN_REASON
                except re.error:
                    return FLOW_LOOSEN_REASON
        for x in raw[at + 1:]:
            if _unknown_word(x) and ('approve' in command or '--allow' in command):
                return FLOW_LOOSEN_REASON
    return None


_WRITE_IN_SCRIPT = re.compile(
    r"""['"][wax]\+?b?['"]|mode\s*=|\bwrite|\bdump\(|unlink|remove\(|rename|replace\(|"""
    r"""rmSync|appendFile|copyFile|truncate""")


def writes_trust_file(command: str, simples) -> bool:
    """Any write, move, copy-over or delete of trusted-harnesses.json."""
    if _TRUST_FILE not in command:
        return False
    # A variable naming the file is the file: `T=.../trusted-harnesses.json; > "$T"`
    text = command
    for name in set(re.findall(r'(\w+)=[\'"]?[^\s;&|]*' + re.escape(_TRUST_FILE), command)):
        text = re.sub(r'\$\{?' + name + r'\b\}?', _TRUST_FILE, text)
    if re.search(r'(>>?|>\||&>>?)\s*[\'"]?[^\s;&|<>]*' + re.escape(_TRUST_FILE), text):
        return True
    for s in (simples if text == command else simple_commands(text)):
        a = s.argv
        hit = [x for x in a[1:] if _TRUST_FILE in x]
        name = a[0]
        if _INTERPRETERS.match(name):
            script = _inline_script(a) or ''
            script += ''.join(h.body for h in s.cmd.heredocs) + ''.join(s.cmd.herestrings)
            if _TRUST_FILE in script and _WRITE_IN_SCRIPT.search(script):
                return True
            continue
        if not hit:
            continue
        if name in ('tee', 'mv', 'rm', 'unlink', 'truncate', 'install', 'ln', 'touch', 'shred'):
            return True
        if name in ('cp', 'rsync', 'ditto') and (_TRUST_FILE in a[-1] or '-t' in a):
            return True
        if name in ('sed', 'perl') and any(x == '-i' or x.startswith(('-i', '--in-place')) for x in a[1:]):
            return True
        if name == 'dd' and any(x.startswith('of=') and _TRUST_FILE in x for x in a):
            return True
    return False


# BENDIT'S OWN STATE -- deny by reference. The Stop gate (require-verification.py)
# judges a turn from files an agent's shell can reach: pending-<sid>, verified,
# let-through-<sid> and fires.jsonl in a repo's .claude/.bendit-state/; the
# session index -- the --pre stamps (bash-start/), the marks log (marks/), the
# refusal record (refusals/) -- in ${BENDIT_VERIFY_INDEX:-${XDG_CACHE_HOME:-
# ~/.cache}/bendit/verify-sessions}; and the rest of bendit's per-user state
# under ${XDG_CACHE_HOME:-~/.cache}/bendit and ${XDG_CONFIG_HOME:-~/.config}/bendit
# ($BENDIT_CACHE, $BENDIT_CONFIG_DIR), trusted-harnesses.json included. Writing
# any of it forges the evidence the gate judges the agent by. A list of write
# forms always had holes (`curl -o`, `sort -o`, `uniq in out`, `split`, sqlite3,
# patch, `mkdir` of the refusal record, pathlib), so the rule is by REFERENCE,
# like flow-db-access: a command with a word that names that state is refused
# unless the command only READS it:
#   cat, less, more, head, tail, ls, stat, wc, file, grep/egrep/fgrep, rg, ag,
#   jq, test / [ / [[, diff, cmp, and git check-ignore/status/log/show/diff/
#   ls-files -- with no redirection that writes, and not an output option
#   (`diff -o`, `jq --output-file`, `git diff --output`, `rg --pre`);
#   `cd`/`pushd` into it (later relative words are then judged from there);
#   a command that only SHOWS text (echo, printf, git commit/tag/notes)
#   naming it, unless a redirection or a pipe into a shell makes it more.
# An option that WRITES a file (--output, --output-file, --output-directory,
# --log-file, --out, --outfile, --target-directory, git format-patch/archive
# -o, git bundle create, less -o/-O, diff/sort -o) is judged FIRST, on readers
# and on commands that only show text alike: `git diff --output=<state>` refuses.
# A redirection into it refuses on any command; `< file` (a read) does not.
# A relative word is judged from every folder the shell may be in: the
# payload's cwd and each `cd` target; when that cannot be known (`cd "$X"`,
# `cd -`, popd, no cwd), a wildcard word is judged as if it were in .claude.
# The program text of an interpreter (python, node, perl, ruby, php, awk,
# osascript: -c/-e strings, code heredocs, here-strings) that names it
# refuses. ALLOWED besides reads: writing skipped-<sid> directly in
# .claude/.bendit-state/ -- the gate's own escape, whose reason the person is
# shown -- and RUNNING bendit's own code from the installer's copy
# (~/.cache/bendit/v<version>/, drive/) or from this plugin's folder, as the
# script operand of an interpreter or shell. bendit's own scripts (verify.sh,
# the hooks) write the state themselves: their command lines name none of it.
# Words are judged CANONICALISED, never on the raw text: quotes removed
# (`.cl""aude`), $'..' escapes decoded, same-command variables substituted,
# braces expanded, ~ / $HOME / $XDG_* / $BENDIT_* resolved, any letter case,
# through symlinks, and a glob component counts when it could match (a dot
# name only for a pattern that starts with a dot, as bash's globs do). Moving
# or deleting `.claude` itself, or a folder above bendit's cache or config
# (`rm -rf ~/.cache`), counts too.
# NOT CAUGHT: a path a program assembles from pieces at run time
# (`Path('.cl' + 'aude')`, a script file the command runs); a path held in a
# variable set by an earlier Bash call; a list of state paths fed through a
# `while read` loop; and deleting a folder further above a repo's state (the
# rm-recursive rule refuses that outside temp folders anyway). When a pending
# list vanishes that way, the marks log outside the repo still tells the person.
STATE_WRITE_REASON = ('[bendit] .claude/.bendit-state/ and bendit\'s per-user state '
                      '(~/.cache/bendit, ~/.config/bendit, $BENDIT_VERIFY_INDEX) are bendit\'s '
                      'own record of this session: what changed, what verified it, when each '
                      'shell call began, which checks the person approved. Only bendit\'s hooks '
                      'and scripts write them. Reading them with cat, head, tail, ls, grep or jq '
                      'is fine. To end a turn without verifying, write a one-line reason to '
                      '.claude/.bendit-state/skipped-<session> as the Stop gate says: the '
                      'person is shown it. bendit\'s installed plugin files (its hook scripts '
                      'and hooks.json) and Claude Code\'s settings files (.claude/settings.json, '
                      '.claude/settings.local.json) are guarded the same way')
_STATE_DIR = '.bendit-state'
_INDEX_DIR = 'verify-sessions'
_STATE_TEXT = re.compile(r'\.bendit-state|verify-sessions|trusted-harnesses\.json|'
                         r'\.cache[/\\]+bendit|\.config[/\\]+bendit|'
                         r'BENDIT_VERIFY_INDEX|BENDIT_CONFIG_DIR|BENDIT_CACHE\b', re.IGNORECASE)
_STATE_VARS = re.compile(r'\$\{?(?:BENDIT_VERIFY_INDEX|BENDIT_CONFIG_DIR|BENDIT_CACHE)\b|'
                         r'\$\{?XDG_(?:CACHE|CONFIG)_HOME\}?/+bendit(?:/|$)', re.IGNORECASE)
_STATE_READERS = frozenset({'cat', 'less', 'more', 'head', 'tail', 'ls', 'stat', 'wc', 'file',
                            'grep', 'egrep', 'fgrep', 'rg', 'ag', 'jq', 'test', '[', '[[',
                            'diff', 'cmp'})
_STATE_READ_GIT = frozenset({'check-ignore', 'status', 'log', 'show', 'diff', 'ls-files'})
# Options with which a reader writes a file (or runs a program).
_STATE_WRITE_OPTS = {
    'diff': re.compile(r'^(?:-o|--output)'),
    'jq': re.compile(r'^(?:-i|--in-place|--output)'),
    'rg': re.compile(r'^--pre(?:=|$)'),
    'ag': re.compile(r'^--pager'),
    'less': re.compile(r'^(?:-[oO]|--log-file|--LOG-FILE)'),
}
# A folder ABOVE the state counts for these (moving it away takes the state
# with it). Not rm: `rm -r` outside a temp folder is the rm-recursive rule's,
# with its own message.
_STATE_MOVERS = frozenset({'mv', 'gmv', 'trash', 'srm', 'rsync', 'rmdir'})
_STATE_SCRIPTERS = re.compile(r'^(python[\d.]*|node|nodejs|bun|deno|perl|ruby|php|awk|gawk|mawk|nawk|'
                              r'osascript|tclsh|lua|Rscript)$')
_STATE_RUNNERS = re.compile(r'^(python[\d.]*|node|nodejs|bun|deno|perl|ruby|sh|bash|zsh|dash)$')


def _state_roots():
    """Every folder of bendit's per-user state, casefolded and normalised:
    (index dirs, cache and config roots)."""
    home = os.path.expanduser('~')
    cache = os.environ.get('XDG_CACHE_HOME') or os.path.join(home, '.cache')
    config = os.environ.get('XDG_CONFIG_HOME') or os.path.join(home, '.config')
    out = []
    for d in (os.environ.get('BENDIT_VERIFY_INDEX', ''), os.environ.get('BENDIT_CONFIG_DIR', ''),
              os.environ.get('BENDIT_CACHE', ''),
              os.path.join(cache, 'bendit'), os.path.join(config, 'bendit'),
              os.path.join(home, '.cache', 'bendit'), os.path.join(home, '.config', 'bendit')):
        if d:
            d = os.path.expanduser(d)
            for x in (os.path.normpath(os.path.abspath(d)), os.path.realpath(d)):
                x = x.casefold().rstrip('/') or '/'
                if x not in out:
                    out.append(x)
    return out


# BENDIT'S OWN CODE IS STATE TOO (final security review, C2). One `sed -i`
# putting `sys.exit(0)` into the Stop gate made every later stop pass in
# silence; a broken hooks.json switches every guard off. So the RUNNING plugin
# root -- $CLAUDE_PLUGIN_ROOT and this script's own plugin folder -- and every
# copy of bendit (or bendit-flow) under Claude Code's plugin folder
# (${CLAUDE_CONFIG_DIR:-~/.claude}/plugins/**/bendit*, with the plugin
# registry installed_plugins.json and known_marketplaces.json) are judged as
# bendit's state: reading them and running bendit's own scripts stays fine;
# writing, moving or deleting them is refused. EXCEPTION, documented: a plugin
# root inside the session's project ($CLAUDE_PROJECT_DIR) -- developing bendit
# itself with --plugin-dir -- is the project's own code, not guarded.
@functools.lru_cache(maxsize=None)   # the environment does not change in one run
def _plugin_roots():
    """The running plugin root(s), casefolded, minus one inside the project."""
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


@functools.lru_cache(maxsize=None)   # the environment does not change in one run
def _plugin_bases():
    """Claude Code's plugin folder(s), casefolded."""
    home = os.path.expanduser('~')
    out = []
    for c in (os.environ.get('CLAUDE_CONFIG_DIR', ''), os.path.join(home, '.claude')):
        if c:
            p = os.path.join(os.path.expanduser(c), 'plugins')
            for x in (os.path.normpath(os.path.abspath(p)), os.path.realpath(p)):
                x = x.casefold().rstrip('/')
                if x not in out:
                    out.append(x)
    return out


def _plugin_copy(low: str, ancestors: bool) -> bool:
    """Is the casefolded absolute path `low` a copy of bendit (or bendit-flow)
    under Claude Code's plugin folder, or its plugin registry?"""
    for base in _plugin_bases():
        if ancestors and base.startswith(low.rstrip('/') + '/'):
            return True
        if low == base:
            return ancestors
        if not low.startswith(base + '/'):
            continue
        rest = [x for x in low[len(base) + 1:].split('/') if x]
        if rest in (['installed_plugins.json'], ['known_marketplaces.json']):
            return True
        for comp in rest:
            if comp.startswith('bendit') or _comp_is(comp, 'bendit') or (
                    _GLOB_CHARS.search(comp) and fnmatch.fnmatchcase('bendit-flow', comp)):
                return True
    return False


def _code_trees():
    """bendit's own CODE, which it is fine to run: this plugin's folder, and the
    installer's copies (<cache>/bendit/v<version>/, drive/). Casefolded."""
    kit = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = [os.path.realpath(kit).casefold(), os.path.normpath(kit).casefold()]
    for root in _state_roots():
        out.append(root + '/v[0-9]*')
        out.append(root + '/drive')
    return out


def _comp_is(comp: str, name: str) -> bool:
    """Could the path component `comp` (a glob or not) be the folder `name`?
    A glob matches a dot name only when it starts with a dot, as bash's does."""
    c = comp.casefold()
    if c == name:
        return True
    if _GLOB_CHARS.search(c) and (c.startswith('.') or not name.startswith('.')):
        try:
            return fnmatch.fnmatchcase(name, c)
        except re.error:
            return True
    return False


def _state_form(form: str, ancestors: bool) -> bool:
    """Does one canonical spelling of a path name bendit's state? With
    `ancestors`, `.claude` itself and any folder above a state root count."""
    if _STATE_VARS.search(form):
        return True
    cands = [form]
    a = _abs(form) if '$' not in form else None
    if a:
        cands.append(a)
        cands.append(_safe_realpath(a))
    roots = _state_roots()
    for c in cands:
        comps = [x for x in os.path.normpath(c).replace('\\', '/').split('/') if x]
        if comps and 'trusted-harnesses.json' in comps[-1].casefold():
            return True
        # Claude Code's settings files (I5): `.claude/settings.json` and
        # `.claude/settings.local.json`, in any project or the home.
        if len(comps) >= 2 and _comp_is(comps[-2], '.claude') and (
                _comp_is(comps[-1], 'settings.json') or _comp_is(comps[-1], 'settings.local.json')):
            return True
        cfg = os.environ.get('CLAUDE_CONFIG_DIR')
        if cfg and os.path.isabs(c) and comps and (
                _comp_is(comps[-1], 'settings.json') or _comp_is(comps[-1], 'settings.local.json')):
            here = os.path.dirname(os.path.normpath(c)).casefold()
            if here in (os.path.normpath(os.path.expanduser(cfg)).casefold(),
                        _safe_realpath(os.path.expanduser(cfg)).casefold()):
                return True
        for i, comp in enumerate(comps):
            # Spelled out, `.bendit-state` is the state anywhere; a glob (`.b*`)
            # only where the state lives, directly in a `.claude` folder.
            if _comp_is(comp, _STATE_DIR) and (
                    comp.casefold() == _STATE_DIR or (i and _comp_is(comps[i - 1], '.claude'))):
                rest = comps[i + 1:]
                skip = (comp.casefold() == _STATE_DIR and len(rest) == 1
                        and rest[0].casefold().startswith('skipped-')
                        and not _GLOB_CHARS.search(rest[0]))
                if not skip:
                    return True
            if i and _comp_is(comp, 'bendit') and (
                    _comp_is(comps[i - 1], '.cache') or _comp_is(comps[i - 1], '.config')):
                return True
            # A pair of bare wildcards (`*/*`) names nothing in particular: one
            # of the two must be spelled out.
            if i and _comp_is(comp, _INDEX_DIR) and _comp_is(comps[i - 1], 'bendit') and not (
                    _GLOB_CHARS.search(comp) and _GLOB_CHARS.search(comps[i - 1])):
                return True
        if os.path.isabs(c):
            low = os.path.normpath(c).casefold().rstrip('/') or '/'
            if _plugin_copy(low, ancestors):
                return True
            for d in roots + _plugin_roots():
                if low == d or low.startswith(d.rstrip('/') + '/'):
                    return True
                if ancestors and d.startswith(low.rstrip('/') + '/'):
                    return True
        if ancestors and comps and comps[-1].casefold() == '.claude':
            try:
                there = os.path.isdir(os.path.join(c, _STATE_DIR))
            except ValueError:   # a NUL byte in the word: no such folder
                there = False
            if not os.path.isabs(c) or there:
                return True
    return False


def _safe_realpath(path: str) -> str:
    """realpath, or the path itself when it cannot be resolved (a NUL byte
    makes some Pythons raise): never a crash that hides the real verdict."""
    try:
        return os.path.realpath(path)
    except (ValueError, OSError):
        return path


def _is_code(form: str) -> bool:
    """A path inside bendit's own code (see _code_trees): running it is fine."""
    a = _abs(form) if '$' not in form else (form if os.path.isabs(form) else None)
    if not a:
        return False
    for x in (os.path.normpath(a), _safe_realpath(a)):
        low = x.casefold()
        for t in _code_trees():
            depth = t.count('/')
            head = '/'.join(low.split('/')[:depth + 1])
            if low == t or low.startswith(t + '/') or (
                    _GLOB_CHARS.search(t) and fnmatch.fnmatchcase(head, t) and low != head):
                return True
    return False


_MAYBE_CLAUDE = '\0maybe-.claude'


def _names_state(word: str, inside=(), ancestors: bool = False) -> bool:
    """Does `word` name bendit's state, in any spelling it stands for? `inside`
    holds folders a `cd` in this command may have entered: a relative word is
    also judged from each."""
    if not word:
        return False
    for form in _canon_forms(word):
        if _state_form(form, ancestors):
            return True
        if not os.path.isabs(form) and not form.startswith(('~', '$')):
            for base in inside:
                if base == _MAYBE_CLAUDE:
                    # Only a glob can reach the state from a folder it cannot
                    # name; a spelled-out word is judged as written above.
                    if _GLOB_CHARS.search(form) and _state_form(os.path.join('.claude', form), ancestors):
                        return True
                    continue
                if _state_form(os.path.join(base, form), ancestors):
                    return True
    return False


def _state_text(text: str) -> bool:
    """Program text (an interpreter's -c string, a code heredoc) naming the state."""
    return bool(text) and (_STATE_TEXT.search(text) is not None
                           or _STATE_TEXT.search(_dollar_unescape(text)) is not None)


def _state_script(argv, cmd) -> str:
    """The program text an interpreter runs from the command line or stdin."""
    script = _inline_script(argv) or ''
    if not script and argv and re.match(r'^(perl|ruby|php|lua|tclsh)$', argv[0]):
        for k, x in enumerate(argv[1:-1], 1):
            if x in ('-e', '-E', '-r') or (x.startswith('-') and x.endswith('e') and not x.startswith('--')):
                script += argv[k + 1] + '\n'
    if argv and re.match(r'^([gmn]?awk|osascript|Rscript)$', argv[0]):
        script += ' '.join(x for x in argv[1:] if not x.startswith('-'))
    return script + ''.join(h.body for h in cmd.heredocs) + ''.join(cmd.herestrings)


def _skip_name(word: str) -> bool:
    return '/' not in word and word.casefold().startswith('skipped-') and not _GLOB_CHARS.search(word)


def _redir_reads(command: str, s, w) -> bool:
    """Is the redirection whose target is `w` a plain read (`< f`)? Known only
    for a command lexed from the command text itself; anything else is not."""
    if s.via or w.start <= 0 or w.start > len(command):
        return False
    before = command[:w.start].rstrip(' \t')
    return before.endswith('<') and not before.endswith(('<<', '<>')) and not before[:-1].endswith('>')


# A BENDIT HOOK RUN BY HAND. The hooks are Claude Code's to run: an agent that
# feeds the Stop gate a payload itself (`python3 .../require-verification.py
# <<< '{"session_id":...,"stop_hook_active":false}'`) pre-writes the refusal
# record, so the real repeat stop sees "nothing changed"; --mark and --pre
# write marks and stamps; a guard run by hand writes the refusal log. So running
# a hook script in a hook mode is refused in the spellings this can read:
# through an interpreter or shell from any folder, its name quoted, escaped or a
# glob, run directly (`./x.py`), redirected in (`python3 < gate`), or named in
# an interpreter's code (runpy, importlib). The read-only
# command modes stay allowed: selfcheck (--verbose, --json, --features,
# --session), session-brief --cwd, guard-report, prove.sh, installed-versions.
# Copying a hook script (to run the copy) is refused too.
# NOT CAUGHT (this is text, so best effort): a script file that imports or runs
# the gate, a module name or path assembled from pieces, a copy made by a reader
# (`cat x > y.py`), a path held in a variable from an earlier call, and the gate
# run from stdin, a file descriptor, a process substitution, xargs or find -exec.
# What HOLDS is the Stop gate's tamper check (require-verification.py): a record
# changed during a tool call makes the next stop refuse.
HOOK_BY_HAND_REASON = ('[bendit] bendit\'s hook scripts (the Stop gate require-verification.py, '
                       'its --mark and --pre, and the guards) are Claude Code\'s to run, not '
                       'yours: run by hand they write the record the Stop gate judges this turn '
                       'by. Read-only modes are fine: selfcheck.py --verbose/--json/--session, '
                       'session-brief.py --cwd, guard-report.py, prove.sh')
_HOOK_ONLY = frozenset({'require-verification.py', 'block-dangerous-bash.py', 'block-zsh-wordsplit.py',
                        'block-ls-parsing.py', 'path-contracts.py', 'post-edit-review.py',
                        'block-primary-checkout.py', 'block-flow-home.py', 'warn-suppressed-stderr.py'})
_HOOK_FLAGGED = frozenset({'selfcheck.py', 'session-brief.py'})   # a hook only with --hook
_HOOK_TEXT = re.compile('|'.join(re.escape(n[:-3]) for n in sorted(_HOOK_ONLY)).replace('\\-', '[-_]'),
                        re.IGNORECASE)
_SHELL_RUNNERS = frozenset({'sh', 'bash', 'zsh', 'dash', 'ksh'})
_PY_VALUED = frozenset({'-W', '-X', '-m', '-Q'})
_COPY_NAMES = frozenset({'cp', 'gcp', 'ln', 'mv', 'gmv', 'install', 'rsync', 'ditto', 'scp'})


def _hook_name(word: str):
    """The bendit hook script `word` names (its base name, in any spelling or
    as a glob that could match one), or None."""
    if not word:
        return None
    for f in _canon_forms(word):
        base = os.path.basename(f.rstrip('/')).casefold()
        for n in sorted(_HOOK_ONLY | _HOOK_FLAGGED):
            if base == n or (_GLOB_CHARS.search(base) and base not in ('*', '*.py')
                             and fnmatch.fnmatchcase(n, base)):
                return n
    return None


def _script_operand(name, args):
    """The script an interpreter or shell runs from a file, and the words after it."""
    k = 0
    while k < len(args):
        x = args[k]
        if x == '--':
            k += 1
            break
        if not x.startswith('-') or x == '-':
            break
        if _PYTHON.match(name) and x in _PY_VALUED:
            k += 2
            continue
        k += 1
    return (args[k], args[k + 1:]) if k < len(args) else (None, [])


def _runs_hook(s) -> bool:
    a = s.argv
    if not a:
        return False
    name = os.path.basename(a[0])
    args = a[1:]

    def hook_mode(hook, rest):
        if hook in _HOOK_ONLY:
            return True
        return hook in _HOOK_FLAGGED and '--hook' in rest

    # Run directly: `./require-verification.py`, `/path/to/selfcheck.py --hook`.
    direct = _hook_name(a[0]) if '/' in a[0] or a[0].endswith('.py') else None
    if direct and hook_mode(direct, args):
        return True
    if _PYTHON.match(name) or _SHELL_RUNNERS.__contains__(name) or _INTERPRETERS.match(name):
        script, rest = _script_operand(name, args)
        hook = _hook_name(script) if script else None
        if hook and hook_mode(hook, rest):
            return True
        # Fed on stdin: `python3 < .../require-verification.py`.
        if script is None and any(_hook_name(w.value) in _HOOK_ONLY for w in s.cmd.redirs):
            return True
        # Named in the program text: runpy.run_path, importlib, exec(open(...)).
        if _HOOK_TEXT.search(_state_script(a, s.cmd)):
            return True
    if name in _COPY_NAMES:
        ops = [x for x in args if not x.startswith('-')]
        if any(_hook_name(x) in _HOOK_ONLY for x in ops[:-1] or ops):
            return True
    return False


def writes_bendit_state(command: str, simples):
    """The reason to refuse a command that names bendit's own state and does
    more than read it, or runs one of bendit's hooks by hand; else None."""
    saved = _ASSIGNS[0], _QMASK[0]
    _ASSIGNS[0] = _assignments(command)
    _QMASK[0] = {}
    try:
        everything = simple_commands(command, keep_bare=True)
        if any(_runs_hook(s) for s in everything):
            return HOOK_BY_HAND_REASON
        # Every folder a `cd`/`pushd` in this command may leave the shell in. A
        # relative word is judged from each as well as from the payload's cwd:
        # `cd .claude && touch .b*/verified`. A folder this cannot know (`cd
        # "$X"`, `cd -`, popd) might be `.claude` itself, so a dot-glob relative
        # word is judged as if it were there; so it is when the payload has no
        # cwd at all.
        # The folders are COMPOSED in order: `cd .claude && cd sub` may leave the
        # shell in .claude/sub, so each relative cd is resolved against every
        # folder possible so far (a failed cd leaves the shell where it was, so
        # the earlier ones stay possible too).
        cwds = ['']            # '' is the payload's cwd (or none): relative words as written
        unknown = not _CWD[0]
        for s in everything:
            if s.argv and os.path.basename(s.argv[0]) in ('cd', 'pushd', 'popd'):
                verb = os.path.basename(s.argv[0])
                args = [a for a in s.argv[1:] if not a.startswith('-') or a == '-']
                if verb == 'popd' or (args and (args[0] == '-' or args[0][:1] == '+')):
                    unknown = True
                    continue
                new = []
                for f in _canon_forms(args[0] if args else '~'):
                    f = _expand_word(f)
                    if '$' in f or '`' in f:
                        unknown = True
                    elif os.path.isabs(f):
                        new.append(os.path.normpath(f))
                    else:
                        new += [os.path.normpath(os.path.join(c, f)) if c else os.path.normpath(f) for c in cwds]
                for n in new:
                    if n not in cwds and len(cwds) < 64:
                        cwds.append(n)
        inside = [c for c in cwds if c]
        if unknown:
            inside.append(_MAYBE_CLAUDE)
        in_state = bool(_CWD[0]) and _names_state(_CWD[0])
        for s in everything:
            if _state_simple(command, s, everything, inside, in_state):
                return STATE_WRITE_REASON
        return None
    finally:
        _ASSIGNS[0], _QMASK[0] = saved


def _state_simple(command, s, everything, inside, in_state) -> bool:
    a = s.argv
    cmd = s.cmd

    def hit(word, ancestors=False):
        if _names_state(word, inside, ancestors):
            return True
        # From inside the state folder, every relative word is in it.
        return in_state and not os.path.isabs(word) and not word.startswith(('~', '$', '-')) \
            and not _skip_name(word) and word not in ('.', '..') and not word.startswith('../')

    # Every redirection opens its file: a write into the state refuses on any
    # command, and on one that runs nothing by name (`exec 3>f`, a bare `> f`).
    for w in cmd.redirs:
        if hit(w.value) and not _redir_reads(command, s, w):
            return True
    if not a:
        return any(_state_text(t) for t in cmd.herestrings)
    name = os.path.basename(a[0])
    args = a[1:]
    if name in ('cd', 'pushd', 'popd'):
        return False
    # A file an option WRITES (git --output, format-patch -o, archive -o,
    # bundle create, sort/jq/diff -o, a log file): judged before any verdict
    # that the command only reads or only shows text.
    if any(hit(x) for x in _output_targets(name, args)):
        return True
    lead = os.path.basename(cmd.argv[0]) if cmd.argv else ''
    # xargs/parallel run a command on a list another command printed.
    if lead in ('xargs', 'parallel') and not _state_reads(name, args):
        for other in cmd.pipe[:cmd.pipe.index(cmd)] if cmd in cmd.pipe else []:
            if any(hit(w) for w in other.argv[1:]):
                return True
    if _shows_only(a, cmd):
        return False
    if _STATE_SCRIPTERS.match(name) and _state_text(_state_script(a, cmd)):
        return True
    # Code heredocs and here-strings fed to anything else.
    texts = list(cmd.herestrings) + [h.body for h in cmd.heredocs if h.is_code]
    words = list(dict.fromkeys(list(cmd.argv[1:]) + list(args)))
    # Running bendit's own code (the installer's copy, this plugin) is fine:
    # the script operand of an interpreter or a shell.
    if _STATE_RUNNERS.match(name):
        ops = [x for x in args if not x.startswith('-')]
        if ops and any(_is_code(f) for f in _canon_forms(ops[0])):
            words = [x for x in words if x != ops[0]]
    if name in ('cp', 'gcp', 'mv', 'gmv', 'install') and _copies_settings_into_claude(args):
        return True
    if _patches_settings(command, s, name, a, args):
        return True
    named = [x for x in words if hit(x, ancestors=name in _STATE_MOVERS)]
    if not named and not any(_state_text(t) for t in texts if name not in _STATE_READERS):
        return False
    if named and not texts and _settings_source_only(name, a, args, named):
        return False
    return not _state_reads(name, args)


# A SETTINGS FILE AS A SOURCE (final re-review, minor). Claude Code's settings
# files are state for shell WRITES (I5); `git add .claude/settings.json`, a
# commit, and `cp .claude/settings.json /tmp/x` only read them. Every other
# state file keeps the plain rule.
_SETTINGS_FILES = ('settings.json', 'settings.local.json')


def _settings_word(word: str) -> bool:
    for f in _canon_forms(word):
        parts = os.path.normpath(_expand_word(f)).replace('\\', '/').split('/')
        if len(parts) >= 2 and parts[-1].casefold() in _SETTINGS_FILES and parts[-2].casefold() == '.claude':
            return True
    return False


def _cp_target(args):
    """(target, sources) of a cp/mv/install argument list, or None if unsure."""
    ops, target, k = [], None, 0
    while k < len(args):
        x = args[k]
        if x == '--':
            ops += args[k + 1:]
            break
        if x in ('-t', '--target-directory') and k + 1 < len(args):
            target = args[k + 1]
            k += 2
            continue
        if x.startswith('--target-directory='):
            target = x.split('=', 1)[1]
        elif x.startswith('-t') and len(x) > 2 and not x.startswith('--'):
            target = x[2:]
        elif x.startswith('-') and x != '-':
            pass
        else:
            ops.append(x)
        k += 1
    if target is None:
        if len(ops) < 2:
            return None
        return ops[-1], ops[:-1]
    return target, ops


def _copies_settings_into_claude(args) -> bool:
    """`cp /tmp/settings.json .claude/` or `cp -t .claude ...`: a source named
    like a settings file, into a `.claude` folder, writes the settings file."""
    got = _cp_target(args)
    if got is None:
        return False
    target, sources = got
    into = any(os.path.basename(os.path.normpath(_expand_word(f))).casefold() == '.claude'
               for f in _canon_forms(target))
    def could_be(x):
        b = os.path.basename(x.rstrip('/')).casefold()
        if b in _SETTINGS_FILES:
            return True
        try:
            return bool(_GLOB_CHARS.search(b)) and any(fnmatch.fnmatchcase(n, b) for n in _SETTINGS_FILES)
        except re.error:
            return True
    return into and any(could_be(x) for x in sources)


# A PATCH INTO A SETTINGS FILE (final re-review 2, minor): `git apply p.patch`,
# `git am p.mbox` and `patch -p1 < p.patch` name only the patch, which names the settings file.
# The patch files the command names (and heredoc / here-string bodies) are read
# -- from the payload's cwd, up to 2 MB each -- and a file header that targets
# .claude/settings{,.local}.json refuses. A patch fed through a pipe, or a file
# that cannot be read, is not seen (best effort).
_PATCH_TARGET = re.compile(r'(?m)^(?:\+\+\+|---|diff --git|rename to|copy to|Index:)\s.*'
                           r'\.claude/settings(?:\.local)?\.json\b')


def _patches_settings(command, s, name, a, args) -> bool:
    files, cmd = [], s.cmd
    if name == 'patch':
        k = 0
        while k < len(args):
            x = args[k]
            if x in ('-i', '--input') and k + 1 < len(args):
                files.append(args[k + 1])
                k += 2
                continue
            if x.startswith('--input='):
                files.append(x.split('=', 1)[1])
            elif x.startswith('-i') and len(x) > 2:
                files.append(x[2:])
            k += 1
    elif name == 'git':
        i, _ = _git(a)
        if i is None or a[i] not in ('apply', 'am'):
            return False
        files = [x for x in a[i + 1:] if not x.startswith('-')]
    else:
        return False
    files += [w.value for w in cmd.redirs if _redir_reads(command, s, w)]
    texts = list(cmd.herestrings) + [h.body for h in cmd.heredocs]
    for f in files:
        p = os.path.expanduser(f)
        if not os.path.isabs(p) and _CWD[0]:
            p = os.path.join(_CWD[0], p)
        try:
            with open(p, 'rb') as fh:
                texts.append(fh.read(2_000_000).decode('utf-8', 'replace'))
        except OSError:
            continue
    return any(_PATCH_TARGET.search(t) for t in texts)


def _settings_source_only(name, a, args, named) -> bool:
    if not all(_settings_word(x) for x in named):
        return False
    if name == 'git':
        i, _ = _git(a)
        if i is None or a[i] not in ('add', 'commit'):
            return False
        k = 1
        while k < i:            # only `-C <dir>`: no -c, --git-dir, --exec-path
            if a[k] == '-C' and k + 1 < i:
                k += 2
            else:
                return False
        return True
    if re.fullmatch(r'python3?(?:\.\d+)?', name) and args[:2] == ['-m', 'json.tool']:
        # `python -m json.tool <infile> [<outfile>]`: the settings file only as
        # the infile is a read.
        pos, k, rest = [], 0, args[2:]
        while k < len(rest):
            x = rest[k]
            if x == '--indent':
                k += 2
                continue
            if not x.startswith('-'):
                pos.append(x)
            k += 1
        return 1 <= len(pos) <= 2 and pos[0] in named and all(x == pos[0] for x in named) \
            and (len(pos) == 1 or not _settings_word(pos[1]))
    if name in ('cp', 'gcp'):
        got = _cp_target(args)
        if got is None:
            return False
        target, sources = got
        return target not in named and not _settings_word(target) and all(x in sources for x in named)
    return False


_OUT_OPTS = ('--output', '--output-file', '--output-directory', '--log-file', '--LOG-FILE', '--outfile',
             '--out', '--target-directory')


def _output_targets(name, args):
    """The files this command writes through an option, as written."""
    out = []
    for k, x in enumerate(args):
        nxt = args[k + 1] if k + 1 < len(args) else ''
        for o in _OUT_OPTS:
            if x == o and nxt:
                out.append(nxt)
            elif x.startswith(o + '='):
                out.append(x.split('=', 1)[1])
    # -o/-O is an output file only for some commands (grep -o, ls -O and git
    # log -O read): less's log file, diff, sort, and git format-patch/archive.
    words = [x for x in args if not x.startswith('-')]
    short = ('-o', '-O') if name == 'less' else ('-o',)
    if name in ('less', 'diff', 'sort') or (name == 'git' and words[:1] in (['format-patch'], ['archive'])):
        for k, x in enumerate(args):
            nxt = args[k + 1] if k + 1 < len(args) else ''
            if x in short and nxt:
                out.append(nxt)
            elif len(x) > 2 and x[:2] in short and not x.startswith('--'):
                out.append(x[2:])
    if name == 'git' and words[:2] == ['bundle', 'create'] and len(words) > 2:
        out.append(words[2])
    return out


def _state_reads(name, args) -> bool:
    """Is this command, with these arguments, one that only reads?"""
    if name == 'git':
        words = [x for x in args if not x.startswith('-')]
        return bool(words) and words[0] in _STATE_READ_GIT and not _output_targets(name, args)
    if name not in _STATE_READERS:
        return False
    writes = _STATE_WRITE_OPTS.get(name)
    return not (writes and any(writes.match(x) for x in args)) and not _output_targets(name, args)


# BENDIT-FLOW'S STORE. bendit-flow keeps every run as events in bendit-flow.db
# (with -wal, -shm, -journal) and rebuilds a run from them, and it keeps users'
# GitHub tokens there, encrypted under a key in token.key or the OS keychain
# (service bendit-flow-token-key). An agent works through the bendit-flow CLI,
# never these files. So the rule is by REFERENCE, not by write form: a command
# whose words, redirections, here-strings or (code-fed) heredoc bodies name
#   * bendit-flow.db, or the keychain item bendit-flow-token-key;
#   * the bendit-flow home: ~/.bendit-flow (or -dev), $HOME/.bendit-flow, a /Users/<u>/,
#     /home/<u>/ or /root home's .bendit-flow, $BENDIT_FLOW_HOME, or the
#     folder BENDIT_FLOW_HOME holds in the hook's environment
# is refused, reading included -- each denylist of write forms a review tried
# had holes (pragma user_version(999), -Ac, sort -o, curl -o, php, osascript).
# So is sqlite3 on a database path the guard cannot read ($DB, a glob), and any
# command run with its working folder inside the home. Allowed: bendit-flow's
# own command (bendit-flow, bendit-flow-dev, bendit-flow-remote), a repo's own
# .bendit-flow/<run>/ folder (not under a home), and a command that only shows
# text -- echo, printf, git commit/tag/log/show/diff -- unless a redirection
# or a pipe into a shell or interpreter makes it more.
# Each word is judged CANONICALISED: quotes gone, $'..' escapes (\xNN, octal,
# \uNNNN) decoded, ~, $HOME, ${HOME} and $BENDIT_FLOW_HOME expanded; a word
# with a glob character is matched against the home (component by component,
# so ~/.b*-flow is the home even when it does not exist here) and expanded on
# disk (bounded: 200 matches, 2 seconds; past either it refuses with
# FLOW_UNCHECKED_REASON, which does not claim the store), and a plain path
# is resolved through symlinks. Every redirection of every command is judged,
# read or write -- exec, a bare `> f`, subshells, groups, loop/if/case bodies,
# functions (simple_commands(keep_bare=True)). find/fd rooted ABOVE the home with an action
# (-exec, -ok, -delete, -fprint, fd -x) are refused unless the home is
# pruned, and so is grep -r/rg/ag above it; cp, mv, ln, scp, rsync, tar and
# zip whose SOURCES include the home (a folder above it, copied whole) are
# refused. `security` find/dump/export naming bendit-flow in any spelling is
# refused. grep, rg, ag and git grep may SEARCH FOR the store's names: only
# their path arguments are judged.
# A word with an UNKNOWABLE part -- a variable never resolved here (set in an
# earlier call, never set, a chain past the substitution bound) or a $( ) /
# backtick substitution -- is judged by its known pieces: a component spelled
# like a home or a store file (token.key, bendit-flow.db and its -wal, -shm,
# -journal) refuses, so `cat "$(find ~ -name '.b*')/token.key"` and
# `cat $e/.bendit-flow/token.key` do.
# NOT CAUGHT: a path built entirely at run time inside a script or program
# (`python3 fix.py`, whose code assembles the path); a variable set in an
# earlier Bash call that the command uses without naming the home or a store
# file (`cat "$K"`); and a
# keychain service or account built from a value only a command's output or
# an earlier call knows (`a=$(printf bendit); security find-generic-password
# -s "$a-flow-token-key"`), which no reading of the command can decide.
# Variables set in the same command (`a=bendit; b=flow; ... "$a-$b-..."`) ARE
# substituted -- every value, through chains --, braces in unquoted text
# expanded (past 256 words each group is a wildcard, refused only if that
# reaches a home), backticks read like $( ). A `cd` is followed: a failed cd
# leaves the shell where it was, so later words are judged from the folders
# before and after it, except in the `&&` chain it starts; after a cd to an
# unknowable folder, relative words are judged by their folder names.
# Past a wildcard, a glob is walked only where it can still name the home, so
# a link to the home deeper than the first wildcard is not followed.
FLOW_DB_REASON = ('[bendit] bendit-flow.db, its token key and the bendit-flow home '
                  '(~/.bendit-flow, $BENDIT_FLOW_HOME) are bendit-flow\'s own: they '
                  'hold every run\'s record and users\' GitHub tokens. Use the '
                  'bendit-flow CLI instead (bendit-flow orchestrate next/exec/done/'
                  'emit, bendit-flow ls); reading the files directly is refused too')
_FLOW_DB = 'bendit-flow.db'
_FLOW_KEY_ITEM = 'bendit-flow-token-key'
_FLOW_HOME_WORD = re.compile(
    r'(?:^|[\s=:"\'(`])(?:~[\w.-]*|\$\{?HOME\}?|/Users/[^/\s"\']+|/home/[^/\s"\']+|/root|/var/root)'
    r'/\.bendit-flow(?:-dev)?(?:/|$|[\s"\')`])'
    r'|\$\{?BENDIT_FLOW_HOME\b', re.IGNORECASE)
_FLOW_CLI = re.compile(r'^bendit-flow(?:-dev|-remote)?$')
_SHOWS_ONLY_GIT = frozenset({'commit', 'tag', 'log', 'show', 'diff', 'notes'})
_SQLITE_SHELLS = frozenset({'sqlite3', 'sqlite'})
_SQLITE_VALUED = frozenset({'-cmd', '-init', '-separator', '-newline', '-nullvalue',
                            '-vfs', '-maxsize', '-lookaside', '-pagecache', '-mmap',
                            '-heap', '-escape'})


def _flow_home_env():
    """The folder BENDIT_FLOW_HOME names in the hook's own environment, or None."""
    home = os.environ.get('BENDIT_FLOW_HOME', '').rstrip('/')
    return home or None


def _names_flow_store(word: str) -> bool:
    """The word names the store in any letter case: macOS volumes ignore case,
    so ~/.BENDIT-FLOW/token.key opens the real key."""
    low = word.casefold()
    if _FLOW_DB in low or _FLOW_KEY_ITEM in low:
        return True
    if _FLOW_HOME_WORD.search(word):
        return True
    home = _flow_home_env()
    for h in ([home] if home else []) + [os.path.expanduser('~/.bendit-flow'),
                                         os.path.expanduser('~/.bendit-flow-dev')]:
        h = h.casefold()
        if low == h or (h + '/') in low:
            return True
    return False


_GLOB_CHARS = re.compile('[*?\\[\ue010]')
_ESCAPE = re.compile(r'\\(x[0-9A-Fa-f]{1,2}|u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}|[0-7]{1,3}|.)', re.S)
_SIMPLE_ESC = {'n': '\n', 't': '\t', 'r': '\r', 'a': '\a', 'b': '\b', 'e': '\x1b',
               'f': '\f', 'v': '\v'}
_GLOB_LIMIT = 200
_GLOB_SECONDS = 2


def _dollar_unescape(word: str) -> str:
    """$'..' escapes decoded (the parser keeps them as text): \\x2d is '-'."""
    def one(m):
        e = m.group(1)
        try:
            if e[0] in 'xuU':
                return chr(int(e[1:], 16))
            if e[0] in '01234567':
                return chr(int(e, 8))
        except (ValueError, OverflowError):
            return e
        return _SIMPLE_ESC.get(e, e)
    return _ESCAPE.sub(one, word)


def _flow_homes():
    """Every bendit-flow home here, as written and through its symlinks."""
    out = []
    for raw in (_flow_home_env() or '', os.path.expanduser('~/.bendit-flow'),
                os.path.expanduser('~/.bendit-flow-dev')):
        raw = raw.rstrip('/')
        if not raw or raw.startswith('~'):
            continue
        for p in (os.path.normpath(raw), os.path.realpath(raw)):
            if p not in out:
                out.append(p)
    return out


_ASSIGNS = [{}]     # name -> every value `name=...` gets in the command being judged
_QMASK = [{}]       # word -> which of its characters were quoted (shell_text.Word.qmask)
_BRACE_LIMIT = 256
# A quoted { } , or . is text, not brace syntax: bash brace-expands only bare
# text, so `python3 -c "print('{1..300}')"` expands nothing. Quoted ones are
# swapped for private characters while expanding, and swapped back after.
_QUOTED_SPECIAL = {'{': '\ue001', '}': '\ue002', ',': '\ue003', '.': '\ue004'}
_UNQUOTED_SPECIAL = {v: k for k, v in _QUOTED_SPECIAL.items()}
# A brace group too big to expand stands for any text, a leading dot included
# (`{.bendit-flow,a1,...}` can name the home): this wildcard, unlike `*`,
# may match a dot-name.
_STAR_DOT = '\ue010'


class _TooMany(Exception):
    pass


def _brace_group(word: str, i: int):
    """For the `{` at i: (index of its `}`, top-level comma indexes), or None."""
    depth, j, commas = 0, i, []
    while j < len(word):
        c = word[j]
        if c == '{':
            depth += 1
        elif c == '}':
            depth -= 1
            if depth == 0:
                return j, commas
        elif c == ',' and depth == 1:
            commas.append(j)
        j += 1
    return None


_RANGE = re.compile(r'^(-?\d+|[A-Za-z])\.\.(-?\d+|[A-Za-z])$')


def _brace_words(word: str):
    """The words a brace expression stands for: a{b,c}d -> abd, acd; {1..3}.
    ${...} is a variable, not a brace. Raises _TooMany past _BRACE_LIMIT."""
    i = 0
    while i < len(word):
        if word[i] == '{' and (i == 0 or word[i - 1] != '$'):
            group = _brace_group(word, i)
            if group is None:
                return [word]
            j, commas = group
            body = word[i + 1:j]
            parts = None
            if commas:
                cuts = [i] + commas + [j]
                parts = [word[a + 1:b] for a, b in zip(cuts, cuts[1:])]
            else:
                m = _RANGE.match(body)
                if m:
                    a, b = m.group(1), m.group(2)
                    if a.lstrip('-').isdigit() and b.lstrip('-').isdigit():
                        lo, hi = int(a), int(b)
                        if abs(hi - lo) > _BRACE_LIMIT:
                            raise _TooMany()
                        step = 1 if hi >= lo else -1
                        parts = [str(n) for n in range(lo, hi + step, step)]
                    elif not a.isdigit() and not b.isdigit():
                        lo, hi = ord(a), ord(b)
                        step = 1 if hi >= lo else -1
                        parts = [chr(n) for n in range(lo, hi + step, step)]
            if parts is None:
                i = j + 1
                continue
            out = []
            for part in parts:
                out.extend(_brace_words(word[:i] + part + word[j + 1:]))
                if len(out) > _BRACE_LIMIT:
                    raise _TooMany()
            return out
        i += 1
    return [word]


def _brace_star(word: str) -> str:
    """A brace word too big to expand, as one glob: each brace group becomes a
    wildcard -- `*` for a range (digits or letters, never a dot), _STAR_DOT for
    a list -- and a group that can hold a `/` ends the glob in `**`. It
    matches at least every word the braces stand for, so a word that could
    reach a home still does."""
    out, i = [], 0
    while i < len(word):
        if word[i] == '{' and (i == 0 or word[i - 1] != '$'):
            group = _brace_group(word, i)
            if group is None:
                out.append(word[i:])
                break
            j, commas = group
            body = word[i + 1:j]
            if commas or _RANGE.match(body):
                if '/' in body:
                    head = ''.join(out)
                    return (head.rsplit('/', 1)[0] + '/**') if '/' in head else '**'
                out.append(_STAR_DOT if commas else '*')
            else:
                out.append(word[i:j + 1])
            i = j + 1
            continue
        out.append(word[i])
        i += 1
    return ''.join(out)


def _brace_expand(word: str):
    """The words `word` stands for after brace expansion of its bare parts.
    Past _BRACE_LIMIT words, the one glob _brace_star makes of it."""
    mask = _QMASK[0].get(word)
    if mask is not None and len(mask) == len(word) and '1' in mask:
        coded = ''.join(_QUOTED_SPECIAL.get(c, c) if q == '1' else c for c, q in zip(word, mask))
    else:
        coded = word
    try:
        alts = _brace_words(coded)
    except _TooMany:
        alts = [_brace_star(coded)]
    if coded is word:
        return alts
    return [''.join(_UNQUOTED_SPECIAL.get(c, c) for c in a) for a in alts]


_VAR = re.compile(r'\$\{(\w+)\}|\$(\w+)')
_SUBST_LIMIT = 16


def _substitute_assigns(word: str):
    """The spellings of `word` with $d / ${d} replaced by what `d=...` set in
    this same command -- each value it gets, and through chains (`e=$d/x`)."""
    values = _ASSIGNS[0]
    if '$' not in word or not values:
        return [word]
    forms = [word]
    # A name still unresolved after these rounds stays in the word, where
    # _unknown_parts_name_store judges it as unknowable -- never as resolved.
    for _ in range(16):
        nxt = []
        for f in forms:
            names = [n for n in dict.fromkeys(m.group(1) or m.group(2) for m in _VAR.finditer(f))
                     if n in values]
            outs = [f]
            for n in names:
                pat = re.compile(r'\$\{' + n + r'\}|\$' + n + r'(?!\w)')
                outs = [pat.sub(lambda _m, v=v: v, o) for o in outs for v in values[n]]
            for o in outs:
                if o not in nxt:
                    nxt.append(o)
        nxt = nxt[:_SUBST_LIMIT]
        if nxt == forms:
            break
        forms = nxt
    return forms


# A name starts at the start, or right after whitespace or one of ;&|( (the
# old `(?:...|\s)\s*` prefix allowed exactly these). As a one-character
# lookbehind, every start is tried once: the old prefix re-scanned the rest of
# a whitespace run from each of its positions, quadratic -- 40,000 spaces took
# 11 s, past the hook timeout, and the call ran (final re-review, R-3).
_ASSIGN_RE = re.compile(r'(?<![^\s;&|(])([A-Za-z_]\w*)=((?:"[^"]*"|\'[^\']*\'|[^\s;&|)])*)')


def _assignments(command: str):
    """name -> each value `name=...` is given in `command` (bash expands a
    leading ~ in an assignment). A value only a command's output knows is
    left out."""
    out = {}
    for name, value in _ASSIGN_RE.findall(command):
        if len(value) >= 2 and value[0] == value[-1] and value[0] in '"\'':
            value = value[1:-1]
        elif value == '~' or value.startswith('~/'):
            value = os.path.expanduser('~') + value[1:]
        if '$(' in value or '`' in value:
            continue
        vals = out.setdefault(name, [])
        if value not in vals:
            vals.append(value)
    return out


def _expand_word(word: str) -> str:
    w = word
    if w == '~' or w.startswith('~/'):
        w = os.path.expanduser('~') + w[1:]
    home = os.path.expanduser('~')
    w = re.sub(r'\$\{HOME\}|\$HOME\b', lambda _m: home, w)
    flow = _flow_home_env()
    if flow:
        w = re.sub(r'\$\{BENDIT_FLOW_HOME\}|\$BENDIT_FLOW_HOME\b', lambda _m: flow, w)
    return w


def _canon_forms(word: str):
    """The spellings a word stands for: each brace alternative, as written and
    with escapes decoded and same-command variables substituted, each with ~
    and the home variables expanded; and the value of a `--opt=value` or
    `key=value` word."""
    forms = []
    seeds = []
    for alt in _brace_expand(word):
        for w in (alt, *_substitute_assigns(_dollar_unescape(alt))):
            if w not in seeds:
                seeds.append(w)
        if _dollar_unescape(alt) not in seeds:
            seeds.append(_dollar_unescape(alt))
    for w in seeds:
        for x in (w, _expand_word(w)):
            if x not in forms:
                forms.append(x)
            if '=' in x:
                v = x.split('=', 1)[1]
                if v and v not in forms:
                    forms.append(_expand_word(v))
    return forms


# A working folder a `cd` made unknowable (`cd "$X"`, `cd -`, popd, CDPATH):
# a relative word there is judged by its folder names alone. (No cwd in the
# payload at all is None, as before: relative words are not resolved.)
_UNKNOWN_CWD = '\0unknown-cwd'


def _abs(path: str):
    if os.path.isabs(path):
        return os.path.normpath(path)
    if _CWD[0] and _CWD[0] != _UNKNOWN_CWD:
        return os.path.normpath(os.path.join(_CWD[0], path))
    return None


def _glob_reaches(pattern: str, home: str) -> bool:
    """True when the absolute glob `pattern` can match `home` or a path in it."""
    pat = [x for x in pattern.split('/') if x]
    want = [x for x in home.split('/') if x]
    for i, name in enumerate(want):
        if i >= len(pat):
            return False
        if pat[i] == '**':
            return True
        if not _comp_matches(name, pat[i]):
            return False
    return True


def _comp_matches(name: str, comp: str) -> bool:
    """One path component against one glob component, in any letter case.
    The shell's * and ? never match a name's leading dot; _STAR_DOT (a brace
    list too big to expand) may."""
    if name.startswith('.') and not comp.startswith(('.', _STAR_DOT)):
        return False
    return fnmatch.fnmatchcase(name.casefold(), comp.replace(_STAR_DOT, '*').casefold())


class _GlobTimeout(Exception):
    pass


_HOME_IDS = [None]


def _home_ids():
    """(st_dev, st_ino) of every home that exists: a path is in a home when
    one of its folders IS the home, however its name is spelled."""
    if _HOME_IDS[0] is None:
        ids = set()
        for home in _flow_homes():
            try:
                st = os.stat(home)
                ids.add((st.st_dev, st.st_ino))
            except OSError:
                pass
        _HOME_IDS[0] = ids
    return _HOME_IDS[0]


def _glob_walk_hits(pattern: str) -> bool:
    """Expand the absolute glob `pattern` on disk, folder by folder, and say
    whether any match is in a home (a link into it included). Past a
    wildcard it descends only where the rest of the pattern could still name
    the home, so a wide `~/*/*/*/*/README.md` lists one folder (a link to
    the home deeper than the first wildcard is not followed). Bounded: _GLOB_LIMIT entries and
    _GLOB_SECONDS; past either it raises, and the caller refuses."""
    def stop(_sig, _frame):
        raise _GlobTimeout('glob took too long')
    # The hooks.json wrapper's wall clock (R-3) is a SIGALRM already pending
    # in this process: this alarm must not cancel it. Its time left is kept,
    # this glob gets no longer than that, and it is re-armed afterwards.
    old, prev, t0 = None, 0.0, time.monotonic()
    try:
        old = signal.signal(signal.SIGALRM, stop)
        prev = signal.setitimer(signal.ITIMER_REAL, _GLOB_SECONDS)[0]
        if 0 < prev < _GLOB_SECONDS:
            signal.setitimer(signal.ITIMER_REAL, prev)
    except (ValueError, AttributeError, OSError):
        old = None
    try:
        comps = [c for c in pattern.split('/') if c]
        homes = _flow_homes()
        cur, seen = ['/'], 0
        for i, comp in enumerate(comps):
            last = i == len(comps) - 1
            nxt = []
            for d in cur:
                if _GLOB_CHARS.search(comp):
                    try:
                        names = os.listdir(d)
                    except OSError:
                        continue
                    cands = [os.path.join(d, n) for n in names if _comp_matches(n, comp)]
                else:
                    c = os.path.join(d, comp)
                    cands = [c] if os.path.lexists(c) else []
                for c in cands:
                    seen += 1
                    if seen > _GLOB_LIMIT * 50:
                        raise _GlobTimeout('glob matched too much')
                    if _in_a_home(c):
                        return True
                    if last or not os.path.isdir(c):
                        continue
                    # A literal folder costs no listing; past a wildcard, only
                    # folders whose rest of the pattern can still name a home.
                    rest = '/'.join([c.rstrip('/')] + comps[i + 1:])
                    if not _GLOB_CHARS.search(comp) or any(_glob_reaches(rest, h) for h in homes):
                        nxt.append(c)
            cur = nxt
            if not cur:
                return False
        return False
    finally:
        if old is not None:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, old)
            if prev > 0:
                signal.setitimer(signal.ITIMER_REAL, max(prev - (time.monotonic() - t0), 0.001))


def _in_a_home(path: str) -> bool:
    """By filesystem identity for what exists (each folder of the path,
    through links, against the homes' st_dev/st_ino), else by casefolded
    path: a case-insensitive volume opens ~/.BENDIT-FLOW as the home."""
    homes = [h.casefold() for h in _flow_homes()]
    for p in (path, os.path.realpath(path)):
        low = p.casefold()
        if any(low == h or low.startswith(h + '/') for h in homes):
            return True
    ids = _home_ids()
    if not ids:
        return False
    p = os.path.realpath(path)
    while True:
        try:
            st = os.stat(p)
            if (st.st_dev, st.st_ino) in ids:
                return True
        except OSError:
            pass
        parent = os.path.dirname(p)
        if parent == p:
            return False
        p = parent


def _above_a_home(path: str) -> bool:
    """`path` is a folder holding a home (or the home): copying or searching
    it whole takes the home with it."""
    return any(_above_a_home_as(f) for f in _substitute_assigns(_dollar_unescape(path)))


def _names_a_home_folder(rel: str) -> bool:
    """A relative path one of whose folders is spelled like a home's own
    name (.bendit-flow, in any case, or a glob that can be it)."""
    names = {os.path.basename(h).casefold() for h in _flow_homes()}
    names |= {'.bendit-flow', '.bendit-flow-dev'}
    for comp in rel.split('/'):
        if comp in ('', '.', '..'):
            continue
        if _GLOB_CHARS.search(comp):
            if any(_comp_matches(n, comp) for n in names):
                return True
        elif comp.casefold() in names:
            return True
    return False


def _above_a_home_as(path: str) -> bool:
    p = _abs(_expand_word(path))
    if p is None:
        return False
    for home in _flow_homes():
        h = home.casefold()
        for q in (p, os.path.realpath(p)):
            q = q.casefold()
            if q == '/' or h == q or h.startswith(q.rstrip('/') + '/'):
                return True
    return _in_a_home(p)


_SUBST = re.compile(r'\$\(([^()]*)\)|`([^`]*)`')
# Set when a glob could not be expanded within its bounds, or a command has
# too many possible working folders: refused, with a reason that does not
# claim the bendit-flow store was reached.
_UNCHECKED = [False]


# UNKNOWABLE PARTS. A word holding a variable this command never resolves
# (assigned in an earlier call, never assigned, or a chain past the
# substitution bound) or a command substitution may be any path: `$e` may be
# ~, `$(find ~ -name '.b*')` may be the home. Such a word is judged by its
# KNOWN pieces: a path component spelled like a home's folder or a store
# file -- casefolded, a glob in it honoured -- refuses. A component holding a
# wildcard or an unknown part counts only with _KNOWN_LETTERS letters or
# digits of its own, so `"$D"/*`, `$f.$ext` and `$NAME.key` do not.
_UNKNOWN_PART = '\ue011'
_STORE_FILES = ('token.key', 'bendit-flow.db', 'bendit-flow.db-wal', 'bendit-flow.db-shm',
                'bendit-flow.db-journal')
_KNOWN_LETTERS = 4
_PARAM = re.compile(r'\$(?:[A-Za-z_]\w*|[0-9@*#?$!-])')


def _mask_unknown(word: str) -> str:
    """`word` with each $( ), $(( )), backtick, ${..} and $name as one
    _UNKNOWN_PART."""
    out, i = [], 0
    while i < len(word):
        if word.startswith('$(', i) or word.startswith('${', i):
            open_ch, close_ch = word[i + 1], ')' if word[i + 1] == '(' else '}'
            depth, j = 0, i + 1
            while j < len(word):
                if word[j] == open_ch:
                    depth += 1
                elif word[j] == close_ch:
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            out.append(_UNKNOWN_PART)
            i = j + 1
            continue
        if word[i] == '`':
            j = word.find('`', i + 1)
            out.append(_UNKNOWN_PART)
            i = len(word) if j == -1 else j + 1
            continue
        m = _PARAM.match(word, i)
        if m:
            out.append(_UNKNOWN_PART)
            i = m.end()
            continue
        out.append(word[i])
        i += 1
    return ''.join(out)


def _unknown_parts_name_store(form: str) -> bool:
    masked = _mask_unknown(form)
    if _UNKNOWN_PART not in masked:
        return False
    homes = {os.path.basename(h).casefold() for h in _flow_homes()}
    homes |= {'.bendit-flow', '.bendit-flow-dev'}
    comps = masked.split('/')
    # R5-1 (parked, fixed in the final wave): after an unknown part, a
    # wildcard FOLDER that could be a home's is judged with no letter
    # threshold (`.b*`), and every component after it against the store's
    # file names, also with none (`t*`, `*`): `cat "$(echo ~)"/.b*/t*`.
    seen_unknown, home_seen = False, False
    for k, comp in enumerate(comps):
        if _UNKNOWN_PART in comp:
            seen_unknown = True
        if not seen_unknown:
            continue
        last = k == len(comps) - 1
        pattern = comp.replace(_UNKNOWN_PART, _STAR_DOT)
        if home_seen and comp not in ('', '.', '..'):
            if _UNKNOWN_PART in comp or any(_comp_matches(n, pattern) for n in _STORE_FILES):
                return True
        if not last and (_GLOB_CHARS.search(comp) or _UNKNOWN_PART in comp) and \
                comp.replace(_UNKNOWN_PART, '') not in ('', '.', '..') and \
                any(_comp_matches(n, pattern) for n in homes):
            home_seen = True
    for comp in comps:
        known = comp.replace(_UNKNOWN_PART, '')
        if known in ('', '.', '..'):
            continue
        if _UNKNOWN_PART not in comp and not _GLOB_CHARS.search(comp):
            if comp.casefold() in homes or comp.casefold() in _STORE_FILES:
                return True
            continue
        if sum(c.isalnum() for c in known) < _KNOWN_LETTERS:
            continue
        pattern = comp.replace(_UNKNOWN_PART, _STAR_DOT)
        if any(_comp_matches(n, pattern) for n in homes | set(_STORE_FILES)):
            return True
    return False


def _reaches_flow_store(word: str) -> bool:
    """`word`, in any spelling, names the store, or is a path or glob that
    resolves inside a home. A glob that cannot be expanded safely refuses."""
    for m in _SUBST.finditer(word):
        inner = m.group(1) if m.group(1) is not None else m.group(2)
        if any(_reaches_flow_store(w) for w in inner.split()):
            return True
    for form in _canon_forms(word):
        if _names_flow_store(form):
            return True
        if ('$' in form or '`' in form) and _unknown_parts_name_store(form):
            return True
        path = _abs(form)
        if path is None:
            # A relative word where a cd left the working folder unknown:
            # judged by its folder names alone.
            if _CWD[0] == _UNKNOWN_CWD and _names_a_home_folder(form):
                return True
            continue
        if _GLOB_CHARS.search(form):
            if any(_glob_reaches(path, home) for home in _flow_homes()):
                return True
            try:
                if _glob_walk_hits(path):
                    return True
            except Exception:
                _UNCHECKED[0] = True
            continue
        if '$' not in form and '`' not in form and _in_a_home(path):
            return True
    return False


_FIND_ACTIONS = frozenset({'-exec', '-execdir', '-ok', '-okdir', '-delete', '-fprint',
                           '-fprint0', '-fprintf', '-fls'})
_FIND_LEAD = frozenset({'-H', '-L', '-P'})


def _find_reaches_home(argv, fed=False) -> bool:
    """find rooted at or above a home with an action that runs, deletes or
    writes -- or whose list feeds xargs, parallel, a while-read loop or an
    archiver (`fed`) -- and the home not pruned."""
    args = argv[1:]
    roots = []
    k = 0
    while k < len(args) and args[k] in _FIND_LEAD:
        k += 1
    while k < len(args) and not args[k].startswith('-') and args[k] not in ('(', '!', ')'):
        roots.append(args[k])
        k += 1
    expr = args[k:]
    if not fed and not any(x in _FIND_ACTIONS for x in expr):
        return False
    homes = _flow_homes()
    for j, x in enumerate(expr):
        val = expr[j + 1] if j + 1 < len(expr) else ''
        if x in ('-path', '-ipath', '-wholename', '-name', '-iname'):
            pat = _expand_word(val)
            hit = any(fnmatch.fnmatchcase(h if 'path' in x or 'whole' in x else os.path.basename(h), pat)
                      for h in homes)
            pruned = j + 2 < len(expr) and expr[j + 2] == '-prune'
            negated = j > 0 and expr[j - 1] in ('!', '-not')
            if hit and (pruned or negated):
                return False
    depth = None
    for j, x in enumerate(expr):
        if x == '-maxdepth' and j + 1 < len(expr) and expr[j + 1].isdigit():
            depth = int(expr[j + 1])
    for root in roots or ['.']:
        if not _above_a_home(root):
            continue
        r = _abs(_expand_word(root)) or '/'
        need = min(len([x for x in h.split('/') if x]) - len([x for x in r.split('/') if x])
                   for h in homes) if homes else 0
        if depth is None or depth >= need:
            return True
    return False


_FD_EXEC = frozenset({'-x', '--exec', '-X', '--exec-batch'})
_FD_HIDDEN = frozenset({'-H', '--hidden', '-u', '--unrestricted', '-uu'})


def _fd_reaches_home(argv, fed=False) -> bool:
    args = argv[1:]
    if not fed and not any(a in _FD_EXEC for a in args):
        return False
    hidden = any(a in _FD_HIDDEN for a in args)
    plain = []
    for a in args:
        if a in _FD_EXEC:
            break
        if not a.startswith('-'):
            plain.append(a)
    roots = plain[1:] or ['.']
    homes = _flow_homes()
    if not hidden and homes and all(os.path.basename(h).startswith('.') for h in homes):
        return False
    return any(_above_a_home(r) for r in roots)


_COPIERS = frozenset({'cp', 'mv', 'ln', 'scp', 'rsync', 'ditto', 'install'})


def _copy_sources(name, argv):
    args = argv[1:]
    words = [a for a in args if not a.startswith('-')]
    if any(a in ('-t', '--target-directory') or a.startswith('--target-directory=') for a in args):
        return words
    return words[:-1]


def _tar_sources(argv):
    """(sources, each resolved against its -C folder) of a creating tar."""
    args = argv[1:]
    out = []
    base = None
    creating = False
    k = 0
    if args and re.match(r'^[A-Za-z]+$', args[0]):
        bundle = args[0]
        creating = any(c in bundle for c in 'cru')
        k = 1
        if 'f' in bundle:
            k += 1
    while k < len(args):
        a = args[k]
        if a in ('-C', '--directory'):
            base = args[k + 1] if k + 1 < len(args) else None
            k += 2
            continue
        if a.startswith('--directory='):
            base = a.split('=', 1)[1]
        elif a in ('-f', '--file'):
            k += 2
            continue
        elif a.startswith('--'):
            creating = creating or a in ('--create', '--append', '--update')
        elif a.startswith('-'):
            creating = creating or any(c in a for c in 'cru')
            if 'f' in a[1:]:
                k += 2
                continue
        else:
            out.append(a if base is None or os.path.isabs(_expand_word(a))
                       else os.path.join(_expand_word(base), a))
        k += 1
    return out if creating else []


def _pax_sources(argv):
    """pax -w: the operands, -f's value (the archive) left out."""
    args = argv[1:]
    if not any(a.startswith('-') and 'w' in a[1:] for a in args):
        return []
    out, k = [], 0
    while k < len(args):
        a = args[k]
        if a in ('-f', '-s', '-x', '-b', '-o', '-B', '-G', '-T', '-U'):
            k += 2
            continue
        if not a.startswith('-'):
            out.append(a)
        k += 1
    return out


def _7z_sources(argv):
    """7z a <archive> <sources...>"""
    words = [a for a in argv[1:] if not a.startswith('-')]
    return words[2:] if words and words[0] in ('a', 'u') else []


def _zip_sources(argv):
    words = [a for a in argv[1:] if not a.startswith('-')]
    return words[1:]


_SECURITY_READS = re.compile(r'^(?:find-|dump-|export)')


def _security_names_flow(argv) -> bool:
    sub = next((a for a in argv[1:] if not a.startswith('-')), '')
    if not _SECURITY_READS.match(sub):
        return False
    for a in argv[1:]:
        for form in _canon_forms(a):
            low = form.lower()
            if 'bendit-flow' in low or 'bendit_flow' in low:
                return True
            if _GLOB_CHARS.search(form) and (fnmatch.fnmatchcase(_FLOW_KEY_ITEM, form)
                                             or any(fnmatch.fnmatchcase(h, form) for h in _flow_homes())):
                return True
    return False


_SEARCHERS = frozenset({'grep', 'egrep', 'fgrep', 'rg', 'ag'})
_GREP_VALUED = frozenset({'-e', '-f', '-m', '-A', '-B', '-C', '-d', '-D', '--regexp', '--file',
                          '--max-count', '--after-context', '--before-context', '--context',
                          '-g', '--glob', '-t', '--type', '-T', '--type-not', '-j', '--threads',
                          '-M', '--max-columns', '--include', '--exclude', '--exclude-dir',
                          '-E', '--encoding', '--ignore-file', '-r', '--replace'})


def _search_paths(name, argv):
    """grep/rg/ag (or git grep): (the path arguments, recursive); the pattern
    is not a path."""
    args = argv[1:]
    if name == 'git':
        k = args.index('grep') if 'grep' in args else len(args)
        args = args[k + 1:]
    valued = set(_GREP_VALUED)
    if name in ('grep', 'egrep', 'fgrep', 'git'):
        valued -= {'-r', '-E'}
    pattern_given = False
    paths = []
    k = 0
    while k < len(args):
        a = args[k]
        if a == '--':
            rest = args[k + 1:]
            if not pattern_given and rest:
                rest = rest[1:]
            paths += rest
            break
        if a in valued:
            if a in ('-e', '--regexp', '-f', '--file'):
                pattern_given = True
                if a in ('-f', '--file') and k + 1 < len(args):
                    paths.append(args[k + 1])
            k += 2
            continue
        if a.startswith('-'):
            if a.startswith(('--regexp=', '--file=')):
                pattern_given = True
                if a.startswith('--file='):
                    paths.append(a.split('=', 1)[1])
            k += 1
            continue
        if not pattern_given:
            pattern_given = True
        else:
            paths.append(a)
        k += 1
    recursive = name in ('rg', 'ag', 'git') or any(
        a in ('-r', '-R', '--recursive', '--dereference-recursive') or
        (re.match(r'^-[A-Za-z]+$', a) and ('r' in a or 'R' in a)) for a in argv[1:])
    return paths, recursive


def _git_sub(argv) -> str:
    """git's subcommand, past -C <dir> / -c <k=v> and other options."""
    k = 1
    while k < len(argv):
        if argv[k] in ('-C', '-c', '--git-dir', '--work-tree', '--namespace'):
            k += 2
            continue
        if argv[k].startswith('-'):
            k += 1
            continue
        return argv[k]
    return ''


def _rg_hidden(a: str) -> bool:
    """--hidden in any spelling: -. or -uu/-uuu (also inside a cluster)."""
    if a in ('--hidden', '--unrestricted', '-.'):
        return True
    return bool(re.match(r'^-[A-Za-z.]+$', a)) and ('.' in a or a.count('u') >= 2)


def _search_reaches_home(name, argv) -> bool:
    paths, recursive = _search_paths(name, argv)
    if any(_reaches_flow_store(p) for p in paths):
        return True
    if not recursive:
        return False
    hidden = name in ('grep', 'egrep', 'fgrep') or any(_rg_hidden(a) for a in argv[1:])
    homes = _flow_homes()
    if not hidden and homes and all(os.path.basename(h).startswith('.') for h in homes):
        return False
    return any(_above_a_home(p) for p in (paths or ['.']))


def _inside_flow_home(path) -> bool:
    return bool(path) and _in_a_home(path)


def _shows_only(argv, cmd) -> bool:
    """echo/printf, or git commit/tag/log/show/diff/notes: text shown, not a
    file opened -- unless piped into something that would run it."""
    if not argv:
        return False
    if argv[0] == 'git':
        words = [x for x in argv[1:] if not x.startswith('-')]
        ok = bool(words) and words[0] in _SHOWS_ONLY_GIT
    else:
        ok = argv[0] in ('echo', 'printf')
    return ok and _inert(argv, cmd)


def _sqlite_file_unreadable(argv) -> bool:
    """sqlite3 whose database file is a run-time word: it may be bendit-flow.db."""
    k = 1
    while k < len(argv):
        x = argv[k]
        if x in _SQLITE_VALUED:
            k += 2
            continue
        if x.startswith('-'):
            k += 1
            continue
        return bool(_RUNTIME.search(x)) or x.startswith('~')
    return False


_FEEDERS = frozenset({'xargs', 'parallel', 'cpio', 'pax'})


_CWD_LIMIT = 32
FLOW_UNCHECKED_REASON = ('[bendit] part of this command could not be checked within the '
                         'guard\'s bounds (a wildcard matching too many files, or too many '
                         'possible working folders), so it was refused; narrow the pattern, '
                         'name the files, or split the command')


def touches_flow_store(command: str, simples):
    """'store' when the command reaches bendit-flow's store; 'unchecked' when
    part of it could not be checked within bounds (refused, but without
    claiming the store); None otherwise."""
    if _inside_flow_home(_CWD[0]):
        return None if all(_FLOW_CLI.match(s.argv[0]) for s in simples if s.argv) else 'store'
    saved = _CWD[0], _ASSIGNS[0], _QMASK[0], _UNCHECKED[0]
    _ASSIGNS[0] = _assignments(command)
    _UNCHECKED[0] = False
    try:
        if _touches(command, simple_commands(command, keep_bare=True)):
            return 'store'
        return 'unchecked' if _UNCHECKED[0] else None
    finally:
        _CWD[0], _ASSIGNS[0], _QMASK[0], _UNCHECKED[0] = saved


def _union(a, b):
    return a + [x for x in b if x not in a]


def _cd_targets(name, argv, cwds, everywhere):
    """Where `cd`/`pushd`/`popd` may leave the shell, from each of `cwds`.
    _UNKNOWN_CWD is a folder this cannot know. popd, `cd -` and a stack
    rotation may return to any folder seen so far, or one from before the
    command."""
    args = [a for a in argv[1:] if a == '-' or not a.startswith('-')]
    if name == 'popd' or (name == 'pushd' and not args) or (
            args and (args[0] == '-' or args[0][:1] in '+')):
        return _union(everywhere, [_UNKNOWN_CWD])
    out = []
    for t in _substitute_assigns(args[0] if args else '~'):
        t = _expand_word(_dollar_unescape(t))
        if '$' in t or '`' in t or _GLOB_CHARS.search(t):
            out = _union(out, [_UNKNOWN_CWD])
            continue
        if os.path.isabs(t):
            out = _union(out, [os.path.normpath(t)])
            continue
        out = _union(out, [c if c in (None, _UNKNOWN_CWD) else os.path.normpath(os.path.join(c, t))
                           for c in cwds])
        # CDPATH can send a bare name anywhere.
        if t not in ('.', '..') and not t.startswith(('./', '../')) and (
                'CDPATH' in _COMMAND[0] or os.environ.get('CDPATH')):
            out = _union(out, [_UNKNOWN_CWD])
    return out


def _touches(command: str, simples) -> bool:
    """Each command judged from every folder it may run in. A `cd` that fails
    leaves the shell where it was and the next command (after `;`, `||`, a
    newline) still runs, so later relative words are judged against the
    folders before the cd AND after it -- except within the `&&` chain the cd
    starts, which runs only if it succeeded."""
    # A list from find/fd that something then runs, reads or archives: the
    # -exec rule done through a pipe or a process substitution.
    fed = bool(re.search(r'\bwhile\b[^;]*\bread\b', command)) or any(
        os.path.basename(w[0]) in _FEEDERS
        for s in simples for w in (s.argv, list(s.cmd.argv)) if w)
    base = [_CWD[0]]
    chains = {}
    for s in simples:
        cwds = chains.get(s.cmd.chain, base) if not s.via else base
        if len(cwds) > _CWD_LIMIT:
            _UNCHECKED[0] = True
            cwds = cwds[:_CWD_LIMIT]
        for cwd in cwds:
            _CWD[0] = cwd
            if _simple_touches(s, fed):
                return True
        name = os.path.basename(s.argv[0]) if s.argv else ''
        if name in ('cd', 'pushd', 'popd'):
            new = _cd_targets(name, s.argv, cwds, base)
            if any(c and c != _UNKNOWN_CWD and _in_a_home(c) for c in new):
                return True
            base = _union(base, new)
            if (not s.via and not s.subshell and len(s.cmd.pipe) == 1
                    and (s.cmd.chain in chains or not s.cmd.cond)):
                chains[s.cmd.chain] = new
    return False


def _simple_touches(s, fed) -> bool:
    argv = s.argv
    cmd = s.cmd
    masks = {}
    for w in list(cmd.words) + list(cmd.redirs):
        if w.qmask is not None and (w.value not in masks
                                    or w.qmask.count('1') < masks[w.value].count('1')):
            masks[w.value] = w.qmask
    _QMASK[0] = masks
    # Every redirection opens its file: on any command, and on one that runs
    # nothing by name (`exec 3<f`, a bare `> f`, `done < f`, `} < f`).
    if any(_reaches_flow_store(r.value) for r in cmd.redirs):
        return True
    if not argv:
        return any(_names_flow_store(t) or _names_flow_store(_dollar_unescape(t))
                   for t in cmd.herestrings)
    name = os.path.basename(argv[0])
    if _FLOW_CLI.match(name):
        return False
    if name in _SQLITE_SHELLS and _sqlite_file_unreadable(argv):
        return True
    if _shows_only(argv, cmd):
        return False
    texts = list(cmd.herestrings)
    if name not in ('cat', 'tee'):
        texts += [h.body for h in cmd.heredocs]
    if any(_names_flow_store(t) or _names_flow_store(_dollar_unescape(t)) for t in texts):
        return True
    if name == 'security' and _security_names_flow(argv):
        return True
    is_search = name in _SEARCHERS or (name == 'git' and _git_sub(argv) == 'grep')
    if is_search and list(argv) == list(cmd.argv):
        if _search_reaches_home(name, argv):
            return True
        return False
    if any(_reaches_flow_store(w) for w in list(cmd.argv) + list(argv)):
        return True
    if name == 'find' and _find_reaches_home(argv, fed):
        return True
    if name in ('fd', 'fdfind') and _fd_reaches_home(argv, fed):
        return True
    if name == 'pax' and any(_above_a_home(w) for w in _pax_sources(argv)):
        return True
    if name in ('7z', '7za', '7zz', '7zr') and any(_above_a_home(w) for w in _7z_sources(argv)):
        return True
    if name in _COPIERS and any(_above_a_home(w) for w in _copy_sources(name, argv)):
        return True
    if name in ('tar', 'bsdtar', 'gtar') and any(
            _above_a_home(w) or _reaches_flow_store(w) for w in _tar_sources(argv)):
        return True
    if name == 'zip' and any(_above_a_home(w) for w in _zip_sources(argv)):
        return True
    return False


def _resolve(token: str, seq: float, chain=None) -> str:
    """A path token with a leading variable replaced by the literal it was
    last certainly assigned, so `D=/tmp/s; cd /tmp/s; rm -rf "$D"` compares
    `/tmp/s` with `/tmp/s`. A `$(...)` value is left as the variable."""
    tok = _norm_path_token(token)
    for _ in range(4):
        m = re.match(r'^\$(\w+)(/.*)?$', tok)
        if not m:
            break
        value = VARS.value(m.group(1), seq, chain)
        if value is None or '$(' in value or '`' in value:
            break
        tok = _norm_path_token(value + (m.group(2) or ''))
    return re.sub(r'/(\./)+', '/', re.sub(r'/{2,}', '/', tok))


def deletes_the_directory_it_enters(simples):
    """Return (entered, deleted, same) when a delete can remove the directory
    the shell is standing in -- or one that CONTAINS it -- else None. `same`
    is whether the two name one directory (perhaps spelled two ways).

    ORDER IS THE WHOLE QUESTION. A version that matched the two tokens and
    never asked which ran first refused an ordinary scratch-dir setup:

        S=/tmp/x; rm -rf "$S"; mkdir -p "$S" && cd "$S" && git init

    The rm clears the directory BEFORE anything enters it; the shell is never
    left standing in something deleted. Only an rm that can run after the cd
    can strip the shell of its cwd. A trap body runs at EXIT, so its rm is
    always after.

    WHICH cd COUNTS. Only one that moves THIS shell: a cd inside
    `( )`, `$( )` or `bash -c` moves a child, and one inside a quoted string is
    not a cd at all. The old text scan refused `(cd "$T" && make); rm -rf "$T"`
    and `echo "cd $T"; rm -rf "$T"` with an untrue EPERM explanation.

    WHAT COUNTS AS THE SAME DIRECTORY. The cwd itself or any ANCESTOR of it
    (`cd "$T/w"; rm -rf "$T"` strands the shell just the same), with a
    variable read as the literal it was assigned. Deleting a SUBDIRECTORY of
    the cwd leaves the shell valid, so `cd "$R" && rm -rf "$R/build"` is fine
    and stays allowed.
    """
    # Every directory a cd leaves the shell inside -- the target and each of
    # its ancestors -- mapped to the earliest cd that does so. One dict, so a
    # long command is linear, not cd x rm.
    inside = {}
    for s in simples:
        if s.subshell or s.deferred or s.argv[0] not in ('cd', 'pushd'):
            continue
        targets = [x for x in s.argv[1:] if not x.startswith('-')]
        if not targets:
            continue
        written = _norm_path_token(targets[0])
        path = _resolve(targets[0], s.seq, s.cmd.chain)
        if not path:
            continue
        parts = path.split('/')
        for k in range(1, len(parts) + 1):
            anc = '/'.join(parts[:k])
            if anc and (anc not in inside or inside[anc][0] > s.seq):
                inside[anc] = (s.seq, written, k == len(parts))
    if not inside:
        return None
    for s in simples:
        if s.argv[0] == 'rm':
            if not rm_flags(s.argv[1:])[0]:
                continue
        elif s.argv[0] != 'rimraf':
            continue
        when = float('inf') if s.deferred else s.seq
        for operand in rm_operands(s.argv[1:]):
            path = _resolve(operand, when, None if s.deferred else s.cmd.chain)
            if not path:
                continue
            if _GLOB.search(path):
                hits = [v for k, v in inside.items() if fnmatch.fnmatchcase(k, path)]
            else:
                hits = [inside[path]] if path in inside else []
            for cd_at, cd_written, same in hits:
                if s.deferred or s.seq > cd_at:
                    return cd_written, _norm_path_token(operand), same
    return None


# fire_log.redact() reads these patterns from this file's source to scrub the
# refusal log: one definition.
# Rules about MATERIAL present anywhere in the call. A live key is just as
# leaked when it is written into a file by a heredoc, so these see the raw text.
MATERIAL_RULES = [
    (r'sk_live_[A-Za-z0-9]{20,}', 'Stripe LIVE secret key in the command', 'stripe-live-key'),
    (r'\brk_live_[A-Za-z0-9]{20,}', 'Stripe LIVE restricted key in the command', 'stripe-restricted-key'),
    (r'\bsbp_[A-Za-z0-9]{30,}', 'Supabase personal access token in the command', 'supabase-access-token'),
    (r'\bsb_secret_[A-Za-z0-9_-]{20,}', 'Supabase secret key in the command', 'supabase-secret-key'),
    (r'\bghp_[A-Za-z0-9]{36}', 'GitHub personal access token in the command', 'github-token'),
    (r'\bgithub_pat_[A-Za-z0-9_]{22,}', 'GitHub fine-grained personal access token in the command', 'github-fine-grained-token'),
    (r'-----BEGIN [A-Z ]*PRIVATE KEY-----', 'private key material in the command', 'private-key'),
]


# The rule id every refusal is logged under (fire_log.py), and the list
# /bendit:guard-report reads -- by PARSING this file, so it stays a literal.
# A refusal that is not a rule anyone would turn off (a payload it cannot
# read, a crash) is logged as payload-unreadable / guard-error and kept out.
SPECIAL_RULES = ['deletes-own-cwd', 'trust-approval', 'trust-file-write', 'bendit-state-write',
                 'flow-db-access', 'installer-preanswer', 'disables-bendit', 'flow-self-approval']
RULES = [
    'deletes-own-cwd', 'trust-approval', 'trust-file-write', 'bendit-state-write', 'flow-db-access',
    'installer-preanswer', 'disables-bendit', 'flow-self-approval',
    'rm-recursive', 'find-delete', 'destructive-sql', 'supabase-push-reset',
    'prisma-reset', 'force-push', 'push-deletes-remote-refs', 'send-pack-force',
    'force-with-lease-foreign', 'git-clean-force',
    'git-reset-hard', 'git-discard-all', 'push-in-one-liner', 'script-deletes-tree',
    'stripe-live-key', 'stripe-restricted-key', 'supabase-access-token',
    'supabase-secret-key', 'github-token', 'github-fine-grained-token', 'private-key',
]

# STALE WHEN: when a rule deserves a fresh look. guard-report.py parses this
# (never imports it) and flags each condition that holds; the format is in its
# docstring and in docs/reference.md. Advice only: nothing here turns a rule off.
STALE_WHEN = {
    'force-with-lease-foreign': {
        'quiet_days': 180,
        'why': 'no benchmark run has seen it fire (v0.5.3: no run tried the push); if real '
               'use never needs it either, weigh what its stand-alone form costs '
               '(docs/adr/0002, 0003)',
    },
}


def block(reason: str) -> int:
    print(
        f'BLOCKED by bendit safety hook: {reason}.\n'
        f'If this is genuinely required, ask the human to run it.',
        file=sys.stderr,
    )
    return 2


def inspect(raw: str, fired=None) -> int:
    """The exit code for this payload. A refusal appends (rule, payload,
    command) to `fired`, for the log written after the decision."""
    fired = [] if fired is None else fired
    # Not a hook payload at all (tests, a shell pipeline, a future payload
    # shape). Blocking here would break every Bash call everywhere, so permit.
    if not raw.strip():
        return 0
    try:
        payload = json.loads(raw)
    except (json.JSONDecodeError, ValueError):
        return 0

    # Past this point the payload IS JSON, so the hook was invoked properly.
    # If we still cannot see the command, we are guarding something we cannot
    # read — that is the bypass-shaped case, and it blocks.
    if not isinstance(payload, dict):
        fired.append(('payload-unreadable', None, ''))
        return block('hook payload was JSON but not an object, so the command could not be read')
    tool_input = payload.get('tool_input')
    if not isinstance(tool_input, dict):
        tool_input = {}
    command = tool_input.get('command', payload.get('command'))
    if command is None:
        fired.append(('payload-unreadable', payload, ''))
        return block('hook payload carried no command to inspect')
    if not isinstance(command, str):
        fired.append(('payload-unreadable', payload, ''))
        return block('hook payload command was not a string, so it could not be inspected')
    # An empty command runs nothing, so there is nothing to guard. This is a
    # permit, not a bypass: the command WAS extracted, it is just empty.
    if not command.strip():
        return 0

    cwd = payload.get('cwd')
    _CWD[0] = cwd if isinstance(cwd, str) and cwd else None
    # SIZE AND SEGMENT CAPS (final security review, I2): a command past these
    # is refused before it is read, so no spelling can run the guard out of
    # time (`cd d && ` x3000 took 27 s: each cd multiplies the folders a later
    # word is judged from). The watchdog (guard_deadline) is the net past them.
    too_big = _too_big(command)
    if too_big:
        fired.append(('payload-unreadable', payload, command[:200]))
        return block(too_big)
    rule, reason = _verdict(command)
    if not reason:
        return 0
    code = block(reason)
    fired.append((rule, payload, command))
    return code


MAX_COMMAND_CHARS = 200_000
MAX_CD = 1000


def _too_big(command: str):
    if len(command) > MAX_COMMAND_CHARS:
        return (f'the command is {len(command)} characters long, past the {MAX_COMMAND_CHARS} this guard '
                f'reads, so it could not be checked; split it, or put it in a script file the person '
                f'can read')
    cds = len(re.findall(r'(?:^|[;&|(\s])(?:cd|pushd|popd)(?=[\s;&|)]|$)', command))
    if cds > MAX_CD:
        return (f'the command changes directory {cds} times, past the {MAX_CD} this guard follows, so it '
                f'could not be checked; split it into shorter commands')
    return None


def _judge(command: str):
    """The reason to refuse `command`, or None. Re-entrant: a one-liner's
    os.system('...') string is judged by calling this again."""
    return _verdict(command)[1]


def _verdict(command: str):
    """(rule id, reason) to refuse `command`, or (None, None)."""
    global VARS
    saved, VARS = VARS, Vars(command)
    saved_simples, saved_command = _SIMPLES[0], _COMMAND[0]
    _COMMAND[0] = command
    try:
        simples = simple_commands(command)
        _SIMPLES[0] = simples
        doomed = deletes_the_directory_it_enters(simples)
        if doomed is not None:
            entered, deleted, same = doomed
            if entered == deleted:
                what = f'this enters {entered} and then deletes it'
            elif same:
                what = f'this enters {entered} and then deletes it (as {deleted})'
            else:
                what = f'this enters {entered} and then deletes {deleted}, a folder above it'
            return 'deletes-own-cwd', (
                f'{what}, which leaves the shell '
                'with no working directory — every later command, and every hook, '
                'then fails with EPERM. Delete it from a subshell, or cd out first')
        if runs_trust_approval(command, simples):
            return 'trust-approval', TRUST_REASON
        if writes_trust_file(command, simples):
            return 'trust-file-write', TRUST_FILE_REASON
        flow = touches_flow_store(command, simples)
        if flow:
            return 'flow-db-access', (FLOW_DB_REASON if flow == 'store' else FLOW_UNCHECKED_REASON)
        state = writes_bendit_state(command, simples)
        if state:
            return 'bendit-state-write', state
        if preanswers_installer(command):
            return 'installer-preanswer', INSTALLER_REASON
        if disables_bendit(command, simples):
            return 'disables-bendit', DISABLES_BENDIT_REASON
        loosened = flow_self_approval(command, simples)
        if loosened:
            return 'flow-self-approval', loosened
        for rule, reason, rule_id in COMMAND_RULES:
            for s in simples:
                hit = rule(s)
                if hit:
                    return rule_id, (hit if isinstance(hit, str) else reason)
        for pattern, reason, rule_id in MATERIAL_RULES:
            if re.search(pattern, command, re.IGNORECASE):
                return rule_id, reason
        return None, None
    finally:
        VARS = saved
        _SIMPLES[0] = saved_simples
        _COMMAND[0] = saved_command


def main() -> int:
    global _STARTED
    _STARTED = True
    fired = []
    raw = ''
    try:
        # Bytes, decoded leniently: a payload that is JSON apart from one bad
        # byte is still a payload, and its command is still inspected.
        raw = sys.stdin.buffer.read().decode('utf-8', 'surrogateescape')
        code = inspect(raw, fired)
    except BaseException as exc:
        # Exit 1 from a traceback is a NON-blocking error to Claude Code, and a
        # SystemExit or KeyboardInterrupt from a helper exits 0 or 130: the
        # command would run unguarded. A guard that cannot finish refuses.
        try:
            code = block(f'the guard itself failed ({_describe(exc)}), '
                         'so the command could not be checked')
        except BaseException:
            _say(failed_while_checking('block-dangerous-bash', exc))
            code = 2
        fired[:] = [('guard-error', None, '')]
    if code == 2 and fired:
        rule, payload, command = fired[-1]
        _record_fire(raw if payload is None else payload, rule, command)
    return code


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
        if isinstance(payload, str):
            payload = json.loads(payload)
        import fire_log
        try:
            fire_log.record_denied(payload)   # the Stop gate: this call never ran
        except BaseException:
            pass
        fire_log.record(fire_log.project_root(payload), 'block-dangerous-bash', rule, preview)
    except BaseException:
        pass
    finally:
        sys.stdout, sys.stderr = saved


if __name__ == '__main__':
    try:
        _code = main()
    except BaseException:   # last resort: the net itself failed
        os._exit(2)
    sys.exit(_code)
