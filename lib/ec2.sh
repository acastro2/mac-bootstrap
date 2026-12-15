# shellcheck shell=bash
# lib/ec2.sh — opt-in EC2 workstation provider alongside the Lima VM.
# Contract: docs/den/ec2.md, docs/den/access.md and docs/den/CONTRACT.md. Bash 3.2.
#
# Default (DEN_EC2_ACCESS unset or lima): every AWS call runs in the Lima guest
# over `ssh lima-agent`; the Mac reaches EC2 through the pinned `den-ec2` SSH
# alias and the Lima SSM tunnel on 127.0.0.1:43222 held by `den link`.
# Opt-in DEN_EC2_ACCESS=mac-ssm in the Mac's 0600 link.env: AWS calls run on the
# Mac through its own AWS CLI, and a user-only SSM connection forwards loopback
# 127.0.0.1:43226 to EC2 private IP port 22. The `den-ec2` alias is pinned to
# that loopback port; no Lima or `den link` is needed for Mac access.
# `den desktop up|down|status` (lib/desktop.sh) owns the Mac SSM tunnel.
# den never forwards an SSH agent and never copies Mac secrets (root CA private
# key, bulk API keys, AWS credentials) onto EC2. `den vm up ec2` starts an
# existing instance; `den vm replace ec2` is the only path that launches a
# replacement and keeps the old instance stopped unless --terminate-old is
# given.

DEN_EC2_LINK_ENV_DEFAULT="$HOME/.config/den/link.env"
DEN_EC2_SSH_HOST_DEFAULT="den-ec2"
DEN_EC2_LIMA_HOST_DEFAULT="lima-agent"
DEN_EC2_NAME_DEFAULT="den-ec2"
DEN_EC2_MAC_PORT_DEFAULT="43226"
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
  DEN_EC2_ACCESS=""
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
      DEN_EC2_ACCESS) DEN_EC2_ACCESS=$val ;;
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

den_ec2_access_mode() {
  case ${DEN_EC2_ACCESS:-} in
    mac-ssm) printf 'mac-ssm' ;;
    *) printf 'lima' ;;
  esac
}

den_ec2_file_meta() {
  local file=$1 out=""
  case $(uname -s) in
    Darwin) out=$(stat -f '%u %Lp' "$file" 2>/dev/null) || return 1 ;;
    *) out=$(stat -c '%u %a' "$file" 2>/dev/null) || return 1 ;;
  esac
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

den_ec2_require_user_file() { # FILE: sets DEN_EC2_CONFIG_ERR
  local file=$1 meta owner mode oct
  if [ -L "$file" ]; then
    DEN_EC2_CONFIG_ERR="link config must be a regular file, not a symlink: $file"
    return 1
  fi
  if [ ! -f "$file" ]; then
    DEN_EC2_CONFIG_ERR="cannot read $file (run: den link up, or create it with the link settings)"
    return 1
  fi
  if [ ! -r "$file" ]; then
    DEN_EC2_CONFIG_ERR="cannot read $file (not readable)"
    return 1
  fi
  meta=$(den_ec2_file_meta "$file") || {
    DEN_EC2_CONFIG_ERR="cannot stat link config: $file"
    return 1
  }
  owner=${meta%% *}
  mode=${meta#* }
  if [ "$owner" != "$(id -u)" ]; then
    DEN_EC2_CONFIG_ERR="link config must be owned by you: $file"
    return 1
  fi
  case $mode in
    ''|*[!0-7]*) DEN_EC2_CONFIG_ERR="cannot read mode of link config: $file"; return 1 ;;
  esac
  oct=$((8#$mode))
  if [ $((oct & 077)) -ne 0 ]; then
    DEN_EC2_CONFIG_ERR="link config must be user-only (chmod 600): $file"
    return 1
  fi
  return 0
}

den_ec2_config_load() {
  local file=${DEN_EC2_LINK_ENV:-$DEN_EC2_LINK_ENV_DEFAULT}
  DEN_EC2_CONFIG_ERR=""
  if ! den_ec2_require_user_file "$file"; then
    return 1
  fi
  if ! den_ec2_env_load "$file"; then
    DEN_EC2_CONFIG_ERR="cannot read $file (run: den link up, or create it with the link settings)"
    return 1
  fi
  case ${DEN_EC2_ACCESS:-} in
    ''|lima|mac-ssm) ;;
    broker)
      DEN_EC2_CONFIG_ERR="DEN_EC2_ACCESS=broker is not implemented (no fake broker); use mac-ssm or remove the key"
      return 1
      ;;
    *)
      DEN_EC2_CONFIG_ERR="DEN_EC2_ACCESS is invalid in $file (use mac-ssm, or remove it for the default Lima route)"
      return 1
      ;;
  esac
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
  if [ "$(den_ec2_access_mode)" = mac-ssm ] && [ -z "${DEN_SSM_JUMP:-}" ]; then
    DEN_EC2_CONFIG_ERR="DEN_SSM_JUMP is missing in $file (required for DEN_EC2_ACCESS=mac-ssm)"
    return 1
  fi
  DEN_EC2_LIMA_HOST=${DEN_EC2_LIMA_HOST:-$DEN_EC2_LIMA_HOST_DEFAULT}
  DEN_EC2_SSH_HOST=${DEN_EC2_SSH_HOST:-$DEN_EC2_SSH_HOST_DEFAULT}
  return 0
}

