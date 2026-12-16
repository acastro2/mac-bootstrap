#!/usr/bin/env bash
# ec2-bridge.sh — opt-in Mac bridge control for the Den EC2 workstation.
# vm-up.sh owns the long-running bridge loops when the marker file exists:
#   - VS Code `code .` inbox requests: the Mac opens VS Code over ssh den-ec2
#   - browse relay local forward: Mac 127.0.0.1:19988 -> EC2 127.0.0.1:19988
#     (the Mac browse serve yields the port to the SSH forward)
# The alias `den-ec2` must reach EC2 only through a loopback SSM tunnel, by the
# rule of den_ec2_alias_check in lib/ec2.sh for the mode den passes in
# DEN_EC2_ACCESS: by default `ssh -W 127.0.0.1:43222 lima-agent` (the tunnel in
# Lima, held by den link); for mac-ssm a ProxyCommand to the Mac's own tunnel on
# 127.0.0.1:43226 (den desktop), never through Lima.
# No agent forwarding; no public ports on EC2; no credential files copied.
# disable only removes the marker: vm-up.sh stops its own child processes and
# never kills a recorded PID from disk.
set -u

STATE="${VM_UP_STATE_DIR:-$HOME/.local/state/rex-vm}"
MARKER="$STATE/ec2-bridge.enabled"
ALIAS="${DEN_EC2_SSH_HOST:-den-ec2}"
ACCESS="${DEN_EC2_ACCESS:-lima}"

say() { printf '%s\n' "$*"; }
die() { printf 'ec2-bridge.sh: %s\n' "$*" >&2; exit 1; }

alias_ok() {
  local out proxy
  out=$(ssh -G "$ALIAS" 2>/dev/null) || return 1
  proxy=$(printf '%s\n' "$out" | awk '$1 == "proxycommand" { $1=""; sub(/^ /, ""); print; exit }')
  case $ACCESS in
    mac-ssm)
      case $proxy in *lima-agent*|*limactl*) return 1 ;; esac
      printf '%s\n' "$proxy" | grep -Eq '(^|[[:space:]])127\.0\.0\.1[: ]43226([[:space:]]|$)'
      ;;
    lima)
      case $proxy in
        *"127.0.0.1:43222"*)
          case $proxy in *lima-agent*) return 0 ;; esac
          ;;
      esac
      return 1
      ;;
    *) return 1 ;;
  esac
}

alias_rule() {
  case $ACCESS in
    mac-ssm) printf 'ProxyCommand nc 127.0.0.1 43226 (the Mac SSM tunnel, not Lima)' ;;
    lima) printf 'ProxyCommand ssh -W 127.0.0.1:43222 lima-agent' ;;
    *) printf 'a known DEN_EC2_ACCESS (lima or mac-ssm), not %s' "$ACCESS" ;;
  esac
}

enable() {
  alias_ok || die "Mac ssh alias $ALIAS must use $(alias_rule)"
  mkdir -p "$STATE" 2>/dev/null || die "cannot create $STATE"
  printf '%s\n' "$ALIAS" >"$STATE/ec2-bridge.alias"
  # Reset the request offset so a fresh stream starts at the current end.
  rm -f "$STATE/ec2-bridge.offset" 2>/dev/null || true
  : >"$MARKER"
  say "bridge: enabled (alias=$ALIAS)"
  if ! launchctl print "gui/$(id -u)/io.mac-bootstrap.vm-up" >/dev/null 2>&1; then
    say "bridge: vm-up login agent is not loaded; run: den vm up (Lima) to load it"
  fi
}

disable() {
  if [ -f "$MARKER" ]; then
    rm -f "$MARKER" 2>/dev/null || die "cannot remove $MARKER"
  fi
  say "bridge: disabled"
}

status() {
  local alias
  if [ ! -f "$MARKER" ]; then
    say "bridge: disabled"
    return 0
  fi
  alias=""
  if [ -r "$STATE/ec2-bridge.alias" ]; then
    alias=$(cat "$STATE/ec2-bridge.alias" 2>/dev/null) || alias=""
  fi
  [ -n "$alias" ] || alias=$ALIAS
  say "bridge: enabled (alias=$alias)"
}

case ${1:-status} in
  enable) enable ;;
  disable) disable ;;
  status) status ;;
  *) die "usage: ec2-bridge.sh enable|disable|status" ;;
esac
