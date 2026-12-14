#!/bin/bash
# vm/link.sh — private Lima <-> EC2 link for selected loopback dev services.
# Runs in the Linux Lima guest. The Mac side (`den link`) delegates here.
#
#   check FILE     validate the named-services allowlist; no network, no AWS
#   transport      foreground SSM tunnel only (no services.conf)
#   up|down        install/enable or stop managed systemd user services
#   share|unshare  add or revoke one allowlisted service forward, non-interactive
#   status         show host, unit state, allowlist, and active shares
#   forward        internal systemd supervisor: SSH control master + expiry loop
#
# The allowlist (~/.config/den/services.conf) names allowed services. Active
# shares are on demand, kept in ~/.local/state/den-link, and expire. share and
# unshare use the existing SSH control master so the SSM transport session is
# never dropped. Security boundary: link.env, services.conf and share state are
# parsed, never sourced. link.env must be user-only and checked against AWS.
# The service key is dedicated, limited on EC2 to explicit loopback TCP ports,
# no shell, no PTY, with a pinned EC2 host key. Bash 3.2 compatible.
set -u

# Lima's user services lack both the Session Manager plugin and Homebrew paths.
export PATH="$PATH:$HOME/.local/bin:/home/linuxbrew/.linuxbrew/bin"

LINK_CONFIG="$HOME/.config/den/link.env"
LINK_SERVICES="$HOME/.config/den/services.conf"
LINK_SSH_KEY="$HOME/.ssh/den-link-ed25519"
LINK_KNOWN_HOSTS="$HOME/.ssh/den-link-known_hosts"
LINK_SSH_USER=den-link
LINK_LOCAL_HOST=127.0.0.1
LINK_LOCAL_PORT=43222
LINK_EC2_SSH_PORT=22
LINK_DOC_NAME=AWS-StartPortForwardingSessionToRemoteHost
LINK_DATA_DIR="$HOME/.local/share/den-link"
LINK_UNIT_DIR="$HOME/.config/systemd/user"
LINK_UNIT_TRANSPORT=den-link-transport.service
LINK_UNIT_FORWARD=den-link.service
LINK_STATE_DIR="$HOME/.local/state/den-link"
LINK_SHARES_FILE="$LINK_STATE_DIR/shares"
LINK_ACTIVE_FILE="$LINK_STATE_DIR/active"
LINK_LOCK_FILE="$LINK_STATE_DIR/lock"
LINK_CTL_SOCKET="$LINK_STATE_DIR/control.sock"
LINK_DEFAULT_TTL=3600
LINK_MAX_TTL=604800

LINK_SVC_NAMES=()
LINK_SVC_PEERS=()
LINK_SVC_SRCS=()
LINK_SVC_DSTS=()
LINK_SVC_COUNT=0

SHARE_NAMES=()
SHARE_PEERS=()
SHARE_SRCS=()
SHARE_DSTS=()
SHARE_EXPIRIES=()
SHARE_COUNT=0

ACTIVE_PEERS=()
ACTIVE_SRCS=()
ACTIVE_DSTS=()
ACTIVE_COUNT=0

RECON_PEERS=()
RECON_SRCS=()
RECON_DSTS=()

LINK_FWD_ARGS=()
LINK_SSH_PID=""

SHARE_PEER=""
SHARE_SRC=""
SHARE_DST=""
SHARE_TTL=""
MATCH_NAME=""
MATCH_DST=""

link_err() {
  printf 'den link: %s\n' "$*" >&2
}

link_die() {
  link_err "$*"
  exit 1
}

link_usage() {
  cat <<'EOF'
Usage:
  den link check [CONFIG]              validate services allowlist (default ~/.config/den/services.conf)
  den link transport                   foreground SSM tunnel only; no services.conf is read
  den link up                          Linux Lima guest: install and start managed user services
  den link down                        Linux Lima guest: stop, disable, and clear shares
  den link share PEER SOURCE [DEST]    add/refresh a temporary allowlisted forward (PEER: lima|ec2)
  den link unshare PEER SOURCE [DEST]  revoke one or all matching forwards
  den link status                      show host, units, allowlist, and active shares

Config in the Lima guest:
  ~/.config/den/link.env       user-only (0600), never sourced
  ~/.config/den/services.conf  named allowlist: name lima|ec2 source_port destination_port
Active shares live in ~/.local/state/den-link and expire. share supports
--ttl SECONDS or DEN_LINK_TTL (default 3600, max 604800).
Docs: docs/den/link.md
EOF
}

link_require_linux() {
  if [ "$(uname -s)" != Linux ]; then
    link_die "$1 runs in the Linux Lima guest; on the Mac run: den link $1"
  fi
}

link_now() {
  date +%s
}

link_valid_port() {
  case $1 in
    ''|0*|*[!0-9]*) return 1 ;;
  esac
  if [ "${#1}" -gt 4 ]; then
    return 1
  fi
  [ "$1" -ge 1024 ] && [ "$1" -le 9999 ]
}

link_valid_private_ipv4() {
  local ip=$1 o1 o2 o3 o4 o
  case $ip in
    *[!0-9.]*) return 1 ;;
  esac
  IFS=. read -r o1 o2 o3 o4 <<<"$ip"
  for o in "$o1" "$o2" "$o3" "$o4"; do
    case $o in
      ''|0?*|*[!0-9]*) return 1 ;;
    esac
    if [ "${#o}" -gt 3 ]; then
      return 1
    fi
    if [ "$o" -gt 255 ]; then
      return 1
    fi
  done
  case $o1 in
    10) return 0 ;;
    172) [ "$o2" -ge 16 ] && [ "$o2" -le 31 ] ;;
    192) [ "$o2" -eq 168 ] ;;
    *) return 1 ;;
  esac
}

link_valid_profile() {
  case $1 in
    [A-Za-z0-9]*) ;;
    *) return 1 ;;
  esac
  case $1 in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

link_valid_region() {
  case $1 in
    [a-z]*) ;;
    *) return 1 ;;
  esac
  case $1 in
    *[!a-z0-9-]*) return 1 ;;
  esac
  return 0
}

link_valid_aws_id() {
  local v=$1 rest
  case $v in
    i-*) rest=${v#i-} ;;
    mi-*) rest=${v#mi-} ;;
    *) return 1 ;;
  esac
  case $rest in
    ''|*[!0-9a-fA-F]*) return 1 ;;
  esac
  [ "${#rest}" -ge 8 ] && [ "${#rest}" -le 32 ]
}

link_valid_ec2_id() {
  case $1 in
    i-*) link_valid_aws_id "$1" ;;
    *) return 1 ;;
  esac
}

link_valid_account() {
  case $1 in
    *[!0-9]*) return 1 ;;
  esac
  [ "${#1}" -eq 12 ]
}

