#!/bin/bash
# ec2-idle.sh — safe idle-stop for the opt-in Den EC2 workstation.
#
# The workstation is a manually provisioned EC2 instance with "stop on
# shutdown". The systemd timer den-ec2-idle.timer runs `run` every 5 minutes.
# It powers off the OS only when ALL of these hold:
#   - this host is the opted-in EC2 instance (opt-in marker, recorded instance
#     id, and live IMDSv2 instance-id all agree),
#   - no interactive session, active user job, container or dev listener is
#     present (any uncertainty counts as busy; only precise known idle
#     infrastructure is exempt),
#   - the current boot has been observed idle for at least 60 minutes (3600 s);
#     state from a previous boot is never reused,
#   - activity and identity are checked again immediately before poweroff.
# It never starts anything. It only powers off; EC2 stops the instance.
# It never logs process arguments.
#
# Usage:
#   ec2-idle.sh decide NOW LAST_BUSY ACTIVITY   print stop|keep (pure rule)
#   ec2-idle.sh check                           observable dry check, no writes
#   ec2-idle.sh run                             timer action (guarded poweroff)
set -u

ETC_DIR=${DEN_EC2_ETC:-/etc/den-ec2}
STATE_DIR=${DEN_EC2_IDLE_STATE_DIR:-/var/lib/den-ec2}
ENABLED_FILE="$ETC_DIR/idle-stop-enabled"
ID_FILE="$ETC_DIR/instance-id"
USER_FILE="$ETC_DIR/work-user"
IDLE_SECS=3600
IMDS=http://169.254.169.254

say() { printf 'den-ec2-idle: %s\n' "$*"; }
log_line() {
  if command -v logger >/dev/null 2>&1; then
    logger -t den-ec2-idle "$*" 2>/dev/null || true
  fi
}

is_pos_int() {
  case ${1:-} in ''|*[!0-9]*|0*) return 1 ;; esac
  [ "${#1}" -le 12 ]
}

decide_value() { # NOW LAST_BUSY ACTIVITY
  local now last activity elapsed
  if [ $# -ne 3 ]; then
    printf keep
    return 0
  fi
  now=$1
  last=$2
  activity=$3
  if ! is_pos_int "$now" || ! is_pos_int "$last"; then
    printf keep
    return 0
  fi
  if [ "$activity" != idle ]; then
    printf keep
    return 0
  fi
  if [ "$last" -gt "$now" ]; then
    printf keep
    return 0
  fi
  elapsed=$((now - last))
  if [ "$elapsed" -ge "$IDLE_SECS" ]; then
    printf stop
  else
    printf keep
  fi
}

imds_get() { # imds_get PATH: IMDSv2 value, or nonzero
  local tok val
  command -v curl >/dev/null 2>&1 || return 1
  tok=$(curl -fsS --connect-timeout 2 -m 3 -X PUT "$IMDS/latest/api/token" \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null) || return 1
  [ -n "$tok" ] || return 1
  val=$(curl -fsS --connect-timeout 2 -m 3 -H "X-aws-ec2-metadata-token: $tok" \
    "$IMDS/latest/meta-data/$1" 2>/dev/null) || return 1
  [ -n "$val" ] || return 1
  printf '%s' "$val"
}

valid_instance_id() {
  case ${1:-} in
    i-*) ;;
    *) return 1 ;;
  esac
  case ${1#i-} in ''|*[!0-9a-f]*) return 1 ;; esac
  return 0
}

read_state() { # read_state NAME: trimmed value, or empty
  local v=""
  if [ -r "$STATE_DIR/$1" ]; then
    v=$(tr -d ' \t\r\n' <"$STATE_DIR/$1" 2>/dev/null) || v=""
  fi
  printf '%s' "$v"
}

write_state() { # write_state NAME VALUE
  local tmp
  mkdir -p "$STATE_DIR" 2>/dev/null || return 1
  tmp=$(mktemp "$STATE_DIR/$1.XXXXXX" 2>/dev/null) || return 1
  printf '%s\n' "$2" >"$tmp" || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp" 2>/dev/null || true
  mv "$tmp" "$STATE_DIR/$1" 2>/dev/null || { rm -f "$tmp"; return 1; }
  return 0
}

