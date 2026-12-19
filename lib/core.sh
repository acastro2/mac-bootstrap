# shellcheck shell=bash
# lib/core.sh — config, phase registry, needs, preflight, runner, state.
# Bash 3.2. Contract: docs/den/CONTRACT.md.

DEN_STATE_DIR=${DEN_STATE_DIR:-$HOME/.local/state/den}
DEN_PHASE_DIR=${DEN_PHASE_DIR:-${DEN_ROOT:-}/lib/phases}
DEN_CONFIG=${DEN_CONFIG:-${DEN_ROOT:-}/config.env}
DEN_RUNTIME=${DEN_RUNTIME:-}

DEN_PHASE_NAMES=()
DEN_PHASE_TITLES=()
DEN_PHASE_ABOUTS=()
DEN_PHASE_OSES=()
DEN_PHASE_TOGGLES=()
DEN_PHASE_NEEDS=()
DEN_PHASE_LANES=()
DEN_PHASE_AFTERS=()
DEN_PHASE_COUNT=0

DEN_RESULT_PHASE=()
DEN_RESULT_STATUS=()
DEN_RESULT_SECONDS=()
DEN_RESULT_REASON=()
DEN_RESULT_FIX=()
DEN_RESULT_COUNT=0

DEN_ONLY=""
DEN_SKIP=""
DEN_DRY_RUN=0
# Set by `den fix` when it runs nothing: keep the last run's rows (filtered).
DEN_STATE_MERGE=0
DEN_RUN_STARTED=""
DEN_RUN_SECONDS=0
DEN_RUN_ARGS=""

DEN_NEED_REASON=""
DEN_NEED_FIX=""

# Probe caches. An inherited value is kept (tests preset DEN_PROBE_NET=ok).
DEN_PROBE_NET="${DEN_PROBE_NET:-}"
DEN_PROBE_BREW="${DEN_PROBE_BREW:-}"
DEN_PROBE_SUDO=""
DEN_PROBE_GH=""

DEN_SUDO_KEEPALIVE_PID=""
DEN_LANE_PID=""
DEN_LANE_RESULTS_FILE=""
DEN_LOCK_DIR=""
DEN_LOCK_HOLDER=""
export DEN_LOCK_HOLDER

den_die() {
  ui_err "$*"
  exit 2
}

den_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

den_hostname() {
  hostname 2>/dev/null || uname -n
}

den_os() {
  case $(uname -s) in
    Darwin) printf macos ;;
    Linux) printf linux ;;
    *) printf other ;;
  esac
}

# den_is_ec2: true on an Amazon EC2 Linux host (DEN_DMI_SYS_VENDOR overrides
# the DMI path for tests).
den_is_ec2() {
  local dmi=${DEN_DMI_SYS_VENDOR:-/sys/class/dmi/id/sys_vendor} vendor=""
  [ "$(den_os)" = linux ] || return 1
  [ -r "$dmi" ] || return 1
  IFS= read -r vendor <"$dmi" || vendor=""
  [ "$vendor" = "Amazon EC2" ]
}

# den_nightly_local_enabled: true when a Linux host runs `den nightly` locally
# (Amazon EC2, or explicit DEN_NIGHTLY_LOCAL=1 override).
den_nightly_local_enabled() {
  [ "$(den_os)" = linux ] || return 1
  if [ "${DEN_NIGHTLY_LOCAL:-0}" = 1 ]; then
    return 0
  fi
  den_is_ec2
}

den_is_tty() {
  if [ -t 0 ] && [ -t 1 ]; then
    return 0
  fi
  return 1
}

den_profiles_valid() {
  local dir="${DEN_ROOT:-}/profiles" f name out=""
  for f in "$dir"/*.env; do
    if [ -r "$f" ]; then
      name=${f##*/}
      name=${name%.env}
      case $out in
        '') out=$name ;;
        *) out="$out, $name" ;;
      esac
    fi
  done
  printf '%s' "${out:-none}"
}

den_config_load() {
  local profile_env="" chosen_profile=""
  if [ -z "${DEN_PROFILE:-}" ] && [ -r "$HOME/.config/den/profile" ]; then
    DEN_PROFILE=$(sed -n '1p' "$HOME/.config/den/profile" 2>/dev/null | tr -d ' \t\r') || DEN_PROFILE=""
  fi
  if [ -z "${DEN_PROFILE:-}" ]; then
    DEN_PROFILE=personal
  fi
  case $DEN_PROFILE in
    ''|*[!a-z0-9-]*|[!a-z0-9]*)
      den_die "invalid DEN_PROFILE: $DEN_PROFILE (want [a-z0-9][a-z0-9-]*; valid profiles: $(den_profiles_valid))"
      ;;
  esac
  profile_env="${DEN_ROOT:-}/profiles/$DEN_PROFILE.env"
  if [ ! -r "$profile_env" ]; then
    den_die "unknown DEN_PROFILE: $DEN_PROFILE (valid profiles: $(den_profiles_valid))"
  fi
  chosen_profile=$DEN_PROFILE
  export DEN_PROFILE
  if [ -r "$DEN_CONFIG" ]; then
    # shellcheck disable=SC1090
    . "$DEN_CONFIG"
  fi
  # shellcheck disable=SC1090
  . "$profile_env"
  if [ -r "$HOME/.config/den/local.env" ]; then
    # shellcheck source=/dev/null
    . "$HOME/.config/den/local.env"
  fi
  if [ "${DEN_PROFILE:-}" != "$chosen_profile" ]; then
    den_die "DEN_PROFILE must be set in the environment or ~/.config/den/profile, not ~/.config/den/local.env"
  fi
  if [ -z "${OP_VAULT:-}" ]; then
    OP_VAULT=Private
  fi
}

