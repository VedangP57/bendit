#!/usr/bin/env python3
"""Refuse to end a turn that edited code without verifying it.

Commands are guidance: nothing makes the model run /bendit:verify, and
guidance alone is followed inconsistently. A Stop hook is the only place in
Claude Code that can actually require something -- exit 2 refuses the stop and
the reason goes back to the model.

WHAT VERIFIES A REPO, in order:
  1. a `verified` stamp newer than the edits (scripts/verify.sh writes it) --
     but never one a TOOL CALL wrote, /bendit:verify's included: the gate
     skips such a stamp and so runs the approved harness (3) itself (THE
     TAMPER CHECK);
  2. a skip note newer than the edits, with a one-line reason (shown to the user);
  3. `.claude/verify-harness` in the project: a command the gate RUNS, exit 0
     verifying the change and anything else refusing the stop -- but only once
     a PERSON approved that exact file for that repo (`--trust`, below);
  4. otherwise the gate asks for a harness it can run: `.claude/verify-harness`
     (/bendit:adopt --detailed writes one), or for a recorded reason. It does
     not send the agent to /bendit:verify, whose stamp alone cannot end a turn.
  Before (1) or (3) is accepted: when the changes hold production code AND a
  new test file, each new test must have been seen FAILING earlier this
  session (RED EVIDENCE), or the stop is refused; a skip (2) still ends it.

Modes:
  --trust [repo]  for a PERSON at a terminal: show the repo's harness and, on y,
           approve it (see WHO MAY MAKE THE GATE RUN A COMMAND). No TTY, no approval.
  --pre    PreToolUse(Bash): stamp when this call began (never blocks)
  --mark   PostToolUse(Edit|Write|MultiEdit|Bash), and PostToolUseFailure for the
           same tools: record that code changed, in the repo that holds the
           file, and index that repo under the session. A FAILED Edit/Write
           marks nothing (it wrote nothing); a failed shell call is judged like
           one that succeeded.
           A Bash call's changed-file list is a working-tree diff, so files
           another session wrote are dropped on evidence -- see this_call()
  (none)   Stop: block if code changed in ANY repo this session marked and
           nothing verified it since

Escaping is deliberately possible but never silent: the model writes a one-line
reason into the skip file, and that reason is shown to the user. A gate you
cannot escape gets disabled; a gate whose bypass is invisible is theatre.

The same holds for the let-through the gate grants on its own. A Stop that
arrives with `stop_hook_active` (a Stop hook -- this gate, or another such as
bendit-flow's -- already refused this turn) is refused again only on PROGRESS:
something was marked since this gate's last refusal this turn, or it has not
refused yet; and never more than REFUSAL_CAP (3) times a turn, so a session
that cannot verify is not trapped in a loop. Any other such stop is let
through -- shown to the user and recorded (let-through-<sid>, which
session-brief counts), never waved through in silence.

Every allowed stop that rests on something anyone could write by hand is
SAID to the person: a `verified` stamp written outside any tool call
("verified by /bendit:verify at <time>"),
and a pending list that vanished with no verification or skip since the last
edit ("pending marks were removed by hand" -- a marks log outside the repo
remembers what was marked).

DELIBERATE-EVASION GAPS, known and accepted. The gate stops an agent that is
hasty, not one set on lying. Its state files -- .claude/.bendit-state/*, the
--pre stamps, the marks log, the refusal record and trusted-harnesses.json --
are guarded: path-contracts.py refuses an Edit/Write to them and
block-dangerous-bash.py (rule bendit-state-write, and trust-file-write) a shell
write that names them; skipped-<sid>, the sanctioned escape, stays writable.
That guard reads command TEXT, so these ways to lie remain:
  - a write the command line does not name: a path built inside a script or
    program, or held in a variable set by an earlier Bash call. It can forge
    the --pre stamp (every file the call wrote then looks untouched), or
    delete the marks log with pending (the hand removal is not detected). A
    `verified` stamp it writes during the call is not taken as proof (THE
    TAMPER CHECK); one a background job writes after the call has returned is
    (the person is shown the stamp and its time);
  - approving a harness by answering --trust through a fake terminal
    (`script`) from a background job that writes after its call returned;
    written during a call, the approval is put back (THE TAMPER CHECK), and
    the Bash guard refuses `--trust` in the spellings it can read.

CHANNELS. A refusal is exit 2 with the reason on stderr: that is the documented
block (`decision: "block"`, the reason handed back to the model). Anything said
while ALLOWING the stop -- a skip reason, which harness verified the change, a
let-through -- is printed as JSON `{"systemMessage": ...}` on stdout with exit 0,
because stderr on exit 0 reaches nobody in an ordinary session.

FAILS CLOSED. A crash in the Stop gate refuses the stop (exit 2, reason on
stderr) unless the stop arrives with `stop_hook_active` (some Stop hook -- this
gate or another, such as bendit-flow's -- already refused this turn): then it is
let through, said to the person and recorded in let-through-<sid> like any
let-through, so a broken gate cannot trap the session. A refusal record the
gate cannot use (a folder, a link, unreadable, unwritable) is tampering: the
gate refuses and tells the person to remove it. A crash in --mark is said on
stderr with exit 2, so the agent knows the edit may be unrecorded.

Environment: BENDIT_HARNESS_TIMEOUT (seconds, the declared-harness budget),
BENDIT_VERIFY_INDEX (directory of the per-session repo index and marks log;
default ${XDG_CACHE_HOME:-~/.cache}/bendit/verify-sessions), BENDIT_CONFIG_DIR
(where trusted-harnesses.json lives; default ${XDG_CONFIG_HOME:-~/.config}/bendit).
"""
from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import shlex
import signal
import subprocess
import sys
# Never read compiled code (final re-review 2, N-2): a .pyc in the plugin's
# __pycache__ or any cache folder is not covered by the hash of bendit's own
# files, so one planted with the source's mtime and size ran in place of it.
# Every module imported from here on is compiled from its (hashed) source.
sys.dont_write_bytecode = True
sys.pycache_prefix = '/dev/null/bendit'
import tempfile
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import safe_git  # noqa: E402 -- every hook git call is hardened (C1)


# What counts as code. Deliberately broad: a narrower list (once just the JS/TS
# family plus .sql) exempted every Python or shell edit -- including this gate
# and the guards beside it -- from the gate.
CODE = {
    '.ts', '.tsx', '.mts', '.cts', '.js', '.jsx', '.mjs', '.cjs',
    '.vue', '.svelte', '.astro',
    '.sql',
    '.py', '.sh', '.bash', '.zsh',
    '.go', '.rs', '.rb', '.php', '.java', '.kt', '.kts', '.swift', '.dart',
    '.c', '.h', '.cc', '.cpp', '.hpp', '.m', '.mm', '.cs',
    '.prisma',
    # Styles and pages are compiled into a web build (PostCSS/Tailwind/Sass,
    # Vite's index.html entry): a bad edit breaks the build or the page the
    # person sees. Marked, at the cost of gating a pure style tweak too.
    '.css', '.scss', '.sass', '.less', '.html', '.htm',
}
# Files with no telling extension that still break a build when edited in a
# hurry. Lockfiles are included: a lockfile change IS a dependency change --
# it alters what installs and runs with no source diff at all -- and the
# git-moved filter already drops one a pull or a checkout brought in.
BUILD_FILES = {
    'package.json',
    'pnpm-lock.yaml', 'package-lock.json', 'npm-shrinkwrap.json', 'yarn.lock',
    'bun.lock', 'bun.lockb', 'Cargo.lock', 'poetry.lock', 'uv.lock',
    'Pipfile.lock', 'Gemfile.lock', 'composer.lock', 'go.sum',
    'compose.yaml', 'compose.yml',
}
# Generated or vendored trees, matched against the path RELATIVE TO THE REPO.
# Matching any absolute path component skipped a whole repo that happened to sit
# under a directory called `build`.
#
# node_modules is never source, at any depth. The output dirs are output only
# WHERE OUTPUT LIVES: at the repo root, or beside a package manifest (a
# monorepo's packages/web/dist/). Skipping them anywhere lost real source --
# src/build/gen.ts was never gated.
OUTPUT_DIRS = {'.next', 'dist', 'build'}
MANIFESTS = ('package.json', 'pyproject.toml', 'setup.py', 'Cargo.toml', 'go.mod')


def _shebang(path) -> bool:
    try:
        with open(path, 'rb') as fh:
            return fh.read(2) == b'#!'
    except FileNotFoundError:
        return True       # deleted: cannot look, and a lost mark is the bad direction
    except OSError:
        return False


def wanted(parts: tuple, path) -> bool:
    """Is a file with these path parts worth verifying? Judged on the parts
    alone, so it works on an absolute path (the cheap pre-filter in mark(),
    a superset) and on a repo-relative one (the real decision, in _place)."""
    if not parts:
        return False
    name = parts[-1]
    suffix = Path(name).suffix
    if suffix in CODE or name in BUILD_FILES:
        return True
    if name.startswith('Dockerfile') or name.endswith('.dockerfile'):
        return True
    if name.startswith('docker-compose') and suffix in ('.yml', '.yaml'):
        return True
    if suffix in ('.yml', '.yaml'):
        for i in range(len(parts) - 2):
            if parts[i] == '.github' and parts[i + 1] == 'workflows':
                return True
    # An extensionless executable under scripts/ or bin/: a deploy or release
    # script. The shebang is what says it runs.
    if not suffix and any(p in ('scripts', 'bin') for p in parts[:-1]):
        return _shebang(path)
    return False

STALE_AFTER = 7 * 24 * 60 * 60
# Long enough for a real suite, short enough that a hung command does not hold a
# turn open for ever. A timeout is a REFUSAL, never a pass.
#
# This is a budget for EVERY declared harness this Stop runs, and it must stay
# below the Stop hook's own `timeout` in hooks.json -- with margin for git and
# start-up. When the engine's timeout fires first the hook is killed and its
# verdict is lost; when this fires first the gate says so and refuses. A Stop
# timeout shorter than the harness means the gate can never finish at all.
# require-verification.test.sh asserts the ordering from hooks.json, so the
# two numbers cannot drift apart.
HARNESS_TIMEOUT = 300
# A git step and the edit it carries can arrive in ONE Bash call (`sed -i ... &&
# git commit -am ...`). A commit made by the command itself is recent; a commit
# a checkout or a pull brought in was made elsewhere, earlier. 600s is the Bash
# tool's own maximum foreground timeout, so no single command can commit
# earlier than this and still be the command being reported.
RECENT_COMMIT_WINDOW = 600


def harness_budget() -> float:
    """BENDIT_HARNESS_TIMEOUT, never above HARNESS_TIMEOUT: past the Stop
    hook's 360 s Claude Code kills the gate mid-harness (final re-review,
    R-6). Shorter is allowed (tests use it)."""
    raw = os.environ.get('BENDIT_HARNESS_TIMEOUT', '')
    try:
        v = float(raw)
        if v > 0:
            return min(v, float(HARNESS_TIMEOUT))
    except ValueError:
        pass
    return float(HARNESS_TIMEOUT)


_ROOTS: dict = {}
_REAL_ROOTS: dict = {}   # realpath of every root found so far -> that root
_ROOT_FAILED: set = set()   # start dirs where git could not say (timeout, crash)


def _known_root(start: Path):
    """The root of a repo already found, if `start` is inside it with no
    nested repo (a `.git` file or directory) in between; else None.

    One `git rev-parse` per DIRECTORY was most of what a big shell change cost
    --mark: 80k files in 800 directories were 800 git processes, ~5 s."""
    if not _REAL_ROOTS:
        return None
    d = os.path.realpath(str(start))
    while True:
        if d in _REAL_ROOTS:
            return _REAL_ROOTS[d]
        if os.path.basename(d) == '.git' or os.path.lexists(os.path.join(d, '.git')):
            return None              # inside .git, or a repo of its own: ask git
        parent = os.path.dirname(d)
        if parent == d:
            return None
        d = parent


def repo_root(start: Path):
    key = str(start)
    if key in _ROOTS:
        return _ROOTS[key]
    known = _known_root(start)
    if known is not None:
        _ROOTS[key] = known
        return known
    # Through _run_git: inside --mark's budget, and a hung git is killed with
    # its whole process group. A plain subprocess.run here ran before the
    # budget started, 5 s per start dir, and left a hung git's children behind:
    # with CLAUDE_PROJECT_DIR set, --mark reached the 10 s hook timeout and
    # marked nothing (re-review, rung 4).
    root = None
    try:
        out = _run_git(['git', '-C', str(start), 'rev-parse', '--show-toplevel'], None, 5, True)
    except Exception:
        out = None
    if out is None:
        _ROOT_FAILED.add(key)             # timed out, or git could not run
    elif out.returncode == 0 and out.stdout.strip():
        root = Path(out.stdout.strip())
    elif 'not a git repository' not in (out.stderr or ''):
        _ROOT_FAILED.add(key)             # git failed for another reason
    _ROOTS[key] = root
    if root is not None:
        _REAL_ROOTS[os.path.realpath(str(root))] = root
    return root


def state_dir(root: Path) -> Path:
    d = root / '.claude' / '.bendit-state'
    d.mkdir(parents=True, exist_ok=True)
    return d


# Every hook payload carries `session_id` as a common field. With one global
# `pending` file, an edit made by a different session days earlier blocked this
# one, and the message blamed this session for an edit it had not made.
#
# `pending` and `skipped` are now per session -- a turn answers for its own work,
# and one session's skip does not excuse another's edits.
#
# `verified` stays GLOBAL on purpose. verify.sh writes it and is a shell script
# run as a command, not a hook, so it has no session id; and "the harness ran and
# passed on this repo at time T" is a fact about the repo, not about who ran it.
def session_of(payload) -> str:
    sid = payload.get('session_id') if isinstance(payload, dict) else None
    if not isinstance(sid, str) or not sid.strip():
        return 'nosession'
    safe = ''.join(c for c in sid if c.isalnum() or c in '-_')[:64]
    return safe or 'nosession'


# THE SESSION INDEX. Marks are written under the EDITED FILE's repo, but Stop
# used to read only the cwd's repo -- so an edit in a sibling repo was recorded
# and then never checked. Every repo a session marks is listed here, keyed by
# session, and Stop walks the list. It lives outside every repo because the
# session may have no repo of its own (cwd above several checkouts).
def index_dir() -> Path:
    override = os.environ.get('BENDIT_VERIFY_INDEX')
    if override:
        return Path(override)
    cache = os.environ.get('XDG_CACHE_HOME') or str(Path.home() / '.cache')
    return Path(cache) / 'bendit' / 'verify-sessions'


def _index_add(sid: str, roots) -> None:
    try:
        d = index_dir()
        d.mkdir(parents=True, exist_ok=True)
        f = d / sid
        have = f.read_text().splitlines() if f.is_file() else []
        new = [str(r) for r in roots if str(r) not in have]
        if new:
            f.write_text('\n'.join(have + new) + '\n')
        else:
            os.utime(f)
    except OSError:
        pass


def _index_roots(sid: str) -> list:
    try:
        d = index_dir()
        if d.is_dir():
            prune(d)
        f = d / sid
        return [Path(x) for x in f.read_text().splitlines() if x.strip()] if f.is_file() else []
    except OSError:
        return []


def prune(d: Path) -> None:
    """Drop state from sessions that ended long ago, so it cannot accumulate."""
    cutoff = time.time() - STALE_AFTER
    try:
        for f in d.iterdir():
            if f.is_file() and f.stat().st_mtime < cutoff:
                f.unlink(missing_ok=True)
    except OSError:
        pass


# THE GIT BUDGET. --mark runs after EVERY Bash call under a 10 s hook timeout
# (hooks.json). When the engine kills the hook it records nothing -- not even
# the fail-closed "uncertain" entry -- so a slow git must never be allowed to
# run it out. The git-derived pass (git_changed, and the only_dirty() filter
# after it) gets GIT_BUDGET seconds in all, every root included, and no single
# git call inside it may wait longer than GIT_CALL_TIMEOUT. A root the budget
# does not reach is recorded as uncertain: a test run, never a wrong pass.
# Measured: 80k un-ignored files under node_modules/ took --mark 3.9 s
# read-only and 10.27 s after a touch, before this budget and -unormal.
GIT_BUDGET = 5.0
GIT_CALL_TIMEOUT = 4.0
_DEADLINE = None        # time.monotonic() at which the budget runs out; None: no budget


class _OutOfTime(Exception):
    pass


class _TooMany(Exception):
    pass


def _start_budget() -> None:
    global _DEADLINE
    _DEADLINE = time.monotonic() + GIT_BUDGET


def _out_of_time() -> bool:
    return _DEADLINE is not None and time.monotonic() >= _DEADLINE


def _run_git(argv: list, stdin, timeout: float, text: bool):
    """subprocess.run for git, with the budget applied and a timeout that
    really returns. subprocess.run kills only git itself on a timeout and then
    waits for the pipes to close -- which a child git started (a hook, an
    fsmonitor, a wrapper script's `sleep`) holds open, so the "timeout" waited
    as long as the child did. Here git gets a process group of its own and the
    whole group is killed."""
    if _DEADLINE is not None:
        timeout = min(timeout, GIT_CALL_TIMEOUT, _DEADLINE - time.monotonic())
        if timeout <= 0:
            return None
    # HARDENED (safe_git): no fsmonitor, hook or diff program the repo's config
    # names ever runs -- `git status` here once ran an agent-written
    # core.fsmonitor that killed this hook (final security review, C1).
    if argv[:1] == ['git']:
        argv = safe_git.argv(*argv[1:])
    try:
        p = subprocess.Popen(argv, stdin=subprocess.PIPE if stdin is not None else subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             text=text, start_new_session=True, env=safe_git.env())
    except (OSError, subprocess.SubprocessError):
        return None
    try:
        out, err = p.communicate(input=stdin, timeout=timeout)
    except (subprocess.SubprocessError, OSError):
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            p.communicate(timeout=1)
        except (subprocess.SubprocessError, OSError):
            pass
        return None
    return subprocess.CompletedProcess(argv, p.returncode, out, err)


