# shellcheck shell=bash
# lib/ec2.sh — opt-in EC2 workstation provider alongside the Lima VM.
# Contract: docs/den/ec2.md and docs/den/CONTRACT.md. Bash 3.2.
#
# The Mac has no AWS CLI. Every AWS call runs in the Lima guest over
# `ssh lima-agent`, with the link config read as data (never sourced). The
# Mac reaches EC2 only through the preconfigured `den-ec2` SSH alias, which
# goes through the SSM tunnel Lima holds on 127.0.0.1:43222. den never creates
# or terminates instances, never forwards an SSH agent and never copies Mac
# secrets (root CA private key, bulk API keys, AWS credentials) onto EC2.
# `up` is the only path that starts an instance, and only when asked for `ec2`.

DEN_EC2_LINK_ENV_DEFAULT="$HOME/.config/den/link.env"
DEN_EC2_SSH_HOST_DEFAULT="den-ec2"
DEN_EC2_LIMA_HOST_DEFAULT="lima-agent"
DEN_EC2_NAME_DEFAULT="den-ec2"
DEN_EC2_CONFIG_ERR=""
DEN_EC2_ERR=""

den_ec2_shq() { # den_ec2_shq VALUE: single-quoted shell word
  local s=${1:-}
  s=$(printf '%s' "$s" | sed "s/'/'\\\\''/g")
  printf "'%s'" "$s"
}

# ── Config, read as data ─────────────────────────────────────────────
den_ec2_env_reset() {
  DEN_AWS_PROFILE=""
  DEN_AWS_REGION=""
  DEN_EC2_IP=""
  DEN_SSM_JUMP=""
  DEN_EC2_INSTANCE_ID=""
  DEN_AWS_ACCOUNT_ID=""
  DEN_EC2_NAME=""
}

den_ec2_env_load() { # den_ec2_env_load [FILE]
  local file=${1:-${DEN_EC2_LINK_ENV:-$DEN_EC2_LINK_ENV_DEFAULT}}
  local line key val
  den_ec2_env_reset
  [ -r "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    # Trim leading whitespace only, then ignore blank and comment lines.
    line=${line#"${line%%[![:space:]]*}"}
    case $line in ''|'#'*) continue ;; esac
    case $line in *=*) ;; *) continue ;; esac
    key=${line%%=*}
    val=${line#*=}
    case $val in
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    case $key in
      DEN_AWS_PROFILE) DEN_AWS_PROFILE=$val ;;
      DEN_AWS_REGION) DEN_AWS_REGION=$val ;;
      DEN_EC2_IP) DEN_EC2_IP=$val ;;
      DEN_SSM_JUMP) DEN_SSM_JUMP=$val ;;
      DEN_EC2_INSTANCE_ID) DEN_EC2_INSTANCE_ID=$val ;;
      DEN_AWS_ACCOUNT_ID) DEN_AWS_ACCOUNT_ID=$val ;;
      DEN_EC2_NAME) DEN_EC2_NAME=$val ;;
      *) ;; # unknown keys are data; ignore
    esac
  done <"$file"
  return 0
}

den_ec2_valid_profile() {
  case ${1:-} in ''|*[!A-Za-z0-9_+=,.@-]*) return 1 ;; esac
  [ "${#1}" -le 128 ]
}

den_ec2_valid_region() {
  local r=${1:-}
  case $r in
    [a-z][a-z]-*) ;;
    *) return 1 ;;
  esac
  case $r in *[!a-z0-9-]*) return 1 ;; esac
  case $r in *-[0-9]|*-[0-9][0-9]) return 0 ;; esac
  return 1
}

den_ec2_valid_instance() {
  case ${1:-} in i-*) ;; *) return 1 ;; esac
  case ${1#i-} in ''|*[!0-9a-f]*) return 1 ;; esac
  [ "${#1}" -le 32 ]
}

den_ec2_valid_account() {
  case ${1:-} in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -eq 12 ]
}

den_ec2_valid_ipv4_private() {
  local ip=${1:-} o a b c d old_ifs
  case $ip in *[!0-9.]*|.*|*.|*..*) return 1 ;; esac
  old_ifs=$IFS
  IFS=.
  # shellcheck disable=SC2086  # split on dots on purpose
  set -- $ip
  IFS=$old_ifs
  [ $# -eq 4 ] || return 1
  a=$1 b=$2 c=$3 d=$4
  for o in "$a" "$b" "$c" "$d"; do
    case $o in ''|0?*) return 1 ;; esac
    [ "$o" -le 255 ] || return 1
  done
  case $a in
    10) return 0 ;;
    192) [ "$b" = 168 ] ;;
    172) [ "$b" -ge 16 ] && [ "$b" -le 31 ] ;;
    *) return 1 ;;
  esac
}

