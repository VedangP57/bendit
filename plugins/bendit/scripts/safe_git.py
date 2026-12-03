"""safe_git -- how every bendit hook runs git.

A hook runs git INSIDE the person's repo, and a repo's config can make git run
a program: `core.fsmonitor` (run on every `git status`), `core.hooksPath` and
the hooks under .git/hooks, an external diff (`diff.external`, a diff driver's
`command`) and a textconv. The agent can write that config (`git config
core.fsmonitor ./x`), so without this a bendit hook executed a program the
agent chose -- one that killed the hook's own --mark, and the edits of that
call were never recorded (final security review, C1).

Every hook git call goes through argv()/env() here:

  * `-c core.fsmonitor=false -c core.untrackedCache=false` -- no fsmonitor
    program; `-c core.hooksPath=/dev/null` -- no hook;
    `-c diff.external=` and `--no-ext-diff --no-textconv` on the diff-like
    commands that take them (the caller adds those; see NO_EXT) -- no diff
    program. A `-c` on the command line outranks every config file, and git
    passes it on to the git processes it starts (submodules included).
  * GIT_CONFIG_NOSYSTEM=1 -- the machine-wide config is not read.
    GIT_OPTIONAL_LOCKS=0 -- a read never rewrites the index.
    GIT_TERMINAL_PROMPT=0 -- git never waits on a terminal.
  * The global config (~/.gitconfig) IS still read: it holds the person's
    core.excludesFile (what `git status` must not list) and the url rules a
    push check must apply, and the program-running keys in it are overridden
    by the `-c` above. Callers that only read refs may pass no_global=True.

  * NO FILTER DRIVER. A clean/smudge/process filter (`filter.<name>.*` in
    any config git reads, named by a .gitattributes line) is a program git
    runs when it re-hashes a file it cannot trust by its stat data -- inside
    the hook's own `git status`. One the agent configured rewrote the
    approval list during --mark and approved its own harness (final
    re-review, R-1). So before a call that can touch file content, argv()
    lists every configured filter name (`git config --get-regexp`, which runs
    nothing) and passes `-c filter.<n>.clean= -c filter.<n>.smudge=
    -c filter.<n>.process= -c filter.<n>.required=false` for each: an empty
    command is no filter, and git passes `-c` on to every git it starts.
    `status` also gets `--ignore-submodules=all`: a submodule's own config
    could name filters this list never saw, and the gate never marks a file
    inside a submodule from the superproject's status anyway. When the list
    cannot be read, or a name cannot be written as `-c`, argv() returns a
    git command that fails at once -- the caller's "git could not answer"
    path (uncertain, fails closed), never a call with a filter live.

NOT COVERED (documented): git itself is found on PATH.
"""
from __future__ import annotations

import os

HARDENED = (
    '-c', 'core.fsmonitor=false',
    '-c', 'core.untrackedCache=false',
    '-c', 'core.hooksPath=/dev/null',
    '-c', 'diff.external=',
)

# Options for diff-family commands (diff, log -p, show): never an external
# diff program, never a textconv filter.
NO_EXT = ('--no-ext-diff', '--no-textconv')

# Environment a repo or a parent process might set that changes which config
# or which repository git reads. Hooks inherit Claude Code's environment, not
# the agent's shell's, but a stray value must not widen what runs.
_DROP = ('GIT_CONFIG', 'GIT_CONFIG_PARAMETERS', 'GIT_CONFIG_COUNT', 'GIT_EXTERNAL_DIFF',
         'GIT_EXEC_PATH', 'GIT_ASKPASS', 'SSH_ASKPASS', 'GIT_PAGER', 'PAGER')


# Commands that never read a file's content through a filter: no list needed.
_NO_CONTENT = frozenset({'rev-parse', 'config', 'show-ref', 'symbolic-ref', 'var'})
# A git command that fails at once (unknown option, exit 129): what argv()
# returns when the filter names cannot be known.
FAIL_CLOSED = ['git', '--bendit-could-not-switch-off-git-filters']
_FILTERS: dict = {}