# ── AWS CLI transport: Lima default, or the Mac for DEN_EC2_ACCESS=mac-ssm ──
den_ec2_lima_run() { # den_ec2_lima_run SCRIPT ARG...
  local script=$1 a cmd="bash -s --"
  shift
  for a in "$@"; do
    cmd="$cmd $(den_ec2_shq "$a")"
  done
  den_vm_to 30 ssh -o BatchMode=yes -o ConnectTimeout=10 -o ForwardAgent=no "$DEN_EC2_LIMA_HOST" "$cmd" <<<"$script"
}

den_ec2_mac_path() {
  case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$PATH:$HOME/.local/bin" ;; esac
  case ":$PATH:" in *":/opt/homebrew/bin:"*) ;; *) PATH="$PATH:/opt/homebrew/bin" ;; esac
  export PATH
}

den_ec2_mac_run() { # den_ec2_mac_run SCRIPT ARG...
  local script=$1 a cmd="bash -s --"
  shift
  for a in "$@"; do
    cmd="$cmd $(den_ec2_shq "$a")"
  done
  den_ec2_mac_path
  den_vm_to 30 bash -c "$cmd" <<<"$script"
}

den_ec2_aws_run() {
  case $(den_ec2_access_mode) in
    mac-ssm) den_ec2_mac_run "$@" ;;
    *) den_ec2_lima_run "$@" ;;
  esac
}

den_ec2_aws_run_err() {
  case $(den_ec2_access_mode) in
    mac-ssm) printf 'cannot run AWS CLI on the Mac (need aws in PATH, /opt/homebrew/bin or ~/.local/bin)' ;;
    *) printf 'cannot run AWS CLI in Lima via ssh %s' "$DEN_EC2_LIMA_HOST" ;;
  esac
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
export PATH="$PATH:$HOME/.local/bin:/home/linuxbrew/.linuxbrew/bin"
err() {
  printf 'error=%s\n' "$(printf '%s' "$1" | tr '\n\t' '  ' | cut -c1-300)"
  exit 0
}
if ! command -v aws >/dev/null 2>&1; then
  if [ "$(uname -s)" = Darwin ]; then
    err "aws CLI is not installed on the Mac (checked PATH, /opt/homebrew/bin, $HOME/.local/bin)"
  else
    err "aws CLI is not installed in the Lima guest"
  fi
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
  if ! out=$(den_ec2_aws_run "$script" "$DEN_AWS_PROFILE" "$DEN_AWS_REGION" "$DEN_EC2_INSTANCE_ID"); then
    DEN_EC2_ERR=$(den_ec2_aws_run_err)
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
export PATH="$PATH:$HOME/.local/bin:/home/linuxbrew/.linuxbrew/bin"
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
  if ! out=$(den_ec2_aws_run "$script" "$action" "$DEN_AWS_PROFILE" "$DEN_AWS_REGION" "$DEN_EC2_INSTANCE_ID"); then
    DEN_EC2_ERR=$(den_ec2_aws_run_err)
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

