#!/usr/bin/env bash
# vm-up.sh — keep the agent VM and everything around it working, with no
# manual steps. Run by the io.mac-bootstrap.vm-up login agent (KeepAlive
# restarts it on exit), or by hand from `den vm`.
#
# What it keeps true:
#   VM           Running; a stopped VM is started at most once per backoff
#                window (10s, 1m, 10m, 1h), a missing instance is rebuilt with
#                the vm phase at most once an hour. Never a bare
#                `limactl start` on a missing instance: Lima would create a
#                default VM with the home folder mounted.
#   browse relay 127.0.0.1:19988 answers on the Mac, else `browse serve` (PID
#                tracked, one try a minute). When the EC2 bridge marker is
#                enabled, the Mac relay yields to the EC2 local forward.
#   tunnel       `rex -S vm forward new -R 19988...` in the foreground; every
#                minute the relay is probed inside the guest too, and the
#                script exits so launchd rebuilds a dead tunnel. For EC2 the
#                opt-in bridge runs `ssh -N -L 127.0.0.1:19988:127.0.0.1:19988
#                den-ec2`, so the Mac browser reaches the EC2 browse relay.
#   rex link     `rex -S vm events` watches the VM Rex connection; a drop wakes
#                the watch loop within seconds, and reconnect runs a heal pass
#                at once (60 s poll stays as a backstop).
#   heal         every 5 min (and at once on Rex reconnect): copy the API keys
#                and relay token when their hash changed, then run
#                guest-heal.sh in the guest.
#   code bridge  the guest appends an absolute path to a request file; this
#                opens VS Code on the Mac at that folder over Remote-SSH,
#                resuming at a persisted byte offset, one open per path per
#                10s, at most 5 a minute.
#
# State: $VM_UP_STATE_DIR (default ~/.local/state/rex-vm).
# Modes: (none) everything; --step one VM step; --heal one heal pass (its
# exit code); --open-line PATH one bridge request.
# Test seams: VM_UP_ONCE, VM_UP_WAIT, VM_UP_BOOTSTRAP, VM_UP_STATE_DIR, REX_CLI,
#             VM_UP_SESSION_TIMEOUT, VM_UP_RECHECK_WAIT, VM_UP_EVENTS.
set -u

VM="${AGENT_VM:-agent}"
PORT=19988
WAIT="${VM_UP_WAIT:-300}"
TUNNEL="${DEN_BROWSE_TUNNEL:-1}"
EVENTS="${VM_UP_EVENTS:-1}"
BRIDGE_LIMIT=5
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEN_ROOT="$(cd "$HERE/.." && pwd)"
STATE="${VM_UP_STATE_DIR:-$HOME/.local/state/rex-vm}"
BOOTSTRAP="${VM_UP_BOOTSTRAP:-$DEN_ROOT/bin/den up}"
BROWSE="$HOME/.local/bin/browse"
REX_CLI="${REX_CLI:-$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex}"
SSH_CFG="$HOME/.lima/$VM/ssh.config"
EC2_SSH="${DEN_EC2_SSH_HOST:-den-ec2}"
EC2_MAC_PORT="${DEN_EC2_MAC_PORT:-43226}"
EC2_SSM_PID_FILE="${DEN_DESKTOP_STATE_DIR:-${DEN_STATE_DIR:-$HOME/.local/state/den}/desktop}/ssm.pid"
EC2_MARKER="$STATE/ec2-bridge.enabled"
# launchd gives a bare PATH; Homebrew goes AFTER the caller's PATH so a
# caller's (or a test's) commands win.
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin"

mkdir -p "$STATE" 2>/dev/null || true

log() { printf '%s vm-up: %s\n' "$(date '+%F %T')" "$*"; }

HAVE_PERL=0
if command -v perl >/dev/null 2>&1; then
  HAVE_PERL=1
fi

# Bound an external call with SIGALRM and kill its whole process group on
# timeout: a killed child can otherwise leave a descendant holding the
# caller's pipe open forever. Without perl, run it plainly.
to_run() { # to_run SECONDS CMD...
  local secs=${1:-30}
  if [ $# -gt 0 ]; then
    shift
  fi
  if [ "$HAVE_PERL" = 1 ]; then
    perl -e '
      my $secs = shift;
      my $pid = fork();
      exit 127 unless defined $pid;
      if ($pid == 0) { setpgrp(0, 0); exec @ARGV; exit 127; }
      $SIG{ALRM} = sub {
        kill "TERM", -$pid;
        $SIG{ALRM} = sub { kill "KILL", -$pid; exit 124 };
        alarm 2;
        waitpid($pid, 0);
        exit 124;
      };
      alarm $secs;
      waitpid($pid, 0);
      alarm 0;
      my $st = $?;
      exit(($st & 127) ? 128 + ($st & 127) : ($st >> 8));
    ' "$secs" "$@"
  else
    "$@"
  fi
}

state_get() {
  local v=""
  if [ -f "$STATE/$1" ]; then
    v=$(cat "$STATE/$1" 2>/dev/null) || v=""
  fi
  printf '%s' "$v"
}
state_set() { printf '%s' "${2:-}" >"$STATE/$1" 2>/dev/null || true; }

vm_status() {
  local s=""
  s=$(to_run 15 limactl list "$VM" --format '{{.Status}}' 2>/dev/null | tr -d '\r' | head -n 1) || s=""
  printf '%s' "${s:-}"
}

# One bad answer ("Broken" while the host agent stalls, or empty) is often
# a false alarm that clears in seconds. Ask again before the caller acts.
# Sets CONFIRMED_STATUS (not a subshell: the log line must reach the log).
confirm_status() {
  local s tries=0 seen
  s=$(vm_status)
  seen="${s:-<empty>}"
  while [ -z "$s" ] || [ "$s" = Broken ]; do
    [ "$tries" -ge 3 ] && break
    sleep "${VM_UP_RECHECK_WAIT:-10}"
    s=$(vm_status)
    seen="$seen, ${s:-<empty>}"
    tries=$((tries + 1))
  done
  if [ "$tries" -gt 0 ]; then
    log "status check: answers [$seen] after $tries re-checks"
  fi
  CONFIRMED_STATUS=$s
}

relay_up() { to_run 10 curl --noproxy '*' -fsS -m 3 "http://127.0.0.1:$PORT/version" >/dev/null 2>&1; }
guest_relay_up() {
  to_run 20 limactl shell "$VM" -- curl --noproxy '*' -fsS -m 3 "http://127.0.0.1:$PORT/version" >/dev/null 2>&1
}

next_backoff() {
  case ${1:-10} in
    10) printf 60 ;;
    60) printf 600 ;;
    600) printf 3600 ;;
    *) printf 3600 ;;
  esac
}

