#!/usr/bin/env bash
# ec2-port-mirror.sh — event-driven Mac port mirror for the Den EC2
# workstation. Runs in the foreground and logs status to stderr (vm-up.sh
# redirects it to $STATE/ec2-port-mirror.log).
#
# Watches `rex -S "$host" events --json --all` for block port changes in the
# EC2 Rex server, keeps per-block port state, and opens one `rex forward new`
# per desired local port in the hidden `den-ports` session. Ports 1024-9999
# on 127.0.0.1 / 0.0.0.0 / localhost TCP are mirrored to Mac 127.0.0.1.
# Port 19988 (Mac/EC2 browse relay) and ports already held by a Mac listener
# are skipped. No polling loop; reconcile runs on each relevant event.
set -euo pipefail
umask 077

REX_CLI="${REX_CLI:-$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex}"
HOST="${DEN_EC2_REX_HOST:-${EC2_SSH:-den-ec2}}"
VM_UP_STATE_DIR="${VM_UP_STATE_DIR:-$HOME/.local/state/rex-vm}"
STATE="$VM_UP_STATE_DIR/ec2-ports"
FIFO="$STATE/events.fifo"
SESSION_LABEL="den-ports"

SID=""
events_pid=""
sleep_pid=""

log() { printf '%s ec2-port-mirror: %s\n' "$(date '+%F %T')" "$*" >&2; }

pid_alive() { # pid_alive PID: running, and not a zombie
  local st
  st=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ') || return 1
  [ -n "$st" ] && [ "${st#Z}" = "$st" ]
}

# Only a rex forward new we started for this port is ours to signal.
is_our_forward() { # is_our_forward PID PORT
  local pid=$1 port=$2 cmd
  cmd=$(ps -ww -o command= -p "$pid" 2>/dev/null) || return 1
  case $cmd in
    *"forward new"*" -L 127.0.0.1:$port:127.0.0.1:$port"*) return 0 ;;
  esac
  return 1
}

block_state_name() {
  printf 'block-%s.ports' "$(printf '%s' "$1" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"
}

desired_ports() {
  local f
  {
    for f in "$STATE"/block-*.ports; do
      [ -f "$f" ] || continue
      cat "$f" 2>/dev/null || true
    done
  } | awk '$1 ~ /^[0-9]+$/ && $1 >= 1024 && $1 <= 9999 && $1 != 19988 { print $1 }' | sort -nu || true
}

port_desired() { # port_desired PORT "newline list"
  local p=$1 d
  for d in $2; do
    [ "$d" = "$p" ] && return 0
  done
  return 1
}

stop_port() { # stop_port PORT PIDFILE
  local p=$1 pidfile=$2 pid
  pid=$(cat "$pidfile" 2>/dev/null) || pid=""
  if [ -n "$pid" ] && pid_alive "$pid"; then
    if is_our_forward "$pid" "$p"; then
      kill "$pid" 2>/dev/null || true
      log "forward stop port $p pid $pid"
    else
      log "port $p pid $pid is not our forward; left alone"
    fi
  fi
  rm -f "$pidfile" 2>/dev/null || true
}

stop_all_forwards() {
  local f p
  for f in "$STATE"/port-*.pid; do
    [ -f "$f" ] || continue
    p=${f##*/port-}
    p=${p%.pid}
    stop_port "$p" "$f"
  done
}

valid_sid() {
  case ${1:-} in
    ''|*[!A-Za-z0-9:_-]*) return 1 ;;
  esac
  return 0
}

close_windows() { # close_windows SID: keep the den-ports session hidden
  local sid=$1 wins="$STATE/.session-windows" wids wid
  if "$REX_CLI" -S "$HOST" window ls -s "$sid" --json >"$wins" 2>/dev/null; then
    wids=$(jq -r '.windows[]?.window_id // empty' "$wins" 2>/dev/null) || wids=""
    while IFS= read -r wid; do
      [ -n "$wid" ] || continue
      "$REX_CLI" -S "$HOST" window close -s "$sid" "$wid" >/dev/null 2>&1 ||
        log "could not close window $wid of session $sid"
    done <<<"$wids"
  else
    log "could not list windows of session $sid"
  fi
  rm -f "$wins" 2>/dev/null || true
}