# ── Mac side SSH alias and SSM tunnels ────────────────────────────────
den_ec2_tunnel_port_open() { # HOST PORT
  local host=$1 port=$2
  if command -v nc >/dev/null 2>&1; then
    if den_vm_to 3 nc -z -w 1 "$host" "$port" >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP@"$host":"$port" -sTCP:LISTEN >/dev/null 2>&1 && return 0
  fi
  return 1
}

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
  if [ "$(den_ec2_access_mode)" = mac-ssm ]; then
    case $proxy in
      *lima-agent*|*limactl*)
        DEN_EC2_ALIAS_ERR="alias $DEN_EC2_SSH_HOST must not use Lima; use ProxyCommand nc 127.0.0.1:$DEN_EC2_MAC_PORT_DEFAULT"
        return 1
        ;;
    esac
    if printf '%s\n' "$proxy" | grep -Eq "(^|[[:space:]])127\\.0\\.0\\.1[: ]$DEN_EC2_MAC_PORT_DEFAULT([[:space:]]|$)"; then
      return 0
    fi
    DEN_EC2_ALIAS_ERR="alias $DEN_EC2_SSH_HOST needs ProxyCommand to 127.0.0.1:$DEN_EC2_MAC_PORT_DEFAULT (Mac SSM tunnel)"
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
  if [ "$(den_ec2_access_mode)" = mac-ssm ]; then
    if den_ec2_tunnel_port_open 127.0.0.1 "$DEN_EC2_MAC_PORT_DEFAULT"; then
      printf 'up'
    else
      printf 'down'
    fi
    return 0
  fi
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
  ui_step "provisioning the EC2 guest (Docker, code inbox, browse relay, idle timer; no privilege/kernel changes or credential copy)"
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
  # The bridge checks the alias by the rule of den_ec2_alias_check for this mode.
  DEN_EC2_ACCESS="$(den_ec2_access_mode)" bash "${DEN_ROOT}/vm/ec2-bridge.sh" "$1"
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
den_ec2_file_backup() { # den_ec2_file_backup FILE STAMP
  local file=$1 stamp=$2
  [ -e "$file" ] || return 0
  cp -p "$file" "$file.bak.$stamp" || return 1
  chmod 600 "$file.bak.$stamp" 2>/dev/null || true
}

den_ec2_link_env_set() { # den_ec2_link_env_set FILE KEY VALUE
  local file=$1 key=$2 val=$3 dir tmp line found=0
  dir=$(dirname "$file")
  tmp=$(mktemp "$dir/.link.env.XXXXXX") || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in
      "$key="*) printf '%s=%s\n' "$key" "$val"; found=1 ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <"$file" >"$tmp"
  [ "$found" = 1 ] || printf '%s=%s\n' "$key" "$val" >>"$tmp"
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$file"
}

den_ec2_ssh_config_set_host() { # den_ec2_ssh_config_set_host FILE ALIAS IP
  local file=$1 alias=$2 ip=$3 tmp
  tmp=$(mktemp "${file}.XXXXXX") || return 1
  if awk -v host="$alias" -v ip="$ip" '
    BEGIN { inblock = 0; done = 0 }
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (line ~ /^Host[[:space:]]+/) {
        n = split(line, a, /[[:space:]]+/)
        inblock = 0
        for (i = 2; i <= n; i++) if (a[i] == host) inblock = 1
        print
        next
      }
      if (inblock && line ~ /^HostName[[:space:]]+/ && !done) {
        print "  HostName " ip
        done = 1
        next
      }
      print
    }
    END { exit(done ? 0 : 1) }
  ' "$file" >"$tmp"; then
    chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$file"
  else
    rm -f "$tmp"
    return 1
  fi
}

