# Speed checks, shared by the suites that time something (sourced; not a suite).
#
# A speed check guards against an ORDER-OF-MAGNITUDE regression (a regex gone
# quadratic took 11 s where it takes 0.1 s), not against a slow machine. Each
# keeps the limit it was written with, measured on a laptop, and multiplies it
# by BENDIT_TEST_SPEED_FACTOR (default 1). ci.yml sets 3: shared CI runners are
# 2-3x slower than a laptop, and the macOS one more so under the suite pool.
#
# NOT for a bound that proves a timeout fired (a hung git, a harness that
# sleeps 30 s, a watchdog): those compare against a hang the test sets itself,
# and scaling them past that hang would pass a guard that waited it out.
#
#   . "$D/speed.sh"
#   if speed_under "$took" 2; then ...      # took < 2 s times the factor

BENDIT_TEST_SPEED_FACTOR="${BENDIT_TEST_SPEED_FACTOR:-1}"
# A factor that is not a plain positive number stops the suite: a garbled one
# must not turn every speed check into a pass or a silent comparison error.
if ! awk -v f="$BENDIT_TEST_SPEED_FACTOR" 'BEGIN { exit !(f ~ /^[0-9]*[.]?[0-9]+$/ && f + 0 > 0) }'; then
  echo "speed.sh: BENDIT_TEST_SPEED_FACTOR='$BENDIT_TEST_SPEED_FACTOR' is not a positive number" >&2
  exit 2
fi

# speed_limit <seconds-or-ms> -- the local limit times the factor.
speed_limit() { awk -v l="$1" -v f="$BENDIT_TEST_SPEED_FACTOR" 'BEGIN { printf "%.6g\n", l * f }'; }

# speed_under <measured> <local-limit> -- true when the measured time (same
# unit) is a plain number below the limit times the factor. Anything else
# (empty, "99 (exit 1)", "slow") is false: a broken measurement never passes.
speed_under() {
  awk -v t="$1" -v l="$2" -v f="$BENDIT_TEST_SPEED_FACTOR" \
    'BEGIN { exit !(t ~ /^[0-9]*[.]?[0-9]+$/ && t + 0 < l * f) }'
}
