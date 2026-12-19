# shellcheck shell=bash
# 20-packages.sh — Homebrew bundle for this host: Brewfile on the Mac,
# Brewfile.linux in the VM.

den_phase packages \
  --title "Packages" \
  --about "Homebrew bundle: the Mac package list, or the VM list on Linux" \
  --os any \
  --needs "brew net"

# Print "tap|url" for every tap the Brewfile declares; url is empty when the
# repo is named homebrew-* and brew can find it by name.
den_packages_taps() {
  local file=$1
  awk -F'"' '/^[[:space:]]*tap[[:space:]]/ { url = ""; if (NF >= 4) url = $4; print $2 "|" url }' "$file"
}

phase_packages() {
  local brewfile trusts tap tap_url external="" unmanaged="" unmanaged_tokens="" skip_tokens="" filtered="" merged="" label="Brewfile" frag="" token app
  brewfile=${DEN_ROOT:-}/Brewfile
  if [ "$(den_os)" = linux ]; then
    brewfile=${DEN_ROOT:-}/Brewfile.linux
    label=Brewfile.linux
  fi
  if [ ! -r "$brewfile" ]; then
    den_fail "cannot read ${brewfile##*/}" \
      "restore ${brewfile##*/} in the den repo, then run den up --only=packages"
  fi

  # On the Mac, merge the common Brewfile with the active profile fragment
  # before filtering casks that Jamf/MDM already manages in /Applications.
  if [ "$(den_os)" = macos ]; then
    merged=$(mktemp "${TMPDIR:-/tmp}/den-Brewfile.XXXXXX") || merged=""
    if [ -z "$merged" ]; then
      den_fail "could not make a temp Brewfile" "check TMPDIR"
    fi
    if ! cat "$brewfile" >"$merged"; then
      rm -f "$merged"
      den_fail "could not read $brewfile" "restore Brewfile in the den repo"
    fi
    frag=$(den_profile_brewfile) || frag=""
    if [ -n "$frag" ]; then
      if ! { printf '\n'; cat "$frag"; } >>"$merged"; then
        rm -f "$merged"
        den_fail "could not read $frag" "restore profiles/${DEN_PROFILE:-personal}.Brewfile"
      fi
    fi
    brewfile=$merged
    label="Brewfile (${DEN_PROFILE:-personal})"
  fi

  # Homebrew refuses formulae from a third-party tap until it is trusted. A tap
  # whose repo is not named homebrew-* needs its URL (tap "a/b", "URL").
  trusts=0
  if brew trust --help >/dev/null 2>&1; then
    trusts=1
  fi
  while IFS='|' read -r tap tap_url; do
    if [ -z "$tap" ]; then
      continue
    fi
    if [ "$trusts" = 1 ]; then
      if [ -n "$tap_url" ]; then
        brew tap "$tap" "$tap_url" >/dev/null 2>&1 || true
      else
        brew tap "$tap" >/dev/null 2>&1 || true
      fi
      brew trust "$tap" >/dev/null 2>&1 || ui_warn "could not trust tap $tap"
    fi
  done < <(den_packages_taps "$brewfile")

  # Casks whose app is already in /Applications are left out: Jamf/MDM owns
  # its copy, and a manual user-owned copy would make brew bundle fail
  # (lib/registry.sh). Brew-installed casks stay in so appdir can move them.
  if [ "$(den_os)" = macos ]; then
    external=$(den_registry_external_casks | tr '\n' ' ')
    unmanaged=$(den_registry_unmanaged_casks) || unmanaged=""
    while IFS='|' read -r token app; do
      if [ -z "$token" ]; then
        continue
      fi
      unmanaged_tokens="$unmanaged_tokens $token"
      ui_warn "$app already exists in $(den_registry_system_appdir) outside brew; skipped cask $token (fix: quit and move $app out of $(den_registry_system_appdir) so brew can install it, or add it to DEN_EXTERNAL_APPS in ~/.config/den/local.env)"
    done <<<"$unmanaged"
    skip_tokens=" $external $unmanaged_tokens "
  fi
  case $skip_tokens in
    *[![:space:]]*)
      filtered=$(mktemp "${TMPDIR:-/tmp}/den-Brewfile.XXXXXX") ||
        den_fail "could not make a temp Brewfile" "check TMPDIR"
      ;;
  esac
  if [ -n "$filtered" ]; then
    awk -v skip="$skip_tokens" '
      /^[[:space:]]*cask[[:space:]]+"/ {
        t = $0; sub(/^[[:space:]]*cask[[:space:]]+"/, "", t); sub(/".*/, "", t)
        if (index(skip, " " t " ")) next
      }
      { print }' "$brewfile" >"$filtered"
    if [ -n "$(printf '%s' "$external" | tr -d ' ')" ]; then
      ui_info "managed in /Applications (Jamf/MDM), not installed by brew: ${external% }"
    fi
    if [ -n "$merged" ]; then
      rm -f "$merged"
      merged=""
    fi
    brewfile=$filtered
  fi

  # --no-upgrade maps the machine to an installed set; upgrades stay explicit
  # unless DEN_BREW_UPGRADE=1 (used by `den nightly`).
  # </dev/null keeps brew from reading the loop's stdin.
  local bundle_flag="--no-upgrade"
  if [ "${DEN_BREW_UPGRADE:-0}" = 1 ]; then
    ui_step "brew update"
    brew update </dev/null || ui_warn "brew update failed; continuing"
    bundle_flag="--upgrade"
  fi
  ui_step "brew bundle --file=$label $bundle_flag"
  # One retry: on a fresh host, formulae from a just-tapped tap can fail inside
  # the first bundle and then install cleanly (seen on a new VM with
  # opentunnel and rex-agent-restore). The second pass only does what is left.
  if ! brew bundle --file="$brewfile" "$bundle_flag" </dev/null &&
    ! { ui_step "brew bundle again (the first pass had failures)"; brew bundle --file="$brewfile" "$bundle_flag" </dev/null; }; then
    [ -z "$filtered" ] || rm -f "$filtered"
    [ -z "$merged" ] || rm -f "$merged"
    den_fail "brew bundle had failures" \
      "fix the failing line in $label, then run den up --only=packages"
  fi
  [ -z "$filtered" ] || rm -f "$filtered"
  [ -z "$merged" ] || rm -f "$merged"
  ui_ok "packages from $label are installed"
}