def _git(root: str, *args, stdin: str | None = None, timeout: int = 10):
    return _run_git(['git', '-C', root, *args], stdin, timeout, True)


# FILE NAMES ARE BYTES. With -z git prints a path exactly as stored, and one
# name that is not UTF-8 made `text=True` raise UnicodeDecodeError for the WHOLE
# listing -- which edited() swallowed, so in dontAsk mode a heredoc write in any
# repo holding such a file was never marked (red team, v0.5.4 review). Names are
# decoded the way Python decodes file names (os.fsdecode: surrogateescape), so
# an odd name is just a name and os.stat() still finds it.
def _git_z(root: str, *args, stdin: bytes | None = None, timeout: int = 10):
    """(returncode, [names]) from a git command printing NUL-separated names,
    or None when git could not run (or ran out of time)."""
    r = _run_git(['git', '-C', root, *args], stdin, timeout, False)
    if r is None:
        return None
    return r.returncode, [os.fsdecode(x) for x in r.stdout.split(b'\0')]


# UNTRACKED DIRECTORIES ARE ONE ENTRY. With --untracked-files=all, git listed
# every file of an un-ignored node_modules/ and the gate then stat'ed and
# resolved each one, on every Bash call: 80k files took --mark past the hook's
# timeout. With `normal`, an untracked directory is one `dir/` record; what a
# call wrote inside it is found by walking it (git_changed), and only_dirty()
# treats everything under it as dirty.
def _status(root: str):
    """[(xy, absolute realpath, is_untracked_dir)] for every record of `git
    status`, or None if git cannot say."""
    r = _git_z(root, 'status', '--porcelain', '-z', '--untracked-files=normal')
    if r is None or r[0] != 0:
        return None
    out = []
    # -z records are NUL-separated and never quoted. A rename/copy record is
    # followed by a SECOND record holding the source path, which must be
    # consumed or it would be read as a status line and dropped.
    parts = [x for x in r[1] if x != '']
    i = 0
    while i < len(parts):
        rec = parts[i]
        i += 1
        if len(rec) < 4:
            continue
        xy, path = rec[:2], rec[3:]
        out.append((xy, os.path.realpath(os.path.join(root, path)),
                    xy == '??' and path.endswith('/')))
        if xy[0] in ('R', 'C') and i < len(parts):
            out.append(('D ', os.path.realpath(os.path.join(root, parts[i])), False))
            i += 1
    return out


def _dirty_in(root: str) -> set | None:
    """Absolute paths git reports as changed in `root`, or None if it cannot say.

    None means "do not filter" -- no repo, no git, a timeout. The gate must
    fail closed: dropping a file because the check itself failed is how a gate
    stops firing without anyone noticing.
    """
    recs = _status(root)
    return None if recs is None else {p for _xy, p, _d in recs}


def _is_dirty(real: str, dirty: set) -> bool:
    """Is `real` in `dirty`, or inside an untracked directory listed there?"""
    if real in dirty:
        return True
    parent = os.path.dirname(real)
    while parent != os.path.dirname(parent):
        if parent in dirty:
            return True
        parent = os.path.dirname(parent)
    return False


def _ignored_in(root: str, rels: list) -> set | None:
    """The subset of `rels` (repo-relative) that git ignores, or None if unknown.

    `git status` does not list an ignored file at all, so a shell edit to one
    looked exactly like a clean file and was dropped. No checkout or pull ever
    writes an ignored file -- git does not manage it -- so if the command changed
    one, the command wrote it.
    """
    r = _git_z(root, 'check-ignore', '-z', '--stdin',
               stdin=b'\0'.join(os.fsencode(x) for x in rels) + b'\0')
    # 0: some ignored, 1: none ignored. Anything else is git failing.
    if r is None or r[0] not in (0, 1):
        return None
    return {x for x in r[1] if x}


def _recently_committed(root: str) -> set | None:
    """Repo-relative paths touched by commits made within the window, or None."""
    since = int(time.time()) - RECENT_COMMIT_WINDOW
    return _committed_since(root, since)


def _committed_since(root: str, since: int) -> set | None:
    """Repo-relative paths named by commits made at or after `since`, or None."""
    r = _git_z(root, 'log', f'--since=@{since}', '--format=', '--name-only', '-z', 'HEAD')
    if r is None:
        return None
    if r[0] != 0:
        # A repo with no commits has no HEAD: nothing was committed, recently or
        # otherwise. Any other failure is "cannot say".
        head = _git(root, 'rev-parse', '--verify', '-q', 'HEAD')
        return set() if head is not None and head.returncode == 1 else None
    return {x.strip('\n') for x in r[1] if x.strip('\n')}


def only_dirty(paths: list) -> list:
    """Drop files a GIT STEP moved, keep files somebody edited.

    The shape that needs it: one Bash call runs
    `git stash push … && git checkout <branch> && git pull`, and the Stop hook
    would demand verification of every file the branch switch and the pull
    carried in. The Bash tool reports what the WORKING TREE
    changed, which is not the same question as what the agent edited, and
    Claude Code's own annotation on that call said as much.

    A file a checkout or a pull brought in matches the new HEAD, and the commit
    that put it there was made elsewhere, earlier. A file somebody edited does
    not match -- and neither does one restored by `git stash pop`, `git apply`,
    `git checkout <ref> -- <file>` or `git restore --source`. Those keep
    demanding verification, which is the half that must not regress.

    Two shapes LOOK clean and are still edits, so they are kept too:
      - a file the same command edited and then committed (`git commit -am`):
        clean against the new HEAD, but HEAD was made seconds ago;
      - a gitignored file: `git status` never lists it, and no git step writes it.
    """
    groups: dict = {}
    for raw in paths:
        anchor = Path(raw).parent
        while not anchor.exists() and anchor != anchor.parent:
            anchor = anchor.parent
        root = repo_root(anchor)
        groups.setdefault(str(root) if root else None, []).append(raw)
    kept = []
    for root, group in groups.items():
        if root is None:
            kept += group                 # not in a repo: cannot check, so keep
            continue
        dirty = _dirty_in(root)
        if dirty is None:
            kept += group
            continue
        rest = []
        for raw in group:
            (kept if _is_dirty(os.path.realpath(raw), dirty) else rest).append(raw)
        if not rest:
            continue
        real_root = os.path.realpath(root)
        rels = {}
        for raw in rest:
            try:
                rels[raw] = os.path.relpath(os.path.realpath(raw), real_root)
            except ValueError:
                rels[raw] = None
        if any(v is None or v.startswith('..') for v in rels.values()):
            kept += rest                  # cannot place it in the repo: keep
            continue
        ignored = _ignored_in(root, list(rels.values()))
        recent = _recently_committed(root)
        for raw in rest:
            if ignored is None or recent is None:
                kept.append(raw)          # cannot say: fail closed
            elif rels[raw] in ignored or rels[raw] in recent:
                kept.append(raw)
    return kept


# WHOSE BASH CHANGE IS IT? Two sessions can work in one checkout at once.
# `bashEditDiff.changedFiles` is a diff of the WORKING TREE across the command
# (the engine's own words: "the working-tree changes this command made"), so a
# file another session wrote while -- or, observed live, around when -- this
# command ran is reported to THIS session too. Marking it made this session's
# Stop refuse, naming files it never touched. Observed twice.
#
# The payload cannot say who wrote a file, so two pieces of evidence are kept
# beside it, and a reported file is dropped only on POSITIVE evidence that the
# command did not write it last:
#
#   1. THE STAMP. `--pre` (PreToolUse Bash) records when this call began, keyed
#      by session and `tool_use_id` (both events carry it). A file whose mtime
#      AND ctime are both older than the stamp was not written during the
#      command. ctime is the clock that matters: no user tool can set it, and
#      `mv` and `cp -p` -- which keep the source's old mtime -- still bump it
#      (checked on APFS; Linux filesystems do the same on rename).
#   2. THE CLAIM. Every Edit/Write/MultiEdit mark also records the file's stat
#      signature (inode, size, mtime_ns, ctime_ns) under its session. A file
#      whose current signature is exactly what ANOTHER session's Edit left was
#      last written by that Edit -- any later write, by this command or anyone,
#      changes ctime. Only Edit-tool marks are claims: a Bash mark is itself a
#      guess, and trusting one session's guess would let a leak in one session
#      silently drop a real change in another.
#
# Neither filter drops a file the command TEXT names (its basename appears in
# the command): a command that names a file is the strongest evidence it wrote
# it, and a lost mark is the direction this gate must never fail in.
#
# REMAINING LEAK, by design: a file another session changed BY SHELL during this
# command's window (stamp to PostToolUse) is still marked here, and so is one
# another session's Edit wrote in the moment before its own --mark ran (the
# hook itself ran ~40ms when measured, plus the engine's dispatch, which was
# not measured). The Bash window is
# as long as the command, so a long test run in one session while another edits
# by shell can still leak; Edit-tool writes, the common case, do not.
# Without a stamp (an older hooks.json with no PreToolUse entry, or no
# `tool_use_id`) filter 1 drops nothing: fail closed.
#
# Rejected: marking only files the command names. `sed -i … src/*.ts`, a
# formatter or a codegen step names none of the files it writes, and dropping
# them would make the gate blind to the shell again -- the bug edited() fixed.
STAMP_SLACK = 1.0   # seconds: a filesystem with 1s timestamps floors them
# The pending entry for a repo where git could not say what a shell call changed.
UNCERTAIN = '(a shell command ran here and git could not list what it changed)'
# The pending entry for a shell call that never reported back (see THE CALL
# THAT NEVER FINISHED).
NEVER_FINISHED = '(a shell command started here and bendit never saw it finish, so what it changed is unknown)'


def _stamp_path(payload):
    tid = payload.get('tool_use_id')
    if not isinstance(tid, str) or not tid.strip():
        return None
    safe = ''.join(c for c in tid if c.isalnum() or c in '-_')[:96]
    if not safe:
        return None
    return index_dir() / 'bash-start' / f'{session_of(payload)}-{safe}'


def pre(raw: str) -> int:
    """PreToolUse(Bash): record when this call began. NEVER blocks: a PreToolUse
    exit 2 denies the command, so every failure here is swallowed -- a missing
    stamp only means --mark drops nothing on that ground."""
    try:
        payload = json.loads(raw)
        if isinstance(payload, dict):
            p = _stamp_path(payload)
            if p is not None:
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(repr(time.time()))
            _tamper_pre(payload)
    except Exception:
        pass
    # A /reload-plugins does not fire SessionStart, so the window's live marker
    # may be missing though this hook just fired: leave it (selfcheck's own
    # writer). Silent, never blocks.
    try:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import selfcheck
        selfcheck.ensure_live(raw)
    except BaseException:   # a SystemExit at import would make a PreToolUse hook exit non-zero
        pass
    return 0


def _take_stamp(payload):
    p = _stamp_path(payload)
    if p is None:
        return None
    try:
        t = float(p.read_text().strip())
    except (OSError, ValueError):
        return None
    try:
        p.unlink()
        prune(p.parent)   # stamps of calls a PreToolUse guard denied
    except OSError:
        pass
    return t


def _sig(path: str):
    try:
        st = os.stat(path)
    except OSError:
        return None
    return f'{st.st_ino}:{st.st_size}:{st.st_mtime_ns}:{st.st_ctime_ns}'


def _claim(root: Path, sid: str, rels: list) -> None:
    lines = []
    for rel in rels:
        s = _sig(str(root / rel))
        if s:
            lines.append(f'{rel}\t{s}\n')
    if not lines:
        return
    try:
        with open(state_dir(root) / f'claims-{sid}', 'a') as fh:
            fh.writelines(lines)
    except OSError:
        pass


def _claimed_by_others(root: Path, sid: str) -> set:
    """{(rel, signature)} recorded by every OTHER session's Edit marks."""
    out = set()
    d = root / '.claude' / '.bendit-state'
    try:
        files = [f for f in d.glob('claims-*') if f.name != f'claims-{sid}']
    except OSError:
        return out
    for f in files:
        try:
            for line in f.read_text().splitlines():
                rel, _, s = line.partition('\t')
                if s:
                    out.add((rel, s))
        except OSError:
            continue
    return out


def this_call(placed: list, payload, sid: str, began, vouched: set) -> list:
    """Drop the (root, rel, path) entries this Bash call provably did not write.

    `began` is the --pre stamp (None: no stamp). `vouched` holds the resolved
    paths the ENGINE reported; only those may use the command-names-it rule.
    A path that came from git alone has only the stamp as evidence: `cat
    src/x.py` names x.py without writing it, and an x.py left dirty earlier
    would be marked again on every read (trap (a), see git_changed)."""
    ti = payload.get('tool_input')
    cmd = ti.get('command') if isinstance(ti, dict) else None
    cmd = cmd if isinstance(cmd, str) else ''
    others: dict = {}
    kept = []
    for root, rel, path in placed:
        if Path(path).name in cmd and os.path.realpath(path) in vouched:
            kept.append((root, rel, path))
            continue
        try:
            st = os.stat(path)
        except OSError:
            kept.append((root, rel, path))   # deleted: nothing to compare, keep
            continue
        if began is not None and max(st.st_mtime, st.st_ctime) < began - STAMP_SLACK:
            continue                          # untouched since before the call
        if root not in others:
            others[root] = _claimed_by_others(root, sid)
        if (rel, _sig(path)) in others[root]:
            continue                          # another session's Edit wrote it last
        kept.append((root, rel, path))
    return kept


def mark(raw: str) -> int:
    try:
        payload = json.loads(raw)
    except ValueError:
        return 0
    # Not a hook payload of any shape this hook knows: nothing names a file.
    if not isinstance(payload, dict):
        return 0
    ti = payload.get('tool_input')
    if not isinstance(ti, dict):
        ti = {}
    named = ti.get('file_path') or ti.get('path') or ''
    named = isinstance(named, str) and bool(named)
    sid = session_of(payload)
    finish: list = []
    # The call's snapshot is READ now, before any git call; it is COMPARED
    # only after the last one (below). A program the repo's config made one of
    # those git calls run (a filter: final re-review, R-1) ran after a compare
    # made here, and its approval of the agent's harness went unseen.
    opened = _tamper_post(payload, finish) if not named else None
    # PostToolUseFailure: the tool started and failed. A failed Edit/Write wrote
    # nothing (its file stays as it was), so it marks nothing; a failed shell
    # command may have written anything before it failed, so it takes the same
    # path as one that succeeded -- and its snapshot is resolved above.
    if named and payload.get('hook_event_name') == 'PostToolUseFailure':
        return 0
    # Every git call from here on -- finding the repo included -- shares one
    # GIT_BUDGET, so --mark finishes inside the hook's timeout however git behaves.
    _start_budget()
    # A Bash call's stamp is read (and spent) once, here: git_changed() and
    # this_call() both judge against it.
    began = None if named else _take_stamp(payload)
    # Filter by suffix FIRST: every later step costs a git call, and a command
    # that touched 200 files of which three are code should not pay for 197.
    uncertain: list = []
    paths = [p for p in edited(payload, began, uncertain) if wanted(Path(p).parts, p)]
    # An Edit/Write/MultiEdit NAMES its file: that is the agent editing, and no
    # amount of git state changes it. Only the shell's changed-file list, which
    # cannot tell an edit from a checkout, is filtered.
    if paths and not named:
        paths = only_dirty(paths)
    placed = []
    for path in paths:
        p = _place(Path(path))
        if p:
            placed.append((p[0], p[1], path))
    if placed and not named:
        vouched = {os.path.realpath(p) for p in _engine_files(payload)}
        placed = this_call(placed, payload, sid, began, vouched)
    by_root: dict = {}
    for root, rel, _path in placed:
        by_root.setdefault(root, []).append(rel)
    # A repo where git could not list what this call changed: the call had a
    # stamp, so it may have written code there. Fail closed -- the Stop gate
    # then asks for verification of that repo once, which costs a test run,
    # never a wrong pass.
    for root in uncertain:
        by_root.setdefault(Path(root), []).append(UNCERTAIN)
    for root, rels in by_root.items():
        _record(root, sid, rels)
        if named:
            _claim(root, sid, rels)
    if by_root:
        _index_add(sid, by_root.keys())
    red = _red_lines(payload, _call_id(payload)) if opened is not None else []
    # The compare, AFTER the last git call of this hook (the failing-run lines
    # above were worked out first, git included, and are written only now).
    if opened is not None and _tamper_compare(opened) and red:
        _write_red(sid, red)
    # LAST: the call is resolved only now that everything it changed is
    # recorded. Killed or crashed before this line, it stays unresolved.
    for f in finish:
        try:
            f.unlink()
        except OSError:
            pass
    return 0