den_ec2_update_known_hosts() { # den_ec2_update_known_hosts KEYS STAMP
  local keys=$1 stamp=$2 alias khfile tmp new
  alias=$(ssh -G "$DEN_EC2_SSH_HOST" 2>/dev/null | awk '$1 == "hostkeyalias" {print $2; exit}')
  [ -n "$alias" ] || alias=$DEN_EC2_SSH_HOST
  khfile=$(ssh -G "$DEN_EC2_SSH_HOST" 2>/dev/null | awk '$1 == "userknownhostsfile" {print $2; exit}')
  [ -n "$khfile" ] || khfile="$HOME/.ssh/known_hosts"
  # shellcheck disable=SC2088  # ssh -G normally expands ~ already; cover older builds.
  case $khfile in '~/'*) khfile="$HOME/${khfile#\~/}" ;; esac
  new=$(printf '%s\n' "$keys" | awk -v alias="$alias" '
    $2 ~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)$/ && $3 != "" {
      print alias, $2, $3
    }')
  [ -n "$new" ] || return 1
  tmp=$(mktemp "${khfile}.XXXXXX") || return 1
  if [ -f "$khfile" ]; then
    cp -p "$khfile" "$khfile.bak.$stamp" 2>/dev/null || true
    grep -v "^${alias}[ ,]" "$khfile" >"$tmp" 2>/dev/null || true
  fi
  printf '%s\n' "$new" >>"$tmp"
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$khfile"
}

den_ec2_replace_probe_uuid() {
  local out
  out=$(den_ec2_ssh_run 25 bash -s -- <<'REMOTE' 2>/dev/null
set -eu
src=$(findmnt -n -o SOURCE /home/ubuntu)
root_src=$(findmnt -n -o SOURCE /)
[ "$src" != "$root_src" ] || { echo "home is still on the root disk" >&2; exit 1; }
[ -L /home/acastro20.guest ] && [ "$(readlink /home/acastro20.guest)" = /home/ubuntu ] || {
  echo "guest symlink /home/acastro20.guest missing" >&2
  exit 1
}
sudo -n blkid -s UUID -o value "$src"
REMOTE
) || return 1
  printf '%s' "$out" | tr -d '\r' | tail -n 1
}

