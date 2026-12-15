# shellcheck shell=bash
# lib/workstation.sh — workstation registry and provider dispatch.
# Contract: workstation provider contract for local Lima and cloud EC2.
# Registry files are data, never sourced. Bash 3.2.

_den_ws_lib_dir=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)
for _den_ws_provider in lima ec2; do
  # shellcheck disable=SC1090
  . "$_den_ws_lib_dir/providers/$_den_ws_provider.sh"
done
unset _den_ws_lib_dir _den_ws_provider

WS_NAME=""
WS_PROVIDER=""
WS_ALIAS=""
WS_VM=""
WS_LINK_ENV=""
WS_ERR=""

ws_dir() {
  printf '%s' "${DEN_WORKSTATIONS_DIR:-$HOME/.config/den/workstations}"
}

ws_valid_name() {
  local name=${1:-}
  case $name in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#name}" -le 64 ]
}

ws_valid_provider() {
  case ${1:-} in
    lima|ec2) return 0 ;;
  esac
  return 1
}

# Read one NAME.env as data: KEY=VALUE, unknown keys/comments/blank ignored.
ws_env_load() { # ws_env_load FILE
  local file=$1 line key val
  WS_PROVIDER=""
  WS_ALIAS=""
  WS_LINK_ENV=""
  WS_VM=""
  [ -r "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    case $line in
      ''|'#'*) continue ;;
    esac
    case $line in
      *=*) ;;
      *) continue ;;
    esac
    key=${line%%=*}
    val=${line#*=}
    case $val in
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    case $key in
      DEN_WORKSTATION_PROVIDER) WS_PROVIDER=$val ;;
      DEN_WORKSTATION_ALIAS) WS_ALIAS=$val ;;
      DEN_WORKSTATION_LINK_ENV) WS_LINK_ENV=$val ;;
      DEN_WORKSTATION_VM) WS_VM=$val ;;
      *) ;;
    esac
  done <"$file"
  return 0
}

ws_is_workstation() { # ws_is_workstation NAME
  local name=${1:-} dir=""
  if ! ws_valid_name "$name"; then
    return 1
  fi
  case $name in
    local|ec2) return 0 ;;
  esac
  dir=$(ws_dir)
  [ -e "$dir/$name.env" ]
}

# Sets WS_NAME WS_PROVIDER WS_ALIAS WS_VM WS_LINK_ENV. Returns 1 with WS_ERR.
ws_resolve() { # ws_resolve NAME
  local name=${1:-} dir="" file="" provider="" alias="" vm="" link=""
  WS_NAME=""
  WS_PROVIDER=""
  WS_ALIAS=""
  WS_VM=""
  WS_LINK_ENV=""
  WS_ERR=""
  if ! ws_valid_name "$name"; then
    WS_ERR="invalid workstation name: $name"
    return 1
  fi
  dir=$(ws_dir)
  file="$dir/$name.env"
  if [ -e "$file" ]; then
    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
      WS_ERR="cannot read workstation file: $file"
      return 1
    fi
    if ! ws_env_load "$file"; then
      WS_ERR="cannot read workstation file: $file"
      return 1
    fi
    provider=$WS_PROVIDER
    if ! ws_valid_provider "$provider"; then
      WS_ERR="workstation $name: invalid provider '${provider:-}' in $file (want lima or ec2)"
      return 1
    fi
    case $provider in
      lima)
        vm=$WS_VM
        if [ -z "$vm" ]; then
          vm=${AGENT_VM:-}
        fi
        alias=$WS_ALIAS
        if [ -z "$alias" ]; then
          if [ -n "$vm" ]; then
            alias="lima-$vm"
          else
            alias="lima-agent"
          fi
        fi
        # shellcheck disable=SC2034  # WS_NAME is part of the resolved workstation state for callers.
        WS_NAME=$name
        WS_PROVIDER=lima
        WS_VM=$vm
        WS_ALIAS=$alias
        ;;
      ec2)
        link=$WS_LINK_ENV
        if [ -z "$link" ]; then
          link=${DEN_EC2_LINK_ENV:-$HOME/.config/den/link.env}
        fi
        alias=$WS_ALIAS
        if [ -z "$alias" ]; then
          alias=${DEN_EC2_SSH_HOST:-den-ec2}
        fi
        # shellcheck disable=SC2034  # WS_NAME is part of the resolved workstation state for callers.
        WS_NAME=$name
        WS_PROVIDER=ec2
        WS_ALIAS=$alias
        WS_LINK_ENV=$link
        ;;
    esac
    return 0
  fi
  case $name in
    local)
      vm=${AGENT_VM:-}
      if [ -n "$vm" ]; then
        alias="lima-$vm"
      else
        alias="lima-agent"
      fi
      # shellcheck disable=SC2034  # WS_NAME is part of the resolved workstation state for callers.
      WS_NAME=local
      WS_PROVIDER=lima
      WS_VM=$vm
      WS_ALIAS=$alias
      return 0
      ;;
    ec2)
      # shellcheck disable=SC2034  # WS_NAME is part of the resolved workstation state for callers.
      WS_NAME=ec2
      WS_PROVIDER=ec2
      WS_ALIAS=${DEN_EC2_SSH_HOST:-den-ec2}
      WS_LINK_ENV=${DEN_EC2_LINK_ENV:-$HOME/.config/den/link.env}
      return 0
      ;;
  esac
  WS_ERR="unknown workstation: $name"
  return 1
}