den_ec2_valid_name() {
  case ${1:-} in ''|*[!A-Za-z0-9_.-]*) return 1 ;; esac
  [ "${#1}" -le 64 ]
}

den_ec2_valid_token() { # no spaces or shell metacharacters (used for ssm jump)
  case ${1:-} in ''|*[!A-Za-z0-9_.:/=+@-]*) return 1 ;; esac
  [ "${#1}" -le 256 ]
}

den_ec2_config_load() {
  local file=${DEN_EC2_LINK_ENV:-$DEN_EC2_LINK_ENV_DEFAULT}
  DEN_EC2_CONFIG_ERR=""
  if ! den_ec2_env_load "$file"; then
    DEN_EC2_CONFIG_ERR="cannot read $file (run: den link up, or create it with the link settings)"
    return 1
  fi
  if ! den_ec2_valid_profile "$DEN_AWS_PROFILE"; then
    DEN_EC2_CONFIG_ERR="DEN_AWS_PROFILE is missing or invalid in $file"
    return 1
  fi
  if ! den_ec2_valid_region "$DEN_AWS_REGION"; then
    DEN_EC2_CONFIG_ERR="DEN_AWS_REGION is missing or invalid in $file"
    return 1
  fi
  if ! den_ec2_valid_instance "$DEN_EC2_INSTANCE_ID"; then
    DEN_EC2_CONFIG_ERR="DEN_EC2_INSTANCE_ID is missing or invalid in $file"
    return 1
  fi
  if ! den_ec2_valid_account "$DEN_AWS_ACCOUNT_ID"; then
    DEN_EC2_CONFIG_ERR="DEN_AWS_ACCOUNT_ID is missing or invalid in $file"
    return 1
  fi
  if ! den_ec2_valid_ipv4_private "$DEN_EC2_IP"; then
    DEN_EC2_CONFIG_ERR="DEN_EC2_IP is missing or not a private IPv4 address in $file"
    return 1
  fi
  if [ -z "${DEN_EC2_NAME:-}" ]; then
    DEN_EC2_NAME=$DEN_EC2_NAME_DEFAULT
  fi
  if ! den_ec2_valid_name "$DEN_EC2_NAME"; then
    DEN_EC2_CONFIG_ERR="DEN_EC2_NAME is invalid in $file"
    return 1
  fi
  if [ -n "${DEN_SSM_JUMP:-}" ] && ! den_ec2_valid_token "$DEN_SSM_JUMP"; then
    DEN_EC2_CONFIG_ERR="DEN_SSM_JUMP is invalid in $file"
    return 1
  fi
  DEN_EC2_LIMA_HOST=${DEN_EC2_LIMA_HOST:-$DEN_EC2_LIMA_HOST_DEFAULT}
  DEN_EC2_SSH_HOST=${DEN_EC2_SSH_HOST:-$DEN_EC2_SSH_HOST_DEFAULT}
  return 0
}

# ── Lima bridge to the AWS CLI ───────────────────────────────────────
den_ec2_lima_run() { # den_ec2_lima_run SCRIPT ARG...
  local script=$1 a cmd="bash -s --"
  shift
  for a in "$@"; do
    cmd="$cmd $(den_ec2_shq "$a")"
  done
  den_vm_to 30 ssh -o BatchMode=yes -o ConnectTimeout=10 "$DEN_EC2_LIMA_HOST" "$cmd" <<<"$script"
}

# Sets KV_ACCOUNT KV_STATE KV_AZ KV_NAME KV_IP KV_TYPE KV_ERROR.
den_ec2_kv_reset() {
  KV_ACCOUNT=""
  KV_STATE=""
  KV_AZ=""
  KV_NAME=""
  KV_IP=""
  KV_TYPE=""
  KV_ERROR=""
}