# ── VM ───────────────────────────────────────────────────────────────
bootstrap_vm() {
  if [ "$BOOTSTRAP" = "${BOOTSTRAP%% *}" ]; then
    to_run 3600 "$BOOTSTRAP" --only=vm
  else
    # shellcheck disable=SC2086  # BOOTSTRAP is a command line, not one path.
    to_run 3600 $BOOTSTRAP --only=vm
  fi
}

# One step towards a running VM. Returns 0 only when it is Running.
vm_step() {
  local s now next backoff shown
  if ! command -v limactl >/dev/null 2>&1; then
    shown=$(state_get last-status)
    if [ "$shown" != no-limactl ]; then
      log "limactl is not installed; cannot manage $VM (brew install lima)"
    fi
    state_set last-status no-limactl
    return 1
  fi
  confirm_status
  s=$CONFIRMED_STATUS
  if [ "$s" = Running ]; then
    shown=$(state_get last-status)
    if [ "$shown" != Running ]; then
      log "VM $VM is Running"
    fi
    state_set last-status Running
    state_set down.next 0
    state_set down.backoff 10
    return 0
  fi

  if [ -z "$s" ]; then
    shown=$(state_get last-status)
    if [ "$shown" != missing ]; then
      log "instance $VM is missing"
    fi
    state_set last-status missing
    now=$(date +%s)
    next=$(state_get bootstrap.next)
    case ${next:-} in ''|*[!0-9]*) next=0 ;; esac
    if [ "$now" -lt "$next" ]; then
      shown=$(state_get bootstrap.logged)
      if [ "$shown" != "$next" ]; then
        log "rebuild of $VM backed off until the hour is up"
        state_set bootstrap.logged "$next"
      fi
      return 1
    fi
    state_set bootstrap.next "$((now + 3600))"
    log "rebuilding $VM with the vm phase"
    bootstrap_vm || log "the vm phase did not finish"
    return 1
  fi

  shown=$(state_get last-status)
  if [ "$shown" != "$s" ]; then
    log "VM $VM is $s"
  fi
  state_set last-status "$s"
  now=$(date +%s)
  next=$(state_get down.next)
  if [ -z "$next" ]; then
    next=$((now + WAIT))
    state_set down.backoff 10
  fi
  case $next in ''|*[!0-9]*) next=0 ;; esac
  if [ "$now" -lt "$next" ]; then
    return 1
  fi
  backoff=$(state_get down.backoff)
  case ${backoff:-} in ''|*[!0-9]*) backoff=10 ;; esac
  log "starting $VM (was $s); next try no sooner than ${backoff}s"
  state_set down.backoff "$(next_backoff "$backoff")"
  state_set down.next "$((now + backoff))"
  if to_run 660 limactl start "$VM" --tty=false --timeout 10m; then
    log "limactl start returned; waiting for the status to say Running"
  else
    log "limactl start failed; next try in ${backoff}s"
  fi
  return 1
}

ensure_vm() {
  until vm_step; do
    if [ -n "${VM_UP_ONCE:-}" ]; then
      return 0
    fi
    sleep 10
  done
}

# ── Relay ────────────────────────────────────────────────────────────
ensure_relay() {
  local pid now last
  # With the EC2 bridge enabled, the EC2 browse relay owns Mac port 19988
  # through `ssh -N -L`. Starting a local browse serve here would squat the
  # port and block that tunnel.
  if [ -f "$EC2_MARKER" ]; then
    return 1
  fi
  relay_up && return 0
  pid=$(state_get browse.pid)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    return 1
  fi
  now=$(date +%s)
  last=$(state_get browse.tried)
  case ${last:-} in ''|*[!0-9]*) last=0 ;; esac
  if [ "$((now - last))" -lt 60 ]; then
    return 1
  fi
  [ -x "$BROWSE" ] || return 1
  log "browse relay down; starting browse serve"
  nohup "$BROWSE" serve >>"$STATE/browse.log" 2>&1 &
  printf '%s' "$!" >"$STATE/browse.pid" 2>/dev/null || true
  state_set browse.tried "$now"
  return 0
}