den_phase() {
  local name=${1:-} title="" about="" os=any toggle="" needs="" lane="" after=""
  if [ -z "$name" ]; then
    den_die "den_phase: a name is required"
  fi
  if [ $# -gt 0 ]; then
    shift
  fi
  while [ $# -gt 0 ]; do
    case $1 in
      --title) title=${2:-}; shift 2 || den_die "den_phase $name: --title needs a value" ;;
      --about) about=${2:-}; shift 2 || den_die "den_phase $name: --about needs a value" ;;
      --os) os=${2:-}; shift 2 || den_die "den_phase $name: --os needs a value" ;;
      --toggle) toggle=${2:-}; shift 2 || den_die "den_phase $name: --toggle needs a value" ;;
      --needs) needs=${2:-}; shift 2 || den_die "den_phase $name: --needs needs a value" ;;
      --lane) lane=${2:-}; shift 2 || den_die "den_phase $name: --lane needs a value" ;;
      --after) after=${2:-}; shift 2 || den_die "den_phase $name: --after needs a value" ;;
      *) den_die "den_phase $name: unknown option $1" ;;
    esac
  done
  case $os in
    any|macos|linux) ;;
    *) den_die "den_phase $name: --os must be any, macos or linux" ;;
  esac
  if [ -z "$title" ]; then
    title=$name
  fi
  DEN_PHASE_NAMES[DEN_PHASE_COUNT]=$name
  DEN_PHASE_TITLES[DEN_PHASE_COUNT]=$title
  DEN_PHASE_ABOUTS[DEN_PHASE_COUNT]=$about
  DEN_PHASE_OSES[DEN_PHASE_COUNT]=$os
  DEN_PHASE_TOGGLES[DEN_PHASE_COUNT]=$toggle
  DEN_PHASE_NEEDS[DEN_PHASE_COUNT]=$needs
  DEN_PHASE_LANES[DEN_PHASE_COUNT]=$lane
  DEN_PHASE_AFTERS[DEN_PHASE_COUNT]=$after
  DEN_PHASE_COUNT=$((DEN_PHASE_COUNT + 1))
}

den_phase_fn() {
  printf 'phase_%s' "${1//-/_}"
}

den_phase_index() {
  local want=${1:-} i
  for ((i = 0; i < DEN_PHASE_COUNT; i++)); do
    if [ "${DEN_PHASE_NAMES[$i]}" = "$want" ]; then
      printf '%s' "$i"
      return 0
    fi
  done
  return 1
}

den_phase_names_join() {
  local i out=""
  for ((i = 0; i < DEN_PHASE_COUNT; i++)); do
    if [ -z "$out" ]; then
      out=${DEN_PHASE_NAMES[$i]}
    else
      out="$out, ${DEN_PHASE_NAMES[$i]}"
    fi
  done
  if [ -z "$out" ]; then
    out="(none)"
  fi
  printf '%s' "$out"
}

