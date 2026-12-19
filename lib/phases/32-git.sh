# shellcheck shell=bash
# 32-git.sh — global git defaults and identity.

den_phase git \
  --title "Git config" \
  --about "Global git defaults: branch, rebase, rerere, and your identity" \
  --os any

# Set one key only when it has no value, so a local choice survives.
den_git_default() {
  local key=$1 value=$2 current
  current=$(git config --global --get "$key" 2>/dev/null) || current=""
  if [ -n "$current" ]; then
    return 0
  fi
  if ! git config --global "$key" "$value"; then
    den_fail "could not set git $key" "git config --global $key $value"
  fi
  ui_step "git config $key = $value"
}

# Set identity from config.env when it differs; an empty key keeps the current.
den_git_identity() {
  local key=$1 value=$2 current
  if [ -z "$value" ]; then
    return 0
  fi
  current=$(git config --global --get "$key" 2>/dev/null) || current=""
  if [ "$current" = "$value" ]; then
    return 0
  fi
  if ! git config --global "$key" "$value"; then
    den_fail "could not set git $key" "git config --global $key \"$value\""
  fi
  ui_step "git config $key = $value"
}

# Ensure the normal github.com credential helper is gh. When no gh helper is
# configured, gh writes its helper into the global config.
den_git_gh_helper() {
  local helpers="" helper
  while IFS= read -r helper; do
    if [ -n "$helper" ]; then
      helpers="$helpers$helper"$'\n'
    fi
  done < <(git config --global --get-all credential.https://github.com.helper 2>/dev/null || true)
  while IFS= read -r helper; do
    if [ -n "$helper" ]; then
      helpers="$helpers$helper"$'\n'
    fi
  done < <(git config --global --get-all credential.helper 2>/dev/null || true)
  case $helpers in
    *'gh auth git-credential'*) return 0 ;;
  esac
  if ! command -v gh >/dev/null 2>&1; then
    return 0
  fi
  if ! den_with_timeout 15 gh auth setup-git --hostname github.com >/dev/null 2>&1; then
    ui_warn "gh auth setup-git failed; github.com pushes may ask for credentials"
    return 0
  fi
  ui_step "git credential helper for github.com is gh"
  return 0
}

# Push to the personal owners' repos (GIT_PERSONAL_OWNERS, default acastro2)
# as the acastro2 gh account, without changing the active gh account. Needs
# useHttpPath so git passes the repo path to the match.
den_git_personal_helpers() {
  local owners=${GIT_PERSONAL_OWNERS:-acastro2} owner key
  # shellcheck disable=SC2016  # literal git credential helper; $1 and $(...) run in git's shell
  local helper='!f(){ test "$1" = get && echo username=acastro2 && echo "password=$(gh auth token --user acastro2)"; }; f'
  if ! gh auth token --user acastro2 >/dev/null 2>&1; then
    ui_info "gh has no acastro2 login; skipping the personal push helpers"
    return 0
  fi
  while IFS= read -r owner; do
    owner=$(printf '%s' "$owner" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    if [ -z "$owner" ]; then
      continue
    fi
    case $owner in
      *[!A-Za-z0-9._-]*)
        ui_warn "skipping invalid GIT_PERSONAL_OWNERS entry: $owner"
        continue
        ;;
    esac
    key="credential.https://github.com/$owner.helper"
    if [ "$(git config --global --get-all "$key" 2>/dev/null | tail -n 1)" = "$helper" ]; then
      continue
    fi
    git config --global --unset-all "$key" 2>/dev/null || true
    if ! git config --global "$key" "" ||
      ! git config --global --add "$key" "$helper" ||
      ! git config --global credential.https://github.com.useHttpPath true; then
      den_fail "could not set the $owner push helper" "git config --global --add $key '<helper>'"
    fi
    ui_step "git pushes to github.com/$owner use the acastro2 account"
  done < <(printf '%s\n' "$owners" | tr ',' '\n')
  return 0
}

den_git_acastro2_helper() {
  den_git_personal_helpers
}

# Write one git config file atomically from its temp; prints when it changed.
den_git_commit_file() { # tmp target label
  local tmp=$1 target=$2 label=$3
  chmod 600 "$tmp" 2>/dev/null || true
  if [ -f "$target" ] && cmp -s "$tmp" "$target"; then
    rm -f "$tmp"
    return 0
  fi
  if ! mv "$tmp" "$target"; then
    rm -f "$tmp"
    den_fail "could not write $label" "fix permissions on $(dirname "$target")"
  fi
  chmod 600 "$target" 2>/dev/null || true
  ui_step "wrote $label"
  return 0
}

den_git_profile_included() {
  local value tilde_path
  # shellcheck disable=SC2088  # literal ~ form a prior run may have written
  tilde_path='~/.config/git/den-profile.gitconfig'
  while IFS= read -r value; do
    case $value in
      "$tilde_path"|"$HOME/.config/git/den-profile.gitconfig") return 0 ;;
    esac
  done < <(git config --global --get-all include.path 2>/dev/null || true)
  return 1
}

