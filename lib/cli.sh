# shellcheck shell=bash
# lib/cli.sh — doctor, clean, sessions, setup, update, dashboard.
# Contract: docs/den/CONTRACT.md. Bash 3.2.

den_snapshots_dir() {
  printf '%s' "$HOME/.local/state/den/snapshots"
}

# den_snapshot_paths <prefix> <path...>: tar the paths that exist, relative to
# $HOME, into <snapshots>/<prefix>-<stamp>.tar.gz. Prints the archive.
# Returns 0 with a snapshot, 1 when nothing exists, 2 when the snapshot failed.
den_snapshot_paths() {
  local prefix=${1:-snapshot} dir stamp snap p
  if [ $# -gt 0 ]; then
    shift
  fi
  local existing=()
  for p in "$@"; do
    if [ -e "$HOME/$p" ] || [ -L "$HOME/$p" ]; then
      existing[${#existing[@]}]=$p
    fi
  done
  if [ ${#existing[@]} -eq 0 ]; then
    return 1
  fi
  dir=$(den_snapshots_dir)
  if ! mkdir -p "$dir"; then
    return 2
  fi
  chmod 700 "$dir" 2>/dev/null || true
  stamp=$(date +%Y%m%d-%H%M%S)
  snap="$dir/$prefix-$stamp.tar.gz"
  if ! tar -czf "$snap" -C "$HOME" "${existing[@]}"; then
    return 2
  fi
  chmod 600 "$snap" 2>/dev/null || true
  printf '%s' "$snap"
  return 0
}

# ── doctor ────────────────────────────────────────────────────────────

# Is den itself installed where a shell finds it? The link is what every run
# creates, so this catches a link that was never made and a PATH that lost it.
den_doctor_self() {
  local link="$HOME/.local/bin/den" found
  found=$(command -v den 2>/dev/null) || found=""
  if [ "$(readlink "$link" 2>/dev/null)" != "${DEN_ROOT:-}/bin/den" ]; then
    printf 'den: ~/.local/bin/den is missing or points elsewhere (fix: den up --only=shell)\n'
    return 1
  fi
  printf 'den: ~/.local/bin/den -> %s\n' "$(readlink "$link")"
  if [ "$found" != "$link" ] && [ "$found" != "${DEN_ROOT:-}/bin/den" ]; then
    # shellcheck disable=SC2016  # the text is the command the user pastes
    printf 'den: not on PATH in this shell (fix: export PATH="$HOME/.local/bin:$PATH", or open a new tab)\n'
    return 1
  fi
  return 0
}

# Read-only move-readiness warnings: uncommitted/unpushed config repos and
# local SSH private key files. Warnings only, always returns 0.
den_doctor_move_ready() {
  local repo rel dirty upstream ahead f key_names
  for repo in "$HOME/.config/opencode" "$HOME/.claude" "$HOME/.agents/skills"; do
    if [ ! -d "$repo/.git" ]; then
      continue
    fi
    rel=${repo#"$HOME"/}
    dirty=$(git -C "$repo" status --porcelain 2>/dev/null) || dirty=""
    if [ -n "$dirty" ]; then
      printf '  ! %s has uncommitted changes (commit or push it)\n' "$rel"
    fi
    upstream=$(git -C "$repo" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) || upstream=""
    if [ -n "$upstream" ]; then
      ahead=$(git -C "$repo" rev-list --count "$upstream..HEAD" 2>/dev/null) || ahead=0
      if [ "${ahead:-0}" -gt 0 ]; then
        printf '  ! %s has %s unpushed commit(s)\n' "$rel" "$ahead"
      fi
    elif git -C "$repo" rev-parse --verify -q HEAD >/dev/null 2>&1; then
      ahead=$(git -C "$repo" rev-list --count HEAD --not --remotes 2>/dev/null) || ahead=0
      if [ "${ahead:-0}" -gt 0 ]; then
        printf '  ! %s has %s commit(s) not pushed to a remote\n' "$rel" "$ahead"
      fi
    fi
  done

  if [ -d "$HOME/.ssh" ]; then
    key_names=""
    for f in "$HOME/.ssh"/*; do
      if [ ! -f "$f" ]; then
        continue
      fi
      case ${f##*/} in
        *.pub|known_hosts*|authorized_keys*|config*) continue ;;
      esac
      if head -n 1 "$f" 2>/dev/null | grep -q 'PRIVATE KEY'; then
        if [ -z "$key_names" ]; then
          key_names=${f##*/}
        else
          key_names="$key_names, ${f##*/}"
        fi
      fi
    done
    if [ -n "$key_names" ]; then
      printf '  ! local private key files in ~/.ssh (%s); ssh uses the 1Password IdentityAgent, so import them into 1Password (or set IdentityAgent explicitly in ~/.ssh/config to the default agent); remove any unused local files\n' "$key_names"
    fi
  fi
  return 0
}

den_cmd_doctor() {
  local strict=0 fn name rc total=0 broken=0
  while [ $# -gt 0 ]; do
    case $1 in
      --strict) strict=1 ;;
      *) den_die "usage: den doctor [--strict]" ;;
    esac
    shift
  done
  den_config_load
  ui_banner
  DEN_DOCTOR_PHASES=""
  for fn in $(declare -F | awk '{print $3}' | grep '^den_doctor_' | sort || true); do
    name=${fn#den_doctor_}
    ui_section "Doctor: $name"
    rc=0
    "$fn" || rc=$?
    total=$((total + 1))
    if [ "$rc" -ne 0 ]; then
      broken=$((broken + 1))
    fi
  done
  printf '\n'
  if [ "$total" -eq 0 ]; then
    ui_info "doctor: no checks available"
  fi
  if [ "$broken" -gt 0 ]; then
    ui_warn "doctor: $total checks, $broken broken"
    if [ -n "$DEN_DOCTOR_PHASES" ]; then
      ui_info "den fix reruns: ${DEN_DOCTOR_PHASES// /, }"
    fi
  else
    ui_ok "doctor: $total checks, nothing broken"
  fi
  if [ "$strict" = 1 ] && [ "$broken" -gt 0 ]; then
    exit 1
  fi
  exit 0
}

# ── clean ─────────────────────────────────────────────────────────────
# Only what den declares: registry remove paths, installed Brewfile tokens,
# and (with --host-drift) undeclared Homebrew leaves. Casks are never removed
# by host drift, and local session/config data is never touched.

DEN_CLEAN_PATHS=()
DEN_CLEAN_FORMULAE=()
DEN_CLEAN_CASKS=()
DEN_CLEAN_DRIFT=()
DEN_CLEAN_MISSING_REGISTRY=0
DEN_CLEAN_MISSING_BREWFILE=0
DEN_CLEAN_MISSING_DRIFT=0

den_clean_protected() {
  case ${1:-} in
    .config/zsh/local.zsh|.claude|.claude/*|.local/share/opencode|.local/share/opencode/*|.snowflake|.snowflake/*) return 0 ;;
  esac
  return 1
}

den_clean_plan_registry() {
  local name kind target spec remove path
  if ! declare -F den_registry_rows >/dev/null 2>&1; then
    DEN_CLEAN_MISSING_REGISTRY=1
    return 0
  fi
  # shellcheck disable=SC2034  # kind/spec are part of the row format, not used here
  while IFS='|' read -r name kind target spec remove; do
    if [ -z "${name:-}" ]; then
      continue
    fi
    if [ -z "${remove:-}" ]; then
      remove=$target
    fi
    # shellcheck disable=SC2086  # the remove column is a space list
    for path in $remove; do
      case $path in
        ''|/*) continue ;;
      esac
      if den_clean_protected "$path"; then
        continue
      fi
      if [ -e "$HOME/$path" ] || [ -L "$HOME/$path" ]; then
        DEN_CLEAN_PATHS[${#DEN_CLEAN_PATHS[@]}]=$path
      fi
    done
  done < <(den_registry_rows "$(den_os)" 2>/dev/null || true)
}

den_clean_listed() { # newline-list token
  case "
$1
" in
    *"
$2
"*) return 0 ;;
  esac
  return 1
}

den_clean_plan_brew() {
  local file entry token installed_f installed_c
  if ! declare -F den_brewfile_entries >/dev/null 2>&1; then
    DEN_CLEAN_MISSING_BREWFILE=1
    return 0
  fi
  case $(den_os) in
    linux) file="$DEN_ROOT/Brewfile.linux" ;;
    *) file="$DEN_ROOT/Brewfile" ;;
  esac
  if [ ! -r "$file" ]; then
    DEN_CLEAN_MISSING_BREWFILE=1
    return 0
  fi
  installed_f=$(brew list --formula 2>/dev/null) || installed_f=""
  installed_c=$(brew list --cask 2>/dev/null) || installed_c=""
  while IFS= read -r entry; do
    case ${entry:-} in
      "brew "*)
        token=${entry#brew }
        if den_clean_listed "$installed_f" "$token"; then
          DEN_CLEAN_FORMULAE[${#DEN_CLEAN_FORMULAE[@]}]=$token
        fi
        ;;
      "cask "*)
        token=${entry#cask }
        if den_clean_listed "$installed_c" "$token"; then
          DEN_CLEAN_CASKS[${#DEN_CLEAN_CASKS[@]}]=$token
        fi
        ;;
    esac
  done < <(den_brewfile_entries "$file" 2>/dev/null || true)
}

den_clean_plan_drift() {
  local out line token
  if ! declare -F den_doctor_host_drift >/dev/null 2>&1; then
    DEN_CLEAN_MISSING_DRIFT=1
    return 0
  fi
  out=$(den_doctor_host_drift 2>/dev/null) || out=""
  while IFS= read -r line; do
    case $line in
      *--cask*) continue ;;
      *"brew remove "*|*"brew uninstall "*) ;;
      *) continue ;;
    esac
    token=$(printf '%s\n' "$line" |
      sed -n -E 's/.*brew (remove|uninstall)( --force)? +([A-Za-z0-9@._+/-]+).*/\3/p' |
      head -n 1)
    if [ -n "$token" ]; then
      DEN_CLEAN_DRIFT[${#DEN_CLEAN_DRIFT[@]}]=$token
    fi
  done <<EOF
$out
EOF
}

den_clean_plan_build() {
  den_clean_plan_registry
  den_clean_plan_brew
  if [ "${1:-0}" = 1 ]; then
    den_clean_plan_drift
  fi
}

den_clean_print_plan() {
  local p f empty=1
  if [ "$DEN_CLEAN_MISSING_REGISTRY" = 1 ]; then
    ui_warn "clean: the install registry is unavailable (lib/registry.sh); managed installs are not in this plan"
  fi
  if [ "$DEN_CLEAN_MISSING_BREWFILE" = 1 ]; then
    ui_warn "clean: Brewfile entries are unavailable (lib/registry.sh); packages are not in this plan"
  fi
  if [ "$DEN_CLEAN_MISSING_DRIFT" = 1 ]; then
    ui_warn "clean: host drift is unavailable (lib/registry.sh); --host-drift is not in this plan"
  fi
  if [ ${#DEN_CLEAN_PATHS[@]} -gt 0 ]; then
    empty=0
    for p in "${DEN_CLEAN_PATHS[@]}"; do
      ui_info "would remove: ~/$p"
    done
  fi
  if [ ${#DEN_CLEAN_FORMULAE[@]} -gt 0 ]; then
    empty=0
    for f in "${DEN_CLEAN_FORMULAE[@]}"; do
      ui_info "would run: brew remove $f"
    done
  fi
  if [ ${#DEN_CLEAN_CASKS[@]} -gt 0 ]; then
    empty=0
    for f in "${DEN_CLEAN_CASKS[@]}"; do
      ui_info "would run: brew remove --cask $f"
    done
  fi
  if [ ${#DEN_CLEAN_DRIFT[@]} -gt 0 ]; then
    empty=0
    for f in "${DEN_CLEAN_DRIFT[@]}"; do
      ui_info "would run: brew remove --force $f"
    done
  fi
  if [ "$empty" = 1 ]; then
    ui_info "nothing to remove: every declared item is already gone"
  fi
}

den_clean_snapshot() {
  local snap rc=0
  if [ ${#DEN_CLEAN_PATHS[@]} -eq 0 ]; then
    return 0
  fi
  snap=$(den_snapshot_paths clean "${DEN_CLEAN_PATHS[@]}") || rc=$?
  case $rc in
    0)
      ui_info "snapshot: $snap"
      den_snapshots_prune clean
      ;;
    1) : ;;
    *)
      ui_err "clean: could not snapshot the paths it would delete; nothing removed"
      return 1
      ;;
  esac
  return 0
}

den_clean_apply() {
  local p f rc=0
  if [ ${#DEN_CLEAN_PATHS[@]} -gt 0 ]; then
    for p in "${DEN_CLEAN_PATHS[@]}"; do
      if [ -z "$p" ] || [ "$p" = "/" ]; then
        continue
      fi
      if den_clean_protected "$p"; then
        ui_warn "clean: refusing to remove ~/$p (protected)"
        continue
      fi
      if rm -rf "${HOME:?}/$p"; then
        ui_ok "removed ~/$p"
      else
        ui_warn "clean: could not remove ~/$p"
        rc=1
      fi
    done
  fi
  if [ ${#DEN_CLEAN_FORMULAE[@]} -gt 0 ]; then
    for f in "${DEN_CLEAN_FORMULAE[@]}"; do
      if brew remove "$f" >/dev/null 2>&1; then
        ui_ok "brew remove $f"
      else
        ui_warn "clean: brew remove $f failed"
      fi
    done
  fi
  if [ ${#DEN_CLEAN_CASKS[@]} -gt 0 ]; then
    for f in "${DEN_CLEAN_CASKS[@]}"; do
      if brew remove --cask "$f" >/dev/null 2>&1; then
        ui_ok "brew remove --cask $f"
      else
        ui_warn "clean: brew remove --cask $f failed"
      fi
    done
  fi
  if [ ${#DEN_CLEAN_DRIFT[@]} -gt 0 ]; then
    for f in "${DEN_CLEAN_DRIFT[@]}"; do
      if brew remove --force "$f" >/dev/null 2>&1; then
        ui_ok "brew remove --force $f"
      else
        ui_warn "clean: brew remove --force $f failed"
      fi
    done
  fi
  return "$rc"
}

den_cmd_clean() {
  local dry=0 host_drift=0 yes=0 answer=""
  while [ $# -gt 0 ]; do
    case $1 in
      --dry-run) dry=1 ;;
      --host-drift) host_drift=1 ;;
      --yes|-y) yes=1 ;;
      *) den_die "usage: den clean [--dry-run] [--host-drift] [--yes]" ;;
    esac
    shift
  done
  # Host drift is everything installed outside the Brewfile: removing it is a
  # human decision every time (CONTRACT: typed confirmation of the exact list).
  # The check sits below the dry-run branch: a dry run removes nothing, so it
  # never needs the typed confirmation.
  den_config_load
  den_clean_plan_build "$host_drift"
  ui_section "Clean"
  if [ "$dry" = 1 ]; then
    ui_info "dry run: printing the plan, removing nothing"
    den_clean_print_plan
    exit 0
  fi
  if [ "$host_drift" = 1 ] && [ "$yes" = 1 ]; then
    den_die "den clean --host-drift always asks you to type clean; --yes is refused"
  fi
  if [ "$yes" = 0 ] && ! den_is_tty; then
    ui_err "den clean needs a terminal to confirm, or --yes; nothing removed"
    exit 2
  fi
  den_clean_print_plan
  if [ "$yes" = 0 ]; then
    printf 'Type clean to remove these: ' >&2
    IFS= read -r answer || answer=""
    if [ "$answer" != clean ]; then
      ui_warn "not confirmed; nothing removed"
      exit 2
    fi
  fi
  if ! den_clean_snapshot; then
    exit 1
  fi
  if ! den_clean_apply; then
    exit 1
  fi
  ui_ok "clean complete"
  exit 0
}

# ── sessions ──────────────────────────────────────────────────────────

den_sessions_units() {
  cat <<'EOF'
.local/share/opencode/opencode.db
.claude/projects
.claude/history.jsonl
.claude/sessions
.claude.json
.snowflake/cortex/conversations
.snowflake/cortex/settings.json
.snowflake/cortex/cortex.json
.snowflake/cortex/permissions.json
.snowflake/cortex/skills.json
.snowflake/cortex/skills
.snowflake/cortex/plugins
.snowflake/cortex/commands
.snowflake/cortex/thread_goals.sqlite
.snowflake/cortex/history
.snowflake/config.toml
.snowflake/connections.toml
EOF
}

# den_sessions_unexpected_path <norm-file>: print the first member of the
# normalized archive list that is not a session path, and return 1; print
# nothing and return 0 when every member is allowed. One pass over the members,
# so a 4000-file archive stays linear. The old per-member rescan of the whole
# list was O(N^2). A member is allowed when it is a session unit or under one,
# when it is a parent directory of another member, or when it is a Developer
# .cortex tree.
den_sessions_unexpected_path() { # norm-file
  local file=${1:-}
  # Units go through the environment: `awk -v` would re-lex a literal newline.
  DEN_SESSIONS_UNITS=$(den_sessions_units) awk '
    BEGIN {
      n = split(ENVIRON["DEN_SESSIONS_UNITS"], u, "\n")
      for (i = 1; i <= n; i++) {
        if (u[i] != "") unit[u[i]] = 1
      }
    }
    {
      member[++count] = $0
      dir = $0
      while (match(dir, /\/[^\/]+$/)) {
        dir = substr(dir, 1, RSTART - 1)
        parent[dir] = 1
      }
    }
    END {
      for (i = 1; i <= count; i++) {
        path = member[i]
        if (path in parent) continue
        if (path ~ /^Developer\/(.*\/)?\.cortex(\/.*)?$/) continue
        allowed = 0
        dir = path
        while (1) {
          if (dir in unit) { allowed = 1; break }
          if (!match(dir, /\/[^\/]+$/)) break
          dir = substr(dir, 1, RSTART - 1)
        }
        if (allowed) continue
        print path
        exit 1
      }
    }
  ' "$file"
}

den_sessions_has_member_under() { # members unit
  local members=${1:-} unit=${2:-} m
  while IFS= read -r m; do
    case $m in
      "$unit"|"$unit"/*) return 0 ;;
    esac
  done <<EOF
$members
EOF
  return 1
}

DEN_UNITS=""
den_sessions_add_unit() {
  case "
$DEN_UNITS" in
    *"
$1
"*) ;;
    *) DEN_UNITS="$DEN_UNITS$1"$'\n' ;;
  esac
}

# den_snapshots_prune <prefix>: keep the newest 5 <prefix>-*.tar.gz in the
# snapshots dir. Names carry the stamp, so name order is age order and ties
# cannot happen. Everything else in that dir (other prefixes, dotfiles-* from
# the shell phase) is left alone.
den_snapshots_prune() {
  local prefix=${1:-snapshot} dir f
  local snaps=()
  dir=$(den_snapshots_dir)
  if [ ! -d "$dir" ]; then
    return 0
  fi
  for f in "$dir/$prefix"-*.tar.gz; do
    if [ -f "$f" ]; then
      snaps[${#snaps[@]}]=$f
    fi
  done
  if [ ${#snaps[@]} -eq 0 ]; then
    return 0
  fi
  while IFS= read -r f; do
    if [ -n "$f" ] && [ -f "$f" ]; then
      rm -f -- "$f"
    fi
  done <<EOF
$(printf '%s\n' "${snaps[@]}" | sort -r | sed -n '6,$p')
EOF
  return 0
}

den_sessions_prune_snapshots() {
  den_snapshots_prune sessions
}

den_cmd_sessions_export() {
  if [ $# -gt 0 ]; then
    den_die "usage: den sessions export"
  fi
  local work dest out stamp size p rel db
  local paths=() tarargs=() excl=() skip pat
  ui_section "Sessions: export"
  work=$(mktemp -d "${TMPDIR:-/tmp}/den-export.XXXXXX") || den_die "sessions export: no temp dir"
  DEN_SESSIONS_WORK=$work
  trap 'rm -rf "${DEN_SESSIONS_WORK:-}"' EXIT

  for p in \
    ".claude/projects" \
    ".claude/history.jsonl" \
    ".claude/sessions" \
    ".snowflake/cortex/conversations" \
    ".snowflake/cortex/settings.json" \
    ".snowflake/cortex/cortex.json" \
    ".snowflake/cortex/permissions.json" \
    ".snowflake/cortex/skills.json" \
    ".snowflake/cortex/skills" \
    ".snowflake/cortex/plugins" \
    ".snowflake/cortex/commands" \
    ".snowflake/cortex/thread_goals.sqlite" \
    ".snowflake/cortex/history" \
    ".snowflake/config.toml"; do
    if [ -e "$HOME/$p" ]; then
      paths[${#paths[@]}]=$p
    fi
  done

  if [ -f "$HOME/.claude.json" ]; then
    paths[${#paths[@]}]=.claude.json
    ui_warn "sessions: ~/.claude.json is included; it holds account state and may hold credentials"
  fi

  if [ -d "$HOME/Developer" ]; then
    excl=()
    IFS=' ' read -r -a excl <<<"${DEN_SESSIONS_EXCLUDE:-}"
    while IFS= read -r p; do
      # DEN_SESSIONS_EXCLUDE: space-separated globs of checkouts to leave out
      # (work repos, say). Set it in ~/.config/den/local.env, not in the repo.
      skip=0
      for pat in ${excl[@]+"${excl[@]}"}; do
        # shellcheck disable=SC2254  # the pattern is a glob on purpose
        case $p in
          $pat) skip=1 ;;
        esac
      done
      if [ "$skip" = 1 ]; then
        continue
      fi
      rel=${p#"$HOME"/}
      paths[${#paths[@]}]=$rel
    done <<EOF
$(find "$HOME/Developer" -name .cortex -type d -print 2>/dev/null || true)
EOF
  fi

  db=".local/share/opencode/opencode.db"
  if [ -f "$HOME/$db" ]; then
    if command -v sqlite3 >/dev/null 2>&1; then
      mkdir -p "$work/.local/share/opencode"
      if sqlite3 "$HOME/$db" ".backup '$work/$db'" 2>/dev/null; then
        tarargs[${#tarargs[@]}]=-C
        tarargs[${#tarargs[@]}]=$work
        tarargs[${#tarargs[@]}]=$db
      else
        ui_warn "sessions: sqlite3 backup failed; packing the live database instead"
        tarargs[${#tarargs[@]}]=-C
        tarargs[${#tarargs[@]}]=$HOME
        tarargs[${#tarargs[@]}]=$db
      fi
    else
      tarargs[${#tarargs[@]}]=-C
      tarargs[${#tarargs[@]}]=$HOME
      tarargs[${#tarargs[@]}]=$db
    fi
  fi

  if [ ${#paths[@]} -gt 0 ]; then
    for p in "${paths[@]}"; do
      tarargs[${#tarargs[@]}]=-C
      tarargs[${#tarargs[@]}]=$HOME
      tarargs[${#tarargs[@]}]=$p
    done
  fi
  if [ ${#tarargs[@]} -eq 0 ]; then
    ui_err "sessions export: no session data found"
    exit 1
  fi

  dest="$HOME/.local/state/den/exports"
  if ! mkdir -p "$dest"; then
    ui_err "sessions export: could not create $dest"
    exit 1
  fi
  chmod 700 "$dest" 2>/dev/null || true
  stamp=$(date +%Y%m%d-%H%M%S)
  out="$dest/agent-sessions-$stamp.tar.gz"
  if ! tar -czf "$out" "${tarargs[@]}"; then
    ui_err "sessions export: could not write $out"
    exit 1
  fi
  chmod 600 "$out" 2>/dev/null || true
  size=$(du -h "$out" 2>/dev/null | cut -f1) || size="?"
  ui_ok "wrote $out (${size:-?})"
  ui_info "carry it by AirDrop or USB; restore with: den sessions import $out"
  rm -rf "$work"
  trap - EXIT
  exit 0
}

den_cmd_sessions_import() {
  local file="" yes=0 member p unit u snap stage rc=0 target bad
  while [ $# -gt 0 ]; do
    case $1 in
      --yes|-y) yes=1 ;;
      --) ;;
      -*)
        den_die "usage: den sessions import <file> [--yes]"
        ;;
      *)
        if [ -n "$file" ]; then
          den_die "usage: den sessions import <file> [--yes]"
        fi
        file=$1
        ;;
    esac
    shift
  done
  if [ -z "$file" ]; then
    den_die "usage: den sessions import <file> [--yes]"
  fi
  if [ ! -r "$file" ]; then
    ui_err "sessions import: cannot read $file"
    exit 1
  fi
  ui_section "Sessions: import"

  local work
  work=$(mktemp -d "${TMPDIR:-/tmp}/den-import.XXXXXX") || den_die "sessions import: no temp dir"
  DEN_SESSIONS_WORK=$work
  trap 'rm -rf "${DEN_SESSIONS_WORK:-}"' EXIT
  DEN_UNITS=""

  if ! tar -tzf "$file" >"$work/members" 2>/dev/null; then
    ui_err "sessions import: $file is not a readable .tar.gz; current data untouched"
    exit 1
  fi
  : >"$work/norm"
  while IFS= read -r member; do
    p=${member#./}
    p=${p%/}
    if [ -z "$p" ] || [ "$p" = "." ]; then
      continue
    fi
    case $p in
      /*|..|../*|*/..|*/../*)
        ui_err "sessions import: the archive contains an unsafe path: $member"
        exit 1
        ;;
    esac
    printf '%s\n' "$p" >>"$work/norm"
  done <"$work/members"
  if [ ! -s "$work/norm" ]; then
    ui_err "sessions import: $file is empty; current data untouched"
    exit 1
  fi
  DEN_SESSIONS_MEMBERS=$(cat "$work/norm")
  if ! bad=$(den_sessions_unexpected_path "$work/norm"); then
    ui_err "sessions import: unexpected path in archive: ${bad:-?}; current data untouched"
    exit 1
  fi

  while IFS= read -r unit; do
    if den_sessions_has_member_under "$DEN_SESSIONS_MEMBERS" "$unit"; then
      den_sessions_add_unit "$unit"
    fi
  done <<EOF
$(den_sessions_units)
EOF
  while IFS= read -r p; do
    case $p in
      Developer/*/.cortex|Developer/*/.cortex/*)
        u=$(printf '%s\n' "$p" | sed -E 's#^(.*/\.cortex)(/.*)?$#\1#')
        den_sessions_add_unit "$u"
        ;;
    esac
  done <<EOF
$DEN_SESSIONS_MEMBERS
EOF

  if [ -z "$DEN_UNITS" ]; then
    ui_err "sessions import: $file holds no expected session paths; current data untouched"
    exit 1
  fi

  if [ "$yes" = 0 ]; then
    if ! den_is_tty; then
      ui_err "sessions import needs a terminal to confirm, or --yes; nothing replaced"
      exit 2
    fi
    if ! ui_confirm "replace the current session data from $file?"; then
      ui_warn "not confirmed; nothing replaced"
      exit 1
    fi
  fi

  local existing=()
  while IFS= read -r u; do
    if [ -z "$u" ]; then
      continue
    fi
    if [ -e "$HOME/$u" ] || [ -L "$HOME/$u" ]; then
      existing[${#existing[@]}]=$u
    fi
  done <<EOF
$DEN_UNITS
EOF
  snap=""
  if [ ${#existing[@]} -gt 0 ]; then
    snap=$(den_snapshot_paths sessions "${existing[@]}") || rc=$?
    case $rc in
      0) ui_info "snapshot: $snap" ;;
      1) snap="" ;;
      *)
        ui_err "sessions import: could not snapshot current data; nothing replaced"
        exit 1
        ;;
    esac
  fi
  den_sessions_prune_snapshots

  stage="$work/stage"
  mkdir -p "$stage"
  if ! tar -xzf "$file" -C "$stage"; then
    ui_err "sessions import: could not extract $file; current data untouched"
    exit 1
  fi
  while IFS= read -r u; do
    if [ ! -e "$stage/$u" ] && [ ! -L "$stage/$u" ]; then
      ui_err "sessions import: the archive is missing $u; current data untouched"
      exit 1
    fi
  done <<EOF
$DEN_UNITS
EOF

  while IFS= read -r u; do
    if [ -z "$u" ]; then
      continue
    fi
    target="$HOME/$u"
    if [ -e "$target" ] || [ -L "$target" ]; then
      rm -rf "$target"
    fi
    mkdir -p "$(dirname "$target")" || {
      ui_err "sessions import: could not prepare $(dirname "$target")"
      exit 1
    }
    if ! mv "$stage/$u" "$target"; then
      ui_err "sessions import: could not move $u into place; restoring the snapshot"
      if [ -n "$snap" ]; then
        tar -xzf "$snap" -C "$HOME" || ui_warn "sessions import: snapshot restore failed; it is at $snap"
      fi
      exit 1
    fi
  done <<EOF
$DEN_UNITS
EOF

  ui_ok "sessions restored from $file"
  rm -rf "$work"
  trap - EXIT
  exit 0
}

den_cmd_sessions() {
  local sub=${1:-}
  if [ $# -gt 0 ]; then
    shift
  fi
  case $sub in
    export) den_cmd_sessions_export "$@" ;;
    import) den_cmd_sessions_import "$@" ;;
    move) den_cmd_sessions_move "$@" ;;
    *)
      den_die "usage: den sessions export | import <file> [--yes] | move <session> lima|ec2"
      ;;
  esac
}

# ── setup ─────────────────────────────────────────────────────────────

den_config_write_path_value() { # file key value
  local file=${1:-} key=${2:-} value=${3:-} tmp escaped
  if [ -z "$file" ] || [ -z "$key" ]; then
    return 1
  fi
  if ! mkdir -p "$(dirname "$file")"; then
    return 1
  fi
  # shellcheck disable=SC2016  # the backticks and dollars are sed patterns
  escaped=$(printf '%s' "$value" |
    sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\$/\\$/g' -e 's/`/\\`/g')
  tmp="$file.den-tmp.$$"
  if [ -f "$file" ]; then
    awk -v k="$key" -v v="$escaped" '
      index($0, k "=") == 1 { printf "%s=\"%s\"\n", k, v; done = 1; next }
      { print }
      END { if (!done) printf "%s=\"%s\"\n", k, v }
    ' "$file" >"$tmp" || return 1
  else
    printf '%s="%s"\n' "$key" "$escaped" >"$tmp" || return 1
  fi
  mv "$tmp" "$file"
}

den_config_write_value() { # key value
  den_config_write_path_value "$DEN_CONFIG" "${1:-}" "${2:-}"
}

den_profile_write() { # personal|work
  local name=${1:-} dir="$HOME/.config/den" tmp
  if [ -z "$name" ]; then
    return 1
  fi
  if ! mkdir -p "$dir"; then
    return 1
  fi
  tmp="$dir/.profile.tmp.$$"
  printf '%s\n' "$name" >"$tmp" || return 1
  mv "$tmp" "$dir/profile" || return 1
  chmod 600 "$dir/profile" 2>/dev/null || true
}

den_cmd_setup() {
  local value current toggle answer profile="" local_env="$HOME/.config/den/local.env"
  if [ $# -gt 0 ]; then
    den_die "den setup takes no arguments"
  fi
  den_config_load
  if ! den_is_tty; then
    ui_info "no terminal: edit $local_env by hand, then run den up"
    ui_info "profile: $HOME/.config/den/profile (personal or work)"
    ui_info "keys in $local_env: OP_VAULT, GIT_NAME, GIT_EMAIL, AGENT_VM, DEN_MACOS_DEFAULTS, DEN_TOUCHID_SUDO, DEN_REX, DEN_OPENCODE_WEB, DEN_VM, DEN_BROWSE_TUNNEL, DEN_HOST_MISE, DEN_HOST_AGENTS"
    ui_info "work keys in $local_env: GIT_WORK_NAME, GIT_WORK_EMAIL, GIT_WORK_ORGS, GIT_WORK_DIRS"
    exit 0
  fi
  den_state_dir_init
  ui_banner
  ui_section "Setup"
  while true; do
    profile=$(ui_input "profile (personal or work)" "${DEN_PROFILE:-personal}")
    case $profile in
      1|personal) profile=personal; break ;;
      2|work) profile=work; break ;;
      *) ui_warn "unknown profile: $profile (choose personal or work)" ;;
    esac
  done
  if ! den_profile_write "$profile"; then
    den_die "setup: could not write $HOME/.config/den/profile"
  fi
  ui_ok "profile: $profile (wrote $HOME/.config/den/profile)"
  DEN_PROFILE=$profile
  export DEN_PROFILE
  den_config_load
  ui_info "editing $local_env"
  if [ "$profile" = work ]; then
    value=$(ui_input "work git user name (blank allowed)" "${GIT_WORK_NAME:-}")
    den_config_write_path_value "$local_env" GIT_WORK_NAME "$value" ||
      den_die "setup: could not write $local_env"
    value=$(ui_input "work git user email (blank allowed)" "${GIT_WORK_EMAIL:-}")
    den_config_write_path_value "$local_env" GIT_WORK_EMAIL "$value" ||
      den_die "setup: could not write $local_env"
    value=$(ui_input "work GitHub orgs, comma-separated (blank allowed)" "${GIT_WORK_ORGS:-}")
    den_config_write_path_value "$local_env" GIT_WORK_ORGS "$value" ||
      den_die "setup: could not write $local_env"
  fi
  value=$(ui_input "1Password vault" "${OP_VAULT:-Private}")
  den_config_write_path_value "$local_env" OP_VAULT "$value" ||
    den_die "setup: could not write $local_env"
  value=$(ui_input "git user name" "${GIT_NAME:-}")
  den_config_write_path_value "$local_env" GIT_NAME "$value" ||
    den_die "setup: could not write $local_env"
  value=$(ui_input "git user email" "${GIT_EMAIL:-}")
  den_config_write_path_value "$local_env" GIT_EMAIL "$value" ||
    den_die "setup: could not write $local_env"
  value=$(ui_input "Lima agent VM name" "${AGENT_VM:-agent}")
  den_config_write_path_value "$local_env" AGENT_VM "$value" ||
    den_die "setup: could not write $local_env"
  for toggle in DEN_MACOS_DEFAULTS DEN_TOUCHID_SUDO DEN_REX DEN_OPENCODE_WEB DEN_VM DEN_BROWSE_TUNNEL; do
    eval "current=\${$toggle:-1}"
    if [ "$current" = 0 ]; then
      eval "current=off"
    else
      eval "current=on"
    fi
    if ui_confirm "$toggle ($current) on?"; then
      answer=1
    else
      answer=0
    fi
    den_config_write_path_value "$local_env" "$toggle" "$answer" ||
      den_die "setup: could not write $local_env"
  done
  chmod 600 "$local_env" 2>/dev/null || true
  ui_ok "wrote machine values to $local_env"
  if ui_confirm "run den up now?"; then
    den_cmd_up
  fi
  exit 0
}

# ── update ────────────────────────────────────────────────────────────

den_cmd_update() {
  ui_section "Update"
  if ! git -C "$DEN_ROOT" pull --ff-only; then
    ui_err "update: git pull --ff-only failed; nothing run"
    exit 1
  fi
  ui_ok "repo updated"
  # A pull on a feature branch updates only that branch: say so, or a whole
  # den up runs old code and looks healthy (seen 2026-12-14 on an open PR branch).
  local branch base behind
  branch=$(git -C "$DEN_ROOT" symbolic-ref --short -q HEAD 2>/dev/null) || branch=""
  base=$(git -C "$DEN_ROOT" symbolic-ref --short -q refs/remotes/origin/HEAD 2>/dev/null) || base=""
  base=${base:-origin/main}
  if [ -n "$branch" ] && [ "$branch" != "${base#origin/}" ]; then
    behind=$(git -C "$DEN_ROOT" rev-list --count "HEAD..$base" 2>/dev/null) || behind=""
    if [ -n "$behind" ] && [ "$behind" -gt 0 ]; then
      ui_warn "on branch $branch, not ${base#origin/}: $base has $behind commit(s) this run will not use (fix: git -C $DEN_ROOT switch ${base#origin/}, then den update)"
    else
      ui_info "on branch $branch, not ${base#origin/}"
    fi
  fi
  den_cmd_up "$@"
}

# ── nightly ───────────────────────────────────────────────────────────

den_nightly_state_write() { # started seconds pulled failed_list rex vm
  local started=$1 seconds=$2 pulled=$3 failed_list=$4 rex=$5 vm=$6
  local tmp="$DEN_STATE_DIR/.last-nightly.json.$$" target="$DEN_STATE_DIR/last-nightly.json"
  local p="" first=1
  den_state_dir_init
  {
    printf '{"version":1,"started":"%s","seconds":%s,"pulled":"%s","failed_phases":[' \
      "$(den_json_escape "$started")" \
      "$seconds" \
      "$(den_json_escape "$pulled")"
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      if [ "$first" = 0 ]; then
        printf ','
      fi
      printf '"%s"' "$(den_json_escape "$p")"
      first=0
    done <<EOF
$failed_list
EOF
    printf '],"rex":"%s","vm":"%s"}\n' \
      "$(den_json_escape "$rex")" \
      "$(den_json_escape "$vm")"
  } >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$target"
}

# den_nightly_parse_verdict <rex_rc> <rex_out>: parse the first-line verdict
# from vm/rex-idle-restart.sh with exact-token matching. Unparsable, empty, or
# non-zero exit is treated as busy (no restart, no reboot).
den_nightly_parse_verdict() { # rex_rc rex_out
  local rex_rc=$1 rex_out=$2
  local tok1="" tok2="" tok3="" extra=""
  DEN_VERDICT_LINE=$(printf '%s\n' "$rex_out" | sed -n '1p')
  DEN_VERDICT_SUMMARY=$(printf '%s\n' "$rex_out" | sed -n '2p')
  DEN_VERDICT_IDLE="busy"
  DEN_VERDICT_REX_PENDING="0"
  DEN_VERDICT_VM_REBOOT="0"
  DEN_VERDICT_VALID=0
  DEN_VERDICT_REX_STATUS=""
  DEN_VERDICT_STEP_FAIL=""

  if [ "$rex_rc" -eq 0 ] && [ -n "$DEN_VERDICT_LINE" ]; then
    IFS=' ' read -r tok1 tok2 tok3 extra <<EOF
$DEN_VERDICT_LINE
EOF
    if [ -z "$extra" ]; then
      case $tok1 in
        DEN_IDLE=idle) DEN_VERDICT_IDLE=idle ;;
        DEN_IDLE=busy) DEN_VERDICT_IDLE=busy ;;
        *) DEN_VERDICT_IDLE="" ;;
      esac
      case $tok2 in
        DEN_REX_PENDING=0) DEN_VERDICT_REX_PENDING=0 ;;
        DEN_REX_PENDING=1) DEN_VERDICT_REX_PENDING=1 ;;
        *) DEN_VERDICT_REX_PENDING="" ;;
      esac
      case $tok3 in
        DEN_VM_REBOOT=0) DEN_VERDICT_VM_REBOOT=0 ;;
        DEN_VM_REBOOT=1) DEN_VERDICT_VM_REBOOT=1 ;;
        *) DEN_VERDICT_VM_REBOOT="" ;;
      esac
      if [ -n "$DEN_VERDICT_IDLE" ] && [ -n "$DEN_VERDICT_REX_PENDING" ] && [ -n "$DEN_VERDICT_VM_REBOOT" ]; then
        DEN_VERDICT_VALID=1
      fi
    fi
  fi

  if [ "$rex_rc" -ne 0 ]; then
    DEN_VERDICT_REX_STATUS="failed (exit $rex_rc)"
    DEN_VERDICT_STEP_FAIL="rex-idle-restart"
    DEN_VERDICT_IDLE="busy"
    DEN_VERDICT_VM_REBOOT="0"
  elif [ "$DEN_VERDICT_VALID" != 1 ]; then
    DEN_VERDICT_REX_STATUS="unparsable verdict (treated as busy)"
    DEN_VERDICT_IDLE="busy"
    DEN_VERDICT_VM_REBOOT="0"
  elif [ -n "$DEN_VERDICT_SUMMARY" ]; then
    DEN_VERDICT_REX_STATUS=$DEN_VERDICT_SUMMARY
  else
    DEN_VERDICT_REX_STATUS=$DEN_VERDICT_LINE
  fi
}

den_cmd_nightly() {
  if [ $# -gt 0 ]; then
    den_die "den nightly takes no arguments"
  fi
  den_config_load
  local host_os
  host_os=$(den_os)
  case $host_os in
    macos) ;;
    linux)
      if ! den_nightly_local_enabled; then
        den_die "den nightly does not run inside a Lima guest; the Mac drives it (set DEN_NIGHTLY_LOCAL=1 on a standalone Linux host)"
      fi
      ;;
    *)
      den_die "den nightly runs only on macOS or EC2 Linux"
      ;;
  esac
  den_state_dir_init

  local log="$DEN_STATE_DIR/nightly.log"
  if ! den_lock_acquire nightly; then
    printf '[%s] skipped: lock held by %s\n' "$(den_now)" "$DEN_LOCK_HOLDER" >>"$log"
    exit 0
  fi
  trap den_lock_release EXIT
  trap 'den_lock_release; trap - EXIT; exit 130' INT
  trap 'den_lock_release; trap - EXIT; exit 143' TERM
  trap 'den_lock_release; trap - EXIT; exit 129' HUP

  local started t0 t1 seconds pulled="" rex_status="skipped" vm_status="ok"
  local failed_list="" step_fail="" rc=0
  local branch="" base="" default_branch="" dirty=""
  local vm=${AGENT_VM:-} rex_out="" rex_rc=0 vm_rc=0
  local rex_script="${DEN_REX_IDLE_SCRIPT:-$DEN_ROOT/vm/rex-idle-restart.sh}"
  local notify_parts="" p="" msg="" esc_msg=""

  started=$(den_now)
  t0=$(date +%s)
  printf '\n[%s] === den nightly started ===\n' "$started" >>"$log"

  # (a) git pull --ff-only only on the default branch with a clean tree.
  if [ ! -d "$DEN_ROOT/.git" ] && [ ! -f "$DEN_ROOT/.git" ]; then
    pulled="skipped: not a git repo"
  else
    base=$(git -C "$DEN_ROOT" symbolic-ref --short -q refs/remotes/origin/HEAD 2>/dev/null) || base=""
    base=${base:-origin/main}
    default_branch=${base#origin/}
    branch=$(git -C "$DEN_ROOT" symbolic-ref --short -q HEAD 2>/dev/null) || branch=""
    if [ -z "$branch" ]; then
      pulled="skipped: detached HEAD"
    elif [ "$branch" != "$default_branch" ]; then
      pulled="skipped: on branch $branch, not $default_branch"
    else
      dirty=$(git -C "$DEN_ROOT" status --porcelain 2>/dev/null) || dirty="error"
      if [ -n "$dirty" ]; then
        pulled="skipped: dirty working tree"
      elif git -C "$DEN_ROOT" pull --ff-only >>"$log" 2>&1; then
        pulled="ok"
      else
        pulled="failed"
        step_fail="${step_fail:+$step_fail, }git pull"
      fi
    fi
  fi
  printf '[%s] pull: %s\n' "$(den_now)" "$pulled" >>"$log"

  # (b) DEN_BREW_UPGRADE=1 den up (non-tty, plain UI).
  rc=0
  DEN_BREW_UPGRADE=1 DEN_UI=plain DEN_STATE_DIR="$DEN_STATE_DIR" \
    DEN_PHASE_DIR="$DEN_PHASE_DIR" DEN_CONFIG="$DEN_CONFIG" \
    "$DEN_ROOT/bin/den" up </dev/null >>"$log" 2>&1 || rc=$?
  if [ -f "$DEN_STATE_DIR/last-run.json" ]; then
    failed_list=$(grep -o '"phase":"[^"]*","status":"failed"' "$DEN_STATE_DIR/last-run.json" 2>/dev/null |
      sed -e 's/^"phase":"//' -e 's/","status".*$//') || failed_list=""
  fi
  if [ "$rc" -ne 0 ] && [ -z "$failed_list" ]; then
    step_fail="${step_fail:+$step_fail, }den up (exit $rc)"
  fi
  printf '[%s] den up: exit=%s\n' "$(den_now)" "$rc" >>"$log"

  # (c) Rex idle check / restart, and VM or host reboot when idle.
  # When both rex restart and reboot are pending and idle, vm/rex-idle-restart.sh
  # returns early without restarting rex.service so reboot wins (a full reboot
  # starts rex.service fresh with the new binary, avoiding a double restart).
  if [ "$host_os" = macos ]; then
    if ! den_toggle_on DEN_VM || [ -z "$vm" ]; then
      rex_status="skipped: DEN_VM off"
    elif ! command -v limactl >/dev/null 2>&1; then
      rex_status="skipped: limactl missing"
    elif [ ! -r "$rex_script" ]; then
      rex_status="failed: missing vm/rex-idle-restart.sh"
      step_fail="${step_fail:+$step_fail, }rex-idle-restart"
    else
      rex_rc=0
      rex_out=$(den_vm_to 60 limactl shell "$vm" -- bash -c "${DEN_GUEST_ENV}bash -s" \
        <"$rex_script" 2>>"$log") || rex_rc=$?
      den_nightly_parse_verdict "$rex_rc" "$rex_out"
      rex_status=$DEN_VERDICT_REX_STATUS
      if [ -n "$DEN_VERDICT_STEP_FAIL" ]; then
        step_fail="${step_fail:+$step_fail, }$DEN_VERDICT_STEP_FAIL"
      fi
      printf '[%s] guest rex-idle-restart: verdict=%s summary=%s\n' "$(den_now)" "${DEN_VERDICT_LINE:-empty}" "$rex_status" >>"$log"
      if [ "$rex_rc" -eq 0 ] && [ "$DEN_VERDICT_VALID" = 1 ] && [ "$DEN_VERDICT_IDLE" = idle ] && [ "$DEN_VERDICT_VM_REBOOT" = 1 ]; then
        printf '[%s] VM reboot required and all panes idle; running den vm restart\n' "$(den_now)" >>"$log"
        vm_rc=0
        DEN_UI=plain DEN_STATE_DIR="$DEN_STATE_DIR" DEN_CONFIG="$DEN_CONFIG" \
          "$DEN_ROOT/bin/den" vm restart </dev/null >>"$log" 2>&1 || vm_rc=$?
        if [ "$vm_rc" -eq 0 ]; then
          vm_status="restarted"
        else
          vm_status="restart-failed"
          step_fail="${step_fail:+$step_fail, }vm restart"
        fi
      elif [ "$DEN_VERDICT_VALID" = 1 ] && [ "$DEN_VERDICT_VM_REBOOT" = 1 ]; then
        vm_status="reboot-pending"
      fi
    fi
  else
    if [ ! -r "$rex_script" ]; then
      rex_status="failed: missing vm/rex-idle-restart.sh"
      step_fail="${step_fail:+$step_fail, }rex-idle-restart"
    else
      rex_rc=0
      # shellcheck disable=SC2094  # the script and its stderr only append to the log.
      rex_out=$(DEN_NIGHTLY_LOG="$log" bash "$rex_script" 2>>"$log") || rex_rc=$?
      den_nightly_parse_verdict "$rex_rc" "$rex_out"
      rex_status=$DEN_VERDICT_REX_STATUS
      if [ -n "$DEN_VERDICT_STEP_FAIL" ]; then
        step_fail="${step_fail:+$step_fail, }$DEN_VERDICT_STEP_FAIL"
      fi
      printf '[%s] local rex-idle-restart: verdict=%s summary=%s\n' "$(den_now)" "${DEN_VERDICT_LINE:-empty}" "$rex_status" >>"$log"
      if [ "$rex_rc" -eq 0 ] && [ "$DEN_VERDICT_VALID" = 1 ] && [ "$DEN_VERDICT_IDLE" = idle ] && [ "$DEN_VERDICT_VM_REBOOT" = 1 ]; then
        if sudo -n true >/dev/null 2>&1; then
          printf '[%s] reboot required and all panes idle; running sudo -n systemctl reboot\n' "$(den_now)" >>"$log"
          vm_rc=0
          # shellcheck disable=SC2024  # the log is the user's file; only systemctl needs root.
          sudo -n systemctl reboot </dev/null >>"$log" 2>&1 || vm_rc=$?
          if [ "$vm_rc" -eq 0 ]; then
            vm_status="restarted"
          else
            vm_status="restart-failed"
            step_fail="${step_fail:+$step_fail, }systemctl reboot"
          fi
        else
          printf '[%s] reboot pending (no passwordless sudo)\n' "$(den_now)" >>"$log"
          vm_status="reboot-pending"
        fi
      elif [ "$DEN_VERDICT_VALID" = 1 ] && [ "$DEN_VERDICT_VM_REBOOT" = 1 ]; then
        vm_status="reboot-pending"
      fi
    fi
  fi

  # (d) Write last-nightly.json.
  t1=$(date +%s)
  seconds=$((t1 - t0))
  if [ "$seconds" -lt 0 ]; then
    seconds=0
  fi
  den_nightly_state_write "$started" "$seconds" "$pulled" "$failed_list" "$rex_status" "$vm_status"
  printf '[%s] === den nightly finished in %ss ===\n' "$(den_now)" "$seconds" >>"$log"

  # (e) Notify on any failed phase or step (no secrets). No osascript on Linux:
  # failures are logged and surfaced by the `den` dashboard.
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    notify_parts="${notify_parts:+$notify_parts, }$p"
  done <<EOF
$failed_list
EOF
  if [ -n "$step_fail" ]; then
    notify_parts="${notify_parts:+$notify_parts; }$step_fail"
  fi
  if [ -n "$notify_parts" ]; then
    msg="Failed: $notify_parts. See ~/.local/state/den/nightly.log"
    if [ "$host_os" = macos ] && command -v osascript >/dev/null 2>&1; then
      esc_msg=$(printf '%s' "$msg" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
      osascript -e "display notification \"$esc_msg\" with title \"den nightly\"" >/dev/null 2>&1 || true
      printf '[%s] notified: %s\n' "$(den_now)" "$msg" >>"$log"
    else
      printf '[%s] nightly failed: %s\n' "$(den_now)" "$msg" >>"$log"
    fi
    exit 1
  fi
  exit 0
}

# ── dashboard ─────────────────────────────────────────────────────────

den_dashboard_nightly() {
  local file="$DEN_STATE_DIR/last-nightly.json"
  local started="" rex="" vm="" pulled="" failed_arr="" fail_n=0 pending="" status_text="ok"
  [ -f "$file" ] || return 0
  started=$(sed -n 's/.*"started":"\([^"]*\)".*/\1/p' "$file" | head -n 1)
  pulled=$(sed -n 's/.*"pulled":"\([^"]*\)".*/\1/p' "$file" | head -n 1)
  rex=$(sed -n 's/.*"rex":"\([^"]*\)".*/\1/p' "$file" | head -n 1)
  vm=$(sed -n 's/.*"vm":"\([^"]*\)".*/\1/p' "$file" | head -n 1)
  failed_arr=$(sed -n 's/.*"failed_phases":\[\([^]]*\)\].*/\1/p' "$file" | head -n 1)
  if [ -n "$failed_arr" ]; then
    fail_n=$(printf '%s\n' "$failed_arr" | grep -o '"[^"]*"' | wc -l | tr -d ' ') || fail_n=0
  fi
  if [ "$pulled" = failed ]; then
    fail_n=$((fail_n + 1))
  fi
  case $rex in
    failed*) fail_n=$((fail_n + 1)) ;;
    busy:*) pending="${pending:+$pending; }rex $rex" ;;
  esac
  case $vm in
    restart-failed) fail_n=$((fail_n + 1)) ;;
    reboot-pending) pending="${pending:+$pending; }vm reboot pending" ;;
  esac
  if [ "$fail_n" -gt 0 ]; then
    status_text="$fail_n failed"
  fi
  if [ -n "$pending" ]; then
    status_text="$status_text ($pending)"
  elif [ -n "$rex" ] && [ "$rex" != "none pending" ]; then
    status_text="$status_text (rex: $rex)"
  else
    status_text="$status_text (nothing pending)"
  fi
  if [ "$fail_n" -gt 0 ]; then
    ui_warn "nightly: ${started:-unknown} — $status_text"
  else
    ui_info "nightly: ${started:-unknown} — $status_text"
  fi
}

# den_dashboard_now: live state on the Mac: the VM, the browse relay, and the
# tunnel from the VM back to the relay. Read-only; each check has a timeout.
den_dashboard_now() {
  local vm=${AGENT_VM:-agent} st code bin
  [ "$(den_os)" = macos ] || return 0
  ui_section "Now"
  if ! command -v limactl >/dev/null 2>&1; then
    ui_info "vm: Lima is not installed (den up --only=packages)"
    return 0
  fi
  st=$(den_vm_to 10 limactl list "$vm" --format '{{.Status}}' 2>/dev/null) || st=""
  case $st in
    Running)
      ui_ok "vm $vm: running"
      ui_info "Rex.app host: ssh://lima-$vm (once: Cmd-Shift-P > Add Remote Host..., then Switch Host)"
      ;;
    '') ui_warn "vm $vm: not created (den up --only=vm)" ;;
    *) ui_warn "vm $vm: ${st} (den vm up)" ;;
  esac
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 2 http://127.0.0.1:19988/ 2>/dev/null) || code=""
  if [ "$code" = 200 ]; then
    ui_ok "browse relay: up on 127.0.0.1:19988"
    # Pairing codes live in a file on the computer that runs `browse pair`,
    # and the relay reads only the Mac's file: a code made in the VM never works.
    bin="$HOME/.local/bin/browse"
    [ -x "$bin" ] || bin=$(command -v browse 2>/dev/null) || bin=""
    if [ -n "$bin" ] && den_vm_to 5 "$bin" pair --list 2>/dev/null </dev/null | grep -q '^No paired browsers'; then
      ui_warn "browse: no browser paired (run browse pair on the Mac, never in the VM: the relay reads only the Mac's codes)"
    fi
  else
    ui_warn "browse relay: down (vm-up restarts it within a minute; den vm logs)"
  fi
  if [ "$st" = Running ]; then
    code=$(den_vm_to 10 limactl shell "$vm" -- curl -s -o /dev/null -w '%{http_code}' -m 3 http://127.0.0.1:19988/ </dev/null 2>/dev/null) || code=""
    if [ "$code" = 200 ]; then
      ui_ok "tunnel: the VM reaches the relay"
    else
      ui_warn "tunnel: the VM cannot reach the relay (vm-up retries every 30 s; den vm logs)"
    fi
  fi
}