# Graph reachability over the source_port -> destination_port map of every
# rule, so a port cycle is caught on one peer and across lima/ec2.
link_port_reaches() {
  local target=$1 stack=$2 cur next visited i
  visited=" "
  while [ -n "$stack" ]; do
    cur=${stack%% *}
    case $stack in
      *' '*) stack=${stack#* } ;;
      *) stack="" ;;
    esac
    case " $visited " in
      *" $cur "*) continue ;;
    esac
    visited="$visited$cur "
    if [ "$cur" = "$target" ]; then
      return 0
    fi
    for ((i = 0; i < LINK_SVC_COUNT; i++)); do
      if [ "${LINK_SVC_SRCS[$i]}" = "$cur" ]; then
        next=${LINK_SVC_DSTS[$i]}
        if [ "$next" = "$target" ]; then
          return 0
        fi
        case " $visited " in
          *" $next "*) ;;
          *) stack="$stack $next" ;;
        esac
      fi
    done
  done
  return 1
}

link_check_services() {
  local file=${1:-} line name peer src dst extra lineno=0 n=0 i
  LINK_SVC_NAMES=()
  LINK_SVC_PEERS=()
  LINK_SVC_SRCS=()
  LINK_SVC_DSTS=()
  LINK_SVC_COUNT=0
  if [ -z "$file" ]; then
    link_err "config path is required"
    return 1
  fi
  if [ -L "$file" ]; then
    link_err "config must not be a symlink: $file"
    return 1
  fi
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    link_err "config is not a readable file: $file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    case $line in
      ''|'#'*) continue ;;
    esac
    case $line in
      *[![:space:]]*) ;;
      *) continue ;;
    esac
    name=""
    peer=""
    src=""
    dst=""
    extra=""
    read -r name peer src dst extra <<<"$line"
    if [ -z "$name" ] && [ -z "$peer" ] && [ -z "$src" ] && [ -z "$dst" ] && [ -z "$extra" ]; then
      continue
    fi
    if [ -z "$name" ] || [ -z "$peer" ] || [ -z "$src" ] || [ -z "$dst" ] || [ -n "$extra" ]; then
      link_err "config line $lineno: expected 4 fields: name lima|ec2 source_port destination_port"
      return 1
    fi
    case $name in
      [A-Za-z0-9]*) ;;
      *) link_err "config line $lineno: unsafe service name: $name"; return 1 ;;
    esac
    case $name in
      *[!A-Za-z0-9_.-]*) link_err "config line $lineno: unsafe service name: $name"; return 1 ;;
    esac
    case $peer in
      lima|ec2) ;;
      *) link_err "config line $lineno: peer must be lima or ec2: $peer"; return 1 ;;
    esac
    if ! link_valid_port "$src"; then
      link_err "config line $lineno: source port must be 1024-9999: $src"
      return 1
    fi
    if ! link_valid_port "$dst"; then
      link_err "config line $lineno: destination port must be 1024-9999: $dst"
      return 1
    fi
    for ((i = 0; i < n; i++)); do
      if [ "${LINK_SVC_NAMES[$i]}" = "$name" ]; then
        link_err "config line $lineno: duplicate service name: $name"
        return 1
      fi
      if [ "${LINK_SVC_PEERS[$i]}" = "$peer" ] && [ "${LINK_SVC_DSTS[$i]}" = "$dst" ]; then
        link_err "config line $lineno: duplicate destination port $dst on peer $peer"
        return 1
      fi
    done
    LINK_SVC_NAMES[n]=$name
    LINK_SVC_PEERS[n]=$peer
    LINK_SVC_SRCS[n]=$src
    LINK_SVC_DSTS[n]=$dst
    n=$((n + 1))
  done <"$file"
  LINK_SVC_COUNT=$n
  if [ "$LINK_SVC_COUNT" -eq 0 ]; then
    link_err "config has no service rules: $file"
    return 1
  fi
  for ((i = 0; i < LINK_SVC_COUNT; i++)); do
    if link_port_reaches "${LINK_SVC_SRCS[$i]}" "${LINK_SVC_DSTS[$i]}"; then
      link_err "config has a forwarding loop at port ${LINK_SVC_SRCS[$i]}"
      return 1
    fi
  done
  return 0
}

link_file_meta() {
  local file=$1 out=""
  case $(uname -s) in
    Darwin) out=$(stat -f '%u %Lp' "$file" 2>/dev/null) || return 1 ;;
    *) out=$(stat -c '%u %a' "$file" 2>/dev/null) || return 1 ;;
  esac
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

link_require_user_file() {
  local file=$1 label=$2 meta owner mode oct
  if [ -L "$file" ]; then
    link_err "$label must be a regular file, not a symlink: $file"
    return 1
  fi
  if [ ! -f "$file" ]; then
    link_err "$label not found: $file"
    return 1
  fi
  if [ ! -r "$file" ]; then
    link_err "$label is not readable: $file"
    return 1
  fi
  meta=$(link_file_meta "$file") || {
    link_err "cannot stat $label: $file"
    return 1
  }
  owner=${meta%% *}
  mode=${meta#* }
  if [ "$owner" != "$(id -u)" ]; then
    link_err "$label must be owned by you: $file"
    return 1
  fi
  case $mode in
    ''|*[!0-7]*) link_err "cannot read mode of $label: $file"; return 1 ;;
  esac
  oct=$((8#$mode))
  if [ $((oct & 077)) -ne 0 ]; then
    link_err "$label must be user-only (chmod 600): $file"
    return 1
  fi
  return 0
}

link_load_env() {
  local file=$LINK_CONFIG line key val seen=" " lineno=0
  DEN_AWS_PROFILE=""
  DEN_AWS_REGION=""
  DEN_EC2_IP=""
  DEN_SSM_JUMP=""
  DEN_EC2_INSTANCE_ID=""
  DEN_AWS_ACCOUNT_ID=""
  if ! link_require_user_file "$file" "link config"; then
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    case $line in
      ''|'#'*) continue ;;
    esac
    case $line in
      *=*) ;;
      *) link_err "link.env line $lineno: expected KEY=value"; return 1 ;;
    esac
    key=${line%%=*}
    val=${line#*=}
    case $key in
      DEN_AWS_PROFILE|DEN_AWS_REGION|DEN_EC2_IP|DEN_SSM_JUMP|DEN_EC2_INSTANCE_ID|DEN_AWS_ACCOUNT_ID) ;;
      *) link_err "link.env line $lineno: unknown key: $key"; return 1 ;;
    esac
    case $seen in
      *" $key "*) link_err "link.env line $lineno: duplicate key: $key"; return 1 ;;
    esac
    case $val in
      \'*\') val=${val#\'}; val=${val%\'} ;;
      \"*\") val=${val#\"}; val=${val%\"} ;;
    esac
    if [ -z "$val" ]; then
      link_err "link.env line $lineno: empty value for $key"
      return 1
    fi
    case $key in
      DEN_AWS_PROFILE)
        link_valid_profile "$val" || { link_err "link.env: invalid DEN_AWS_PROFILE"; return 1; }
        DEN_AWS_PROFILE=$val
        ;;
      DEN_AWS_REGION)
        link_valid_region "$val" || { link_err "link.env: invalid DEN_AWS_REGION"; return 1; }
        DEN_AWS_REGION=$val
        ;;
      DEN_EC2_IP)
        link_valid_private_ipv4 "$val" || { link_err "link.env: DEN_EC2_IP must be a private IPv4 address"; return 1; }
        DEN_EC2_IP=$val
        ;;
      DEN_SSM_JUMP)
        link_valid_aws_id "$val" || { link_err "link.env: invalid DEN_SSM_JUMP instance id"; return 1; }
        DEN_SSM_JUMP=$val
        ;;
      DEN_EC2_INSTANCE_ID)
        link_valid_ec2_id "$val" || { link_err "link.env: invalid DEN_EC2_INSTANCE_ID"; return 1; }
        DEN_EC2_INSTANCE_ID=$val
        ;;
      DEN_AWS_ACCOUNT_ID)
        link_valid_account "$val" || { link_err "link.env: DEN_AWS_ACCOUNT_ID must be 12 digits"; return 1; }
        DEN_AWS_ACCOUNT_ID=$val
        ;;
    esac
    seen="$seen$key "
  done <"$file"
  for key in DEN_AWS_PROFILE DEN_AWS_REGION DEN_EC2_IP DEN_SSM_JUMP DEN_EC2_INSTANCE_ID DEN_AWS_ACCOUNT_ID; do
    case $seen in
      *" $key "*) ;;
      *) link_err "link.env: missing $key"; return 1 ;;
    esac
  done
  return 0
}

