# shellcheck shell=bash
# lib/phases/55-rex-config.sh — keep the VM's Rex binary current (stable)
# and install den's Rex config (palette actions + native resume rules).
# Never restarts the running Rex server: many live agent sessions run in it.
# Contract: docs/den/CONTRACT.md.

den_phase rex-config \
  --title "Rex config" \
  --about "keep the VM Rex binary current and install den actions and resume rules" \
  --os linux \
  --toggle DEN_REX \
  --needs net

REX_RELEASE_URL=${REX_RELEASE_URL:-https://blob.superlogical.com/api/releases/rex/stable}

# rex_version_older <installed> <target>: returns 0 when <installed> is older
# than <target>. Empty or 0.0.x counts as older than any 1.x+.
rex_version_older() {
  local have=${1:-} want=${2:-}
  local h1 h2 h3 w1 w2 w3
  have=${have%%-*}
  want=${want%%-*}
  if [ -z "$have" ]; then
    return 0
  fi
  if [ "$have" = "$want" ]; then
    return 1
  fi
  IFS=. read -r h1 h2 h3 <<EOF
$have
EOF
  IFS=. read -r w1 w2 w3 <<EOF
$want
EOF
  h1=${h1:-0}; h2=${h2:-0}; h3=${h3:-0}
  w1=${w1:-0}; w2=${w2:-0}; w3=${w3:-0}
  case "$h1$h2$h3$w1$w2$w3" in
    *[!0-9]*) return 0 ;;
  esac
  if [ "$h1" -eq 0 ] && [ "$h2" -eq 0 ]; then
    if [ "$w1" -gt 0 ] || [ "$w2" -gt 0 ]; then
      return 0
    fi
  fi
  if [ "$h1" -ne "$w1" ]; then
    [ "$h1" -lt "$w1" ]
    return $?
  fi
  if [ "$h2" -ne "$w2" ]; then
    [ "$h2" -lt "$w2" ]
    return $?
  fi
  [ "$h3" -lt "$w3" ]
}

rex_config_upgrade() {
  local rex_bin=$1
  local arch="" artifact="" json="" stable="" url="" want_sha=""
  local first_line="" installed=""

  case $(uname -m) in
    aarch64|arm64) arch=arm64 ;;
    x86_64|amd64) arch=amd64 ;;
    *) den_fail "unsupported architecture: $(uname -m)" "den up --only=rex-config" ;;
  esac
  artifact="rex-linux-${arch}.tar.gz"

  if ! command -v jq >/dev/null 2>&1; then
    den_fail "jq is required to parse the Rex release manifest" "brew install jq, then run den up --only=rex-config"
  fi
  if ! command -v sha256sum >/dev/null 2>&1; then
    den_fail "sha256sum is required to verify the Rex download" "den up --only=rex-config"
  fi

  if ! json=$(curl -fsS --connect-timeout 15 -m 15 "$REX_RELEASE_URL" 2>/dev/null); then
    ui_warn "could not reach $REX_RELEASE_URL; skipping Rex upgrade"
    return 0
  fi

  stable=$(printf '%s' "$json" | jq -r '.version // empty') || stable=""
  url=$(printf '%s' "$json" | jq -r --arg f "$artifact" '.artifacts[] | select(.filename == $f) | .downloadUrl // empty' | head -n 1) || url=""
  want_sha=$(printf '%s' "$json" | jq -r --arg f "$artifact" '.artifacts[] | select(.filename == $f) | .sha256 // empty' | head -n 1) || want_sha=""
  if [ -z "$stable" ] || [ -z "$url" ] || [ -z "$want_sha" ]; then
    den_fail "Rex release manifest is missing $artifact metadata" "den up --only=rex-config"
  fi

  if [ -x "$rex_bin" ]; then
    first_line=$("$rex_bin" version 2>/dev/null | sed -n '1p') || first_line=""
    installed=${first_line#rex }
    if [ "$first_line" = "rex $stable" ]; then
      ui_ok "Rex $stable is current"
      return 0
    fi
    if ! rex_version_older "$installed" "$stable"; then
      ui_ok "Rex $installed is current (stable is $stable)"
      return 0
    fi
  fi

  ui_step "upgrading Rex (${installed:-missing} -> $stable)"
  if ! (
    set -euo pipefail
    local work="" tarball="" got_sha="" new_ver=""
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    tarball="$work/$artifact"

    if ! curl -fsSL --connect-timeout 15 -m 120 -o "$tarball" "$url"; then
      ui_err "failed to download $artifact"
      exit 1
    fi
    got_sha=$(sha256sum "$tarball" | awk '{print $1}')
    if [ "$got_sha" != "$want_sha" ]; then
      ui_err "sha256 mismatch for $artifact (got $got_sha, want $want_sha)"
      exit 1
    fi
    if ! tar -xzf "$tarball" -C "$work"; then
      ui_err "failed to extract $artifact"
      exit 1
    fi
    if [ ! -f "$work/rex" ]; then
      ui_err "$artifact did not contain a rex binary"
      exit 1
    fi
    chmod 755 "$work/rex"
    new_ver=$("$work/rex" version 2>/dev/null | sed -n '1p') || new_ver=""
    if [ "$new_ver" != "rex $stable" ]; then
      ui_err "extracted binary reported '${new_ver:-nothing}', expected 'rex $stable'"
      exit 1
    fi

    mkdir -p "$(dirname "$rex_bin")"
    cp "$work/rex" "${rex_bin}.new"
    chmod 755 "${rex_bin}.new"
    mv -f "${rex_bin}.new" "$rex_bin"
  ); then
    den_fail "Rex upgrade to $stable failed" "den up --only=rex-config"
  fi

  ui_ok "Rex ${installed:-missing} -> $stable; the running server switches on its next restart"
  ui_info "restart when ready: systemctl --user restart rex.service (ends running programs; resume rules bring agents back)"
}