den_ec2_kv_parse() { # den_ec2_kv_parse OUTPUT
  local out=$1 line k v
  den_ec2_kv_reset
  while IFS= read -r line; do
    case $line in *=*) ;; *) continue ;; esac
    k=${line%%=*}
    v=${line#*=}
    case $k in
      account) KV_ACCOUNT=$v ;;
      state) KV_STATE=$v ;;
      az) KV_AZ=$v ;;
      name) KV_NAME=$v ;;
      ip) KV_IP=$v ;;
      type) KV_TYPE=$v ;;
      error) KV_ERROR=$v ;;
      *) ;;
    esac
  done <<<"$out"
}

den_ec2_inspect() { # uses DEN_AWS_PROFILE, DEN_AWS_REGION, DEN_EC2_INSTANCE_ID
  local script out
  script=$(cat <<'REMOTE'
p=$1
r=$2
iid=$3
export AWS_PAGER=""
err() {
  printf 'error=%s\n' "$(printf '%s' "$1" | tr '\n\t' '  ' | cut -c1-300)"
  exit 0
}
if ! command -v aws >/dev/null 2>&1; then
  err "aws CLI is not installed in the Lima guest"
fi
acct=$(aws --profile "$p" --region "$r" sts get-caller-identity --query Account --output text 2>&1) ||
  err "$acct"
printf 'account=%s\n' "$(printf '%s' "$acct" | tr -d '[:space:]')"
if ! st=$(aws --profile "$p" --region "$r" ec2 describe-instances --instance-ids "$iid" \
  --query 'Reservations[0].Instances[0].State.Name' --output text 2>&1); then
  err "$st"
fi
printf 'state=%s\n' "$(printf '%s' "$st" | tr -d '[:space:]')"
if ! az=$(aws --profile "$p" --region "$r" ec2 describe-instances --instance-ids "$iid" \
  --query 'Reservations[0].Instances[0].Placement.AvailabilityZone' --output text 2>&1); then
  err "$az"
fi
printf 'az=%s\n' "$(printf '%s' "$az" | tr -d '[:space:]')"
if ! name=$(aws --profile "$p" --region "$r" ec2 describe-instances --instance-ids "$iid" \
  --query "Reservations[0].Instances[0].Tags[?Key=='Name'] | [0].Value" --output text 2>&1); then
  err "$name"
fi
printf 'name=%s\n' "$(printf '%s' "$name" | tr '\n\t' '  ' | cut -c1-300)"
if ! ip=$(aws --profile "$p" --region "$r" ec2 describe-instances --instance-ids "$iid" \
  --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text 2>&1); then
  err "$ip"
fi
printf 'ip=%s\n' "$(printf '%s' "$ip" | tr -d '[:space:]')"
if ! typ=$(aws --profile "$p" --region "$r" ec2 describe-instances --instance-ids "$iid" \
  --query 'Reservations[0].Instances[0].InstanceType' --output text 2>&1); then
  err "$typ"
fi
printf 'type=%s\n' "$(printf '%s' "$typ" | tr -d '[:space:]')"
REMOTE
)
  den_ec2_kv_reset
  if ! out=$(den_ec2_lima_run "$script" "$DEN_AWS_PROFILE" "$DEN_AWS_REGION" "$DEN_EC2_INSTANCE_ID"); then
    DEN_EC2_ERR="cannot run AWS CLI in Lima via ssh $DEN_EC2_LIMA_HOST"
    return 1
  fi
  den_ec2_kv_parse "$out"
  if [ -n "$KV_ERROR" ]; then
    DEN_EC2_ERR="AWS check failed: $KV_ERROR"
    return 1
  fi
  return 0
}

# Checks expected account, region, instance existence, Name tag and private IP.
# Sets DEN_EC2_ERR and returns 1 on any mismatch. Leaves KV_* populated.
den_ec2_verify() {
  if ! den_ec2_inspect; then
    return 1
  fi
  if [ "$KV_ACCOUNT" != "$DEN_AWS_ACCOUNT_ID" ]; then
    DEN_EC2_ERR="AWS account mismatch: got ${KV_ACCOUNT:-empty}, expected $DEN_AWS_ACCOUNT_ID"
    return 1
  fi
  case $KV_STATE in
    pending|running|shutting-down|terminated|stopping|stopped) ;;
    *) DEN_EC2_ERR="unexpected instance state: ${KV_STATE:-empty}"; return 1 ;;
  esac
  case $KV_AZ in
    "$DEN_AWS_REGION"[a-z]) ;;
    *) DEN_EC2_ERR="region mismatch: instance AZ ${KV_AZ:-empty} is not in $DEN_AWS_REGION"; return 1 ;;
  esac
  if [ "$KV_NAME" != "$DEN_EC2_NAME" ]; then
    DEN_EC2_ERR="instance Name tag mismatch: got ${KV_NAME:-none}, expected $DEN_EC2_NAME"
    return 1
  fi
  if [ "$KV_STATE" != terminated ] && [ "$KV_IP" != "$DEN_EC2_IP" ]; then
    DEN_EC2_ERR="private IP mismatch: got ${KV_IP:-none}, expected $DEN_EC2_IP"
    return 1
  fi
  return 0
}

