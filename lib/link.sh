# shellcheck shell=bash
# lib/link.sh — `den link`: Den's independent private Lima <-> EC2 link.
# Contract: docs/den/link.md. Bash 3.2.
#
# The Linux Lima guest owns the SSM transport and the restricted SSH service
# forwards. On the Mac every command delegates to Lima through limactl; the Mac
# never runs an AWS tunnel or a relay process of its own.

den_link_usage() {
  cat <<'EOF'
den link — private Lima to EC2 link for selected loopback dev services.

Usage:
  den link check [CONFIG]   validate a services allowlist, no network or AWS
  den link transport        foreground SSM tunnel only (no services.conf)
  den link up               Linux Lima guest: enable managed user services
  den link down             Linux Lima guest: stop, disable, and clear shares
  den link share PEER SOURCE [DEST]    add/refresh a temporary allowlisted forward
  den link unshare PEER SOURCE [DEST]  revoke one or all matching forwards
  den link status           Linux Lima guest: show host, units, allowlist, shares

On the Mac, transport/up/down/share/unshare/status delegate to Lima via limactl.
Config lives in the guest: ~/.config/den/link.env (0600, never sourced) and
~/.config/den/services.conf. Docs: docs/den/link.md
EOF
}

den_link_local() {
  local script="${DEN_ROOT:-}/vm/link.sh"
  if [ ! -r "$script" ]; then
    script=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)/vm/link.sh
  fi
  if [ ! -r "$script" ]; then
    den_die "vm/link.sh not found (set DEN_ROOT to the den checkout)"
  fi
  exec bash "$script" "$@"
}

den_link_to_lima() {
  local vm=${AGENT_VM:-agent} status="" rc=0
  if [ -z "$vm" ]; then
    den_die "AGENT_VM is empty in config.env"
  fi
  if ! command -v limactl >/dev/null 2>&1; then
    den_die "limactl is not installed (brew install lima)"
  fi
  if declare -F den_vm_status >/dev/null 2>&1; then
    status=$(den_vm_status "$vm") || status=""
  else
    status=$(limactl list "$vm" --format '{{.Status}}' 2>/dev/null | tr -d '\r' | head -n 1) || status=""
  fi
  if [ "$status" != Running ]; then
    den_die "Lima VM $vm is ${status:-not running}; den link does not start VMs or cloud instances (run: den vm up)"
  fi
  # shellcheck disable=SC2016  # expands in the Lima guest
  limactl shell "$vm" -- bash -lc 'd="$HOME/.local/bin/den"; [ -x "$d" ] || d="$HOME/.local/share/den/bin/den"; [ -x "$d" ] || d="$HOME/Developer/github/acastro2/mac-bootstrap/bin/den"; [ -x "$d" ] || { echo "den link: den not found in the Lima guest" >&2; exit 127; }; exec "$d" "$@"' _ link "$@" || rc=$?
  return "$rc"
}

den_cmd_link() {
  local sub=${1:-help}
  if [ $# -gt 0 ]; then
    shift
  fi
  case $sub in
    help|-h|--help)
      den_link_usage
      return 0
      ;;
    check)
      den_link_local check "$@"
      return $?
      ;;
    transport|up|down|share|unshare|status) ;;
    *)
      den_link_usage >&2
      den_die "unknown link command: $sub"
      ;;
  esac
  case $(den_os) in
    macos)
      den_config_load
      den_link_to_lima "$sub" "$@"
      ;;
    linux)
      den_link_local "$sub" "$@"
      ;;
    *)
      den_die "den link is supported only on macOS (delegates to Lima) and Linux"
      ;;
  esac
}
