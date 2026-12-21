# shellcheck shell=bash
# lib/desktop.sh — Mac-only access to EC2 through a user SSM tunnel.
# Contract: docs/den/access.md, docs/den/ec2.md. Bash 3.2.
#
# Opt-in: DEN_EC2_ACCESS=mac-ssm in the Mac's 0600 ~/.config/den/link.env.
# `den desktop up` opens an AWS SSM port-forward as the current user: existing
# SSM jump -> EC2 private IP port 22, listening only on 127.0.0.1:43226.
# Clients (ssh, Rex, VS Code, browser local forward) use only the pinned
# `den-ec2` SSH alias, never AWS credentials. No Lima or `den link` is used.
# `up` never starts or stops EC2 and installs nothing to autostart. `down`
# stops only the tunnel process group den started. No login material is copied.

DEN_DESKTOP_SSM_PORT=43226
DEN_DESKTOP_JUMP_TAG_DEFAULT="PR-USE2-BUILDER-TOOLS-SSMJUMP-VM01"
DEN_DESKTOP_ERR=""

den_desktop_usage() {
  cat <<'EOF'
den desktop — Mac-only access to EC2 over a user SSM tunnel (no Lima).

Usage:
  den desktop up       verify link.env, AWS identity and the pinned den-ec2
                       alias, then start or reconnect the user SSM tunnel:
                       jump -> EC2 private IP:22 on 127.0.0.1:43226; waits a
                       bounded time for the tunnel and ssh den-ec2. Never starts
                       or stops EC2 and installs nothing to autostart.
  den desktop down     stop only the SSM tunnel den started (EC2 stays running)
  den desktop status   read-only: config, AWS checks, process, tunnel, alias, ssh
  den desktop help     this help

Requires DEN_EC2_ACCESS=mac-ssm in the Mac's 0600 ~/.config/den/link.env.
Binaries: aws and session-manager-plugin on PATH, /opt/homebrew/bin or ~/.local/bin.
Mac ssh alias den-ec2: HostName <DEN_EC2_IP>, ProxyCommand to 127.0.0.1:43226.
State: ~/.local/state/den/desktop/ssm.pid, ssm.tag, ssm.log (0700 dir, 0600 files).
Docs: docs/den/access.md and docs/den/ec2.md
EOF
}

den_desktop_state_dir() {
  printf '%s' "${DEN_DESKTOP_STATE_DIR:-${DEN_STATE_DIR:-$HOME/.local/state/den}/desktop}"
}

den_desktop_pid_file() { printf '%s/ssm.pid' "$(den_desktop_state_dir)"; }
den_desktop_tag_file() { printf '%s/ssm.tag' "$(den_desktop_state_dir)"; }
den_desktop_log_file() { printf '%s/ssm.log' "$(den_desktop_state_dir)"; }

den_desktop_alarm() { # SECS CMD...
  local secs=$1
  shift
  if command -v perl >/dev/null 2>&1; then
    perl -e 'alarm shift; exec @ARGV or exit 127' "$secs" "$@"
  else
    "$@"
  fi
}

den_desktop_require_tools() {
  if declare -F den_ec2_mac_path >/dev/null 2>&1; then
    den_ec2_mac_path
  else
    case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$PATH:$HOME/.local/bin" ;; esac
    case ":$PATH:" in *":/opt/homebrew/bin:"*) ;; *) PATH="$PATH:/opt/homebrew/bin" ;; esac
    export PATH
  fi
  if ! command -v aws >/dev/null 2>&1; then
    DEN_DESKTOP_ERR="aws CLI not found (checked PATH, /opt/homebrew/bin, $HOME/.local/bin)"
    return 1
  fi
  if ! command -v session-manager-plugin >/dev/null 2>&1; then
    DEN_DESKTOP_ERR="session-manager-plugin not found (checked PATH, /opt/homebrew/bin, $HOME/.local/bin)"
    return 1
  fi
  return 0
}