# Only start-instances and stop-instances exist here: den never creates or
# terminates an instance.
den_ec2_action() { # den_ec2_action start|stop
  local action=$1 script out line state=""
  script=$(cat <<'REMOTE'
action=$1
p=$2
r=$3
iid=$4
export AWS_PAGER=""
if [ "$action" = start ]; then
  op=start-instances
  q='StartingInstances[0].CurrentState.Name'
elif [ "$action" = stop ]; then
  op=stop-instances
  q='StoppingInstances[0].CurrentState.Name'
else
  printf 'error=unsupported action\n'
  exit 0
fi
if ! out=$(aws --profile "$p" --region "$r" ec2 "$op" --instance-ids "$iid" \
  --query "$q" --output text 2>&1); then
  printf 'error=%s\n' "$(printf '%s' "$out" | tr '\n\t' '  ' | cut -c1-300)"
  exit 0
fi
printf 'state=%s\n' "$(printf '%s' "$out" | tr -d '[:space:]')"
REMOTE
)
  if ! out=$(den_ec2_lima_run "$script" "$action" "$DEN_AWS_PROFILE" "$DEN_AWS_REGION" "$DEN_EC2_INSTANCE_ID"); then
    DEN_EC2_ERR="cannot run AWS CLI in Lima via ssh $DEN_EC2_LIMA_HOST"
    return 1
  fi
  while IFS= read -r line; do
    case $line in
      error=*) DEN_EC2_ERR="AWS $action failed: ${line#error=}"; return 1 ;;
      state=*) state=${line#state=} ;;
    esac
  done <<<"$out"
  KV_ACTION_STATE=$state
  return 0
}

den_ec2_wait_state() { # den_ec2_wait_state TARGET [SECS]
  local target=$1 secs=${2:-180} waited=0
  while [ "$waited" -lt "$secs" ]; do
    if ! den_ec2_inspect; then
      return 1
    fi
    if [ "$KV_STATE" = "$target" ]; then
      return 0
    fi
    case $KV_STATE in terminated) DEN_EC2_ERR="instance is terminated"; return 1 ;; esac
    sleep 5
    waited=$((waited + 5))
  done
  DEN_EC2_ERR="timed out after ${secs}s waiting for state $target (now ${KV_STATE:-unknown})"
  return 1
}

# ── Mac side SSH alias and Lima SSM tunnel ───────────────────────────
den_ec2_alias_check() { # sets DEN_EC2_ALIAS_ERR
  local out host proxy
  DEN_EC2_ALIAS_ERR=""
  out=$(ssh -G "$DEN_EC2_SSH_HOST" 2>/dev/null) || {
    DEN_EC2_ALIAS_ERR="ssh config cannot be read"
    return 1
  }
  host=$(printf '%s\n' "$out" | awk '$1 == "hostname" {print $2; exit}')
  proxy=$(printf '%s\n' "$out" | awk '$1 == "proxycommand" { $1=""; sub(/^ /, ""); print; exit }')
  if [ "$host" != "$DEN_EC2_IP" ]; then
    DEN_EC2_ALIAS_ERR="alias $DEN_EC2_SSH_HOST hostname is ${host:-empty}, expected $DEN_EC2_IP"
    return 1
  fi
  case $proxy in
    *"127.0.0.1:43222"*)
      case $proxy in
        *"$DEN_EC2_LIMA_HOST"*) return 0 ;;
      esac
      ;;
  esac
  DEN_EC2_ALIAS_ERR="alias $DEN_EC2_SSH_HOST needs ProxyCommand ssh -W 127.0.0.1:43222 $DEN_EC2_LIMA_HOST"
  return 1
}