# ── Heal ─────────────────────────────────────────────────────────────
hash_file() {
  local file=${1:-} out=""
  if command -v shasum >/dev/null 2>&1; then
    out=$(shasum -a 256 "$file" 2>/dev/null | cut -d' ' -f1)
  elif command -v sha256sum >/dev/null 2>&1; then
    out=$(sha256sum "$file" 2>/dev/null | cut -d' ' -f1)
  fi
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# sync_file SRC DEST: copy SRC to the guest's DEST (relative to its home)
# with mode 600, only when the content differs. An unreadable hash is a
# failure, not a "different content".
sync_file() {
  local src=$1 dest=$2 mine theirs
  [ -f "$src" ] || return 0
  mine=$(hash_file "$src") || {
    log "cannot hash $src; not syncing $dest"
    return 1
  }
  # shellcheck disable=SC2016  # expanded by the guest's bash.
  theirs=$(to_run 20 limactl shell "$VM" -- bash -c 'sha256sum "$HOME/$1" 2>/dev/null | cut -d" " -f1' _ "$dest" 2>/dev/null |
    tr -d '\r' | head -n 1) || theirs=""
  [ "$mine" = "$theirs" ] && return 0
  # shellcheck disable=SC2016
  to_run 20 limactl shell "$VM" -- bash -c 'mkdir -p "$HOME/$(dirname "$1")" && chmod 700 "$HOME/$(dirname "$1")"' _ "$dest" >/dev/null 2>&1 || true
  if to_run 60 limactl copy "$src" "$VM:$dest"; then
    # shellcheck disable=SC2016
    to_run 20 limactl shell "$VM" -- bash -c 'chmod 600 "$HOME/$1"' _ "$dest" >/dev/null 2>&1 || true
    log "synced $dest into $VM"
  else
    log "copy of $dest failed"
    return 1
  fi
}

heal() {
  local rc=0
  if [ "$(vm_status)" != Running ]; then
    log "heal skipped: $VM is not Running"
    return 0
  fi
  sync_file "$HOME/.config/zsh/.api-keys.zsh" ".config/zsh/.api-keys.zsh" || rc=1
  sync_file "$HOME/.local/share/browse/relay-token" ".local/share/browse/relay-token" || rc=1
  # 660s: the browse install inside the guest gets 600s of its own, so the
  # pass that carries it must outlast that bound.
  if ! to_run 660 limactl shell "$VM" -- bash -s <"$HERE/guest-heal.sh"; then
    log "guest heal failed"
    rc=1
  fi
  return "$rc"
}

# ── Code bridge ──────────────────────────────────────────────────────
recent_opens() {
  local now cutoff n=0 t
  now=$(date +%s)
  cutoff=$((now - 60))
  if [ ! -f "$STATE/open-line.log" ]; then
    printf 0
    return 0
  fi
  while IFS= read -r t; do
    case $t in ''|*[!0-9]*) continue ;; esac
    if [ "$t" -ge "$cutoff" ]; then
      n=$((n + 1))
    fi
  done <"$STATE/open-line.log"
  awk -v c="$cutoff" '$1 >= c' "$STATE/open-line.log" >"$STATE/open-line.log.tmp" 2>/dev/null &&
    mv "$STATE/open-line.log.tmp" "$STATE/open-line.log" 2>/dev/null || true
  printf '%s' "$n"
}

# open_line PATH: the one thing the guest may ask the Mac to do.
open_line() {
  local p=${1:-} alias=${2:-lima-$VM} enc="" now last last_t last_p
  if [ -z "$p" ]; then
    log "refused code request: empty path"
    return 1
  fi
  if [ "${p#/}" = "$p" ]; then
    log "refused code request: not an absolute path: ${p:0:80}"
    return 1
  fi
  if [ "${#p}" -gt 1024 ] || printf '%s' "$p" | LC_ALL=C grep -q '[[:cntrl:]]'; then
    log "refused code request: ${p:0:80}"
    return 1
  fi
  now=$(date +%s)
  last=$(state_get open-line.last)
  case $last in
    *' '*)
      last_t=${last%% *}
      last_p=${last#* }
      ;;
    *) last_t=0 last_p="" ;;
  esac
  case ${last_t:-} in ''|*[!0-9]*) last_t=0 ;; esac
  if [ "$p" = "$last_p" ] && [ "$((now - last_t))" -le 10 ]; then
    log "rejected duplicate code request: ${p:0:80}"
    return 1
  fi
  if [ "$(recent_opens)" -ge "$BRIDGE_LIMIT" ]; then
    log "rejected code request over ${BRIDGE_LIMIT}/minute: ${p:0:80}"
    return 1
  fi
  if ! command -v code >/dev/null 2>&1; then
    log "refused code request: the code CLI is not on PATH"
    return 1
  fi
  state_set open-line.last "$now $p"
  printf '%s\n' "$now" >>"$STATE/open-line.log" 2>/dev/null || true
  enc=$(printf '%s' "$p" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/#/%23/g' -e 's/?/%3F/g')
  # </dev/null: code would otherwise inherit the request stream as stdin and
  # eat the requests behind this one. Backgrounded so a slow launch never
  # stalls the bridge; the caller waits for it.
  code --folder-uri "vscode-remote://ssh-remote+$alias$enc" </dev/null >/dev/null 2>&1 &
  log "opened VS Code on $p ($alias)"
}

open_bridge() {
  local off line size sleep_pid=""
  trap '[ -n "${sleep_pid:-}" ] && kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT EXIT
  while :; do
    if [ "$(vm_status)" = Running ] && [ -f "$SSH_CFG" ]; then
      if [ ! -f "$STATE/bridge.offset" ]; then
        # First run: start at the end of the inbox, never replay old requests.
        # shellcheck disable=SC2016
        size=$(to_run 15 limactl shell "$VM" -- bash -c 'stat -c %s "$HOME/.local/state/vm-open/requests" 2>/dev/null || echo 0' 2>/dev/null |
          tr -d '\r' | head -n 1) || size=0
        case ${size:-} in ''|*[!0-9]*) size=0 ;; esac
        state_set bridge.offset "$size"
      fi
      off=$(state_get bridge.offset)
      case ${off:-} in ''|*[!0-9]*) off=0 ;; esac
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        open_line "$line" || true
        # wc -c counts bytes, so the offset survives a UTF-8 path.
        off=$((off + $(printf '%s' "$line" | wc -c | tr -d ' ') + 1))
        state_set bridge.offset "$off"
      done < <(ssh -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ConnectTimeout=10 \
        -F "$SSH_CFG" "lima-$VM" "tail -c +$((off + 1)) -F \"\$HOME/.local/state/vm-open/requests\"" 2>/dev/null)
    fi
    sleep 10 &
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null || true
    sleep_pid=""
  done
}