link_verify_cloud() {
  local acct="" ip="" state=""
  if ! command -v aws >/dev/null 2>&1; then
    link_err "aws CLI is not installed in the Lima guest"
    return 1
  fi
  acct=$(aws sts get-caller-identity --profile "$DEN_AWS_PROFILE" --region "$DEN_AWS_REGION" \
    --query Account --output text 2>/dev/null) || {
    link_err "AWS identity check failed for profile $DEN_AWS_PROFILE (fix: configure the profile in the guest)"
    return 1
  }
  acct=$(printf '%s' "$acct" | tr -d '[:space:]')
  if [ "$acct" != "$DEN_AWS_ACCOUNT_ID" ]; then
    link_err "AWS account ${acct:-unknown} does not match DEN_AWS_ACCOUNT_ID"
    return 1
  fi
  ip=$(aws ec2 describe-instances --profile "$DEN_AWS_PROFILE" --region "$DEN_AWS_REGION" \
    --instance-ids "$DEN_EC2_INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text 2>/dev/null) || {
    link_err "EC2 lookup failed for $DEN_EC2_INSTANCE_ID in $DEN_AWS_REGION"
    return 1
  }
  ip=$(printf '%s' "$ip" | tr -d '[:space:]')
  if [ "$ip" != "$DEN_EC2_IP" ]; then
    link_err "DEN_EC2_IP=$DEN_EC2_IP does not match private IP ${ip:-none} of $DEN_EC2_INSTANCE_ID"
    return 1
  fi
  state=$(aws ec2 describe-instances --profile "$DEN_AWS_PROFILE" --region "$DEN_AWS_REGION" \
    --instance-ids "$DEN_EC2_INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null) || {
    link_err "EC2 state lookup failed for $DEN_EC2_INSTANCE_ID in $DEN_AWS_REGION"
    return 1
  }
  state=$(printf '%s' "$state" | tr -d '[:space:]')
  if [ "$state" != running ]; then
    link_err "EC2 instance $DEN_EC2_INSTANCE_ID is ${state:-missing}, not running; den link never starts cloud instances"
    return 1
  fi
  return 0
}

link_check_ssh_key() {
  link_require_user_file "$LINK_SSH_KEY" "dedicated Lima link key"
}

link_check_known_hosts() {
  local file=$LINK_KNOWN_HOSTS
  if ! link_require_user_file "$file" "pinned EC2 host key file"; then
    return 1
  fi
  if [ ! -s "$file" ]; then
    link_err "pinned EC2 host key file is empty: $file"
    return 1
  fi
  if ! awk -v h="$DEN_EC2_INSTANCE_ID" '
    /^[[:space:]]*($|#)/ { next }
    $1 == h { found = 1 }
    END { exit !found }
  ' "$file"; then
    link_err "pinned EC2 host key file has no entry for $DEN_EC2_INSTANCE_ID: $file"
    return 1
  fi
  return 0
}

# ── Share state and locking ──────────────────────────────────────────
link_state_dir_prepare() {
  mkdir -p "$LINK_STATE_DIR" 2>/dev/null || {
    link_err "could not create $LINK_STATE_DIR"
    return 1
  }
  chmod 700 "$LINK_STATE_DIR" 2>/dev/null || true
  return 0
}

link_lock() {
  link_state_dir_prepare || return 1
  if ! command -v flock >/dev/null 2>&1; then
    link_err "flock is required for share state"
    return 1
  fi
  exec 9>"$LINK_LOCK_FILE" || {
    link_err "could not open $LINK_LOCK_FILE"
    return 1
  }
  flock 9 || {
    link_err "could not lock $LINK_LOCK_FILE"
    return 1
  }
  return 0
}

link_unlock() {
  flock -u 9 2>/dev/null || true
  exec 9>&-
}

link_active_write() {
  local tmp i
  link_state_dir_prepare || return 1
  tmp=$(mktemp "$LINK_ACTIVE_FILE.XXXXXX") || return 1
  for ((i = 0; i < ACTIVE_COUNT; i++)); do
    printf '%s %s %s\n' "${ACTIVE_PEERS[$i]}" "${ACTIVE_SRCS[$i]}" "${ACTIVE_DSTS[$i]}" >>"$tmp" || {
      rm -f "$tmp"
      return 1
    }
  done
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$LINK_ACTIVE_FILE" || { rm -f "$tmp"; return 1; }
  return 0
}

link_shares_write() {
  local tmp i
  link_state_dir_prepare || return 1
  tmp=$(mktemp "$LINK_SHARES_FILE.XXXXXX") || return 1
  for ((i = 0; i < SHARE_COUNT; i++)); do
    printf '%s %s %s %s %s\n' \
      "${SHARE_NAMES[$i]}" "${SHARE_PEERS[$i]}" "${SHARE_SRCS[$i]}" "${SHARE_DSTS[$i]}" "${SHARE_EXPIRIES[$i]}" >>"$tmp" || {
      rm -f "$tmp"
      return 1
    }
  done
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$LINK_SHARES_FILE" || { rm -f "$tmp"; return 1; }
  return 0
}

link_active_load() {
  local line peer src dst extra
  ACTIVE_PEERS=()
  ACTIVE_SRCS=()
  ACTIVE_DSTS=()
  ACTIVE_COUNT=0
  if [ ! -f "$LINK_ACTIVE_FILE" ] || [ -L "$LINK_ACTIVE_FILE" ]; then
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case $line in ''|'#'*) continue ;; esac
    peer=""
    src=""
    dst=""
    extra=""
    read -r peer src dst extra <<<"$line"
    case $peer in lima|ec2) ;; *) continue ;; esac
    link_valid_port "$src" || continue
    link_valid_port "$dst" || continue
    [ -z "$extra" ] || continue
    ACTIVE_PEERS[ACTIVE_COUNT]=$peer
    ACTIVE_SRCS[ACTIVE_COUNT]=$src
    ACTIVE_DSTS[ACTIVE_COUNT]=$dst
    ACTIVE_COUNT=$((ACTIVE_COUNT + 1))
  done <"$LINK_ACTIVE_FILE"
  return 0
}

