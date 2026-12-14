#!/bin/bash
# ec2-idle.test.sh: contract guard for the Den EC2 idle-stop decision.
# Run from anywhere: bash vm/ec2-idle.test.sh
# Entry: bash vm/ec2-idle.sh decide NOW LAST_BUSY ACTIVITY
# Rules come from the Den EC2 60-minute idle-stop story: stop only on idle
# after >=3600s; every other state, including bad or missing input, stays keep.
set -u
D=$(cd "$(dirname "$0")" && pwd)
fail=0
cases=0

check() {
  local name="$1"
  local want="$2"
  local got rc
  shift 2
  got=$(/bin/bash "$D/ec2-idle.sh" "$@" 2>/dev/null)
  rc=$?
  cases=$((cases + 1))
  if [ "$got" != "$want" ]; then
    echo "FAIL [$name] args=($*) got=[$got] rc=$rc want=[$want]"
    fail=1
  fi
}

# Rule 1: stop only when ACTIVITY=idle and NOW - LAST_BUSY >= 3600.
test_idle_elapsed() {
  local n="Given idle, when elapsed >= 3600s, then stop, else keep"
  check "$n" stop decide 1797200000 1797192800 idle # 7200s
  check "$n" stop decide 1797200000 1797196400 idle # exactly 3600s
  check "$n" keep decide 1797200000 1797196401 idle # 3599s
}

# Rule 2: keep for busy, unknown, or any other activity word.
test_activity_not_idle() {
  local n="Given activity is not idle, when elapsed > 3600s, then keep"
  check "$n" keep decide 1797200000 1797192800 busy
  check "$n" keep decide 1797200000 1797192800 unknown
  check "$n" keep decide 1797200000 1797192800 sleeping
}

# Rule 3: keep when LAST_BUSY is after NOW (future timestamp).
test_future_last_busy() {
  local n="Given LAST_BUSY is after NOW, when idle, then keep"
  check "$n" keep decide 1797200000 1797207200 idle # NOW + 7200s
}

# Rule 4: keep when decide inputs are missing (fail safe, never stop).
test_missing_inputs() {
  local n="Given missing inputs, then keep"
  check "$n" keep
  check "$n" keep decide
  check "$n" keep decide 1797200000
  check "$n" keep decide 1797200000 1797192800
}

# Rule 5: keep on empty or non-integer epoch values.
test_malformed_epoch() {
  local n="Given malformed epoch input, then keep"
  check "$n" keep decide 1797200000 "" idle
  check "$n" keep decide 1797200000 abc idle
  check "$n" keep decide abc 1797192800 idle
}

# Rule 6: keep on zero or negative epoch values (must be positive integers).
test_non_positive_epoch() {
  local n="Given non-positive epoch input, then keep"
  check "$n" keep decide 1797200000 0 idle
  check "$n" keep decide 1797200000 -100 idle
}

test_idle_elapsed
test_activity_not_idle
test_future_last_busy
test_missing_inputs
test_malformed_epoch
test_non_positive_epoch

if [ "$fail" = 0 ]; then
  echo "PASS ec2-idle decide (6 rules, $cases cases)"
fi
exit "$fail"