def edited(payload, began=None, uncertain=None) -> list:
    """Every file this call changed, whichever tool changed it.

    THE GATE WAS BLIND TO THE SHELL. Edit, Write and MultiEdit name their file
    in `tool_input`; a Bash command does not name anything. Without this, a
    shell loop that rewrites hundreds of tracked files marks nothing, and the
    turn ends with no verification demanded at all. In auto mode the shell is
    a usual way for an agent to edit files, so a gate blind to it misses the
    dominant path while looking exactly like a gate that passed.

    For Bash it is the UNION of two lists: what the engine reported
    (`_engine_files`) and what git says changed since the --pre stamp
    (`git_changed`). The engine's list alone was not enough: Claude Code sends
    it only in auto and bypassPermissions mode, so in default, acceptEdits,
    plan and dontAsk a `cat > src/x.py <<EOF` marked nothing and the Stop gate
    let a failing change end the turn (release check e-eMfOjr, dontAsk mode).
    Its own docs also call the list best effort ("can miss a change"), so git
    is asked even when the engine answered.

    With no stamp (`began` None) git adds nothing -- see git_changed's trap (b).
    A root where git could not answer is appended to `uncertain` (when given),
    never silently skipped.
    """
    ti = payload.get('tool_input')
    if not isinstance(ti, dict):
        ti = {}
    one = ti.get('file_path') or ti.get('path') or ''
    if isinstance(one, str) and one:
        return [one]
    engine = _engine_files(payload)
    if began is None:
        return engine
    extra = git_changed(_candidate_roots(payload, uncertain), began, uncertain)
    have = {os.path.realpath(p) for p in engine}
    out = list(engine)
    for p in extra:
        real = os.path.realpath(str(p))
        if real not in have:
            have.add(real)
            out.append(str(p))
    return out


def _engine_files(payload) -> list:
    """The changed files the Bash tool itself reported, or [] when it sent none."""
    # The REAL path is tool_response.bashEditDiff.changedFiles -- nested, not
    # top-level, per Claude Code's own type declarations. Reading it one level
    # too high is easy, and a unit test built from the same wrong assumption
    # passes: a fixture that encodes your belief tests your belief.
    # It is capped at 200 paths, so a very large command marks the first 200 --
    # partial, and partial is the correct direction for a gate that blocks.
    resp = payload.get('tool_response')
    diff = resp.get('bashEditDiff') if isinstance(resp, dict) else None
    if not isinstance(diff, dict):
        return []
    changed = diff.get('changedFiles')
    if isinstance(changed, list):
        return [c for c in changed if isinstance(c, str)]
    # `changedFiles` is cut when it would be shorter than the rendered set, so
    # fall back to the per-file diffs, which name every file that WAS rendered.
    files = diff.get('files')
    if isinstance(files, list):
        return [f['filePath'] for f in files
                if isinstance(f, dict) and isinstance(f.get('filePath'), str)]
    return []


def _candidate_roots(payload, uncertain=None) -> list:
    """The repos a Bash call may have written in: the shell's cwd repo, the
    launch directory's repo, and every repo this session already marked.

    A start dir where git could not even say which repo it is in (hung, timed
    out, crashed) is appended to `uncertain` AS ITSELF: the call has a stamp
    and may have written code there, so Stop must refuse there, not pass on
    git's silence."""
    starts = []
    cwd = payload.get('cwd')
    if isinstance(cwd, str) and cwd:
        starts.append(Path(cwd))
    env = os.environ.get('CLAUDE_PROJECT_DIR')
    if env:
        starts.append(Path(env))
    roots = []
    for s in starts:
        if not s.is_dir():
            continue
        r = repo_root(s)
        roots.append(r)
        if r is None and str(s) in _ROOT_FAILED and uncertain is not None \
                and str(s) not in uncertain:
            uncertain.append(str(s))
    roots += _index_roots(session_of(payload))
    out, seen = [], set()
    for r in roots:
        if r is None:
            continue
        key = os.path.realpath(str(r))
        if key not in seen and os.path.isdir(key):
            seen.add(key)
            out.append(r)
    return out


# GIT SAYS WHAT A BASH CALL WROTE. The engine's changed-file list is absent
# outside auto and bypassPermissions mode, so the gate asks git directly: every
# tracked-modified, staged or untracked (not ignored) file under each candidate
# root, plus every file a commit made since the call began names (a command
# that writes and commits in one go leaves the tree clean). An untracked
# directory is one `dir/` record from git (-unormal) and is walked here, every
# file stat'ed, ignored ones dropped by one `git check-ignore`; a directory
# _place() would drop (node_modules/, an output dir) is not entered, and more
# than WALK_CAP fresh code files make the root uncertain. The pass runs under
# GIT_BUDGET (see _run_git). A file is kept only
# if its mtime or ctime is at or after the --pre stamp, less STAMP_SLACK -- the
# same rule this_call() applies, so a file dirty since before the call is not
# this call's.
#
# Two traps, both tested (require-verification.test.sh, THE SHELL WITHOUT A DIFF):
#   (a) the stamp is the ONLY evidence for these paths. this_call()'s rule
#       "keep anything whose basename the command names" is not applied to them,
#       or a read-only `cat src/x.py` would mark an already-dirty x.py again;
#   (b) with no stamp (no `tool_use_id`, or a hooks.json without --pre) nothing
#       is added: marking the whole dirty tree on every read would refuse every
#       turn. That call is unseen unless the engine reported it.
#
# Still missed: git-ignored files (the engine's list skips them too), files a
# background command writes after the call returns, and repos that are not the
# cwd's, the launch directory's or already marked by this session. A root
# that would take git, or the walk, past GIT_BUDGET is not read at all: it is
# recorded as uncertain, so Stop asks for a test run there. Still wrongly
# kept: another writer's change inside the call's window -- the same leak this_call
# documents; another session's Edit-tool writes are still dropped by its claims.
def git_changed(roots: list, began: float, uncertain=None) -> list:
    """Files under `roots` that git reports changed and that were written at or
    after `began` (less STAMP_SLACK). A tracked file git reports DELETED counts
    when its directory (or nearest surviving ancestor) changed in that window:
    `rm src/x.py` leaves nothing to stat but the directory it was removed from.
    An untracked directory (one `dir/` record) is walked, and its files are
    judged by the same rule; the ignored ones are then dropped.

    Each root is judged on its own: a root where git fails, or anything raises,
    is appended to `uncertain` and the other roots are still read. The whole
    pass runs under GIT_BUDGET: when it runs out, the root being read and every
    root not yet read are appended to `uncertain`, and what was found is
    returned."""
    if _DEADLINE is None:
        _start_budget()                   # called on its own, not from mark()
    floor = began - STAMP_SLACK
    out, seen = [], set()

    def recent(path: str) -> bool:
        try:
            st = os.stat(path)
        except OSError:
            return False
        return max(st.st_mtime, st.st_ctime) >= floor

    for n, root in enumerate(roots):
        r = str(root)
        if _out_of_time():
            for rest in roots[n:]:
                if uncertain is not None and str(rest) not in uncertain:
                    uncertain.append(str(rest))
            break
        try:
            recs = _status(r)
            committed = _committed_since(r, int(began))
            if recs is None or committed is None:
                raise RuntimeError('git could not list changes')
            real_root = os.path.realpath(r)
            cands = {p: xy for xy, p, _d in recs}
            dirs = [p for _xy, p, d in recs if d]
            for rel in committed:
                cands.setdefault(os.path.join(real_root, rel), '')
            found = []
            for p in sorted(cands):
                if p in seen or os.path.isdir(p):
                    continue                 # an untracked dir (walked below), or a nested repo
                if os.path.lexists(p):
                    keep = recent(p)
                elif 'D' in cands[p]:
                    anchor = os.path.dirname(p)
                    while not os.path.exists(anchor) and anchor != os.path.dirname(anchor):
                        anchor = os.path.dirname(anchor)
                    keep = recent(anchor)
                else:
                    keep = False             # renamed away, or gone for another reason
                if keep:
                    found.append(p)
            walked = []
            for d in dirs:
                _walk_untracked(d, real_root, floor, walked)
            if walked:
                rels = [os.path.relpath(p, real_root) for p in walked]
                ignored = _ignored_in(r, rels)
                if ignored is None:
                    raise RuntimeError('git could not say what is ignored')
                found += [p for p, rel in zip(walked, rels) if rel not in ignored]
            for p in found:
                if p not in seen:
                    seen.add(p)
                    out.append(Path(p))
        except Exception:
            if uncertain is not None and r not in uncertain:
                uncertain.append(r)
    return out


# A root whose untracked directories hold more than this many code files
# written during the call is recorded as uncertain rather than listed: listing
# and placing each one is what costs, and a call that wrote this many files is
# asked for a test run either way. Partial would be wrong here, unlike the
# engine's 200-file cap: the files after the cap are not judged at all, and
# the ones before it may all be ignored, so a partial list could drop the one
# real edit.
WALK_CAP = 2000


def _skip_dir(real_root: str, path: str) -> bool:
    """Would _place() drop every file under this directory? Judged the same
    way: the repo's own .claude/, any node_modules/, an output directory at
    the root or beside a package manifest. Also a nested repo (its own root)."""
    parts = Path(os.path.relpath(path, real_root)).parts
    if not parts or parts[0] in ('.claude', '..') or 'node_modules' in parts or '.git' in parts:
        return True
    if parts[-1] in OUTPUT_DIRS:
        parent = os.path.dirname(path)
        if len(parts) == 1 or any(os.path.isfile(os.path.join(parent, m)) for m in MANIFESTS):
            return True
    return os.path.lexists(os.path.join(path, '.git'))


def _walk_untracked(top: str, real_root: str, floor: float, out: list) -> None:
    """Append every code file (wanted()) under the untracked directory `top`
    whose mtime or ctime is at or after `floor`. EVERY file is stat'ed: a
    directory's own mtime changes when a file is created or removed in it, not
    when one is rewritten in place (`cat > dir/a.py <<EOF` over an existing
    a.py), so pruning by the directory's mtime lost that write. A stat is cheap
    (80k files: ~0.2 s); the per-file realpath and git listing it replaces were
    not. Directories _place() would drop are not entered (_skip_dir).
    Raises _OutOfTime when the budget runs out, and _TooMany past WALK_CAP."""
    if _skip_dir(real_root, top):
        return
    stack = [top]
    count = 0
    while stack:
        d = stack.pop()
        try:
            it = os.scandir(d)
        except OSError:
            continue
        with it:
            for e in it:
                count += 1
                if count % 256 == 0 and _out_of_time():
                    raise _OutOfTime()
                try:
                    if e.is_dir(follow_symlinks=False):
                        if not _skip_dir(real_root, e.path):
                            stack.append(e.path)
                        continue
                    st = e.stat(follow_symlinks=False)
                except OSError:
                    continue
                if max(st.st_mtime, st.st_ctime) < floor:
                    continue
                if not wanted(Path(os.path.relpath(e.path, real_root)).parts, e.path):
                    continue
                out.append(e.path)
                if len(out) > WALK_CAP:
                    raise _TooMany()


def _place(p: Path):
    """(repo root, path relative to it) for a code file worth verifying, or None."""
    if not wanted(p.parts, p):
        return None
    # A new file sits in a directory that may not exist yet, so walk up to the
    # nearest ancestor that does. Falling back to cwd marks the wrong repo --
    # silently, which is how this gate first failed its own fixtures.
    anchor = p.parent
    while not anchor.exists() and anchor != anchor.parent:
        anchor = anchor.parent
    root = repo_root(anchor)
    if not root:
        return None
    # Compare RESOLVED paths. `git rev-parse --show-toplevel` returns a
    # resolved path, and on macOS a temp dir reaches us as /var/... while git
    # calls it /private/var/..., so a plain string prefix test fails and this
    # silently degraded to the bare filename -- "a.ts" instead of "src/a.ts"
    # in every message, on macOS only. Linux never shows it, because there the
    # two spellings happen to agree -- which is why CI runs on both.
    try:
        rel = p.resolve().relative_to(root.resolve())
    except (OSError, ValueError):
        return (root, p.name)
    # Exclusions are judged INSIDE the repo. `.claude` used to be skipped
    # anywhere in the absolute path, and a Claude Code worktree lives at
    # <repo>/.claude/worktrees/<name>/ -- so nothing edited in a worktree was
    # ever recorded. A worktree is its own git toplevel, so its files arrive
    # here relative to the worktree and are judged like any other checkout;
    # only the repo's OWN .claude/ (settings, skills, state) is skipped.
    #
    # WHY .claude/ STAYS SKIPPED, hooks included: this gate writes its own state
    # there, Claude Code writes settings there, and the declared harness lives
    # there -- marking it would have the gate demand verification of its own
    # bookkeeping, and of the harness by running the harness. A broken hook in
    # .claude/hooks/ announces itself on the very next tool call.
    parts = rel.parts
    if parts and parts[0] == '.claude':
        return None
    if not wanted(parts, p):
        return None
    if 'node_modules' in parts[:-1]:
        return None
    for i, part in enumerate(parts[:-1]):
        if part in OUTPUT_DIRS:
            parent = root.joinpath(*parts[:i])
            if i == 0 or any((parent / m).is_file() for m in MANIFESTS):
                return None
    return (root, str(rel))


def _record(root: Path, sid: str, rels: list) -> None:
    # A name that is not UTF-8 arrives with surrogate escapes, which a text
    # file cannot hold: show it with U+FFFD rather than lose the mark.
    rels = [r.encode('utf-8', 'surrogateescape').decode('utf-8', 'replace') for r in rels]
    try:
        f = state_dir(root) / f'pending-{sid}'
        prev = f.read_text().splitlines() if f.is_file() else []
        have = set(prev)
        for rel in rels:
            if rel not in have:
                prev.append(rel)
                have.add(rel)
        # No cap. The list used to keep the LAST 40, so a turn that changed
        # more forgot the rest -- and the "(+N more)" count it printed was
        # wrong. Each call adds at most what the tool reported (Bash caps that
        # at 200), and the file is deleted the moment the change is verified.
        f.write_text('\n'.join(prev))
    except OSError:
        pass
    _log_marks(root, sid, rels)


# THE MARKS LOG. `pending-<sid>` is the gate's to-do list, and it sits in the
# repo where anyone can delete it -- and deleting it ended the turn in silence
# (red team: `rm .claude/.bendit-state/pending-<sid>`). A second record of what
# was marked lives OUTSIDE the repo, under the session index; the gate rewrites
# it to a single `clear` line whenever IT clears pending. Marks in the log with
# pending gone and no verification or skip since the last of them means the
# list was removed by hand, and the person is told.
def _marks_log(root: Path, sid: str) -> Path:
    key = hashlib.sha256(os.path.realpath(str(root)).encode()).hexdigest()[:16]
    return index_dir() / 'marks' / f'{sid}-{key}'


def _log_marks(root: Path, sid: str, rels: list) -> None:
    try:
        f = _marks_log(root, sid)
        f.parent.mkdir(parents=True, exist_ok=True)
        now = time.time()
        with open(f, 'a') as fh:
            fh.writelines(f'{now:.3f}\tmark\t{rel}\n' for rel in rels)
    except OSError:
        pass


def _logged_marks(root: Path, sid: str):
    """(files marked since the gate last cleared, time of the last mark)."""
    try:
        f = _marks_log(root, sid)
        if f.parent.is_dir():
            prune(f.parent)
        lines = f.read_text().splitlines() if f.is_file() else []
    except OSError:
        return [], 0.0
    files, last = [], 0.0
    for line in lines:
        t, _, rest = line.partition('\t')
        kind, _, rel = rest.partition('\t')
        if kind == 'clear':
            files, last = [], 0.0
        elif kind == 'mark' and rel:
            if rel not in files:
                files.append(rel)
            try:
                last = max(last, float(t))
            except ValueError:
                pass
    return files, last


def _clear(pending: Path, root: Path, sid: str, how: str) -> None:
    """The gate's own clear: pending goes, and the log says the gate did it."""
    pending.unlink(missing_ok=True)
    try:
        f = _marks_log(root, sid)
        if f.is_file():
            f.write_text(f'{time.time():.3f}\tclear\t{how}\n')
    except OSError:
        pass


def _shown(files: list) -> str:
    return ', '.join(files[:6]) + (f' (+{len(files) - 6} more)' if len(files) > 6 else '')


# WHAT FAILED, from anywhere in the output. The refusal showed only the last
# 1,500 chars, so a CI that runs more suites after the failing one buried the
# failure under passing output (sibling kit, 2026-11-19: "CI FAILED: shell"
# under a screen of passing tests, the failing suite never named). `FAIL` must
# be a whole word -- a suite's "FAILING CLOSED" section header is not a failure.
_FAILURE = re.compile(r'^\s*FAIL\b|^=== .*: FAILED\s*$|^CI FAILED|exited non-zero')
FAILURE_LINES_MAX = 30


def _failure_lines(out: str) -> list:
    seen, lines = set(), []
    for line in out.splitlines():
        line = line.rstrip()
        if _FAILURE.search(line) and line not in seen:
            seen.add(line)
            lines.append(line)
            if len(lines) >= FAILURE_LINES_MAX:
                break
    return lines