den_ec2_ssh_run() { # den_ec2_ssh_run SECS ARGS...
  local secs=$1
  shift
  den_vm_to "$secs" ssh -o BatchMode=yes -o ConnectTimeout=10 \
    -o ForwardAgent=no -o ClearAllForwardings=no "$DEN_EC2_SSH_HOST" "$@"
}

den_ec2_tunnel_status() {
  local script out
  script=$(cat <<'REMOTE'
if command -v ss >/dev/null 2>&1; then
  if ss -ltnH '( sport = :43222 )' 2>/dev/null | grep -q .; then
    printf 'tunnel=up\n'
  else
    printf 'tunnel=down\n'
  fi
elif timeout 3 bash -c 'exec 3<>/dev/tcp/127.0.0.1/43222' >/dev/null 2>&1; then
  printf 'tunnel=up\n'
else
  printf 'tunnel=down\n'
fi
REMOTE
)
  if ! out=$(den_ec2_lima_run "$script"); then
    printf 'unknown'
    return 0
  fi
  case $out in
    *tunnel=up*) printf 'up' ;;
    *tunnel=down*) printf 'down' ;;
    *) printf 'unknown' ;;
  esac
}

den_ec2_ssh_ready() {
  den_ec2_alias_check || return 1
  den_ec2_ssh_run 10 true </dev/null >/dev/null 2>&1
}

den_ec2_wait_ssh() { # den_ec2_wait_ssh [SECS]
  local secs=${1:-120} waited=0
  while [ "$waited" -lt "$secs" ]; do
    if den_ec2_ssh_ready; then
      return 0
    fi
    sleep 5
    waited=$((waited + 5))
  done
  return 1
}

# ── Guest setup (opt-in) ─────────────────────────────────────────────
den_ec2_provision_guest() {
  local gdir='.local/share/den' cmd rex="" host remote
  if ! den_ec2_alias_check; then
    DEN_EC2_ERR=$DEN_EC2_ALIAS_ERR
    return 1
  fi
  if ! git -C "$DEN_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    DEN_EC2_ERR="$DEN_ROOT is not a git checkout; refusing to copy untracked files"
    return 1
  fi
  host=$DEN_EC2_SSH_HOST
  remote=$(cat <<'REMOTE'
set -eu
target="$HOME/$DEN_EC2_GDIR"
stage=$(mktemp -d "$HOME/.den-copy.XXXXXX")
trap 'rm -rf "$stage"' EXIT
tar -xzf - -C "$stage"
if [ ! -x "$stage/bin/den" ] || [ ! -f "$stage/vm/ec2-provision.sh" ]; then
  echo "den archive is incomplete" >&2
  exit 1
fi
if [ -e "$target" ] || [ -L "$target" ]; then
  if [ ! -d "$target" ] || [ -L "$target" ]; then
    echo "refusing to replace $target: not a directory" >&2
    exit 1
  fi
  if [ -n "$(ls -A "$target" 2>/dev/null)" ] && [ ! -e "$target/bin/den" ]; then
    echo "refusing to replace $target: not a den checkout" >&2
    exit 1
  fi
  mkdir -p "$target"
  cp -a "$stage/." "$target/"
  rm -rf "$stage"
  trap - EXIT
else
  mkdir -p "$(dirname "$target")"
  mv "$stage" "$target"
  trap - EXIT
fi
REMOTE
)
  ui_step "copying the den checkout into $host:~/$gdir"
  # Stream only tracked files (never untracked files from the Mac), and never
  # delete an existing directory that is not a den checkout.
  if ! git -C "$DEN_ROOT" ls-files -z |
    tar -C "$DEN_ROOT" --null -T - -czf - 2>/dev/null |
    den_vm_to 300 ssh -o BatchMode=yes -o ConnectTimeout=10 -o ForwardAgent=no "$host" \
      "DEN_EC2_GDIR=$(den_ec2_shq "$gdir") bash -c $(den_ec2_shq "$remote")"; then
    DEN_EC2_ERR="could not copy the den checkout into $host"
    return 1
  fi
  ui_step "provisioning the EC2 guest (Docker, code inbox, idle timer; no privilege/kernel changes or credential copy)"
  cmd="env DEN_GUEST_DIR=$gdir DEN_VM_NAME=ec2 DEN_REPO_URL=$(den_ec2_shq "${REPO_URL:-}") DEN_EC2_EXPECTED_ID=$(den_ec2_shq "$DEN_EC2_INSTANCE_ID") bash -s"
  if ! den_vm_to 3600 ssh -o BatchMode=yes -o ConnectTimeout=10 -o ForwardAgent=no "$host" "$cmd" \
    <"$DEN_ROOT/vm/ec2-provision.sh"; then
    DEN_EC2_ERR="ec2-provision.sh failed on $host"
    return 1
  fi
  ui_ok "EC2 guest provisioning finished"
  # Rex SSH: the Mac's Rex app connects to ssh://den-ec2; install the server.
  if rex=$(den_vm_rex_cli 2>/dev/null) && [ -n "$rex" ]; then
    if den_vm_to 180 "$rex" server install "ssh://$host" --label ec2 --yes >/dev/null 2>&1; then
      ui_ok "Rex server installed in EC2 (Rex host: ssh://$host)"
    else
      ui_warn "could not install the Rex server over ssh $host; in Rex: Add Remote Host ssh://$host"
    fi
  else
    ui_info "Rex CLI not found; in Rex: Add Remote Host ssh://$host after starting the server"
  fi
  ui_info "in VS Code: Remote-SSH to $host; in Rex: Add Remote Host ssh://$host"
  return 0
}