den_cmd_dashboard() {
  local file="$DEN_STATE_DIR/last-run.json" line phase status seconds
  local started host os done_n=0 skip_n=0 fail_n=0 dry_n=0
  ui_banner
  den_config_load
  den_dashboard_now
  den_dashboard_nightly
  if [ ! -f "$file" ]; then
    ui_info "no run recorded yet"
    ui_info "start: den up    phases: den phases    health: den doctor"
    exit 0
  fi
  started=$(sed -n 's/.*"started":"\([^"]*\)".*/\1/p' "$file" | head -n 1)
  host=$(sed -n 's/.*"host":"\([^"]*\)".*/\1/p' "$file" | head -n 1)
  os=$(sed -n 's/.*"os":"\([^"]*\)".*/\1/p' "$file" | head -n 1)
  ui_section "Last run"
  ui_info "${started:-unknown} on ${host:-unknown} (${os:-unknown})"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    phase=$(printf '%s\n' "$line" | sed -n 's/^{"phase":"\([^"]*\)".*/\1/p')
    status=$(printf '%s\n' "$line" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p')
    seconds=$(printf '%s\n' "$line" | sed -n 's/.*"seconds":\([0-9]*\).*/\1/p')
    case $status in
      done) done_n=$((done_n + 1)) ;;
      skipped) skip_n=$((skip_n + 1)) ;;
      failed) fail_n=$((fail_n + 1)) ;;
      dry-run) dry_n=$((dry_n + 1)) ;;
    esac
    ui_info "$(printf '%-20s %-8s %ss' "${phase:-?}" "${status:-?}" "${seconds:-0}")"
  done <<EOF
$(grep -o '{"phase":"[^"]*","status":"[^"]*","seconds":[0-9]*' "$file" 2>/dev/null || true)
EOF
  ui_section "Summary"
  if [ "$dry_n" -gt 0 ]; then
    ui_info "$done_n done, $skip_n skipped, $fail_n failed, $dry_n dry-run"
  else
    ui_info "$done_n done, $skip_n skipped, $fail_n failed"
  fi
  if [ "$skip_n" -gt 0 ] || [ "$fail_n" -gt 0 ]; then
    ui_info "rerun those: den fix"
  fi
  ui_info "phases: den phases    health: den doctor    help: den help"
  ui_info "$(ui_quip)"
  exit 0
}