# ── EC2 bridge (opt-in marker: ~/.local/state/rex-vm/ec2-bridge.enabled) ──
# The EC2 workstation is never started or managed here. When the marker
# exists (den vm up ec2 --bridge), the Mac opens connections to EC2 over
# `ssh den-ec2` (SSM tunnel in Lima): a local forward from Mac 19988 to the
# EC2 browse relay for the paired browser and a code . request stream that
# opens VS Code. It also runs ec2-port-mirror.sh, an event-driven port mirror
# driven by Rex ports_changed events: EC2 dev ports 1024-9999 are forwarded to
# the Mac, skipping 19988 and any port with a busy local listener. No agent
# forwarding, no public ports, no credential files copied. With no marker this
# loop only tests for the file every 10 s and writes nothing.
ec2_watch_loop() {
  local fifo="$STATE/ec2-bridge.fifo" ssh_pid="" marker_pid="" sleep_pid="" off size line shim_line
  trap '[ -n "${ssh_pid:-}" ] && kill "$ssh_pid" 2>/dev/null || true; [ -n "${marker_pid:-}" ] && kill "$marker_pid" 2>/dev/null || true; [ -n "${sleep_pid:-}" ] && kill "$sleep_pid" 2>/dev/null || true; rm -f "$fifo"; exit 0' TERM INT EXIT
  rm -f "$fifo"
  mkfifo "$fifo" 2>/dev/null || { log "ec2: mkfifo failed"; return 1; }
  while [ -f "$EC2_MARKER" ]; do
    if [ ! -f "$STATE/ec2-bridge.offset" ]; then
      # shellcheck disable=SC2016  # expanded in the EC2 guest.
      size=$(to_run 15 ssh -o BatchMode=yes -o ConnectTimeout=8 -o ForwardAgent=no "$EC2_SSH" \
        'stat -c %s "$HOME/.local/state/vm-open/requests" 2>/dev/null || echo 0' 2>/dev/null |
        tr -d '\r' | head -n 1) || size=0
      case ${size:-} in ''|*[!0-9]*) size=0 ;; esac
      state_set ec2-bridge.offset "$size"
    fi
    off=$(state_get ec2-bridge.offset)
    case ${off:-} in ''|*[!0-9]*) off=0 ;; esac
    # Repair the EC2 code shim on each (re)connect; failure only logs.
    shim_line=$(to_run 20 bash "$HERE/ec2-code-shim-sync.sh" "$EC2_SSH" 2>&1) || true
    shim_line=$(printf '%s\n' "$shim_line" | tr -d '\r' | awk 'NF { print; exit }')
    log "ec2: ${shim_line:-code shim sync failed}"
    # shellcheck disable=SC2016  # expanded in the EC2 guest.
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
      -o ForwardAgent=no "$EC2_SSH" "tail -c +$((off + 1)) -F \"\$HOME/.local/state/vm-open/requests\"" \
      >"$fifo" 2>/dev/null &
    ssh_pid=$!
    exec 3<"$fifo"
    # Blocking read keeps a request split by a stall whole; Bash 3.2's -t
    # discards the prefix. A sleeping child ends that read when the marker
    # goes away, so opt-out does not hang or leave children behind.
    (
      sp=""
      trap 'kill "${sp:-}" 2>/dev/null || true; exit 0' TERM INT
      while [ -f "$EC2_MARKER" ]; do
        sleep 1 &
        sp=$!
        wait "$sp" 2>/dev/null || true
        sp=""
      done
      kill "$ssh_pid" 2>/dev/null || true
    ) &
    marker_pid=$!
    while IFS= read -r line <&3; do
      [ -f "$EC2_MARKER" ] || break
      [ -n "$line" ] || continue
      open_line "$line" "$EC2_SSH" || true
      off=$((off + $(printf '%s' "$line" | wc -c | tr -d ' ') + 1))
      state_set ec2-bridge.offset "$off"
    done
    kill "$marker_pid" 2>/dev/null || true
    wait "$marker_pid" 2>/dev/null || true
    marker_pid=""
    exec 3<&-
    kill "$ssh_pid" 2>/dev/null || true
    wait "$ssh_pid" 2>/dev/null || true
    ssh_pid=""
    [ -f "$EC2_MARKER" ] || break
    sleep 5 &
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null || true
    sleep_pid=""
  done
  rm -f "$fifo"
}

# The local forward needs Mac loopback port 19988 free. A `browse serve`
# started by browse mcp or an earlier vm-up run may hold it. Kill only a
# process owned by this user whose command is `browse serve`; an unrelated
# listener is left alone and the SSH forward fails closed with
# ExitOnForwardFailure.
ec2_release_local_relay() {
  local pids pid cmd killed=0
  pids=$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null || true)
  for pid in $pids; do
    cmd=$(ps -ww -o command= -p "$pid" 2>/dev/null) || continue
    case $cmd in
      *"browse serve"*)
        kill "$pid" 2>/dev/null || true
        killed=1
        ;;
    esac
  done
  pid=$(state_get browse.pid)
  case ${pid:-} in
    ''|*[!0-9]*) ;;
    *)
      if kill -0 "$pid" 2>/dev/null; then
        cmd=$(ps -ww -o command= -p "$pid" 2>/dev/null) || cmd=""
        case $cmd in
          *"browse serve"*)
            kill "$pid" 2>/dev/null || true
            killed=1
            ;;
        esac
      fi
      ;;
  esac
  if [ "$killed" = 1 ]; then
    sleep 1
  fi
}