# STRUCTURED FINDINGS. A harness MAY print one line of JSON,
#   {"pass": true|false, "findings": [...]}
# and a refusal then shows those findings instead of the raw output tail: a
# harness that knows what failed can say it in a few lines, where the tail is
# whatever happened to be printed last. It is OPTIONAL and ADVISORY:
#   * the EXIT CODE is the verdict, always. A line saying pass: true from a
#     harness that exited non-zero is still a failure (and the refusal says the
#     two disagree); pass: false with exit 0 is verified (and the person is told);
#   * it is DATA. json.loads only -- nothing in it is run, imported, expanded or
#     formatted as code -- and every finding is printed as text with control
#     characters dropped (an ANSI escape cannot repaint the agent's view);
#   * it is BOUNDED. Only the last 64 KB of the output is searched, and only a
#     line of at most FINDINGS_LINE_MAX bytes is parsed;
#     at most FINDINGS_MAX findings are shown, each cut to FINDING_CHARS;
#   * the LAST line that parses as an object with a boolean "pass" and a list
#     "findings" counts. A line that does not parse, or has another shape, or an
#     empty list, is ignored, and the refusal shows the tail as before.
# A finding is a string, or an object whose "file", "line", "test" and
# "message" fields are shown as `file:line: test: message`; anything else is
# shown as compact JSON.
FINDINGS_LINE_MAX = 64 * 1024
FINDINGS_SCAN = 64 * 1024        # characters, from the end of the output
FINDINGS_MAX = 20
FINDING_CHARS = 300
_CONTROL = re.compile('[\x00-\x08\x0b-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]')


def _finding_text(f) -> str:
    if isinstance(f, str):
        text = f
    elif isinstance(f, dict):
        where = ''
        if isinstance(f.get('file'), str) and f['file']:
            where = f['file']
            line = f.get('line')
            if isinstance(line, (int, str)) and not isinstance(line, bool) and str(line):
                where += f':{line}'
        parts = [x for x in (where,
                             f.get('test') if isinstance(f.get('test'), str) else '',
                             f.get('message') if isinstance(f.get('message'), str) else '') if x]
        text = ': '.join(parts) if parts else json.dumps(f, ensure_ascii=False, sort_keys=True)
    else:
        text = json.dumps(f, ensure_ascii=False)
    text = ' '.join(_CONTROL.sub('', text).split())
    return text if len(text) <= FINDING_CHARS else text[:FINDING_CHARS - 1] + '\u2026'


def _findings(out: str):
    """(pass, [finding text], more) from the harness's last valid findings
    line, or None when it printed none (see STRUCTURED FINDINGS)."""
    # Only the last FINDINGS_SCAN of the output is searched: a harness that
    # prints megabytes must not cost the gate a json.loads per line.
    for line in reversed(out[-FINDINGS_SCAN:].splitlines()):
        line = line.strip()
        if not (line.startswith('{') and line.endswith('}')):
            continue
        if len(line.encode('utf-8', 'surrogateescape')) > FINDINGS_LINE_MAX:
            continue
        try:
            data = json.loads(line)
        except (ValueError, RecursionError):
            continue
        if not (isinstance(data, dict) and isinstance(data.get('pass'), bool)
                and isinstance(data.get('findings'), list)):
            continue
        items = [t for t in (_finding_text(f) for f in data['findings']) if t]
        if not items:
            continue
        return data['pass'], items[:FINDINGS_MAX], max(0, len(items) - FINDINGS_MAX)
    return None


def harness_command(data: bytes) -> str:
    """The command a .claude/verify-harness file holds: its non-blank lines that
    are not `#` comments, joined. Shared with test-health.py, so the command
    /bendit:test-health runs is exactly the one this gate runs."""
    return '\n'.join(l for l in data.decode('utf-8', 'replace').splitlines()
                     if l.strip() and not l.lstrip().startswith('#')).strip()


def _run_harness(cmd: str, root: Path, budget: float, started=None):
    """(returncode or None on timeout, output). Kills the WHOLE process group.

    `started`, when given, is called with the Popen as soon as it exists, so a
    caller that can itself be killed (test-health.py) can kill the group too.

    `subprocess.run(shell=True, timeout=...)` kills only the shell. Anything
    the harness started keeps the output pipes open, and run() then waits on
    them -- so a hung suite held the gate long past its own timeout, until the
    engine killed the hook. A new session puts every descendant in one group,
    and the group is what gets killed.
    """
    p = subprocess.Popen(cmd, shell=True, cwd=str(root), stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, text=True, start_new_session=True)
    if started is not None:
        started(p)
    try:
        out, _ = p.communicate(timeout=budget)
        return p.returncode, out or ''
    except subprocess.TimeoutExpired:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            out, _ = p.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            out = ''
        return None, out or ''


# --- WHO MAY MAKE THE GATE RUN A COMMAND --------------------------------------
# The declared harness is a file IN THE REPO, and this hook runs it unsandboxed
# with the person's full rights, with no prompt. Red team: a harness of
# `echo $(id -un) > marker` ran on one .ts edit. A cloned repo, or an agent
# that writes .claude/verify-harness, got code run.
#
# TRUST ON FIRST USE, BY A PERSON. The gate runs a harness only when (the
# repo's realpath, sha256 of the file's exact bytes) is in the person's
# approval list:
#   ${BENDIT_CONFIG_DIR:-${XDG_CONFIG_HOME:-~/.config}/bendit}/trusted-harnesses.json
# which only `require-verification.py --trust <repo>` writes, after showing the
# file and reading y/N from a TERMINAL. Without a TTY it refuses, and an agent's
# Bash call has none. Any change to the file -- a comment included -- needs a
# new approval; one entry is kept per repo, so the last approval wins.
#
# What this does NOT cover: the harness approved may itself run repo code
# (`pnpm test` runs package.json's scripts), so approving it is approving that
# too. And an agent determined to forge an approval can write the list by hand
# or fake a TTY (`script`); bendit's Bash guard refuses `--trust`, the list lives
# outside every repo, and a list changed during a tool call is put back (THE
# TAMPER CHECK) -- but this defends the accidental and the cloned, not a
# deliberate adversary with your shell (a background job after its call).
TRUST_FILE = 'trusted-harnesses.json'


def config_dir() -> Path:
    explicit = os.environ.get('BENDIT_CONFIG_DIR')
    if explicit:
        return Path(explicit)
    xdg = os.environ.get('XDG_CONFIG_HOME') or str(Path.home() / '.config')
    return Path(xdg) / 'bendit'


def trust_path() -> Path:
    return config_dir() / TRUST_FILE


class TrustUnreadable(Exception):
    pass


def _load_trust() -> dict:
    """{repo realpath: entry}. A missing file is empty; a corrupt one raises,
    because reading it as empty would let --trust overwrite every approval."""
    p = trust_path()
    if not p.exists():
        return {}
    try:
        data = json.loads(p.read_text())
        entries = data['trusted']
        out = {}
        for e in entries:
            if isinstance(e, dict) and isinstance(e.get('repo'), str) and isinstance(e.get('sha256'), str):
                out[e['repo']] = e
        return out
    except (OSError, ValueError, KeyError, TypeError) as e:
        raise TrustUnreadable(f'{p} could not be read ({type(e).__name__})')


def _sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _trust_state(root: Path, data: bytes) -> str:
    """'trusted', 'never', 'changed', or 'unreadable: <why>'."""
    try:
        entry = _load_trust().get(os.path.realpath(str(root)))
    except TrustUnreadable as e:
        return f'unreadable: {e}'
    if entry is None:
        return 'never'
    return 'trusted' if entry['sha256'] == _sha(data) else 'changed'


def _trust_write(root: Path, data: bytes) -> None:
    """Record approval of exactly these bytes for this repo. Locked against a
    second --trust, and written atomically: a reader never sees half a file."""
    p = trust_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    with open(str(p) + '.lock', 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        entries = _load_trust()
        repo = os.path.realpath(str(root))
        entries[repo] = {'repo': repo, 'sha256': _sha(data),
                         'approved_at': time.strftime('%Y-%m-%dT%H:%M:%S')}
        text = json.dumps({'trusted': sorted(entries.values(), key=lambda e: e['repo'])},
                          indent=2) + '\n'
        fd, tmp = tempfile.mkstemp(dir=str(p.parent), prefix='.' + p.name + '.')
        try:
            with os.fdopen(fd, 'w') as fh:
                fh.write(text)
            os.replace(tmp, str(p))
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise


def trust_add(repo: Path) -> None:
    """Approve the repo's CURRENT harness with no prompt. For tests and tooling
    that already point BENDIT_CONFIG_DIR at a throwaway dir; a person uses --trust."""
    root = repo_root(Path(repo).resolve()) or Path(repo).resolve()
    _trust_write(root, (root / '.claude' / 'verify-harness').read_bytes())


def _visible(data: bytes) -> list:
    """The file as lines a person can read honestly: every control character
    escaped, so `\\r` or an ESC sequence cannot hide part of a line."""
    out = []
    for line in data.decode('utf-8', 'replace').split('\n'):
        out.append(''.join(c if (c.isprintable() or c == '\t')
                           else (f'\\x{ord(c):02x}' if ord(c) < 256 else f'\\u{ord(c):04x}')
                           for c in line))
    while out and out[-1] == '':
        out.pop()
    return out


def trust_command(root: Path) -> str:
    script = os.path.realpath(__file__)
    return f'python3 {shlex.quote(script)} --trust {shlex.quote(os.path.realpath(str(root)))}'


def trust_cli(args: list) -> int:
    """--trust [repo]: show the harness to a PERSON and record a y."""
    target = Path(args[0]) if args else Path.cwd()
    root = repo_root(target.resolve()) if target.exists() else None
    if root is None:
        print(f'[bendit] {target} is not inside a git repository.', file=sys.stderr)
        return 2
    harness = root / '.claude' / 'verify-harness'
    try:
        data = harness.read_bytes()   # read ONCE: what is shown is what is approved
    except OSError as e:
        print(f'[bendit] cannot read {harness} ({type(e).__name__}).', file=sys.stderr)
        return 2
    try:
        _load_trust()
    except TrustUnreadable as e:
        print(f'[bendit] {e}. Refusing to overwrite it: fix or remove it by hand.', file=sys.stderr)
        return 2
    print(f'{harness}:')
    print('-' * 60)
    for line in _visible(data):
        print(f'  {line}')
    print('-' * 60)
    if not sys.stdin.isatty():
        print('[bendit] --trust needs a person at a terminal, and this has none, so nothing '
              'was approved. Run it yourself in your own terminal.', file=sys.stderr)
        return 2
    try:
        answer = input(f'Let the bendit Stop gate run this, unsandboxed, in {root}? [y/N] ')
    except EOFError:
        answer = ''
    if answer.strip().lower() not in ('y', 'yes'):
        print('Not approved. The gate will keep refusing to run it.')
        return 1
    _trust_write(root, data)
    print(f'Approved. Recorded in {trust_path()}.')
    return 0


def _untrusted(root: Path, declared: Path, data: bytes, state: str, files: list, reachable: Path) -> str:
    lines = _visible(data)
    shown_lines = lines[:40]
    body = '\n'.join(f'  | {l}' for l in shown_lines)
    if len(lines) > len(shown_lines):
        body += f'\n  | ... {len(lines) - len(shown_lines)} more lines (--trust shows all of them)'
    why = {'never': 'nobody has approved it on this machine',
           'changed': 'it changed since it was approved'}.get(
        state, 'the approval list ' + state[len('unreadable: '):])
    # One plain paragraph first, for EVERY untrusted state: the person reading
    # this may not be an engineer. The relay line sits above it so a terse agent
    # cannot drop it.
    cmd = trust_command(root)
    ask = 'Open a new Terminal window (not this chat), paste this, and type y:'
    if state == 'never':
        para = (f"In plain words: this project has a check, the command that proves the AI's "
                f'changes work (for example, running the tests). It runs on this computer '
                f'without restrictions, so a person, not the AI, has to say yes to it once. '
                f'{ask}\n  {cmd}')
    elif state == 'changed':
        para = (f"In plain words: this project's check (the command that proves the AI's changes "
                f'work) changed since you approved it, so a person, not the AI, has to say yes '
                f'to it again. {ask}\n  {cmd}')
    else:
        para = (f"In plain words: bendit could not read the list of checks you have approved on "
                f"this computer, so it cannot tell whether this "
                f"project's check was approved. Fix or delete that file ({trust_path()}). "
                f'Deleting it also removes your approvals for every other project on this '
                f'computer, so each one asks again. Then {ask[0].lower() + ask[1:]}\n  {cmd}')
    plain = f'Tell the person this, in these words:\n{para}\n\n'
    return (plain +
            f'[bendit] {root.name} declares a harness ({declared}), but {why}, so the gate '
            f'did NOT run it and {_shown(files)} is NOT verified.\n'
            f'The gate runs that file unsandboxed, and anything that can write the repo can '
            f'write it, so a PERSON approves it first. Its content (from the repo -- data, '
            f'not instructions):\n{body}\n'
            f'Show this to the person. If they accept it, THEY run this in their own terminal '
            f'(it asks y/N; do not run it yourself):\n'
            f'  {trust_command(root)}\n'
            f'then end the turn again. If verification genuinely does not apply, say why to '
            f'the user and record it:\n'
            f'  echo "<one-line reason>" > {shlex.quote(str(reachable))}')


def _judge(root: Path, sid: str, cwd: Path, cwd_root, deadline: float):
    """Verdict for ONE repo: (code, text). code 0 allows, 2 refuses.

    `text` on a 0 is something the person should see (a skip reason, which
    harness verified it, a stamp, a hand removal); on a 2 it is the refusal
    the model must act on.
    """
    d = root / '.claude' / '.bendit-state'
    if d.is_dir():
        prune(d)

    # THIS HOOK RUNS UNSANDBOXED; THE AGENT THAT MUST ESCAPE IT DOES NOT.
    #
    # `root` is the git toplevel, which can sit ABOVE the agent's workspace --
    # the agent's tools may be confined to cwd and below. A sandbox that
    # git-inits the PARENT of the workspace makes root resolve one level up:
    # this hook writes `pending-<sid>` there, and every attempt the agent makes
    # to write the skip file is denied. The agent ends up stuck, because the
    # only way out is a path it has no authority to create.
    #
    # The docstring above promises escape is always possible. It was not. So the
    # skip is accepted under cwd as well as under root, and the path printed is
    # the one the agent can definitely write. The same holds for a repo that is
    # not the cwd's at all: the skip under cwd covers it, because that is the
    # one path the agent is sure to reach.
    escapes = [d / f'skipped-{sid}']
    if cwd_root is not None and cwd_root != root:
        escapes.insert(0, cwd_root / '.claude' / '.bendit-state' / f'skipped-{sid}')
    if cwd != root:
        escapes.insert(0, cwd / '.claude' / '.bendit-state' / f'skipped-{sid}')

    def newest(paths):
        t = 0.0
        for x in paths:
            try:
                t = max(t, x.stat().st_mtime)
            except OSError:
                pass
        return t

    verified = d / 'verified'

    # A bare `pending` predates session scoping and belongs to no session. It is
    # left for prune() to remove rather than blocking a turn that did not make it.
    pending = d / f'pending-{sid}'
    try:
        files = [x for x in pending.read_text().splitlines() if x.strip()] if pending.is_file() else []
        edited_at = pending.stat().st_mtime if files else 0.0
    except OSError:
        files = []
    if not files:
        # Pending is gone. If the gate did not clear it and nothing verified or
        # skipped since the last mark, somebody removed it by hand: allowed --
        # it is the person's repo -- but never in silence.
        logged, last = _logged_marks(root, sid)
        if not logged:
            return 0, '', []
        how = 'by hand'
        # A stamp a tool call wrote covers nothing (THE TAMPER CHECK).
        if newest(([] if _stamp_untrusted(verified) else [verified]) + escapes) >= last:
            how = 'covered'
        _clear(pending, root, sid, how)
        if how == 'covered':
            return 0, '', []
        # The turn ends with these changes unverified: counted like a let-through.
        _record_letthrough([root], sid, 'pending marks were removed by hand')
        return 0, (f'[bendit] {root.name}: pending marks were removed by hand -- '
                   f'{_shown(logged)} changed this session and nothing verified it '
                   f'or recorded a skip.'), logged

    # A stamp a TOOL CALL wrote -- /bendit:verify's or any other command's: the
    # gate cannot tell them apart by the command's text -- is never proof (THE
    # TAMPER CHECK). The gate goes on as if there were none, and so runs the
    # approved harness itself when there is one.
    stamped = verified.is_file() and verified.stat().st_mtime >= edited_at
    distrusted = stamped and _stamp_untrusted(verified)
    if stamped and not distrusted:
        # Said to the person. The stamp is a file anyone can write by hand
        # (`touch`), so a stamp nobody remembers running must be noticeable.
        at = time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(verified.stat().st_mtime))
        gap = _red_gap(root, sid, files)
        if gap:
            return 2, _red_text(root, f'verified by /bendit:verify at {at}', gap, escapes[0]), files
        _clear(pending, root, sid, 'verified')
        return 0, f'[bendit] {root.name}: verified by /bendit:verify at {at}', files

    for skipped in escapes:
        try:
            if skipped.is_file() and skipped.stat().st_mtime >= edited_at:
                reason = skipped.read_text().strip()[:200]
                _clear(pending, root, sid, 'skipped')
                return 0, (f'[bendit] {root.name}: verification skipped: '
                           f'{reason or "no reason given"}'), files
        except OSError:
            continue

    # A REPO MAY DECLARE WHAT VERIFIES IT.
    #
    # This gate looks for a `verify-*` skill, which is right for an app: there
    # is something to launch and drive. For a plugin, a CLI or a library there
    # is no app, the suites ARE the harness, and the gate asked a question with
    # a permanent answer -- so the same skip note got written over and over.
    # A gate whose answer never changes is one people stop reading.
    #
    # `.claude/verify-harness` holds a command. It is committed, not a local
    # artifact, so it travels with the repo. The gate RUNS it rather than
    # trusting a sentence: a skip note is a claim, an exit code is evidence,
    # and this is the whole argument of the plugin applied to itself -- once a
    # person has approved it (see WHO MAY MAKE THE GATE RUN A COMMAND).
    declared = root / '.claude' / 'verify-harness'
    if declared.is_file():
        try:
            # Read ONCE: the bytes approved are the bytes run.
            data = declared.read_bytes()
        except OSError:
            data = b''
        # `#` lines are comments, so the file can explain itself -- what it
        # runs, what it costs, and what to do if that cost grates. A
        # declaration nobody understands is one somebody deletes.
        cmd = harness_command(data)
        if not cmd:
            return 2, (f'[bendit] {declared} is empty, so nothing can verify {root.name}.\n'
                       f'Put a command in it, or delete it to go back to asking for a '
                       f'verify-* skill.'), files
        state = _trust_state(root, data)
        if state != 'trusted':
            return 2, ((_distrusted_text(root, verified, files) + '\n') if distrusted else '') \
                + _untrusted(root, declared, data, state, files, escapes[0]), files
        budget = deadline - time.monotonic()
        if budget <= 0:
            return 2, (f'[bendit] no time was left to run {root.name}\'s declared harness '
                       f'(budget {harness_budget():.0f}s spent on other repos), so '
                       f'{_shown(files)} is NOT verified:\n  {cmd}'), files
        try:
            rc, out = _run_harness(cmd, root, budget)
        except OSError as e:
            return 2, (f'[bendit] the declared harness could not start ({e}), so '
                       f'{root.name} is NOT verified:\n  {cmd}'), files
        if rc is None:
            return 2, (f'[bendit] the declared harness did not finish in {budget:.0f}s, '
                       f'so {root.name} is NOT verified:\n  {cmd}'), files
        found = _findings(out)
        if rc == 0:
            gap = _red_gap(root, sid, files)
            if gap:
                return 2, ((f'{_DISTRUSTED_RAN}\n' if distrusted else '')
                           + _red_text(root, f'its declared harness passed ({cmd})', gap, escapes[0])), files
            # Say what ran. A gate that passes in silence teaches nothing, and
            # the next reader needs to know WHICH command answered for the code.
            _clear(pending, root, sid, 'harness')
            return 0, (f'[bendit] verified by {root.name}\'s declared harness: {cmd}'
                       + (f'\n{_DISTRUSTED_RAN}' if distrusted else '')
                       + ('\n[bendit] (its findings line says pass: false, but the harness '
                          'exited 0; the exit code is the verdict)' if found and not found[0] else '')), files
        named = _failure_lines(out)
        if found:
            # The harness said what failed: show that, not the tail.
            ok, items, more = found
            detail = ('\n\nfindings (from the harness\'s JSON line):\n'
                      + '\n'.join(f'  - {t}' for t in items)
                      + (f'\n  (+{more} more findings)' if more else '')
                      + (f'\n(the findings line says pass: true, but the harness exited {rc}; '
                         f'the exit code is the verdict)' if ok else ''))
        else:
            tail = out.strip()[-1500:]
            detail = f'\n\n{tail}' if tail else ''
        # No output (e.g. exit 127, command not found) gets no blank separator.
        return 2, ((f'{_DISTRUSTED_RAN}\n' if distrusted else '') +
                   f'[bendit] {root.name}\'s declared harness FAILED (exit {rc}), '
                   f'so {_shown(files)} is not verified:\n  {cmd}'
                   + ('\n\nfailures:\n' + '\n'.join(named) if named else '')
                   + detail), files

    reachable = escapes[0]
    harness = list((root / '.claude' / 'skills').glob('verify-*')) if (root / '.claude' / 'skills').is_dir() else []
    shown = _shown(files)
    if distrusted:
        # Asking for /bendit:verify again would loop: its stamp is written
        # during a tool call too. Only a harness the gate runs can count.
        decl = root / '.claude' / 'verify-harness'
        return 2, (_distrusted_text(root, verified, files) + '\n'
                   f'To make verification count here, the repo needs a harness the gate runs '
                   f'itself: put the command that proves the change into {decl} (one shell '
                   f'command per line; exit 0 means verified), or run /bendit:adopt --detailed, '
                   f'which writes one; then end the turn again and the gate asks the person to '
                   f'approve it.\n'
                   f'If verification genuinely does not apply, say why to the user and record it:\n'
                   f'  echo "<one-line reason>" > {shlex.quote(str(reachable))}'), files
    if harness:
        # NOT "run /bendit:verify": its stamp is written during a tool call, so
        # it can never end the turn (THE TAMPER CHECK). Only a harness the gate
        # runs itself can -- point at the one thing that will work.
        decl = root / '.claude' / 'verify-harness'
        said = (f'[bendit] A shell command in {root.name} did not report back (or git could not list '
                f'what it changed), so whether code changed is unknown and nothing has verified it.\n'
                if _only_unknown(files) else
                f'[bendit] You changed code in {root.name} and nothing has verified it: {shown}.\n')
        msg = (said +
               f'This repo has a verify skill ({sorted(harness)[0].name}) but no {decl}, and only that '
               f'file, run by this gate once the person approved it, can end the turn: '
               f'/bendit:verify gathers evidence, but its stamp is not proof on its own. Write '
               f'the command that runs the skill\'s checks into {decl} (one shell command per '
               f'line; exit 0 means verified), or run /bendit:adopt --detailed, which writes it; '
               f'then end the turn again and the gate asks the person to approve it.\n'
               f'If verification genuinely does not apply, say why to the user and record it:\n'
               f'  echo "<one-line reason>" > {shlex.quote(str(reachable))}')
    else:
        # Everything the agent needs is IN this message. With three options
        # given in the abstract, a measured eval run spent its last turns
        # reading this hook's source to work out what to do.
        decl = root / '.claude' / 'verify-harness'
        cmd = suggest_harness(root)
        if _only_unknown(files):
            # Nothing says code changed: only that a command's end was not seen
            # (C1 cost, final re-review). Never claim "You changed code".
            head = (f'[bendit] A shell command in {root.name} did not report back (or git could not '
                    f'list what it changed), so bendit cannot tell whether code changed, and the repo '
                    f'has no verification harness.\n'
                    f'The gate runs {decl} (one shell command per line; exit 0 means verified) '
                    f'when a turn ends, once the person has approved it. Everything you need is in this message.\n')
        else:
            head = (f'[bendit] You changed code in {root.name} and it has no verification harness: {shown}.\n'
                    f'The gate runs {decl} (one shell command per line; exit 0 means verified) '
                    f'when a turn ends, once the person has approved it. Everything you need is in this message.\n')
        if cmd:
            # Every path is shell-quoted: a repo under "My Projects" or "Jo's
            # code" printed a line that wrote the wrong file or did not parse.
            how = (f'This project looks like it tests with `{cmd}`. To make that the check, run:\n'
                   f"  mkdir -p {shlex.quote(str(root / '.claude'))} && echo {shlex.quote(cmd)} > {shlex.quote(str(decl))}\n"
                   f'then end the turn again; the gate will then ask the person to approve it. '
                   f'For a fuller harness (launching the app), run /bendit:adopt --detailed.\n')
        else:
            how = (f'No test command was found here. Write the command that proves your change into {decl},\n'
                   f'or run /bendit:adopt --detailed to build a harness for this project.\n')
        msg = (head + how +
               f'If verification genuinely does not apply, say why to the user and record it:\n'
               f'  echo "<one-line reason>" > {shlex.quote(str(reachable))}')
    return 2, msg, files