current_boot_id() {
  local v=""
  if [ -n "${DEN_EC2_BOOT_ID:-}" ]; then
    v=$DEN_EC2_BOOT_ID
  else
    [ -r /proc/sys/kernel/random/boot_id ] || return 1
    v=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null) || return 1
  fi
  v=$(printf '%s' "$v" | tr -d ' \t\r\n-')
  case ${v:-} in
    ''|*[!0-9a-fA-F]*) return 1 ;;
  esac
  [ "${#v}" -ge 8 ] || return 1
  printf '%s' "$v"
}

# Sets IDENTITY (ok|disabled|not-ec2|mismatch|unknown) and IDENTITY_DETAIL.
check_identity() {
  local live recorded enabled=0
  IDENTITY=unknown
  IDENTITY_DETAIL=""
  if [ -f "$ENABLED_FILE" ]; then
    enabled=1
  fi
  recorded=""
  if [ -r "$ID_FILE" ]; then
    recorded=$(tr -d ' \t\r\n' <"$ID_FILE" 2>/dev/null) || recorded=""
  fi
  live=$(imds_get instance-id) || live=""
  if [ -z "$live" ]; then
    IDENTITY=not-ec2
    IDENTITY_DETAIL="EC2 metadata unavailable (IMDSv2 instance-id)"
    return 0
  fi
  if ! valid_instance_id "$live"; then
    IDENTITY=unknown
    IDENTITY_DETAIL="unexpected instance-id format"
    return 0
  fi
  if [ "$enabled" != 1 ]; then
    IDENTITY=disabled
    IDENTITY_DETAIL="idle stop not opted in on this host"
    return 0
  fi
  if ! valid_instance_id "$recorded"; then
    IDENTITY=unknown
    IDENTITY_DETAIL="recorded instance-id missing or invalid"
    return 0
  fi
  if [ "$live" != "$recorded" ]; then
    IDENTITY=mismatch
    IDENTITY_DETAIL="live $live != recorded $recorded"
    return 0
  fi
  IDENTITY=ok
  IDENTITY_DETAIL="instance $live matches opt-in record"
}

user_home() { # user_home USER
  local h=""
  if command -v getent >/dev/null 2>&1; then
    h=$(getent passwd "$1" 2>/dev/null | cut -d: -f6) || h=""
  fi
  if [ -z "$h" ] && [ -r /etc/passwd ]; then
    h=$(awk -F: -v u="$1" '$1 == u { print $6; exit }' /etc/passwd 2>/dev/null) || h=""
  fi
  printf '%s' "$h"
}

is_loopback_host() {
  case ${1:-} in
    127.*|localhost|::1) return 0 ;;
  esac
  return 1
}

is_harness_bun() { # is_harness_bun ARGS
  local args=${1:-}
  case $args in *harness*) ;; *) return 1 ;; esac
  case $args in *serve*) ;; *) return 1 ;; esac
  return 0
}

is_rex_server() { # is_rex_server COMM ARGS
  case ${1:-} in
    rex-server) return 0 ;;
    rex)
      case ${2:-} in
        *" server"*|*--server*) return 0 ;;
      esac
      ;;
  esac
  return 1
}

