# shellcheck shell=bash
# lib/phases/45-cli-tools.sh — VM command-line tools that are not in
# Brewfile.linux: Unity Gateway (uv tool), Pants, the AWS Session Manager
# plugin, and the helper scripts tracked under vm/. The bt CLI is installed on
# the Mac from the Builder Hub packages page because its download needs a
# signed-in account; the VM gets it from `bt update` or a manual download.
# Contract: docs/den/CONTRACT.md ("VM guest").

den_phase cli-tools \
  --title "VM CLI tools" \
  --about "Unity Gateway, Pants, Session Manager plugin and vm helper scripts in the VM" \
  --os linux \
  --needs "net"

cli_tools_unity() {
  local out=""
  if ! command -v uv >/dev/null 2>&1; then
    ui_warn "unity-gateway: uv is not installed; fix: den up --only=packages"
    return 1
  fi
  ui_step "installing Unity Gateway (ug, ucode) as a uv tool"
  if ! out=$(uv tool install --upgrade "git+https://github.com/databricks/unity-gateway" 2>&1); then
    ui_warn "unity-gateway: uv tool install failed"
    printf '%s\n' "$out" | tail -n 10 | sed 's/^/    /' >&2 || true
    return 1
  fi
  ui_ok "unity-gateway: $("$HOME/.local/bin/ug" --version 2>/dev/null | head -n 1 || true)"
  return 0
}

cli_tools_pants() {
  local dest="$HOME/.local/bin/pants" log=""
  if [ -x "$dest" ]; then
    ui_ok "pants is in ~/.local/bin"
    return 0
  fi
  ui_step "installing Pants launcher"
  log=$(mktemp "${TMPDIR:-/tmp}/den-pants.XXXXXX") || log=/dev/null
  if curl -fsSL --connect-timeout 15 -m 120 https://pantsbuild.github.io/setup/get-pants.sh | bash >"$log" 2>&1; then
    rm -f "$log"
    if [ -x "$dest" ]; then
      ui_ok "pants installed in ~/.local/bin"
      return 0
    fi
    ui_warn "pants: the installer left no $dest"
    return 1
  fi
  ui_warn "pants: the installer failed"
  if [ "$log" != /dev/null ]; then
    tail -n 10 "$log" | sed 's/^/    /' >&2 || true
    rm -f "$log"
  fi
  return 1
}

cli_tools_session_manager() {
  local dest="$HOME/.local/bin/session-manager-plugin" tmp="" deb="" bin="" arch=""
  if [ -x "$dest" ]; then
    ui_ok "session-manager-plugin: $("$dest" --version 2>/dev/null | head -n 1 || true)"
    return 0
  fi
  case $(uname -m) in
    aarch64|arm64) arch=ubuntu_arm64 ;;
    x86_64|amd64) arch=ubuntu_64bit ;;
    *)
      ui_warn "session-manager-plugin: unsupported arch $(uname -m)"
      return 1
      ;;
  esac
  if ! command -v dpkg-deb >/dev/null 2>&1; then
    ui_warn "session-manager-plugin: dpkg-deb is missing"
    return 1
  fi
  tmp=$(mktemp -d) || return 1
  deb="$tmp/session-manager-plugin.deb"
  ui_step "installing AWS Session Manager plugin"
  if ! curl -fsSL --connect-timeout 15 -m 120 -o "$deb" \
    "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/$arch/session-manager-plugin.deb"; then
    rm -rf "$tmp"
    ui_warn "session-manager-plugin: the download failed"
    return 1
  fi
  if ! dpkg-deb -x "$deb" "$tmp/root" >/dev/null 2>&1; then
    rm -rf "$tmp"
    ui_warn "session-manager-plugin: the package did not extract"
    return 1
  fi
  bin=$(find "$tmp/root" -type f -name session-manager-plugin | head -n 1 || true) || bin=""
  if [ -z "$bin" ]; then
    rm -rf "$tmp"
    ui_warn "session-manager-plugin: no binary in the package"
    return 1
  fi
  mkdir -p "$HOME/.local/bin"
  if ! install -m 755 "$bin" "$dest"; then
    rm -rf "$tmp"
    ui_warn "session-manager-plugin: could not install the binary"
    return 1
  fi
  rm -rf "$tmp"
  ui_ok "session-manager-plugin installed in ~/.local/bin"
  return 0
}

cli_tools_scripts() {
  local name src dest changed=0
  for name in oc-watchdog vm-disk-cleanup; do
    src="${DEN_ROOT:-}/vm/$name"
    dest="$HOME/.local/bin/$name"
    [ -f "$src" ] || continue
    if [ -x "$dest" ] && cmp -s "$src" "$dest"; then
      continue
    fi
    mkdir -p "$HOME/.local/bin"
    install -m 755 "$src" "$dest" && changed=1
  done
  if [ "$changed" = 1 ]; then
    ui_ok "vm helper scripts installed in ~/.local/bin"
  else
    ui_ok "vm helper scripts are current"
  fi
}

phase_cli_tools() {
  local failed=""
  cli_tools_unity || failed="$failed unity-gateway"
  cli_tools_pants || failed="$failed pants"
  cli_tools_session_manager || failed="$failed session-manager-plugin"
  cli_tools_scripts
  if [ -x "$HOME/.local/bin/bt" ]; then
    ui_ok "bt: $("$HOME/.local/bin/bt" --version 2>/dev/null | head -n 1 || true)"
  else
    ui_warn "bt: not installed; download it from https://builder.tools.pr.myqlocal.com/hub/packages, run bt login, then bt update"
  fi
  if [ -n "$failed" ]; then
    den_fail "these CLI tools failed to install:$failed" "den up --only=cli-tools"
  fi
}