ws_provider_capabilities() { # ws_provider_capabilities PROVIDER
  case ${1:-} in
    lima) ws_lima_capabilities ;;
    ec2) ws_ec2_capabilities ;;
    *) return 1 ;;
  esac
}

ws_capabilities_csv() { # ws_capabilities_csv PROVIDER
  local caps=""
  caps=$(ws_provider_capabilities "${1:-}") || caps=""
  printf '%s' "$caps" | tr ' ' ','
}

ws_provider_supports() { # ws_provider_supports PROVIDER VERB
  local provider=${1:-} verb=${2:-} caps=""
  caps=$(ws_provider_capabilities "$provider") || return 1
  case " $caps " in
    *" $verb "*) return 0 ;;
  esac
  return 1
}

ws_provider_state() { # ws_provider_state PROVIDER (uses resolved WS_*)
  local provider=${1:-} state=""
  case $provider in
    lima) state=$(ws_lima_state "${WS_VM:-}" 2>/dev/null) || state="" ;;
    ec2) state=$(ws_ec2_state "${WS_LINK_ENV:-}" "${WS_ALIAS:-}" 2>/dev/null) || state="" ;;
    *) state="" ;;
  esac
  if [ -z "$state" ]; then
    state=unknown
  fi
  printf '%s' "$state"
}

ws_run() { # ws_run VERB NAME [ARGS...]
  local verb=${1:-} name=${2:-}
  if [ $# -gt 0 ]; then
    shift
  fi
  if [ $# -gt 0 ]; then
    shift
  fi
  if ! ws_resolve "$name"; then
    den_die "${WS_ERR:-unknown workstation: $name}"
  fi
  if ! ws_provider_supports "$WS_PROVIDER" "$verb"; then
    den_die "workstation $name (provider $WS_PROVIDER) does not support $verb; supported: $(ws_capabilities_csv "$WS_PROVIDER")"
  fi
  case $WS_PROVIDER in
    lima) ws_lima_run "$verb" "$WS_VM" "$@" ;;
    ec2) ws_ec2_run "$verb" "$WS_LINK_ENV" "$WS_ALIAS" "$@" ;;
    *) den_die "workstation $name: unsupported provider $WS_PROVIDER" ;;
  esac
}

den_ws_list() {
  local dir="" f="" base="" name="" names="" sorted="" caps="" state="" caps_csv=""
  dir=$(ws_dir)
  if [ -d "$dir" ]; then
    for f in "$dir"/*.env; do
      [ -e "$f" ] || continue
      base=${f##*/}
      name=${base%.env}
      if ! ws_valid_name "$name"; then
        den_die "invalid workstation name in registry: $base"
      fi
      names="${names}${name}"$'\n'
    done
  fi
  names="${names}local"$'\n'"ec2"$'\n'
  sorted=$(printf '%s' "$names" | LC_ALL=C sort -u)
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if ! ws_resolve "$name"; then
      den_die "${WS_ERR:-unknown workstation: $name}"
    fi
    caps=$(ws_provider_capabilities "$WS_PROVIDER") || caps=""
    caps_csv=$(printf '%s' "$caps" | tr ' ' ',')
    state=$(ws_provider_state "$WS_PROVIDER")
    printf '%-16s %-8s %-20s %-12s %s\n' "$name" "$WS_PROVIDER" "$WS_ALIAS" "$state" "$caps_csv"
  done <<<"$sorted"
}