ensure_session() {
  local attempt=1 sid list="$STATE/.session-list" made="$STATE/.session-new"
  if [ -n "$SID" ]; then
    return 0
  fi
  while [ "$attempt" -le 3 ]; do
    sid=""
    if ! "$REX_CLI" -S "$HOST" session ls --json >"$list" 2>/dev/null; then
      log "session ls failed (attempt $attempt)"
      sleep 1
      attempt=$((attempt + 1))
      continue
    fi
    if ! sid=$(jq -r --arg label "$SESSION_LABEL" \
      '[.sessions[]? | select((.label // .name // "") == $label) | .session_id // empty][0] // empty' \
      "$list" 2>/dev/null); then
      log "session ls gave invalid JSON (attempt $attempt)"
      sid=""
      sleep 1
      attempt=$((attempt + 1))
      continue
    fi
    if [ -z "$sid" ]; then
      if ! "$REX_CLI" -S "$HOST" session new "$SESSION_LABEL" --json >"$made" 2>/dev/null; then
        log "session new $SESSION_LABEL failed (attempt $attempt)"
        sleep 1
        attempt=$((attempt + 1))
        continue
      fi
      if ! sid=$(jq -r '.session_id // empty' "$made" 2>/dev/null); then
        log "session new gave invalid JSON (attempt $attempt)"
        sid=""
      fi
      if ! valid_sid "$sid"; then
        log "session new gave no usable session ID (attempt $attempt)"
        sid=""
        sleep 1
        attempt=$((attempt + 1))
        continue
      fi
      close_windows "$sid" || true
      log "created hidden session $SESSION_LABEL ($sid)"
    else
      if ! valid_sid "$sid"; then
        log "session ls gave unusable session ID (attempt $attempt)"
        sid=""
        sleep 1
        attempt=$((attempt + 1))
        continue
      fi
      close_windows "$sid" || true
      log "using session $SESSION_LABEL ($sid)"
    fi
    rm -f "$list" "$made" 2>/dev/null || true
    SID=$sid
    return 0
  done
  rm -f "$list" "$made" 2>/dev/null || true
  return 1
}

start_forward() { # start_forward PORT
  local p=$1 pidfile="$STATE/port-$1.pid" tmp="$STATE/port-$1.pid.tmp" fpid
  if [ ! -x "$REX_CLI" ]; then
    log "forward fail port $p: Rex CLI not executable at $REX_CLI"
    return 1
  fi
  "$REX_CLI" -S "$HOST" --timeout 10s forward new --session "$SID" \
    -L "127.0.0.1:$p:127.0.0.1:$p" </dev/null &
  fpid=$!
  if ! printf '%s' "$fpid" >"$tmp" 2>/dev/null || ! mv "$tmp" "$pidfile" 2>/dev/null; then
    log "forward fail port $p: could not record pid $fpid"
    kill "$fpid" 2>/dev/null || true
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  log "forward start port $p pid $fpid"
  return 0
}

listeners_all_owned() { # listeners_all_owned PID "listener pids"
  local pid=$1 listeners=$2 x
  for x in $listeners; do
    [ "$x" = "$pid" ] || return 1
  done
  return 0
}

skip_port_once() { # skip_port_once PORT "listener pids"
  local p=$1 listeners=$2 marker="$STATE/port-$1.skipped"
  if [ ! -f "$marker" ]; then
    printf '%s\n' "$listeners" >"$marker" 2>/dev/null || true
    log "skip port $p: local Mac listener PID(s) $(printf '%s' "$listeners" | tr '\n' ' ')"
  fi
}

