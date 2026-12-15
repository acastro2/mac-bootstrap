#!/bin/bash
# link.test.sh: guard for the Den private link config validator. Run from anywhere:
#   bash vm/link.test.sh
# Contract: `bash vm/link.sh check CONFIG` accepts one or more lines of
# `name lima|ec2 source_port destination_port` and rejects unsafe or invalid links.
set -u
D=$(cd "$(dirname "$0")" && pwd)
LINK="$D/link.sh"
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
fail=0
count=0

if [ ! -f "$LINK" ]; then
  echo "FAIL: vm/link.sh missing; valid config cannot be checked"
  exit 1
fi

expect_ok() {
  n=$1 f=$2
  out=$(bash "$LINK" check "$f" 2>&1); rc=$?
  count=$((count + 1))
  if [ "$rc" -ne 0 ]; then
    echo "FAIL $n: valid config exited $rc: $out"
    fail=1
  fi
}

expect_reject() {
  n=$1 f=$2
  out=$(bash "$LINK" check "$f" 2>&1); rc=$?
  count=$((count + 1))
  if [ "$rc" -eq 0 ]; then
    echo "FAIL $n: invalid config accepted"
    fail=1
  elif [ "$rc" -eq 127 ]; then
    echo "FAIL $n: command missing (127)"
    fail=1
  fi
}

# Valid inputs: one line; both peers with the same destination port; range ends.
printf 'api lima 3000 4001\n' >"$T/ok_one"
expect_ok "valid one line" "$T/ok_one"

printf 'api lima 3000 8080\nweb ec2 4000 8080\n' >"$T/ok_multi"
expect_ok "valid two peers sharing destination port" "$T/ok_multi"

printf 'low lima 1024 4000\nhigh ec2 5000 9999\n' >"$T/ok_bounds"
expect_ok "valid port range bounds 1024 and 9999" "$T/ok_bounds"

# Malformed lines: empty config, wrong field count, unknown peer, non-numeric port.
: >"$T/bad_empty"
expect_reject "empty config" "$T/bad_empty"

printf 'api lima 3000\n' >"$T/bad_three"
expect_reject "line with three fields" "$T/bad_three"

printf 'api lima 3000 4000 extra\n' >"$T/bad_five"
expect_reject "line with five fields" "$T/bad_five"

printf 'api gcp 3000 4000\n' >"$T/bad_peer"
expect_reject "unknown peer" "$T/bad_peer"

printf 'api lima http 4000\n' >"$T/bad_src"
expect_reject "non-numeric source port" "$T/bad_src"

printf 'api lima 3000 ssh\n' >"$T/bad_dst"
expect_reject "non-numeric destination port" "$T/bad_dst"

# Port range: both ports must be inside 1024-9999.
printf 'api lima 1023 4000\n' >"$T/bad_src_low"
expect_reject "source port 1023" "$T/bad_src_low"

printf 'api lima 10000 4000\n' >"$T/bad_src_high"
expect_reject "source port 10000" "$T/bad_src_high"

printf 'api lima 3000 1023\n' >"$T/bad_dst_low"
expect_reject "destination port 1023" "$T/bad_dst_low"

printf 'api lima 3000 10000\n' >"$T/bad_dst_high"
expect_reject "destination port 10000" "$T/bad_dst_high"

# Argument and host injection: option-like names, shell substitution, junk peers.
printf -- '-web lima 3000 4000\n' >"$T/inj_flag"
expect_reject "leading dash service name" "$T/inj_flag"

# shellcheck disable=SC2016 # the literal, unexpanded $(id) is the injection under test
printf 'web$(id) lima 3000 4000\n' >"$T/inj_subst"
expect_reject "shell substitution in service name" "$T/inj_subst"

printf 'web>%s/pwned lima 3000 4000\n' "$T" >"$T/inj_redir"
expect_reject "shell redirection in service name" "$T/inj_redir"
if [ -e "$T/pwned" ]; then
  echo "FAIL injection side effect: $T/pwned was created"
  fail=1
fi

printf 'api lima@127.0.0.1 3000 4000\n' >"$T/inj_host"
expect_reject "user-at-host injection in peer" "$T/inj_host"

printf 'api lima;id 3000 4000\n' >"$T/inj_semi"
expect_reject "shell metacharacter in peer" "$T/inj_semi"

# Duplicate destination on the same peer.
printf 'api lima 3000 8080\nweb lima 3001 8080\n' >"$T/dup"
expect_reject "duplicate destination on same peer" "$T/dup"

# Forwarding loop: two rules on one peer form a port cycle.
printf 'api lima 3000 4000\nweb lima 4000 3000\n' >"$T/loop"
expect_reject "two-rule forwarding loop" "$T/loop"

if [ "$fail" -eq 0 ]; then
  echo "PASS link config check ($count cases)"
fi
exit "$fail"
