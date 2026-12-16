#!/bin/bash
# ec2-port-mirror.test.sh: contract guard for the Den EC2 -> Mac port mirror.
# Run from anywhere: bash vm/ec2-port-mirror.test.sh
# Entry: bash vm/ec2-port-mirror.sh, run against a stub `rex` and a stub `lsof`
# (the Mac busy-port probe). The stubs live in a temp dir and come first on
# PATH; nothing here calls the real rex or opens a real port.
#
# Rules (from the Den EC2 port mirror story and the Rex docs):
#   M1 a complete ports_changed event listing P (1024-9999, tcp, 127.0.0.1 or
#      0.0.0.0, not 19988) with Mac port P free starts exactly one forward.
#   M2 a later `partial` event for that block that omits P keeps the forward
#      (partial means the list may miss ports).
#   M3 a later complete event for that block that omits P stops that forward.
#   M4 block_closed for the block stops its forwards.
#   M5 at start, with no event, a port already listening in an existing
#      terminal block gets a forward (Rex sends no event for state that
#      existed before the client attached): list blocks, call `ports` on each.
#   M6 a port outside 1024-9999, 19988, a non-tcp port, or another address
#      gets no forward.
#   M7 a Mac port that is already in use gets no forward.
#   M8 on TERM the mirror stops every forward it started and leaves no child.
#
# Stub `rex` answers (anything else exits 2 and is logged in rex.log):
#   events --json --all          streams what this test writes to a fifo
#   session ls --json            work session s1 + den-ports session s9
#   block ls --all -q            full block IDs, one per line
#   block ls -s SID --json       {"blocks":[{"block_id","flavor",...}]}
#   block ls --all --json        exit 2, "requires one session" (real behavior)
#   block call -b ID ports       {"status":"ok","ports":[...],"processes":[]}
#   forward new ... -L A:P:A:P   a sleeping child; one marker file per start
# shellcheck disable=SC2329  # functions run through wait_for and trap
set -u
WAIT=2
D=$(cd "$(dirname "$0")" && pwd)
MIRROR="$D/ec2-port-mirror.sh"
T=$(mktemp -d) || exit 1
fail=0
cases=0
MPID=""
SYNC=0

if [ ! -f "$MIRROR" ] || ! command -v jq >/dev/null 2>&1 || ! command -v pgrep >/dev/null 2>&1; then
  echo "FAIL: need vm/ec2-port-mirror.sh, jq and pgrep"
  rm -rf "$T"
  exit 1
fi

alive() { # alive PID: running, not a zombie
  local st
  st=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')
  [ -n "$st" ] && [ "${st#Z}" = "$st" ]
}

final_cleanup() {
  exec 9>&- 2>/dev/null
  if [ -n "$MPID" ]; then
    kill -KILL "$MPID" 2>/dev/null
  fi
  pkill -KILL -f "$T" 2>/dev/null
  rm -rf "$T"
}
trap final_cleanup EXIT
trap 'exit 1' INT TERM

mkdir -p "$T/bin"

cat >"$T/bin/lsof" <<'EOF'
#!/bin/bash
# Stub Mac busy-port probe: a port listed in $STUB_DIR/busy has a listener.
port=""
for a in "$@"; do
  case $a in
    -iTCP:*) port=${a#-iTCP:} ;;
  esac
done
while read -r b; do
  if [ "$b" = "$port" ]; then
    echo 99999
    exit 0
  fi
done <"$STUB_DIR/busy"
exit 1
EOF

cat >"$T/bin/rex" <<'EOF'
#!/bin/bash
S=${STUB_DIR:?}
echo "$*" >>"$S/rex.log"
while [ $# -gt 0 ]; do
  case $1 in
    -S | --timeout) shift 2 ;;
    *) break ;;
  esac
