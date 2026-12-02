# Case helpers for block-dangerous-bash.test.sh, block-dangerous-bash-lease.test.sh and
# block-dangerous-bash-state.test.sh
# (sourced; not a suite). Each needs D, HOOK, pass, fail and expect.sh loaded.

# run <expected_exit> <label> <command-string>
run() {
  local want="$1" label="$2" cmd="$3" err code
  # The command goes in on stdin, not argv: Linux caps ONE argument at 128 KiB
  # (MAX_ARG_STRLEN), so a 200,000-character argv never reached python3, the
  # guard read an empty payload and allowed it -- a harness error passing as
  # the guard's verdict (Linux CI, v0.6.0). A payload that cannot be built fails.
  local payload; payload=$(printf '%s' "$cmd" | python3 -c '
import json,os,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":os.fsdecode(sys.stdin.buffer.read())}}))') && [ -n "$payload" ] || {
    printf '  FAIL  %-46s could not build the payload\n' "$label"; fail=$((fail+1)); return; }
  expect_capture "$label" python3 "$HOOK" <<<"$payload"
  # STDERR specifically. That is the channel Claude Code feeds back to the
  # agent, and it is what the header above promises. Asserting on a merged
  # stream let every `print(file=sys.stderr)` move to stdout with all 56
  # assertions and the snapshot still green -- "blocked, no reason given".
  err=$EXPECT_STDERR; code=$EXPECT_CODE
  if [ "$code" -ne "$want" ]; then
    printf '  FAIL  %-46s exit %s, wanted %s\n' "$label" "$code" "$want"; fail=$((fail+1)); return
  fi
  if [ "$want" -eq 2 ] && [ -z "$err" ]; then
    printf '  FAIL  %-46s blocked with empty stderr\n' "$label"; fail=$((fail+1)); return
  fi
  printf '  ok    %-46s\n' "$label"; pass=$((pass+1))
}

# run_cwd <expected_exit> <label> <cwd> <command-string>
# The payload carries a cwd, as Claude Code's does, so relative words resolve.
run_cwd() {
  local want="$1" label="$2" cwd="$3" cmd="$4" err code
  local payload; payload=$(printf '%s' "$cmd" | python3 -c '
import json,os,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":os.fsdecode(sys.stdin.buffer.read())},"cwd":sys.argv[1]}))' "$cwd") && [ -n "$payload" ] || {
    printf '  FAIL  %-46s could not build the payload\n' "$label"; fail=$((fail+1)); return; }
  expect_capture "$label" python3 "$HOOK" <<<"$payload"
  err=$EXPECT_STDERR; code=$EXPECT_CODE
  if [ "$code" -ne "$want" ]; then
    printf '  FAIL  %-46s exit %s, wanted %s\n' "$label" "$code" "$want"; fail=$((fail+1)); return
  fi
  if [ "$want" -eq 2 ] && [ -z "$err" ]; then
    printf '  FAIL  %-46s blocked with empty stderr\n' "$label"; fail=$((fail+1)); return
  fi
  printf '  ok    %-46s\n' "$label"; pass=$((pass+1))
}

# not_flow_reason <label>: the refusal just run does not blame bendit-flow's
# store -- an agent told it touched the store when it did not is misled.
not_flow_reason() {
  case "$EXPECT_STDERR" in
    *bendit-flow*) printf '  FAIL  %-46s reason names bendit-flow\n' "$1"; fail=$((fail+1));;
    *) printf '  ok    %-46s\n' "$1"; pass=$((pass+1));;
  esac
}

# run_raw <expected_exit> <label> <raw-stdin>
# Feeds stdin verbatim instead of wrapping a command in a payload, so the
# malformed-input branches can be pinned.
run_raw() {
  local want="$1" label="$2" raw="$3" err code
  expect_capture "$label" python3 "$HOOK" <<<"$raw"
  err=$EXPECT_STDERR; code=$EXPECT_CODE
  if [ "$code" -ne "$want" ]; then
    printf '  FAIL  %-46s exit %s, wanted %s\n' "$label" "$code" "$want"; fail=$((fail+1)); return
  fi
  if [ "$want" -eq 2 ] && [ -z "$err" ]; then
    printf '  FAIL  %-46s blocked with empty stderr\n' "$label"; fail=$((fail+1)); return
  fi
  printf '  ok    %-46s\n' "$label"; pass=$((pass+1))
}