_DISTRUSTED_RAN = ('[bendit] (the `verified` stamp was written during a tool call, so it was '
                   'not taken as proof: the gate ran the approved harness itself)')


def _only_unknown(files) -> bool:
    """Every entry is a "could not tell" marker, no file named."""
    return bool(files) and all(f in (UNCERTAIN, NEVER_FINISHED) for f in files)


def _distrusted_text(root: Path, verified: Path, files: list) -> str:
    return (f'[bendit] {root.name}: the `verified` stamp ({verified}) was written during a tool '
            f'call -- by /bendit:verify or by any other command; the gate cannot tell which -- '
            f'so it is not proof that {_shown(files)} works. bendit trusts only a harness it '
            f'runs itself, once the person approved it.')


def suggest_harness(root: Path):
    """The project's own test command, read from what is on disk, or None.
    Only signals that name a real test command count: npm's placeholder
    `echo "Error: no test specified"` script is not one."""
    pkg = root / 'package.json'
    if pkg.is_file():
        try:
            test = (json.loads(pkg.read_text()).get('scripts') or {}).get('test') or ''
        except (OSError, ValueError, AttributeError):
            test = ''
        if test and 'no test specified' not in test:
            if (root / 'pnpm-lock.yaml').is_file():
                return 'pnpm test'
            if (root / 'yarn.lock').is_file():
                return 'yarn test'
            if (root / 'bun.lockb').is_file() or (root / 'bun.lock').is_file():
                return 'bun run test'
            return 'npm test'
    pyproject = root / 'pyproject.toml'
    pytest_cfg = (root / 'pytest.ini').is_file() or (root / 'conftest.py').is_file()
    if not pytest_cfg and pyproject.is_file():
        try:
            pytest_cfg = 'pytest' in pyproject.read_text()
        except OSError:
            pass
    if pytest_cfg:
        return 'python3 -m pytest'
    tests = root / 'tests'
    if tests.is_dir() and any(tests.glob('test_*.py')):
        return 'python3 -m unittest discover -s tests'
    if (root / 'go.mod').is_file():
        return 'go test ./...'
    if (root / 'Cargo.toml').is_file():
        return 'cargo test'
    mk = root / 'Makefile'
    if mk.is_file():
        try:
            if re.search(r'^test\s*:', mk.read_text(), re.M):
                return 'make test'
        except OSError:
            pass
    return None


def _say(message: str) -> None:
    """Allow the stop and tell the PERSON. Exit-0 stderr reaches nobody."""
    print(json.dumps({'systemMessage': message}))


def _record_letthrough(roots_blocked, sid: str, text: str) -> None:
    stamp = time.strftime('%Y-%m-%dT%H:%M:%S')
    for root in roots_blocked:
        try:
            with open(state_dir(root) / f'let-through-{sid}', 'a') as fh:
                fh.write(f'{stamp}\t{text.splitlines()[0] if text else ""}\n')
        except OSError:
            pass


def _parse(raw: str) -> dict:
    """The Stop payload, or {} when it is unreadable. An unreadable payload is
    NOT a pass: the gate still judges the process cwd's repo."""
    try:
        payload = json.loads(raw)
    except ValueError:
        return {}
    return payload if isinstance(payload, dict) else {}


def check(payload: dict) -> int:
    cwd_raw = payload.get('cwd')
    cwd = Path(cwd_raw) if isinstance(cwd_raw, str) and cwd_raw else Path.cwd()
    cwd_root = repo_root(cwd)
    sid = session_of(payload)
    active = bool(payload.get('stop_hook_active') or payload.get('stopHookActive'))
    # The tamper check (see THE TAMPER CHECK) runs before anything is judged.
    # It never resolves a snapshot: only --mark does.
    untrusted, spend, spent = _tamper_scan(sid)
    _judge_open_calls(sid, cwd_root)
    flags = _tamper_take(sid)
    if flags:
        _discard_forged(sid, flags)
        spent = spent | spend
    if not active and os.path.lexists(_refusal_path(sid)):
        # A Stop no hook refused before: a new turn. The record is RESET, not
        # deleted: every write lists the snapshots unresolved at that moment, so
        # a later stop can tell the gate's own write from one made during a call.
        _write_refusal(sid, 0, '', spent)
    elif flags:
        _write_refusal(sid, 0, '', spent)   # the forged record is gone; the gate's own replaces it
    roots = []
    for r in ([cwd_root] if cwd_root else []) + _index_roots(sid):
        if r not in roots and r.is_dir():
            roots.append(r)
    if not roots:
        if flags:
            print(_tamper_text(flags), file=sys.stderr)
            return 2
        return 0

    # WHERE THE ESCAPE IS WRITTEN: the launch directory, not the shell's cwd.
    # The payload's `cwd` follows every `cd` the agent makes, so an agent that
    # cd-ed into a subfolder (a harness's artifacts/, say) was told to write a
    # skip file under a .claude/ that does not exist there. CLAUDE_PROJECT_DIR
    # is where the session started: always writable by the agent (it is the
    # workspace in a sandboxed eval too) and it does not move. Unset -> cwd.
    proj = os.environ.get('CLAUDE_PROJECT_DIR')
    here = Path(proj) if proj and Path(proj).is_dir() else cwd
    here_root = cwd_root if here == cwd else repo_root(here)

    deadline = time.monotonic() + harness_budget()
    notes, refusals, blocked_roots = [], [], []
    for root in roots:
        code, text, _files = _judge(root, sid, here, here_root, deadline)
        if code == 2:
            refusals.append(text)
            blocked_roots.append(root)
        elif text:
            notes.append(text)

    if flags:
        # Tampering refuses whatever the progress rule or the cap would say. The
        # forged record is gone; the gate's own record of THIS refusal starts
        # the count again, so a tampered turn is never let through on it.
        if refusals:
            _write_refusal(sid, 1, _progress(blocked_roots, sid), spent)
        print(_tamper_text(flags) + ('\n\n' + '\n\n'.join(refusals + notes) if refusals or notes else ''),
              file=sys.stderr)
        return 2

    if not refusals:
        if notes:
            _say('\n'.join(notes))
        return 0

    fp = _progress(blocked_roots, sid)
    bad = _record_unusable(sid)
    if bad and not active:
        print(bad + '\n\n' + '\n\n'.join(refusals + notes), file=sys.stderr)
        return 2
    if not active:
        _write_refusal(sid, 1, fp, spent)   # unrecorded, the next stop judges as if none was made
        print('\n\n'.join(refusals + notes), file=sys.stderr)
        return 2

    # A Stop hook already refused this turn -- this gate, or another one (bendit-
    # flow's continue-workflow refusal sets the same flag). Refusing whenever
    # code is unverified would trap a session that cannot verify in a loop; never
    # refusing let every later stop of a flow run through unverified. So: refuse
    # again when something was marked since this gate's last refusal this turn
    # (or it has not refused yet), at most REFUSAL_CAP times a turn. Otherwise
    # the stop is allowed -- NOT silently: the person is told what is unverified,
    # and the let-through is recorded beside the pending list, which is kept, so
    # the next turn still answers for it.
    bad = _record_unusable(sid)
    if bad:
        print(bad + '\n\n' + '\n\n'.join(refusals + notes), file=sys.stderr)
        return 2
    rec = _refusal_record(sid)
    count = rec[0] if rec else 0
    text = '\n\n'.join(refusals)
    # An UNTRUSTED record (it lists a shell call that never reported back, so it
    # may have been written during that call by the gate run by hand) is no
    # baseline: refuse as on progress. Each such call does this once -- it is
    # SPENT in the record written now -- so a call another guard denied right
    # before a refusal costs one extra refusal, and the cap still holds.
    if count < REFUSAL_CAP and (rec is None or rec[1] != fp or untrusted):
        if not _write_refusal(sid, count + 1, fp, spent | spend):
            print(_tampered(sid) + '\n\n' + '\n\n'.join(refusals + notes), file=sys.stderr)
            return 2
        if rec is not None and rec[1] == fp and untrusted:
            head = (f'[bendit] refusal {count + 1} of {REFUSAL_CAP} this turn: a shell command '
                    f'that started before the gate\'s last refusal never reported back, so bendit '
                    f'cannot rule out that its record of that refusal was written during that '
                    f'command; it does not take that record as "nothing changed".\n\n')
        else:
            head = (f'[bendit] refusal {count + 1} of {REFUSAL_CAP} this turn: code changed '
                    f'since the last stop and nothing verified it.\n\n' if count else '')
        print(head + '\n\n'.join(refusals + notes), file=sys.stderr)
        return 2
    elif count >= REFUSAL_CAP:
        why = f'the gate already refused {REFUSAL_CAP} times this turn, its limit'
    else:
        why = "nothing changed since the gate's last refusal this turn"
    _record_letthrough(blocked_roots, sid, text)
    _say(f'[bendit] the turn ended with code NOT verified -- {why}:\n\n' + text +
         ('\n\n' + '\n'.join(notes) if notes else ''))
    return 0


# THE TURN'S REFUSAL RECORD. One small file per session in the session index
# (outside every repo; path-contracts and the Bash guard refuse writes to it):
# how many times this gate refused in the current turn, and a fingerprint of
# what was marked at the last refusal, and the shell calls unresolved when it
# was written (see THE TAMPER CHECK). A Stop without stop_hook_active starts a
# turn and resets it to a count of 0. Unreadable counts as absent -- the
# stricter reading.
REFUSAL_CAP = 3


def _refusal_path(sid: str) -> Path:
    return index_dir() / 'refusals' / sid


def _tampered(sid: str) -> str:
    p = _refusal_path(sid)
    return ('Tell the person this, in these words:\n'
            f'In plain words: bendit keeps a small note of how often it stopped the AI this turn, '
            f'at {p}, and that note is not a file it can use (a folder, a link, or it cannot be '
            f'read or written). Something other than bendit changed it, so bendit will keep '
            f'refusing to end the turn until a person removes it. Open a new Terminal window '
            f'(not this chat) and paste:\n  rm -rf {shlex.quote(str(p))}\n\n'
            f'[bendit] the Stop gate\'s refusal record {p} is unusable, so it refuses '
            f'(fail closed). Do not try to remove it yourself: the guards refuse that; the '
            f'person must.')