den_phases_load() {
  local file
  if [ ! -d "$DEN_PHASE_DIR" ]; then
    return 0
  fi
  for file in "$DEN_PHASE_DIR"/*.sh; do
    if [ -e "$file" ]; then
      # shellcheck disable=SC1090
      . "$file"
    fi
  done
}

den_toggle_on() {
  local var=${1:-} value=""
  if [ -z "$var" ]; then
    return 0
  fi
  case $var in
    *[!A-Za-z0-9_]*) return 0 ;;
  esac
  eval "value=\${$var:-}"
  case $value in
    0|false|False|FALSE|no|No|NO) return 1 ;;
  esac
  return 0
}

# den_phase_available: the toggle is on and the OS matches. --only/--skip are
# not part of it: a --only run still keeps the other phases' last rows.
den_phase_available() {
  local i=${1:-} os
  if ! den_toggle_on "${DEN_PHASE_TOGGLES[$i]}"; then
    return 1
  fi
  os=${DEN_PHASE_OSES[$i]}
  case $os in
    any) ;;
    macos|linux)
      if [ "$os" != "$(den_os)" ]; then
        return 1
      fi
      ;;
    *) return 1 ;;
  esac
  return 0
}

den_phase_selected() {
  local i=${1:-} name
  name=${DEN_PHASE_NAMES[$i]}
  if [ -n "$DEN_ONLY" ]; then
    case ",$DEN_ONLY," in
      *",$name,"*) ;;
      *) return 1 ;;
    esac
  fi
  if [ -n "$DEN_SKIP" ]; then
    case ",$DEN_SKIP," in
      *",$name,"*) return 1 ;;
    esac
  fi
  den_phase_available "$i"
}

den_validate_list() {
  local kind=${1:-} list=${2:-} old_ifs=$IFS name
  if [ -z "$list" ]; then
    return 0
  fi
  IFS=,
  for name in $list; do
    if [ -n "$name" ] && ! den_phase_index "$name" >/dev/null; then
      IFS=$old_ifs
      den_die "unknown phase in --$kind: $name (valid phases: $(den_phase_names_join))"
    fi
  done
  IFS=$old_ifs
}

den_validate_selection() {
  den_validate_list only "$DEN_ONLY"
  den_validate_list skip "$DEN_SKIP"
}

den_selected_needs() {
  local i need out=" "
  for ((i = 0; i < DEN_PHASE_COUNT; i++)); do
    if ! den_phase_selected "$i"; then
      continue
    fi
    for need in ${DEN_PHASE_NEEDS[$i]}; do
      case $out in
        *" $need "*) ;;
        *) out="$out$need " ;;
      esac
    done
  done
  printf '%s' "$out"
}

den_record() {
  local phase=$1 status=$2 seconds=$3 reason=${4:-} fix=${5:-} i=$DEN_RESULT_COUNT
  if [ -n "${DEN_LANE_RESULTS_FILE:-}" ]; then
    reason=$(printf '%s' "$reason" | tr '\t\n\r' '   ')
    fix=$(printf '%s' "$fix" | tr '\t\n\r' '   ')
    printf '%s\t%s\t%s\t%s\t%s\n' "$phase" "$status" "$seconds" "$reason" "$fix" >>"$DEN_LANE_RESULTS_FILE"
    return 0
  fi
  DEN_RESULT_PHASE[i]=$phase
  DEN_RESULT_STATUS[i]=$status
  DEN_RESULT_SECONDS[i]=$seconds
  DEN_RESULT_REASON[i]=$reason
  DEN_RESULT_FIX[i]=$fix
  DEN_RESULT_COUNT=$((i + 1))
}

den_run_exit_code() {
  local i
  for ((i = 0; i < DEN_RESULT_COUNT; i++)); do
    if [ "${DEN_RESULT_STATUS[$i]}" = failed ]; then
      printf '1'
      return 0
    fi
  done
  printf '0'
}

den_kill_tree() {
  local pid=${1:-} sig=${2:-TERM} child children=""
  [ -n "$pid" ] || return 0
  children=$(ps -eo pid=,ppid= 2>/dev/null | awk -v p="$pid" '$2 == p {print $1}') || children=""
  for child in $children; do
    den_kill_tree "$child" "$sig"
  done
  kill "-$sig" "$pid" 2>/dev/null || true
}

den_lane_stop() {
  if [ -n "${DEN_LANE_PID:-}" ]; then
    den_kill_tree "$DEN_LANE_PID" TERM
    wait "$DEN_LANE_PID" 2>/dev/null || true
    DEN_LANE_PID=""
  fi
}

den_lock_acquire() { # owner (e.g. "up" or "nightly")
  local owner=${1:-den} lockdir="$DEN_STATE_DIR/run.lock" holder_pid="" holder_owner=""
  DEN_LOCK_HOLDER=""
  den_state_dir_init
  # Re-entrant: `den nightly` invokes `den up` while holding the lock.
  if [ -n "${DEN_LOCK_HELD:-}" ] && [ -f "$lockdir/pid" ]; then
    holder_pid=$(cat "$lockdir/pid" 2>/dev/null) || holder_pid=""
    if [ "$holder_pid" = "$DEN_LOCK_HELD" ] && kill -0 "$holder_pid" 2>/dev/null; then
      return 0
    fi
  fi
  if mkdir "$lockdir" 2>/dev/null; then
    printf '%s\n' "$$" >"$lockdir/pid"
    printf '%s\n' "$owner" >"$lockdir/owner"
    DEN_LOCK_DIR=$lockdir
    DEN_LOCK_HELD=$$
    export DEN_LOCK_HELD
    return 0
  fi
  holder_pid=$(cat "$lockdir/pid" 2>/dev/null) || holder_pid=""
  if [ -z "$holder_pid" ]; then
    sleep 1
    holder_pid=$(cat "$lockdir/pid" 2>/dev/null) || holder_pid=""
  fi
  holder_owner=$(cat "$lockdir/owner" 2>/dev/null) || holder_owner=""
  case $holder_pid in
    ''|*[!0-9]*)
      rm -rf "$lockdir" 2>/dev/null || true
      ;;
    *)
      if kill -0 "$holder_pid" 2>/dev/null; then
        DEN_LOCK_HOLDER="${holder_owner:-den} (pid $holder_pid)"
        return 1
      fi
      rm -rf "$lockdir" 2>/dev/null || true
      ;;
  esac
  if mkdir "$lockdir" 2>/dev/null; then
    printf '%s\n' "$$" >"$lockdir/pid"
    printf '%s\n' "$owner" >"$lockdir/owner"
    DEN_LOCK_DIR=$lockdir
    DEN_LOCK_HELD=$$
    export DEN_LOCK_HELD
    return 0
  fi
  holder_pid=$(cat "$lockdir/pid" 2>/dev/null) || holder_pid="?"
  holder_owner=$(cat "$lockdir/owner" 2>/dev/null) || holder_owner="den"
  DEN_LOCK_HOLDER="$holder_owner (pid $holder_pid)"
  return 1
}

den_lock_release() {
  if [ -n "${DEN_LOCK_DIR:-}" ] && [ -d "$DEN_LOCK_DIR" ]; then
    if [ "$(cat "$DEN_LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ]; then
      rm -rf "$DEN_LOCK_DIR"
    fi
    DEN_LOCK_DIR=""
  fi
}

den_runtime_cleanup() {
  den_lane_stop
  den_sudo_keepalive_stop
  den_lock_release
  if [ -n "${DEN_RUNTIME:-}" ] && [ -d "$DEN_RUNTIME" ]; then
    rm -rf "$DEN_RUNTIME"
  fi
}

den_runtime_init() {
  DEN_RUNTIME=$(mktemp -d "${TMPDIR:-/tmp}/den.XXXXXX")
  export DEN_RUNTIME
  export DEN_PHASE_STATUS_FILE="$DEN_RUNTIME/phase-status"
  mkdir -p "$DEN_RUNTIME/needs" "$DEN_RUNTIME/secrets"
  # A trapped signal runs its handler and then the script carries on (bash 3.2
  # too), so a Ctrl-C must exit, or the run goes on with its runtime deleted.
  trap den_runtime_cleanup EXIT
  trap 'den_runtime_cleanup; trap - EXIT; exit 130' INT
  trap 'den_runtime_cleanup; trap - EXIT; exit 143' TERM
  trap 'den_runtime_cleanup; trap - EXIT; exit 129' HUP
}

den_sudo_keepalive_stop() {
  if [ -n "${DEN_SUDO_KEEPALIVE_PID:-}" ]; then
    kill "$DEN_SUDO_KEEPALIVE_PID" 2>/dev/null || true
    DEN_SUDO_KEEPALIVE_PID=""
  fi
}

den_sudo_keepalive_start() {
  if [ -n "${DEN_SUDO_KEEPALIVE_PID:-}" ]; then
    return 0
  fi
  (
    while :; do
      sleep 50
      sudo -n -v >/dev/null 2>&1 || exit 0
    done
  ) &
  DEN_SUDO_KEEPALIVE_PID=$!
}

den_free_gib() {
  local kb
  kb=$(df -Pk / 2>/dev/null | awk 'NR==2 {print $4}')
  case ${kb:-} in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s' "$((kb / 1048576))"
}

den_rex_app_found() {
  local path
  for path in "$HOME/Applications"/Rex*.app /Applications/Rex*.app; do
    if [ -d "$path" ]; then
      return 0
    fi
  done
  return 1
}

den_probe_net() {
  if [ -z "$DEN_PROBE_NET" ]; then
    if curl -fsS -m 5 https://github.com >/dev/null 2>&1; then
      DEN_PROBE_NET=ok
    else
      DEN_PROBE_NET=no
    fi
  fi
  if [ "$DEN_PROBE_NET" = ok ]; then
    return 0
  fi
  return 1
}

den_probe_brew() {
  if [ -z "$DEN_PROBE_BREW" ]; then
    if command -v brew >/dev/null 2>&1; then
      DEN_PROBE_BREW=ok
    else
      DEN_PROBE_BREW=missing
    fi
  fi
  if [ "$DEN_PROBE_BREW" = ok ]; then
    return 0
  fi
  return 1
}

den_probe_sudo() {
  if [ -z "$DEN_PROBE_SUDO" ]; then
    if sudo -n true >/dev/null 2>&1; then
      DEN_PROBE_SUDO=ok
    else
      DEN_PROBE_SUDO=no
    fi
  fi
  if [ "$DEN_PROBE_SUDO" = ok ]; then
    return 0
  fi
  return 1
}

# den_user_is_admin: whether sudo can work at all for this user. On a managed
# Mac a standard user is refused outright ("may not run sudo"), so asking for
# a password, or telling them to run sudo -v, can never help. Elsewhere (the
# VM's sudoers entry is not a group) assume yes.
den_user_is_admin() {
  case ${DEN_IS_ADMIN:-} in # tests: 1 or 0 pins the answer
    1) return 0 ;;
    0) return 1 ;;
  esac
  if [ "$(id -u)" = 0 ]; then
    return 0
  fi
  if [ "$(den_os)" = macos ]; then
    dseditgroup -o checkmember -m "$(id -un)" admin >/dev/null 2>&1
    return $?
  fi
  return 0
}

den_probe_gh() {
  if [ -z "$DEN_PROBE_GH" ]; then
    if ! command -v gh >/dev/null 2>&1; then
      DEN_PROBE_GH=missing
    # --active: plain `gh auth status` fails when ANY stored account has a
    # stale token (GitHub revokes old ones after repeated logins), which read
    # as "not signed in" and started a login nobody needed.
    elif den_with_timeout 15 gh auth status --active --hostname github.com >/dev/null 2>&1; then
      DEN_PROBE_GH=ok
    else
      DEN_PROBE_GH=signed-out
    fi
  fi
  if [ "$DEN_PROBE_GH" = ok ]; then
    return 0
  fi
  return 1
}

den_need_probe() {
  DEN_NEED_REASON=""
  DEN_NEED_FIX=""
  case ${1:-} in
    sudo)
      if den_probe_sudo; then
        return 0
      fi
      if ! den_user_is_admin; then
        DEN_NEED_REASON="$(id -un) is not an admin on this Mac"
        DEN_NEED_FIX="get admin rights (e.g. Admin By Request), then den fix"
        return 1
      fi
      DEN_NEED_REASON="sudo needs a password"
      DEN_NEED_FIX="sudo -v"
      return 1
      ;;
    net)
      if den_probe_net; then
        return 0
      fi
      DEN_NEED_REASON="no network access to github.com"
      DEN_NEED_FIX="check the network, then run den fix"
      return 1
      ;;
    brew)
      if den_probe_brew; then
        return 0
      fi
      DEN_NEED_REASON="Homebrew is not installed"
      DEN_NEED_FIX="/bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
      return 1
      ;;
    gh)
      if ! command -v gh >/dev/null 2>&1; then
        DEN_NEED_REASON="gh is not installed"
        DEN_NEED_FIX="brew install gh"
        return 1
      fi
      if den_probe_gh; then
        return 0
      fi
      DEN_NEED_REASON="gh is not signed in"
      DEN_NEED_FIX="gh auth login --web"
      return 1
      ;;
    op)
      # `op account list` answers without a prompt; `op whoami` says "not
      # signed in" under the app integration even when reads work.
      if command -v op >/dev/null 2>&1 &&
        [ -n "$(den_with_timeout 15 op account list --format json 2>/dev/null | jq -r '.[0].url // empty' 2>/dev/null)" ]; then
        return 0
      fi
      DEN_NEED_REASON="1Password CLI has no account"
      DEN_NEED_FIX="turn on Settings > Developer > Integrate with 1Password CLI, or op account add"
      return 1
      ;;
    secrets)
      case ${DEN_SECRETS_STATUS:-missing} in
        ok) return 0 ;;
        invalid)
          DEN_NEED_REASON="the secrets bundle is invalid (want version 1 and env of strings)"
          DEN_NEED_FIX="fix ~/den.json, then run den fix"
          return 1
          ;;
        *)
          DEN_NEED_REASON="no secrets bundle found"
          DEN_NEED_FIX="drop den.json at ~/den.json, or approve the 1Password prompt"
          return 1
          ;;
      esac
      ;;
    tty)
      if den_is_tty; then
        return 0
      fi
      DEN_NEED_REASON="stdin and stdout are not a terminal"
      DEN_NEED_FIX="run den from a terminal"
      return 1
      ;;
    macos)
      if [ "$(den_os)" = macos ]; then
        return 0
      fi
      DEN_NEED_REASON="this is not macOS"
      DEN_NEED_FIX="run den on a Mac"
      return 1
      ;;
    linux)
      if [ "$(den_os)" = linux ]; then
        return 0
      fi
      DEN_NEED_REASON="this is not Linux"
      DEN_NEED_FIX="run den on Linux"
      return 1
      ;;
    disk:*)
      den_need_disk "${1#disk:}"
      return $?
      ;;
    vm)
      den_need_vm
      return $?
      ;;
    rex-app)
      if den_rex_app_found; then
        return 0
      fi
      DEN_NEED_REASON="the Rex app is not in ~/Applications or /Applications"
      DEN_NEED_FIX="install the Rex app, then run den fix"
      return 1
      ;;
    *)
      DEN_NEED_REASON="unknown need: ${1:-}"
      DEN_NEED_FIX=""
      return 1
      ;;
  esac
}

den_need_disk() {
  local want=${1:-} avail
  case $want in
    ''|*[!0-9]*)
      DEN_NEED_REASON="bad disk need: disk:$want"
      DEN_NEED_FIX=""
      return 1
      ;;
  esac
  avail=$(den_free_gib) || avail=""
  if [ -n "$avail" ] && [ "$avail" -ge "$want" ]; then
    return 0
  fi
  DEN_NEED_REASON="only ${avail:-0} GiB free, $want GiB needed"
  DEN_NEED_FIX="free up disk space"
  return 1
}

den_need_vm() {
  local out=""
  if ! command -v limactl >/dev/null 2>&1; then
    DEN_NEED_REASON="limactl is not installed"
    DEN_NEED_FIX="brew install lima"
    return 1
  fi
  if [ -z "${AGENT_VM:-}" ]; then
    DEN_NEED_REASON="AGENT_VM is empty in config.env"
    DEN_NEED_FIX="set AGENT_VM in config.env"
    return 1
  fi
  out=$(den_with_timeout 15 limactl list 2>/dev/null) || out=""
  if printf '%s\n' "$out" | awk -v n="$AGENT_VM" '$1 == n && /Running/ { found = 1 } END { exit !found }'; then
    return 0
  fi
  DEN_NEED_REASON="VM $AGENT_VM is not running"
  DEN_NEED_FIX="den vm up"
  return 1
}

den_need() {
  local need=${1:-} key dir
  DEN_NEED_REASON=""
  DEN_NEED_FIX=""
  if [ -z "${DEN_RUNTIME:-}" ]; then
    den_need_probe "$need"
    return $?
  fi
  key=${need//:/_}
  key=${key//\//_}
  dir="$DEN_RUNTIME/needs"
  if [ -f "$dir/$key.ok" ]; then
    return 0
  fi
  # gh and brew can be installed by an earlier phase of this same run (a fresh
  # VM gets gh from the packages phase), so a "no" for them is probed again.
  case $need in
    gh | brew)
      rm -f "$dir/$key.no"
      [ "$DEN_PROBE_GH" = missing ] && DEN_PROBE_GH=""
      [ "$DEN_PROBE_BREW" = missing ] && DEN_PROBE_BREW=""
      ;;
  esac
  if [ -f "$dir/$key.no" ]; then
    DEN_NEED_REASON=$(cat "$dir/$key.reason" 2>/dev/null) || DEN_NEED_REASON=""
    DEN_NEED_FIX=$(cat "$dir/$key.fix" 2>/dev/null) || DEN_NEED_FIX=""
    return 1
  fi
  if den_need_probe "$need"; then
    : >"$dir/$key.ok"
    return 0
  fi
  printf '%s' "${DEN_NEED_REASON:-not available}" >"$dir/$key.reason"
  printf '%s' "${DEN_NEED_FIX:-}" >"$dir/$key.fix"
  : >"$dir/$key.no"
  return 1
}

den_preflight_line() {
  local line
  line="os=$(den_os)"
  if den_is_tty; then
    line="$line tty=yes"
  else
    line="$line tty=no"
  fi
  if [ -n "${DEN_PROBE_NET:-}" ]; then
    line="$line net=$DEN_PROBE_NET"
  fi
  if [ -n "${DEN_PROBE_BREW:-}" ]; then
    line="$line brew=$DEN_PROBE_BREW"
  fi
  if [ -n "${DEN_PROBE_SUDO:-}" ]; then
    line="$line sudo=$DEN_PROBE_SUDO"
  fi
  if [ -n "${DEN_PROBE_GH:-}" ]; then
    line="$line gh=$DEN_PROBE_GH"
  fi
  if [ -n "${DEN_SECRETS_STATUS:-}" ] && [ "$DEN_SECRETS_STATUS" != missing ]; then
    line="$line secrets=$DEN_SECRETS_STATUS"
  fi
  printf '%s' "$line"
}

den_preflight() {
  local needs i need has_sudo=0 has_secrets=0 has_gh=0
  needs=$(den_selected_needs)
  case " $needs " in *" sudo "*) has_sudo=1 ;; esac
  case " $needs " in *" secrets "*) has_secrets=1 ;; esac
  case " $needs " in *" gh "*) has_gh=1 ;; esac
  case " $needs " in *" net "*) den_probe_net >/dev/null 2>&1 || true ;; esac
  case " $needs " in *" brew "*) den_probe_brew >/dev/null 2>&1 || true ;; esac
  if [ "$has_sudo" = 1 ]; then
    if den_is_tty && den_user_is_admin; then
      ui_info "sudo: asking once, then keeping it alive for the run"
      sudo -v || true
      den_sudo_keepalive_start
    fi
    den_probe_sudo >/dev/null 2>&1 || true
  fi
  if [ "$has_secrets" = 1 ]; then
    den_secrets_load
  fi
  if [ "$has_gh" = 1 ] && den_is_tty && ! den_probe_gh; then
    ui_warn "gh: not signed in, starting gh auth login"
    gh auth login --web --git-protocol https || true
    DEN_PROBE_GH=""
    den_probe_gh >/dev/null 2>&1 || true
  fi
  # Hooks: a lib adds its own up-front human step as den_preflight_hook_<x>,
  # called with the selected needs. It must not prompt without a TTY.
  local hook
  for hook in $(declare -F | awk '{print $3}' | grep '^den_preflight_hook_' | sort); do
    "$hook" "$needs" || true
  done
  ui_section "Preflight"
  ui_info "$(den_preflight_line)"
  for ((i = 0; i < DEN_PHASE_COUNT; i++)); do
    if ! den_phase_selected "$i"; then
      continue
    fi
    for need in ${DEN_PHASE_NEEDS[$i]}; do
      if ! den_need "$need"; then
        ui_skip "${DEN_PHASE_NAMES[$i]} will skip: $DEN_NEED_REASON"
        break
      fi
    done
  done
}

den_run_one() {
  local i=${1:-} name title about needs need fn status reason fix rc start end secs
  name=${DEN_PHASE_NAMES[$i]}
  title=${DEN_PHASE_TITLES[$i]}
  about=${DEN_PHASE_ABOUTS[$i]}
  needs=${DEN_PHASE_NEEDS[$i]}

  for need in $needs; do
    if ! den_need "$need"; then
      ui_section "$title"
      ui_skip "$title: needs $need ($DEN_NEED_REASON)"
      if [ -n "$DEN_NEED_FIX" ]; then
        ui_info "fix: $DEN_NEED_FIX"
      fi
      den_record "$name" skipped 0 "needs $need: $DEN_NEED_REASON" "$DEN_NEED_FIX"
      return 0
    fi
  done

  if [ "$DEN_DRY_RUN" = 1 ]; then
    ui_section "$title"
    ui_info "$about"
    ui_info "needs: ${needs:-none}"
    den_record "$name" dry-run 0 "" ""
    return 0
  fi

  fn=$(den_phase_fn "$name")
  if ! declare -F "$fn" >/dev/null 2>&1; then
    ui_section "$title"
    ui_err "$title: no $fn function in its phase file"
    den_record "$name" failed 0 "no $fn function" "add $fn to its phase file"
    return 0
  fi

  ui_section "$title"
  if [ "$DEN_UI" != plain ] && [ -n "$about" ]; then
    ui_info "$about"
  fi
  rm -f "$DEN_PHASE_STATUS_FILE"
  start=$(date +%s)
  rc=0
  ( set -euo pipefail; DEN_PHASE_NAME=$name; export DEN_PHASE_NAME; "$fn" ) || rc=$?
  end=$(date +%s)
  secs=$((end - start))
  if [ "$secs" -lt 0 ]; then
    secs=0
  fi

  if [ -f "$DEN_PHASE_STATUS_FILE" ]; then
    status=$(sed -n '1p' "$DEN_PHASE_STATUS_FILE")
    reason=$(sed -n '2p' "$DEN_PHASE_STATUS_FILE")
    fix=$(sed -n '3p' "$DEN_PHASE_STATUS_FILE")
    if [ -z "$status" ]; then
      status=failed
    fi
  elif [ "$rc" -eq 0 ]; then
    status="done"
    reason=""
    fix=""
  else
    status=failed
    reason="exited $rc"
    fix="den up --only=$name"
  fi

  den_record "$name" "$status" "$secs" "$reason" "$fix"
  case $status in
    done) ui_ok "$title" ;;
    skipped)
      ui_skip "$title: $reason"
      if [ -n "$fix" ]; then
        ui_info "fix: $fix"
      fi
      ;;
    *)
      ui_err "$title: $reason"
      if [ -n "$fix" ]; then
        ui_info "fix: $fix"
      fi
      ;;
  esac
  return 0
}

# ── Background lane (VM phases) ──────────────────────────────────────
# VM phase dependencies on foreground Mac phases (verified against lib/phases/):
# - vm (70): packages (limactl, jq), appdir (app locations), app-clis
#   (~/.local/bin/browse, ~/.local/bin/code), sudo-touchid (last phase that
#   calls brew — avoids Homebrew lock contention), ssh (~/.ssh/config, which
#   den_vm_ssh_include also rewrites), secrets (~/.config/zsh/.api-keys.zsh,
#   which vm_sync_keys copies into the VM). Before vm_rex_server looks for the
#   Rex CLI (installed by 52-rex), it calls `den_lane_wait_for rex`.
# - vm-mcp (72): packages (limactl, jq), vm (VM Running + Claude Code in guest).
# - vm-backup (74): packages (restic, jq); secrets loaded in preflight.
# - vm-harness (76): packages (limactl, mkcert), vm (VM Running), harness (56,
#   shares mkcert CA and ~/.config/harness/passkey.json).
# Earliest safe start point for the vm lane: after `secrets` (46). vm-harness
# declares `--after harness` and waits on the foreground marker before running.

den_lane_wait_for() {
  local phase=${1:-} marker="$DEN_RUNTIME/done/$1" fg_done="$DEN_RUNTIME/done/_fg_done"
  local waited=0 timeout=${DEN_LANE_WAIT_TIMEOUT:-1800}
  [ -n "$phase" ] || return 0
  [ -n "${DEN_LANE_RESULTS_FILE:-}" ] || return 0
  while [ ! -f "$marker" ] && [ ! -f "$fg_done" ]; do
    if [ "$waited" -ge "$timeout" ]; then
      ui_warn "lane wait timed out after ${timeout}s for phase $phase"
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
}

den_lane_worker() {
  local results=$1 idx after
  shift
  if [ "${DEN_UI:-}" = gum ]; then
    DEN_UI=ansi
    export DEN_UI
  fi
  DEN_PHASE_STATUS_FILE="$DEN_RUNTIME/phase-status-lane-vm"
  DEN_LANE_RESULTS_FILE="$results"
  export DEN_PHASE_STATUS_FILE DEN_LANE_RESULTS_FILE
  for idx in "$@"; do
    after=${DEN_PHASE_AFTERS[$idx]}
    if [ -n "$after" ]; then
      den_lane_wait_for "$after"
    fi
    den_run_one "$idx"
  done
}

den_lane_start() {
  local log=$1 results=$2
  shift 2
  ui_info "VM phases running in the background (log: $log)"
  ( den_lane_worker "$results" "$@" ) </dev/null >"$log" 2>&1 &
  DEN_LANE_PID=$!
}

den_lane_merge_results() {
  local results_file=$1
  shift
  local i idx n=$DEN_RESULT_COUNT
  local m_seen=() m_status=() m_secs=() m_reason=() m_fix=()
  for ((i = 0; i < n; i++)); do
    idx=$(den_phase_index "${DEN_RESULT_PHASE[$i]}") || continue
    m_seen[idx]=1
    m_status[idx]=${DEN_RESULT_STATUS[$i]}
    m_secs[idx]=${DEN_RESULT_SECONDS[$i]}
    m_reason[idx]=${DEN_RESULT_REASON[$i]}
    m_fix[idx]=${DEN_RESULT_FIX[$i]}
  done

  local tab=$'\t' line rest phase status secs reason fix
  if [ -f "$results_file" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      phase=${line%%"$tab"*}; rest=${line#*"$tab"}
      status=${rest%%"$tab"*}; rest=${rest#*"$tab"}
      secs=${rest%%"$tab"*}; rest=${rest#*"$tab"}
      reason=${rest%%"$tab"*}; fix=${rest#*"$tab"}
      idx=$(den_phase_index "$phase") || continue
      m_seen[idx]=1
      m_status[idx]=$status
      m_secs[idx]=${secs:-0}
      m_reason[idx]=$reason
      m_fix[idx]=$fix
    done <"$results_file"
  fi

  for idx in "$@"; do
    if [ -z "${m_seen[$idx]:-}" ]; then
      m_seen[idx]=1
      m_status[idx]=failed
      m_secs[idx]=0
      m_reason[idx]="background lane exited"
      m_fix[idx]="den up --only=${DEN_PHASE_NAMES[$idx]}"
    fi
  done

  DEN_RESULT_PHASE=()
  DEN_RESULT_STATUS=()
  DEN_RESULT_SECONDS=()
  DEN_RESULT_REASON=()
  DEN_RESULT_FIX=()
  DEN_RESULT_COUNT=0
  for ((i = 0; i < DEN_PHASE_COUNT; i++)); do
    if [ -n "${m_seen[$i]:-}" ]; then
      den_record "${DEN_PHASE_NAMES[$i]}" "${m_status[$i]}" "${m_secs[$i]}" "${m_reason[$i]}" "${m_fix[$i]}"
    fi
  done
}

den_run() {
  local i t0 t1
  local lane_indices=() lane_count=0 start_after="" lane_started=0
  local lane_log="" lane_results=""
  DEN_RUN_STARTED=$(den_now)
  t0=$(date +%s)

  if [ "$DEN_DRY_RUN" != 1 ] && den_toggle_on DEN_PARALLEL; then
    for ((i = 0; i < DEN_PHASE_COUNT; i++)); do
      if [ "${DEN_PHASE_LANES[$i]}" = vm ] && den_phase_selected "$i"; then
        lane_indices[lane_count]=$i
        lane_count=$((lane_count + 1))
      fi
    done
  fi

  if [ "$lane_count" -eq 0 ]; then
    for ((i = 0; i < DEN_PHASE_COUNT; i++)); do
      if ! den_phase_selected "$i"; then
        continue
      fi
      den_run_one "$i"
    done
  else
    mkdir -p "$DEN_RUNTIME/done"
    lane_log="$DEN_RUNTIME/lane-vm.log"
    lane_results="$DEN_RUNTIME/lane-vm.results"
    start_after=${DEN_PHASE_AFTERS[${lane_indices[0]}]}
    if [ -z "$start_after" ]; then
      den_lane_start "$lane_log" "$lane_results" "${lane_indices[@]}"
      lane_started=1
    fi
    for ((i = 0; i < DEN_PHASE_COUNT; i++)); do
      if [ "${DEN_PHASE_LANES[$i]}" = vm ]; then
        continue
      fi
      if den_phase_selected "$i"; then
        den_run_one "$i"
      fi
      : >"$DEN_RUNTIME/done/${DEN_PHASE_NAMES[$i]}"
      if [ "$lane_started" = 0 ] && [ "${DEN_PHASE_NAMES[$i]}" = "$start_after" ]; then
        den_lane_start "$lane_log" "$lane_results" "${lane_indices[@]}"
        lane_started=1
      fi
    done
    : >"$DEN_RUNTIME/done/_fg_done"
    if [ "$lane_started" = 0 ]; then
      den_lane_start "$lane_log" "$lane_results" "${lane_indices[@]}"
      lane_started=1
    fi
    wait "$DEN_LANE_PID" 2>/dev/null || true
    DEN_LANE_PID=""
    if [ -s "$lane_log" ]; then
      cat "$lane_log"
    fi
    den_lane_merge_results "$lane_results" "${lane_indices[@]}"
  fi

  t1=$(date +%s)
  DEN_RUN_SECONDS=$((t1 - t0))
  if [ "$DEN_RUN_SECONDS" -lt 0 ]; then
    DEN_RUN_SECONDS=0
  fi
}

den_phase_status_write() {
  local status=${1:-failed} reason=${2:-} fix=${3:-} file=${DEN_PHASE_STATUS_FILE:-}
  if [ -z "$file" ]; then
    return 0
  fi
  reason=$(printf '%s' "$reason" | tr '\n\r' '  ')
  fix=$(printf '%s' "$fix" | tr '\n\r' '  ')
  {
    printf '%s\n' "$status"
    printf '%s\n' "$reason"
    printf '%s\n' "$fix"
  } >"$file"
}

den_skip() {
  den_phase_status_write skipped "${1:-}" "${2:-}"
  exit 0
}

den_fail() {
  den_phase_status_write failed "${1:-}" "${2:-}"
  exit 1
}

den_json_escape() {
  local text=${1:-}
  text=${text//\\/\\\\}
  text=${text//\"/\\\"}
  text=${text//$'\n'/\\n}
  text=${text//$'\r'/\\r}
  text=${text//$'\t'/\\t}
  printf '%s' "$text" | tr -d '\001-\010\013\014\016-\037'
}

den_state_dir_init() {
  mkdir -p "$DEN_STATE_DIR"
  chmod 700 "$DEN_STATE_DIR" 2>/dev/null || true
}

# last-run.json is what `den` and `den fix` read. A dry run changes nothing on
# the machine, so it goes to last-dry-run.json and leaves the real record be.
# A partial run (--only, which `den fix` uses) keeps the rows of phases it did
# not run; a full run replaces the file. A kept row whose phase is gone, whose
# toggle is off, or whose OS no longer matches is dropped, so `den fix` stops
# naming phases that are not selected any more.
den_state_write() {
  local tmp="$DEN_STATE_DIR/.last-run.json.$$" i old="" row name idx keep wrote=0
  local target="$DEN_STATE_DIR/last-run.json"
  den_state_dir_init
  if [ "$DEN_DRY_RUN" = 1 ]; then
    target="$DEN_STATE_DIR/last-dry-run.json"
  elif [ -f "$target" ] && { [ -n "${DEN_ONLY:-}" ] || [ "${DEN_STATE_MERGE:-0}" = 1 ]; }; then
    old=$(grep -oE '\{"phase":"[^"]*","status":"[^"]*","seconds":[0-9]+,"reason":"([^"\\]|\\.)*","fix":"([^"\\]|\\.)*"\}' \
      "$target" 2>/dev/null) || old=""
  fi
  if [ -z "$DEN_RUN_STARTED" ]; then
    DEN_RUN_STARTED=$(den_now)
  fi
  {
    printf '{"version":1,"started":"%s","finished":"%s","host":"%s","os":"%s","args":"%s","results":[' \
      "$(den_json_escape "$DEN_RUN_STARTED")" \
      "$(den_json_escape "$(den_now)")" \
      "$(den_json_escape "$(den_hostname)")" \
      "$(den_json_escape "$(den_os)")" \
      "$(den_json_escape "$DEN_RUN_ARGS")"
    for ((i = 0; i < DEN_RESULT_COUNT; i++)); do
      if [ "$i" -gt 0 ]; then
        printf ','
      fi
      printf '{"phase":"%s","status":"%s","seconds":%s,"reason":"%s","fix":"%s"}' \
        "$(den_json_escape "${DEN_RESULT_PHASE[$i]}")" \
        "$(den_json_escape "${DEN_RESULT_STATUS[$i]}")" \
        "${DEN_RESULT_SECONDS[$i]}" \
        "$(den_json_escape "${DEN_RESULT_REASON[$i]}")" \
        "$(den_json_escape "${DEN_RESULT_FIX[$i]}")"
      wrote=1
    done
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      name=$(printf '%s\n' "$row" | sed -n 's/^{"phase":"\([^"]*\)".*/\1/p')
      idx=$(den_phase_index "$name" 2>/dev/null) || idx=""
      if [ -z "$idx" ] || ! den_phase_available "$idx"; then
        continue
      fi
      keep=1
      for ((i = 0; i < DEN_RESULT_COUNT; i++)); do
        if [ "${DEN_RESULT_PHASE[$i]}" = "$name" ]; then
          keep=0
          break
        fi
      done
      if [ "$keep" = 1 ]; then
        if [ "$wrote" = 1 ]; then
          printf ','
        fi
        printf '%s' "$row"
        wrote=1
      fi
    done <<EOF
$old
EOF
    printf ']}\n'
  } >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$target"
}

# ── doctor → fix ─────────────────────────────────────────────────────
# A doctor check that finds something a phase repairs names that phase with
# den_fix_wants. den doctor prints the list and den fix reruns it, so a ✗
# the doctor counts is always one den fix acts on.
DEN_DOCTOR_PHASES=""

den_fix_wants() {
  case " $DEN_DOCTOR_PHASES " in
    *" $1 "*) ;;
    *) DEN_DOCTOR_PHASES="${DEN_DOCTOR_PHASES:+$DEN_DOCTOR_PHASES }$1" ;;
  esac
}

# den_fix_collect: run every check quietly; leaves DEN_DOCTOR_PHASES set.
den_fix_collect() {
  local fn
  DEN_DOCTOR_PHASES=""
  for fn in $(declare -F | awk '{print $3}' | grep '^den_doctor_' | sort || true); do
    "$fn" >/dev/null 2>&1 </dev/null || true
  done
}

den_state_fixable() {
  local file="$DEN_STATE_DIR/last-run.json"
  if [ ! -f "$file" ]; then
    return 1
  fi
  grep -o '"phase":"[^"]*","status":"\(skipped\|failed\)"' "$file" 2>/dev/null |
    sed -e 's/^"phase":"//' -e 's/","status".*$//' || true
}
