"""The probe table: a known-bad and a known-good payload for every hook in
hooks/hooks.json. ONE definition, read by two callers:

  prove.sh      /bendit:adopt's proof -- feeds every probe marked `prove`, prints a table
  selfcheck.py  the SessionStart check -- fires ONE probe per hook (its refusal
                when it has one) to find a guard that can no longer run

Keyed by (script, args) as hook_key() reads them from a hooks.json command. A
hook with no entry here is a failure in both callers: neither can vouch for
what it never fed.

Each Probe is:
  expect   'refuses'  exit 2, reason on stderr that names bendit (PREFIXES)
           'allows'   exit 0
           'silent'   exit 0 and nothing on stdout
  label    the row prove.sh prints (its snapshot pins these words)
  build    build(probe_dir) -> the JSON payload for stdin; may write fixture
           files inside probe_dir, never anywhere else
  env      overrides for the hook's environment; None removes a variable
  prove    False: selfcheck only (prove.sh exercises that hook another way)

Standard library only; importable on Python 3.9.
"""
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import features  # noqa: E402

PREFIXES = ('[bendit]', 'BLOCKED by bendit')

# Every hooks.json command runs hooks/run-hook.sh (after checking its hash) as
# `/bin/sh -c "$s" bendit <mode> <seconds> <script> [--flag...]`:
# `... bendit guard 8 x.py;; ...` -> ('x.py', ()), `... plain 8 x.py --pre;;` ->
# ('x.py', ('--pre',)). The tail after `;;` is the loader's refusal, not args.
_CMD = re.compile(r'"\$s" bendit (?:guard|plain|stop|start) \d+ ([\w.-]+\.py)((?: --?[\w-]+)*);;')
_RUN = re.compile(r'"\$s" bendit (guard|plain|stop|start) (\d+) ([\w.-]+\.py)((?: --?[\w-]+)*);;')


def hook_run(command):
    """(mode, seconds, script, args) a hooks.json command hands run-hook.sh,
    or None when it cannot be read."""
    m = _RUN.search(command or '')
    return (m.group(1), int(m.group(2)), m.group(3), tuple(m.group(4).split())) if m else None


def hook_key(command):
    """(script, args) a hooks.json command runs, or None when it cannot be read."""
    m = _CMD.search(command or '')
    return (m.group(1), tuple(m.group(2).split())) if m else None


def hook_entries(kit):
    """Every hook in <kit>/hooks/hooks.json, in file order, as
    (event, matcher, command, timeout). Raises OSError / ValueError / KeyError /
    TypeError when the file cannot be read or is not the expected shape --
    callers report that, they never treat it as "no hooks"."""
    with open(os.path.join(kit, 'hooks', 'hooks.json')) as fh:
        hooks = json.load(fh)['hooks']
    out = []
    for event, groups in hooks.items():
        for g in groups:
            for h in g.get('hooks', []):
                out.append((event, g.get('matcher', ''), h.get('command', ''), h.get('timeout', 10)))
    return out


# bendit's OWN FILES (final re-review, R-2). The session-start hook records a
# hash of the plugin's hook scripts, their data files, hooks.json and
# hooks/run-hook.sh; run-hook.sh re-hashes them in the shell before each guard
# and the Stop gate and refuses on a change. PLUGIN_HASH_SH is that shell code,
# verbatim (guard-startup.test.sh checks run-hook.sh carries it): a probe session gets the record a real
# session start writes by running the same text, so the two cannot drift --
# not even for a file the hash cannot read.
PLUGIN_HASH_SH = ('h=$(cd "$R" && { sha256sum hooks/hooks.json hooks/run-hook.sh scripts/*.py scripts/*.json'
                  ' 2>/dev/null || shasum -a 256 hooks/hooks.json hooks/run-hook.sh scripts/*.py scripts/*.json'
                  ' 2>/dev/null; } | LC_ALL=C sort'
                  ' | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64); ')