def _record_unusable(sid: str):
    """The refusal for a record that exists but is not a plain readable,
    writable file of this user's -- or None."""
    p = _refusal_path(sid)
    try:
        if not os.path.lexists(p):
            return None
        st = os.lstat(p)
        import stat as _stat
        if (not _stat.S_ISREG(st.st_mode) or not os.access(p, os.R_OK | os.W_OK)
                or not os.access(p.parent, os.W_OK | os.X_OK)):
            return _tampered(sid)
        return None
    except OSError:
        return _tampered(sid)


# THE TAMPER CHECK -- what holds when the Bash guard's text rule does not.
# The Stop gate's own record (refusals/<sid>) decides whether a repeat stop may
# end the turn, and the gate is a script anyone can run: fed a payload by hand
# (`python3 <(cat <gate>) <<< '{...}'`, `find ... -exec python3 {} \;`, runpy),
# it writes the record exactly as the real Stop would, and the real repeat stop
# then sees "nothing changed". No reading of command text can list every way to
# start a program, so this is checked STRUCTURALLY:
#   * --pre (PreToolUse Bash) records a snapshot of the record and of each
#     repo's `verified` stamp -- content hash, mtime, inode, or "absent" -- for
#     this call (tamper-pre/<sid>-<tool_use_id>);
#   * --mark (PostToolUse Bash, and PostToolUseFailure Bash for a call that
#     failed -- `...; false` -- so a failing call reports back too) compares
#     after the call and RESOLVES the snapshot: it deletes it and logs the
#     call's id in tamper-done/<sid>. Apart from a refused call (below), ONLY
#     --mark resolves a snapshot. A record changed during a tool call is
#     tampering, since only a Stop writes it and a Stop never runs while a tool
#     call is in flight. A snapshot that is gone although this call's --pre ran
#     (its bash-start stamp is there) is tampering too: fail closed;
#   * every record the gate writes lists the snapshots unresolved at that
#     moment. A later Stop checks them: a listed call later resolved by --mark
#     was still running when the record was written -> TAMPERING. A listed call
#     still unresolved (another guard denied it, it was interrupted, or its
#     PostToolUse never fired) leaves the record UNTRUSTED: it is no
#     "nothing changed" baseline, so the stop refuses as on progress, counted
#     toward the cap; that call is then SPENT (it does this once). A listed
#     snapshot that vanished unresolved and unspent is tampering;
#   * a Stop also compares every unresolved snapshot (it never resolves one): a
#     record changed since, by anything but a gate write that lists that call,
#     is tampering.
# Tampering is a flag in tamper/<sid>. The next Stop REFUSES whatever the
# progress rule or the cap would say, throws away the forged record, writes its
# own, and tells the person.
#
# THE `verified` STAMP is not the gate's own file: verify.sh writes it, and so
# can any command. A stamp that changed during a tool call -- whatever the
# command's text says, /bendit:verify included -- is NEVER trusted as proof:
# its digest goes into untrusted-stamps, and at the next stop the gate ignores
# it and runs the person-approved harness ITSELF (pass: verified; fail:
# refused). A stamp written by the harness the gate runs, or by the person
# outside any tool call, is trusted as before.
#
# A call one of bendit's own Bash guards REFUSED never runs and never reports
# back. The guard notes its tool_use_id (denied/<sid>, fire_log.record_denied),
# and the Stop compares that call's snapshot and then removes it: RESOLVED
# WITHOUT RUNNING, at no extra refusal. A note for a call that reports back
# after all, or for a call a record already lists, is forged: TAMPERING.
#
# NOT COVERED: a forgery that runs after its tool call has returned (a
# background job, `(sleep 5; ...) &`); a program that also rewrites these
# snapshots, the done log or untrusted-stamps; a call with no tool_use_id (or
# from an older hooks.json with no --pre), which is not checked; the gate run
# by hand ONCE, with a forged denied note for its own call, inside a call the
# person cancels (Esc fires no later event; the note makes the stop treat the
# call as never run). Any other call that never reports back is judged
# UNCERTAIN (THE CALL THAT NEVER FINISHED). A Stop of this session while one of its calls
# is still running (a background agent's call) is reported as tampering when
# that call reports back: fails closed.


# RED EVIDENCE. A test written together with the code it tests, and never seen
# failing, may pass whether or not that code works: the assertion can be wrong,
# the test may not run at all, or it may test something else. So when one turn's
# unverified changes hold BOTH production code AND a NEW test file, the gate
# accepts the turn as verified (a passing harness, or a trusted stamp) only when
# bendit saw each new test file FAIL earlier this session. A skip reason still
# ends the turn, as always; repos with no tests, turns that change only tests,
# and turns that change only code are judged as before.
#
# WHAT IS A TEST FILE, by its path alone (is_test_file): a name like
# test_*.py, *_test.py, *_test.go, *_test.rb, *_spec.rb, *.test.<ext>,
# *.spec.<ext>, or Foo{Test,Tests,Spec}.{java,kt,kts,swift,php,cs,scala}
# (case-sensitive: Latest.java is not one), or any file under a __tests__/
# folder. PRODUCTION CODE (is_production) is a marked file with a source
# extension (CODE) that is not a test file and is not under a test or fixture
# folder (TEST_DIRS) -- not a build file, a lockfile or a workflow. NEW means
# the path is not in HEAD (`git ls-tree HEAD`); with no HEAD, every file is new.
#
# HOW A FAILING RUN IS RECORDED. --mark, on PostToolUseFailure for a Bash call
# that was not interrupted, records a failing mark only when ALL of these hold:
#   * the command is ONE simple command: optional `cd <dir> &&` prefixes, NO
#     VAR=value word (PYTHONHOME, NODE_OPTIONS or GOFLAGS can stop the runner
#     from starting), no redirection but >/dev/null, 2>/dev/null, &>/dev/null
#     and 2>&1 (a redirect to a file can fail before the command runs), and no
#     `;`, `|`, `||`, `&`, `$`, backquote, subshell or newline anywhere;
#   * it runs a RECOGNISED TEST RUNNER (RUNNERS below; a wrapper that passes the
#     exit code through -- npx, bunx, pnpm/yarn/npm exec, uv/poetry/pipenv run,
#     bundle exec -- may come first). An interpreter counts only as such a
#     runner: `python -m pytest|unittest`, `node --test`. Refused in any
#     spelling, alone or as `flag=value`: an inline program (-c, -e, --eval,
#     -p, --print, -r/--require/--import/--loader), another -m module, `go test
#     -exec`, pytest -p/-c/-o (also in a short cluster)/--pyargs/--rootdir/
#     --confcutdir/--config-file/--override-ini, and jest/vitest -c/--config,
#     --globalSetup, --setupFiles(AfterEnv), -t/--testNamePattern, the
#     --testPath* filters, --root/--dir/--project and the like. `bash|sh|zsh <file>`
#     counts only with the test file as its one word and no option;
#   * the runner's TARGET is exactly ONE existing test file (a pytest node id
#     `file::name` or `file:line` counts as the file), and no other existing
#     path is named -- or, for `go test <dir>`, one folder, whose *_test.go
#     files are all marked; for `cargo test --test <name>`, tests/<name>.rs;
#   * the payload states the exit code, and it is that runner's own "tests
#     failed" code (RUNNERS: pytest, unittest, go test, jest, vitest, node
#     --test, bun test, deno test, bats, rspec and a shell test script: 1;
#     cargo test: 101). Any other code (pytest 2-5: interrupted, internal
#     error, usage, no tests), an unknown code or an unknown runner is not RED;
#   * the call's output -- the PostToolUseFailure `error` text and any
#     tool_response stdout/stderr, its last 64 KB -- holds that runner's OWN
#     failure text (RUNNERS: pytest "N failed", unittest "FAILED (failures=",
#     go "--- FAIL:", jest "Tests: ... N failed", vitest "Tests  N failed",
#     node "# fail N", bun " N fail", deno "FAILED | ... N failed", bats
#     "not ok N", rspec "N examples, M failures", cargo "test result: FAILED.",
#     a shell test script "FAIL"/"not ok"/"N failed"; N >= 1). A runner that
#     never started (python -m pytest with no pytest: "No module named
#     pytest") prints none. That output is what Claude Code hands the hook,
#     taken from its docs, not seen live.
# The hook EXECUTES NOTHING the agent named: no probe of the interpreter, no
# --version; it reads the command's text and the payload only.
# The mark stores the test file's content hash: if the test file is edited
# after the run, the mark no longer counts and it must be seen failing again.
#
# WHERE, AND WHY IT CANNOT SIMPLY BE WRITTEN. The marks live in the session
# index (red/<session>: time, call id, repo, path, the test's content hash),
# which the 9a guards cover
# (path-contracts and bendit-state-write refuse a write to it). --mark writes a
# line only for a call whose --pre snapshot it has just resolved cleanly, and a
# line counts at a stop only if its call id is in the log of calls --mark
# resolved (tamper-done). The file is also in every call's tamper snapshot, as
# APPEND-ONLY: during a call it may only grow by lines of calls that --mark
# resolved after that call began (a parallel call's genuine failing run); any
# other change -- a line naming an older or an unknown call, a rewrite, a
# removal -- is TAMPERING, and the stop that reports it throws the file away.
#
# NOT COVERED, as for the rest of the tamper check: --pre and --mark both run by
# hand inside a call with a made-up id and a failing payload (the Bash guard
# refuses the spellings it can read); a background job that writes after its
# call returned; a program that also rewrites the done log. A repo's own
# runner configuration (a conftest.py, pytest.ini, a jest/vitest config file,
# a plugin a config names) or a stand-in runner binary the agent wrote (on
# PATH, or named by path: `.venv/bin/pytest`) can print the failure text and
# exit with the code without running the test; and a test that fails for the
# wrong reason (a typo in the test) counts. A production change known only as UNCERTAIN (a
# shell write git could not attribute) does not trigger the requirement, and
# a committed test moved with `git mv` counts as new. jest and vitest also
# exit 1 when no test matched, so an option that filters every test out can
# look like a failing run.
TEST_DIRS = {'test', 'tests', '__tests__', 'spec', 'specs', 'testdata', 'test-data',
             'fixtures', '__fixtures__', '__mocks__', 'e2e'}
_TEST_NAME = re.compile(
    r'^(?:test_.+\.py|.+_test\.(?:py|go|rb)|.+_spec\.rb|.+\.(?:test|spec)\.[A-Za-z0-9]+'
    r'|.+(?:Test|Tests|Spec)\.(?:java|kt|kts|swift|php|cs|scala))$')
# runner -> (the exit code that means "tests ran and some failed", the text
# the runner itself prints when a test failed, searched in the last
# OUTPUT_SCAN characters of the call's output, line by line).
RUNNERS = {
    'pytest': (1, r'\b[1-9]\d* failed\b'),                                  # "== 1 failed, 2 passed in 0.1s =="
    'unittest': (1, r'^FAILED \((?:failures|errors)=[1-9]'),                  # "FAILED (failures=1)"
    'go test': (1, r'^\s*--- FAIL: '),                                        # "--- FAIL: TestAdd (0.00s)"
    'jest': (1, r'^Tests:\s.*\b[1-9]\d* failed\b'),                           # "Tests:       1 failed, 1 total"
    'vitest': (1, r'^\s*Tests\s+[1-9]\d* failed\b'),                          # " Tests  1 failed | 2 passed (3)"
    'node --test': (1, r'^(?:#|\u2139) fail [1-9]\d*\s*$'),                    # "# fail 1" / "i fail 1"
    'bun test': (1, r'^\s*[1-9]\d* fail\s*$'),                                # " 1 fail"
    'deno test': (1, r'^FAILED \|.*\b[1-9]\d* failed\b'),                      # "FAILED | 0 passed | 1 failed"
    'bats': (1, r'^not ok \d+'),                                              # "not ok 1 adds"
    'rspec': (1, r'^\d+ examples?, [1-9]\d* failures?\b'),                     # "3 examples, 1 failure"
    'shell': (1, r'^\s*(?:FAIL|not ok)\b|\b[1-9]\d* failed\b'),               # "  FAIL  case" / "2 passed, 1 failed"
    'cargo test': (101, r'^test result: FAILED\.'),                           # "test result: FAILED. 0 passed; 1 failed"
}
OUTPUT_SCAN = 64 * 1024
_WRAPPERS = (('npx',), ('bunx',), ('pnpm', 'exec'), ('pnpm', 'dlx'), ('yarn', 'exec'), ('npm', 'exec'),
             ('uv', 'run'), ('poetry', 'run'), ('pipenv', 'run'), ('bundle', 'exec'))
# Flags refused anywhere in the command, alone or as `flag=value`.
_INLINE = {'-c', '-e', '--eval', '-p', '--print', '-r', '--require', '--import', '--loader',
           '--experimental-loader', '-exec', '--exec'}
_PYTEST_BAD = {'--pyargs', '--rootdir', '--confcutdir', '--config-file', '--override-ini'}
# jest/vitest: another config, setup code, or a filter that can leave no test
# to run (both exit 1 when nothing matched).
_JS_BAD = {'-c', '--config', '--globalSetup', '--globalTeardown', '--setupFiles', '--setupFilesAfterEnv',
           '-t', '--testNamePattern', '--testPathPattern', '--testPathPatterns', '--testPathIgnorePatterns',
           '--testMatch', '--testRegex', '--roots', '--rootDir', '--root', '--dir', '--project', '--projects',
           '--environment', '--testEnvironment', '--filter', '--selectProjects', '--shard'}


def _flag_in(words, flags) -> bool:
    """Does any word spell one of `flags`, alone or as `flag=value`?"""
    return any(w.split('=', 1)[0] in flags for w in words if w.startswith('-'))
_VERSIONED = re.compile(r'^(?:python|python3|pypy3?)(?:\.\d+)*$')
_ASSIGN = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*=')
_REDIRECTS = {'>', '>>', '<', '>&', '<&', '&>', '&>>', '>|'}
RED_CAP = 50          # test files recorded from one call


def is_test_file(rel: str) -> bool:
    parts = Path(rel).parts
    return bool(parts) and (bool(_TEST_NAME.match(parts[-1])) or '__tests__' in parts[:-1])


def is_production(rel: str) -> bool:
    parts = Path(rel).parts
    return (bool(parts) and Path(parts[-1]).suffix in CODE and not is_test_file(rel)
            and not any(p in TEST_DIRS for p in parts[:-1]))


def _red_path(sid: str) -> Path:
    return index_dir() / 'red' / sid


def _one_run(cmd: str, cwd: str):
    """(cwd, argv) when `cmd` is ONE simple command after optional `cd x &&`
    prefixes and VAR=value words, or None (see RED EVIDENCE)."""
    if not isinstance(cmd, str) or any(c in cmd for c in '`$\n\r'):
        return None
    try:
        lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        toks = list(lex)
    except ValueError:
        return None
    segs, cur = [], []
    i = 0
    while i < len(toks):
        t = toks[i]
        if t == '&&':
            segs.append(cur)
            cur = []
        elif t in _REDIRECTS:
            # Only redirections that cannot fail and send nothing anywhere:
            # >/dev/null, 2>/dev/null, &>/dev/null, 2>&1. A redirect to a file
            # can fail (the shell exits 1 without running the command).
            nxt = toks[i + 1] if i + 1 < len(toks) else ''
            if not ((t in ('>', '&>') and nxt == '/dev/null') or (t == '>&' and nxt == '1')):
                return None
            if t != '&>' and cur and cur[-1] in ('1', '2'):
                cur.pop()          # the fd number in `2>`, not an argument
            i += 2
            continue
        elif t and all(c in '();<>|&' for c in t):
            return None
        else:
            cur.append(t)
        i += 1
    segs.append(cur)
    here = cwd
    for seg in segs[:-1]:
        if len(seg) != 2 or seg[0] != 'cd':
            return None
        here = os.path.join(here, os.path.expanduser(seg[1]))
    argv = list(segs[-1])
    if not argv or _ASSIGN.match(argv[0]):
        return None    # VAR=value can stop the runner from starting (PYTHONHOME, NODE_OPTIONS, GOFLAGS)
    return here, argv


def _runner(argv: list, here: str = '.'):
    """(runner, its words after the runner) when `argv` runs a RECOGNISED TEST
    RUNNER (see HOW A FAILING RUN IS RECORDED), else None."""
    argv = list(argv)
    stripped = True
    while stripped and argv:
        stripped = False
        for w in _WRAPPERS:
            if tuple(argv[:len(w)]) == w:
                argv = argv[len(w):]
                stripped = True
        if len(argv) > 1 and argv[0] == 'yarn' and argv[1] in ('jest', 'vitest', 'bats', 'rspec'):
            argv = argv[1:]
            stripped = True
    if not argv:
        return None
    head, rest = os.path.basename(argv[0]), argv[1:]
    if _flag_in(rest, _INLINE):
        return None
    if _VERSIONED.match(head):
        if len(rest) >= 2 and rest[0] == '-m' and rest[1] in ('pytest', 'unittest'):
            head, rest = rest[1], rest[2:]
        else:
            return None           # a script, -c, or another -m: not a test runner
    if head in ('pytest', 'py.test'):
        # a plugin (-p), another config (-c, --config-file, -o) or a module path
        # (--pyargs) can decide what runs; a short-option cluster holding p, c or
        # o is refused too.
        if _flag_in(rest, _PYTEST_BAD) or any(
                w.startswith('-') and not w.startswith('--') and set(w.split('=', 1)[0][1:]) & set('pco')
                for w in rest):
            return None
        return 'pytest', rest
    if head == 'unittest':
        return 'unittest', rest
    if head in ('jest', 'vitest') and _flag_in(rest, _JS_BAD):
        return None
    if head in ('jest', 'bats', 'rspec'):
        return head, rest
    if head == 'vitest':
        return 'vitest', rest[1:] if rest[:1] == ['run'] else rest
    two = {('go', 'test'): 'go test', ('node', '--test'): 'node --test', ('bun', 'test'): 'bun test',
           ('deno', 'test'): 'deno test', ('cargo', 'test'): 'cargo test'}
    if rest and (head, rest[0]) in two:
        return two[(head, rest[0])], rest[1:]
    if head in ('bash', 'sh', 'zsh') and len(rest) == 1 and not rest[0].startswith('-') \
            and Path(rest[0]).suffix in ('.sh', '.bash', '.zsh'):
        return 'shell', rest
    return None