done
cmd=${1:-}
shift
case $cmd in
  session)
    sub=${1:-}
    case $sub in
      ls)
        if [ -f "$S/snapshot/sessions.json" ]; then
          cat "$S/snapshot/sessions.json"
        else
          echo '{"sessions":[{"session_id":"session:s9","label":"den-ports"}]}'
        fi
        ;;
      new) echo '{"session_id":"session:s9"}' ;;
      *) exit 2 ;;
    esac
    ;;
  window) echo '{"windows":[]}' ;;
  events) exec cat "$S/events.fifo" ;;
  block)
    sub=${1:-}
    shift
    case $sub in
      ls)
        all=0 quiet=0 json=0 sid=""
        while [ $# -gt 0 ]; do
          case $1 in
            --all | -A) all=1 ;;
            -q | --quiet) quiet=1 ;;
            --json) json=1 ;;
            -s | --session) sid=${2:-}; shift ;;
          esac
          shift
        done
        if [ "$json" = 1 ] && [ -z "$sid" ]; then
          echo "Error: rex block ls --json requires one session. Pass -s SESSION" >&2
          exit 2
        fi
        if [ "$all" = 1 ] && [ "$quiet" = 1 ]; then
          [ -f "$S/snapshot/ids.txt" ] && cat "$S/snapshot/ids.txt"
          exit 0
        fi
        if [ "$json" = 1 ] && [ "$all" = 0 ]; then
          for f in "$S/snapshot/blocks-$sid.json" "$S/snapshot/blocks-session:$sid.json"; do
            [ -f "$f" ] && { cat "$f"; exit 0; }
          done
          echo '{"blocks":[]}'
          exit 0
        fi
        echo "stub rex: unsupported block ls form" >&2
        exit 2
        ;;
      call)
        b="" m=""
        while [ $# -gt 0 ]; do
          case $1 in
            -b | --block) b=${2:-}; shift ;;
            -s | --session | -w | --window) shift ;;
            *) [ -z "$m" ] && m=$1 ;;
          esac
          shift
        done
        if [ "$m" = ports ]; then
          for f in "$S/snapshot/ports-$b.json" "$S/snapshot/ports-block:$b.json"; do
            [ -f "$f" ] && { cat "$f"; exit 0; }
          done
        fi
        echo "Error: block target \"$b\" not found" >&2
        exit 3
        ;;
      *) exit 2 ;;
    esac
    ;;
  forward)
    sub=${1:-}
    shift
    [ "$sub" = new ] || exit 2
    L=""
    while [ $# -gt 0 ]; do
      [ "$1" = -L ] && L=${2:-}
      shift
    done
    port=${L#127.0.0.1:}
    port=${port%%:*}
    : >"$S/fwd/$port.$$"
    sp=""
    trap '[ -n "$sp" ] && kill "$sp" 2>/dev/null; exit 0' TERM INT
    sleep 300 &
    sp=$!
    wait "$sp"
    ;;
  *)
    echo "stub rex: unsupported: $cmd" >&2
    exit 2
    ;;
esac
EOF
chmod +x "$T/bin/lsof" "$T/bin/rex"

# --- helpers -----------------------------------------------------------------

start_mirror() { # start_mirror [FIXTURE_FUNCTION]: fresh state, then run
  rm -rf "$T/state" "$T/fwd" "$T/snapshot" "$T/events.fifo"
  mkdir -p "$T/state" "$T/fwd" "$T/snapshot"
  : >"$T/busy"
  : >"$T/rex.log"
  mkfifo "$T/events.fifo"
  exec 9<>"$T/events.fifo"
  if [ -n "${1:-}" ]; then
    "$1"
  fi
  PATH="$T/bin:$PATH" STUB_DIR="$T" REX_CLI="$T/bin/rex" VM_UP_STATE_DIR="$T/state" \
    DEN_EC2_REX_HOST=test-host bash "$MIRROR" >"$T/mirror.log" 2>&1 &
  MPID=$!
}

stop_mirror() {
  local n=100
  kill -TERM "$MPID" 2>/dev/null
  while [ "$n" -gt 0 ] && alive "$MPID"; do
    sleep 0.05
    n=$((n - 1))
  done
  kill -KILL "$MPID" 2>/dev/null
  exec 9>&-
  MPID=""
  pkill -KILL -f "$T" 2>/dev/null
}

wait_for() { # wait_for SECONDS cmd...
  local n=$(($1 * 20))
  shift
  while [ "$n" -gt 0 ]; do
    "$@" && return 0
    sleep 0.05
    n=$((n - 1))
  done
  "$@"
}

live_count() { # live_count PORT: forwards for PORT still running
  local n=0 f
  for f in "$T/fwd/$1".*; do
    [ -e "$f" ] || continue
    alive "${f##*.}" && n=$((n + 1))
  done
  echo "$n"
}
ever_count() { # ever_count PORT: forwards ever started for PORT
  local n=0 f
  for f in "$T/fwd/$1".*; do
    [ -e "$f" ] && n=$((n + 1))
  done
  echo "$n"
}
is_up() { [ "$(live_count "$1")" -ge 1 ]; }
is_down() { [ "$(live_count "$1")" -eq 0 ]; }
all_up() { # all_up PORT...
  local p
  for p in "$@"; do
    is_up "$p" || return 1
  done
}
mirror_gone() { ! alive "$MPID"; }
no_children() { ! pgrep -f "$T" >/dev/null 2>&1; }

bad() { # bad NAME DETAIL
  echo "FAIL [$1] $2"
  fail=1
}
expect_one() { # expect_one NAME PORT: exactly one forward is running
  local n
  cases=$((cases + 1))
  wait_for "$WAIT" is_up "$2"
  n=$(live_count "$2")
  [ "$n" = 1 ] || bad "$1" "port $2: $n forwards running, want 1"
}
expect_up() { # expect_up NAME PORT
  cases=$((cases + 1))
  wait_for "$WAIT" is_up "$2" || bad "$1" "port $2: no forward running"
}
expect_down() { # expect_down NAME PORT: a forward ran and is now stopped
  cases=$((cases + 1))
  wait_for "$WAIT" is_down "$2" || bad "$1" "port $2: forward still running"
}
expect_none() { # expect_none NAME PORT: no forward was ever started
  local n
  cases=$((cases + 1))
  n=$(ever_count "$2")
  [ "$n" = 0 ] || bad "$1" "port $2: $n forwards started, want 0"
}

# pl SPEC...: JSON ports array. SPEC = PORT[:ADDRESS[:PROTOCOL]].
pl() {
  local out="" spec p a pr
  for spec in "$@"; do
    IFS=: read -r p a pr <<<"$spec"
    out="$out${out:+,}{\"port\":$p,\"address\":\"${a:-127.0.0.1}\",\"protocol\":\"${pr:-tcp}\",\"pid\":100}"
  done
  printf '[%s]' "$out"
}
ev_ports() { # ev_ports BLOCK STATUS PORTS_JSON
  printf '{"type":"session_event","payload":{"session_id":"session:s1","event":{"type":"block_event","payload":{"block_id":"%s","creator_name":"com.superlogical.terminal","name":"ports_changed","payload":{"status":"%s","ports":%s,"processes":[]}}}}}\n' "$1" "$2" "$3" >&9
}
ev_closed() { # ev_closed BLOCK
  printf '{"type":"session_event","payload":{"session_id":"session:s1","event":{"type":"block_closed","payload":{"block_id":"%s"}}}}\n' "$1" >&9
}
# sync: events are handled in order, so once the forward for a fresh port is
# up, every earlier event is done. No sleeping on a guess.
sync_events() {
  SYNC=$((SYNC + 1))
  ev_ports "sync-$SYNC" ok "$(pl "$((4000 + SYNC))")"
  wait_for 3 is_up "$((4000 + SYNC))" || bad "sync" "mirror did not handle the sync event $SYNC"
}

# --- cases -------------------------------------------------------------------

# M1 M2 M3 M4 M6 M7: one mirror, one event stream, separate blocks and ports.
case_events() {
  local n
  start_mirror

  # M1: Given complete events list P, when P is free on the Mac, then exactly
  # one forward runs (also with two blocks listing P, and a repeated event).
  ev_ports b1 ok "$(pl 3001 3002:0.0.0.0)"
  ev_ports b5 ok "$(pl 3005)"
  ev_ports b6 ok "$(pl 3005)"
  ev_ports b6 ok "$(pl 3005)"
  sync_events
  n="M1 Given a complete event lists P, when P is free, then one forward starts"
  expect_one "$n" 3001
  expect_one "$n (address 0.0.0.0)" 3002
  expect_one "$n (two blocks list P, event repeated)" 3005

  # M2: Given P is forwarded, when a partial event omits P, then keep it.
  ev_ports b1 partial "$(pl)"
  sync_events
  sleep 0.15
  n="M2 Given P is forwarded, when a partial event omits P, then the forward stays"
  WAIT=0
  expect_up "$n" 3001
  expect_up "$n (second port of the block)" 3002
  WAIT=2

  # M3: Given P is forwarded, when a complete event omits P, then stop it.
  ev_ports b1 ok "$(pl 3002:0.0.0.0)"
  n="M3 Given P is forwarded, when a complete event omits P, then the forward stops"
  expect_down "$n" 3001
  expect_up "$n (a port still listed stays)" 3002
  expect_up "$n (a port of another block stays)" 3005

  # M4: Given P is forwarded, when its block closes, then stop it.
  ev_ports b4 ok "$(pl 3004)"
  expect_up "M4 setup: forward for 3004 starts" 3004
  ev_closed b4
  expect_down "M4 Given P is forwarded, when its block closes, then the forward stops" 3004

  # M6: bounds are 1024 and 9999 inclusive; udp and another address are out.
  # (19988 is above 9999, so the range rule alone excludes it; no own case.)
  ev_ports b7 ok "$(pl 1023 10000 80 3010:127.0.0.1:udp 3011:10.0.0.5 1024 9999)"
  sync_events
  n="M6 Given a listed port inside the rules, then it is forwarded"
  expect_up "$n (1024)" 1024
  expect_up "$n (9999)" 9999
  n="M6 Given a listed port outside the rules, then it gets no forward"
  expect_none "$n (1023)" 1023
  expect_none "$n (10000)" 10000
  expect_none "$n (80)" 80
  expect_none "$n (udp)" 3010
  expect_none "$n (address 10.0.0.5)" 3011

  # M7: Given a Mac listener holds P, when an event lists P, then no forward.
  echo 3020 >"$T/busy"
  ev_ports b8 ok "$(pl 3020 3021)"
  sync_events
  expect_up "M7 control: a free port in the same event is forwarded" 3021
  expect_none "M7 Given a Mac listener holds P, when an event lists P, then no forward" 3020

  stop_mirror
}

# Fixture for M5: one session with two terminal blocks and one other block.
snapshot_fixtures() {
  local s="$T/snapshot"
  cat >"$s/sessions.json" <<'EOF'
{"sessions":[{"session_id":"session:s1","label":"work"},{"session_id":"session:s9","label":"den-ports"}]}
EOF
  cat >"$s/blocks-session:s1.json" <<'EOF'
{"blocks":[
 {"block_id":"block:t1","label":"shell","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","placement":"placed"},
 {"block_id":"block:t2","label":"shell","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","placement":"placed"},
 {"block_id":"block:x1","label":"notes","creator_name":"com.example.notes","flavor":"com.example.notes.page","placement":"placed"}]}
EOF
  printf 'block:t1\nblock:t2\nblock:x1\n' >"$s/ids.txt"
  echo '{"status":"ok","ports":[{"port":3030,"address":"127.0.0.1","protocol":"tcp","pid":201},{"port":80,"address":"0.0.0.0","protocol":"tcp","pid":202}],"processes":[]}' >"$s/ports-block:t1.json"
  echo '{"status":"ok","ports":[{"port":3031,"address":"0.0.0.0","protocol":"tcp","pid":203}],"processes":[]}' >"$s/ports-block:t2.json"
  # block:x1 has no ports method: `block call` fails, as for a non-terminal block.
}

# M5: no event at all; the state exists before the mirror attaches.
case_snapshot() {
  local n="M5 Given a port already listening in a terminal block, when the mirror starts with no event, then one forward starts"
  start_mirror snapshot_fixtures
  wait_for 2 all_up 3030 3031
  WAIT=0
  expect_one "$n (block t1)" 3030
  expect_one "$n (block t2, address 0.0.0.0)" 3031
  expect_none "M5 the snapshot keeps the port rules (80)" 80
  WAIT=2
  stop_mirror
}

# M8: TERM stops every forward and leaves no child process.
case_term() {
  start_mirror
  ev_ports b1 ok "$(pl 3040 3041)"
  expect_up "M8 setup: forward for 3040 starts" 3040
  expect_up "M8 setup: forward for 3041 starts" 3041
  kill -TERM "$MPID" 2>/dev/null
  cases=$((cases + 1))
  wait_for 5 mirror_gone || bad "M8 Given forwards run, when TERM arrives, then the mirror exits" "mirror still running after 5s"
  expect_down "M8 Given forwards run, when TERM arrives, then every forward stops (3040)" 3040
  expect_down "M8 Given forwards run, when TERM arrives, then every forward stops (3041)" 3041
  cases=$((cases + 1))
  wait_for 2 no_children || bad "M8 Given forwards run, when TERM arrives, then no child process is left" "left: $(pgrep -fl "$T" | tr '\n' ' ')"
  stop_mirror
}

case_events
case_snapshot
case_term

if [ "$fail" -ne 0 ]; then
  echo "--- mirror log (tail) ---"
  tail -n 15 "$T/mirror.log" 2>/dev/null
  exit 1
fi
echo "PASS ec2-port-mirror (8 rules, $cases cases)"
exit 0