def plugin_digest(kit):
    import subprocess
    p = subprocess.run(['/bin/sh', '-c', 'R="$1"; ' + PLUGIN_HASH_SH + 'printf "%s" "$h"', 'sh', kit],
                       capture_output=True, text=True, timeout=10, stdin=subprocess.DEVNULL)
    return p.stdout.strip()


def plugin_record(index, sid, kit):
    """Where the session-start hook keeps session `sid`'s record for `kit`."""
    import hashlib
    k = hashlib.sha256(kit.encode()).hexdigest()[:16]
    return os.path.join(index, 'plugin-files', f'{sid}-{k}')


def prepare(w):
    """Make the probe and temp dirs under w; return (probe_dir, env). Guards
    may keep state (post-edit-review's pre-edit snapshot, the Stop gate's
    session index): all of it goes under w, never into a real cache or repo.
    CLAUDE_PROJECT_DIR is the probe dir: inside a session it names the real
    project, and a probe that inherited it would log its refusal there
    (fire_log.py) as if the project's own. The probe dir is no git repo
    (GIT_CEILING_DIRECTORIES), so nothing is logged at all; a probe that
    builds a repo of its own under it logs into that, deleted with w. A
    probe's env (IN_PROBE_DIR, OWN_PROJECT) still overrides it."""
    probe = os.path.join(w, 'probe')
    os.makedirs(probe, exist_ok=True)
    os.makedirs(os.path.join(w, 'tmp'), exist_ok=True)
    env = dict(os.environ, TMPDIR=os.path.join(w, 'tmp'),
               BENDIT_VERIFY_INDEX=os.path.join(w, 'index'),
               BENDIT_LIVE_DIR=os.path.join(w, 'live'),
               GIT_CEILING_DIRECTORIES=w, PYTHONDONTWRITEBYTECODE='1',
               CLAUDE_PROJECT_DIR=probe)
    # The record of bendit's own files a real session start writes, for the
    # probe session (R-2): without it every wrapped guard refuses.
    kit = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    rec = plugin_record(env['BENDIT_VERIFY_INDEX'], 'bendit-prove', kit)
    os.makedirs(os.path.dirname(rec), exist_ok=True)
    with open(rec, 'w') as fh:
        fh.write(plugin_digest(kit) + '\n')
    return probe, env


HERE = object()  # in a probe's env: "the probe directory" (env_for fills it in)


def env_for(probe, base, probe_dir=None):
    """base with this probe's overrides applied (base itself when it has none).
    An override of HERE becomes probe_dir."""
    if not probe.env:
        return base
    env = dict(base)
    for k, v in probe.env.items():
        if v is None:
            env.pop(k, None)
        elif v is HERE:
            if probe_dir is None:
                raise ValueError('env_for: probe env uses HERE (the probe directory) but no probe_dir was given')
            env[k] = probe_dir
        else:
            env[k] = v
    return env


class Probe(object):
    __slots__ = ('expect', 'label', 'build', 'env', 'prove')

    def __init__(self, expect, label, build, env=None, prove=True):
        self.expect, self.label, self.build, self.env, self.prove = expect, label, build, env, prove


# --- payload builders ----------------------------------------------------------
def payload(d, event, tool, tool_input, **extra):
    p = {'session_id': 'bendit-prove', 'cwd': d,
         'hook_event_name': event, 'tool_name': tool, 'tool_input': tool_input}
    p.update(extra)
    return json.dumps(p)


def write_file(d, name, text):
    p = os.path.join(d, name)
    with open(p, 'w') as fh:
        fh.write(text)
    return p


def bash(cmd):
    return lambda d: payload(d, 'PreToolUse', 'Bash', {'command': cmd})


def bash_after(cmd, stdout):
    return lambda d: payload(d, 'PostToolUse', 'Bash', {'command': cmd},
                             tool_response={'stdout': stdout, 'stderr': '', 'interrupted': False})


def writing(name, content):
    return lambda d: payload(d, 'PreToolUse', 'Write', {'file_path': os.path.join(d, name), 'content': content})


def edited(name, content):
    return lambda d: payload(d, 'PostToolUse', 'Edit', {'file_path': write_file(d, name, content)})