link_allowlist_has_rule() {
  local name=$1 peer=$2 src=$3 dst=$4 i
  for ((i = 0; i < LINK_SVC_COUNT; i++)); do
    if [ "${LINK_SVC_NAMES[$i]}" = "$name" ] &&
      [ "${LINK_SVC_PEERS[$i]}" = "$peer" ] &&
      [ "${LINK_SVC_SRCS[$i]}" = "$src" ] &&
      [ "${LINK_SVC_DSTS[$i]}" = "$dst" ]; then
      return 0
    fi
  done
  return 1
}

link_load_allowlist_quiet() {
  LINK_SVC_NAMES=()
  LINK_SVC_PEERS=()
  LINK_SVC_SRCS=()
  LINK_SVC_DSTS=()
  LINK_SVC_COUNT=0
  if link_require_user_file "$LINK_SERVICES" "services allowlist" >/dev/null 2>&1 &&
    link_check_services "$LINK_SERVICES" >/dev/null 2>&1; then
    return 0
  fi
  LINK_SVC_NAMES=()
  LINK_SVC_PEERS=()
  LINK_SVC_SRCS=()
  LINK_SVC_DSTS=()
  LINK_SVC_COUNT=0
  return 1
}

link_shares_load_pruned() {
  local now line name peer src dst expiry extra dropped=0 existed=0
  now=$(link_now)
  SHARE_NAMES=()
  SHARE_PEERS=()
  SHARE_SRCS=()
  SHARE_DSTS=()
  SHARE_EXPIRIES=()
  SHARE_COUNT=0
  if [ -f "$LINK_SHARES_FILE" ] && [ ! -L "$LINK_SHARES_FILE" ]; then
    existed=1
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      case $line in ''|'#'*) continue ;; esac
      name=""
      peer=""
      src=""
      dst=""
      expiry=""
      extra=""
      read -r name peer src dst expiry extra <<<"$line"
      case $name in
        [A-Za-z0-9]*) ;;
        *) dropped=1; continue ;;
      esac
      case $name in
        *[!A-Za-z0-9_.-]*) dropped=1; continue ;;
      esac
      case $peer in lima|ec2) ;; *) dropped=1; continue ;; esac
      if ! link_valid_port "$src"; then
        dropped=1
        continue
      fi
      if ! link_valid_port "$dst"; then
        dropped=1
        continue
      fi
      case $expiry in
        ''|*[!0-9]*) dropped=1; continue ;;
      esac
      if [ -n "$extra" ]; then
        dropped=1
        continue
      fi
      if [ "$expiry" -le "$now" ]; then
        dropped=1
        continue
      fi
      if ! link_allowlist_has_rule "$name" "$peer" "$src" "$dst"; then
        dropped=1
        continue
      fi
      SHARE_NAMES[SHARE_COUNT]=$name
      SHARE_PEERS[SHARE_COUNT]=$peer
      SHARE_SRCS[SHARE_COUNT]=$src
      SHARE_DSTS[SHARE_COUNT]=$dst
      SHARE_EXPIRIES[SHARE_COUNT]=$expiry
      SHARE_COUNT=$((SHARE_COUNT + 1))
    done <"$LINK_SHARES_FILE"
  fi
  if [ "$existed" = 1 ] && [ "$dropped" = 1 ]; then
    link_shares_write || return 1
  fi
  return 0
}

link_prepare_locked() {
  link_load_allowlist_quiet || true
  link_shares_load_pruned || return 1
  return 0
}

link_share_find() {
  local peer=$1 src=$2 dst=$3 i
  for ((i = 0; i < SHARE_COUNT; i++)); do
    if [ "${SHARE_PEERS[$i]}" = "$peer" ] &&
      [ "${SHARE_SRCS[$i]}" = "$src" ] &&
      [ "${SHARE_DSTS[$i]}" = "$dst" ]; then
      printf '%s' "$i"
      return 0
    fi
  done
  return 1
}

link_active_has_key() {
  local peer=$1 src=$2 dst=$3 i
  for ((i = 0; i < ACTIVE_COUNT; i++)); do
    if [ "${ACTIVE_PEERS[$i]}" = "$peer" ] &&
      [ "${ACTIVE_SRCS[$i]}" = "$src" ] &&
      [ "${ACTIVE_DSTS[$i]}" = "$dst" ]; then
      return 0
    fi
  done
  return 1
}

link_master_ready() {
  ssh -S "$LINK_CTL_SOCKET" -F /dev/null -o BatchMode=yes -O check "$LINK_LOCAL_HOST" >/dev/null 2>&1
}

link_wait_master() {
  local tries=${1:-40} i=0
  case $tries in ''|*[!0-9]*|0) tries=40 ;; esac
  while [ "$i" -lt "$tries" ]; do
    if link_master_ready; then
      return 0
    fi
    if [ -n "${LINK_SSH_PID:-}" ] && ! kill -0 "$LINK_SSH_PID" 2>/dev/null; then
      return 1
    fi
    sleep 0.5
    i=$((i + 1))
  done
  return 1
}

link_mux_operation() {
  local op=$1 peer=$2 src=$3 dst=$4 flag spec
  case $peer in
    lima) flag=-R ;;
    ec2) flag=-L ;;
    *) return 1 ;;
  esac
  spec="$LINK_LOCAL_HOST:$dst:$LINK_LOCAL_HOST:$src"
  ssh -S "$LINK_CTL_SOCKET" -F /dev/null -o BatchMode=yes -O "$op" "$flag" "$spec" "$LINK_LOCAL_HOST" >/dev/null 2>&1
}