# Read KEY from the Mac link.env as data (never sourced): vm-up runs under
# launchd, so env vars are usually unset. The last matching line wins.
den_link_env_get() {
  local file="${DEN_EC2_LINK_ENV:-$HOME/.config/den/link.env}"
  local line key val found=""
  if [ -r "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      line=${line#"${line%%[![:space:]]*}"}
      case $line in ''|'#'*) continue ;; *=*) ;; *) continue ;; esac
      key=${line%%=*}
      [ "$key" = "$1" ] || continue
      val=${line#*=}
      case $val in
        \"*\") val=${val#\"}; val=${val%\"} ;;
        \'*\') val=${val#\'}; val=${val%\'} ;;
      esac
      found=$val
    done <"$file"
  fi
  printf '%s' "$found"
}

ec2_access_mode() {
  local mode
  if [ -n "${DEN_EC2_ACCESS:-}" ]; then
    printf '%s' "$DEN_EC2_ACCESS"
    return 0
  fi
  mode=$(den_link_env_get DEN_EC2_ACCESS)
  printf '%s' "${mode:-lima}"
}

ec2_sso_profile() {
  if [ -n "${DEN_AWS_PROFILE:-}" ]; then
    printf '%s' "$DEN_AWS_PROFILE"
  else
    den_link_env_get DEN_AWS_PROFILE
  fi
}

# True when the local SSM tunnel answers with an SSH banner within 5 s.
# A raw TCP banner read needs no ControlMaster or secrets; to_run bounds it.
ec2_fast_probe() {
  # shellcheck disable=SC2016  # Perl snippet is single-quoted on purpose.
  to_run 5 perl -MIO::Socket::INET -e '
    my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => $ARGV[0],
      Proto => "tcp", Timeout => 3) or exit 1;
    my $buf = "";
    while (length($buf) < 7) {
      my $n = sysread($s, $buf, 7 - length($buf), length($buf));
      exit 1 unless defined $n && $n > 0;
    }
    exit($buf eq "SSH-2.0" ? 0 : 1);
  ' "$EC2_MAC_PORT" >/dev/null 2>&1
}

# True only when ssm.pid names a process that is not running. A missing or
# unreadable file is not proof (the tunnel may not be den-owned): the banner
# probe decides then.
ec2_ssm_pid_dead() {
  local pid=""
  [ -f "$EC2_SSM_PID_FILE" ] && [ ! -L "$EC2_SSM_PID_FILE" ] && [ -r "$EC2_SSM_PID_FILE" ] || return 1
  pid=$(head -n 1 "$EC2_SSM_PID_FILE" 2>/dev/null | tr -d '[:space:]') || pid=""
  case $pid in ''|*[!0-9]*) return 1 ;; esac
  [ "$pid" -gt 1 ] || return 1
  ! kill -0 "$pid" 2>/dev/null
}

# True when the profile's AWS calls fail because the SSO token expired.
ec2_sso_expired() {
  local out="" rc=0
  out=$(to_run 20 aws sts get-caller-identity --profile "$1" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] && return 1
  printf '%s' "$out" | grep -qiE 'Token has expired|Error loading SSO Token|SSO session|refresh failed'
}