den_ec2_replace() {
  local dry=0 confirm=0 snapshot=1 terminate=0 provision=1 data_uuid="" data_volume=""
  local instance_type="" root_size="" ami="" was_bridge=0 old_id new_id new_ip snapshot_id
  local stamp linkfile sshcfg rargs tmps out line keys i
  while [ $# -gt 0 ]; do
    case $1 in
      --dry-run) dry=1 ;;
      --yes) confirm=1 ;;
      --no-snapshot) snapshot=0 ;;
      --terminate-old) terminate=1 ;;
      --skip-provision) provision=0 ;;
      --data-uuid) shift; [ $# -gt 0 ] || den_die "--data-uuid needs a value"; data_uuid=$1 ;;
      --data-volume) shift; [ $# -gt 0 ] || den_die "--data-volume needs a value"; data_volume=$1 ;;
      --instance-type) shift; [ $# -gt 0 ] || den_die "--instance-type needs a value"; instance_type=$1 ;;
      --root-size-gib) shift; [ $# -gt 0 ] || den_die "--root-size-gib needs a value"; root_size=$1 ;;
      --ami) shift; [ $# -gt 0 ] || den_die "--ami needs a value"; ami=$1 ;;
      *) den_die "usage: den vm replace ec2 [--dry-run] [--yes] [--no-snapshot] [--terminate-old] [--skip-provision] [--instance-type TYPE] [--root-size-gib N] [--ami AMI] [--data-volume VOL] [--data-uuid UUID]" ;;
    esac
    shift
  done
  case $root_size in ''|*[!0-9]*) [ -z "$root_size" ] || den_die "--root-size-gib must be a number" ;; esac
  den_ec2_config_load || den_die "$DEN_EC2_CONFIG_ERR"
  den_ec2_verify || den_die "$DEN_EC2_ERR"
  if [ -z "$data_uuid" ]; then
    if [ "$KV_STATE" != running ]; then
      den_die "instance is $KV_STATE; start it or pass --data-uuid"
    fi
    if ! den_ec2_alias_check; then
      den_die "$DEN_EC2_ALIAS_ERR"
    fi
    data_uuid=$(den_ec2_replace_probe_uuid) || den_die "could not read the home data UUID over ssh den-ec2; pass --data-uuid"
  fi
  case $data_uuid in ''|*[!0-9a-fA-F-]*) den_die "--data-uuid must contain only hex digits and dashes" ;; esac
  if [ "$dry" = 0 ] && [ "$confirm" != 1 ]; then
    den_die "replacement requires --yes (use --dry-run first)"
  fi

  rargs=""
  if [ "$dry" = 1 ]; then rargs="--dry-run"; else rargs="--yes"; fi
  [ "$snapshot" = 0 ] && rargs="$rargs --no-snapshot"
  [ "$terminate" = 1 ] && rargs="$rargs --terminate-old"
  [ -n "$instance_type" ] && rargs="$rargs --instance-type $(den_ec2_shq "$instance_type")"
  [ -n "$root_size" ] && rargs="$rargs --root-size-gib $(den_ec2_shq "$root_size")"
  [ -n "$ami" ] && rargs="$rargs --ami $(den_ec2_shq "$ami")"
  [ -n "$data_volume" ] && rargs="$rargs --data-volume $(den_ec2_shq "$data_volume")"
  rargs="$rargs --data-uuid $(den_ec2_shq "$data_uuid")"
  [ "$dry" = 0 ] && rargs="$rargs --update-link-env"

  if [ "$dry" = 0 ]; then
    old_id=$DEN_EC2_INSTANCE_ID
    if bash "${DEN_ROOT}/vm/ec2-bridge.sh" status 2>/dev/null | grep -q '^bridge: enabled'; then
      was_bridge=1
      den_ec2_bridge_ctl disable >/dev/null 2>&1 || true
    fi
    if [ "$(den_ec2_access_mode)" = mac-ssm ]; then
      if declare -F den_desktop_stop_owned >/dev/null 2>&1; then
        den_desktop_stop_owned >/dev/null 2>&1 || true
      fi
    else
      den_ec2_link_cmd down >/dev/null 2>&1 || true
    fi
    ui_step "replacing EC2 instance $old_id around data volume (snapshot=$snapshot)"
  fi

  tmps=$(mktemp "${TMPDIR:-/tmp}/den-ec2-replace.XXXXXX") || den_die "cannot create temporary output file"
  if [ "$(den_ec2_access_mode)" = mac-ssm ]; then
    den_ec2_mac_path
    if ! den_vm_to 3600 bash -c "bash -s -- $rargs --expected-instance-id $(den_ec2_shq "$DEN_EC2_INSTANCE_ID")" <"$DEN_ROOT/vm/ec2-replace.sh" >"$tmps"; then
      rm -f "$tmps"
      den_die "EC2 replacement failed; old instance was not terminated (see log above)"
    fi
  else
    if ! den_vm_to 3600 ssh -o BatchMode=yes -o ConnectTimeout=10 -o ForwardAgent=no "$DEN_EC2_LIMA_HOST" \
      "bash -s -- $rargs --expected-instance-id $(den_ec2_shq "$DEN_EC2_INSTANCE_ID")" <"$DEN_ROOT/vm/ec2-replace.sh" >"$tmps"; then
      rm -f "$tmps"
      den_die "EC2 replacement failed; old instance was not terminated (see log above)"
    fi
  fi
  out=$(cat "$tmps")
  rm -f "$tmps"

  if [ "$dry" = 1 ]; then
    printf '%s\n' "$out" | while IFS= read -r line; do
      case $line in
        DRY_RUN=*) ui_ok "EC2 replacement plan checked (${line#DRY_RUN=})" ;;
        OLD_INSTANCE_ID=*) ui_info "old instance: ${line#OLD_INSTANCE_ID=}" ;;
        DATA_VOLUME_ID=*) ui_info "data volume: ${line#DATA_VOLUME_ID=}" ;;
        NEW_INSTANCE_TYPE=*) ui_info "new instance type: ${line#NEW_INSTANCE_TYPE=}" ;;
        NEW_ROOT_GIB=*) ui_info "new root size: ${line#NEW_ROOT_GIB=} GiB" ;;
        *) printf '%s\n' "$line" ;;
      esac
    done
    return 0
  fi

  new_id="" new_ip="" snapshot_id=""
  while IFS= read -r line; do
    case $line in
      NEW_INSTANCE_ID=*) new_id=${line#NEW_INSTANCE_ID=} ;;
      NEW_PRIVATE_IP=*) new_ip=${line#NEW_PRIVATE_IP=} ;;
      SNAPSHOT_ID=*) snapshot_id=${line#SNAPSHOT_ID=} ;;
    esac
  done <<<"$out"
  [ -n "$new_id" ] && [ -n "$new_ip" ] || den_die "replacement returned no new instance details"

  stamp=$(date +%Y%m%d%H%M%S)
  linkfile=${DEN_EC2_LINK_ENV:-$DEN_EC2_LINK_ENV_DEFAULT}
  sshcfg="$HOME/.ssh/config"
  ui_step "updating Mac link.env, SSH alias hostname and known_hosts"
  den_ec2_file_backup "$linkfile" "$stamp" || den_die "cannot back up $linkfile"
  den_ec2_link_env_set "$linkfile" DEN_EC2_INSTANCE_ID "$new_id" || den_die "cannot update $linkfile"
  den_ec2_link_env_set "$linkfile" DEN_EC2_IP "$new_ip" || den_die "cannot update $linkfile"
  den_ec2_file_backup "$sshcfg" "$stamp" || den_die "cannot back up $sshcfg"
  den_ec2_ssh_config_set_host "$sshcfg" "$DEN_EC2_SSH_HOST" "$new_ip" || den_die "could not update HostName for $DEN_EC2_SSH_HOST in $sshcfg"
  den_ec2_config_load || den_die "$DEN_EC2_CONFIG_ERR"
  keys=""
  i=0
  if [ "$(den_ec2_access_mode)" = mac-ssm ]; then
    if declare -F den_desktop_tunnel_ensure >/dev/null 2>&1; then
      if ! den_desktop_tunnel_ensure >/dev/null 2>&1; then
        ui_warn "Mac SSM tunnel failed after replacement; retry: den desktop up"
      fi
    fi
    while [ "$i" -lt 20 ]; do
      keys=$(den_vm_to 15 ssh-keyscan -T 5 -p "$DEN_EC2_MAC_PORT_DEFAULT" 127.0.0.1 2>/dev/null || true)
      case $keys in *" ssh-"*) break ;; esac
      sleep 2
      i=$((i + 1))
    done
  else
    if ! den_ec2_link_cmd up >/dev/null 2>&1; then
      ui_warn "den link up failed after replacement; retry: den link up"
    fi
    while [ "$i" -lt 20 ]; do
      keys=$(den_vm_to 15 ssh -o BatchMode=yes -o ConnectTimeout=10 -o ForwardAgent=no "$DEN_EC2_LIMA_HOST" \
        "ssh-keyscan -T 5 -p 43222 127.0.0.1 2>/dev/null" 2>/dev/null || true)
      case $keys in *" ssh-"*) break ;; esac
      sleep 2
      i=$((i + 1))
    done
  fi
  if [ -z "$keys" ]; then
    den_die "new instance SSH host key not reachable through Lima 127.0.0.1:43222; update known_hosts by hand"
  fi
  den_ec2_update_known_hosts "$keys" "$stamp" || den_die "could not update known_hosts for $DEN_EC2_SSH_HOST"
  if ! den_ec2_wait_ssh 60; then
    den_die "new instance $new_id is running but ssh $DEN_EC2_SSH_HOST did not answer; check ssh config and known_hosts"
  fi
  ui_ok "EC2 replaced: $old_id -> $new_id at $new_ip (old instance left stopped)"
  [ -n "$snapshot_id" ] && ui_info "data volume snapshot: $snapshot_id"
  if [ "$provision" = 1 ]; then
    ui_step "provisioning the replacement instance"
    if ! den_ec2_provision_guest; then
      ui_warn "EC2 guest provisioning failed: $DEN_EC2_ERR (run: den vm up ec2 --provision)"
    fi
  fi
  if [ "$was_bridge" = 1 ]; then
    if den_ec2_bridge_ctl enable; then
      ui_ok "EC2 Mac bridge re-enabled"
    else
      ui_warn "could not re-enable the EC2 Mac bridge"
    fi
  fi
  ui_info "verify: den vm status ec2; ssh den-ec2; old instance $old_id stays stopped for rollback"
  return 0
}

