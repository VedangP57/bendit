#!/usr/bin/env bash
# The exact commands CI runs. ci.yml calls this file and nothing else, so what
# you run locally is what the runner runs: there is no second copy to drift.
#
#   bash .github/workflows/ci.sh                   all stages
#   bash .github/workflows/ci.sh shell privacy     just those
#
# Stages: shell  imports  privacy  validate  flow
#
#   shell     every plugins/bendit/scripts/*.test.sh suite (only bendit has
#             scripts; a plugin that gains some means changing $PLUGIN below),
#             several at once (BENDIT_CI_JOBS=1 runs them one at a time),
#             those that pick their own ports one at a time after, each under
#             a time limit (BENDIT_CI_SUITE_TIMEOUT, default 240 s)
#   imports   byte-compiles every scripts/*.py under python3, and again under
#             /usr/bin/python3 when it exists (3.9 on macOS: the oldest Python
#             the kit supports), so syntax or an annotation 3.9 rejects fails
#   privacy   scripts/privacy-scan.py over every file git would publish
#   validate  for EVERY plugins/*/ : `claude plugin validate`, then
#             scripts/plugin-lint.py (every hook path resolves, every description
#             is non-empty and <= 300 chars: the gaps validate leaves; ~50 ms,
#             so it lives in the stage that already visits each plugin), then
#             scripts/skill-budget.py over its skills and commands. A plugin with
#             no skills and no commands is skipped by the budget with a printed
#             note (an add-on that is still a skeleton); validate never skips.
#             Last, plugins/bendit-flow/scripts/check-old-names.test.sh (the check
#             can fail), then check-old-names.sh: no bendit-flow file may name
#             an old project name.
#   flow      plugins/bendit-flow, the TypeScript and Bun add-on: first its Bun
#             version (older than package.json's engines.bun FAILS, naming the
#             version to upgrade to: it never skips), then tmux, ffmpeg and
#             agent-browser (the e2e tests start them; the suite does not skip
#             when one is missing, so a missing one fails here by name), then
#             `bun install --frozen-lockfile`, typecheck, lint, and every test
#             root on its own (packages/*, skills, hooks, scripts: bun test;
#             scripts and hooks again under node; the python tests), printing
#             pass/fail/skip per root and the name of any test the suite itself
#             skipped. A root with test files that runs no tests fails. Its time
#             limit beside other stages is BENDIT_CI_FLOW_TIMEOUT (default 1200 s).
#
# There is no `test` stage (`claude plugin test`): v1 ships no TypeScript mod,
# so it would run zero tests -- and a stage with nothing to run is a failure
# here, never a skip. Add the stage back with the first mod test.
#
# Every stage runs even if an earlier one failed (one red run shows every
# regression, not the first), and the exit status is non-zero if ANY did.
# Asked for more than one stage, the others run AT THE SAME TIME as shell (each
# under the same wrapper and time limit as a suite); each stage's output is
# still printed whole, between its own "=== <stage>" and "=== <stage>: ok" or
# "FAILED" lines, in the order the stages were asked for.
# Each stage asserts that it actually ran something (suites found, files
# compiled, files scanned), because a check that passes on an empty input is
# the defect this kit exists to prevent.
set -uo pipefail
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"   # re-run per stage, below
cd "$(dirname "$0")/../.." || exit 2
PLUGIN=./plugins/bendit              # the plugin that has scripts/ (shell, imports, privacy)
PLUGINS=(./plugins/*/)               # every plugin: validate and budget
OUT="$(mktemp -d)"
failed=()
RUNNING=()                           # suite wrappers still running (cleanup kills them)
STAGE_PIDS=()                        # stage wrappers running beside shell (cleanup kills them too)

fail() { echo "FAIL: $*" >&2; }

# Ctrl-C, or the Stop gate killing the harness, must not orphan suites: they
# hold ports and app processes. Each wrapper (runsuite.py below) puts its
# suite in a session of its own and kills that whole group when it is
# signalled -- or when it sees this script is gone, which covers SIGKILL.
cleanup() {
  local p
  for p in "${RUNNING[@]+"${RUNNING[@]}"}" "${STAGE_PIDS[@]+"${STAGE_PIDS[@]}"}"; do kill -TERM "$p" 2>/dev/null; done
  for p in "${RUNNING[@]+"${RUNNING[@]}"}" "${STAGE_PIDS[@]+"${STAGE_PIDS[@]}"}"; do wait "$p" 2>/dev/null; done
  RUNNING=(); STAGE_PIDS=()
  rm -rf "$OUT"
}
trap cleanup EXIT
trap 'echo "ci.sh: interrupted, stopping every running suite" >&2; exit 130' INT
trap 'echo "ci.sh: terminated, stopping every running suite" >&2; exit 143' TERM

# Suites run CONCURRENTLY: each makes its own mktemp -d, so the only thing
# serial order bought was wall time (4:51 here, against the Stop gate's 300 s
# budget). Each suite's output goes to its own file and is printed whole, in
# suite order, so the log reads as it did serially.
# BENDIT_CI_JOBS caps the pool (default: half the CPUs, at least 2) -- not
# every core, because some suites assert that a hook answers within its time
# budget, and a fully loaded machine would test the machine, not the hook.
ci_jobs() {
  local n="${BENDIT_CI_JOBS:-}"
  case "$n" in ''|*[!0-9]*|0) n="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"; n=$((n / 2)) ;; *) echo "$n"; return ;; esac
  [ "$n" -ge 2 ] || n=2
  echo "$n"
}

# Every suite that opens a port is in exactly one of these two lists (ci.test.sh
# fails if a suite that binds is in neither), each for a reason read from it:
#
# SERIAL_SUITES pick their OWN ports, so they run ONE AT A TIME, after the pool,
# and never share a moment with any other suite:
#   ports                        needs :3100 free (a fresh registry's first
#                                block) and serves an app on it
#   scaffold-verification-skill  takes random ports in 20000-40000, checks each
#                                is free, then serves on it later; its fresh
#                                registries also hand out the 3100 block
#   verify-readiness             asks the kernel for a free port (bind 0),
#                                RELEASES it, and seconds later serves a fixture
#                                app on it: in that window a pool suite's own
#                                bind 0 can be handed the same port. It failed
#                                once that way under load ("...and says the app
#                                answered 500"); alone it passed 5 of 5.
#
# KERNEL_PORT_SUITES bind only port 0, so the kernel picks a port no other live
# socket holds, and two of them cannot collide. They run in the POOL. None names
# :3100 outside a comment, so none can take ports.test.sh's port (ci.test.sh
# checks that).
#   drive              python -m http.server 0, and Chrome
#   install-route      http.server on ("127.0.0.1", 0)
#   session-brief      listeners on (host, 0), held open while in use; one case
#                      binds 0, closes it and connects to it at once, in the
#                      same python process, expecting "refused": its window is
#                      microseconds, not the seconds verify-readiness held one
SERIAL_SUITES=(ports scaffold-verification-skill verify-readiness)
KERNEL_PORT_SUITES=(drive install-route session-brief)
is_serial() { local n; for n in "${SERIAL_SUITES[@]}"; do [ "$(basename "$1" .test.sh)" = "$n" ] && return 0; done; return 1; }

# The pool STARTS these first: the slowest suites (13-60 s each alone, measured
# 2026-11-21). Started last, in name order, one of them alone set the pool's
# finishing time while the other slots sat idle. Start order only: output is
# still printed in suite order, and a name missing here just starts in turn.
# Slowest first, in this order.
# block-dangerous-bash-lease: split out of block-dangerous-bash (one file ran past the
# 240 s limit under the pool, 2026-12-02); both are among the slowest. Likewise
# prove-features out of prove, require-verification-turns out of
# require-verification and block-dangerous-bash-state out of block-dangerous-bash
# (the macOS runner killed all three at 240 s, v0.6.0).
POOL_FIRST=(prove prove-features install session-brief drive block-dangerous-bash block-dangerous-bash-state block-dangerous-bash-lease require-verification require-verification-turns selfcheck block-primary-checkout ci)
is_first() { local n; for n in "${POOL_FIRST[@]}"; do [ "$(basename "$1" .test.sh)" = "$n" ] && return 0; done; return 1; }

# One suite (or one stage run beside shell) per wrapper: its own session (so its
# whole process group can be killed), a time limit (BENDIT_CI_SUITE_TIMEOUT,
# default 240 s; the slowest suite takes about 60 s alone), exit 124 on timeout.
# Python, not timeout(1): macOS has no timeout(1), and python3 is already
# required by the imports stage.
#   runsuite.py <limit> <log> <parent pid> <command...>
cat > "$OUT/runsuite.py" <<'PY'
import os, signal, subprocess, sys, time
limit, log, parent, cmd = float(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4:]
suite = " ".join(cmd)
with open(log, "w") as out:
    p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=out,
                         stderr=subprocess.STDOUT, start_new_session=True)
def kill_group():
    for sig, grace in ((signal.SIGTERM, 3.0), (signal.SIGKILL, 0)):
        try:
            os.killpg(p.pid, sig)
        except OSError:
            return
        end = time.time() + grace
        while p.poll() is None and time.time() < end:
            time.sleep(0.1)
def on_signal(signum, _frame):
    kill_group(); sys.exit(128 + signum)
for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(s, on_signal)
end = time.time() + limit
while p.poll() is None:
    if time.time() > end:
        kill_group()
        with open(log, "a") as out:
            out.write("\nTIMEOUT: %s did not finish within %gs; its process group was killed\n" % (suite, limit))
        sys.exit(124)
    if os.getppid() != parent:   # ci.sh is gone (even SIGKILL): take the suite with it
        kill_group(); sys.exit(137)
    time.sleep(0.2)
try:
    os.killpg(p.pid, signal.SIGTERM)  # leftovers the suite started and did not stop
except OSError:
    pass
sys.exit(p.returncode if p.returncode >= 0 else 128 - p.returncode)
PY

stage_shell() {
  local suites=() s i rc=0 ran=0 jobs limit="${BENDIT_CI_SUITE_TIMEOUT:-240}"
  local -a pool=() lane=() idx=() codes=() began=()
  local finished=0
  for s in "$PLUGIN"/scripts/*.test.sh; do [ -f "$s" ] && suites+=("$s"); done
  if [ "${#suites[@]}" -eq 0 ]; then fail "no $PLUGIN/scripts/*.test.sh found, so NOTHING was run"; return 1; fi
  local n
  for n in "${POOL_FIRST[@]}"; do
    for i in "${!suites[@]}"; do
      [ "$(basename "${suites[$i]}" .test.sh)" = "$n" ] && ! is_serial "${suites[$i]}" && pool+=("$i")
    done
  done
  for i in "${!suites[@]}"; do
    if is_serial "${suites[$i]}"; then lane+=("$i")
    elif ! is_first "${suites[$i]}"; then pool+=("$i"); fi
  done
  jobs="$(ci_jobs)"
  echo "--- ${#suites[@]} suites: ${#pool[@]} up to $jobs at a time, then ${#lane[@]} one at a time (they pick their own ports); ${limit}s limit each"
  # start <i> -- suite i in the background, under its wrapper
  start() {
    python3 "$OUT/runsuite.py" "$limit" "$OUT/suite-$1.log" "$$" bash "${suites[$1]}" </dev/null &
    RUNNING+=("$!"); idx+=("$1"); began[$1]=$SECONDS
  }
  # done_line <i> -- one line AS EACH SUITE ENDS, before the whole logs below.
  # Those are printed only once every suite is done, so a run killed from
  # outside (the job's own time limit) used to show nothing past the header;
  # these lines say which suites finished, how long each took, and which one
  # was still running.
  done_line() {
    local r
    case "${codes[$1]}" in 0) r=ok ;; 124) r="TIMED OUT at ${limit}s, killed" ;; *) r="exit ${codes[$1]}" ;; esac
    finished=$((finished+1))
    echo "... $finished/${#suites[@]} $(basename "${suites[$1]}" .test.sh): $r, $((SECONDS - began[$1]))s"
  }
  # reap -- wait until ANY running suite has finished, record its exit code and
  # free its slot. Bash 3.2 (macOS /bin/bash) has no `wait -n`, so it polls:
  # bash reaps a finished child itself, after which `kill -0` fails and `wait`
  # still returns the child's saved status. (Waiting on the oldest instead let
  # one long suite hold its slot's successors back.)
  reap() {
    local k
    while :; do
      for k in "${!RUNNING[@]}"; do
        if ! kill -0 "${RUNNING[$k]}" 2>/dev/null; then
          wait "${RUNNING[$k]}"; codes[${idx[$k]}]=$?
          done_line "${idx[$k]}"
          unset "RUNNING[$k]" "idx[$k]"
          RUNNING=("${RUNNING[@]+"${RUNNING[@]}"}"); idx=("${idx[@]+"${idx[@]}"}")
          return
        fi
      done
      sleep 0.2
    done
  }
  for i in "${pool[@]+"${pool[@]}"}"; do
    while [ "${#RUNNING[@]}" -ge "$jobs" ]; do reap; done
    start "$i"
  done
  while [ "${#RUNNING[@]}" -gt 0 ]; do reap; done
  for i in "${lane[@]+"${lane[@]}"}"; do start "$i"; reap; done
  for i in "${!suites[@]}"; do
    s="${suites[$i]}"
    echo "--- bash $s"
    cat "$OUT/suite-$i.log"
    case "${codes[$i]}" in
      0) ran=$((ran+1)) ;;
      124) fail "$s timed out after ${limit}s (killed)"; rc=1 ;;
      *) fail "$s exited non-zero"; rc=1 ;;
    esac
  done
  echo "shell: ${ran}/${#suites[@]} suites passed"
  return $rc
}

stage_imports() {
  local files=() f py rc=0 compiled=0
  for f in "$PLUGIN"/scripts/*.py; do [ -f "$f" ] && files+=("$f"); done
  if [ "${#files[@]}" -eq 0 ]; then fail "no $PLUGIN/scripts/*.py found, so NOTHING was compiled"; return 1; fi
  for py in python3 /usr/bin/python3; do
    # /usr/bin/python3 is optional (absent on some images); python3 is not.
    if [ "$py" = /usr/bin/python3 ] && [ ! -x "$py" ]; then echo "--- $py absent, skipped"; continue; fi
    echo "--- $py -m py_compile: ${#files[@]} files ($("$py" -V 2>&1))"
    # A throwaway cache prefix, so no __pycache__ lands in the tree.
    if PYTHONPYCACHEPREFIX="$OUT/pyc-$compiled" "$py" -m py_compile "${files[@]}"; then
      compiled=$((compiled+1))
    else
      fail "$py could not compile every script"; rc=1
    fi
  done
  if [ "$compiled" -eq 0 ] && [ "$rc" -eq 0 ]; then fail "no interpreter compiled anything"; return 1; fi
  return $rc
}

stage_privacy() {
  echo "--- python3 $PLUGIN/scripts/privacy-scan.py"
  # The scanner exits 2 when it scanned 0 files, so an empty pass cannot happen
  # here. A local, git-ignored .privacy-denylist is applied when present.
  python3 "$PLUGIN/scripts/privacy-scan.py"
}

stage_validate() {
  local p rc=0 validated=0 measured=0 n
  local -a plugins=()
  for p in "${PLUGINS[@]}"; do [ -d "$p" ] && plugins+=("${p%/}"); done
  if [ "${#plugins[@]}" -eq 0 ]; then fail "no plugin under plugins/, so NOTHING was validated"; return 1; fi
  for p in "${plugins[@]}"; do
    echo "--- claude plugin validate $p"
    claude plugin validate "$p" 2>&1 | tee "$OUT/validate.txt"
    n=${PIPESTATUS[0]}
    if [ "$n" -ne 0 ]; then fail "validate $p exited $n"; rc=1
    elif ! grep -q 'Validation passed' "$OUT/validate.txt"; then fail "validate $p exited 0 but never said 'Validation passed'"; rc=1
    else validated=$((validated+1)); fi

    echo "--- plugin-lint.py $p"
    if ! python3 "$PLUGIN/scripts/plugin-lint.py" "$p"; then fail "plugin-lint for $p"; rc=1; fi

    # budget: skills and commands, per plugin. Nothing to measure is a printed
    # skip, not a failure -- but see below: skipping EVERY plugin is one.
    if ! compgen -G "$p/skills/*/SKILL.md" >/dev/null && ! compgen -G "$p/commands/*.md" >/dev/null; then
      echo "--- budget: $p has no skills and no commands, skipped"
      continue
    fi
    echo "--- skill-budget.py $p"
    if python3 "$PLUGIN/scripts/skill-budget.py" --dir "$p/skills" --commands "$p/commands"; then
      measured=$((measured+1))
    else
      fail "skill budget for $p"; rc=1
    fi
  done
  # A checkout without bendit-flow (the ci.test.sh fixtures) has nothing to check; a
  # bendit-flow that lost its check is a failure, never a skip.
  if [ -d ./plugins/bendit-flow ]; then
    echo "--- check-old-names.test.sh (the check can fail)"
    if [ ! -f ./plugins/bendit-flow/scripts/check-old-names.test.sh ]; then fail "plugins/bendit-flow has no scripts/check-old-names.test.sh"; rc=1
    elif ! bash ./plugins/bendit-flow/scripts/check-old-names.test.sh; then fail "check-old-names self-test"; rc=1; fi
    echo "--- check-old-names.sh"
    if [ ! -f ./plugins/bendit-flow/scripts/check-old-names.sh ]; then fail "plugins/bendit-flow has no scripts/check-old-names.sh"; rc=1
    elif ! bash ./plugins/bendit-flow/scripts/check-old-names.sh; then fail "check-old-names: bendit-flow still names an old project name"; rc=1; fi
  else
    echo "--- check-old-names: no plugins/bendit-flow, skipped"
  fi
  echo "validate: ${validated}/${#plugins[@]} plugins passed; budget measured ${measured}"
  if [ "$measured" -eq 0 ]; then fail "no plugin had a skill or command to budget, so NOTHING was measured"; rc=1; fi
  return $rc
}

# --- flow: plugins/bendit-flow ------------------------------------------------
FLOW=./plugins/bendit-flow
# strip_ansi <file> -- the file's text without colour escapes
strip_ansi() { sed $'s/\x1b\\[[0-9;]*m//g' "$1"; }
# count_of <file> <word> -- N from the last line "  N pass" / "  N fail" / "  N skip" (0 if none)
count_of() { strip_ansi "$1" | grep -E "^ *[0-9]+ $2\$" | tail -1 | awk '{print $1}' | grep . || echo 0; }

stage_flow() {
  local need found t missing=() rc=0 root log n pass fail_n skip tp=0 tf=0 ts=0 ran=0 start=$SECONDS
  local -a roots=()
  if [ ! -d "$FLOW" ]; then fail "no $FLOW, so NOTHING was built or tested"; return 1; fi

  # 1. Bun. The workspace's own range decides; older fails, it is never skipped.
  need="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["engines"]["bun"]; assert r.startswith(">="), r; print(r[2:].strip())' "$FLOW/package.json")" \
    || { fail "cannot read engines.bun (as >=X.Y.Z) from $FLOW/package.json"; return 1; }
  found="$(bun --version 2>/dev/null)" || found=""
  if [ -z "$found" ] || ! python3 -c 'import sys; t=lambda v: tuple(int(x) for x in v.split("-")[0].split(".")); sys.exit(0 if t(sys.argv[1]) >= t(sys.argv[2]) else 1)' "$found" "$need"; then
    fail "bendit-flow needs Bun >= $need (found ${found:-none}): run \`bun upgrade\`"
    return 1
  fi
  echo "--- bun $found (needs >= $need)"

  # 2. The tools the e2e tests start. The suite has no skip for a missing one:
  # the tests fail, or (agent-browser) every `run` is BLOCKED by its doctor.
  for t in tmux ffmpeg agent-browser; do
    if command -v "$t" >/dev/null 2>&1; then echo "--- $t: $(command -v "$t") (its tests run)"; else missing+=("$t"); fi
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    fail "bendit-flow's tests need ${missing[*]} on PATH (brew/apt install tmux ffmpeg; npm i -g agent-browser): the suite does not skip them"
    return 1
  fi
  # Tests commit in throwaway repos.
  if [ -z "$(git config user.email 2>/dev/null)" ] || [ -z "$(git config user.name 2>/dev/null)" ]; then
    fail "git has no user.name/user.email: bendit-flow's tests commit in temp repos"; return 1
  fi

  # 3. Install, typecheck, lint (the workspace's own scripts, run inside it).
  flow_run() {  # flow_run <label> <command...> -- in $FLOW, output kept, whole on failure, tail on success
    local label="$1" lg="$OUT/flow-$1.log" r t0=$SECONDS; shift
    echo "--- $label: $*"
    ( cd "$FLOW" && "$@" ) >"$lg" 2>&1; r=$?
    if [ "$r" -ne 0 ]; then strip_ansi "$lg"; fail "$label exited $r"; else strip_ansi "$lg" | tail -3; fi
    echo "    $label: $((SECONDS - t0))s"
    return "$r"
  }
  flow_run install bun install --frozen-lockfile || return 1
  flow_run typecheck bun run typecheck || rc=1
  flow_run lint bun run lint || rc=1

  # 4. Tests, one root at a time so a failure names its package.
  for root in "$FLOW"/packages/*/; do roots+=("packages/$(basename "$root")"); done
  roots+=(skills hooks)
  for root in "${roots[@]}"; do
    n="$(find "$FLOW/$root" -name '*.test.*' -not -path '*/node_modules/*' | wc -l | tr -d ' ')"
    if [ "$n" -eq 0 ]; then echo "--- $root: no test files, nothing to run"; continue; fi
    log="$OUT/flow-test-$(echo "$root" | tr / -).log"
    echo "--- bun test $root ($n test files)"
    # test-env.sh: fake keychain tools and gh, git without credential helpers, set before bun
    # starts (the test preload refuses to run without it).
    ( cd "$FLOW" && scripts/test-env.sh bun test --parallel --timeout 20000 "./$root" ) >"$log" 2>&1; n=$?
    pass="$(count_of "$log" pass)"; fail_n="$(count_of "$log" fail)"; skip="$(count_of "$log" skip)"
    tp=$((tp + pass)); tf=$((tf + fail_n)); ts=$((ts + skip)); ran=$((ran + 1))
    echo "    $root: $pass pass, $fail_n fail, $skip skip"
    strip_ansi "$log" | grep -E '\(skip\)' | sed 's/^/    skipped by the suite itself: /'
    if [ "$n" -ne 0 ] || [ "$fail_n" -ne 0 ]; then strip_ansi "$log" | grep -E '^\(fail\)|^error:|^# Unhandled' | sort -u | head -40; fail "bun test $root: exit $n, $fail_n failed"; rc=1
    elif [ "$pass" -eq 0 ]; then fail "bun test $root has test files but ran 0 tests"; rc=1; fi
  done
  # scripts/ (the release scripts, run under Bun and again under node), hooks under node, python.
  log="$OUT/flow-test-scripts-bun.log"; echo "--- bun test scripts"
  ( cd "$FLOW" && bun run test:scripts:bun ) >"$log" 2>&1; n=$?
  pass="$(count_of "$log" pass)"; fail_n="$(count_of "$log" fail)"; skip="$(count_of "$log" skip)"
  tp=$((tp + pass)); tf=$((tf + fail_n)); ts=$((ts + skip)); ran=$((ran + 1))
  echo "    scripts (bun): $pass pass, $fail_n fail, $skip skip"
  if [ "$n" -ne 0 ] || [ "$fail_n" -ne 0 ] || [ "$pass" -eq 0 ]; then strip_ansi "$log" | grep -E '^\(fail\)|^error:|^# Unhandled' | sort -u | head -40; fail "bun test scripts: exit $n, $fail_n failed"; rc=1; fi
  for t in test:scripts test:hooks; do
    log="$OUT/flow-$(echo "$t" | tr : -).log"; echo "--- $t (node --test)"
    ( cd "$FLOW" && bun run "$t" ) >"$log" 2>&1; n=$?
    pass="$(strip_ansi "$log" | sed -nE 's/^(ℹ|#) pass //p' | tail -1)"; fail_n="$(strip_ansi "$log" | sed -nE 's/^(ℹ|#) fail //p' | tail -1)"; skip="$(strip_ansi "$log" | sed -nE 's/^(ℹ|#) skipped //p' | tail -1)"
    echo "    $t: ${pass:-0} pass, ${fail_n:-0} fail, ${skip:-0} skip"
    if [ "$n" -ne 0 ] || [ "${fail_n:-0}" -ne 0 ] || [ "${pass:-0}" -eq 0 ]; then strip_ansi "$log" | grep -E '^not ok|^# fail' | head -20; fail "$t: exit $n"; rc=1; fi
  done
  log="$OUT/flow-test-python.log"; echo "--- test:python"
  ( cd "$FLOW" && bun run test:python ) >"$log" 2>&1; n=$?
  strip_ansi "$log" | grep -E '^Ran |^OK|^FAILED|passed|failed' | sed 's/^/    /'
  if [ "$n" -ne 0 ]; then strip_ansi "$log" | tail -30; fail "test:python: exit $n"; rc=1; fi

  echo "flow: bun test over $ran roots: $tp pass, $tf fail, $ts skip; $((SECONDS - start))s in all"
  if [ "$tp" -eq 0 ]; then fail "bendit-flow ran no bun tests, so NOTHING was tested"; rc=1; fi
  return $rc
}