den_desktop_resolve_jump() { # sets DEN_SSM_JUMP to an Online SSM jump host; DEN_DESKTOP_ERR on failure
  local old=${DEN_SSM_JUMP:-} tag status instances online ltime id best best_id
  DEN_DESKTOP_ERR=""
  if declare -F den_ec2_mac_path >/dev/null 2>&1; then
    den_ec2_mac_path
  fi
  if ! command -v aws >/dev/null 2>&1; then
    DEN_DESKTOP_ERR="aws CLI not found (checked PATH, /opt/homebrew/bin, $HOME/.local/bin)"
    return 1
  fi
  tag=${DEN_DESKTOP_JUMP_TAG:-$DEN_DESKTOP_JUMP_TAG_DEFAULT}
  export AWS_PAGER=""
  if [ -n "$old" ]; then
    if status=$(aws ssm describe-instance-information --profile "$DEN_AWS_PROFILE" --region "$DEN_AWS_REGION" \
      --filters "Key=InstanceIds,Values=$old" --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null); then
      if [ "$status" = Online ]; then
        return 0
      fi
    fi
  fi
  if ! instances=$(aws ec2 describe-instances --profile "$DEN_AWS_PROFILE" --region "$DEN_AWS_REGION" \
    --filters "Name=tag:Name,Values=$tag" "Name=instance-state-name,Values=running" \
    --query 'Reservations[].Instances[].[LaunchTime,InstanceId]' --output text 2>/dev/null); then
    DEN_DESKTOP_ERR="AWS EC2 lookup failed while finding SSM jump host with Name tag $tag in $DEN_AWS_REGION (profile $DEN_AWS_PROFILE)"
    return 1
  fi
  if ! online=$(aws ssm describe-instance-information --profile "$DEN_AWS_PROFILE" --region "$DEN_AWS_REGION" \
    --filters Key=PingStatus,Values=Online --query 'InstanceInformationList[].InstanceId' --output text 2>/dev/null); then
    DEN_DESKTOP_ERR="AWS SSM lookup failed while finding an Online SSM jump host with Name tag $tag in $DEN_AWS_REGION (profile $DEN_AWS_PROFILE)"
    return 1
  fi
  online=" $(printf '%s' "$online" | tr '\t\r\n' '   ') "
  best=""
  while read -r ltime id; do
    [ -n "${id:-}" ] || continue
    case $online in
      *" $id "*) ;;
      *) continue ;;
    esac
    case $id in i-*) ;; *) continue ;; esac
    best="$best$ltime $id
"
  done <<<"$instances"
  if [ -z "$best" ]; then
    DEN_DESKTOP_ERR="no Online SSM jump host found: no running EC2 instance with Name tag $tag in $DEN_AWS_REGION (profile $DEN_AWS_PROFILE) has SSM PingStatus Online"
    return 1
  fi
  best_id=$(printf '%s' "$best" | LC_ALL=C sort -r | head -n 1)
  best_id=${best_id#* }
  if [ -n "$old" ]; then
    if declare -F ui_info >/dev/null 2>&1; then
      ui_info "configured SSM jump host $old is not Online; using Online jump host $best_id (Name tag $tag)"
    fi
  else
    if declare -F ui_info >/dev/null 2>&1; then
      ui_info "SSM jump host not configured; using Online jump host $best_id (Name tag $tag)"
    fi
  fi
  DEN_SSM_JUMP=$best_id
  return 0
}

den_desktop_push_file() { # FILE CONTENT
  local file=$1 content=$2 dir tmp
  dir=$(dirname "$file")
  tmp="$file.tmp.$$"
  (umask 077; printf '%s\n' "$content" >"$tmp") 2>/dev/null || return 1
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$file" 2>/dev/null || {
    rm -f "$tmp" 2>/dev/null || true
    return 1
  }
  return 0
}

den_desktop_read_pid() {
  local file pid
  file=$(den_desktop_pid_file)
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    return 1
  fi
  pid=$(head -n 1 "$file" 2>/dev/null | tr -d '[:space:]') || pid=""
  case $pid in ''|*[!0-9]*) return 1 ;; esac
  [ "$pid" -gt 1 ] || return 1
  printf '%s' "$pid"
}

den_desktop_read_tag() {
  local file tag
  file=$(den_desktop_tag_file)
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    return 1
  fi
  tag=$(head -n 1 "$file" 2>/dev/null | tr -d '[:space:]') || tag=""
  case $tag in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  printf '%s' "$tag"
}