den_ec2_provision_cmd() {
  if [ $# -gt 0 ]; then
    den_die "den vm provision ec2 takes no arguments"
  fi
  den_ec2_config_load || den_die "$DEN_EC2_CONFIG_ERR"
  if ! den_ec2_alias_check; then
    den_die "$DEN_EC2_ALIAS_ERR"
  fi
  if ! den_ec2_provision_guest; then
    den_die "$DEN_EC2_ERR"
  fi
}

den_ec2_snapshot_cmd() {
  local dry=0 description="" script out line volume="" snapshot=""
  while [ $# -gt 0 ]; do
    case $1 in
      --dry-run) dry=1 ;;
      --description) shift; [ $# -gt 0 ] || den_die "--description needs a value"; description=$1 ;;
      *) den_die "usage: den vm snapshot ec2 [--dry-run] [--description TEXT]" ;;
    esac
    shift
  done
  den_ec2_config_load || den_die "$DEN_EC2_CONFIG_ERR"
  den_ec2_verify || den_die "$DEN_EC2_ERR"
  case $KV_STATE in
    running|stopped) ;;
    *) den_die "instance $DEN_EC2_INSTANCE_ID is $KV_STATE; snapshot needs a running or stopped instance" ;;
  esac
  script=$(cat <<'REMOTE'
p=$1
r=$2
iid=$3
dry=$4
desc=$5
export AWS_PAGER=""
export PATH="$PATH:$HOME/.local/bin:/home/linuxbrew/.linuxbrew/bin"
if ! command -v aws >/dev/null 2>&1; then
  printf 'error=aws CLI is not installed\n'; exit 0
fi
q="Reservations[0].Instances[0]"
root=$(aws --profile "$p" --region "$r" ec2 describe-instances --instance-ids "$iid" --query "$q.RootDeviceName" --output text 2>&1) || {
  printf 'error=%s\n' "$(printf '%s' "$root" | tr '\n\t' '  ' | cut -c1-300)"; exit 0; }
vols=$(aws --profile "$p" --region "$r" ec2 describe-instances --instance-ids "$iid" --query "$q.BlockDeviceMappings[?DeviceName!='$root'].Ebs.VolumeId" --output text 2>&1) || {
  printf 'error=%s\n' "$(printf '%s' "$vols" | tr '\n\t' '  ' | cut -c1-300)"; exit 0; }
set -- $vols
[ $# -eq 1 ] || { printf 'error=found %s non-root volumes; pass a single data volume setup\n' "$#"; exit 0; }
vol=$1
enc=$(aws --profile "$p" --region "$r" ec2 describe-volumes --volume-ids "$vol" --query 'Volumes[0].Encrypted' --output text 2>&1) || {
  printf 'error=%s\n' "$(printf '%s' "$enc" | tr '\n\t' '  ' | cut -c1-300)"; exit 0; }
enc=$(printf '%s' "$enc" | tr 'A-Z' 'a-z')
[ "$enc" = true ] || { printf 'error=data volume %s is not encrypted\n' "$vol"; exit 0; }
printf 'volume=%s\n' "$vol"
if [ "$dry" = 1 ]; then
  printf 'dry_run=1\n'
  exit 0
fi
[ -n "$desc" ] || desc="den ec2 manual snapshot $(date -u +%Y%m%dT%H%M%SZ)"
if ! snap=$(aws --profile "$p" --region "$r" ec2 create-snapshot --volume-id "$vol" --description "$desc" \
  --tag-specifications 'ResourceType=snapshot,Tags=[{Key=CreatedBy,Value=den-ec2-snapshot}]' \
  --query SnapshotId --output text 2>&1); then
  printf 'error=%s\n' "$(printf '%s' "$snap" | tr '\n\t' '  ' | cut -c1-300)"; exit 0
fi
printf 'snapshot=%s\n' "$(printf '%s' "$snap" | tr -d '[:space:]')"
REMOTE
)
  if ! out=$(den_ec2_aws_run "$script" "$DEN_AWS_PROFILE" "$DEN_AWS_REGION" "$DEN_EC2_INSTANCE_ID" "$dry" "$description"); then
    den_die "$(den_ec2_aws_run_err)"
  fi
  while IFS= read -r line; do
    case $line in
      error=*) den_die "EC2 snapshot failed: ${line#error=}" ;;
      volume=*) volume=${line#volume=} ;;
      snapshot=*) snapshot=${line#snapshot=} ;;
    esac
  done <<<"$out"
  [ -n "$volume" ] || den_die "EC2 snapshot: could not find the data volume"
  if [ "$dry" = 1 ]; then
    ui_ok "EC2 snapshot plan checked: volume $volume (encrypted non-root data volume); no snapshot created"
    return 0
  fi
  [ -n "$snapshot" ] || den_die "EC2 snapshot returned no snapshot id"
  ui_ok "EC2 data volume snapshot created: $snapshot (from $volume)"
  return 0
}