link_reconcile_locked() {
  local i j n=0 peer src dst found rc=0
  if ! link_prepare_locked; then
    return 1
  fi
  link_active_load
  RECON_PEERS=()
  RECON_SRCS=()
  RECON_DSTS=()
  for ((i = 0; i < ACTIVE_COUNT; i++)); do
    peer=${ACTIVE_PEERS[$i]}
    src=${ACTIVE_SRCS[$i]}
    dst=${ACTIVE_DSTS[$i]}
    found=0
    for ((j = 0; j < SHARE_COUNT; j++)); do
      if [ "${SHARE_PEERS[$j]}" = "$peer" ] &&
        [ "${SHARE_SRCS[$j]}" = "$src" ] &&
        [ "${SHARE_DSTS[$j]}" = "$dst" ]; then
        found=1
        break
      fi
    done
    if [ "$found" = 1 ]; then
      RECON_PEERS[n]=$peer
      RECON_SRCS[n]=$src
      RECON_DSTS[n]=$dst
      n=$((n + 1))
    else
      link_mux_operation cancel "$peer" "$src" "$dst" || true
    fi
  done
  for ((j = 0; j < SHARE_COUNT; j++)); do
    peer=${SHARE_PEERS[$j]}
    src=${SHARE_SRCS[$j]}
    dst=${SHARE_DSTS[$j]}
    found=0
    for ((i = 0; i < n; i++)); do
      if [ "${RECON_PEERS[$i]}" = "$peer" ] &&
        [ "${RECON_SRCS[$i]}" = "$src" ] &&
        [ "${RECON_DSTS[$i]}" = "$dst" ]; then
        found=1
        break
      fi
    done
    if [ "$found" = 1 ]; then
      continue
    fi
    if link_mux_operation forward "$peer" "$src" "$dst"; then
      RECON_PEERS[n]=$peer
      RECON_SRCS[n]=$src
      RECON_DSTS[n]=$dst
      n=$((n + 1))
    else
      rc=1
    fi
  done
  ACTIVE_PEERS=()
  ACTIVE_SRCS=()
  ACTIVE_DSTS=()
  ACTIVE_COUNT=$n
  for ((i = 0; i < n; i++)); do
    ACTIVE_PEERS[i]=${RECON_PEERS[$i]}
    ACTIVE_SRCS[i]=${RECON_SRCS[$i]}
    ACTIVE_DSTS[i]=${RECON_DSTS[$i]}
  done
  link_active_write || return 1
  return "$rc"
}

# ── SSH options and systemd units ────────────────────────────────────
link_build_master_args() {
  LINK_FWD_ARGS=(
    ssh -N -T -F /dev/null
    -o BatchMode=yes
    -o ConnectTimeout=15
    -o ServerAliveInterval=30
    -o ServerAliveCountMax=3
    -o IdentitiesOnly=yes
    -o IdentityAgent=none
    -o PreferredAuthentications=publickey
    -o PasswordAuthentication=no
    -o KbdInteractiveAuthentication=no
    -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile="$LINK_KNOWN_HOSTS"
    -o GlobalKnownHostsFile=/dev/null
    -o HostKeyAlias="$DEN_EC2_INSTANCE_ID"
    -o UpdateHostKeys=no
    -o ForwardAgent=no
    -o ForwardX11=no
    -o PermitLocalCommand=no
    -o GatewayPorts=no
    -o ControlMaster=yes
    -o ControlPath="$LINK_CTL_SOCKET"
    -o ControlPersist=no
    -i "$LINK_SSH_KEY"
    -p "$LINK_LOCAL_PORT"
    -l "$LINK_SSH_USER"
    "$LINK_LOCAL_HOST"
  )
}

link_install_units() {
  local self_dir unit_src src_script tmp unit
  self_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || return 1
  unit_src=""
  if [ -r "$self_dir/link.sh" ] && [ -r "$self_dir/$LINK_UNIT_TRANSPORT" ] && [ -r "$self_dir/$LINK_UNIT_FORWARD" ]; then
    unit_src=$self_dir
  elif [ -n "${DEN_ROOT:-}" ] && [ -r "$DEN_ROOT/vm/link.sh" ] &&
    [ -r "$DEN_ROOT/vm/$LINK_UNIT_TRANSPORT" ] && [ -r "$DEN_ROOT/vm/$LINK_UNIT_FORWARD" ]; then
    unit_src="$DEN_ROOT/vm"
  fi
  if [ -z "$unit_src" ]; then
    link_err "managed unit files not found next to link.sh"
    return 1
  fi
  if ! mkdir -p "$LINK_DATA_DIR" "$LINK_UNIT_DIR"; then
    link_err "could not create $LINK_DATA_DIR or $LINK_UNIT_DIR"
    return 1
  fi
  chmod 700 "$LINK_DATA_DIR" 2>/dev/null || true
  src_script="$unit_src/link.sh"
  if [ ! -f "$LINK_DATA_DIR/link.sh" ] || ! cmp -s "$src_script" "$LINK_DATA_DIR/link.sh"; then
    tmp=$(mktemp "$LINK_DATA_DIR/.link.sh.XXXXXX") || return 1
    if ! { cp "$src_script" "$tmp" && chmod 755 "$tmp" && mv "$tmp" "$LINK_DATA_DIR/link.sh"; }; then
      rm -f "$tmp"
      link_err "could not install $LINK_DATA_DIR/link.sh"
      return 1
    fi
  fi
  for unit in "$LINK_UNIT_TRANSPORT" "$LINK_UNIT_FORWARD"; do
    if [ ! -f "$LINK_UNIT_DIR/$unit" ] || ! cmp -s "$unit_src/$unit" "$LINK_UNIT_DIR/$unit"; then
      tmp=$(mktemp "$LINK_UNIT_DIR/.$unit.XXXXXX") || return 1
      if ! { cp "$unit_src/$unit" "$tmp" && chmod 644 "$tmp" && mv "$tmp" "$LINK_UNIT_DIR/$unit"; }; then
        rm -f "$tmp"
        link_err "could not install $LINK_UNIT_DIR/$unit"
        return 1
      fi
    fi
  done
  return 0
}

link_systemd_env() {
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "$XDG_RUNTIME_DIR/bus" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
  fi
}

link_ensure_linger() {
  local user
  user=$(id -un)
  if [ -f "/var/lib/systemd/linger/$user" ]; then
    return 0
  fi
  if command -v loginctl >/dev/null 2>&1; then
    loginctl enable-linger "$user" >/dev/null 2>&1 || true
    if [ "$(loginctl show-user "$user" -p Linger --value 2>/dev/null || true)" = yes ]; then
      return 0
    fi
  fi
  if [ -f "/var/lib/systemd/linger/$user" ]; then
    return 0
  fi
  link_err "linger is not enabled for $user; the user service would stop at logout (fix: loginctl enable-linger $user)"
  return 1
}