den_desktop_pid_owned() { # PID [TAG]: alive, same user, our unique wrapper tag
  local pid=$1 tag=${2:-} cmd owner
  case $pid in ''|*[!0-9]*) return 1 ;; esac
  [ "$pid" -gt 1 ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  if [ -z "$tag" ]; then
    tag=$(den_desktop_read_tag 2>/dev/null) || return 1
  fi
  case $tag in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  cmd=$(ps -ww -p "$pid" -o command= 2>/dev/null) || return 1
  case $cmd in *"den-desktop-tag:$tag"*) ;; *) return 1 ;; esac
  owner=$(ps -p "$pid" -o uid= 2>/dev/null | tr -d '[:space:]') || owner=""
  case $owner in ''|*[!0-9]*) return 1 ;; esac
  [ "$owner" = "$(id -u)" ] || return 1
  return 0
}

den_desktop_owned_pid() {
  local pid tag
  pid=$(den_desktop_read_pid 2>/dev/null) || return 1
  tag=$(den_desktop_read_tag 2>/dev/null) || return 1
  den_desktop_pid_owned "$pid" "$tag" || return 1
  printf '%s' "$pid"
}

den_desktop_clear_state() {
  rm -f "$(den_desktop_pid_file)" "$(den_desktop_tag_file)" 2>/dev/null || true
}

den_desktop_ensure_state_dir() {
  local dir
  dir=$(den_desktop_state_dir)
  if [ -L "$dir" ]; then
    DEN_DESKTOP_ERR="desktop state directory must not be a symlink: $dir"
    return 1
  fi
  if ! mkdir -p "$dir" 2>/dev/null; then
    DEN_DESKTOP_ERR="cannot create desktop state directory: $dir"
    return 1
  fi
  if [ -L "$dir" ] || [ ! -d "$dir" ]; then
    DEN_DESKTOP_ERR="desktop state path is not a directory: $dir"
    return 1
  fi
  chmod 700 "$dir" 2>/dev/null || true
  return 0
}