# Resolve bun without relying on the launchd PATH.
ec2_sso_bun() {
  local c bun
  if [ -n "${DEN_BUN:-}" ]; then
    printf '%s' "$DEN_BUN"
    return 0
  fi
  if c=$(command -v bun 2>/dev/null) && [ -n "$c" ]; then
    printf '%s' "$c"
    return 0
  fi
  c="$HOME/.local/share/mise/shims/bun"
  if [ -x "$c" ]; then
    printf '%s' "$c"
    return 0
  fi
  c=""
  for bun in "$HOME"/.local/share/mise/installs/bun/*/bin/bun; do
    if [ -x "$bun" ]; then c=$bun; fi
  done
  if [ -n "$c" ]; then
    printf '%s' "$c"
    return 0
  fi
  return 1
}

# One SSO login attempt. Sets EC2_SSO_RENEW_MSG; returns 0 ok, 1 failed, 2 unavailable.
ec2_sso_renew() {
  local profile="$1" script bun rc=0
  script="${DEN_SSO_LOGIN:-$HOME/.agents/skills/aws-sso-login/scripts/login.ts}"
  bun=$(ec2_sso_bun) || bun=""
  if [ -z "$bun" ] || [ ! -x "$bun" ]; then
    EC2_SSO_RENEW_MSG="bun missing"
    return 2
  fi
  if [ ! -f "$script" ]; then
    EC2_SSO_RENEW_MSG="login script missing: $script"
    return 2
  fi
  to_run 200 "$bun" "$script" --profile "$profile" --timeout 180 >>"$STATE/ec2-bridge.log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    return 0
  fi
  if [ "$rc" -eq 124 ]; then
    EC2_SSO_RENEW_MSG="timeout"
  else
    EC2_SSO_RENEW_MSG="exit $rc"
  fi
  return 1
}

ec2_notify_renew() {
  to_run 10 osascript -e 'display notification "AWS SSO expired. Run: aws sso login, then den desktop up." with title "Den EC2"' >/dev/null 2>&1 || true
}

ec2_bridge_loop() {
  local tunnel_pid="" watch_pid="" ports_pid="" sleep_pid="" tunnel_next=0 ports_next=0 now was_enabled=0
  local probe_fail=0 probe_next=0 heal_next=0 rc=0 profile="" fail_reason=""
  local renew_next=0 renew_notified=0
  local ports_host="${DEN_EC2_REX_HOST:-$EC2_SSH}"
  trap '[ -n "${watch_pid:-}" ] && kill "$watch_pid" 2>/dev/null || true; [ -n "${tunnel_pid:-}" ] && kill "$tunnel_pid" 2>/dev/null || true; if [ -n "${ports_pid:-}" ]; then kill "$ports_pid" 2>/dev/null || true; wait "$ports_pid" 2>/dev/null || true; fi; [ -n "${sleep_pid:-}" ] && kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT EXIT
  while :; do
    if [ -f "$EC2_MARKER" ]; then
      was_enabled=1
      now=$(date +%s)
      if [ -z "$tunnel_pid" ] || ! kill -0 "$tunnel_pid" 2>/dev/null; then
        tunnel_pid=""
        if [ "$now" -ge "$tunnel_next" ]; then
          ec2_release_local_relay
          ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
            -o ForwardAgent=no -o ExitOnForwardFailure=yes -o ControlMaster=no -o ControlPath=none -N \
            -L "127.0.0.1:$PORT:127.0.0.1:$PORT" "$EC2_SSH" \
            >>"$STATE/ec2-bridge.log" 2>&1 &
          tunnel_pid=$!
          log "ec2: browse local forward requested (Mac 127.0.0.1:$PORT -> EC2 127.0.0.1:$PORT via $EC2_SSH)"
          tunnel_next=$((now + 60))
        fi
      fi
      if [ "$(ec2_access_mode)" = mac-ssm ] && [ "$now" -ge "$probe_next" ]; then
        probe_next=$((now + 5))
        fail_reason=""
        if ec2_ssm_pid_dead; then
          fail_reason="plugin exited"
        elif ec2_fast_probe; then
          probe_fail=0
          renew_next=0
          renew_notified=0
        else
          probe_fail=$((probe_fail + 1))
          if [ "$probe_fail" -ge 2 ]; then
            fail_reason="banner fail x$probe_fail"
          fi
        fi
        if [ -n "$fail_reason" ] && [ "$now" -ge "$heal_next" ]; then
          log "ec2: tunnel heal: start ($fail_reason)"
          rc=0
          to_run 120 "$DEN_ROOT/bin/den" desktop up >>"$STATE/ec2-bridge.log" 2>&1 || rc=$?
          if [ "$rc" -eq 0 ]; then
            log "ec2: tunnel heal: ok"
            probe_fail=0
            heal_next=0
            renew_next=0
            renew_notified=0
            if [ -n "$tunnel_pid" ]; then
              kill "$tunnel_pid" 2>/dev/null || true
              wait "$tunnel_pid" 2>/dev/null || true
              tunnel_pid=""
            fi
            tunnel_next=0
          else
            log "ec2: tunnel heal: failed (exit $rc)"
            heal_next=$(( $(date +%s) + 300 ))
            profile=$(ec2_sso_profile)
            if [ -n "$profile" ] && [ "$now" -ge "$renew_next" ] && ec2_sso_expired "$profile"; then
              ec2_sso_renew "$profile"
              rc=$?
              if [ "$rc" -eq 0 ]; then
                log "ec2: sso renew: ok"
                heal_next=0
                probe_next=0
                renew_next=0
                renew_notified=0
              else
                if [ "$rc" -eq 2 ]; then
                  log "ec2: sso renew: unavailable ($EC2_SSO_RENEW_MSG)"
                else
                  log "ec2: sso renew: failed ($EC2_SSO_RENEW_MSG)"
                fi
                renew_next=$(( $(date +%s) + 3600 ))
                if [ "$renew_notified" = 0 ]; then
                  renew_notified=1
                  ec2_notify_renew
                fi
              fi
            fi
          fi
        fi
      fi
      if [ -z "$watch_pid" ] || ! kill -0 "$watch_pid" 2>/dev/null; then
        ec2_watch_loop &
        watch_pid=$!
      fi
      if [ -n "$ports_pid" ] && ! kill -0 "$ports_pid" 2>/dev/null; then
        wait "$ports_pid" 2>/dev/null || true
        ports_pid=""
        ports_next=$((now + 60))
        log "ec2: port mirror exited; restart no sooner than 60s"
      fi
      if [ -z "$ports_pid" ] && [ "$now" -ge "$ports_next" ]; then
        if [ ! -x "$HERE/ec2-port-mirror.sh" ] || [ ! -x "$REX_CLI" ] || ! command -v jq >/dev/null 2>&1; then
          if [ "$(state_get ec2-ports.warned)" != 1 ]; then
            log "ec2: port mirror not started: jq, REX_CLI, or ec2-port-mirror.sh missing"
            state_set ec2-ports.warned 1
          fi
        else
          DEN_EC2_REX_HOST="$ports_host" EC2_SSH="$EC2_SSH" \
            VM_UP_STATE_DIR="$STATE" REX_CLI="$REX_CLI" \
            "$HERE/ec2-port-mirror.sh" </dev/null >>"$STATE/ec2-port-mirror.log" 2>&1 &
          ports_pid=$!
          ports_next=$((now + 60))
          log "ec2: port mirror started"
        fi
      fi
    elif [ "$was_enabled" = 1 ]; then
      was_enabled=0
      if [ -n "$watch_pid" ]; then
        kill "$watch_pid" 2>/dev/null || true
        wait "$watch_pid" 2>/dev/null || true
        watch_pid=""
      fi
      if [ -n "$tunnel_pid" ]; then
        kill "$tunnel_pid" 2>/dev/null || true
        wait "$tunnel_pid" 2>/dev/null || true
        tunnel_pid=""
        log "ec2: bridge stopped"
      fi
      if [ -n "$ports_pid" ]; then
        kill "$ports_pid" 2>/dev/null || true
        wait "$ports_pid" 2>/dev/null || true
        ports_pid=""
        log "ec2: port mirror stopped"
      fi
      tunnel_next=0
      ports_next=0
      probe_fail=0
      heal_next=0
      renew_next=0
      renew_notified=0
      state_set ec2-ports.warned ""
    fi
    if [ "$(ec2_access_mode)" = mac-ssm ]; then
      sleep 5 &
    else
      sleep 10 &
    fi
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null || true
    sleep_pid=""
  done
}

# ── Loops ────────────────────────────────────────────────────────────
wake_watch() {
  local pid=${1:-}
  [ -n "$pid" ] || pid=$(state_get watch.pid)
  [ -n "$pid" ] && kill -USR1 "$pid" 2>/dev/null || true
}

watch_events() {
  local watch_pid=${1:-} backoff=5 sleep_for=5 events_pid="" sleep_pid="" prev=""
  trap '[ -n "${events_pid:-}" ] && kill "$events_pid" 2>/dev/null || true; [ -n "${sleep_pid:-}" ] && kill "$sleep_pid" 2>/dev/null || true; state_set events.pid ""; exit 0' TERM INT EXIT
  while :; do
    if to_run 15 "$REX_CLI" -S vm whoami --json >/dev/null 2>&1; then
      prev=$(state_get rex-link)
      state_set rex-link up
      backoff=5
      if [ "$prev" = down ]; then
        log "rex link up"
        state_set heal-now 1
        wake_watch "$watch_pid"
      fi
      "$REX_CLI" -S vm events --json >/dev/null 2>&1 &
      events_pid=$!
      state_set events.pid "$events_pid"
      wait "$events_pid" 2>/dev/null || true
      events_pid=""
      state_set events.pid ""
      if [ "$(state_get rex-link)" != down ]; then
        log "rex link down"
      fi
      state_set rex-link down
      wake_watch "$watch_pid"
      sleep_for=5
      backoff=10
    else
      if [ "$(state_get rex-link)" != down ]; then
        log "rex link down"
        state_set rex-link down
        wake_watch "$watch_pid"
      fi
      sleep_for=$backoff
      backoff=$((backoff * 2))
      if [ "$backoff" -gt 60 ]; then
        backoff=60
      fi
    fi
    sleep "$sleep_for" &
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null || true
    sleep_pid=""
  done
}

watch_loop() {
  local tick=0 sleep_pid="" do_heal=0
  trap '[ -n "${sleep_pid:-}" ] && kill "$sleep_pid" 2>/dev/null || true' USR1
  trap '[ -n "${sleep_pid:-}" ] && kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT EXIT
  while :; do
    vm_step || true
    if [ "$TUNNEL" = 1 ]; then
      ensure_relay || true
      # The relay answers on the Mac but not inside the guest: the tunnel is
      # gone. Exit, and launchd starts a fresh one. Only while the VM is
      # Running: a stopped VM fails the guest probe too, and exiting then
      # would have launchd churn the agent every pass.
      if [ "$tick" -ge 2 ] && [ "$(vm_status)" = Running ] && relay_up && ! guest_relay_up; then
        log "relay answers on the Mac but not in $VM; restarting for launchd"
        kill -TERM "$$" 2>/dev/null || true
        exit 1
      fi
    fi
    do_heal=0
    if [ -f "$STATE/heal-now" ]; then
      rm -f "$STATE/heal-now" 2>/dev/null || true
      do_heal=1
    fi
    if [ "$((tick % 5))" -eq 0 ] || [ "$do_heal" = 1 ]; then
      heal || true
    fi
    tick=$((tick + 1))
    if [ ! -f "$STATE/heal-now" ]; then
      sleep 60 &
      sleep_pid=$!
      wait "$sleep_pid" 2>/dev/null || true
      sleep_pid=""
    fi
  done
}

# ── Entry ────────────────────────────────────────────────────────────
case "${1:-}" in
  --heal)
    heal
    exit $?
    ;;
  --step)
    vm_step
    exit $?
    ;;
  --open-line)
    open_line "${2:-}"
    rc=$?
    wait 2>/dev/null || true
    exit "$rc"
    ;;
  '')
    ;;
  *)
    printf 'vm-up.sh: unknown argument: %s\n' "$1" >&2
    exit 2
    ;;
esac

if ! command -v limactl >/dev/null 2>&1; then
  log "limactl is not installed; nothing to do (brew install lima)"
  exit 0
fi

# A forward lives as a block in a Rex session. Agents rename sessions, so pick
# one by ID, never by label: the remembered one, else any listed one. Create a
# session (tab closed) only when the guest server has none.
TUNNEL_SID=
SESSION_TIMEOUT="${VM_UP_SESSION_TIMEOUT:-30}"
# A Rex call that times out can leave a child holding the pipe it wrote to,
# and the reader would then wait for that child. Capture to a file instead.

# Sets TUNNEL_SID to a new den session with its zsh tab closed.
tunnel_create_session() {
  local made="$STATE/tunnel-session-new" wins="$STATE/tunnel-windows" wid wids
  if ! to_run "$SESSION_TIMEOUT" "$REX_CLI" -S vm session new den --json >"$made" 2>/dev/null; then
    log "tunnel: could not create a den session in the VM Rex server"
    return 1
  fi
  TUNNEL_SID=$(jq -r '.session_id // empty' "$made" 2>/dev/null) || TUNNEL_SID=""
  case "$TUNNEL_SID" in
    ''|*[!A-Za-z0-9:_-]*)
      log "tunnel: session new gave no usable session ID"
      TUNNEL_SID=
      return 1
      ;;
  esac
  if to_run "$SESSION_TIMEOUT" "$REX_CLI" -S vm window ls -s "$TUNNEL_SID" --json >"$wins" 2>/dev/null; then
    wids=$(jq -r '.windows[]?.window_id // empty' "$wins" 2>/dev/null) || wids=""
    while IFS= read -r wid; do
      [ -n "$wid" ] || continue
      to_run "$SESSION_TIMEOUT" "$REX_CLI" -S vm window close -s "$TUNNEL_SID" "$wid" >/dev/null 2>&1 ||
        log "tunnel: could not close window $wid of session $TUNNEL_SID"
    done <<<"$wids"
  else
    log "tunnel: could not list the windows of session $TUNNEL_SID"
  fi
}

# Sets TUNNEL_SID. Returns 1 when there is no session to forward into.
tunnel_session() {
  local list="$STATE/tunnel-sessions" ids remembered why
  if ! command -v jq >/dev/null 2>&1; then
    log "tunnel: jq is not installed; no tunnel session chosen"
    return 1
  fi
  if ! to_run "$SESSION_TIMEOUT" "$REX_CLI" -S vm session ls --json >"$list" 2>/dev/null; then
    log "tunnel: session ls failed or timed out; no forward"
    return 1
  fi
  if ! ids=$(jq -r '.sessions[]?.session_id // empty' "$list" 2>/dev/null); then
    log "tunnel: session ls gave invalid JSON; no forward"
    return 1
  fi
  remembered=$(state_get tunnel-session)
  if [ -n "$remembered" ] && grep -qxF -- "$remembered" <<<"$ids"; then
    TUNNEL_SID=$remembered
    why=remembered
  elif [ -n "$ids" ]; then
    TUNNEL_SID=$(head -n 1 <<<"$ids")
    why=reused
  else
    tunnel_create_session || return 1
    why=created
  fi
  state_set tunnel-session "$TUNNEL_SID"
  log "tunnel: using session $TUNNEL_SID ($why)"
}

# A forward block from an earlier run keeps its listener in the guest, so every
# new `forward new` collides on the port, exits at once, and the relay looks
# down. Close the blocks no client owns before asking for a new one.
tunnel_reap() {
  local list="$STATE/tunnel-forwards"
  if to_run "$SESSION_TIMEOUT" "$REX_CLI" -S vm forward ls >"$list" 2>/dev/null &&
    awk '$1 == "orphaned"' "$list" | grep -q .; then
    if to_run "$SESSION_TIMEOUT" "$REX_CLI" -S vm forward close --orphaned >/dev/null 2>&1; then
      log "tunnel: closed an orphaned forward block from an earlier run"
    else
      log "tunnel: could not close the orphaned forward block"
    fi
  fi
}

ensure_vm
if [ -n "${VM_UP_ONCE:-}" ]; then
  if [ "$(vm_status)" != Running ]; then
    exit 0
  fi
  if [ "$TUNNEL" = 1 ]; then
    ensure_relay || true
    if [ -x "$REX_CLI" ]; then
      if tunnel_session && tunnel_reap; then
        FORWARD_PID=
        trap '[ -n "${FORWARD_PID:-}" ] && kill "$FORWARD_PID" 2>/dev/null || true' EXIT
        trap 'exit 143' TERM
        trap 'exit 130' INT
        "$REX_CLI" -S vm forward new --session "$TUNNEL_SID" -R "127.0.0.1:$PORT:127.0.0.1:$PORT" &
        FORWARD_PID=$!
        wait "$FORWARD_PID" 2>/dev/null || true
        FORWARD_PID=
      fi
    else
      log "Rex CLI not found at $REX_CLI; the tunnel is not up"
    fi
  fi
  exit 0
fi

FORWARD_PID=
cleanup() {
  local pids epid
  [ -n "${FORWARD_PID:-}" ] && kill "$FORWARD_PID" 2>/dev/null || true
  epid=$(state_get events.pid)
  [ -n "$epid" ] && kill "$epid" 2>/dev/null || true
  pids=$(jobs -p)
  if [ -n "$pids" ]; then
    # shellcheck disable=SC2086  # one PID per word on purpose.
    kill $pids 2>/dev/null || true
  fi
}

watch_loop &
WATCH_PID=$!
state_set watch.pid "$WATCH_PID"
open_bridge &
ec2_bridge_loop &
if [ "$EVENTS" = 1 ] && [ -x "$REX_CLI" ]; then
  watch_events "$WATCH_PID" &
fi
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
if [ "$TUNNEL" = 1 ]; then
  if [ ! -x "$REX_CLI" ]; then
    log "Rex CLI not found at $REX_CLI; exiting so launchd retries after Rex is installed"
    exit 1
  fi
  log "tunnel: vm 127.0.0.1:$PORT -> Mac 127.0.0.1:$PORT"
  if tunnel_session && tunnel_reap; then
    "$REX_CLI" -S vm forward new --session "$TUNNEL_SID" -R "127.0.0.1:$PORT:127.0.0.1:$PORT" &
    FORWARD_PID=$!
    wait "$FORWARD_PID" 2>/dev/null || true
    FORWARD_PID=
  fi
  log "forward exited"
else
  wait
fi