reconcile() {
  local desired p pidfile pid listeners session_failed=0 f
  desired=$(desired_ports)

  # Stop forwards whose port left the union; drop stale skip markers.
  for f in "$STATE"/port-*.pid; do
    [ -f "$f" ] || continue
    p=${f##*/port-}
    p=${p%.pid}
    case $p in
      ''|*[!0-9]*)
        rm -f "$f" 2>/dev/null || true
        continue
        ;;
    esac
    if ! port_desired "$p" "$desired"; then
      stop_port "$p" "$f"
      rm -f "$STATE/port-$p.skipped" 2>/dev/null || true
    fi
  done
  for f in "$STATE"/port-*.skipped; do
    [ -f "$f" ] || continue
    p=${f##*/port-}
    p=${p%.skipped}
    if ! port_desired "$p" "$desired"; then
      rm -f "$f" 2>/dev/null || true
    fi
  done

  for p in $desired; do
    pidfile="$STATE/port-$p.pid"
    pid=""
    if [ -f "$pidfile" ]; then
      pid=$(cat "$pidfile" 2>/dev/null) || pid=""
    fi
    listeners=$(lsof -nP -iTCP:"$p" -sTCP:LISTEN -t 2>/dev/null || true)

    if [ -n "$pid" ] && pid_alive "$pid"; then
      if is_our_forward "$pid" "$p"; then
        if [ -z "$listeners" ] || listeners_all_owned "$pid" "$listeners"; then
          rm -f "$STATE/port-$p.skipped" 2>/dev/null || true
          continue
        fi
        skip_port_once "$p" "$listeners"
        continue
      fi
      log "port $p pid $pid is not our forward; clearing pid file"
      rm -f "$pidfile" 2>/dev/null || true
      pid=""
    elif [ -n "$pid" ]; then
      log "forward exited port $p pid $pid"
      rm -f "$pidfile" 2>/dev/null || true
      pid=""
      SID=""
    fi

    if [ -n "$listeners" ]; then
      skip_port_once "$p" "$listeners"
      continue
    fi
    rm -f "$STATE/port-$p.skipped" 2>/dev/null || true

    if [ "$session_failed" = 1 ]; then
      log "forward fail port $p: no $SESSION_LABEL session"
      continue
    fi
    if ! ensure_session; then
      session_failed=1
      log "forward fail port $p: $SESSION_LABEL session unavailable"
      continue
    fi
    start_forward "$p" || true
  done
}

# Parse either a Rex event JSON line (snapshot_bid="") or a
# `rex block call -b ID ports` response (snapshot_bid=ID) into TSV records:
#   P<TAB>block_id<TAB>comma,separated,ports   (complete: status == "ok")
#   A<TAB>block_id<TAB>comma,separated,ports   (partial/other: add-only)
#   C<TAB>block_id                             (block_closed)
# shellcheck disable=SC2016  # jq expressions, not shell expansion.
EVENT_JQ='
  def okport:
    select(((.protocol // "") | tostring | ascii_downcase) as $pr | ($pr == "" or $pr == "tcp"))
    | select((.port | type) == "number" and (.port >= 1024 and .port <= 9999) and (.port == (.port | floor)))
    | select((.address // "") as $a | ($a == "127.0.0.1" or $a == "0.0.0.0" or $a == "localhost"))
    | (.port | tostring);
  def ports_csv:
    if type == "array" then map(select(type == "object") | okport) | unique | join(",") else "" end;
  def ports_rec($bid; $body):
    select(($bid // "") != "")
    | [ (if (($body | type) == "object" and ($body.status // "") == "ok") then "P" else "A" end),
        $bid,
        (if ($body | type) == "object" then (($body.ports // []) | ports_csv) else "" end) ];
  if $snapshot_bid != "" then
    ports_rec($snapshot_bid; .)
  elif (.type? == "session_event" and .payload.event.type? == "block_event" and .payload.event.payload.name? == "ports_changed") then
    ports_rec(.payload.event.payload.block_id; (.payload.event.payload.payload // {}))
  elif (.type? == "session_event" and .payload.event.type? == "block_closed") then
    select((.payload.event.payload.block_id // "") != "")
    | ["C", .payload.event.payload.block_id]
  elif (.type? == "block_event" and .payload.name? == "ports_changed") then
    ports_rec((.payload.block_id // .block_id // .payload.payload.block_id);
      (.payload.payload // .payload // .))
  elif (.type? == "block_closed") then
    ((.payload.block_id // .block_id // .payload.payload.block_id) // "") as $bid
    | select($bid != "")
    | ["C", $bid]
  else empty end
  | @tsv
'

apply_ports_json() { # apply_ports_json JSON [SNAPSHOT_BID] [RECONCILE=1]
  local line=$1 snapshot_bid=${2:-} do_reconcile=${3:-1} rec kind bid ports f
  rec=$(printf '%s' "$line" | jq -r --arg snapshot_bid "$snapshot_bid" "$EVENT_JQ" 2>/dev/null) || return 0
  [ -n "$rec" ] || return 0
  while IFS=$'\t' read -r kind bid ports; do
    [ -n "$kind" ] || continue
    [ -n "$bid" ] || continue
    f="$STATE/$(block_state_name "$bid")"
    case $kind in
      P)
        if [ -n "${ports:-}" ]; then
          printf '%s\n' "$ports" | tr ',' '\n' | awk '/^[0-9]+$/' | sort -nu >"$f.tmp"
        else
          : >"$f.tmp"
        fi
        mv "$f.tmp" "$f"
        log "ports block $bid: ${ports:-none}"
        ;;
      A)
        if [ -n "${ports:-}" ]; then
          {
            [ -f "$f" ] && cat "$f" 2>/dev/null || true
            printf '%s\n' "$ports" | tr ',' '\n'
          } | awk '/^[0-9]+$/' | sort -nu >"$f.tmp"
          mv "$f.tmp" "$f"
        fi
        log "ports block $bid (partial): +${ports:-none}"
        ;;
      C)
        rm -f "$f" "$f.tmp" 2>/dev/null || true
        log "block closed $bid"
        ;;
      *)
        continue
        ;;
    esac
    if [ "$do_reconcile" = 1 ]; then
      reconcile
    fi
  done <<<"$rec"
}

handle_event() {
  apply_ports_json "$1" "" 1
}

snapshot() {
  local ids id out f base seen nl=$'\n'
  if ! ids=$("$REX_CLI" -S "$HOST" block ls --all -q 2>/dev/null); then
    log "snapshot: block ls failed; keeping current state"
    return 0
  fi
  seen=$nl
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    seen="${seen}$(block_state_name "$id")${nl}"
    if out=$("$REX_CLI" -S "$HOST" block call -b "$id" ports 2>/dev/null); then
      apply_ports_json "$out" "$id" 0
    fi
  done <<<"$ids"
  for f in "$STATE"/block-*.ports; do
    [ -f "$f" ] || continue
    base=${f##*/}
    case $seen in
      *"$nl$base$nl"*) ;;
      *)
        rm -f "$f" "$f.tmp" 2>/dev/null || true
        log "snapshot pruned gone block state $base"
        ;;
    esac
  done
  reconcile
}

cleanup() {
  local f
  trap - TERM INT EXIT
  if [ -n "${events_pid:-}" ]; then
    kill "$events_pid" 2>/dev/null || true
    wait "$events_pid" 2>/dev/null || true
    events_pid=""
  fi
  if [ -n "${sleep_pid:-}" ]; then
    kill "$sleep_pid" 2>/dev/null || true
    wait "$sleep_pid" 2>/dev/null || true
    sleep_pid=""
  fi
  exec 3<&- 2>/dev/null || true
  stop_all_forwards
  rm -f "$FIFO" 2>/dev/null || true
  for f in "$STATE"/block-*.ports "$STATE"/block-*.ports.tmp "$STATE"/port-*.pid \
    "$STATE"/port-*.pid.tmp "$STATE"/port-*.skipped "$STATE"/.session-list "$STATE"/.session-new \
    "$STATE"/.session-windows "$STATE"/events.fifo; do
    rm -f "$f" 2>/dev/null || true
  done
  rmdir "$STATE" 2>/dev/null || true
}

main() {
  if ! command -v jq >/dev/null 2>&1; then
    log "jq is not installed; cannot parse Rex events"
    exit 2
  fi
  if [ ! -x "$REX_CLI" ]; then
    log "Rex CLI not found at $REX_CLI"
    exit 2
  fi
  mkdir -p "$STATE"
  chmod 700 "$STATE"
  trap 'cleanup; exit 0' TERM INT EXIT

  # A crashed earlier run may have left owned forwards and block state.
  stop_all_forwards
  rm -f "$STATE"/block-*.ports "$STATE"/block-*.ports.tmp "$STATE"/port-*.pid \
    "$STATE"/port-*.pid.tmp "$STATE"/port-*.skipped "$STATE"/events.fifo 2>/dev/null || true

  log "starting (host=$HOST)"
  while :; do
    rm -f "$FIFO"
    if ! mkfifo "$FIFO" 2>/dev/null; then
      log "mkfifo $FIFO failed"
      sleep 2
      continue
    fi
    "$REX_CLI" -S "$HOST" --timeout 10s events --json --all >"$FIFO" &
    events_pid=$!
    exec 3<"$FIFO"
    snapshot
    while IFS= read -r line <&3; do
      [ -n "$line" ] || continue
      handle_event "$line"
    done
    exec 3<&-
    wait "$events_pid" 2>/dev/null || true
    events_pid=""
    rm -f "$FIFO"
    log "event stream ended; reconnecting in 2s"
    sleep 2 &
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null || true
    sleep_pid=""
  done
}

main "$@"