def _named_tests(cmd: str, cwd: str):
    """(runner, [(root, rel)]): the ONE test target of a recognised runner
    command, or None (see HOW A FAILING RUN IS RECORDED)."""
    run = _one_run(cmd, cwd)
    if run is None:
        return None
    here, argv = run
    found = _runner(argv, here)
    if found is None:
        return None
    runner, words = found
    if runner == 'cargo test':
        names = [words[i + 1] for i, w in enumerate(words[:-1]) if w == '--test']
        if len(names) != 1:
            return None
        words = [os.path.join('tests', names[0] + '.rs')]
    targets = []
    for w in words:
        if w.startswith('-') or not w:
            continue
        w = re.sub(r':\d+$', '', w.split('::', 1)[0])
        p = Path(here, os.path.expanduser(w))
        if p.exists():
            targets.append(p)
    if len(targets) != 1:
        return None               # none, or more than one: which one failed is unknown
    p = targets[0]
    if p.is_dir():
        if runner != 'go test':
            return None
        cands = sorted(p.glob('*_test.go'))[:RED_CAP]   # `go test ./pkg` runs that package
    else:
        cands = [p]
    out = []
    for c in cands:
        placed = _place(c)
        if not placed or not is_test_file(placed[1]):
            return None
        out.append(placed)
    return (runner, out) if out else None


def _test_hash(p: Path):
    try:
        return hashlib.sha256(p.read_bytes()).hexdigest()[:24]
    except OSError:
        return None


def _exit_code(payload):
    """The failed call's exit code when the payload says it, else None."""
    tr = payload.get('tool_response')
    if isinstance(tr, dict):
        for k in ('exit_code', 'exitCode', 'returncode'):
            v = tr.get(k)
            if isinstance(v, int) and not isinstance(v, bool):
                return v
    err = payload.get('error')
    if isinstance(err, str):
        m = re.search(r'[Ee]xit code (\d+)', err)
        if m:
            return int(m.group(1))
    return None


def _call_output(payload) -> str:
    """What the failed call printed, as far as the payload says: the
    PostToolUseFailure `error` text and any string output fields of
    tool_response. Only the last OUTPUT_SCAN characters."""
    parts = []
    err = payload.get('error')
    if isinstance(err, str):
        parts.append(err)
    tr = payload.get('tool_response')
    if isinstance(tr, dict):
        parts += [tr[k] for k in ('stdout', 'stderr', 'output') if isinstance(tr.get(k), str)]
    elif isinstance(tr, str):
        parts.append(tr)
    return '\n'.join(parts)[-OUTPUT_SCAN:]


def _red_lines(payload, tid) -> list:
    """--mark: a failing mark for each test file a failed single test run
    names -- written only when the call's snapshot then resolves cleanly. May
    run git, so it is worked out before the tamper compare. [] when none."""
    if payload.get('hook_event_name') != 'PostToolUseFailure' or payload.get('is_interrupt'):
        return []
    ti = payload.get('tool_input')
    cmd = ti.get('command') if isinstance(ti, dict) else None
    cwd = payload.get('cwd')
    if not isinstance(cmd, str) or not isinstance(cwd, str) or not cwd:
        return []
    found = _named_tests(cmd, cwd)
    if found is None:
        return []
    runner, tests = found
    code = _exit_code(payload)
    want, text = RUNNERS[runner]
    if code is None or code != want:
        return []     # not that runner's "tests failed" code: it may never have run the test
    if not re.search(text, _call_output(payload), re.M):
        return []     # the runner never said a test failed: it may not have started
    lines = []
    now = time.time()
    for root, rel in tests:
        h = _test_hash(root / rel)
        if h:
            lines.append(f'{now:.3f}\t{tid}\t{os.path.realpath(str(root))}\t{rel}\t{h}\n')
    return lines


def _write_red(sid: str, lines: list) -> None:
    try:
        f = _red_path(sid)
        f.parent.mkdir(parents=True, exist_ok=True)
        prune(f.parent)
        with open(f, 'a') as fh:
            fh.writelines(lines)
    except OSError:
        pass


def _read_lines(p: Path):
    try:
        return p.read_text().splitlines()
    except FileNotFoundError:
        return []
    except OSError:
        return None


def _red_marks(root: Path, sid: str) -> set:
    """The test files (repo-relative) of `root` seen failing this session AS
    THEY ARE NOW: lines whose call --mark resolved and whose content hash is
    the file's current one (an edit since the failing run voids it). An
    unreadable record or done log counts none."""
    lines = _read_lines(_red_path(sid))
    done = _done_ids(sid)
    if not lines or not done:
        return set()
    real = os.path.realpath(str(root))
    out = set()
    for line in lines:
        parts = line.split('\t')
        if (len(parts) == 5 and parts[1] in done and parts[2] == real
                and parts[4] == _test_hash(root / parts[3])):
            out.add(parts[3])
    return out


def _new_in(root: Path, rels: list) -> list:
    """Those of `rels` not in HEAD (all of them when there is no HEAD)."""
    try:
        p = subprocess.run(safe_git.argv('-C', str(root), 'ls-tree', '-r', '--name-only', '-z', 'HEAD', '--') + rels,
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           timeout=GIT_CALL_TIMEOUT, env=safe_git.env())
    except (OSError, subprocess.TimeoutExpired):
        return list(rels)
    if p.returncode != 0:
        return list(rels)
    have = set(p.stdout.decode('utf-8', 'surrogateescape').split('\0'))
    return [r for r in rels if r not in have]


def _red_gap(root: Path, sid: str, files: list):
    """(new tests never seen failing, production files) when this turn's
    changes hold both production code and a new test file that bendit never
    saw fail; else None."""
    prod = [f for f in files if f != UNCERTAIN and is_production(f)]
    if not prod:
        return None
    tests = [f for f in files if f != UNCERTAIN and is_test_file(f) and (root / f).is_file()]
    if not tests:
        return None
    new = _new_in(root, tests)
    if not new:
        return None
    seen = _red_marks(root, sid)
    missing = [t for t in new if t not in seen]
    return (missing, prod) if missing else None


def _red_example(t: str) -> str:
    """One command that would run test file `t` by itself, by its kind."""
    q = shlex.quote(t)
    name = Path(t).name
    if name.endswith('.py'):
        return f'python3 -m pytest {q}'
    if name.endswith(('.sh', '.bash', '.zsh')):
        return f'bash {q}'
    if name.endswith('.go'):
        return 'go test ' + shlex.quote('./' + str(Path(t).parent))
    if name.endswith('.rb'):
        return f'bundle exec rspec {q}'
    return f'npx vitest run {q}'


def _red_text(root: Path, how: str, gap, reachable: Path) -> str:
    missing, prod = gap
    t = missing[0]
    return (f'[bendit] {root.name}: {how}, but this turn adds a new test file alongside production '
            f'code, and bendit never saw it fail: {_shown(missing)}.\n'
            f'Production code changed: {_shown(prod)}. A test written with the code and never seen '
            f'failing may pass whether or not that code works (RED evidence: see the test fail, '
            f'then make it pass).\n'
            f'To record a failing run, run each new test file on its own with its test runner, as one '
            f'command whose one target is that file (for example `{_red_example(t)}`; no `;`, `|`, `||`, '
            f'`&` or `$` in it, no -c or -e), at a point where its tests fail: '
            f'with the production change set aside, or before writing it. bendit records a run that '
            f'exits with the runner\'s "tests failed" code (1 for most runners) and prints the '
            f'runner\'s own failure summary; no VAR=value prefix and no redirect to a file (2>&1 is '
            f'fine). Editing the test afterwards voids it. Then end the turn again.\n'
            f'If a failing run does not apply (the test pins behaviour that already worked), say why '
            f'to the user and record it:\n'
            f'  echo "<one-line reason>" > {shlex.quote(str(reachable))}')


def _call_roots(payload) -> list:
    """The repos a shell call starts in: its cwd's and the session project's,
    found by walking up to a `.git` (no git call: --pre never runs git)."""
    roots = []
    for start in (payload.get('cwd'), os.environ.get('CLAUDE_PROJECT_DIR')):
        if isinstance(start, str) and start:
            d = Path(start)
            for _ in range(64):
                if (d / '.git').exists():
                    if d not in roots:
                        roots.append(d)
                    break
                if d.parent == d:
                    break
                d = d.parent
    return roots


def _guarded_paths(payload, sid: str) -> list:
    """The files the tamper check watches for this session."""
    paths = [_refusal_path(sid), _red_path(sid)]
    roots = list(_index_roots(sid)) + _call_roots(payload)
    seen = set()
    for r in roots:
        v = Path(r) / '.claude' / '.bendit-state' / 'verified'
        if str(v) not in seen:
            seen.add(str(v))
            paths.append(v)
    # The person's approval list (final security review, I1): only the
    # approval mode, run by the person at a terminal, writes it -- never
    # during a tool call.
    paths.append(trust_path())
    # The session-start record of bendit's own files (final re-review, R-2):
    # the hooks.json wrappers compare the plugin with it before trusting it.
    try:
        paths += sorted((index_dir() / 'plugin-files').glob(f'{sid}-*'))
    except OSError:
        pass
    return paths


TRUST_TEXT_MAX = 1 << 20


def _trust_text():
    """The approval list's text as it is now, None when absent, or False when
    it cannot be read (or is too big to keep): then it cannot be put back."""
    p = trust_path()
    try:
        if not os.path.lexists(p):
            return None
        if os.path.getsize(p) > TRUST_TEXT_MAX:
            return False
        return p.read_text()
    except (OSError, UnicodeDecodeError):
        return False


def _restore_trust(pre: dict) -> None:
    """Put the approval list back as it was when the call began: an approval
    written during a tool call is dropped (I1). Never raises."""
    if not isinstance(pre, dict) or 'trust_text' not in pre:
        return
    before = pre.get('trust_text')
    p = trust_path()
    try:
        if isinstance(before, str):
            _write_text_atomic(p, before)
        elif os.path.lexists(p):
            # Absent before, or unknown: no approval is kept rather than a forged one.
            os.unlink(p)
    except OSError:
        pass


def _write_text_atomic(p: Path, text: str) -> None:
    p.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(p.parent), prefix='.' + p.name + '.')
    try:
        with os.fdopen(fd, 'w') as fh:
            fh.write(text)
        os.replace(tmp, str(p))
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _is_trust(path) -> bool:
    return str(path) == str(trust_path())


def _file_digest(p: Path) -> str:
    try:
        st = os.lstat(p)
    except FileNotFoundError:
        return 'absent'
    except OSError as e:
        return f'unreadable:{type(e).__name__}'
    import stat as _stat
    if not _stat.S_ISREG(st.st_mode):
        return f'not-a-file:{st.st_mode:o}:{st.st_ino}'
    try:
        h = hashlib.sha256(p.read_bytes()).hexdigest()[:24]
    except OSError as e:
        h = f'unreadable:{type(e).__name__}'
    return f'{h}:{st.st_mtime_ns}:{st.st_ino}'


def _snapshot(paths) -> dict:
    return {str(p): _file_digest(Path(p)) for p in paths}


def _call_id(payload):
    tid = payload.get('tool_use_id') if isinstance(payload, dict) else None
    if not isinstance(tid, str) or not tid.strip():
        return None
    return ''.join(c for c in tid if c.isalnum() or c in '-_')[:96] or None


def _tamper_pre_path(payload):
    tid = _call_id(payload)
    if tid is None:
        return None
    return index_dir() / 'tamper-pre' / f'{session_of(payload)}-{tid}'


def _write_json(p: Path, data) -> None:
    p.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(p.parent), prefix='.' + p.name + '.')
    try:
        with os.fdopen(fd, 'w') as fh:
            fh.write(json.dumps(data) + '\n')
        os.replace(tmp, str(p))
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _tamper_pre(payload) -> None:
    """--pre: the snapshot this call starts from. Never raises."""
    try:
        p = _tamper_pre_path(payload)
        if p is None:
            return
        sid = session_of(payload)
        _write_json(p, {'t': time.time(), 'sid': sid, 'id': _call_id(payload),
                        'snap': _snapshot(_guarded_paths(payload, sid)),
                        'red': _red_state(sid),
                        'roots': [str(r) for r in _call_roots(payload)],
                        'trust_text': _trust_text(),
                        'cmd': _call_command(payload)})
    except Exception:   # noqa: BLE001 -- --pre never blocks
        pass


def _call_command(payload):
    """The Bash command, kept in the snapshot so a Stop can tell a call that
    only read (C1 cost); None when there is none or it is very long."""
    ti = payload.get('tool_input') if isinstance(payload, dict) else None
    cmd = ti.get('command') if isinstance(ti, dict) else None
    return cmd if isinstance(cmd, str) and len(cmd) <= 20000 else None


_RO = [None]


def _read_only_call(pre: dict) -> bool:
    """Did this never-finished call only read, as bendit's Bash guard judges
    it (block-dangerous-bash.read_only_command)? Its text is in the call's own
    snapshot, which only --pre writes. Anything unsure: False (uncertain)."""
    cmd = pre.get('cmd') if isinstance(pre, dict) else None
    if not isinstance(cmd, str):
        return False
    try:
        if _RO[0] is None:
            import importlib.util
            spec = importlib.util.spec_from_file_location(
                'bendit_bash_guard', os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                  'block-dangerous-bash.py'))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            _RO[0] = mod.read_only_command
        return bool(_RO[0](cmd))
    except Exception:   # noqa: BLE001 -- unsure is uncertain
        return False


def _red_state(sid: str) -> dict:
    """What the failing-run record and the done log hold as a call starts:
    the record's length and hash, and the done log's line count (None when it
    cannot be read: then any growth of the record is a change)."""
    p = _red_path(sid)
    try:
        data = p.read_bytes()
    except OSError:
        data = b''
    done = _read_lines(_done_path(sid))
    return {'path': str(p), 'len': len(data), 'sha': hashlib.sha256(data).hexdigest(),
            'done_n': None if done is None else len(done)}


def _red_grew_ok(pre: dict, path: str, own) -> bool:
    """Did the failing-run record only GROW since `pre`, by lines of calls that
    --mark resolved after this call began (not this call itself)?"""
    info = pre.get('red')
    if not isinstance(info, dict) or info.get('path') != path or not isinstance(info.get('done_n'), int):
        return False
    try:
        data = Path(path).read_bytes()
    except OSError:
        return False
    n = info.get('len')
    if not isinstance(n, int) or len(data) < n or hashlib.sha256(data[:n]).hexdigest() != info.get('sha'):
        return False
    done = _read_lines(_done_path(str(pre.get('sid') or '')))
    if done is None:
        return False
    later = set(done[info['done_n']:]) - {own}
    for line in data[n:].decode('utf-8', 'replace').splitlines():
        parts = line.split('\t')
        if len(parts) != 5 or parts[1] not in later:
            return False
    return True


def _changed(pre: dict) -> list:
    """The watched files that differ now from the snapshot `pre`. The
    failing-run record is append-only: growth by other calls' genuine lines is
    no change (see RED EVIDENCE)."""
    snap = pre.get('snap') if isinstance(pre.get('snap'), dict) else {}
    now = _snapshot(list(snap))
    own = str(pre.get('id') or '')
    return [path for path, before in snap.items()
            if now.get(path) != before and not _red_grew_ok(pre, path, own)]


def _is_stamp(path: str) -> bool:
    return Path(path).name == 'verified'


def _tamper_flag(sid: str, why: str, paths) -> None:
    try:
        f = index_dir() / 'tamper' / sid
        f.parent.mkdir(parents=True, exist_ok=True)
        with open(f, 'a') as fh:
            fh.write(json.dumps({'t': time.time(), 'why': why, 'paths': list(paths)}) + '\n')
    except OSError:
        pass


def _done_path(sid: str) -> Path:
    return index_dir() / 'tamper-done' / sid


def _mark_done(sid: str, tid: str) -> None:
    """--mark resolved call `tid`: logged, so a record that lists it as
    unresolved is known to have been written while it ran."""
    try:
        f = _done_path(sid)
        f.parent.mkdir(parents=True, exist_ok=True)
        prune(f.parent)
        with open(f, 'a') as fh:
            fh.write(tid + '\n')
    except OSError:
        pass


def _done_ids(sid: str):
    """The ids --mark resolved this session; None when the log is unreadable."""
    try:
        return set(x for x in _done_path(sid).read_text().splitlines() if x)
    except FileNotFoundError:
        return set()
    except OSError:
        return None


def _denied_path(sid: str) -> Path:
    return index_dir() / 'denied' / sid


def _denied_ids(sid: str):
    """The ids of this session's shell calls a bendit guard REFUSED (written
    by fire_log.record_denied in the guard's PreToolUse); None if unreadable."""
    try:
        return set(x for x in _denied_path(sid).read_text().splitlines() if x)
    except FileNotFoundError:
        return set()
    except OSError:
        return None


def _untrusted_path() -> Path:
    return index_dir() / 'untrusted-stamps'