# The Mac code . bridge holds one ssh session whose command is exactly
#   tail -c +N -F "$HOME/.local/state/vm-open/requests"
# (plus its shell parent). Match that shape only, never a generic tail/shell.
is_bridge_tail() { # is_bridge_tail COMM ARGS HOME
  local comm=${1:-} args=${2:-} home=${3:-} req suffix rest digits
  req="$home/.local/state/vm-open/requests"
  suffix=" -F $req"
  if [ "$comm" = tail ]; then
    case $args in
      "tail -c +"*) rest=${args#tail -c +} ;;
      "/usr/bin/tail -c +"*) rest=${args#/usr/bin/tail -c +} ;;
      *) return 1 ;;
    esac
    case $rest in
      *"$suffix") digits=${rest%"$suffix"} ;;
      *) return 1 ;;
    esac
    case $digits in ''|*[!0-9]*) return 1 ;; esac
    return 0
  fi
  case $comm in bash|sh|zsh|dash) ;; *) return 1 ;; esac
  case $args in *" -c tail -c +"*) ;; *) return 1 ;; esac
  case $args in
    *';'*|*'&'*|*'|'*|*'`'*|*"\$("*) return 1 ;;
  esac
  case $args in
    *".local/state/vm-open/requests"|*".local/state/vm-open/requests\""|*".local/state/vm-open/requests'")
      return 0 ;;
  esac
  return 1
}

# Only precise known idle infrastructure processes are exempt. Arguments are
# inspected for matching but never logged.
is_known_idle_process() { # is_known_idle_process COMM ARGS HOME
  local comm=${1:-} args=${2:-} home=${3:-}
  case $comm in
    systemd|\(sd-pam\)|dbus-daemon|ssh-agent|gpg-agent|sshd)
      return 0
      ;;
    claude)
      case $args in *remote-control*) return 0 ;; esac
      return 1
      ;;
    ob)
      case $args in *sync*) return 0 ;; esac
      return 1
      ;;
    rex|rex-server)
      is_rex_server "$comm" "$args" && return 0
      return 1
      ;;
    bun)
      is_harness_bun "$args" && return 0
      return 1
      ;;
    node)
      case $args in *vscode-server*|*obsidian-headless*) return 0 ;; esac
      return 1
      ;;
    tail|bash|sh|zsh|dash)
      is_bridge_tail "$comm" "$args" "$home" && return 0
      return 1
      ;;
  esac
  return 1
}