# Work identity and includeIf rules stay machine-local: values come from
# ~/.config/den/local.env, and nothing is written when GIT_WORK_EMAIL is empty.
den_git_work_config() {
  local dir="$HOME/.config/git" work_cfg="$HOME/.config/git/work.gitconfig"
  local profile_cfg="$HOME/.config/git/den-profile.gitconfig"
  local tmp="" name=${GIT_WORK_NAME:-${GIT_NAME:-}} org dirpath
  if [ -z "${GIT_WORK_EMAIL:-}" ]; then
    return 0
  fi
  if ! mkdir -p "$dir"; then
    den_fail "could not create $dir" "mkdir -p $dir"
  fi

  tmp="$work_cfg.tmp.$$"
  : >"$tmp" || den_fail "could not write $work_cfg" "fix permissions on $dir"
  if [ -n "$name" ]; then
    git config --file "$tmp" user.name "$name" ||
      { rm -f "$tmp"; den_fail "could not write work git user.name" "check $work_cfg"; }
  fi
  git config --file "$tmp" user.email "$GIT_WORK_EMAIL" ||
    { rm -f "$tmp"; den_fail "could not write work git user.email" "check $work_cfg"; }
  den_git_commit_file "$tmp" "$work_cfg" "$work_cfg"

  tmp="$profile_cfg.tmp.$$"
  : >"$tmp" || den_fail "could not write $profile_cfg" "fix permissions on $dir"
  {
    if [ -n "${GIT_WORK_ORGS:-}" ]; then
      while IFS= read -r org; do
        org=$(printf '%s' "$org" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        if [ -z "$org" ]; then
          continue
        fi
        case $org in
          *[!A-Za-z0-9._-]*)
            ui_warn "skipping invalid GIT_WORK_ORGS entry: $org"
            continue
            ;;
        esac
        printf '[includeIf "hasconfig:remote.*.url:https://github.com/%s/**"]\n' "$org"
        printf '\tpath = ~/.config/git/work.gitconfig\n'
        printf '[includeIf "hasconfig:remote.*.url:git@github.com:%s/**"]\n' "$org"
        printf '\tpath = ~/.config/git/work.gitconfig\n'
      done < <(printf '%s\n' "$GIT_WORK_ORGS" | tr ',' '\n')
    fi
    if [ -n "${GIT_WORK_DIRS:-}" ]; then
      while IFS= read -r dirpath; do
        dirpath=$(printf '%s' "$dirpath" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        if [ -z "$dirpath" ]; then
          continue
        fi
        while [ "$dirpath" != "/" ] && [ "${dirpath%/}" != "$dirpath" ]; do
          dirpath=${dirpath%/}
        done
        printf '[includeIf "gitdir:%s/"]\n' "$dirpath"
        printf '\tpath = ~/.config/git/work.gitconfig\n'
      done < <(printf '%s\n' "$GIT_WORK_DIRS" | tr ',' '\n')
    fi
  } >"$tmp"
  den_git_commit_file "$tmp" "$profile_cfg" "$profile_cfg"

  if ! den_git_profile_included; then
    if ! git config --global --add include.path "$HOME/.config/git/den-profile.gitconfig"; then
      den_fail "could not include $profile_cfg in the global git config" \
        "git config --global --add include.path ~/.config/git/den-profile.gitconfig"
    fi
    ui_step "git includes $profile_cfg"
  fi
  return 0
}

# gh alias co -> pr checkout, when gh is available and the alias differs.
den_git_gh_alias() {
  if ! command -v gh >/dev/null 2>&1; then
    return 0
  fi
  if gh alias list 2>/dev/null | grep -qE '^co:[[:space:]]*pr checkout$'; then
    return 0
  fi
  if gh alias set co 'pr checkout' >/dev/null 2>&1; then
    ui_step "gh alias co = pr checkout"
  else
    ui_warn "could not set gh alias co; run: gh alias set co 'pr checkout'"
  fi
}

phase_git() {
  if ! command -v git >/dev/null 2>&1; then
    den_skip "git is not installed" "brew install git, then run den up --only=git"
  fi
  den_git_default init.defaultBranch main
  den_git_default pull.rebase true
  den_git_default rerere.enabled true
  den_git_gh_helper
  den_git_personal_helpers
  den_git_gh_alias
  if [ -z "${GIT_NAME:-}" ] && [ -z "${GIT_EMAIL:-}" ]; then
    ui_info "GIT_NAME and GIT_EMAIL are not set; keeping the current identity"
  else
    den_git_identity user.name "${GIT_NAME:-}"
    den_git_identity user.email "${GIT_EMAIL:-}"
  fi
  den_git_work_config
  ui_ok "git globals are set"
}