# The time limit of a stage run beside shell: the suites' own (default 240 s),
# except flow, whose test roots add up to minutes.
stage_limit() { if [ "$1" = flow ]; then echo "${BENDIT_CI_FLOW_TIMEOUT:-1200}"; else echo "${BENDIT_CI_SUITE_TIMEOUT:-240}"; fi; }

# A stage run beside shell: this file again, told to run just that one stage
# and print only its own output (no headers: the parent prints those).
if [ -n "${BENDIT_CI_STAGE_CHILD:-}" ]; then
  case "${1:-}" in shell|imports|privacy|validate|flow) [ "$#" -eq 1 ] || exit 2 ;; *) echo "unknown stage: ${1:-}" >&2; exit 2 ;; esac
  "stage_$1"; exit $?
fi

stages=("$@"); [ "${#stages[@]}" -gt 0 ] || stages=(shell imports privacy validate flow)
for st in "${stages[@]}"; do
  case "$st" in shell|imports|privacy|validate|flow) ;; *) echo "unknown stage: $st" >&2; exit 2 ;; esac
done
# result <stage> <exit code> -- its result line, and remember a failure
result() {
  case "$2" in
    0) echo "=== $1: ok" ;;
    124) fail "stage $1 timed out after $(stage_limit "$1")s (killed)"; echo "=== $1: FAILED"; failed+=("$1") ;;
    *) echo "=== $1: FAILED"; failed+=("$1") ;;
  esac
}
if [ "${#stages[@]}" -eq 1 ]; then
  st="${stages[0]}"; echo "=== $st"; "stage_$st"; result "$st" $?
