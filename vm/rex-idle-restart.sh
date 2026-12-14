#!/usr/bin/env bash
# vm/rex-idle-restart.sh — check whether every Rex terminal pane is idle, and
# restart rex.service (or report a pending VM reboot) only when pending AND idle.
# Exits 0 and prints one summary line. Runs inside the Linux guest (bash 5).
set -euo pipefail

mode="restart"
while [ $# -gt 0 ]; do
  case $1 in
    --check) mode="check" ;;
    -h|--help)
      printf 'usage: %s [--check]\n' "$0"
      exit 0
      ;;
    *)
      printf 'unknown argument: %s\n' "$1" >&2
      exit 2
      ;;
  esac
  shift
done

log_file="${DEN_NIGHTLY_LOG:-$HOME/.local/state/den/nightly.log}"
log_line() {
  local dir
  dir=$(dirname "$log_file")
  mkdir -p "$dir" 2>/dev/null || true
  printf '[%s] rex-idle-restart: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$log_file" 2>/dev/null || true
}

emit() {
  log_line "$*"
  printf '%s\n' "$*"
}

if ! command -v jq >/dev/null 2>&1; then
  emit "busy: jq is not installed"
  exit 0
fi

rex_bin="${REX_BIN:-}"
if [ -z "$rex_bin" ]; then
  rex_bin=$(command -v rex 2>/dev/null) || rex_bin="$HOME/.local/bin/rex"
fi

reboot_file="${REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
vm_reboot_pending=0
if [ -f "$reboot_file" ]; then
  vm_reboot_pending=1
fi

if [ ! -x "$rex_bin" ]; then
  if [ "$vm_reboot_pending" = 1 ]; then
    if [ "$mode" = check ]; then
      emit "idle (pending: vm-reboot-required)"
    else
      emit "idle: vm-reboot-required"
    fi
  else
    emit "none pending"
  fi
  exit 0
fi

rex_cmd=("$rex_bin" --autostart=false)
if [ -n "${REX_SERVER:-}" ]; then
  rex_cmd+=(-S "$REX_SERVER")
fi