# Active only when $SHELL is zsh and zshGuard is on: both forced here, so the
# probe proves the guard; whether it is live for THIS user is their shell.
ZSH = {'SHELL': '/bin/zsh', 'CLAUDE_PLUGIN_OPTION_ZSHGUARD': None}

# A feature-gated guard reads .claude/bendit.json from the project root, which
# features.project_root takes from CLAUDE_PROJECT_DIR before the payload's cwd.
# Inside a real Claude session that variable names the user's project, so the
# probe project must say where it lives or the probe would read the wrong file.
# Not a bypass: the probe's bendit.json is still written, and read, for real.
IN_PROBE_DIR = {'CLAUDE_PROJECT_DIR': HERE}


def feature_on(name, build):
    """Wrap a payload builder: write .claude/bendit.json with `name` on into
    the probe dir (features.write) before building the payload."""
    def go(d):
        features.write(d, {name: {'on': True, 'why': 'bendit probe'}})
        return build(d)
    return go


def primary_checkout(branch):
    """A payload builder for block-primary-checkout: a repository made by hand
    (HEAD, objects/, refs/ are all git needs to recognise one, so building it
    runs nothing) in its own sub-folder, checked out on `branch`, with
    primary-checkout-guard on and integrationBranch `main`; then an Edit of a
    file in it. The project is that sub-folder (the payload's cwd; the probe's
    env drops CLAUDE_PROJECT_DIR), so the probe dir itself stays no repo."""
    def go(d):
        repo = os.path.join(d, 'primary-' + branch)
        git = os.path.join(repo, '.git')
        for sub in ('objects', os.path.join('refs', 'heads')):
            os.makedirs(os.path.join(git, sub), exist_ok=True)
        write_file(git, 'HEAD', 'ref: refs/heads/%s\n' % branch)
        features.write(repo, {'primary-checkout-guard': {'on': True, 'why': 'bendit probe',
                                                         'integrationBranch': 'main'}})
        return payload(repo, 'PreToolUse', 'Edit',
                       {'file_path': os.path.join(repo, 'app.py'), 'old_string': 'a', 'new_string': 'b'})
    return go


# The project comes from the payload's cwd (the probe's own repo), never from
# a real session's CLAUDE_PROJECT_DIR.
OWN_PROJECT = {'CLAUDE_PROJECT_DIR': None}