else
  # Every stage but shell starts now, in the background, under the suite
  # wrapper (own process group, time limit, dies with this script). shell runs
  # here meanwhile: live when it was asked for first, otherwise into a log.
  # Then every stage is printed whole, in the order asked.
  i=0
  for st in "${stages[@]}"; do
    if [ "$st" != shell ]; then
      BENDIT_CI_STAGE_CHILD=1 python3 "$OUT/runsuite.py" "$(stage_limit "$st")" "$OUT/stage-$i.log" "$$" \
        bash "$SELF" "$st" </dev/null &
      STAGE_PIDS+=("$!"); spid[$i]=$!
    fi
    i=$((i+1))
  done
  shell_done=""
  if [ "${stages[0]}" = shell ]; then
    echo "=== shell"; stage_shell; result shell $?; shell_done=0
  else
    for st in "${stages[@]}"; do [ "$st" = shell ] || continue
      stage_shell >"$OUT/stage-shell.log" 2>&1; shell_rc=$?; break; done
  fi
  i=0
  for st in "${stages[@]}"; do
    if [ "$st" = shell ]; then
      if [ -z "$shell_done" ]; then echo "=== shell"; cat "$OUT/stage-shell.log"; result shell "$shell_rc"; shell_done=0; fi
    else
      wait "${spid[$i]}"; rc=$?
      echo "=== $st"; cat "$OUT/stage-$i.log"; result "$st" "$rc"
    fi
    i=$((i+1))
  done
  STAGE_PIDS=()
fi
if [ "${#failed[@]}" -gt 0 ]; then echo "CI FAILED: ${failed[*]}" >&2; exit 1; fi
echo "CI passed: ${stages[*]}"