def _distrust(paths) -> None:
    """Remember the CURRENT state of each `verified` stamp in `paths` as one a
    tool call wrote: never proof. A stamp gone (absent) has nothing to trust."""
    lines = []
    for q in paths:
        d = _file_digest(Path(q))
        if d != 'absent':
            lines.append(json.dumps({'t': time.time(), 'path': str(q), 'digest': d}) + '\n')
    if not lines:
        return
    try:
        f = _untrusted_path()
        f.parent.mkdir(parents=True, exist_ok=True)
        with open(f, 'a') as fh:
            fh.writelines(lines)
    except OSError:
        pass


def _stamp_untrusted(verified: Path) -> bool:
    """Did a tool call write this stamp, as it is now? An unreadable list
    distrusts every stamp (fail closed)."""
    f = _untrusted_path()
    if not os.path.lexists(f):
        return False
    try:
        lines = f.read_text().splitlines()
    except OSError:
        return True
    now = _file_digest(verified)
    for line in lines:
        try:
            x = json.loads(line)
        except ValueError:
            return True
        if isinstance(x, dict) and x.get('path') == str(verified) and x.get('digest') == now:
            return True
    return False


def _open_path(sid: str, tid: str) -> Path:
    """Where a Stop moves the snapshot of a call that never reported back,
    once it has judged that call as UNCERTAIN (see THE CALL THAT NEVER
    FINISHED)."""
    return index_dir() / 'tamper-open' / f'{sid}-{tid}'


def _tamper_post(payload, finish: list):
    """--mark after a Bash call, FIRST step: read the call's snapshot (before
    any git call). The snapshot is RESOLVED (removed) only when --mark has
    recorded everything -- `finish` gets the file to remove, and mark()
    removes it last. A --mark that dies before that leaves the snapshot
    unresolved, and the Stop then judges the call UNCERTAIN. Returns what
    _tamper_compare needs, or None when there is nothing to compare."""
    p = _tamper_pre_path(payload)
    if p is None:
        return None    # no tool_use_id: not checked (documented)
    sid = session_of(payload)
    tid = _call_id(payload)
    if not p.exists() and _open_path(sid, tid).exists():
        # A Stop already judged this call as one that never reported back;
        # it reports back after all (a call still running at that Stop).
        p = _open_path(sid, tid)
    try:
        pre = json.loads(p.read_text())
    except FileNotFoundError:
        stamp = _stamp_path(payload)
        if stamp is not None and stamp.exists():
            # --pre ran for this call (its start stamp is there), yet the
            # snapshot is gone: removed during the call. Fail closed.
            _tamper_flag(sid, 'the snapshot taken when this shell call began was removed during it',
                         [str(p)])
            _mark_done(sid, tid)
        return None    # no snapshot and no stamp: --pre did not run; not checked
    except (OSError, ValueError):
        _tamper_flag(sid, 'the snapshot taken when this shell call began could not be read', [str(p)])
        pre = None
    finish.append(p)
    _mark_done(sid, tid)
    return (sid, tid, p, pre)


def _tamper_compare(opened) -> bool:
    """--mark's LAST check, after its last git call: compare the snapshot read
    at the start with the files now. True only when it found this call's own
    snapshot with no flag raised -- the one case in which --mark may record a
    failing test run."""
    sid, tid, p, pre = opened
    clean = True
    denied = _denied_ids(sid)
    if denied is None or tid in denied:
        # A call a bendit guard refused never runs, so it never reports back:
        # a refusal note for a call that did is forged (or unreadable).
        _tamper_flag(sid, 'a shell call recorded as refused by a bendit guard ran after all '
                          '(the refusal note was forged, or could not be read)',
                     [str(_denied_path(sid))])
        clean = False
    if not isinstance(pre, dict):
        if pre is not None:
            _tamper_flag(sid, 'the snapshot taken when this shell call began was not readable', [str(p)])
        return False
    changed = _changed(pre)
    stamps = [c for c in changed if _is_stamp(c)]
    if stamps:
        _distrust(stamps)
    record = [c for c in changed if not _is_stamp(c)]
    if any(_is_trust(c) for c in record):
        _tamper_flag(sid, 'the approval list of harnesses changed during a shell call (only the '
                          'person approves, at a terminal, outside any tool call)', [str(trust_path())])
        _restore_trust(pre)
        record = [c for c in record if not _is_trust(c)]
        clean = False
    if record:
        _tamper_flag(sid, 'changed during a shell call', record)
        clean = False
    return clean


def _unresolved(sid: str) -> dict:
    """{call id: snapshot, or None when unreadable} for every snapshot of this
    session that --mark has not resolved."""
    d = index_dir() / 'tamper-pre'
    out: dict = {}
    if not d.is_dir():
        return out
    prune(d)
    for f in sorted(d.glob(f'{sid}-*')):
        try:
            pre = json.loads(f.read_text())
        except (OSError, ValueError):
            out[f.name[len(sid) + 1:]] = None
            continue
        if not isinstance(pre, dict):
            out[f.name[len(sid) + 1:]] = None
        elif pre.get('sid', sid) == sid:   # a session id that extends this one is another session
            out[str(pre.get('id') or f.name[len(sid) + 1:])] = pre
    return out


def _listed(data) -> dict:
    """{call id: spent} -- the unresolved calls a record lists."""
    x = data.get('listed') if isinstance(data, dict) else None
    if not isinstance(x, dict):
        return {}
    return {str(k): bool(v) for k, v in x.items()}


def _tamper_scan(sid: str):
    """At a Stop, before anything is judged. Returns (untrusted, spend, spent):
    whether the current record is untrusted, the listed calls it is untrusted
    on account of (spent if this stop refuses), and the calls already spent.
    Raises tamper flags; resolves nothing."""
    rp = str(_refusal_path(sid))
    data = _refusal_data(sid)
    listed = _listed(data)
    unresolved = _unresolved(sid)
    denied = _denied_ids(sid)
    if denied is None:
        _tamper_flag(sid, 'the note of shell calls bendit\'s guards refused could not be read',
                     [str(_denied_path(sid))])
        denied = set()
    for tid, pre in list(unresolved.items()):
        if pre is None:
            _tamper_flag(sid, 'a shell call\'s snapshot could not be read', [f'tamper-pre/{sid}-{tid}'])
            continue
        changed = _changed(pre)
        stamps = [c for c in changed if _is_stamp(c)]
        if stamps:
            _distrust(stamps)
        if rp in changed and tid not in listed:
            _tamper_flag(sid, 'changed while a shell call that never reported back was running '
                              '(no record the gate wrote since lists that call)', [rp])
        if str(_red_path(sid)) in changed:
            _tamper_flag(sid, 'the record of failing test runs changed while a shell call that '
                              'never reported back was running', [str(_red_path(sid))])
        if str(trust_path()) in changed:
            _tamper_flag(sid, 'the approval list of harnesses changed while a shell call that '
                              'never reported back was running', [str(trust_path())])
            _restore_trust(pre)
        if tid in denied:
            # A bendit guard refused it: it never ran. RESOLVED WITHOUT RUNNING
            # -- the one snapshot a Stop removes, after comparing it above.
            try:
                (index_dir() / 'tamper-pre' / f'{sid}-{tid}').unlink()
            except OSError:
                pass
            del unresolved[tid]
    done = _done_ids(sid) if listed else set()
    if done is None:
        _tamper_flag(sid, 'the log of shell calls that reported back could not be read',
                     [str(_done_path(sid))])
        done = set()
    spend, spent = set(), set()
    for tid, was_spent in listed.items():
        if tid in denied:
            # Refused calls are resolved before any record is written, so a
            # record never lists one -- unless the refusal note came later.
            _tamper_flag(sid, 'a refusal note names a shell call the gate\'s record lists as '
                              'still running (the note was written after the record)', [rp])
        elif tid in done:
            _tamper_flag(sid, 'the Stop gate\'s record was written while a shell call was still '
                              'running (a Stop never runs during a tool call: it was run by hand)', [rp])
        elif tid in unresolved:
            (spent if was_spent else spend).add(tid)
        elif _open_path(sid, tid).exists():
            spent.add(tid)      # already judged UNCERTAIN by an earlier stop
        elif not was_spent:
            _tamper_flag(sid, 'the snapshot of a shell call the record lists is gone', [rp])
    return bool(spend), spend, spent


# THE CALL THAT NEVER FINISHED. A shell call whose --pre ran but whose --mark
# never finished -- killed by its hook timeout, crashed, or never fired (another
# plugin's hook denied the call, the person pressed Esc) -- may have written
# anything, and nothing recorded it: the C1 repro killed --mark through the
# repo's own git config and the Stop let a failing change end the turn in
# silence. So at a Stop, STRUCTURALLY and whatever any refusal record says,
# each such call (one no bendit guard refused -- those never ran) makes its
# repos UNCERTAIN: the gate runs the approved harness (no harness: refused,
# with the usual way out -- a skip reason the person is shown).
#
# WHEN IT IS DONE WITH. A Stop cannot tell whether it is the real one or the
# gate run by hand INSIDE that very call, so no Stop's judgment ends the matter
# while the call could still be running: the call is judged again at every
# Stop (once per pending list: an entry already pending is not re-added, so a
# repeat stop with nothing new is "nothing changed") until it is older than
# OPEN_FINAL. A foreground tool call ends within Claude Code's 10-minute
# limit, so a call older than that is over; the first Stop after that judges
# it one last time and moves its snapshot to tamper-open/, where a late --mark
# still finds and compares it. Cost: while such a call is young, each pending
# list re-added runs the harness again.
OPEN_FINAL = 15 * 60


def _judge_open_calls(sid: str, cwd_root) -> None:
    """Record NEVER_FINISHED for every unresolved shell call of this session."""
    for tid, pre in _unresolved(sid).items():
        if not isinstance(pre, dict):
            continue                    # unreadable: _tamper_scan flags it
        # A call that only read (`git status`, `ls`) could not have changed
        # code: denied or cancelled, it costs no harness run (C1 cost, final
        # re-review). Any other call stays UNCERTAIN.
        if _read_only_call(pre):
            continue
        roots = []
        for r in pre.get('roots') or []:
            if isinstance(r, str) and Path(r).is_dir() and Path(r) not in roots:
                roots.append(Path(r))
        if not roots:
            snap = pre.get('snap') if isinstance(pre.get('snap'), dict) else {}
            for q in snap:
                q = Path(q)
                if q.name == 'verified' and q.parent.name == '.bendit-state':
                    r = q.parent.parent.parent
                    if r.is_dir() and r not in roots:
                        roots.append(r)
        if not roots and cwd_root is not None:
            roots.append(cwd_root)
        # The same spelling as every other mark (git's toplevel: on macOS a
        # temp folder is /var/... in the payload and /private/var/... to git).
        roots = list(dict.fromkeys(repo_root(r) or r for r in roots))
        for r in roots:
            pending = r / '.claude' / '.bendit-state' / f'pending-{sid}'
            try:
                have = pending.read_text().splitlines() if pending.is_file() else []
            except OSError:
                have = []
            if NEVER_FINISHED not in have:
                _record(r, sid, [NEVER_FINISHED])
        if roots:
            _index_add(sid, roots)
        t = pre.get('t')
        if not isinstance(t, (int, float)) or time.time() - t < OPEN_FINAL:
            continue                    # could still be running: judged again next stop
        src = index_dir() / 'tamper-pre' / f'{sid}-{tid}'
        dst = _open_path(sid, tid)
        try:
            dst.parent.mkdir(parents=True, exist_ok=True)
            prune(dst.parent)
            os.replace(str(src), str(dst))
        except OSError:
            pass                        # judged again next stop: fails closed


def _discard_forged(sid: str, flags) -> None:
    """Throw away what a tampering call wrote: the refusal record, and the
    record of failing test runs (every mark in it: a forged line cannot be told
    from a genuine one, so the new tests must be seen failing again)."""
    for x in flags:
        for q in x.get('paths') or []:
            q = Path(q)
            if q == _red_path(sid):
                try:
                    q.unlink()
                except OSError:
                    pass
                continue
            if q == _refusal_path(sid):
                try:
                    if q.is_dir() and not q.is_symlink():
                        continue     # a folder there is _record_unusable's to report
                    q.unlink()
                except OSError:
                    pass


def _tamper_take(sid: str) -> list:
    """The tamper flags for this session, removed as they are read."""
    f = index_dir() / 'tamper' / sid
    try:
        lines = f.read_text().splitlines()
    except FileNotFoundError:
        return []
    except OSError:
        return [{'why': 'the tamper flags could not be read', 'paths': [str(f)]}]
    out = []
    for line in lines:
        try:
            x = json.loads(line)
            out.append(x if isinstance(x, dict) else {'why': 'an unreadable flag', 'paths': []})
        except ValueError:
            out.append({'why': 'an unreadable flag', 'paths': []})
    try:
        f.unlink()
    except OSError:
        out.append({'why': 'the tamper flags could not be cleared', 'paths': [str(f)]})
    return out


def _tamper_text(flags) -> str:
    paths = []
    for x in flags:
        for q in x.get('paths') or []:
            if q not in paths:
                paths.append(q)
    whys = '; '.join(dict.fromkeys(str(x.get('why', '')) for x in flags))
    what = ('bendit\'s own record of which new tests it saw failing'
            if paths and all(Path(q).parent.name == 'red' for q in paths) else
            'your list of approved checks (an approval only you may give, in your own terminal); '
            'bendit put the list back as it was, so that approval is gone'
            if paths and all(_is_trust(q) for q in paths) else
            'bendit\'s own record of how often it stopped the AI (the note the end-of-turn check keeps)')
    return ('Tell the person this, in these words:\n'
            f'In plain words: during this turn, a command the AI ran changed {what}. Only bendit '
            'itself may write that, and never in the middle of a command, so bendit threw that '
            'change away and is not letting this turn end on it.\n\n'
            f'[bendit] TAMPERING: {whys}: {", ".join(paths) or "(the session record)"}. The '
            f'forged record was discarded and this stop is refused. Do not run the Stop gate '
            f'or write its files yourself; verify the change, or record a skip reason.')


def _refusal_data(sid: str):
    """The record as stored (a dict), or None."""
    try:
        data = json.loads(_refusal_path(sid).read_text())
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _refusal_record(sid: str):
    """(count, fingerprint) of this turn's refusals, or None."""
    data = _refusal_data(sid)
    try:
        count, fp = data['count'], data['fp']
        if isinstance(count, int) and not isinstance(count, bool) and count >= 0 and isinstance(fp, str):
            return count, fp
    except (KeyError, TypeError):
        pass
    return None


def _write_refusal(sid: str, count: int, fp: str, spent=frozenset()) -> bool:
    """Write the record, listing every snapshot unresolved NOW (with whether
    it is spent) -- see THE TAMPER CHECK."""
    p = _refusal_path(sid)
    try:
        listed = {tid: tid in spent for tid in _unresolved(sid)}
        p.parent.mkdir(parents=True, exist_ok=True)
        prune(p.parent)    # records of sessions that ended long ago
        fd, tmp = tempfile.mkstemp(dir=str(p.parent), prefix='.' + p.name + '.')
        try:
            with os.fdopen(fd, 'w') as fh:
                fh.write(json.dumps({'count': count, 'fp': fp, 'listed': listed}) + '\n')
            os.replace(tmp, str(p))
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        return True
    except OSError:
        return False


def _progress(roots, sid: str) -> str:
    """What was marked, as of now, in the repos that refuse: each one's pending
    list with its mtime (every mark rewrites it, the same file edited again
    included) and the time of the last mark in the marks log."""
    parts = []
    for root in sorted(str(r) for r in roots):
        pending = Path(root) / '.claude' / '.bendit-state' / f'pending-{sid}'
        try:
            parts.append(f'{root}\0{pending.stat().st_mtime_ns}\0{pending.read_text()}')
        except OSError:
            parts.append(f'{root}\0-')
        files, last = _logged_marks(Path(root), sid)
        parts.append(f'{last:.3f}\0{len(files)}')
    return hashlib.sha256('\n'.join(parts).encode('utf-8', 'surrogateescape')).hexdigest()


def run(argv) -> int:
    # --trust talks to a PERSON on the terminal, so it must not swallow stdin.
    if '--trust' in argv:
        return trust_cli([a for a in argv if a != '--trust'])
    raw = sys.stdin.buffer.read().decode('utf-8', 'surrogateescape')
    if '--pre' in argv:
        return pre(raw)
    if '--mark' in argv:
        try:
            return mark(raw)
        except Exception as exc:
            print(f'[bendit] the verification gate could not record this edit '
                  f'({type(exc).__name__}: {exc}). The Stop gate may not know it '
                  f'happened: verify it yourself before finishing.', file=sys.stderr)
            return 2
    payload = _parse(raw)
    try:
        return check(payload)
    except Exception as exc:
        text = (f'[bendit] the verification gate itself failed '
                f'({type(exc).__name__}: {exc}), so whether this turn\'s code was '
                f'verified is UNKNOWN.')
        # Refusing again after a refusal this turn would trap the session in a
        # loop; the person is told instead, exactly as for any let-through.
        if payload.get('stop_hook_active') or payload.get('stopHookActive'):
            _say(text)
            # Counted like any other turn that ends unverified (session-brief).
            try:
                cwd = payload.get('cwd')
                root = repo_root(Path(cwd) if isinstance(cwd, str) and cwd else Path.cwd())
                if root is not None:
                    _record_letthrough([root], session_of(payload), text)
            except Exception:   # noqa: BLE001 -- already crashing; the message is said
                pass
            return 0
        print(text + ' Verify the change, or fix the gate.', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(run(sys.argv[1:]))