den_ec2_bridge_ctl() { # den_ec2_bridge_ctl enable|disable|status
  bash "${DEN_ROOT}/vm/ec2-bridge.sh" "$1"
}

# Run the sibling `den link` command as a subprocess. On the Mac it delegates
# to Lima via limactl shell, so the Lima VM must already be Running.
den_ec2_link_cmd() { # den_ec2_link_cmd up|down
  local den_cli=""
  if [ -n "${DEN_EC2_DEN_CLI:-}" ]; then
    den_cli=$DEN_EC2_DEN_CLI
  elif command -v den >/dev/null 2>&1; then
    den_cli=$(command -v den)
  elif [ -n "${DEN_ROOT:-}" ] && [ -x "$DEN_ROOT/bin/den" ]; then
    den_cli="$DEN_ROOT/bin/den"
  fi
  if [ -z "$den_cli" ]; then
    ui_warn "den CLI not found; cannot run: den link $1"
    return 1
  fi
  "$den_cli" link "$1" </dev/null
}

# ── den vm ... ec2 commands ──────────────────────────────────────────
den_ec2_cmd() {
  local sub=${1:-}
  if [ $# -gt 0 ]; then
    shift
  fi
  case $sub in
    up) den_ec2_up "$@" ;;
    down) den_ec2_down "$@" ;;
    restart) den_ec2_restart "$@" ;;
    shell) den_ec2_shell "$@" ;;
    status) den_ec2_status "$@" ;;
    *) den_die "usage: den vm up|down|restart|shell|status ec2" ;;
  esac
}

den_ec2_start_verified() {
  ui_step "starting EC2 instance $DEN_EC2_INSTANCE_ID (explicit up only; never create or terminate)"
  if ! den_ec2_action start; then
    return 1
  fi
  ui_ok "start requested (state ${KV_ACTION_STATE:-pending})"
  if ! den_ec2_wait_state running 240; then
    return 1
  fi
  ui_ok "EC2 instance $DEN_EC2_INSTANCE_ID is running"
  return 0
}