den_desktop_stop_owned() { # returns 0 if an owned tunnel was stopped, 1 if none
  local pid tag pgid waited=0
  pid=$(den_desktop_owned_pid 2>/dev/null) || pid=""
  if [ -z "$pid" ]; then
    # Never signal a stale PID that no longer proves ownership.
    den_desktop_clear_state
    return 1
  fi
  tag=$(den_desktop_read_tag 2>/dev/null) || tag=""
  pgid=$(ps -p "$pid" -o pgid= 2>/dev/null | tr -d '[:space:]') || pgid=""
  if [ -n "$pgid" ] && [ "$pgid" = "$pid" ]; then
    kill -TERM -- "-$pid" 2>/dev/null || true
  else
    kill -TERM "$pid" 2>/dev/null || true
  fi
  while [ "$waited" -lt 25 ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.2
    waited=$((waited + 1))
  done
  if kill -0 "$pid" 2>/dev/null && den_desktop_pid_owned "$pid" "$tag"; then
    pgid=$(ps -p "$pid" -o pgid= 2>/dev/null | tr -d '[:space:]') || pgid=""
    if [ -n "$pgid" ] && [ "$pgid" = "$pid" ]; then
      kill -KILL -- "-$pid" 2>/dev/null || true
    else
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
  den_desktop_clear_state
  return 0
}

den_desktop_launch_tunnel() {
  local log dir aws_bin tag wrapper params pid
  den_desktop_require_tools || return 1
  den_desktop_ensure_state_dir || return 1
  aws_bin=$(command -v aws 2>/dev/null) || {
    DEN_DESKTOP_ERR="aws CLI not found (checked PATH, /opt/homebrew/bin, $HOME/.local/bin)"
    return 1
  }
  log=$(den_desktop_log_file)
  dir=$(den_desktop_state_dir)
  if [ -L "$log" ]; then
    DEN_DESKTOP_ERR="desktop log must not be a symlink: $log"
    return 1
  fi
  (umask 077; : >>"$log") 2>/dev/null || {
    DEN_DESKTOP_ERR="cannot write desktop log: $log"
    return 1
  }
  chmod 600 "$log" 2>/dev/null || true
  tag="den-$$-$(date +%s)-${RANDOM:-0}"
  params=$(printf '{"host":["%s"],"portNumber":["22"],"localPortNumber":["%s"]}' \
    "$DEN_EC2_IP" "$DEN_DESKTOP_SSM_PORT")
  # The wrapper keeps a unique tag in its command line and stops its child on
  # TERM, so a stale or unrelated PID can never be mistaken for our tunnel.
  # shellcheck disable=SC2016  # expanded inside the wrapper script at runtime
  wrapper='trap "if [ -n \"\${child:-}\" ]; then kill -TERM \"\$child\" 2>/dev/null; fi; exit 0" TERM INT HUP; "$@" & child=$!; wait "$child"'
  if ! den_desktop_push_file "$(den_desktop_tag_file)" "$tag"; then
    DEN_DESKTOP_ERR="cannot write desktop tunnel tag in $dir"
    return 1
  fi
  printf 'den desktop: starting SSM tunnel at %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$log" 2>/dev/null || true
  if command -v perl >/dev/null 2>&1; then
    AWS_PAGER="" nohup perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or exit 127' \
      /bin/bash -c "$wrapper" "den-desktop-tag:$tag" "$aws_bin" ssm start-session \
      --target "$DEN_SSM_JUMP" \
      --document-name AWS-StartPortForwardingSessionToRemoteHost \
      --parameters "$params" \
      --profile "$DEN_AWS_PROFILE" \
      --region "$DEN_AWS_REGION" \
      </dev/null >>"$log" 2>&1 &
  else
    AWS_PAGER="" nohup /bin/bash -c "$wrapper" "den-desktop-tag:$tag" "$aws_bin" ssm start-session \
      --target "$DEN_SSM_JUMP" \
      --document-name AWS-StartPortForwardingSessionToRemoteHost \
      --parameters "$params" \
      --profile "$DEN_AWS_PROFILE" \
      --region "$DEN_AWS_REGION" \
      </dev/null >>"$log" 2>&1 &
  fi
  pid=$!
  disown "$pid" 2>/dev/null || true
  if ! den_desktop_push_file "$(den_desktop_pid_file)" "$pid"; then
    DEN_DESKTOP_ERR="cannot write desktop tunnel pid in $dir"
    kill -TERM "$pid" 2>/dev/null || true
    den_desktop_clear_state
    return 1
  fi
  return 0
}

den_desktop_ssh_ready() {
  if declare -F den_ec2_alias_check >/dev/null 2>&1; then
    den_ec2_alias_check || return 1
  fi
  den_desktop_alarm 5 ssh -o BatchMode=yes -o ConnectTimeout=3 \
    -o ForwardAgent=no -o ClearAllForwardings=no "$DEN_EC2_SSH_HOST" true \
    </dev/null >/dev/null 2>&1
}

den_desktop_wait_ready() { # SECS
  local secs=${1:-30} deadline now pid
  case $secs in ''|*[!0-9]*) secs=30 ;; esac
  [ "$secs" -ge 1 ] || secs=1
  deadline=$(($(date +%s) + secs))
  while :; do
    pid=$(den_desktop_owned_pid 2>/dev/null) || pid=""
    if [ -z "$pid" ]; then
      return 1
    fi
    if den_ec2_tunnel_port_open 127.0.0.1 "$DEN_DESKTOP_SSM_PORT"; then
      if den_desktop_ssh_ready; then
        return 0
      fi
    fi
    now=$(date +%s)
    if [ "$now" -ge "$deadline" ]; then
      return 1
    fi
    sleep 1
  done
}

