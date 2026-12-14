#!/usr/bin/env bash
# vm/rex-idle-restart.sh — check whether every Rex terminal pane is idle, and
# restart rex.service (or report a pending VM reboot) only when pending AND idle.
# Prints two lines and exits 0:
#   line 1: DEN_IDLE=idle|busy DEN_REX_PENDING=0|1 DEN_VM_REBOOT=0|1
#   line 2: human summary
# Runs inside the Linux guest (bash 5).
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
rex_pending=0
vm_reboot_pending=0

log_line() {
  local dir
  dir=$(dirname "$log_file")
  mkdir -p "$dir" 2>/dev/null || true
  printf '[%s] rex-idle-restart: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$log_file" 2>/dev/null || true
}

emit_result() {
  local idle_tok=$1 summary=$2 verdict
  verdict="DEN_IDLE=${idle_tok} DEN_REX_PENDING=${rex_pending} DEN_VM_REBOOT=${vm_reboot_pending}"
  log_line "$verdict | $summary"
  printf '%s\n%s\n' "$verdict" "$summary"
}

reboot_file="${REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
if [ -f "$reboot_file" ]; then
  vm_reboot_pending=1
fi

if ! command -v jq >/dev/null 2>&1; then
  emit_result busy "busy: jq is not installed"
  exit 0
fi

rex_bin="${REX_BIN:-}"
if [ -z "$rex_bin" ]; then
  rex_bin=$(command -v rex 2>/dev/null) || rex_bin="$HOME/.local/bin/rex"
fi

if [ ! -x "$rex_bin" ]; then
  if [ "$vm_reboot_pending" = 1 ]; then
    if [ "$mode" = check ]; then
      emit_result idle "idle (pending: vm-reboot-required)"
    else
      emit_result idle "idle: vm-reboot-required"
    fi
  else
    emit_result busy "none pending"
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

if [ -n "$installed_ver" ] && [ -n "$running_ver" ] && [ "$installed_ver" != "$running_ver" ]; then
  rex_pending=1
fi

if [ "$mode" = restart ] && [ "$rex_pending" = 0 ] && [ "$vm_reboot_pending" = 0 ]; then
  emit_result busy "none pending"
  exit 0
fi

if [ -z "$running_ver" ]; then
  emit_result busy "busy: rex server unreachable"
  exit 0
fi

sessions_json=$("${rex_cmd[@]}" ls --json 2>/dev/null) || sessions_json=""
if [ -z "$sessions_json" ] || ! printf '%s' "$sessions_json" | jq -e '.sessions' >/dev/null 2>&1; then
  emit_result busy "busy: rex ls failed"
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

    fg_name=$(printf '%s' "$pr_json" | jq -r '.foreground.name // empty')
    fg_pid=$(printf '%s' "$pr_json" | jq -r '.foreground.pid // empty')
    child_pid=$(printf '%s' "$pr_json" | jq -r '.child.pid // empty')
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
        if ! [[ "$child_pid" =~ ^[0-9]+$ ]] || ! [[ "$fg_pid" =~ ^[0-9]+$ ]] || [ "$fg_pid" != "$child_pid" ]; then
          busy_count=$((busy_count + 1))
          busy_reasons+=("shell:subshell")
          log_line "pane $bid: busy (shell subshell fg_pid=${fg_pid:-none} child_pid=${child_pid:-none})"
          continue
        fi
        bg_child=$(ps -eo ppid=,comm= 2>/dev/null | awk -v p="$child_pid" '$1 == p { print $2; exit }') || bg_child=""
        if [ -n "$bg_child" ]; then
          busy_count=$((busy_count + 1))
          busy_reasons+=("bg=$bg_child")
          log_line "pane $bid: busy (background job $bg_child under $fg_base pid $child_pid)"
        else
          log_line "pane $bid: idle (shell:$fg_base pid=$child_pid)"
        fi
        ;;
      claude|opencode)
        if ! [[ "$fg_pid" =~ ^[0-9]+$ ]]; then
          busy_count=$((busy_count + 1))
          busy_reasons+=("${fg_base}:no-pid")
          log_line "pane $bid: busy ($fg_base has no foreground pid)"
          continue
        fi
        matched_idle=$(printf '%s' "$ps_json" | jq -r --argjson pid "$fg_pid" \
          '[.records[]? | select(.state == "idle" and (.owner.pid // -1) == $pid)] | length')
        any_idle=$(printf '%s' "$ps_json" | jq -r \
          '[.records[]? | select(.state == "idle")] | length')
        if [ "${matched_idle:-0}" -gt 0 ]; then
          log_line "pane $bid: idle ($fg_base:ready pid=$fg_pid)"
        elif [ "${any_idle:-0}" -gt 0 ]; then
          busy_count=$((busy_count + 1))
          busy_reasons+=("${fg_base}:stale-status")
          log_line "pane $bid: busy ($fg_base status owner.pid mismatch for fg pid $fg_pid)"
        else
          busy_count=$((busy_count + 1))
          busy_reasons+=("${fg_base}:no-status")
          log_line "pane $bid: busy ($fg_base has no status record)"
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
  emit_result busy "busy: $busy_count pane(s): $summary$suffix"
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
    emit_result idle "idle (pending: $pending_note)"
  else
    emit_result idle "idle"
  fi
  exit 0
fi

# Default mode: pending AND idle.
if [ "$vm_reboot_pending" = 1 ]; then
  emit_result idle "idle: vm-reboot-required"
  exit 0
fi

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if systemctl --user restart rex.service >>"$log_file" 2>&1; then
  emit_result idle "restarted rex.service ($running_ver -> $installed_ver)"
else
  emit_result busy "failed: systemctl --user restart rex.service ($running_ver -> $installed_ver)"
fi
exit 0