den_ec2_up() {
  local do_provision=0 do_bridge=0
  while [ $# -gt 0 ]; do
    case $1 in
      --provision) do_provision=1 ;;
      --bridge) do_bridge=1 ;;
      *) den_die "usage: den vm up ec2 [--provision] [--bridge]" ;;
    esac
    shift
  done
  den_ec2_config_load || den_die "$DEN_EC2_CONFIG_ERR"
  if ! den_ec2_alias_check; then
    ui_warn "$DEN_EC2_ALIAS_ERR"
  fi
  den_ec2_verify || den_die "$DEN_EC2_ERR"
  case $KV_STATE in
    terminated)
      den_die "instance $DEN_EC2_INSTANCE_ID is terminated; den never creates instances"
      ;;
    running)
      ui_ok "EC2 instance $DEN_EC2_INSTANCE_ID is already running"
      ;;
    pending)
      ui_step "waiting for EC2 instance $DEN_EC2_INSTANCE_ID to finish starting"
      if ! den_ec2_wait_state running 240; then
        den_die "$DEN_EC2_ERR"
      fi
      ui_ok "EC2 instance $DEN_EC2_INSTANCE_ID is running"
      ;;
    stopping|shutting-down)
      ui_step "waiting for EC2 instance $DEN_EC2_INSTANCE_ID to finish stopping"
      if ! den_ec2_wait_state stopped 240; then
        den_die "$DEN_EC2_ERR"
      fi
      den_ec2_verify || den_die "$DEN_EC2_ERR"
      if ! den_ec2_start_verified; then
        den_die "$DEN_EC2_ERR"
      fi
      ;;
    stopped)
      if ! den_ec2_start_verified; then
        den_die "$DEN_EC2_ERR"
      fi
      ;;
    *)
      den_die "unexpected instance state: $KV_STATE"
      ;;
  esac
  ui_step "starting the private link (den link up)"
  if den_ec2_link_cmd up; then
    ui_ok "private link transport started (den link up)"
  else
    ui_warn "den link up failed; ssh $DEN_EC2_SSH_HOST may not be ready"
  fi
  if den_ec2_alias_check; then
    ui_step "waiting for the SSM link (ssh $DEN_EC2_SSH_HOST)"
    if den_ec2_wait_ssh "${DEN_EC2_SSH_WAIT:-120}"; then
      ui_ok "ssh $DEN_EC2_SSH_HOST answers (private IP $DEN_EC2_IP)"
      if [ "$do_provision" = 1 ]; then
        if ! den_ec2_provision_guest; then
          den_die "$DEN_EC2_ERR"
        fi
      fi
      if [ "$do_bridge" = 1 ]; then
        if den_ec2_bridge_ctl enable; then
          ui_ok "EC2 Mac bridge enabled (code . inbox and browse relay reverse loopback)"
        else
          ui_warn "could not enable the EC2 Mac bridge"
        fi
      fi
    else
      ui_warn "ssh $DEN_EC2_SSH_HOST is not ready yet; run: den link up, then retry"
      if [ "$do_provision" = 1 ] || [ "$do_bridge" = 1 ]; then
        DEN_EC2_ERR="ssh $DEN_EC2_SSH_HOST is not reachable; run: den link up"
        return 1
      fi
    fi
  else
    ui_warn "$DEN_EC2_ALIAS_ERR"
    if [ "$do_provision" = 1 ] || [ "$do_bridge" = 1 ]; then
      DEN_EC2_ERR=$DEN_EC2_ALIAS_ERR
      return 1
    fi
  fi
  return 0
}

den_ec2_down() {
  if [ $# -gt 0 ]; then
    den_die "den vm down ec2 takes no arguments"
  fi
  den_ec2_config_load || den_die "$DEN_EC2_CONFIG_ERR"
  den_ec2_bridge_ctl disable >/dev/null 2>&1 || true
  ui_step "stopping the private link (den link down)"
  if den_ec2_link_cmd down; then
    ui_ok "private link transport stopped (den link down)"
  else
    ui_warn "den link down failed; stop the link by hand: den link down"
  fi
  den_ec2_verify || den_die "$DEN_EC2_ERR"
  case $KV_STATE in
    terminated) den_die "instance $DEN_EC2_INSTANCE_ID is terminated; den never creates or terminates instances" ;;
    stopped|stopping|shutting-down)
      ui_info "EC2 instance $DEN_EC2_INSTANCE_ID is already $KV_STATE"
      return 0
      ;;
    running|pending)
      ui_step "stopping EC2 instance $DEN_EC2_INSTANCE_ID (stop only; never terminate)"
      if ! den_ec2_action stop; then
        den_die "$DEN_EC2_ERR"
      fi
      ui_ok "stop requested (state ${KV_ACTION_STATE:-stopping}); the instance stops on OS shutdown"
      ui_info "the guest idle-stop timer is independent; nothing starts this instance except den vm up ec2"
      ;;
    *)
      den_die "unexpected instance state: $KV_STATE"
      ;;
  esac
  return 0
}