den_desktop_tunnel_ensure() {
  local timeout attempts deadline now remaining left per_attempt attempt pid
  DEN_DESKTOP_ERR=""
  den_desktop_require_tools || return 1
  if ! den_ec2_alias_check; then
    DEN_DESKTOP_ERR=$DEN_EC2_ALIAS_ERR
    return 1
  fi
  timeout=${DEN_DESKTOP_TIMEOUT:-${DEN_DESKTOP_WAIT:-${DEN_EC2_DESKTOP_WAIT:-30}}}
  case $timeout in ''|*[!0-9]*) timeout=30 ;; esac
  [ "$timeout" -ge 1 ] || timeout=30
  attempts=${DEN_DESKTOP_ATTEMPTS:-3}
  case $attempts in ''|*[!0-9]*) attempts=3 ;; esac
  if [ "$attempts" -lt 1 ]; then
    attempts=1
  fi
  if [ "$attempts" -gt 10 ]; then
    attempts=10
  fi
  if pid=$(den_desktop_owned_pid 2>/dev/null); then
    if den_ec2_tunnel_port_open 127.0.0.1 "$DEN_DESKTOP_SSM_PORT" && den_desktop_ssh_ready; then
      ui_info "Mac SSM tunnel already up (pid $pid, 127.0.0.1:$DEN_DESKTOP_SSM_PORT)"
      return 0
    fi
    ui_step "restarting owned Mac SSM tunnel (pid $pid)"
    den_desktop_stop_owned >/dev/null 2>&1 || true
  else
    den_desktop_clear_state
    den_desktop_ensure_state_dir || return 1
  fi
  if den_ec2_tunnel_port_open 127.0.0.1 "$DEN_DESKTOP_SSM_PORT"; then
    DEN_DESKTOP_ERR="127.0.0.1:$DEN_DESKTOP_SSM_PORT is already listening and not owned by den desktop"
    return 1
  fi
  if ! den_desktop_resolve_jump; then
    return 1
  fi
  deadline=$(($(date +%s) + timeout))
  attempt=1
  while [ "$attempt" -le "$attempts" ]; do
    now=$(date +%s)
    remaining=$((deadline - now))
    if [ "$remaining" -le 0 ]; then
      break
    fi
    left=$((attempts - attempt + 1))
    per_attempt=$((remaining / left))
    if [ "$per_attempt" -lt 2 ]; then
      per_attempt=2
    fi
    if [ "$per_attempt" -gt "$remaining" ]; then
      per_attempt=$remaining
    fi
    ui_step "starting Mac SSM tunnel to $DEN_EC2_IP:22 via $DEN_SSM_JUMP (attempt $attempt/$attempts)"
    if den_desktop_launch_tunnel; then
      if den_desktop_wait_ready "$per_attempt"; then
        pid=$(den_desktop_owned_pid 2>/dev/null) || pid=""
        ui_ok "Mac SSM tunnel up on 127.0.0.1:$DEN_DESKTOP_SSM_PORT (pid ${pid:-unknown})"
        ui_ok "ssh $DEN_EC2_SSH_HOST answers (private IP $DEN_EC2_IP)"
        return 0
      fi
      den_desktop_stop_owned >/dev/null 2>&1 || true
    fi
    now=$(date +%s)
    if [ "$now" -ge "$deadline" ]; then
      break
    fi
    sleep 1
    attempt=$((attempt + 1))
  done
  DEN_DESKTOP_ERR="Mac SSM tunnel did not become ready within ${timeout}s (log: $(den_desktop_log_file))"
  return 1
}

den_desktop_up() {
  if ! den_ec2_config_load; then
    ui_err "$DEN_EC2_CONFIG_ERR"
    return 1
  fi
  if [ "$(den_ec2_access_mode)" != mac-ssm ]; then
    ui_err "den desktop needs DEN_EC2_ACCESS=mac-ssm in ${DEN_EC2_LINK_ENV:-$DEN_EC2_LINK_ENV_DEFAULT} (current mode: $(den_ec2_access_mode))"
    return 1
  fi
  if ! den_desktop_require_tools; then
    ui_err "$DEN_DESKTOP_ERR"
    return 1
  fi
  if ! den_ec2_alias_check; then
    ui_err "$DEN_EC2_ALIAS_ERR"
    return 1
  fi
  if ! den_ec2_verify; then
    ui_err "$DEN_EC2_ERR"
    return 1
  fi
  case ${KV_STATE:-} in
    running) ;;
    terminated)
      ui_err "EC2 instance $DEN_EC2_INSTANCE_ID is terminated; den never creates instances"
      return 1
      ;;
    *)
      ui_err "EC2 instance $DEN_EC2_INSTANCE_ID is ${KV_STATE:-unknown}; den desktop does not start EC2 (run: den vm up ec2)"
      return 1
      ;;
  esac
  if ! den_desktop_tunnel_ensure; then
    ui_err "${DEN_DESKTOP_ERR:-could not start the Mac SSM tunnel}"
    return 1
  fi
  ui_info "EC2 instance $DEN_EC2_INSTANCE_ID left untouched (den desktop never starts or stops EC2)"
  return 0
}

den_desktop_down() {
  if den_desktop_stop_owned; then
    ui_ok "Mac SSM tunnel stopped (EC2 instance left unchanged)"
  else
    ui_info "Mac SSM tunnel is not running (nothing owned to stop)"
  fi
  return 0
}