installed_line=$("$rex_bin" version 2>/dev/null | sed -n '1p') || installed_line=""
installed_ver=${installed_line#rex }

server_ver_json=$("${rex_cmd[@]}" api call server.version 2>/dev/null) || server_ver_json=""
running_ver=""
if [ -n "$server_ver_json" ]; then
  running_ver=$(printf '%s' "$server_ver_json" | jq -r '.rex_version // empty' 2>/dev/null) || running_ver=""
fi

rex_pending=0
if [ -n "$installed_ver" ] && [ -n "$running_ver" ] && [ "$installed_ver" != "$running_ver" ]; then
  rex_pending=1
fi

if [ "$mode" = restart ] && [ "$rex_pending" = 0 ] && [ "$vm_reboot_pending" = 0 ]; then
  emit "none pending"
  exit 0
fi

if [ -z "$running_ver" ]; then
  emit "busy: rex server unreachable"
  exit 0
fi

sessions_json=$("${rex_cmd[@]}" ls --json 2>/dev/null) || sessions_json=""
if [ -z "$sessions_json" ] || ! printf '%s' "$sessions_json" | jq -e '.sessions' >/dev/null 2>&1; then
  emit "busy: rex ls failed"
  exit 0
fi

mapfile -t sids < <(printf '%s' "$sessions_json" | jq -r '.sessions[]?.session_id // empty')

busy_count=0
busy_reasons=()

for sid in "${sids[@]}"; do
  [ -n "$sid" ] || continue
  blocks_json=$("${rex_cmd[@]}" block ls -s "$sid" --json 2>/dev/null) || blocks_json=""
  if [ -z "$blocks_json" ] || ! printf '%s' "$blocks_json" | jq -e '.blocks' >/dev/null 2>&1; then
    busy_count=$((busy_count + 1))
    busy_reasons+=("block-ls-failed")
    log_line "session $sid: busy (block ls failed)"
    continue
  fi

  mapfile -t bids < <(printf '%s' "$blocks_json" | jq -r '.blocks[]? | select(.creator_name == "com.superlogical.terminal") | .block_id // empty')

  for bid in "${bids[@]}"; do
    [ -n "$bid" ] || continue
    ps_json=$("${rex_cmd[@]}" block call -s "$sid" -b "$bid" program_status 2>/dev/null) || ps_json=""
    pr_json=$("${rex_cmd[@]}" block call -s "$sid" -b "$bid" process 2>/dev/null) || pr_json=""

    if [ -z "$ps_json" ] || ! printf '%s' "$ps_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
      busy_count=$((busy_count + 1))
      busy_reasons+=("program_status-failed")
      log_line "pane $bid: busy (program_status failed)"
      continue
    fi
    if [ -z "$pr_json" ] || ! printf '%s' "$pr_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
      busy_count=$((busy_count + 1))
      busy_reasons+=("process-failed")
      log_line "pane $bid: busy (process failed)"
      continue
    fi

    non_idle=$(printf '%s' "$ps_json" | jq -r '[.records[]? | select(.state != "idle") | ((.effective_app // .app // "program") + ":" + (.state // "unknown"))] | .[0] // empty')
    if [ -n "$non_idle" ]; then
      busy_count=$((busy_count + 1))
      busy_reasons+=("$non_idle")
      log_line "pane $bid: busy ($non_idle)"
      continue
    fi

    has_idle=$(printf '%s' "$ps_json" | jq -r '[.records[]? | select(.state == "idle")] | length')
    fg_name=$(printf '%s' "$pr_json" | jq -r '.foreground.name // empty')
    last_exit=$(printf '%s' "$pr_json" | jq -r 'if .last_exit == null then "" else (.last_exit | tostring) end')

    if [ -z "$fg_name" ]; then
      if [ -n "$last_exit" ]; then
        log_line "pane $bid: idle (exited)"
      else
        busy_count=$((busy_count + 1))
        busy_reasons+=("unknown-fg")
        log_line "pane $bid: busy (no foreground process and not exited)"
      fi
      continue
    fi

    fg_base=${fg_name#-}
    fg_base=${fg_base##*/}
    case $fg_base in
      zsh|bash|sh)
        log_line "pane $bid: idle (shell:$fg_base)"
        ;;
      claude|opencode)
        if [ "${has_idle:-0}" -gt 0 ]; then
          log_line "pane $bid: idle ($fg_base:idle)"
        else
          busy_count=$((busy_count + 1))
          busy_reasons+=("${fg_base}:no-idle-status")
          log_line "pane $bid: busy ($fg_base has no idle program_status)"
        fi
        ;;
      *)
        busy_count=$((busy_count + 1))
        busy_reasons+=("fg=$fg_base")
        log_line "pane $bid: busy (fg=$fg_base)"
        ;;
    esac
  done
done

if [ "$busy_count" -gt 0 ]; then
  summary=""
  shown=0
  for r in "${busy_reasons[@]}"; do
    if [ "$shown" -ge 3 ]; then
      summary="$summary, ..."
      break
    fi
    if [ -z "$summary" ]; then
      summary=$r
    else
      summary="$summary, $r"
    fi
    shown=$((shown + 1))
  done
  suffix=""
  if [ "$vm_reboot_pending" = 1 ]; then
    suffix=" (vm-reboot-required)"
  fi
  emit "busy: $busy_count pane(s): $summary$suffix"
  exit 0
fi

if [ "$mode" = check ]; then
  pending_note=""
  if [ "$vm_reboot_pending" = 1 ]; then
    pending_note="vm-reboot-required"
  fi
  if [ "$rex_pending" = 1 ]; then
    pending_note="${pending_note:+$pending_note, }rex ${running_ver}->${installed_ver}"
  fi
  if [ -n "$pending_note" ]; then
    emit "idle (pending: $pending_note)"
  else
    emit "idle"
  fi
  exit 0
fi

# Default mode: pending AND idle.
if [ "$vm_reboot_pending" = 1 ]; then
  emit "idle: vm-reboot-required"
  exit 0
fi

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if systemctl --user restart rex.service >>"$log_file" 2>&1; then
  emit "restarted rex.service ($running_ver -> $installed_ver)"
else
  emit "failed: systemctl --user restart rex.service ($running_ver -> $installed_ver)"
fi
exit 0