# Sets ACTIVITY (idle|busy|unknown) and ACTIVITY_DETAIL.
# Details name only comm, PID and port, never process arguments.
detect_activity() {
  local user home line tty comm pid args pids out addr port host owner
  user=""
  if [ -r "$USER_FILE" ]; then
    user=$(tr -d ' \t\r\n' <"$USER_FILE" 2>/dev/null) || user=""
  fi
  ACTIVITY=unknown
  ACTIVITY_DETAIL="workstation user unknown"
  if [ -z "$user" ] || ! id "$user" >/dev/null 2>&1; then
    return 0
  fi
  home=$(user_home "$user")

  # 1. Interactive sessions (tty logins).
  if ! out=$(who 2>/dev/null); then
    ACTIVITY_DETAIL="who failed"
    return 0
  fi
  if [ -n "$out" ]; then
    ACTIVITY=busy
    ACTIVITY_DETAIL="login session present"
    return 0
  fi

  # 2. User processes: only precise known idle infrastructure is exempt.
  if ! out=$(ps -u "$user" -o pid=,tty=,comm=,args= 2>/dev/null); then
    ACTIVITY_DETAIL="ps failed"
    return 0
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    read -r pid tty comm args <<<"$line"
    case $tty in
      pts/*)
        ACTIVITY=busy
        ACTIVITY_DETAIL="terminal session: $comm (PID $pid)"
        return 0
        ;;
    esac
    if is_known_idle_process "$comm" "$args" "$home"; then
      continue
    fi
    ACTIVITY=busy
    ACTIVITY_DETAIL="active user process: $comm (PID $pid)"
    return 0
  done <<<"$out"

  # 3. Running containers.
  if command -v docker >/dev/null 2>&1; then
    if systemctl is-active --quiet docker 2>/dev/null; then
      if ! pids=$(docker ps -q 2>/dev/null); then
        ACTIVITY_DETAIL="docker ps failed"
        return 0
      fi
      if [ -n "$pids" ]; then
        ACTIVITY=busy
        ACTIVITY_DETAIL="running docker container"
        return 0
      fi
    fi
  fi

  # 4. TCP listeners owned by the workstation user. A listener is exempt only
  #    when process, exact port and loopback address all match known idle
  #    infrastructure: Harness bun on 127.0.0.1:4317, the browse relay
  #    `browse serve`, or the SSH relay on 127.0.0.1:19988. Everything else is
  #    a dev service.
  if command -v ss >/dev/null 2>&1; then
    if ! out=$(ss -ltnpH 2>/dev/null); then
      ACTIVITY_DETAIL="ss failed"
      return 0
    fi
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      addr=$(printf '%s\n' "$line" | awk '{print $4}')
      port=${addr##*:}
      host=${addr%:*}
      case $host in
        \[*\])
          host=${host#\[}
          host=${host%\]}
          ;;
      esac
      case $port in
        ''|*[!0-9]*)
          ACTIVITY_DETAIL="listener with unknown port"
          return 0
          ;;
      esac
      pids=$(printf '%s\n' "$line" | grep -o 'pid=[0-9][0-9]*' | cut -d= -f2 | sort -u || true)
      if [ -z "$pids" ]; then
        ACTIVITY_DETAIL="listener on port $port without process info"
        return 0
      fi
      for pid in $pids; do
        owner=$(ps -o user= -p "$pid" 2>/dev/null | tr -d ' ' || true)
        if [ -z "$owner" ]; then
          ACTIVITY_DETAIL="listener on port $port has unknown owner"
          return 0
        fi
        [ "$owner" = "$user" ] || continue
        comm=$(ps -o comm= -p "$pid" 2>/dev/null | tr -d ' ' || true)
        args=$(ps -o args= -p "$pid" 2>/dev/null || true)
        if is_loopback_host "$host" && [ "$port" = 4317 ] && [ "$comm" = bun ] &&
          is_harness_bun "$args"; then
          continue
        fi
        if is_loopback_host "$host" && [ "$port" = 19988 ]; then
          case $comm in
            sshd|ssh) continue ;;
            browse)
              case $args in
                *"browse serve"*) continue ;;
              esac
              ;;
          esac
        fi
        ACTIVITY=busy
        ACTIVITY_DETAIL="listening dev service: port $port ($comm, PID $pid)"
        return 0
      done
    done <<<"$out"
  else
    ACTIVITY_DETAIL="ss missing"
    return 0
  fi
  if [ -z "$home" ]; then
    ACTIVITY_DETAIL="workstation home unknown"
    return 0
  fi
  ACTIVITY=idle
  ACTIVITY_DETAIL="no sessions, jobs, containers or dev listeners"
}

read_last_busy() {
  local v
  v=$(read_state last-busy)
  if is_pos_int "$v"; then
    printf '%s' "$v"
  fi
}

write_last_busy() {
  write_state last-busy "$1"
}

cmd_check() {
  local now boot prev_boot last effective decision
  now=$(date +%s)
  check_identity
  detect_activity
  boot=$(current_boot_id) || boot=""
  prev_boot=$(read_state boot-id)
  last=$(read_last_busy)
  printf 'host: %s (%s)\n' "$IDENTITY" "$IDENTITY_DETAIL"
  printf 'activity: %s (%s)\n' "$ACTIVITY" "$ACTIVITY_DETAIL"
  printf 'now: %s\n' "$now"
  if [ -z "$boot" ]; then
    printf 'boot: unknown (cannot read boot id; decision keep)\n'
    effective=""
    decision=keep
  elif [ "$prev_boot" != "$boot" ]; then
    printf 'boot: new (last-busy resets on the next run; decision keep)\n'
    effective=""
    decision=keep
  else
    printf 'boot: current\n'
    effective=$last
    if [ -z "$effective" ]; then
      decision=keep
    else
      decision=$(decide_value "$now" "$effective" "$ACTIVITY")
    fi
  fi
  printf 'last_busy: %s (recorded %s)\n' "${effective:-none}" "${last:-none}"
  if [ -z "$effective" ]; then
    printf 'decision: keep (no last-busy for this boot yet)\n'
  else
    printf 'decision: %s\n' "$decision"
  fi
  return 0
}

cmd_run() {
  local now boot prev_boot last decision live recorded
  now=$(date +%s)
  check_identity
  if [ "$IDENTITY" != ok ]; then
    say "keep: host identity not opted-in ($IDENTITY: $IDENTITY_DETAIL)"
    log_line "keep: host identity not opted-in ($IDENTITY)"
    return 0
  fi

  boot=$(current_boot_id) || boot=""
  if [ -z "$boot" ]; then
    say "keep: cannot read boot id"
    log_line "keep: cannot read boot id"
    return 0
  fi
  prev_boot=$(read_state boot-id)
  if [ "$prev_boot" != "$boot" ]; then
    # Write last-busy before boot-id so a failure between the two writes leaves
    # the next run seeing a new boot (and keeping) instead of pairing the new
    # boot-id with a stale last-busy from a previous boot.
    if ! write_last_busy "$now" || ! write_state boot-id "$boot"; then
      say "keep: new boot, but state is not writable"
      log_line "keep: new boot, state not writable"
      return 0
    fi
    say "keep: new boot recorded; last_busy reset to $now"
    log_line "keep: new boot recorded; last_busy reset"
    return 0
  fi

  detect_activity
  if [ "$ACTIVITY" != idle ]; then
    if ! write_last_busy "$now"; then
      say "keep: activity=$ACTIVITY but last-busy state is not writable ($ACTIVITY_DETAIL)"
      return 0
    fi
    say "keep: activity=$ACTIVITY ($ACTIVITY_DETAIL); last_busy=$now"
    return 0
  fi
  last=$(read_last_busy)
  if [ -z "$last" ]; then
    if write_last_busy "$now"; then
      say "keep: first idle observation; last_busy=$now"
    else
      say "keep: idle but last-busy state is not writable"
    fi
    return 0
  fi
  decision=$(decide_value "$now" "$last" "$ACTIVITY")
  if [ "$decision" != stop ]; then
    say "keep: idle for $((now - last))s (need ${IDLE_SECS}s)"
    return 0
  fi

  # Re-check identity and activity immediately before poweroff.
  check_identity
  if [ "$IDENTITY" != ok ]; then
    say "keep: identity changed before poweroff ($IDENTITY: $IDENTITY_DETAIL)"
    return 0
  fi
  detect_activity
  if [ "$ACTIVITY" != idle ]; then
    write_last_busy "$(date +%s)" >/dev/null 2>&1 || true
    say "keep: activity changed before poweroff ($ACTIVITY: $ACTIVITY_DETAIL)"
    log_line "keep: activity changed before poweroff ($ACTIVITY)"
    return 0
  fi
  live=$(imds_get instance-id) || live=""
  recorded=$(tr -d ' \t\r\n' <"$ID_FILE" 2>/dev/null) || recorded=""
  if [ -z "$live" ] || [ "$live" != "$recorded" ]; then
    say "keep: live identity no longer matches before poweroff"
    return 0
  fi
  say "stop: idle for $((now - last))s on $live; powering off"
  log_line "stop: idle for $((now - last))s on $live; powering off"
  systemctl poweroff
}

case ${1:-} in
  '')
    printf 'keep\n'
    exit 0
    ;;
  decide)
    shift
    printf '%s\n' "$(decide_value "$@")"
    exit 0
    ;;
  check)
    shift
    [ $# -eq 0 ] || { printf 'ec2-idle.sh: check takes no arguments\n' >&2; exit 2; }
    cmd_check
    exit 0
    ;;
  run)
    shift
    [ $# -eq 0 ] || { printf 'ec2-idle.sh: run takes no arguments\n' >&2; exit 2; }
    cmd_run
    exit 0
    ;;
  -h|--help)
    printf 'usage: %s decide NOW LAST_BUSY ACTIVITY | check | run\n' "${0##*/}"
    exit 0
    ;;
  *)
    printf 'usage: %s decide NOW LAST_BUSY ACTIVITY | check | run\n' "${0##*/}" >&2
    exit 2
    ;;
esac