rex_config_install_lua() {
  local cfg_dir="$HOME/.config/rex"
  local src_lua="$DEN_ROOT/vm/rex/den.lua"
  local dst_lua="$cfg_dir/den.lua"
  local init_lua="$cfg_dir/init.lua"
  local changed=0

  if [ ! -r "$src_lua" ]; then
    den_fail "missing $src_lua" "den up --only=rex-config"
  fi

  mkdir -p "$cfg_dir"
  if [ "$(readlink "$dst_lua" 2>/dev/null || true)" != "$src_lua" ]; then
    ln -sfn "$src_lua" "$dst_lua"
    changed=1
  fi

  if [ ! -f "$init_lua" ]; then
    cat >"$init_lua" <<'EOF'
-- >>> den >>>
local ok_den, den_err = pcall(require, "den")
-- <<< den <<<
EOF
    changed=1
  elif ! grep -Fq -- '-- >>> den >>>' "$init_lua"; then
    # Ensure a leading newline when appending to a non-empty file.
    if [ -s "$init_lua" ]; then
      printf '\n' >>"$init_lua"
    fi
    cat >>"$init_lua" <<'EOF'
-- >>> den >>>
local ok_den, den_err = pcall(require, "den")
-- <<< den <<<
EOF
    changed=1
  fi

  if [ "$changed" = 1 ]; then
    ui_ok "installed $dst_lua and wired $init_lua"
  else
    ui_ok "Rex config is current"
  fi
}

phase_rex_config() {
  local rex_bin="$HOME/.local/bin/rex"
  local out=""

  rex_config_upgrade "$rex_bin"
  rex_config_install_lua

  if [ ! -x "$rex_bin" ]; then
    den_fail "Rex binary not found at $rex_bin" "den up --only=rex-config"
  fi
  if ! out=$("$rex_bin" config check 2>&1); then
    ui_err "rex config check failed"
    printf '%s\n' "$out" | sed 's/^/    /' >&2 || true
    den_fail "rex config check failed" "den up --only=rex-config"
  fi
  ui_info "load it now: rex config reload"
}