link_ensure_services_active() {
  link_install_units || return 1
  link_ensure_linger || return 1
  link_systemd_env
  systemctl --user daemon-reload || {
    link_err "systemctl --user daemon-reload failed (is the user systemd manager running?)"
    return 1
  }
  systemctl --user enable "$LINK_UNIT_TRANSPORT" "$LINK_UNIT_FORWARD" >/dev/null 2>&1 || {
    link_err "could not enable $LINK_UNIT_TRANSPORT and $LINK_UNIT_FORWARD"
    return 1
  }
  # start, never restart: an active SSM transport and SSH master must survive.
  systemctl --user start "$LINK_UNIT_TRANSPORT" || {
    link_err "could not start $LINK_UNIT_TRANSPORT"
    return 1
  }
  systemctl --user start "$LINK_UNIT_FORWARD" || {
    link_err "could not start $LINK_UNIT_FORWARD"
    return 1
  }
  return 0
}

# ── Argument parsing ─────────────────────────────────────────────────
link_parse_share_args() {
  local peer="" src="" dst="" ttl=${DEN_LINK_TTL:-$LINK_DEFAULT_TTL}
  while [ $# -gt 0 ]; do
    case $1 in
      --ttl)
        if [ $# -lt 2 ]; then
          link_err "--ttl needs seconds"
          return 1
        fi
        ttl=$2
        shift 2
        ;;
      --ttl=*)
        ttl=${1#--ttl=}
        shift
        ;;
      -*) link_err "unknown option: $1"; return 1 ;;
      *)
        if [ -z "$peer" ]; then
          peer=$1
        elif [ -z "$src" ]; then
          src=$1
        elif [ -z "$dst" ]; then
          dst=$1
        else
          link_err "too many arguments: $1"
          return 1
        fi
        shift
        ;;
    esac
  done
  if [ -z "$peer" ] || [ -z "$src" ]; then
    link_err "usage: den link share lima|ec2 SOURCE_PORT [DEST_PORT]"
    return 1
  fi
  case $peer in
    lima|ec2) ;;
    *) link_err "peer must be lima or ec2: $peer"; return 1 ;;
  esac
  if ! link_valid_port "$src"; then
    link_err "SOURCE_PORT must be 1024-9999: $src"
    return 1
  fi
  if [ -n "$dst" ] && ! link_valid_port "$dst"; then
    link_err "DEST_PORT must be 1024-9999: $dst"
    return 1
  fi
  case $ttl in
    ''|0?*|*[!0-9]*) link_err "TTL must be seconds"; return 1 ;;
  esac
  if [ "$ttl" -lt 1 ] || [ "$ttl" -gt "$LINK_MAX_TTL" ]; then
    link_err "TTL must be 1..$LINK_MAX_TTL seconds"
    return 1
  fi
  SHARE_PEER=$peer
  SHARE_SRC=$src
  SHARE_DST=$dst
  SHARE_TTL=$ttl
  return 0
}

link_parse_unshare_args() {
  local peer="" src="" dst=""
  while [ $# -gt 0 ]; do
    case $1 in
      -*) link_err "unknown option: $1"; return 1 ;;
      *)
        if [ -z "$peer" ]; then
          peer=$1
        elif [ -z "$src" ]; then
          src=$1
        elif [ -z "$dst" ]; then
          dst=$1
        else
          link_err "too many arguments: $1"
          return 1
        fi
        shift
        ;;
    esac
  done
  if [ -z "$peer" ] || [ -z "$src" ]; then
    link_err "usage: den link unshare lima|ec2 SOURCE_PORT [DEST_PORT]"
    return 1
  fi
  case $peer in
    lima|ec2) ;;
    *) link_err "peer must be lima or ec2: $peer"; return 1 ;;
  esac
  if ! link_valid_port "$src"; then
    link_err "SOURCE_PORT must be 1024-9999: $src"
    return 1
  fi
  if [ -n "$dst" ] && ! link_valid_port "$dst"; then
    link_err "DEST_PORT must be 1024-9999: $dst"
    return 1
  fi
  SHARE_PEER=$peer
  SHARE_SRC=$src
  SHARE_DST=$dst
  return 0
}

link_match_allowlist() {
  local peer=$1 src=$2 dst=$3 i matches=0 found_name="" found_dst=""
  MATCH_NAME=""
  MATCH_DST=""
  for ((i = 0; i < LINK_SVC_COUNT; i++)); do
    if [ "${LINK_SVC_PEERS[$i]}" = "$peer" ] && [ "${LINK_SVC_SRCS[$i]}" = "$src" ]; then
      if [ -n "$dst" ]; then
        if [ "${LINK_SVC_DSTS[$i]}" = "$dst" ]; then
          MATCH_NAME=${LINK_SVC_NAMES[$i]}
          MATCH_DST=${LINK_SVC_DSTS[$i]}
          return 0
        fi
      else
        matches=$((matches + 1))
        found_name=${LINK_SVC_NAMES[$i]}
        found_dst=${LINK_SVC_DSTS[$i]}
      fi
    fi
  done
  if [ -z "$dst" ] && [ "$matches" -eq 1 ]; then
    MATCH_NAME=$found_name
    MATCH_DST=$found_dst
    return 0
  fi
  if [ -z "$dst" ] && [ "$matches" -gt 1 ]; then
    link_err "several allowlist rules match $peer $src; pass DEST_PORT"
    return 2
  fi
  link_err "not in allowlist: $peer $src${dst:+ $dst}"
  return 1
}

