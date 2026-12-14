# shellcheck shell=bash
# lib/phases/80-nightly.sh — install or unload the Mac nightly 04:00 launchd
# agent (`io.mac-bootstrap.nightly`) that runs `den nightly`.
# Contract: docs/den/CONTRACT.md. Bash 3.2.

den_phase nightly \
  --title "Nightly update agent" \
  --about "04:00 macOS LaunchAgent for den nightly (DEN_NIGHTLY=0 unloads)" \
  --os macos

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

phase_nightly() {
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