den_desktop_status() {
  local access pid tag proc tunnel alias_state alias_note ssh_state check_bits
  if ! den_ec2_config_load; then
    printf 'desktop: not configured: %s\n' "$DEN_EC2_CONFIG_ERR"
    return 1
  fi
  access=$(den_ec2_access_mode)
  if [ "$access" != mac-ssm ]; then
    printf 'desktop: access=%s (Mac desktop SSM is off; set DEN_EC2_ACCESS=mac-ssm in link.env)\n' "$access"
    return 1
  fi
  printf 'desktop: access=mac-ssm instance=%s region=%s profile=%s name=%s\n' \
    "$DEN_EC2_INSTANCE_ID" "$DEN_AWS_REGION" "$DEN_AWS_PROFILE" "$DEN_EC2_NAME"
  pid=$(den_desktop_read_pid 2>/dev/null) || pid=""
  tag=$(den_desktop_read_tag 2>/dev/null) || tag=""
  if [ -n "$pid" ] && [ -n "$tag" ] && den_desktop_pid_owned "$pid" "$tag"; then
    proc="running pid=$pid"
  elif [ -n "$pid" ]; then
    proc="stale pid=$pid (not owned)"
  else
    proc=none
  fi
  printf 'desktop: process=%s\n' "$proc"
  if ! den_ec2_inspect; then
    printf 'desktop: AWS check failed: %s\n' "$DEN_EC2_ERR"
    return 1
  fi
  printf 'desktop: state=%s type=%s az=%s ip=%s\n' \
    "${KV_STATE:-unknown}" "${KV_TYPE:-unknown}" "${KV_AZ:-unknown}" "${KV_IP:-unknown}"
  check_bits=""
  if [ "$KV_ACCOUNT" = "$DEN_AWS_ACCOUNT_ID" ]; then
    check_bits="$check_bits account=ok"
  else
    check_bits="$check_bits account=MISMATCH"
  fi
  case $KV_AZ in
    "$DEN_AWS_REGION"[a-z]) check_bits="$check_bits region=ok" ;;
    *) check_bits="$check_bits region=MISMATCH" ;;
  esac
  if [ -n "$KV_STATE" ]; then
    check_bits="$check_bits instance=ok"
  else
    check_bits="$check_bits instance=missing"
  fi
  if [ "$KV_NAME" = "$DEN_EC2_NAME" ]; then
    check_bits="$check_bits name=ok"
  else
    check_bits="$check_bits name=MISMATCH"
  fi
  if [ "$KV_STATE" = terminated ] || [ "$KV_IP" = "$DEN_EC2_IP" ]; then
    check_bits="$check_bits ip=ok"
  else
    check_bits="$check_bits ip=MISMATCH"
  fi
  printf 'desktop: checks%s\n' "$check_bits"
  tunnel=$(den_ec2_tunnel_status)
  printf 'desktop: tunnel=%s (127.0.0.1:%s, user SSM via %s)\n' \
    "$tunnel" "$DEN_DESKTOP_SSM_PORT" "$DEN_SSM_JUMP"
  if den_ec2_alias_check; then
    alias_state=ok
    alias_note=""
  else
    alias_state=missing
    alias_note=" ($DEN_EC2_ALIAS_ERR)"
  fi
  printf 'desktop: ssh alias %s=%s%s\n' "$DEN_EC2_SSH_HOST" "$alias_state" "$alias_note"
  ssh_state=unreachable
  if [ "$tunnel" = up ] && [ "$alias_state" = ok ] && den_desktop_ssh_ready; then
    ssh_state=reachable
  fi
  printf 'desktop: ssh=%s\n' "$ssh_state"
  printf 'desktop: log %s\n' "$(den_desktop_log_file)"
  return 0
}

den_cmd_desktop() {
  local sub=${1:-status}
  if [ $# -gt 0 ]; then
    shift
  fi
  case $sub in
    help|-h|--help)
      den_desktop_usage
      ;;
    up)
      if [ $# -gt 0 ]; then
        den_die "den desktop up takes no arguments"
      fi
      den_desktop_up
      ;;
    down)
      if [ $# -gt 0 ]; then
        den_die "den desktop down takes no arguments"
      fi
      den_desktop_down
      ;;
    status)
      if [ $# -gt 0 ]; then
        den_die "den desktop status takes no arguments"
      fi
      den_desktop_status
      ;;
    *)
      ui_err "unknown desktop command: $sub"
      den_desktop_usage >&2
      return 2
      ;;
  esac
}
