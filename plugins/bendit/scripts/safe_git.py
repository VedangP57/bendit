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

NOT COVERED (documented): a repo-configured clean/smudge FILTER
(`filter.<name>.clean` + .gitattributes) still runs when git re-hashes a
file it cannot trust by its stat data, and git itself is found on PATH.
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


def argv(*args, read_hooks_path: bool = False) -> list:
    """['git', <hardening>, *args]. read_hooks_path: for a caller that must
    READ the repo's own core.hooksPath (the push guard lists where the push's
    hooks live) -- the override is left out; such a caller runs only commands
    that run no hook (rev-parse, config, for-each-ref, cherry, log)."""
    h = HARDENED if not read_hooks_path else tuple(
        x for i, x in enumerate(HARDENED)
        if x != 'core.hooksPath=/dev/null' and not (x == '-c' and HARDENED[i + 1] == 'core.hooksPath=/dev/null'))
    return ['git', *h, *args]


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