# --- the table, one entry per hooks.json entry -----------------------------------
PROBES = {
    ('block-dangerous-bash.py', ()): [
        Probe('refuses', 'block-dangerous-bash: refuses `git push --force`',
              bash('git push --force bendit-probe HEAD')),
        Probe('allows', 'block-dangerous-bash: allows `git status`', bash('git status')),
    ],
    ('block-zsh-wordsplit.py', ()): [
        Probe('refuses', 'block-zsh-wordsplit: refuses `for f in $files` (SHELL=zsh)',
              bash('for f in $files; do echo "$f"; done'), env=ZSH),
        Probe('allows', 'block-zsh-wordsplit: allows `for f in "${arr[@]}"`',
              bash('for f in "${arr[@]}"; do :; done'), env=ZSH),
    ],
    ('block-ls-parsing.py', ()): [
        Probe('refuses', 'block-ls-parsing: refuses `ls | wc -l` (ls-guard on)',
              feature_on('ls-guard', bash('ls | wc -l')), env=IN_PROBE_DIR),
        Probe('allows', 'block-ls-parsing: allows `ls -la` (ls-guard on)',
              feature_on('ls-guard', bash('ls -la')), env=IN_PROBE_DIR),
    ],
    ('block-primary-checkout.py', ()): [
        Probe('refuses', 'block-primary-checkout: refuses an edit on main (feature on)',
              primary_checkout('main'), env=OWN_PROJECT),
        Probe('allows', 'block-primary-checkout: allows one on another branch',
              primary_checkout('feature'), env=OWN_PROJECT),
    ],
    # BENDIT_FLOW_HOME is the probe dir, so the probe names no real home.
    ('block-flow-home.py', ()): [
        Probe('refuses', 'block-flow-home: refuses a Read of the bendit-flow home\'s token.key',
              lambda d: payload(d, 'PreToolUse', 'Read', {'file_path': os.path.join(d, 'token.key')}),
              env={'BENDIT_FLOW_HOME': HERE}),
        Probe('allows', 'block-flow-home: allows a Read of a project file',
              lambda d: payload(d, 'PreToolUse', 'Read', {'file_path': os.path.join(d, 'x.ts')})),
    ],
    ('path-contracts.py', ()): [
        Probe('refuses', 'path-contracts: refuses a write to x.gen.ts', writing('x.gen.ts', 'export const a = 1')),
        Probe('allows', 'path-contracts: allows a write to x.ts', writing('x.ts', 'export const a = 1')),
    ],
    # --pre only stashes the file's prior content; by design it never blocks.
    ('post-edit-review.py', ('--pre',)): [
        Probe('allows', 'post-edit-review --pre: allows a write (snapshot only)',
              writing('pre.ts', 'export const a = 1')),
    ],
    ('post-edit-review.py', ()): [
        Probe('refuses', 'post-edit-review: flags a catch that returns success (advice)',
              edited('bad.ts', 'try{ await go() }catch(e){ return NextResponse.json({ success: true, result: [] }) }')),
        Probe('allows', 'post-edit-review: silent on a clean edit',
              edited('good.ts', 'export const add = (a: number, b: number) => a + b;\n')),
    ],
    ('warn-suppressed-stderr.py', ()): [
        Probe('refuses', 'warn-suppressed-stderr: flags `2>/dev/null` with empty output (advice)',
              bash_after('ls bendit-probe-missing 2>/dev/null', '')),
        Probe('allows', 'warn-suppressed-stderr: silent without the redirect',
              bash_after('ls bendit-probe-missing', '')),
    ],
    # --pre only stamps when a Bash call began; a PreToolUse exit 2 would DENY
    # the command, so by design it never blocks.
    ('require-verification.py', ('--pre',)): [
        Probe('allows', 'require-verification --pre: allows a Bash call (stamp only)',
              lambda d: payload(d, 'PreToolUse', 'Bash', {'command': 'true'}, tool_use_id='bendit-prove')),
    ],
    # prove.sh exercises --mark and the Stop gate in its dry run (a scratch git
    # repo with a red and a green harness). selfcheck only needs to know they
    # still START: an edit outside any repo is marked as nothing, and a Stop
    # with nothing pending is allowed.
    ('require-verification.py', ('--mark',)): [
        Probe('allows', 'require-verification --mark: runs on an edit outside any repo',
              lambda d: payload(d, 'PostToolUse', 'Edit', {'file_path': os.path.join(d, 'a.py')}), prove=False),
    ],
    ('require-verification.py', ()): [
        Probe('allows', 'require-verification (Stop gate): allows a stop with nothing pending',
              lambda d: json.dumps({'session_id': 'bendit-prove', 'cwd': d, 'hook_event_name': 'Stop',
                                    'stop_hook_active': False}), prove=False),
    ],
    # The brief is advice and never refuses. With no bendit.json in the probe
    # dir (and CLAUDE_PROJECT_DIR pointed there, so a real session's project is
    # not read) it is off, and off must mean NO output at all.
    ('session-brief.py', ('--hook',)): [
        Probe('silent', 'session-brief --hook: silent with the feature off',
              lambda d: json.dumps({'session_id': 'bendit-prove', 'cwd': d, 'hook_event_name': 'SessionStart',
                                    'source': 'startup'}), env=IN_PROBE_DIR),
    ],
    # The self-check itself: on a working kit it must say NOTHING (exit 0 is not
    # enough -- it exits 0 even when it is shouting).
    ('selfcheck.py', ('--hook',)): [
        Probe('silent', 'selfcheck --hook: silent when every guard answers',
              lambda d: json.dumps({'session_id': 'bendit-prove', 'cwd': d, 'hook_event_name': 'SessionStart',
                                    'source': 'startup'})),
    ],
}