# ── Commands ─────────────────────────────────────────────────────────
link_cmd_check() {
  local file=$LINK_SERVICES
  if [ $# -gt 1 ]; then
    link_die "usage: den link check [CONFIG]"
  fi
  if [ $# -eq 1 ]; then
    file=$1
  fi
  link_check_services "$file" || exit 1
  return 0
}

link_cmd_transport() {
  local params
  if [ $# -gt 0 ]; then
    link_die "usage: den link transport"
  fi
  link_require_linux transport
  link_load_env || exit 1
  link_verify_cloud || exit 1
  params=$(printf '{"host":["%s"],"portNumber":["%s"],"localPortNumber":["%s"]}' \
    "$DEN_EC2_IP" "$LINK_EC2_SSH_PORT" "$LINK_LOCAL_PORT")
  exec aws ssm start-session \
    --target "$DEN_SSM_JUMP" \
    --document-name "$LINK_DOC_NAME" \
    --parameters "$params" \
    --profile "$DEN_AWS_PROFILE" \
    --region "$DEN_AWS_REGION"
}

link_forward_cleanup() {
  local pid=${LINK_SSH_PID:-}
  rm -f "$LINK_CTL_SOCKET" "$LINK_ACTIVE_FILE" 2>/dev/null || true
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
}

link_cmd_forward() {
  local ssh_pid="" interval=""
  if [ $# -gt 0 ]; then
    link_die "usage: den link forward"
  fi
  link_require_linux forward
  link_load_env || exit 1
  link_verify_cloud || exit 1
  link_check_ssh_key || exit 1
  link_check_known_hosts || exit 1
  link_state_dir_prepare || exit 1
  link_lock || exit 1
  rm -f "$LINK_ACTIVE_FILE" "$LINK_CTL_SOCKET"
  link_unlock
  link_build_master_args
  "${LINK_FWD_ARGS[@]}" &
  ssh_pid=$!
  LINK_SSH_PID=$ssh_pid
  trap link_forward_cleanup EXIT
  trap 'exit 0' INT TERM
  if ! link_wait_master 40; then
    link_err "SSH control master did not become ready (transport on 127.0.0.1:$LINK_LOCAL_PORT?)"
    exit 1
  fi
  interval=${DEN_LINK_EXPIRE_INTERVAL:-5}
  case $interval in ''|*[!0-9]*|0) interval=5 ;; esac
  while :; do
    if ! kill -0 "$ssh_pid" 2>/dev/null; then
      link_err "SSH control master exited; systemd will restart the service"
      exit 1
    fi
    if link_lock; then
      link_reconcile_locked || true
      link_unlock
    fi
    sleep "$interval"
  done
}

link_cmd_up() {
  if [ $# -gt 0 ]; then
    link_die "usage: den link up"
  fi
  link_require_linux up
  link_load_env || exit 1
  link_verify_cloud || exit 1
  link_check_ssh_key || exit 1
  link_check_known_hosts || exit 1
  link_ensure_services_active || exit 1
  link_wait_master 60 || link_die "managed services started but the SSH control master is not ready; see: journalctl --user -u $LINK_UNIT_TRANSPORT -u $LINK_UNIT_FORWARD"
  printf 'den link: up (host: Linux Lima guest; active shares: default empty; transport stays independent)\n'
}

link_cmd_down() {
  if [ $# -gt 0 ]; then
    link_die "usage: den link down"
  fi
  link_require_linux down
  if ! command -v systemctl >/dev/null 2>&1; then
    link_die "systemd is not available"
  fi
  link_systemd_env
  systemctl --user stop "$LINK_UNIT_FORWARD" "$LINK_UNIT_TRANSPORT" >/dev/null 2>&1 || true
  systemctl --user disable "$LINK_UNIT_FORWARD" "$LINK_UNIT_TRANSPORT" >/dev/null 2>&1 || true
  if link_lock; then
    SHARE_NAMES=()
    SHARE_PEERS=()
    SHARE_SRCS=()
    SHARE_DSTS=()
    SHARE_EXPIRIES=()
    SHARE_COUNT=0
    link_shares_write || true
    ACTIVE_PEERS=()
    ACTIVE_SRCS=()
    ACTIVE_DSTS=()
    ACTIVE_COUNT=0
    link_active_write || true
    link_unlock
  fi
  rm -f "$LINK_CTL_SOCKET" 2>/dev/null || true
  printf 'den link: down (host: Linux Lima guest; shares cleared)\n'
}

link_cmd_share() {
  local expiry="" idx="" rc=0
  if ! link_parse_share_args "$@"; then
    exit 2
  fi
  link_require_linux share
  link_load_env || exit 1
  link_verify_cloud || exit 1
  link_require_user_file "$LINK_SERVICES" "services allowlist" || exit 1
  link_check_services "$LINK_SERVICES" || exit 1
  if ! link_match_allowlist "$SHARE_PEER" "$SHARE_SRC" "$SHARE_DST"; then
    exit 1
  fi
  if [ -z "$SHARE_DST" ]; then
    SHARE_DST=$MATCH_DST
  fi
  if [ -z "$SHARE_DST" ]; then
    link_die "destination port is required for $SHARE_PEER $SHARE_SRC"
  fi
  if ! link_master_ready; then
    link_ensure_services_active || exit 1
    link_wait_master 60 || link_die "SSH control master is not ready; see: journalctl --user -u $LINK_UNIT_TRANSPORT -u $LINK_UNIT_FORWARD"
  fi
  expiry=$(($(link_now) + SHARE_TTL))
  link_lock || exit 1
  if ! link_prepare_locked; then
    link_unlock
    exit 1
  fi
  idx=$(link_share_find "$SHARE_PEER" "$SHARE_SRC" "$SHARE_DST") || idx=""
  if [ -n "$idx" ]; then
    SHARE_NAMES[idx]=$MATCH_NAME
    SHARE_EXPIRIES[idx]=$expiry
  else
    SHARE_NAMES[SHARE_COUNT]=$MATCH_NAME
    SHARE_PEERS[SHARE_COUNT]=$SHARE_PEER
    SHARE_SRCS[SHARE_COUNT]=$SHARE_SRC
    SHARE_DSTS[SHARE_COUNT]=$SHARE_DST
    SHARE_EXPIRIES[SHARE_COUNT]=$expiry
    SHARE_COUNT=$((SHARE_COUNT + 1))
  fi
  if ! link_shares_write; then
    link_unlock
    link_die "could not write share state"
  fi
  link_reconcile_locked || rc=1
  link_active_load
  if ! link_active_has_key "$SHARE_PEER" "$SHARE_SRC" "$SHARE_DST"; then
    # Roll back a share the EC2 restricted endpoint or transport did not accept.
    idx=$(link_share_find "$SHARE_PEER" "$SHARE_SRC" "$SHARE_DST") || idx=""
    if [ -n "$idx" ]; then
      local i j=0
      local n_names=() n_peers=() n_srcs=() n_dsts=() n_exp=()
      for ((i = 0; i < SHARE_COUNT; i++)); do
        if [ "$i" = "$idx" ]; then
          continue
        fi
        n_names[j]=${SHARE_NAMES[$i]}
        n_peers[j]=${SHARE_PEERS[$i]}
        n_srcs[j]=${SHARE_SRCS[$i]}
        n_dsts[j]=${SHARE_DSTS[$i]}
        n_exp[j]=${SHARE_EXPIRIES[$i]}
        j=$((j + 1))
      done
      if [ "$j" -gt 0 ]; then
        SHARE_NAMES=("${n_names[@]}")
        SHARE_PEERS=("${n_peers[@]}")
        SHARE_SRCS=("${n_srcs[@]}")
        SHARE_DSTS=("${n_dsts[@]}")
        SHARE_EXPIRIES=("${n_exp[@]}")
      else
        SHARE_NAMES=()
        SHARE_PEERS=()
        SHARE_SRCS=()
        SHARE_DSTS=()
        SHARE_EXPIRIES=()
      fi
      SHARE_COUNT=$j
      link_shares_write || true
      link_reconcile_locked >/dev/null 2>&1 || true
    fi
    link_unlock
    link_die "could not activate forward $SHARE_PEER $SHARE_SRC $SHARE_DST (transport/master not ready or not permitted on the restricted endpoint)"
  fi
  link_unlock
  printf 'den link: shared %s on host lima (Linux Lima guest): peer=%s %s:%s -> %s:%s ttl=%ss\n' \
    "$MATCH_NAME" "$SHARE_PEER" "$LINK_LOCAL_HOST" "$SHARE_SRC" "$LINK_LOCAL_HOST" "$SHARE_DST" "$SHARE_TTL"
  return 0
}

link_cmd_unshare() {
  local removed=0 i j=0 n_names=() n_peers=() n_srcs=() n_dsts=() n_exp=() match=0
  if ! link_parse_unshare_args "$@"; then
    exit 2
  fi
  link_require_linux unshare
  link_lock || exit 1
  if ! link_prepare_locked; then
    link_unlock
    exit 1
  fi
  for ((i = 0; i < SHARE_COUNT; i++)); do
    match=0
    if [ "${SHARE_PEERS[$i]}" = "$SHARE_PEER" ] && [ "${SHARE_SRCS[$i]}" = "$SHARE_SRC" ]; then
      if [ -z "$SHARE_DST" ] || [ "${SHARE_DSTS[$i]}" = "$SHARE_DST" ]; then
        match=1
      fi
    fi
    if [ "$match" = 1 ]; then
      removed=1
      continue
    fi
    n_names[j]=${SHARE_NAMES[$i]}
    n_peers[j]=${SHARE_PEERS[$i]}
    n_srcs[j]=${SHARE_SRCS[$i]}
    n_dsts[j]=${SHARE_DSTS[$i]}
    n_exp[j]=${SHARE_EXPIRIES[$i]}
    j=$((j + 1))
  done
  if [ "$removed" = 1 ]; then
    if [ "$j" -gt 0 ]; then
      SHARE_NAMES=("${n_names[@]}")
      SHARE_PEERS=("${n_peers[@]}")
      SHARE_SRCS=("${n_srcs[@]}")
      SHARE_DSTS=("${n_dsts[@]}")
      SHARE_EXPIRIES=("${n_exp[@]}")
    else
      SHARE_NAMES=()
      SHARE_PEERS=()
      SHARE_SRCS=()
      SHARE_DSTS=()
      SHARE_EXPIRIES=()
    fi
    SHARE_COUNT=$j
    link_shares_write || {
      link_unlock
      link_die "could not write share state"
    }
  fi
  link_reconcile_locked >/dev/null 2>&1 || true
  link_unlock
  if [ "$removed" = 1 ]; then
    printf 'den link: unshared peer=%s %s:%s%s on host lima (Linux Lima guest)\n' \
      "$SHARE_PEER" "$LINK_LOCAL_HOST" "$SHARE_SRC" "${SHARE_DST:+ -> $LINK_LOCAL_HOST:$SHARE_DST}"
  else
    printf 'den link: not shared peer=%s %s:%s%s on host lima (Linux Lima guest)\n' \
      "$SHARE_PEER" "$LINK_LOCAL_HOST" "$SHARE_SRC" "${SHARE_DST:+ -> $LINK_LOCAL_HOST:$SHARE_DST}"
  fi
  return 0
}

link_cmd_status() {
  local t="" f="" e_t="" e_f="" target="" now line name peer src dst expiry extra share_count=0
  if [ $# -gt 0 ]; then
    link_die "usage: den link status"
  fi
  link_require_linux status
  printf 'host: Linux Lima guest (commands run here; Mac delegates through limactl)\n'
  if command -v systemctl >/dev/null 2>&1; then
    link_systemd_env
    t=$(systemctl --user is-active "$LINK_UNIT_TRANSPORT" 2>/dev/null || true)
    f=$(systemctl --user is-active "$LINK_UNIT_FORWARD" 2>/dev/null || true)
    e_t=$(systemctl --user is-enabled "$LINK_UNIT_TRANSPORT" 2>/dev/null || true)
    e_f=$(systemctl --user is-enabled "$LINK_UNIT_FORWARD" 2>/dev/null || true)
  fi
  printf 'transport: %s (%s, %s)\n' "${t:-unknown}" "$LINK_UNIT_TRANSPORT" "${e_t:-unknown}"
  printf 'forwards: %s (%s, %s)\n' "${f:-unknown}" "$LINK_UNIT_FORWARD" "${e_f:-unknown}"
  if link_load_allowlist_quiet; then
    printf 'allowlist: %s allowed services (%s)\n' "$LINK_SVC_COUNT" "$LINK_SERVICES"
  else
    printf 'allowlist: missing or invalid (%s)\n' "$LINK_SERVICES"
  fi
  target=$(link_load_env >/dev/null 2>&1 &&
    printf '%s -> %s via %s (%s)' "$DEN_EC2_INSTANCE_ID" "$DEN_EC2_IP" "$DEN_SSM_JUMP" "$DEN_AWS_REGION" || true)
  if [ -n "$target" ]; then
    printf 'target: %s\n' "$target"
  else
    printf 'target: link.env missing or invalid (%s)\n' "$LINK_CONFIG"
  fi
  now=$(link_now)
  link_active_load
  if [ -f "$LINK_SHARES_FILE" ] && [ ! -L "$LINK_SHARES_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      case $line in ''|'#'*) continue ;; esac
      name=""
      peer=""
      src=""
      dst=""
      expiry=""
      extra=""
      read -r name peer src dst expiry extra <<<"$line"
      case $peer in lima|ec2) ;; *) continue ;; esac
      link_valid_port "$src" || continue
      link_valid_port "$dst" || continue
      case $expiry in ''|*[!0-9]*) continue ;; esac
      [ -z "$extra" ] || continue
      if [ "$expiry" -le "$now" ]; then
        continue
      fi
      share_count=$((share_count + 1))
      if link_active_has_key "$peer" "$src" "$dst"; then
        printf 'share: %s peer=%s %s:%s -> %s:%s expires-in=%ss active\n' \
          "$name" "$peer" "$LINK_LOCAL_HOST" "$src" "$LINK_LOCAL_HOST" "$dst" "$((expiry - now))"
      else
        printf 'share: %s peer=%s %s:%s -> %s:%s expires-in=%ss pending\n' \
          "$name" "$peer" "$LINK_LOCAL_HOST" "$src" "$LINK_LOCAL_HOST" "$dst" "$((expiry - now))"
      fi
    done <"$LINK_SHARES_FILE"
  fi
  if [ "$share_count" -eq 0 ]; then
    printf 'shares: none (empty default)\n'
  fi
  return 0
}

main() {
  local sub=${1:-}
  if [ $# -gt 0 ]; then
    shift
  fi
  case $sub in
    check) link_cmd_check "$@" ;;
    transport) link_cmd_transport "$@" ;;
    forward) link_cmd_forward "$@" ;;
    up) link_cmd_up "$@" ;;
    down) link_cmd_down "$@" ;;
    share) link_cmd_share "$@" ;;
    unshare) link_cmd_unshare "$@" ;;
    status) link_cmd_status "$@" ;;
    help|-h|--help) link_usage ;;
    '')
      link_usage >&2
      exit 2
      ;;
    *)
      link_usage >&2
      exit 2
      ;;
  esac
}

main "$@"