den_ec2_restart() {
  local bridge=0
  if [ $# -gt 0 ]; then
    den_die "den vm restart ec2 takes no arguments"
  fi
  den_ec2_config_load || den_die "$DEN_EC2_CONFIG_ERR"
  if bash "${DEN_ROOT}/vm/ec2-bridge.sh" status 2>/dev/null | grep -q '^bridge: enabled'; then
    bridge=1
  fi
  den_ec2_down || return 1
  if ! den_ec2_wait_state stopped 240; then
    den_die "$DEN_EC2_ERR"
  fi
  if [ "$bridge" = 1 ]; then
    den_ec2_up --bridge
  else
    den_ec2_up
  fi
}

den_ec2_shell() {
  if [ $# -gt 0 ]; then
    den_die "den vm shell ec2 takes no arguments"
  fi
  den_ec2_config_load || den_die "$DEN_EC2_CONFIG_ERR"
  if ! den_ec2_alias_check; then
    den_die "$DEN_EC2_ALIAS_ERR"
  fi
  exec ssh -o ForwardAgent=no "$DEN_EC2_SSH_HOST"
}

den_ec2_status() {
  local alias_state alias_note tunnel bridge idle_out line check_bits=""
  if [ $# -gt 0 ]; then
    den_die "den vm status ec2 takes no arguments"
  fi
  if ! den_ec2_config_load; then
    printf 'ec2: not configured: %s\n' "$DEN_EC2_CONFIG_ERR"
    return 1
  fi
  printf 'ec2: instance=%s region=%s profile=%s name=%s\n' \
    "$DEN_EC2_INSTANCE_ID" "$DEN_AWS_REGION" "$DEN_AWS_PROFILE" "$DEN_EC2_NAME"
  if ! den_ec2_inspect; then
    printf 'ec2: AWS check failed: %s\n' "$DEN_EC2_ERR"
    return 1
  fi
  printf 'ec2: state=%s type=%s az=%s ip=%s\n' "${KV_STATE:-unknown}" "${KV_TYPE:-unknown}" "${KV_AZ:-unknown}" "${KV_IP:-unknown}"
  [ "$KV_ACCOUNT" = "$DEN_AWS_ACCOUNT_ID" ] && check_bits="$check_bits account=ok" || check_bits="$check_bits account=MISMATCH"
  case $KV_AZ in
    "$DEN_AWS_REGION"[a-z]) check_bits="$check_bits region=ok" ;;
    *) check_bits="$check_bits region=MISMATCH" ;;
  esac
  [ "$KV_STATE" != "" ] && check_bits="$check_bits instance=ok" || check_bits="$check_bits instance=missing"
  [ "$KV_NAME" = "$DEN_EC2_NAME" ] && check_bits="$check_bits name=ok" || check_bits="$check_bits name=MISMATCH"
  if [ "$KV_STATE" = terminated ] || [ "$KV_IP" = "$DEN_EC2_IP" ]; then
    check_bits="$check_bits ip=ok"
  else
    check_bits="$check_bits ip=MISMATCH"
  fi
  printf 'ec2: checks%s\n' "$check_bits"
  tunnel=$(den_ec2_tunnel_status)
  printf 'ec2: link tunnel=%s (Lima 127.0.0.1:43222, managed by den link)\n' "$tunnel"
  if den_ec2_alias_check; then
    alias_state=ok
    alias_note=""
  else
    alias_state=missing
    alias_note=" ($DEN_EC2_ALIAS_ERR)"
  fi
  printf 'ec2: ssh alias %s=%s%s\n' "$DEN_EC2_SSH_HOST" "$alias_state" "$alias_note"
  bridge=$(bash "${DEN_ROOT}/vm/ec2-bridge.sh" status 2>/dev/null | head -n 1) || bridge="bridge: disabled"
  printf 'ec2: %s\n' "${bridge:-bridge: disabled}"
  if [ "$alias_state" = ok ] && den_ec2_ssh_run 10 true </dev/null >/dev/null 2>&1; then
    printf 'ec2: ssh=reachable\n'
    idle_out=$(den_vm_to 20 ssh -o BatchMode=yes -o ConnectTimeout=10 -o ForwardAgent=no \
      "$DEN_EC2_SSH_HOST" bash -s <<'REMOTE' 2>/dev/null || true
if [ -x /usr/local/lib/den/ec2-idle.sh ]; then
  /usr/local/lib/den/ec2-idle.sh check
else
  printf 'idle-stop: not installed (opt-in setup: den vm up ec2 --provision)\n'
fi
REMOTE
)
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      case $line in
        idle-stop:*) printf 'ec2: %s\n' "$line" ;;
        *) printf 'ec2: idle %s\n' "$line" ;;
      esac
    done <<<"$idle_out"
  else
    printf 'ec2: ssh=unreachable (run: den link up, or den vm up ec2)\n'
  fi
  return 0
}