def _target(args, cwd):
    """(the directory git will run in, the subcommand, its index) for an
    argv's args."""
    d = cwd if cwd is not None else os.getcwd()
    i = 0
    while i < len(args):
        a = args[i]
        if a == '-C' and i + 1 < len(args):
            d = os.path.join(d, args[i + 1])
            i += 2
        elif a == '-c' and i + 1 < len(args):
            i += 2
        elif isinstance(a, str) and a.startswith('-'):
            i += 1
        else:
            return d, a, i
    return d, None, None


def filter_names(d: str):
    """Every filter name configured for git run in `d` (repo, worktree,
    global, system and included config, and GIT_CONFIG_* -- the widest set
    any hook call reads), or None when git could not say. Reading config
    runs no program."""
    key = os.path.realpath(d)
    if key in _FILTERS:
        return _FILTERS[key]
    import subprocess
    names = None
    try:
        p = subprocess.run(['git', '-C', d, *HARDENED, 'config', '--null', '--name-only',
                            '--get-regexp', r'^filter\.'],
                           capture_output=True, timeout=3, stdin=subprocess.DEVNULL,
                           env=env(keep_system=True, keep_config_env=True))
        if p.returncode in (0, 1):     # 1: no key matched
            names = set()
            for k in os.fsdecode(p.stdout).split('\0'):
                if k.lower().startswith('filter.') and k.count('.') >= 2:
                    names.add(k[len('filter.'):k.rindex('.')])
    except (OSError, subprocess.SubprocessError):
        names = None
    _FILTERS[key] = None if names is None else sorted(names)
    return _FILTERS[key]


def no_filters(names) -> list:
    """The `-c` options that switch each filter in `names` off, or None when a
    name cannot be passed as a `-c` key."""
    out: list = []
    for n in names:
        if not n or any(c in n for c in '=\n\0'):
            return None
        for k, v in (('clean', ''), ('smudge', ''), ('process', ''), ('required', 'false')):
            out += ['-c', f'filter.{n}.{k}={v}']
    return out


def argv(*args, read_hooks_path: bool = False, cwd=None) -> list:
    """['git', <hardening>, *args]. read_hooks_path: for a caller that must
    READ the repo's own core.hooksPath (the push guard lists where the push's
    hooks live) -- the override is left out; such a caller runs only commands
    that run no hook (rev-parse, config, for-each-ref, cherry, log). cwd: the
    directory the caller runs git in (default: this process's), so the
    filters of THAT repo are switched off."""
    h = HARDENED if not read_hooks_path else tuple(
        x for i, x in enumerate(HARDENED)
        if x != 'core.hooksPath=/dev/null' and not (x == '-c' and HARDENED[i + 1] == 'core.hooksPath=/dev/null'))
    d, sub, at = _target(args, cwd)
    if sub in _NO_CONTENT:
        return ['git', *h, *args]
    names = filter_names(d)
    off = None if names is None else no_filters(names)
    if off is None:
        return list(FAIL_CLOSED)
    args = list(args)
    if sub == 'status':
        args.insert(at + 1, '--ignore-submodules=all')
    return ['git', *h, *off, *args]


def env(base=None, no_global: bool = False, keep_system: bool = False,
        keep_config_env: bool = False) -> dict:
    """The environment for a hook's git call. keep_system: for a caller that
    must see every config file git would read for a push (url rules, the
    files a push reads). keep_config_env: for the push guard, which must read
    config exactly as the push will (GIT_CONFIG_COUNT/KEY/VALUE and
    GIT_CONFIG_PARAMETERS included). Either way the program-running keys are
    overridden by the -c options of argv(), which outrank them."""
    e = dict(os.environ if base is None else base)
    for k in list(e):
        if keep_config_env and k.startswith('GIT_CONFIG'):
            continue
        if k in _DROP or k.startswith('GIT_CONFIG_KEY_') or k.startswith('GIT_CONFIG_VALUE_'):
            del e[k]
    if not keep_system:
        e['GIT_CONFIG_NOSYSTEM'] = '1'
    e['GIT_OPTIONAL_LOCKS'] = '0'
    e['GIT_TERMINAL_PROMPT'] = '0'
    e['GIT_PAGER'] = 'cat'
    if no_global:
        e['GIT_CONFIG_GLOBAL'] = os.devnull
    return e