den_ec2_cmd() {
  local sub=${1:-}
  if [ $# -gt 0 ]; then
    shift
  fi
  case $sub in
    up) den_ec2_up "$@" ;;
    down) den_ec2_down "$@" ;;
    restart) den_ec2_restart "$@" ;;
    replace) den_ec2_replace "$@" ;;
    provision) den_ec2_provision_cmd "$@" ;;
    snapshot) den_ec2_snapshot_cmd "$@" ;;
    shell) den_ec2_shell "$@" ;;
    status) den_ec2_status "$@" ;;
    *) den_die "usage: den vm up|down|restart|replace|provision|snapshot|shell|status ec2" ;;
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
  if [ "$(den_ec2_access_mode)" = mac-ssm ]; then
    ui_step "starting the Mac SSM tunnel (127.0.0.1:43226, no Lima or den link)"
    if ! declare -F den_desktop_tunnel_ensure >/dev/null 2>&1; then
      DEN_EC2_ERR="lib/desktop.sh is not loaded; cannot start Mac desktop access"
      ui_warn "$DEN_EC2_ERR"
      if [ "$do_provision" = 1 ] || [ "$do_bridge" = 1 ]; then
        return 1
      fi
      return 0
    fi
    if den_desktop_tunnel_ensure; then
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
      ui_warn "${DEN_DESKTOP_ERR:-Mac SSM tunnel failed}"
      if [ "$do_provision" = 1 ] || [ "$do_bridge" = 1 ]; then
        DEN_EC2_ERR=${DEN_DESKTOP_ERR:-Mac SSM tunnel failed}
        return 1
      fi
    fi
    return 0
  fi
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
          ui_ok "EC2 Mac bridge enabled (code . inbox and browse relay local forward)"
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
  if [ "$(den_ec2_access_mode)" = mac-ssm ]; then
    if declare -F den_desktop_stop_owned >/dev/null 2>&1 && den_desktop_stop_owned; then
      ui_ok "Mac SSM tunnel stopped (EC2 instance stop follows)"
    else
      ui_info "Mac SSM tunnel was not running"
    fi
  else
    ui_step "stopping the private link (den link down)"
    if den_ec2_link_cmd down; then
      ui_ok "private link transport stopped (den link down)"
    else
      ui_warn "den link down failed; stop the link by hand: den link down"
    fi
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
  if [ "$(den_ec2_access_mode)" = mac-ssm ]; then
    printf 'ec2: link tunnel=%s (Mac 127.0.0.1:43226, managed by den desktop)\n' "$tunnel"
  else
    printf 'ec2: link tunnel=%s (Lima 127.0.0.1:43222, managed by den link)\n' "$tunnel"
  fi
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
    if [ "$(den_ec2_access_mode)" = mac-ssm ]; then
      printf 'ec2: ssh=unreachable (run: den desktop up)\n'
    else
      printf 'ec2: ssh=unreachable (run: den link up, or den vm up ec2)\n'
    fi
  fi
  return 0
}
