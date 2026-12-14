# shellcheck shell=bash
# lib/phases/80-nightly.sh — install or remove the 04:00 nightly update agent:
# macOS LaunchAgent (`io.mac-bootstrap.nightly`) or EC2 Linux systemd user timer
# (`den-nightly.service` + `den-nightly.timer`).
# Contract: docs/den/CONTRACT.md. Bash 3.2.

den_phase nightly \
  --title "Nightly update agent" \
  --about "04:00 nightly update agent (macOS LaunchAgent / EC2 systemd timer; DEN_NIGHTLY=0 disables)" \
  --os any

DEN_NIGHTLY_LABEL="io.mac-bootstrap.nightly"

den_nightly_plist() {
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${DEN_NIGHTLY_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${DEN_ROOT}/bin/den</string>
    <string>nightly</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key><integer>4</integer>
    <key>Minute</key><integer>0</integer>
  </dict>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${HOME}/.local/bin</string>
    <key>DEN_UI</key><string>plain</string>
  </dict>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>${HOME}/.local/state/den/nightly.log</string>
  <key>StandardErrorPath</key><string>${HOME}/.local/state/den/nightly.log</string>
</dict>
</plist>
PLIST
}

den_nightly_service() {
  cat <<UNIT
[Unit]
Description=den nightly update (pull, brew upgrade, den up, idle restart)

[Service]
Type=oneshot
ExecStart=/bin/bash "${DEN_ROOT}/bin/den" nightly
Environment=DEN_UI=plain
Environment=PATH=/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:${HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin
Nice=10
IOSchedulingClass=idle
UNIT
}

den_nightly_timer() {
  local cal="*-*-* 04:00:00"
  if [ -n "${DEN_NIGHTLY_TZ:-}" ]; then
    cal="*-*-* 04:00:00 ${DEN_NIGHTLY_TZ}"
  fi
  cat <<UNIT
[Unit]
Description=Run den nightly at 04:00

[Timer]
OnCalendar=${cal}
Persistent=true
Unit=den-nightly.service

[Install]
WantedBy=timers.target
UNIT
}

den_nightly_phase_macos() {
  local label=$DEN_NIGHTLY_LABEL dir="$HOME/Library/LaunchAgents" plist new loaded=0
  plist="$dir/$label.plist"
  if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
    loaded=1
  fi

  if ! den_toggle_on DEN_NIGHTLY; then
    if [ "$loaded" = 1 ]; then
      launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
      rm -f "$plist"
      ui_ok "nightly launchd agent unloaded (DEN_NIGHTLY=0)"
    elif [ -f "$plist" ]; then
      rm -f "$plist"
      ui_ok "removed $plist (DEN_NIGHTLY=0)"
    else
      ui_info "nightly launchd agent is off (DEN_NIGHTLY=0)"
    fi
    return 0
  fi

  mkdir -p "$dir" "$HOME/.local/state/den" 2>/dev/null || true
  new=$(den_nightly_plist)

  if [ -f "$plist" ] && [ "$(cat "$plist" 2>/dev/null)" = "$new" ]; then
    if [ "$loaded" = 0 ]; then
      if launchctl bootstrap "gui/$(id -u)" "$plist" >/dev/null 2>&1; then
        ui_ok "nightly launchd agent loaded"
      else
        ui_warn "could not load $plist; run: launchctl bootstrap gui/$(id -u) $plist"
      fi
    else
      ui_ok "nightly launchd agent is current"
    fi
    return 0
  fi

  if [ "$loaded" = 1 ]; then
    launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
  fi
  printf '%s\n' "$new" >"$plist"
  if launchctl bootstrap "gui/$(id -u)" "$plist"; then
    ui_ok "nightly launchd agent loaded ($plist)"
  else
    ui_warn "could not load $plist; run: launchctl bootstrap gui/$(id -u) $plist"
  fi
}

den_nightly_warn_linger() {
  local user linger=""
  user=$(id -un)
  if command -v loginctl >/dev/null 2>&1; then
    linger=$(loginctl show-user "$user" -p Linger --value 2>/dev/null) || linger=""
  elif [ -f "/var/lib/systemd/linger/$user" ]; then
    linger="yes"
  fi
  if [ "$linger" != "yes" ]; then
    ui_warn "systemd linger is not enabled for $user; the 04:00 timer will not run while logged out (fix: sudo loginctl enable-linger $user)"
  fi
}

den_nightly_phase_linux() {
  if ! den_nightly_local_enabled; then
    ui_info "nightly systemd timer skipped on this Linux host (driven by the Mac; set DEN_NIGHTLY_LOCAL=1 to run locally)"
    return 0
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    den_skip "systemctl is not installed" "install systemd or run on a systemd Linux host"
  fi

  local unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  local service_file="$unit_dir/den-nightly.service"
  local timer_file="$unit_dir/den-nightly.timer"
  local enabled=0 active=0 changed=0 cal="" new_service="" new_timer=""

  if systemctl --user is-enabled den-nightly.timer >/dev/null 2>&1; then
    enabled=1
  fi
  if systemctl --user is-active den-nightly.timer >/dev/null 2>&1; then
    active=1
  fi

  if ! den_toggle_on DEN_NIGHTLY; then
    if [ "$enabled" = 1 ] || [ "$active" = 1 ] || [ -f "$service_file" ] || [ -f "$timer_file" ]; then
      systemctl --user disable --now den-nightly.timer >/dev/null 2>&1 || true
      rm -f "$service_file" "$timer_file"
      systemctl --user daemon-reload >/dev/null 2>&1 || true
      ui_ok "nightly systemd timer disabled and removed (DEN_NIGHTLY=0)"
    else
      ui_info "nightly systemd timer is off (DEN_NIGHTLY=0)"
    fi
    return 0
  fi

  if [ -n "${DEN_NIGHTLY_TZ:-}" ]; then
    cal="*-*-* 04:00:00 ${DEN_NIGHTLY_TZ}"
    if command -v systemd-analyze >/dev/null 2>&1; then
      if ! systemd-analyze calendar "$cal" >/dev/null 2>&1; then
        den_fail "invalid DEN_NIGHTLY_TZ: ${DEN_NIGHTLY_TZ}" \
          "set a valid IANA timezone in ~/.config/den/local.env (e.g. DEN_NIGHTLY_TZ=\"America/Chicago\"; list with timedatectl list-timezones), then run den up --only=nightly"
      fi
    fi
  fi

  new_service=$(den_nightly_service)
  new_timer=$(den_nightly_timer)

  if [ ! -f "$service_file" ] || [ "$(cat "$service_file" 2>/dev/null)" != "$new_service" ]; then
    changed=1
  fi
  if [ ! -f "$timer_file" ] || [ "$(cat "$timer_file" 2>/dev/null)" != "$new_timer" ]; then
    changed=1
  fi

  if [ "$changed" = 0 ] && [ "$enabled" = 1 ] && [ "$active" = 1 ]; then
    den_nightly_warn_linger
    ui_ok "nightly systemd timer is current"
    return 0
  fi

  if [ "$changed" = 1 ]; then
    mkdir -p "$unit_dir" "$HOME/.local/state/den" 2>/dev/null || true
    printf '%s\n' "$new_service" >"$service_file"
    printf '%s\n' "$new_timer" >"$timer_file"
  fi

  if ! systemctl --user daemon-reload; then
    den_fail "systemctl --user daemon-reload failed" "run: systemctl --user daemon-reload && systemctl --user enable --now den-nightly.timer"
  fi
  if ! systemctl --user enable --now den-nightly.timer; then
    den_fail "could not enable den-nightly.timer" "run: systemctl --user enable --now den-nightly.timer"
  fi
  den_nightly_warn_linger
  ui_ok "nightly systemd timer enabled ($timer_file)"
}

phase_nightly() {
  case $(den_os) in
    macos) den_nightly_phase_macos ;;
    linux) den_nightly_phase_linux ;;
  esac
}
