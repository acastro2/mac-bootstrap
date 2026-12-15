# shellcheck shell=bash
# lib/providers/ec2.sh — EC2 workstation provider adapter for lib/workstation.sh.
# Bash 3.2.

ws_ec2_capabilities() {
  printf '%s' "up down restart replace provision snapshot shell status"
}

ws_ec2_state() { # ws_ec2_state LINK_ENV ALIAS
  local link_env=${1:-} alias=${2:-}
  (
    if [ -n "$link_env" ]; then
      DEN_EC2_LINK_ENV=$link_env
    else
      DEN_EC2_LINK_ENV=${DEN_EC2_LINK_ENV:-$HOME/.config/den/link.env}
    fi
    if [ -n "$alias" ]; then
      DEN_EC2_SSH_HOST=$alias
    fi
    if ! den_ec2_config_load >/dev/null 2>&1; then
      printf 'unknown'
      exit 0
    fi
    if ! den_ec2_inspect >/dev/null 2>&1; then
      printf 'unknown'
      exit 0
    fi
    printf '%s' "${KV_STATE:-unknown}"
  )
}

ws_ec2_run() { # ws_ec2_run VERB LINK_ENV ALIAS [ARGS...]
  local verb=${1:-} link_env=${2:-} alias=${3:-}
  if [ $# -gt 0 ]; then
    shift
  fi
  if [ $# -gt 0 ]; then
    shift
  fi
  if [ $# -gt 0 ]; then
    shift
  fi
  if [ -n "$link_env" ]; then
    DEN_EC2_LINK_ENV=$link_env
    export DEN_EC2_LINK_ENV
  fi
  if [ -n "$alias" ]; then
    DEN_EC2_SSH_HOST=$alias
    export DEN_EC2_SSH_HOST
  fi
  den_ec2_cmd "$verb" "$@"
}
