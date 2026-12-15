# shellcheck shell=bash
# lib/providers/lima.sh — Lima workstation provider adapter for lib/workstation.sh.
# Bash 3.2.

ws_lima_capabilities() {
  printf '%s' "up down restart shell status logs rebuild backup restore pair"
}

ws_lima_state() { # ws_lima_state VM
  local vm=${1:-} s=""
  if [ -z "$vm" ] || ! command -v limactl >/dev/null 2>&1; then
    printf 'unknown'
    return 0
  fi
  s=$(den_vm_to 10 limactl list "$vm" --format '{{.Status}}' 2>/dev/null | tr -d '\r' | head -n 1) || s=""
  if [ -n "$s" ]; then
    printf '%s' "$s"
  else
    printf 'unknown'
  fi
  return 0
}

ws_lima_run() { # ws_lima_run VERB VM [ARGS...]
  local verb=${1:-} vm=${2:-}
  if [ $# -gt 0 ]; then
    shift
  fi
  if [ $# -gt 0 ]; then
    shift
  fi
  # shellcheck disable=SC2034  # den_vm_* functions read AGENT_VM from the environment.
  AGENT_VM=$vm
  case $verb in
    up) den_vm_up "$@" ;;
    down) den_vm_down "$@" ;;
    restart) den_vm_restart "$@" ;;
    shell) den_vm_shell "$@" ;;
    status) den_vm_show "$@" ;;
    logs) den_vm_logs "$@" ;;
    rebuild) den_vm_rebuild "$@" ;;
    backup) den_vm_backup "$@" ;;
    restore) den_vm_restore "$@" ;;
    pair) den_vm_pair "$@" ;;
    *) den_die "lima workstation does not support: $verb" ;;
  esac
}
